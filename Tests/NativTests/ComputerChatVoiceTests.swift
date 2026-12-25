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

    func testLiveSettingsDoNotChangeTheSavedChatProfile() {
        var settings = NativSettings()
        settings.languageModelID = "local/model"
        settings.systemPrompt = "Use metric units."
        settings.thinkingEnabled = true
        settings.chatGeneration.reasoningEffort = "high"
        let spoken = ComputerChatVoice.spokenSettings(settings)
        XCTAssertTrue(spoken.systemPrompt.hasPrefix("Use metric units."))
        XCTAssertTrue(spoken.systemPrompt.contains("live spoken conversation"))
        XCTAssertFalse(spoken.thinkingEnabled)
        XCTAssertEqual(spoken.chatGeneration.reasoningEffort, "off")
        XCTAssertTrue(settings.thinkingEnabled)
        XCTAssertEqual(settings.chatGeneration.reasoningEffort, "high")
        XCTAssertEqual(settings.systemPrompt, "Use metric units.")
    }

    func testSpokenAnswerStartsBeforeCompletionAndDoesNotRepeat() {
        var stream = LiveConversationReply()
        var message = ChatTranscriptMessage(role: .assistant, content: "De tijd is 15.30.", isStreaming: true)
        XCTAssertNil(stream.take(message, final: false))
        message.content += " Je hebt nog"
        XCTAssertEqual(stream.take(message, final: false), "De tijd is 15.30.")
        XCTAssertNil(stream.take(message, final: false))
        message.content += " vijf minuten. Zal ik"
        XCTAssertEqual(stream.take(message, final: false), "Je hebt nog vijf minuten.")
        message.content += " wachten?"
        message.isStreaming = false
        XCTAssertEqual(stream.take(message, final: true), "Zal ik wachten?")
        XCTAssertNil(stream.take(message, final: true))
        message.content = "De tekst is vervangen."
        XCTAssertNil(stream.take(message, final: true))
    }

    func testNeverReadsReasoningToolCommandsOrIncompleteMarkdown() {
        var reply = LiveConversationReply()
        var message = ChatTranscriptMessage(role: .assistant, content: "Het is klaar. De map", isStreaming: true)
        message.reasoningContent = "Verborgen."
        message.streamingToolCalls = [.init(id: "tool", function: .init(name: "computer_use", arguments: "{}"))]
        XCTAssertNil(reply.take(message, final: false))
        message.toolCalls = message.streamingToolCalls
        message.streamingToolCalls = []
        XCTAssertNil(reply.take(message, final: false))
        message.toolCalls = []
        for source in ["<think>Dit niet. Nog een woord", "{\"json\": \"Geen tekst. Of toch?\"}", "```swift\nlet code = 123. Dit"] {
            message.content = source
            XCTAssertNil(reply.take(message, final: false))
        }
        message.content = "Het is klaar."
        message.isStreaming = false
        XCTAssertEqual(reply.take(message, final: true), "Het is klaar.")
        message.markInterrupted()
        XCTAssertNil(reply.take(message, final: true))
    }

    func testEchoAndInterruptions() {
        XCTAssertTrue(LiveConversationReply.isEcho("Open de deur", of: "Ik hoorde ‘Open de deur’."))
        XCTAssertFalse(LiveConversationReply.isEcho("Nee, open de agenda", of: "Open de deur."))
        XCTAssertFalse(LiveConversationReply.isEcho("Ja", of: "Januari."))
        XCTAssertNil(ComputerChatVoice.prompt("Hé Jarvis, stop!", conversation: true))
        XCTAssertEqual(ComputerChatVoice.prompt("Stop de wekker.", conversation: true), "Stop de wekker.")
    }

    func testStaleSpeechCannotInterruptAnUnrelatedSession() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = ChatViewModel(sessionDirectory: directory)
        XCTAssertFalse(chat.interruptConversation(session: UUID(), submission: UUID(), user: UUID()))
    }
}
