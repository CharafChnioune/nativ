import SwiftUI

/// One run of a task: when, how it ended, and what the Mac's model answered.
struct ScheduledRun: Identifiable {
    let id: String
    var at: Date
    var status: String
    var text: String

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        at = (row["at"] as? String).flatMap { try? Date($0, strategy: .iso8601) } ?? .distantPast
        status = row["status"] as? String ?? ""
        text = row["text"] as? String ?? row["summary"] as? String ?? ""
    }

    var failed: Bool { status == "failed" }

    /// How the run ended, in the words of the Mac's own page.
    var word: String {
        switch status {
        case "running": String(localized: "Running")
        case "failed": String(localized: "Failed")
        default: String(localized: "Completed")
        }
    }
}

/// A scheduled task on the Mac, as the Mac's own list shows it. The Mac words the schedule.
struct ScheduledTask: Identifiable {
    let id: String
    var name: String
    var schedule: String
    var on: Bool
    var running: Bool
    var last: ScheduledRun?
    var next: Date?

    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String else { return nil }
        self.id = id
        name = row["name"] as? String ?? ""
        schedule = row["schedule"] as? String ?? ""
        on = row["on"] as? Bool ?? false
        running = row["running"] as? Bool ?? false
        last = (row["last"] as? [String: Any]).flatMap(ScheduledRun.init)
        next = (row["next"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
    }

    var path: String { "/mac/routines/" + id.plain }
}

/// The Mac's scheduled tasks: which are on, when they ran, what they answered. The Mac runs them; the phone
/// switches them, starts one now, and makes a new one.
struct ScheduledView: View {
    @Environment(Mac.self) private var mac
    @State private var rows: [ScheduledTask] = []
    @State private var loaded = false
    @State private var adding = false
    @State private var deleting: ScheduledTask?
    @State private var problem = ""

    var body: some View {
        List {
            Section {
                if loaded, rows.isEmpty { Text("No scheduled tasks yet.").foregroundStyle(.secondary) }
                ForEach(rows) { row in
                    NavigationLink { ScheduledTaskPage(row: row) } label: { line(row) }
                        .swipeActions(edge: .leading) {
                            if mac.hands, !row.running {
                                Button { Task { await act(row, "/run", nil) } } label: { Label("Run now", systemImage: "play") }.tint(.green)
                            }
                        }
                        // Not a destructive button: the row stays until the owner has said yes.
                        .swipeActions {
                            if mac.hands { Button { deleting = row } label: { Label("Delete", systemImage: "trash") }.tint(.red) }
                        }
                }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            } footer: {
                if mac.hands {
                    Text("The Mac runs a task at its set time and keeps the answer as a chat.")
                } else {
                    Text("Amsi Lab has restarted since this phone was paired. Scan a new code on the Mac to change tasks.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Scheduled")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) { Offline() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("New task")
                    .disabled(!mac.hands)
            }
        }
        .sheet(isPresented: $adding, onDismiss: { Task { await load() } }) { NewScheduledTask() }
        .confirmationDialog("Delete “\(deleting?.name ?? "")” on the Mac?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { row in
            Button("Delete", role: .destructive) { Task { await act(row, "", nil, method: "DELETE") } }
        } message: { _ in
            Text("Its run history goes. The answers stay as chats on the Mac.")
        }
        .refreshable { await load() }
        // A task runs for minutes: the list follows it.
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(rows.contains(where: \.running) ? 3 : 15))
            }
        }
    }

    private func line(_ row: ScheduledTask) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.name).lineLimit(1)
                Text(verbatim: row.schedule).font(.caption).foregroundStyle(.secondary)
                if let last = row.last {
                    Text(verbatim: last.word + " · " + last.at.formatted(.relative(presentation: .named)))
                        .font(.caption).foregroundStyle(last.failed ? Color.red : Color.secondary)
                }
            }
            Spacer()
            if row.running { ProgressView().controlSize(.small) }
            Toggle(isOn: Binding(get: { row.on }, set: { on in Task { await turn(row, on) } })) { Text(verbatim: row.name) }
                .labelsHidden()
                .disabled(!mac.hands)
        }
    }

    private func load() async {
        guard let answer = try? await mac.json("GET", "/mac/routines") else { return }
        rows = (answer["routines"] as? [[String: Any]] ?? []).compactMap(ScheduledTask.init)
        loaded = true
    }

    private func turn(_ row: ScheduledTask, _ on: Bool) async {
        // The switch moves at once; the list then says what the Mac did.
        if let index = rows.firstIndex(where: { $0.id == row.id }) { rows[index].on = on }
        await act(row, "/enabled", ["on": on])
    }

    private func act(_ row: ScheduledTask, _ rest: String, _ body: [String: Any]?, method: String = "POST") async {
        do {
            try await mac.json(method, row.path + rest, body, signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }
}

/// One task: when it runs, what it asks, and what the Mac's model answered the last times.
private struct ScheduledTaskPage: View {
    let row: ScheduledTask
    @Environment(Mac.self) private var mac
    @State private var all: [String: Any] = [:]
    @State private var problem = ""

    private var shown: ScheduledTask { ScheduledTask(all) ?? row }
    private var runs: [ScheduledRun] { (all["runs"] as? [[String: Any]] ?? []).compactMap(ScheduledRun.init) }

    var body: some View {
        List {
            Section {
                LabeledContent("Schedule", value: shown.schedule)
                if let next = shown.next { LabeledContent("Next run", value: next.formatted(date: .abbreviated, time: .shortened)) }
                if let model = all["model"] as? String, !model.isEmpty { LabeledContent("Model", value: model) }
                Toggle("On", isOn: Binding(get: { shown.on }, set: { on in
                    all["on"] = on
                    Task { await act("/enabled", ["on": on]) }
                }))
                .disabled(!mac.hands)
                Button { Task { await act("/run", nil) } } label: {
                    if shown.running { Label("Running", systemImage: "hourglass") } else { Label("Run now", systemImage: "play") }
                }
                .disabled(!mac.hands || shown.running)
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            } footer: {
                if !mac.hands { Text("Amsi Lab has restarted since this phone was paired. Scan a new code on the Mac to change tasks.") }
            }
            if let prompt = all["prompt"] as? String, !prompt.isEmpty {
                Section("Task") { Text(verbatim: prompt).font(.callout).textSelection(.enabled) }
            }
            ForEach(runs) { run in
                Section {
                    if !run.text.isEmpty {
                        Text(Self.marked(run.text)).foregroundStyle(run.failed ? Color.red : Color.primary).textSelection(.enabled)
                    } else if run.status == "running" {
                        ProgressView()
                    } else {
                        Text("No answer.").foregroundStyle(.secondary)
                    }
                } header: {
                    Text(verbatim: run.at.formatted(date: .abbreviated, time: .shortened) + " · " + run.word)
                }
            }
            if !all.isEmpty, runs.isEmpty {
                Section { Text("This task has not run yet.").foregroundStyle(.secondary) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(shown.name)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task {
            while !Task.isCancelled {
                await load()
                try? await Task.sleep(for: .seconds(shown.running ? 3 : 15))
            }
        }
    }

    /// The answer's own marks (bold, code, links); a text that is not Markdown stays as it is.
    static func marked(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    private func load() async {
        // A failure while the page already shows the task says nothing: the next round asks again.
        do { all = try await mac.json("GET", row.path) } catch { if all.isEmpty { problem = error.localizedDescription } }
    }

    private func act(_ rest: String, _ body: [String: Any]?) async {
        do {
            try await mac.json("POST", row.path + rest, body, signed: true)
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
        await load()
    }
}

/// A new task in the forms the Mac's own page has: every day or on chosen days, at one time.
private struct NewScheduledTask: View {
    @Environment(Mac.self) private var mac
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var prompt = ""
    @State private var time = Calendar.current.date(from: DateComponents(hour: 9, minute: 0)) ?? .now
    @State private var days: Set<Int> = []
    @State private var saving = false
    @State private var problem = ""

    private var ready: Bool {
        !saving && !name.trimmingCharacters(in: .whitespaces).isEmpty && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField("What the Mac must do", text: $prompt, axis: .vertical).lineLimit(4...12)
                } footer: {
                    Text("The Mac's chat model answers, without tools. The answer is kept as a chat on the Mac.")
                }
                Section {
                    DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                    // The days as a calendar counts them: 1 is Sunday.
                    HStack(spacing: 6) {
                        ForEach(1...7, id: \.self) { day in
                            Button {
                                if days.contains(day) { days.remove(day) } else { days.insert(day) }
                            } label: {
                                Text(verbatim: Calendar.current.veryShortWeekdaySymbols[day - 1]).frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(days.contains(day) ? Color.accentColor : Color.secondary)
                            .accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
                            .accessibilityAddTraits(days.contains(day) ? .isSelected : [])
                        }
                    }
                } footer: {
                    if days.isEmpty {
                        Text("No day chosen: every day. The time is the Mac's own.")
                    } else {
                        Text("The time is the Mac's own.")
                    }
                }
                if !problem.isEmpty { Text(problem).font(.footnote).foregroundStyle(.red) }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("New task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { Task { await save() } }.disabled(!ready) }
            }
        }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        let at = Calendar.current.dateComponents([.hour, .minute], from: time)
        do {
            try await mac.json("POST", "/mac/routines", ["name": name, "prompt": prompt, "days": days.sorted(), "hour": at.hour ?? 9, "minute": at.minute ?? 0], signed: true)
            dismiss()
        } catch {
            problem = error.localizedDescription
        }
    }
}
