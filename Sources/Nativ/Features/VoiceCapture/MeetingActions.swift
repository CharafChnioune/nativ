import Foundation

/// One row of a meeting series' action and decision list.
struct MeetingItem: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case action, decision }
    enum Status: String, Codable, CaseIterable, Sendable { case open, inProgress = "in_progress", done, dropped }
    struct Change: Codable, Equatable, Sendable {
        let at: Date
        let recordID: String?
        let summary: String
    }
    /// Where the item sits in its list's Excel file, and what the app last read or wrote in each column there.
    struct Place: Codable, Equatable, Sendable {
        var row: Int
        var seen: [String: String]
    }

    var id = UUID().uuidString
    var kind: Kind
    var text: String
    var owner: String?
    var due: String?  // ISO date (yyyy-MM-dd) or nil
    var status: Status = .open
    var remark: String?
    var sourceRecordID: String?
    var sourceQuote: String?
    var updatedAt = Date()
    var history: [Change] = []
    var place: Place?
}

/// A change the model proposes from one meeting. See `MeetingActionStore.receive` for when it applies by itself.
struct MeetingProposal: Codable, Equatable, Identifiable, Sendable {
    enum Decision: String, Codable, Sendable { case pending, accepted, rejected }
    enum Change: Codable, Equatable, Sendable {
        case add(kind: MeetingItem.Kind, text: String, owner: String?, due: String?)
        case update(itemID: String, status: MeetingItem.Status?, owner: String?, due: String?, remark: String?)
        /// Drafts, not list items: a mail the owner of this Mac promised in the meeting, and the next meeting that
        /// was agreed on (day as yyyy-MM-dd, time as HH:mm). They wait on the "Drafts" tab; the list never takes them.
        case mail(to: String, subject: String, body: String)
        case followUp(day: String, time: String?)
    }

    var isDraft: Bool {
        switch change {
        case .mail, .followUp: true
        case .add, .update: false
        }
    }

    var id = UUID().uuidString
    let recordID: String
    let change: Change
    let quote: String
    var decision: Decision = .pending
}

struct MeetingSeries: Codable, Equatable, Identifiable, Sendable {
    var id = UUID().uuidString
    var name: String
    var items: [MeetingItem] = []
    var recordIDs: [String] = []
    var applicationName: String?
    /// The Excel file the list lives in, when it was linked to one.
    var workbook: MeetingWorkbookLink?
    /// The e-mail address of a person in this list, by name in lower case: what the user filled in or the calendar gave.
    var addresses: [String: String]?
    /// The template of Documents that a report of each meeting of this list is written in.
    var reportTemplate: UUID?
}

/// What the app keeps about the drafts of one meeting.
struct MeetingDrafts: Codable, Equatable, Sendable {
    /// The document that grew with the meeting.
    var report: UUID?
    /// The text of each mail as Amsi put it in Outlook, by the mail's id.
    var placed: [String: String] = [:]
    /// The receiver each of those mails had then, empty for none.
    var placedTo: [String: String]?
    /// Addresses the invitation of this meeting gave, by name in lower case. An empty one marks a name that came
    /// with no single address.
    var addresses: [String: String] = [:]
    /// Addresses the user filled in on a draft of this meeting. They win for this meeting only.
    var chosen: [String: String]?
    /// Why the mails did not get to Outlook, the last time that was tried.
    var problem: String?
    /// The meeting's name while it ran. The mails keep it, so one that stands in Outlook is not written again
    /// when the recording gets another title.
    var title: String?
    /// When the meeting started: a next meeting without a named time gets this time of day.
    var started: Date?
}

@MainActor
final class MeetingActionStore: ObservableObject {
    static let shared = MeetingActionStore()

    @Published private(set) var series: [MeetingSeries] = []
    @Published private(set) var proposals: [MeetingProposal] = []
    @Published private(set) var extractingRecordIDs = Set<String>()
    /// By recording.
    @Published private(set) var drafts: [String: MeetingDrafts] = [:]
    private let storageURL: URL

    private struct Storage: Codable {
        let version: Int
        let series: [MeetingSeries]
        let proposals: [MeetingProposal]
        var drafts: [String: MeetingDrafts]?
    }

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? Self.defaultStorageURL
        if let data = try? Data(contentsOf: self.storageURL),
           let storage = try? JSONDecoder().decode(Storage.self, from: data) {
            series = storage.series
            proposals = storage.proposals
            drafts = storage.drafts ?? [:]
        }
    }

    // MARK: Series

    func seriesContaining(recordID: String) -> MeetingSeries? {
        series.first { $0.recordIDs.contains(recordID) }
    }

    @discardableResult
    func createSeries(named name: String, applicationName: String? = nil) -> MeetingSeries {
        let created = MeetingSeries(name: name.trimmingCharacters(in: .whitespacesAndNewlines), applicationName: applicationName)
        series.append(created)
        save()
        return created
    }

    func link(recordID: String, to seriesID: String) {
        for index in series.indices { series[index].recordIDs.removeAll { $0 == recordID } }
        guard let index = series.firstIndex(where: { $0.id == seriesID }) else { return save() }
        series[index].recordIDs.append(recordID)
        save()
    }

    /// A recording that was deleted takes its proposals and drafts with it.
    func removeRecord(_ recordID: String) {
        for index in series.indices { series[index].recordIDs.removeAll { $0 == recordID } }
        proposals.removeAll { $0.recordID == recordID }
        drafts[recordID] = nil
        save()
    }

    func setReportTemplate(_ template: UUID?, for seriesID: String) {
        guard let index = series.firstIndex(where: { $0.id == seriesID }) else { return }
        series[index].reportTemplate = template
        save()
    }

    /// Changes what the app keeps about a meeting's drafts.
    func updateDrafts(of recordID: String, _ change: (inout MeetingDrafts) -> Void) {
        var kept = drafts[recordID] ?? MeetingDrafts()
        change(&kept)
        guard kept != drafts[recordID] else { return }
        drafts[recordID] = kept
        save()
    }

    /// The draft mails of a meeting as they are now.
    func mails(for recordID: String, title: String, date: Date, owner: String) -> [MeetingMail] {
        MeetingConcepts.mails(
            from: proposals(for: recordID), items: seriesContaining(recordID: recordID)?.items ?? [], title: title, date: date,
            owner: owner, addresses: drafts[recordID]?.addresses ?? [:],
            known: seriesContaining(recordID: recordID)?.addresses ?? [:], chosen: drafts[recordID]?.chosen ?? [:],
            placed: Set((drafts[recordID]?.placed ?? [:]).keys))
    }

    /// An address the user filled in on a draft. It wins for this meeting, and stays with the meeting's list as
    /// what is known of that name in a next one. Empty takes it away from both. Anything that is not one plain
    /// address is not kept.
    func setAddress(_ address: String, for name: String, recordID: String) {
        let key = MeetingConcepts.key(name), address = address.trimmed.lowercased()
        guard !key.isEmpty, address.isEmpty || MeetingConcepts.plausible(address) else { return }
        if let index = series.firstIndex(where: { $0.recordIDs.contains(recordID) }) {
            series[index].addresses = (series[index].addresses ?? [:]).merging([key: address]) { $1 }.filter { !$0.value.isEmpty }
        }
        updateDrafts(of: recordID) { $0.chosen = ($0.chosen ?? [:]).merging([key: address]) { $1 }.filter { !$0.value.isEmpty } }
    }

    func deleteSeries(_ seriesID: String) {
        guard let removed = series.first(where: { $0.id == seriesID }) else { return }
        series.removeAll { $0.id == seriesID }
        let itemIDs = Set(removed.items.map(\.id))
        proposals.removeAll {
            if case .update(let itemID, _, _, _, _) = $0.change { return itemIDs.contains(itemID) }
            return false
        }
        save()
    }

    /// Best existing series for a recording: same app, shared title words and known speakers.
    /// Explainable, model-free scoring; returns nil when nothing clearly matches.
    func suggestedSeries(for record: AudioTranscriptionRecord, speakerNames: [String]) -> MeetingSeries? {
        suggestedSeries(title: record.title, applicationName: record.applicationName, speakerNames: speakerNames)
    }

    /// The same for a meeting that is still running: its title and names are the calendar's.
    func suggestedSeries(title: String?, applicationName: String?, speakerNames: [String]) -> MeetingSeries? {
        let words = Self.titleWords(title)
        let names = Set(speakerNames.map { $0.lowercased() })
        let scored = series.compactMap { candidate -> (MeetingSeries, Int)? in
            var score = 0
            if let app = applicationName, app == candidate.applicationName { score += 1 }
            score += 2 * Self.titleWords(candidate.name).intersection(words).count
            let owners = Set(candidate.items.compactMap { $0.owner?.lowercased() })
            score += names.intersection(owners).count
            return score >= 2 ? (candidate, score) : nil
        }
        return scored.max { $0.1 < $1.1 }?.0
    }

    static func titleWords(_ title: String?) -> Set<String> {
        let ignored: Set<String> = ["meeting", "recording", "vergadering", "overleg", "call", "the", "de", "het", "en", "and"]
        return Set((title ?? "").lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count > 2 && !ignored.contains($0) })
    }

    // MARK: Items

    func addItem(_ item: MeetingItem, to seriesID: String) {
        guard let index = series.firstIndex(where: { $0.id == seriesID }) else { return }
        series[index].items.append(item)
        save()
    }

    func updateItem(_ item: MeetingItem, in seriesID: String) {
        guard let s = series.firstIndex(where: { $0.id == seriesID }),
              let i = series[s].items.firstIndex(where: { $0.id == item.id }) else { return }
        var updated = item
        updated.updatedAt = Date()
        series[s].items[i] = updated
        save()
    }

    func deleteItem(_ itemID: String, in seriesID: String) {
        guard let s = series.firstIndex(where: { $0.id == seriesID }) else { return }
        series[s].items.removeAll { $0.id == itemID }
        save()
    }

    func importItems(_ items: [MeetingItem], into seriesID: String) {
        guard let index = series.firstIndex(where: { $0.id == seriesID }) else { return }
        series[index].items += items
        save()
    }

    // MARK: Excel file

    /// A new list that lives in an Excel file: its rows become the items.
    @discardableResult
    func createSeries(linkedTo link: MeetingWorkbookLink) throws -> MeetingSeries {
        var created = MeetingSeries(name: URL(fileURLWithPath: link.path).deletingPathExtension().lastPathComponent)
        created.workbook = link
        series.append(created)
        do {
            try syncWorkbook(created.id, write: false)
        } catch {
            series.removeAll { $0.id == created.id }
            throw error
        }
        return series.first { $0.id == created.id } ?? created
    }

    /// Reads the list's Excel file again and, with `write`, puts the list's own changes in it. The file as it was
    /// is copied first, beside the app's data and not beside the file: that folder may be shared with colleagues.
    @discardableResult
    func syncWorkbook(_ seriesID: String, write: Bool, date: Date = Date()) throws -> MeetingWorkbook.Report {
        guard let s = series.firstIndex(where: { $0.id == seriesID }), let link = series[s].workbook else { return .init() }
        let url = URL(fileURLWithPath: link.path)
        if write, MeetingWorkbook.isOpenInExcel(url) {
            throw DocumentProblem(String(localized: "The file is open in Excel. Close it there, then update the list again."))
        }
        let data = try Data(contentsOf: url)
        let result = try MeetingWorkbook.sync(series[s].items, with: data, link: link, write: write, date: date)
        if let changed = result.data {
            let backups = storageURL.deletingLastPathComponent()
                .appendingPathComponent("Meeting Action Backups", isDirectory: true).appendingPathComponent(seriesID, isDirectory: true)
            // Named by the moment of writing, not by the meeting's day: a second update from one meeting keeps the first copy.
            try MeetingWorkbook.backUp(data, named: url.lastPathComponent, in: backups)
            try changed.write(to: url, options: .atomic)
        }
        series[s].items = result.items
        series[s].workbook = result.link
        // A suggestion for a row that left the file has nothing to change any more.
        let itemIDs = Set(result.items.map(\.id)), recordIDs = Set(series[s].recordIDs)
        proposals.removeAll {
            if case .update(let itemID, _, _, _, _) = $0.change, $0.decision == .pending, recordIDs.contains($0.recordID) {
                return !itemIDs.contains(itemID)
            }
            return false
        }
        save()
        return result.report
    }

    /// The same round for a list whose file is on SharePoint. A fresh copy is fetched, the changes are typed into
    /// the file there (never uploaded: that would undo what a colleague typed meanwhile) and a second copy shows
    /// which of them arrived. What did not arrive stays waiting in the list.
    func syncWorkbookOnline(
        _ seriesID: String, date: Date = Date(),
        download: (URL) async throws -> Data, type: ([TemplateCell], URL) async throws -> Void
    ) async throws -> MeetingWorkbook.Report {
        guard let link = series.first(where: { $0.id == seriesID })?.workbook, let address = link.url.flatMap(URL.init(string:)) else {
            return .init()
        }
        let before = try await download(address)
        let original = series.first { $0.id == seriesID }?.items ?? []
        let planned = try MeetingWorkbook.sync(original, with: before, link: link, write: true, date: date)
        var report = planned.report
        var after = before
        if !planned.cells.isEmpty {
            let backups = storageURL.deletingLastPathComponent()
                .appendingPathComponent("Meeting Action Backups", isDirectory: true).appendingPathComponent(seriesID, isDirectory: true)
            try MeetingWorkbook.backUp(before, named: URL(fileURLWithPath: link.path).lastPathComponent, in: backups)
            // Typing that stops halfway leaves the list as it was: the next round reads what did arrive from the file.
            try await type(planned.cells, address)
            after = try await download(address)
        }
        // The list as it is now (the user may have changed an item while Amsi typed) against the file as it is now:
        // every typed cell that is not there is still a change, and a cell Excel made something else of is reported.
        // shortcut: the number and the date of a new row are not compared, add them when a trial shows they get lost.
        let current = series.first { $0.id == seriesID }?.items ?? original
        let checked = try MeetingWorkbook.sync(current, with: after, link: link, write: false, date: date)
        report.skipped = checked.report.skipped
        let left = planned.cells.isEmpty ? 0 : checked.report.changed + checked.report.added
        if left > 0 {
            report.changed = max(0, report.changed - checked.report.changed)
            report.added = max(0, report.added - checked.report.added)
            report.skipped.append(String(localized: "\(left) changes did not arrive in the file on SharePoint. Look at the list there, then update again."))
        }
        guard let s = series.firstIndex(where: { $0.id == seriesID }) else { return report }
        series[s].items = checked.items
        series[s].workbook = checked.link
        try? FileManager.default.createDirectory(at: URL(fileURLWithPath: link.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try? after.write(to: URL(fileURLWithPath: link.path), options: .atomic)
        save()
        return report
    }

    /// Where the app keeps its own copy of a list that lives on SharePoint.
    func copyURL(named name: String) -> URL {
        storageURL.deletingLastPathComponent().appendingPathComponent("Meeting Action Lists", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(name)
    }

    // MARK: Proposals

    func proposals(for recordID: String) -> [MeetingProposal] {
        proposals.filter { $0.recordID == recordID }
    }

    func setExtracting(_ recordID: String, _ active: Bool) {
        if active { extractingRecordIDs.insert(recordID) } else { extractingRecordIDs.remove(recordID) }
    }

    /// A meeting in no list yet gets its own list with what was found. Once it is in a list, changes wait for
    /// review: they touch items the user already has, and checking the meeting again must not add items twice.
    func receive(_ new: [MeetingProposal], for recordID: String, recordTitle: String?, reviewFirstList: Bool = false) {
        // A draft the user removed does not come back with the next check.
        let removed = proposals.filter { $0.recordID == recordID && $0.decision == .rejected }.map(\.change)
        let new = new.filter { proposal in
            switch proposal.change {
            case .mail(let to, _, _): !removed.contains { if case .mail(let other, _, _) = $0 { return MeetingConcepts.same(other, to) }; return false }
            case .followUp(let day, _): !removed.contains { if case .followUp(day, _) = $0 { return true }; return false }
            case .add, .update: true
            }
        }
        let startsList = seriesContaining(recordID: recordID) == nil
        replacePendingProposals(new, for: recordID)
        // An imported meeting waits for the owner to accept or reject even its first proposals on the phone.
        if startsList && !reviewFirstList { new.forEach { accept($0.id, recordTitle: recordTitle) } }
    }

    /// Replaces the pending proposals of a recording; decided ones stay as history.
    func replacePendingProposals(_ new: [MeetingProposal], for recordID: String) {
        proposals.removeAll { $0.recordID == recordID && $0.decision == .pending }
        proposals += new
        save()
    }

    func reject(_ proposalID: String) {
        guard let index = proposals.firstIndex(where: { $0.id == proposalID }) else { return }
        proposals[index].decision = .rejected
        save()
    }

    /// Applies an accepted proposal to the recording's series; adds go to a new series if none is linked.
    func accept(_ proposalID: String, recordTitle: String?) {
        guard let p = proposals.firstIndex(where: { $0.id == proposalID }), proposals[p].decision == .pending,
              !proposals[p].isDraft else { return }
        let proposal = proposals[p]
        var seriesIndex = series.firstIndex { $0.recordIDs.contains(proposal.recordID) }
        if seriesIndex == nil {
            series.append(MeetingSeries(name: recordTitle ?? String(localized: "Meeting actions"), recordIDs: [proposal.recordID]))
            seriesIndex = series.count - 1
        }
        guard let s = seriesIndex else { return }
        let change = MeetingItem.Change(at: Date(), recordID: proposal.recordID, summary: Self.describe(proposal.change))
        switch proposal.change {
        case .add(let kind, let text, let owner, let due):
            // A meeting checked a second time proposes its decisions again: the list keeps one. An action that was
            // done before may come back, so only one that is still open counts as the same.
            if series[s].items.contains(where: {
                $0.kind == kind && $0.text.trimmed.caseInsensitiveCompare(text.trimmed) == .orderedSame
                    && (kind == .decision || $0.status == .open || $0.status == .inProgress)
            }) { break }
            series[s].items.append(MeetingItem(kind: kind, text: text, owner: owner, due: due,
                                               status: kind == .decision ? .done : .open,
                                               sourceRecordID: proposal.recordID, sourceQuote: proposal.quote,
                                               history: [change]))
        case .update(let itemID, let status, let owner, let due, let remark):
            guard let i = series[s].items.firstIndex(where: { $0.id == itemID }) else { return }
            if let status { series[s].items[i].status = status }
            if let owner { series[s].items[i].owner = owner }
            if let due { series[s].items[i].due = due }
            if let remark {
                let existing = series[s].items[i].remark ?? ""
                series[s].items[i].remark = existing.isEmpty ? remark : existing + "\n" + remark
            }
            series[s].items[i].updatedAt = Date()
            series[s].items[i].history.append(change)
        case .mail, .followUp:
            return
        }
        proposals[p].decision = .accepted
        save()
    }

    static func describe(_ change: MeetingProposal.Change) -> String {
        switch change {
        case .add(let kind, let text, _, _): "New \(kind.rawValue): \(text)"
        case .update(_, let status, let owner, let due, let remark):
            [status.map { "status \($0.rawValue)" }, owner.map { "owner \($0)" }, due.map { "due \($0)" }, remark.map { "remark: \($0)" }]
                .compactMap { $0 }.joined(separator: ", ")
        case .mail(let to, let subject, _): "Mail to \(to): \(subject)"
        case .followUp(let day, let time): "Next meeting: \(day)\(time.map { " " + $0 } ?? "")"
        }
    }

    // MARK: Persistence

    private func save() {
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Storage(version: 1, series: series, proposals: proposals, drafts: drafts))
                .write(to: storageURL, options: .atomic)
        } catch {
            NSLog("Nativ could not save meeting actions: %@", error.localizedDescription)
        }
    }

    private static var defaultStorageURL: URL {
        let applicationSupport = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
        return applicationSupport
            .appendingPathComponent(NativBuildIdentity.applicationSupportDirectoryName, isDirectory: true)
            .appendingPathComponent("Meeting Actions.json")
    }
}
