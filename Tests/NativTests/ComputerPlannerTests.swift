import NativServerKit
import XCTest

final class ComputerPlannerTests: XCTestCase {
    private func planner(peer: String? = nil, host: String = "127.0.0.1", image: Bool = false) -> ComputerPlanner {
        .init(connection: GenerationConnection(baseURL: URL(string: "http://\(host):8181")!, apiKey: "test"),
              control: "session", model: "test/chat", peer: peer, allowImage: image)
    }

    func testCancelAndNegationDoNotBecomeActions() throws {
        for text in ["Klik niet op Opslaan", "Annuleer.", "Laat maar!", "Don't save", "No, stop.", "Do not close", "Don’t send"] {
            XCTAssertThrowsError(try planner().request(text: text, scene: "app", history: [], image: nil, hint: nil))
        }
        XCTAssertFalse(ComputerPlanner.needsClarification("Open Notities"))
    }

    func testDefaultsAndIndependentSpeechModels() {
        XCTAssertEqual(CommandRecognizer.preferred(memory: 16 << 30), .nano)
        XCTAssertEqual(CommandRecognizer.preferred(memory: 128 << 30), .cohere)
        XCTAssertEqual(Set(CommandRecognizer.allCases.map(\.id)).count, 4)
    }

    func testRejectsExtraCommandsAndUnexpectedTools() throws {
        for s in [#"{"action":"press"} {"action":"press"}"#, #"{"action":"exec","text":"hostname"}"#,
                  #"{"action":"press","target":"a5","send":true}"#, #"click {"action":"focus"}"#] {
            XCTAssertThrowsError(try ComputerPlanner.parse(s))
        }
        let result = try ComputerPlanner.parse(#"{"action":"press","target":"a8"}"#)
        XCTAssertEqual(result, ComputerCommand(action: "press", target: "a8"))
    }

    func testDraftStaysLocalWithoutImagesHistoryOrTools() throws {
        let local = try planner().request(text: "open", scene: nil, history: [], image: nil, hint: nil)
        XCTAssertEqual(local.value(forHTTPHeaderField: "X-Amsi-Computer-Route"), "draft")
        XCTAssertEqual(local.value(forHTTPHeaderField: "X-Amsi-Control"), "session")
        XCTAssertEqual(local.url?.path, "/v1/chat/completions")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(local.httpBody)) as? [String:Any])
        XCTAssertNil(json["tools"])
        XCTAssertThrowsError(try planner(peer: "air").request(text: "x", scene: nil, history: [], image: nil, hint: nil))
        XCTAssertThrowsError(try planner(host: "example.com").request(text: "x", scene: "app", history: [], image: nil, hint: nil))
        XCTAssertThrowsError(try planner(image: true).request(text: "x", scene: nil, history: [], image: Data(), hint: nil))
    }

    func testRemoteConsentIsNarrowAndExplicit() throws {
        let remote = planner(peer: "pro")
        let call = try remote.request(text: "Open Finder", scene: "app", history: [], image: nil, hint: "secretDraft")
        XCTAssertEqual(call.value(forHTTPHeaderField: "X-Amsi-Computer-Route"), "pro")
        XCTAssertFalse(String(decoding: try XCTUnwrap(call.httpBody), as: UTF8.self).contains("secretDraft"))
        XCTAssertThrowsError(try remote.request(text: "x", scene: "app", history: [], image: Data(), hint: nil))
        XCTAssertThrowsError(try remote.request(text: "mijn wachtwoord", scene: "app", history: [], image: nil, hint: nil))
    }
}
