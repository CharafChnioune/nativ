import AppKit
import SwiftUI

extension MeetingProposal {
    /// One line for the screen. `items` are those of the meeting's list. The English wording that is kept in an
    /// item's history is `MeetingActionStore.describe`.
    func summary(items: [MeetingItem]) -> String {
        switch change {
        case .add(let kind, let text, _, _):
            return kind == .action ? String(localized: "New action: \(text)") : String(localized: "New decision: \(text)")
        case .update(let itemID, let status, let owner, let due, let remark):
            let changes = [status.map { String(localized: "status \($0.title.lowercased())") }, owner.map { String(localized: "owner \($0)") },
                           due.map { String(localized: "due \($0)") }, remark.map { String(localized: "remark: \($0)") }]
                .compactMap { $0 }.joined(separator: ", ")
            guard let item = items.first(where: { $0.id == itemID }) else { return changes }
            return "\(item.text): \(changes)"
        case .mail(let to, let subject, _):
            return String(localized: "Mail to \(to): \(subject)")
        case .followUp(let day, let time):
            return String(localized: "Next meeting: \(day)") + (time.map { " " + $0 } ?? "")
        }
    }
}

/// The drafts of one meeting: the mails, the next meeting and the report. The user reads them and sends them from
/// Outlook; the app sends nothing.
struct MeetingDraftsList: View {
    let recordID: String
    let title: String
    let date: Date
    let duration: TimeInterval
    let owner: String
    @ObservedObject var store: MeetingActionStore
    /// An address that is being typed, by the mail's id.
    @State private var typed: [String: String] = [:]
    @State private var copied: String?

    private var proposals: [MeetingProposal] { store.proposals(for: recordID) }
    private var mails: [MeetingMail] { store.mails(for: recordID, title: title, date: date, owner: owner) }
    private var next: MeetingFollowUp? { MeetingConcepts.followUp(from: proposals, start: date, duration: duration) }
    private var report: UUID? {
        store.drafts[recordID]?.report.flatMap { id in DocumentStudioStore.shared.library.documents.contains { $0.id == id } ? id : nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if mails.isEmpty && next == nil && report == nil {
                Text("No drafts. A mail appears here for each person who got an action, and for a mail you promised in the meeting.")
                    .foregroundStyle(.secondary)
            }
            if let problem = store.drafts[recordID]?.problem { Text(problem).font(.callout).foregroundStyle(.orange) }
            ForEach(mails) { mail in card { row(mail) } }
            if let next {
                card {
                    Label("Next meeting", systemImage: "calendar").font(.headline)
                    Text(next.start.formatted(date: .complete, time: .shortened) + " – " + next.end.formatted(date: .omitted, time: .shortened))
                    Text("“\(next.quote)”").font(.caption).italic().foregroundStyle(.secondary)
                    // An invitation has no draft in Outlook: saving it sends it. So it opens filled in, for the user to send.
                    HStack {
                        Button("Open in Outlook calendar") {
                            NSWorkspace.shared.open(MeetingConcepts.calendarAddress(
                                subject: title.isEmpty ? String(localized: "Next meeting") : title, next, body: ""))
                        }
                        Button("Remove") { remove { if case .followUp = $0 { return true }; return false } }
                    }
                }
            }
            if let report {
                card {
                    Label("Report", systemImage: "doc.text").font(.headline)
                    Text("The report of this meeting is in Documents. It was checked against the transcript after the meeting.")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("Open report in Word") { DocumentStudioStore.shared.openFile(report) }
                }
            }
        }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func row(_ mail: MeetingMail) -> some View {
        HStack {
            Label(mail.to, systemImage: "envelope").font(.headline)
            Spacer()
            Text(state(of: mail)).font(.caption).foregroundStyle(.secondary)
        }
        if !mail.dropped {
            // Never a guessed address: the user fills it in, changes it or takes it away, or picks the person in Outlook.
            HStack {
                TextField("E-mail address", text: Binding(get: { typed[mail.id] ?? mail.address ?? "" }, set: { typed[mail.id] = $0 }))
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 280)
                    .accessibilityLabel("E-mail address of \(mail.to)")
                Button("Save") {
                    store.setAddress(typed[mail.id] ?? "", for: mail.to, recordID: recordID)
                    typed[mail.id] = nil
                }
                .disabled(!savable(typed[mail.id], for: mail))
                if mail.address == nil { Text("No address known: choose the receiver.").font(.caption).foregroundStyle(.secondary) }
            }
        }
        if !mail.subject.isEmpty { Text(mail.subject).font(.callout.weight(.semibold)) }
        Text(mail.body).font(.callout).textSelection(.enabled)
        if !mail.dropped {
            HStack {
                Button("Open in Outlook") { NSWorkspace.shared.open(MeetingConcepts.composeAddress(mail)) }
                Button(copied == mail.id ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(mail.subject + "\n\n" + mail.body, forType: .string)
                    copied = mail.id
                }
                // A mail for someone's actions goes when those actions are rejected on the Actions tab.
                if mail.id.hasPrefix("promise:") {
                    Button("Remove") { remove { if case .mail(let to, _, _) = $0 { return "promise:" + MeetingConcepts.key(to) == mail.id }; return false } }
                }
            }
        }
    }

    /// Not wanted: the draft goes, and a later check of the meeting does not bring it back.
    private func remove(_ matches: (MeetingProposal.Change) -> Bool) {
        for proposal in proposals where proposal.decision != .rejected && matches(proposal.change) { store.reject(proposal.id) }
    }

    /// Another address than the one that stands there, and one plain address or none.
    private func savable(_ typed: String?, for mail: MeetingMail) -> Bool {
        guard let typed = typed?.trimmed.lowercased(), typed != mail.address ?? "" else { return false }
        return typed.isEmpty || MeetingConcepts.plausible(typed)
    }

    private func state(of mail: MeetingMail) -> String {
        if mail.dropped { return String(localized: "Dropped: throw the draft away in Outlook") }
        guard let drafts = store.drafts[recordID], let placed = drafts.placed[mail.id] else { return String(localized: "Only here") }
        // The receiver of a draft in Outlook is not rewritten: a wrong one there is the user's to correct.
        if let to = drafts.placedTo?[mail.id], to != mail.address ?? "" {
            return String(localized: "The draft in Outlook has another receiver: correct it there")
        }
        return placed == mail.body ? String(localized: "In Outlook") : String(localized: "The draft in Outlook differs: use this text")
    }
}

/// The "Drafts" tab of a recording.
struct MeetingDraftsPane: View {
    let record: AudioTranscriptionRecord
    @ObservedObject var library: AudioCaptureLibrary
    @ObservedObject var store: MeetingActionStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Read the drafts, then send them from Outlook. Amsi Lab sends nothing.").font(.callout).foregroundStyle(.secondary)
                // The name and the start the meeting had while it ran, so its mails stay as they were placed.
                let duration = record.durationSeconds ?? 3_600
                MeetingDraftsList(
                    recordID: record.id, title: store.drafts[record.id]?.title ?? record.displayTitle,
                    date: store.drafts[record.id]?.started ?? record.recordedAt.addingTimeInterval(-duration),
                    duration: duration, owner: library.speakerNaming.ownerName, store: store)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// What the app found so far in the meeting that is being recorded.
struct MeetingLivePanel: View {
    @ObservedObject var library: AudioCaptureLibrary
    @ObservedObject var live: MeetingLive
    @ObservedObject var store: MeetingActionStore

    var body: some View {
        if let recordID = live.recordID {
            let linked = store.seriesContaining(recordID: recordID)
            let found = store.proposals(for: recordID).filter { $0.decision == .pending && !$0.isDraft }
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text("During this meeting").font(.headline)
                    if live.working { ProgressView().controlSize(.small).accessibilityLabel("Reading what was said") }
                    Spacer()
                    // Not opened by itself: in a meeting the screen may be shared.
                    if MeetingMailWeb.offered { Button("Show Amsi's screen") { AmsiScreen.shared.show() } }
                    Menu(linked == nil ? "Link to action list" : "Action list: \(linked?.name ?? "")") {
                        ForEach(store.series) { series in
                            Button(series.name) { library.linkLive(to: series.id) }
                        }
                    }
                    .fixedSize()
                }
                if let problem = live.problem { Text(problem).font(.callout).foregroundStyle(.orange) }
                if found.isEmpty {
                    Text(live.turns == 0 ? "Listening. What is found appears here." : "Nothing for the action list yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(found) { proposal in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(proposal.summary(items: linked?.items ?? [])).font(.callout)
                        Text("“\(proposal.quote)”").font(.caption).italic().foregroundStyle(.secondary)
                    }
                }
                if linked != nil, linked?.reportTemplate == nil {
                    Text("No report: choose a report template for this list under Action Lists.").font(.caption).foregroundStyle(.secondary)
                }
                MeetingDraftsList(recordID: recordID, title: live.title, date: live.started,
                                  duration: max(900, Date().timeIntervalSince(live.started)), owner: live.owner, store: store)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}
