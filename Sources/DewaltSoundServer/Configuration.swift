import Foundation
import Logging
import Vapor

public struct ServerSettings: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var logLevel: Logger.Level
    public var radioAutoConnect: Bool
    public var radioReleaseTimeoutSeconds: Int?
    public var apiToken: String?
    /// Where paired phones are kept. Remote access is unavailable without it.
    public var stateDirectory: String?

    public init(
        host: String = "127.0.0.1",
        port: Int = 8080,
        logLevel: Logger.Level = .info,
        radioAutoConnect: Bool = true,
        radioReleaseTimeoutSeconds: Int? = nil,
        apiToken: String? = nil,
        stateDirectory: String? = nil
    ) {
        self.host = host
        self.port = port
        self.logLevel = logLevel
        self.radioAutoConnect = radioAutoConnect
        self.radioReleaseTimeoutSeconds = radioReleaseTimeoutSeconds
        self.apiToken = apiToken
        self.stateDirectory = stateDirectory
    }

    public static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        let host = environment["HOST"] ?? "127.0.0.1"
        let port = try integer(environment["PORT"], named: "PORT", default: 8080, range: 1...65_535)
        let autoConnect = try boolean(environment["RADIO_AUTO_CONNECT"], named: "RADIO_AUTO_CONNECT", default: true)
        let releaseTimeout: Int?
        if let raw = environment["RADIO_RELEASE_TIMEOUT"], !raw.isEmpty {
            releaseTimeout = try integer(raw, named: "RADIO_RELEASE_TIMEOUT", default: 0, range: 1...86_400)
        } else {
            releaseTimeout = nil
        }
        let token = environment["API_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
        return Self(
            host: host,
            port: port,
            logLevel: try logLevel(environment["LOG_LEVEL"]),
            radioAutoConnect: autoConnect,
            radioReleaseTimeoutSeconds: releaseTimeout,
            apiToken: token,
            stateDirectory: environment["DEWALT_SOUND_KIT_STATE_DIRECTORY"].flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    private static func integer(
        _ raw: String?, named name: String, default defaultValue: Int, range: ClosedRange<Int>
    ) throws -> Int {
        guard let raw else { return defaultValue }
        guard let value = Int(raw), range.contains(value) else {
            throw ConfigurationError.invalid(name, "expected an integer in \(range)")
        }
        return value
    }

    private static func boolean(_ raw: String?, named name: String, default defaultValue: Bool) throws -> Bool {
        guard let raw else { return defaultValue }
        switch raw.lowercased() {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default: throw ConfigurationError.invalid(name, "expected true or false")
        }
    }

    private static func logLevel(_ raw: String?) throws -> Logger.Level {
        guard let raw else { return .info }
        switch raw.lowercased() {
        case "trace": return .trace
        case "debug": return .debug
        case "info": return .info
        case "notice": return .notice
        case "warning", "warn": return .warning
        case "error": return .error
        case "critical": return .critical
        default: throw ConfigurationError.invalid("LOG_LEVEL", "expected trace, debug, info, notice, warning, error, or critical")
        }
    }
}

public enum ConfigurationError: Error, LocalizedError, Equatable {
    case invalid(String, String)

    public var errorDescription: String? {
        switch self {
        case let .invalid(name, reason): "Invalid \(name): \(reason)."
        }
    }
}
