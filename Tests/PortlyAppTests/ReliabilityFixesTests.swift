@testable import PortlyApp
import PortlyCore
import XCTest

final class ReliabilityFixesTests: XCTestCase {
    // MARK: - Port validation

    func testPortValidationAcceptsOnlyTCPRange() {
        XCTAssertEqual(PortValidation.parse(""), .empty)
        XCTAssertEqual(PortValidation.parse("  "), .empty)
        XCTAssertEqual(PortValidation.parse("5173"), .valid(5173))
        XCTAssertEqual(PortValidation.parse(" 1 "), .valid(1))
        XCTAssertEqual(PortValidation.parse("65535"), .valid(65_535))
        XCTAssertEqual(PortValidation.parse("0"), .invalid)
        XCTAssertEqual(PortValidation.parse("65536"), .invalid)
        XCTAssertEqual(PortValidation.parse("-1"), .invalid)
        XCTAssertEqual(PortValidation.parse("99999999999999999999"), .invalid)
        XCTAssertEqual(PortValidation.parse("abc"), .invalid)
        XCTAssertNil(PortValidation.error(for: nil))
        XCTAssertNil(PortValidation.error(for: 3000))
        XCTAssertNotNil(PortValidation.error(for: 70_000))
        XCTAssertNotNil(PortValidation.error(for: 0))
    }

    func testHealthCheckRejectsOutOfRangePortWithoutTrapping() {
        XCTAssertFalse(HealthChecker.tcpReachable(port: 70_000, timeout: 0.1))
        XCTAssertFalse(HealthChecker.tcpReachable(port: -1, timeout: 0.1))
    }

    func testFirstAvailablePortNeverBuildsAnInvalidRange() {
        XCTAssertEqual(Supervisor.firstAvailablePort(startingAt: 70_000) { _ in true }, 3000)
        XCTAssertEqual(Supervisor.firstAvailablePort(startingAt: 65_536) { $0 >= 4000 }, 4000)
        XCTAssertEqual(Supervisor.firstAvailablePort(startingAt: -5) { _ in true }, 1)
        XCTAssertEqual(Supervisor.firstAvailablePort(startingAt: 65_535) { _ in true }, 65_535)
        XCTAssertEqual(Supervisor.firstAvailablePort(startingAt: 3000) { $0 == 3002 }, 3002)
        XCTAssertEqual(Supervisor.firstAvailablePort(startingAt: 65_530) { _ in false }, 65_530)
    }

    // MARK: - Startup timeout

    func testStartupTimeoutFiresOnlyAfterTheLimit() {
        let start = Date()
        XCTAssertFalse(ServerRuntime.startupTimedOut(startedAt: nil, now: start, timeoutSeconds: 120))
        XCTAssertFalse(ServerRuntime.startupTimedOut(
            startedAt: start, now: start.addingTimeInterval(119), timeoutSeconds: 120
        ))
        XCTAssertTrue(ServerRuntime.startupTimedOut(
            startedAt: start, now: start.addingTimeInterval(120), timeoutSeconds: 120
        ))
    }

    func testStartupTimeoutMessageNamesPortAndOtherListeners() {
        XCTAssertEqual(
            ServerRuntime.startupTimeoutDescription(port: 5180, healthURL: nil, timeoutSeconds: 120),
            "no listener on port 5180 after 120s"
        )
        let detailed = ServerRuntime.startupTimeoutDescription(
            port: 5180, healthURL: nil, timeoutSeconds: 120, otherPorts: [5173, 24678]
        )
        XCTAssertTrue(detailed.hasPrefix("no listener on port 5180 after 120s"))
        XCTAssertTrue(detailed.contains("5173, 24678"))
        XCTAssertEqual(
            ServerRuntime.startupTimeoutDescription(port: nil, healthURL: "https://x.test/up", timeoutSeconds: 120),
            "health check https://x.test/up still failing after 120s"
        )
    }

    // MARK: - Docker guard

    func testDockerBackendProcessesAreNeverSignalled() {
        XCTAssertTrue(PortInspector.isDockerBackendCommand("com.docker.backend"))
        XCTAssertTrue(PortInspector.isDockerBackendCommand("com.docker.backe"))
        XCTAssertTrue(PortInspector.isDockerBackendCommand("com.docker.vpnkit"))
        XCTAssertTrue(PortInspector.isDockerBackendCommand("vpnkit-bridge"))
        XCTAssertTrue(PortInspector.isDockerBackendCommand("Docker Desktop"))
        XCTAssertTrue(PortInspector.isDockerBackendCommand("dockerd"))
        XCTAssertFalse(PortInspector.isDockerBackendCommand("node"))
        XCTAssertFalse(PortInspector.isDockerBackendCommand("postgres"))
        let message = PortInspector.StopError.dockerBackend(port: 5432, command: "com.docker.backend")
            .errorDescription ?? ""
        XCTAssertTrue(message.contains("Refusing"))
        XCTAssertTrue(message.contains("5432"))
    }

    // MARK: - Temporary logs

    func testTemporaryLogFileNamesMapToJobIDs() {
        XCTAssertEqual(LogStore.temporaryServerID(fromLogFileName: "tmp_ab12cd34.log"), "tmp_ab12cd34")
        XCTAssertEqual(LogStore.temporaryServerID(fromLogFileName: "tmp_ab12cd34.1.log"), "tmp_ab12cd34")
        XCTAssertNil(LogStore.temporaryServerID(fromLogFileName: "srv_ab12cd34.log"))
        XCTAssertNil(LogStore.temporaryServerID(fromLogFileName: "tmp_ab12cd34.txt"))
    }

    func testSweepDeletesOnlyOldOrphanedTemporaryLogs() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("portly-sweep-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let now = Date()
        let old = now.addingTimeInterval(-48 * 3_600)
        let files: [String: Date] = [
            "tmp_old00001.log": old,
            "tmp_old00001.1.log": old,
            "tmp_live0001.log": old,
            "tmp_new00001.log": now,
            "srv_abcdef01.log": old,
        ]
        for (name, date) in files {
            let url = dir.appendingPathComponent(name)
            fm.createFile(atPath: url.path, contents: Data("x".utf8))
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }

        let removed = LogStore.sweepTemporaryLogs(
            in: dir, olderThan: 24 * 3_600, excluding: ["tmp_live0001"], now: now
        )

        XCTAssertEqual(removed, 2)
        let remaining = Set(try fm.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(remaining, ["tmp_live0001.log", "tmp_new00001.log", "srv_abcdef01.log"])
    }

    // MARK: - Temporary job lifecycle

    /// A real `true` job: stopping it after it succeeded (Stop/Kill All) must
    /// not turn the result into "stopped" (exit 130).
    func testStoppingAFinishedTemporaryJobKeepsItsResult() throws {
        let server = ServerConfig(
            id: "tmp_" + String(UUID().uuidString.prefix(8)).lowercased(),
            name: "true",
            command: "true",
            autoRestart: false
        )
        let project = Project(
            id: Supervisor.temporaryProjectID,
            name: "Temporary",
            icon: "clock.badge",
            color: Supervisor.temporaryProjectColor,
            root: FileManager.default.temporaryDirectory.path,
            servers: [server]
        )
        let runtime = ServerRuntime(config: server, project: project, settings: PortlyConfig())
        defer { runtime.removeLogFiles() }
        runtime.configureTemporaryJob(timeoutSeconds: 60)
        runtime.start()

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, runtime.temporaryJobStatus?.state.isFinished != true {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(runtime.temporaryJobStatus?.state, .succeeded)

        runtime.stop()

        XCTAssertEqual(runtime.temporaryJobStatus?.state, .succeeded)
        XCTAssertEqual(runtime.temporaryJobStatus?.exitCode, 0)
        XCTAssertTrue(runtime.isFinishedTemporaryJob)
    }
}
