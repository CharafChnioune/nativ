import XCTest

final class PhoneTranslationTests: XCTestCase {
    func testDutchClockExpressionsKeepTheDayPeriod() {
        for (spoken, expected) in [
            ("half vier in de middag", "3:30 in de middag"), ("Half 4?", "3:30?"),
            ("HALF ÉÉN", "12:30"), ("half twaalf en half één", "11:30 en 12:30"),
            ("Anderhalf uur", "Anderhalf uur"), ("half zoveel", "half zoveel")
        ] {
            XCTAssertEqual(PhoneTranslation.clockNotation(spoken), expected)
        }
        XCTAssertTrue(PhoneTranslation(text: "half four", source: "en", target: "nl").prompt.hasSuffix("half four"))
    }

    func testRejectsTheWrongTimeBeforeReadingItAloud() throws {
        let turn = PhoneTranslation(text: "De trein vertrekt donderdag om half vier in de middag.", source: "nl", target: "en")
        XCTAssertTrue(turn.prompt.hasSuffix("om 3:30 in de middag."))
        for text in ["The train leaves Thursday at 3:30 PM.", "The train leaves on Thursday at half past three in the afternoon."] {
            XCTAssertEqual(try turn.checked(text), text)
        }
        for text in ["The train departs at half past four on Thursday afternoon.", "The train leaves Thursday at 4:30 PM.", ""] {
            XCTAssertThrowsError(try turn.checked(text))
        }
        let reverse = PhoneTranslation(text: "The train leaves at half past three.", source: "en", target: "nl")
        XCTAssertNoThrow(try reverse.checked("De trein vertrekt om halfvier."))
        XCTAssertThrowsError(try reverse.checked("De trein vertrekt om halfvijf."))
    }
}
