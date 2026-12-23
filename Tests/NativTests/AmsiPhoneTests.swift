import XCTest
@testable import Nativ

@MainActor
final class AmsiPhoneTests: XCTestCase {
    private func request(_ method: String, _ path: String, host: String = "mac.tail.ts.net:8443") -> AmsiTaskServer.Request {
        AmsiTaskServer.Request.parse(Data("\(method) \(path) HTTP/1.1\r\nHost: \(host)\r\n\r\n".utf8))!.request
    }

    func testTheCodeFromTheMacWorksOnceAndOnlyForTwoMinutes() {
        var pairing = AmsiPhone.Pairing()
        let start = Date()
        XCTAssertNil(pairing.redeem("anything", now: start))   // no code was shown yet

        let code = pairing.code(now: start)
        XCTAssertNil(pairing.redeem(code + "x", now: start))
        let key = pairing.redeem(code, now: start.addingTimeInterval(119))
        XCTAssertNotNil(key)
        XCTAssertTrue(pairing.holds(key ?? ""))
        XCTAssertFalse(pairing.holds(code))
        XCTAssertFalse(pairing.holds(""))
        XCTAssertNil(pairing.redeem(code, now: start.addingTimeInterval(119)))   // used

        let late = pairing.code(now: start)
        XCTAssertNil(pairing.redeem(late, now: start.addingTimeInterval(121)))
        XCTAssertTrue(pairing.holds(key ?? ""))   // a code that ran out leaves the paired phone alone

        let old = pairing.code(now: start), new = pairing.code(now: start)
        XCTAssertNil(pairing.redeem(old, now: start))   // a new code ends the one before it
        let second = pairing.redeem(new, now: start)
        XCTAssertTrue(pairing.holds(second ?? ""))
        XCTAssertFalse(pairing.holds(key ?? ""))   // one phone at a time

        pairing.forget()
        XCTAssertFalse(pairing.paired)
        XCTAssertFalse(pairing.holds(second ?? ""))
    }

    func testWrongCodesDoNotEndTheCodeOnTheMac() {
        var pairing = AmsiPhone.Pairing()
        let code = pairing.code()
        for _ in 0..<50 { XCTAssertNil(pairing.redeem("guess")) }
        XCTAssertNotNil(pairing.redeem(code))
    }

    func testStopOnTheMacEndsTheQuestionOnThePhone() async {
        let phone = AmsiPhone()
        async let answer = phone.confirm("Delete the file?", wait: .seconds(30))
        for _ in 0..<200 where phone.question == nil { try? await Task.sleep(for: .milliseconds(10)) }
        AmsiScreen.shared.stop()
        let refused = await answer
        XCTAssertFalse(refused)
        XCTAssertNil(phone.question)
    }

    func testOnlyThePairedPhoneUnderTheMacsOwnNameGetsIn() {
        let host = "mac.tail.ts.net:8443"
        XCTAssertNil(AmsiPhone.refusal(request("GET", "/"), host: host, paired: false))
        XCTAssertNil(AmsiPhone.refusal(request("POST", "/pair"), host: host, paired: false))
        for (method, path) in [("GET", "/state"), ("GET", "/frame/mine"), ("POST", "/task"), ("POST", "/answer"), ("POST", "/stop"), ("GET", "/pair")] {
            XCTAssertEqual(AmsiPhone.refusal(request(method, path), host: host, paired: false)?.status, "401 Unauthorized", path)
            XCTAssertNil(AmsiPhone.refusal(request(method, path), host: host, paired: true), path)
        }
        XCTAssertEqual(AmsiPhone.refusal(request("GET", "/state", host: "127.0.0.1:5000"), host: host, paired: true)?.status, "403 Forbidden")
        XCTAssertEqual(AmsiPhone.refusal(request("GET", "/", host: ""), host: "", paired: true)?.status, "403 Forbidden")   // the door is shut
    }

    func testOnlyThePairedPhoneMaySendARecordingOrAPhoto() {
        XCTAssertEqual(AmsiPhone.limit(path: "/say", paired: false), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/photo", paired: false), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/say", paired: true), 8_388_608)
        XCTAssertEqual(AmsiPhone.limit(path: "/photo", paired: true), 2_097_152)
        XCTAssertEqual(AmsiPhone.limit(path: "/task", paired: true), 65_536)
    }

    func testTheBrakeWithoutAnAnswerIsARefusal() async {
        let phone = AmsiPhone()
        let silent = await phone.confirm("Delete the file?", wait: .milliseconds(150))
        XCTAssertFalse(silent)
        XCTAssertNil(phone.question)
    }

    func testATaskFromThePhoneRunsToItsAnswerWithoutAConnection() async throws {
        let phone = AmsiPhone()
        phone.work = { text, _, confirm in await confirm("Delete the file?") ? "done: \(text)" : "declined" }
        XCTAssertTrue(phone.begin("tidy up"))
        XCTAssertFalse(phone.begin("a second task"))   // Amsi has one screen
        for _ in 0..<200 where phone.question == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(phone.question?.text, "Delete the file?")
        phone.decide(true)
        for _ in 0..<200 where phone.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(phone.answer.text, "done: tidy up")
        XCTAssertEqual(phone.answer.error, "")
        XCTAssertFalse(AmsiTaskServer.busy)
    }

    func testDisconnectingStopsThePhonesTask() async throws {
        let phone = AmsiPhone()
        phone.work = { _, _, confirm in
            _ = await confirm("Wait")
            try Task.checkCancellation()
            return "done"
        }
        XCTAssertTrue(phone.begin("wait"))
        for _ in 0..<200 where phone.question == nil { try await Task.sleep(for: .milliseconds(10)) }
        phone.disconnect()
        for _ in 0..<200 where phone.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(phone.answer.text, "")
        XCTAssertFalse(AmsiTaskServer.busy)
    }
}
