import SwiftUI

struct StudioTriggersView: View {
    let store: StudioStore
    let team: StudioTeam
    @State private var kind = StudioEventKind.opened
    @State private var filter = ""
    @State private var action = StudioEventAction.record
    @State private var host = StudioSync.nodeID
    @State private var ticket = "TEST-1"
    @State private var text = "Nieuwe aanvraag"
    @State private var preview: StudioEventRule?
    @State private var feedback = ""

    private var journal: StudioEventJournal { store.library.events ?? StudioEventJournal() }
    private var tools: [String] {
        guard action != .record else { return [] }
        return Set(team.active?.graph.nodes.filter { $0.kind == .tool }.map(\.tool) ?? []).sorted()
    }

    private func name(_ host: String) -> String { StudioSync.hostNames[host] ?? "Onbekende Mac" }

    private func sample(id: UUID = UUID()) -> StudioEventRule {
        StudioEventRule(id: id, teamID: team.id, versionID: team.active?.id,
                        workHost: host, kind: kind, contains: filter.trimmingCharacters(in: .whitespacesAndNewlines),
                        action: action, tools: tools)
    }

    var body: some View {
        Section("Bij een oefenmelding") {
            Picker("Gebeurtenis", selection: $kind) {
                ForEach(StudioEventKind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            TextField("Tekst bevat", text: $filter, prompt: Text("Elk bericht"))
            Picker("Werk-Mac", selection: $host) {
                ForEach(StudioSync.hostNames.keys.sorted(), id: \.self) { Text(name($0)).tag($0) }
            }
            Picker("Actie", selection: $action) {
                ForEach(StudioEventAction.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            TextField("Oefenticket", text: $ticket)
            TextField("Voorbeeldtekst", text: $text, axis: .vertical)
            Button("Bekijk voorbeeld") { preview = sample() }
            if let preview, sample(id: preview.id) == preview {
                if !preview.matches(kind: kind, text: text) {
                    Text("Het voorbeeld voldoet niet aan het filter.")
                } else if !preview.permitted(team, on: host) {
                    Text("Controleer de gepubliceerde versie, opdracht en toolrechten.")
                } else {
                    Text("\(ticket) → \(team.title) op \(name(host)) · \(action.rawValue)")
                    if !tools.isEmpty {
                        Text("Tools in deze versie · \(tools.joined(separator: ", ")). De werk-Mac toetst de lokale rechten opnieuw.")
                            .font(.caption)
                    }
                    Button("Activeer deze regel") { activate(preview) }
                        .disabled(StudioSync.hostNames[host] == nil)
                }
            }
        }
        Section("Actieve regels") {
            let rules = journal.rules.filter { $0.teamID == team.id && !$0.revoked }
            if rules.isEmpty { Text("Nog geen regels actief.").foregroundStyle(.secondary) }
            ForEach(rules) { rule in
                VStack(alignment: .leading) {
                    Text("\(rule.kind.rawValue) · \(name(rule.workHost))")
                    Text("\(rule.contains.isEmpty ? "Alle berichten" : rule.contains) → \(rule.action.rawValue)")
                        .font(.caption)
                    if !rule.permitted(team, on: rule.workHost) {
                        Text("Gepauzeerd. Controleer de versie en rechten.").foregroundStyle(.orange)
                    }
                    Button("Deactiveer") { revoke(rule) }
                }
            }
        }
        Section("Lokale proefkoppeling") {
            Text("Een oefenmelding wijzigt dit lokale ticket. Alle passende regels kunnen echte werkstromen starten.")
                .font(.caption)
            Button("Plaats oefenmelding") { send() }
            Button("Test verloren bevestiging") { send(loseAck: true) }
            Button("Verwerk wachtrij opnieuw") { process() }
            if !feedback.isEmpty { Text(feedback).font(.caption) }
            if !journal.conflicts.isEmpty {
                Label("Tegenstrijdige brongegevens. Verwerking gestopt.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            ForEach(journal.heads.keys.sorted(), id: \.self) { source in
                Text("\(name(source)) · ontvangen tot en met \(journal.position(source))")
                    .font(.caption).foregroundStyle(.secondary)
                if let gap = journal.gaps[source] {
                    Text("Historie ontbreekt van \(gap.lowerBound) tot en met \(gap.upperBound). Wacht op de bron-Mac.")
                        .foregroundStyle(.orange)
                }
            }
            let deliveries = journal.deliveries.filter { $0.teamID == team.id }
            let pending = deliveries.filter { !$0.acknowledged }.count
            Text("\(deliveries.count - pending) bevestigd · \(pending) in de wachtrij")
            ForEach(journal.notices.filter { $0.ticket == ticket }.suffix(5).reversed()) { notice in
                VStack(alignment: .leading) {
                    Text("\(notice.kind.rawValue) · \(notice.position) · \(name(notice.source))")
                    Text(notice.body).font(.caption).lineLimit(4)
                    if notice.cause != nil {
                        Label("Terugmelding zonder nieuwe actie", systemImage: "checkmark.circle")
                            .font(.caption)
                    }
                }
            }
        }
    }

    private func activate(_ rule: StudioEventRule) {
        var next = journal
        guard !next.rules.contains(where: { sample(id: $0.id) == $0 }) else {
            feedback = "Deze regel is al actief."
            return
        }
        next.rules.append(rule)
        do {
            try store.commitEvents(next)
            preview = nil
            feedback = "Regel actief voor nieuwe meldingen."
        } catch { store.report(error) }
    }

    private func revoke(_ rule: StudioEventRule) {
        var next = journal
        guard let i = next.rules.firstIndex(where: { $0.id == rule.id }) else { return }
        next.rules[i].revoked = true
        do { try store.commitEvents(next) } catch { store.report(error) }
    }

    private func send(loseAck: Bool = false) {
        do {
            var next = journal
            let event = try next.post(source: StudioSync.nodeID, ticket: ticket, kind: kind, body: text)
            try store.commitEvents(next)
            try store.processEvents(loseAck: loseAck)
            feedback = "Melding \(event.position) opgeslagen · \(event.rules.count) passende regels."
            if loseAck { feedback += " Bevestiging uitgesteld tot de volgende verwerking." }
        } catch { store.report(error) }
    }

    private func process() {
        do {
            try store.processEvents()
            feedback = "Wachtrij gecontroleerd. Bestaande resultaten blijven behouden."
        } catch { store.report(error) }
    }
}
