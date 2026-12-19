import SwiftUI

struct StudioRoster: View {
    let store: StudioStore
    let team: StudioTeam
    @State private var query = ""

    private var graph: StudioGraph { store.proposal?.graph ?? team.graph }

    private var agents: [StudioNode] {
        graph.nodes.filter {
            $0.kind == .agent && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)
                || $0.prompt.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Zoek op naam of opdracht", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 290)
                Spacer()
                if store.proposal != nil {
                    Text("Voorstel").foregroundStyle(.secondary)
                }
                Button("Agent toevoegen", systemImage: "plus") {
                    let position = StudioCanvasEdit.placement(near: CGPoint(x: 48, y: 80), among: team.graph.nodes)
                    store.add(.agent, at: position)
                    store.panel = "Ontwerp"
                }
                .disabled(store.proposal != nil)
                .help(store.proposal == nil ? "Maak een agent" : "Beoordeel eerst het voorstel op het canvas.")
            }
            .padding(16)
            Divider()
            if agents.isEmpty {
                ContentUnavailableView(query.isEmpty ? "Nog geen agenten" : "Geen agenten gevonden",
                                       systemImage: "person.2")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 370), spacing: 12)], spacing: 12) {
                        ForEach(agents) { agent in
                            Button {
                                store.selection = [agent.id]
                                store.inspector = true
                                store.panel = "Ontwerp"
                            } label: {
                                agentCard(agent)
                            }
                            .buttonStyle(.plain)
                            .help("Bewerk \(agent.title) op het canvas")
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private func agentCard(_ agent: StudioNode) -> some View {
        let tools = graph.edges.filter { $0.from == agent.id }.compactMap { graph.node($0.to) }
            .filter { $0.kind == .tool }.map(\.title)
        let policy = team.policy.team.restricting(team.policy.agents[agent.id] ?? .automatic)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: agent.kind.symbol).font(.title2).foregroundStyle(.indigo)
                Text(agent.title).font(.headline).lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            Text(agent.prompt.isEmpty ? "Vul een opdracht in" : agent.prompt)
                .lineLimit(2, reservesSpace: true)
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Label(agent.model.isEmpty ? "Standaardmodel" : agent.model, systemImage: "cpu")
                Label(tools.isEmpty ? "Geen directe tools" : tools.joined(separator: ", "), systemImage: "wrench")
                Label("Bovengrens voor tools · \(policy.rawValue)", systemImage: "hand.raised")
                Label(agent.readsMemory ? "Geheugen aan" : "Geheugen uit", systemImage: "brain")
            }
            .font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(14)
        .background(.background, in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
        .contentShape(.rect)
    }
}

struct StudioKnowledge: View {
    let store: StudioStore
    let team: StudioTeam

    @State private var selection: UUID?
    @State private var query = ""

    private var items: [StudioMemory] {
        store.library.memory.filter {
            !$0.removed && ($0.team == team.id || $0.scope == .personal
                || ($0.scope == .project && $0.belongs(to: team)))
        }.sorted { $0.updated > $1.updated }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 8) {
                Button {
                    query = ""
                    selection = nil
                } label: {
                    Label("Nieuwe herinnering", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                TextField("Zoek in geheugen", text: $query).textFieldStyle(.roundedBorder)
                List(selection: $selection) {
                    ForEach(items.filter(matches)) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.scope.rawValue).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                Spacer()
                                if item.alternative != nil {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange).accessibilityLabel("Controle nodig")
                                }
                            }
                            Text(item.text).lineLimit(2)
                        }
                        .padding(.vertical, 4)
                        .tag(item.id)
                    }
                }
                .listStyle(.plain)
                .overlay {
                    if items.filter(matches).isEmpty {
                        Text(items.isEmpty ? "Nog geen herinneringen" : "Geen resultaten")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(12)
            .frame(minWidth: 180, idealWidth: 220, maxWidth: 240)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let id = selection {
                        if let current = items.first(where: { $0.id == id }) {
                            if let incoming = store.library.incomingMemory(id) {
                                conflict(current, incoming)
                            } else {
                                editor(current)
                            }
                        } else {
                            Text("Deze herinnering is verwijderd of verplaatst.")
                        }
                    } else { editor(nil) }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: team.id) { selection = nil; query = "" }
    }

    private func matches(_ item: StudioMemory) -> Bool {
        query.isEmpty || item.text.localizedCaseInsensitiveContains(query)
            || item.source.localizedCaseInsensitiveContains(query)
            || item.scope.rawValue.localizedCaseInsensitiveContains(query)
    }

    private func editor(_ item: StudioMemory?) -> some View {
        StudioMemoryEditor(store: store, team: team, item: item) { selected in
            selection = selected
            query = ""
        }
        .id(item?.id ?? team.id)
    }

    private func conflict(_ current: StudioMemory, _ incoming: StudioMemory) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Twee wijzigingen", systemImage: "exclamationmark.triangle").font(.title3.bold())
            Text("Agenten gebruiken deze herinnering pas weer nadat je een versie hebt gekozen.")
                .foregroundStyle(.secondary)
            choice(current, incoming: false)
            Divider()
            choice(incoming, incoming: true)
        }
    }

    private func choice(_ item: StudioMemory, incoming: Bool) -> some View {
        let owner = store.library.teams.first { $0.id == item.team }
        let agent = item.agent.flatMap { owner?.graph.node($0)?.title }
        return VStack(alignment: .leading, spacing: 5) {
            Text(incoming ? "Andere Mac" : "Deze Mac").font(.headline)
            Text([item.scope.rawValue, owner?.title, agent, item.project, item.run.map { String($0.uuidString.prefix(8)) }]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.callout).foregroundStyle(.secondary)
            Text(item.text).textSelection(.enabled)
            Text("\(item.source) · \(item.updated.formatted())").font(.caption).foregroundStyle(.secondary)
            Button(incoming ? "Neem de andere versie over" : "Behoud deze versie") {
                guard incoming ? store.library.incomingMemory(item.id) == item : store.library.memory.contains(item) else { return }
                let previous = store.library
                store.library.resolveMemory(id: item.id, preferIncoming: incoming)
                if !store.save() { store.library = previous }
            }
        }
    }
}

private struct StudioMemoryEditor: View {
    let store: StudioStore
    let team: StudioTeam
    let item: StudioMemory?
    let finish: (UUID?) -> Void

    @State private var base: StudioMemory?
    @State private var text: String
    @State private var source: String
    @State private var scope: StudioScope?
    @State private var agent: UUID?
    @State private var run: UUID?
    @State private var project: String
    @State private var deleting = false

    init(store: StudioStore, team: StudioTeam, item: StudioMemory?, finish: @escaping (UUID?) -> Void) {
        self.store = store
        self.team = team
        self.item = item
        self.finish = finish
        _base = State(initialValue: item)
        _text = State(initialValue: item?.text ?? "")
        _source = State(initialValue: item?.source ?? "")
        _scope = State(initialValue: item?.scope)
        _agent = State(initialValue: item?.agent ?? team.graph.nodes.first {
            $0.kind == .agent && store.selection.contains($0.id)
        }?.id)
        _run = State(initialValue: item?.run ?? store.current?.id)
        _project = State(initialValue: item?.scope == .project ? item?.project ?? team.project : team.project)
    }

    private var level: StudioScope { scope ?? .suggested(text) }
    private var agents: [StudioNode] { team.graph.nodes.filter { $0.kind == .agent } }

    private var access: String {
        switch level {
        case .agent:
            guard let node = agents.first(where: { $0.id == agent }) else { return "Kies een agent." }
            return node.readsMemory ? "Alleen \(node.title)" : "Deze agent heeft het geheugen uitgeschakeld."
        case .run:
            if let run = store.runs.first(where: { $0.id == self.run }) {
                return run.finished ? "Deze opdracht is afgerond." : "Alleen voor deze opdracht."
            }
            return "Start eerst een opdracht of kies een ander niveau."
        case .team: return "Beschikbaar voor \(team.title)."
        case .project:
            return project.isEmpty ? "Geef het team eerst een projectnaam." : "Gedeeld met alle teams in \(project)."
        case .personal: return "Gedeeld met al je teams."
        }
    }

    private var valid: Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, item == base else { return false }
        switch level {
        case .agent: return agents.contains { $0.id == agent }
        case .run: return store.runs.contains { $0.id == run }
        case .project: return !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: return true
        }
    }

    var body: some View {
        Text(item == nil ? "Nieuwe herinnering" : "Herinnering bewerken").font(.title3.bold())
        TextField("Wat moet Amsi onthouden?", text: $text, axis: .vertical)
            .lineLimit(3...10).textFieldStyle(.roundedBorder)
        TextField("Bron of verwijzing", text: $source).textFieldStyle(.roundedBorder)
        Picker("Niveau", selection: $scope) {
            Text("Automatisch · \(StudioScope.suggested(text).rawValue)").tag(StudioScope?.none)
            ForEach(StudioScope.allCases, id: \.self) { value in
                Text(value.rawValue).tag(Optional(value))
            }
        }
        if level == .agent {
            Picker("Agent", selection: $agent) {
                Text("Kies een agent").tag(UUID?.none)
                ForEach(agents) { node in Text(node.title).tag(Optional(node.id)) }
            }
        } else if level == .project, project != team.project, !team.project.isEmpty {
            Button("Verplaats naar " + team.project) { project = team.project }
        } else if level == .run {
            Picker("Opdracht", selection: $run) {
                Text("Kies een opdracht").tag(UUID?.none)
                ForEach(store.runs) { value in
                    Text("\(value.created.formatted()) · \(String(value.input.prefix(35)))").tag(Optional(value.id))
                }
            }
        }
        Label(access, systemImage: "eye").foregroundStyle(.secondary)
        Text("Alleen blokken met toegang tot het geheugen kunnen deze informatie gebruiken.")
            .font(.callout).foregroundStyle(.secondary)
        if let item {
            Text("Laatst gewijzigd op \(item.updated.formatted())").font(.caption).foregroundStyle(.secondary)
        }
        if base != item {
            Label("De opgeslagen versie is ondertussen gewijzigd.", systemImage: "exclamationmark.triangle")
            Button("Laad de opgeslagen versie") { reload() }
        }
        HStack {
            if item != nil {
                Button("Verwijder", role: .destructive) { deleting = true }
                    .disabled(base != item)
                    .confirmationDialog("Verwijder deze herinnering op alle gekoppelde Macs?",
                                        isPresented: $deleting, titleVisibility: .visible) {
                        Button("Verwijder herinnering", role: .destructive) { save(removing: true) }
                        Button("Annuleer", role: .cancel) {}
                    }
            }
            Spacer()
            Button("Bewaar") { save(removing: false) }
                .buttonStyle(.borderedProminent)
                .disabled(!valid)
        }
    }

    private func reload() {
        base = item
        text = item?.text ?? ""
        source = item?.source ?? ""
        scope = item?.scope
        run = item?.run
        agent = item?.agent
        project = item?.scope == .project ? item?.project ?? team.project : team.project
    }

    private func save(removing: Bool) {
        guard (valid || removing), store.selected == team.id else { return }
        let previous = store.library
        var record = item ?? StudioMemory(team: team.id, project: team.project, scope: level, text: "", source: "")
        record.previous = item?.updated
        record.updated = Date()
        record.removed = removing
        if removing {
            // Keep a tombstone for offline Macs without retaining the deleted text.
            record.text = ""
            record.source = ""
            record.alternative = nil
        } else {
            if item?.scope != level { record.team = team.id }
            record.scope = level
            record.run = level == .run ? run : nil
            record.agent = level == .agent ? agent : nil
            if level == .project { record.project = project; record.projectKey = team.projectKey ?? team.id }
            else if item?.scope != level { record.project = team.project }
            record.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            record.source = source.isEmpty ? "Handmatig" : source
        }
        if let base {
            guard let index = store.library.memory.firstIndex(of: base),
                  store.library.incomingMemory(base.id) == nil else { return }
            store.library.memory[index] = record
        } else {
            store.library.memory.append(record)
        }
        guard store.save() else { store.library = previous; return }
        self.base = record
        finish(removing ? nil : record.id)
    }
}

struct StudioVersions: View {
    let store: StudioStore
    let team: StudioTeam

    @State private var selected: UUID?
    @State private var comparison: UUID?
    @State private var name = ""

    private var version: StudioVersion? {
        team.versions.first { $0.id == selected } ?? team.active ?? team.versions.last
    }

    var body: some View {
        VStack(spacing: 0) {
            if let incoming = store.library.incomingTeam(team.id) {
                conflict(incoming)
            } else {
                HStack {
                    TextField("Naam van de nieuwe versie", text: $name)
                        .textFieldStyle(.roundedBorder)
                    Button("Publiceer ontwerp", systemImage: "checkmark.seal") {
                        let reason = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.publish(reason.isEmpty ? "Handmatig gepubliceerd" : reason)
                        selected = nil
                        comparison = nil
                        name = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(team.graph.nodes.isEmpty || team.active?.graph == team.graph || store.proposal != nil)
                }
                .padding(14)
                Divider()
                if let version {
                    HStack(spacing: 0) {
                        history
                        Divider()
                        review(version)
                    }
                } else {
                    ContentUnavailableView {
                        Label("Nog geen versies", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Text("Publiceer je ontwerp om het later te vergelijken en te herstellen.")
                    }
                }
            }
        }
        .onChange(of: team.id) { selected = nil; comparison = nil; name = "" }
    }

    private var history: some View {
        List(selection: $selected) {
            ForEach(team.versions.reversed()) { entry in
                VStack(alignment: .leading, spacing: 4) {
                    if team.active?.id == entry.id {
                        Label("Actief", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.medium)).foregroundStyle(.green)
                    }
                    Text(entry.reason).lineLimit(2)
                    Text(entry.date.formatted()).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .tag(entry.id)
            }
        }
        .listStyle(.plain)
        .frame(minWidth: 160, idealWidth: 200, maxWidth: 230)
        .onAppear { selected = version?.id }
    }

    private func review(_ entry: StudioVersion) -> some View {
        let other = team.versions.first { $0.id == comparison }
        let changes = StudioVersionDelta.compare(entry.graph, other?.graph ?? team.graph)
        return VStack(alignment: .leading, spacing: 10) {
            Text(entry.reason).font(.title3.bold()).lineLimit(2)
            if let evidence = entry.learningEvidence {
                StudioLearningEvidenceView(evidence: evidence)
            }
            Picker("Vergelijken met", selection: $comparison) {
                Text("Huidig ontwerp").tag(UUID?.none)
                ForEach(team.versions.reversed()) { choice in
                    Text("\(choice.reason) · \(choice.date.formatted())").tag(Optional(choice.id))
                }
            }
            differences(changes, from: "Gekozen versie", to: other == nil ? "Ontwerp" : "Vergelijking")
            Divider()
            Text(store.proposal == nil
                 ? "Herstellen wijzigt het ontwerp. Publiceer om het te activeren. Rechten en lopende opdrachten blijven gelijk."
                 : "Beoordeel eerst het voorstel op het canvas voordat je herstelt of publiceert.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Herstel als ontwerp", systemImage: "arrow.uturn.backward") {
                store.edit(entry.graph)
            store.proposal = nil
                comparison = nil
                name = "Herstel van \(entry.reason)"
            }
            .disabled(entry.graph == team.graph || store.proposal != nil)
        }
        .padding(16)
    }

    private func conflict(_ incoming: StudioTeam) -> some View {
        let changes = StudioVersionDelta.conflict(team, incoming)
        return VStack(alignment: .leading, spacing: 10) {
            Label("Kies welke versie je wilt behouden", systemImage: "exclamationmark.triangle")
                .font(.title3.bold())
            Text("De keuze geldt voor het hele team, inclusief planning en gepubliceerde versies. De toegangsregels van deze Mac blijven behouden.")
                .foregroundStyle(.secondary)
            differences(changes, from: "Deze Mac", to: "Andere Mac")
            Divider()
            HStack {
                Button("Behoud deze versie") { resolve(incoming, preferIncoming: false) }
                Button("Neem de andere versie over") { resolve(incoming, preferIncoming: true) }
            }
        }
        .padding(18)
    }

    private func resolve(_ incoming: StudioTeam, preferIncoming: Bool) {
        guard team.id == store.selected, store.library.incomingTeam(team.id) == incoming,
              store.library.teams.first(where: { $0.id == team.id }) == team else { return }
        let previous = store.library
        store.library.resolveConflict(teamID: team.id, preferIncoming: preferIncoming)
        guard store.save() else { store.library = previous; return }
        if preferIncoming {
            store.selection.formIntersection(incoming.graph.nodes.map(\.id))
            store.undoStack = []
            store.redoStack = []
            store.proposal = nil
        }
        selected = nil
        comparison = nil
    }

    private func differences(_ changes: [StudioVersionDelta], from: String, to: String) -> some View {
        ScrollView {
            if changes.isEmpty {
                Label("Geen verschillen in het ontwerp", systemImage: "equal.circle")
                    .foregroundStyle(.secondary).padding(.vertical, 24)
            } else {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(changes.indices, id: \.self) { i in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(changes[i].label).font(.headline)
                            value(changes[i].before, label: from)
                            value(changes[i].after, label: to)
                        }
                        Divider()
                    }
                }
                .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func value(_ text: String, label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)
            Text(text.isEmpty ? "—" : text).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct StudioVersionDelta {
    let label: String
    let before: String
    let after: String

    static func conflict(_ a: StudioTeam, _ b: StudioTeam) -> [Self] {
        func schedule(_ s: StudioSchedule) -> String {
            let time = String(format: "%02d:%02d", s.hour, s.minute)
            return [s.enabled ? "Aan" : "Uit", time, s.timeZone, s.catchUp.title,
                    s.takeover ? "Automatische overname" : "Wacht op de Pro"].joined(separator: " · ")
        }
        func tests(_ team: StudioTeam) -> String {
            team.tests.map {
                let kind = $0.holdout ? "Afzonderlijke proef" : "Proef"
                return "\(kind) · \($0.input) · verwacht \($0.expected) · uitgesloten \($0.forbidden)"
            }.joined(separator: "\n")
        }
        func history(_ team: StudioTeam) -> String {
            team.versions.map { "\($0.reason) · \($0.date.formatted())" }.joined(separator: "\n")
        }
        var changes = [
            Self(label: "Team", before: a.title, after: b.title),
            Self(label: "Project", before: a.project, after: b.project),
            Self(label: "Opdracht", before: a.input, after: b.input),
            Self(label: "Planning", before: schedule(a.schedule), after: schedule(b.schedule)),
            Self(label: "Verbeteren", before: a.learning.rawValue, after: b.learning.rawValue),
            Self(label: "Testgevallen", before: tests(a), after: tests(b)),
            Self(label: "Status", before: a.archived ? "Gearchiveerd" : "Open", after: b.archived ? "Gearchiveerd" : "Open"),
            Self(label: "Versies", before: history(a), after: history(b)),
            Self(label: "Actieve versie", before: a.active?.reason ?? "", after: b.active?.reason ?? "")
        ].filter { $0.before != $0.after }
        if a.active?.graph != b.active?.graph {
            changes += compare(a.active?.graph ?? StudioGraph(), b.active?.graph ?? StudioGraph()).map {
                Self(label: "Gepubliceerd · \($0.label)", before: $0.before, after: $0.after)
            }
        }
        return changes + compare(a.graph, b.graph)
    }

    static func compare(_ a: StudioGraph, _ b: StudioGraph) -> [Self] {
        var changes: [Self] = []
        func change(_ title: String, _ previous: String, _ next: String) {
            if previous != next { changes.append(Self(label: title, before: previous, after: next)) }
        }
        func summary(_ node: StudioNode?) -> String {
            guard let node else { return "" }
            return [node.kind.title, node.title, node.prompt, node.tool, node.target, node.model]
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        func link(_ edge: StudioEdge?, _ graph: StudioGraph) -> String {
            guard let edge else { return "" }
            let branch = edge.branch.map { $0 ? " (Ja)" : " (Nee)" } ?? ""
            return "\(graph.node(edge.from)?.title ?? "?")\(branch) → \(graph.node(edge.to)?.title ?? "?")"
        }
        change("Werkwijze", a.mode.rawValue, b.mode.rawValue)
        for id in orderedIDs(a.nodes, b.nodes) {
            guard let left = a.node(id), let right = b.node(id) else {
                change(a.node(id) == nil ? "Nieuw blok" : "Verwijderd blok", summary(a.node(id)), summary(b.node(id)))
                continue
            }
            let prefix = left.title + " · "
            change(prefix + "Type", left.kind.title, right.kind.title)
            change(prefix + "Naam", left.title, right.title)
            change(prefix + "Opdracht", left.prompt, right.prompt)
            change(prefix + "Model", left.model, right.model)
            change(prefix + "Tool", left.tool, right.tool)
            change(prefix + "Doel", left.target, right.target)
            change(prefix + "Testantwoord", left.fixture, right.fixture)
            change(prefix + "Geheugen", left.readsMemory ? "Aan" : "Uit", right.readsMemory ? "Aan" : "Uit")
            change(prefix + "Positie", "\(left.x), \(left.y)", "\(right.x), \(right.y)")
        }
        for id in orderedIDs(a.edges, b.edges) {
            let left = a.edges.first { $0.id == id }
            let right = b.edges.first { $0.id == id }
            if left != right { change("Verbinding", link(left, a), link(right, b)) }
        }
        return changes
    }

    private static func orderedIDs<T: Identifiable>(_ a: [T], _ b: [T]) -> [UUID] where T.ID == UUID {
        let original = Set(a.map(\.id))
        return a.map(\.id) + b.map(\.id).filter { !original.contains($0) }
    }
}
