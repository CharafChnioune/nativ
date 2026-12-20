import CryptoKit
import XCTest
@testable import Nativ

final class AmsiTaskServerTests: XCTestCase {
    private func request(_ method: String, _ path: String, host: String = "127.0.0.1:4100", key: String = "k", body: String = "") -> AmsiTaskServer.Request {
        let text = "\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\nAuthorization: Bearer \(key)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        return AmsiTaskServer.Request.parse(Data(text.utf8))!.request
    }

    private func status(_ request: AmsiTaskServer.Request, busy: Bool = false) -> String? {
        AmsiTaskServer.refusal(request, port: 4100, key: "k", busy: busy)?.status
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
        XCTAssertNil(status(request("GET", "/status"), busy: true))
        XCTAssertEqual(status(request("POST", "/task", host: "evil.example:4100", body: task)), "403 Forbidden")
        XCTAssertEqual(status(request("POST", "/task", host: "localhost:4100", body: task)), "403 Forbidden")
        XCTAssertEqual(status(request("POST", "/task", key: "other", body: task)), "401 Unauthorized")
        XCTAssertEqual(status(request("GET", "/status", key: "")), "401 Unauthorized")
        XCTAssertEqual(AmsiTaskServer.refusal(request("GET", "/status", key: ""), port: 4100, key: "", busy: false)?.status, "401 Unauthorized")
    }

    func testASenderIsKnownOnlyByAFreshSignatureOverThisTask() throws {
        let signer = Curve25519.Signing.PrivateKey(), key = signer.publicKey.rawRepresentation.base64EncodedString()
        func task(_ text: String, signed: String, time: Int) throws -> AmsiTaskServer.Request {
            let signature = try signer.signature(for: Data("\(time)\n\(signed)".utf8)).base64EncodedString()
            let body = try JSONSerialization.data(withJSONObject: ["text": text, "time": time, "key": key, "signature": signature])
            return request("POST", "/task", body: String(decoding: body, as: UTF8.self))
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sender = AmsiTaskServer.sender(try task("open Safari", signed: "open Safari", time: 1_800_000_010), now: now)
        XCTAssertEqual(sender?.key, key)
        XCTAssertEqual(sender?.time, 1_800_000_010)
        XCTAssertNil(AmsiTaskServer.sender(try task("empty the Trash", signed: "open Safari", time: 1_800_000_010), now: now), "another text than the signed one")
        XCTAssertNil(AmsiTaskServer.sender(try task("open Safari", signed: "open Safari", time: 1_799_999_900), now: now), "an old signature")
        XCTAssertNil(AmsiTaskServer.sender(request("POST", "/task", body: "{\"text\":\"open Safari\"}"), now: now), "no signature")
        XCTAssertEqual(AmsiTaskServer.mark(Data(repeating: 7, count: 32).base64EncodedString()).count, 24)
        XCTAssertNotEqual(AmsiTaskServer.mark(key), AmsiTaskServer.mark(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()))
    }

    func testATaskNeedsAFreeAmsiAndAText() {
        let task = "{\"text\":\"open Safari\"}"
        XCTAssertEqual(status(request("POST", "/task", body: task), busy: true), "409 Conflict")
        XCTAssertEqual(status(request("POST", "/task", body: "{\"text\":\"  \"}")), "400 Bad Request")
        XCTAssertEqual(status(request("POST", "/task", body: "{\"text\":\"\(String(repeating: "a", count: 4001))\"}")), "400 Bad Request")
        XCTAssertEqual(status(request("GET", "/task")), "404 Not Found")
        XCTAssertEqual(status(request("POST", "/stop")), "404 Not Found")
    }
}
