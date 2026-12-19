import NativServerKit
import XCTest

final class PublicSourceToolTests: XCTestCase {
    func testNativeDefinitionOffersOnlyFixedSourceCodes() throws {
        let tools = ChatToolRegistry.descriptors(canEditImage: false).filter { $0.definition.function.name == "search_sources" }
        XCTAssertEqual(tools.count, 1)
        let tool = try XCTUnwrap(tools.first)
        XCTAssertEqual(tool.displayTitle, "Openbare bronnen doorzoeken")
        XCTAssertNil(tool.configuration)
        guard case .object(let schema) = tool.definition.function.parameters,
              case .object(let properties) = schema["properties"],
              case .object(let source) = properties["source"] else { return XCTFail("Geen bronschema.") }
        XCTAssertEqual(Set(properties.keys), ["query", "limit", "source"])
        XCTAssertEqual(schema["required"], .array([.string("query")]))
        XCTAssertEqual(schema["additionalProperties"], .bool(false))
        XCTAssertEqual(source["enum"], .array(PublicSources.codes.map(MLXJSONValue.string)))
        XCTAssertTrue(PublicSources.codes.contains("aw"))
        XCTAssertEqual(ChatToolPresentation.title(toolName: "search_sources", status: .succeeded), "Openbare bronnen doorzocht")
    }

    @MainActor
    func testAvailabilityIndependentOfWebProvidersAndProjectFiles() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = ChatViewModel(sessionDirectory: directory)
        let scope = ChatToolScope(projectID: UUID(), projectName: "Test", rootPath: nil, projectToolsEnabled: false)
        var settings = NativSettings()
        settings.setToolEnabled(false, toolName: "web_search")
        settings.setToolEnabled(false, toolName: "web_read")
        XCTAssertTrue(chat.toolIsAvailable("search_sources", settings: settings, scope: scope))
        settings.setToolEnabled(false, toolName: "search_sources")
        XCTAssertFalse(chat.toolIsAvailable("search_sources", settings: settings, scope: scope))
        XCTAssertEqual(ChatToolOperation.classify(toolName: "search_sources", customKind: nil, workAction: nil,
                                                 isMCP: false, usesNativeFilesystem: false, protectedWrite: false), .routine)
    }

    @MainActor
    func testComposerInsertsEditableExampleOrPrefixesExistingQuestionOnce() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = ChatViewModel(sessionDirectory: directory)
        chat.insertSourceCommand(undoManager: nil)
        XCTAssertEqual(chat.draft, PublicSourceTool.example)
        chat.draft = "Welke eisen gelden?"
        chat.insertSourceCommand(undoManager: nil)
        chat.insertSourceCommand(undoManager: nil)
        XCTAssertEqual(chat.draft, "/bronnen Welke eisen gelden?")
        chat.draft = ""
        chat.attachPastedText("Vergunning", replacing: NSRange(location: 0, length: 0), undoManager: nil)
        let card = chat.pendingPastedTexts.first?.id
        chat.insertSourceCommand(undoManager: nil)
        XCTAssertEqual(chat.draft, "/bronnen Vergunning")
        XCTAssertNotNil(card)
        XCTAssertEqual(chat.pendingPastedTexts.first?.id, card)
        XCTAssertTrue(chat.messages.isEmpty)
    }

    @MainActor
    func testInterruptedCommandReturnsToLocalOverviewAndHonorsSettings() async throws {
        for enabled in [true, false] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            var stopped = ChatTranscriptMessage(role: .error, content: "Geannuleerd")
            stopped.markInterrupted()
            let session = ChatSession(id: UUID(), title: "Test", createdAt: .now, updatedAt: .now,
                                      messages: [.init(role: .user, content: "/bronnen"), stopped])
            XCTAssertTrue(ChatSessionStore(chatDirectory: directory).saveSession(session))
            let chat = ChatViewModel(sessionDirectory: directory)
            for _ in 0..<500 where chat.isLoadingSessions { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(chat.canResumeResponse)
            var settings = NativSettings()
            settings.setToolEnabled(enabled, toolName: PublicSourceTool.name)
            chat.resumeResponse(settings: settings, languageModelSupportsTools: false, languageModelSupportsVision: false)
            for _ in 0..<500 where chat.hasPendingRequests { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(chat.hasPendingRequests)
            let response = try XCTUnwrap(chat.messages.last)
            XCTAssertEqual(response.id, stopped.id)
            XCTAssertEqual(response.role, .assistant)
            XCTAssertNil(response.modelID)
            XCTAssertTrue(response.content.contains(enabled ? PublicSources.overview : "Extensies"))
        }
    }

    func testSlashCommandAndTeamPromptPreserveQuotedQuestion() throws {
        XCTAssertNil(PublicSourceTool.command("Toon /bronnen voor deze zaak"))
        XCTAssertNil(PublicSourceTool.command("/bronnenlijst"))
        XCTAssertEqual(PublicSourceTool.command("  /BRONNEN \n "), "")
        let command = try XCTUnwrap(PublicSourceTool.command("/bronnen [AW] Hoe zit het met \"percelen\"?"))
        let fixed = try PublicSourceTool.Request(command: command, fallback: "geheugen")
        let request = try PublicSourceTool.Request(arguments: fixed.arguments())
        XCTAssertEqual(request.query, "Hoe zit het met \"percelen\"?")
        XCTAssertEqual(request.source, "aw")
        XCTAssertEqual(request.limit, 6)
        let original = try PublicSourceTool.Request(command: "", fallback: "Wat geldt voor asbest?")
        XCTAssertEqual(original.query, "Wat geldt voor asbest?")
        XCTAssertNil(original.source)
        XCTAssertThrowsError(try PublicSourceTool.Request(command: "[onbekend] vraag"))
        XCTAssertThrowsError(try PublicSourceTool.Request(command: "[aw]"))
    }

    func testRejectsExtraFieldsURLsAsSourceAndInvalidLimitsBeforeLookup() {
        for input in [
            "{}", #"{"query":"  "}"#, #"{"query":7}"#, #"{"query":"test","source":null}"#,
            #"{"query":"test","source":"https://example.invalid"}"#, #"{"query":"test","path":"/tmp"}"#,
            #"{"query":"test","url":"https://example.invalid"}"#, #"{"query":"test","limit":true}"#,
            #"{"query":"test","limit":0}"#, #"{"query":"test","limit":13}"#, #"{"query":"test","limit":2.5}"#
        ] { XCTAssertThrowsError(try PublicSourceTool.Request(arguments: input), input) }
        XCTAssertThrowsError(try PublicSourceTool.Request(command: String(repeating: "a", count: 2_001)))
    }

    func testStudioKeepsHostTeamAndAgentPolicyForLocalSearch() {
        let node = StudioNode(kind: .tool, title: "Bronnen", prompt: "/bronnen", x: 0, y: 0, tool: "search_sources", target: "pro")
        let owner = UUID()
        var policy = StudioPolicy()
        let args = #"{"query":"proportionaliteit"}"#
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro", arguments: args), .ask)
        policy.tools[node.tool] = StudioRule(access: .automatic)
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro", arguments: args), .automatic)
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "air", arguments: args), .deny)
        policy.tools[node.tool]?.action = "aw"
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro", arguments: args), .deny)
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro",
                                     arguments: #"{"query":"artikel 1","source":"ow"}"#), .deny)
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro",
                                     arguments: #"{"query":"artikel 1","source":"aw"}"#), .automatic)
        policy.tools[node.tool]?.action = ""
        policy.agents[owner] = .deny
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro", arguments: args), .deny)
        policy.agents[owner] = .automatic
        policy.team = .deny
        XCTAssertEqual(policy.access(node: node, agents: [owner], host: "pro", arguments: args), .deny)
    }
}
