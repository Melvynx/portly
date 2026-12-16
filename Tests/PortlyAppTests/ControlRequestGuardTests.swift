@testable import PortlyApp
import PortlyCore
import XCTest

final class ControlRequestGuardTests: XCTestCase {
    private let port = 7737

    private func status(
        _ method: String = "GET",
        host: String? = "127.0.0.1:7737",
        headers extra: [String: String] = [:],
        bodyLength: Int = 0
    ) -> Int? {
        var headers = extra
        if let host { headers["host"] = host }
        return ControlRequestGuard.validate(method: method, headers: headers, bodyLength: bodyLength, port: port)?.status
    }

    func testAllowsLocalToolRequests() {
        XCTAssertNil(status())
        XCTAssertNil(status(host: "localhost:7737"))
        XCTAssertNil(status(host: "[::1]:7737"))
        XCTAssertNil(status(host: "LocalHost:7737"))
        XCTAssertNil(status("POST", headers: ["content-type": "application/json"], bodyLength: 2))
        XCTAssertNil(status("POST", headers: ["content-type": "Application/JSON; charset=utf-8"], bodyLength: 2))
        XCTAssertNil(status(headers: ["sec-fetch-site": "none"]))
    }

    func testRejectsForeignHostForDNSRebinding() {
        XCTAssertEqual(status(host: "evil.example:7737"), 421)
        XCTAssertEqual(status(host: "127.0.0.1:8080"), 421)
        XCTAssertEqual(status(host: "127.0.0.1"), 421)
        XCTAssertEqual(status(host: nil), 421)
        XCTAssertEqual(status(host: "127.0.0.1:7737, evil.example:7737"), 421)
    }

    func testRejectsBrowserOrigins() {
        XCTAssertEqual(status(headers: ["origin": "https://evil.example"]), 403)
        XCTAssertEqual(status("POST", headers: ["origin": "null", "content-type": "application/json"], bodyLength: 2), 403)
        XCTAssertEqual(status(headers: ["sec-fetch-site": "cross-site"]), 403)
        XCTAssertEqual(status(headers: ["sec-fetch-site": "same-site"]), 403)
    }

    func testRequiresJSONContentTypeForBodies() {
        XCTAssertEqual(status("POST", headers: ["content-type": "text/plain"], bodyLength: 10), 415)
        XCTAssertEqual(status("POST", headers: ["content-type": "application/x-www-form-urlencoded"], bodyLength: 10), 415)
        XCTAssertEqual(status("POST", headers: ["content-type": "application/jsonp"], bodyLength: 10), 415)
        XCTAssertEqual(status("POST"), 415)
        XCTAssertEqual(status("GET", headers: ["content-type": "text/plain"], bodyLength: 10), 415)
    }

    func testParserLowercasesAndJoinsRepeatedHeaders() throws {
        let raw = "POST /temporary/run HTTP/1.1\r\nHost: 127.0.0.1:7737\r\nHOST: evil.example\r\n"
            + "Content-Type: text/plain\r\nContent-Length: 2\r\n\r\n{}"
        let request = try XCTUnwrap(HTTPRequest(Data(raw.utf8)))
        XCTAssertEqual(request.headers["host"], "127.0.0.1:7737, evil.example")
        XCTAssertEqual(request.headers["content-type"], "text/plain")
        XCTAssertEqual(request.body, Data("{}".utf8))
        XCTAssertEqual(
            ControlRequestGuard.validate(method: request.method, headers: request.headers, bodyLength: request.body.count, port: port)?.status,
            421
        )
    }

    func testTargetRequestOmitsAllUnlessRequested() throws {
        let bare = try XCTUnwrap(String(data: PortlyAPI.encoder().encode(PortlyAPI.TargetRequest(server: "web")), encoding: .utf8))
        XCTAssertFalse(bare.contains("all"))
        let all = try PortlyAPI.decoder().decode(PortlyAPI.TargetRequest.self, from: Data(#"{"all":true}"#.utf8))
        XCTAssertEqual(all.all, true)
    }
}
