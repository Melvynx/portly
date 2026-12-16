@testable import PortlyApp
import PortlyCore
import XCTest

final class DoctorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_780_000_000)

    /// Facts where only `directories` exist and only `executables` run.
    private func facts(directories: Set<String> = [], executables: Set<String> = []) -> DoctorFacts {
        var facts = DoctorFacts()
        facts.now = now
        facts.homeDirectory = "/Users/me"
        facts.logsDirectory = "/Users/me/.config/portly/logs"
        facts.directoryExists = { directories.contains($0) }
        facts.isExecutableFile = { executables.contains($0) }
        facts.resolvePath = { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
        return facts
    }

    private func server(_ id: String, _ name: String, _ command: String = "pnpm dev", port: Int? = nil, directory: String? = nil) -> ServerConfig {
        ServerConfig(id: id, name: name, command: command, port: port, directory: directory)
    }

    private func targets(_ issues: [DoctorIssue]) -> [String] {
        issues.map { "\($0.kind):\($0.target)" }
    }

    func testMissingDirectoryReportsRootOnceAndServerFolders() {
        let config = PortlyConfig(projects: [
            Project(name: "gone", root: "/nope", servers: [server("srv_a", "web")]),
            Project(name: "app", root: "/work/app", servers: [
                server("srv_b", "web"),
                server("srv_c", "api", directory: "packages/api"),
            ]),
        ])
        let issues = Doctor.missingDirectories(config, facts(directories: ["/work/app"]))
        XCTAssertEqual(targets(issues), ["missingDirectory:gone", "missingDirectory:app/api"])
        XCTAssertEqual(issues[0].severity, .error)
        XCTAssertEqual(issues[0].fix, "portly remove --project gone")
        XCTAssertTrue(issues[1].message.contains("/work/app/packages/api"))
        XCTAssertEqual(issues[1].fix, "portly update-server app/api --directory <path>")
    }

    func testDuplicateProjectPath() {
        let config = PortlyConfig(projects: [
            Project(name: "sav", root: "/work/sav"),
            Project(name: "sav copy", root: "/work/sav/", servers: [server("srv_x", "palette")]),
            Project(name: "other", root: "/work/other"),
        ])
        let issues = Doctor.duplicateProjectPaths(config, facts())
        XCTAssertEqual(targets(issues), ["duplicateProjectPath:sav copy"])
        XCTAssertEqual(issues[0].severity, .warning)
        XCTAssertEqual(issues[0].fix, "portly remove --project 'sav copy'")
        XCTAssertTrue(issues[0].message.contains("Re-add its 1 server to sav"))
    }

    func testScratchpadPath() {
        let config = PortlyConfig(projects: [
            Project(name: "demo", root: "/private/tmp/demo", servers: [server("srv_a", "web")]),
            Project(name: "app", root: "/work/app", servers: [
                server("srv_b", "preview", directory: "/Users/me/x/claude-501/abc/scratchpad/preview"),
                server("srv_c", "web"),
            ]),
        ])
        let issues = Doctor.scratchpadPaths(config, facts())
        XCTAssertEqual(targets(issues), ["scratchpadPath:demo", "scratchpadPath:app/preview"])
        XCTAssertEqual(issues[1].fix, "portly remove app/preview")
        for path in ["/tmp", "/var/folders/xy/T/a", "/x/claude-501/y"] {
            XCTAssertTrue(Doctor.isScratchPath(path), path)
        }
        for path in ["/tmpx/a", "/work/claude-code/app", "/Users/me/app"] {
            XCTAssertFalse(Doctor.isScratchPath(path), path)
        }
    }

    func testPortConflictSuggestsAFreePort() {
        let config = PortlyConfig(projects: [
            Project(name: "a", root: "/a", servers: [server("srv_1", "web", port: 3000)]),
            Project(name: "b", root: "/b", servers: [server("srv_2", "web", port: 3000), server("srv_3", "api", port: 3001)]),
        ])
        var facts = facts()
        facts.listeners = [3002: DoctorListener(pid: 9, command: "node")]
        let issues = Doctor.portConflicts(config, facts)
        XCTAssertEqual(targets(issues), ["portConflict:b/web"])
        XCTAssertEqual(issues[0].severity, .error)
        // 3001 is configured and 3002 is occupied, so the suggestion skips both.
        XCTAssertEqual(issues[0].fix, "portly update-server b/web --port 3003")
    }

    func testExternalPortOccupantOnlyForStoppedServersHeldOutsidePortly() {
        let config = PortlyConfig(projects: [Project(name: "a", root: "/a", servers: [
            server("srv_stopped", "web", port: 3000),
            server("srv_running", "api", port: 3001),
            server("srv_free", "docs", port: 3002),
            server("srv_temp", "preview", port: 3003),
        ])])
        var facts = facts()
        facts.serverStates = ["srv_running": .running]
        facts.portlyPorts = [3001, 3003] // 3003: a running temporary job
        facts.listeners = [
            3000: DoctorListener(pid: 42, command: "node"),
            3001: DoctorListener(pid: 43, command: "node"),
            3003: DoctorListener(pid: 44, command: "vite"),
        ]
        let issues = Doctor.externalPortOccupants(config, facts)
        XCTAssertEqual(targets(issues), ["portOccupiedByExternal:a/web"])
        XCTAssertEqual(issues[0].fix, "portly take-over a/web")
        XCTAssertTrue(issues[0].message.contains("node (pid 42)"))

        facts.listeners = nil
        XCTAssertTrue(Doctor.externalPortOccupants(config, facts).isEmpty)
        facts.listenersTimedOut = true
        XCTAssertEqual(Doctor.externalPortOccupants(config, facts).map(\.kind), ["inspectionTimedOut"])
    }

    func testFirstCommandToken() {
        let cases: [String: String?] = [
            "pnpm dev": "pnpm",
            "  ./bin/dev --port 1": "./bin/dev",
            "PORT=3000 pnpm dev": nil,
            "$HOME/bin/x": nil,
            "(cd web && pnpm dev)": nil,
            "\"my tool\" run": nil,
            "[ -f x ] && pnpm dev": "[",
            "~/bin/serve": "~/bin/serve",
            "~other/bin/serve": nil,
            "": nil,
        ]
        for (input, expected) in cases {
            XCTAssertEqual(Doctor.firstCommandToken(input), expected, input)
        }
    }

    func testUnknownCommand() {
        var withEnv = server("srv_env", "env", "mytool serve")
        withEnv.env = ["PATH": "/opt/custom/bin"]
        let config = PortlyConfig(projects: [Project(name: "a", root: "/work/a", servers: [
            server("srv_ok", "web", "pnpm dev"),
            server("srv_missing", "api", "bunx serve"),
            server("srv_builtin", "cd", "cd web && pnpm dev"),
            server("srv_assign", "assign", "FOO=1 nothing"),
            server("srv_rel_ok", "rel", "./bin/dev"),
            server("srv_rel_bad", "relbad", "./bin/missing"),
            server("srv_home", "home", "~/bin/serve"),
            withEnv,
        ])])
        var facts = facts(
            directories: ["/work/a"],
            executables: ["/usr/local/bin/pnpm", "/work/a/bin/dev", "/Users/me/bin/serve", "/opt/custom/bin/mytool"]
        )
        XCTAssertTrue(Doctor.unknownCommands(config, facts).isEmpty, "no PATH must skip the check")
        facts.launchPATH = "/usr/bin:/usr/local/bin"
        let issues = Doctor.unknownCommands(config, facts)
        XCTAssertEqual(targets(issues), ["unknownCommand:a/api", "unknownCommand:a/relbad"])
        XCTAssertEqual(issues[0].fix, "portly update-server a/api --command '<command>'")
    }

    func testUnusedServers() {
        let config = PortlyConfig(projects: [Project(name: "a", root: "/a", servers: [
            server("srv_old", "old"),
            server("srv_never", "never"),
            server("srv_recent", "recent"),
            server("srv_running", "running"),
            server("srv_nodata", "nodata"),
        ])])
        var facts = facts()
        let old = now.addingTimeInterval(-45 * 86_400)
        facts.serverStates = ["srv_running": .running]
        facts.serverLogs = [
            "srv_old": [
                DoctorLogFile(name: "srv_old.log", size: 10, modified: old),
                DoctorLogFile(name: "srv_old.1.log", size: 5, modified: old.addingTimeInterval(-3_600)),
            ],
            "srv_never": [DoctorLogFile(name: "srv_never.log", size: 0, modified: old)],
            "srv_recent": [DoctorLogFile(name: "srv_recent.log", size: 10, modified: now.addingTimeInterval(-2 * 86_400))],
            "srv_running": [DoctorLogFile(name: "srv_running.log", size: 10, modified: old)],
        ]
        let issues = Doctor.unusedServers(config, facts)
        XCTAssertEqual(targets(issues), ["unusedServers:a/old", "unusedServers:a/never"])
        XCTAssertEqual(issues[0].message, "Not started for 45 days.")
        XCTAssertEqual(issues[0].severity, .info)
        XCTAssertTrue(issues[1].message.hasPrefix("Never started"))
        XCTAssertEqual(issues[1].fix, "portly remove a/never")
    }

    func testStaleTemporaryLogs() {
        var facts = facts()
        facts.liveTemporaryIDs = ["tmp_live0001"]
        facts.temporaryLogs = [
            DoctorLogFile(name: "tmp_old00001.log", size: 2_000_000, modified: now.addingTimeInterval(-2 * 86_400)),
            DoctorLogFile(name: "tmp_old00001.1.log", size: 1_000_000, modified: now.addingTimeInterval(-2 * 86_400)),
            DoctorLogFile(name: "tmp_new00001.log", size: 1, modified: now.addingTimeInterval(-3_600)),
            DoctorLogFile(name: "tmp_live0001.log", size: 1, modified: now.addingTimeInterval(-3 * 86_400)),
        ]
        let issues = Doctor.staleTemporaryLogs(facts)
        XCTAssertEqual(targets(issues), ["staleTempLogs:logs"])
        XCTAssertTrue(issues[0].message.hasPrefix("2 temporary job logs older than 24h"), issues[0].message)
        XCTAssertEqual(issues[0].fix, "find /Users/me/.config/portly/logs -name 'tmp_*.log' -mtime +1 -delete")
        facts.temporaryLogs = Array(facts.temporaryLogs.suffix(2))
        XCTAssertTrue(Doctor.staleTemporaryLogs(facts).isEmpty)
    }

    func testReportOrdersSummarizesAndRenders() throws {
        let report = DoctorReport(issues: [
            DoctorIssue(severity: .info, kind: "staleTempLogs", target: "logs", message: "m1", fix: "f1"),
            DoctorIssue(severity: .error, kind: "portConflict", target: "a/web", message: "m2", fix: "f2"),
            DoctorIssue(severity: .warning, kind: "scratchpadPath", target: "demo", message: "m3", fix: "f3"),
        ])
        XCTAssertEqual(report.issues.map(\.severity), [.error, .warning, .info])
        XCTAssertEqual(report.summary, DoctorSummary(errors: 1, warnings: 1, infos: 1))
        XCTAssertEqual(report.exitCode, 1)
        let text = report.render()
        for expected in ["Errors (1)", "  ✕ a/web: m2 [portConflict]", "      fix: f2", "Warnings (1)", "Info (1)", "1 error, 1 warning, 1 info"] {
            XCTAssertTrue(text.contains(expected), "missing \(expected) in\n\(text)")
        }
        let empty = DoctorReport(issues: [])
        XCTAssertEqual(empty.exitCode, 0)
        XCTAssertEqual(empty.render(), "No issues found.")

        let decoded = try PortlyAPI.decoder().decode(
            DoctorReport.self,
            from: Data(#"{"issues":[],"summary":{"errors":0,"warnings":0,"infos":0}}"#.utf8)
        )
        XCTAssertEqual(decoded, empty)
        XCTAssertEqual(doctorShellQuote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(doctorShellQuote("sav/web"), "sav/web")
    }

    /// Real probes, read-only: lsof and the zsh login shell answer within the deadline.
    func testGatherFactsProbesTheSystemWithinItsDeadline() {
        let snapshot = Doctor.Snapshot(
            config: PortlyConfig(),
            serverStates: [:],
            portlyPorts: [],
            portlyPIDs: [],
            liveTemporaryIDs: []
        )
        let started = Date()
        let facts = Doctor.gatherFacts(snapshot, timeout: 8)
        XCTAssertLessThan(Date().timeIntervalSince(started), 9)
        XCTAssertNotNil(facts.listeners)
        XCTAssertTrue(facts.launchPATH?.split(separator: ":").contains("/usr/bin") ?? false, facts.launchPATH ?? "nil")
    }

    func testRunCombinesChecks() {
        let config = PortlyConfig(projects: [
            Project(name: "gone", root: "/nope"),
            Project(name: "demo", root: "/tmp/demo"),
        ])
        let report = Doctor.run(config: config, facts: facts(directories: ["/tmp/demo"]))
        XCTAssertEqual(targets(report.issues), ["missingDirectory:gone", "scratchpadPath:demo"])
        XCTAssertEqual(report.summary, DoctorSummary(errors: 1, warnings: 1, infos: 0))
    }
}
