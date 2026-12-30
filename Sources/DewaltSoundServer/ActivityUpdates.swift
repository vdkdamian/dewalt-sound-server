import Logging
import AsyncHTTPClient
import Crypto
import DeWaltSoundKit
import Foundation
import Vapor

struct ActivityRegistration: Content {
    let token: String
    let remove: Bool
}

extension RadioResponse {
    var broadcast: NowPlaying? {
        guard stateIsLive, connection.state == "connected", state.isPoweredOn != false else { return nil }
        // Matches RadioState.nowPlaying in the kit, so the app and the server send the same state.
        let radio = NowPlaying(station: "", source: "", volume: state.volume, battery: state.batteryLevel,
                               canSkip: state.fmPresets.count + state.dabPresets.count > 1)
        switch state.source {
        case "fm":
            guard let fm = state.currentFMStation, let frequency = fm.frequencyHundredthsMHz else { return nil }
            let name = fm.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return NowPlaying(station: name.isEmpty ? String(format: "%.2f MHz", Double(frequency)/100) : name, source: "FM").with(radio: radio)
        case "dab":
            guard let dab = state.currentDABStation, let index = dab.stationIndex else { return nil }
            let name = dab.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return NowPlaying(station: name.isEmpty ? "Station \(index)" : name, source: "DAB").with(radio: radio)
        default: return nil
        }
    }

    /// The radio plays no FM or DAB because someone chose that. A lost connection or a station that is
    /// not known yet can recover, so those do not count.
    var broadcastEnded: Bool {
        if connection.desiredState != "connected" { return true }
        guard stateIsLive, connection.state == "connected" else { return false }
        if state.isPoweredOn == false { return true }
        guard let source = state.source else { return false }
        return source != "fm" && source != "dab"
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// One message for a Live Activity.
struct ActivityPush: Sendable {
    let token: String
    let state: NowPlaying
    let ending: Bool
    /// Apple counts urgent messages towards an hourly budget, and may delay the others to save power.
    let urgent: Bool

    /// Only what someone notices right away is urgent.
    static func isUrgent(_ state: NowPlaying, after last: NowPlaying?) -> Bool {
        guard let last else { return true }
        return !state.isSameStation(as: last) || state.title != last.title || state.artist != last.artist
            || state.volume != last.volume
    }
}

/// One bounded subscription list for the shared radio. It is saved, so a restart or an update of the
/// server does not stop the updates of an activity that is still on a Lock Screen.
actor ActivityUpdates {
    typealias Deliver = @Sendable (ActivityPush) async throws -> UInt

    private struct Subscriber {
        let expires: Date
        var last: NowPlaying?
        var sent = Date.distantPast
        var retry = Date.distantPast
    }
    private var subscribers: [String: Subscriber] = [:]
    private var loop: Task<Void, Never>?
    private var missingSince: Date?
    private let playlist = Playlist()
    private let service: any RadioServing
    private let file: URL?
    private let interval: Duration
    private let grace: TimeInterval
    private let deliver: Deliver

    /// - Parameter grace: How long an activity stays when the radio connection drops, in seconds.
    init(service: any RadioServing, directory: String?, interval: Duration = .seconds(2),
         grace: TimeInterval = 120, deliver: @escaping Deliver) {
        self.service = service
        self.interval = interval
        self.grace = grace
        self.deliver = deliver
        file = directory.map { URL(filePath: $0).appending(path: "live-activities.json") }
        if let file, let data = try? Data(contentsOf: file),
           let saved = try? JSONDecoder().decode([String: Date].self, from: data) {
            subscribers = saved.filter { $0.value > Date() }.mapValues { Subscriber(expires: $0) }
        }
    }

    /// Returns nil without a push key from Apple.
    init?(service: any RadioServing, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let push = ActivityPushService(environment: environment) else { return nil }
        let directory = environment["DEWALT_SOUND_KIT_STATE_DIRECTORY"].flatMap { $0.isEmpty ? nil : $0 }
        self.init(service: service, directory: directory) { try await push.deliver($0) }
    }

    func start() {
        if loop == nil, !subscribers.isEmpty { loop = Task { await run() } }
    }

    func register(_ input: ActivityRegistration) throws {
        guard (32...512).contains(input.token.count), input.token.allSatisfy(\.isHexDigit) else {
            throw Abort(.badRequest)
        }
        if input.remove {
            subscribers[input.token] = nil
        } else {
            guard subscribers.count < 16 || subscribers[input.token] != nil else { throw Abort(.tooManyRequests) }
            subscribers[input.token] = Subscriber(expires: Date().addingTimeInterval(8 * 3600))
        }
        save()
        start()
    }

    func stop() { loop?.cancel() }

    private func save() {
        guard let file else { return }
        let temporary = file.appendingPathExtension("new")
        try? FileManager.default.removeItem(at: temporary)
        guard let data = try? JSONEncoder().encode(subscribers.mapValues(\.expires)),
              FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, file.path) == 0 else {
            Logger.current.warning("Live Activity registrations could not be saved")
            return
        }
    }

    private func run() async {
        defer { loop = nil }
        while !Task.isCancelled {
            let known = subscribers.count
            subscribers = subscribers.filter { $0.value.expires > Date() }
            if subscribers.count != known { save() }
            if subscribers.isEmpty { return }
            await update()
            try? await Task.sleep(for: interval)
        }
    }

    private func update() async {
        let radio = await service.snapshot()
        guard let broadcast = radio.broadcast else {
            let since = missingSince ?? Date()
            missingSince = since
            if radio.broadcastEnded || -since.timeIntervalSinceNow >= grace { await end() }
            return
        }
        missingSince = nil
        let current = await playlist.current(broadcast)
        // The lookup can take seconds. Leave a change made meanwhile to the next round.
        guard await service.snapshot().broadcast == broadcast else { return }
        for (token, subscriber) in subscribers {
            guard !Task.isCancelled else { return }
            guard current != subscriber.last || subscriber.sent.timeIntervalSinceNow < -180 else { continue }
            await send(ActivityPush(token: token, state: current, ending: false,
                                    urgent: ActivityPush.isUrgent(current, after: subscriber.last)))
        }
    }

    private func end() async {
        for (token, subscriber) in subscribers {
            guard !Task.isCancelled else { return }
            await send(ActivityPush(token: token, state: subscriber.last ?? NowPlaying(station: "Radio", source: "Off"),
                                    ending: true, urgent: true))
        }
    }

    private func send(_ push: ActivityPush) async {
        // It can be removed while another one is sent.
        guard let subscriber = subscribers[push.token], subscriber.retry <= Date() else { return }
        do {
            let status = try await deliver(push)
            if status == 200, !push.ending {
                subscribers[push.token]?.last = push.state
                subscribers[push.token]?.sent = Date()
            } else if status == 200 || status == 400 || status == 410 {
                subscribers[push.token] = nil
                save()
            } else {
                subscribers[push.token]?.retry = Date().addingTimeInterval(30)
            }
        } catch {
            Logger.current.warning("Live Activity delivery failed")
            subscribers[push.token]?.retry = Date().addingTimeInterval(15)
        }
    }
}

/// Sends messages for Live Activities to Apple.
actor ActivityPushService {
    private struct Problem: Decodable { let reason: String }
    private let key: P256.Signing.PrivateKey
    private let keyID: String
    private let teamID: String
    private let host: String
    private var jwt: (issued: Date, token: String)?

    init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let path = environment["APNS_KEY_PATH"], let id = environment["APNS_KEY_ID"],
              let team = environment["APNS_TEAM_ID"] else { return nil }
        guard let pem = try? String(contentsOfFile: path, encoding: .utf8),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else {
            Logger.current.error("Live Activity updates are off because the key at APNS_KEY_PATH is unreadable")
            return nil
        }
        self.key = key
        keyID = id
        teamID = team
        host = environment["APNS_ENVIRONMENT"] == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    }

    private func authorization() throws -> String {
        if let jwt, jwt.issued.timeIntervalSinceNow > -3000 { return jwt.token }
        let now = Date()
        let header = try JSONSerialization.data(withJSONObject: ["alg":"ES256", "kid":keyID]).base64URL
        let claims = try JSONSerialization.data(withJSONObject: ["iss":teamID, "iat":Int(now.timeIntervalSince1970)]).base64URL
        let input = header + "." + claims
        let signature = try key.signature(for: Data(input.utf8)).rawRepresentation.base64URL
        let token = input + "." + signature
        jwt = (now, token)
        return token
    }

    func deliver(_ push: ActivityPush) async throws -> UInt {
        let now = Int(Date().timeIntervalSince1970)
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(push.state))
        var aps: [String: Any] = ["timestamp":now, "event":push.ending ? "end" : "update", "content-state":fields]
        aps[push.ending ? "dismissal-date" : "stale-date"] = push.ending ? now - 1 : now + 600
        var request = HTTPClientRequest(url: "https://\(host)/3/device/\(push.token)")
        request.method = .POST
        request.headers.add(name: "authorization", value: "bearer \(try authorization())")
        request.headers.add(name: "apns-topic", value: "com.novem.DeWaltSound.push-type.liveactivity")
        request.headers.add(name: "apns-push-type", value: "liveactivity")
        request.headers.add(name: "apns-priority", value: push.urgent ? "10" : "5")
        // Apple keeps the message for an iPhone that is offline, but an old song is of no use.
        request.headers.add(name: "apns-expiration", value: String(now + (push.ending ? 8 * 3600 : 600)))
        request.body = .bytes(try JSONSerialization.data(withJSONObject: ["aps":aps]))
        let response = try await HTTPClient.shared.execute(request, timeout: .seconds(8))
        if response.status != .ok {
            let data = try? await response.body.collect(upTo: 4096)
            let problem = data.flatMap { try? JSONDecoder().decode(Problem.self, from: Data($0.readableBytesView)) }
            Logger.current.warning("Apple refused a Live Activity update: HTTP \(response.status.code) \(problem?.reason ?? "")")
        }
        return response.status.code
    }
}
