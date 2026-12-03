//
//  JotManager.swift
//  boringNotch
//
//  Jot (a synced to-do list) inside the notch. Talks to a Jot server's REST API
//  and stays live through its server-sent events. Changes apply instantly, queue
//  while offline, and replay in order when the server is reachable again.
//

import Combine
import Defaults
import Foundation

struct JotTask: Identifiable, Codable, Equatable, Hashable {
    let id: String
    var text: String
    var done: Bool
    var addedAt: String
    var doneAt: String?
}

private enum JotOp: Codable, Equatable {
    case add(id: String, text: String, addedAt: String, doneAt: String?)
    case update(id: String, text: String?, done: Bool?, at: String)
    case delete(id: String)
}

private struct JotHTTPError: Error {
    let status: Int
}

extension Defaults.Keys {
    static let jotEnabled = Key<Bool>("jotEnabled", default: true)
    static let jotServer = Key<String>("jotServer", default: "")
    static let jotKey = Key<String>("jotKey", default: "")
}

@MainActor
final class JotManager: ObservableObject {
    static let shared = JotManager()

    /// Open tasks in the order they were added, then crossed-off tasks, most recently done first.
    @Published private(set) var tasks: [JotTask] = []
    @Published private(set) var isLive = false
    @Published private(set) var hasPending = false
    @Published private(set) var authFailed = false
    @Published private(set) var lastDeleted: JotTask?

    var openTasks: [JotTask] { tasks.filter { !$0.done } }
    var doneTasks: [JotTask] { tasks.filter(\.done) }

    private var serverTasks: [JotTask] = []
    private var pending: [JotOp] = [] {
        didSet {
            hasPending = !pending.isEmpty
            Self.save(pending, Self.pendingKey)
        }
    }
    private var streamTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var flushing = false
    private var cancellables = Set<AnyCancellable>()

    private let api: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private let stream: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 70  // the server pings every 25 s
        config.timeoutIntervalForResource = 7 * 24 * 3600
        return URLSession(configuration: config)
    }()

    private static let cacheKey = "jot.cache"
    private static let pendingKey = "jot.pending"

    private init() {
        serverTasks = Self.load([JotTask].self, Self.cacheKey) ?? []
        pending = Self.load([JotOp].self, Self.pendingKey) ?? []
        recompute()

        Publishers.Merge3(
            Defaults.publisher(.jotEnabled).map { _ in () },
            Defaults.publisher(.jotServer).map { _ in () },
            Defaults.publisher(.jotKey).map { _ in () }
        )
        .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
        .sink { [weak self] in self?.restart() }
        .store(in: &cancellables)
    }

    // MARK: - Configuration

    var isConfigured: Bool {
        Defaults[.jotEnabled] && baseURL != nil && !apiKey.isEmpty
    }

    private var baseURL: URL? {
        var s = Defaults[.jotServer].trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty, let url = URL(string: s), url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    private var apiKey: String {
        Defaults[.jotKey].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Actions

    func add(_ text: String) {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for line in lines {
            perform(.add(id: Self.newID(), text: line, addedAt: Self.now(), doneAt: nil))
        }
    }

    func toggle(_ task: JotTask) {
        perform(.update(id: task.id, text: nil, done: !task.done, at: Self.now()))
    }

    func edit(_ task: JotTask, to text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            delete(task)
        } else if clean != task.text {
            perform(.update(id: task.id, text: clean, done: nil, at: Self.now()))
        }
    }

    func delete(_ task: JotTask) {
        lastDeleted = task
        perform(.delete(id: task.id))
    }

    func undoDelete() {
        guard let task = lastDeleted else { return }
        lastDeleted = nil
        perform(.add(id: task.id, text: task.text, addedAt: task.addedAt, doneAt: task.doneAt))
    }

    private func perform(_ op: JotOp) {
        pending.append(op)
        recompute()
        flush()
    }

    // MARK: - Local view of the list

    private func recompute() {
        var list = serverTasks
        for op in pending { list = Self.apply(op, to: list) }
        let open = list.filter { !$0.done }.sorted { $0.addedAt < $1.addedAt }
        let done = list.filter(\.done).sorted { ($0.doneAt ?? "") > ($1.doneAt ?? "") }
        let next = open + done
        if next != tasks { tasks = next }
    }

    private static func apply(_ op: JotOp, to list: [JotTask]) -> [JotTask] {
        switch op {
        case let .add(id, text, addedAt, doneAt):
            if list.contains(where: { $0.id == id }) { return list }
            return list + [JotTask(id: id, text: text, done: doneAt != nil, addedAt: addedAt, doneAt: doneAt)]
        case let .update(id, text, done, at):
            return list.map { task in
                guard task.id == id else { return task }
                var t = task
                if let text { t.text = text }
                if let done {
                    t.done = done
                    t.doneAt = done ? (task.doneAt ?? at) : nil
                }
                return t
            }
        case let .delete(id):
            return list.filter { $0.id != id }
        }
    }

    private func receive(_ list: [JotTask]) {
        serverTasks = list
        Self.save(list, Self.cacheKey)
        recompute()
    }

    // MARK: - Sync

    private func restart() {
        streamTask?.cancel()
        streamTask = nil
        isLive = false
        authFailed = false
        guard isConfigured else { return }
        streamTask = Task { [weak self] in await self?.streamLoop() }
        flush()
    }

    func refresh() {
        guard isConfigured else { return }
        Task {
            guard let req = request("GET", "/api/tasks") else { return }
            if case let (data, response)? = try? await api.data(for: req),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let list = Self.decodeTasks(data) {
                receive(list)
            }
        }
    }

    private func flush() {
        guard !flushing, isConfigured, !pending.isEmpty else { return }
        flushing = true
        Task {
            defer { flushing = false }
            var sent = false
            while let op = pending.first {
                do {
                    try await send(op)
                    pending.removeFirst()
                    sent = true
                } catch let error as JotHTTPError where error.status == 401 || error.status == 403 {
                    authFailed = true
                    return
                } catch let error as JotHTTPError where (400..<500).contains(error.status) {
                    pending.removeFirst()  // the server will never take this one; drop it
                } catch {
                    scheduleRetry()
                    return
                }
            }
            if sent && !isLive { refresh() }
        }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    private func send(_ op: JotOp) async throws {
        let req: URLRequest?
        switch op {
        case let .add(id, text, addedAt, doneAt):
            req = request("POST", "/api/tasks", body: ["id": id, "text": text, "addedAt": addedAt, "doneAt": doneAt])
        case let .update(id, text, done, at):
            req = request("PATCH", "/api/tasks/\(Self.escape(id))",
                          body: ["text": text, "done": done, "doneAt": done == true ? at : nil])
        case let .delete(id):
            req = request("DELETE", "/api/tasks/\(Self.escape(id))")
        }
        guard let req else { throw URLError(.badURL) }
        let (_, response) = try await api.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw JotHTTPError(status: status) }
    }

    private func streamLoop() async {
        var delay = 1.0
        while !Task.isCancelled {
            guard let base = baseURL,
                  var components = URLComponents(url: base.appendingPathComponent("api/events"), resolvingAgainstBaseURL: false)
            else { return }
            components.queryItems = [URLQueryItem(name: "key", value: apiKey)]
            guard let url = components.url else { return }
            var req = URLRequest(url: url)
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

            do {
                let (bytes, response) = try await stream.bytes(for: req)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 || status == 403 { authFailed = true; return }
                guard status == 200 else { throw URLError(.badServerResponse) }
                var event = "message"
                for try await line in bytes.lines {
                    if line.hasPrefix("event:") {
                        event = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    } else if line.hasPrefix("data:"), event == "tasks" {
                        let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if let list = Self.decodeTasks(Data(json.utf8)) {
                            isLive = true
                            delay = 1
                            receive(list)
                            flush()
                        }
                    }
                }
            } catch {
                // fall through to reconnect
            }
            isLive = false
            if Task.isCancelled { return }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(delay * 2, 30)
        }
    }

    private func request(_ method: String, _ path: String, body: [String: Any?]? = nil) -> URLRequest? {
        guard let base = baseURL, let url = URL(string: base.absoluteString + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body.compactMapValues { $0 })
        }
        return req
    }

    // MARK: - Helpers

    private static func decodeTasks(_ data: Data) -> [JotTask]? {
        struct Wrapped: Decodable { let tasks: [JotTask] }
        let decoder = JSONDecoder()
        if let wrapped = try? decoder.decode(Wrapped.self, from: data) { return wrapped.tasks }
        return try? decoder.decode([JotTask].self, from: data)
    }

    private static func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
    }

    private static func newID() -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<10).map { _ in alphabet.randomElement()! })
    }

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func now() -> String { isoFormatter.string(from: Date()) }

    private static func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
