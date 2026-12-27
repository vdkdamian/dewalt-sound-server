import AsyncHTTPClient
import Crypto
import DeWaltSoundKit
import Foundation
import Logging
import NIOCore
import NIOHTTP1
import NIOPosix
import Vapor
import WebSocketKit

/// Keeps an outgoing connection to the relay while at least one phone is paired, and answers the
/// sealed requests that arrive through it. Nothing has to be reachable from the internet.
actor RemoteLink {
    typealias Perform = @Sendable (RemoteAccess.Request) async throws -> RemoteAccess.Response

    private struct State: Codable {
        struct Phone: Codable {
            let id: UUID
            let name: String
            let created: Date
            let key: Data
        }
        /// Proves to the relay that this server owns its room.
        var secret = SymmetricKey(size: .bits256).withUnsafeBytes { $0.hex }
        var relay: URL?
        var phones: [Phone] = []
        var room: String { SHA256.hash(data: Data(secret.utf8)).hex }
    }

    private static let maximumPhones = 16
    private static let maximumRunning = 8
    private static let prefix = 8

    private let file: URL
    private let perform: Perform
    private let started = Date()
    private var state: State
    private var seen: [UUID: Date] = [:]
    private var running = 0
    private var link: Task<Void, Never>?
    private var socket: WebSocket?

    init(directory: URL, perform: @escaping Perform) throws {
        file = directory.appending(path: "remote-access.json")
        self.perform = perform
        state = FileManager.default.fileExists(atPath: file.path)
            ? try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) : State()
    }

    var status: RemoteStatus {
        RemoteStatus(connected: socket?.isClosed == false,
                     devices: state.phones.map { .init(id: $0.id, name: $0.name, created: $0.created) })
    }

    func pair(_ input: RemotePairingRequest) throws -> RemotePairingResponse {
        guard let relay = RemoteAccess.relay(input.relay.absoluteString) else {
            throw Abort(.unprocessableContent, reason: "The relay address must use HTTPS.")
        }
        guard state.phones.isEmpty || state.relay == relay else {
            throw Abort(.conflict, reason: "Other devices use a different relay. Remove them first.")
        }
        guard state.phones.count < Self.maximumPhones else {
            throw Abort(.conflict, reason: "Remove a device before adding another one.")
        }
        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = UUID()
        let pairing = RemoteAccess.Pairing()
        guard let key = try? pairing.key(with: input.publicKey, room: state.room, device: device) else {
            throw Abort(.unprocessableContent, reason: "Invalid public key.")
        }
        var next = state
        next.relay = relay
        next.phones.append(.init(id: device, name: name.isEmpty ? "iPhone" : String(name.prefix(64)),
                                 created: Date(), key: key.rawRepresentation))
        try save(next)
        start()
        return RemotePairingResponse(room: state.room, device: device, publicKey: pairing.publicKey)
    }

    func unpair(_ device: UUID) throws -> RemoteStatus {
        var next = state
        next.phones.removeAll { $0.id == device }
        // Without phones there is no reason to stay connected. The next phone gets a new room.
        if next.phones.isEmpty { next = State() }
        try save(next)
        if next.phones.isEmpty { stop() }
        return status
    }

    private func save(_ next: State) throws {
        let temporary = file.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: temporary)
        guard FileManager.default.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(next),
                                             attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, file.path) == 0 else {
            throw Abort(.internalServerError, reason: "The server could not save the paired devices.")
        }
        state = next
    }

    // MARK: Requests

    /// Returns the sealed answer, or nil for a message that does not come from a paired phone.
    func answer(_ message: Data) async -> Data? {
        guard message.count <= RemoteAccess.maximumRequestSize, let device = RemoteAccess.device(of: message),
              let phone = state.phones.first(where: { $0.id == device }) else { return nil }
        let key = RemoteAccess.Key(rawRepresentation: phone.key, device: device)
        guard let request = try? key.openRequest(message), isFresh(request) else { return nil }
        let response: RemoteAccess.Response
        if !Self.isAllowed(request.path) {
            response = Self.problem(404, "Not available remotely.")
        } else if running >= Self.maximumRunning {
            response = Self.problem(503, "The server is busy.")
        } else {
            running += 1
            defer { running -= 1 }
            do { response = try await perform(request) }
            catch { response = Self.problem(502, "The server could not complete the request.") }
        }
        return try? key.seal(response, to: request.id)
    }

    /// A relay could store a message and deliver it again, so each one counts once and only briefly.
    /// Messages from before the start are refused because their identifiers are forgotten by then.
    private func isFresh(_ request: RemoteAccess.Request) -> Bool {
        let now = Date()
        seen = seen.filter { $0.value > now }
        guard abs(request.time.timeIntervalSince(now)) <= RemoteAccess.tolerance,
              request.time >= started, seen[request.id] == nil else { return false }
        seen[request.id] = request.time.addingTimeInterval(RemoteAccess.tolerance + 1)
        return true
    }

    /// Only the radio. Pairing and MCP stay on the home network.
    static func isAllowed(_ path: String) -> Bool {
        path == "health" || path.wholeMatch(of: /radios?(\/[a-z]+)*/) != nil
    }

    private static func problem(_ status: Int, _ reason: String) -> RemoteAccess.Response {
        .init(status: status, body: (try? JSONEncoder().encode(["reason": reason])) ?? Data())
    }

    // MARK: Connection

    func start() {
        guard link == nil, let relay = state.relay, !state.phones.isEmpty else { return }
        let room = state.room, secret = state.secret
        link = Task {
            var delay = 1.0
            while !Task.isCancelled {
                let opened = ContinuousClock.now
                do { try await connect(to: relay, room: room, secret: secret) }
                catch { Logger.current.debug("Relay connection failed: \(error)") }
                if opened.duration(to: .now) > .seconds(60) { delay = 1 }
                try? await Task.sleep(for: .seconds(delay * .random(in: 0.8...1.2)))
                delay = min(delay * 2, 60)
            }
        }
    }

    func stop() {
        link?.cancel()
        link = nil
        _ = socket?.close()
        socket = nil
    }

    /// Returns when the connection closes.
    private func connect(to relay: URL, room: String, secret: String) async throws {
        var parts = URLComponents(url: relay, resolvingAgainstBaseURL: false)
        parts?.scheme = relay.scheme == "https" ? "wss" : "ws"
        parts?.path = "/v1/\(room)/host"
        guard let address = parts?.string else { return }
        let headers: HTTPHeaders = ["Authorization": "Bearer " + secret]
        let answer: @Sendable (Data) async -> Data? = { [weak self] in await self?.answer($0) }
        let opened = MultiThreadedEventLoopGroup.singleton.any().makePromise(of: WebSocket.self)
        WebSocket.connect(to: address, headers: headers, on: MultiThreadedEventLoopGroup.singleton) { socket in
            // Notices a lost network, and keeps routers from dropping the idle connection.
            socket.pingInterval = .seconds(30)
            socket.onBinary { socket, buffer in
                let frame = Data(buffer.readableBytesView)
                guard frame.count > Self.prefix else { return }
                Task {
                    let answer = await answer(Data(frame.dropFirst(Self.prefix)))
                    socket.send(frame.prefix(Self.prefix) + (answer ?? Data()))
                }
            }
            opened.succeed(socket)
        }.cascadeFailure(to: opened)
        let socket = try await opened.futureResult.get()
        guard !Task.isCancelled else { return try await socket.close().get() }
        self.socket = socket
        Logger.current.info("Connected to the relay for remote access")
        try? await socket.onClose.get()
        if self.socket === socket { self.socket = nil }
        Logger.current.info("Disconnected from the relay")
    }
}

/// Runs a request against this server's own HTTP API, so remote and local requests behave the same.
private func localRequest(settings: ServerSettings, token: String) -> RemoteLink.Perform {
    let host = ["0.0.0.0", "::", "localhost"].contains(settings.host) ? "127.0.0.1" : settings.host
    return { input in
        var request = HTTPClientRequest(url: "http://\(host):\(settings.port)/\(input.path)")
        request.headers.add(name: "Authorization", value: "Bearer " + token)
        if let body = input.body {
            request.method = .POST
            request.headers.add(name: "Content-Type", value: "application/json")
            request.body = .bytes(body)
        }
        let response = try await HTTPClient.shared.execute(request, timeout: .seconds(10))
        let body = try await response.body.collect(upTo: 256 * 1024)
        return .init(status: Int(response.status.code), body: Data(body.readableBytesView))
    }
}

private struct RemoteLifecycle: LifecycleHandler {
    let link: RemoteLink
    func didBoot(_ application: Application) async throws { await link.start() }
    func shutdown(_ application: Application) async { await link.stop() }
}

extension RemotePairingRequest: @retroactive Content {}
extension RemotePairingResponse: @retroactive Content {}
extension RemoteStatus: @retroactive Content {}

func registerRemoteAccess(_ app: Application, settings: ServerSettings) {
    var link: RemoteLink?
    if let token = settings.apiToken, let directory = settings.stateDirectory {
        do {
            let value = try RemoteLink(directory: URL(filePath: directory), perform: localRequest(settings: settings, token: token))
            app.addLifecycleHandler(RemoteLifecycle(link: value))
            link = value
        } catch { Logger.current.error("Remote access is off because its saved devices are unreadable: \(error)") }
    }
    /// Pairing hands out lasting access, so unlike other routes it never works without a token.
    @Sendable func authorized(_ request: Request, _ link: RemoteLink?) throws -> RemoteLink {
        try requireToken(request, configuredToken: settings.apiToken)
        guard let link else {
            throw Abort(.serviceUnavailable, reason: "Remote access needs API_TOKEN and a state directory on the server.")
        }
        return link
    }
    app.post("remote", "status") { [link] request -> RemoteStatus in
        await (try authorized(request, link)).status
    }
    app.post("remote", "pair") { [link] request -> RemotePairingResponse in
        let link = try authorized(request, link)
        return try await link.pair(request.content.decode(RemotePairingRequest.self))
    }
    app.post("remote", "unpair") { [link] request -> RemoteStatus in
        struct Input: Codable { let device: UUID }
        let link = try authorized(request, link)
        return try await link.unpair(request.content.decode(Input.self).device)
    }
}

private extension Sequence where Element == UInt8 {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
