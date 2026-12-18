import NativServerKit
import XCTest

@MainActor
final class ComputerChatToolTests: XCTestCase {
    private func call(_ arguments: String) -> MLXChatToolCall {
        .init(id: "chat-control", function: .init(name: "computer_use", arguments: arguments))
    }

    func testDefaultsAndIndependentSpeechModels() {
        XCTAssertEqual(CommandRecognizer.preferred(memory: 16 << 30), .nano)
        XCTAssertEqual(CommandRecognizer.preferred(memory: 128 << 30), .cohere)
        XCTAssertEqual(Set(CommandRecognizer.allCases.map(\.id)).count, 4)
    }

    func testToolIsInOrdinaryChatsAndFollowsTheAccessPicker() throws {
        let tools = ChatToolRegistry.definitions(canEditImage: false).sorted { $0.function.name < $1.function.name }
        XCTAssertEqual(tools.filter { $0.function.name == "computer_use" }, [ComputerChatTool.definition])
        let operation = ChatToolOperation.classify(toolName: "computer_use", customKind: nil,
            workAction: nil, isMCP: false, usesNativeFilesystem: false, protectedWrite: false)
        XCTAssertTrue(ChatAccessMode.standard.requiresApproval(for: operation))
        XCTAssertTrue(ChatAccessMode.medium.requiresApproval(for: operation))
        XCTAssertFalse(ChatAccessMode.fullAccess.requiresApproval(for: operation))
        XCTAssertTrue(ChatAccessMode.fullAccess.requiresApproval(for: .command))
        let system = ChatViewModel.systemPrompt(sessionPrompt: "", personalizationPrompt: "", projectPrompt: nil,
            includesChatWork: true, includesToolGuide: true, includesComputer: true, skills: [])
        XCTAssertTrue(system.contains("computer_use"))
        XCTAssertTrue(system.contains("chat_work"))
        let disabled = ChatViewModel.systemPrompt(sessionPrompt: "", personalizationPrompt: "", projectPrompt: nil,
            includesChatWork: true, includesToolGuide: true, includesComputer: false, skills: [])
        XCTAssertFalse(disabled.contains("computer_use"))
    }

    func testMemoryRefusalOffersChatRecoveryWithoutChangingOtherErrors() {
        let memory = NativChatError.httpStatus(409, #"{"detail":{"code":"insufficient_memory","message":"bytes"}}"#)
        let other = NativChatError.httpStatus(409, #"{"detail":{"code":"peer_unavailable"}}"#)
        XCTAssertFalse(ChatViewModel.chatFailureDescription(memory).contains("insufficient_memory"))
        XCTAssertEqual(ChatViewModel.chatFailureDescription(other), other.localizedDescription)
    }

    func testCancelAndNegationRequireReview() {
        for text in ["Klik niet op Opslaan", "Annuleer.", "Laat maar!", "Don't save", "No, stop.", "Do not close", "Don’t send"] {
            XCTAssertTrue(ComputerChatTool.needsReview(text))
        }
        XCTAssertFalse(ComputerChatTool.needsReview("Open Notities"))
    }

    func testRejectsExtraCommandsAndUnexpectedTools() throws {
        for s in [#"{"action":"press"} {"action":"press"}"#, #"{"action":"exec","text":"hostname"}"#,
                  #"{"action":"press","target":"a5","send":true}"#, #"click {"action":"focus"}"#,
                  #"{"action":"inspect","target":"other"}"#, #"{"action":"type","target":"a5"}"#,
                  #"{"action":"open_app","target":"Finder","text":"unused"}"#] {
            XCTAssertThrowsError(try ComputerChatTool.decode(call(s)), s)
        }
        let result = try ComputerChatTool.decode(call(#"{"action":"press","target":"a8"}"#))
        XCTAssertEqual(result, ComputerCommand(action: "press", target: "a8"))
    }

    func testDispatcherRequiresLiveChatAndUsesItsLocalExecutor() async throws {
        var context = ChatToolExecutionContext(imageGenerationModelID: nil,
            baseURL: URL(string: "http://127.0.0.1:8181")!, apiKey: nil, imageReferences: [],
            modelSearchPath: "", additionalModelSearchPaths: [])
        let request = call(#"{"action":"open_app","target":"Finder"}"#)
        do {
            _ = try await ChatToolDispatcher.execute(call: request, context: context)
            XCTFail("No computer operations outside live chat")
        } catch ComputerActionError.unavailable {}
        context.computerAction = { command in
            XCTAssertEqual(command, .init(action: "open_app", target: "Finder"))
            return "receipt"
        }
        let result = try await ChatToolDispatcher.execute(call: request, context: context)
        XCTAssertEqual(result.content, "receipt")
        XCTAssertTrue(result.attachments.isEmpty)
    }

    func testApprovalCannotMoveToAnotherActionOrOutliveChat() async throws {
        let request = call(#"{"action":"open_app","target":"TextEdit"}"#)
        var current = true
        let turn = ComputerChatTurn(vision: false, isCurrent: { current }, visibleBrowser: { nil })
        let summary = try await turn.prepare(request)
        XCTAssertTrue(summary.contains("TextEdit.app"))
        do {
            _ = try await turn.execute(.init(action: "open_app", target: "Finder"))
            XCTFail("A different command must not run")
        } catch ComputerActionError.stale {}
        current = false
        do {
            _ = try await turn.execute(ComputerChatTool.decode(request))
            XCTFail("The chat was closed")
        } catch is CancellationError {}
    }

    func testRejectingStopsThisTurnAndNewTurnsRequireFreshControls() async throws {
        let turn = ComputerChatTurn(vision: false, isCurrent: { true }, visibleBrowser: { nil })
        let request = call(#"{"action":"open_app","target":"TextEdit"}"#)
        _ = try await turn.prepare(request)
        turn.decline()
        do {
            _ = try await turn.prepare(request)
            XCTFail("Declined actions must not be retried")
        } catch ComputerActionError.blocked {}
        let next = ComputerChatTurn(vision: false, isCurrent: { true }, visibleBrowser: { nil })
        do {
            _ = try await next.prepare(call(#"{"action":"press","target":"a3"}"#))
            XCTFail("No controls from earlier turns")
        } catch ComputerActionError.stale {}
        do {
            _ = try await next.prepare(call(#"{"action":"browser"}"#))
            XCTFail("No visible tab")
        } catch ComputerActionError.unavailable {}
    }
}
