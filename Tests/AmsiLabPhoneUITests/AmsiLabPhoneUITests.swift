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

    func testPairChatAmsiCreateAndLeave() throws {
        guard let file = ProcessInfo.processInfo.environment["AMSI_LINK_FILE"],
              let link = try? String(contentsOfFile: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_AMSI_LINK_FILE to a file with the link that Connect Phone shows on the Mac.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)"]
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
        XCTAssertTrue(app.tabBars.buttons["Chat"].waitForExistence(timeout: 60), "paired, with the four tabs")

        // Chat: one question to the Mac's chosen model, answered as a stream.
        app.buttons["New chat"].firstMatch.tap()
        let ask = app.textFields["Ask anything"].firstMatch.exists ? app.textFields["Ask anything"].firstMatch : app.textViews.firstMatch
        XCTAssertTrue(ask.waitForExistence(timeout: 10))
        ask.tap()
        ask.typeText("What is 12 times 12? Answer with the number only.")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS '144'")).firstMatch.waitForExistence(timeout: 300), "the model's answer")
        XCTAssertTrue(app.buttons["Read aloud"].waitForExistence(timeout: 60), "the turn has ended")
        shot("2-chat")

        // Amsi: this phone signed in with a fresh code, so Amsi takes a task from it.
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

        // Settings: the Mac by its name, and leaving.
        app.tabBars.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Connected"].waitForExistence(timeout: 20))
        shot("5-settings")
        app.buttons["Disconnect"].firstMatch.tap()
        // The question that follows has a button of the same name: the last one on the screen.
        let named = app.buttons.matching(identifier: "Disconnect")
        named.element(boundBy: named.count - 1).tap()
        XCTAssertTrue(app.staticTexts["Amsi Lab"].waitForExistence(timeout: 20), "back at the pairing page")
    }
}
