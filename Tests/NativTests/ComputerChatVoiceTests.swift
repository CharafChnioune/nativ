import NativServerKit
import XCTest

@MainActor
final class ComputerChatVoiceTests: XCTestCase {
    func testStopPhrasesEndConversationWithoutSendingAnything() {
        for phrase in ["Stop!", "   Laat maar. ", "Annuleer", "Nee, laat maar!", "Stop met luisteren.",
                       "Pauzeer het gesprek.", "Open Finder. Nee, annuleer.", "Please stop listening.",
                       "Never mind", "Cancel!", "Amsi, stop alsjeblieft.", "Stop, stop!", "End the conversation."] {
            XCTAssertNil(ComputerChatVoice.prompt(phrase, conversation: true), phrase)
        }
    }

    func testConversationsKeepOrdinaryRequestsAndPushToTalkPreservesLiteralSpeech() {
        for phrase in ["Stop de muziek.", "Wat betekent stop?", "Please stop the video.", "Annuleer mijn afspraak."] {
            XCTAssertEqual(ComputerChatVoice.prompt(phrase, conversation: true), phrase)
        }
        XCTAssertEqual(ComputerChatVoice.prompt("  Stop.\n", conversation: false), "Stop.")
        XCTAssertNil(ComputerChatVoice.prompt(" \n\t", conversation: false))
    }

    func testOnlyFinishedAssistantAnswersCanRestartTheMicrophone() {
        XCTAssertFalse(ComputerChatVoice.finishedReply(nil))
        for role in [ChatTranscriptMessage.Role.user, .error, .tool] {
            XCTAssertFalse(ComputerChatVoice.finishedReply(.init(role: role, content: "text")))
        }
        XCTAssertFalse(ComputerChatVoice.finishedReply(.init(role: .assistant, content: " \n")))
        var message = ChatTranscriptMessage(role: .assistant, content: "Done.", isStreaming: true)
        XCTAssertFalse(ComputerChatVoice.finishedReply(message))
        message.isStreaming = false
        message.toolCalls = [.init(id: "tool", function: .init(name: "computer_use", arguments: "{}"))]
        XCTAssertFalse(ComputerChatVoice.finishedReply(message))
        message.toolCalls = []
        XCTAssertTrue(ComputerChatVoice.finishedReply(message))
        message.markInterrupted()
        XCTAssertFalse(ComputerChatVoice.finishedReply(message))
    }

    func testDraftAndPastedTextPreventDirectVoiceSubmission() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = ChatViewModel(sessionDirectory: directory)
        XCTAssertFalse(ComputerChatVoice.hasDraft(chat))
        chat.draft = "  "
        XCTAssertTrue(ComputerChatVoice.hasDraft(chat))
        chat.draft = ""
        chat.attachPastedText("Document", replacing: NSRange(location: 0, length: 0), undoManager: nil)
        XCTAssertTrue(ComputerChatVoice.hasDraft(chat))
        XCTAssertEqual(chat.pendingPastedTexts.count, 1)
    }

    func testAmsiSpeaksItsAnswersUnlessSwitchedOff() {
        let saved = UserDefaults.standard.object(forKey: ComputerChatVoice.speaksKey)
        defer { UserDefaults.standard.set(saved, forKey: ComputerChatVoice.speaksKey) }
        UserDefaults.standard.removeObject(forKey: ComputerChatVoice.speaksKey)
        XCTAssertTrue(ComputerChatVoice().speaks)
        let voice = ComputerChatVoice()
        voice.setSpeaks(false)
        XCTAssertFalse(voice.speaks)
        XCTAssertFalse(ComputerChatVoice().speaks)
    }

    func testSpeechModelPreferencesRemainIndependentForLocalAndPairedMacs() {
        XCTAssertEqual(ComputerChatVoice.preferenceKey(""), "amsi.command.recognizer")
        XCTAssertEqual(ComputerChatVoice.preferenceKey("air"), "amsi.command.recognizer.air")
        XCTAssertNotEqual(ComputerChatVoice.preferenceKey("air"), ComputerChatVoice.preferenceKey("pro"))
    }
}
