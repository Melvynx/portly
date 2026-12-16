@testable import PortlyApp
import PortlyCore
import XCTest

/// Opt in with PORTLY_BENCHMARK=1 and CFFIXED_USER_HOME pointing at an empty
/// scratch directory. No servers are started or stopped by these measurements.
final class PerformanceTests: XCTestCase {
    private func benchmark(_ name: String, count: Int = 15, _ work: () throws -> Int) rethrows {
        var timings: [Double] = []
        var result = 0
        for i in 0...count {
            let start = DispatchTime.now().uptimeNanoseconds
            result = try work()
            let end = DispatchTime.now().uptimeNanoseconds
            if i > 0 { timings.append(Double(end - start) / 1e6) }
        }
        print("PERF \(name) n=\(count) median=\(timings.sorted()[count/2])ms result=\(result)")
    }

    func testHotPaths() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PORTLY_BENCHMARK"] == "1" else { throw XCTSkip("Opt-in release benchmark") }
        let home = try XCTUnwrap(env["CFFIXED_USER_HOME"])
        guard FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path ==
            URL(fileURLWithPath: home).resolvingSymlinksInPath().path else { return XCTFail("Use a scratch home") }
        let roots = Set((env["PORTLY_BENCH_ROOTS"] ?? "").split(separator: ",").compactMap { Int32($0) })
        let sampled = expectation(description: "sampling")
        DispatchQueue.global(qos: .utility).async {
            for (external, details) in [(false, false), (true, false), (true, true)] {
                self.benchmark("sample external=\(external) details=\(details)", count: 11) {
                    let sample = ProcessMetricsSampler.sample(
                        rootProcessIDs: roots, includeExternalDetails: details, includeExternalProcesses: external
                    )
                    return sample.managedByRoot.values.reduce(0) { $0 + $1.processCount }
                }
            }
            sampled.fulfill()
        }
        wait(for: [sampled], timeout: 90)
        benchmark("free port") { PortInspector.occupant(of: 65431) == nil ? 1 : 0 }
        let projects = (0..<70).map { i in
            Project(id: "prj_\(i)", name: "Project \(i)", root: "/tmp/project-\(i)", servers: (0..<(i < 22 ? 2 : 1)).map { j in
                ServerConfig(id: "srv_\(i)_\(j)", name: "web-\(j)", command: "npm run dev", port: 3000 + 2*i + j)
            })
        }
        let settings = PortlyConfig(apiPort: 7800, projects: projects)
        // Exercise the real supervisor only in a fresh, isolated test home.
        let config = PortlyPaths.configFile
        guard !FileManager.default.fileExists(atPath: PortlyPaths.configDirectory.path) else {
            return XCTFail("CFFIXED_USER_HOME must be an unused scratch directory")
        }
        PortlyPaths.ensureDirectories()
        try JSONEncoder().encode(settings).write(to: config, options: .withoutOverwriting)
        let supervisor = Supervisor.shared
        let runtimes = Array(supervisor.runtimes.values)
        XCTAssertEqual(runtimes.count, 92)
        var notifications = 0
        let subscriptions = runtimes.map { $0.objectWillChange.sink { notifications += 1 } }
        withExtendedLifetime(subscriptions) {
            benchmark("stopped updates", count: 101) {
                notifications = 0
                for runtime in runtimes { runtime.updateProcessMetrics(nil) }
                return notifications
            }
        }
        benchmark("runtime status", count: 101) { runtimes.map(\.status).count }
        let snapshot = supervisor.status
        let payload = PortlyAPI.Envelope(ok: true, data: snapshot)
        try benchmark("pretty status", count: 101) { try PortlyAPI.encoder().encode(payload).count }
        try benchmark("wire status", count: 101) { try ControlServer.responseEncoder().encode(payload).count }

        // No listener: exercise the read worker directly, letting XCTest pump
        // the main queue while the worker requests its snapshots.
        let control = ControlServer(supervisor: supervisor, port: 7800)
        let checked = expectation(description: "read routes")
        DispatchQueue.global(qos: .userInitiated).async {
            func read(_ path: String) -> (Int, Data) {
                let request = "GET /\(path) HTTP/1.1\r\nHost: 127.0.0.1:7800\r\n\r\n"
                return control.routeRead(HTTPRequest(Data(request.utf8))!)
            }
            let status = read("status")
            XCTAssertEqual(status.0, 200)
            let decoded = try? PortlyAPI.decoder().decode(PortlyAPI.Envelope<PortlyStatus>.self, from: status.1)
            XCTAssertEqual(decoded?.data?.projects, snapshot.projects)
            XCTAssertEqual(read("ping").0, 200)
            XCTAssertEqual(read("config").0, 200)
            XCTAssertEqual(read("logs?server=srv_0_0").0, 200)
            XCTAssertEqual(read("logs?server=web-0").0, 400)
            XCTAssertEqual(read("logs?server=unknown").0, 404)
            XCTAssertEqual(read("ports").0, 400)
            XCTAssertEqual(read("temporary/status?id=missing").0, 404)
            XCTAssertEqual(read("unknown").0, 404)
            checked.fulfill()
        }
        wait(for: [checked], timeout: 5)

        let logs = LogStore(serverID: "perf_\(UUID())", maxLines: 5000, maxMB: 100)
        defer { logs.removeFiles() }
        let bytes = Array(String(repeating: "GET /api/health 200 in 17ms\r\n", count: 100).utf8)
        for _ in 0..<50 { logs.append(bytes: bytes[...]) }
        XCTAssertEqual(logs.tail(5000).count, 5000)
        benchmark("10000 log lines", count: 11) {
            for _ in 0..<100 { logs.append(bytes: bytes[...]) }
            return logs.tail(1).count
        }
    }
}
