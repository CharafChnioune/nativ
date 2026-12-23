import AppKit

/// Puts the draft mails of a meeting in Outlook on the web, each in a Chrome window of its own on Amsi's screen, with
/// the user's own session there. The app decides every key and no model steers. Nothing is sent and nothing is
/// deleted: the user reads each draft in Outlook and sends it.
@MainActor
enum MeetingMailWeb {
    /// Until the first trial with the user signed in to Outlook has passed, the drafts go there only with this switch on:
    /// `defaults write io.github.charafchnioune.nativ amsi.meeting.outlookTrial -bool YES`.
    static var offered: Bool { UserDefaults.standard.bool(forKey: "amsi.meeting.outlookTrial") }

    /// Another address for the form, for an organisation with its own Outlook and for a trial on a stand-in page:
    /// `defaults write io.github.charafchnioune.nativ amsi.meeting.outlookAddress <address>`.
    private static var form: String { UserDefaults.standard.string(forKey: "amsi.meeting.outlookAddress") ?? MeetingConcepts.outlook }

    private static let hands = AmsiHands()
    /// The mails ("recording|mail") that got a window with the form. Each gets one: a second try would leave a
    /// second draft in Outlook when the first was only not read back.
    private static var tried: Set<String> = []
    /// The recordings for which the form did not open, as when the user is not signed in. Until the last round no
    /// further window opens for them.
    private static var shut: Set<String> = []
    /// How often Stop had been pressed in Amsi's window when the first mail work of a recording was asked for. One
    /// press more, at any moment after that, and nothing further is opened or typed for that recording.
    private static var since: [String: Int] = [:]

    /// Brings Outlook in line with the drafts of a recording, in turn with other work in Amsi's Chrome windows.
    /// `steady`: only the mails that are still as they are in this list. `closing`: the last time, after which Amsi's
    /// windows close. `dropping`: the recording is thrown away, so every mail that stands in Outlook says so.
    @discardableResult
    static func update(
        recordID: String, title: String, date: Date, owner: String, steady: [MeetingMail]? = nil, closing: Bool = false,
        dropping: Bool = false, store: MeetingActionStore = .shared
    ) -> Task<Void, Never>? {
        guard offered else { return nil }
        if since[recordID] == nil { since[recordID] = AmsiScreen.shared.stops }
        // Read now: the record of a recording that is thrown away is gone when this gets its turn.
        let left = dropping ? store.drafts[recordID]?.placed ?? [:] : [:]
        return Task {
            _ = try? await OneAtATime.chrome.run {
                await bring(recordID: recordID, title: title, date: date, owner: owner, steady: steady, closing: closing,
                            left: dropping ? left : nil, store: store)
            }
        }
    }

    private static func bring(
        recordID: String, title: String, date: Date, owner: String, steady: [MeetingMail]?, closing: Bool,
        left: [String: String]?, store: MeetingActionStore
    ) async {
        var placed = left ?? store.drafts[recordID]?.placed ?? [:]
        let mails = left != nil
            ? MeetingConcepts.mails(from: [], items: [], title: title, date: date, owner: owner, placed: Set(placed.keys))
            : store.mails(for: recordID, title: title, date: date, owner: owner).filter { steady?.contains($0) ?? true }
        let stops = since[recordID] ?? AmsiScreen.shared.stops
        var problem: String? = AmsiScreen.shared.stops == stops ? nil : Halted().message
        // The form did not open before: that line stays until the last round tries once more.
        if problem == nil, shut.contains(recordID), !closing { problem = store.drafts[recordID]?.problem }
        for mail in mails where placed[mail.id] != mail.body && AmsiScreen.shared.stops == stops {
            // Once more for a mail that fell away and came back.
            let key = recordID + "|" + mail.id + (placed[mail.id] == nil ? "" : "|back")
            // A mail that fell away and comes back gets a new window: two dropped drafts hold the same line, so the
            // old window cannot be told from another person's.
            let old = placed[mail.id].flatMap { $0 == MeetingConcepts.dropped && !mail.dropped ? nil : $0 }
            if old == nil, tried.contains(key) || (shut.contains(recordID) && !closing) {
                // It failed before and is not tried again: the line that says why stays (it was gone a tick later).
                if problem == nil { problem = store.drafts[recordID]?.problem }
                continue
            }
            do {
                let others = placed.filter { $0.key != mail.id }.map(\.value)
                guard try await put(mail, over: old, beside: others, key: key, stops: stops) else { continue }
                placed[mail.id] = mail.body
                if left == nil {
                    store.updateDrafts(of: recordID) {
                        $0.placed[mail.id] = mail.body
                        // A rewrite changes the text only: the receiver stays the one of the first time.
                        if old == nil { $0.placedTo = ($0.placedTo ?? [:]).merging([mail.id: mail.address ?? ""]) { $1 } }
                    }
                }
            } catch let error as Shut {
                shut.insert(recordID)
                problem = error.message
                break
            } catch let error as Halted {
                problem = error.message
                break
            } catch {
                // The same would stop the next mail: the rest waits for the next time.
                problem = error.localizedDescription
                break
            }
        }
        if left == nil, store.drafts[recordID]?.problem != problem { store.updateDrafts(of: recordID) { $0.problem = problem } }
        guard closing else { return }
        tried = tried.filter { !$0.hasPrefix(recordID + "|") }
        shut.remove(recordID)
        since[recordID] = nil
        // After a Stop the windows are left as they are, for the user to look at.
        guard AmsiScreen.shared.stops == stops, let area = AmsiDisplay.shared.bounds else { return }
        // Outlook saves a draft a moment after the last key.
        try? await Task.sleep(for: .seconds(8))
        for chrome in NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome") {
            await hands.closeWindows(chrome.processIdentifier, in: area)
        }
    }

    /// The form did not open, so no draft was made: this mail may be tried once more in the last round.
    private struct Shut: Error { let message: String }

    /// The user pressed Stop in Amsi's window since the mail work of this meeting began. It holds for the rest of it.
    private struct Halted: Error {
        let message = String(localized: "Stopped. The drafts are here; open each one in Outlook yourself.")
    }

    private static func unstopped(_ stops: Int) throws {
        guard AmsiScreen.shared.stops == stops else { throw Halted() }
    }

    /// One mail: a new window with the message filled in, or the new text in the window that holds the old one.
    /// `false`: Outlook does not hold this text, and what it holds was left as it is.
    private static func put(_ mail: MeetingMail, over old: String?, beside others: [String], key: String, stops: Int) async throws -> Bool {
        try unstopped(stops)
        guard NativSystemPermissionController.hasAccessibilityAccess() else {
            throw DocumentProblem(String(localized: "Amsi Lab needs the Accessibility permission to work in its own window. Allow it in System Settings > Privacy & Security > Accessibility."))
        }
        // Pause may belong to a run in the chat. It is not lifted here: nothing is placed until the user resumes.
        guard !AmsiScreen.shared.paused else {
            throw DocumentProblem(String(localized: "Amsi is paused. The drafts go to Outlook after Resume in the window Amsi's screen."))
        }
        let chrome = try AmsiSafety.app(named: "Google Chrome")
        let area = try await AmsiDisplay.shared.open()
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").first { !$0.isTerminated }
        // A window that takes the keys of Chrome would take the user's typing there with it.
        guard running?.isActive != true else {
            throw DocumentProblem(String(localized: "You are working in Chrome. The drafts go to Outlook when you have left it."))
        }
        let body = mail.body
        let address = MeetingConcepts.composeAddress(mail, at: form)
        // Every look at a page and every key is for a window whose address bar is on the form's own host.
        let onForm: @Sendable (String) -> Bool = { MeetingConcepts.shows($0, hostOf: address) }
        let holdsBody: @Sendable ([String], String) -> Bool = { fields, bar in onForm(bar) && fields.contains { MeetingConcepts.holds($0, body) } }
        if let old {
            // Only the one window that still holds the text placed before. Changed by hand, closed, or the same text
            // as another mail: it is left alone.
            let holdsOld: @Sendable ([String], String) -> Bool = { fields, bar in onForm(bar) && fields.contains { MeetingConcepts.holds($0, old) } }
            guard !others.contains(where: { MeetingConcepts.holds($0, old) || MeetingConcepts.holds(old, $0) }),
                  let pid = running?.processIdentifier, let page = await hands.page(pid, in: area, where: holdsOld),
                  let field = page.fields.lastIndex(where: { MeetingConcepts.holds($0, old) }) else { return false }
            // shortcut: a signature Outlook added under the text goes with the old text, keep it when the trial shows one.
            try await write(MeetingConcepts.strokes(replacingWith: body), field: field, pid: pid, area: area, front: false, in: holdsOld, on: onForm, stops: stops)
            let replaced: @Sendable ([String], String) -> Bool = { fields, bar in
                onForm(bar) && fields.contains { MeetingConcepts.replaced($0, old: old, by: body) }
            }
            return await hands.page(pid, in: area, where: replaced) != nil
        }
        try unstopped(stops)
        tried.insert(key)
        let opened: (pid: pid_t, result: String)
        do {
            opened = try await hands.open(chrome, document: address, into: area, fresh: true) { await AmsiScreen.shared.stops != stops }
        } catch {
            tried.remove(key)
            try unstopped(stops)
            // What the hands say is written for a model; the user gets the app's own line.
            throw Shut(message: String(localized: "Chrome did not open a window on Amsi's screen."))
        }
        guard opened.result.hasSuffix("on this screen") else {
            tried.remove(key)
            throw Shut(message: String(localized: "Chrome did not open a window on Amsi's screen."))
        }
        let pid = opened.pid
        AmsiScreen.shared.target = pid
        // Outlook fills the message in from the address. Read the form back: it is placed when the text stands there,
        // in the window that just opened. A window left from an earlier meeting can hold the same text (it counted
        // as this mail in the trial of 2026-12-23).
        for _ in 0..<25 {
            try await Task.sleep(for: .seconds(1))
            try unstopped(stops)
            if await hands.page(pid, in: area, front: true, where: holdsBody) != nil { return true }
        }
        // It came up empty. Type the fields one by one, in the form only: a sign-in page is on another host and has
        // fewer fields, and a window that holds another mail is not this one.
        let empty: @Sendable ([String], String) -> Bool = { fields, bar in
            onForm(bar) && fields.count >= 3 && !fields.contains { field in others.contains { MeetingConcepts.holds(field, $0) } }
        }
        guard let page = await hands.page(pid, in: area, front: true, where: empty) else {
            tried.remove(key)
            throw Shut(message: String(localized: "Outlook did not open the new message. Sign in to Outlook in Chrome; the drafts stay here until then."))
        }
        // The form's first field is the receiver, its last the text, and the one before that the subject.
        if let to = mail.address {
            try await write(MeetingConcepts.strokes(replacingWith: to, lines: false), field: 0, pid: pid, area: area, front: true, in: empty, on: onForm, stops: stops)
        }
        try await write(MeetingConcepts.strokes(replacingWith: mail.subject, lines: false), field: page.fields.count - 2, pid: pid, area: area, front: true, in: empty, on: onForm, stops: stops)
        try await write(MeetingConcepts.strokes(replacingWith: body), field: page.fields.count - 1, pid: pid, area: area, front: true, in: empty, on: onForm, stops: stops)
        return await hands.page(pid, in: area, front: true, where: holdsBody) != nil
    }

    /// Types into one field of the page that passes `fits`. Every few keys go out only while the cursor is in that
    /// field and the window's address bar still passes `on`.
    private static func write(
        _ strokes: [MeetingWorkbook.Stroke], field: Int, pid: pid_t, area: CGRect, front: Bool,
        in fits: @escaping @Sendable ([String], String) -> Bool, on bar: @escaping @Sendable (String) -> Bool, stops: Int
    ) async throws {
        try unstopped(stops)
        guard await hands.page(pid, in: area, front: front, focus: field, where: fits) != nil else {
            throw DocumentProblem(String(localized: "The field in Outlook could not be reached. Nothing was typed there."))
        }
        try await Task.sleep(for: .milliseconds(300))
        for stroke in strokes {
            // Key by key: when the cursor leaves the field, by a click or by the page itself, one key at most goes
            // astray. In the trial of 2026-12-23 the rest of a piece of 24 went to the button the page had moved to.
            var pieces: [MeetingWorkbook.Stroke] = [stroke]
            if case .text(let text) = stroke { pieces = text.map { .text(String($0)) } }
            for piece in pieces {
                while AmsiScreen.shared.paused, AmsiScreen.shared.stops == stops { try await Task.sleep(for: .milliseconds(300)) }
                try unstopped(stops)
                guard await hands.aimedHasKeys(pid, on: bar) else {
                    throw DocumentProblem(String(localized: "The keys did not go to the message. Nothing more was typed. Look at the draft in Outlook, and use the text here."))
                }
                switch piece {
                case .key(let combo): try await hands.key(combo, pid: pid)
                case .text(let text): try await hands.type(text, pid: pid)
                }
                // Time for the page to act on the key, so the next look sees where the cursor went.
                try await Task.sleep(for: .milliseconds(25))
            }
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}
