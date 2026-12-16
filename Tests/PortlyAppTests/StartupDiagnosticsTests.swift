@testable import PortlyApp
import PortlyCore
import XCTest

final class StartupDiagnosticsTests: XCTestCase {
    private func kind(_ line: String, port: Int? = 3000) -> StartupDiagnosis.Kind? {
        StartupDiagnostics.match(line: line, configuredPort: port)?.kind
    }

    func testKnownSignatures() {
        XCTAssertEqual(kind("Error: listen EADDRINUSE: address already in use :::3000"), .portInUse)
        XCTAssertEqual(kind("OSError: [Errno 48] Address already in use"), .portInUse)
        XCTAssertEqual(kind("Port 3000 is in use"), .portInUse)
        XCTAssertEqual(kind("Port 5173 is in use, trying another one..."), .portMoved)
        XCTAssertEqual(kind(" ⚠ Port 3000 is in use, trying 3001 instead."), .portMoved)
        XCTAssertEqual(kind("Error: Cannot find module 'next/dist/bin/next'"), .missingModule)
        XCTAssertEqual(kind("  code: 'MODULE_NOT_FOUND',"), .missingModule)
        XCTAssertEqual(kind("zsh: command not found: vite"), .commandNotFound)
        XCTAssertEqual(kind("sh: next: command not found"), .commandNotFound)
        XCTAssertEqual(kind("sh: 1: vite: not found"), .commandNotFound)
        XCTAssertEqual(kind(" ELIFECYCLE  Command failed with exit code 1."), .scriptFailed)
        XCTAssertEqual(kind(" ERR_PNPM_RECURSIVE_RUN_FIRST_FAIL  web@0.1.0 dev: `next dev`"), .pnpmError)
        XCTAssertEqual(kind("npm error Missing script: \"dev\""), .missingScript)
        XCTAssertEqual(kind(" ERR_PNPM_NO_SCRIPT  Missing script: dev"), .missingScript)
        XCTAssertEqual(kind("zsh: permission denied: ./start.sh"), .permissionDenied)
        XCTAssertEqual(kind("Error: P1001: Can't reach database server at `localhost:5432`"), .databaseUnreachable)
        XCTAssertEqual(kind("Error: connect ECONNREFUSED 127.0.0.1:6379"), .dependencyDown)
        XCTAssertEqual(kind("error: Environment variable not found: DATABASE_URL."), .missingEnv)
        XCTAssertEqual(kind("ReferenceError: STRIPE_SECRET_KEY is not defined"), .missingEnv)
        XCTAssertEqual(kind("❌ Invalid environment variables: { DATABASE_URL: [ 'Required' ] }"), .missingEnv)
        XCTAssertEqual(kind(" ⨯ Failed to compile"), .compileFailed)
    }

    func testIgnoresNoiseAndPortlyNotes() {
        XCTAssertNil(kind("  VITE v5.0.0  ready in 300 ms"))
        XCTAssertNil(kind("ReferenceError: window is not defined"))
        XCTAssertNil(kind("ReferenceError: URL is not defined"))
        XCTAssertNil(kind("[portly] cannot start, Port 3000 is already used by node (pid 1)"))
        XCTAssertNil(kind("  ➜  Local:   http://localhost:3000/"))
        XCTAssertNil(kind("GET /api/users 404 not found"))
        XCTAssertNil(kind(""))
    }

    func testMessagesNameTheDetails() {
        let missing = StartupDiagnostics.match(line: "Error: Cannot find module 'express'", configuredPort: nil)
        XCTAssertEqual(missing?.message.contains("'express'"), true)
        let env = StartupDiagnostics.match(line: "Environment variable not found: DATABASE_URL", configuredPort: nil)
        XCTAssertEqual(env?.message.contains("DATABASE_URL"), true)
        let refused = StartupDiagnostics.match(line: "connect ECONNREFUSED 127.0.0.1:5432", configuredPort: nil)
        XCTAssertEqual(refused?.message.contains("127.0.0.1:5432"), true)
        let busy = StartupDiagnostics.match(line: "listen EADDRINUSE: address already in use 127.0.0.1:4000", configuredPort: 3000)
        XCTAssertEqual(busy?.port, 4000)
        let command = StartupDiagnostics.match(line: "zsh: command not found: vite", configuredPort: nil)
        XCTAssertEqual(command?.message.hasPrefix("command not found: vite"), true)
    }

    func testURLOnAnotherPortIsDrift() {
        let drift = StartupDiagnostics.match(line: "  ➜  Local:   http://localhost:5174/", configuredPort: 3000)
        XCTAssertEqual(drift?.kind, .urlPortMismatch)
        XCTAssertEqual(drift?.port, 5174)
        XCTAssertNil(StartupDiagnostics.match(line: "  ➜  Local:   http://localhost:5174/", configuredPort: nil))
    }

    func testViteMoveMergesWithItsURL() {
        let moved = StartupDiagnostics.match(line: "Port 5173 is in use, trying another one...", configuredPort: 5180)!
        let url = StartupDiagnostics.match(line: "  ➜  Local:   http://localhost:5174/", configuredPort: 5180)!
        let merged = StartupDiagnostics.combine(moved, url)
        XCTAssertEqual(merged.message, "Vite moved to 5174 because 5173 is in use — set --port $PORT or strictPort")
    }

    func testSpecificCauseBeatsGenericWrapper() {
        let module = StartupDiagnostics.match(line: "Error: Cannot find module 'x'", configuredPort: nil)!
        let lifecycle = StartupDiagnostics.match(line: " ELIFECYCLE  Command failed with exit code 1.", configuredPort: nil)!
        XCTAssertEqual(StartupDiagnostics.combine(module, lifecycle), module)
        XCTAssertEqual(StartupDiagnostics.combine(lifecycle, module), module)
        XCTAssertEqual(StartupDiagnostics.combine(nil, lifecycle), lifecycle)
    }

    func testPortDrift() {
        XCTAssertNil(StartupDiagnostics.portDrift(configuredPort: 3000, otherPorts: []))
        let drift = StartupDiagnostics.portDrift(configuredPort: 3000, otherPorts: [5173])
        XCTAssertEqual(drift?.kind, .portDrift)
        XCTAssertEqual(
            drift?.message,
            "the process listens on 5173, not the configured port 3000 — make the command honor PORT (--port $PORT) or set the server port to 5173"
        )
    }

    func testReadinessExitCodes() {
        func response(_ state: ServerState, ready: Bool) -> PortlyAPI.ReadinessResponse {
            PortlyAPI.ReadinessResponse(
                server: "p/web", url: nil, state: state, ready: ready, reused: false,
                startupMs: nil, diagnosis: nil, logTail: []
            )
        }
        XCTAssertEqual(response(.running, ready: true).exitCode, 0)
        XCTAssertEqual(response(.failed, ready: false).exitCode, 1)
        XCTAssertEqual(response(.stopped, ready: false).exitCode, 1)
        XCTAssertEqual(response(.starting, ready: false).exitCode, 124)
        XCTAssertEqual(response(.unhealthy, ready: false).exitCode, 124)
    }
}

final class EnsureResolverTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("portly-ensure-\(UUID().uuidString)")
        for dir in ["mono/apps/web", "mono/apps/api", "solo/src", "pair", "nested/inner"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(dir), withIntermediateDirectories: true
            )
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func path(_ relative: String) -> String { root.appendingPathComponent(relative).path }

    private func server(_ name: String, directory: String? = nil) -> ServerConfig {
        ServerConfig(name: name, command: "true", port: nil, directory: directory)
    }

    private func config() -> PortlyConfig {
        var config = PortlyConfig()
        config.projects = [
            Project(name: "mono", root: path("mono"), servers: [
                server("web", directory: "apps/web"),
                server("api", directory: "apps/api"),
                server("worker"),
            ]),
            Project(name: "solo", root: path("solo"), servers: [server("app")]),
            Project(name: "pair", root: path("pair"), servers: [server("one"), server("two")]),
            Project(name: "nested", root: path("nested"), servers: [server("outer")]),
            Project(name: "inner", root: path("nested/inner"), servers: [server("dev"), server("storybook")]),
        ]
        return config
    }

    private func resolve(_ relative: String, _ name: String? = nil) -> Result<EnsureResolver.Match, EnsureResolver.Failure> {
        EnsureResolver.resolve(path: path(relative), server: name, in: config())
    }

    private func target(_ relative: String, _ name: String? = nil) -> String? {
        try? resolve(relative, name).get().target
    }

    func testOnlyServerOfTheProject() {
        XCTAssertEqual(target("solo"), "solo/app")
        XCTAssertEqual(target("solo/src"), "solo/app")
    }

    func testServerDirectorySelectsThatServer() {
        XCTAssertEqual(target("mono/apps/api"), "mono/api")
        XCTAssertEqual(target("mono/apps/web"), "mono/web")
    }

    func testProjectRootPrefersUniqueWebOrDev() {
        XCTAssertEqual(target("mono"), "mono/web")
        XCTAssertEqual(target("nested/inner"), "inner/dev")
    }

    func testDeepestProjectRootWins() {
        XCTAssertEqual(target("nested"), "nested/outer")
        XCTAssertEqual(target("nested/inner", "storybook"), "inner/storybook")
    }

    func testExplicitServer() {
        XCTAssertEqual(target("mono/apps/web", "worker"), "mono/worker")
        XCTAssertEqual(target("pair", "two"), "pair/two")
        XCTAssertEqual(target("solo", "pair/one"), "pair/one")
        guard case .failure(let error) = resolve("pair", "three") else { return XCTFail("expected failure") }
        XCTAssertTrue(error.message.contains("pair/one, pair/two"), error.message)
    }

    func testAmbiguousListsCandidates() {
        guard case .failure(let error) = resolve("pair") else { return XCTFail("expected failure") }
        XCTAssertTrue(error.message.contains("pair/one, pair/two"), error.message)
    }

    func testOutsideEveryProject() {
        guard case .failure(let error) = EnsureResolver.resolve(path: "/", server: nil, in: config()) else {
            return XCTFail("expected failure")
        }
        XCTAssertTrue(error.message.contains("No Portly project contains"), error.message)
    }

    func testSymlinkAndPrivateTmpAgree() throws {
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("portly-link-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("mono"))
        defer { try? FileManager.default.removeItem(at: link) }
        let viaLink = EnsureResolver.resolve(path: link.appendingPathComponent("apps/api").path, server: nil, in: config())
        XCTAssertEqual(try? viaLink.get().target, "mono/api")

        XCTAssertEqual(EnsureResolver.canonical("/tmp"), EnsureResolver.canonical("/private/tmp"))
        XCTAssertEqual(
            EnsureResolver.canonical("/tmp/portly-does-not-exist/x"),
            EnsureResolver.canonical("/private/tmp/portly-does-not-exist/x")
        )
    }
}
