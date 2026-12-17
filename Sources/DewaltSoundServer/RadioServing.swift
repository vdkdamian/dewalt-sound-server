import Foundation

public protocol RadioServing: Sendable {
    func start(autoConnect: Bool) async
    func snapshot() async -> RadioResponse
    func radios() async -> [RadioSummary]
    func events() async -> AsyncStream<RadioEventMessage>
    func startDiscovery() async throws
    func stopDiscovery() async
    func connect(to radioID: UUID) async throws
    func disconnect() async
    func reconnect() async throws
    func release(durationSeconds: Int?) async throws
    func submitAuthorizationCode(_ code: String) async throws
    func requestCurrentState() async throws
    func setVolume(_ volume: Int) async throws
    func setPower(_ isOn: Bool) async throws
    func setSource(_ source: String) async throws
    func setEqualizer(bass: Int, middle: Int, treble: Int) async throws
    func tuneFM(to frequencyHundredthsMHz: Int) async throws
    func scanFM(upward: Bool) async throws
    func scanDAB() async throws
    func requestDABStationList() async throws
    func selectDABStation(index: UInt8) async throws
    func control(_ action: RadioAction) async throws
    func shutdown() async
}

public enum RadioServiceError: Error, LocalizedError, Equatable {
    case released
    case busy
    case noConfiguredRadio
    case invalidSource(String)
    case invalidReleaseDuration
    case shuttingDown

    public var errorDescription: String? {
        switch self {
        case .released: "The server has released the Bluetooth connection. Request reconnection first."
        case .busy: "Another radio operation is in progress."
        case .noConfiguredRadio: "Discover and authorize a radio before requesting reconnection."
        case let .invalidSource(source): "Unsupported radio source: \(source)."
        case .invalidReleaseDuration: "Release duration must be between 1 and 86400 seconds."
        case .shuttingDown: "The radio service is shutting down."
        }
    }
}
