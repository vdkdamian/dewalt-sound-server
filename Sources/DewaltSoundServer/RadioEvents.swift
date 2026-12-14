import Foundation

@MainActor
final class RadioEvents {
    private var subscribers: [UUID: AsyncStream<RadioEventMessage>.Continuation] = [:]
    private var sequence: UInt64 = 0
    private var stopped = false

    func subscribe(snapshot: RadioResponse) -> AsyncStream<RadioEventMessage> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RadioEventMessage>.makeStream(
            bufferingPolicy: .bufferingNewest(32)
        )
        guard !stopped else { continuation.finish(); return stream }
        continuation.yield(makeEvent(type: "radio.snapshot", data: .init(radio: snapshot)))
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        return stream
    }

    func publish(type: String, data: RadioEventData) {
        guard !subscribers.isEmpty else { return }
        let event = makeEvent(type: type, data: data)
        for (id, continuation) in subscribers {
            if case .terminated = continuation.yield(event) {
                subscribers[id] = nil
            }
        }
    }

    func finish() {
        stopped = true
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
    }

    private func makeEvent(type: String, data: RadioEventData) -> RadioEventMessage {
        sequence &+= 1
        return .init(sequence: sequence, type: type, data: data)
    }
}
