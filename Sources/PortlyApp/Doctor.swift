import Foundation
import PortlyCore

// MARK: - Facts

/// A process accepting TCP connections, as seen by `lsof`.
struct DoctorListener: Hashable {
    let pid: Int32
    let command: String
}

/// A file in Portly's logs directory.
struct DoctorLogFile: Hashable {
    let name: String
    let size: UInt64
    let modified: Date
}

/// Everything `portly doctor` knows besides the config. Gathered once per run
/// (off the main thread for the slow parts) so each check stays a pure function
/// that tests can drive with hand-made facts.
struct DoctorFacts {
    var now = Date()
    var homeDirectory = NSHomeDirectory()
    /// Live state of configured servers by id. A missing id counts as stopped.
    var serverStates: [String: ServerState] = [:]
    /// Ports configured on running Portly runtimes, persistent or temporary.
    var portlyPorts: Set<Int> = []
    /// Shell PIDs of running Portly runtimes.
    var portlyPIDs: Set<Int32> = []
    /// Every TCP listener by port. Nil when inspection failed or timed out,
    /// which skips the external-occupant check.
    var listeners: [Int: DoctorListener]?
    /// True when port inspection did not answer in time.
    var listenersTimedOut = false
    /// PATH of the login shell servers launch through (`zsh -l -c`). Nil skips
    /// the unknown-command check instead of guessing.
    var launchPATH: String?
    /// Log files (current and rotated) per configured server id. A missing id
    /// means no data, so the unused-server check stays silent for it.
    var serverLogs: [String: [DoctorLogFile]] = [:]
    /// `tmp_*.log` files, current and rotated.
    var temporaryLogs: [DoctorLogFile] = []
    var liveTemporaryIDs: Set<String> = []
    var logsDirectory = PortlyPaths.logsDirectory.path
    var directoryExists: (String) -> Bool = { path in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
    var isExecutableFile: (String) -> Bool = { path in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && FileManager.default.isExecutableFile(atPath: path)
    }
    /// Canonical form used to compare folders (symlinks such as /tmp resolved).
    var resolvePath: (String) -> String = { path in
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }
}

// MARK: - Checks

/// Read-only configuration checks behind `portly doctor` / `GET /doctor`.
/// Nothing here mutates config or processes; every issue carries a suggested
/// command instead.
enum Doctor {
    static let unusedAfter: TimeInterval = 30 * 86_400
    static let staleTemporaryLogAge: TimeInterval = 24 * 3_600

    static func run(config: PortlyConfig, facts: DoctorFacts) -> DoctorReport {
        var issues: [DoctorIssue] = []
        issues += missingDirectories(config, facts)
        issues += duplicateProjectPaths(config, facts)
        issues += scratchpadPaths(config, facts)
        issues += portConflicts(config, facts)
        issues += externalPortOccupants(config, facts)
        issues += unknownCommands(config, facts)
        issues += unusedServers(config, facts)
        issues += staleTemporaryLogs(facts)
        return DoctorReport(issues: issues)
    }

    // MARK: missingDirectory

    static func missingDirectories(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        var issues: [DoctorIssue] = []
        for project in config.projects {
            let root = expand(project.root, home: facts.homeDirectory)
            guard facts.directoryExists(root) else {
                // Every server under a missing root is broken too: one issue is enough.
                issues.append(DoctorIssue(
                    severity: .error,
                    kind: "missingDirectory",
                    target: project.name,
                    message: "Project root does not exist: \(root)",
                    fix: "portly remove --project \(doctorShellQuote(project.name))"
                ))
                continue
            }
            for server in project.servers {
                let directory = workingDirectory(project, server, home: facts.homeDirectory)
                guard !facts.directoryExists(directory) else { continue }
                let target = name(project, server)
                issues.append(DoctorIssue(
                    severity: .error,
                    kind: "missingDirectory",
                    target: target,
                    message: "Working directory does not exist: \(directory)",
                    fix: "portly update-server \(doctorShellQuote(target)) --directory <path>"
                ))
            }
        }
        return issues
    }

    // MARK: duplicateProjectPath

    static func duplicateProjectPaths(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        var firstByPath: [String: Project] = [:]
        var issues: [DoctorIssue] = []
        for project in config.projects {
            let path = facts.resolvePath(expand(project.root, home: facts.homeDirectory))
            guard let first = firstByPath[path] else {
                firstByPath[path] = project
                continue
            }
            let servers = project.servers.count
            let move = servers == 0
                ? ""
                : " Re-add its \(servers) server\(servers == 1 ? "" : "s") to \(first.name) before removing it."
            issues.append(DoctorIssue(
                severity: .warning,
                kind: "duplicateProjectPath",
                target: project.name,
                message: "Same folder as project \(first.name): \(path).\(move)",
                fix: "portly remove --project \(doctorShellQuote(project.name))"
            ))
        }
        return issues
    }

    // MARK: scratchpadPath

    static func scratchpadPaths(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        var issues: [DoctorIssue] = []
        for project in config.projects {
            let root = expand(project.root, home: facts.homeDirectory)
            if isScratchPath(root) || isScratchPath(facts.resolvePath(root)) {
                issues.append(DoctorIssue(
                    severity: .warning,
                    kind: "scratchpadPath",
                    target: project.name,
                    message: "Persistent project lives in a temporary folder that the system or an agent will delete: \(root). Use `portly temp` for one-off work.",
                    fix: "portly remove --project \(doctorShellQuote(project.name))"
                ))
                continue
            }
            for server in project.servers {
                let directory = workingDirectory(project, server, home: facts.homeDirectory)
                guard isScratchPath(directory) || isScratchPath(facts.resolvePath(directory)) else { continue }
                let target = name(project, server)
                issues.append(DoctorIssue(
                    severity: .warning,
                    kind: "scratchpadPath",
                    target: target,
                    message: "Persistent server runs in a temporary folder that the system or an agent will delete: \(directory). Use `portly temp` for one-off work.",
                    fix: "portly remove \(doctorShellQuote(target))"
                ))
            }
        }
        return issues
    }

    static func isScratchPath(_ path: String) -> Bool {
        let roots = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders", "/var/tmp", "/private/var/tmp"]
        if roots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return true }
        // Agent scratchpads, e.g. …/claude-501/<session>/scratchpad.
        let components = path.split(separator: "/").map(String.init)
        return components.contains { component in
            component == "scratchpad"
                || (component.hasPrefix("claude-") && Int(component.dropFirst("claude-".count)) != nil)
        }
    }

    // MARK: portConflict

    static func portConflicts(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        var owners: [Int: [(Project, ServerConfig)]] = [:]
        var order: [Int] = []
        for project in config.projects {
            for server in project.servers {
                guard let port = server.port else { continue }
                if owners[port] == nil { order.append(port) }
                owners[port, default: []].append((project, server))
            }
        }
        var taken = Set(owners.keys).union(facts.listeners.map { Set($0.keys) } ?? [])
        var issues: [DoctorIssue] = []
        for port in order {
            guard let servers = owners[port], servers.count > 1 else { continue }
            let first = name(servers[0].0, servers[0].1)
            for (project, server) in servers.dropFirst() {
                let target = name(project, server)
                let free = nextFreePort(after: port, taken: taken)
                taken.insert(free)
                issues.append(DoctorIssue(
                    severity: .error,
                    kind: "portConflict",
                    target: target,
                    message: "Port \(port) is also configured for \(first); only one of them can run.",
                    fix: "portly update-server \(doctorShellQuote(target)) --port \(free)"
                ))
            }
        }
        return issues
    }

    static func nextFreePort(after port: Int, taken: Set<Int>) -> Int {
        var candidate = port + 1
        for _ in 0..<PortValidation.range.upperBound {
            if candidate > PortValidation.range.upperBound { candidate = 3000 }
            if !taken.contains(candidate) { return candidate }
            candidate += 1
        }
        return port + 1
    }

    // MARK: portOccupiedByExternal

    static func externalPortOccupants(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        guard let listeners = facts.listeners else {
            guard facts.listenersTimedOut else { return [] }
            return [DoctorIssue(
                severity: .info,
                kind: "inspectionTimedOut",
                target: "ports",
                message: "Port inspection did not answer in time; the external-listener check was skipped.",
                fix: "portly doctor"
            )]
        }
        var issues: [DoctorIssue] = []
        for project in config.projects {
            for server in project.servers {
                guard let port = server.port else { continue }
                let state = facts.serverStates[server.id] ?? .stopped
                guard state == .stopped || state == .failed,
                      let listener = listeners[port],
                      !facts.portlyPIDs.contains(listener.pid),
                      !facts.portlyPorts.contains(port) else { continue }
                let target = name(project, server)
                issues.append(DoctorIssue(
                    severity: .warning,
                    kind: "portOccupiedByExternal",
                    target: target,
                    message: "Port \(port) is held by \(listener.command) (pid \(listener.pid)) outside Portly, so this server cannot start. Inspect it with `portly port \(port)`.",
                    fix: "portly take-over \(doctorShellQuote(target))"
                ))
            }
        }
        return issues
    }

    // MARK: unknownCommand

    /// Builtins, reserved words and precommand modifiers of zsh/bash/sh.
    static let shellBuiltins: Set<String> = [
        ".", ":", "[", "[[", "alias", "bg", "builtin", "case", "cd", "command", "declare", "echo",
        "eval", "exec", "exit", "export", "false", "fg", "for", "function", "hash", "if", "jobs",
        "kill", "let", "local", "nocorrect", "noglob", "print", "printf", "pushd", "pwd", "read",
        "readonly", "repeat", "return", "select", "set", "shift", "source", "test", "time", "trap",
        "true", "type", "typeset", "ulimit", "umask", "unalias", "unset", "until", "wait", "whence",
        "while",
    ]

    /// The program a command line runs first, or nil when it starts with an
    /// environment assignment or shell syntax doctor cannot evaluate.
    static func firstCommandToken(_ command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).first.map(String.init),
              !token.isEmpty else { return nil }
        let syntax = CharacterSet(charactersIn: "$`'\"\\(){}[]*?<>|;&!=#")
        if token.unicodeScalars.contains(where: { syntax.contains($0) }) {
            // `[`/`[[` are test builtins, everything else is syntax we skip.
            return token == "[" || token == "[[" ? token : nil
        }
        if token.hasPrefix("~"), token != "~", !token.hasPrefix("~/") { return nil }
        return token
    }

    static func unknownCommands(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        guard let launchPATH = facts.launchPATH else { return [] }
        var issues: [DoctorIssue] = []
        for project in config.projects {
            for server in project.servers {
                guard let token = firstCommandToken(server.command), !shellBuiltins.contains(token) else { continue }
                let directory = workingDirectory(project, server, home: facts.homeDirectory)
                let target = name(project, server)
                let fix = "portly update-server \(doctorShellQuote(target)) --command '<command>'"
                if token.contains("/") {
                    let path: String
                    if token.hasPrefix("~/") {
                        path = expand(token, home: facts.homeDirectory)
                    } else if token.hasPrefix("/") {
                        path = token
                    } else {
                        // A relative program cannot be judged without its folder.
                        guard facts.directoryExists(directory) else { continue }
                        path = URL(fileURLWithPath: directory).appendingPathComponent(token).standardizedFileURL.path
                    }
                    guard !facts.isExecutableFile(path) else { continue }
                    issues.append(DoctorIssue(
                        severity: .error,
                        kind: "unknownCommand",
                        target: target,
                        message: "Command \(token) is not an executable file (\(path)).",
                        fix: fix
                    ))
                    continue
                }
                // Login shells keep an inherited PATH and prepend to it, so search both.
                let searchPath = [server.env["PATH"], launchPATH].compactMap { $0 }.joined(separator: ":")
                let found = searchPath.split(separator: ":").contains { dir in
                    dir.hasPrefix("/") && facts.isExecutableFile(String(dir) + "/" + token)
                }
                guard !found else { continue }
                issues.append(DoctorIssue(
                    severity: .error,
                    kind: "unknownCommand",
                    target: target,
                    message: "Command \(token) is not on the PATH servers launch with (zsh -l). Install it, use an absolute path, or set PATH in the server env.",
                    fix: fix
                ))
            }
        }
        return issues
    }

    // MARK: unusedServers

    static func unusedServers(_ config: PortlyConfig, _ facts: DoctorFacts) -> [DoctorIssue] {
        var issues: [DoctorIssue] = []
        for project in config.projects {
            for server in project.servers {
                let state = facts.serverStates[server.id] ?? .stopped
                guard state == .stopped || state == .failed,
                      let files = facts.serverLogs[server.id], !files.isEmpty,
                      let last = files.map(\.modified).max() else { continue }
                let age = facts.now.timeIntervalSince(last)
                guard age >= unusedAfter else { continue }
                let days = Int(age / 86_400)
                let size = files.reduce(UInt64(0)) { $0 + $1.size }
                let target = name(project, server)
                // Portly creates an empty log when it registers a server and writes
                // a line on every start, so an empty file means it never started.
                let message = size == 0
                    ? "Never started in the \(days) days since it was registered."
                    : "Not started for \(days) days."
                issues.append(DoctorIssue(
                    severity: .info,
                    kind: "unusedServers",
                    target: target,
                    message: message,
                    fix: "portly remove \(doctorShellQuote(target))"
                ))
            }
        }
        return issues
    }

    // MARK: staleTempLogs

    static func staleTemporaryLogs(_ facts: DoctorFacts) -> [DoctorIssue] {
        let stale = facts.temporaryLogs.filter { file in
            guard let id = LogStore.temporaryServerID(fromLogFileName: file.name) else { return false }
            return !facts.liveTemporaryIDs.contains(id) && facts.now.timeIntervalSince(file.modified) >= staleTemporaryLogAge
        }
        guard !stale.isEmpty else { return [] }
        let bytes = stale.reduce(UInt64(0)) { $0 + $1.size }
        let size = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
        return [DoctorIssue(
            severity: .info,
            kind: "staleTempLogs",
            target: "logs",
            message: "\(stale.count) temporary job log\(stale.count == 1 ? "" : "s") older than 24h (\(size)) in \(facts.logsDirectory). Portly sweeps them at launch.",
            fix: "find \(doctorShellQuote(facts.logsDirectory)) -name 'tmp_*.log' -mtime +1 -delete"
        )]
    }

    // MARK: Helpers

    static func name(_ project: Project, _ server: ServerConfig) -> String {
        "\(project.name)/\(server.name)"
    }

    static func expand(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        return path
    }

    /// Mirrors `ServerRuntime.workingDirectory`.
    static func workingDirectory(_ project: Project, _ server: ServerConfig, home: String) -> String {
        let root = expand(project.root, home: home)
        guard let directory = server.directory, !directory.isEmpty else { return root }
        if directory.hasPrefix("/") || directory.hasPrefix("~") { return expand(directory, home: home) }
        return URL(fileURLWithPath: root).appendingPathComponent(directory).path
    }
}

// MARK: - Gathering

extension Doctor {
    /// Live state read on the main thread, where the supervisor lives.
    struct Snapshot {
        let config: PortlyConfig
        let serverStates: [String: ServerState]
        let portlyPorts: Set<Int>
        let portlyPIDs: Set<Int32>
        let liveTemporaryIDs: Set<String>
    }

    static func snapshot(of supervisor: Supervisor) -> Snapshot {
        var states: [String: ServerState] = [:]
        var ports = Set<Int>()
        var pids = Set<Int32>()
        for (id, runtime) in supervisor.runtimes {
            states[id] = runtime.state
            guard runtime.isRunning else { continue }
            if let port = runtime.config.port { ports.insert(port) }
            if let pid = runtime.status.pid { pids.insert(pid) }
        }
        return Snapshot(
            config: supervisor.settings,
            serverStates: states,
            portlyPorts: ports,
            portlyPIDs: pids,
            liveTemporaryIDs: Set(supervisor.temporaryRuntimeIDs)
        )
    }

    /// Slow facts (lsof, login shell PATH, log directory) gathered in parallel
    /// with a deadline. Call off the main thread.
    static func gatherFacts(_ snapshot: Snapshot, timeout: TimeInterval = 6) -> DoctorFacts {
        var facts = DoctorFacts()
        facts.serverStates = snapshot.serverStates
        facts.portlyPorts = snapshot.portlyPorts
        facts.portlyPIDs = snapshot.portlyPIDs
        facts.liveTemporaryIDs = snapshot.liveTemporaryIDs

        let lock = NSLock()
        var listeners: [Int: DoctorListener]?
        var launchPATH: String?
        let group = DispatchGroup()

        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            var found: [Int: DoctorListener] = [:]
            for listener in PortInspector.listeners() where found[listener.port] == nil {
                found[listener.port] = DoctorListener(pid: listener.pid, command: listener.command)
            }
            lock.lock(); listeners = found; lock.unlock()
        }
        DispatchQueue.global(qos: .userInitiated).async(group: group) {
            let path = loginShellPATH(timeout: max(1, timeout - 1))
            lock.lock(); launchPATH = path; lock.unlock()
        }

        let logs = logFiles(in: PortlyPaths.logsDirectory)
        let serverIDs = Set(snapshot.config.projects.flatMap { $0.servers.map(\.id) })
        for file in logs {
            if LogStore.temporaryServerID(fromLogFileName: file.name) != nil {
                facts.temporaryLogs.append(file)
                continue
            }
            var id = String(file.name.dropLast(".log".count))
            if id.hasSuffix(".1") { id = String(id.dropLast(2)) }
            if serverIDs.contains(id) { facts.serverLogs[id, default: []].append(file) }
        }

        let finished = group.wait(timeout: .now() + timeout) == .success
        lock.lock()
        facts.listeners = listeners
        facts.launchPATH = launchPATH
        lock.unlock()
        facts.listenersTimedOut = !finished && facts.listeners == nil
        facts.now = Date()
        return facts
    }

    static func logFiles(in directory: URL) -> [DoctorLogFile] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else {
            return []
        }
        return urls.compactMap { url in
            guard url.pathExtension == "log",
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate else { return nil }
            return DoctorLogFile(name: url.lastPathComponent, size: UInt64(values.fileSize ?? 0), modified: modified)
        }
    }

    /// The PATH a server command sees: servers run through `/bin/zsh -l -c`
    /// with the app's environment, so ask that same login shell.
    static func loginShellPATH(timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-l", "-c", "print -rn -- \"$PATH\""]
        process.environment = ProcessInfo.processInfo.environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }
}
