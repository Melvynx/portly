import AppKit
import Foundation
import PortlyCore
import SwiftTerm

/// Supervises one server: PTY process, terminal, health checks and restarts.
///
/// The terminal view is owned here rather than by the SwiftUI view so scrollback
/// survives closing and reopening the window, and so a server keeps running with
/// no window on screen.
final class ServerRuntime: NSObject, ObservableObject, LocalProcessDelegate, TerminalViewDelegate {
    @Published private(set) var state: ServerState = .stopped
    @Published private(set) var healthy: Bool = false
    @Published private(set) var pid: Int32?
    @Published private(set) var startedAt: Date?
    @Published private(set) var restartCount: Int = 0
    @Published private(set) var lastExitCode: Int32?
    @Published private(set) var lastError: String?
    @Published var urlError: String?
    /// Changing a configured port does not move a running process.
    private(set) var launchedPort: Int?
    @Published private(set) var processMetrics: ProcessMetrics?
    @Published private(set) var temporaryTimeoutSeconds: Int?
    @Published private(set) var temporaryDeadline: Date?
    @Published private(set) var temporaryFinishedAt: Date?
    @Published private(set) var temporaryTimedOut = false
    @Published private(set) var idleStoppedAt: Date?

    let id: String
    private(set) var config: ServerConfig
    private(set) var projectID: String
    private(set) var projectName: String
    private(set) var projectRoot: String
    /// Carried on the runtime because temporary projects never reach `config.json`,
    /// so looking their color up in the project list always fails.
    private(set) var projectColorHex: String

    private var settings: PortlyConfig
    private let logs: LogStore
    private var process: LocalProcess?
    private var terminal: TerminalView?

    /// Set while a stop was requested by the user or an agent, so the exit is not
    /// treated as a crash.
    private var manualStop = false
    private var healthTimer: Timer?
    private var restartWork: DispatchWorkItem?
    private var killWork: DispatchWorkItem?
    private var takeoverPending = false
    private var consecutiveHealthFailures = 0
    private var lastHealthyAt: Date?
    private var temporaryStartedAt: Date?
    private var temporaryStoppedByUser = false
    private var timeoutWork: DispatchWorkItem?
    /// Set when the process never became healthy within the startup timeout,
    /// cleared on the next healthy probe or spawn.
    private var startupTimeoutMessage: String?
    /// Deterministic startup cause (log signature, port drift). Cleared on
    /// spawn and when the server turns healthy. Main-thread only.
    private var startupDiagnosis: StartupDiagnosis?
    /// Bumped on every spawn so late log lines or lsof results from a previous
    /// attempt cannot diagnose the new one. Main-thread only.
    private var launchGeneration = 0
    private var portDriftChecked = false
    /// First healthy probe of the current launch, for `startupMs`.
    private(set) var readyAt: Date?
    /// Read by the log queue: whether output lines are still matched against
    /// startup signatures, and against which port.
    private let diagnosticGate = DiagnosticGate()
    /// Main-thread only.
    private var idle = IdleTracker()

    /// Called when a server lands in `.failed`, for the macOS notification.
    var onFailed: ((ServerRuntime) -> Void)?
    /// Called whenever observable state changes, so the menu bar can refresh.
    var onStateChange: (() -> Void)?

    init(config: ServerConfig, project: Project, settings: PortlyConfig) {
        self.id = config.id
        self.config = config
        self.projectID = project.id
        self.projectName = project.name
        self.projectRoot = project.root
        self.projectColorHex = project.color
        self.settings = settings
        self.logs = LogStore(
            serverID: config.id,
            maxLines: settings.logBufferLines,
            maxMB: settings.logFileMaxMB
        )
        super.init()
        let gate = diagnosticGate
        logs.onLine = { [weak self] line in
            guard let snapshot = gate.snapshot(),
                  let match = StartupDiagnostics.match(line: line, configuredPort: snapshot.port) else { return }
            DispatchQueue.main.async {
                guard let self, self.launchGeneration == snapshot.generation, !self.healthy else { return }
                self.recordDiagnosis(match)
            }
        }
    }

    // MARK: - Derived

    var isRunning: Bool {
        switch state {
        case .starting, .running, .unhealthy, .restarting: return true
        case .stopped, .failed: return false
        }
    }

    var workingDirectory: String {
        guard let dir = config.directory, !dir.isEmpty else { return expand(projectRoot) }
        if dir.hasPrefix("/") || dir.hasPrefix("~") { return expand(dir) }
        return URL(fileURLWithPath: expand(projectRoot)).appendingPathComponent(dir).path
    }

    // Open and Copy stay useful when a different service owns port 80.
    var url: String? {
        if urlError != nil, let port = config.port { return "http://localhost:\(port)" }
        return config.url
    }

    var status: ServerStatus {
        ServerStatus(
            id: id,
            name: config.name,
            projectID: projectID,
            projectName: projectName,
            command: config.command,
            port: config.port,
            directory: workingDirectory,
            state: state,
            pid: pid,
            startedAt: startedAt ?? temporaryStartedAt,
            restartCount: restartCount,
            lastExitCode: lastExitCode,
            lastError: lastError,
            healthy: healthy,
            url: config.url,
            hostname: config.hostname,
            urlError: urlError,
            cpuPercent: processMetrics?.cpuPercent,
            memoryBytes: processMetrics?.memoryBytes,
            residentMemoryBytes: processMetrics?.residentMemoryBytes,
            processCount: processMetrics?.processCount,
            temporary: isTemporaryJob ? true : nil,
            timeoutSeconds: temporaryTimeoutSeconds,
            deadline: temporaryDeadline,
            finishedAt: temporaryFinishedAt,
            timedOut: isTemporaryJob ? temporaryTimedOut : nil,
            idleTimeoutSeconds: idleTimeoutSeconds,
            lastActivityAt: isRunning ? idle.lastActivityAt : nil,
            idleStoppedAt: idleStoppedAt,
            diagnosis: diagnosis
        )
    }

    /// Short actionable cause of a failed or stuck startup, when recognized.
    var diagnosis: String? { startupDiagnosis?.message }

    var isTemporaryJob: Bool { temporaryTimeoutSeconds != nil }

    /// Temporary jobs already have a hard deadline, so they never idle out.
    var idleTimeoutSeconds: Int? {
        isTemporaryJob ? nil : config.effectiveIdleTimeout(global: settings.idleTimeoutSeconds)
    }

    var temporaryJobStatus: TemporaryJobStatus? {
        guard let timeoutSeconds = temporaryTimeoutSeconds else { return nil }
        let jobState: TemporaryJobState
        // Between the timeout's SIGTERM and the actual exit the job is still
        // running: `portly wait` must not return 124 while the group lives.
        if isRunning {
            jobState = .running
        } else if temporaryTimedOut {
            jobState = .timedOut
        } else if state == .failed || (lastExitCode.map { $0 != 0 } ?? false) {
            jobState = .failed
        } else if temporaryStoppedByUser {
            jobState = .stopped
        } else if lastExitCode == 0 {
            jobState = .succeeded
        } else {
            jobState = .stopped
        }
        return TemporaryJobStatus(
            id: id,
            name: config.name,
            command: config.command,
            directory: workingDirectory,
            state: jobState,
            pid: pid,
            startedAt: temporaryStartedAt,
            finishedAt: temporaryFinishedAt,
            timeoutSeconds: timeoutSeconds,
            deadline: temporaryDeadline,
            exitCode: lastExitCode,
            error: lastError
        )
    }

    func configureTemporaryJob(timeoutSeconds: Int) {
        temporaryTimeoutSeconds = timeoutSeconds
    }

    func updateProcessMetrics(_ metrics: ProcessMetrics?) {
        if metrics != processMetrics { processMetrics = metrics }
        if let metrics { idle.recordCPU(metrics.cpuPercent, at: Date()) }
    }

    /// Called on every metrics tick, after CPU has been recorded.
    func stopIfIdle(now: Date = Date()) {
        guard let timeout = idleTimeoutSeconds,
              !manualStop,
              state != .restarting,
              let process, process.running,
              idle.isIdle(timeoutSeconds: timeout, now: now) else { return }
        let message = "Stopped after \(IdleTimeout.describe(timeout)) without output or CPU activity"
        lastError = message
        idleStoppedAt = now
        logs.note("idle guard: \(message)")
        terminal?.feed(text: "\r\n\u{1B}[33m[portly] \(message)\u{1B}[0m\r\n")
        stop()
    }

    private func expand(_ path: String) -> String {
        NSString(string: path).expandingTildeInPath
    }

    // MARK: - Terminal

    /// The live terminal for this server, created on first display and kept alive.
    /// Must be called on the main thread.
    func terminalView() -> TerminalView {
        if let terminal { return terminal }
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480))
        view.terminalDelegate = self
        view.font = Self.terminalFont
        view.nativeForegroundColor = TerminalTheme.foreground
        view.nativeBackgroundColor = TerminalTheme.background
        view.installColors(Self.terminalPalette)
        view.useBrightColors = true
        view.caretColor = NSColor(srgbRed: 0.49, green: 0.78, blue: 1, alpha: 1)
        view.caretTextColor = TerminalTheme.background
        view.selectedTextBackgroundColor = NSColor(srgbRed: 0.16, green: 0.22, blue: 0.32, alpha: 1)
        view.selectedTextForegroundColor = NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1)
        terminal = view
        return view
    }

    /// Geist Mono gives output a modern editor feel instead of looking like a
    /// generic system console. The fallbacks keep Portly usable on another Mac.
    private static var terminalFont: NSFont {
        NSFont(name: "GeistMono-Regular", size: 13)
            ?? NSFont(name: "CommitMono-Regular", size: 13)
            ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    /// A calm, editor-inspired ANSI palette. Bright variants remain distinct
    /// without the saturated red/green/blue of the default terminal palette.
    private static let terminalPalette: [SwiftTerm.Color] = [
        terminalColor(0x1B1D23), // black
        terminalColor(0xFF6B81), // red
        terminalColor(0xA7D46F), // green
        terminalColor(0xF5C76D), // yellow
        terminalColor(0x82AAFF), // blue
        terminalColor(0xC792EA), // magenta
        terminalColor(0x63D4D5), // cyan
        terminalColor(0xD8DEE9), // white
        terminalColor(0x5C6370), // bright black
        terminalColor(0xFF879A), // bright red
        terminalColor(0xC3E88D), // bright green
        terminalColor(0xFFD580), // bright yellow
        terminalColor(0x9CC4FF), // bright blue
        terminalColor(0xDDB6F2), // bright magenta
        terminalColor(0x89DDFF), // bright cyan
        terminalColor(0xFFFFFF), // bright white
    ]

    private static func terminalColor(_ hex: UInt32) -> SwiftTerm.Color {
        let red = UInt16((hex >> 16) & 0xFF) * 257
        let green = UInt16((hex >> 8) & 0xFF) * 257
        let blue = UInt16(hex & 0xFF) * 257
        return SwiftTerm.Color(red: red, green: green, blue: blue)
    }

    // MARK: - Lifecycle

    func apply(config: ServerConfig, project: Project, settings: PortlyConfig) {
        let healthIntervalChanged = self.settings.healthIntervalSeconds != settings.healthIntervalSeconds
        if self.config != config || projectRoot != project.root || projectName != project.name
            || projectColorHex != project.color || self.settings.idleTimeoutSeconds != settings.idleTimeoutSeconds {
            objectWillChange.send()
        }
        self.config = config
        self.projectID = project.id
        self.projectName = project.name
        self.projectRoot = project.root
        self.projectColorHex = project.color
        self.settings = settings
        logs.updateLimits(maxLines: settings.logBufferLines, maxMB: settings.logFileMaxMB)
        if healthIntervalChanged, isRunning { startHealthTimer() }
    }

    func start() {
        guard !isRunning else { return }
        takeoverPending = false
        restartWork?.cancel()
        restartWork = nil
        manualStop = false
        // A manual start is a fresh attempt. In particular, let someone retry
        // after the automatic restart budget has been exhausted.
        restartCount = 0
        lastHealthyAt = nil
        consecutiveHealthFailures = 0
        if isTemporaryJob {
            timeoutWork?.cancel()
            timeoutWork = nil
            temporaryStartedAt = nil
            temporaryDeadline = nil
            temporaryFinishedAt = nil
            temporaryTimedOut = false
            temporaryStoppedByUser = false
            lastExitCode = nil
        }
        spawn()
    }

    /// Restart requested by a human or an agent: the counter is reset, this is
    /// not a crash loop.
    func restart() {
        restartCount = 0
        if isRunning {
            stop(then: { [weak self] in self?.start() })
        } else {
            start()
        }
    }

    func restartForMemoryLimit(projectFootprintBytes: UInt64, limitBytes: UInt64) {
        let usage = MemorySize.display(projectFootprintBytes)
        let limit = MemorySize.display(limitBytes)
        let message = "memory guard: project footprint \(usage) exceeded \(limit); restarting"
        logs.note(message)
        emitEvent(.memoryRestart, "project footprint \(usage) exceeded \(limit)")
        terminal?.feed(text: "\r\n\u{1B}[33m[portly] \(message)\u{1B}[0m\r\n")
        restart()
    }

    /// True once a temporary job's process has exited and its result is final.
    var isFinishedTemporaryJob: Bool {
        isTemporaryJob && !isRunning && process == nil && temporaryFinishedAt != nil
    }

    func stop(then completion: (() -> Void)? = nil) {
        // Stop/Kill All must not rewrite a finished job's result: a success
        // would become "stopped" and `portly wait` would exit 130.
        if isFinishedTemporaryJob {
            takeoverPending = false
            completion?()
            return
        }
        if isTemporaryJob, !temporaryTimedOut {
            temporaryStoppedByUser = true
        }
        guard let process, process.running, process.shellPid > 0 else {
            takeoverPending = false
            if isTemporaryJob, temporaryFinishedAt == nil { temporaryFinishedAt = Date() }
            timeoutWork?.cancel()
            timeoutWork = nil
            setState(.stopped)
            completion?()
            return
        }
        manualStop = true
        stopHealthTimer()
        restartWork?.cancel()
        restartWork = nil
        pendingStopCompletion = completion

        let group = process.shellPid
        logs.note("stopping (SIGTERM to process group \(group))")
        // The whole group, otherwise dev servers leave orphans holding the port.
        kill(-group, SIGTERM)
        kill(group, SIGTERM)

        let work = DispatchWorkItem { [weak self] in
            guard let self, let proc = self.process, proc.running else { return }
            self.logs.note("did not exit in 5s, sending SIGKILL")
            kill(-group, SIGKILL)
            kill(group, SIGKILL)
        }
        killWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private var pendingStopCompletion: (() -> Void)?

    private func spawn() {
        setState(.starting)
        lastError = nil
        startupTimeoutMessage = nil
        idleStoppedAt = nil
        healthy = false
        consecutiveHealthFailures = 0
        startupDiagnosis = nil
        launchGeneration &+= 1
        portDriftChecked = false
        readyAt = nil
        diagnosticGate.update(enabled: true, port: config.port, generation: launchGeneration)

        if let port = config.port, let occupant = PortInspector.occupant(of: port) {
            startupDiagnosis = StartupDiagnostics.occupied(port: port, by: occupant.command, pid: occupant.pid)
            lastError = "Port \(port) is already used by \(occupant.command) (pid \(occupant.pid))"
            logs.note("cannot start, \(lastError!)")
            setState(.failed)
            onFailed?(self)
            return
        }

        let dir = workingDirectory
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else {
            lastError = "Directory not found: \(dir)"
            logs.note("cannot start, directory not found: \(dir)")
            setState(.failed)
            onFailed?(self)
            return
        }

        let proc = LocalProcess(delegate: self)
        process = proc

        logs.note("starting: \(config.command)  (cwd: \(dir))")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let view = self.terminalView()
            view.feed(text: "\u{1B}[2m[portly] \(self.config.command)\u{1B}[0m\r\n")
            self.launchedPort = self.config.port
            proc.startProcess(
                executable: "/bin/zsh",
                args: ["-l", "-c", self.config.command],
                environment: self.environmentArray(),
                execName: nil,
                currentDirectory: dir
            )
            self.pid = proc.shellPid
            let launchedAt = Date()
            self.startedAt = launchedAt
            self.idle.reset(at: launchedAt)
            if self.isTemporaryJob {
                self.temporaryStartedAt = launchedAt
                self.scheduleTemporaryTimeout()
            }
            self.startHealthTimer()
            self.onStateChange?()
        }
    }

    /// A login shell gives us the user's real PATH (nvm, mise, homebrew), which a
    /// bare exec would not have.
    private func environmentArray() -> [String] {
        var env = ProcessInfo.processInfo.environment
        // Portly owns a real PTY. Do not inherit NO_COLOR from the app launcher
        // or an agent shell: it would flatten Vite, pnpm and other rich output.
        env.removeValue(forKey: "NO_COLOR")
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["FORCE_COLOR"] = "1"
        env["CLICOLOR"] = "1"
        env["CLICOLOR_FORCE"] = "1"
        env["TERM_PROGRAM"] = "Portly"
        env["PORTLY"] = "1"
        env["PORTLY_SERVER"] = config.name
        if let port = config.port {
            env["PORT"] = String(port)
        }
        for (k, v) in config.env { env[k] = v }
        return env.map { "\($0.key)=\($0.value)" }
    }

    private func scheduleTemporaryTimeout() {
        guard let seconds = temporaryTimeoutSeconds else { return }
        timeoutWork?.cancel()
        let deadline = Date().addingTimeInterval(TimeInterval(seconds))
        temporaryDeadline = deadline
        let work = DispatchWorkItem { [weak self] in
            self?.expireTemporaryJob(force: true)
        }
        timeoutWork = work
        // `wallDeadline` keeps counting while the Mac sleeps; `deadline` is
        // monotonic and let a job overrun its timeout by the whole sleep.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + TimeInterval(seconds), execute: work)
    }

    /// Stops a running temporary job whose wall-clock deadline has passed.
    /// The metrics tick calls this too (`force: false`), as a backstop for a
    /// deadline that passed while the Mac was asleep.
    func expireTemporaryJob(now: Date = Date(), force: Bool = false) {
        guard let seconds = temporaryTimeoutSeconds,
              !temporaryTimedOut,
              isRunning,
              let deadline = temporaryDeadline,
              force || now >= deadline else { return }
        temporaryTimedOut = true
        lastError = "Timed out after \(TemporaryTimeout.display(seconds))"
        logs.note(lastError!)
        terminal?.feed(text: "\r\n\u{1B}[31m[portly] \(lastError!)\u{1B}[0m\r\n")
        stop()
    }

    /// Stop a listener launched outside Portly, then start this configured
    /// server as soon as the port is released. The explicit UI/CLI action is
    /// the authority boundary; Portly never takes over automatically.
    @discardableResult
    func takeOverPort() -> Bool {
        guard !isRunning, let port = config.port, let occupant = PortInspector.occupant(of: port) else {
            return false
        }
        logs.note("preparing to take over port \(port) from \(occupant.command) (pid \(occupant.pid))")
        takeoverPending = true
        lastError = "Stopping the current owner of port \(port)"
        setState(.starting)
        terminal?.feed(text: "\u{1B}[33m[portly] identifying the owner of port \(port)…\u{1B}[0m\r\n")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = PortInspector.stopOccupant(of: port, expectedPID: occupant.pid)
            DispatchQueue.main.async {
                guard let self, self.takeoverPending else { return }
                switch result {
                case .success(let outcome):
                    self.logs.note("stopped \(outcome.description); waiting for port \(port)")
                    self.terminal?.feed(
                        text: "\u{1B}[33m[portly] stopped \(outcome.description); starting the configured server…\u{1B}[0m\r\n"
                    )
                    self.lastError = "Waiting for port \(port) to be released"
                    self.waitForPortRelease(port: port, attemptsRemaining: 50)
                case .failure(let error):
                    self.takeoverPending = false
                    self.lastError = error.localizedDescription
                    self.logs.note("takeover failed: \(error.localizedDescription)")
                    self.setState(.failed)
                }
            }
        }
        return true
    }

    private func waitForPortRelease(port: Int, attemptsRemaining: Int) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            let occupied = PortInspector.isListening(port: port)
            DispatchQueue.main.async {
                guard self.takeoverPending else { return }
                if !occupied {
                    self.takeoverPending = false
                    self.lastError = nil
                    self.spawn()
                } else if attemptsRemaining > 1 {
                    self.waitForPortRelease(port: port, attemptsRemaining: attemptsRemaining - 1)
                } else {
                    self.takeoverPending = false
                    self.lastError = "Port \(port) was not released after 5 seconds"
                    self.logs.note(self.lastError!)
                    self.setState(.failed)
                }
            }
        }
    }

    // MARK: - Health

    private func startHealthTimer() {
        stopHealthTimer()
        let interval = TimeInterval(max(2, settings.healthIntervalSeconds))
        // Probe quickly at first so a server that binds fast turns green fast.
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self else { return }
            if self.state == .running || self.state == .unhealthy {
                if t.timeInterval != interval {
                    self.stopHealthTimer()
                    self.startSteadyHealthTimer(interval: interval)
                    return
                }
            }
            self.runHealthCheck()
        }
        healthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func startSteadyHealthTimer(interval: TimeInterval) {
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.runHealthCheck()
        }
        healthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopHealthTimer() {
        healthTimer?.invalidate()
        healthTimer = nil
    }

    private func runHealthCheck() {
        guard isRunning, let proc = process, proc.running else { return }
        if config.port != nil || config.healthURL != nil {
            idle.recordProbe(at: Date(), interval: healthTimer?.timeInterval ?? 1)
        }
        HealthChecker.check(server: config) { [weak self] ok in
            DispatchQueue.main.async {
                guard let self, self.process === proc, !self.manualStop else { return }
                self.handleHealthResult(ok)
            }
        }
    }

    private func handleHealthResult(_ ok: Bool) {
        guard isRunning else { return }
        let changed = healthy != ok
        if changed { healthy = ok }

        if ok {
            consecutiveHealthFailures = 0
            lastHealthyAt = Date()
            if readyAt == nil { readyAt = lastHealthyAt }
            startupDiagnosis = nil
            diagnosticGate.update(enabled: false, port: config.port, generation: launchGeneration)
            if let message = startupTimeoutMessage {
                if lastError == message { lastError = nil }
                startupTimeoutMessage = nil
            }
            if state != .running {
                setState(.running)
            } else if changed || config.hostname != nil {
                // Healthy checks can repair Bonjour registrations after mDNS restarts.
                onStateChange?()
            }
            return
        }

        // Grace period: a starting server has not bound its port yet. Past
        // the startup timeout (for example Vite ignoring PORT), surface it as
        // unhealthy so the regular restart policy and its budget apply.
        if state == .starting {
            if !portDriftChecked,
               Self.startupTimedOut(startedAt: startedAt, now: Date(), timeoutSeconds: Self.portDriftCheckSeconds) {
                portDriftChecked = true
                checkPortDrift()
            }
            if Self.startupTimedOut(startedAt: startedAt, now: Date(), timeoutSeconds: Self.startupTimeoutSeconds) {
                handleStartupTimeout()
            } else if changed {
                onStateChange?()
            }
            return
        }

        consecutiveHealthFailures += 1
        if state == .running {
            setState(.unhealthy)
        } else if changed {
            onStateChange?()
        }
        // Three misses in a row is a hung server, not a blip.
        if consecutiveHealthFailures >= 3, config.autoRestart {
            logs.note("health check failed \(consecutiveHealthFailures)x, restarting")
            consecutiveHealthFailures = 0
            let reason = startupTimeoutMessage ?? "unhealthy"
            stop(then: { [weak self] in self?.handleCrashRestart(reason: reason) })
        }
    }

    // MARK: - Startup timeout

    /// How long a live process may stay in `.starting` without answering its
    /// health check before Portly reports it.
    static let startupTimeoutSeconds = 120

    static func startupTimedOut(startedAt: Date?, now: Date, timeoutSeconds: Int) -> Bool {
        guard let startedAt else { return false }
        return now.timeIntervalSince(startedAt) >= TimeInterval(timeoutSeconds)
    }

    /// Explains why a server is stuck starting. `otherPorts` lists ports the
    /// process tree listens on instead, when known.
    static func startupTimeoutDescription(
        port: Int?,
        healthURL: String?,
        timeoutSeconds: Int,
        otherPorts: [Int] = []
    ) -> String {
        guard let port else {
            let target = healthURL.map { $0.isEmpty ? "health check" : "health check \($0)" } ?? "health check"
            return "\(target) still failing after \(timeoutSeconds)s"
        }
        var message = "no listener on port \(port) after \(timeoutSeconds)s"
        if !otherPorts.isEmpty {
            let list = otherPorts.map(String.init).joined(separator: ", ")
            message += "; the process listens on \(list) instead (does the command honor PORT?)"
        }
        return message
    }

    private func handleStartupTimeout() {
        checkPortDrift()
        let seconds = Self.startupTimeoutSeconds
        let message = Self.startupTimeoutDescription(
            port: config.port,
            healthURL: config.healthURL,
            timeoutSeconds: seconds
        )
        startupTimeoutMessage = message
        lastError = message
        logs.note("startup timeout: \(message)")
        terminal?.feed(text: "\r\n\u{1B}[33m[portly] \(message)\u{1B}[0m\r\n")
        // The process keeps running: it may be serving on another port. The
        // unhealthy state hands it to the existing restart policy.
        setState(.unhealthy)

        // Name the ports the process tree listens on instead. One lsof call,
        // once per timeout, off the main thread.
        guard let port = config.port else { return }
        var pids = Set(processMetrics?.processes.map(\.pid) ?? [])
        if let pid { pids.insert(pid) }
        guard !pids.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let listening = PortInspector.listenerPortsByPID()
            let others = pids.reduce(into: Set<Int>()) { $0.formUnion(listening[$1] ?? []) }
                .subtracting([port])
                .sorted()
            guard !others.isEmpty else { return }
            let detailed = Self.startupTimeoutDescription(
                port: port,
                healthURL: nil,
                timeoutSeconds: seconds,
                otherPorts: others
            )
            DispatchQueue.main.async {
                guard let self, self.startupTimeoutMessage == message else { return }
                self.startupTimeoutMessage = detailed
                if self.lastError == message { self.lastError = detailed }
                self.logs.note("startup timeout: \(detailed)")
                self.onStateChange?()
            }
        }
    }

    // MARK: - Startup diagnosis

    /// Seconds without a listener before Portly looks for the ports the
    /// process tree opened instead, well before the startup timeout.
    static let portDriftCheckSeconds = 12

    private func recordDiagnosis(_ new: StartupDiagnosis) {
        let combined = StartupDiagnostics.combine(startupDiagnosis, new)
        guard combined != startupDiagnosis else { return }
        startupDiagnosis = combined
        logs.note("diagnosis: \(combined.message)")
        onStateChange?()
    }

    /// One lsof call off the main thread: names the ports the process tree
    /// listens on instead of the configured one.
    private func checkPortDrift() {
        guard let port = config.port else { return }
        var pids = Set(processMetrics?.processes.map(\.pid) ?? [])
        if let pid { pids.insert(pid) }
        guard !pids.isEmpty else { return }
        let generation = launchGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let listening = PortInspector.listenerPortsByPID()
            let others = pids.reduce(into: Set<Int>()) { $0.formUnion(listening[$1] ?? []) }
                .subtracting([port])
                .sorted()
            guard let drift = StartupDiagnostics.portDrift(configuredPort: port, otherPorts: others) else { return }
            DispatchQueue.main.async {
                guard let self, self.launchGeneration == generation, !self.healthy else { return }
                self.recordDiagnosis(drift)
            }
        }
    }

    // MARK: - Restart policy

    private func handleCrashRestart(reason: String) {
        emitEvent(.crashed, reason)
        guard config.autoRestart else {
            setState(.stopped)
            return
        }
        // A server that stayed healthy for a while gets a clean slate.
        if let last = lastHealthyAt, Date().timeIntervalSince(last) > 30 {
            restartCount = 0
        }
        guard restartCount < settings.maxRestartAttempts else {
            lastError = "Gave up after \(restartCount) restart attempts (\(reason))"
            logs.note("giving up after \(restartCount) restart attempts")
            setState(.failed)
            onFailed?(self)
            return
        }

        restartCount += 1
        let delay = min(30.0, pow(2.0, Double(restartCount - 1)))
        setState(.restarting)
        logs.note("restart \(restartCount)/\(settings.maxRestartAttempts) in \(Int(delay))s (\(reason))")

        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state == .restarting else { return }
            self.manualStop = false
            self.spawn()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setState(_ new: ServerState) {
        guard state != new else { return }
        let old = state
        state = new
        emitTransition(from: old, to: new)
        if new == .stopped || new == .failed {
            healthy = false
            pid = nil
            processMetrics = nil
            if new == .stopped { startedAt = nil }
            if isTemporaryJob, new == .failed, temporaryFinishedAt == nil {
                temporaryFinishedAt = Date()
            }
        }
        onStateChange?()
    }

    // MARK: - LocalProcessDelegate

    /// SwiftTerm reports the raw `waitpid` status. Convert normal exits from
    /// `code << 8` and signals to the shell convention `128 + signal` before
    /// exposing them through the API or using them as the CLI exit status.
    static func normalizedProcessExitCode(_ rawStatus: Int32?) -> Int32? {
        guard let rawStatus else { return nil }
        let signal = rawStatus & 0x7F
        if signal == 0 { return (rawStatus >> 8) & 0xFF }
        if signal != 0x7F { return 128 + signal }
        return rawStatus
    }

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.killWork?.cancel()
            self.killWork = nil
            self.stopHealthTimer()
            self.timeoutWork?.cancel()
            self.timeoutWork = nil
            let normalizedExitCode = Self.normalizedProcessExitCode(exitCode)
            self.lastExitCode = normalizedExitCode
            self.pid = nil
            self.healthy = false
            self.processMetrics = nil
            self.process = nil
            self.idle.clear()
            if self.isTemporaryJob { self.temporaryFinishedAt = Date() }

            let code = normalizedExitCode.map(String.init) ?? "signal"
            self.logs.note("process exited (\(code))")
            self.terminal?.feed(text: "\r\n\u{1B}[2m[portly] exited (\(code))\u{1B}[0m\r\n")

            if self.manualStop {
                self.manualStop = false
                self.setState(self.temporaryTimedOut ? .failed : .stopped)
                let completion = self.pendingStopCompletion
                self.pendingStopCompletion = nil
                completion?()
            } else if self.isTemporaryJob {
                if normalizedExitCode == 0 {
                    self.setState(.stopped)
                } else {
                    self.lastError = "Exited with code \(code)"
                    self.setState(.failed)
                    self.onFailed?(self)
                }
            } else {
                self.handleCrashRestart(reason: "exit \(code)")
            }
        }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        logs.append(bytes: slice)
        let receivedAt = Date()
        DispatchQueue.main.async { [weak self] in
            self?.idle.recordOutput(at: receivedAt)
            self?.terminal?.feed(byteArray: slice)
        }
    }

    func getWindowSize() -> winsize {
        guard let terminal = terminal else {
            return winsize(ws_row: UInt16(30), ws_col: UInt16(100), ws_xpixel: 0, ws_ypixel: 0)
        }
        let t = terminal.getTerminal()
        return winsize(
            ws_row: UInt16(t.rows), ws_col: UInt16(t.cols),
            ws_xpixel: UInt16(terminal.frame.width), ws_ypixel: UInt16(terminal.frame.height)
        )
    }

    // MARK: - TerminalViewDelegate (keyboard goes back to the process)

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        idle.recordInput(at: Date())
        process?.send(data: data)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard let process, process.running, process.childfd >= 0 else { return }
        var size = winsize(
            ws_row: UInt16(newRows), ws_col: UInt16(newCols),
            ws_xpixel: 0, ws_ypixel: 0
        )
        _ = ioctl(process.childfd, TIOCSWINSZ, &size)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func bell(source: TerminalView) {}

    // MARK: - Logs

    func logTail(_ count: Int) -> [String] { logs.tail(count) }

    func logQuery(_ query: LogQuery) -> (entries: [LogEntry], nextSeq: Int) { logs.query(query) }

    // MARK: - Events

    /// "project/server"; temporary jobs live in the "Temporary" project.
    var eventServerName: String { "\(projectName)/\(config.name)" }

    func emitEvent(_ type: PortlyEventType, _ message: String) {
        EventCenter.shared.record(serverID: id, server: eventServerName, type: type, message: message)
    }

    /// Set when a stop is only the first half of a restart, so the stop is not
    /// reported and the next start reads as `restarted`.
    private var eventRestartPending = false

    /// One event per real state change, never per health tick.
    private func emitTransition(from old: ServerState, to new: ServerState) {
        switch new {
        case .starting:
            if old == .restarting || eventRestartPending {
                emitEvent(.restarted, restartCount > 0
                    ? "restart \(restartCount)/\(settings.maxRestartAttempts): \(config.command)"
                    : config.command)
            } else {
                emitEvent(.started, config.command)
            }
            eventRestartPending = false
        case .running:
            emitEvent(.healthy, config.url.map { "healthy at \($0)" } ?? "healthy")
        case .unhealthy:
            if old == .starting, let message = startupTimeoutMessage {
                emitEvent(.startupTimeout, message)
            } else {
                emitEvent(.unhealthy, lastError ?? "health check failing")
            }
        case .restarting:
            break // handleCrashRestart already reported the crash and its reason.
        case .stopped:
            if pendingStopCompletion != nil {
                eventRestartPending = true
            } else if isTemporaryJob, lastExitCode == 0, !temporaryStoppedByUser {
                emitEvent(.tempSucceeded, "exited 0")
            } else if idleStoppedAt != nil {
                emitEvent(.idleStopped, lastError ?? "stopped while idle")
            } else {
                emitEvent(.stopped, lastExitCode.map { "exited (\($0))" } ?? "stopped")
            }
        case .failed:
            eventRestartPending = false
            let message = lastError ?? lastExitCode.map { "exited (\($0))" } ?? "failed"
            if isTemporaryJob {
                emitEvent(temporaryTimedOut ? .tempTimedOut : .tempFailed, message)
            } else {
                emitEvent(.failed, message)
            }
        }
    }

    /// Deletes this runtime's log files. Only for temporary jobs being pruned.
    func removeLogFiles() { logs.removeFiles() }

    func clearTerminal() {
        DispatchQueue.main.async { [weak self] in
            self?.terminal?.getTerminal().resetToInitialState()
            self?.terminal?.setNeedsDisplay(self?.terminal?.bounds ?? .zero)
        }
        logs.clear()
    }
}
