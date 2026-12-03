//
//  GoogleDriveService.swift
//  boringNotch
//
//  Drop a file on the notch's Drive square: it uploads to the person's Google Drive,
//  gets shared as "anyone with the link" (editor by default), and the link is copied.
//
//  Sign-in is Google's installed-app OAuth flow (PKCE + a loopback redirect) in the
//  default browser. Only the drive.file scope is asked for: the app sees nothing in
//  Drive except the files it uploads.
//

import AppKit
import CryptoKit
import Defaults
import Foundation
import Network
import UniformTypeIdentifiers

enum DriveLinkRole: String, CaseIterable, Identifiable, Defaults.Serializable {
    case reader, commenter, writer
    var id: String { rawValue }
    var verb: String {
        switch self {
        case .reader: return "View"
        case .commenter: return "Comment"
        case .writer: return "Edit"
        }
    }
}

struct DriveUpload: Codable, Hashable, Identifiable, Defaults.Serializable {
    let id: String
    let name: String
    let link: String
    let date: Date
}

extension Defaults.Keys {
    static let driveEnabled = Key<Bool>("driveEnabled", default: true)
    static let driveLinkRole = Key<DriveLinkRole>("driveLinkRole", default: .writer)
    static let driveFolderName = Key<String>("driveFolderName", default: "Boring Notch")
    static let driveFolderID = Key<String>("driveFolderID", default: "")
    static let driveFolderIDName = Key<String>("driveFolderIDName", default: "")
    static let driveAccountEmail = Key<String>("driveAccountEmail", default: "")
    static let driveRecentUploads = Key<[DriveUpload]>("driveRecentUploads", default: [])
    static let driveClientID = Key<String>("driveClientID", default: "")
    static let driveClientSecret = Key<String>("driveClientSecret", default: "")
}

enum DriveError: LocalizedError {
    case notConfigured, signedOut, noFiles, zipFailed
    case http(Int, String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Google sign-in isn't set up"
        case .signedOut: return "Sign in to Google again"
        case .noFiles: return "Drop a file or folder"
        case .zipFailed: return "Couldn't zip that folder"
        case let .http(status, message): return message.isEmpty ? "Google said \(status)" : message
        }
    }
}

@MainActor
final class GoogleDriveService: ObservableObject {
    static let shared = GoogleDriveService()

    enum Phase: Equatable {
        case idle
        case signingIn
        case uploading(name: String, index: Int, count: Int, progress: Double)
        case done(count: Int)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var isSignedIn: Bool
    @Published private(set) var accountEmail: String

    private var accessToken: String?
    private var accessTokenExpiry = Date.distantPast
    private var queue: [URL] = []
    private var working = false
    private var verifiedFolderID: String?
    private var resetTask: Task<Void, Never>?
    private var signInTask: Task<Void, Never>?

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: config)
    }()

    private init() {
        isSignedIn = TokenStore.load() != nil
        accountEmail = Defaults[.driveAccountEmail]
    }

    // MARK: - Configuration

    private static let bundled: [String: String] = {
        guard let url = Bundle.main.url(forResource: "GoogleOAuth", withExtension: "plist"),
              let dict = NSDictionary(contentsOf: url) as? [String: String] else { return [:] }
        return dict
    }()

    private var clientID: String {
        let custom = Defaults[.driveClientID].trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? (Self.bundled["ClientID"] ?? "") : custom
    }

    private var clientSecret: String {
        let custom = Defaults[.driveClientSecret].trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? (Self.bundled["ClientSecret"] ?? "") : custom
    }

    var isConfigured: Bool { !clientID.isEmpty }
    var hasBundledClient: Bool { !(Self.bundled["ClientID"] ?? "").isEmpty }

    var recentUploads: [DriveUpload] { Defaults[.driveRecentUploads] }

    var folderURL: URL? {
        let id = Defaults[.driveFolderID]
        return id.isEmpty ? URL(string: "https://drive.google.com/drive/my-drive")
                          : URL(string: "https://drive.google.com/drive/folders/\(id)")
    }

    // MARK: - Public actions

    func upload(_ urls: [URL]) {
        guard !urls.isEmpty else {
            show(.failed(DriveError.noFiles.localizedDescription))
            return
        }
        queue.append(contentsOf: urls)
        if isSignedIn {
            processQueue()
        } else {
            signIn()  // the queued files upload once sign-in finishes
        }
    }

    func signIn() {
        guard isConfigured else {
            show(.failed(DriveError.notConfigured.localizedDescription))
            return
        }
        guard signInTask == nil else { return }
        resetTask?.cancel()
        phase = .signingIn
        signInTask = Task {
            defer { signInTask = nil }
            do {
                try await runSignIn()
                phase = .idle
                processQueue()
            } catch {
                queue.removeAll()
                show(.failed("Sign-in didn't finish"))
            }
        }
    }

    func signOut() {
        if let token = TokenStore.load() {
            var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = Self.form(["token": token])
            Task { _ = try? await session.data(for: req) }
        }
        TokenStore.clear()
        accessToken = nil
        accessTokenExpiry = .distantPast
        verifiedFolderID = nil
        isSignedIn = false
        accountEmail = ""
        Defaults[.driveAccountEmail] = ""
        phase = .idle
    }

    func copyLink(_ upload: DriveUpload) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(upload.link, forType: .string)
        show(.done(count: 1))
    }

    func copyLastLink() {
        if let last = recentUploads.first { copyLink(last) }
    }

    func dismissStatus() {
        resetTask?.cancel()
        if !working { phase = .idle }
    }

    // MARK: - Uploading

    private func processQueue() {
        guard !working, isSignedIn, !queue.isEmpty else { return }
        working = true
        resetTask?.cancel()
        Task {
            defer { working = false }
            while !queue.isEmpty {
                let batch = queue
                queue.removeAll()
                var links: [String] = []
                var lastError: Error?
                for (index, url) in batch.enumerated() {
                    let name = url.lastPathComponent
                    phase = .uploading(name: name, index: index + 1, count: batch.count, progress: 0)
                    do {
                        let upload = try await uploadOne(url) { fraction in
                            self.phase = .uploading(name: name, index: index + 1, count: batch.count, progress: fraction)
                        }
                        links.append(upload.link)
                        remember(upload)
                    } catch DriveError.signedOut {
                        queue.insert(contentsOf: batch[index...], at: 0)
                        isSignedIn = false
                        show(.failed(DriveError.signedOut.localizedDescription))
                        NSSound(named: "Basso")?.play()
                        return
                    } catch {
                        lastError = error
                    }
                }
                if !links.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
                    NSSound(named: "Glass")?.play()
                    show(.done(count: links.count), for: lastError == nil ? 6 : 8)
                } else {
                    NSSound(named: "Basso")?.play()
                    show(.failed(lastError?.localizedDescription ?? "Upload failed"), for: 8)
                }
            }
        }
    }

    private func uploadOne(_ original: URL, progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> DriveUpload {
        let scoped = original.startAccessingSecurityScopedResource()
        defer { if scoped { original.stopAccessingSecurityScopedResource() } }

        var fileURL = original
        var scratch: URL?
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: original.path, isDirectory: &isFolder), isFolder.boolValue {
            fileURL = try await Task.detached { try Self.zip(folder: original) }.value
            scratch = fileURL.deletingLastPathComponent()
        }
        defer { if let scratch { try? FileManager.default.removeItem(at: scratch) } }

        let size = (try FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let folder = try await folderID()
        let token = try await validAccessToken()

        // 1. Open a resumable upload session.
        var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,name,webViewLink")!)
        start.httpMethod = "POST"
        start.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue(mime, forHTTPHeaderField: "X-Upload-Content-Type")
        start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        var metadata: [String: Any] = ["name": fileURL.lastPathComponent]
        if let folder { metadata["parents"] = [folder] }
        start.httpBody = try JSONSerialization.data(withJSONObject: metadata)
        let (startData, startResponse) = try await session.data(for: start)
        guard let startHTTP = startResponse as? HTTPURLResponse, startHTTP.statusCode == 200,
              let location = startHTTP.value(forHTTPHeaderField: "Location"),
              let uploadURL = URL(string: location)
        else { throw Self.httpError(startResponse, startData) }

        // 2. Send the bytes straight from disk.
        var put = URLRequest(url: uploadURL)
        put.httpMethod = "PUT"
        put.setValue(mime, forHTTPHeaderField: "Content-Type")
        let tracker = UploadProgress { fraction in
            Task { @MainActor in progress(fraction) }
        }
        let (fileData, putResponse) = try await session.upload(for: put, fromFile: fileURL, delegate: tracker)
        guard let putHTTP = putResponse as? HTTPURLResponse, (200..<300).contains(putHTTP.statusCode) else {
            throw Self.httpError(putResponse, fileData)
        }
        struct DriveFile: Decodable { let id: String; let name: String; let webViewLink: String? }
        let file = try JSONDecoder().decode(DriveFile.self, from: fileData)

        // 3. Anyone with the link gets the chosen role.
        try await share(fileID: file.id, token: token)

        return DriveUpload(
            id: file.id,
            name: file.name,
            link: file.webViewLink ?? "https://drive.google.com/file/d/\(file.id)/view",
            date: Date()
        )
    }

    private func share(fileID: String, token: String) async throws {
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(fileID)/permissions?fields=id")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "role": Defaults[.driveLinkRole].rawValue,
            "type": "anyone",
            "allowFileDiscovery": false,
        ])
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) == true else {
            throw Self.httpError(response, data)
        }
    }

    /// The upload folder in My Drive, created on first use. An empty folder name means My Drive itself.
    private func folderID() async throws -> String? {
        let name = Defaults[.driveFolderName].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let cached = Defaults[.driveFolderID]
        if !cached.isEmpty, Defaults[.driveFolderIDName] == name {
            if verifiedFolderID == cached { return cached }
            let token = try await validAccessToken()
            var check = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files/\(cached)?fields=id,trashed")!)
            check.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: check)
            struct Folder: Decodable { let id: String; let trashed: Bool? }
            if (response as? HTTPURLResponse)?.statusCode == 200,
               let folder = try? JSONDecoder().decode(Folder.self, from: data), folder.trashed != true {
                verifiedFolderID = cached
                return cached
            }
        }
        let token = try await validAccessToken()
        var create = URLRequest(url: URL(string: "https://www.googleapis.com/drive/v3/files?fields=id")!)
        create.httpMethod = "POST"
        create.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        create.setValue("application/json", forHTTPHeaderField: "Content-Type")
        create.httpBody = try JSONSerialization.data(withJSONObject: [
            "name": name,
            "mimeType": "application/vnd.google-apps.folder",
        ])
        let (data, response) = try await session.data(for: create)
        struct Created: Decodable { let id: String }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let created = try? JSONDecoder().decode(Created.self, from: data)
        else { throw Self.httpError(response, data) }
        Defaults[.driveFolderID] = created.id
        Defaults[.driveFolderIDName] = name
        verifiedFolderID = created.id
        return created.id
    }

    private func remember(_ upload: DriveUpload) {
        var list = Defaults[.driveRecentUploads]
        list.removeAll { $0.id == upload.id }
        list.insert(upload, at: 0)
        Defaults[.driveRecentUploads] = Array(list.prefix(12))
    }

    private func show(_ next: Phase, for seconds: Double = 5) {
        phase = next
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, !self.working, self.signInTask == nil else { return }
            self.phase = .idle
        }
    }

    // MARK: - OAuth

    private func runSignIn() async throws {
        let verifier = Self.randomURLSafe(64)
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let state = Self.randomURLSafe(24)

        let receiver = try await LoopbackReceiver.start()
        defer { receiver.stop() }
        let redirect = "http://127.0.0.1:\(receiver.port)"

        var auth = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        auth.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "openid email https://www.googleapis.com/auth/drive.file"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "select_account consent"),
        ]
        guard let authURL = auth.url else { throw DriveError.notConfigured }
        NSWorkspace.shared.open(authURL)

        let code = try await receiver.waitForCode(state: state, timeout: 300)
        let tokens = try await tokenRequest([
            "code": code,
            "client_id": clientID,
            "client_secret": clientSecret,
            "redirect_uri": redirect,
            "grant_type": "authorization_code",
            "code_verifier": verifier,
        ])
        guard let refresh = tokens.refresh_token else { throw DriveError.http(400, "Google sent no refresh token") }
        TokenStore.save(refresh)
        accessToken = tokens.access_token
        accessTokenExpiry = Date().addingTimeInterval(TimeInterval(tokens.expires_in ?? 3000))
        verifiedFolderID = nil
        let email = tokens.id_token.flatMap(Self.email(fromIDToken:)) ?? ""
        accountEmail = email
        Defaults[.driveAccountEmail] = email
        isSignedIn = true
    }

    private func validAccessToken() async throws -> String {
        if let token = accessToken, accessTokenExpiry > Date().addingTimeInterval(60) { return token }
        guard let refresh = TokenStore.load() else { throw DriveError.signedOut }
        do {
            let tokens = try await tokenRequest([
                "refresh_token": refresh,
                "client_id": clientID,
                "client_secret": clientSecret,
                "grant_type": "refresh_token",
            ])
            accessToken = tokens.access_token
            accessTokenExpiry = Date().addingTimeInterval(TimeInterval(tokens.expires_in ?? 3000))
            return tokens.access_token
        } catch DriveError.http(let status, _) where status == 400 || status == 401 {
            TokenStore.clear()  // revoked or expired grant
            isSignedIn = false
            throw DriveError.signedOut
        }
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Int?
        let refresh_token: String?
        let id_token: String?
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.form(fields)
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Self.httpError(response, data) }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    // MARK: - Helpers

    private static func httpError(_ response: URLResponse?, _ data: Data) -> DriveError {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        struct Body: Decodable {
            struct Inner: Decodable { let message: String? }
            let error: Inner?
            let error_description: String?
        }
        if let body = try? JSONDecoder().decode(Body.self, from: data) {
            return .http(status, body.error?.message ?? body.error_description ?? "")
        }
        return .http(status, "")
    }

    nonisolated private static func zip(folder: URL) throws -> URL {
        var coordinationError: NSError?
        var result: URL?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &coordinationError) { zipped in
            do {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drive-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = dir.appendingPathComponent(folder.lastPathComponent + ".zip")
                try FileManager.default.copyItem(at: zipped, to: dest)
                result = dest
            } catch {
                copyError = error
            }
        }
        if let error = coordinationError ?? copyError { throw error }
        guard let result else { throw DriveError.zipFailed }
        return result
    }

    private static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? $0.value)" }
            .joined(separator: "&")
            .data(using: .utf8) ?? Data()
    }

    private static func randomURLSafe(_ count: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return String(base64URL(Data(bytes)).prefix(count))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func email(fromIDToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["email"] as? String
    }
}

// MARK: - Refresh token storage

/// Kept in the app's sandbox container (readable only by this user), not the login keychain:
/// this build is ad-hoc signed, and keychain items would prompt for a password after every update.
private enum TokenStore {
    private static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("GoogleDrive", isDirectory: true).appendingPathComponent("refresh-token")
    }

    static func load() -> String? {
        guard let data = try? Data(contentsOf: url), let token = String(data: data, encoding: .utf8),
              !token.isEmpty else { return nil }
        return token
    }

    static func save(_ token: String) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? Data(token.utf8).write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}

// MARK: - Upload progress

private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void

    init(_ onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}

// MARK: - Loopback redirect receiver

/// A one-shot HTTP listener on 127.0.0.1 that catches Google's redirect after sign-in.
private final class LoopbackReceiver: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "boringNotch.drive.loopback")
    private var continuation: CheckedContinuation<String, Error>?
    private var expectedState = ""
    private(set) var port: UInt16 = 0

    private init(listener: NWListener) {
        self.listener = listener
    }

    static func start() async throws -> LoopbackReceiver {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        params.acceptLocalOnly = true
        let receiver = LoopbackReceiver(listener: try NWListener(using: params))
        try await receiver.begin()
        return receiver
    }

    private var readyReported = false  // touched only on `queue`

    private func begin() async throws {
        try await withCheckedThrowingContinuation { (ready: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self, !self.readyReported else { return }
                switch state {
                case .ready:
                    self.readyReported = true
                    self.port = self.listener.port?.rawValue ?? 0
                    ready.resume()
                case let .failed(error):
                    self.readyReported = true
                    ready.resume(throwing: error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.start(queue: queue)
        }
    }

    func waitForCode(state: String, timeout: TimeInterval) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            queue.async {
                self.expectedState = state
                self.continuation = cont
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.finish(.failure(URLError(.timedOut)))
                }
            }
        }
    }

    func stop() {
        listener.cancel()
        queue.async { self.finish(.failure(CancellationError())) }
    }

    private func finish(_ result: Result<String, Error>) {
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(with: result)
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let items = URLComponents(string: "http://127.0.0.1\(target)")?.queryItems ?? []
            let value = { (name: String) in items.first { $0.name == name }?.value }

            var page = "Not found"
            var status = "404 Not Found"
            if let code = value("code"), value("state") == self.expectedState {
                page = Self.page(title: "Signed in", body: "Boring Notch can now upload to your Google Drive. You can close this tab.")
                status = "200 OK"
                self.finish(.success(code))
            } else if value("error") != nil {
                page = Self.page(title: "Sign-in cancelled", body: "Nothing was connected. You can close this tab.")
                status = "200 OK"
                self.finish(.failure(URLError(.userCancelledAuthentication)))
            }
            let body = Data(page.utf8)
            let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func page(title: String, body: String) -> String {
        """
        <!doctype html><html><head><meta charset="utf-8"><title>\(title)</title>
        <style>body{margin:0;height:100vh;display:grid;place-items:center;background:#111;color:#eee;
        font:15px -apple-system,system-ui,sans-serif}div{text-align:center}h1{font-weight:600;font-size:22px;margin:0 0 8px}
        p{color:#999;margin:0}</style></head><body><div><h1>\(title)</h1><p>\(body)</p></div></body></html>
        """
    }
}
