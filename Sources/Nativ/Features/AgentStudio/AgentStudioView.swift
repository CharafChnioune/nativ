import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AgentStudioView: View {
    @Bindable var store: StudioStore
    let chat: ChatViewModel
    let back: () -> Void
    @State private var remove = false
    private let tabs = ["Ontwerp", "Team", "Uitvoering", "Geheugen", "Leren", "Planning", "Versies"]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if !store.message.isEmpty {
                notice(store.message, icon: "exclamationmark.triangle") { store.message = "" }
            }
            if let team = store.selectedTeam {
                if team.conflict != nil {
                    HStack {
                        Label("Verschillende wijzigingen op je Macs", systemImage: "arrow.triangle.branch")
                        Spacer()
                        Button("Vergelijk versies") { store.panel = "Versies" }
                    }.padding(10).background(Color.orange.opacity(0.1))
                }
                tabBar
                Divider()
                switch store.panel {
                case "Team": StudioRoster(store: store, team: team)
                case "Uitvoering": StudioHistory(store: store, team: team)
                case "Geheugen": StudioKnowledge(store: store, team: team)
                case "Leren": StudioLearningView(store: store, team: team)
                case "Planning": StudioScheduleView(store: store, team: team)
                case "Versies": StudioVersions(store: store, team: team)
                default: design(team)
                }
                Divider()
                promptBar
            } else {
                library
            }
        }
        .padding(.top, 44)
        .task {
            store.chat = chat
            await store.refreshModels()
        }
        .onDisappear { store.rememberView() }
        .confirmationDialog("Team archiveren en planning stoppen?", isPresented: $remove) {
            Button("Archiveer", role: .destructive) {
                store.change { $0.archived = true; $0.schedule.enabled = false }
                store.select(nil)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { back() } label: { Label("Chat", systemImage: "chevron.left") }
                .buttonStyle(.borderless)
            Divider().frame(height: 17)
            Button("Agent Studio") { store.select(nil) }.buttonStyle(.plain).font(.headline)
            if let team = store.selectedTeam {
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).font(.caption)
                Menu {
                    ForEach(store.library.teams.filter { !$0.archived }) { value in
                        Button(value.title) { store.select(value.id) }
                    }
                    Divider()
                    Button("Nieuw team…") { store.select(nil) }
                    Menu("Vastgoed & inkoop") {
                        ForEach(StudioTemplate.property, id: \.self) { template in
                            Button { create(template) } label: { Label(template.rawValue, systemImage: template.icon) }
                        }
                    }
                    Button("Exporteer ontwerp…") { store.exportTeam(team) }
                    Button("Archiveer team…", role: .destructive) { remove = true }
                } label: {
                    Text(team.title.isEmpty ? "Naamloos team" : team.title).fontWeight(.medium).lineLimit(1)
                }.menuStyle(.borderlessButton).frame(minWidth: 64, idealWidth: 145, maxWidth: 210, alignment: .leading)
            }
            Spacer()
            if let team = store.selectedTeam {
                if store.panel == "Ontwerp" {
                    Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                        .keyboardShortcut("z").disabled(store.undoStack.isEmpty).help("Ongedaan maken")
                    Button { store.undo(redo: true) } label: { Image(systemName: "arrow.uturn.forward") }
                        .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(store.redoStack.isEmpty).help("Opnieuw")
                }
                Button(team.active?.graph == team.graph ? "Actief" : "Publiceer") { store.publish() }
                    .disabled(team.active?.graph == team.graph || store.proposal != nil)
                    .help("Gebruik deze versie voor geplande taken")
                Menu {
                    Button("Korte proef · maximaal 512 tokens per antwoord") { store.start(simulated: true, quick: true) }
                    Button("Volledige simulatie met modelinstellingen") { store.start(simulated: true) }
                } label: {
                    Label("Test", systemImage: "testtube.2")
                } primaryAction: {
                    store.start(simulated: true, quick: true)
                }
                .fixedSize().disabled(store.proposal != nil)
                .help("Korte proef met voorbeeldantwoorden. Open het menu voor een volledige simulatie.")
                Button { store.start(simulated: false) } label: { Label("Start", systemImage: "play.fill") }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(store.proposal != nil)
            } else {
                Button("Importeer…") { store.importTeam() }
            }
        }.padding(.horizontal, 18).frame(height: 48)
    }

    private var tabBar: some View {
        HStack(spacing: 16) {
            ForEach(tabs, id: \.self) { tab in
                Button {
                    store.panel = tab
                } label: {
                    Text(tab).font(.callout.weight(store.panel == tab ? .semibold : .regular))
                        .foregroundStyle(store.panel == tab ? Color.primary : .secondary)
                        .padding(.vertical, 11)
                        .overlay(alignment: .bottom) {
                            if store.panel == tab { Capsule().fill(Color.accentColor).frame(height: 2) }
                        }
                }.buttonStyle(.plain)
            }
            Spacer()
            if store.panel == "Ontwerp" {
                Button { store.inspector.toggle() } label: { Image(systemName: "sidebar.right") }
                    .buttonStyle(.borderless).help("Instellingen tonen of verbergen")
            }
        }.padding(.horizontal, 20)
    }

    private var library: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Bouw een team").font(.largeTitle.bold())
                    Spacer()
                    Label(store.syncStatus, systemImage: "laptopcomputer").foregroundStyle(.secondary).lineLimit(1)
                }
                promptBar.clipShape(RoundedRectangle(cornerRadius: 14))
                let teams = store.library.teams.filter { !$0.archived }
                if !teams.isEmpty {
                    Text("Mijn teams").font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 12)], spacing: 12) {
                        ForEach(teams) { team in
                            let count = team.graph.nodes.count
                            let detail = count == 1 ? "1 blok" : "\(count) blokken"
                            card(team.title, detail: team.pendingReview != nil ? "Verbetering beoordelen" : "\(detail) · \(team.graph.mode.rawValue)",
                                 icon: "person.3.sequence", color: .accentColor) { store.select(team.id) }
                        }
                    }
                }
                Text("Begin met een sjabloon").font(.headline)
                templateGrid(StudioTemplate.general, colors: [.secondary, .blue, .teal, .indigo, .brown, .purple, .orange, .green])
                VStack(alignment: .leading, spacing: 6) {
                    Text("Vastgoed & inkoop").font(.headline)
                    Text("Amsterdam · Werk vanuit een projectchat met een vrijgegeven dossier. Openbare bronnen worden automatisch geraadpleegd. Je beoordeelt het lezen van de map en het opslaan van elk concept.")
                    Text("Houd beschermde normteksten en vertrouwelijke gegevens zonder toestemming buiten de projectmap.")
                }
                .font(.callout).foregroundStyle(.secondary)
                templateGrid(StudioTemplate.property, colors: [.indigo, .teal, .blue, .purple])
                let archived = store.library.teams.filter(\.archived)
                if !archived.isEmpty {
                    DisclosureGroup("Archief") {
                        ForEach(archived) { team in
                            Button("Herstel \(team.title)") {
                                store.select(team.id)
                                store.change { $0.archived = false }
                            }
                        }
                    }
                }
            }.frame(maxWidth: 1000, alignment: .leading).padding(32).frame(maxWidth: .infinity)
        }
    }

    private func create(_ template: StudioTemplate) {
        let enabled = store.model?.clientSettings
        let web = enabled?.isToolEnabled("web_search") == true && enabled?.isToolEnabled("web_read") == true
        store.create(template.makeForStudio(host: StudioSync.nodeID, configuredForWeb: web))
    }

    private func templateGrid(_ templates: [StudioTemplate], colors: [Color]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 208), spacing: 12)], spacing: 12) {
            ForEach(Array(templates.enumerated()), id: \.element) { index, template in
                card(template.rawValue, detail: template.description, icon: template.icon,
                     color: colors[index % colors.count]) { create(template) }
            }
        }
    }

    private func card(_ title: String, detail: String, icon: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon).font(.title2).foregroundStyle(color).frame(height: 26)
                Text(title).font(.headline).lineLimit(1)
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
            }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(color.opacity(0.055), in: .rect(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(color.opacity(0.2)))
                .contentShape(.rect)
        }.buttonStyle(.plain)
    }

    @ViewBuilder private func design(_ team: StudioTeam) -> some View {
        if let proposal = store.proposal, proposal.teamID == team.id {
            HStack {
                VStack(alignment: .leading) {
                    if proposal.testedRevision != nil {
                        Text("Geteste verbetering").bold()
                    } else {
                        Text("Blokken in voorstel · \(team.graph.nodes.count) → \(proposal.graph.nodes.count)").bold()
                    }
                    Text(proposal.reason).lineLimit(3).textSelection(.enabled)
                }
                Spacer()
                Button("Afwijzen") { store.dismissProposal() }
                Button("Toepassen") { store.applyProposal() }.buttonStyle(.borderedProminent)
            }.padding(12).background(Color.accentColor.opacity(0.09))
        }
        HStack(spacing: 0) {
            StudioCanvas(graph: store.proposal?.graph ?? team.graph, selection: $store.selection, zoom: $store.zoom,
                         statuses: store.current?.steps.mapValues { $0.phase.rawValue } ?? [:],
                         onEdit: { graph in
                             if let p = store.proposal {
                                 store.proposal = StudioProposal(teamID: p.teamID, original: p.original, graph: graph, reason: p.reason)
                             } else { store.edit(graph) }
                         }, onAdd: { kind, point in
                             if let p = store.proposal {
                                 var next = p.graph
                                 let node = StudioNode(kind: kind, title: kind.title, x: point.x, y: point.y, target: StudioSync.nodeID)
                                 next.nodes.append(node)
                                 store.proposal = StudioProposal(teamID: p.teamID, original: p.original, graph: next, reason: p.reason)
                                 store.selection = [node.id]
                             } else { store.add(kind, at: point) }
                         }, onError: { store.message = $0 }, insertionHost: StudioSync.nodeID)
                .id(team.id)
            if store.inspector {
                Divider()
                StudioInspector(store: store, team: team).frame(width: 266)
            }
        }
    }

    private var promptBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "wand.and.stars").foregroundStyle(Color.accentColor)
            TextField(store.selectedTeam == nil ? "Beschrijf je team en wat het moet doen…" : "Pas je team aan of stuur de opdracht bij…",
                      text: $store.prompt, axis: .vertical)
                .lineLimit(1...4).textFieldStyle(.plain)
                .onSubmit { store.chatRequest(store.prompt) }
            if store.preparing { ProgressView().controlSize(.small) }
            Button {
                let text = store.prompt
                store.prompt = ""
                store.chatRequest(text)
            } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                .buttonStyle(.borderless).disabled(store.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.preparing)
                .help("Verstuur naar Agent Studio")
        }.padding(16).background(.quaternary.opacity(0.45))
    }

    private func notice(_ text: String, icon: String, dismiss: @escaping () -> Void) -> some View {
        HStack {
            Label(text, systemImage: icon).textSelection(.enabled)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain)
        }.padding(12).background(Color.orange.opacity(0.09))
    }
}

extension StudioStore {
    func exportTeam(_ team: StudioTeam) {
        let picker = NSSavePanel()
        picker.nameFieldStringValue = team.title + ".json"
        picker.allowedContentTypes = [.json]
        picker.message = "Bevat instructies, testgegevens en het ontwerp. Controleer zelf ingevoerde tekst op privégegevens."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do { try JSONEncoder().encode(team.archive).write(to: url, options: .atomic) }
        catch { report(error) }
    }

    func importTeam() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.json]
        guard picker.runModal() == .OK, let url = picker.url else { return }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 8_388_608 else { throw StudioProblem("Het ontwerp is groter dan 8 MB.") }
            let archive = try JSONDecoder().decode(StudioTeam.Archive.self, from: data)
            create(try StudioTeam.importing(archive))
        } catch { report(error) }
    }
}
