import AppKit
import XCTest
@testable import Nativ

final class AmsiTaskServerTests: XCTestCase {
    private func request(_ method: String, _ path: String, host: String = "127.0.0.1:4100", key: String = "k", body: String = "") -> AmsiTaskServer.Request {
        let text = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(key)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        return AmsiTaskServer.Request.parse(Data(text.utf8))!.request
    }

    private func status(_ request: AmsiTaskServer.Request, allowed: Bool = true, busy: Bool = false) -> String? {
        AmsiTaskServer.refusal(request, port: 4100, key: "k", allowed: allowed, busy: busy)?.status
    }

    func testARequestIsReadOnlyWhenItsWholeBodyHasArrived() {
        let head = "POST /task HTTP/1.1\r\nHost: 127.0.0.1:4100\r\nContent-Length: 13\r\n\r\n"
        XCTAssertNil(AmsiTaskServer.Request.parse(Data("POST /task HTTP/1.1\r\nHost: x".utf8)))
        XCTAssertEqual(AmsiTaskServer.Request.parse(Data((head + "{\"text\"").utf8))?.complete, false)
        let whole = AmsiTaskServer.Request.parse(Data((head + "{\"text\":\"hi\"}").utf8))
        XCTAssertEqual(whole?.complete, true)
        XCTAssertEqual(whole.flatMap { AmsiTaskServer.text($0.request) }, "hi")
    }

    func testOnlyTheLoopbackHostWithTheKeyGetsIn() {
        let task = "{\"text\":\"open Safari\"}"
        XCTAssertNil(status(request("POST", "/task", body: task)))
        XCTAssertNil(status(request("GET", "/status"), allowed: false))
        XCTAssertEqual(status(request("POST", "/task", host: "evil.example:4100", body: task)), "403 Forbidden")
        XCTAssertEqual(status(request("POST", "/task", host: "localhost:4100", body: task)), "403 Forbidden")
        XCTAssertEqual(status(request("POST", "/task", key: "other", body: task)), "401 Unauthorized")
        XCTAssertEqual(status(request("GET", "/status", key: "")), "401 Unauthorized")
        XCTAssertEqual(AmsiTaskServer.refusal(request("GET", "/status", key: ""), port: 4100, key: "", allowed: true, busy: false)?.status, "401 Unauthorized")
    }

    func testASenderIsFoundByItsSocketAndJudgedByItsSignature() throws {
        // A connection from this process to its own listener: the sender it finds is this process.
        let server = socket(AF_INET, SOCK_STREAM, 0), client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(server); close(client) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0,
                                  sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        func port(_ descriptor: Int32) -> UInt16 {
            var bound = sockaddr_in()
            _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(descriptor, $0, &length) } }
            return UInt16(bigEndian: bound.sin_port)
        }
        XCTAssertEqual(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(server, $0, length) } }, 0)
        XCTAssertEqual(Darwin.listen(server, 1), 0)
        address.sin_port = port(server).bigEndian
        XCTAssertEqual(withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(client, $0, length) } }, 0)
        XCTAssertEqual(AmsiTaskServer.sender(port: port(client), ours: port(server)), getpid())
        XCTAssertNil(AmsiTaskServer.sender(port: port(client), ours: 1))

        XCTAssertFalse(AmsiTaskServer.signed(getpid()), "the test runner is not Amsi XR")
        XCTAssertFalse(AmsiTaskServer.signed(nil))
        let finder = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first)
        XCTAssertTrue(AmsiTaskServer.signed(finder.processIdentifier, as: "identifier \"com.apple.finder\" and anchor apple"))
        XCTAssertFalse(AmsiTaskServer.signed(finder.processIdentifier))
    }

    func testATaskNeedsTheOwnersSwitchAFreeAmsiAndAText() {
        let task = "{\"text\":\"open Safari\"}"
        XCTAssertEqual(status(request("POST", "/task", body: task), allowed: false), "403 Forbidden")
        XCTAssertEqual(status(request("POST", "/task", body: task), busy: true), "409 Conflict")
        XCTAssertEqual(status(request("POST", "/task", body: "{\"text\":\"  \"}")), "400 Bad Request")
        XCTAssertEqual(status(request("POST", "/task", body: "{\"text\":\"\(String(repeating: "a", count: 4001))\"}")), "400 Bad Request")
        XCTAssertEqual(status(request("GET", "/task")), "404 Not Found")
        XCTAssertEqual(status(request("POST", "/stop")), "404 Not Found")
    }
}
