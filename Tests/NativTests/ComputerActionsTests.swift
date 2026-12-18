import WebKit
import XCTest

@MainActor
final class ComputerActionsTests: XCTestCase {
    func testMatchesOnlyInstalledApplicationsAndRefusesExecutionHosts() throws {
        for name in ["TextEdit", "Finder", "Safari"] {
            XCTAssertEqual(try ComputerActions.installedApp(name: name).lastPathComponent, name + ".app")
        }
        for value in ["/Applications/TextEdit.app", "TextEdit.app", "file:///tmp/app", "Terminal", "Script Editor",
                      "System Settings", "Finder --args", "TextEdit\n", "Finder; open ."] {
            XCTAssertThrowsError(try ComputerActions.installedApp(name: value), value)
        }
        XCTAssertFalse(ComputerSafety.appAllowed("Warp", identifier: "dev.warp.Warp-Stable"))
        XCTAssertFalse(ComputerSafety.appAllowed("Passwords", identifier: "com.apple.Passwords"))
        XCTAssertFalse(ComputerSafety.appAllowed("iTerm", identifier: "com.googlecode.iterm2"))
    }

    func testProposalIsExactAndLimitedToOfferedActions() throws {
        let scene = ComputerScene(title: "TextEdit", controls: [
            ComputerControl(id: "a1", label: "Editor", actions: ["type", "focus"]),
            ComputerControl(id: "a2", label: "Save", actions: ["press"]),
        ])
        let command = try JSONDecoder().decode(ComputerCommand.self, from: Data(
            #"{"action":"type","target":"a1","text":"Hé, goedemorgen!"}"#.utf8))
        let proposal = try scene.review(command)
        XCTAssertTrue(proposal.contains("Hé, goedemorgen!"))
        XCTAssertTrue(proposal.contains("Editor"))
        for bad in [ComputerCommand(action: "type", target: "a2", text: "oops"),
                    .init(action: "press", target: "a3"), .init(action: "run", target: "a2"),
                    .init(action: "press", target: "a2", text: "unused"), .init(action: "type", target: "a1")] {
            XCTAssertThrowsError(try scene.review(bad))
        }
        for text in ["", "Enter\nSend", "\u{202e}reversed", "hidden\u{200B}word", "a\u{034F}b",
                     "123456", "Password: example", "API-key", String(repeating: "a", count: 513)] {
            XCTAssertThrowsError(try scene.review(.init(action: "type", target: "a1", text: text)))
        }
    }

    func testReviewRequiredEvenForOpeningApps() async throws {
        let actions = ComputerActions()
        let command = ComputerCommand(action: "open_app", target: "TextEdit")
        do {
            _ = try await actions.observe()
            XCTFail("No observation before the recording target is bound")
        } catch ComputerActionError.stale {}
        XCTAssertThrowsError(try actions.proposal(for: command))
        do {
            _ = try await actions.execute(command)
            XCTFail("Execution without a current review must be rejected")
        } catch ComputerActionError.stale {}
    }

    func testBoundBrowserRejectsAnotherWindowAndUnexpectedNavigation() throws {
        let initial = try XCTUnwrap(URL(string: "https://example.org/"))
        let next = try XCTUnwrap(URL(string: "https://example.org/help"))
        let bound = ComputerBrowserPage.Identity(url: initial, window: 4, foreground: 123, document: "old")
        XCTAssertTrue(bound.matches(bound, navigation: nil))
        let loaded = ComputerBrowserPage.Identity(url: next, window: 4, foreground: 123, document: "new")
        XCTAssertFalse(bound.matches(loaded, navigation: nil))
        XCTAssertTrue(bound.matches(loaded, navigation: next))
        XCTAssertFalse(bound.matches(.init(url: initial, window: 4, foreground: 123, document: "reload"), navigation: nil))
        XCTAssertFalse(bound.matches(.init(url: next, window: 5, foreground: 123, document: "new"), navigation: next))
        XCTAssertFalse(bound.matches(.init(url: next, window: 4, foreground: 456, document: "new"), navigation: next))
    }

    func testNewDocumentAtSameURLInvalidatesWebKitIdentity() async throws {
        let view = try await fixture("<button>One</button>")
        let before = try await ComputerBrowserPage.documentID(view)
        let repeated = try await ComputerBrowserPage.documentID(view)
        XCTAssertEqual(before, repeated)
        view.loadHTMLString("<main id='next'>Another document</main>", baseURL: nil)
        for _ in 0..<120 {
            if !view.isLoading, (try? await view.evaluateJavaScript("!!document.getElementById('next')")) as? Bool == true {
                let after = try await ComputerBrowserPage.documentID(view)
                XCTAssertNotEqual(before, after)
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("The replacement document did not load.")
    }

    func testBrowserNavigationAndSensitiveLabels() throws {
        XCTAssertEqual(try ComputerSafety.navigationURL("https://example.org/help").host, "example.org")
        for address in ["javascript:alert(1)", "file:///tmp/", "https://name:password@example.org",
                        "https://127.0.0.1/", "https://example.org/%6Cogin", "https://example.org/?token=abc",
                        "https://example.org/%E2%80%AEredirection"] {
            XCTAssertThrowsError(try ComputerSafety.navigationURL(address))
        }
        for label in ["Wachtwoord", "One-time code", "Secure PIN", "mail@example.org", "Verificatiecode", "Terminal"] {
            XCTAssertTrue(ComputerSafety.sensitive(label), label)
        }
    }

    private func fixture(_ html: String) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
        view.loadHTMLString("<main id='fixture'>\(html)</main>", baseURL: nil)
        for _ in 0..<120 {
            if !view.isLoading, (try? await view.evaluateJavaScript("!!document.getElementById('fixture')")) as? Bool == true {
                return view
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw ComputerActionError.unavailable
    }

    func testBrowserInsertsLiteralTextOnceAndDoesNotExposeContent() async throws {
        let view = try await fixture("<input placeholder='Search'><input value='private draft' placeholder='Note'>")
        let scene = try await ComputerBrowserPage.inspect(view: view, host: "example.org", revision: "r1")
        XCTAssertFalse(scene.description.contains("private draft"))
        let field = try XCTUnwrap(scene.controls.first(where: { $0.label.contains("Search") }))
        XCTAssertTrue(field.actions.contains("type"))
        XCTAssertFalse(scene.controls.first(where: { $0.label.contains("Note") })?.actions.contains("type") == true)
        let command = ComputerCommand(action: "type", target: field.id, text: "O'Brien <b>tekst</b>")
        try await ComputerBrowserPage.apply(command, view: view, revision: "r1")
        let result = try await view.evaluateJavaScript("document.querySelector('input').value")
        XCTAssertEqual(result as? String, command.text)
        do {
            try await ComputerBrowserPage.apply(command, view: view, revision: "r1")
            XCTFail("An element may be used only once")
        } catch ComputerActionError.stale {}
    }

    func testBrowserRejectsReplacedOrProtectedControlsBeforeActing() async throws {
        let view = try await fixture("<input placeholder='Search'>")
        let scene = try await ComputerBrowserPage.inspect(view: view, host: "example.org", revision: "r1")
        let id = try XCTUnwrap(scene.controls.first?.id)
        _ = try await view.evaluateJavaScript("document.querySelector('input').type = 'password'")
        do {
            try await ComputerBrowserPage.apply(.init(action: "type", target: id, text: "Hello"), view: view, revision: "r1")
            XCTFail("A newly protected input must stop execution")
        } catch ComputerActionError.stale {}
        let value = try await view.evaluateJavaScript("document.querySelector('input').value")
        XCTAssertEqual(value as? String, "")
        do {
            _ = try await ComputerBrowserPage.inspect(view: view, host: "example.org", revision: "r2")
            XCTFail("A password page must be handled manually")
        } catch ComputerActionError.blocked {}
    }

    func testBrowserRejectsChangedButtonAndUnrelatedTab() async throws {
        let view = try await fixture("<button onclick='this.textContent=\"Sent\"'>Save</button>")
        let scene = try await ComputerBrowserPage.inspect(view: view, host: "example.org", revision: "r1")
        let id = try XCTUnwrap(scene.controls.first?.id)
        _ = try await view.evaluateJavaScript("document.querySelector('button').textContent = 'Send'")
        do {
            try await ComputerBrowserPage.apply(.init(action: "press", target: id), view: view, revision: "r1")
            XCTFail("A changed label must invalidate a reviewed action")
        } catch ComputerActionError.stale {}
        let value = try await view.evaluateJavaScript("document.querySelector('button').textContent")
        XCTAssertEqual(value as? String, "Send")
        let detached = ChatWorkBrowser(profile: .init(dataStore: .nonPersistent()))
        XCTAssertFalse(ComputerBrowserPage.visible(detached))
    }

    func testBrowserDoesNotOverwriteDraftOrUseAuthForm() async throws {
        let view = try await fixture("<input placeholder='Note'>")
        let scene = try await ComputerBrowserPage.inspect(view: view, host: "example.org", revision: "r1")
        let id = try XCTUnwrap(scene.controls.first?.id)
        _ = try await view.evaluateJavaScript("document.querySelector('input').value = 'user draft'")
        do {
            try await ComputerBrowserPage.apply(.init(action: "type", target: id, text: "overwrite"), view: view, revision: "r1")
            XCTFail("An edit made during approval belongs to the user")
        } catch ComputerActionError.stale {}
        let value = try await view.evaluateJavaScript("document.querySelector('input').value")
        XCTAssertEqual(value as? String, "user draft")
        _ = try await view.evaluateJavaScript("document.querySelector('input').autocomplete = 'one-time-code'")
        do {
            _ = try await ComputerBrowserPage.inspect(view: view, host: "example.org", revision: "r2")
            XCTFail("A verification-code field must be handled manually")
        } catch ComputerActionError.blocked {}
    }
}
