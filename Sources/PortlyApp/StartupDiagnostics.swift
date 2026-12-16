import Foundation

/// A deterministic explanation for a server that failed or is stuck starting.
/// `priority` decides which cause wins when several lines match: a specific
/// root cause (missing module, port in use) beats the generic wrapper error a
/// package manager prints after it (ELIFECYCLE).
struct StartupDiagnosis: Equatable {
    enum Kind: String {
        case portMoved
        case urlPortMismatch
        case portDrift
        case portInUse
        case commandNotFound
        case missingScript
        case missingModule
        case missingEnv
        case databaseUnreachable
        case dependencyDown
        case permissionDenied
        case compileFailed
        case pnpmError
        case scriptFailed
    }

    let kind: Kind
    let message: String
    let priority: Int
    /// The port the server left (portMoved) or reports (urlPortMismatch).
    var port: Int?
}

/// Pure matcher for known startup failure signatures in sanitized log lines.
/// The Go daemon mirrors it in cli/diagnostics.go: keep messages identical.
enum StartupDiagnostics {
    /// Returns the diagnosis a single output line proves, or nil.
    /// `configuredPort` is the port Portly health-checks.
    static func match(line raw: String, configuredPort: Int?) -> StartupDiagnosis? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, !line.hasPrefix("[portly]") else { return nil }
        let lower = line.lowercased()

        // Vite / Next.js: "Port 5173 is in use, trying another one...",
        // "Port 3000 is in use, trying 3001 instead.", "using available port 3001".
        if let busy = firstInt(in: line, pattern: #"[Pp]ort (\d+) is (?:already )?in use"#) {
            if let next = firstInt(in: line, pattern: #"trying (\d+) instead|using available port (\d+)"#) {
                return StartupDiagnosis(
                    kind: .portMoved,
                    message: "moved to \(next) because \(busy) is in use — free \(busy) or pin the port (--port $PORT, strictPort)",
                    priority: 90,
                    port: busy
                )
            }
            if lower.contains("trying another") {
                return StartupDiagnosis(
                    kind: .portMoved,
                    message: "Vite left \(busy) because it is in use — free \(busy) or set --port $PORT --strictPort",
                    priority: 90,
                    port: busy
                )
            }
            return portInUse(busy)
        }

        // A dev server announcing its URL on another port than the configured one.
        if let configuredPort,
           let announced = firstInt(
               in: line,
               pattern: #"(?:Local|Network|ready|started server on|listening on)[^\n]*?https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?\]):(\d+)"#,
               options: [.caseInsensitive]
           ),
           announced != configuredPort {
            return StartupDiagnosis(
                kind: .urlPortMismatch,
                message: "the server listens on \(announced), not the configured port \(configuredPort) — make the command honor PORT (--port $PORT) or set the server port to \(announced)",
                priority: 88,
                port: announced
            )
        }

        if line.contains("EADDRINUSE") || lower.contains("address already in use") {
            if let port = firstInt(in: line, pattern: #":(\d{2,5})\b"#) ?? configuredPort {
                return portInUse(port)
            }
            return StartupDiagnosis(
                kind: .portInUse,
                message: "a port the server needs is already in use (EADDRINUSE) — stop the other process or change the port",
                priority: 85
            )
        }

        if let command = firstString(in: line, pattern: #"command not found: ([^\s'"]+)"#)
            ?? firstString(
                in: line,
                pattern: #"^(?:/bin/|/usr/bin/(?:env )?)?(?:z|ba|da)?sh: (?:line )?(?:\d+: )?([^\s:'"]+): (?:command )?not found"#
            ) {
            return StartupDiagnosis(
                kind: .commandNotFound,
                message: "command not found: \(command) — install dependencies (npm/pnpm/bun install) or fix the command and PATH",
                priority: 80
            )
        }

        if lower.contains("missing script") {
            let script = firstString(in: line, pattern: #"[Mm]issing script:?\s*["'`]?([\w:.\-]+)"#)
            let name = script.map { "\"\($0)\"" } ?? "for this command"
            return StartupDiagnosis(
                kind: .missingScript,
                message: "package.json has no script \(name) — fix the server command or add the script",
                priority: 80
            )
        }

        if line.contains("Cannot find module") || line.contains("MODULE_NOT_FOUND")
            || line.contains("Cannot find package") {
            let module = firstString(in: line, pattern: #"Cannot find (?:module|package) ['"]([^'"]+)['"]"#)
            let what = module.map { "module '\($0)' is missing" } ?? "a module is missing (MODULE_NOT_FOUND)"
            return StartupDiagnosis(
                kind: .missingModule,
                message: "\(what) — run the package install (npm/pnpm/bun install) in the project",
                priority: 75
            )
        }

        if let name = firstString(in: line, pattern: #"Environment variable not found: ([A-Za-z_][A-Za-z0-9_]*)"#)
            ?? firstString(
                in: line,
                pattern: #"[Mm]issing (?:required )?env(?:ironment)?(?: var(?:iable)?)?s?:?\s*["'`]?([A-Z][A-Z0-9_]{2,})"#
            )
            ?? firstString(
                in: line,
                pattern: #"process\.env\.([A-Za-z_][A-Za-z0-9_]*) is not defined|\b([A-Z][A-Z0-9]*_[A-Z0-9_]+) is not defined"#
            ) {
            return StartupDiagnosis(
                kind: .missingEnv,
                message: "environment variable \(name) is not set — add it to .env or the server's env",
                priority: 70
            )
        }

        if lower.contains("invalid environment variables") {
            return StartupDiagnosis(
                kind: .missingEnv,
                message: "environment variables are missing or invalid — check .env against the env schema",
                priority: 70
            )
        }

        if line.contains("P1001") || line.contains("Can't reach database server") {
            let target = firstString(in: line, pattern: #"database server at [`'"]?([^`'"\s]+)"#)
            let at = target.map { " at \($0)" } ?? ""
            return StartupDiagnosis(
                kind: .databaseUnreachable,
                message: "Prisma cannot reach the database\(at) (P1001) — start the database or fix DATABASE_URL",
                priority: 70
            )
        }

        if line.contains("ECONNREFUSED") {
            let target = firstString(in: line, pattern: #"ECONNREFUSED\s+([\w.\-]+:\d+|\[[0-9a-fA-F:]+\]:\d+)"#)
            let at = target.map { " (\($0))" } ?? ""
            return StartupDiagnosis(
                kind: .dependencyDown,
                message: "a dependency refused the connection\(at) — start the database or service it needs",
                priority: 60
            )
        }

        if lower.contains("permission denied") || line.contains("EACCES") {
            return StartupDiagnosis(
                kind: .permissionDenied,
                message: "permission denied — check file permissions, or use a port above 1024",
                priority: 60
            )
        }

        if line.contains("Failed to compile") {
            return StartupDiagnosis(
                kind: .compileFailed,
                message: "the app failed to compile — fix the error printed above it in the logs",
                priority: 50
            )
        }

        if let code = firstString(in: line, pattern: #"\b(ERR_PNPM_[A-Z_]+)"#) {
            return StartupDiagnosis(
                kind: .pnpmError,
                message: "pnpm failed (\(code)) — see the log tail",
                priority: 30
            )
        }

        if line.contains("ELIFECYCLE") {
            return StartupDiagnosis(
                kind: .scriptFailed,
                message: "the package script exited with an error (ELIFECYCLE) — the cause is in the lines above",
                priority: 20
            )
        }
        return nil
    }

    /// Diagnosis for a process tree listening elsewhere than the configured port.
    static func portDrift(configuredPort: Int, otherPorts: [Int]) -> StartupDiagnosis? {
        guard !otherPorts.isEmpty else { return nil }
        let list = otherPorts.map(String.init).joined(separator: ", ")
        let suggestion = otherPorts.count == 1 ? " or set the server port to \(list)" : ""
        return StartupDiagnosis(
            kind: .portDrift,
            message: "the process listens on \(list), not the configured port \(configuredPort) — make the command honor PORT (--port $PORT)\(suggestion)",
            priority: 89,
            port: otherPorts.first
        )
    }

    /// Port already owned by another process before Portly could spawn.
    static func occupied(port: Int, by command: String, pid: Int32) -> StartupDiagnosis {
        StartupDiagnosis(
            kind: .portInUse,
            message: "port \(port) is already used by \(command) (pid \(pid)) — stop it or run portly take-over",
            priority: 95,
            port: port
        )
    }

    /// Keeps the more specific cause. A Vite "port in use" line followed by its
    /// "Local:" URL becomes one sentence naming both ports.
    static func combine(_ current: StartupDiagnosis?, _ new: StartupDiagnosis) -> StartupDiagnosis {
        guard let current else { return new }
        if current.kind == .portMoved, new.kind == .urlPortMismatch,
           let from = current.port, let to = new.port, from != to {
            let vite = current.message.hasPrefix("Vite")
            let label = vite ? "Vite" : "The server"
            let flags = vite ? "set --port $PORT or strictPort" : "pin the port with --port $PORT"
            return StartupDiagnosis(
                kind: .portMoved,
                message: "\(label) moved to \(to) because \(from) is in use — \(flags)",
                priority: current.priority,
                port: from
            )
        }
        return new.priority > current.priority ? new : current
    }

    // MARK: - Helpers

    private static func portInUse(_ port: Int) -> StartupDiagnosis {
        StartupDiagnosis(
            kind: .portInUse,
            message: "port \(port) is already in use — stop the other process (portly port \(port)) or change the port",
            priority: 85,
            port: port
        )
    }

    private static var regexCache: [String: NSRegularExpression] = [:]
    private static let cacheLock = NSLock()

    private static func regex(_ pattern: String, _ options: NSRegularExpression.Options) -> NSRegularExpression? {
        let key = "\(options.rawValue)|\(pattern)"
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = regexCache[key] { return cached }
        let compiled = try? NSRegularExpression(pattern: pattern, options: options)
        regexCache[key] = compiled
        return compiled
    }

    /// First non-empty capture group of the first match.
    private static func firstString(
        in line: String,
        pattern: String,
        options: NSRegularExpression.Options = []
    ) -> String? {
        guard let re = regex(pattern, options) else { return nil }
        let range = NSRange(line.startIndex..., in: line)
        guard let match = re.firstMatch(in: line, range: range) else { return nil }
        for group in 1..<max(1, match.numberOfRanges) {
            let r = match.range(at: group)
            if r.location != NSNotFound, let swiftRange = Range(r, in: line), !swiftRange.isEmpty {
                return String(line[swiftRange])
            }
        }
        return nil
    }

    private static func firstInt(
        in line: String,
        pattern: String,
        options: NSRegularExpression.Options = []
    ) -> Int? {
        firstString(in: line, pattern: pattern, options: options).flatMap { Int($0) }
    }
}

/// What the log queue needs to match lines without touching main-thread state.
final class DiagnosticGate {
    private let lock = NSLock()
    private var enabled = false
    private var port: Int?
    private var generation = 0

    func update(enabled: Bool, port: Int?, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        self.enabled = enabled
        self.port = port
        self.generation = generation
    }

    /// Nil once the current launch turned healthy.
    func snapshot() -> (port: Int?, generation: Int)? {
        lock.lock()
        defer { lock.unlock() }
        return enabled ? (port, generation) : nil
    }
}
