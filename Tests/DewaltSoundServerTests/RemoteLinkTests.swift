import DeWaltSoundKit
import Foundation
import Testing
import Vapor

@testable import DewaltSoundServer

@Suite("Remote access")
struct RemoteLinkTests {
    private actor Requests {
        var paths: [String] = []
        func add(_ path: String) { paths.append(path) }
    }

    private func withLink(_ body: (RemoteLink, Requests, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requests = Requests()
        let link = try RemoteLink(directory: directory) {
            await requests.add($0.path)
            return .init(status: 200, body: Data("ok".utf8))
        }
        try await body(link, requests, directory)
        await link.stop()
    }

    /// Nothing listens on this port, so the tests stay offline.
    private let relay = URL(string: "https://127.0.0.1:9")!

    private func pair(_ link: RemoteLink) async throws -> RemoteAccess.Key {
        let phone = RemoteAccess.Pairing()
        let answer = try await link.pair(.init(relay: relay, name: "Phone", publicKey: phone.publicKey))
        return try phone.key(with: answer.publicKey, room: answer.room, device: answer.device)
    }

    @Test("A paired phone gets a sealed answer, and a repeated message is refused")
    func answers() async throws {
        try await withLink { link, requests, _ in
            let key = try await pair(link)
            let request = RemoteAccess.Request(path: "radio/volume", body: Data("{}".utf8))
            let message = try key.seal(request)
            let answer = try #require(await link.answer(message))
            #expect(try key.openResponse(answer, to: request.id) == .init(status: 200, body: Data("ok".utf8)))
            #expect(await link.answer(message) == nil)
            #expect(await requests.paths == ["radio/volume"])
        }
    }

    @Test("Old, future and foreign messages are refused")
    func refuses() async throws {
        try await withLink { link, requests, _ in
            let key = try await pair(link)
            for offset in [-61.0, -1, 62] {
                let request = RemoteAccess.Request(time: Date().addingTimeInterval(offset), path: "radio")
                #expect(await link.answer(try key.seal(request)) == nil)
            }
            let stranger = RemoteAccess.Key(rawRepresentation: Data(repeating: 1, count: 32), device: key.device)
            #expect(await link.answer(try stranger.seal(.init(path: "radio"))) == nil)
            #expect(await link.answer(Data()) == nil)
            #expect(await requests.paths.isEmpty)
        }
    }

    @Test("Only radio routes are available remotely")
    func routes() {
        for path in ["health", "radio", "radios", "radio/fm/tune", "radios/discovery/stop"] {
            #expect(RemoteLink.isAllowed(path))
        }
        for path in ["", "mcp", "remote/pair", "radio/../mcp", "radio?x=1", "radio//evil", "radiox", "@host/radio", "radio\n"] {
            #expect(!RemoteLink.isAllowed(path))
        }
    }

    @Test("Paired phones survive a restart until they are removed")
    func persists() async throws {
        try await withLink { link, _, directory in
            let first = try await pair(link)
            let second = try await pair(link)
            let file = directory.appending(path: "remote-access.json").path
            #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)

            let restarted = try RemoteLink(directory: directory) { _ in .init(status: 200, body: Data()) }
            #expect(await restarted.answer(try first.seal(.init(path: "radio"))) != nil)
            #expect(try await restarted.unpair(first.device).devices.map(\.id) == [second.device])
            #expect(await restarted.answer(try first.seal(.init(path: "radio"))) == nil)
            #expect(await restarted.answer(try second.seal(.init(path: "radio"))) != nil)
        }
    }

    @Test("Phones cannot be moved to another relay, and the relay needs HTTPS")
    func relays() async throws {
        try await withLink { link, _, _ in
            _ = try await pair(link)
            for address in ["https://other.example", "http://127.0.0.1:9"] {
                await #expect(throws: Abort.self) {
                    try await link.pair(.init(relay: URL(string: address)!, name: "", publicKey: RemoteAccess.Pairing().publicKey))
                }
            }
        }
    }
}
