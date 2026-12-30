import DeWaltSoundKit
import Foundation
import Logging

/// Sets a volume and returns to the previous one when the current song ends, or after a fixed time
/// when the song or its length is unknown. A volume that someone changes in the meantime stays.
actor VolumeBoost {
    typealias Lookup = @Sendable (NowPlaying) async -> NowPlaying

    private struct Boost {
        let id = UUID()
        let started = Date()
        let volume: Int
        let previous: Int
        let restoreAfter: TimeInterval
    }

    private let service: any RadioServing
    private let lookup: Lookup
    private let interval: Duration
    private let lookupInterval: TimeInterval
    /// The radio reports a new volume shortly after accepting it.
    private let confirmationTime: TimeInterval
    private var active: Boost?
    private var loop: Task<Void, Never>?

    init(service: any RadioServing, interval: Duration = .seconds(2), lookupInterval: TimeInterval = 15,
         confirmationTime: TimeInterval = 10, lookup: Lookup? = nil) {
        let playlist = Playlist()
        self.service = service
        self.interval = interval
        self.lookupInterval = lookupInterval
        self.confirmationTime = confirmationTime
        self.lookup = lookup ?? { await playlist.current($0) }
    }

    func start(volume: Int, restoreAfter: TimeInterval) async throws {
        let current = await service.snapshot().state.volume
        let before = active
        // A second boost still returns to the volume from before the first one.
        let previous = before?.previous ?? current
        active = previous.flatMap { previous in
            previous == volume ? nil : Boost(volume: volume, previous: previous, restoreAfter: restoreAfter)
        }
        let id = active?.id
        do {
            try await service.setVolume(volume)
        } catch {
            if active?.id == id { active = before }
            follow()
            throw error
        }
        follow()
    }

    /// Someone chose another volume, so there is nothing left to restore.
    func cancel() {
        active = nil
        follow()
    }

    private func follow() {
        loop?.cancel()
        loop = active.map { boost in Task { await run(boost) } }
    }

    private func run(_ boost: Boost) async {
        var confirmed = false
        var station: String?
        var song: NowPlaying?
        var deadline = boost.started.addingTimeInterval(boost.restoreAfter)
        var nextLookup = Date.distantPast
        while !Task.isCancelled {
            let radio = await service.snapshot()
            // Without a connection, or while the radio is off, the volume is restored as soon as it is back.
            if radio.stateIsLive, radio.connection.state == "connected", radio.state.isPoweredOn != false {
                if radio.state.volume == boost.volume {
                    confirmed = true
                } else if confirmed || Date().timeIntervalSince(boost.started) > confirmationTime {
                    return finish(boost)
                }
                if let current = radio.state.stationKey {
                    if station == nil { station = current }
                    if current != station {
                        if song != nil { deadline = .distantPast }
                    } else if let broadcast = radio.broadcast, nextLookup <= Date() {
                        nextLookup = Date().addingTimeInterval(lookupInterval)
                        let found = await lookup(broadcast)
                        switch Self.change(from: song, to: found, since: boost.started) {
                        case .none: break
                        case .plays:
                            song = found
                            if let end = found.endsAt { deadline = end }
                        case .ended: deadline = .distantPast
                        }
                    }
                }
                if confirmed, deadline <= Date() {
                    guard !Task.isCancelled, active?.id == boost.id else { return }
                    do {
                        try await service.setVolume(boost.previous)
                        return finish(boost)
                    } catch {
                        // For example another command that is still running. Try again shortly.
                        Logger.current.debug("Restoring the volume failed: \(error)")
                    }
                }
            }
            try? await Task.sleep(for: interval)
        }
    }

    private func finish(_ boost: Boost) {
        if active?.id == boost.id { active = nil }
    }

    enum SongChange { case none, plays, ended }

    /// Station feeds can be a little late, so a song that started before the boost is the boosted one.
    static func change(from song: NowPlaying?, to found: NowPlaying, since boost: Date) -> SongChange {
        // Without a title the feed had no answer. That does not mean that the song has ended.
        guard found.title != nil else { return .none }
        if let song, song.title == found.title, song.artist == found.artist { return .none }
        if let start = found.startedAt { return start <= boost ? .plays : song == nil ? .none : .ended }
        return song == nil ? .plays : .ended
    }
}

private extension RadioDetailsResponse {
    /// Identifies what is on without the name, because an FM station can send its name later.
    var stationKey: String? {
        switch source {
        case "fm": currentFMStation?.frequencyHundredthsMHz.map { "fm \($0)" }
        case "dab": currentDABStation?.stationIndex.map { "dab \($0)" }
        default: source
        }
    }
}
