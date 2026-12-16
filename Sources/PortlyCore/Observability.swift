import Foundation

// Agent-facing read models: scoped status, structured logs and lifecycle
// events. Pure logic only, shared by the app (server side), the CLI and tests.
// The Go daemon in cli/observability.go mirrors every rule here.

// MARK: - Path scope (`portly status --here`)

public enum PathScope {
    /// Absolute, tilde-expanded, symlink-resolved path without a trailing
    /// slash. `/private/tmp`, `/private/var` and `/private/etc` fold to their
    /// short form, so `/tmp/x` and `/private/tmp/x` compare equal.
    public static func normalize(_ path: String) -> String {
        let expanded = NSString(string: path).expandingTildeInPath
        var result = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        for prefix in ["/private/tmp", "/private/var", "/private/etc"]
        where result == prefix || result.hasPrefix(prefix + "/") {
            result = String(result.dropFirst("/private".count))
            break
        }
        while result.count > 1, result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// True when `path` is `root` or inside it. Both must be normalized.
    public static func contains(root: String, path: String) -> Bool {
        if root == "/" { return path.hasPrefix("/") }
        return path == root || path.hasPrefix(root + "/")
    }

    /// Component count of the deepest candidate containing `path`, or nil.
    /// Candidates and path must be normalized.
    public static func matchDepth(path: String, candidates: [String]) -> Int? {
        candidates
            .filter { !$0.isEmpty && contains(root: $0, path: path) }
            .map { $0.split(separator: "/").count }
            .max()
    }
}

// MARK: - Status filters

public struct StatusFilter: Equatable {
    /// Keep the project(s) whose root or server directory most deeply contains this path.
    public var path: String?
    /// Resolved project id.
    public var projectID: String?
    /// Resolved server id.
    public var serverID: String?
    /// Keep only servers with a problem, annotated with `problem`.
    public var problems: Bool

    /// A server stuck in `.starting` longer than this counts as a problem.
    public static let slowStartSeconds: TimeInterval = 30

    public init(path: String? = nil, projectID: String? = nil, serverID: String? = nil, problems: Bool = false) {
        self.path = path
        self.projectID = projectID
        self.serverID = serverID
        self.problems = problems
    }

    public var isEmpty: Bool { path == nil && projectID == nil && serverID == nil && !problems }

    /// Why a server needs attention, or nil when it is fine.
    public static func problem(
        for server: ServerStatus,
        now: Date,
        directoryExists: (String) -> Bool
    ) -> String? {
        func detail(_ base: String) -> String {
            guard let error = server.lastError?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else {
                return base
            }
            return "\(base): \(error)"
        }
        switch server.state {
        case .failed:
            if server.timedOut == true { return detail("timed out") }
            return detail("failed")
        case .unhealthy:
            return detail("unhealthy")
        case .restarting:
            return detail("crashed, restart \(server.restartCount)")
        case .starting:
            if let started = server.startedAt, now.timeIntervalSince(started) >= slowStartSeconds {
                return detail("starting for \(Int(now.timeIntervalSince(started)))s")
            }
        case .running, .stopped:
            break
        }
        // A finished temporary job's scratch folder may be gone on purpose.
        if server.temporary != true, !directoryExists(server.directory) {
            return "directory missing: \(server.directory)"
        }
        return nil
    }

    public func apply(
        to status: PortlyStatus,
        now: Date = Date(),
        directoryExists: (String) -> Bool = StatusFilter.directoryExists
    ) -> PortlyStatus {
        guard !isEmpty else { return status }
        var result = status
        let serverLevel = problems || serverID != nil

        func keep(_ server: ServerStatus) -> ServerStatus? {
            if let serverID, server.id != serverID { return nil }
            guard problems else { return server }
            guard let reason = StatusFilter.problem(for: server, now: now, directoryExists: directoryExists) else {
                return nil
            }
            var annotated = server
            annotated.problem = reason
            return annotated
        }

        var projects = status.projects
        if let projectID { projects = projects.filter { $0.id == projectID } }
        var temporary = status.temporaryServers
        if projectID != nil { temporary = [] }

        if let path {
            let target = PathScope.normalize(path)
            let depths = projects.map { project in
                PathScope.matchDepth(
                    path: target,
                    candidates: ([project.root] + project.servers.map(\.directory)).map(PathScope.normalize)
                )
            }
            if let deepest = depths.compactMap({ $0 }).max() {
                projects = zip(projects, depths).filter { $0.1 == deepest }.map(\.0)
            } else {
                projects = []
            }
            temporary = temporary.filter {
                PathScope.contains(root: PathScope.normalize($0.directory), path: target)
            }
        }

        result.projects = projects.compactMap { project in
            var project = project
            project.servers = project.servers.compactMap(keep)
            return serverLevel && project.servers.isEmpty ? nil : project
        }
        result.temporaryServers = temporary.compactMap(keep)
        return result
    }

    public static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

// MARK: - Logs

public struct LogEntry: Codable, Hashable {
    public var seq: Int
    public var time: Date
    public var text: String

    public init(seq: Int, time: Date, text: String) {
        self.seq = seq
        self.time = time
        self.text = text
    }
}

public struct LogQuery: Equatable {
    /// Most entries to return. Without `after`, the newest ones.
    public var lines: Int
    public var since: Date?
    /// Only entries with a greater sequence number (follow cursor).
    public var after: Int?
    public var sinceRestart: Bool
    public var errors: Bool
    public var grep: String?

    public static let defaultLines = 200
    public static let maximumLines = 10_000

    public init(
        lines: Int = LogQuery.defaultLines, since: Date? = nil, after: Int? = nil,
        sinceRestart: Bool = false, errors: Bool = false, grep: String? = nil
    ) {
        self.lines = lines
        self.since = since
        self.after = after
        self.sinceRestart = sinceRestart
        self.errors = errors
        self.grep = grep
    }
}

public enum LogFilter {
    /// Portly writes this note on every spawn; `--since-restart` starts there.
    public static let spawnMarker = "[portly] starting: "
    public static let errorContextLines = 2
    /// Bounds how many stack frames follow one error line.
    public static let maximumStackFrames = 60

    /// Returns the selected entries and the cursor to pass as `after` next time.
    public static func apply(_ all: [LogEntry], query: LogQuery) -> (entries: [LogEntry], nextSeq: Int) {
        let lastSeq = all.last?.seq ?? 0
        var entries = all[...]
        // A cursor past the newest line comes from an earlier app run: start over.
        let after = query.after.flatMap { $0 > lastSeq ? nil : $0 }

        if query.sinceRestart, let spawn = entries.lastIndex(where: { $0.text.hasPrefix(spawnMarker) }) {
            entries = entries[spawn...]
        }
        if let since = query.since {
            entries = entries.drop { $0.time < since }
        }
        if let after {
            entries = entries.drop { $0.seq <= after }
        }
        var selected = Array(entries)
        if query.errors { selected = errorSlices(selected) }
        if let grep = query.grep, !grep.isEmpty {
            selected = selected.filter { $0.text.range(of: grep, options: .caseInsensitive) != nil }
        }

        let limit = min(max(1, query.lines), LogQuery.maximumLines)
        guard selected.count > limit else { return (selected, lastSeq) }
        if after != nil {
            // Following: hand back the oldest unread lines, the cursor stops there.
            let page = Array(selected.prefix(limit))
            return (page, page.last?.seq ?? lastSeq)
        }
        return (Array(selected.suffix(limit)), lastSeq)
    }

    public static func isError(_ text: String) -> Bool {
        let lowered = text.lowercased()
        for word in ["error", "exception", "panic", "failed", "fatal"] where lowered.contains(word) {
            return true
        }
        for token in ["ERR!", "Traceback", "✖", "⨯"] where text.contains(token) {
            return true
        }
        return false
    }

    /// JS/Java `at …`, Python `File "…"`, Go `file.go:12`, and `goroutine N`.
    public static func isStackFrame(_ text: String) -> Bool {
        let trimmed = text.drop { $0 == " " || $0 == "\t" }
        let indented = trimmed.count < text.count
        if indented, trimmed.hasPrefix("at ") || trimmed.hasPrefix("File \"") || trimmed.hasPrefix("...") {
            return true
        }
        if indented, trimmed.range(of: #"\.\w+:\d+"#, options: .regularExpression) != nil { return true }
        return text.hasPrefix("goroutine ") || text.hasPrefix("Caused by:")
    }

    /// Error lines with their stack frames and `errorContextLines` of context
    /// on both sides, in order, without duplicates.
    static func errorSlices(_ entries: [LogEntry]) -> [LogEntry] {
        var include = [Bool](repeating: false, count: entries.count)
        var index = 0
        while index < entries.count {
            guard isError(entries[index].text) else { index += 1; continue }
            var end = index
            var frames = 0
            while end + 1 < entries.count, frames < maximumStackFrames, isStackFrame(entries[end + 1].text) {
                end += 1
                frames += 1
            }
            let lower = max(0, index - errorContextLines)
            let upper = min(entries.count - 1, end + errorContextLines)
            for i in lower...upper { include[i] = true }
            index = end + 1
        }
        return entries.indices.filter { include[$0] }.map { entries[$0] }
    }

    // MARK: File format

    private static let writeFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let readFormatters: [ISO8601DateFormatter] = {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return [fractional, plain]
    }()

    /// One line of the on-disk log: `2026-12-16T10:04:05.123Z text`.
    public static func fileLine(_ text: String, at time: Date) -> String {
        "\(fileStamp(time)) \(text)\n"
    }

    /// The timestamp that starts a log file line, without the space.
    public static func fileStamp(_ time: Date) -> String {
        writeFormatter.string(from: time)
    }

    /// Parses a log file line. Older files stamped only `HH:mm:ss`: those get
    /// the date of `fallback` (the file's modification time), the day before
    /// when that would land in the future. Unstamped lines get `fallback`.
    public static func parseFileLine(
        _ line: String,
        fallback: Date,
        calendar: Calendar = .current
    ) -> (time: Date, text: String) {
        guard let space = line.firstIndex(of: " ") else { return (fallback, line) }
        let stamp = String(line[..<space])
        let text = String(line[line.index(after: space)...])
        for formatter in readFormatters {
            if let date = formatter.date(from: stamp) { return (date, text) }
        }
        let parts = stamp.split(separator: ":")
        if stamp.count == 8, parts.count == 3,
           let hour = Int(parts[0]), let minute = Int(parts[1]), let second = Int(parts[2]),
           var date = calendar.date(bySettingHour: hour, minute: minute, second: second, of: fallback) {
            if date > fallback.addingTimeInterval(60) {
                date = calendar.date(byAdding: .day, value: -1, to: date) ?? date
            }
            return (date, text)
        }
        return (fallback, line)
    }
}

// MARK: - Events

public enum PortlyEventType: String, Codable, CaseIterable {
    case started, healthy, unhealthy, crashed, restarted, stopped, failed
    case idleStopped, memoryRestart, startupTimeout, diagnosis
    case tempSucceeded, tempFailed, tempTimedOut
}

public struct PortlyEvent: Codable, Hashable {
    public var seq: Int
    public var time: Date
    /// "project/server", "Temporary/name" for temporary jobs.
    public var server: String
    public var serverID: String
    public var type: PortlyEventType
    public var message: String

    public init(seq: Int, time: Date, server: String, serverID: String, type: PortlyEventType, message: String) {
        self.seq = seq
        self.time = time
        self.server = server
        self.serverID = serverID
        self.type = type
        self.message = message
    }
}

public struct EventsResponse: Codable {
    public var events: [PortlyEvent]
    /// Pass back as `after` to receive only newer events.
    public var nextSeq: Int

    public init(events: [PortlyEvent], nextSeq: Int) {
        self.events = events
        self.nextSeq = nextSeq
    }
}

/// Fixed-size history of lifecycle events. Not thread-safe: the app keeps it
/// on the main thread.
public struct EventRing {
    public static let defaultCapacity = 2_000
    /// Longest a `GET /events` long-poll may hold the connection.
    public static let maximumWaitSeconds = 60

    public let capacity: Int
    public private(set) var events: [PortlyEvent] = []
    public private(set) var lastSeq = 0

    public init(capacity: Int = EventRing.defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    @discardableResult
    public mutating func append(
        server: String, serverID: String, type: PortlyEventType, message: String, at time: Date = Date()
    ) -> PortlyEvent {
        lastSeq += 1
        let event = PortlyEvent(seq: lastSeq, time: time, server: server, serverID: serverID, type: type, message: message)
        events.append(event)
        if events.count > capacity { events.removeFirst(events.count - capacity) }
        return event
    }

    /// Events after `seq` (all of them when `seq` is from an earlier run),
    /// optionally for one server.
    public func response(after seq: Int, serverID: String? = nil) -> EventsResponse {
        let cursor = seq > lastSeq ? 0 : seq
        let matching = events.filter { $0.seq > cursor && (serverID == nil || $0.serverID == serverID) }
        return EventsResponse(events: matching, nextSeq: lastSeq)
    }
}

/// `portly events --until`: decides when waiting is over.
public enum EventUntil: String, CaseIterable {
    case healthy, failed, stopped

    public enum Outcome: Equatable {
        case reached
        /// The server reached a state that rules the target out.
        case failed(String)
    }

    static let failureTypes: Set<PortlyEventType> = [.failed, .tempFailed, .tempTimedOut]
    /// Final stops only: the stop half of a restart is never reported.
    static let stopTypes: Set<PortlyEventType> = [.stopped, .idleStopped, .tempSucceeded]

    public func evaluate(_ type: PortlyEventType) -> Outcome? {
        switch self {
        case .healthy:
            if type == .healthy { return .reached }
            if EventUntil.failureTypes.contains(type) || EventUntil.stopTypes.contains(type) {
                return .failed("reached \(type.rawValue)")
            }
        case .failed:
            if EventUntil.failureTypes.contains(type) { return .reached }
        case .stopped:
            if EventUntil.stopTypes.contains(type) { return .reached }
            if EventUntil.failureTypes.contains(type) { return .failed("reached \(type.rawValue)") }
        }
        return nil
    }

    /// The current state already settles it (kubectl-wait semantics).
    public func evaluate(_ status: ServerStatus) -> Outcome? {
        switch self {
        case .healthy:
            if status.state == .running, status.healthy { return .reached }
            if status.state == .failed { return .failed("is failed") }
            if status.state == .stopped { return .failed("is stopped (start it first)") }
        case .failed:
            if status.state == .failed { return .reached }
        case .stopped:
            if status.state == .stopped { return .reached }
            if status.state == .failed { return .failed("is failed") }
        }
        return nil
    }
}
