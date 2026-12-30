import struct DeWaltSoundKit.NowPlaying
import Foundation
import HTTPTypes
import Testing
import Vapor
import VaporTesting

@testable import DewaltSoundServer

@Suite("DeWalt Sound Server")
struct DewaltSoundServerTests {
    @Test("The Pi serves read-only diagnostics via the MCP Swift SDK")
    func mcpTools() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio) { client in
            let headers: HTTPFields = [HTTPField.Name("Host")!: "localhost:8080", .accept: "application/json, text/event-stream"]
            let requests = [
                (#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"check","version":"1"}}}"#, "serverInfo"),
                (#"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#, "connection_history"),
                (#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"radio_status","arguments":{}}}"#, "connected"),
                (#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"connection_history","arguments":{}}}"#, "content"),
                (#"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"set_volume","arguments":{}}}"#, "error")
            ]
            for (json, expected) in requests {
                let response = try await client.post("/mcp", headers: headers, beforeSend: {
                    $0.headers.contentType = .json
                    $0.body = .init(string: json)
                })
                #expect(response.status == .ok)
                var body = response.body
                let data = try await body.collect() ?? Data()
                #expect(String(decoding: data, as: UTF8.self).contains(expected))
            }
            let denied = try await client.post("/mcp", headers: [HTTPField.Name("Host")!: "bad.example", .origin: "https://bad.example"])
            #expect(denied.status.code >= 400)
            #expect(try await client.get("/mcp").status == .methodNotAllowed)
            #expect(await radio.volumes.isEmpty)
        }
    }

    @Test("MCP radio controls need the API token")
    func mcpControls() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio, settings: .init(apiToken: "test-token")) { client in
            func send(_ json: String, token: String?) async throws -> (status: HTTPResponse.Status, text: String) {
                var headers: HTTPFields = [HTTPField.Name("Host")!: "localhost:8080", .accept: "application/json, text/event-stream"]
                if let token { headers[.authorization] = "Bearer " + token }
                let response = try await client.post("/mcp", headers: headers, beforeSend: {
                    $0.headers.contentType = .json
                    $0.body = .init(string: json)
                })
                var body = response.body
                return (response.status, String(decoding: try await body.collect() ?? Data(), as: UTF8.self))
            }
            func call(_ name: String, _ arguments: String, token: String? = "test-token") async throws -> String {
                try await send(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#, token: token).text
            }
            let list = #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#

            let anonymous = try await send(list, token: nil)
            #expect(anonymous.text.contains("radio_status") && !anonymous.text.contains("set_volume"))
            _ = try await call("set_volume", #"{"volume":9}"#, token: nil)
            #expect(try await send(list, token: "wrong").status == .unauthorized)
            #expect(await radio.volumes.isEmpty)

            let authorized = try await send(list, token: "test-token").text
            for name in ["radio_status", "radio_state", "set_volume", "set_source", "select_dab_station", "radio_action", "release_radio"] {
                #expect(authorized.contains("\"\(name)\""))
            }
            #expect(try await call("set_volume", #"{"volume":9}"#).contains("Accepted"))
            #expect(try await call("set_volume", #"{"volume":32}"#).contains("\"isError\":true"))
            #expect(try await call("set_volume", "{}").contains("\"isError\":true"))
            #expect(await radio.volumes == [9])
            _ = try await call("set_power", #"{"isOn":false}"#)
            #expect(await radio.powerRequests == [false])
            _ = try await call("set_source", #"{"source":"dab"}"#)
            #expect(await radio.sources == ["dab"])
            _ = try await call("release_radio", #"{"durationSeconds":60}"#)
            #expect(await radio.releaseRequests == [60])
            #expect(try await call("radio_state", "{}").contains("batteryLevel"))

            await radio.setCommandError(.busy)
            #expect(try await call("scan_dab", "{}").contains("Another radio operation is in progress."))
        }
    }

    @Test("Connection history deduplicates identical samples and bounds memory")
    func boundedHistory() {
        var history = LinkHistory()
        for _ in 0..<50 {
            history.record(.connecting)
            history.record(.connecting)
            history.record(.connected)
        }
        #expect(history.changes.count == 64)
        #expect(history.changes.first?.state == "connecting")
        #expect(history.changes.last?.state == "connected")
    }

    @Test("Health is independent from radio connectivity")
    func healthWithoutRadio() async throws {
        let radio = MockRadioService(snapshot: .disconnected)
        try await withServer(radio) { client in
            let response = try await client.get("/health")
            #expect(response.status == .ok)
            #expect(try await response.content.decode(HealthResponse.self) == .init(status: "ok", radioConnected: false))
        }
    }

    @Test("Radio status reports a connection in progress")
    func radioStatus() async throws {
        let radio = MockRadioService(snapshot: .connecting)
        try await withServer(radio) { client in
            let response = try await client.get("/radio")
            #expect(response.status == .ok)
            let body = try await response.content.decode(RadioResponse.self)
            #expect(body.connection.state == "connecting")
            #expect(body.state.volume == 12)
        }
    }

    @Test("Valid commands are decoded and forwarded")
    func validCommands() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio) { client in
            let action = RadioAction(operation: .indoor, preset: nil)
            #expect(try await client.post("/radio/control", content: action).status == .ok)
            #expect(try await client.post("/radio/activity").status == .serviceUnavailable)
            let volume = try await client.post("/radio/volume", content: VolumeRequest(volume: 21))
            #expect(volume.status == .ok)
            #expect(await radio.volumes == [21])
            let boost = VolumeBoostRequest(volume: 25, restoreAfterSeconds: 120)
            #expect(try await client.post("/radio/volume/boost", content: boost).status == .ok)
            #expect(await radio.volumes == [21, 25])
            let power = try await client.post("/radio/power", content: PowerRequest(isOn: false))
            #expect(power.status == .ok)
            #expect(await radio.powerRequests == [false])

            let source = try await client.post("/radio/source", content: SourceRequest(source: "dab"))
            #expect(source.status == .ok)
            #expect(await radio.sources == ["dab"])
        }
    }

    @Test("Malformed and invalid commands return client errors")
    func invalidCommands() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio) { client in
            let malformed = try await client.post("/radio/volume", beforeSend: {
                $0.headers.contentType = .json
                $0.body = .init(string: #"{"volume":"loud"}"#)
            })
            #expect(malformed.status == .badRequest)

            let invalid = try await client.post("/radio/source", content: SourceRequest(source: "cassette"))
            #expect(invalid.status == .unprocessableContent)
            for boost in [VolumeBoostRequest(volume: 32, restoreAfterSeconds: 120), .init(volume: 25, restoreAfterSeconds: 0)] {
                #expect(try await client.post("/radio/volume/boost", content: boost).status == .unprocessableContent)
            }
            #expect(await radio.volumes.isEmpty)
        }
    }

    @Test("Disconnected radio errors map to conflict")
    func disconnectedCommand() async throws {
        let radio = MockRadioService(snapshot: .disconnected)
        await radio.setCommandError(.released)
        try await withServer(radio) { client in
            let response = try await client.post("/radio/volume", content: VolumeRequest(volume: 10))
            #expect(response.status == .conflict)
        }
    }

    @Test("Optional API token protects controls but not health")
    func authentication() async throws {
        let radio = MockRadioService(snapshot: .connected)
        var settings = ServerSettings()
        settings.apiToken = "local-secret"
        try await withServer(radio, settings: settings) { client in
            #expect(try await client.get("/health").status == .ok)
            for path in ["/radio/session", "/radio/control", "/radio/activity", "/radio/disconnect", "/radio/volume/boost"] {
                #expect(try await client.post(URI(string: path)).status == .unauthorized)
            }
            let session = try await client.post("/radio/session", headers: [.authorization: "Bearer local-secret"])
            #expect(session.status == .ok)
            #expect(try await session.content.decode(RadioResponse.self) == .connected)
            let authorized = try await client.post(
                "/radio/disconnect", headers: [.authorization: "Bearer local-secret"]
            )
            #expect(authorized.status == .ok)
        }
    }

    @Test("Live Activity state carries volume, battery and whether favorites can be stepped")
    func activityState() {
        func radio(presets: Int) -> RadioResponse {
            let base = RadioResponse.connected
            let station = StationResponse(preset: 1, stationIndex: 4, frequencyHundredthsMHz: nil, name: " JOE ", active: true)
            return RadioResponse(
                connection: base.connection, configuredRadioID: nil, connectedRadio: nil, stateIsLive: true,
                state: .init(
                    volume: 12, source: "dab", equalizer: nil, batteryLevel: 80, isPoweredOn: true,
                    currentFMStation: nil, currentDABStation: station, fmPresets: [],
                    dabPresets: Array(repeating: station, count: presets), dabStations: [],
                    modelIdentifier: nil, firmwareVersionIdentifier: nil
                ),
                lastError: nil
            )
        }
        #expect(radio(presets: 2).broadcast
            == NowPlaying(station: "JOE", source: "DAB", volume: 12, battery: 80, canSkip: true))
        #expect(radio(presets: 1).broadcast?.canSkip == false)
    }

    @Test("Release is explicit and reconnect restores intent")
    func releaseAndReconnect() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio) { client in
            let release = try await client.post("/radio/release", content: ReleaseRequest(durationSeconds: nil))
            #expect(release.status == .ok)
            #expect(await radio.releaseRequests.count == 1)
            #expect(await radio.releaseRequests.first! == nil)
            #expect((await radio.currentSnapshot).connection.desiredState == "released")

            let reconnect = try await client.post("/radio/reconnect")
            #expect(reconnect.status == .ok)
            #expect(await radio.reconnectCount == 1)
            #expect((await radio.currentSnapshot).connection.desiredState == "connected")
        }
    }

    @Test("Application lifecycle starts and shuts down the shared radio once")
    func lifecycle() async throws {
        let radio = MockRadioService(snapshot: .disconnected)
        try await withServer(radio) { _ in }
        #expect(await radio.startCount == 1)
        #expect(await radio.shutdownCount == 1)
    }

    @Test("Concurrent HTTP requests forward to the same service")
    func concurrentCommands() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio) { client in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for volume in 0..<20 {
                    group.addTask {
                        let response = try await client.post("/radio/volume", content: VolumeRequest(volume: volume))
                        #expect(response.status == .ok)
                    }
                }
                try await group.waitForAll()
            }
        }
        #expect(await radio.volumes.count == 20)
        #expect(await radio.volumes.sorted() == Array(0..<20))
    }

    @Test("Duplicate simultaneous connections are rejected")
    func duplicateConnections() async throws {
        let radioID = UUID()
        let radio = MockRadioService(snapshot: .disconnected)
        await radio.suspendConnections()
        try await withServer(radio) { client in
            async let first = client.post("/radio/connect", content: ConnectRequest(radioID: radioID))
            await radio.waitForConnectionAttempt()
            let second = try await client.post("/radio/connect", content: ConnectRequest(radioID: radioID))
            #expect(second.status == .conflict)
            await radio.resumeConnections()
            #expect(try await first.status == .ok)
        }
        #expect(await radio.connectCount == 1)
    }

    @MainActor @Test("Event streams deliver an initial snapshot in order to multiple clients")
    func eventBroadcast() async throws {
        let events = RadioEvents()
        let first = events.subscribe(snapshot: .connected)
        let second = events.subscribe(snapshot: .connected)
        var firstIterator = first.makeAsyncIterator()
        var secondIterator = second.makeAsyncIterator()
        #expect(await firstIterator.next()?.type == "radio.snapshot")
        #expect(await secondIterator.next()?.type == "radio.snapshot")

        events.publish(type: "radio.volume.changed", data: .init(volume: 18))
        events.publish(type: "radio.volume.changed", data: .init(volume: 19))
        let firstEvent = await firstIterator.next()
        let secondEvent = await secondIterator.next()
        #expect(firstEvent?.sequence == secondEvent?.sequence)
        #expect(firstEvent?.data.volume == 18)
        #expect(await firstIterator.next()?.data.volume == 19)
        #expect(await secondIterator.next()?.data.volume == 19)
    }

    @MainActor @Test("Slow event clients have a bounded newest-value buffer")
    func slowEventClient() async throws {
        let events = RadioEvents()
        let stream = events.subscribe(snapshot: .connected)
        for volume in 0..<100 {
            events.publish(type: "radio.volume.changed", data: .init(volume: volume))
        }
        var iterator = stream.makeAsyncIterator()
        let oldestRetained = await iterator.next()
        #expect(oldestRetained?.data.volume == 68)
    }

    @MainActor @Test("Cancelled consumers finish and the event hub closes its subscriptions")
    func eventClientCancellation() async {
        let events = RadioEvents()
        let stream = events.subscribe(snapshot: .connected)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let consumer = Task {
            for await message in stream {
                if message.type == "radio.snapshot" { signal.finish() }
            }
        }
        for await _ in started {}
        consumer.cancel()
        await consumer.value
        var existing = events.subscribe(snapshot: .connected).makeAsyncIterator()
        #expect(await existing.next()?.type == "radio.snapshot")
        events.finish()
        #expect(await existing.next() == nil)
        var closed = events.subscribe(snapshot: .connected).makeAsyncIterator()
        #expect(await closed.next() == nil)
    }

    @Test("Vapor beta.4 WebSocket endpoint reports the verified framework limitation")
    func websocketFrameworkLimitation() async throws {
        let radio = MockRadioService(snapshot: .connected)
        try await withServer(radio) { client in
            let response = try await client.get("/radio/events")
            #expect(response.status == .notImplemented)
        }
    }

    @Test("Configuration rejects unsafe values")
    func configurationValidation() throws {
        #expect(throws: ConfigurationError.self) {
            try ServerSettings.fromEnvironment(["PORT": "70000"])
        }
        #expect(throws: ConfigurationError.self) {
            try ServerSettings.fromEnvironment(["RADIO_RELEASE_TIMEOUT": "0"])
        }
    }
}

private func withServer(
    _ radio: MockRadioService,
    settings: ServerSettings = .init(),
    _ body: (any TestClient) async throws -> Void
) async throws {
    let app = try await makeApplication(settings: settings, radioService: radio, environment: .testing)
    do {
        try await app.testing { client in try await body(client) }
    } catch {
        try? await app.shutdown()
        throw error
    }
    try await app.shutdown()
}

private actor MockRadioService: RadioServing {
    func show(_ snapshot: RadioResponse) { value = snapshot }

    private var value: RadioResponse
    private var commandError: RadioServiceError?
    private var connectionGate: CheckedContinuation<Void, Never>?
    private var connectionAttempted: CheckedContinuation<Void, Never>?
    private var shouldSuspendConnections = false
    private(set) var startCount = 0
    private(set) var shutdownCount = 0
    private(set) var connectCount = 0
    private(set) var reconnectCount = 0
    private(set) var volumes: [Int] = []
    private(set) var powerRequests: [Bool] = []
    private(set) var sources: [String] = []
    private(set) var releaseRequests: [Int?] = []

    init(snapshot: RadioResponse) { self.value = snapshot }
    var currentSnapshot: RadioResponse { value }

    func start(autoConnect: Bool) { startCount += 1 }
    func snapshot() -> RadioResponse { value }
    func radios() -> [RadioSummary] { value.connectedRadio.map { [$0] } ?? [] }

    func events() -> AsyncStream<RadioEventMessage> { AsyncStream { $0.finish() } }

    func startDiscovery() throws { try checkError() }
    func stopDiscovery() {}

    func connect(to radioID: UUID) async throws {
        if shouldSuspendConnections, connectionGate != nil { throw RadioServiceError.released }
        try checkError()
        connectCount += 1
        if shouldSuspendConnections {
            connectionAttempted?.resume()
            connectionAttempted = nil
            await withCheckedContinuation { connectionGate = $0 }
        }
        value = .connected
    }

    func disconnect() { value = .disconnected }
    func reconnect() throws { try checkError(); reconnectCount += 1; value = value.withDesiredState("connected") }

    func release(durationSeconds: Int?) throws {
        try checkError()
        releaseRequests.append(durationSeconds)
        value = value.withDesiredState("released")
    }

    func submitAuthorizationCode(_ code: String) throws { try checkError() }
    func requestCurrentState() throws { try checkError() }

    func setVolume(_ volume: Int) throws {
        try checkError()
        volumes.append(volume)
    }

    func setPower(_ isOn: Bool) throws {
        try checkError()
        powerRequests.append(isOn)
    }

    func setSource(_ source: String) throws {
        try checkError()
        guard ["fm", "dab", "am", "auxiliary", "bluetooth", "off"].contains(source) else {
            throw RadioServiceError.invalidSource(source)
        }
        sources.append(source)
    }

    func setEqualizer(bass: Int, middle: Int, treble: Int) throws { try checkError() }
    func tuneFM(to frequencyHundredthsMHz: Int) throws { try checkError() }
    func scanFM(upward: Bool) throws { try checkError() }
    func scanDAB() throws { try checkError() }
    func requestDABStationList() throws { try checkError() }
    func selectDABStation(index: UInt8) throws { try checkError() }

    func control(_ action: RadioAction) throws { try checkError() }
    func shutdown() { shutdownCount += 1 }

    func setCommandError(_ error: RadioServiceError?) { commandError = error }
    func suspendConnections() { shouldSuspendConnections = true }

    func waitForConnectionAttempt() async {
        if connectCount > 0 { return }
        await withCheckedContinuation { connectionAttempted = $0 }
    }

    func resumeConnections() {
        shouldSuspendConnections = false
        connectionGate?.resume()
        connectionGate = nil
    }

    private func checkError() throws { if let commandError { throw commandError } }
}

private extension RadioResponse {
    static let disconnected = make(connection: "disconnected", desired: "disconnected")
    static let connecting = make(connection: "connecting", desired: "connected")
    static let connected = make(connection: "connected", desired: "connected")

    static func make(connection: String, desired: String) -> RadioResponse {
        RadioResponse(
            connection: .init(
                state: connection, message: nil, desiredState: desired,
                releaseUntil: nil, bluetoothAvailability: "poweredOn"
            ),
            configuredRadioID: nil,
            connectedRadio: nil,
            stateIsLive: connection == "connected",
            state: .init(
                volume: 12, source: "fm",
                equalizer: .init(bass: 4, middle: 4, treble: 4, preset: "indoor"),
                batteryLevel: 80, isPoweredOn: true,
                currentFMStation: nil, currentDABStation: nil,
                fmPresets: [], dabPresets: [], dabStations: [],
                modelIdentifier: nil, firmwareVersionIdentifier: nil
            ),
            lastError: nil
        )
    }

    func withDesiredState(_ desired: String) -> RadioResponse {
        RadioResponse(
            connection: .init(
                state: connection.state, message: connection.message, desiredState: desired,
                releaseUntil: connection.releaseUntil, bluetoothAvailability: connection.bluetoothAvailability
            ),
            configuredRadioID: configuredRadioID, connectedRadio: connectedRadio,
            stateIsLive: stateIsLive, state: state, lastError: lastError
        )
    }
}

@Test("Pi Wi-Fi counters distinguish receive and transmit errors")
func wlan0Statistics() {
    let data = WiFiStatus.parse(wireless: "wlan0: 0000 45. -62. -256",
                                devices: "wlan0: 100 50 2 3 0 0 0 0 120 52 4 5 0 0 0 0")
    #expect(data.signalDBm == -62)
    #expect(data.rxErrors == 2 && data.rxDropped == 3)
    #expect(data.txErrors == 4 && data.txDropped == 5)
    #expect(WiFiStatus.parse(wireless: "", devices: "").signalDBm == nil)
}

@Suite("Live Activity updates")
struct ActivityUpdatesTests {
    private actor Outbox {
        private(set) var sent: [ActivityPush] = []
        private var status: UInt = 200
        func deliver(_ push: ActivityPush) -> UInt { sent.append(push); return status }
        func answer(_ status: UInt) { self.status = status }

        func wait(for count: Int) async throws -> [ActivityPush] {
            for _ in 0..<500 where sent.count < count { try await Task.sleep(for: .milliseconds(10)) }
            try #require(sent.count >= count)
            return sent
        }
    }

    private static let token = String(repeating: "ab", count: 32)

    private static func radio(volume: Int = 12, battery: Int = 80, source: String = "fm", isOn: Bool = true,
                              state: String = "connected", desired: String = "connected") -> RadioResponse {
        // A station without a playlist, so the tests need no network.
        let station = StationResponse(preset: 1, stationIndex: nil, frequencyHundredthsMHz: 9000, name: "Test", active: true)
        return RadioResponse(
            connection: .init(state: state, message: nil, desiredState: desired, releaseUntil: nil,
                              bluetoothAvailability: "poweredOn"),
            configuredRadioID: nil, connectedRadio: nil, stateIsLive: state == "connected",
            state: .init(
                volume: volume, source: source, equalizer: nil, batteryLevel: battery, isPoweredOn: isOn,
                currentFMStation: station, currentDABStation: nil, fmPresets: [], dabPresets: [], dabStations: [],
                modelIdentifier: nil, firmwareVersionIdentifier: nil
            ),
            lastError: nil
        )
    }

    private func updates(_ radio: MockRadioService, _ outbox: Outbox, directory: String? = nil,
                         grace: TimeInterval = 120) -> ActivityUpdates {
        ActivityUpdates(service: radio, directory: directory, interval: .milliseconds(20), grace: grace) {
            await outbox.deliver($0)
        }
    }

    @Test("A new volume is urgent, a battery level is not, and nothing is sent twice")
    func changes() async throws {
        let radio = MockRadioService(snapshot: Self.radio())
        let outbox = Outbox()
        let updates = updates(radio, outbox)
        try await updates.register(.init(token: Self.token, remove: false))
        #expect(try await outbox.wait(for: 1)[0].state.volume == 12)
        await radio.show(Self.radio(volume: 14))
        let volume = try await outbox.wait(for: 2)[1]
        #expect(volume.state.volume == 14 && volume.urgent && !volume.ending)
        await radio.show(Self.radio(volume: 14, battery: 79))
        let battery = try await outbox.wait(for: 3)[2]
        #expect(battery.state.battery == 79 && !battery.urgent)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await outbox.sent.count == 3)
        await updates.stop()
    }

    @Test("A dropped connection keeps the activity for a while")
    func droppedConnection() async throws {
        let radio = MockRadioService(snapshot: Self.radio())
        let outbox = Outbox()
        let updates = updates(radio, outbox)
        try await updates.register(.init(token: Self.token, remove: false))
        _ = try await outbox.wait(for: 1)
        await radio.show(Self.radio(state: "connecting"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(await outbox.sent.count == 1)
        await radio.show(Self.radio(volume: 9))
        #expect(try await outbox.wait(for: 2)[1].state.volume == 9)
        await updates.stop()
    }

    @Test("The activity ends when the radio stops or stays away", arguments: [
        (Self.radio(isOn: false), 120.0), (Self.radio(source: "aux"), 120.0),
        (Self.radio(state: "disconnected", desired: "released"), 120.0), (Self.radio(state: "connecting"), 0.1)
    ])
    func ending(_ next: RadioResponse, grace: TimeInterval) async throws {
        let radio = MockRadioService(snapshot: Self.radio())
        let outbox = Outbox()
        let updates = updates(radio, outbox, grace: grace)
        try await updates.register(.init(token: Self.token, remove: false))
        _ = try await outbox.wait(for: 1)
        await radio.show(next)
        #expect(try await outbox.wait(for: 2)[1].ending)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await outbox.sent.count == 2)
    }

    @Test("A registration survives a restart until it is removed")
    func restart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let radio = MockRadioService(snapshot: Self.radio())
        let first = updates(radio, Outbox(), directory: directory.path)
        try await first.register(.init(token: Self.token, remove: false))
        await first.stop()

        let outbox = Outbox()
        let second = updates(radio, outbox, directory: directory.path)
        await second.start()
        #expect(try await outbox.wait(for: 1)[0].token == Self.token)
        try await second.register(.init(token: Self.token, remove: true))
        await second.stop()

        let last = Outbox()
        let third = updates(radio, last, directory: directory.path)
        await third.start()
        try await Task.sleep(for: .milliseconds(200))
        #expect(await last.sent.isEmpty)
    }

    @Test("A refusal by Apple is not repeated every round")
    func refusal() async throws {
        let outbox = Outbox()
        await outbox.answer(403)
        let updates = updates(MockRadioService(snapshot: Self.radio()), outbox)
        try await updates.register(.init(token: Self.token, remove: false))
        _ = try await outbox.wait(for: 1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await outbox.sent.count == 1)
        await updates.stop()
    }
}
