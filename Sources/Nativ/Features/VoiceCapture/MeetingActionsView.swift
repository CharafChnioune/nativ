import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension MeetingItem.Status {
    var title: String {
        switch self {
        // Not looked up: the catalog's "Open" is the command ("Openen"); the status reads "Open" in Dutch too.
        case .open: "Open"
        case .inProgress: String(localized: "In progress")
        case .done: String(localized: "Done")
        case .dropped: String(localized: "Dropped")
        }
    }
}

extension MeetingWorkbookLink.Role {
    var title: String {
        switch self {
        case .text: String(localized: "Action")
        case .owner: String(localized: "Owner")
        case .due: String(localized: "Due")
        case .status: String(localized: "Status")
        case .done: String(localized: "Done")
        case .remark: String(localized: "Remark")
        case .number: String(localized: "Number")
        case .date: String(localized: "Date added")
        }
    }
}

/// The Excel file of a linked list, with the one button that brings the file and the list in line.
struct MeetingWorkbookBar: View {
    let series: MeetingSeries
    @ObservedObject var store: MeetingActionStore
    /// The day new rows get in the file's date column.
    var date = Date()
    /// What happens first, such as taking over the changes a meeting suggests.
    var before: () -> Void = {}
    @State private var message: String?
    @State private var failed = false
    @State private var working = false

    var body: some View {
        if let link = series.workbook {
            HStack(spacing: 8) {
                Label(URL(fileURLWithPath: link.path).lastPathComponent, systemImage: link.url == nil ? "tablecells" : "cloud")
                    .lineLimit(1).truncationMode(.middle).help(link.url ?? link.path)
                Button("Update list", action: update).buttonStyle(.borderedProminent).controlSize(.small).disabled(working)
                if working { ProgressView().controlSize(.small) }
                if let message { Text(message).font(.caption).foregroundStyle(failed ? .red : .secondary) }
            }
        }
    }

    private func update() {
        before()
        if let link = series.workbook, link.url != nil {
            let name = URL(fileURLWithPath: link.path).lastPathComponent
            working = true
            failed = false
            message = String(localized: "Amsi types the changes into the file on SharePoint, in its own window…")
            let (store, id, date, sheet) = (store, series.id, date, link.sheet)
            Task {
                defer { working = false }
                do {
                    // In turn with the draft mails of a meeting: they work in Chrome on the same screen.
                    message = try await OneAtATime.chrome.run { @MainActor in
                        let done: Result<String, Error>
                        do {
                            done = .success(Self.text(try await store.syncWorkbookOnline(
                                id, date: date, download: { try await MeetingWorkbookWeb.download($0).data },
                                type: { try await MeetingWorkbookWeb.type($0, on: sheet, at: $1, named: name) })))
                        } catch { done = .failure(error) }
                        await MeetingWorkbookWeb.close()
                        return done
                    }.get()
                } catch {
                    message = error.localizedDescription
                    failed = true
                }
            }
            return
        }
        do {
            message = Self.text(try store.syncWorkbook(series.id, write: true, date: date))
            failed = false
        } catch {
            message = error.localizedDescription
            failed = true
        }
    }

    static func text(_ report: MeetingWorkbook.Report) -> String {
        var lines = [report.changed + report.added == 0
            ? String(localized: "The Excel file is already up to date.")
            : String(localized: "Excel file updated: \(report.changed) changed, \(report.added) added.")]
        if report.kept > 0 { lines.append(String(localized: "\(report.kept) items do not belong on this tab and stay in Amsi Lab.")) }
        return (lines + report.skipped).joined(separator: " ")
    }
}

/// The "Actions" tab of a meeting: link to a series, review proposals, see the series' list.
struct MeetingActionsPane: View {
    let record: AudioTranscriptionRecord
    @ObservedObject var library: AudioCaptureLibrary
    @ObservedObject var store: MeetingActionStore
    @State private var newSeriesName = ""
    @State private var asksForSeriesName = false

    private var linked: MeetingSeries? { store.seriesContaining(recordID: record.id) }
    /// The changes for the list. The mails and the next meeting are on the "Drafts" tab.
    private var pending: [MeetingProposal] { store.proposals(for: record.id).filter { $0.decision == .pending && !$0.isDraft } }
    private var suggestion: MeetingSeries? {
        guard linked == nil else { return nil }
        return store.suggestedSeries(for: record, speakerNames: Array((record.diarization?.speakerNames ?? [:]).values))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                seriesBar
                if store.extractingRecordIDs.contains(record.id) {
                    ProgressView("Looking for actions and decisions…").controlSize(.small)
                }
                if !pending.isEmpty { proposalList }
                if let linked {
                    Text(linked.name).font(.headline)
                    MeetingWorkbookBar(series: linked, store: store, date: record.recordedAt) {
                        pending.forEach { store.accept($0.id, recordTitle: record.displayTitle) }
                    }
                    MeetingItemsTable(seriesID: linked.id, store: store, minHeight: 220)
                } else if pending.isEmpty && !store.extractingRecordIDs.contains(record.id) {
                    Text("No action list yet. Link this meeting to a series, or find actions to start a new list.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .alert("New action list", isPresented: $asksForSeriesName) {
            TextField("Name, e.g. Weekly team meeting", text: $newSeriesName)
            Button("Create") {
                let created = store.createSeries(named: newSeriesName.isEmpty ? record.displayTitle : newSeriesName,
                                                 applicationName: record.applicationName)
                store.link(recordID: record.id, to: created.id)
                newSeriesName = ""
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var seriesBar: some View {
        HStack(spacing: 8) {
            if let suggestion {
                Text("Same series as “\(suggestion.name)”?").font(.callout)
                Button("Link") { link(suggestion.id) }.buttonStyle(.borderedProminent).controlSize(.small)
            }
            Menu(linked == nil ? "Link to action list" : "Action list: \(linked?.name ?? "")") {
                ForEach(store.series) { series in
                    Button(series.name) { link(series.id) }
                }
                Divider()
                Button("New action list…") { newSeriesName = record.displayTitle; asksForSeriesName = true }
            }
            .fixedSize()
            Spacer()
            Button {
                library.extractActions(for: record)
            } label: {
                Label(linked == nil ? "Find actions" : "Check against list", systemImage: "checklist")
            }
            .disabled(store.extractingRecordIDs.contains(record.id) || record.transcript.isEmpty)
        }
    }

    private func link(_ seriesID: String) {
        store.link(recordID: record.id, to: seriesID)
        // Re-read the meeting against the open items of the list it now belongs to.
        library.extractActions(for: record)
    }

    private var proposalList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Suggested changes").font(.headline)
                Spacer()
                Button("Accept all") { pending.forEach { store.accept($0.id, recordTitle: record.displayTitle) } }
            }
            ForEach(pending) { proposal in
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(proposal.summary(items: linked?.items ?? [])).font(.callout)
                        Text("“\(proposal.quote)”").font(.caption).italic().foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Accept") { store.accept(proposal.id, recordTitle: record.displayTitle) }.controlSize(.small)
                    Button("Reject") { store.reject(proposal.id) }.controlSize(.small)
                }
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

/// Editable table of one series' actions and decisions.
struct MeetingItemsTable: View {
    let seriesID: String
    @ObservedObject var store: MeetingActionStore
    var minHeight: CGFloat = 300
    @State private var statusFilter: MeetingItem.Status?
    @State private var editing: MeetingItem?

    private var items: [MeetingItem] {
        (store.series.first { $0.id == seriesID }?.items ?? []).filter { statusFilter == nil || $0.status == statusFilter }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Status", selection: $statusFilter) {
                    Text("All").tag(MeetingItem.Status?.none)
                    ForEach(MeetingItem.Status.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }
                .fixedSize()
                Spacer()
                Button { editing = MeetingItem(kind: .action, text: "") } label: { Label("Add", systemImage: "plus") }
            }
            Table(items) {
                TableColumn("Type") { item in Text(item.kind == .action ? "Action" : "Decision") }.width(70)
                TableColumn("Item") { item in Text(item.text).lineLimit(3).help(item.sourceQuote ?? "") }
                TableColumn("Owner") { item in Text(item.owner ?? "") }.width(110)
                TableColumn("Due") { item in Text(item.due ?? "") }.width(90)
                TableColumn("Status") { item in
                    Picker("", selection: Binding(get: { item.status }, set: { status in
                        var changed = item
                        changed.status = status
                        changed.history.append(.init(at: Date(), recordID: nil, summary: "status \(status.rawValue) (manual)"))
                        store.updateItem(changed, in: seriesID)
                    })) {
                        ForEach(MeetingItem.Status.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                }.width(120)
                TableColumn("Remark") { item in Text(item.remark ?? "").lineLimit(3) }
            }
            .contextMenu(forSelectionType: MeetingItem.ID.self) { ids in
                if let id = ids.first, let item = items.first(where: { $0.id == id }) {
                    Button("Edit…") { editing = item }
                    Button("Delete", role: .destructive) { store.deleteItem(id, in: seriesID) }
                }
            } primaryAction: { ids in
                editing = ids.first.flatMap { id in items.first { $0.id == id } }
            }
            .frame(minHeight: minHeight)
        }
        .sheet(item: $editing) { item in
            MeetingItemEditor(item: item) { saved in
                if store.series.first(where: { $0.id == seriesID })?.items.contains(where: { $0.id == saved.id }) == true {
                    store.updateItem(saved, in: seriesID)
                } else if !saved.text.isEmpty {
                    store.addItem(saved, to: seriesID)
                }
                editing = nil
            } onCancel: { editing = nil }
        }
    }
}

private struct MeetingItemEditor: View {
    @State var item: MeetingItem
    let onSave: (MeetingItem) -> Void
    let onCancel: () -> Void

    var body: some View {
        Form {
            Picker("Type", selection: $item.kind) {
                Text("Action").tag(MeetingItem.Kind.action)
                Text("Decision").tag(MeetingItem.Kind.decision)
            }
            TextField("Item", text: $item.text, axis: .vertical)
            TextField("Owner", text: Binding(get: { item.owner ?? "" }, set: { item.owner = $0.isEmpty ? nil : $0 }))
            TextField("Due (YYYY-MM-DD)", text: Binding(get: { item.due ?? "" }, set: { item.due = $0.isEmpty ? nil : $0 }))
            Picker("Status", selection: $item.status) {
                ForEach(MeetingItem.Status.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            TextField("Remark", text: Binding(get: { item.remark ?? "" }, set: { item.remark = $0.isEmpty ? nil : $0 }), axis: .vertical)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Save") { onSave(item) }.keyboardShortcut(.defaultAction)
                    .disabled(item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

/// All action lists: pick a series, edit it, import from or export to CSV/xlsx.
struct MeetingActionListsView: View {
    @ObservedObject var store: MeetingActionStore
    @ObservedObject var analytics: AudioAnalyticsStore
    @State private var selectedID: String?
    @State private var errorMessage: String?
    @State private var linking: MeetingWorkbookLinkDraft?
    @State private var asksForAddress = false
    @State private var address = ""

    /// The Word template the report of each meeting of this list is written in, while the meeting runs.
    private func reportMenu(_ series: MeetingSeries) -> some View {
        let templates = DocumentStudioStore.shared.library.templates.filter { $0.format == .word }
        let chosen = templates.first { $0.id == series.reportTemplate }
        return HStack(spacing: 8) {
            Menu(chosen.map { String(localized: "Report template: \($0.name)") } ?? String(localized: "Report template: none")) {
                Button("None") { store.setReportTemplate(nil, for: series.id) }
                ForEach(templates) { template in
                    Button(template.name) { store.setReportTemplate(template.id, for: series.id) }
                }
            }
            .fixedSize()
            Text(templates.isEmpty ? "Add a Word template in Documents to get a report of each meeting."
                 : "A report in this template grows with each meeting of this list.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // The newest list first: after a meeting that is the list it just made.
    private var selected: MeetingSeries? { store.series.first { $0.id == (selectedID ?? store.series.last?.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("Action list", selection: Binding(get: { selected?.id }, set: { selectedID = $0 })) {
                    ForEach(store.series) { Text($0.name).tag(Optional($0.id)) }
                }
                .fixedSize()
                Button { selectedID = store.createSeries(named: String(localized: "New action list")).id } label: { Label("New", systemImage: "plus") }
                Spacer()
                Button("Link to Excel file…", action: chooseWorkbook)
                if MeetingWorkbookWeb.offered { Button("Link to SharePoint file…") { asksForAddress = true } }
                Button("Import…", action: importList)
                Menu("Export") {
                    Button("Excel (.xlsx)…") { export(xlsx: true) }
                    Button("CSV…") { export(xlsx: false) }
                }
                .fixedSize()
                .disabled(selected == nil)
                if let selected {
                    Button(role: .destructive) { store.deleteSeries(selected.id); selectedID = nil } label: { Image(systemName: "trash") }
                        .help("Delete this action list")
                        .accessibilityLabel("Delete this action list")
                }
            }
            if let selected {
                MeetingWorkbookBar(series: selected, store: store)
                reportMenu(selected)
                MeetingItemsTable(seriesID: selected.id, store: store)
            } else {
                Text("No action lists yet. Each meeting gets one once its summary is ready. You can also import an existing list.")
                    .foregroundStyle(.secondary)
            }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red).font(.caption) }
        }
        .padding(20)
        .sheet(item: $linking) { draft in
            MeetingWorkbookLinkEditor(tabs: draft.tabs, link: draft.link) { link in
                linking = nil
                do {
                    selectedID = try store.createSeries(linkedTo: link).id
                    errorMessage = nil
                } catch {
                    errorMessage = error.localizedDescription
                }
            } onCancel: { linking = nil }
        }
        .alert("Link to SharePoint file", isPresented: $asksForAddress) {
            TextField("Address of the Excel file", text: $address)
            Button("Fetch", action: fetchWorkbook)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Amsi fetches the file in its own Chrome window, with your session there.")
        }
    }

    private func fetchWorkbook() {
        guard let url = URL(string: address.trimmed), ["http", "https"].contains(url.scheme ?? "") else { return }
        Task {
            let fetched = try? await OneAtATime.chrome.run { @MainActor () -> Result<(data: Data, name: String), Error> in
                let fetched: Result<(data: Data, name: String), Error>
                do { fetched = .success(try await MeetingWorkbookWeb.download(url)) } catch { fetched = .failure(error) }
                await MeetingWorkbookWeb.close()
                return fetched
            }
            do {
                guard let file = try fetched?.get() else { return }
                let copy = store.copyURL(named: file.name)
                try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.data.write(to: copy)
                try propose(file.data, path: copy.path, url: url.absoluteString)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func propose(_ data: Data, path: String, url: String? = nil) throws {
        let tabs = try MeetingWorkbook.tabs(of: data)
        guard let first = tabs.first else { throw DocumentTextExtractionError.invalidDocument }
        // No row that looks like a header: the first tab is shown, to point the columns out by hand.
        var link = MeetingWorkbook.proposal(for: tabs, path: path) ?? MeetingWorkbookLink(
            path: path, sheet: first.name, headerRow: 1, columns: MeetingWorkbook.columns(in: first.grid, headerRow: 1))
        link.url = url
        linking = MeetingWorkbookLinkDraft(tabs: tabs, link: link)
        errorMessage = nil
    }

    private func chooseWorkbook() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try propose(Data(contentsOf: url), path: url.path)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func importList() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, UTType(filenameExtension: "xlsx") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                let data = try Data(contentsOf: url)
                let rows = url.pathExtension.lowercased() == "xlsx"
                    ? try await MeetingActionsSpreadsheet.xlsxRows(data: data, filename: url.lastPathComponent)
                    : MeetingActionsSpreadsheet.parseCSV(String(decoding: data, as: UTF8.self))
                let items = MeetingActionsSpreadsheet.items(from: rows)
                guard !items.isEmpty else {
                    errorMessage = String(localized: "No rows found. The first row needs a column such as Action, Item or Actie.")
                    return
                }
                let target = selected ?? store.createSeries(named: url.deletingPathExtension().lastPathComponent)
                store.importItems(items, into: target.id)
                selectedID = target.id
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func export(xlsx: Bool) {
        guard let selected else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = selected.name + (xlsx ? ".xlsx" : ".csv")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let rows = MeetingActionsSpreadsheet.rows(selected.items) { id in analytics.record(withID: id)?.displayTitle }
        do {
            if xlsx { try MeetingActionsSpreadsheet.writeXLSX(rows, to: url) }
            else { try MeetingActionsSpreadsheet.csv(rows).write(to: url, atomically: true, encoding: .utf8) }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// A file that was chosen, with what the app thinks its columns are, waiting for the user to confirm.
private struct MeetingWorkbookLinkDraft: Identifiable {
    let id = UUID()
    let tabs: [MeetingWorkbook.Tab]
    let link: MeetingWorkbookLink
}

/// Asked once for a file: which tab holds the list, where its header is, and which column holds what.
private struct MeetingWorkbookLinkEditor: View {
    let tabs: [MeetingWorkbook.Tab]
    @State var link: MeetingWorkbookLink
    let onLink: (MeetingWorkbookLink) -> Void
    let onCancel: () -> Void

    private var grid: MeetingWorkbook.Grid { tabs.first { $0.name == link.sheet }?.grid ?? [:] }
    private var columns: [Int] {
        Array(1...max(1, min(40, grid.filter { $0.key >= link.headerRow }.values.flatMap(\.keys).max() ?? 1)))
    }
    private var rowCount: Int {
        guard let column = link.column(.text) else { return 0 }
        return grid.filter { $0.key > link.headerRow && $0.value[column] != nil }.count
    }

    var body: some View {
        Form {
            Text("Which column holds what?").font(.headline)
            Picker("Tab", selection: $link.sheet) {
                ForEach(tabs.map(\.name), id: \.self) { Text($0) }
            }
            Stepper("Header on row \(link.headerRow)", value: $link.headerRow, in: 1...200)
            ForEach(MeetingWorkbookLink.Role.allCases, id: \.self) { role in
                Picker(role.title, selection: Binding(get: { link.columns[role.rawValue] }, set: { link.columns[role.rawValue] = $0 })) {
                    Text("None").tag(Int?.none)
                    ForEach(columns, id: \.self) { column in
                        Text([MeetingActionsSpreadsheet.columnName(column - 1), grid[link.headerRow]?[column]].compactMap { $0 }.joined(separator: " · "))
                            .tag(Optional(column))
                    }
                }
            }
            Text("\(rowCount) rows with an action").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Link") { onLink(MeetingWorkbook.named(link, in: grid)) }.keyboardShortcut(.defaultAction)
                    .disabled(rowCount == 0)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onChange(of: link.sheet) { _, _ in
            let found = MeetingWorkbook.proposal(for: tabs.filter { $0.name == link.sheet }, path: link.path)
            link.headerRow = found?.headerRow ?? 1
            link.columns = MeetingWorkbook.columns(in: grid, headerRow: link.headerRow)
        }
        .onChange(of: link.headerRow) { _, _ in link.columns = MeetingWorkbook.columns(in: grid, headerRow: link.headerRow) }
    }
}
