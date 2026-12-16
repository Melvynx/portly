import Foundation

extension PortlyAPI {
    /// Body of `POST /ensure`. `server` is optional: the project's only server,
    /// or its unique `web`/`dev` server, is picked when omitted.
    public struct EnsureRequest: Codable {
        public var path: String
        public var server: String?
        public var timeout: Int?

        public init(path: String, server: String? = nil, timeout: Int? = nil) {
            self.path = path
            self.server = server
            self.timeout = timeout
        }
    }

    /// Answer of `GET /wait` and `POST /ensure`.
    public struct ReadinessResponse: Codable {
        /// "project/server".
        public var server: String
        /// The local hostname URL when one is published, else http://localhost:<port>.
        public var url: String?
        public var state: ServerState
        public var ready: Bool
        /// True when the server was already healthy and nothing was started.
        public var reused: Bool
        /// Milliseconds from launch to the first healthy probe, or elapsed so far.
        public var startupMs: Int?
        public var diagnosis: String?
        /// Last 40 log lines.
        public var logTail: [String]

        public init(
            server: String, url: String?, state: ServerState, ready: Bool, reused: Bool,
            startupMs: Int?, diagnosis: String?, logTail: [String]
        ) {
            self.server = server
            self.url = url
            self.state = state
            self.ready = ready
            self.reused = reused
            self.startupMs = startupMs
            self.diagnosis = diagnosis
            self.logTail = logTail
        }

        /// 0 ready, 1 failed or stopped, 124 still starting when the wait ended.
        public var exitCode: Int32 {
            if ready { return 0 }
            switch state {
            case .failed, .stopped: return 1
            case .starting, .restarting, .unhealthy, .running: return 124
            }
        }
    }

    public static let readinessLogTailLines = 40
    public static let defaultReadinessTimeoutSeconds = 120
    /// Long-polls are capped so a forgotten client never pins a connection.
    public static let maximumReadinessTimeoutSeconds = 3_600
}

/// Picks the configured server `portly ensure` should bring up for a folder.
public enum EnsureResolver {
    public struct Failure: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
        public init(_ message: String) { self.message = message }
    }

    public struct Match: Equatable {
        public let project: Project
        public let server: ServerConfig

        public var target: String { "\(project.name)/\(server.name)" }
    }

    /// Resolves the project from `path` (the deepest project root or server
    /// directory containing it, symlinks resolved), then the server: `server`
    /// when given, else the only server, else a unique `web` or `dev`.
    /// A server directory deeper than its project root selects that server.
    public static func resolve(path: String, server: String?, in config: PortlyConfig) -> Result<Match, Failure> {
        let wanted = server?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        // "project/server" or a server id is explicit enough on its own.
        if let wanted, wanted.contains("/") || config.server(id: wanted) != nil {
            do {
                if let hit = try config.resolveServer(wanted) {
                    return .success(Match(project: hit.project, server: hit.server))
                }
                return .failure(Failure("No server matching '\(wanted)'"))
            } catch {
                return .failure(Failure(error.localizedDescription))
            }
        }

        let target = canonical(path)
        var best: (depth: Int, project: Project, servers: [ServerConfig])?
        for project in config.projects {
            let root = canonical(project.root)
            var scopes: [(dir: String, servers: [ServerConfig])] = [(root, [])]
            for candidate in project.servers {
                let dir = canonical(directory(of: candidate, root: project.root))
                if dir == root { continue }
                if let index = scopes.firstIndex(where: { $0.dir == dir }) {
                    scopes[index].servers.append(candidate)
                } else {
                    scopes.append((dir, [candidate]))
                }
            }
            for scope in scopes where contains(scope.dir, target) {
                let depth = scope.dir.count
                if best == nil || depth > best!.depth {
                    best = (depth, project, scope.servers)
                }
            }
        }
        guard let best else {
            return .failure(Failure(
                "No Portly project contains \(target). Register it: portly add-project --name <name> --path \(target)"
            ))
        }
        let project = best.project

        if let wanted {
            if let hit = project.servers.first(where: { $0.name.caseInsensitiveCompare(wanted) == .orderedSame }) {
                return .success(Match(project: project, server: hit))
            }
            return .failure(Failure(
                "\(project.name) has no server named '\(wanted)'. Servers: \(candidates(project, project.servers))"
            ))
        }
        if best.servers.count == 1 {
            return .success(Match(project: project, server: best.servers[0]))
        }
        let pool = best.servers.isEmpty ? project.servers : best.servers
        if pool.isEmpty {
            return .failure(Failure(
                "\(project.name) has no servers. Add one: portly add-server --project \(project.name) --name web --command '<command>' --port <port>"
            ))
        }
        if pool.count == 1 {
            return .success(Match(project: project, server: pool[0]))
        }
        let preferred = pool.filter { ["web", "dev"].contains($0.name.lowercased()) }
        if preferred.count == 1 {
            return .success(Match(project: project, server: preferred[0]))
        }
        return .failure(Failure(
            "\(project.name) has several servers: \(candidates(project, pool)). Pass one: portly ensure <server>"
        ))
    }

    /// Absolute, tilde-expanded, standardized path with symlinks resolved
    /// through the deepest existing ancestor, so /tmp and /private/tmp agree.
    public static func canonical(_ path: String) -> String {
        var absolute = NSString(string: path).expandingTildeInPath
        if !absolute.hasPrefix("/") {
            absolute = FileManager.default.currentDirectoryPath + "/" + absolute
        }
        absolute = NSString(string: absolute).standardizingPath
        var existing = absolute
        var rest: [String] = []
        while existing != "/" {
            if let resolved = realpath(existing, nil) {
                defer { free(resolved) }
                var result = String(cString: resolved)
                for component in rest.reversed() {
                    result = result == "/" ? "/" + component : result + "/" + component
                }
                return result
            }
            rest.append(NSString(string: existing).lastPathComponent)
            existing = NSString(string: existing).deletingLastPathComponent
            if existing.isEmpty { break }
        }
        return absolute
    }

    private static func directory(of server: ServerConfig, root: String) -> String {
        guard let dir = server.directory, !dir.isEmpty else { return root }
        if dir.hasPrefix("/") || dir.hasPrefix("~") { return dir }
        return NSString(string: NSString(string: root).expandingTildeInPath).appendingPathComponent(dir)
    }

    private static func contains(_ dir: String, _ path: String) -> Bool {
        if path == dir { return true }
        let prefix = dir.hasSuffix("/") ? dir : dir + "/"
        return path.hasPrefix(prefix)
    }

    private static func candidates(_ project: Project, _ servers: [ServerConfig]) -> String {
        servers.map { "\(project.name)/\($0.name)" }.joined(separator: ", ")
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
