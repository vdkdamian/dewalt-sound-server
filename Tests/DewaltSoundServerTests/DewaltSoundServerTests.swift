import Foundation
import HTTPTypes
import Testing
import Vapor
import VaporTesting

@testable import DewaltSoundServer

@Suite("DeWalt Sound Server")
struct DewaltSoundServerTests {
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
            let volume = try await client.post("/radio/volume", content: VolumeRequest(volume: 21))
            #expect(volume.status == .ok)
            #expect(await radio.volumes == [21])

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
            #expect(try await client.post("/radio/disconnect").status == .unauthorized)
            let authorized = try await client.post(
                "/radio/disconnect", headers: [.authorization: "Bearer local-secret"]
            )
            #expect(authorized.status == .ok)
        }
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

    @Test("Concurrent commands stay serialized by the shared service")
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
        #expect(await radio.maximumConcurrentCommands == 1)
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

    @Test("Event streams deliver an initial snapshot in order to multiple clients")
    func eventBroadcast() async throws {
        let radio = MockRadioService(snapshot: .connected)
        let first = await radio.events()
        let second = await radio.events()
        var firstIterator = first.makeAsyncIterator()
        var secondIterator = second.makeAsyncIterator()
        #expect(await firstIterator.next()?.type == "radio.snapshot")
        #expect(await secondIterator.next()?.type == "radio.snapshot")

        await radio.emit(type: "radio.volume.changed", volume: 18)
        let firstEvent = await firstIterator.next()
        let secondEvent = await secondIterator.next()
        #expect(firstEvent?.sequence == secondEvent?.sequence)
        #expect(firstEvent?.data.volume == 18)
    }

    @Test("Slow event clients have a bounded newest-value buffer")
    func slowEventClient() async throws {
        let radio = MockRadioService(snapshot: .connected)
        let stream = await radio.events()
        for volume in 0..<100 { await radio.emit(type: "radio.volume.changed", volume: volume) }
        var iterator = stream.makeAsyncIterator()
        let oldestRetained = await iterator.next()
        #expect((oldestRetained?.sequence ?? 0) >= 70)
    }

    @Test("Cancelled event clients are removed")
    func eventClientCancellation() async {
        let radio = MockRadioService(snapshot: .connected)
        let consumer = Task {
            for await _ in await radio.events() {}
        }
        for _ in 0..<100 {
            if await radio.subscriberCount == 1 { break }
            await Task.yield()
        }
        #expect(await radio.subscriberCount == 1)

        consumer.cancel()
        await consumer.value
        for _ in 0..<100 {
            if await radio.subscriberCount == 0 { break }
            await Task.yield()
        }
        #expect(await radio.subscriberCount == 0)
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
    private var value: RadioResponse
    private var continuations: [UUID: AsyncStream<RadioEventMessage>.Continuation] = [:]
    private var nextSequence: UInt64 = 0
    private var commandError: RadioServiceError?
    private var connectionGate: CheckedContinuation<Void, Never>?
    private var connectionAttempted: CheckedContinuation<Void, Never>?
    private var shouldSuspendConnections = false
    private(set) var maximumConcurrentCommands = 0
    private(set) var startCount = 0
    private(set) var shutdownCount = 0
    private(set) var connectCount = 0
    private(set) var reconnectCount = 0
    private(set) var volumes: [Int] = []
    private(set) var sources: [String] = []
    private(set) var releaseRequests: [Int?] = []

    init(snapshot: RadioResponse) { self.value = snapshot }
    var currentSnapshot: RadioResponse { value }
    var subscriberCount: Int { continuations.count }

    func start(autoConnect: Bool) { startCount += 1 }
    func snapshot() -> RadioResponse { value }
    func radios() -> [RadioSummary] { value.connectedRadio.map { [$0] } ?? [] }

    func events() -> AsyncStream<RadioEventMessage> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
            continuations[id] = continuation
            continuation.yield(makeEvent(type: "radio.snapshot", data: .init(radio: value)))
            continuation.onTermination = { [weak self] _ in Task { await self?.remove(id) } }
        }
    }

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
        maximumConcurrentCommands = max(maximumConcurrentCommands, 1)
        volumes.append(volume)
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

    func shutdown() {
        shutdownCount += 1
        for continuation in continuations.values { continuation.finish() }
        continuations.removeAll()
    }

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

    func emit(type: String, volume: Int) {
        let event = makeEvent(type: type, data: .init(volume: volume))
        for continuation in continuations.values { continuation.yield(event) }
    }

    private func makeEvent(type: String, data: RadioEventData) -> RadioEventMessage {
        nextSequence += 1
        return .init(sequence: nextSequence, type: type, data: data)
    }

    private func remove(_ id: UUID) { continuations[id] = nil }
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
