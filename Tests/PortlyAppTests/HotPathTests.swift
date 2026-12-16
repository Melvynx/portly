import Darwin
@testable import PortlyApp
import PortlyCore
import XCTest

final class HotPathTests: XCTestCase {
    func testLogTailWrapsResizesAndClearsPartialLines() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).log")
        defer { try? FileManager.default.removeItem(at: url) }
        let log = LogStore(serverID: "test", maxLines: 100, maxMB: 1, fileURL: url)
        func append(_ text: String) { log.append(bytes: Array(text.utf8)[...]) }
        func lines(_ range: Range<Int>) -> [String] { range.map(String.init) }
        XCTAssertEqual(log.tail(10), [])
        append(lines(0..<211).joined(separator: "\r\n") + "\r")
        append("\n")
        XCTAssertEqual(log.tail(0), ["210"])
        XCTAssertEqual(log.tail(15), lines(196..<211))
        XCTAssertEqual(log.tail(1000), lines(111..<211))
        log.updateLimits(maxLines: 120, maxMB: 1)
        append(lines(211..<247).joined(separator: "\n") + "\n")
        XCTAssertEqual(log.tail(120), lines(127..<247))
        log.updateLimits(maxLines: 100, maxMB: 1)
        append("247\nunfinished")
        XCTAssertEqual(log.tail(120), lines(148..<248))
        log.clear()
        append("café\r\u{1b}[32mété\u{1b}[0m\r\n\n✅\n")
        XCTAssertEqual(log.tail(10), ["été", "", "✅"])
    }

    func testRingBufferKeepsSequenceCursorsAndHistory() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).log")
        let previous = url.deletingPathExtension().appendingPathExtension("1.log")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: previous)
        }
        var seen: [String] = []
        let log = LogStore(serverID: "test", maxLines: 100, maxMB: 1, fileURL: url)
        log.onLine = { seen.append($0) }
        func append(_ range: Range<Int>) {
            log.append(bytes: Array(range.map { "line \($0)\n" }.joined().utf8)[...])
        }
        append(0..<150)
        // Wrapped: the newest 100 lines, numbered from 51.
        let all = log.query(LogQuery(lines: LogQuery.maximumLines))
        XCTAssertEqual(all.entries.map(\.seq), Array(51...150))
        XCTAssertEqual(all.entries.first?.text, "line 50")
        XCTAssertEqual(all.nextSeq, 150)
        XCTAssertEqual(seen.count, 150)

        // Follow cursor: nothing new keeps the cursor, new lines come in order.
        XCTAssertEqual(log.query(LogQuery(lines: 10, after: 150)).entries, [])
        XCTAssertEqual(log.query(LogQuery(lines: 10, after: 150)).nextSeq, 150)
        log.note("starting: npm run dev")
        append(150..<155)
        let page = log.query(LogQuery(lines: 3, after: 150))
        XCTAssertEqual(page.entries.map(\.seq), [151, 152, 153])
        XCTAssertEqual(page.nextSeq, 153)
        let rest = log.query(LogQuery(lines: 100, after: page.nextSeq))
        XCTAssertEqual(rest.entries.map(\.text), ["line 152", "line 153", "line 154"])
        XCTAssertEqual(rest.nextSeq, 156)
        // A cursor older than the buffer, or from an earlier run, reads it all.
        XCTAssertEqual(log.query(LogQuery(lines: 1000, after: 3)).entries.count, 100)
        XCTAssertEqual(log.query(LogQuery(lines: 1000, after: 9999)).entries.count, 100)
        XCTAssertEqual(log.query(LogQuery(sinceRestart: true)).entries.first?.text, "[portly] starting: npm run dev")
        XCTAssertEqual(log.query(LogQuery(after: 140, sinceRestart: true)).entries.count, 6)
        XCTAssertEqual(log.query(LogQuery(grep: "LINE 15")).entries.count, 5)
        log.clear()
        append(155..<156)
        XCTAssertEqual(log.query(LogQuery()).entries.map(\.seq), [157])

        // History reload: a relaunch keeps the newest lines and their ISO times.
        let reloaded = LogStore(serverID: "test", maxLines: 100, maxMB: 1, fileURL: url)
        let history = reloaded.query(LogQuery(lines: LogQuery.maximumLines))
        XCTAssertEqual(history.entries.count, 100)
        XCTAssertEqual(history.entries.last?.text, "line 155")
        XCTAssertEqual(history.entries.map(\.seq), Array((history.nextSeq - 99)...history.nextSeq))
        XCTAssertLessThan(abs(history.entries.last!.time.timeIntervalSinceNow), 60)
    }

    func testBatchRotationKeepsTheCrossingLineInThePreviousFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).log")
        let previous = url.deletingPathExtension().appendingPathExtension("1.log")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: previous)
        }
        try Data(repeating: 65, count: 999_999).write(to: url)
        let log = LogStore(serverID: "test", maxLines: 100, maxMB: 1, fileURL: url)
        log.append(bytes: Array("first\nsecond\n".utf8)[...])
        XCTAssertEqual(log.tail(2), ["first", "second"])
        XCTAssertTrue(try String(contentsOf: previous, encoding: .utf8).hasSuffix(" first\n"))
        let active = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(active.hasSuffix(" second\n"))
        XCTAssertFalse(active.contains("first"))
    }

    func testKernelPortSnapshotRejectsTruncationAndGenerationChanges() {
        func data<T>(_ value: T) -> Data { withUnsafeBytes(of: value) { Data($0) } }
        var header = xinpgen()
        header.xig_len = UInt32(MemoryLayout<xinpgen>.stride)
        var listener = xtcpcb64()
        listener.xt_len = UInt32(MemoryLayout<xtcpcb64>.stride)
        listener.t_state = TSI_S_LISTEN
        listener.xt_inpcb.inp_lport = UInt16(5173).bigEndian
        var connected = listener
        connected.t_state = 4
        connected.xt_inpcb.inp_lport = UInt16(5174).bigEndian
        let rows = data(header) + data(listener) + data(connected) + data(listener)
        XCTAssertEqual(PortInspector.parseListeningPorts(rows + data(header)), [5173])
        XCTAssertNil(PortInspector.parseListeningPorts(rows.dropLast()))
        header.xig_gen += 1
        XCTAssertNil(PortInspector.parseListeningPorts(rows + data(header)))
        XCTAssertNil(PortInspector.parseListeningPorts(Data()))
    }

    func testManagedOnlySamplerAttributesChildrenToNearestRoot() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let parent = getpid(), pid = child.processIdentifier
        let first = ProcessMetricsSampler.sample(rootProcessIDs: [parent], includeExternalProcesses: false)
        XCTAssertTrue(first.externalProcesses.isEmpty)
        let group = try XCTUnwrap(first.managedByRoot[parent])
        XCTAssertTrue(group.processes.contains { $0.pid == pid && $0.parentPID == parent })
        XCTAssertEqual(group.processCount, group.processes.count)
        XCTAssertEqual(group.memoryBytes, group.processes.reduce(0) { $0 + $1.memoryBytes })
        let split = try XCTUnwrap(ProcessMetricsSampler.managedSample(roots: [parent, pid]))
        XCTAssertEqual(split[pid]?.processes.map(\.pid), [pid])
        XCTAssertFalse(try XCTUnwrap(split[parent]).processes.contains { $0.pid == pid })
        XCTAssertTrue(try XCTUnwrap(ProcessMetricsSampler.managedSample(roots: [])).isEmpty)
    }

    func testWireEnvelopeMatchesPrettyJSONIncludingDatesAndEscapes() throws {
        let payload = PortlyAPI.Envelope(ok: true, data: [
            "http://localhost:7800/a?x=1&y=2": Date(timeIntervalSince1970: 1_700_000_000)
        ])
        let old = try PortlyAPI.encoder().encode(payload)
        let wire = try ControlServer.responseEncoder().encode(payload)
        XCTAssertLessThan(wire.count, old.count)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: wire) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: old) as? NSDictionary)
        XCTAssertEqual(try PortlyAPI.decoder().decode(PortlyAPI.Envelope<[String: Date]>.self, from: wire).data,
                       payload.data)
    }
}

private final class ProbeProtocol: URLProtocol {
    static var paths: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.paths.append(url.path)
        if url.path == "/refused" || url.path == "/mutation" {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"data":{}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension HotPathTests {
    func testOnlyRefusedReadsProbeAndRetryOnce() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProbeProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = PortlyClient(port: 7800, session: session)
        ProbeProtocol.paths = []
        _ = try client.get("status", as: PortlyAPI.Empty.self)
        XCTAssertEqual(ProbeProtocol.paths, ["/status"])

        ProbeProtocol.paths = []
        XCTAssertThrowsError(try client.get("refused", as: PortlyAPI.Empty.self))
        XCTAssertEqual(ProbeProtocol.paths, ["/refused", "/ping", "/refused"])

        ProbeProtocol.paths = []
        XCTAssertThrowsError(try client.post("mutation", PortlyAPI.Empty(), as: PortlyAPI.Empty.self))
        XCTAssertEqual(ProbeProtocol.paths, ["/ping", "/mutation"])
    }
}
