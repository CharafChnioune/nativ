import SwiftUI

/// A team on the Mac, as its own page lists it.
private struct TeamRow: Identifiable {
    let id: String
    let name: String
    /// The task the team keeps on the Mac: what it is for.
    let task: String
    let blocks: [String]

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        name = row["name"] as? String ?? ""
        task = row["task"] as? String ?? ""
        blocks = row["blocks"] as? [String] ?? []
    }
}

/// One task a team got, and where it stands. `label` is the Mac's own word for that.
private struct TeamRunRow: Identifiable {
    let id: String
    let name: String
    let state: String
    let label: String
    let at: Date
    let task: String

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        name = row["name"] as? String ?? ""
        state = row["state"] as? String ?? ""
        label = row["label"] as? String ?? ""
        at = (row["at"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
        task = row["task"] as? String ?? ""
    }

    static func active(_ state: String) -> Bool { ["queued", "running", "waiting"].contains(state) }
}

/// The Mac's agent teams: give one a task, follow its steps, answer what it asks, and read what it made.
struct TeamsView: View {
    @Environment(Mac.self) private var mac
    @State private var teams: [TeamRow] = []
    @State private var runs: [TeamRunRow] = []
    @State private var chosen = ""
    @State private var task = ""
    @State private var starting = false
    @State private var opened: String?
    @State private var problem = ""

    var body: some View {
        List {
            Section {
                if teams.isEmpty {
                    Text("No teams yet. Make one in Amsi Lab on the Mac.").foregroundStyle(.secondary)
                } else {
                    Picker("Team", selection: $chosen) {
                        ForEach(teams) { Text(verbatim: $0.name).tag($0.id) }
                    }
                    if let blocks = teams.first(where: { $0.id == chosen })?.blocks, !blocks.isEmpty {
                        Text(verbatim: blocks.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
                    }
                    TextField("What the team must do", text: $task, axis: .vertical).lineLimit(3...10)
                    Button("Start") { Task { await start() } }
                        .disabled(!mac.hands || starting || task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("start-team")
                }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            } footer: {
                if !mac.hands { Text("Scan a new code on the Mac to give a team work: Amsi Lab was restarted.") }
            }
            if !runs.isEmpty {
                Section("Runs") {
                    ForEach(runs) { run in
                        NavigationLink { TeamRunPage(id: run.id, name: run.name) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: run.name).lineLimit(1)
                                    Text(verbatim: run.task).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    Text(verbatim: run.label + " · " + run.at.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if run.state == "running" { Spacer(); ProgressView().controlSize(.small) }
                            }
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Teams")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .navigationDestination(item: $opened) { id in TeamRunPage(id: id, name: teams.first { $0.id == chosen }?.name ?? "") }
        // Each team keeps its own task on the Mac: it is the start of what the owner types here.
        .onChange(of: chosen) { task = teams.first { $0.id == chosen }?.task ?? "" }
        .refreshable { await load() }
        // A team works for minutes: the list follows it.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(runs.contains(where: { TeamRunRow.active($0.state) }) ? 3 : 15))
            }
        }
    }

    private func load() async {
        guard let answer = try? await mac.json("GET", "/mac/teams") else { return }
        teams = (answer["teams"] as? [[String: Any]] ?? []).compactMap(TeamRow.init)
        runs = (answer["runs"] as? [[String: Any]] ?? []).compactMap(TeamRunRow.init)
        if !teams.contains(where: { $0.id == chosen }) { chosen = teams.first?.id ?? "" }
    }

    private func start() async {
        starting = true
        defer { starting = false }
        do {
            let answer = try await mac.json("POST", "/mac/teams/\(chosen.plain)/start", ["input": task], signed: true)
            problem = ""
            await load()
            opened = answer["id"] as? String
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// One run: its steps as the Mac goes through them, the question it waits with, and what the team made.
private struct TeamRunPage: View {
    let id: String
    let name: String
    @Environment(Mac.self) private var mac
    @State private var all: [String: Any] = [:]
    @State private var problem = ""
    @State private var scanning = false

    private var state: String { all["state"] as? String ?? "" }
    private var steps: [[String: Any]] { all["steps"] as? [[String: Any]] ?? [] }
    /// False for a run that another Mac holds: only that Mac can stop it or take a yes.
    private var here: Bool { all["here"] as? Bool ?? false }

    var body: some View {
        List {
            Section {
                HStack {
                    Text(verbatim: all["label"] as? String ?? "").font(.headline)
                    if state == "running" { ProgressView().controlSize(.small) }
                }
                if let detail = all["detail"] as? String, !detail.isEmpty { Text(verbatim: detail).font(.callout).foregroundStyle(.orange) }
                if let task = all["task"] as? String, !task.isEmpty { Text(verbatim: task).font(.callout).textSelection(.enabled) }
                if !all.isEmpty, !here { Text("This run is on another Mac.").font(.footnote).foregroundStyle(.secondary) }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            }
            if here, let question = all["question"] as? [String: String] {
                Section { ask(question) }.listRowBackground(Color.orange.opacity(0.12))
            }
            if !steps.isEmpty {
                Section("Steps") { ForEach(steps.indices, id: \.self) { step(steps[$0]) } }
            }
            if let result = all["result"] as? String, !result.isEmpty {
                Section("Result") { Text(verbatim: result).textSelection(.enabled) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if here, !["done", "cancelled", "merged"].contains(state) {
                Button("Stop", role: .destructive) { Task { await act("/stop", nil) } }.disabled(!mac.hands)
            }
        }
        .sheet(isPresented: $scanning) { PairView(done: { scanning = false }) }
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(TeamRunRow.active(state) ? 3 : 15))
            }
        }
    }

    /// The step that waits for a yes. The Mac takes the answer only with this phone's signature, and only for the
    /// words shown here: `shown` is made of the words this card was drawn with.
    @ViewBuilder private func ask(_ question: [String: String]) -> some View {
        let name = question["name"] ?? "", arguments = question["arguments"] ?? "", text = question["text"] ?? ""
        let shown = Mac.digest([name, arguments, text].joined(separator: "\n"))
        let words = VStack(alignment: .leading, spacing: 8) {
            if !arguments.isEmpty { Text(verbatim: arguments).font(.caption.monospaced()).foregroundStyle(.secondary) }
            if !text.isEmpty { Text(verbatim: text).font(.callout) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        VStack(alignment: .leading, spacing: 10) {
            Label("The Mac asks before it goes on", systemImage: "hand.raised.fill").font(.subheadline.weight(.semibold))
            Text(verbatim: name).font(.footnote.monospaced())
            // All of it, however long: the yes is for every word the Mac sent. What does not fit scrolls.
            ViewThatFits(in: .vertical) {
                words
                ScrollView { words }
            }
            .frame(maxHeight: 320)
            if !mac.hands {
                Text("Amsi Lab has restarted since this phone was paired. Scan a new code on the Mac to answer.").font(.footnote).foregroundStyle(.secondary)
                Button("Scan a new code") { scanning = true }.buttonStyle(.bordered)
            } else {
                HStack {
                    Button("Refuse", role: .destructive) { Task { await act("/answer", ["ok": false, "shown": shown, "node": question["node"] ?? ""]) } }.buttonStyle(.bordered)
                    // The Mac takes a yes only while the team waits, as the button on its own page.
                    Button("Allow") { Task { await act("/answer", ["ok": true, "shown": shown, "node": question["node"] ?? ""]) } }.buttonStyle(.borderedProminent)
                        .disabled(state == "running")
                }
            }
        }
    }

    @ViewBuilder private func step(_ step: [String: Any]) -> some View {
        let detail = step["detail"] as? String ?? "", output = step["output"] as? String ?? ""
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: step["title"] as? String ?? "")
                Spacer()
                Text(verbatim: step["label"] as? String ?? "").font(.footnote)
                    .foregroundStyle(step["state"] as? String == "done" ? Color.green : Color.secondary)
            }
            if let tool = step["tool"] as? String, !tool.isEmpty { Text(verbatim: tool).font(.caption.monospaced()).foregroundStyle(.secondary) }
            if !detail.isEmpty { Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary) }
            if !output.isEmpty {
                DisclosureGroup("Output") { Text(verbatim: output).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .font(.footnote)
            }
        }
        .padding(.vertical, 2)
    }

    private func load() async {
        do { all = try await mac.json("GET", "/mac/teams/runs/\(id.plain)") }
        // A look that fails halfway leaves what was read on the page.
        catch { if all.isEmpty { problem = error.localizedDescription } }
    }

    /// An act on the run, signed. After a refusal too the page reads the run again: the question may have changed.
    private func act(_ rest: String, _ body: [String: Any]?) async {
        do {
            try await mac.json("POST", "/mac/teams/runs/\(id.plain)" + rest, body, signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }
}
