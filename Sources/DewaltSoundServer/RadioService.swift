import DeWaltSoundKit
import Foundation

@MainActor
public final class RadioService: RadioServing {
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
    private var releaseID: UUID?
    private(set) var history = LinkHistory()
    private let radioEvents = RadioEvents()
    private var lastSnapshot: RadioResponse?
    private var eventValues: ControllerValues?
    private var hasStarted = false
    private var isShuttingDown = false
    private var disconnectTask: Task<Void, Never>?
    private var isConnecting = false
    private var commandInProgress = false

    public init(defaultReleaseTimeoutSeconds: Int? = nil) {
        self.defaultReleaseTimeoutSeconds = defaultReleaseTimeoutSeconds
        self.controller = RadioBluetoothController(autoReconnect: false)
    }

    public func start(autoConnect: Bool) async {
        guard !hasStarted, !isShuttingDown else { return }
        hasStarted = true
        desiredState = autoConnect ? .connected : .disconnected
        let stream = controller.events()
        let initial = controllerValues()
        eventValues = initial
        let snapshot = buildSnapshot(initial)
        lastSnapshot = snapshot
        history.record(snapshot)
        controllerEventTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.controllerDidChange(event)
            }
        }
        if autoConnect { controller.requestReconnect() }
    }

    public func snapshot() -> RadioResponse { buildSnapshot() }

    public func radios() -> [RadioSummary] {
        let state = controllerValues()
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

    public func events() -> AsyncStream<RadioEventMessage> {
        radioEvents.subscribe(snapshot: lastSnapshot ?? buildSnapshot())
    }

    public func startDiscovery() async throws {
        try ensureAvailableForWork()
        try controller.startScanning()
    }

    public func stopDiscovery() {
        guard !isShuttingDown, controller.connectionState == .scanning else { return }
        controller.stopScanning()
        if case .connected = desiredState { controller.requestReconnect() }
    }

    public func connect(to radioID: UUID) async throws {
        try ensureAvailableForWork()
        guard !isConnecting, controller.connectedRadio == nil else { throw RadioServiceError.busy }
        guard controller.discoveredRadios.contains(where: { $0.id == radioID }) else {
            throw RadioBluetoothError.radioUnavailable
        }
        isConnecting = true
        defer { isConnecting = false }
        desiredState = .connected
        controllerDidChange()
        try await controller.connect(to: radioID)
    }

    public func disconnect() async {
        guard !isShuttingDown else { return }
        if let disconnectTask { await disconnectTask.value; return }
        if case .released = desiredState { return }
        cancelRelease()
        desiredState = .disconnected
        await disconnectController()
    }

    public func reconnect() async throws {
        try ensureNotShuttingDown()
        guard disconnectTask == nil, !isConnecting else { throw RadioServiceError.busy }
        guard controller.hasConfiguredRadio else { throw RadioServiceError.noConfiguredRadio }
        cancelRelease()
        desiredState = .connected
        controller.requestReconnect()
        controllerDidChange()
    }

    public func release(durationSeconds: Int?) async throws {
        try ensureNotShuttingDown()
        guard disconnectTask == nil else { throw RadioServiceError.busy }
        let seconds = durationSeconds ?? defaultReleaseTimeoutSeconds
        if let seconds, !(1...86_400).contains(seconds) {
            throw RadioServiceError.invalidReleaseDuration
        }
        cancelRelease()
        let id = UUID()
        releaseID = id
        desiredState = .released(nil)
        await disconnectController()
        guard releaseID == id, !isShuttingDown, let seconds else { return }
        let until = Date().addingTimeInterval(TimeInterval(seconds))
        desiredState = .released(until)
        controllerDidChange()
        releaseTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.releaseExpired(id: id)
        }
    }

    public func submitAuthorizationCode(_ code: String) async throws {
        try await performCommand { try await controller.submitAuthorizationCode(code) }
    }

    public func requestCurrentState() async throws {
        try await performCommand { try await controller.requestCurrentState() }
    }

    public func setVolume(_ volume: Int) async throws {
        try await performCommand { try await controller.setVolume(volume) }
    }

    public func setSource(_ source: String) async throws {
        guard let source = Self.source(named: source) else { throw RadioServiceError.invalidSource(source) }
        try await performCommand { try await controller.setSource(source) }
    }

    public func setEqualizer(bass: Int, middle: Int, treble: Int) async throws {
        try await performCommand { try await controller.setEqualizer(bass: bass, middle: middle, treble: treble) }
    }

    public func tuneFM(to frequencyHundredthsMHz: Int) async throws {
        try await performCommand { try await controller.tuneFM(to: frequencyHundredthsMHz) }
    }

    public func scanFM(upward: Bool) async throws {
        try await performCommand { try await controller.scanFM(upward: upward) }
    }

    public func scanDAB() async throws {
        try await performCommand { try await controller.scanDAB() }
    }

    public func requestDABStationList() async throws {
        try await performCommand { try await controller.requestDABStationList() }
    }

    public func selectDABStation(index: UInt8) async throws {
        try await performCommand { try await controller.selectDABStation(index: index) }
    }

    public func setPower(_ isOn: Bool) async throws {
        try await performCommand { try await controller.setPower(isOn) }
    }

    public func control(_ action: RadioAction) async throws {
        try await performCommand {
            switch action.operation {
            case .pair: try await controller.pairWithNewCode()
            case .retry: try await controller.retryAuthorization()
            case .indoor: try await controller.applyEqualizerPreset(.indoor)
            case .outdoor: try await controller.applyEqualizerPreset(.outdoor)
            case .saveFM: try await controller.storeCurrentFMFavorite()
            case .toggleDAB: try await controller.toggleCurrentDABFavorite()
            case .selectFM:
                guard let station = controller.radioState.fmPresets.first(where: { $0.preset == action.preset })
                else { throw RadioBluetoothError.radioUnavailable }
                try await controller.selectFavorite(.fm(station))
            case .selectDAB, .removeDAB:
                guard let station = controller.radioState.dabPresets.first(where: { $0.preset == action.preset })
                else { throw RadioBluetoothError.radioUnavailable }
                if action.operation == .removeDAB { try await controller.removeDABFavorite(station) }
                else { try await controller.selectFavorite(.dab(station)) }
            }
        }
    }

    private func performCommand(_ operation: () async throws -> Void) async throws {
        try ensureAvailableForWork()
        guard !commandInProgress else { throw RadioServiceError.busy }
        commandInProgress = true
        defer { commandInProgress = false }
        try Task.checkCancellation()
        try await operation()
    }

    private func disconnectController() async {
        if let disconnectTask { await disconnectTask.value; return }
        let task = Task { [controller] in await controller.disconnect() }
        disconnectTask = task
        await task.value
        disconnectTask = nil
        controllerDidChange()
    }

    public func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        cancelRelease()
        let eventTask = controllerEventTask
        eventTask?.cancel()
        controllerEventTask = nil
        radioEvents.finish()
        await disconnectController()
        await eventTask?.value
    }

    private func controllerDidChange(_ event: RadioControllerEvent? = nil) {
        guard !isShuttingDown else { return }
        var values = eventValues ?? controllerValues()
        switch event {
        case let .connectionStateChanged(state):
            values.connection = state
            if state == .authorized { values.configuredID = controller.configuredRadioID }
        case let .radioStateChanged(state): values.radioState = state
        case let .radioStateLivenessChanged(isLive): values.stateIsLive = isLive
        case let .bluetoothAvailabilityChanged(availability): values.availability = availability
        case let .connectedRadioChanged(radio): values.connected = radio
        case let .errorChanged(error): values.lastError = error
        case .discoveredRadiosChanged: return
        case nil: break
        }
        eventValues = values
        let current = buildSnapshot(values)
        history.record(current)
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
        if previous.state != current.state || previous.stateIsLive != current.stateIsLive
            || previous.connectedRadio != current.connectedRadio || previous.configuredRadioID != current.configuredRadioID {
            publish(type: "radio.state.changed", data: .init(radio: current))
        }
    }

    private func buildSnapshot(_ captured: ControllerValues? = nil) -> RadioResponse {
        let values = captured ?? controllerValues()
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
                state: Self.connectionName(values.connection, awaitingRadio: values.configuredID != nil && desiredState.description == "connected"),
                message: Self.connectionMessage(values.connection),
                desiredState: desiredState.description,
                releaseUntil: desiredState.releaseUntil,
                bluetoothAvailability: Self.availabilityName(values.availability)
            ),
            configuredRadioID: values.configuredID,
            connectedRadio: connected,
            stateIsLive: values.stateIsLive,
            lastUpdated: controller.radioStateDate.map { Int($0.timeIntervalSince1970) },
            state: details,
            lastError: values.lastError
        )
    }

    private func controllerValues() -> ControllerValues {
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

    private func publish(type: String, data: RadioEventData) {
        radioEvents.publish(type: type, data: data)
    }

    private func cancelRelease() {
        releaseID = nil
        releaseTask?.cancel()
        releaseTask = nil
    }

    private func releaseExpired(id: UUID) {
        guard releaseID == id, !isShuttingDown else { return }
        releaseID = nil
        releaseTask = nil
        desiredState = .connected
        controller.requestReconnect()
        controllerDidChange()
    }

    private func ensureNotShuttingDown() throws {
        if isShuttingDown { throw RadioServiceError.shuttingDown }
    }

    private func ensureAvailableForWork() throws {
        try ensureNotShuttingDown()
        if case .released = desiredState { throw RadioServiceError.released }
        if disconnectTask != nil { throw RadioServiceError.busy }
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

    private static func connectionName(_ state: RadioConnectionState, awaitingRadio: Bool) -> String {
        switch state {
        case .disconnected: awaitingRadio ? "unavailable" : "disconnected"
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
    var availability: BluetoothAvailability
    var connection: RadioConnectionState
    let discovered: [DiscoveredRadio]
    var connected: DiscoveredRadio?
    var configuredID: UUID?
    var radioState: RadioState
    var stateIsLive: Bool
    var lastError: String?
}
