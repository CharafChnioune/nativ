import Foundation
import NativServerKit
import XCTest

final class PlanonTests: XCTestCase {
    @MainActor func testPlusMenuSelectionIsPerChatAndCanBeReset() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatSessionStore(chatDirectory: directory)
        let pair = ["Eerste", "Tweede"].map { title in
            ChatSession(id: UUID(), title: title, createdAt: Date(), updatedAt: Date(),
                        messages: [.init(role: .user, content: title)])
        }
        for session in pair { XCTAssertTrue(store.saveSession(session)) }
        let chat = ChatViewModel(sessionDirectory: directory)
        for _ in 0..<1_000 where chat.isLoadingSessions {
            try await Task.sleep(for: .milliseconds(5))
        }
        chat.selectSession(pair[0].id)
        XCTAssertTrue(chat.canChooseChatTools)
        chat.setChatTools(ChatToolSelection(defaultOn: false))
        let settings = NativSettings()
        let scope = chat.toolScope(for: pair[0].id, settings: settings)
        XCTAssertFalse(chat.toolIsAvailable("chat_work", settings: settings, scope: scope))
        XCTAssertFalse(scope.chatTools["knowledge"])
        XCTAssertEqual(store.loadSession(id: pair[0].id)?.chatTools?.defaultOn, false)
        chat.selectSession(pair[1].id)
        XCTAssertTrue(chat.chatTools.defaultOn)
        XCTAssertFalse(chat.toolScope(for: pair[0].id, settings: settings).chatTools.defaultOn)
        chat.selectSession(pair[0].id)
        XCTAssertFalse(chat.chatTools.defaultOn)
        chat.setChatTools(ChatToolSelection())
        XCTAssertNil(store.loadSession(id: pair[0].id)?.chatTools)
        XCTAssertTrue(chat.toolIsAvailable("chat_work", settings: settings,
                                        scope: chat.toolScope(for: pair[0].id, settings: settings)))
    }

    func testChatFiltersAreIndependentAndSurviveReload() throws {
        let id = UUID(), other = UUID()
        var choice = ChatToolSelection(defaultOn: false)
        choice[ChatToolSelection.server(id)] = true
        choice.excludedMCPTools.insert("mcp__AFIS__wbs")
        let original = ChatSession(id: UUID(), title: "Test", createdAt: Date(), updatedAt: Date(), messages: [])
        var filtered = original
        filtered.chatTools = choice
        let restored = try JSONDecoder().decode(ChatSession.self, from: JSONEncoder().encode(filtered))
        let selected = try XCTUnwrap(restored.chatTools)
        XCTAssertFalse(selected.permitsMCP(id, name: "mcp__AFIS__wbs"))
        XCTAssertTrue(selected.permitsMCP(id, name: "mcp__AFIS__scherm"))
        XCTAssertFalse(selected.permitsMCP(other, name: "mcp__TOPdesk__dekking"))
        for key in ["studio", "knowledge", ChatToolSelection.tool("chat_work"), ChatToolSelection.skill(UUID())] {
            XCTAssertFalse(selected[key])
            XCTAssertTrue((original.chatTools ?? ChatToolSelection())[key])
        }
    }

    @MainActor func testAmsiReadSources() async throws {
        // Opt in before starting any helper outside this checkout. Only read the active screen on request.
        let mode = ProcessInfo.processInfo.environment["AMSI_BRONPROEF"] ?? ""
        guard ["catalogus","AFIS","TOPdesk","TOPdesk+Planon"].contains(mode) else {
            throw XCTSkip("Stel TEST_RUNNER_AMSI_BRONPROEF in voor de lokale integratieproef.")
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("afis/helper/mcp.mjs").path),
              FileManager.default.fileExists(atPath: root.appendingPathComponent("topdesk/helper/mcp.mjs").path)
        else { throw XCTSkip("Geen lokale Chrome-bronnen op deze Mac.") }
        var servers = try ["AFIS","TOPdesk"].map { try ChromeReaderConfiguration.make(name: $0, folder: root.appendingPathComponent($0.lowercased())) }
        servers.append(try PlanonClient(folder: root.appendingPathComponent("planon")).configuration())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try NormtijdenMCP.save(helper: root.appendingPathComponent("normtijden/helper/mcp.py").path,
            folder: folder.path, python: "/opt/homebrew/bin/python3", isEnabled: true, in: &servers)
        let host = MCPHostManager(githubOAuth: nil)
        defer { host.shutdown() }
        await host.prepare(servers: servers)
        var scope = ChatToolScope(projectID: nil, projectName: nil, rootPath: nil, projectToolsEnabled: false)
        XCTAssertEqual(host.toolDefinitions(projectScope: scope).count, 32)
        for (server, count) in zip(servers, [4,4,11,13]) {
            scope.chatTools = ChatToolSelection(defaultOn: false)
            scope.chatTools[ChatToolSelection.server(server.id)] = true
            let names = host.toolDefinitions(projectScope: scope).map(\.function.name)
            XCTAssertEqual(names.count, count)
            XCTAssertTrue(names.allSatisfy { $0.hasPrefix("mcp__\(server.name)__") })
        }
        scope.chatTools = ChatToolSelection(defaultOn: false)
        XCTAssertTrue(host.toolDefinitions(projectScope: scope).isEmpty)
        scope.chatTools[ChatToolSelection.server(servers[0].id)] = true
        scope.chatTools.excludedMCPTools.insert("mcp__AFIS__wbs")
        XCTAssertEqual(Set(host.toolDefinitions(projectScope: scope).map(\.function.name)),
            ["mcp__AFIS__handleidingen", "mcp__AFIS__scherm", "mcp__AFIS__werklijst"])
        let result = try await host.callTool(named: "mcp__AFIS__handleidingen", argumentsJSON: #"{"zoek":"H01"}"#, projectScope: scope)
        XCTAssertTrue(result.contains("WBS"))
        do {
            _ = try await host.callTool(named: "mcp__TOPdesk__werkwijze", argumentsJSON: "{}", projectScope: scope)
            XCTFail("Uitgeschakelde bron ontving een opdracht.")
        } catch {}
        if mode == "AFIS" {
            let screen = try await host.callTool(named: "mcp__AFIS__scherm", argumentsJSON: "{}", projectScope: scope)
            XCTAssertTrue(screen.contains("scherm"))
            let list = try await host.callTool(named: "mcp__AFIS__werklijst", argumentsJSON: "{}", projectScope: scope)
            XCTAssertTrue(list.contains("totaalZichtbaar"))
        } else if mode == "TOPdesk" || mode == "TOPdesk+Planon" {
            scope.chatTools = ChatToolSelection(defaultOn: false)
            scope.chatTools[ChatToolSelection.server(servers[1].id)] = true
            let list = try await host.callTool(named: "mcp__TOPdesk__dekking", argumentsJSON: "{}", projectScope: scope)
            let counts = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(list.utf8)) as? [String: Any])
            XCTAssertTrue(counts["volledig"] as? Bool == true)
            if counts["kaartcontrole"] as? Bool == false {
                let total = try XCTUnwrap(counts["totaal"] as? Int)
                let own = try XCTUnwrap(counts["zichtbaarOpNaam"] as? Int)
                XCTAssertEqual(counts["uniek"] as? Int, total)
                XCTAssertTrue(own >= 0 && own <= total)
                let response = try await host.callTool(named: "mcp__TOPdesk__toewijzingen", argumentsJSON: "{}", projectScope: scope)
                let rows = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
                XCTAssertEqual(rows["kaartcontrole"] as? Bool, false)
                XCTAssertEqual((rows["bonnen"] as? [[String:Any]])?.count, min(own, 60))
                XCTAssertEqual(rows["meer"] as? Bool, own > 60)
            } else {
                XCTAssertEqual(counts["kaartcontrole"] as? Bool, true)
            }
        }
        if mode == "TOPdesk+Planon" {
            scope.chatTools = ChatToolSelection(defaultOn: false)
            scope.chatTools[ChatToolSelection.server(servers[2].id)] = true
            let reply = try await host.callTool(named: "mcp__Planon__status", argumentsJSON: "{}", projectScope: scope)
            let status = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
            XCTAssertEqual(status["connected"] as? Bool, true)
            let jobs = try XCTUnwrap(status["jobs"] as? [[String:Any]])
            for job in jobs {
                XCTAssertEqual(try XCTUnwrap(job["modules_afgerond"] as? Int), job["done"] as? Int)
                XCTAssertEqual(try XCTUnwrap(job["modules_totaal"] as? Int), job["total"] as? Int)
            }
        }
        if mode != "catalogus" {
            scope.chatTools = ChatToolSelection(defaultOn: false)
            scope.chatTools[ChatToolSelection.server(servers[3].id)] = true
            let view = try await host.callTool(named: "mcp__Normtijden__view_site", argumentsJSON: "{}", projectScope: scope)
            XCTAssertTrue(view.contains("scherm") && view.contains("bediening"))
        }
    }
    func testNeverReuseProtectedResultInHistory() {
        let messages: [ChatTranscriptMessage] = [
            .init(role: .user, content: "Rapport"),
            .init(role: .tool, content: "vertrouwelijk", toolName: "mcp__Planon__rapport", toolArguments: "interne data"),
            .init(role: .assistant, content: "resultaat", reasoningContent: "berekening"),
            .init(role: .user, content: "Volgende vraag"),
            .init(role: .assistant, content: "Los antwoord")
        ]
        let saved = messages.withoutPlanonResults()
        XCTAssertEqual(saved.map(\.id), messages.map(\.id))
        XCTAssertEqual(saved[0], messages[0])
        XCTAssertNil(saved[1].toolArguments)
        XCTAssertFalse(saved[1].content.contains("vertrouwelijk"))
        XCTAssertFalse(saved[2].content.contains("resultaat"))
        XCTAssertEqual(saved[2].reasoningContent, "")
        XCTAssertEqual(saved.suffix(2), messages.suffix(2))
        // The text intended for the chat screen must not become an example
        // answer to a later request, including after closing and reopening a chat.
        XCTAssertEqual(messages.historyForModel(), Array(messages.suffix(2)))
        XCTAssertEqual(saved.historyForModel(), Array(messages.suffix(2)))
        let next = ChatTranscriptMessage(role: .user, content: "Hoeveel meldingen staan er op mijn naam?")
        let pending = [next] + saved + Array(saved.prefix(3)) + [next]
        XCTAssertEqual(Array(pending).historyForModel(), [next] + Array(messages.suffix(2)) + [next])
        XCTAssertEqual([next].historyForModel(), [next])
        XCTAssertFalse(ChatTranscriptMessage.planonTool("mcp__normtijden__rapport"))
    }

    func testAForkAndAnExportFollowTheChat() {
        var choice = ChatToolSelection(defaultOn: false)
        choice["knowledge"] = true
        // A second server with the same name gets "_2" in its tool names; it is Planon all the same.
        let messages: [ChatTranscriptMessage] = [
            .init(role: .user, content: "Rapport"),
            .init(role: .tool, content: "vertrouwelijk", toolName: "mcp__Planon_2__rapport"),
            .init(role: .assistant, content: "resultaat")
        ]
        var session = ChatSession(id: UUID(), title: "Test", createdAt: Date(), updatedAt: Date(), messages: messages)
        session.chatTools = choice
        XCTAssertEqual(ChatConversationBranch.make(from: session, messages: messages).chatTools, choice)
        let exported = ChatArchiveConversation(session).messages
        XCTAssertEqual(exported.map(\.id), messages.map(\.id))
        XCTAssertFalse(exported.contains { $0.content.contains("vertrouwelijk") || $0.content.contains("resultaat") })
    }

    func testTheTurnBeingAnsweredKeepsItsOwnMessages() {
        let earlier: [ChatTranscriptMessage] = [
            .init(role: .user, content: "Eerder"),
            .init(role: .tool, content: "vertrouwelijk", toolName: "mcp__Planon__rapport")
        ]
        let current: [ChatTranscriptMessage] = [
            .init(role: .user, content: "Nu"),
            .init(role: .tool, content: "vers", toolName: "mcp__Planon__rapport")
        ]
        XCTAssertEqual((earlier + current).historyForModelWithCurrentTurn(), current)
        XCTAssertEqual((earlier + current).historyForModel(), [])
    }

    @MainActor func testAMadeUpToolNameKeepsItsRecoveryHintAndStudioIsOneSwitch() {
        let chat = ChatViewModel(sessionDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let settings = NativSettings()
        XCTAssertTrue(chat.refusal(of: "read", settings: settings) is ChatUnknownToolError)
        XCTAssertTrue(chat.refusal(of: "mcp__update", settings: settings) is ChatUnknownToolError)
        XCTAssertTrue(chat.refusal(of: nil, settings: settings) is ChatUnknownToolError)
        XCTAssertEqual(chat.refusal(of: "chat_work", settings: settings) as? StudioToolFailure, .disabled)
        let payload = ChatToolDispatcher.failurePayload(toolName: "read", error: chat.refusal(of: "read", settings: settings))
        XCTAssertTrue(payload.contains("unknown_tool"))

        var choice = ChatToolSelection(defaultOn: false)
        XCTAssertFalse(chat.selectedForChat("studio_calendar_event", selection: choice))
        choice["studio"] = true
        XCTAssertTrue(chat.selectedForChat("studio_calendar_event", selection: choice))
        XCTAssertFalse(chat.selectedForChat("chat_work", selection: choice))
    }

    func testReportPreservesZeroUnknownAndIdentifier() throws {
        let data = Data(#"{"version":"123","code":"09","name":"Een pand","checked":"nu","state":"Gedeeltelijk","summary":[],"revision":3,"headers":{},"tables":{"Kosten":[["09",null,0,23.05]]}}"#.utf8)
        let report = try JSONDecoder().decode(PlanonClient.Report.self, from: data)
        XCTAssertEqual(report.tables["Kosten"]?.first?.map(\.text), ["09", "Onbekend", "0", "23.05"])
    }

    func testModelChoicesAreOnlyIndexes() throws {
        XCTAssertEqual(try PlanonClient.parseChoice(#"{"selectie":[2,1]}"#), "[2,1]")
        XCTAssertThrowsError(try PlanonClient.parseChoice(#"{"selectie":["verzin maar"]}"#))
        XCTAssertThrowsError(try PlanonClient.parseChoice(#"{"selectie":[-1]}"#))
    }

    func testUntrustedHelperRefused() {
        XCTAssertThrowsError(try PlanonClient(server: MCPServerConfig(name: "Planon", command: "/bin/sh", arguments: ["something"])))
    }
}
