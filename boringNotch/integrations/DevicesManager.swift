//
//  DevicesManager.swift
//  boringNotch
//
//  Load on the owner's machines (PC, Mac mini, MacBook Air). A small agent on each machine
//  reports to the Jot server every ~15 s; this reads GET /api/devices and turns the numbers
//  into alerts: offline, low storage, memory pressure, pegged CPU, heat, battery, and
//  leftover dev servers or headless browsers.
//

import Combine
import Defaults
import Foundation

extension Defaults.Keys {
    static let devicesEnabled = Key<Bool>("devicesEnabled", default: true)
    static let devicesAttentionDot = Key<Bool>("devicesAttentionDot", default: true)
    static let devicesDotForWarnings = Key<Bool>("devicesDotForWarnings", default: false)
}

struct DeviceReport: Decodable, Identifiable, Equatable {
    struct GPU: Decodable, Equatable { let name: String?; let util: Double?; let memUsed: Double?; let memTotal: Double?; let temp: Double? }
    struct Memory: Decodable, Equatable { let used: Double; let total: Double; let pressure: String? }
    struct Disk: Decodable, Equatable { let mount: String?; let free: Double; let total: Double }
    struct TopMemory: Decodable, Equatable { let name: String; let bytes: Double }
    struct Battery: Decodable, Equatable { let percent: Int; let state: String }

    let id: String
    let name: String
    let order: Int?
    let kind: String?
    let cpu: Double?
    let cpuAvg: Double?
    let cores: Int?
    let gpu: GPU?
    let mem: Memory?
    let disk: Disk?
    let sessions: [String: Int]?
    let devServers: Int?
    let headlessBrowsers: Int?
    let topMem: [TopMemory]?
    let battery: Battery?
    let thermal: String?
    let uptime: Double?
    let seenAt: String

    var seenDate: Date? { DevicesManager.parseDate(seenAt) }
}

struct DeviceAlert: Identifiable, Equatable {
    enum Level: Int, Comparable {
        case warning = 1, critical = 2
        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
    let id: String
    let level: Level
    let text: String
}

@MainActor
final class DevicesManager: ObservableObject {
    static let shared = DevicesManager()

    @Published private(set) var devices: [DeviceReport] = []
    @Published private(set) var alerts: [String: [DeviceAlert]] = [:]
    @Published private(set) var lastUpdate: Date?
    @Published private(set) var failed = false

    /// The most severe alert level across all machines, or nil when all is well.
    var attentionLevel: DeviceAlert.Level? {
        alerts.values.flatMap { $0 }.map(\.level).max()
    }

    private var pollTask: Task<Void, Never>?
    private var watchers = 0
    private var cancellables = Set<AnyCancellable>()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    private init() {
        Publishers.Merge3(
            Defaults.publisher(.devicesEnabled).map { _ in () },
            Defaults.publisher(.jotServer).map { _ in () },
            Defaults.publisher(.jotKey).map { _ in () }
        )
        .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
        .sink { [weak self] in self?.restart() }
        .store(in: &cancellables)
    }

    /// The Devices tab calls these so numbers refresh every few seconds while it's on screen.
    func beginWatching() {
        watchers += 1
        if watchers == 1 { restart() }
    }

    func endWatching() {
        watchers = max(0, watchers - 1)
    }

    private var interval: Double { watchers > 0 ? 5 : 30 }

    private func restart() {
        pollTask?.cancel()
        guard Defaults[.devicesEnabled], let request = makeRequest() else {
            devices = []
            alerts = [:]
            return
        }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll(request)
                try? await Task.sleep(for: .seconds(self?.interval ?? 30))
            }
        }
    }

    private func makeRequest() -> URLRequest? {
        var server = Defaults[.jotServer].trimmingCharacters(in: .whitespacesAndNewlines)
        while server.hasSuffix("/") { server.removeLast() }
        let key = Defaults[.jotKey].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !server.isEmpty, !key.isEmpty, let url = URL(string: server + "/api/devices") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return req
    }

    private func poll(_ request: URLRequest) async {
        struct Response: Decodable { let devices: [DeviceReport] }
        guard case let (data, response)? = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(Response.self, from: data)
        else {
            failed = true
            recomputeAlerts()  // offline-ness keeps ageing even when the server can't be reached
            return
        }
        failed = false
        lastUpdate = Date()
        let sorted = decoded.devices.sorted { ($0.order ?? 9, $0.name) < ($1.order ?? 9, $1.name) }
        if sorted != devices { devices = sorted }
        recomputeAlerts()
    }

    private func recomputeAlerts() {
        var next: [String: [DeviceAlert]] = [:]
        for device in devices {
            next[device.id] = Self.alerts(for: device, now: Date())
        }
        if next != alerts { alerts = next }
    }

    // MARK: - Rules

    static func isOffline(_ device: DeviceReport, now: Date = Date()) -> Bool {
        guard let seen = device.seenDate else { return true }
        return now.timeIntervalSince(seen) > 120
    }

    static func alerts(for d: DeviceReport, now: Date) -> [DeviceAlert] {
        var list: [DeviceAlert] = []
        func add(_ level: DeviceAlert.Level, _ id: String, _ text: String) {
            list.append(DeviceAlert(id: "\(d.id).\(id)", level: level, text: text))
        }

        if isOffline(d, now: now) {
            let since = d.seenDate.map { Self.timeFormatter.string(from: $0) } ?? "a while"
            add(.critical, "offline", "Offline since \(since)")
            return list
        }
        if let disk = d.disk {
            let gb = disk.free / 1e9
            if gb < 20 { add(.critical, "disk", "Only \(Int(gb)) GB free") }
            else if gb < 50 { add(.warning, "disk", "\(Int(gb)) GB free") }
        }
        if let mem = d.mem {
            switch mem.pressure {
            case "critical": add(.critical, "mem", "Memory pressure critical")
            case "warn": add(.warning, "mem", "Memory pressure high")
            default:
                if mem.pressure == nil, mem.total > 0, mem.used / mem.total > 0.92 {
                    add(.warning, "mem", "Memory \(Int(100 * mem.used / mem.total))% used")
                }
            }
        }
        if let avg = d.cpuAvg, avg >= 90 { add(.warning, "cpu", "CPU at \(Int(avg))% for 2 min") }
        if let temp = d.gpu?.temp, temp >= 85 { add(.warning, "gputemp", "GPU at \(Int(temp))°C") }
        if d.thermal == "warn" { add(.warning, "thermal", "Running hot") }
        if let battery = d.battery, battery.state.contains("discharging") {
            if battery.percent <= 10 { add(.critical, "battery", "Battery \(battery.percent)%") }
            else if battery.percent <= 20 { add(.warning, "battery", "Battery \(battery.percent)%") }
        }
        if let dev = d.devServers, dev >= 5 { add(.warning, "dev", "\(dev) dev servers running") }
        if let headless = d.headlessBrowsers, headless >= 3 { add(.warning, "headless", "\(headless) headless browsers") }
        return list.sorted { $0.level > $1.level }
    }

    // MARK: - Dates

    // ISO8601DateFormatter is thread-safe.
    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    nonisolated(unsafe) private static let isoPlain = ISO8601DateFormatter()

    nonisolated static func parseDate(_ s: String) -> Date? {
        isoFractional.date(from: s) ?? isoPlain.date(from: s)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()
}
