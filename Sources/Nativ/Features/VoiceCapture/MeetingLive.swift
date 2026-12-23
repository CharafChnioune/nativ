import Foundation

/// Work that runs one at a time. Two requests at once to the chat model made the server answer "Already borrowed",
/// and two routes at once in Amsi's Chrome windows would type into each other's pages.
actor OneAtATime {
    /// The app's own background requests to the chat model: the rounds of a running meeting, the summary and the
    /// check after it, and the agents of a document.
    static let model = OneAtATime()
    /// The routes that work in Chrome on Amsi's screen: an action list on SharePoint and the draft mails in Outlook.
    static let chrome = OneAtATime()
    private var last: Task<Void, Never>?

    func run<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = last
        let task = Task { () async throws -> T in
            await previous?.value
            return try await work()
        }
        last = Task { _ = try? await task.value }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

/// Listens along with the meeting recording that runs now and keeps what was found so far, so the changes for the
/// list and the drafts stand ready when the meeting ends. It knows that recording only: when it stops, nothing here
/// is left for the next one, which may start while the last check of this one still runs. The transcript of the
/// whole recording has the last word (`AudioCaptureLibrary.extractActions`): it is more exact than the lines heard
/// while the meeting ran.
@MainActor
final class MeetingLive: ObservableObject {
    /// A round of the language model over a piece of the text, checked against the items it is given.
    typealias Find = @Sendable (_ text: String, _ existing: [MeetingItem]) async throws -> [MeetingProposal]

    /// The recording that is listened to, until it stops.
    @Published private(set) var recordID: String?
    /// How many turns were written out: the sign that the app listens.
    @Published private(set) var turns = 0
    @Published private(set) var working = false
    @Published var problem: String?
    /// A document that listens along with the same recording.
    var onTurn: DocumentListening.OnTurn?
    var onFailure: DocumentListening.OnFailure?
    private(set) var started = Date()
    /// The meeting's name from the calendar, for its mails. Empty when the calendar gave none.
    private(set) var title = ""
    private(set) var owner = ""

    private let ears = DocumentListening()
    private let store: MeetingActionStore
    private var find: Find?
    /// A line per turn, as a finished transcript has them: "[03:12] Name: text".
    private var lines: [String] = []
    private var read = 0
    private(set) var listening = false
    private var round: Task<Void, Never>?
    private var soon: Task<Void, Never>?
    private var placing: Task<Void, Never>?

    init(store: MeetingActionStore = .shared) { self.store = store }

    /// Starts listening. Without `find` only the document gets the turns.
    func begin(
        recordID: String, tap: MeetingAudioTap, title: String, owner: String,
        transcribe: @escaping DocumentListening.Transcribe, find: Find?
    ) async throws {
        self.recordID = recordID
        self.title = title
        self.owner = owner
        self.find = find
        started = Date()
        lines = []
        read = 0
        turns = 0
        problem = nil
        listening = true
        do {
            try await ears.startMeeting(
                tap: tap, transcribe: transcribe,
                onTurn: { [weak self] speaker, text in self?.hear(text, from: speaker) },
                onFailure: { [weak self] error in
                    guard let self else { return }
                    // The recording is worth more than the live text: it goes on, and its transcript is read at the end.
                    problem = error.localizedDescription
                    onFailure?(error)
                    Task { await self.ears.stop() }
                })
        } catch {
            listening = false
            throw error
        }
        guard find != nil, MeetingMailWeb.offered else { return }
        // A mail goes to Outlook when it stood unchanged for a minute and a half: the next sentence, a list that is
        // chosen or an address that is filled in may still change it.
        placing = Task { [weak self] in
            var earlier: [[MeetingMail]] = []
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(45))
                guard let self, !Task.isCancelled, listening, self.recordID == recordID else { return }
                if earlier.count == 2 {
                    MeetingMailWeb.update(recordID: recordID, title: title, date: started, owner: owner, steady: earlier[0], store: store)
                }
                earlier = Array((earlier + [store.mails(for: recordID, title: title, date: started, owner: owner)]).suffix(2))
            }
        }
    }

    /// The recording stopped or was thrown away: the last turns are written out, and no round changes the proposals
    /// any more.
    func end() async {
        if listening {
            listening = false
            soon?.cancel()
            soon = nil
            // The turns that were still being written out reach the document that listens along.
            await ears.stop()
        }
        round?.cancel()
        round = nil
        placing?.cancel()
        placing = nil
        working = false
        recordID = nil
        onTurn = nil
        onFailure = nil
    }

    /// The meeting moved to another list: what was said about the items of the first list does not belong there.
    func relinked() {
        guard let recordID else { return }
        let items = Set(store.seriesContaining(recordID: recordID)?.items.map(\.id) ?? [])
        let kept = store.proposals(for: recordID).filter { proposal in
            guard proposal.decision == .pending else { return false }
            if case .update(let itemID, _, _, _, _) = proposal.change { return items.contains(itemID) }
            return true
        }
        store.replacePendingProposals(kept, for: recordID)
    }

    func hear(_ text: String, from speaker: DocumentListening.Speaker) {
        onTurn?(speaker, text)
        guard listening else { return }
        turns += 1
        // "Others" is no name: the model is told so in `MeetingActionExtractor.instructions`.
        let seconds = Int(Date().timeIntervalSince(started))
        lines.append(String(format: "[%02d:%02d] ", seconds / 60, seconds % 60) + (speaker == .me ? owner : "Others") + ": " + text)
        guard find != nil else { return }
        consider()
    }

    /// A round starts on a paragraph of speech, or a minute after the first words that were not read yet.
    private func consider() {
        guard read < lines.count else { return }
        if lines[read...].reduce(0, { $0 + $1.count }) >= 600 {
            run()
        } else if soon == nil, round == nil {
            soon = Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                self?.soon = nil
                self?.run()
            }
        }
    }

    private func run() {
        soon?.cancel()
        soon = nil
        guard round == nil, listening, let find, let recordID, read < lines.count else { return }
        // Some of what was read before goes along: a sentence may have started there.
        var from = read
        var before = 0
        while from > 0, before + lines[from - 1].count <= 1_500 {
            from -= 1
            before += lines[from].count
        }
        let text = lines[from...].joined(separator: "\n\n")
        read = lines.count
        let items = store.seriesContaining(recordID: recordID)?.items ?? []
        let live = store.proposals(for: recordID).filter { $0.decision == .pending }
        let existing = items.filter { $0.status == .open || $0.status == .inProgress } + MeetingConcepts.items(of: live)
        working = true
        round = Task { [weak self] in
            let found: Result<[MeetingProposal], Error>
            do { found = .success(try await find(text, existing)) } catch { found = .failure(error) }
            guard let self, !Task.isCancelled, self.recordID == recordID else { return }
            round = nil
            working = false
            guard listening else { return }
            switch found {
            case .success(let new):
                // Read again: the user may have accepted or rejected something while the model worked.
                let live = store.proposals(for: recordID).filter { $0.decision == .pending }
                store.replacePendingProposals(MeetingConcepts.merged(live, with: new, items: items), for: recordID)
                problem = nil
            case .failure(let error):
                problem = error.localizedDescription
            }
            // What was said while the model worked gets its round too, also when nothing more is said after it.
            consider()
        }
    }
}
