import AppKit
import SwiftUI
import XCTest

/// Native layout smoke tests. No window, remote model, scheduler or paired Mac is needed.
@MainActor
final class StudioNativeTests: XCTestCase {
    func testDutchStudioTemplatesAndTabsPreserveTheChatDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chat = ChatViewModel(
            projectStore: ChatProjectStore(storageURL: root.appendingPathComponent("Projects.json")),
            sessionDirectory: root.appendingPathComponent("Chat")
        )
        for _ in 0..<200 where chat.isLoadingSessions { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(chat.isLoadingSessions)
        let session = try XCTUnwrap(chat.currentSessionID)
        let draft = "Concept uit de chat\nBewaar ook de tweede regel."
        chat.draft = draft
        let store = StudioStore(url: root.appendingPathComponent("Studio/teams.json"))
        let hostID = testHostID()
        let templates = try StudioTemplate.allCases.map { template in
            var team = template.make(host: hostID)
            if !team.graph.nodes.isEmpty { try team.publish("Testversie") }
            return team
        }
        store.library = StudioLibrary(teams: templates)
        store.syncStatus = "Deze Mac"
        try render(store, chat: chat, size: CGSize(width: 720, height: 560), dark: false)

        let panels = ["Ontwerp", "Team", "Uitvoering", "Geheugen", "Leren", "Planning", "Versies"]
        for (index, team) in templates.enumerated() {
            if let version = team.active {
                var run = StudioRun(team: team.id, version: version, input: "Voorbeeldopdracht",
                                    host: hostID, chat: session, simulated: true)
                run.phase = .done
                for node in version.graph.nodes {
                    run.steps[node.id] = StudioStep(phase: .done, input: "Invoer", output: "Resultaat")
                }
                store.library.runs.append(run)
                store.library.memory.append(StudioMemory(team: team.id, project: team.project, scope: .team,
                                                         text: "Controleer iedere bron.", source: "Voorbeeld"))
            }
            store.selection = Set(team.graph.nodes.filter { $0.kind == .agent }.prefix(1).map(\.id))
            for (position, panel) in panels.enumerated() {
                let compact = (position + index).isMultiple(of: 2)
                let size = compact ? CGSize(width: 720, height: 560) : CGSize(width: 920, height: 640)
                store.selected = team.id
                store.panel = panel
                store.zoom = 0.9
                try render(store, chat: chat, size: size, dark: compact)
                XCTAssertEqual(chat.currentSessionID, session)
                XCTAssertEqual(chat.draft, draft, "\(team.title) · \(panel)")
                XCTAssertEqual(store.library.teams[index], team)
            }
        }
        XCTAssertTrue(store.jobs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.url.path))
    }

    /// The app normally creates and stores a Mac ID when its first canvas appears.
    /// Seed the ID in the process-only argument domain while initializing it.
    private func testHostID() -> String {
        let defaults = UserDefaults.standard
        let original = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(original, forName: UserDefaults.argumentDomain) }
        var arguments = original
        arguments["amsi.studio.node"] = UUID().uuidString
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
        return StudioSync.nodeID
    }

    private func render(_ store: StudioStore, chat: ChatViewModel, size: CGSize, dark: Bool) throws {
        try autoreleasepool {
            let team = store.selectedTeam
            let label = "\(team?.title ?? "Bibliotheek") · \(store.panel) · \(Int(size.width))"
            let controller = NSHostingController(rootView: AgentStudioView(store: store, chat: chat, back: {})
                .environment(\.locale, Locale(identifier: "nl_NL"))
                .environment(\.colorScheme, dark ? .dark : .light))
            let host = controller.view
            // Do not let the view's onDisappear save the simulated team's zoom or selection.
            defer {
                store.selected = nil
                withExtendedLifetime(host) {}
            }
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(host.window, label)
            // fittingSize uses the unconstrained height of ScrollView content.
            // Instead propose the same viewport as the control panel.
            let layout = controller.sizeThatFits(in: size)
            XCTAssertLessThanOrEqual(layout.width, size.width + 1, label)
            XCTAssertLessThanOrEqual(layout.height, size.height + 1, label)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds), label)
            host.cacheDisplay(in: host.bounds, to: bitmap)
            XCTAssertGreaterThanOrEqual(bitmap.pixelsWide, Int(size.width), label)
            XCTAssertGreaterThanOrEqual(bitmap.pixelsHigh, Int(size.height), label)

            if team != nil, store.panel == "Ontwerp" {
                let surface = try XCTUnwrap(findCanvas(host), label)
                let frame = surface.convert(surface.bounds, to: host)
                XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(frame), label)
                XCTAssertGreaterThanOrEqual(frame.width, 320, label)
                XCTAssertGreaterThanOrEqual(frame.height, 180, label)
            } else {
                XCTAssertNil(findCanvas(host), label)
            }
        }
    }

    private func findCanvas(_ view: NSView) -> StudioCanvasInput.Surface? {
        if let surface = view as? StudioCanvasInput.Surface { return surface }
        for child in view.subviews {
            if let surface = findCanvas(child) { return surface }
        }
        return nil
    }
}
