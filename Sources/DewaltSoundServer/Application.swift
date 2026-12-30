import DeWaltSoundKit
import Foundation
import Logging
import Vapor

public func makeApplication(
    settings: ServerSettings,
    radioService: (any RadioServing)? = nil,
    environment: Environment = .development
) async throws -> Application {
    var serverConfiguration = ServerConfiguration()
    serverConfiguration.address = .hostname(settings.host, port: settings.port)
    // The bridge never serves large request bodies. Keep unread-body draining and ETag storage small.
    serverConfiguration.maxDrainBytes = 8 * 1024
    serverConfiguration.eTagHashCacheCapacity = 8

    let app = try Application(environment, configuration: serverConfiguration)
    app.routes.defaultMaxBodySize = "4kb"
    let service: any RadioServing
    if let radioService {
        service = radioService
    } else {
        service = await RadioService(defaultReleaseTimeoutSeconds: settings.radioReleaseTimeoutSeconds)
    }
    let updates = settings.apiToken == nil ? nil : ActivityUpdates(service: service)
    let boost = VolumeBoost(service: service)
    app.addLifecycleHandler(RadioLifecycleHandler(service: service, autoConnect: settings.radioAutoConnect,
                                                  updates: updates, boost: boost))
    await registerMCP(app, service: service, port: settings.port, apiToken: settings.apiToken)
    registerRoutes(app, service: service, boost: boost, apiToken: settings.apiToken)
    registerRemoteAccess(app, settings: settings)
    app.post("radio", "activity") { request -> String in
        try requireToken(request, configuredToken: settings.apiToken)
        guard let updates else { throw Abort(.serviceUnavailable, reason: settings.apiToken == nil
            ? "Configure API_TOKEN on the server." : "Configure the Apple push key (APNs) on the server.") }
        try await updates.register(request.content.decode(ActivityRegistration.self))
        return "ok"
    }
    app.post("radio", "session") { request -> RadioResponse in
        try requireToken(request, configuredToken: settings.apiToken)
        return await service.snapshot()
    }
    return app
}

private struct RadioLifecycleHandler: LifecycleHandler {
    let service: any RadioServing
    let autoConnect: Bool
    let updates: ActivityUpdates?
    let boost: VolumeBoost

    func didBoot(_ application: Application) async throws {
        await service.start(autoConnect: autoConnect)
        await updates?.start()
        Logger.current.info("Radio service initialized; Bluetooth connection continues in the background")
    }

    func shutdown(_ application: Application) async {
        await updates?.stop()
        await boost.cancel()
        await service.shutdown()
        Logger.current.info("Radio service stopped")
    }
}

private func registerRoutes(_ app: Application, service: any RadioServing, boost: VolumeBoost, apiToken: String?) {
    app.get("health") { _ -> HealthResponse in
        let snapshot = await service.snapshot()
        return HealthResponse(status: "ok", radioConnected: snapshot.connection.state == "connected")
    }

    app.get("radio") { _ -> RadioResponse in await service.snapshot() }
    app.get("radio", "connection") { _ -> ConnectionResponse in await service.snapshot().connection }
    app.get("radios") { _ -> [RadioSummary] in await service.radios() }

    app.post("radios", "discover") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        return try await command(service) { try await service.startDiscovery() }
    }
    app.post("radios", "discovery", "stop") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        await service.stopDiscovery()
        return CommandResponse(accepted: true, radio: await service.snapshot())
    }
    app.post("radio", "connect") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(ConnectRequest.self)
        return try await command(service) { try await service.connect(to: body.radioID) }
    }
    app.post("radio", "disconnect") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        await service.disconnect()
        return CommandResponse(accepted: true, radio: await service.snapshot())
    }
    app.post("radio", "reconnect") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        return try await command(service) { try await service.reconnect() }
    }
    app.post("radio", "release") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await decodeOptionalBody(request, as: ReleaseRequest.self)
        return try await command(service) { try await service.release(durationSeconds: body?.durationSeconds) }
    }
    app.post("radio", "authorization") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(AuthorizationRequest.self)
        return try await command(service) { try await service.submitAuthorizationCode(body.code) }
    }
    app.post("radio", "state", "refresh") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        return try await command(service) { try await service.requestCurrentState() }
    }
    app.post("radio", "control") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let action = try await request.content.decode(RadioAction.self)
        return try await command(service) { try await service.control(action) }
    }
    app.post("radio", "volume") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(VolumeRequest.self)
        guard (0...31).contains(body.volume) else {
            throw Abort(.unprocessableContent, reason: "Volume must be between 0 and 31.")
        }
        return try await command(service) {
            try await service.setVolume(body.volume)
            await boost.cancel()
        }
    }
    app.post("radio", "volume", "boost") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(VolumeBoostRequest.self)
        guard (0...31).contains(body.volume) else {
            throw Abort(.unprocessableContent, reason: "Volume must be between 0 and 31.")
        }
        guard (1...3600).contains(body.restoreAfterSeconds) else {
            throw Abort(.unprocessableContent, reason: "The time to restore the volume must be between 1 and 3600 seconds.")
        }
        return try await command(service) {
            try await boost.start(volume: body.volume, restoreAfter: TimeInterval(body.restoreAfterSeconds))
        }
    }
    app.post("radio", "power") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(PowerRequest.self)
        return try await command(service) { try await service.setPower(body.isOn) }
    }
    app.post("radio", "source") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(SourceRequest.self)
        return try await command(service) { try await service.setSource(body.source) }
    }
    app.post("radio", "equalizer") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(EqualizerRequest.self)
        return try await command(service) {
            try await service.setEqualizer(bass: body.bass, middle: body.middle, treble: body.treble)
        }
    }
    app.post("radio", "fm", "tune") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(FMTuneRequest.self)
        return try await command(service) { try await service.tuneFM(to: body.frequencyHundredthsMHz) }
    }
    app.post("radio", "fm", "scan") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(FMScanRequest.self)
        return try await command(service) { try await service.scanFM(upward: body.upward) }
    }
    app.post("radio", "dab", "scan") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        return try await command(service) { try await service.scanDAB() }
    }
    app.post("radio", "dab", "stations", "refresh") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        return try await command(service) { try await service.requestDABStationList() }
    }
    app.post("radio", "dab", "station") { request -> CommandResponse in
        try requireToken(request, configuredToken: apiToken)
        let body = try await request.content.decode(DABStationRequest.self)
        return try await command(service) { try await service.selectDABStation(index: body.index) }
    }

    // Vapor 5.0.0-beta.4 ships its WebSocket route/upgrader implementation commented out.
    // Keep the documented endpoint explicit instead of pretending an HTTP route is a WebSocket.
    app.get("radio", "events") { request -> String in
        try requireToken(request, configuredToken: apiToken)
        throw Abort(
            .notImplemented,
            reason: "Vapor 5.0.0-beta.4 does not expose a supported WebSocket server API."
        )
    }
}

private func command(
    _ service: any RadioServing,
    operation: () async throws -> Void
) async throws -> CommandResponse {
    do {
        try await operation()
        return CommandResponse(accepted: true, radio: await service.snapshot())
    } catch {
        throw apiAbort(error)
    }
}

func requireToken(_ request: Request, configuredToken: String?) throws {
    guard let configuredToken else { return }
    guard let provided = request.headers.bearerAuthorization?.token,
          constantTimeEqual(provided, configuredToken)
    else {
        throw Abort(.unauthorized, reason: "A valid bearer token is required.")
    }
}

private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
    let left = Array(lhs.utf8)
    let right = Array(rhs.utf8)
        var difference = left.count ^ right.count
    let count = max(left.count, right.count)
    for index in 0..<count {
        difference |= Int((index < left.count ? left[index] : 0) ^ (index < right.count ? right[index] : 0))
    }
    return difference == 0
}

private func decodeOptionalBody<T: Decodable>(_ request: Request, as type: T.Type) async throws -> T? {
    guard let body = try await request.body.collect(), !body.isEmpty else { return nil }
    return try await request.content.decode(type)
}

private func apiAbort(_ error: any Error) -> Abort {
    if let error = error as? RadioServiceError {
        switch error {
        case .released, .busy, .noConfiguredRadio: return Abort(.conflict, reason: error.localizedDescription)
        case .invalidSource, .invalidReleaseDuration:
            return Abort(.unprocessableContent, reason: error.localizedDescription)
        case .shuttingDown: return Abort(.serviceUnavailable, reason: error.localizedDescription)
        }
    }
    if let error = error as? RadioProtocolError {
        return Abort(.unprocessableContent, reason: error.localizedDescription)
    }
    if let error = error as? RadioBluetoothError {
        switch error {
        case .bluetoothUnavailable, .radioUnavailable, .connectionFailed, .writeFailed, .disconnected:
            return Abort(.serviceUnavailable, reason: error.localizedDescription)
        case .authorizationRejected:
            return Abort(.unauthorized, reason: error.localizedDescription)
        case .authorizationCodeNotRequested, .authorizationAlreadyInProgress, .notAuthorized,
             .radioNotReady, .audioParametersUnavailable:
            return Abort(.conflict, reason: error.localizedDescription)
        case .authorizationTimedOut:
            return Abort(.gatewayTimeout, reason: error.localizedDescription)
        case .commandTooLarge:
            return Abort(.contentTooLarge, reason: error.localizedDescription)
        }
    }
    if error is CancellationError {
        return Abort(.serviceUnavailable, reason: "The operation was cancelled.")
    }
    return Abort(.internalServerError, reason: "The radio operation failed.")
}
