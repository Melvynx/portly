@testable import PortlyApp
import PortlyCore
import XCTest

final class ObservabilityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    // MARK: - Path scope

    func testNormalizeFoldsPrivateTmpAndTrailingSlash() {
        XCTAssertEqual(PathScope.normalize("/private/tmp/portly-x/"), "/tmp/portly-x")
        XCTAssertEqual(PathScope.normalize("/tmp/portly-x"), "/tmp/portly-x")
        XCTAssertEqual(PathScope.normalize("/private/var/folders/ab"), "/var/folders/ab")
        XCTAssertEqual(PathScope.normalize("/a/b/../c"), "/a/c")
    }

    func testNormalizeResolvesSymlinks() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("portly-scope-\(UUID().uuidString)")
        let real = base.appendingPathComponent("real/app")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let link = base.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: base.appendingPathComponent("real"))
        XCTAssertEqual(PathScope.normalize(link.appendingPathComponent("app").path), PathScope.normalize(real.path))
    }

    func testContainsRespectsPathBoundaries() {
        XCTAssertTrue(PathScope.contains(root: "/a/app", path: "/a/app"))
        XCTAssertTrue(PathScope.contains(root: "/a/app", path: "/a/app/src"))
        XCTAssertFalse(PathScope.contains(root: "/a/app", path: "/a/application"))
        XCTAssertTrue(PathScope.contains(root: "/", path: "/a"))
        XCTAssertEqual(PathScope.matchDepth(path: "/a/b/c", candidates: ["/a", "/a/b", "/x"]), 2)
        XCTAssertNil(PathScope.matchDepth(path: "/z", candidates: ["/a"]))
    }

    // MARK: - Status filter

    private func server(
        _ id: String, project: String = "p", state: ServerState = .running, directory: String = "/tmp",
        startedAt: Date? = nil, lastError: String? = nil, temporary: Bool? = nil
    ) -> ServerStatus {
        ServerStatus(
            id: id, name: id, projectID: project, projectName: project, command: "run", port: nil,
            directory: directory, state: state, pid: nil, startedAt: startedAt, restartCount: 1,
            lastExitCode: nil, lastError: lastError, healthy: state == .running, url: nil, temporary: temporary
        )
    }

    private func project(_ id: String, root: String, servers: [ServerStatus]) -> ProjectStatus {
        ProjectStatus(id: id, name: id, icon: "", color: "", root: root, servers: servers, memoryLimitMode: .inherit)
    }

    private func sampleStatus() -> PortlyStatus {
        PortlyStatus(
            version: "t", apiPort: 1, projects: [
                project("mono", root: "/code/mono", servers: [
                    server("web", project: "mono", directory: "/code/mono/apps/web"),
                    server("api", project: "mono", state: .failed, directory: "/code/mono/apps/api", lastError: "boom"),
                ]),
                project("web-only", root: "/code/mono/apps/web", servers: [
                    server("site", project: "web-only", state: .starting, directory: "/code/mono/apps/web",
                           startedAt: now.addingTimeInterval(-45)),
                ]),
                project("other", root: "/code/other", servers: [
                    server("svc", project: "other", state: .stopped, directory: "/code/other"),
                ]),
            ],
            temporaryServers: [server("tmp_1", project: "portly-temporary", directory: "/code/mono/apps/web", temporary: true)]
        )
    }

    func testEmptyFilterReturnsStatusUnchanged() {
        let status = sampleStatus()
        let filtered = StatusFilter().apply(to: status, now: now) { _ in true }
        XCTAssertEqual(filtered.projects, status.projects)
        XCTAssertEqual(filtered.temporaryServers, status.temporaryServers)
    }

    func testHereKeepsDeepestMatchingProjects() {
        let status = sampleStatus()
        let deep = StatusFilter(path: "/code/mono/apps/web/src").apply(to: status, now: now) { _ in true }
        // Both "mono" (via its web server directory) and "web-only" match at the same depth.
        XCTAssertEqual(Set(deep.projects.map(\.id)), ["mono", "web-only"])
        XCTAssertEqual(deep.temporaryServers.map(\.id), ["tmp_1"])

        let root = StatusFilter(path: "/code/mono").apply(to: status, now: now) { _ in true }
        XCTAssertEqual(root.projects.map(\.id), ["mono"])
        XCTAssertTrue(root.temporaryServers.isEmpty)

        let none = StatusFilter(path: "/elsewhere").apply(to: status, now: now) { _ in true }
        XCTAssertTrue(none.projects.isEmpty)
    }

    func testProblemsFilterKeepsOnlyTroubledServersWithReason() {
        let status = sampleStatus()
        let filtered = StatusFilter(problems: true).apply(to: status, now: now) { $0 != "/code/other" }
        let kept = filtered.projects.flatMap(\.servers)
        XCTAssertEqual(kept.map(\.id), ["api", "site", "svc"])
        XCTAssertEqual(kept[0].problem, "failed: boom")
        XCTAssertEqual(kept[1].problem, "starting for 45s")
        XCTAssertEqual(kept[2].problem, "directory missing: /code/other")
        XCTAssertTrue(filtered.temporaryServers.isEmpty)
    }

    func testProblemRules() {
        let exists: (String) -> Bool = { _ in true }
        XCTAssertNil(StatusFilter.problem(for: server("a"), now: now, directoryExists: exists))
        XCTAssertNil(StatusFilter.problem(
            for: server("a", state: .starting, startedAt: now.addingTimeInterval(-5)), now: now, directoryExists: exists))
        XCTAssertEqual(StatusFilter.problem(for: server("a", state: .unhealthy), now: now, directoryExists: exists), "unhealthy")
        XCTAssertEqual(
            StatusFilter.problem(for: server("a", state: .restarting, lastError: "exit 1"), now: now, directoryExists: exists),
            "crashed, restart 1: exit 1"
        )
        // A finished temporary job's folder may be gone on purpose.
        XCTAssertNil(StatusFilter.problem(for: server("t", state: .stopped, temporary: true), now: now) { _ in false })
    }

    func testProjectAndServerFilters() {
        let status = sampleStatus()
        let byProject = StatusFilter(projectID: "other").apply(to: status, now: now) { _ in true }
        XCTAssertEqual(byProject.projects.map(\.id), ["other"])
        XCTAssertTrue(byProject.temporaryServers.isEmpty)

        let byServer = StatusFilter(serverID: "api").apply(to: status, now: now) { _ in true }
        XCTAssertEqual(byServer.projects.map(\.id), ["mono"])
        XCTAssertEqual(byServer.projects[0].servers.map(\.id), ["api"])

        let tempServer = StatusFilter(serverID: "tmp_1").apply(to: status, now: now) { _ in true }
        XCTAssertTrue(tempServer.projects.isEmpty)
        XCTAssertEqual(tempServer.temporaryServers.map(\.id), ["tmp_1"])
    }

    // MARK: - Log filter

    private func entries(_ texts: [String], start: Date? = nil) -> [LogEntry] {
        let base = start ?? now
        return texts.enumerated().map { LogEntry(seq: $0.offset + 1, time: base.addingTimeInterval(Double($0.offset)), text: $0.element) }
    }

    func testTailAndCursor() {
        let all = entries((1...10).map { "line \($0)" })
        let tail = LogFilter.apply(all, query: LogQuery(lines: 3))
        XCTAssertEqual(tail.entries.map(\.seq), [8, 9, 10])
        XCTAssertEqual(tail.nextSeq, 10)

        let after = LogFilter.apply(all, query: LogQuery(lines: 2, after: 5))
        XCTAssertEqual(after.entries.map(\.seq), [6, 7], "following returns the oldest unread page")
        XCTAssertEqual(after.nextSeq, 7)

        let caughtUp = LogFilter.apply(all, query: LogQuery(after: 10))
        XCTAssertTrue(caughtUp.entries.isEmpty)
        XCTAssertEqual(caughtUp.nextSeq, 10)

        let stale = LogFilter.apply(all, query: LogQuery(lines: 2, after: 99))
        XCTAssertEqual(stale.entries.map(\.seq), [9, 10], "a cursor from an earlier run starts over")
    }

    func testSinceAndSinceRestart() {
        let all = entries(["old", "[portly] starting: npm run dev", "a", "[portly] starting: npm run dev", "b", "c"])
        let since = LogFilter.apply(all, query: LogQuery(since: now.addingTimeInterval(4)))
        XCTAssertEqual(since.entries.map(\.text), ["b", "c"])

        let restart = LogFilter.apply(all, query: LogQuery(sinceRestart: true))
        XCTAssertEqual(restart.entries.map(\.text), ["[portly] starting: npm run dev", "b", "c"])
    }

    func testErrorsKeepContextAndStackFrames() {
        let all = entries([
            "ready", "compiling", "ok 1", "ok 2",
            "TypeError: x is undefined",
            "    at foo (/app/a.js:1:2)",
            "    at bar (/app/b.js:3:4)",
            "after 1", "after 2", "after 3",
            "npm ERR! code 1",
            "tail",
        ])
        let result = LogFilter.apply(all, query: LogQuery(errors: true))
        XCTAssertEqual(result.entries.map(\.text), [
            "ok 1", "ok 2",
            "TypeError: x is undefined",
            "    at foo (/app/a.js:1:2)",
            "    at bar (/app/b.js:3:4)",
            "after 1", "after 2", "after 3",
            "npm ERR! code 1",
            "tail",
        ])
    }

    func testErrorPatterns() {
        for line in ["Error: nope", "Unhandled exception", "Traceback (most recent call last):", "panic: oops",
                     "build failed", "✖ 1 problem", "⨯ Failed to compile", "npm ERR! missing", "FATAL boom"] {
            XCTAssertTrue(LogFilter.isError(line), line)
        }
        XCTAssertFalse(LogFilter.isError("ready in 300 ms"))
        XCTAssertTrue(LogFilter.isStackFrame("  File \"app.py\", line 3, in <module>"))
        XCTAssertTrue(LogFilter.isStackFrame("\tmain.go:12 +0x1d"))
        XCTAssertFalse(LogFilter.isStackFrame("at the end"))
    }

    func testGrepIsCaseInsensitiveAndCombines() {
        let all = entries(["DB connected", "error: db timeout", "error: cache miss", "db idle"])
        XCTAssertEqual(LogFilter.apply(all, query: LogQuery(grep: "db")).entries.map(\.seq), [1, 2, 4])
        XCTAssertEqual(LogFilter.apply(all, query: LogQuery(after: 1, grep: "DB")).entries.map(\.seq), [2, 4])
    }

    func testFileLineRoundTripAndLegacyStamps() {
        let time = Date(timeIntervalSince1970: 1_800_000_000.25)
        let line = LogFilter.fileLine("hello world", at: time)
        let parsed = LogFilter.parseFileLine(String(line.dropLast()), fallback: now)
        XCTAssertEqual(parsed.text, "hello world")
        XCTAssertEqual(parsed.time.timeIntervalSince1970, time.timeIntervalSince1970, accuracy: 0.001)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Paris")!
        let modified = calendar.date(from: DateComponents(year: 2026, month: 12, day: 16, hour: 1, minute: 0))!
        let legacy = LogFilter.parseFileLine("23:59:30 late line", fallback: modified, calendar: calendar)
        XCTAssertEqual(legacy.text, "late line")
        XCTAssertEqual(calendar.component(.day, from: legacy.time), 15, "a stamp after the file's mtime is from the day before")

        let bare = LogFilter.parseFileLine("no stamp here", fallback: modified)
        XCTAssertEqual(bare.text, "no stamp here")
        XCTAssertEqual(bare.time, modified)
    }

    func testLogStoreReadsTailOfExistingFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("portly-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let content = (1...50).map { LogFilter.fileLine("line \($0)", at: now.addingTimeInterval(Double($0))) }.joined()
        try content.write(to: url, atomically: true, encoding: .utf8)
        let tail = LogStore.readTail(of: url, maxLines: 5)
        XCTAssertEqual(tail.map(\.1), ["line 46", "line 47", "line 48", "line 49", "line 50"])
        XCTAssertEqual(tail.last?.0.timeIntervalSince1970 ?? 0, now.timeIntervalSince1970 + 50, accuracy: 0.001)
    }

    func testLogQueryParsing() throws {
        let parsed = try ControlServer.logQuery([
            "tail": "50", "since": "1700000000", "sinceRestart": "1", "errors": "true", "grep": "db",
        ]).get()
        XCTAssertEqual(parsed.lines, 50)
        XCTAssertEqual(parsed.since, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertTrue(parsed.sinceRestart)
        XCTAssertTrue(parsed.errors)
        XCTAssertEqual(parsed.grep, "db")

        let follow = try ControlServer.logQuery(["after": "12"]).get()
        XCTAssertEqual(follow.after, 12)
        XCTAssertEqual(follow.lines, LogQuery.maximumLines)
        XCTAssertThrowsError(try ControlServer.logQuery(["since": "5m"]).get())
    }

    // MARK: - Events

    func testEventRingKeepsCapacityAndFilters() {
        var ring = EventRing(capacity: 3)
        for index in 1...5 {
            ring.append(server: "p/s\(index % 2)", serverID: "s\(index % 2)", type: .started, message: "\(index)")
        }
        XCTAssertEqual(ring.events.map(\.seq), [3, 4, 5])
        XCTAssertEqual(ring.lastSeq, 5)
        XCTAssertEqual(ring.response(after: 3).events.map(\.seq), [4, 5])
        XCTAssertEqual(ring.response(after: 0, serverID: "s1").events.map(\.seq), [3, 5])
        XCTAssertEqual(ring.response(after: 5).nextSeq, 5)
        XCTAssertEqual(ring.response(after: 42).events.map(\.seq), [3, 4, 5], "cursor from an earlier run")
    }

    func testUntilEvaluation() {
        XCTAssertEqual(EventUntil.healthy.evaluate(.healthy), .reached)
        XCTAssertEqual(EventUntil.healthy.evaluate(.failed), .failed("reached failed"))
        XCTAssertEqual(EventUntil.healthy.evaluate(.tempTimedOut), .failed("reached tempTimedOut"))
        XCTAssertNil(EventUntil.healthy.evaluate(.started))
        XCTAssertEqual(EventUntil.healthy.evaluate(.stopped), .failed("reached stopped"))
        XCTAssertEqual(EventUntil.failed.evaluate(.tempFailed), .reached)
        XCTAssertNil(EventUntil.failed.evaluate(.healthy))
        XCTAssertEqual(EventUntil.stopped.evaluate(.idleStopped), .reached)
        XCTAssertEqual(EventUntil.stopped.evaluate(.tempSucceeded), .reached)
        XCTAssertEqual(EventUntil.stopped.evaluate(.failed), .failed("reached failed"))

        XCTAssertEqual(EventUntil.healthy.evaluate(server("a")), .reached)
        XCTAssertNil(EventUntil.healthy.evaluate(server("a", state: .starting)))
        XCTAssertEqual(EventUntil.healthy.evaluate(server("a", state: .failed)), .failed("is failed"))
        XCTAssertEqual(EventUntil.healthy.evaluate(server("a", state: .stopped)), .failed("is stopped (start it first)"))
        XCTAssertEqual(EventUntil.stopped.evaluate(server("a", state: .stopped)), .reached)
        XCTAssertEqual(EventUntil.failed.evaluate(server("a", state: .failed)), .reached)
    }

    func testEventCenterAnswersAtOnceOrHoldsUntilAnEvent() {
        let center = EventCenter()
        center.record(serverID: "a", server: "p/a", type: .started, message: "go")

        var immediate: EventsResponse?
        center.wait(after: 0, serverID: nil, seconds: 30) { immediate = $0 }
        XCTAssertEqual(immediate?.events.map(\.type), [.started])

        let held = expectation(description: "held reply delivered on the next matching event")
        var delivered: EventsResponse?
        center.wait(after: 1, serverID: "a", seconds: 30) { delivered = $0; held.fulfill() }
        XCTAssertNil(delivered, "no event yet: the reply is held without blocking")
        center.record(serverID: "b", server: "p/b", type: .healthy, message: "other server")
        XCTAssertNil(delivered, "an event for another server does not release the wait")
        center.record(serverID: "a", server: "p/a", type: .healthy, message: "up")
        wait(for: [held], timeout: 1)
        XCTAssertEqual(delivered?.events.map(\.type), [.healthy])
        XCTAssertEqual(delivered?.nextSeq, 3)
    }

    func testEventCenterTimesOutWithEmptyPage() {
        let center = EventCenter()
        let done = expectation(description: "timeout reply")
        var reply: EventsResponse?
        center.wait(after: 0, serverID: nil, seconds: 1) { reply = $0; done.fulfill() }
        wait(for: [done], timeout: 3)
        XCTAssertEqual(reply?.events.count, 0)
    }
}
