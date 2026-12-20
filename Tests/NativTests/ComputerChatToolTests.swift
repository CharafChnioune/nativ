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
        // A task on Amsi's screen takes a round per look and gets more of them than an ordinary chat.
        XCTAssertFalse(ChatToolRoundGate.advertisesTools(atRound: 40))
        XCTAssertTrue(ChatToolRoundGate.advertisesTools(atRound: 40, computer: true))
        XCTAssertFalse(ChatToolRoundGate.advertisesTools(atRound: 60, computer: true))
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

    func testDecodesABatchAndRejectsWhatItCannotRun() throws {
        let command = try ComputerChatTool.decode(call(
            #"{"screen":"user","actions":[{"op":"click","x":640,"y":"66"},{"op":"type","text":"hallo"},{"op":"key","text":"cmd+l"}]}"#))
        XCTAssertTrue(command.user)
        XCTAssertEqual(command.actions, [.init(op: "click", x: 640, y: 66), .init(op: "type", text: "hallo"), .init(op: "key", text: "cmd+l")])
        XCTAssertFalse(try ComputerChatTool.decode(call(#"{"actions":[{"op":"look"}]}"#)).user)
        XCTAssertTrue(try ComputerChatTool.decode(call(#"{"actions":[{"op":"look","screen":"user"}]}"#)).user)
        let nine = Array(repeating: #"{"op":"look"}"#, count: 9).joined(separator: ",")
        for s in [#"{"actions":[]}"#, #"{"actions":[\#(nine)]}"#, #"{"actions":[{"op":"exec","text":"hostname"}]}"#,
                  #"{"actions":[{"op":"click","x":4}]}"#, #"{"actions":[{"op":"drag","x":1,"y":1}]}"#,
                  #"{"actions":[{"op":"scroll","x":1,"y":1,"text":"sideways"}]}"#, #"{"actions":[{"op":"key","text":"cmd+banana"}]}"#,
                  #"{"actions":[{"op":"open_url","text":"file:///etc/passwd"}]}"#, #"{"actions":[{"op":"type"}]}"#,
                  #"{"screen":"tv","actions":[{"op":"look"}]}"#,
                  #"{"actions":[{"op":"look"}],"send":true}"#, #"look {"actions":[{"op":"look"}]}"#] {
            XCTAssertThrowsError(try ComputerChatTool.decode(call(s)), s)
        }
    }

    func testTheBrakeCoversSendingDeletingAndPaying() {
        for label in ["Verstuur", "Send", "Bericht verzenden", "Delete Immediately…", "Verwijder definitief", "Betaal nu",
                      "Place order", "Bestelling plaatsen", "Wis geschiedenis", "Empty Trash", "Post", "Koop nu", "Afrekenen"] {
            XCTAssertTrue(AmsiSafety.risky(label), label)
        }
        for label in ["Annuleer", "Opslaan", "Wissel account", "Orders", "Zoek", "Postvak IN", "Volgende", "Senders", ""] {
            XCTAssertFalse(AmsiSafety.risky(label), label)
        }
        XCTAssertTrue(AmsiSafety.risky(key: "return", app: "Mail", window: "Nieuw bericht"))
        XCTAssertTrue(AmsiSafety.risky(key: "enter", app: "Safari", window: "WhatsApp"))
        XCTAssertFalse(AmsiSafety.risky(key: "return", app: "Safari", window: "Example Domain"))
        XCTAssertTrue(AmsiSafety.risky(key: "cmd+return", app: "Notes", window: ""))
        XCTAssertTrue(AmsiSafety.risky(key: "cmd+alt+delete", app: "Finder", window: ""))
        XCTAssertTrue(AmsiSafety.risky(key: "cmd+shift+delete", app: "Finder", window: ""))
        XCTAssertFalse(AmsiSafety.risky(key: "cmd+delete", app: "Finder", window: ""))
        XCTAssertFalse(AmsiSafety.risky(key: "delete", app: "Finder", window: ""))
        for app in ["1Password", "Bitwarden", "Sleutelhangertoegang", "Passwords", "SecurityAgent"] {
            XCTAssertTrue(AmsiSafety.closed(app), app)
            XCTAssertThrowsError(try AmsiSafety.app(named: app), app)
        }
        XCTAssertFalse(AmsiSafety.closed("Terminal"))
        // Text typed in a command line runs: it asks first, like the terminal tool.
        for (app, bundle) in [("Terminal", "com.apple.Terminal"), ("iTerm2", "com.googlecode.iterm2"), ("Warp", "dev.warp.Warp-Stable"),
                              ("Scripteditor", "com.apple.ScriptEditor2"), ("Opdrachten", "com.apple.shortcuts"),
                              ("Code", "com.microsoft.VSCode"), ("Xcode", "com.apple.dt.Xcode"), ("Schermdeling", "com.apple.ScreenSharing")] {
            XCTAssertTrue(AmsiSafety.runsCommands(app: app, bundle: bundle), app)
        }
        XCTAssertFalse(AmsiSafety.runsCommands(app: "Teksteditor", bundle: "com.apple.TextEdit"))
        XCTAssertFalse(AmsiSafety.runsCommands(app: "Safari", bundle: "com.apple.Safari"))
        XCTAssertEqual(try AmsiSafety.app(named: "finder").lastPathComponent, "Finder.app")
        XCTAssertEqual(try AmsiSafety.app(named: "TextEdit").lastPathComponent, "TextEdit.app")
        XCTAssertThrowsError(try AmsiSafety.app(named: "../TextEdit"))
    }

    func testKeysAndCoordinatesFollowTheModel() {
        XCTAssertEqual(AmsiHands.stroke("cmd+shift+T")?.code, 17)
        XCTAssertEqual(AmsiHands.stroke("cmd+shift+T")?.flags, [.maskCommand, .maskShift])
        XCTAssertEqual(AmsiHands.stroke("PageDown")?.code, 121)
        XCTAssertNil(AmsiHands.stroke("cmd"))
        XCTAssertNil(AmsiHands.stroke("a+b"))
        let area = CGRect(x: -1280, y: -800, width: 1280, height: 800)
        let qwen = ComputerChatTurn(vision: true, model: "ailexleon/Huihui-Qwen3.8-27B-abliterated-mlx-8Bit", isCurrent: { true })
        let other = ComputerChatTurn(vision: true, model: "Huihui-Qwen4-35B-A3B-abliterated-4bit", isCurrent: { true })
        XCTAssertEqual(qwen.point(500, 500, in: area).x, -640, accuracy: 1)
        XCTAssertEqual(qwen.point(500, 500, in: area).y, -400, accuracy: 1)
        XCTAssertEqual(other.point(640, 400, in: area).x, -640, accuracy: 1)
        XCTAssertEqual(other.point(640, 400, in: area).y, -400, accuracy: 1)
        // The user's larger screen is shown at the same image width, so a pixel covers more than one point.
        let user = CGRect(x: 0, y: 0, width: 2560, height: 1600)
        XCTAssertEqual(other.point(640, 400, in: user).x, 1280, accuracy: 2)
        // A point outside the image stays on the screen it was meant for.
        XCTAssertTrue(area.contains(other.point(5000, -20, in: area)))
    }

    func testDispatcherRequiresLiveChatAndUsesItsLocalExecutor() async throws {
        var context = ChatToolExecutionContext(imageGenerationModelID: nil,
            baseURL: URL(string: "http://127.0.0.1:8181")!, apiKey: nil, imageReferences: [],
            modelSearchPath: "", additionalModelSearchPaths: [])
        let request = call(#"{"actions":[{"op":"open_app","text":"Finder"}]}"#)
        do {
            _ = try await ChatToolDispatcher.execute(call: request, context: context)
            XCTFail("No computer operations outside live chat")
        } catch ComputerActionError.unavailable {}
        context.computerAction = { command in
            XCTAssertEqual(command, .init(user: false, actions: [.init(op: "open_app", text: "Finder")]))
            return "receipt"
        }
        let result = try await ChatToolDispatcher.execute(call: request, context: context)
        XCTAssertEqual(result.content, "receipt")
        XCTAssertTrue(result.attachments.isEmpty)
    }

    func testNothingRunsWithoutPreparationOrAfterStopOrRefusal() async throws {
        let request = call(#"{"actions":[{"op":"open_app","text":"TextEdit"}]}"#)
        let turn = ComputerChatTurn(vision: false, model: "", isCurrent: { true })
        do {
            _ = try await turn.execute(ComputerChatTool.decode(request))
            XCTFail("Only a prepared command may run")
        } catch ComputerActionError.stale {}
        AmsiScreen.shared.stopped = true
        do {
            _ = try await turn.prepare(request, fullAccess: true)
            XCTFail("Stop in Amsi's window ends the task")
        } catch is CancellationError {}
        let closed = ComputerChatTurn(vision: false, model: "", isCurrent: { false })
        XCTAssertFalse(AmsiScreen.shared.stopped, "A new request starts unstopped")
        do {
            _ = try await closed.prepare(request, fullAccess: true)
            XCTFail("The chat was closed")
        } catch is CancellationError {}
        let refused = ComputerChatTurn(vision: false, model: "", isCurrent: { true })
        refused.decline()
        do {
            _ = try await refused.prepare(request, fullAccess: true)
            XCTFail("Declined actions must not be retried")
        } catch ComputerActionError.blocked {}
    }
}
