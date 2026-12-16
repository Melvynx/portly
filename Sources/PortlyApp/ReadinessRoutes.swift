import Combine
import Foundation
import Network
import PortlyCore

/// `GET /wait` and `POST /ensure`: long-polls that answer once a server is
/// healthy, failed, stopped, or the timeout passed. The main thread only
/// resolves and starts; the wait itself observes the runtime's published state
/// and a timer, so nothing blocks the run loop.
enum ReadinessRoutes {
    static func handles(_ request: HTTPRequest) -> Bool {
        (request.method == "GET" && request.path == "/wait")
            || (request.method == "POST" && request.path == "/ensure")
    }

    /// Called on the API queue.
    static func respond(to request: HTTPRequest, on connection: NWConnection, supervisor: Supervisor, port: Int) {
        let reply: (Int, Payload) -> Void = { status, payload in send(status, payload, on: connection) }
        if let rejection = ControlRequestGuard.validate(
            method: request.method, headers: request.headers, bodyLength: request.body.count, port: port
        ) {
            reply(rejection.status, failure(rejection.message))
            return
        }
        DispatchQueue.main.async {
            if request.path == "/wait" {
                wait(request, supervisor: supervisor, reply: reply)
            } else {
                ensure(request, supervisor: supervisor, reply: reply)
            }
        }
    }

    private static func wait(_ request: HTTPRequest, supervisor: Supervisor, reply: @escaping (Int, Payload) -> Void) {
        let query = request.query["server"] ?? ""
        guard !query.isEmpty else { return reply(400, failure("Missing ?server=")) }
        guard let timeout = timeoutSeconds(request.query["timeout"].flatMap { Int($0) }) else {
            return reply(400, failure(timeoutRangeMessage))
        }
        do {
            guard let runtime = try supervisor.resolveServer(query) else {
                return reply(404, failure("No server matching '\(query)'"))
            }
            ReadinessWaiter.wait(for: runtime, timeoutSeconds: timeout, reused: false) { reply(200, success($0)) }
        } catch {
            reply(400, failure(error.localizedDescription))
        }
    }

    private static func ensure(_ request: HTTPRequest, supervisor: Supervisor, reply: @escaping (Int, Payload) -> Void) {
        let body: PortlyAPI.EnsureRequest
        do {
            body = try request.decode()
        } catch let error as HTTPRequest.DecodeError {
            return reply(400, failure(error.message))
        } catch {
            return reply(400, failure(error.localizedDescription))
        }
        guard !body.path.trimmingCharacters(in: .whitespaces).isEmpty else {
            return reply(400, failure("Missing \"path\""))
        }
        guard let timeout = timeoutSeconds(body.timeout) else {
            return reply(400, failure(timeoutRangeMessage))
        }
        let match: EnsureResolver.Match
        switch EnsureResolver.resolve(path: body.path, server: body.server, in: supervisor.settings) {
        case .success(let hit): match = hit
        case .failure(let error): return reply(404, failure(error.message))
        }
        guard let runtime = supervisor.runtime(for: match.server.id) else {
            return reply(500, failure("\(match.target) has no runtime yet; retry in a moment"))
        }
        if ReadinessWaiter.isReady(runtime) {
            return reply(200, success(ReadinessWaiter.response(for: runtime, reused: true)))
        }
        // starting, restarting or unhealthy: already on its way, just wait.
        if !runtime.isRunning { runtime.start() }
        ReadinessWaiter.wait(for: runtime, timeoutSeconds: timeout, reused: false) { reply(200, success($0)) }
    }

    private static let timeoutRangeMessage =
        "Timeout must be between 0 and \(PortlyAPI.maximumReadinessTimeoutSeconds) seconds"

    private static func timeoutSeconds(_ raw: Int?) -> Int? {
        let value = raw ?? PortlyAPI.defaultReadinessTimeoutSeconds
        return (0...PortlyAPI.maximumReadinessTimeoutSeconds).contains(value) ? value : nil
    }

    // MARK: - Encoding

    /// A reply built on main from value types; encoded off main by `send`.
    enum Payload {
        case success(PortlyAPI.ReadinessResponse)
        case failure(String)

        func encoded() -> Data {
            let encoder = ControlServer.responseEncoder()
            switch self {
            case .success(let value):
                return (try? encoder.encode(PortlyAPI.Envelope(ok: true, data: value))) ?? Data()
            case .failure(let message):
                return (try? encoder.encode(PortlyAPI.Envelope<PortlyAPI.Empty>(ok: false, data: nil, error: message))) ?? Data()
            }
        }
    }

    private static func success(_ value: PortlyAPI.ReadinessResponse) -> Payload { .success(value) }

    private static func failure(_ message: String) -> Payload { .failure(message) }

    private static func send(_ status: Int, _ payload: Payload, on connection: NWConnection) {
        DispatchQueue.global(qos: .userInitiated).async {
            write(status, payload.encoded(), on: connection)
        }
    }

    private static func write(_ status: Int, _ body: Data, on connection: NWConnection) {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
        head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// One pending readiness wait. Main-thread only; kept alive by `live` until it
/// settles or times out.
final class ReadinessWaiter {
    private static var live: [UUID: ReadinessWaiter] = [:]

    private let id = UUID()
    private let runtime: ServerRuntime
    private let reused: Bool
    private let completion: (PortlyAPI.ReadinessResponse) -> Void
    private var subscription: AnyCancellable?
    private var timeoutWork: DispatchWorkItem?

    private init(runtime: ServerRuntime, reused: Bool, completion: @escaping (PortlyAPI.ReadinessResponse) -> Void) {
        self.runtime = runtime
        self.reused = reused
        self.completion = completion
    }

    static func isReady(_ runtime: ServerRuntime) -> Bool {
        runtime.state == .running && runtime.healthy
    }

    /// Healthy, or a state the server will not leave on its own.
    static func isSettled(_ runtime: ServerRuntime) -> Bool {
        isReady(runtime) || runtime.state == .failed || runtime.state == .stopped
    }

    static func wait(
        for runtime: ServerRuntime,
        timeoutSeconds: Int,
        reused: Bool,
        completion: @escaping (PortlyAPI.ReadinessResponse) -> Void
    ) {
        if isSettled(runtime) || timeoutSeconds == 0 {
            completion(response(for: runtime, reused: reused))
            return
        }
        let waiter = ReadinessWaiter(runtime: runtime, reused: reused, completion: completion)
        live[waiter.id] = waiter
        // objectWillChange fires before the new value is stored; hopping to
        // the next main-queue turn reads the settled state.
        waiter.subscription = runtime.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak waiter] _ in waiter?.evaluate() }
        let work = DispatchWorkItem { [weak waiter] in waiter?.finish() }
        waiter.timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: work)
    }

    private func evaluate() {
        if Self.isSettled(runtime) { finish() }
    }

    private func finish() {
        guard Self.live.removeValue(forKey: id) != nil else { return }
        subscription?.cancel()
        subscription = nil
        timeoutWork?.cancel()
        timeoutWork = nil
        completion(Self.response(for: runtime, reused: reused))
    }

    static func response(for runtime: ServerRuntime, reused: Bool) -> PortlyAPI.ReadinessResponse {
        let ready = isReady(runtime)
        let startupMs = runtime.startedAt.map { started in
            Int(((runtime.readyAt ?? Date()).timeIntervalSince(started) * 1000).rounded())
        }
        return PortlyAPI.ReadinessResponse(
            server: "\(runtime.projectName)/\(runtime.config.name)",
            url: runtime.url,
            state: runtime.state,
            ready: ready,
            reused: reused,
            startupMs: startupMs.map { max(0, $0) },
            diagnosis: ready ? nil : runtime.diagnosis,
            logTail: runtime.logTail(PortlyAPI.readinessLogTailLines)
        )
    }
}
