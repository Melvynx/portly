import Foundation

// MARK: - Config model (what lives in ~/.config/portly/config.json)

public struct ServerAction: Codable, Identifiable, Hashable {
    public var name: String
    public var command: String

    public var id: String { name }

    public init(name: String, command: String) {
        self.name = name
        self.command = command
    }
}

public struct ServerConfig: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    /// Shell command, run through `zsh -lc` so PATH / nvm / mise are inherited.
    public var command: String
    /// Port the server is expected to listen on. Drives the TCP health check.
    public var port: Int?
    /// Optional Bonjour name for this HTTP server, e.g. "studio.local".
    public var hostname: String?
    /// Working directory. Relative paths resolve against the project root.
    public var directory: String?
    public var env: [String: String]
    /// Optional HTTP health check. Either a path ("/api/health") resolved against
    /// http://127.0.0.1:<port>, or a full URL.
    public var healthURL: String?
    /// Expected HTTP status for the health URL. Any 2xx/3xx if nil.
    public var healthStatus: Int?
    /// When false, a crash leaves the server stopped instead of restarting it.
    public var autoRestart: Bool
    /// Maintenance commands that run beside the server without restarting it.
    public var actions: [ServerAction]
    /// Seconds without output or CPU activity before Portly stops the server.
    /// Nil inherits the global default, 0 turns it off for this server.
    public var idleTimeoutSeconds: Int?

    public init(
        id: String = ServerConfig.newID(),
        name: String,
        command: String,
        port: Int? = nil,
        hostname: String? = nil,
        directory: String? = nil,
        env: [String: String] = [:],
        healthURL: String? = nil,
        healthStatus: Int? = nil,
        autoRestart: Bool = true,
        actions: [ServerAction] = [],
        idleTimeoutSeconds: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.port = port
        self.hostname = hostname.map(LocalHostname.normalize)
        self.directory = directory
        self.env = env
        self.healthURL = healthURL
        self.healthStatus = healthStatus
        self.autoRestart = autoRestart
        self.actions = actions
        self.idleTimeoutSeconds = idleTimeoutSeconds
    }

    public static func newID() -> String { "srv_" + String(UUID().uuidString.prefix(8)).lowercased() }

    public func effectiveIdleTimeout(global: Int?) -> Int? {
        guard let seconds = idleTimeoutSeconds ?? global, seconds > 0 else { return nil }
        return seconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ServerConfig.newID()
        name = try c.decode(String.self, forKey: .name)
        command = try c.decode(String.self, forKey: .command)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname).map(LocalHostname.normalize)
        directory = try c.decodeIfPresent(String.self, forKey: .directory)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        healthURL = try c.decodeIfPresent(String.self, forKey: .healthURL)
        healthStatus = try c.decodeIfPresent(Int.self, forKey: .healthStatus)
        autoRestart = try c.decodeIfPresent(Bool.self, forKey: .autoRestart) ?? true
        actions = try c.decodeIfPresent([ServerAction].self, forKey: .actions) ?? []
        idleTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .idleTimeoutSeconds)
    }
}

public enum IdleTimeout {
    public static let minimumSeconds = 60
    public static let maximumSeconds = TemporaryTimeout.maximumSeconds
    public static let presets = [15 * 60, 30 * 60, 60 * 60, 2 * 3_600, 4 * 3_600]

    public static func isValid(_ seconds: Int) -> Bool {
        (minimumSeconds...maximumSeconds).contains(seconds)
    }

    /// Durations such as 30m or 2h. Bare numbers are seconds, like `--timeout`.
    public static func parse(_ raw: String) -> Int? {
        guard let seconds = TemporaryTimeout.parse(raw), isValid(seconds) else { return nil }
        return seconds
    }

    public static func describe(_ seconds: Int) -> String {
        func plural(_ value: Int, _ unit: String) -> String { "\(value) \(unit)\(value == 1 ? "" : "s")" }
        if seconds.isMultiple(of: 3_600) { return plural(seconds / 3_600, "hour") }
        if seconds.isMultiple(of: 60) { return plural(seconds / 60, "minute") }
        return plural(seconds, "second")
    }
}

public enum MemoryLimitMode: String, Codable, Hashable, CaseIterable {
    case inherit
    case disabled
    case custom
}

public enum MemorySize {
    public static let minimumLimitBytes: UInt64 = 128 * 1_024 * 1_024
    public static let maximumLimitBytes: UInt64 = 1_024 * 1_024 * 1_024 * 1_024

    public static func parse(_ raw: String) -> UInt64? {
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: " ", with: "")
        guard !normalized.isEmpty else { return nil }

        let units: [(suffix: String, multiplier: Double)] = [
            ("tib", 1_099_511_627_776), ("tb", 1_099_511_627_776), ("to", 1_099_511_627_776),
            ("gib", 1_073_741_824), ("gb", 1_073_741_824), ("go", 1_073_741_824),
            ("mib", 1_048_576), ("mb", 1_048_576), ("mo", 1_048_576),
        ]
        guard let unit = units.first(where: { normalized.hasSuffix($0.suffix) }) else { return nil }
        let number = normalized.dropLast(unit.suffix.count)
        guard let amount = Double(number), amount > 0 else { return nil }
        let bytes = amount * unit.multiplier
        guard bytes.isFinite, bytes >= Double(minimumLimitBytes), bytes <= Double(maximumLimitBytes) else {
            return nil
        }
        return UInt64(bytes.rounded())
    }

    public static func display(_ bytes: UInt64) -> String {
        let gibibyte: UInt64 = 1_073_741_824
        let mebibyte: UInt64 = 1_048_576
        if bytes >= gibibyte {
            let value = Double(bytes) / Double(gibibyte)
            return value.formatted(.number.precision(.fractionLength(value.rounded() == value ? 0 : 1))) + " GB"
        }
        return "\(bytes / mebibyte) MB"
    }
}

public struct Project: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    /// SF Symbol name drawn in the project's color. Not an emoji: a tinted
    /// symbol matches the rest of the system UI at every size.
    public var icon: String
    /// Hex color used for the icon and the accent dot.
    public var color: String
    /// Absolute path to the project root.
    public var root: String
    public var servers: [ServerConfig]
    /// Inherit the global limit, explicitly disable it, or use a custom value.
    public var memoryLimitMode: MemoryLimitMode
    public var memoryLimitBytes: UInt64?

    public init(
        id: String = Project.newID(),
        name: String,
        icon: String = Project.defaultIcon,
        color: String = "#8E8E93",
        root: String,
        servers: [ServerConfig] = [],
        memoryLimitMode: MemoryLimitMode = .inherit,
        memoryLimitBytes: UInt64? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.root = root
        self.servers = servers
        self.memoryLimitMode = memoryLimitMode
        self.memoryLimitBytes = memoryLimitBytes
    }

    public static func newID() -> String { "prj_" + String(UUID().uuidString.prefix(8)).lowercased() }

    public static let defaultIcon = "shippingbox.fill"

    /// The icons offered in the UI and accepted by the CLI. Short on purpose:
    /// enough to tell projects apart at a glance, not a symbol browser.
    public static let icons = [
        "shippingbox.fill", "cube.fill", "globe", "server.rack", "bolt.fill",
        "cloud.fill", "hammer.fill", "flask.fill", "cart.fill", "envelope.fill",
        "chart.bar.fill", "star.fill", "heart.fill", "gamecontroller.fill",
        "camera.fill", "music.note", "book.fill", "terminal.fill",
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? Project.newID()
        name = try c.decode(String.self, forKey: .name)
        icon = try c.decodeIfPresent(String.self, forKey: .icon) ?? Project.defaultIcon
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#8E8E93"
        root = try c.decode(String.self, forKey: .root)
        servers = try c.decodeIfPresent([ServerConfig].self, forKey: .servers) ?? []
        memoryLimitMode = try c.decodeIfPresent(MemoryLimitMode.self, forKey: .memoryLimitMode) ?? .inherit
        memoryLimitBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryLimitBytes)
    }

    public func effectiveMemoryLimit(global: UInt64?) -> UInt64? {
        switch memoryLimitMode {
        case .inherit: return global
        case .disabled: return nil
        case .custom: return memoryLimitBytes
        }
    }
}

public struct PortlyConfig: Codable {
    public var version: Int
    /// Port of the local HTTP control API the CLI and agents talk to.
    public var apiPort: Int
    /// Seconds between health checks.
    public var healthIntervalSeconds: Int
    /// Consecutive failed restarts before a server is parked in `.failed`.
    public var maxRestartAttempts: Int
    /// Lines of scrollback kept in memory per server.
    public var logBufferLines: Int
    /// Per-server log file cap before rotation, in megabytes.
    public var logFileMaxMB: Int
    /// Default project footprint limit. Nil keeps automatic memory restarts off.
    public var globalMemoryLimitBytes: UInt64?
    /// Default inactivity timeout for configured servers. Nil keeps idle stops off.
    public var idleTimeoutSeconds: Int?
    public var projects: [Project]

    public static let defaultAPIPort = 7737

    public init(
        version: Int = 1,
        apiPort: Int = PortlyConfig.defaultAPIPort,
        healthIntervalSeconds: Int = 10,
        maxRestartAttempts: Int = 5,
        logBufferLines: Int = 5000,
        logFileMaxMB: Int = 10,
        globalMemoryLimitBytes: UInt64? = nil,
        idleTimeoutSeconds: Int? = nil,
        projects: [Project] = []
    ) {
        self.version = version
        self.apiPort = apiPort
        self.healthIntervalSeconds = healthIntervalSeconds
        self.maxRestartAttempts = maxRestartAttempts
        self.logBufferLines = logBufferLines
        self.logFileMaxMB = logFileMaxMB
        self.globalMemoryLimitBytes = globalMemoryLimitBytes
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.projects = projects
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        apiPort = try c.decodeIfPresent(Int.self, forKey: .apiPort) ?? PortlyConfig.defaultAPIPort
        healthIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .healthIntervalSeconds) ?? 10
        maxRestartAttempts = try c.decodeIfPresent(Int.self, forKey: .maxRestartAttempts) ?? 5
        logBufferLines = try c.decodeIfPresent(Int.self, forKey: .logBufferLines) ?? 5000
        logFileMaxMB = try c.decodeIfPresent(Int.self, forKey: .logFileMaxMB) ?? 10
        globalMemoryLimitBytes = try c.decodeIfPresent(UInt64.self, forKey: .globalMemoryLimitBytes)
        idleTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .idleTimeoutSeconds)
        projects = try c.decodeIfPresent([Project].self, forKey: .projects) ?? []
    }

    public func project(id: String) -> Project? { projects.first { $0.id == id } }

    public func server(id: String) -> (project: Project, server: ServerConfig)? {
        for p in projects {
            if let s = p.servers.first(where: { $0.id == id }) { return (p, s) }
        }
        return nil
    }

    /// Resolves a user-supplied identifier to a server: exact id, or a
    /// case-insensitive name match, optionally qualified as "project/server".
    /// A bare name shared by several servers throws `AmbiguousServerError`
    /// instead of silently picking the first one.
    public func resolveServer(_ query: String) throws -> (project: Project, server: ServerConfig)? {
        if let hit = server(id: query) { return hit }
        let parts = query.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2 {
            guard let p = resolveProject(parts[0]) else { return nil }
            if let s = p.servers.first(where: { $0.name.caseInsensitiveCompare(parts[1]) == .orderedSame }) {
                return (p, s)
            }
            return nil
        }
        var matches: [(project: Project, server: ServerConfig)] = []
        for p in projects {
            for s in p.servers where s.name.caseInsensitiveCompare(query) == .orderedSame {
                matches.append((p, s))
            }
        }
        if matches.count > 1 {
            throw AmbiguousServerError(query: query, candidates: matches.map { "\($0.project.name)/\($0.server.name)" })
        }
        return matches.first
    }

    public func resolveProject(_ query: String) -> Project? {
        if let p = project(id: query) { return p }
        return projects.first { $0.name.caseInsensitiveCompare(query) == .orderedSame }
    }
}

/// A bare server name matched several servers; the caller must say which one.
public struct AmbiguousServerError: LocalizedError, Equatable {
    public let query: String
    /// Every match, as "project/server", in config order.
    public let candidates: [String]

    public init(query: String, candidates: [String]) {
        self.query = query
        self.candidates = candidates
    }

    public var errorDescription: String? {
        "ambiguous server '\(query)': matches \(candidates.joined(separator: ", ")) — use project/server"
    }
}

// MARK: - Runtime state

public enum ServerState: String, Codable, Hashable {
    case stopped
    case starting
    case running
    case unhealthy
    case restarting
    case failed
}

public enum TemporaryJobState: String, Codable, Hashable {
    case running
    case succeeded
    case failed
    case timedOut
    case stopped

    public var isFinished: Bool { self != .running }
}

public struct TemporaryJobStatus: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var command: String
    public var directory: String
    public var state: TemporaryJobState
    public var pid: Int32?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var timeoutSeconds: Int
    public var deadline: Date?
    public var exitCode: Int32?
    public var error: String?

    public init(
        id: String,
        name: String,
        command: String,
        directory: String,
        state: TemporaryJobState,
        pid: Int32?,
        startedAt: Date?,
        finishedAt: Date?,
        timeoutSeconds: Int,
        deadline: Date?,
        exitCode: Int32?,
        error: String?
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.directory = directory
        self.state = state
        self.pid = pid
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.timeoutSeconds = timeoutSeconds
        self.deadline = deadline
        self.exitCode = exitCode
        self.error = error
    }

    public var elapsedSeconds: TimeInterval? {
        guard let startedAt else { return nil }
        return (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }

    public var processExitCode: Int32 {
        switch state {
        case .succeeded: return 0
        case .timedOut: return 124
        case .stopped: return 130
        case .failed: return exitCode.flatMap { $0 == 0 ? nil : $0 } ?? 1
        case .running: return 0
        }
    }
}

public enum TemporaryTimeout {
    public static let defaultSeconds = 30 * 60
    public static let maximumSeconds = 7 * 24 * 60 * 60

    public static func parse(_ raw: String) -> Int? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty else { return nil }

        let multiplier: Double
        let number: Substring
        switch value.last {
        case "s": multiplier = 1; number = value.dropLast()
        case "m": multiplier = 60; number = value.dropLast()
        case "h": multiplier = 3_600; number = value.dropLast()
        default: multiplier = 1; number = Substring(value)
        }
        guard let amount = Double(number), amount > 0 else { return nil }
        let seconds = Int(ceil(amount * multiplier))
        guard seconds <= maximumSeconds else { return nil }
        return seconds
    }

    public static func display(_ seconds: Int) -> String {
        if seconds.isMultiple(of: 3_600) { return "\(seconds / 3_600)h" }
        if seconds.isMultiple(of: 60) { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }
}

public struct ServerStatus: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var projectID: String
    public var projectName: String
    public var command: String
    public var port: Int?
    public var directory: String
    public var state: ServerState
    public var pid: Int32?
    public var startedAt: Date?
    public var restartCount: Int
    public var lastExitCode: Int32?
    public var lastError: String?
    public var healthy: Bool
    public var url: String?
    public var hostname: String?
    /// A local URL can be unavailable while its underlying server is healthy.
    public var urlError: String?
    public var cpuPercent: Double?
    /// Total physical footprint, including compressed and swapped owned pages.
    public var memoryBytes: UInt64?
    /// Portion of the process tree currently resident in RAM.
    public var residentMemoryBytes: UInt64?
    public var processCount: Int?
    public var temporary: Bool?
    public var timeoutSeconds: Int?
    public var deadline: Date?
    public var finishedAt: Date?
    public var timedOut: Bool?
    /// Effective inactivity timeout after inheritance. Nil when idle stops are off.
    public var idleTimeoutSeconds: Int?
    /// Last output, terminal input, or CPU activity while the process runs.
    public var lastActivityAt: Date?
    /// Set when the last stop came from the inactivity timeout.
    public var idleStoppedAt: Date?
    /// Deterministic cause of a failed or stuck startup (port drift, known log
    /// signature). Nil when nothing was recognized or the server is healthy.
    public var diagnosis: String?
    /// Why `status?problems=1` kept this server (failed, unhealthy, restarting,
    /// slow start, missing directory). Nil outside that filter.
    public var problem: String?

    public init(
        id: String, name: String, projectID: String, projectName: String,
        command: String, port: Int?, directory: String, state: ServerState,
        pid: Int32?, startedAt: Date?, restartCount: Int, lastExitCode: Int32?,
        lastError: String?, healthy: Bool, url: String?,
        hostname: String? = nil, urlError: String? = nil,
        cpuPercent: Double? = nil, memoryBytes: UInt64? = nil,
        residentMemoryBytes: UInt64? = nil, processCount: Int? = nil,
        temporary: Bool? = nil, timeoutSeconds: Int? = nil,
        deadline: Date? = nil, finishedAt: Date? = nil, timedOut: Bool? = nil,
        idleTimeoutSeconds: Int? = nil, lastActivityAt: Date? = nil, idleStoppedAt: Date? = nil,
        diagnosis: String? = nil
    ) {
        self.id = id
        self.name = name
        self.projectID = projectID
        self.projectName = projectName
        self.command = command
        self.port = port
        self.directory = directory
        self.state = state
        self.pid = pid
        self.startedAt = startedAt
        self.restartCount = restartCount
        self.lastExitCode = lastExitCode
        self.lastError = lastError
        self.healthy = healthy
        self.url = url
        self.hostname = hostname
        self.urlError = urlError
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.residentMemoryBytes = residentMemoryBytes
        self.processCount = processCount
        self.temporary = temporary
        self.timeoutSeconds = timeoutSeconds
        self.deadline = deadline
        self.finishedAt = finishedAt
        self.timedOut = timedOut
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.lastActivityAt = lastActivityAt
        self.idleStoppedAt = idleStoppedAt
        self.diagnosis = diagnosis
    }
}

public struct ProjectStatus: Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var icon: String
    public var color: String
    public var root: String
    public var servers: [ServerStatus]
    public var memoryLimitMode: MemoryLimitMode
    public var memoryLimitBytes: UInt64?
    public var effectiveMemoryLimitBytes: UInt64?
    public var lastMemoryRestartAt: Date?
    public var lastMemoryRestartBytes: UInt64?

    public init(
        id: String,
        name: String,
        icon: String,
        color: String,
        root: String,
        servers: [ServerStatus],
        memoryLimitMode: MemoryLimitMode = .inherit,
        memoryLimitBytes: UInt64? = nil,
        effectiveMemoryLimitBytes: UInt64? = nil,
        lastMemoryRestartAt: Date? = nil,
        lastMemoryRestartBytes: UInt64? = nil
    ) {
        self.id = id
        self.name = name
        self.icon = icon
        self.color = color
        self.root = root
        self.servers = servers
        self.memoryLimitMode = memoryLimitMode
        self.memoryLimitBytes = memoryLimitBytes
        self.effectiveMemoryLimitBytes = effectiveMemoryLimitBytes
        self.lastMemoryRestartAt = lastMemoryRestartAt
        self.lastMemoryRestartBytes = lastMemoryRestartBytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        icon = try container.decode(String.self, forKey: .icon)
        color = try container.decode(String.self, forKey: .color)
        root = try container.decode(String.self, forKey: .root)
        servers = try container.decode([ServerStatus].self, forKey: .servers)
        memoryLimitMode = try container.decodeIfPresent(MemoryLimitMode.self, forKey: .memoryLimitMode) ?? .inherit
        memoryLimitBytes = try container.decodeIfPresent(UInt64.self, forKey: .memoryLimitBytes)
        effectiveMemoryLimitBytes = try container.decodeIfPresent(UInt64.self, forKey: .effectiveMemoryLimitBytes)
        lastMemoryRestartAt = try container.decodeIfPresent(Date.self, forKey: .lastMemoryRestartAt)
        lastMemoryRestartBytes = try container.decodeIfPresent(UInt64.self, forKey: .lastMemoryRestartBytes)
    }
}

public struct PortlyStatus: Codable {
    public var version: String
    public var apiPort: Int
    public var globalMemoryLimitBytes: UInt64?
    public var globalIdleTimeoutSeconds: Int?
    public var projects: [ProjectStatus]
    /// Ephemeral processes supervised for the current app session. They are not
    /// projects and never persist in config.json.
    public var temporaryServers: [ServerStatus]

    public init(
        version: String,
        apiPort: Int,
        globalMemoryLimitBytes: UInt64? = nil,
        globalIdleTimeoutSeconds: Int? = nil,
        projects: [ProjectStatus],
        temporaryServers: [ServerStatus] = []
    ) {
        self.version = version
        self.apiPort = apiPort
        self.globalMemoryLimitBytes = globalMemoryLimitBytes
        self.globalIdleTimeoutSeconds = globalIdleTimeoutSeconds
        self.projects = projects
        self.temporaryServers = temporaryServers
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(String.self, forKey: .version)
        apiPort = try container.decode(Int.self, forKey: .apiPort)
        globalMemoryLimitBytes = try container.decodeIfPresent(UInt64.self, forKey: .globalMemoryLimitBytes)
        globalIdleTimeoutSeconds = try container.decodeIfPresent(Int.self, forKey: .globalIdleTimeoutSeconds)
        projects = try container.decode([ProjectStatus].self, forKey: .projects)
        temporaryServers = try container.decodeIfPresent([ServerStatus].self, forKey: .temporaryServers) ?? []
    }
}

public struct PortOccupant: Codable, Hashable {
    public var port: Int
    public var pid: Int32
    public var command: String
    public var user: String
    /// True when the listener is one of Portly's own supervised servers.
    public var ownedByPortly: Bool
    public var serverID: String?
    /// Docker Desktop owns the host listener for published container ports.
    /// These fields identify the actual container Portly can stop safely.
    public var dockerContainerID: String?
    public var dockerContainerName: String?
    public var dockerComposeProject: String?
    public var dockerComposeService: String?

    public init(
        port: Int,
        pid: Int32,
        command: String,
        user: String,
        ownedByPortly: Bool,
        serverID: String?,
        dockerContainerID: String? = nil,
        dockerContainerName: String? = nil,
        dockerComposeProject: String? = nil,
        dockerComposeService: String? = nil
    ) {
        self.port = port
        self.pid = pid
        self.command = command
        self.user = user
        self.ownedByPortly = ownedByPortly
        self.serverID = serverID
        self.dockerContainerID = dockerContainerID
        self.dockerContainerName = dockerContainerName
        self.dockerComposeProject = dockerComposeProject
        self.dockerComposeService = dockerComposeService
    }
}
