import AppKit
@preconcurrency import ApplicationServices
import SwiftUI

// Fork-owned views for automatic speaker names. They are inserted into the
// upstream audio screens with one line each.

enum MeetingAccessibilityAccess {
    static var isGranted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt for Accessibility. Only ever called from a switch the user flips.
    @discardableResult
    static func request() -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
}

extension MeetingSpeakerCandidate.Source {
    /// Where a name came from, in the user's words.
    func explanation(appName: String?) -> String {
        let app = appName ?? String(localized: "the meeting")
        switch self {
        case .channel: return String(localized: "spoken into your microphone")
        case .speaking: return String(localized: "marked as speaking in \(app)")
        case .captions: return String(localized: "captions in \(app)")
        case .roster: return String(localized: "the only other participant in \(app)")
        case .calendar: return String(localized: "the only other person invited")
        case .conversation: return String(localized: "mentioned in the conversation")
        case .voice: return String(localized: "sounds like this participant's known voice")
        }
    }
}

/// One line under the recording's toolbar: what was named, what needs a look.
struct MeetingSpeakerNamingBar: View {
    let record: AudioTranscriptionRecord
    @ObservedObject var library: AudioCaptureLibrary
    @ObservedObject var analytics: AudioAnalyticsStore
    @ObservedObject private var namer: MeetingSpeakerNamer
    @ObservedObject private var contexts = MeetingContextStore.shared
    let showSpeakers: () -> Void

    @State private var showsReview = false

    init(record: AudioTranscriptionRecord, library: AudioCaptureLibrary, analytics: AudioAnalyticsStore,
         showSpeakers: @escaping () -> Void) {
        self.record = record
        self.library = library
        self.analytics = analytics
        self.showSpeakers = showSpeakers
        _namer = ObservedObject(wrappedValue: library.speakerNaming)
    }

    private var pending: [MeetingSpeakerNamer.Pending] { namer.pending[record.id] ?? [] }
    private var applied: [MeetingNamingLogEntry] { namer.applied(for: record.id) }
    private var isMeeting: Bool {
        record.resolvedKind == .meeting && record.diarization?.hasCompletedTranscription == true
    }

    /// Recompute whenever the recording, its voices or the stored meeting details change.
    private var refreshKey: String {
        "\(record.id)|\(record.updatedAt.timeIntervalSinceReferenceDate)|\(contexts.revision)|\(analytics.speakerProfiles.count)"
    }

    var body: some View {
        if isMeeting {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "person.wave.2.fill")
                        .foregroundStyle(pending.isEmpty ? Color.secondary : Color.orange)
                    if !applied.isEmpty {
                        Text("Named automatically: \(applied.count)")
                    }
                    if !pending.isEmpty {
                        Text("To review: \(pending.count)")
                            .foregroundStyle(.orange)
                    }
                    if applied.isEmpty, pending.isEmpty {
                        Text("Speakers and speaking time")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(pending.isEmpty ? "Details" : "Review") { showsReview = true }
                        .controlSize(.small)
                        .popover(isPresented: $showsReview, arrowEdge: .bottom) {
                            MeetingNamingReview(record: record, library: library, namer: namer, contexts: contexts,
                                                showSpeakers: {
                                                    showsReview = false
                                                    showSpeakers()
                                                })
                        }
                        .accessibilityIdentifier("recording.speakerNames.review")
                }
                .font(.callout)
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                Divider()
            }
            .task(id: refreshKey) { namer.refresh(recordID: record.id) }
        }
    }
}

/// Suggestions to confirm, names to undo, and who spoke how long.
struct MeetingNamingReview: View {
    let record: AudioTranscriptionRecord
    @ObservedObject var library: AudioCaptureLibrary
    @ObservedObject var namer: MeetingSpeakerNamer
    @ObservedObject var contexts: MeetingContextStore
    let showSpeakers: () -> Void

    @State private var changedNames = false
    @State private var confirmsForget = false

    private var pending: [MeetingSpeakerNamer.Pending] { namer.pending[record.id] ?? [] }
    private var applied: [MeetingNamingLogEntry] { namer.applied(for: record.id) }
    private var context: MeetingContext? { contexts.context(for: record.id) }
    private var isBusy: Bool { library.processingRecordIDs.contains(record.id) }
    private var talkTime: [MeetingTalkTime.Entry] { record.diarization.map(MeetingTalkTime.compute) ?? [] }
    private var simple: [MeetingSpeakerNamer.Pending] {
        pending.filter { $0.reason == .notApplied || $0.reason == .weakEvidence }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !pending.isEmpty {
                    section("To review") {
                        ForEach(pending) { item in pendingRow(item) }
                        if simple.count > 1 {
                            Button("Use all names") {
                                changedNames = true
                                Task { await namer.confirmAll(recordID: record.id) }
                            }
                            .disabled(isBusy)
                        }
                    }
                }
                if !applied.isEmpty {
                    section("Named automatically") {
                        ForEach(applied) { entry in appliedRow(entry) }
                    }
                }
                if !talkTime.isEmpty {
                    section("Speaking time") {
                        ForEach(talkTime) { entry in talkTimeRow(entry) }
                    }
                }
                if let error = namer.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                footer
            }
            .padding(16)
        }
        .frame(width: 460)
        .frame(maxHeight: 560)
        .onDisappear { namer.lastError = nil }
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
            content()
        }
    }

    private func currentName(_ speakerID: Int) -> String {
        record.diarization?.displaySpeakerName(speakerID) ?? String(localized: "Speaker \(speakerID + 1)")
    }

    private func reason(_ item: MeetingSpeakerNamer.Pending) -> String {
        let origin = item.candidate.sources.map { $0.explanation(appName: context?.appName) }
            .formatted(.list(type: .and))
        switch item.reason {
        case .weakEvidence:
            return String(localized: "A weak match: \(origin).")
        case .notApplied:
            return String(localized: "A clear match: \(origin).")
        case .voiceDisagrees(let profileName):
            return String(localized: "The voice matches \(profileName), but the meeting showed this name (\(origin)).")
        case .voiceDoesNotMatch(let profileName):
            return String(localized: "\(profileName) is a known voice, and this one sounds different.")
        case .cannotVerify(let profileName):
            return String(localized: "\(profileName) is used in other recordings, but has no voice sample to compare with.")
        case .sharedName(let other):
            return String(localized: "\(currentName(other)) already has this name. They may be the same person.")
        case .isThisYou:
            return String(localized: "Spoken into your microphone, but it does not sound like your known voice.")
        }
    }

    @ViewBuilder
    private func pendingRow(_ item: MeetingSpeakerNamer.Pending) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(currentName(item.candidate.speakerID))
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Text(item.candidate.name)
                    .fontWeight(.semibold)
            }
            Text(reason(item))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(confirmTitle(item)) {
                    changedNames = true
                    Task { await namer.confirm(item, recordID: record.id) }
                }
                .buttonStyle(.borderedProminent)
                Button(dismissTitle(item)) { namer.dismiss(item, recordID: record.id) }
                Button("Choose someone else", action: showSpeakers)
                    .buttonStyle(.link)
            }
            .controlSize(.small)
            .disabled(isBusy)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func confirmTitle(_ item: MeetingSpeakerNamer.Pending) -> LocalizedStringKey {
        switch item.reason {
        case .sharedName: "Same person"
        case .isThisYou: "Yes, that's me"
        default: "Use this name"
        }
    }

    private func dismissTitle(_ item: MeetingSpeakerNamer.Pending) -> LocalizedStringKey {
        switch item.reason {
        case .voiceDisagrees(let profileName): "Keep \(profileName)"
        case .sharedName: "Different person"
        case .isThisYou: "No"
        default: "Not this person"
        }
    }

    private func appliedRow(_ entry: MeetingNamingLogEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                Text(entry.sources.map { $0.explanation(appName: context?.appName) }.formatted(.list(type: .and)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Undo") {
                changedNames = true
                namer.undo(entry, recordID: record.id)
            }
            .controlSize(.small)
            .disabled(isBusy)
        }
    }

    private func talkTimeRow(_ entry: MeetingTalkTime.Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(entry.name)
                Spacer()
                Text("\(Duration.seconds(entry.seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))) · \(entry.share.formatted(.percent.precision(.fractionLength(0))))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            ProgressView(value: entry.share)
                .tint(.accentColor)
        }
    }

    @ViewBuilder
    private var footer: some View {
        Divider()
        HStack(spacing: 10) {
            if changedNames, record.summary?.isEmpty == false {
                // The summary's text was written with the earlier names.
                Button("Update summary") {
                    changedNames = false
                    library.summarize(record)
                }
                .disabled(isBusy)
            }
            Button("Edit speakers", action: showSpeakers)
            if !namer.knownPeople.isEmpty {
                // Telling Nativ who was present lets it match the remaining voices within that group.
                Menu("Who was there?") {
                    let present = Set(namer.participants(recordID: record.id).map(\.id))
                    ForEach(namer.knownPeople) { person in
                        Toggle(person.name, isOn: Binding(
                            get: { present.contains(person.id) },
                            set: { isOn in
                                changedNames = true
                                Task { await namer.setParticipant(person.id, present: isOn, recordID: record.id) }
                            }))
                    }
                }
                .fixedSize()
                .disabled(isBusy)
            }
            Spacer()
            if context != nil {
                Button("Forget meeting details", role: .destructive) { confirmsForget = true }
                    .confirmationDialog("Forget what Amsi Nativ kept about this meeting?", isPresented: $confirmsForget) {
                        Button("Forget", role: .destructive) { namer.forget(recordID: record.id) }
                    } message: {
                        Text("Participant names, speaking moments and channel levels of this recording are deleted. Names already applied stay.")
                    }
            }
        }
        .controlSize(.small)
    }
}

/// Settings for automatic speaker names, shown under the recording controls.
struct MeetingSpeakerNamingSettingsPanel: View {
    let isBusy: Bool

    @AppStorage(MeetingNamingPreferences.readMeetingWindowKey) private var readMeetingWindow = false
    @AppStorage(MeetingNamingPreferences.readScreenKey) private var readScreen = false
    @AppStorage(MeetingNamingPreferences.applyAutomaticallyKey) private var applyAutomatically = true
    @AppStorage(MeetingNamingPreferences.rememberVoicesKey) private var rememberVoices = true
    @AppStorage(MeetingNamingPreferences.suggestFromConversationKey) private var suggestFromConversation = true
    @AppStorage(MeetingNamingPreferences.useCalendarKey) private var useCalendar = false
    @AppStorage(MeetingNamingPreferences.stopWhenMeetingEndsKey) private var stopWhenMeetingEnds = false
    @AppStorage(MeetingNamingPreferences.ownerNameKey) private var ownerName = ""
    @State private var accessibilityGranted = MeetingAccessibilityAccess.isGranted

    private let tint = Color.teal

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "person.wave.2.fill")
                    .foregroundStyle(tint)
                Text("Speaker names")
                    .font(.headline)
                Spacer()
                Text("Your name")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                TextField("Your name", text: $ownerName, prompt: Text(verbatim: NSFullUserName()))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
                    .help("The name your own voice gets in recordings.")
            }

            Divider()
                .padding(.vertical, 14)

            row(title: "Names from the meeting window",
                detail: "While you record an online meeting, read participant names and who is speaking from the meeting app or browser tab. Stays on this Mac.",
                systemImage: "macwindow.badge.plus", isOn: $readMeetingWindow)
                .onChange(of: readMeetingWindow) { _, isOn in
                    if isOn, !MeetingAccessibilityAccess.isGranted { MeetingAccessibilityAccess.request() }
                    accessibilityGranted = MeetingAccessibilityAccess.isGranted
                }

            if readMeetingWindow, !accessibilityGranted {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Allow Amsi Nativ under Accessibility to read the meeting window. Until then names come from your microphone and known voices only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Open Settings") { NativSystemPermissionController.openAccessibilitySettings() }
                        .controlSize(.small)
                }
                .padding(.top, 10)
                .padding(.leading, 52)
            }

            Divider()
                .padding(.vertical, 14)

            row(title: "Also look at the meeting window on screen",
                detail: "For apps and browsers that cannot be read otherwise: find the highlighted speaker and the name labels in a picture of the meeting window. Pictures are analysed in memory and never saved.",
                systemImage: "viewfinder", isOn: $readScreen)
                .onChange(of: readScreen) { _, isOn in
                    if isOn { NativSystemPermissionController.requestScreenCaptureAccess() }
                }

            Divider()
                .padding(.vertical, 14)

            HStack(alignment: .top, spacing: 20) {
                row(title: "Apply names automatically",
                    detail: "Clear matches are named right away. Uncertain ones wait for your review.",
                    systemImage: "checkmark.seal.fill", isOn: $applyAutomatically)
                Divider()
                    .frame(height: 52)
                row(title: "Remember voices",
                    detail: "Learn the voice of named participants, so they are recognised in later recordings and in person.",
                    systemImage: "waveform.badge.plus", isOn: $rememberVoices)
            }

            Divider()
                .padding(.vertical, 14)

            HStack(alignment: .top, spacing: 20) {
                row(title: "Names from the conversation",
                    detail: "Let the language model suggest names people say out loud, such as introductions. You confirm each one.",
                    systemImage: "text.bubble.fill", isOn: $suggestFromConversation)
                Divider()
                    .frame(height: 52)
                row(title: "Use my calendar",
                    detail: "Title recordings after the current calendar event and use its invitees as candidates.",
                    systemImage: "calendar", isOn: $useCalendar)
                    .onChange(of: useCalendar) { _, isOn in
                        guard isOn, !MeetingCalendar.hasAccess else { return }
                        Task {
                            // Without access the switch would promise something that cannot happen.
                            if !(await MeetingCalendar.requestAccess()) { useCalendar = false }
                        }
                    }
            }

            Divider()
                .padding(.vertical, 14)

            row(title: "Stop when the meeting ends",
                detail: "End the recording once the meeting app has released the microphone and nothing has played for a minute.",
                systemImage: "stop.circle.fill", isOn: $stopWhenMeetingEnds)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            LinearGradient(colors: [tint.opacity(0.065), Color.primary.opacity(0.025)],
                           startPoint: .topLeading, endPoint: .bottomTrailing),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(tint.opacity(0.2), lineWidth: 1)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // The user may have just granted or revoked the permission in System Settings.
            accessibilityGranted = MeetingAccessibilityAccess.isGranted
        }
    }

    /// Same look as the upstream capture preference rows.
    func row(title: LocalizedStringKey, detail: LocalizedStringKey, systemImage: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 38, height: 38)
                .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(isBusy)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
