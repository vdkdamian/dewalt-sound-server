import struct DeWaltSoundKit.NowPlaying
import Foundation
import Testing

@testable import DewaltSoundServer

@Suite("Volume boost")
struct VolumeBoostTests {
    @Test("Without song information the volume returns after the given time")
    func restoresAfterTime() async throws {
        let radio = BoostRadio()
        let boost = make(radio)
        try await boost.start(volume: 25, restoreAfter: 0.3)
        #expect(await radio.sent == [25])
        try await Task.sleep(for: .milliseconds(100))
        #expect(await radio.sent == [25])
        #expect(await radio.sends([25, 12]))
    }

    @Test("The end of the song goes before the fixed time")
    func restoresAfterSong() async throws {
        let radio = BoostRadio()
        let end = Date().addingTimeInterval(0.4)
        let boost = make(radio) { song($0, "A", start: -60, end: end) }
        try await boost.start(volume: 25, restoreAfter: 0.05)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await radio.sent == [25])
        #expect(await radio.sends([25, 12]))
        #expect(Date() >= end)
    }

    @Test("A newer song or another station ends the boost early")
    func restoresOnChange() async throws {
        let playing = BoostRadio()
        let started = Date()
        let boost = make(playing) {
            Date().timeIntervalSince(started) < 0.2
                ? song($0, "A", start: -60, end: .distantFuture) : song($0, "B", start: 0, end: .distantFuture)
        }
        try await boost.start(volume: 25, restoreAfter: 60)
        #expect(await playing.sends([25, 12]))

        let tuned = BoostRadio()
        let other = make(tuned) { song($0, "A", start: -60, end: .distantFuture) }
        try await other.start(volume: 25, restoreAfter: 60)
        try await Task.sleep(for: .milliseconds(100))
        await tuned.tune(to: 5)
        #expect(await tuned.sends([25, 12]))
    }

    @Test("A second boost returns to the original volume")
    func repeatedBoost() async throws {
        let radio = BoostRadio()
        let boost = make(radio)
        try await boost.start(volume: 20, restoreAfter: 0.2)
        try await boost.start(volume: 28, restoreAfter: 0.4)
        #expect(await radio.sends([20, 28, 12]))
    }

    @Test("A volume chosen by someone else stays")
    func keepsManualVolume() async throws {
        let radio = BoostRadio()
        let boost = make(radio)
        try await boost.start(volume: 25, restoreAfter: 0.2)
        try await Task.sleep(for: .milliseconds(80))
        await radio.turnKnob(to: 18)
        try await Task.sleep(for: .milliseconds(400))
        #expect(await radio.sent == [25])

        try await boost.start(volume: 25, restoreAfter: 0.2)
        await boost.cancel()
        try await Task.sleep(for: .milliseconds(400))
        #expect(await radio.sent == [25, 25])
    }

    @Test("The volume returns once the radio is back")
    func waitsForRadio() async throws {
        let radio = BoostRadio()
        let boost = make(radio)
        try await boost.start(volume: 25, restoreAfter: 0.1)
        await radio.setConnected(false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(await radio.sent == [25])
        await radio.setConnected(true)
        #expect(await radio.sends([25, 12]))
    }

    @Test("A refused boost keeps the earlier one, and a refused restore is tried again")
    func refusedCommands() async throws {
        let radio = BoostRadio()
        let boost = make(radio)
        try await boost.start(volume: 25, restoreAfter: 0.2)
        await radio.setBusy(true)
        await #expect(throws: RadioServiceError.busy) { try await boost.start(volume: 30, restoreAfter: 60) }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await radio.sent == [25])
        await radio.setBusy(false)
        #expect(await radio.sends([25, 12]))
    }

    @Test("Late station feeds do not end the boost")
    func lateFeeds() {
        let now = Date()
        let radio = NowPlaying(station: "Joe", source: "DAB")
        func change(_ old: NowPlaying?, _ new: NowPlaying) -> VolumeBoost.SongChange {
            VolumeBoost.change(from: old, to: new, since: now)
        }
        let old = song(radio, "A", start: -200, end: now)
        #expect(change(nil, old) == .plays)
        #expect(change(old, old) == .none)
        #expect(change(old, radio) == .none)
        #expect(change(old, song(radio, "B", start: -5, end: now)) == .plays)
        #expect(change(old, song(radio, "B", start: 5, end: now)) == .ended)
        #expect(change(nil, song(radio, "B", start: 5, end: now)) == .none)
        #expect(change(old, NowPlaying(station: "Joe", source: "DAB", title: "C")) == .ended)
    }

    private func make(_ radio: BoostRadio, lookup: @escaping VolumeBoost.Lookup = { $0 }) -> VolumeBoost {
        VolumeBoost(service: radio, interval: .milliseconds(10), lookupInterval: 0.03, lookup: lookup)
    }
}

private func song(_ radio: NowPlaying, _ title: String, start: TimeInterval, end: Date) -> NowPlaying {
    NowPlaying(station: radio.station, source: radio.source, title: title, artist: "Band",
               startedAt: Date().addingTimeInterval(start), endsAt: end)
}

private actor BoostRadio: RadioServing {
    private var volume = 12
    private var station = 4
    private var connected = true
    private var busy = false
    private(set) var sent: [Int] = []

    func turnKnob(to volume: Int) { self.volume = volume }
    func tune(to station: Int) { self.station = station }
    func setConnected(_ connected: Bool) { self.connected = connected }
    func setBusy(_ busy: Bool) { self.busy = busy }

    /// Waits up to five seconds for these commands.
    func sends(_ expected: [Int]) async -> Bool {
        for _ in 0..<500 where sent != expected { try? await Task.sleep(for: .milliseconds(10)) }
        return sent == expected
    }

    func setVolume(_ volume: Int) throws {
        if busy { throw RadioServiceError.busy }
        sent.append(volume)
        self.volume = volume
    }

    func snapshot() -> RadioResponse {
        RadioResponse(
            connection: .init(state: connected ? "connected" : "unavailable", message: nil, desiredState: "connected",
                              releaseUntil: nil, bluetoothAvailability: "poweredOn"),
            configuredRadioID: nil, connectedRadio: nil, stateIsLive: connected,
            state: .init(volume: volume, source: "dab", equalizer: nil, batteryLevel: 80, isPoweredOn: true,
                         currentFMStation: nil,
                         currentDABStation: .init(preset: 1, stationIndex: station, frequencyHundredthsMHz: nil,
                                                  name: "Joe", active: true),
                         fmPresets: [], dabPresets: [], dabStations: [],
                         modelIdentifier: nil, firmwareVersionIdentifier: nil),
            lastError: nil
        )
    }

    func start(autoConnect: Bool) {}
    func radios() -> [RadioSummary] { [] }
    func events() -> AsyncStream<RadioEventMessage> { AsyncStream { $0.finish() } }
    func startDiscovery() {}
    func stopDiscovery() {}
    func connect(to radioID: UUID) {}
    func disconnect() {}
    func reconnect() {}
    func release(durationSeconds: Int?) {}
    func submitAuthorizationCode(_ code: String) {}
    func requestCurrentState() {}
    func setPower(_ isOn: Bool) {}
    func setSource(_ source: String) {}
    func setEqualizer(bass: Int, middle: Int, treble: Int) {}
    func tuneFM(to frequencyHundredthsMHz: Int) {}
    func scanFM(upward: Bool) {}
    func scanDAB() {}
    func requestDABStationList() {}
    func selectDABStation(index: UInt8) {}
    func control(_ action: RadioAction) {}
    func shutdown() {}
}
