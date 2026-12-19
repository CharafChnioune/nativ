#if DEBUG
import AppKit
import SwiftUI

/// A temporary copy of the production canvas in the existing main window.
/// AppKit events go only to its own input surface, never to the system queue.
@MainActor
enum StudioCanvasQualification {
    private struct Display: View {
        @Bindable var store: StudioStore

        var body: some View {
            VStack(spacing: 0) {
                Text("Agent Studio · Canvasproef · 100 blokken en 150 verbindingen")
                    .font(.headline).padding(10)
                if let team = store.selectedTeam {
                    StudioCanvas(graph: team.graph, selection: $store.selection, zoom: $store.zoom,
                                 statuses: store.current?.steps.mapValues { $0.phase.rawValue } ?? [:],
                                 onEdit: { store.edit($0) }, onAdd: { store.add($0, at: $1) },
                                 onError: { store.message = $0 }, insertionHost: StudioSync.nodeID)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
    }

    private static func graph(size: CGSize) throws -> StudioGraph {
        var graph = StudioGraph()
        for i in 0..<100 {
            let column = i % 10, row = i / 10
            let item = StudioNode(kind: .tool, title: String(format: "Canvasproef %03d", i + 1),
                                  prompt: "Lees de proefwaarde.", x: CGFloat(column) * max(290, size.width / 4),
                                  y: CGFloat(row) * max(160, size.height / 4), tool: "read_file",
                                  target: StudioSync.nodeID, fixture: "Proefwaarde")
            if column > 0 { graph.edges.append(.init(from: graph.nodes[i - 1].id, to: item.id)) }
            if row > 0 && (column < 6 || (column == 6 && row <= 6)) {
                graph.edges.append(.init(from: graph.nodes[i - 10].id, to: item.id))
            }
            graph.nodes.append(item)
        }
        guard try graph.ordered().count == 100, graph.edges.count == 150 else {
            throw StudioProblem("Het proefontwerp heeft niet de verwachte omvang.")
        }
        return graph
    }

    private static func surface(in root: NSView) -> StudioCanvasInput.Surface? {
        if let result = root as? StudioCanvasInput.Surface { return result }
        for child in root.subviews {
            if let result = surface(in: child) { return result }
        }
        return nil
    }

    /// Inspect live AppKit accessibility objects below our temporary host only.
    /// No accessibility permission prompt or VoiceOver configuration is needed.
    private static func buttons(in host: NSView, nodes: [StudioNode]) -> [UUID: any NSAccessibilityProtocol] {
        let titles = Dictionary(uniqueKeysWithValues: nodes.map { ($0.title, $0.id) })
        var found: [UUID: any NSAccessibilityProtocol] = [:]
        var pending = host.accessibilityChildren() ?? []
        var visited = Set<ObjectIdentifier>()
        while let child = pending.popLast(), visited.count < 1500 {
            guard let item = child as? any NSAccessibilityProtocol,
                  visited.insert(ObjectIdentifier(item as AnyObject)).inserted else { continue }
            if item.accessibilityRole() == .button {
                for title in [item.accessibilityLabel(), item.accessibilityTitle()].compactMap({ $0 }) {
                    if let id = titles[title] ?? titles[String(title.dropFirst("Tool ".count))] { found[id] = item }
                }
            }
            pending.append(contentsOf: item.accessibilityChildren() ?? [])
        }
        return found
    }

    private static func exercise(_ surface: StudioCanvasInput.Surface, window: NSWindow,
                                 store: StudioStore, graph: StudioGraph) throws {
        let node = graph.nodes[47]
        let viewport = StudioViewport(center: .zero, size: surface.bounds.size, zoom: 1).fitting(graph.nodes)
        guard abs(viewport.zoom - store.zoom) < 0.002 else { throw StudioProblem("De canvasweergave is nog niet passend.") }
        let rect = StudioViewport.frame(node)
        let point = viewport.screen(CGPoint(x: rect.midX, y: rect.midY))
        func mouse(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
            let location = surface.convert(CGPoint(x: point.x, y: point.y + y), to: nil)
            guard surface.window === window, window.isKeyWindow,
                  let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                      context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw StudioProblem("Het proefcanvas heeft geen actieve muisinvoer.")
            }
            return event
        }
        func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
            guard window.firstResponder === surface,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                      context: nil, characters: text, charactersIgnoringModifiers: text,
                      isARepeat: false, keyCode: code) else {
                throw StudioProblem("Het proefcanvas heeft geen toetsenbordfocus.")
            }
            if flags.contains(.command) {
                guard surface.performKeyEquivalent(with: event) else { throw StudioProblem("De sneltoets werd geweigerd.") }
            } else {
                surface.keyDown(with: event)
            }
        }
        surface.mouseDown(with: try mouse(.leftMouseDown, 0))
        surface.mouseDragged(with: try mouse(.leftMouseDragged, 9))
        surface.mouseUp(with: try mouse(.leftMouseUp, 9))
        guard store.selection == [node.id], let moved = store.selectedTeam?.graph.node(node.id),
              abs(moved.y - node.y - 9 / viewport.zoom) < 0.1 else {
            throw StudioProblem("De muisproef kon de verplaatste kaart niet aantonen.")
        }
        try key("\u{f703}", 124, .shift)
        guard store.selectedTeam?.graph.node(node.id)?.x == node.x + 10 else {
            throw StudioProblem("Het toetsenbord heeft de geselecteerde kaart niet verplaatst.")
        }
        try key("a", 0, .command)
        guard store.selection.count == 100 else { throw StudioProblem("Selecteer alles mist kaarten.") }
        try key("0", 29)
        guard store.zoom == 1 else { throw StudioProblem("De werkelijke grootte is niet toegepast.") }
        store.undo()
        store.undo()
        guard store.selectedTeam?.graph == graph else { throw StudioProblem("Ongedaan maken herstelde het ontwerp niet.") }
    }

    private static func lifecycle(_ store: StudioStore) async throws {
        // Pause before the first fixture dispatch to avoid racing a fast Mac.
        store.start(simulated: true)
        guard let id = store.current?.id, store.jobs[id] != nil else { throw StudioProblem("De proef startte niet.") }
        store.pause(id)
        await store.jobs[id]?.value
        guard store.run(id)?.phase == .paused else { throw StudioProblem("Pauzeren is mislukt.") }
        store.resume(id)
        await store.jobs[id]?.value
        guard let run = store.run(id), run.phase == .done, run.steps.count == 100,
              run.steps.values.allSatisfy({ $0.phase == .done && !$0.dispatched && $0.output == "Proefwaarde" }) else {
            throw StudioProblem("Hervatten heeft niet alle 100 simulatiestappen afgerond.")
        }
        store.start(simulated: true)
        guard let stop = store.current?.id, stop != id else { throw StudioProblem("Geen tweede proef gestart.") }
        store.pause(stop, stop: true)
        await store.jobs[stop]?.value
        guard store.run(stop)?.phase == .cancelled, store.run(stop)?.steps.isEmpty == true else {
            throw StudioProblem("Stoppen heeft de tweede proef niet tegengehouden.")
        }
    }

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard CommandLine.arguments.contains("--amsi-studio-canvas"), let chat = store.chat,
              let window = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let container = window.contentView, window.attachedSheet == nil else {
            throw StudioProblem("De canvasproef heeft het hoofdvenster en de chat nodig.")
        }
        try await StudioQualification.foreground(window)
        let originalResponder = window.firstResponder
        let draft = chat.composerText
        let session = chat.currentSessionID
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let local = StudioStore(url: directory.appendingPathComponent("studio.json"))
        defer { try? FileManager.default.removeItem(at: directory) }
        let graph = try graph(size: container.bounds.size)
        let team = StudioTeam(title: "Canvasproef", input: "Lees de proefwaarde.", graph: graph, learning: .off)
        local.library.teams = [team]
        local.selected = team.id
        var results = ["graph": "100/150", "voiceOver": "not tested", "input": "local AppKit events",
                       "pauseAndStopPhase": "queued", "draftInitiallyEmpty": String(draft.isEmpty)]
        let file = folder.appendingPathComponent("canvas-evidence.json")
        let host = NSHostingView(rootView: Display(store: local))
        host.sizingOptions = []
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host, positioned: .above, relativeTo: nil)
        defer {
            host.removeFromSuperview()
            if window.firstResponder == nil || window.firstResponder === window || window.firstResponder is StudioCanvasInput.Surface {
                window.makeFirstResponder(originalResponder)
            }
            results["draftUnchanged"] = String(chat.composerText == draft && chat.currentSessionID == session)
            try? JSONEncoder().encode(results).write(to: file, options: .atomic)
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        guard let input = surface(in: host), input.window === window, !input.visibleRect.isEmpty,
              window.occlusionState.contains(.visible), input.input != nil else {
            throw StudioProblem("Het canvas heeft geen zichtbaar invoervlak.")
        }
        results["points"] = "\(Int(input.bounds.width)) × \(Int(input.bounds.height))"
        results["scale"] = String(Double(window.backingScaleFactor))
        results["zoom"] = String(local.zoom)
        let compact = buttons(in: host, nodes: graph.nodes)
        results["overviewButtons"] = String(compact.count)
        try exercise(input, window: window, store: local, graph: graph)
        results["dragKeyboardUndo"] = "passed"
        try await Task.sleep(for: .milliseconds(300))
        let detail = buttons(in: host, nodes: graph.nodes)
        results["detailButtons"] = String(detail.count)
        if let (id, button) = detail.first {
            let accepted = button.accessibilityPerformPress()
            try await Task.sleep(for: .milliseconds(200))
            results["accessibilityPress"] = String(accepted && local.selection == [id])
        }
        try await lifecycle(local)
        results["simulation"] = "100/100"
        guard chat.composerText == draft, chat.currentSessionID == session else {
            throw StudioProblem("Het chatconcept of de sessie veranderde tijdens de proef.")
        }
        guard compact.count == 100, results["accessibilityPress"] == "true" else {
            throw StudioProblem("Controleer de toegankelijkheidsstructuur. Overzicht \(compact.count)/100, detail \(detail.count), selectie \(results["accessibilityPress"] ?? "onbekend").")
        }
        return "100 blokken en 150 verbindingen · muis, toetsenbord, toegankelijkheidsactie en simulatie gecontroleerd. VoiceOver niet getest."
    }
}
#endif
