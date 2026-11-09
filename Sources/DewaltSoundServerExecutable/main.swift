import DewaltSoundServer
import Logging
import Vapor

@main
struct DeWaltSoundServerEntryPoint {
    static func main() async throws {
        let settings = try ServerSettings.fromEnvironment()
        LoggingSystem.bootstrap { label in StreamLogHandler.standardOutput(label: label) }
        var logger = Logger(label: "com.novem.dewalt-sound-server")
        logger.logLevel = settings.logLevel

        try await withLogger(logger) { _ in
            let app = try await makeApplication(settings: settings)
            do {
                try await app.start()
            } catch {
                try? await app.shutdown()
                throw error
            }
        }
    }
}
