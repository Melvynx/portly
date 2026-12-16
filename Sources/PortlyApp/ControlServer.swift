import AppKit
import Foundation
import Network
import PortlyCore

/// Tiny HTTP/1.1 server bound to 127.0.0.1 only. This is the surface an agent
/// drives through the `portly` CLI.
final class ControlServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "dev.portly.api")
    private let supervisor: Supervisor
    private(set) var port: Int

    init(supervisor: Supervisor, port: Int) {
        self.supervisor = supervisor
        self.port = port
    }

    func start() {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Loopback only: this API can start processes, it must never be remote.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

        do {
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    NSLog("[portly] control API failed: \(error)")
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("[portly] could not bind control API on \(port): \(error)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }

            if let request = HTTPRequest(buffer) {
                self.respond(to: request, on: connection)
                return
            }
            if error != nil || isComplete {
                connection.cancel()
                return
            }
            self.receive(connection, buffer: buffer)
        }
    }

    private func respond(to request: HTTPRequest, on connection: NWConnection) {
        if request.method == "GET", request.path == "/events" {
            respondToEvents(request, on: connection)
            return
        }
        if request.method == "GET", request.path == "/doctor" {
            respondToDoctor(request, on: connection)
            return
        }
        // Long-polls: they answer later, without holding the main thread.
        if ReadinessRoutes.handles(request) {
            ReadinessRoutes.respond(to: request, on: connection, supervisor: supervisor, port: port)
            return
        }
        // Reads route on a worker that hops to main only for snapshots, so
        // encoding never runs on main; mutations route on main.
        let read = request.method == "GET"
        let worker = read ? DispatchQueue.global(qos: .userInitiated) : DispatchQueue.main
        worker.async {
            let (status, body): (Int, Data)
            if let rejection = ControlRequestGuard.validate(
                method: request.method,
                headers: request.headers,
                bodyLength: request.body.count,
                port: self.port
            ) {
                (status, body) = (rejection.status, (try? self.fail(rejection.message)) ?? Data())
            } else if read {
                (status, body) = self.routeRead(request)
            } else {
                (status, body) = self.routeCheckingConfigSave(request)
            }
            var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
            head += "Content-Type: application/json\r\n"
            head += "Content-Length: \(body.count)\r\n"
            head += "Connection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// `GET /doctor`: snapshots state on the main thread, then runs lsof and the
    /// login shell off it, so a slow probe never freezes the app.
    private func respondToDoctor(_ request: HTTPRequest, on connection: NWConnection) {
        func send(_ status: Int, _ body: Data) {
            var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
            head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
        }
        if let rejection = ControlRequestGuard.validate(
            method: request.method, headers: request.headers, bodyLength: request.body.count, port: port
        ) {
            send(rejection.status, (try? fail(rejection.message)) ?? Data())
            return
        }
        DispatchQueue.main.async {
            let snapshot = Doctor.snapshot(of: self.supervisor)
            DispatchQueue.global(qos: .userInitiated).async {
                let report = Doctor.run(config: snapshot.config, facts: Doctor.gatherFacts(snapshot))
                send(200, (try? self.ok(report)) ?? Data())
            }
        }
    }

    /// `GET /events?after=&server=&wait=`: a long-poll. The reply is held in
    /// EventCenter without blocking the main thread or this connection queue,
    /// so other requests keep being served while it waits.
    private func respondToEvents(_ request: HTTPRequest, on connection: NWConnection) {
        func send(_ status: Int, _ body: Data) {
            var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\n"
            head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(head.utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in connection.cancel() })
        }
        if let rejection = ControlRequestGuard.validate(
            method: request.method, headers: request.headers, bodyLength: request.body.count, port: port
        ) {
            send(rejection.status, (try? fail(rejection.message)) ?? Data())
            return
        }
        DispatchQueue.main.async {
            let after = Int(request.query["after"] ?? "") ?? 0
            let wait = max(0, min(Int(request.query["wait"] ?? "") ?? 0, EventRing.maximumWaitSeconds))
            var serverID: String?
            if let query = request.query["server"], !query.isEmpty {
                do {
                    guard let runtime = try self.supervisor.resolveServer(query) else {
                        send(404, (try? self.fail("No server matching '\(query)'")) ?? Data())
                        return
                    }
                    serverID = runtime.id
                } catch {
                    send(400, (try? self.fail(error.localizedDescription)) ?? Data())
                    return
                }
            }
            EventCenter.shared.wait(after: after, serverID: serverID, seconds: wait) { response in
                // Delivered on main; up to a full ring of events is encoded off it.
                DispatchQueue.global(qos: .userInitiated).async {
                    send(200, (try? self.ok(response)) ?? Data())
                }
            }
        }
    }

    struct QueryError: Error { let message: String }

    /// `GET /status` filters: path (here), project, problems, server.
    private func statusFilter(_ query: [String: String]) throws -> Result<StatusFilter, QueryError> {
        var filter = StatusFilter()
        if let path = query["path"], !path.isEmpty { filter.path = path }
        if let name = query["project"], !name.isEmpty {
            guard let project = supervisor.resolveProject(name) else {
                return .failure(QueryError(message: "No project matching '\(name)'"))
            }
            filter.projectID = project.id
        }
        if let name = query["server"], !name.isEmpty {
            guard let runtime = try supervisor.resolveServer(name) else {
                return .failure(QueryError(message: "No server matching '\(name)'"))
            }
            filter.serverID = runtime.id
        }
        filter.problems = Self.flag(query["problems"])
        return .success(filter)
    }

    static func flag(_ raw: String?) -> Bool {
        guard let raw = raw?.lowercased() else { return false }
        return ["1", "true", "yes", ""].contains(raw)
    }

    /// `GET /logs` parameters. `tail` is the pre-0.x name of `lines`.
    static func logQuery(_ query: [String: String]) -> Result<LogQuery, QueryError> {
        var result = LogQuery()
        if let raw = query["after"], !raw.isEmpty {
            guard let after = Int(raw), after >= 0 else { return .failure(QueryError(message: "Bad after '\(raw)'")) }
            result.after = after
            result.lines = LogQuery.maximumLines
        }
        if let raw = query["lines"] ?? query["tail"], !raw.isEmpty {
            guard let lines = Int(raw), lines > 0 else { return .failure(QueryError(message: "Bad lines '\(raw)'")) }
            result.lines = lines
        }
        if let raw = query["since"], !raw.isEmpty {
            guard let seconds = Double(raw) else {
                return .failure(QueryError(message: "Bad since '\(raw)': expected unix seconds"))
            }
            result.since = Date(timeIntervalSince1970: seconds)
        }
        result.sinceRestart = query["sinceRestart"].map { flag($0) } ?? false
        result.errors = query["errors"].map { flag($0) } ?? false
        if let grep = query["grep"], !grep.isEmpty { result.grep = grep }
        return .success(result)
    }

    // MARK: - Routing

    /// Routes on the main queue, then turns any config save that failed during
    /// the request into an error, so the API never answers ok for an unsaved change.
    private func routeCheckingConfigSave(_ request: HTTPRequest) -> (Int, Data) {
        supervisor.clearConfigSaveError()
        let result = route(request)
        guard let error = supervisor.configSaveError else { return result }
        supervisor.clearConfigSaveError()
        return (500, (try? fail("Config was not saved: \(error.localizedDescription)")) ?? Data())
    }

    /// Read mutable supervisor state on main. Only immutable snapshots and
    /// LogStore's synchronized tail cross onto the request worker.
    func routeRead(_ request: HTTPRequest) -> (Int, Data) {
        do {
            switch (request.method, request.path) {
            case ("GET", "/ping"):
                return (200, try ok(["pong": portlyVersion]))

            case ("GET", "/status"):
                // Names resolve against live state on main; filtering (which
                // stats directories for `problems`) and encoding run here.
                let snapshot = try DispatchQueue.main.sync {
                    try statusFilter(request.query).map { ($0, supervisor.status) }
                }
                switch snapshot {
                case .success(let (filter, status)): return (200, try ok(filter.apply(to: status)))
                case .failure(let error): return (404, try fail(error.message))
                }

            case ("GET", "/config"):
                return (200, try ok(DispatchQueue.main.sync { supervisor.settings }))

            case ("GET", "/logs"):
                let query = request.query["server"] ?? ""
                let target = try DispatchQueue.main.sync {
                    try supervisor.resolveServer(query).map { ($0.config.name, $0) }
                }
                guard let (name, runtime) = target else {
                    return (404, try fail("No server matching '\(query)'"))
                }
                let logQuery: LogQuery
                switch Self.logQuery(request.query) {
                case .success(let parsed): logQuery = parsed
                case .failure(let error): return (400, try fail(error.message))
                }
                // LogStore is synchronized on its own queue: no main hop.
                let result = runtime.logQuery(logQuery)
                return (200, try ok(PortlyAPI.LogsResponse(
                    server: name,
                    lines: result.entries.map(\.text),
                    entries: result.entries,
                    nextSeq: result.nextSeq
                )))

            case ("GET", "/temporary/status"):
                let id = request.query["id"] ?? ""
                let job = DispatchQueue.main.sync {
                    supervisor.temporaryRuntimeIDs.contains(id) ? supervisor.runtime(for: id)?.temporaryJobStatus : nil
                }
                guard let job else {
                    return (404, try fail("No temporary job matching '\(id)'"))
                }
                return (200, try ok(job))

            case ("GET", "/ports"):
                guard let raw = request.query["port"], let port = Int(raw) else {
                    return (400, try fail("Missing ?port="))
                }
                return (200, try ok(PortlyAPI.PortQueryResponse(port: port, occupant: supervisor.occupant(of: port))))

            default:
                // Routes that have no background implementation still run on main.
                return DispatchQueue.main.sync { routeCheckingConfigSave(request) }
            }
        } catch let error as AmbiguousServerError {
            return (400, (try? fail(error.localizedDescription)) ?? Data())
        } catch {
            return (500, (try? fail(error.localizedDescription)) ?? Data())
        }
    }

    private func route(_ request: HTTPRequest) -> (Int, Data) {
        do {
            switch (request.method, request.path) {
            case ("POST", "/start"), ("POST", "/stop"), ("POST", "/restart"):
                let body: PortlyAPI.TargetRequest = try request.decode()
                return (200, try ok(try act(request.path, body)))

            case ("POST", "/projects/add"):
                let body: PortlyAPI.AddProjectRequest = try request.decode()
                let root = NSString(string: body.root).expandingTildeInPath
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir), isDir.boolValue else {
                    return (400, try fail("Directory does not exist: \(root)"))
                }
                if supervisor.resolveProject(body.name) != nil {
                    return (400, try fail("A project named '\(body.name)' already exists"))
                }
                let memoryLimitMode = body.memoryLimitMode ?? .inherit
                if memoryLimitMode == .custom, !validMemoryLimit(body.memoryLimitBytes) {
                    return (400, try fail("Custom memory limit must be between 128 MB and 1 TB"))
                }
                let project = supervisor.addProject(
                    name: body.name,
                    root: root,
                    icon: body.icon,
                    color: body.color,
                    memoryLimitMode: memoryLimitMode,
                    memoryLimitBytes: body.memoryLimitBytes
                )
                return (200, try ok(project))

            case ("POST", "/projects/remove"):
                let body: PortlyAPI.RemoveRequest = try request.decode()
                guard let query = body.project, let project = supervisor.resolveProject(query) else {
                    return (404, try fail("No project matching '\(body.project ?? "")'"))
                }
                supervisor.removeProject(id: project.id)
                return (200, try ok(PortlyAPI.ActionResponse(affected: [project.id], message: "Removed project \(project.name)")))

            case ("POST", "/servers/add"):
                let body: PortlyAPI.AddServerRequest = try request.decode()
                guard let project = supervisor.resolveProject(body.project) else {
                    return (404, try fail("No project matching '\(body.project)'"))
                }
                if project.servers.contains(where: { $0.name.caseInsensitiveCompare(body.name) == .orderedSame }) {
                    return (400, try fail("\(project.name) already has a server named '\(body.name)'"))
                }
                if let message = PortValidation.error(for: body.port) {
                    return (400, try fail(message))
                }
                if let port = body.port, let conflict = supervisor.server(configuredOn: port) {
                    let next = supervisor.nextAvailablePort(startingAt: 3000)
                    return (400, try fail(
                        "Port \(port) is already configured for \(conflict.project.name)/\(conflict.server.name). Try \(next)."
                    ))
                }
                guard validActions(body.actions ?? []) else {
                    return (400, try fail("Actions need unique non-empty names and non-empty commands"))
                }
                if let seconds = body.idleTimeoutSeconds, !validIdleTimeout(seconds) {
                    return (400, try fail(idleTimeoutRangeMessage))
                }
                let server = ServerConfig(
                    name: body.name,
                    command: body.command,
                    port: body.port,
                    hostname: body.hostname,
                    directory: body.directory,
                    env: body.env ?? [:],
                    healthURL: body.healthURL,
                    healthStatus: body.healthStatus,
                    autoRestart: body.autoRestart ?? true,
                    actions: body.actions ?? [],
                    idleTimeoutSeconds: body.idleTimeoutSeconds
                )
                if let error = supervisor.hostnameError(server) {
                    return (400, try fail(error))
                }
                supervisor.addServer(projectID: project.id, server: server)
                if body.start == true { supervisor.start(serverID: server.id) }
                return (200, try ok(server))

            case ("POST", "/temporary/run"):
                let body: PortlyAPI.RunTemporaryRequest = try request.decode()
                let name = body.name.trimmingCharacters(in: .whitespacesAndNewlines)
                let command = body.command.trimmingCharacters(in: .whitespacesAndNewlines)
                let directory = NSString(string: body.directory).expandingTildeInPath
                let timeoutSeconds = body.timeoutSeconds ?? TemporaryTimeout.defaultSeconds
                guard !name.isEmpty else { return (400, try fail("Temporary process name cannot be empty")) }
                guard !command.isEmpty else { return (400, try fail("Temporary command cannot be empty")) }
                guard (1...TemporaryTimeout.maximumSeconds).contains(timeoutSeconds) else {
                    return (400, try fail("Timeout must be between 1 second and 7 days"))
                }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                    return (400, try fail("Directory does not exist: \(directory)"))
                }
                if let message = PortValidation.error(for: body.port) {
                    return (400, try fail(message))
                }
                if let port = body.port {
                    if let conflict = supervisor.server(configuredOn: port) {
                        let next = supervisor.nextAvailablePort(startingAt: port + 1)
                        return (400, try fail(
                            "Port \(port) is configured for \(conflict.project.name)/\(conflict.server.name). Try \(next)."
                        ))
                    }
                    if let occupant = supervisor.occupant(of: port) {
                        return (400, try fail(
                            "Port \(port) is already used by \(occupant.command) (pid \(occupant.pid))"
                        ))
                    }
                }
                let runtime = supervisor.runTemporary(
                    name: name,
                    command: command,
                    directory: directory,
                    port: body.port,
                    env: body.env ?? [:],
                    healthURL: body.healthURL,
                    healthStatus: body.healthStatus,
                    timeoutSeconds: timeoutSeconds
                )
                guard let job = runtime.temporaryJobStatus else {
                    return (500, try fail("Temporary job metadata was not created"))
                }
                return (200, try ok(job))

            case ("POST", "/actions/run"):
                let body: PortlyAPI.RunServerActionRequest = try request.decode()
                guard let runtime = try supervisor.resolveServer(body.server),
                      !supervisor.temporaryRuntimeIDs.contains(runtime.id) else {
                    return (404, try fail("No configured server matching '\(body.server)'"))
                }
                guard let action = runtime.config.actions.first(where: {
                    $0.name.caseInsensitiveCompare(body.action) == .orderedSame
                }) else {
                    return (404, try fail("No action named '\(body.action)' on \(runtime.projectName)/\(runtime.config.name)"))
                }
                let timeoutSeconds = body.timeoutSeconds ?? TemporaryTimeout.defaultSeconds
                guard (1...TemporaryTimeout.maximumSeconds).contains(timeoutSeconds) else {
                    return (400, try fail("Timeout must be between 1 second and 7 days"))
                }
                let actionRuntime = supervisor.runAction(action, for: runtime, timeoutSeconds: timeoutSeconds)
                guard let job = actionRuntime.temporaryJobStatus else {
                    return (500, try fail("Action job metadata was not created"))
                }
                return (200, try ok(job))

            case ("POST", "/memory-limit"):
                let body: PortlyAPI.UpdateMemoryLimitRequest = try request.decode()
                if let query = body.project {
                    guard let project = supervisor.resolveProject(query) else {
                        return (404, try fail("No project matching '\(query)'"))
                    }
                    if body.mode == .custom, !validMemoryLimit(body.bytes) {
                        return (400, try fail("Custom memory limit must be between 128 MB and 1 TB"))
                    }
                    supervisor.updateProjectMemoryLimit(
                        projectID: project.id,
                        mode: body.mode,
                        bytes: body.bytes
                    )
                    let value = body.mode == .custom
                        ? MemorySize.display(body.bytes!)
                        : body.mode.rawValue
                    return (200, try ok(PortlyAPI.ActionResponse(
                        affected: [project.id],
                        message: "Memory limit for \(project.name): \(value)"
                    )))
                }

                guard body.mode != .inherit else {
                    return (400, try fail("The global memory limit can be a size or off, not inherit"))
                }
                if body.mode == .custom, !validMemoryLimit(body.bytes) {
                    return (400, try fail("Global memory limit must be between 128 MB and 1 TB"))
                }
                supervisor.updateGlobalMemoryLimit(body.mode == .custom ? body.bytes : nil)
                let value = body.mode == .custom ? MemorySize.display(body.bytes!) : "off"
                return (200, try ok(PortlyAPI.ActionResponse(
                    affected: [],
                    message: "Global project memory limit: \(value)"
                )))

            case ("POST", "/idle-timeout"):
                let body: PortlyAPI.UpdateIdleTimeoutRequest = try request.decode()
                if let seconds = body.seconds, !validIdleTimeout(seconds) {
                    return (400, try fail(idleTimeoutRangeMessage))
                }
                let value = body.seconds.map { $0 == 0 ? "off" : IdleTimeout.describe($0) }
                if let query = body.server {
                    guard let runtime = try supervisor.resolveServer(query),
                          !supervisor.temporaryRuntimeIDs.contains(runtime.id) else {
                        return (404, try fail("No configured server matching '\(query)'"))
                    }
                    supervisor.updateServerIdleTimeout(serverID: runtime.id, seconds: body.seconds)
                    return (200, try ok(PortlyAPI.ActionResponse(
                        affected: [runtime.id],
                        message: "Idle timeout for \(runtime.projectName)/\(runtime.config.name): \(value ?? "inherit")"
                    )))
                }
                guard body.seconds != nil else {
                    return (400, try fail("The global idle timeout can be a duration or off, not inherit"))
                }
                supervisor.updateGlobalIdleTimeout(body.seconds)
                return (200, try ok(PortlyAPI.ActionResponse(
                    affected: [],
                    message: "Global idle timeout: \(value ?? "off")"
                )))

            case ("POST", "/servers/update"):
                let body: PortlyAPI.UpdateServerRequest = try request.decode()
                guard let runtime = try supervisor.resolveServer(body.server) else {
                    return (404, try fail("No server matching '\(body.server)'"))
                }
                var config = runtime.config
                if let v = body.name { config.name = v }
                if let v = body.command { config.command = v }
                if let v = body.port { config.port = v }
                if let v = body.hostname {
                    guard !runtime.isTemporaryJob else {
                        return (400, try fail("Local URLs require a persistent server"))
                    }
                    config.hostname = v.isEmpty ? nil : LocalHostname.normalize(v)
                }
                if let error = supervisor.hostnameError(config) {
                    return (400, try fail(error))
                }
                if let v = body.directory { config.directory = v }
                if let v = body.env { config.env = v }
                if let v = body.healthURL { config.healthURL = v }
                if let v = body.healthStatus { config.healthStatus = v }
                if let v = body.autoRestart { config.autoRestart = v }
                if let v = body.actions { config.actions = v }
                guard validActions(config.actions) else {
                    return (400, try fail("Actions need unique non-empty names and non-empty commands"))
                }
                if let message = PortValidation.error(for: config.port) {
                    return (400, try fail(message))
                }
                if let port = config.port, let conflict = supervisor.server(configuredOn: port, excluding: config.id) {
                    let next = supervisor.nextAvailablePort(startingAt: 3000, excluding: config.id)
                    return (400, try fail(
                        "Port \(port) is already configured for \(conflict.project.name)/\(conflict.server.name). Try \(next)."
                    ))
                }
                supervisor.updateServer(config)
                return (200, try ok(config))

            case ("POST", "/servers/remove"):
                let body: PortlyAPI.RemoveRequest = try request.decode()
                guard let query = body.server, let runtime = try supervisor.resolveServer(query) else {
                    return (404, try fail("No server matching '\(body.server ?? "")'"))
                }
                let name = runtime.config.name
                supervisor.removeServer(id: runtime.id)
                return (200, try ok(PortlyAPI.ActionResponse(affected: [runtime.id], message: "Removed server \(name)")))

            case ("POST", "/servers/take-over"):
                let body: PortlyAPI.TakeOverRequest = try request.decode()
                guard let runtime = try supervisor.resolveServer(body.server) else {
                    return (404, try fail("No server matching '\(body.server)'"))
                }
                guard runtime.takeOverPort() else {
                    return (400, try fail("The configured port is free, already managed, or could not be stopped"))
                }
                return (200, try ok(PortlyAPI.ActionResponse(
                    affected: [runtime.id],
                    message: "Moving port \(runtime.config.port.map(String.init) ?? "") to Portly"
                )))

            case ("POST", "/ports/kill"):
                let body: PortlyAPI.KillPortRequest = try request.decode()
                guard let occupant = supervisor.occupant(of: body.port) else {
                    return (404, try fail("Nothing is listening on port \(body.port)"))
                }
                switch PortInspector.stopOccupant(of: body.port, expectedPID: occupant.pid) {
                case .success(let outcome):
                    return (200, try ok(PortlyAPI.ActionResponse(
                        affected: outcome.dockerContainer.map { [$0.id] } ?? [String(occupant.pid)],
                        message: "Stopped \(outcome.description) on port \(body.port)"
                    )))
                case .failure(let error):
                    return (400, try fail(error.localizedDescription))
                }

            case ("POST", "/open"):
                let body: PortlyAPI.OpenRequest = try request.decode()
                if body.destination == "resources" {
                    AppSelection.shared.pending = .resources
                } else if body.destination == "ports" {
                    AppSelection.shared.pending = .ports
                }
                WindowOpener.openMainWindow()
                let destination = body.destination.map { " on \($0)" } ?? ""
                return (200, try ok(PortlyAPI.ActionResponse(affected: [], message: "Opened Portly\(destination)")))

            case ("POST", "/quit"):
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    NSApplication.shared.terminate(nil)
                }
                return (200, try ok(PortlyAPI.ActionResponse(affected: [], message: "Quitting Portly")))

            default:
                return (404, try fail("Unknown endpoint \(request.method) \(request.path)"))
            }
        } catch let error as HTTPRequest.DecodeError {
            return (400, (try? fail(error.message)) ?? Data())
        } catch let error as AmbiguousServerError {
            return (400, (try? fail(error.localizedDescription)) ?? Data())
        } catch {
            return (500, (try? fail(error.localizedDescription)) ?? Data())
        }
    }

    private func act(_ path: String, _ target: PortlyAPI.TargetRequest) throws -> PortlyAPI.ActionResponse {
        let verb = String(path.dropFirst())

        if let query = target.server {
            guard let runtime = try supervisor.resolveServer(query) else {
                throw HTTPRequest.DecodeError(message: "No server matching '\(query)'")
            }
            apply(verb, to: runtime)
            return PortlyAPI.ActionResponse(affected: [runtime.id], message: "\(verb) \(runtime.config.name)")
        }

        if let query = target.project {
            guard let project = supervisor.resolveProject(query) else {
                throw HTTPRequest.DecodeError(message: "No project matching '\(query)'")
            }
            let runtimes = supervisor.runtimes(inProject: project.id)
            runtimes.forEach { apply(verb, to: $0) }
            return PortlyAPI.ActionResponse(
                affected: runtimes.map(\.id),
                message: "\(verb) \(runtimes.count) server(s) in \(project.name)"
            )
        }

        // Acting on everything must be explicit, and only stop supports it:
        // a bare start/restart would also revive finished temporary jobs.
        guard verb == "stop", target.all == true else {
            let allHint = verb == "stop" ? ", or \"all\": true" : ""
            throw HTTPRequest.DecodeError(message: "Pass a \"server\" or a \"project\"\(allHint).")
        }
        let all = Array(supervisor.runtimes.values)
        all.forEach { apply(verb, to: $0) }
        return PortlyAPI.ActionResponse(affected: all.map(\.id), message: "\(verb) all servers")
    }

    private func apply(_ verb: String, to runtime: ServerRuntime) {
        switch verb {
        case "start": runtime.start()
        case "stop": runtime.stop()
        case "restart": runtime.restart()
        default: break
        }
    }

    private func validMemoryLimit(_ bytes: UInt64?) -> Bool {
        guard let bytes else { return false }
        return (MemorySize.minimumLimitBytes...MemorySize.maximumLimitBytes).contains(bytes)
    }

    private func validIdleTimeout(_ seconds: Int) -> Bool {
        seconds == 0 || IdleTimeout.isValid(seconds)
    }

    private let idleTimeoutRangeMessage = "Idle timeout must be 0 (off) or between 1 minute and 7 days"

    private func validActions(_ actions: [ServerAction]) -> Bool {
        var seen = Set<String>()
        return actions.allSatisfy { action in
            let name = action.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let command = action.command.trimmingCharacters(in: .whitespacesAndNewlines)
            return !name.isEmpty && !command.isEmpty && seen.insert(name.lowercased()).inserted
        }
    }

    // MARK: - Encoding

    static func responseEncoder() -> JSONEncoder {
        let encoder = PortlyAPI.encoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    private func ok<T: Codable>(_ value: T) throws -> Data {
        try Self.responseEncoder().encode(PortlyAPI.Envelope(ok: true, data: value))
    }

    private func fail(_ message: String) throws -> Data {
        try Self.responseEncoder().encode(PortlyAPI.Envelope<PortlyAPI.Empty>(ok: false, data: nil, error: message))
    }
}

// MARK: - Request guard

/// Blocks browser-originated requests. The API is unauthenticated on purpose
/// (local tools call it), so any web page could otherwise POST a `text/plain`
/// "simple" request to /temporary/run, or read /config through DNS rebinding.
enum ControlRequestGuard {
    struct Rejection: Equatable {
        let status: Int
        let message: String
    }

    /// `headers` keys must be lowercased. Returns nil when the request may proceed.
    static func validate(method: String, headers: [String: String], bodyLength: Int, port: Int) -> Rejection? {
        // DNS rebinding: a hostile name resolving to 127.0.0.1 still sends its own Host.
        let allowedHosts: Set<String> = ["127.0.0.1:\(port)", "localhost:\(port)", "[::1]:\(port)"]
        let host = headers["host"]?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        guard allowedHosts.contains(host) else {
            return Rejection(status: 421, message: "Host '\(host)' is not allowed; use 127.0.0.1:\(port)")
        }
        // Browsers send Origin on every cross-origin request; local tools never do.
        if headers["origin"] != nil {
            return Rejection(status: 403, message: "Browser requests are not allowed")
        }
        if let site = headers["sec-fetch-site"], site.trimmingCharacters(in: .whitespaces).lowercased() != "none" {
            return Rejection(status: 403, message: "Browser requests are not allowed")
        }
        // application/json is never a CORS "simple" content type, so browsers must preflight it.
        if method == "POST" || bodyLength > 0 {
            let mediaType = headers["content-type"]?
                .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            guard mediaType == "application/json" else {
                return Rejection(status: 415, message: "Content-Type must be application/json")
            }
        }
        return nil
    }
}

// MARK: - Minimal HTTP request parser

struct HTTPRequest {
    struct DecodeError: Error {
        let message: String
    }

    let method: String
    let path: String
    let query: [String: String]
    /// Lowercased names. A repeated header is joined with ", ", so a doubled
    /// Host never matches an allowed value.
    let headers: [String: String]
    let body: Data

    init?(_ raw: Data) {
        guard let headerEnd = raw.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headerData = raw.subdata(in: 0..<headerEnd.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        method = String(parts[0])
        let target = String(parts[1])
        let split = target.split(separator: "?", maxSplits: 1)
        path = String(split[0])
        if split.count > 1 {
            var parsed: [String: String] = [:]
            for pair in split[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard let key = kv.first else { continue }
                let value = kv.count > 1 ? String(kv[1]) : ""
                parsed[String(key)] = value.removingPercentEncoding ?? value
            }
            query = parsed
        } else {
            query = [:]
        }

        var parsedHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = parsedHeaders[name] {
                parsedHeaders[name] = existing + ", " + value
            } else {
                parsedHeaders[name] = value
            }
        }
        headers = parsedHeaders

        let contentLength = parsedHeaders["content-length"].flatMap { Int($0) } ?? 0

        let bodyStart = headerEnd.upperBound
        let available = raw.count - bodyStart
        // Wait for the full body before handling the request.
        guard available >= contentLength else { return nil }
        body = contentLength > 0 ? raw.subdata(in: bodyStart..<(bodyStart + contentLength)) : Data()
    }

    func decode<T: Codable>() throws -> T {
        guard !body.isEmpty else {
            throw DecodeError(message: "Missing JSON body")
        }
        do {
            return try PortlyAPI.decoder().decode(T.self, from: body)
        } catch {
            throw DecodeError(message: "Invalid JSON body: \(error.localizedDescription)")
        }
    }
}
