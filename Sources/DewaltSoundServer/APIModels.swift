import Foundation
import Vapor

public struct RadioAction: Content {
    public enum Operation: String, Codable, Sendable {
        case pair, retry, indoor, outdoor, saveFM, toggleDAB, removeDAB, selectFM, selectDAB
    }
    public let operation: Operation
    public let preset: UInt8?
}

public struct HealthResponse: Content, Equatable {
    public let status: String
    public let radioConnected: Bool
}

public struct RadioSummary: Content, Equatable {
    public let id: UUID
    public let name: String
    public let rssi: Int?
    public let selected: Bool
    public let connected: Bool
}

public struct ConnectionResponse: Content, Equatable {
    public let state: String
    public let message: String?
    public let desiredState: String
    public let releaseUntil: Date?
    public let bluetoothAvailability: String
}

public struct EqualizerResponse: Content, Equatable {
    public let bass: Int
    public let middle: Int
    public let treble: Int
    public let preset: String?
}

public struct StationResponse: Content, Equatable {
    public let preset: Int
    public let stationIndex: Int?
    public let frequencyHundredthsMHz: Int?
    public let name: String?
    public let active: Bool?
}

public struct RadioDetailsResponse: Content, Equatable {
    public let volume: Int?
    public let source: String?
    public let equalizer: EqualizerResponse?
    public let batteryLevel: Int?
    public let isPoweredOn: Bool?
    public let currentFMStation: StationResponse?
    public let currentDABStation: StationResponse?
    public let fmPresets: [StationResponse]
    public let dabPresets: [StationResponse]
    public let dabStations: [StationResponse]
    public let modelIdentifier: String?
    public let firmwareVersionIdentifier: String?
}

public struct RadioResponse: Content, Equatable {
    public let connection: ConnectionResponse
    public let configuredRadioID: UUID?
    public let connectedRadio: RadioSummary?
    public let stateIsLive: Bool
    /// When the radio last sent something, in seconds since 1970.
    public var lastUpdated: Int? = nil
    public let state: RadioDetailsResponse
    public let lastError: String?
}

public struct RadioEventData: Content, Equatable {
    public let radio: RadioResponse?
    public let connection: ConnectionResponse?
    public let radios: [RadioSummary]?
    public let volume: Int?
    public let source: String?
    public let equalizer: EqualizerResponse?
    public let error: String?

    public init(
        radio: RadioResponse? = nil,
        connection: ConnectionResponse? = nil,
        radios: [RadioSummary]? = nil,
        volume: Int? = nil,
        source: String? = nil,
        equalizer: EqualizerResponse? = nil,
        error: String? = nil
    ) {
        self.radio = radio
        self.connection = connection
        self.radios = radios
        self.volume = volume
        self.source = source
        self.equalizer = equalizer
        self.error = error
    }
}

public struct RadioEventMessage: Content, Equatable {
    public let sequence: UInt64
    public let type: String
    public let data: RadioEventData
}

public struct CommandResponse: Content, Equatable {
    public let accepted: Bool
    public let radio: RadioResponse
}

public struct ConnectRequest: Content, Equatable { public let radioID: UUID }
public struct AuthorizationRequest: Content, Equatable { public let code: String }
public struct VolumeRequest: Content, Equatable { public let volume: Int }
public struct VolumeBoostRequest: Content, Equatable {
    public let volume: Int
    /// Used when the current song or its length is unknown.
    public let restoreAfterSeconds: Int
}
public struct PowerRequest: Content, Equatable { public let isOn: Bool }
public struct SourceRequest: Content, Equatable { public let source: String }
public struct EqualizerRequest: Content, Equatable {
    public let bass: Int
    public let middle: Int
    public let treble: Int
}
public struct ReleaseRequest: Content, Equatable { public let durationSeconds: Int? }
public struct FMTuneRequest: Content, Equatable { public let frequencyHundredthsMHz: Int }
public struct FMScanRequest: Content, Equatable { public let upward: Bool }
public struct DABStationRequest: Content, Equatable { public let index: UInt8 }
