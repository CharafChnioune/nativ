import XCTest

/// Walks through the app against a real Mac with Amsi Lab. It needs a fresh pairing link, so it is skipped without one:
///
///     TEST_RUNNER_AMSI_LINK_FILE=<file with the link of Connect Phone> xcodebuild test -project AmsiLabPhone.xcodeproj \
///         -scheme AmsiLabPhone -destination 'platform=iOS Simulator,name=iPhone 17e'
///
/// With TEST_RUNNER_AMSI_SHOTS=<folder> it leaves a picture of every page there.
@MainActor
final class AmsiLabPhoneUITests: XCTestCase {
    private func shot(_ name: String) {
        guard let folder = ProcessInfo.processInfo.environment["AMSI_SHOTS"] else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    /// Starts the app and pairs it with the link in the file that `variable` names. A link works once.
    private func paired(_ variable: String) throws -> XCUIApplication {
        guard let file = ProcessInfo.processInfo.environment[variable],
              let link = try? String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_\(variable) to a file with the link that Connect Phone shows on the Mac.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-standalone", "NO"]
        app.launch()

        // The question about the camera, in the language of the device. A simulator has no camera: either answer will do.
        let question = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if question.waitForExistence(timeout: 8) { question.buttons.element(boundBy: 0).tap() }

        // Pair: with no camera to scan with, the link goes in by hand.
        let field = app.textFields["Link from the Mac"].firstMatch.exists ? app.textFields["Link from the Mac"].firstMatch : app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), "the pairing page")
        shot("1-pair")
        field.tap()
        field.typeText(link)
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.tabBars.buttons["Chat"].waitForExistence(timeout: 60), "paired, with its tabs")
        return app
    }

    /// Disconnect, from the Settings page. The Mac forgets the phone.
    /// Settings stands in the More tab.
    private func settings(_ app: XCUIApplication) {
        app.tabBars.buttons["More"].tap()
        XCTAssertTrue(app.buttons["Settings"].firstMatch.waitForExistence(timeout: 10), "the More tab lists Settings")
        app.buttons["Settings"].firstMatch.tap()
    }

    private func leave(_ app: XCUIApplication) throws {
        let row = app.buttons["Disconnect"].firstMatch.frame
        app.buttons["Disconnect"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Disconnect this phone from the Mac?"].waitForExistence(timeout: 10))
        // The question has a button of the same name. A tap on the row behind it would only close the question.
        let answer = app.buttons.matching(identifier: "Disconnect").allElementsBoundByIndex.first { $0.frame != row }
        try XCTUnwrap(answer, "the question's own button").tap()
        let left = app.buttons["Connect"].waitForExistence(timeout: 20)
        shot("7-left")
        XCTAssertTrue(left, "back at the pairing page")
    }

    /// A new chat on the Mac with one question in it. The question starts with `mark`, which names the chat in the list.
    private func ask(_ app: XCUIApplication, _ question: String) {
        app.buttons["New chat"].firstMatch.tap()
        let ask = app.textFields["Ask anything"].firstMatch.exists ? app.textFields["Ask anything"].firstMatch : app.textViews.firstMatch
        XCTAssertTrue(ask.waitForExistence(timeout: 30), "a new chat on the Mac")
        ask.tap()
        ask.typeText(question)
        app.buttons["Send"].tap()
    }

    /// Back to the list and the test's own chat goes from the Mac. Only a chat that carries `mark` in its name is touched.
    private func discard(_ app: XCUIApplication, mark: String) {
        app.navigationBars.buttons.firstMatch.tap()   // back to the list: the keyboard covers the tabs
        let row = app.cells.containing(NSPredicate(format: "label CONTAINS %@", mark)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "the chat is in the Mac's list under its own words")
        row.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 20), "the Mac deleted the chat")
    }

    /// The phone is useful on its first launch, before a Mac or Tailscale is available.
    func testPagesWithoutAMac() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
        app.launch()
        if app.buttons["Use without a Mac"].waitForExistence(timeout: 5) {
            shot("offline-start")
            app.buttons["Use without a Mac"].tap()
        }
        try XCTSkipIf(app.tabBars.buttons["Amsi"].exists, "Use an unpaired simulator for the offline flow.")
        XCTAssertTrue(app.tabBars.buttons["Chat"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Download a chat model to talk on this device."].waitForExistence(timeout: 5))
        shot("offline-chat")
        app.tabBars.buttons["Audio"].tap()
        XCTAssertTrue(app.buttons["record"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["On the Mac"].exists)
        shot("offline-audio")
        app.tabBars.buttons["More"].tap()
        XCTAssertFalse(app.buttons["Scheduled"].exists)
        app.buttons["Translate"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Translate"].waitForExistence(timeout: 5))
        shot("offline-translate")
        app.navigationBars.buttons.firstMatch.tap()
        app.buttons["Settings"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Connect a Mac"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Models"].exists)
        XCTAssertFalse(app.buttons["Disconnect"].exists)
        shot("offline-settings")
    }

    func testPairChatAmsiCreateAndLeave() throws {
        let app = try paired("AMSI_LINK_FILE")

        // Chat: a new chat of the Mac, one question to its chosen model, the answer as it comes.
        ask(app, "Test 7F3K. What is 12 times 12? Answer with the number only.")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '144'")).firstMatch.waitForExistence(timeout: 300), "the model's answer")
        XCTAssertTrue(app.buttons["Read aloud"].waitForExistence(timeout: 60), "the turn has ended")
        shot("2-chat")
        discard(app, mark: "7F3K")
        shot("2-list")

        // Amsi: this phone signed in with a fresh code, so Amsi takes a task from it.
        XCTAssertTrue(app.tabBars.buttons["Amsi"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Amsi"].tap()
        let task = app.textFields["A task for Amsi"].firstMatch.exists ? app.textFields["A task for Amsi"].firstMatch : app.textViews.firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 20), "Amsi knows this phone")
        task.tap()
        task.typeText("Do not use the computer. What is 12 times 12? Answer with the number only.")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '144'")).firstMatch.waitForExistence(timeout: 300), "Amsi's answer")
        shot("3-amsi")

        // Create: the page lists what the Mac has, or says what is missing.
        app.tabBars.buttons["Create"].tap()
        XCTAssertTrue(app.buttons["Image"].waitForExistence(timeout: 10))
        shot("4-create")

        // The Mac's recordings, and the recorder. Nothing is recorded here: the simulator would listen to the Mac's room.
        app.tabBars.buttons["Audio"].tap()
        XCTAssertTrue(app.buttons["record"].waitForExistence(timeout: 20), "the recorder")
        XCTAssertTrue(app.staticTexts["On the Mac"].waitForExistence(timeout: 20), "the Mac's recordings")
        shot("5-audio")

        app.tabBars.buttons["More"].tap()
        app.buttons["Translate"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["Tap a microphone, speak, then pause or tap again."].waitForExistence(timeout: 10))
        shot("5-translate")
        app.navigationBars.buttons.firstMatch.tap()

        // The Mac's own pages: each opens under its name. They only read here; nothing is started on the Mac.
        for page in ["Scheduled", "Documents", "Teams", "Files", "Knowledge", "Mac"] {
            XCTAssertTrue(app.buttons[page].firstMatch.waitForExistence(timeout: 10), "the More tab lists \(page)")
            app.buttons[page].firstMatch.tap()
            XCTAssertTrue(app.navigationBars[page].waitForExistence(timeout: 10), "\(page) opens")
            shot("5-" + page.lowercased())
            app.navigationBars.buttons.firstMatch.tap()
        }

        // Settings: the Mac by its name, its models, and leaving.
        settings(app)
        // A row of the form is one element: its name is the label, what it says is the value.
        let connected = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Connected' OR value CONTAINS 'Connected'")).firstMatch
        let found = connected.waitForExistence(timeout: 20)
        shot("5-settings")
        XCTAssertTrue(found, "the Mac answers")
        app.buttons["Models"].firstMatch.tap()
        XCTAssertTrue(app.buttons["Download on the Mac"].waitForExistence(timeout: 30), "the Mac's models by kind")
        shot("6-models")
        app.navigationBars.buttons.firstMatch.tap()
        try leave(app)
    }

    /// A chat turn with a tool of the Mac that asks first: the terminal. The phone shows the question, and its yes
    /// (signed, for the words shown) lets the command run. The model must take tools, and the terminal must be on.
    func testAToolOfTheMacAsksThePhoneBeforeItRuns() throws {
        let app = try paired("AMSI_TOOL_LINK_FILE")
        ask(app, "Test 4Q9Z. Run this in the terminal tool and tell me what it prints: echo amsi-$((6*7))")
        let allow = app.buttons["Allow"].firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 300), "the tool's question reaches the phone")
        shot("10-question")
        allow.tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'amsi-42'")).firstMatch.waitForExistence(timeout: 300), "the command ran on the Mac")
        XCTAssertTrue(app.buttons["Read aloud"].waitForExistence(timeout: 120), "the turn has ended")
        shot("11-tool")
        discard(app, mark: "4Q9Z")

        settings(app)
        XCTAssertTrue(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        try leave(app)
    }

    /// A task with a risky step on Amsi's own screen: the phone shows the screen and the question, and its yes counts.
    /// The Mac's own language decides the button's name, so the task names it in Dutch too.
    func testAmsiAsksThePhoneBeforeARiskyStep() throws {
        let app = try paired("AMSI_BRAKE_LINK_FILE")
        app.tabBars.buttons["Amsi"].tap()
        let task = app.textFields["A task for Amsi"].firstMatch.exists ? app.textFields["A task for Amsi"].firstMatch : app.textViews.firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 20), "Amsi knows this phone")
        task.tap()
        task.typeText("Work on your own screen. Open the app TextEdit, make a new document and type the word hello. Then close the window with Command-W and click the Delete button (Verwijder) in the window that asks to save. Then say only: done.")
        app.buttons["Send"].tap()

        // The same question can come again while the window is still there: every one is answered.
        var asked = 0
        let end = Date().addingTimeInterval(420)
        while Date() < end {
            if app.buttons["Confirm"].waitForExistence(timeout: 2) {
                if asked == 0 { shot("8-brake") }
                app.buttons["Confirm"].tap()
                asked += 1
            } else if asked > 0, !app.buttons["Stop"].exists {
                break
            }
        }
        shot("9-after")
        XCTAssertGreaterThan(asked, 0, "the brake reaches the phone")
        XCTAssertFalse(app.buttons["Stop"].exists, "the task has ended")

        settings(app)
        XCTAssertTrue(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 20))
        try leave(app)
    }
}
