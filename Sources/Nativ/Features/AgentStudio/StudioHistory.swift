import SwiftUI

struct StudioHistory: View {
    @Bindable var store: StudioStore
    let team: StudioTeam

    var body: some View {
        if let run = store.current {
            HStack(spacing: 0) {
                List(store.runs, selection: $store.focusRun) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.quick ? "Korte proef" : item.simulated ? "Test" : item.phase.rawValue).font(.headline)
                        Text(item.slot ?? item.created, format: .dateTime.day().month().hour().minute())
                        Text(item.input).lineLimit(1).foregroundStyle(.secondary)
                    }.padding(.vertical, 4).tag(item.id)
                }.frame(width: 174)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        controls(run)
                        if let budget = run.budget {
                            Text(budget.summary).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        if !run.simulated { StudioFilesView(store: store, run: run) }
                        if let steering = store.steering, steering.runID == run.id {
                            HStack {
                                Menu(steering.timing.rawValue) {
                                    ForEach(StudioTiming.allCases, id: \.self) { timing in
                                        Button(timing.rawValue) {
                                            store.revertSteering()
                                            if store.steering == nil, let updated = store.run(run.id) {
                                                store.steer(steering.instruction, value: updated, timing: timing)
                                            }
                                        }
                                    }
                                }.fixedSize()
                                Text(steering.instruction)
                                Spacer()
                                Button("Herstel") { store.revertSteering() }
                            }
                        }
                        Text(run.input).textSelection(.enabled)
                        if !run.detail.isEmpty { Text(run.detail).foregroundStyle(.orange).textSelection(.enabled) }
                        if !run.plan.isEmpty { DisclosureGroup("Plan van de manager") { Text(run.plan).textSelection(.enabled) } }
                        ForEach(run.graph.nodes) { node in
                            if run.single == nil || run.single == node.id {
                                step(run, node, run.steps[node.id] ?? StudioStep())
                            }
                        }
                        if let model = store.model, run.graph.nodes.contains(where: { $0.tool == "generate_video" }) {
                            StudioMontage(run: run, model: model, store: store)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(20)
                }.id(run.id)
            }
        } else {
            ContentUnavailableView("Nog geen opdrachten", systemImage: "play.circle",
                                   description: Text("Vul je opdracht in bij Ontwerp en kies Test of Start."))
        }
    }

    private func controls(_ run: StudioRun) -> some View {
        HStack {
            if run.phase == .running { ProgressView().controlSize(.small) }
            Text(run.phase.rawValue).font(.title2.bold())
            if run.simulated {
                Label(run.quick ? "Korte proef" : "Simulatie", systemImage: "testtube.2")
                    .help(run.quick ? "Maximaal 512 tokens per modelantwoord. Tools gebruiken voorbeeldgegevens." : "Tools gebruiken voorbeeldgegevens.")
            }
            Spacer()
            if run.host != StudioSync.nodeID { Text(StudioSync.hostNames[run.host] ?? "Andere Mac") }
            else if !run.finished {
                if run.phase == .running { Button("Pauzeer") { store.pause(run.id) } }
                else if run.phase == .paused, run.budget?.canExtend == true {
                    Button("Verhoog eenmalig met 50% en hervat") { store.extendBudget(run.id) }
                } else if run.phase != .uncertain, run.budget?.stopped == nil || run.budget?.stopped == .repeated {
                    Button(run.phase == .failed ? "Probeer opnieuw" : "Hervat") { store.resume(run.id) }
                }
                Button("Stop", role: .destructive) { store.pause(run.id, stop: true) }
            }
        }
    }

    private func step(_ run: StudioRun, _ node: StudioNode, _ step: StudioStep) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(node.title, systemImage: node.kind.symbol).font(.headline)
                    Spacer()
                    Text(step.phase.rawValue).foregroundStyle(step.phase == .done ? Color.green : .secondary)
                }
                Text([step.host, step.model, node.tool].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary).font(.caption).textSelection(.enabled)
                if !step.input.isEmpty {
                    DisclosureGroup(step.memory.count == 1 ? "Invoer · 1 herinnering" : "Invoer · \(step.memory.count) herinneringen") {
                        Text(step.input).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !step.detail.isEmpty { Text(step.detail).textSelection(.enabled) }
                if let compute = step.compute, !step.model.isEmpty {
                    Text("Modelroute · " + compute).font(.caption).foregroundStyle(.secondary)
                }
                if let version = step.version { Text("Toolversie · " + version).font(.caption).textSelection(.enabled) }
                ForEach(step.evidence ?? [], id: \.self) { item in
                    Label(item, systemImage: "checkmark.seal").font(.caption).textSelection(.enabled)
                }
                if let args = step.arguments {
                    Text(args).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    if step.phase == .waiting && run.host == StudioSync.nodeID && run.phase != .cancelled {
                        StudioDecision(store: store, run: run, node: node)
                    }
                }
                if step.phase == .waiting && node.kind == .tool && run.host == StudioSync.nodeID,
                   node.target != run.host, let name = StudioSync.hostNames[node.target] {
                    Button("Draag over aan \(name)") { store.transfer(run.id, node: node) }
                        .disabled(run.phase != .waiting && run.phase != .paused)
                }
                if step.phase == .uncertain && run.host == StudioSync.nodeID && !run.finished {
                    Text("Controleer op de doel-Mac of de actie heeft plaatsgevonden. Amsi herhaalt de actie niet automatisch.")
                    Button("Ik heb de uitvoering bevestigd") {
                        store.update(run.id) { value in
                            value.steps[node.id]?.phase = .done
                            value.steps[node.id]?.output = "Handmatig bevestigd."
                            value.phase = .paused
                        }
                    }
                    Button("Sluit af zonder herhaling") { store.update(run.id) { $0.phase = .cancelled } }
                }
                if !step.output.isEmpty {
                    Text(step.output).textSelection(.enabled)
                    if !run.simulated {
                        Button("Onthoud voor dit team") {
                            store.library.memory.append(StudioMemory(team: team.id, project: team.project, run: run.id,
                                                                    agent: node.id, scope: .team, text: step.output,
                                                                    source: "\(node.title) · \(run.id)"))
                            store.save()
                            store.panel = "Geheugen"
                        }.buttonStyle(.link)
                    }
                }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct StudioDecision: View {
    let store: StudioStore
    let run: StudioRun
    let node: StudioNode

    var body: some View {
        HStack {
            Button("Weiger", role: .destructive) { store.pause(run.id, stop: true) }
            Button("Sta één keer toe") { store.approve(run.id, nodeID: node.id) }
                .buttonStyle(.borderedProminent).disabled(run.phase == .running)
        }
    }
}

struct StudioChatBar: View {
    let store: StudioStore
    @ObservedObject var chat: ChatViewModel

    var body: some View {
        if let session = chat.currentSessionID, let team = store.selectedTeam, store.teamChats[team.id] == session {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Label(team.title, systemImage: "person.3.sequence").font(.callout.bold())
                    if let run = store.current { Text(run.phase.rawValue).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Bewerk team") { chat.openStudio?() }
                    Button("Koppel los") { store.teamChats[team.id] = nil; store.saveChatLinks() }
                }
                if let value = store.current, value.host == StudioSync.nodeID, !value.finished,
                   let node = value.graph.nodes.first(where: { value.steps[$0.id]?.phase == .waiting && value.steps[$0.id]?.arguments != nil }),
                   let step = value.steps[node.id] {
                    Text("\(node.title) · \(step.detail)").bold()
                    ScrollView { Text(step.arguments ?? "").textSelection(.enabled) }.frame(maxHeight: 92)
                    StudioDecision(store: store, run: value, node: node)
                } else {
                    Text("Begin met /team om je team te sturen.").font(.caption).foregroundStyle(.secondary)
                }
                if let value = store.current, value.chat == session || value.deliveryHost == StudioSync.nodeID {
                    let files = (store.library.files ?? []).filter { $0.belongs(to: value) && $0.final }
                    if !files.isEmpty {
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(files) { file in
                                    StudioChatFileButton(store: store, file: file)
                                }
                            }
                        }
                    }
                }
                if let proposal = store.proposal {
                    Text(proposal.reason).lineLimit(2)
                    Button("Bekijk voorstel op het canvas") { chat.openStudio?() }
                }
                if !store.message.isEmpty { Text(store.message).foregroundStyle(.orange) }
            }.padding(8)
        }
    }
}

/// Open documents only with a known system viewer. Other formats are
/// revealed in Finder, never executed based on a generated file name.
struct StudioChatFileButton: View {
    let store: StudioStore
    let file: StudioFile
    @State private var opening = false
    @State private var problem: String?

    static func viewer(for name: String) -> URL? {
        switch (name as NSString).pathExtension.lowercased() {
        case "md", "txt", "json", "csv", "swift":
            URL(filePath: "/System/Applications/TextEdit.app")
        case "pdf", "png", "jpg", "jpeg":
            URL(filePath: "/System/Applications/Preview.app")
        case "mp4", "wav", "m4a", "mov":
            URL(filePath: "/System/Applications/QuickTime Player.app")
        default: nil
        }
    }

    @discardableResult
    func open(reveal: Bool = false) async throws -> URL {
        let url = try await store.localFile(file)
        if !reveal, let app = Self.viewer(for: file.name) {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app,
                                                  configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        return url
    }

    private func show(reveal: Bool = false) {
        guard !opening else { return }
        opening = true
        problem = nil
        Task {
            defer { opening = false }
            do { try await open(reveal: reveal) }
            catch { problem = error.localizedDescription }
        }
    }

    var body: some View {
        VStack(alignment: .leading) {
            Button(file.name, systemImage: opening ? "clock" : "doc") { show() }
                .disabled(opening)
                .help(Self.viewer(for: file.name) == nil ? "Toon in Finder" : "Controleer en open het bestand")
                .contextMenu { Button("Toon in Finder") { show(reveal: true) } }
            if let problem { Text(problem).font(.caption).foregroundStyle(.orange) }
        }
    }
}

struct StudioMessageFiles: View {
    let id: UUID
    let store: StudioStore
    var body: some View {
        if let value = store.run(id), !value.simulated, value.phase == .done {
            let files = (store.library.files ?? []).filter { $0.belongs(to: value) && $0.final && $0.destination == StudioSync.nodeID }
            if !files.isEmpty {
                ScrollView(.horizontal) {
                    HStack { ForEach(files) { file in StudioChatFileButton(store: store, file: file) } }
                }
            }
        }
    }
}

extension StudioStore {
    func saveChatLinks() {
        guard self === StudioStore.shared else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(teamChats), forKey: "studio.chats")
    }

    func routeChat(_ viewModel: ChatViewModel) -> Bool {
        let prompt = viewModel.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = prompt.lowercased()
        let linked = selected.flatMap { teamChats[$0] }.map { $0 == viewModel.currentSessionID } ?? false
        let explicit = lower.hasPrefix("/team ") || lower.hasPrefix("agent studio ")
        let creating = lower.hasPrefix("maak een team ") || lower.hasPrefix("ontwerp een team ")
        let editing = linked && ["noem de ", "hernoem ", "laat ook de air ", "test nu en voortaan ", "laat de air vanaf "]
            .contains(where: lower.hasPrefix)
        guard explicit || creating || editing else { return false }
        guard let session = viewModel.currentSessionID,
              viewModel.pendingImageAttachments.isEmpty, viewModel.pendingPastedTexts.isEmpty,
              viewModel.appendStudioMessage(prompt, to: session, user: true) else {
            message = "Wacht tot de chat vrij is en stuur de teamopdracht zonder bijlagen."
            viewModel.openStudio?()
            return true
        }
        chat = viewModel
        viewModel.draft = ""
        if creating { select(nil) }
        let text = explicit ? String(prompt.dropFirst(lower.hasPrefix("/team ") ? 6 : 13)) : prompt
        if let team = selectedTeam { teamChats[team.id] = session; saveChatLinks() }
        chatRequest(text)
        if creating || selectedTeam == nil { viewModel.openStudio?() }
        return true
    }
}
