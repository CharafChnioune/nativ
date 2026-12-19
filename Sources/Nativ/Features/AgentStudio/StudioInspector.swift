import SwiftUI

struct StudioInspector: View {
    @Bindable var store: StudioStore
    let team: StudioTeam
    @State private var calendars: [(id: String, title: String)] = []

    private var graph: StudioGraph { store.proposal?.graph ?? team.graph }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let id = store.activeSelection, let node = graph.node(id) {
                    HStack {
                        Label(node.kind.title, systemImage: node.kind.symbol).font(.headline)
                        Spacer()
                        Button("Team") { store.selection = [] }.buttonStyle(.link)
                    }
                    TextField("Naam", text: field(node, \.title))
                    Text(node.kind == .condition ? "Ja/nee-vraag" : "Instructie").font(.subheadline.bold())
                    TextField("Wat moet deze stap doen?", text: field(node, \.prompt), axis: .vertical)
                        .lineLimit(4...12)
                    Picker("Model", selection: field(node, \.model)) {
                        Text("Amsi-standaard").tag("")
                        ForEach(store.models, id: \.self) { Text($0).tag($0) }
                        if !node.model.isEmpty && !store.models.contains(node.model) {
                            Text("Ontbreekt · \(node.model)").tag(node.model)
                        }
                    }
                    Toggle("Geheugen gebruiken", isOn: field(node, \.readsMemory))
                    if node.kind == .tool { tool(node) }
                    if store.proposal == nil {
                        Divider()
                        Picker("Toegang", selection: Binding(
                            get: { team.policy.agents[id] ?? .automatic },
                            set: { value in store.change { $0.policy.agents[id] = value } }
                        )) {
                            ForEach(StudioAccess.allCases, id: \.self) {
                                Text($0 == .automatic ? "Teamregels" : $0.rawValue).tag($0)
                            }
                        }
                        Button("Test dit blok") { store.start(simulated: true, single: id) }
                        Button("Verwijder blok", role: .destructive) {
                            var next = team.graph
                            next.nodes.removeAll { $0.id == id }
                            next.edges.removeAll { $0.from == id || $0.to == id }
                            store.edit(next)
                        }.buttonStyle(.link)
                    }
                } else {
                    Text("Teaminstellingen").font(.headline)
                    TextField("Naam", text: store.teamField(\.title, team))
                    TextField("Project voor gedeelde kennis", text: Binding(get: { team.project }, set: { name in
                        store.change {
                            if $0.project != name { $0.projectKey = UUID() }
                            $0.project = name
                        }
                    }))
                    Menu("Koppel projectkennis") {
                        ForEach(store.library.teams.filter { !$0.archived && !$0.project.isEmpty && $0.id != team.id }) { source in
                            Button("\(source.project) · \(source.title) · \(String((source.projectKey ?? source.id).uuidString.prefix(6)))") {
                                store.change { $0.project = source.project; $0.projectKey = source.projectKey ?? source.id }
                            }
                        }
                        Button("Ontkoppel") { store.change { $0.projectKey = UUID(); $0.project = "" } }
                    }
                    DisclosureGroup("Gedeelde tools") { StudioToolCatalogView() }
                    Picker("Manager", selection: Binding(get: { graph.mode }, set: { mode in
                        var next = graph
                        next.mode = mode
                        store.edit(next)
                    })) {
                        ForEach(StudioMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.disabled(store.proposal != nil)
                    Picker("Teamrechten", selection: store.teamField(\.policy.team, team)) {
                        ForEach(StudioAccess.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Text("Een tool vraagt standaard toestemming. De strengste regel geldt op deze Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text("Opdracht voor het team").font(.subheadline.bold())
                TextField("Geef een opdracht of plak je brontekst…", text: store.teamField(\.input, team), axis: .vertical)
                    .lineLimit(3...10)
                Text("Bij een test krijgen tools voorbeeldantwoorden. Het taalmodel verwerkt de opdracht lokaal.")
                    .foregroundStyle(.secondary).font(.caption)
                if let issue = problem {
                    Button { store.report(issue) } label: {
                        Label(issue.message, systemImage: "exclamationmark.triangle")
                            .fixedSize(horizontal: false, vertical: true)
                    }.buttonStyle(.link)
                }
            }.textFieldStyle(.roundedBorder).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var problem: StudioProblem? {
        do { _ = try graph.ordered(); return nil } catch { return error as? StudioProblem }
    }

    @ViewBuilder private func tool(_ node: StudioNode) -> some View {
        let names = store.definitions.map(\.function.name)
        Picker("Tool", selection: field(node, \.tool)) {
            Text("Kies…").tag("")
            ForEach(names, id: \.self) { name in
                Text(name == PublicSourceTool.name ? PublicSourceTool.title : name).tag(name)
            }
            if !node.tool.isEmpty && !names.contains(node.tool) { Text(node.tool).tag(node.tool) }
        }
        if !node.tool.isEmpty && !names.contains(node.tool) {
            if let model = store.model, !model.settings.isToolEnabled(node.tool),
               ChatToolRegistry.definitions(canEditImage: false).contains(where: { $0.function.name == node.tool }) {
                Label("Uitgeschakeld in Amsi", systemImage: "pause.circle")
                    .foregroundStyle(.secondary).font(.caption)
                if store.proposal == nil {
                    Button("Schakel \(node.tool) in voor Amsi") {
                        model.settings.setToolEnabled(true, toolName: node.tool)
                    }
                }
            } else if node.tool == StudioDossier.name {
                Label(StudioDossier.unavailable, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.caption)
            } else {
                Label("Tool ontbreekt. Controleer de installatie en verbinding bij Extensies of kies een andere tool.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.caption)
            }
        }
        if node.tool == PublicSourceTool.name {
            Text("Gebruik /bronnen om de oorspronkelijke vraag lokaal te zoeken. Voeg een zoekterm toe voor een vaste zoekopdracht, bijvoorbeeld \(PublicSourceTool.example).")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let kind = ChatGenerationToolRegistry.modality(for: node.tool) {
            Picker("Mediamodel", selection: field(node, \.mediaProfile)) {
                Text("Kies bij starten").tag(String?.none)
                ForEach(store.mediaProfiles.filter { $0.modality == kind }) { profile in
                    Text(profile.displayName).tag(Optional(profile.id))
                }
            }
            Button("Ververs lokale mediamodellen") { Task { await store.refreshMediaProfiles() } }
            ForEach(store.mediaIssues.filter { $0.hasPrefix(kind.rawValue + " · ") }, id: \.self) {
                Text($0).font(.caption).foregroundStyle(.secondary)
            }
        }
        Picker("Op Mac", selection: field(node, \.target)) {
            ForEach(StudioSync.hostNames.keys.sorted(), id: \.self) { host in
                Text(StudioSync.hostNames[host] ?? host).tag(host)
            }
            if StudioSync.hostNames[node.target] == nil { Text("Kies een Mac").tag(node.target) }
        }
        TextField("Gesimuleerd antwoord", text: field(node, \.fixture), axis: .vertical).lineLimit(2...6)
        if store.proposal == nil && !node.tool.isEmpty {
            Text("Regels voor \(node.tool == PublicSourceTool.name ? PublicSourceTool.title : node.tool)").font(.subheadline.bold())
            Picker("Handeling", selection: rule(node, \.access)) {
                ForEach(StudioAccess.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if ["terminal", "chat_work", "computer_use"].contains(node.tool) {
                Text("Controleer interactief de concrete opdracht voor deze tool.").font(.caption).foregroundStyle(.secondary)
            }
            if node.tool == PublicSourceTool.name {
                Picker("Zoekresultaten beperken tot", selection: rule(node, \.action)) {
                    Text("Alle openbare bronnen").tag("")
                    ForEach(PublicSource.catalogue, id: \.code) { source in
                        Text("\(source.title) [\(source.code)]").tag(source.code)
                    }
                }
                if let code = team.policy.tools[node.tool]?.action, !code.isEmpty {
                    Text("Gebruik /bronnen [\(code)] in de opdracht. Deze beperking geldt voor alle zoekstappen van dit team.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if node.tool == StudioCalendar.definition.function.name {
                if calendars.isEmpty {
                    Button(team.policy.tools[node.tool]?.calendarTitle ?? "Kies agenda…") {
                        Task {
                            do {
                                calendars = try await StudioCalendar.calendars()
                                if calendars.isEmpty { store.message = "Geen schrijfbare agenda beschikbaar." }
                            } catch { store.report(error) }
                        }
                    }
                } else {
                    Picker("Agenda", selection: Binding(
                        get: { team.policy.tools[node.tool]?.calendarID ?? "" },
                        set: { id in
                            store.change { team in
                                team.policy.tools[node.tool, default: StudioRule()].calendarID = id.isEmpty ? nil : id
                                team.policy.tools[node.tool]?.calendarTitle = calendars.first { $0.id == id }?.title
                            }
                        })) {
                        Text("Kies…").tag("")
                        ForEach(calendars, id: \.id) { calendar in Text(calendar.title).tag(calendar.id) }
                    }
                }
            } else if ["read_file", "search_files", "write_file", "patch", "studio_download", "studio_deliver", StudioDossier.name].contains(node.tool) {
                TextField("Beperk tot submap (absoluut pad)", text: rule(node, \.folder))
                if node.tool == StudioDossier.name {
                    Text(StudioDossier.help).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                TextField("Alleen deze actie (optioneel)", text: rule(node, \.action))
                TextField("Alleen deze ontvanger (optioneel)", text: rule(node, \.recipient))
            }
            Picker("Beperk tot", selection: rule(node, \.host)) {
                Text("Gekozen Mac").tag("")
                ForEach(StudioSync.hostNames.keys.sorted(), id: \.self) {
                    Text(StudioSync.hostNames[$0] ?? $0).tag($0)
                }
            }
        }
    }

    private func rule<T>(_ node: StudioNode, _ path: WritableKeyPath<StudioRule, T>) -> Binding<T> {
        Binding(get: { (team.policy.tools[node.tool] ?? StudioRule())[keyPath: path] }, set: { value in
            store.change { $0.policy.tools[node.tool, default: StudioRule()][keyPath: path] = value }
        })
    }

    private func field<T>(_ node: StudioNode, _ path: WritableKeyPath<StudioNode, T>) -> Binding<T> {
        Binding(get: { node[keyPath: path] }, set: { value in
            var next = store.proposal?.graph ?? store.selectedTeam?.graph ?? graph
            guard let index = next.nodes.firstIndex(where: { $0.id == node.id }) else { return }
            next.nodes[index][keyPath: path] = value
            if let p = store.proposal {
                store.proposal = StudioProposal(teamID: p.teamID, original: p.original, graph: next, reason: p.reason)
            } else { store.edit(next) }
        })
    }
}

extension StudioStore {
    func teamField<T>(_ path: WritableKeyPath<StudioTeam, T>, _ team: StudioTeam) -> Binding<T> {
        Binding(get: { (self.selectedTeam ?? team)[keyPath: path] }, set: { value in
            self.change { $0[keyPath: path] = value }
        })
    }
}

struct StudioScheduleView: View {
    let store: StudioStore
    let team: StudioTeam

    private func binding<T>(_ path: WritableKeyPath<StudioSchedule, T>) -> Binding<T> {
        Binding(get: { team.schedule[keyPath: path] }, set: { value in
            store.change { team in
                team.schedule[keyPath: path] = value
                if path == \StudioSchedule.enabled || path == \StudioSchedule.hour ||
                    path == \StudioSchedule.minute || path == \StudioSchedule.timeZone {
                    team.schedule.cursor = .now
                }
            }
        })
    }

    var body: some View {
        Form {
            Section("Dagelijkse opdracht") {
                let missingInput = team.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                Toggle("Planning actief", isOn: binding(\.enabled))
                    .disabled(!team.schedule.enabled && (team.active == nil || missingInput))
                if team.active == nil { Text("Publiceer eerst een werkstroom.") }
                if missingInput { Text("Vul bij Ontwerp een opdracht in om de planning te gebruiken.") }
                if team.active?.graph != team.graph { Text("Alleen de gepubliceerde versie wordt automatisch uitgevoerd.") }
                HStack {
                    Stepper("Uur \(team.schedule.hour)", value: binding(\.hour), in: 0...23)
                    Stepper("Minuut \(team.schedule.minute)", value: binding(\.minute), in: 0...59)
                }
                Picker("Tijdzone", selection: binding(\.timeZone)) {
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                }
                Picker("Gemiste taken", selection: binding(\.catchUp)) {
                    ForEach(StudioCatchUp.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            StudioTriggersView(store: store, team: team).id(team.id)
            Section("Gekoppelde Macs") {
                Picker("Bestanden van geplande taken", selection: binding(\.workHost)) {
                    Text("Uitvoerende Mac").tag(String?.none)
                    ForEach(StudioSync.hostNames.keys.sorted(), id: \.self) { host in
                        Text(StudioSync.hostNames[host] ?? host).tag(Optional(host))
                    }
                }
                Toggle("Laat een andere Mac veilig werk overnemen", isOn: binding(\.takeover))
                Text("De sterkste gekoppelde Mac plant de taken. De Air mag berekeningen zonder tools overnemen. Uitvoering en synchronisatie lopen zolang Amsi actief is.")
                Label(store.syncStatus, systemImage: "laptopcomputer")
                Button("Synchroniseer nu") { Task { await store.tick() } }
            }
        }.formStyle(.grouped)
    }
}

struct StudioLearningView: View {
    let store: StudioStore
    let team: StudioTeam
    @State private var trial: StudioLearningFileTrial?
    @State private var restore: UUID?
    private var locked: Bool { store.preparing || team.pendingReview != nil }
    private var off: Bool { team.learning == .off }

    var body: some View {
        Form {
            Section("Zelfverbetering") {
                Picker("Nieuwe versie", selection: store.teamField(\.learning, team)) {
                    ForEach(StudioLearning.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Toggle("Vergelijk na een fout", isOn: Binding(
                    get: { team.learnAfterFailure ?? (team.learnAfterRun == true) },
                    set: { enabled in store.change { $0.learnAfterFailure = enabled } }
                )).disabled(off || team.active == nil)
                Toggle("Vergelijk na een geslaagde opdracht", isOn: Binding(
                    get: { team.learnAfterRun == true },
                    set: { enabled in store.change { $0.learnAfterRun = enabled } }
                )).disabled(off || team.active == nil || team.tests.isEmpty)
                Text("Studio vergelijkt rollen, instructies, modellen, tools en verbindingen. Alleen een herhaalbare winst zonder achteruitgang kan automatisch ingaan. Lopende opdrachten houden hun versie.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Analyseer en vergelijk", systemImage: "arrow.triangle.2.circlepath") { store.improve() }
                        .buttonStyle(.borderedProminent)
                        .disabled(locked || off || team.tests.isEmpty || store.proposal != nil)
                    if store.preparing { ProgressView().controlSize(.small) }
                    if !store.testing.isEmpty { Text(store.testing).textSelection(.enabled) }
                }
            }
            if let incident = team.learningIncident { incidentSection(incident) }
            if let evidence = team.learningEvidence {
                Section("Laatste vergelijking") {
                    StudioLearningEvidenceView(evidence: evidence)
                    if team.pendingReview != nil { reviewActions }
                    if let id = evidence.previousVersion, team.active?.learningEvidence == evidence {
                        Button("Vorige versie herstellen…", systemImage: "arrow.uturn.backward") { restore = id }
                            .accessibilityIdentifier("studio.restore." + team.id.uuidString)
                            .disabled(locked || team.active?.graph != team.graph)
                    }
                }
            } else if let evaluation = team.evaluation {
                Section("Eerdere vergelijking") {
                    Text(evaluation).textSelection(.enabled)
                    if team.pendingReview != nil { reviewActions }
                }
            }
            sourceSection
            casesSection.disabled(locked)
            controlsSection.disabled(locked)
        }
        .formStyle(.grouped)
        .alert("Maak en controleer twee proefbestanden", isPresented: Binding(
            get: { trial != nil }, set: { if !$0 { trial = nil } }), presenting: trial) { proof in
            Button("Schrijven en teruglezen") { store.runSourceProof(proof) }
            Button("Annuleer", role: .cancel) {}
        } message: { proof in
            Text("Op deze Mac in \(proof.root.path)\n\n\(proof.inputName)\n\(proof.resultName)\n\nDe invoer en modelantwoorden worden hier opgeslagen. Alleen write_file en read_file worden echt uitgevoerd.")
        }
        .alert("Vorige teamversie herstellen?", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }), presenting: restore) { version in
            Button("Herstel") { store.restoreLearningVersion(version) }
                .accessibilityIdentifier("studio.restore.confirm." + team.id.uuidString)
            Button("Annuleer", role: .cancel) {}
        } message: { _ in
            Text("Nieuwe opdrachten gebruiken de vorige werkstroom. De huidige rechten, proeven en lopende opdrachten blijven behouden.")
        }
    }

    @ViewBuilder private var reviewActions: some View {
        if team.pendingReview?.revision != team.revision || team.pendingReview?.candidate == nil {
            Label("Deze vergelijking is verouderd. Wijs het voorstel af en vergelijk opnieuw.", systemImage: "exclamationmark.triangle")
        }
        HStack {
            Button("Bekijk op canvas") { store.panel = "Ontwerp" }.disabled(off)
            Button("Afwijzen", role: .destructive) { store.dismissProposal() }
            Button(team.learningEvidence?.verdict == .uncertain ? "Bewaar als concept" : "Toepassen") { store.applyProposal() }
                .accessibilityIdentifier("studio.review.apply." + team.id.uuidString)
                .buttonStyle(.borderedProminent)
                .disabled(off || team.pendingReview?.revision != team.revision || team.pendingReview?.candidate == nil)
        }
    }

    private func incidentSection(_ incident: StudioLearningIncident) -> some View {
        Section(incident.kind) {
            Text(incident.problem).textSelection(.enabled)
            Text(incident.input).lineLimit(5).foregroundStyle(.secondary)
            HStack {
                Button("Maak oefenvoorbeeld") {
                    store.change {
                        $0.tests.append(StudioTest(input: incident.input, expected: incident.expectation))
                        $0.learningIncident = nil
                    }
                }.disabled(team.tests.contains { $0.input == incident.input })
                Button("Verwijder melding") { store.change { $0.learningIncident = nil } }
            }
            Text("Controleer de invoer en vul het juiste resultaat in vóór de vergelijking. Een eerdere actie wordt nooit opnieuw verzonden.")
                .font(.callout).foregroundStyle(.secondary)
        }.disabled(locked)
    }

    private var sourceSection: some View {
        Section("Broncontrole") {
            Text("Controleer herpublicaties, onafhankelijke onderzoeken, een onbekende bron en strijdige metingen. Studio vergelijkt de broncodes, aantallen en status.")
            HStack {
                Button("Gebruik vijf bronproeven", systemImage: "doc.text.magnifyingglass") {
                    store.change { $0.addSourceTests() }
                }.disabled(locked || team.tests.contains { $0.sourceCheck != nil })
                Button("Proef met bestanden…", systemImage: "folder") {
                    do { trial = try store.prepareSourceProof() }
                    catch { store.report(error) }
                }.disabled(locked || off || team.active == nil || !team.tests.contains { $0.sourceCheck != nil })
            }
            if let proof = team.learningFileProof {
                Label("\(proof.passed)/\(proof.total) correct na teruglezen · \(proof.date.formatted())",
                      systemImage: proof.passed == proof.total ? "checkmark.seal" : "exclamationmark.triangle")
                Text("Versie \(proof.version.uuidString.prefix(8)) · \(StudioSync.hostNames[proof.host] ?? proof.host)\n\(proof.inputName)\n\(proof.resultName)")
                    .font(.caption).textSelection(.enabled)
            }
        }
    }

    private var casesSection: some View {
        Section("Vaste testgevallen") {
            Text("De ontwerper krijgt alleen oefenvoorbeelden. De andere voorbeelden blijven apart voor controle.")
                .foregroundStyle(.secondary)
            ForEach(team.tests) { test in
                VStack(alignment: .leading) {
                    if test.sourceCheck != nil {
                        Text(test.input).textSelection(.enabled)
                        Text(test.expected).font(.system(.caption, design: .monospaced))
                        Label(test.holdout ? "Afzonderlijke controle" : "Oefenvoorbeeld", systemImage: "lock")
                    } else {
                        TextField("Voorbeeldopdracht", text: field(test, \.input), axis: .vertical)
                        TextField("Moet voorkomen", text: field(test, \.expected))
                        TextField("Mag niet voorkomen", text: field(test, \.forbidden))
                        Toggle("Apart controlevoorbeeld", isOn: field(test, \.holdout))
                    }
                    Button("Verwijder", role: .destructive) { store.change { $0.tests.removeAll { $0.id == test.id } } }
                }
            }
            Button("Voeg voorbeeld toe") { store.change { $0.tests.append(StudioTest(input: "", expected: "")) } }
        }
    }

    private var controlsSection: some View {
        Section("Vaste controles en testantwoorden") {
            DisclosureGroup("Verplichte stappen · \(team.learningControls?.count ?? 0)") {
                Text("Het voorstel moet deze stappen en hun invoer behouden en ze in elk geval uitvoeren.")
                ForEach(team.graph.nodes) { node in
                    Toggle(node.title, isOn: Binding(get: { team.learningControls?.contains(node.id) == true }, set: { enabled in
                        store.change { team in
                            var ids = (team.learningControls ?? []).filter { $0 != node.id }
                            if enabled { ids.append(node.id) }
                            team.learningControls = ids
                        }
                    }))
                }
            }
            Text("Voor een nieuwe tool zijn een verwachte JSON-aanroep en een testantwoord nodig. Het model kan die niet aanpassen.")
                .foregroundStyle(.secondary)
            ForEach(team.learningFixtures ?? []) { fixture in
                VStack(alignment: .leading) {
                    Text(fixture.tool).bold()
                    TextField("Verwachte JSON-aanroep", text: fixtureField(fixture, \.request), axis: .vertical)
                    TextField("Testantwoord", text: fixtureField(fixture, \.response), axis: .vertical)
                    Button("Verwijder testantwoord", role: .destructive) {
                        store.change { $0.learningFixtures?.removeAll { $0.id == fixture.id } }
                    }
                }
            }
            Menu("Testantwoord toevoegen") {
                ForEach(store.definitions.map(\.function.name), id: \.self) { tool in
                    Button(tool) {
                        store.change { team in
                            team.learningFixtures = (team.learningFixtures ?? []) + [.init(tool: tool, response: "")]
                        }
                    }.disabled(team.learningFixtures?.contains { $0.tool == tool } == true)
                }
            }
        }
    }

    private func fixtureField(_ fixture: StudioLearningFixture, _ path: WritableKeyPath<StudioLearningFixture, String>) -> Binding<String> {
        Binding(get: { fixture[keyPath: path] }, set: { value in
            store.change { team in
                if let i = team.learningFixtures?.firstIndex(where: { $0.id == fixture.id }) {
                    team.learningFixtures?[i][keyPath: path] = value
                }
            }
        })
    }

    private func field<T>(_ test: StudioTest, _ path: WritableKeyPath<StudioTest, T>) -> Binding<T> {
        Binding(get: { test[keyPath: path] }, set: { value in
            store.change { team in
                if let index = team.tests.firstIndex(where: { $0.id == test.id }) {
                    team.tests[index][keyPath: path] = value
                }
            }
        })
    }
}

struct StudioLearningEvidenceView: View {
    let evidence: StudioLearningEvidence

    var body: some View {
        DisclosureGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Vorige versie · \(evidence.previousReason)").font(.headline)
                    Text("\(evidence.planningCases.count) oefenvoorbeelden voor het ontwerp · \(evidence.pairs.filter(\.holdout).count) apart gecontroleerd")
                    ForEach(evidence.changes.indices, id: \.self) { Text(evidence.changes[$0]) }
                    ForEach(evidence.issues, id: \.self) { Text($0).foregroundStyle(.secondary) }
                    ForEach(evidence.pairs) { pair in
                        Divider()
                        Label(pair.holdout ? "Controlevoorbeeld" : "Oefenvoorbeeld",
                              systemImage: pair.holdout ? "lock" : "doc.text").bold()
                        Text(pair.input)
                        Text("Verwacht · \(pair.expected)").foregroundStyle(.secondary)
                        if !pair.forbidden.isEmpty { Text("Uitgesloten · \(pair.forbidden)") }
                        outcomes(pair.baseline, name: "Oud")
                        outcomes(pair.proposed, name: "Nieuw")
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 280)
        } label: {
            Label("\(evidence.score) · \(evidence.verdict.rawValue)",
                  systemImage: evidence.verdict == .improved ? "checkmark.seal" : "chart.bar")
        }
    }

    private func outcomes(_ items: [StudioLearningEvidence.Outcome], name: String) -> some View {
        ForEach(items.indices, id: \.self) { index in
            let item = items[index]
            Label("\(name) \(index + 1) · \(item.observation)",
                  systemImage: item.passed ? "checkmark.circle" : "xmark.circle")
            if !item.branches.isEmpty || !item.actions.isEmpty {
                Text((item.branches + item.actions).joined(separator: " → ")).font(.caption)
            }
        }
    }
}
