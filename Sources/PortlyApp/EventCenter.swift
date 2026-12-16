import Foundation
import PortlyCore

/// In-memory history of server lifecycle events behind `GET /events`, with
/// long-poll waiters. Main thread only: runtimes emit from the main thread and
/// the control server routes there, so nothing here needs a lock.
final class EventCenter {
    static let shared = EventCenter()

    private(set) var ring = EventRing()
    private var waiters: [UUID: () -> Void] = [:]
    /// Last diagnosis seen per server, so an unchanged one is not re-emitted.
    private var lastDiagnosis: [String: String] = [:]

    init() {}

    func record(serverID: String, server: String, type: PortlyEventType, message: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.record(serverID: serverID, server: server, type: type, message: message) }
            return
        }
        ring.append(server: server, serverID: serverID, type: type, message: message)
        let pending = waiters
        waiters.removeAll()
        pending.values.forEach { $0() }
    }

    /// Emits a `diagnosis` event when a runtime's diagnosis appears or changes.
    func observeDiagnosis(of runtime: ServerRuntime) {
        let diagnosis = runtime.status.diagnosis
        guard diagnosis != lastDiagnosis[runtime.id] else { return }
        lastDiagnosis[runtime.id] = diagnosis
        guard let diagnosis, !diagnosis.isEmpty else { return }
        record(serverID: runtime.id, server: runtime.eventServerName, type: .diagnosis, message: diagnosis)
    }

    /// Answers at once when events newer than `after` exist (or `seconds` is
    /// 0); otherwise holds the reply until one arrives or `seconds` elapse.
    /// Never blocks: the reply is delivered later from the main queue.
    func wait(
        after: Int,
        serverID: String?,
        seconds: Int,
        deliver: @escaping (EventsResponse) -> Void
    ) {
        let immediate = ring.response(after: after, serverID: serverID)
        guard immediate.events.isEmpty, seconds > 0 else {
            deliver(immediate)
            return
        }
        // A cursor from an earlier run would otherwise wait on the wrong numbers.
        let cursor = immediate.nextSeq
        let id = UUID()
        var finished = false
        func finish(_ response: EventsResponse) {
            guard !finished else { return }
            finished = true
            waiters.removeValue(forKey: id)
            deliver(response)
        }
        func arm() {
            waiters[id] = { [weak self] in
                guard let self, !finished else { return }
                let response = self.ring.response(after: cursor, serverID: serverID)
                if response.events.isEmpty { arm() } else { finish(response) }
            }
        }
        arm()
        let limit = min(seconds, EventRing.maximumWaitSeconds)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(limit)) { [weak self] in
            guard let self else { return }
            finish(self.ring.response(after: cursor, serverID: serverID))
        }
    }
}
