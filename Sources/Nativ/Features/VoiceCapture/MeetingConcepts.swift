import Foundation

/// A mail that waits for the user after a meeting. The app writes it, the user reads and sends it.
struct MeetingMail: Equatable, Identifiable, Sendable {
    /// The same for as long as the meeting goes on, so a later version takes the place of the earlier one:
    /// "to:sam" for a person's actions, "promise:sam" for a mail the owner promised that person.
    var id: String
    var to: String
    var address: String?
    var subject: String
    var body: String
    /// Stands in Outlook and has nothing to say any more.
    var dropped = false
}

struct MeetingFollowUp: Equatable, Sendable {
    var start: Date
    var end: Date
    var quote: String
}

/// The drafts of a meeting, worked out from its proposals. Code writes them, so a mail holds what was found and
/// nothing else. Nothing here is sent.
enum MeetingConcepts {
    static func key(_ name: String) -> String { name.trimmed.lowercased() }

    private static func first(_ name: String) -> String { name.trimmed.split(separator: " ").first.map(String.init) ?? name.trimmed }

    /// Whether two names can be the same person: equal, or one is the first name of the other.
    static func same(_ a: String, _ b: String) -> Bool {
        let a = key(a), b = key(b)
        return !a.isEmpty && (a == b || first(a) == b || first(b) == a)
    }

    /// The address of a person, when it is certain. What the user filled in for exactly this name on a draft of this
    /// meeting (`chosen`) wins. Else everyone known by the name, in this meeting's invitation (`addresses`), from
    /// earlier meetings of its list (`known`) and filled in for another name, must have one and the same address:
    /// the name itself, and for a first name everyone with that first name. Never a guess: a mail to the wrong person is worse than one without an address.
    static func address(
        of name: String, in addresses: [String: String], known: [String: String] = [:], chosen: [String: String] = [:]
    ) -> String? {
        let name = key(name)
        if let own = chosen[name], plausible(own) { return own }
        let whole = name.contains(" ")
        // An empty address marks a name the invitation gave no single address for. What is kept is checked again here.
        let matches = Set((Array(known) + Array(addresses) + Array(chosen)).filter { whole ? $0.key == name : first($0.key) == name }.map(\.value))
        return matches.count == 1 ? matches.first.flatMap { plausible($0) ? $0 : nil } : nil
    }

    /// One plain address, and nothing in it that could add a receiver or another field to a message.
    static func plausible(_ address: String) -> Bool {
        address.range(of: #"^[^\s,;:<>"?&=#/\\@]+@[^\s,;:<>"?&=#/\\@]+\.[^\s,;:<>"?&=#/\\@]+$"#, options: .regularExpression) != nil
    }

    private static func day(_ iso: String) -> String {
        let reader = DateFormatter()
        reader.locale = Locale(identifier: "en_US_POSIX")
        reader.dateFormat = "yyyy-MM-dd"
        return reader.date(from: iso)?.formatted(date: .long, time: .omitted) ?? iso
    }

    /// The mails of a meeting. `items` are those of the meeting's list, `owner` is the user, `placed` the ids of the
    /// mails that already stand in Outlook. For `addresses`, `known` and `chosen` see `address`.
    static func mails(
        from proposals: [MeetingProposal], items: [MeetingItem], title: String, date: Date, owner: String,
        addresses: [String: String] = [:], known: [String: String] = [:], chosen: [String: String] = [:], placed: Set<String> = []
    ) -> [MeetingMail] {
        struct Line { let text: String; let due: String?; let quote: String }
        var people: [String] = [], names: [String: String] = [:], actions: [String: [Line]] = [:]
        var promised: [String: [(subject: String, body: String)]] = [:]
        func person(_ name: String) -> String? {
            let id = key(name)
            // The user's own actions need no mail.
            guard !id.isEmpty, !same(name, owner) else { return nil }
            if names[id] == nil { names[id] = name.trimmed; people.append(id) }
            return id
        }
        for proposal in proposals where proposal.decision != .rejected {
            switch proposal.change {
            case .add(.action, let text, let holder?, let due):
                guard let id = person(holder) else { continue }
                actions[id, default: []].append(Line(text: text, due: due, quote: proposal.quote))
            case .update(let itemID, let status, let holder, let due, _):
                // An action that moved to someone or got another day. One that was closed needs no mail.
                guard holder != nil || due != nil, let item = items.first(where: { $0.id == itemID }), item.kind == .action,
                      [.open, .inProgress].contains(status ?? item.status), let id = person(holder ?? item.owner ?? "") else { continue }
                actions[id, default: []].append(Line(text: item.text, due: due ?? item.due, quote: proposal.quote))
            case .mail(let to, let subject, let body):
                guard let id = person(to) else { continue }
                promised[id, default: []].append((subject, body))
            case .add, .followUp:
                continue
            }
        }
        let sender = first(owner)
        let when = date.formatted(date: .long, time: .omitted)
        func mail(_ id: String, _ kind: String, subject: String, lines: [String]) -> MeetingMail {
            let name = names[id] ?? id
            let body = [String(localized: "Hi \(first(name)),"), ""] + lines + ["", String(localized: "Regards,"), sender]
            return MeetingMail(id: kind + ":" + id, to: name, address: address(of: name, in: addresses, known: known, chosen: chosen), subject: subject,
                               body: body.joined(separator: "\n"))
        }
        var mails: [MeetingMail] = []
        for id in people {
            if let lines = actions[id] {
                let list = lines.map { line in
                    "- " + line.text + (line.due.map { " (" + String(localized: "by \(day($0))") + ")" } ?? "")
                        + "\n  " + String(localized: "Said: “\(line.quote)”")
                }
                // A meeting without a name of its own, as when the calendar is not used: the day says which one.
                mails.append(mail(
                    id, "to",
                    subject: title.isEmpty ? String(localized: "Actions from the meeting of \(when)") : String(localized: "Actions from \(title) of \(when)"),
                    lines: [title.isEmpty ? String(localized: "From the meeting of \(when), these actions are in your name:")
                                : String(localized: "From the meeting “\(title)” of \(when), these actions are in your name:"), ""] + list))
            }
            if let texts = promised[id] {
                // shortcut: two mails promised to one person in one meeting become one mail, split them when that confuses.
                mails.append(mail(id, "promise", subject: texts.map(\.subject).joined(separator: " / "),
                                  lines: [texts.map(\.body).joined(separator: "\n\n")]))
            }
        }
        // What stands in Outlook and fell away in the meeting: the user throws it away there, the app deletes nothing.
        for id in placed.sorted() where !mails.contains(where: { $0.id == id }) {
            mails.append(MeetingMail(id: id, to: String(id.drop { $0 != ":" }.dropFirst()), subject: "", body: dropped, dropped: true))
        }
        return mails
    }

    /// The one line of a mail that stands in Outlook and fell away.
    static var dropped: String { String(localized: "Dropped, do not send.") }

    /// The next meeting that was agreed on. Without a time it gets the time and the length of this meeting.
    static func followUp(from proposals: [MeetingProposal], start: Date, duration: TimeInterval) -> MeetingFollowUp? {
        for proposal in proposals.reversed() where proposal.decision != .rejected {
            guard case .followUp(let day, let time) = proposal.change else { continue }
            let calendar = Calendar.current
            let clock = time?.split(separator: ":").compactMap { Int($0) }
            let parts = day.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { continue }
            var wanted = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            wanted.hour = clock?.first ?? calendar.component(.hour, from: start)
            // On the quarter: a meeting that started at 10:02 was planned at 10:00.
            wanted.minute = clock?.last ?? calendar.component(.minute, from: start) / 15 * 15
            guard let begin = calendar.date(from: wanted) else { continue }
            let length = max(900, (duration / 900).rounded() * 900)
            return MeetingFollowUp(start: begin, end: begin.addingTimeInterval(length), quote: proposal.quote)
        }
        return nil
    }

    // MARK: While the meeting runs

    /// What this meeting added so far, as items the model can refer to: a later change of one then comes back as an
    /// update of it and not as a second action.
    static func items(of live: [MeetingProposal]) -> [MeetingItem] {
        live.compactMap { proposal in
            guard case .add(let kind, let text, let owner, let due) = proposal.change else { return nil }
            return MeetingItem(id: proposal.id, kind: kind, text: text, owner: owner, due: due)
        }
    }

    /// What one more round adds to what the meeting gave so far. `items` are those of the meeting's list.
    static func merged(_ live: [MeetingProposal], with new: [MeetingProposal], items: [MeetingItem]) -> [MeetingProposal] {
        var result = live
        func replace(_ index: Int, _ change: MeetingProposal.Change, quote: String? = nil) {
            var changed = MeetingProposal(recordID: result[index].recordID, change: change, quote: quote ?? result[index].quote)
            changed.id = result[index].id
            result[index] = changed
        }
        func index(where matches: (MeetingProposal.Change) -> Bool) -> Int? { result.firstIndex { matches($0.change) } }
        for proposal in new {
            switch proposal.change {
            case .add(let kind, let text, _, _):
                let known = index { if case .add(kind, let other, _, _) = $0 { return sameText(other, text) }; return false }
                if known == nil { result.append(proposal) }
            case .update(let itemID, let status, let owner, let due, let remark):
                if let at = result.firstIndex(where: { $0.id == itemID }),
                   case .add(let kind, let text, let knownOwner, let knownDue) = result[at].change {
                    // An action of this meeting that changed later in the meeting stays one action. Called off, it goes.
                    if status == .dropped {
                        result.remove(at: at)
                    } else {
                        replace(at, .add(kind: kind, text: text, owner: owner ?? knownOwner, due: due ?? knownDue))
                    }
                } else if let at = index(where: { if case .update(itemID, _, _, _, _) = $0 { return true }; return false }),
                          case .update(_, let s, let o, let d, let r) = result[at].change {
                    replace(at, .update(itemID: itemID, status: status ?? s, owner: owner ?? o, due: due ?? d, remark: remark ?? r),
                            quote: proposal.quote)
                } else if items.contains(where: { $0.id == itemID }) {
                    result.append(proposal)
                }
            case .mail(let to, _, _):
                if let at = index(where: { if case .mail(let other, _, _) = $0 { return same(other, to) }; return false }) {
                    replace(at, proposal.change, quote: proposal.quote)
                } else {
                    result.append(proposal)
                }
            case .followUp:
                result.removeAll { if case .followUp = $0.change { return true }; return false }
                result.append(proposal)
            }
        }
        return result
    }

    /// The proposals of a meeting after its last check, with the full transcript. That check wins where the two speak
    /// of the same thing: the same item, the same text or the same words. What the meeting gave while it ran stays
    /// beside it when the transcript still says it (`stands`): the model finds a part each time it reads. A mail the
    /// user promised stays when `keepsMail` (see the caller) and the check has none for that person.
    static func settled(
        live: [MeetingProposal], checked: [MeetingProposal], items: [MeetingItem], stands: (String) -> Bool, keepsMail: Bool
    ) -> [MeetingProposal] {
        func words(_ proposal: MeetingProposal) -> String { MeetingActionExtractor.normalized(proposal.quote) }
        let kept = live.filter { old in
            guard old.decision == .pending else { return false }
            if case .mail(let to, _, _) = old.change {
                return keepsMail && !checked.contains { if case .mail(let other, _, _) = $0.change { return same(other, to) }; return false }
            }
            guard stands(old.quote) else { return false }
            return !checked.contains { new in
                let (a, b) = (words(old), words(new))
                if !a.isEmpty, !b.isEmpty, a.contains(b) || b.contains(a) { return true }
                switch (old.change, new.change) {
                case (.update(let id, _, _, _, _), .update(let other, _, _, _, _)): return id == other
                case (.followUp, .followUp): return true
                default: return false
                }
            }
        }
        return merged(checked, with: kept, items: items)
    }

    private static func sameText(_ a: String, _ b: String) -> Bool {
        MeetingActionExtractor.normalized(a) == MeetingActionExtractor.normalized(b)
    }

    // MARK: Outlook on the web

    private static func query(_ fields: [(String, String)]) -> String {
        // Spaces as %20: Outlook shows a "+" as a plus sign.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        return fields.map { $0.0 + "=" + ($0.1.addingPercentEncoding(withAllowedCharacters: allowed) ?? "") }.joined(separator: "&")
    }

    static let outlook = "https://outlook.office.com/mail/deeplink/compose"

    /// The address at which Outlook on the web opens a new message with these fields filled in.
    static func composeAddress(_ mail: MeetingMail, at form: String = outlook) -> URL {
        let filled = query([("to", mail.address ?? ""), ("subject", mail.subject), ("body", mail.body)])
        // A form address that is none must not become a search in the browser.
        if let url = URL(string: form + "?" + filled), url.host != nil, ["http", "https"].contains(url.scheme) { return url }
        return URL(string: outlook + "?" + filled)!
    }

    /// The keys that put a text in the field that has the cursor, in place of what `AmsiHands.page` selected there.
    /// A line ends with a plain Return. No key has Command or Control: with Return that sends the message, and
    /// Command+A does not reach a browser in the background (it left the old text standing, measured 2026-12-23).
    static func strokes(replacingWith text: String, lines many: Bool = true) -> [MeetingWorkbook.Stroke] {
        let lines = MeetingWorkbook.plain(text).components(separatedBy: "\n")
        guard many else { return [.text(lines.joined(separator: " "))] }
        return lines.enumerated().flatMap { index, line in
            (index > 0 ? [MeetingWorkbook.Stroke.key("return")] : []) + (line.isEmpty ? [] : [.text(line)])
        }
    }

    /// Whether a field holds the new text in place of the old one. The new text typed in front of the old one
    /// would read as one mail.
    static func replaced(_ field: String, old: String, by new: String) -> Bool {
        holds(field, new) && (holds(new, old) || !holds(field, old))
    }

    /// Whether a field of a page holds this text, whatever the page did to its blank space.
    static func holds(_ field: String, _ text: String) -> Bool {
        func words(_ text: String) -> String { text.split { $0.isWhitespace }.joined(separator: " ") }
        return !words(text).isEmpty && words(field).contains(words(text))
    }

    /// Whether a browser's address bar is on the host of this address. The bar leaves "https://" out. A sign-in page
    /// on another host can carry this host further on in its address, so only the host itself counts.
    static func shows(_ bar: String, hostOf address: URL) -> Bool {
        guard let host = address.host?.lowercased() else { return false }
        let shown = bar.lowercased().replacingOccurrences(of: #"^[a-z]+://"#, with: "", options: .regularExpression)
            .prefix { !"/?#".contains($0) }
        return shown == host || shown == host + ":" + (address.port.map(String.init) ?? "")
    }

    /// The address at which Outlook on the web opens a new appointment. An invitation has no draft there (saving it
    /// sends it), so the user opens this and sends it from Outlook.
    static func calendarAddress(subject: String, _ next: MeetingFollowUp, body: String) -> URL {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return URL(string: "https://outlook.office.com/calendar/0/action/compose?" + query([
            ("path", "/calendar/action/compose"), ("rru", "addevent"), ("allday", "false"), ("subject", subject),
            ("startdt", stamp.string(from: next.start)), ("enddt", stamp.string(from: next.end)), ("body", body),
        ]))!
    }
}
