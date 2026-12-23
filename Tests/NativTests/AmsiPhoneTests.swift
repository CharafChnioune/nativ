import AppKit
import CryptoKit
import NativServerKit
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
        XCTAssertNil(AmsiPhone.refusal(request("GET", "/"), host: host, caller: .nobody))
        XCTAssertNil(AmsiPhone.refusal(request("POST", "/pair"), host: host, caller: .nobody))
        for (method, path) in [("GET", "/state"), ("GET", "/frame/amsi"), ("POST", "/task"), ("POST", "/answer"), ("POST", "/stop"), ("GET", "/voice/0")] {
            XCTAssertEqual(AmsiPhone.refusal(request(method, path), host: host, caller: .nobody)?.status, "401 Unauthorized", path)
            XCTAssertNil(AmsiPhone.refusal(request(method, path), host: host, caller: .page), path)
        }
        XCTAssertEqual(AmsiPhone.refusal(request("GET", "/state", host: "127.0.0.1:5000"), host: host, caller: .page)?.status, "403 Forbidden")
        XCTAssertEqual(AmsiPhone.refusal(request("GET", "/", host: ""), host: "", caller: .page)?.status, "403 Forbidden")   // the door is shut
    }

    func testTheModelsAreForThePhoneAppOnly() {
        let host = "mac.tail.ts.net:8443"
        for (method, path) in [("GET", "/app"), ("POST", "/model"), ("POST", "/chat/v1/chat/completions"), ("POST", "/hear"), ("POST", "/speak"),
                               ("POST", "/api/v1/chat/completions"), ("GET", "/api/v1/models")] {
            XCTAssertEqual(AmsiPhone.refusal(request(method, path), host: host, caller: .nobody)?.status, "401 Unauthorized", path)
            XCTAssertEqual(AmsiPhone.refusal(request(method, path), host: host, caller: .page)?.status, "404 Not Found", path)
            XCTAssertNil(AmsiPhone.refusal(request(method, path), host: host, caller: .app), path)
            XCTAssertTrue(AmsiPhone.forApp(path), path)
        }
        // Amsi's routes are not among them: for those the app signs.
        for path in ["/state", "/task", "/answer", "/stop", "/frame/mine", "/say", "/photo", "/voice/0", "/unpair", "/apiary"] {
            XCTAssertFalse(AmsiPhone.forApp(path), path)
        }
    }

    func testEachDeviceKeepsItsOwnKeyForTheModelsAcrossRuns() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneTests-\(UUID().uuidString).key")
        defer { try? FileManager.default.removeItem(at: file) }
        var kept = AmsiPhoneKeys(file: file)
        XCTAssertFalse(kept.kept)
        XCTAssertNil(kept.device(""))

        let phone = try kept.renew(id: "phone", name: "iPhone")
        let tablet = try kept.renew(id: "tablet", name: "iPad")
        XCTAssertEqual(kept.device(phone), "phone")
        XCTAssertEqual(kept.device(tablet), "tablet")   // two devices side by side
        XCTAssertNil(kept.device(phone + "x"))
        XCTAssertNil(try Data(contentsOf: file).range(of: Data(phone.utf8)))   // the file holds hashes, not keys
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        var nextRun = AmsiPhoneKeys(file: file)
        XCTAssertEqual(nextRun.device(phone), "phone")
        let second = try nextRun.renew(id: "phone", name: "iPhone")
        XCTAssertNil(nextRun.device(phone))   // a device that pairs again takes the place of itself
        XCTAssertEqual(AmsiPhoneKeys(file: file).device(second), "phone")
        XCTAssertEqual(AmsiPhoneKeys(file: file).devices.map(\.name), ["iPad", "iPhone"])

        nextRun.forget("phone")
        XCTAssertNil(AmsiPhoneKeys(file: file).device(second))
        XCTAssertEqual(AmsiPhoneKeys(file: file).device(tablet), "tablet")   // the other one stays
        nextRun.forget()
        XCTAssertFalse(AmsiPhoneKeys(file: file).kept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        for index in 0..<10 { _ = try nextRun.renew(id: "device \(index)", name: "") }
        XCTAssertEqual(nextRun.devices.map(\.id), (2..<10).map { "device \($0)" })   // eight at most, the oldest goes
    }

    func testAForgottenDeviceIsOutAlsoWhenTheFileCannotBeWritten() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let file = folder.appendingPathComponent("AmsiPhoneApp.key")
        var kept = AmsiPhoneKeys(file: file)
        let phone = try kept.renew(id: "phone", name: "iPhone"), tablet = try kept.renew(id: "tablet", name: "iPad")
        // A folder that takes no new file: the shorter list cannot be written beside the old one.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        XCTAssertThrowsError(try kept.renew(id: "third", name: ""))
        XCTAssertEqual(kept.devices.count, 2)   // a key that could not be kept was never given
        kept.forget("phone")
        XCTAssertNil(kept.device(phone))   // out for this run, whatever the disk did
        XCTAssertEqual(kept.device(tablet), "tablet")
        XCTAssertNil(AmsiPhoneKeys(file: file).device(phone))   // and not back at the next start
    }

    func testWhatActsOnTheMacIsSignedAndWhatReadsIsNot() {
        let chat = "/mac/chats/0D0FD9B4-2D3F-4C0B-8E66-0B1E3E3B8A10"
        // Reading, a new chat, a turn (without tools unless signed), Stop and the model menus: the kept key.
        for (method, path) in [("GET", "/mac/chats"), ("GET", chat), ("GET", chat + "/file/a/b"), ("GET", chat + "/work/a"), ("GET", "/mac/models"),
                               ("GET", "/mac/voice/phonon-40m-nl"), ("POST", "/mac/chats"), ("POST", chat + "/send"), ("POST", chat + "/stop"),
                               ("POST", "/mac/models/choose")] {
            XCTAssertFalse(AmsiPhone.signs(request(method, path), known: true), path)
            XCTAssertTrue(AmsiPhone.forApp(path), path)
        }
        // A yes to a tool, a new name, deleting, a download, and whatever comes later: the phone's signature.
        for (method, path) in [("POST", chat + "/answer"), ("POST", chat + "/rename"), ("DELETE", chat), ("POST", "/mac/models/download"),
                               ("POST", chat + "/send/more"), ("POST", "/mac/chats/send"), ("PUT", chat + "/send"), ("POST", "/mac/anything"),
                               ("GET", "/mac/anything"), ("GET", "/mac")] {
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: true), path)
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: false), path)
        }
        let host = "mac.tail.ts.net:8443"
        XCTAssertEqual(AmsiPhone.refusal(request("GET", "/mac/chats"), host: host, caller: .page)?.status, "404 Not Found")   // the page has no way in
        XCTAssertEqual(AmsiPhone.refusal(request("GET", "/mac/chats"), host: host, caller: .nobody)?.status, "401 Unauthorized")
        XCTAssertEqual(AmsiPhone.limit(path: chat + "/send", caller: .app), 33_554_432)   // a turn can bring files
        XCTAssertEqual(AmsiPhone.limit(path: chat + "/send", caller: .nobody), 65_536)
    }

    func testARecordingIsReadWithTheKeptKeyAndBroughtInSigned() throws {
        let one = "/mac/recordings/Imported%20Audio%201"
        for path in ["/mac/recordings", one, "/mac/documents/0D0FD9B4-2D3F-4C0B-8E66-0B1E3E3B8A10/file"] {
            XCTAssertFalse(AmsiPhone.signs(request("GET", path), known: true), path)
        }
        let upload = "/mac/recordings/upload/0D0FD9B4-2D3F-4C0B-8E66-0B1E3E3B8A10"
        for (method, path) in [("POST", upload + "/0"), ("POST", upload + "/done"), ("POST", one + "/changes/a"), ("POST", one + "/rename"), ("DELETE", one),
                               ("POST", "/mac/recordings"), ("POST", "/mac/documents")] {
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: true), path)
        }
        XCTAssertEqual(AmsiPhone.limit(path: upload + "/0", caller: .app), 33_554_432)   // room for a part of 8 MB

        // The parts become one file only when every one of them is there.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("first ".utf8).write(to: folder.appendingPathComponent("0"))
        try Data("last".utf8).write(to: folder.appendingPathComponent("1"))
        XCTAssertEqual(try AmsiPhone.joined(2, in: folder, as: "whole").map { try Data(contentsOf: $0) }, Data("first last".utf8))
        XCTAssertNil(AmsiPhone.joined(3, in: folder, as: "more"), "the third part never came")
        XCTAssertNil(AmsiPhone.joined(0, in: folder, as: "none"))
        XCTAssertNil(AmsiPhone.joined(AmsiPhone.uploadParts + 1, in: folder, as: "many"))
    }

    func testAnUploadBelongsToOneDeviceAndRetriesDoNotInterruptTheJoin() {
        var uploads = AmsiPhone.Uploads()
        let id = UUID()
        XCTAssertTrue(uploads.begin("phone", id))
        XCTAssertFalse(uploads.begin("phone", UUID()))
        XCTAssertTrue(uploads.begin("pad", id))
        uploads.finish("phone", id, id: "phone-record")
        XCTAssertEqual(uploads.receipt("phone", id), "phone-record")
        XCTAssertNil(uploads.receipt("pad", id))
        XCTAssertTrue(uploads.busy("pad"))
        uploads.finish("pad", id, id: nil)
        XCTAssertTrue(uploads.begin("pad", id))
        XCTAssertEqual(AmsiPhone.uploads("../untrusted/name").deletingLastPathComponent().standardizedFileURL,
                       FileManager.default.temporaryDirectory.standardizedFileURL)
    }

    func testThePagesOfTheMacAreReadWithTheKeptKeyAndEveryActOnThemIsSigned() {
        let id = "0D0FD9B4-2D3F-4C0B-8E66-0B1E3E3B8A10"
        for path in ["/mac/routines", "/mac/routines/\(id)", "/mac/documents", "/mac/documents/\(id)", "/mac/teams", "/mac/teams/runs/\(id)",
                     "/mac/files", "/mac/files/\(id)", "/mac/knowledge", "/mac/knowledge/\(id)", "/mac/status"] {
            XCTAssertFalse(AmsiPhone.signs(request("GET", path), known: true), path)
        }
        for (method, path) in [("POST", "/mac/routines"), ("POST", "/mac/routines/\(id)/run"), ("POST", "/mac/routines/\(id)/enabled"),
                               ("POST", "/mac/documents"), ("POST", "/mac/teams/\(id)/start"), ("POST", "/mac/teams/runs/\(id)/answer"),
                               ("POST", "/mac/teams/runs/\(id)/stop"), ("POST", "/mac/knowledge/\(id)/add"), ("POST", "/mac/knowledge/choose"),
                               ("POST", "/mac/status/repair"), ("DELETE", "/mac/files/\(id)"), ("PUT", "/mac/status"), ("GET", "/mac/settings"),
                               ("GET", "/mac")] {
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: true), "\(method) \(path)")
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: false), "\(method) \(path)")
        }
    }

    func testAMeetingsChangesReachThePhoneInPartsAndItsDraftsDoNot() {
        let item = MeetingItem(kind: .action, text: "Send the plan")
        let add = MeetingProposal(recordID: "r", change: .add(kind: .decision, text: "We move in May", owner: nil, due: "2027-05-01"), quote: "in May then")
        let row = AmsiPhone.change(add, items: [])
        XCTAssertEqual(row?["change"] as? String, "add")
        XCTAssertEqual(row?["kind"] as? String, "decision")
        XCTAssertEqual(row?["due"] as? String, "2027-05-01")
        XCTAssertEqual(row?["decision"] as? String, "pending")
        let update = MeetingProposal(recordID: "r", change: .update(itemID: item.id, status: .done, owner: nil, due: nil, remark: "sent"), quote: "")
        let changed = AmsiPhone.change(update, items: [item])
        XCTAssertEqual(changed?["text"] as? String, "Send the plan", "the phone names the item the change is for")
        XCTAssertEqual(changed?["status"] as? String, "done")
        // A mail is read on the phone, and nothing there accepts it.
        XCTAssertNil(AmsiPhone.change(MeetingProposal(recordID: "r", change: .mail(to: "Sam", subject: "Plan", body: "…"), quote: ""), items: []))
    }

    func testASignatureCountsForTheDeviceWhoseKeyCameWithIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("AmsiPhoneTests-\(UUID().uuidString).key")
        defer { try? FileManager.default.removeItem(at: file) }
        var keys = AmsiPhoneKeys(file: file)
        let phoneKey = try keys.renew(id: "phone", name: "iPhone"), tabletKey = try keys.renew(id: "tablet", name: "iPad")
        let phone = P256.Signing.PrivateKey()
        // The phone scanned a code in this run. The tablet was paired in an earlier one: Amsi does not know it.
        var hands = ["phone": try XCTUnwrap(AmsiPhoneHands(phone.publicKey.x963Representation))]
        let pairing = try XCTUnwrap(hands["phone"]).pairing
        func asked(with key: String, signed: Bool) throws -> AmsiTaskServer.Request {
            let stamp = String(Int(Date().timeIntervalSince1970)), nonce = UUID().uuidString, path = "/mac/chats/\(UUID())/send", body = #"{"text":"hi"}"#
            let signature = try phone.signature(for: AmsiPhoneWire.request(pairing: pairing, method: "POST", path: path, time: stamp, nonce: nonce, body: Data(body.utf8)))
            let proof = signed ? "X-Amsi-Time: \(stamp)\r\nX-Amsi-Nonce: \(nonce)\r\nX-Amsi-Sign: \(signature.rawRepresentation.base64EncodedString())\r\n" : ""
            return AmsiTaskServer.Request.parse(Data("POST \(path) HTTP/1.1\r\nHost: mac.tail.ts.net:8443\r\nAuthorization: Bearer \(key)\r\n\(proof)Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8))!.request
        }
        let own = AmsiPhone.proof(try asked(with: phoneKey, signed: true), keys: keys, hands: &hands)
        XCTAssertEqual(own.device, "phone")
        XCTAssertTrue(own.known && own.signed)
        // The phone's signature under the tablet's key: the tablet has no signing key here, so it signed nothing.
        let borrowed = AmsiPhone.proof(try asked(with: tabletKey, signed: true), keys: keys, hands: &hands)
        XCTAssertEqual(borrowed.device, "tablet")
        XCTAssertFalse(borrowed.known || borrowed.signed)
        let plain = AmsiPhone.proof(try asked(with: phoneKey, signed: false), keys: keys, hands: &hands)
        XCTAssertTrue(plain.known)
        XCTAssertFalse(plain.signed)
        XCTAssertNil(AmsiPhone.proof(try asked(with: "nobody", signed: true), keys: keys, hands: &hands).device)

        // Tools go with a signed turn only, and only to a model that takes them.
        let able = LocalModel.peer(repoID: "a/chat", capabilities: [.text, .tools]), plainModel = LocalModel.peer(repoID: "a/plain", capabilities: [.text])
        XCTAssertTrue(AmsiPhone.offersTools(signed: true, to: able))
        XCTAssertFalse(AmsiPhone.offersTools(signed: false, to: able))
        XCTAssertFalse(AmsiPhone.offersTools(signed: true, to: plainModel))
    }

    func testAYesToAToolCountsForTheWordsThePhoneShowed() {
        var asking = ChatTranscriptMessage(role: .tool, content: "Run this command?", toolName: "terminal", toolStatus: .awaitingConsent, toolArguments: #"{"command":"ls"}"#)
        let shown = AmsiPhone.question(AmsiPhone.row(asking))
        XCTAssertNotNil(shown)
        asking.toolArguments = #"{"command":"rm -rf ~"}"#
        XCTAssertNotEqual(AmsiPhone.question(AmsiPhone.row(asking)), shown)   // other words, another question
        asking.toolStatus = .running
        XCTAssertNil(AmsiPhone.question(AmsiPhone.row(asking)))   // nothing is asked any more
        XCTAssertNil(AmsiPhone.question(AmsiPhone.row(ChatTranscriptMessage(role: .assistant, content: "Hello"))))

        // The phone gets a step, not the whole output; an answer comes whole.
        let long = String(repeating: "x", count: 10_000)
        XCTAssertEqual((AmsiPhone.row(ChatTranscriptMessage(role: .tool, content: long, toolName: "read_file", toolStatus: .succeeded))["text"] as? String)?.count, 4_000)
        XCTAssertEqual((AmsiPhone.row(ChatTranscriptMessage(role: .assistant, content: long))["text"] as? String)?.count, 10_000)
        // A question comes whole too: a yes may not cover words the phone never showed.
        let wide = AmsiPhone.row(ChatTranscriptMessage(role: .tool, content: long, toolName: "terminal", toolStatus: .awaitingConsent, toolArguments: long))
        XCTAssertEqual((wide["text"] as? String)?.count, 10_000)
        XCTAssertEqual((wide["tool"] as? [String: String])?["arguments"]?.count, 10_000)

        let first = UUID(), second = UUID()
        XCTAssertEqual(AmsiPhone.before([first, second]), AmsiPhone.before([first, second]))
        XCTAssertNotEqual(AmsiPhone.before([first, second]), AmsiPhone.before([first]))
    }

    func testAModelTakesOnlyThePlaceItCanFill() {
        let chat = LocalModel.peer(repoID: "a/chat", capabilities: [.text, .tools]), voice = LocalModel.peer(repoID: "a/voice", capabilities: [.textToSpeech])
        XCTAssertTrue(AmsiPhone.fits(voice, .textToSpeech))
        XCTAssertFalse(AmsiPhone.fits(voice, .language))
        XCTAssertFalse(AmsiPhone.fits(chat, .textToSpeech))
        XCTAssertFalse(AmsiPhone.fits(chat, .imageGeneration))
        XCTAssertEqual(Set(AmsiPhone.voices.values), ["gradium/phonon-40m-nl", "gradium/phonon-40m-en"])
    }

    func testAmsiTakesOnlyWhatThePhoneSignedAndOnlyOnce() throws {
        let phone = P256.Signing.PrivateKey(), now = Date()
        var pairing = ""
        func signed(_ method: String, _ path: String, body: String, by key: P256.Signing.PrivateKey = phone, at time: Date = now,
                    nonce: String = UUID().uuidString, sent: String? = nil) throws -> AmsiTaskServer.Request {
            let stamp = String(Int(time.timeIntervalSince1970))
            let signature = try key.signature(for: AmsiPhoneWire.request(pairing: pairing, method: method, path: path, time: stamp, nonce: nonce,
                                                                         body: Data(body.utf8)))
            let text = "\(method) \(path) HTTP/1.1\r\nHost: mac.tail.ts.net:8443\r\nX-Amsi-Time: \(stamp)\r\nX-Amsi-Nonce: \(nonce)\r\n"
                + "X-Amsi-Sign: \(signature.rawRepresentation.base64EncodedString())\r\nContent-Length: \((sent ?? body).utf8.count)\r\n\r\n\(sent ?? body)"
            return AmsiTaskServer.Request.parse(Data(text.utf8))!.request
        }
        var unknown = AmsiPhoneHands()
        XCTAssertFalse(unknown.known)
        XCTAssertFalse(unknown.signed(try signed("POST", "/task", body: "{}"), now: now))   // no phone was paired in this run
        XCTAssertNil(AmsiPhoneHands(Data("not a key".utf8)))

        var hands = try XCTUnwrap(AmsiPhoneHands(phone.publicKey.x963Representation))
        pairing = hands.pairing
        let task = try signed("POST", "/task", body: #"{"text":"tidy up"}"#)
        XCTAssertTrue(hands.signed(task, now: now))
        XCTAssertFalse(hands.signed(task, now: now))   // the same request a second time
        XCTAssertTrue(hands.signed(try signed("GET", "/state", body: ""), now: now))

        // Whoever carries the request cannot change the task, the route or the answer to the brake.
        XCTAssertFalse(hands.signed(try signed("POST", "/task", body: #"{"text":"tidy up"}"#, sent: #"{"text":"wipe it"}"#), now: now))
        var moved = try signed("POST", "/photo", body: "")
        moved.path = "/stop"
        XCTAssertFalse(hands.signed(moved, now: now))
        var asked = try signed("GET", "/state", body: "")
        asked.method = "POST"
        XCTAssertFalse(hands.signed(asked, now: now))
        XCTAssertFalse(hands.signed(try signed("POST", "/answer", body: #"{"ok":true}"#, by: P256.Signing.PrivateKey()), now: now))

        // An old request, and one from a clock that runs ahead.
        XCTAssertFalse(hands.signed(try signed("POST", "/stop", body: "", at: now.addingTimeInterval(-121)), now: now))
        XCTAssertFalse(hands.signed(try signed("POST", "/stop", body: "", at: now.addingTimeInterval(121)), now: now))
        XCTAssertFalse(hands.signed(try signed("POST", "/stop", body: "", nonce: "short"), now: now))
        XCTAssertFalse(hands.signed(request("POST", "/stop"), now: now))   // no signature at all

        // A number is remembered for longer than a request is fresh: it cannot come back inside its two minutes.
        let late = try signed("POST", "/stop", body: "", at: now.addingTimeInterval(120))
        XCTAssertTrue(hands.signed(late, now: now))
        XCTAssertFalse(hands.signed(late, now: now.addingTimeInterval(240)))

        // The phone pairs again with the key it kept: what it signed for the earlier pairing is worth nothing now,
        // also a request that was held back and never arrived.
        let held = try signed("POST", "/task", body: #"{"text":"held back"}"#)
        var again = try XCTUnwrap(AmsiPhoneHands(phone.publicKey.x963Representation))
        XCTAssertNotEqual(again.pairing, hands.pairing)
        XCTAssertFalse(again.signed(held, now: now))
        XCTAssertFalse(again.signed(task, now: now))
        pairing = again.pairing
        XCTAssertTrue(again.signed(try signed("POST", "/task", body: #"{"text":"tidy up"}"#), now: now))
    }

    func testTheWordsBetweenThePhoneAndTheMacAreFixed() {
        // The iPhone app and the door share this code. A phone with an older app must fail here, in a test, and not at pairing.
        XCTAssertEqual(AmsiPhoneWire.seal("code").withUnsafeBytes { Data($0) }, Data(SHA256.hash(data: Data("app\ncode".utf8))))
        XCTAssertEqual(String(decoding: AmsiPhoneWire.offer(sign: "S"), as: UTF8.self), "pair\nS")
        XCTAssertEqual(String(decoding: AmsiPhoneWire.accepted(sign: "S", key: "K", pairing: "P", time: "7"), as: UTF8.self), "paired\nS\nK\nP\n7")
        XCTAssertEqual(AmsiPhoneWire.request(pairing: "P", method: "POST", path: "/task", time: "7", nonce: "N", body: Data("{}".utf8)),
                       Data("P\nPOST\n/task\n7\nN\n".utf8) + Data(SHA256.hash(data: Data("{}".utf8))))
    }

    func testThePhoneAppSignsEveryRouteOfAmsi() {
        for (method, path) in [("GET", "/state"), ("POST", "/task"), ("POST", "/say"), ("POST", "/photo"), ("POST", "/answer"), ("POST", "/stop"),
                               ("GET", "/frame/amsi"), ("GET", "/frame/mine"), ("GET", "/voice/0"), ("GET", "/anything-else"), ("POST", "/")] {
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: true), path)
            XCTAssertTrue(AmsiPhone.signs(request(method, path), known: false), path)   // refused: nothing is signed for
        }
        for (method, path) in [("GET", "/"), ("POST", "/pair"), ("GET", "/app"), ("POST", "/model"), ("POST", "/chat/v1/chat/completions"),
                               ("POST", "/hear"), ("POST", "/speak"), ("GET", "/api/v1/models")] {
            XCTAssertFalse(AmsiPhone.signs(request(method, path), known: true), path)
        }
        // Leaving stops a running task, so it is signed while Amsi knows the phone. After a restart of Amsi Lab
        // there is no task of the phone's, and its key for the models is its own to give up.
        XCTAssertTrue(AmsiPhone.signs(request("POST", "/unpair"), known: true))
        XCTAssertFalse(AmsiPhone.signs(request("POST", "/unpair"), known: false))
    }

    func testThePhoneAppReachesTheModelsAndNotTheServersControls() throws {
        for (method, path) in [("GET", "/api/health"), ("GET", "/api/v1/models"), ("GET", "/api/v1/music/info"), ("POST", "/api/v1/music/sessions"), ("POST", "/api/v1/video/generations"),
                               ("GET", "/api/v1/video/generations/A1-b2_c3"), ("GET", "/api/v1/music/generations/job.1/events"),
                               ("POST", "/api/v1/music/generations/j/cancel"), ("GET", "/api/v1/video/assets/a/content"), ("GET", "/api/v1/video/assets/a/poster")] {
            XCTAssertEqual(AmsiPhoneRelay.route(method, path), String(path.dropFirst(4)), "\(method) \(path)")
        }
        for (method, path) in [
            // The server's controls, its settings, the routines, and loading a model.
            ("POST", "/api/v1/amsi/configure"), ("GET", "/api/v1/amsi/network"), ("GET", "/api/v1/settings"), ("POST", "/api/v1/routines/x/run"),
            ("POST", "/api/v1/models/load"), ("POST", "/api/v1/models"), ("GET", "/api/metrics"),
            // The media runtimes and their configuration.
            ("POST", "/api/v1/music/prepare-stop"), ("PUT", "/api/v1/video/configuration/p"), ("POST", "/api/v1/music/runtimes/r/install"),
            ("DELETE", "/api/v1/music/assets/a"), ("POST", "/api/v1/video/inputs"),
            // A chat turn and a picture are the Mac's to ask: those routes take a model by its path.
            ("POST", "/api/v1/chat/completions"), ("POST", "/api/v1/responses"), ("POST", "/api/v1/images/generations"),
            ("POST", "/api/v1/images/edits"), ("GET", "/api/v1/images/defaults"),
            // The right route by another road.
            ("GET", "/api/v1/audio/../models"), ("GET", "/api/v1/video/assets/%2e%2e/content"), ("GET", "/api/v1/video/assets//content"),
            ("GET", "/api/v1/video/assets/../content"), ("GET", "/api/v1/video/assets/.hidden/content"), ("GET", "/api/v1/modelsx"),
            ("GET", "/v1/models"), ("GET", "/api/"), ("GET", "/api/v1/models/"), ("get", "/api/v1/models"),
        ] {
            XCTAssertNil(AmsiPhoneRelay.route(method, path), "\(method) \(path)")
        }

        let sent = "POST /api/v1/music/generations?wait=1&name=a%20b HTTP/1.1\r\nHost: mac.tail.ts.net:8443\r\nAuthorization: Bearer phone\r\n"
            + "Content-Type: text/plain\r\nX-Nativ-Store-ID: store\r\nIdempotency-Key: once\r\nX-Amsi-Control: made-up\r\nContent-Length: 2\r\n\r\n{}"
        let forwarded = try XCTUnwrap(AmsiPhoneRelay.request(AmsiTaskServer.Request.parse(Data(sent.utf8))!.request, route: "/v1/music/generations",
                                                             server: URL(string: "http://127.0.0.1:8181")!, key: "server"))
        XCTAssertEqual(forwarded.url?.absoluteString, "http://127.0.0.1:8181/v1/music/generations?wait=1&name=a%20b")
        XCTAssertEqual(forwarded.httpMethod, "POST")
        XCTAssertEqual(forwarded.httpBody, Data("{}".utf8))
        XCTAssertEqual(forwarded.value(forHTTPHeaderField: "Authorization"), "Bearer server")   // the server's key, not the phone's
        XCTAssertEqual(forwarded.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(forwarded.value(forHTTPHeaderField: "X-Nativ-Store-ID"), "store")
        XCTAssertEqual(forwarded.value(forHTTPHeaderField: "Idempotency-Key"), "once")   // a job is made once, however often it is sent
        XCTAssertNil(forwarded.value(forHTTPHeaderField: "X-Amsi-Control"))   // the server's own controls stay the Mac's

        let odd = "GET /api/v1/models?a=<b> HTTP/1.1\r\nHost: mac.tail.ts.net:8443\r\n\r\n"
        XCTAssertNil(AmsiPhoneRelay.request(AmsiTaskServer.Request.parse(Data(odd.utf8))!.request, route: "/v1/models",
                                            server: URL(string: "http://127.0.0.1:8181")!, key: "server"))
    }

    func testTheServerOpensNoAddressAndNoFileForThePhone() {
        func inline(_ json: String) -> Bool { AmsiPhoneRelay.inline(Data(json.utf8)) }
        XCTAssertTrue(AmsiPhoneRelay.inline(Data()))
        XCTAssertTrue(inline(#"{"prompt":"a red apple","size":"1024x1024"}"#))
        XCTAssertTrue(inline(#"{"messages":[{"role":"user","content":[{"type":"text","text":"what is this?"},{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,AAAA"}}]}]}"#))
        // An address or a path is something the server would open by itself, on the Mac.
        XCTAssertFalse(inline(#"{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"file:///Users/me/secret.png"}}]}]}"#))
        XCTAssertFalse(inline(#"{"messages":[{"role":"user","content":[{"type":"image_url","image_url":{"url":"http://127.0.0.1:8181/v1/settings"}}]}]}"#))
        XCTAssertFalse(inline(#"{"image":"/Users/me/secret.png"}"#))
        XCTAssertFalse(inline(#"{"image":["data:image/png;base64,AAAA","/Users/me/secret.png"]}"#), "a list is held to the rule too, each of it")
        XCTAssertTrue(inline(#"{"image":["data:image/png;base64,AAAA"]}"#))
        XCTAssertFalse(inline(#"{"input":{"audio":"https://example.com/a.wav"}}"#))
        for field in ["adapter_path", "adapter", "trust_remote_code", "file_id", "file_path", "model_path", "draft_model", "ref_audio_path", "output_path",
                      "output_dir", "prompt_expansion_model", "prompt_cache_file", "tools_server"] {
            XCTAssertFalse(inline("{\"options\":[{\"\(field)\":\"x\"}]}"), field)
        }
        XCTAssertFalse(inline(#"{"prompt":"a","response_format":"path"}"#))   // would write the picture on the Mac
        XCTAssertTrue(inline(#"{"prompt":"a","response_format":"b64_json"}"#))
        // Only JSON passes: a form could name a file by a field this check cannot see.
        XCTAssertFalse(inline("--boundary\r\nContent-Disposition: form-data; name=\"ref_audio_path\"\r\n\r\n/Users/me/a.wav\r\n--boundary--"))
        XCTAssertFalse(inline("not json"))
    }

    func testThePictureRequestIsWrittenByTheMac() throws {
        // What the server would take besides never goes on: a folder to write in, a way to get a path back, a second model.
        let asked = #"{"prompt":"a red apple","model":"org/image-model","n":99,"width":64,"height":768,"steps":8,"seed":7,"guidance":3.5,"#
            + #""output_dir":"/Users/me/Library/LaunchAgents","response_format":"path","prompt_expansion_model":"/tmp/other","adapter_path":"/tmp/a"}"#
        let request = try XCTUnwrap(AmsiPhoneRelay.picture(Data(asked.utf8)))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        XCTAssertEqual(Set(sent.keys).subtracting(["model", "prompt", "n", "width", "height", "steps", "seed", "guidance", "response_format", "output_format"]), [])
        XCTAssertEqual(sent["response_format"] as? String, "b64_json")
        XCTAssertEqual(sent["model"] as? String, "org/image-model")   // the door asks the library whether it is installed
        XCTAssertEqual(sent["n"] as? Int, 4)
        XCTAssertEqual(sent["width"] as? Int, 256)
        XCTAssertEqual(sent["height"] as? Int, 768)
        XCTAssertEqual(sent["seed"] as? Int, 7)
        XCTAssertNil(AmsiPhoneRelay.picture(Data(#"{"model":"org/image-model"}"#.utf8)))   // no prompt
        XCTAssertNil(AmsiPhoneRelay.picture(Data(#"{"prompt":"a"}"#.utf8)))   // no model
        XCTAssertNil(AmsiPhoneRelay.picture(Data("prompt=a".utf8)))
    }

    func testOnlyEditsAreBoundToTheMacThatHoldsThePhoto() throws {
        for route in ["/v1/images/edits", "/v1/images/generations", "/v1/chat/completions"] {
            var sent = request("POST", "/api" + route)
            sent.headers["x-amsi-image-route"] = "elsewhere"
            let relay = try XCTUnwrap(AmsiPhoneRelay.request(sent, route: route, server: URL(string: "http://localhost:8080")!, key: "test"))
            XCTAssertEqual(relay.value(forHTTPHeaderField: "X-Amsi-Image-Route"), route.hasSuffix("/edits") ? "local" : nil)
        }
    }

    func testAPictureToEditComesInsideTheRequestAndTheMacWritesTheRest() throws {
        let png = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?
            .representation(using: .png, properties: [:]))
        XCTAssertEqual(AmsiPhoneRelay.ending(of: png), "png")
        XCTAssertNil(AmsiPhoneRelay.ending(of: Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8)))
        XCTAssertNil(AmsiPhoneRelay.ending(of: Data("GIF89a".utf8)))
        // A real picture of a kind the door does not take: its first bytes say so before any reader runs.
        XCTAssertNil(AmsiPhoneRelay.ending(of: try XCTUnwrap(NSImage(data: png)?.tiffRepresentation)))
        XCTAssertNil(AmsiPhoneRelay.ending(of: png.prefix(40)), "a header without its picture")

        // What the server would take besides never goes on, as for a new picture.
        func asked(_ image: String) -> Data {
            Data((#"{"prompt":"make it night","model":"org/image-model","width":4096,"height":768,"steps":500,"image":["# + image
                + #"],"output_dir":"/Users/me/Library/LaunchAgents","response_format":"path","prompt_expansion_model":"/tmp/other"}"#).utf8)
        }
        let inside = "\"data:image/png;base64,\(png.base64EncodedString())\""
        let edit = try XCTUnwrap(AmsiPhoneRelay.edit(asked(inside)))
        XCTAssertEqual(edit.pictures.map(\.data), [png])
        XCTAssertEqual(edit.pictures.map(\.ending), ["png"])
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(edit.asked)) as? [String: Any])
        XCTAssertEqual(Set(sent.keys).subtracting(["model", "prompt", "image", "n", "width", "height", "steps", "seed", "guidance", "response_format", "output_format"]), [])
        XCTAssertEqual(sent["image"] as? [String], [], "the door puts the names of its own files here")
        XCTAssertEqual(sent["response_format"] as? String, "b64_json")
        XCTAssertEqual(sent["model"] as? String, "org/image-model")   // the door asks the library whether it is installed and can edit
        XCTAssertEqual(sent["width"] as? Int, 2048)
        XCTAssertEqual(sent["steps"] as? Int, 100)

        // An address, a path, bytes that are no picture, no picture, and too many of them.
        for image in [#""https://example.com/a.png""#, #""/Users/me/Pictures/a.png""#, #""file:///Users/me/a.png""#, #""data:image/png;base64,aGVsbG8=""#,
                      #""data:text/plain,hello""#, "", Array(repeating: inside, count: 5).joined(separator: ",")] {
            XCTAssertNil(AmsiPhoneRelay.edit(asked(image)), String(image.prefix(40)))
        }
        XCTAssertNil(AmsiPhoneRelay.edit(Data(#"{"prompt":"a","model":"org/image-model"}"#.utf8)))

        // An edit is the Mac's to ask, as a new picture is. A first frame for a film is put on the Mac: signed.
        XCTAssertNil(AmsiPhoneRelay.route("POST", "/api/v1/images/edits"))
        XCTAssertFalse(AmsiPhone.signs(request("POST", "/api/v1/images/edits"), known: true))
        XCTAssertTrue(AmsiPhone.signs(request("POST", "/mac/video/input"), known: true))
        XCTAssertTrue(AmsiPhone.signs(request("POST", "/mac/video/input"), known: false))
        XCTAssertFalse(AmsiPhone.macOpen("GET", "/mac/video/input"))
        XCTAssertEqual(AmsiPhone.limit(path: "/mac/video/input", caller: .app), 33_554_432)
    }

    func testThePhoneAppPairsWithoutSendingTheCode() throws {
        var pairing = AmsiPhone.Pairing()
        let start = Date(), code = pairing.code(now: start)
        let sign = P256.Signing.PrivateKey().publicKey.x963Representation.base64EncodedString()
        func proof(_ code: String, _ sign: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: AmsiPhoneWire.offer(sign: sign), using: AmsiPhoneWire.seal(code)))
        }
        // Whoever carries the request reads the proof and the key, and can do nothing with them for a key of their own.
        let other = P256.Signing.PrivateKey().publicKey.x963Representation.base64EncodedString()
        XCTAssertNil(pairing.take(proof: proof(code, sign), of: other, now: start))
        XCTAssertNil(pairing.take(proof: proof("guess", sign), of: sign, now: start))
        XCTAssertNil(pairing.take(proof: Data(code.utf8), of: sign, now: start))   // the code itself is no proof
        XCTAssertNil(pairing.take(proof: proof(code, sign), of: sign, now: start.addingTimeInterval(121)))

        XCTAssertNotNil(pairing.take(proof: proof(code, sign), of: sign, now: start.addingTimeInterval(119)))
        XCTAssertNil(pairing.take(proof: proof(code, sign), of: sign, now: start))   // used
        XCTAssertNil(pairing.redeem(code, now: start))   // and used for the page too
        XCTAssertFalse(pairing.paired)   // the app is no page: its key for Amsi is its signature
    }

    func testARecordingAndAPictureAreTakenFromAPairedPhoneOnly() {
        XCTAssertEqual(AmsiPhone.limit(path: "/say", caller: .nobody), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/photo", caller: .nobody), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/api/v1/audio/transcriptions", caller: .nobody), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/api/v1/audio/transcriptions", caller: .page), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/say", caller: .page), 8_388_608)
        XCTAssertEqual(AmsiPhone.limit(path: "/photo", caller: .page), 2_097_152)
        XCTAssertEqual(AmsiPhone.limit(path: "/task", caller: .page), 65_536)
        XCTAssertEqual(AmsiPhone.limit(path: "/say", caller: .app), 8_388_608)
        XCTAssertEqual(AmsiPhone.limit(path: "/api/v1/audio/transcriptions", caller: .app), 33_554_432)
        XCTAssertEqual(AmsiPhone.limit(path: "/hear", caller: .app), 33_554_432)
        XCTAssertEqual(AmsiPhone.limit(path: "/chat/v1/chat/completions", caller: .app), 33_554_432)   // a chat can hold photos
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
