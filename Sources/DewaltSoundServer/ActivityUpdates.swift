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
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// One bounded, in-memory subscription list for the shared radio.
actor ActivityUpdates {
    private struct Subscriber {
        let expires = Date().addingTimeInterval(8 * 3600)
        var last: NowPlaying?
        var sent = Date.distantPast
    }
    private var subscribers: [String: Subscriber] = [:]
    private var loop: Task<Void, Never>?
    private let playlist = Playlist()
    private let service: any RadioServing
    private let key: P256.Signing.PrivateKey
    private let keyID: String
    private let teamID: String
    private let host: String
    private var jwt: (issued: Date, token: String)?

    init?(service: any RadioServing, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let path = environment["APNS_KEY_PATH"], let id = environment["APNS_KEY_ID"],
              let team = environment["APNS_TEAM_ID"],
              let pem = try? String(contentsOfFile: path, encoding: .utf8),
              let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) else { return nil }
        self.service = service
        self.key = key
        keyID = id
        teamID = team
        host = environment["APNS_ENVIRONMENT"] == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
    }

    func register(_ input: ActivityRegistration) throws {
        guard (32...512).contains(input.token.count), input.token.allSatisfy(\.isHexDigit) else {
            throw Abort(.badRequest)
        }
        if input.remove { subscribers[input.token] = nil; return }
        guard subscribers.count < 16 || subscribers[input.token] != nil else { throw Abort(.tooManyRequests) }
        subscribers[input.token] = Subscriber()
        if loop == nil { loop = Task { await run() } }
    }

    func stop() { loop?.cancel(); subscribers.removeAll() }

    private func run() async {
        defer { loop = nil }
        while !Task.isCancelled, !subscribers.isEmpty {
            subscribers = subscribers.filter { $0.value.expires > Date() }
            let broadcast = await service.snapshot().broadcast
            var current: NowPlaying?
            if let broadcast {
                current = await playlist.current(broadcast)
                if await service.snapshot().broadcast != broadcast { continue }
            }
            for (token, sub) in subscribers {
                guard !Task.isCancelled, subscribers[token] != nil else { continue }
                guard current == nil || current != sub.last || sub.sent.timeIntervalSinceNow < -180 else { continue }
                do {
                    let status = try await push(token, content: current ?? sub.last, ending: current == nil)
                    if status == 410 || status == 400 || (status == 200 && current == nil) {
                        subscribers[token] = nil
                    } else if status == 200 {
                        subscribers[token]?.last = current
                        subscribers[token]?.sent = Date()
                    } else { Logger.current.warning("Live Activity delivery returned HTTP \(status)") }
                } catch { Logger.current.warning("Live Activity delivery failed") }
            }
            try? await Task.sleep(for: .seconds(15))
        }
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

    private func push(_ token: String, content: NowPlaying?, ending: Bool) async throws -> UInt {
        let now = Int(Date().timeIntervalSince1970)
        let state = content ?? NowPlaying(station: "Radio", source: "Off")
        let fields = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
        var aps: [String: Any] = ["timestamp":now, "event":ending ? "end" : "update", "content-state":fields]
        aps[ending ? "dismissal-date" : "stale-date"] = ending ? now - 1 : now + 300
        var request = HTTPClientRequest(url: "https://\(host)/3/device/\(token)")
        request.method = .POST
        request.headers.add(name: "authorization", value: "bearer \(try authorization())")
        request.headers.add(name: "apns-topic", value: "com.novem.DeWaltSound.push-type.liveactivity")
        request.headers.add(name: "apns-push-type", value: "liveactivity")
        request.headers.add(name: "apns-priority", value: "5")
        request.headers.add(name: "apns-expiration", value: "0")
        request.body = .bytes(try JSONSerialization.data(withJSONObject: ["aps":aps]))
        let response = try await HTTPClient.shared.execute(request, timeout: .seconds(8))
        return response.status.code
    }
}
