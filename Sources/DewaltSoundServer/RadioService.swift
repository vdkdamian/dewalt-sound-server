import DeWaltSoundKit
import Foundation

public actor RadioService: RadioServing {
    private enum DesiredState: Sendable {
        case connected
        case disconnected
        case released(Date?)

        var description: String {
            switch self {
            case .connected: "connected"
            case .disconnected: "disconnected"
            case .released: "released"
            }
        }

        var releaseUntil: Date? {
            guard case let .released(until) = self else { return nil }
            return until
        }
    }

    private let controller: RadioBluetoothController
    private let defaultReleaseTimeoutSeconds: Int?
    private var desiredState: DesiredState = .disconnected
    private var controllerEventTask: Task<Void, Never>?
    private var releaseTask: Task<Void, Never>?
    private var subscribers: [UUID: AsyncStream<RadioEventMessage>.Continuation] = [:]
    private var sequence: UInt64 = 0
    private var lastSnapshot: RadioResponse?
    private var isShuttingDown = false

    public init(defaultReleaseTimeoutSeconds: Int? = nil) async {
        self.defaultReleaseTimeoutSeconds = defaultReleaseTimeoutSeconds
        self.controller = await MainActor.run { RadioBluetoothController() }
    }

    public func start(autoConnect: Bool) async {
        guard controllerEventTask == nil, !isShuttingDown else { return }
        desiredState = autoConnect ? .connected : .disconnected
        if !autoConnect { await controller.disconnect() }
        let stream = await controller.events()
        lastSnapshot = await buildSnapshot()
        controllerEventTask = Task { [weak self] in
            for await _ in stream {
                guard !Task.isCancelled else { break }
                await self?.controllerDidChange()
            }
        }
        if autoConnect { await controller.requestReconnect() }
    }

    public func snapshot() async -> RadioResponse { await buildSnapshot() }

    public func radios() async -> [RadioSummary] {
        let state = await controllerValues()
        var radios = state.discovered.map {
            RadioSummary(
                id: $0.id,
                name: $0.name,
                rssi: $0.rssi,
                selected: $0.id == state.configuredID,
                connected: $0.id == state.connected?.id
            )
        }
        if let configuredID = state.configuredID, !radios.contains(where: { $0.id == configuredID }) {
            radios.append(RadioSummary(
                id: configuredID,
                name: "Previously selected radio",
                rssi: nil,
                selected: true,
                connected: configuredID == state.connected?.id
            ))
        }
        return radios
    }

    public func events() async -> AsyncStream<RadioEventMessage> {
        let id = UUID()
        let initial = await buildSnapshot()
        return AsyncStream(bufferingPolicy: .bufferingNewest(32)) { continuation in
            subscribers[id] = continuation
            continuation.yield(nextEvent(type: "radio.snapshot", data: .init(radio: initial)))
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    public func startDiscovery() async throws {
        try ensureAvailableForWork()
        try await controller.startScanning()
    }

    public func stopDiscovery() async { await controller.stopScanning() }

    public func connect(to radioID: UUID) async throws {
        try ensureNotShuttingDown()
        cancelRelease()
        desiredState = .connected
        await controllerDidChange()
        try await controller.connect(to: radioID)
    }

    public func disconnect() async {
        cancelRelease()
        desiredState = .disconnected
        await controller.disconnect()
        await controllerDidChange()
    }

    public func reconnect() async throws {
        try ensureNotShuttingDown()
        cancelRelease()
        desiredState = .connected
        await controller.requestReconnect()
        await controllerDidChange()
    }

    public func release(durationSeconds: Int?) async throws {
        try ensureNotShuttingDown()
        let seconds = durationSeconds ?? defaultReleaseTimeoutSeconds
        if let seconds, !(1...86_400).contains(seconds) {
            throw RadioServiceError.invalidReleaseDuration
        }
        cancelRelease()
        let until = seconds.map { Date().addingTimeInterval(TimeInterval($0)) }
        desiredState = .released(until)
        await controller.disconnect()
        await controllerDidChange()
        guard let seconds else { return }
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            await self?.releaseExpired()
        }
    }

    public func submitAuthorizationCode(_ code: String) async throws {
        try ensureAvailableForWork()
        try await controller.submitAuthorizationCode(code)
    }

    public func requestCurrentState() async throws {
        try ensureAvailableForWork()
        try await controller.requestCurrentState()
    }

    public func setVolume(_ volume: Int) async throws {
        try ensureAvailableForWork()
        try await controller.setVolume(volume)
    }

    public func setSource(_ source: String) async throws {
        try ensureAvailableForWork()
        guard let source = Self.source(named: source) else { throw RadioServiceError.invalidSource(source) }
        try await controller.setSource(source)
    }

    public func setEqualizer(bass: Int, middle: Int, treble: Int) async throws {
        try ensureAvailableForWork()
        try await controller.setEqualizer(bass: bass, middle: middle, treble: treble)
    }

    public func tuneFM(to frequencyHundredthsMHz: Int) async throws {
        try ensureAvailableForWork()
        try await controller.tuneFM(to: frequencyHundredthsMHz)
    }

    public func scanFM(upward: Bool) async throws {
        try ensureAvailableForWork()
        try await controller.scanFM(upward: upward)
    }

    public func scanDAB() async throws {
        try ensureAvailableForWork()
        try await controller.scanDAB()
    }

    public func requestDABStationList() async throws {
        try ensureAvailableForWork()
        try await controller.requestDABStationList()
    }

    public func selectDABStation(index: UInt8) async throws {
        try ensureAvailableForWork()
        try await controller.selectDABStation(index: index)
    }

    public func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        releaseTask?.cancel()
        releaseTask = nil
        controllerEventTask?.cancel()
        controllerEventTask = nil
        await controller.disconnect()
        let activeSubscribers = subscribers.values
        subscribers.removeAll(keepingCapacity: false)
        for continuation in activeSubscribers { continuation.finish() }
    }

    private func controllerDidChange() async {
        let current = await buildSnapshot()
        defer { lastSnapshot = current }
        guard let previous = lastSnapshot else {
            publish(type: "radio.snapshot", data: .init(radio: current))
            return
        }
        if previous.connection != current.connection {
            publish(type: "radio.connection.changed", data: .init(connection: current.connection))
        }
        if previous.state.volume != current.state.volume, let volume = current.state.volume {
            publish(type: "radio.volume.changed", data: .init(volume: volume))
        }
        if previous.state.source != current.state.source, let source = current.state.source {
            publish(type: "radio.source.changed", data: .init(source: source))
        }
        if previous.state.equalizer != current.state.equalizer, let equalizer = current.state.equalizer {
            publish(type: "radio.equalizer.changed", data: .init(equalizer: equalizer))
        }
        if previous.lastError != current.lastError, let error = current.lastError {
            publish(type: "radio.error", data: .init(error: error))
        }
        if previous.state != current.state, previous.state.volume == current.state.volume,
            previous.state.source == current.state.source, previous.state.equalizer == current.state.equalizer {
            publish(type: "radio.state.changed", data: .init(radio: current))
        }
    }

    private func buildSnapshot() async -> RadioResponse {
        let values = await controllerValues()
        let connected = values.connected.map {
            RadioSummary(
                id: $0.id, name: $0.name, rssi: $0.rssi,
                selected: $0.id == values.configuredID, connected: true
            )
        }
        let audio = values.radioState.audioParameters
        let details = RadioDetailsResponse(
            volume: audio.map { Int($0.volume) },
            source: values.radioState.status?.source.map(Self.sourceName),
            equalizer: audio.map {
                EqualizerResponse(
                    bass: Int($0.bass), middle: Int($0.middle), treble: Int($0.treble),
                    preset: values.radioState.equalizerPreset.map(Self.presetName)
                )
            },
            batteryLevel: values.radioState.status.map { Int($0.batteryLevel) },
            isPoweredOn: values.radioState.isPoweredOn,
            currentFMStation: values.radioState.currentFMStation.map(Self.fmStation),
            currentDABStation: values.radioState.currentDABStation.map(Self.dabStation),
            fmPresets: values.radioState.fmPresets.map(Self.fmStation),
            dabPresets: values.radioState.dabPresets.map(Self.dabStation),
            dabStations: values.radioState.dabStations.map(Self.dabStation),
            modelIdentifier: values.radioState.modelIdentifier,
            firmwareVersionIdentifier: values.radioState.firmwareVersionIdentifier
        )
        return RadioResponse(
            connection: ConnectionResponse(
                state: Self.connectionName(values.connection),
                message: Self.connectionMessage(values.connection),
                desiredState: desiredState.description,
                releaseUntil: desiredState.releaseUntil,
                bluetoothAvailability: Self.availabilityName(values.availability)
            ),
            configuredRadioID: values.configuredID,
            connectedRadio: connected,
            stateIsLive: values.stateIsLive,
            state: details,
            lastError: values.lastError
        )
    }

    private func controllerValues() async -> ControllerValues {
        await MainActor.run {
            ControllerValues(
                availability: controller.bluetoothAvailability,
                connection: controller.connectionState,
                discovered: controller.discoveredRadios,
                connected: controller.connectedRadio,
                configuredID: controller.configuredRadioID,
                radioState: controller.radioState,
                stateIsLive: controller.radioStateIsLive,
                lastError: controller.lastError
            )
        }
    }

    private func publish(type: String, data: RadioEventData) {
        let event = nextEvent(type: type, data: data)
        for continuation in subscribers.values { continuation.yield(event) }
    }

    private func nextEvent(type: String, data: RadioEventData) -> RadioEventMessage {
        sequence &+= 1
        return RadioEventMessage(sequence: sequence, type: type, data: data)
    }

    private func removeSubscriber(_ id: UUID) { subscribers[id] = nil }

    private func cancelRelease() {
        releaseTask?.cancel()
        releaseTask = nil
    }

    private func releaseExpired() async {
        guard case .released = desiredState, !isShuttingDown else { return }
        releaseTask = nil
        desiredState = .connected
        await controller.requestReconnect()
        await controllerDidChange()
    }

    private func ensureNotShuttingDown() throws {
        if isShuttingDown { throw RadioServiceError.shuttingDown }
    }

    private func ensureAvailableForWork() throws {
        try ensureNotShuttingDown()
        if case .released = desiredState { throw RadioServiceError.released }
    }

    private static func source(named name: String) -> RadioSource? {
        switch name.lowercased() {
        case "fm": .fm
        case "dab": .dab
        case "am": .am
        case "aux", "auxiliary": .auxiliary
        case "bluetooth": .bluetooth
        case "off": .off
        default: nil
        }
    }

    private static func sourceName(_ source: RadioSource) -> String {
        switch source {
        case .fm: "fm"
        case .dab: "dab"
        case .am: "am"
        case .auxiliary: "auxiliary"
        case .bluetooth: "bluetooth"
        case .off: "off"
        }
    }

    private static func presetName(_ preset: EqualizerPreset) -> String {
        switch preset { case .indoor: "indoor"; case .outdoor: "outdoor" }
    }

    private static func connectionName(_ state: RadioConnectionState) -> String {
        switch state {
        case .disconnected: "disconnected"
        case .scanning: "scanning"
        case .connecting: "connecting"
        case .discoveringServices: "discoveringServices"
        case .discoveringCharacteristics: "discoveringCharacteristics"
        case .enablingIndications: "enablingIndications"
        case .awaitingPairingAcknowledgement: "awaitingPairingAcknowledgement"
        case .authorizationCodeRequired: "authorizationCodeRequired"
        case .authorizing: "authorizing"
        case .authorized: "connected"
        case .disconnecting: "disconnecting"
        case .failed: "failed"
        }
    }

    private static func connectionMessage(_ state: RadioConnectionState) -> String? {
        guard case let .failed(message) = state else { return nil }
        return message
    }

    private static func availabilityName(_ availability: BluetoothAvailability) -> String {
        switch availability {
        case .unknown: "unknown"
        case .resetting: "resetting"
        case .unsupported: "unsupported"
        case .unauthorized: "unauthorized"
        case .poweredOff: "poweredOff"
        case .poweredOn: "poweredOn"
        }
    }

    private static func fmStation(_ station: FMStation) -> StationResponse {
        StationResponse(
            preset: Int(station.preset), stationIndex: nil,
            frequencyHundredthsMHz: station.frequencyHundredthsMHz,
            name: station.name, active: nil
        )
    }

    private static func dabStation(_ station: DABStation) -> StationResponse {
        StationResponse(
            preset: Int(station.preset), stationIndex: Int(station.stationIndex),
            frequencyHundredthsMHz: nil, name: station.name, active: station.isActive
        )
    }
}

private struct ControllerValues: Sendable {
    let availability: BluetoothAvailability
    let connection: RadioConnectionState
    let discovered: [DiscoveredRadio]
    let connected: DiscoveredRadio?
    let configuredID: UUID?
    let radioState: RadioState
    let stateIsLive: Bool
    let lastError: String?
}
