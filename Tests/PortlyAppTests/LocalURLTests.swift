@testable import PortlyApp
import PortlyCore
import XCTest

@MainActor
final class LocalURLTests: XCTestCase {
    func testLegacyConfigAndNamedServerRoundTrip() throws {
        let legacy = Data(#"{"name":"web","command":"pnpm dev","port":5173}"#.utf8)
        var server = try PortlyAPI.decoder().decode(ServerConfig.self, from: legacy)
        XCTAssertNil(server.hostname)
        XCTAssertEqual(server.url, "http://localhost:5173")
        server.hostname = "Studio.local"
        let decoded = try PortlyAPI.decoder().decode(ServerConfig.self, from: PortlyAPI.encoder().encode(server))
        XCTAssertEqual(decoded.hostname, "studio.local")
        XCTAssertEqual(decoded.url, "http://studio.local")
        XCTAssertTrue(SidebarSearch.matchesServer(decoded, query: "STUDIO.LOCAL"))
        XCTAssertEqual(HealthChecker.resolvedHealthURL(for: ServerConfig(
            name: "web", command: "dev", port: 5173, hostname: "studio.local", healthURL: "/live"
        ))?.absoluteString, "http://localhost:5173/live")
    }

    func testNamesAreUniqueAcrossProjectsAndReservedHosts() {
        let server = ServerConfig(name: "web", command: "dev", port: 3000, hostname: "Demo.local")
        let project = Project(name: "First", root: "/tmp", servers: [server])
        let config = PortlyConfig(projects: [project])
        let reserved = LocalHostname.reservedNames(in: """
            # 127.0.0.1 ignored.local
            127.0.0.1 existing.LOCAL alias.local. # ignored.local
            ::1 other.local
            """)
        XCTAssertEqual(reserved, ["existing.local", "alias.local", "other.local"])
        XCTAssertNotNil(config.hostnameError("Alias.local", port: 5173, reserved: reserved))
        XCTAssertNotNil(config.hostnameError(" DEMO.LOCAL ", port: 5173, reserved: reserved))
        XCTAssertNil(config.hostnameError("demo.local", port: 3000, excluding: server.id, reserved: reserved))
        XCTAssertNil(config.hostnameError(nil, port: nil, reserved: reserved))
    }

    func testOnlyValidNamesAndUpstreams() {
        let config = PortlyConfig(apiPort: 7777)
        for invalid in [
            "", ".local", "bad", "a.b.local", "example.org", "http://a.local", "a.local:80",
            "-a.local", "a-.local", "x_y.local", "*.local", "x\n.local", "🎨.local",
            String(repeating: "a", count: 64) + ".local",
        ] {
            XCTAssertNotNil(config.hostnameError(invalid, port: 3000, reserved: []), invalid)
        }
        for port in [nil, 0, 80, 7777, -1, 65536] {
            XCTAssertNotNil(config.hostnameError("web.local", port: port, reserved: []))
        }
        XCTAssertNil(config.hostnameError("web-2.local", port: 65535, reserved: []))
    }

    func testUpdateRequestDistinguishesClearFromOmission() throws {
        var request = PortlyAPI.UpdateServerRequest(server: "demo/web")
        func roundTrip() throws -> String? {
            try PortlyAPI.decoder().decode(PortlyAPI.UpdateServerRequest.self, from: PortlyAPI.encoder().encode(request)).hostname
        }
        XCTAssertNil(try roundTrip())
        request.hostname = "demo.local"
        XCTAssertEqual(try roundTrip(), "demo.local")
        request.hostname = ""
        XCTAssertEqual(try roundTrip(), "")
    }

    func testBonjourRegistrationAndLiveRouteWithdrawal() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Capture the app's route updates without competing for the real HTTP port.
        let worker = folder.appendingPathComponent("worker")
        let snapshots = worker.appendingPathExtension("routes")
        try "#!/bin/sh\necho ready\nexec cat > \"$0.routes\"\n"
            .write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let urls = LocalURLs(executable: worker)
        defer { urls.stop() }
        let host = UUID().uuidString.lowercased() + ".local"
        let second = UUID().uuidString.lowercased() + ".local"
        func waitForRoutes(_ expected: LocalURLs.Routes) {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                let updates = try? String(contentsOf: snapshots, encoding: .utf8)
                if let last = updates?.split(separator: "\n").last,
                   let table = try? JSONDecoder().decode(LocalURLs.Routes.self, from: Data(last.utf8)),
                   table == expected { return }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTFail("Missing proxy update for \(expected). \(urls.error(for: host) ?? "")")
        }
        urls.apply([host: 3000, second: 3001])
        waitForRoutes([host: 3000, second: 3001])
        let pid = try XCTUnwrap(urls.pid)
        urls.apply([second: 3001])
        waitForRoutes([second: 3001])
        XCTAssertEqual(urls.pid, pid)
        urls.apply([:])
        XCTAssertNil(urls.pid)
    }

    func testBusyProxyReportsFailureAndCancelsRetryWhenStopped() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let worker = folder.appendingPathComponent("worker")
        try "#!/bin/sh\nexit 2\n".write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        let urls = LocalURLs(executable: worker)
        let failed = expectation(description: "worker reported busy port")
        urls.onChange = { [weak urls] in
            if urls?.error(for: "portly-test.local")?.contains("Port 80") == true { failed.fulfill() }
        }
        urls.apply(["portly-test.local": 3000])
        wait(for: [failed], timeout: 3)
        XCTAssertEqual(urls.error(for: "second.local"), urls.error(for: "portly-test.local"))
        urls.apply([:])
        XCTAssertNil(urls.pid)
        XCTAssertNil(urls.error(for: "portly-test.local"))
    }
}
