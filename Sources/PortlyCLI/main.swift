import ArgumentParser
import Darwin
import Foundation
import PortlyCore

// MARK: - Shared helpers

struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Print raw JSON instead of a human summary.")
    var json = false

    @Option(name: .long, help: "Override the control API port.")
    var apiPort: Int?
}

func client(_ options: GlobalOptions) -> PortlyClient {
    PortlyClient(port: options.apiPort)
}

func emit<T: Codable>(_ value: T, json: Bool, human: (T) -> String) {
    if json {
        let data = (try? PortlyAPI.encoder().encode(value)) ?? Data()
        print(String(decoding: data, as: UTF8.self))
    } else {
        print(human(value))
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("Error: " + message + "\n").utf8))
    exit(1)
}

extension ServerStatus {
    var stateGlyph: String {
        if timedOut == true { return "✕" }
        if temporary == true, finishedAt != nil, lastExitCode == 0 { return "✓" }
        switch state {
        case .running: return "●"
        case .starting, .restarting: return "◐"
        case .unhealthy: return "◍"
        case .failed: return "✕"
        case .stopped: return "○"
        }
    }

    var detailedLine: String {
        let port = self.port.map { ":\($0)" } ?? ""
        let duration = startedAt.map { started in
            let end = finishedAt ?? Date()
            return " \(finishedAt == nil ? "up" : "duration") \(Int(end.timeIntervalSince(started)))s"
        } ?? ""
        let restarts = restartCount > 0 ? " restarts:\(restartCount)" : ""
        let cpu = cpuPercent.map { " cpu:\($0.formatted(.number.precision(.fractionLength(1))))%" } ?? ""
        let memory = memoryBytes.map { " footprint:\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory))" } ?? ""
        let resident = residentMemoryBytes.map { " resident:\(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .memory))" } ?? ""
        let processes = processCount.map { " processes:\($0)" } ?? ""
        let outcome: String
        if timedOut == true {
            outcome = "timed-out"
        } else if temporary == true, finishedAt != nil, lastExitCode == 0 {
            outcome = "succeeded"
        } else {
            outcome = state.rawValue
        }
        let timeout = timeoutSeconds.map { " timeout:\(TemporaryTimeout.display($0))" } ?? ""
        let exitCode = lastExitCode.map { " exit:\($0)" } ?? ""
        let address = hostname.flatMap { _ in url }.map { " \($0)" } ?? ""
        let issue = urlError.map { " [\($0)]" } ?? ""
        return "  \(stateGlyph) \(name)\(port)\(address)\(issue)  \(outcome)\(duration)\(timeout)\(exitCode)\(cpu)\(memory)\(resident)\(processes)\(restarts)\(idleSummary)"
    }

    var idleSummary: String {
        if state == .stopped, let stoppedAt = idleStoppedAt {
            return " idle-stopped:\(stoppedAt.formatted(date: .omitted, time: .shortened))"
        }
        guard let idleTimeoutSeconds else { return "" }
        let quiet = lastActivityAt.map { " quiet:\(TemporaryTimeout.display(max(0, Int(Date().timeIntervalSince($0)))))" } ?? ""
        return " idle-stop:\(TemporaryTimeout.display(idleTimeoutSeconds))\(quiet)"
    }
}

private struct NamedServerStatus {
    let name: String
    let status: ServerStatus
}

private func namedServers(in status: PortlyStatus) -> [NamedServerStatus] {
    let projectServers = status.projects.flatMap { project in
        project.servers.map { NamedServerStatus(name: "\(project.name)/\($0.name)", status: $0) }
    }
    let temporaryServers = status.temporaryServers.map {
        NamedServerStatus(name: "Temporary/\($0.name)", status: $0)
    }
    return projectServers + temporaryServers
}

private func compactLine(_ item: NamedServerStatus, nameWidth: Int) -> String {
    let server = item.status
    let name = item.name.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
    let port = server.port.map { ":\($0)" } ?? "no port"

    switch server.state {
    case .running:
        let issue = server.urlError.map { " — \($0)" } ?? ""
        return "\(server.stateGlyph) \(name)  \(port)\(issue)"
    case .starting, .restarting:
        return "\(server.stateGlyph) \(name)  \(port)  \(server.state.rawValue)"
    case .unhealthy, .failed:
        let error = server.lastError.map { message -> String in
            let normalized = message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let concise = normalized.count > 100 ? String(normalized.prefix(97)) + "…" : normalized
            return concise.isEmpty ? "" : " — \(concise)"
        } ?? ""
        return "\(server.stateGlyph) \(name)  \(port)  \(server.state.rawValue)\(error)"
    case .stopped:
        return "\(server.stateGlyph) \(name)  \(port)  stopped"
    }
}

func renderCompact(_ status: PortlyStatus) -> String {
    let servers = namedServers(in: status)
    guard !servers.isEmpty else {
        return "No servers configured. Use 'portly temp' for one-off work, or add a project for long-lived services."
    }

    let runningCount = servers.filter { $0.status.state == .running }.count
    let transitioningCount = servers.filter { [.starting, .restarting].contains($0.status.state) }.count
    let problemCount = servers.filter { [.unhealthy, .failed].contains($0.status.state) }.count
    let completedCount = servers.filter {
        $0.status.temporary == true && $0.status.finishedAt != nil && $0.status.lastExitCode == 0
    }.count
    let stoppedCount = servers.filter {
        $0.status.state == .stopped && !($0.status.temporary == true && $0.status.finishedAt != nil)
    }.count
    let visible = servers.filter { $0.status.state != .stopped }

    var summary = ["\(runningCount) running"]
    if transitioningCount > 0 {
        summary.append("\(transitioningCount) starting")
    }
    summary.append("\(problemCount) problem\(problemCount == 1 ? "" : "s")")
    if completedCount > 0 {
        summary.append("\(completedCount) completed")
    }
    summary.append("\(stoppedCount) stopped")

    guard !visible.isEmpty else {
        return summary.joined(separator: " · ") + "\n\nNo active servers."
    }

    let nameWidth = visible.map(\.name.count).max() ?? 0
    let lines = visible.map { compactLine($0, nameWidth: nameWidth) }
    return [summary.joined(separator: " · "), "", lines.joined(separator: "\n")].joined(separator: "\n")
}

func renderDetailed(_ status: PortlyStatus) -> String {
    guard !status.projects.isEmpty || !status.temporaryServers.isEmpty else {
        return "Nothing running yet. Use 'portly temp' for small one-off work, or add a project for long-lived services."
    }
    var out: [String] = []
    for project in status.projects {
        let limit = project.effectiveMemoryLimitBytes.map { MemorySize.display($0) } ?? "off"
        let source = project.memoryLimitMode == .inherit ? "global" : project.memoryLimitMode.rawValue
        out.append("\(project.name)  (\(project.id))  memory-limit:\(limit) [\(source)]")
        if let restartedAt = project.lastMemoryRestartAt, let usage = project.lastMemoryRestartBytes {
            out.append("  ↻ memory guard restarted at \(restartedAt.formatted()) using \(MemorySize.display(usage))")
        }
        if project.servers.isEmpty {
            out.append("  no servers")
        } else {
            out.append(contentsOf: project.servers.map(\.detailedLine))
        }
        out.append("")
    }
    if !status.temporaryServers.isEmpty {
        out.append("Temporary")
        out.append(contentsOf: status.temporaryServers.map(\.detailedLine))
    }
    return out.joined(separator: "\n").trimmingCharacters(in: .newlines)
}

// MARK: - Root

struct Portly: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "portly",
        abstract: "Control Portly, the macOS dev server manager.",
        discussion: """
        Portly keeps local dev servers running on fixed ports, restarts them when \
        they crash, and exposes everything through this CLI so an agent can drive it.

        Every command starts Portly.app if it is not already running.
        """,
        version: portlyVersion,
        subcommands: [
            Status.self, Start.self, Stop.self, Restart.self, Action.self, Logs.self,
            Temp.self, Wait.self, AddProject.self, AddServer.self, UpdateServer.self,
            MemoryLimit.self, IdleTimeoutCommand.self, Remove.self, TakeOver.self, Port.self, KillPort.self, Open.self, Quit.self, Forever.self, Config.self,
            DoctorCommand.self, Ensure.self, Events.self,
        ],
        defaultSubcommand: Status.self
    )
}

// MARK: - Status

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show active servers and problems compactly.",
        discussion: "Use --details for every configured server, IDs, uptime, and resource metrics. --json always returns the complete machine-readable status.",
        aliases: ["list", "ls"]
    )

    @OptionGroup var options: GlobalOptions

    @Flag(name: .long, help: "Show every configured server, IDs, uptime, and resource metrics.")
    var details = false

    @Flag(name: .long, help: "Only the project(s) containing the current directory.")
    var here = false

    @Option(name: .long, help: "Only this project.")
    var project: String?

    @Flag(name: .long, help: "Only servers that failed, are unhealthy, crash-loop, start slowly, or lost their directory.")
    var problems = false

    @Option(name: .long, help: "Only this server (name, id, or project/server).")
    var server: String?

    func run() throws {
        var params: [String] = []
        if here { params.append("path=\(queryEscape(FileManager.default.currentDirectoryPath))") }
        if let project { params.append("project=\(queryEscape(project))") }
        if problems { params.append("problems=1") }
        if let server { params.append("server=\(queryEscape(server))") }
        let path = params.isEmpty ? "status" : "status?" + params.joined(separator: "&")
        do {
            let status = try client(options).get(path, as: PortlyStatus.self)
            emit(status, json: options.json) { status in
                if problems { return renderProblems(status) }
                if here, status.projects.isEmpty, status.temporaryServers.isEmpty {
                    return "No Portly project contains \(FileManager.default.currentDirectoryPath)."
                }
                return details ? renderDetailed(status) : renderCompact(status)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

/// Percent-encodes a query value, including the `&`, `=`, `+`, `#` and `?`
/// that `.urlQueryAllowed` lets through.
func queryEscape(_ value: String) -> String {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+#?")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
}

func renderProblems(_ status: PortlyStatus) -> String {
    let servers = namedServers(in: status)
    guard !servers.isEmpty else { return "No problems." }
    var out = ["\(servers.count) problem\(servers.count == 1 ? "" : "s")", ""]
    for item in servers {
        let port = item.status.port.map { ":\($0)" } ?? "no port"
        out.append("\(item.status.stateGlyph) \(item.name)  \(port)  \(item.status.problem ?? item.status.state.rawValue)")
        if let diagnosis = item.status.diagnosis, !diagnosis.isEmpty {
            out.append("    diagnosis: \(diagnosis)")
        }
    }
    out.append("")
    out.append("Next: portly logs <project/server> --errors")
    return out.joined(separator: "\n")
}

/// One JSON object per line, for --jsonl streams.
func compactJSON<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return String(decoding: (try? encoder.encode(value)) ?? Data(), as: UTF8.self)
}

/// Flushes after every line so a pipe sees follow output immediately.
func printFlushed(_ line: String) {
    print(line)
    fflush(stdout)
}

// MARK: - Lifecycle

struct TargetOptions: ParsableArguments {
    @Argument(help: "Server name or id. Use \"project/server\" to disambiguate.")
    var server: String?

    @Option(name: .long, help: "Act on every server in this project instead.")
    var project: String?
}

private func runAction(_ path: String, _ target: TargetOptions, _ options: GlobalOptions, all: Bool = false) {
    let body = PortlyAPI.TargetRequest(server: target.server, project: target.project, all: all ? true : nil)
    do {
        let response = try client(options).post(path, body, as: PortlyAPI.ActionResponse.self)
        emit(response, json: options.json) { $0.message }
    } catch {
        fail(error.localizedDescription)
    }
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start a server, or a whole project.",
        discussion: "With --wait, block until the server is healthy and print its URL. Exit codes: 0 ready, 1 failed, 124 timeout."
    )
    @OptionGroup var target: TargetOptions
    @OptionGroup var options: GlobalOptions

    @Flag(name: .long, help: "Wait until the server is healthy, failed, or --timeout passed.")
    var wait = false

    @Option(name: .long, help: "Seconds to wait with --wait.")
    var timeout = PortlyAPI.defaultReadinessTimeoutSeconds

    func run() throws {
        guard target.server != nil || target.project != nil else {
            fail("Pass a server name, or --project <name>.")
        }
        if wait {
            guard let server = target.server, target.project == nil else {
                fail("--wait needs one server, not --project.")
            }
            startAndWait(server: server, timeout: timeout, options: options)
        }
        runAction("start", target, options)
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a server, a project, or everything.")
    @OptionGroup var target: TargetOptions
    @OptionGroup var options: GlobalOptions

    @Flag(name: .long, help: "Stop every server Portly manages.")
    var all = false

    func run() throws {
        guard all || target.server != nil || target.project != nil else {
            fail("Pass a server name, --project <name>, or --all.")
        }
        runAction("stop", target, options, all: all)
    }
}

struct Restart: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Restart a server or a project.")
    @OptionGroup var target: TargetOptions
    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard target.server != nil || target.project != nil else {
            fail("Pass a server name, or --project <name>.")
        }
        runAction("restart", target, options)
    }
}

struct Action: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "action",
        abstract: "Run a configured server action without restarting the server."
    )

    @Argument(help: "Server name or id. Use project/server to disambiguate.")
    var server: String

    @Argument(help: "Configured action name, for example clear-cache.")
    var action: String

    @Option(name: .long, help: "Maximum runtime, for example 30s, 10m, or 2h.")
    var timeout = "30m"

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard let timeoutSeconds = TemporaryTimeout.parse(timeout) else {
            fail("Bad --timeout '\(timeout)'. Use 30s, 10m, 2h, or seconds up to 7 days")
        }
        let body = PortlyAPI.RunServerActionRequest(
            server: server,
            action: action,
            timeoutSeconds: timeoutSeconds
        )
        do {
            let job = try client(options).post("actions/run", body, as: TemporaryJobStatus.self)
            emit(job, json: options.json) { $0.id }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Logs

struct Logs: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print the recent output of a server.",
        discussion: """
        Filters combine: --since 5m --errors --grep db. --errors keeps error lines \
        (error, exception, ERR!, Traceback, panic, failed, ✖, ⨯) with their stack frames \
        and 2 lines of context. --follow keeps printing new lines until Ctrl-C. \
        --jsonl prints one {seq, time, text} object per line.
        """
    )

    @Argument(help: "Server name or id.")
    var server: String

    @Option(name: [.customShort("n"), .customLong("lines"), .customShort("t"), .customLong("tail")], help: "Number of lines to show (default 200).")
    var lines: Int?

    @Option(name: .long, help: "Only lines newer than a duration such as 30s, 5m or 2h.")
    var since: String?

    @Flag(name: .customLong("since-restart"), help: "Only lines since the last start or restart.")
    var sinceRestart = false

    @Flag(name: .long, help: "Only error lines, with stack frames and 2 lines of context.")
    var errors = false

    @Option(name: .long, help: "Only lines containing this text (case-insensitive).")
    var grep: String?

    @Flag(name: [.customShort("f"), .long], help: "Keep printing new lines until Ctrl-C.")
    var follow = false

    @Flag(name: .long, help: "One JSON object per line.")
    var jsonl = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var filters = ["server=\(queryEscape(server))"]
        if let since {
            guard let seconds = TemporaryTimeout.parse(since) else {
                fail("Bad --since '\(since)'. Use 30s, 5m, 2h, or seconds")
            }
            filters.append("since=\(Int(Date().timeIntervalSince1970) - seconds)")
        }
        if sinceRestart { filters.append("sinceRestart=1") }
        if errors { filters.append("errors=1") }
        if let grep, !grep.isEmpty { filters.append("grep=\(queryEscape(grep))") }
        let streaming = jsonl || (follow && options.json)

        func show(_ response: PortlyAPI.LogsResponse) {
            if let entries = response.entries {
                entries.forEach { printFlushed(streaming ? compactJSON($0) : $0.text) }
            } else {
                response.lines.forEach { printFlushed($0) }
            }
        }

        do {
            var first = filters
            if let lines { first.append("lines=\(lines)") }
            let response = try client(options).get("logs?" + first.joined(separator: "&"), as: PortlyAPI.LogsResponse.self)
            if options.json, !streaming {
                emit(response, json: true) { _ in "" }
            } else {
                show(response)
            }
            guard follow else { return }
            guard var cursor = response.nextSeq else {
                fail("This Portly version cannot follow logs. Update Portly.app.")
            }
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                let next = try client(options).get(
                    "logs?" + (filters + ["after=\(cursor)"]).joined(separator: "&"),
                    as: PortlyAPI.LogsResponse.self
                )
                show(next)
                cursor = next.nextSeq ?? cursor
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Events

struct Events: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show server lifecycle events, follow them, or wait for a state.",
        discussion: """
        Types: started, healthy, unhealthy, crashed, restarted, stopped, failed, idleStopped, \
        memoryRestart, startupTimeout, diagnosis, tempSucceeded, tempFailed, tempTimedOut. \
        --until exits 0 once the server is in that state (at once if it already is), \
        1 if it fails instead, and 124 at --timeout (default 5m).
        """
    )

    @Option(name: .long, help: "Only this server (name, id, or project/server).")
    var server: String?

    @Flag(name: [.customShort("f"), .long], help: "Keep printing new events until Ctrl-C.")
    var follow = false

    @Option(name: .long, help: "Wait until the server is healthy, failed, or stopped. Needs --server.")
    var until: String?

    @Option(name: .long, help: "Give up after this long (seconds or 30s, 5m). Default 5m with --until.")
    var timeout: String?

    @Flag(name: .long, help: "One JSON object per line.")
    var jsonl = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        var target: EventUntil?
        if let until {
            guard let parsed = EventUntil(rawValue: until.lowercased()) else {
                fail("Bad --until '\(until)'. Use healthy, failed, or stopped")
            }
            guard server != nil else { fail("--until needs --server <project/server>") }
            target = parsed
        }
        var deadline: Date?
        if let timeout {
            guard let seconds = TemporaryTimeout.parse(timeout) else {
                fail("Bad --timeout '\(timeout)'. Use seconds, 30s, 5m, or 2h")
            }
            deadline = Date().addingTimeInterval(TimeInterval(seconds))
        } else if target != nil {
            deadline = Date().addingTimeInterval(300)
        }
        let streaming = jsonl || options.json
        let filter = server.map { "&server=\(queryEscape($0))" } ?? ""
        let api = client(options)

        func show(_ event: PortlyEvent) {
            printFlushed(streaming ? compactJSON(event) : Events.humanLine(event))
        }

        do {
            // Cursor first, then the current state: nothing slips in between.
            let history = try api.get("events?after=0\(filter)", as: EventsResponse.self)
            var cursor = history.nextSeq

            if let target, let server {
                let status = try api.get("status?server=\(queryEscape(server))", as: PortlyStatus.self)
                let current = (status.projects.flatMap(\.servers) + status.temporaryServers).first
                if let current, let outcome = target.evaluate(current) {
                    Events.finish(outcome, server: "\(current.projectName)/\(current.name)", detail: current.lastError)
                }
            } else if !follow {
                if options.json, !jsonl {
                    emit(history, json: true) { _ in "" }
                } else {
                    history.events.forEach(show)
                }
                return
            } else {
                history.events.suffix(20).forEach(show)
            }

            while true {
                var wait = 10
                if let deadline {
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        FileHandle.standardError.write(Data("Timed out waiting for \(target?.rawValue ?? "events")\n".utf8))
                        Darwin.exit(124)
                    }
                    wait = max(1, min(wait, Int(remaining.rounded(.up))))
                }
                let page = try api.get("events?after=\(cursor)&wait=\(wait)\(filter)", as: EventsResponse.self)
                for event in page.events {
                    show(event)
                    if let target, let outcome = target.evaluate(event.type) {
                        Events.finish(outcome, server: event.server, detail: event.message)
                    }
                }
                cursor = page.nextSeq
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    static func finish(_ outcome: EventUntil.Outcome, server: String, detail: String?) -> Never {
        switch outcome {
        case .reached:
            Darwin.exit(0)
        case .failed(let reason):
            let suffix = detail.map { ": \($0)" } ?? ""
            fail("\(server) \(reason)\(suffix)")
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func humanLine(_ event: PortlyEvent) -> String {
        "\(timeFormatter.string(from: event.time))  \(event.server)  \(event.type.rawValue)  \(event.message)"
    }
}

// MARK: - Config mutations

struct Temp: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "temp",
        abstract: "Run a short-lived process without creating a project.",
        discussion: "The command starts in the background, returns a job ID immediately, and is stopped with its entire process group at the timeout. Use 'portly wait <id>' to collect the result.",
        aliases: ["temporary", "run-temp"]
    )

    @Argument(help: "Command to run through a login shell, for example 'npm run build'.")
    var command: String?

    @Option(name: .long, help: "Short label shown in Portly. Defaults to the command.")
    var name: String?

    @Option(name: .customLong("command"), help: "Command option kept for compatibility; prefer the positional command.")
    var commandOption: String?

    @Option(name: .long, help: "Working directory. Defaults to the current directory.")
    var path = FileManager.default.currentDirectoryPath

    @Option(name: .long, help: "Optional port to monitor.")
    var port: Int?

    @Option(name: .long, help: "Optional health check path or URL.")
    var healthUrl: String?

    @Option(name: .long, help: "Maximum runtime: seconds or a value such as 30s, 10m, or 2h.")
    var timeout = "30m"

    @Option(name: .long, parsing: .upToNextOption, help: "Environment variables as KEY=VALUE.")
    var env: [String] = []

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard command == nil || commandOption == nil else {
            fail("Pass the command either positionally or with --command, not both")
        }
        guard let selectedCommand = (command ?? commandOption)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selectedCommand.isEmpty else {
            fail("Missing command. Example: portly temp 'npm run build'")
        }
        guard let timeoutSeconds = TemporaryTimeout.parse(timeout) else {
            fail("Bad --timeout '\(timeout)'. Use 30s, 10m, 2h, or seconds up to 7 days")
        }
        let selectedName = name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? selectedCommand.split(whereSeparator: \.isWhitespace).prefix(4).joined(separator: " ")
        var parsedEnvironment: [String: String] = [:]
        for entry in env {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { fail("Bad --env value '\(entry)', expected KEY=VALUE") }
            parsedEnvironment[String(parts[0])] = String(parts[1])
        }
        let body = PortlyAPI.RunTemporaryRequest(
            name: selectedName,
            command: selectedCommand,
            directory: path,
            port: port,
            env: parsedEnvironment.isEmpty ? nil : parsedEnvironment,
            healthURL: healthUrl,
            timeoutSeconds: timeoutSeconds
        )
        do {
            let job = try client(options).post("temporary/run", body, as: TemporaryJobStatus.self)
            emit(job, json: options.json) { $0.id }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Temporary jobs

struct Wait: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "Wait for a temporary job and return its exit code.",
        discussion: "The job keeps running under Portly if this command is interrupted. Completed job metadata remains available for one hour."
    )

    @Argument(help: "Temporary job ID returned by 'portly temp'.")
    var id: String

    @Option(name: .shortAndLong, help: "Maximum number of captured log lines to print after completion.")
    var tail = 500

    @Flag(name: .customLong("no-logs"), help: "Print only the final result.")
    var noLogs = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? id
        var job: TemporaryJobStatus
        do {
            job = try client(options).get("temporary/status?id=\(escaped)", as: TemporaryJobStatus.self)
            while !job.state.isFinished {
                Thread.sleep(forTimeInterval: 0.25)
                job = try client(options).get("temporary/status?id=\(escaped)", as: TemporaryJobStatus.self)
            }

            if options.json {
                emit(job, json: true) { _ in "" }
            } else {
                if !noLogs {
                    Thread.sleep(forTimeInterval: 0.1)
                    let count = min(max(tail, 1), 5_000)
                    let logs = try client(options).get("logs?server=\(escaped)&tail=\(count)", as: PortlyAPI.LogsResponse.self)
                    if !logs.lines.isEmpty { print(logs.lines.joined(separator: "\n")) }
                }
                print(jobSummary(job))
            }
        } catch {
            fail(error.localizedDescription)
        }

        Darwin.exit(job.processExitCode)
    }
}

private func jobSummary(_ job: TemporaryJobStatus) -> String {
    let elapsed = job.elapsedSeconds.map { String(format: "%.1fs", $0) } ?? "unknown duration"
    let exitCode = job.exitCode.map { " · exit \($0)" } ?? ""
    switch job.state {
    case .succeeded: return "✓ \(job.id) succeeded · \(elapsed)\(exitCode)"
    case .failed: return "✕ \(job.id) failed · \(elapsed)\(exitCode)"
    case .timedOut: return "✕ \(job.id) timed out after \(TemporaryTimeout.display(job.timeoutSeconds))"
    case .stopped: return "○ \(job.id) stopped · \(elapsed)"
    case .running: return "◐ \(job.id) running"
    }
}

struct AddProject: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-project",
        abstract: "Register a project folder."
    )

    @Option(name: .long, help: "Project name.")
    var name: String

    @Option(name: .long, help: "Absolute path to the project folder.")
    var path: String

    @Option(name: .long, help: "SF Symbol name shown in the sidebar, for example globe.")
    var icon: String?

    @Option(name: .long, help: "Hex color for the project icon.")
    var color: String?

    @Option(name: .long, help: "Project memory policy: inherit, off, or a size such as 5GB.")
    var memoryLimit: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let selection = memoryLimit.map { parseMemoryLimit($0, allowInherit: true) }
        let body = PortlyAPI.AddProjectRequest(
            name: name,
            root: path,
            icon: icon,
            color: color,
            memoryLimitMode: selection?.mode,
            memoryLimitBytes: selection?.bytes
        )
        do {
            let project = try client(options).post("projects/add", body, as: Project.self)
            emit(project, json: options.json) { "Added project \($0.name) (\($0.id))" }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct MemoryLimit: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "memory-limit",
        abstract: "Show or configure automatic project restarts by memory footprint.",
        discussion: "Without a project, the value becomes the global default. A project accepts inherit, off, or a custom size. Limits trigger after three consecutive samples, then sampling starts fresh on the replacement processes.",
        aliases: ["ram-limit"]
    )

    @Argument(help: "A size such as 5GB/5Go, off, or inherit for a project.")
    var value: String?

    @Option(name: .long, help: "Project name or ID. Omit to configure the global default.")
    var project: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard let value else {
            do {
                let status = try client(options).get("status", as: PortlyStatus.self)
                emit(status, json: options.json, human: renderMemoryLimits)
            } catch {
                fail(error.localizedDescription)
            }
            return
        }

        let selection = parseMemoryLimit(value, allowInherit: project != nil)
        let body = PortlyAPI.UpdateMemoryLimitRequest(
            project: project,
            mode: selection.mode,
            bytes: selection.bytes
        )
        do {
            let response = try client(options).post("memory-limit", body, as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

private func parseMemoryLimit(_ raw: String, allowInherit: Bool) -> (mode: MemoryLimitMode, bytes: UInt64?) {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["off", "disabled", "none"].contains(value) { return (.disabled, nil) }
    if value == "inherit" {
        guard allowInherit else { fail("The global memory limit cannot inherit; use a size or off") }
        return (.inherit, nil)
    }
    guard let bytes = MemorySize.parse(value) else {
        fail("Bad memory limit '\(raw)'. Use a value from 128MB to 1TB, for example 5GB, or use off")
    }
    return (.custom, bytes)
}

private func renderMemoryLimits(_ status: PortlyStatus) -> String {
    var lines = ["Global: \(status.globalMemoryLimitBytes.map(MemorySize.display) ?? "off")"]
    for project in status.projects {
        let effective = project.effectiveMemoryLimitBytes.map(MemorySize.display) ?? "off"
        let policy: String
        switch project.memoryLimitMode {
        case .inherit: policy = "inherit"
        case .disabled: policy = "off"
        case .custom: policy = project.memoryLimitBytes.map(MemorySize.display) ?? "invalid"
        }
        lines.append("\(project.name): \(policy) → \(effective)")
    }
    return lines.joined(separator: "\n")
}

struct IdleTimeoutCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "idle-timeout",
        abstract: "Show or configure automatic stops for inactive servers.",
        discussion: "A server is inactive when it prints nothing and stays under 5% CPU. Output that answers Portly's own health checks does not count. Without --server, the value becomes the global default. A server accepts inherit, off, or a duration. Temporary jobs keep their own --timeout.",
        aliases: ["idle"]
    )

    @Argument(help: "A duration such as 30m or 2h, off, or inherit for a server.")
    var value: String?

    @Option(name: .long, help: "Server name or id (project/server to disambiguate). Omit to configure the global default.")
    var server: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard let value else {
            do {
                let status = try client(options).get("status", as: PortlyStatus.self)
                emit(status, json: options.json, human: renderIdleTimeouts)
            } catch {
                fail(error.localizedDescription)
            }
            return
        }

        let body = PortlyAPI.UpdateIdleTimeoutRequest(
            server: server,
            seconds: parseIdleTimeout(value, allowInherit: server != nil)
        )
        do {
            let response = try client(options).post("idle-timeout", body, as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

/// Nil means inherit, 0 means off.
private func parseIdleTimeout(_ raw: String, allowInherit: Bool) -> Int? {
    let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["off", "disabled", "none", "never", "0"].contains(value) { return 0 }
    if value == "inherit" {
        guard allowInherit else { fail("The global idle timeout cannot inherit; use a duration or off") }
        return nil
    }
    guard let seconds = IdleTimeout.parse(value) else {
        fail("Bad idle timeout '\(raw)'. Use a duration from 1m to 7 days, for example 30m or 2h, or off")
    }
    return seconds
}

private func renderIdleTimeouts(_ status: PortlyStatus) -> String {
    let global = status.globalIdleTimeoutSeconds.map(TemporaryTimeout.display) ?? "off"
    var lines = ["Global: \(global)"]
    for project in status.projects {
        for server in project.servers {
            let effective = server.idleTimeoutSeconds.map(TemporaryTimeout.display) ?? "off"
            lines.append("\(project.name)/\(server.name): \(effective)")
        }
    }
    return lines.joined(separator: "\n")
}

struct AddServer: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-server",
        abstract: "Add a server to a project."
    )

    @Option(name: .long, help: "Project name or id.")
    var project: String

    @Option(name: .long, help: "Server name, for example \"web\".")
    var name: String

    @Option(name: .long, help: "Command to run, executed through a login shell.")
    var command: String

    @Option(name: .long, help: "Port the server listens on.")
    var port: Int?

    @Option(name: .long, help: "Optional local HTTP name, e.g. studio.local (requires --port).")
    var hostname: String?

    @Option(name: .long, help: "Working directory, relative to the project folder or absolute.")
    var directory: String?

    @Option(name: .long, help: "Health check path or URL, for example /api/health.")
    var healthUrl: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Environment variables as KEY=VALUE.")
    var env: [String] = []

    @Option(name: .customLong("action"), parsing: .upToNextOption, help: "Maintenance actions as NAME=COMMAND.")
    var actions: [String] = []

    @Flag(name: .long, inversion: .prefixedNo, help: "Restart automatically after a crash.")
    var autoRestart = true

    @Option(name: .long, help: "Stop after this long without output or CPU activity: a duration such as 30m, off, or inherit (default).")
    var idleTimeout: String?

    @Flag(name: .long, help: "Start the server right after adding it.")
    var start = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        let idleTimeoutSeconds = idleTimeout.flatMap { parseIdleTimeout($0, allowInherit: true) }
        var parsedEnv: [String: String] = [:]
        for entry in env {
            let parts = entry.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { fail("Bad --env value '\(entry)', expected KEY=VALUE") }
            parsedEnv[String(parts[0])] = String(parts[1])
        }
        let parsedActions = parseServerActions(actions)
        let body = PortlyAPI.AddServerRequest(
            project: project, name: name, command: command, port: port, hostname: hostname,
            directory: directory, env: parsedEnv.isEmpty ? nil : parsedEnv,
            healthURL: healthUrl, healthStatus: nil,
            autoRestart: autoRestart, actions: parsedActions.isEmpty ? nil : parsedActions,
            idleTimeoutSeconds: idleTimeoutSeconds, start: start
        )
        do {
            let server = try client(options).post("servers/add", body, as: ServerConfig.self)
            emit(server, json: options.json) { "Added server \($0.name) (\($0.id))" }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct UpdateServer: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update-server",
        abstract: "Change an existing server's settings."
    )

    @Argument(help: "Server name or id.")
    var server: String

    @Option(name: .long) var name: String?
    @Option(name: .long) var command: String?
    @Option(name: .long) var port: Int?
    @Option(name: .long) var directory: String?
    @Option(name: .long) var healthUrl: String?
    @Option(name: .long, help: "Set or change the local HTTP name, e.g. studio.local.")
    var hostname: String?
    @Flag(name: .long, help: "Remove the local HTTP name.")
    var clearHostname = false

    @Option(name: .customLong("action"), parsing: .upToNextOption, help: "Replace maintenance actions with NAME=COMMAND values.")
    var actions: [String] = []

    @Flag(name: .long, help: "Remove every configured action.")
    var clearActions = false

    @Flag(name: .long, inversion: .prefixedNo, help: "Restart automatically after a crash.")
    var autoRestart: Bool?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard actions.isEmpty || !clearActions else {
            fail("Pass --action values or --clear-actions, not both")
        }
        guard hostname == nil || !clearHostname else {
            fail("Choose either --hostname or --clear-hostname")
        }
        var body = PortlyAPI.UpdateServerRequest(server: server)
        body.hostname = clearHostname ? "" : hostname
        body.name = name
        body.command = command
        body.port = port
        body.directory = directory
        body.healthURL = healthUrl
        body.autoRestart = autoRestart
        if clearActions {
            body.actions = []
        } else if !actions.isEmpty {
            body.actions = parseServerActions(actions)
        }
        do {
            let updated = try client(options).post("servers/update", body, as: ServerConfig.self)
            emit(updated, json: options.json) { "Updated \($0.name)" }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

private func parseServerActions(_ values: [String]) -> [ServerAction] {
    var seen = Set<String>()
    return values.map { entry in
        let parts = entry.split(separator: "=", maxSplits: 1)
        guard parts.count == 2 else { fail("Bad --action value '\(entry)', expected NAME=COMMAND") }
        let name = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let command = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !command.isEmpty else {
            fail("Bad --action value '\(entry)', name and command cannot be empty")
        }
        let key = name.lowercased()
        guard seen.insert(key).inserted else { fail("Duplicate --action name '\(name)'") }
        return ServerAction(name: name, command: command)
    }
}

struct Remove: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove a server or a project.")

    @Argument(help: "Server name or id.")
    var server: String?

    @Option(name: .long, help: "Remove a whole project instead.")
    var project: String?

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            if let project {
                let body = PortlyAPI.RemoveRequest(project: project)
                let response = try client(options).post("projects/remove", body, as: PortlyAPI.ActionResponse.self)
                emit(response, json: options.json) { $0.message }
            } else if let server {
                let body = PortlyAPI.RemoveRequest(server: server)
                let response = try client(options).post("servers/remove", body, as: PortlyAPI.ActionResponse.self)
                emit(response, json: options.json) { $0.message }
            } else {
                fail("Pass a server name, or --project <name>.")
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct TakeOver: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "take-over",
        abstract: "Stop an external listener and relaunch the configured server under Portly.",
        aliases: ["adopt"]
    )

    @Argument(help: "Server name or id. Use project/server to disambiguate.")
    var server: String

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let body = PortlyAPI.TakeOverRequest(server: server)
            let response = try client(options).post("servers/take-over", body, as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - Ports

struct Port: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show what is listening on a port.")

    @Argument(help: "Port number.")
    var port: Int

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).get("ports?port=\(port)", as: PortlyAPI.PortQueryResponse.self)
            emit(response, json: options.json) { result in
                guard let occupant = result.occupant else { return "Port \(result.port) is free." }
                let owner = occupant.ownedByPortly ? " (managed by Portly)" : ""
                return "Port \(result.port): \(occupant.command) pid \(occupant.pid)\(owner)"
            }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct KillPort: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "kill-port",
        abstract: "Send SIGTERM to whatever holds a port."
    )

    @Argument(help: "Port number.")
    var port: Int

    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).post("ports/kill", PortlyAPI.KillPortRequest(port: port), as: PortlyAPI.ActionResponse.self)
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - App control

struct Open: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Bring the Portly window to the front.")

    @Flag(name: .long, help: "Open the resource and memory dashboard.")
    var resources = false

    @Flag(name: .long, help: "Open the port inspector.")
    var ports = false

    @OptionGroup var options: GlobalOptions

    func run() throws {
        guard !(resources && ports) else { fail("Choose either --resources or --ports") }
        do {
            let destination = resources ? "resources" : ports ? "ports" : nil
            let response = try client(options).post(
                "open",
                PortlyAPI.OpenRequest(destination: destination),
                as: PortlyAPI.ActionResponse.self
            )
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

struct Quit: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Quit Portly, stopping every server.")
    @OptionGroup var options: GlobalOptions

    func run() throws {
        do {
            let response = try client(options).request(
                "POST", "quit", body: PortlyAPI.Empty(), as: PortlyAPI.ActionResponse.self, autoLaunch: false
            )
            emit(response, json: options.json) { $0.message }
        } catch {
            fail(error.localizedDescription)
        }
    }
}

// MARK: - macOS persistence

private struct ForeverState: Codable {
    let enabled: Bool
    let loaded: Bool
    let label: String
    let plist: String
    let appExecutable: String
}

private enum ForeverManager {
    static let label = "dev.portly.forever"

    static var domain: String { "gui/\(getuid())" }
    static var service: String { "\(domain)/\(label)" }
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    static let appExecutable = "/Applications/Portly.app/Contents/MacOS/Portly"

    static func state() -> ForeverState {
        ForeverState(
            enabled: FileManager.default.fileExists(atPath: plistURL.path),
            loaded: launchctl(["print", service]).status == 0,
            label: label,
            plist: plistURL.path,
            appExecutable: appExecutable
        )
    }

    static func enable(options: GlobalOptions) throws -> ForeverState {
        guard FileManager.default.isExecutableFile(atPath: appExecutable) else {
            throw ValidationError("Install /Applications/Portly.app first with ./build.sh --run.")
        }

        let activeServers = try stopCurrentApp(options: options)
        _ = launchctl(["bootout", service])

        let fm = FileManager.default
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: PortlyPaths.logsDirectory, withIntermediateDirectories: true)

        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [appExecutable],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
            "LimitLoadToSessionType": "Aqua",
            "StandardOutPath": PortlyPaths.logsDirectory.appendingPathComponent("portly-launchd.log").path,
            "StandardErrorPath": PortlyPaths.logsDirectory.appendingPathComponent("portly-launchd-error.log").path,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)

        let bootstrap = launchctl(["bootstrap", domain, plistURL.path])
        guard bootstrap.status == 0 else {
            throw ValidationError("launchctl bootstrap failed: \(bootstrap.output)")
        }
        guard waitForAPI(options: options) else {
            throw ValidationError("launchd loaded Portly, but its control API did not become reachable.")
        }
        try restore(activeServers, options: options)
        return state()
    }

    static func disable(options: GlobalOptions) throws -> ForeverState {
        let activeServers = try stopCurrentApp(options: options)
        _ = launchctl(["bootout", service])
        try movePlistToTrashIfPresent()

        if !activeServers.isEmpty {
            let c = client(options)
            guard c.launchAppIfNeeded(), waitForAPI(options: options) else {
                throw ValidationError("Launch at login was disabled, but Portly could not be relaunched.")
            }
            try restore(activeServers, options: options)
        }
        return state()
    }

    private static func stopCurrentApp(options: GlobalOptions) throws -> [String] {
        let c = client(options)
        var active: [String] = []

        if c.isReachable() {
            let status = try c.get("status", as: PortlyStatus.self)
            active = status.projects.flatMap(\.servers).filter {
                $0.state != .stopped && $0.state != .failed
            }.map(\.id)

            _ = try c.request(
                "POST", "quit", body: PortlyAPI.Empty(),
                as: PortlyAPI.ActionResponse.self, autoLaunch: false
            )
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline, c.isReachable(timeout: 0.3) {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }

        // LaunchServices can retain a development bundle with the same bundle ID.
        // Ensure no dist/debug copy can race the launchd-owned installed app for 7737.
        terminateOtherAppInstances()
        return active
    }

    private static func terminateOtherAppInstances() {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = [
            "-U", String(getuid()), "-f",
            #"/Portly\.app/Contents/MacOS/Portly$"#,
        ]
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let pids = output.split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        guard !pids.isEmpty else { return }

        pids.forEach { _ = kill($0, SIGTERM) }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, pids.contains(where: { kill($0, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        pids.filter { kill($0, 0) == 0 }.forEach { _ = kill($0, SIGKILL) }
    }

    private static func waitForAPI(options: GlobalOptions) -> Bool {
        let c = client(options)
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if c.isReachable(timeout: 0.5) { return true }
            Thread.sleep(forTimeInterval: 0.3)
        }
        return false
    }

    private static func restore(_ serverIDs: [String], options: GlobalOptions) throws {
        let c = client(options)
        for id in serverIDs {
            let body = PortlyAPI.TargetRequest(server: id)
            _ = try c.post("start", body, as: PortlyAPI.ActionResponse.self)
        }
    }

    private static func movePlistToTrashIfPresent() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: plistURL.path) else { return }
        let trash = fm.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = trash.appendingPathComponent("\(label)-\(stamp).plist")
        try fm.moveItem(at: plistURL, to: destination)
    }

    private static func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

struct Forever: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Keep Portly available across macOS logins.",
        subcommands: [Enable.self, Disable.self, ForeverStatus.self],
        defaultSubcommand: ForeverStatus.self
    )

    struct Enable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Install and load the Portly LaunchAgent.")
        @OptionGroup var options: GlobalOptions

        func run() throws {
            let state = try ForeverManager.enable(options: options)
            emit(state, json: options.json) { _ in
                "Portly will launch at login and is now supervised by launchd."
            }
        }
    }

    struct Disable: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Unload the Portly LaunchAgent.")
        @OptionGroup var options: GlobalOptions

        func run() throws {
            let state = try ForeverManager.disable(options: options)
            emit(state, json: options.json) { _ in "Portly launch at login is disabled." }
        }
    }

    struct ForeverStatus: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "status",
            abstract: "Show LaunchAgent installation and live state."
        )
        @OptionGroup var options: GlobalOptions

        func run() throws {
            let state = ForeverManager.state()
            emit(state, json: options.json) {
                "Launch at login: \($0.enabled ? "enabled" : "disabled") (launchd \($0.loaded ? "loaded" : "not loaded"))"
            }
        }
    }
}

struct Config: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Print the config file path and contents.")

    @Flag(name: .long, help: "Print only the path.")
    var pathOnly = false

    func run() throws {
        let url = PortlyPaths.configFile
        if pathOnly {
            print(url.path)
            return
        }
        print("# \(url.path)")
        if let data = try? Data(contentsOf: url) {
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("(not created yet, launch Portly once)")
        }
    }
}

Portly.main()
