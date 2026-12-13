import Foundation

/// What was seen in a meeting app's own interface while a recording ran: who was
/// there, who was marked as speaking and which captions were shown. Times are
/// seconds on the recording's audio timeline. Nothing here is audio or pixels.
struct MeetingEvidence: Codable, Equatable, Sendable {
    var version = 1
    var sources: [Source] = []
    /// Display names as the meeting showed them, cleaned, in first-seen order.
    var roster: [String] = []
    /// The roster entry the interface marks as the local user, when exactly one is marked.
    /// A hint for telling "me" from the others; it never names the owner.
    var selfName: String?
    /// One name per interval. Moments with several marked speakers are left out.
    var speaking: [Interval] = []
    var captions: [Line] = []
    /// When a source could really read the meeting; silence outside it means nothing.
    var coverage: [Span] = []
    var notes: [Note] = []
    /// A size limit was reached and collection stopped early.
    var truncated = false

    struct Source: Codable, Equatable, Sendable {
        var appName: String
        var bundleID: String
        var provider: String
        /// Web host only. Meeting URLs carry join codes and are never kept.
        var host: String?
        var title: String?
        var method: Method
        /// How long the interface typically trails the voice, as a starting point for alignment.
        var markerLag: Double
    }

    enum Method: String, Codable, Sendable { case accessibility, screen }

    struct Interval: Codable, Equatable, Sendable {
        var name: String
        var start: Double
        var end: Double
        var source: Int
    }

    struct Line: Codable, Equatable, Sendable {
        var name: String
        var text: String
        var start: Double
        var end: Double
        var source: Int
    }

    struct Span: Codable, Equatable, Sendable {
        var start: Double
        var end: Double
        var source: Int
    }

    enum Note: String, Codable, Sendable {
        case accessibilityNotGranted, accessibilityRevoked, webTreeUnavailable, treeTruncated
        case targetUnresponsive, speakingMarkerUnavailable, windowNotVisible, lowPower
    }

    var isEmpty: Bool { roster.isEmpty && speaking.isEmpty && captions.isEmpty }

    /// Captions repeat the transcript; once names are derived only their timing is worth keeping.
    func strippingCaptionText() -> MeetingEvidence {
        var copy = self
        copy.captions = captions.map { Line(name: $0.name, text: "", start: $0.start, end: $0.end, source: $0.source) }
        return copy
    }
}

/// Turns a stream of readings into evidence. Sample times may use any steady clock;
/// `finished` moves everything onto the recording's audio timeline.
struct MeetingEvidenceBuilder: Sendable {
    struct Limits: Sendable {
        var intervals = 20_000
        var lines = 20_000
        var captionCharacters = 1_000_000
        var roster = 300
    }

    private struct OpenInterval: Sendable {
        var name: String
        var start: Double
        var last: Double
    }

    private struct OpenLine: Sendable {
        var name: String
        var text: String
        var start: Double
        var last: Double
    }

    private var evidence = MeetingEvidence()
    private let limits: Limits
    private var periods: [Int: Double] = [:]
    private var speaking: [Int: OpenInterval] = [:]
    private var covered: [Int: OpenInterval] = [:]
    private var lines: [Int: [OpenLine]] = [:]
    /// How often a visible caption changed its text. Captions grow word by word; a chat or a list never does.
    private var captionGrowth: [Int: Int] = [:]
    /// Names carrying a "this is you" marker. More than one means somebody typed it into their own label.
    private var selfMarked: [String] = []
    private var captionCharacters = 0

    init(limits: Limits = .init()) {
        self.limits = limits
    }

    var isEmpty: Bool { evidence.sources.isEmpty }
    var roster: [String] { evidence.roster }

    /// Registers where readings come from; the same source is returned for the same description.
    mutating func source(_ source: MeetingEvidence.Source) -> Int {
        if let index = evidence.sources.firstIndex(of: source) { return index }
        evidence.sources.append(source)
        return evidence.sources.count - 1
    }

    mutating func note(_ note: MeetingEvidence.Note) {
        if !evidence.notes.contains(note) { evidence.notes.append(note) }
    }

    mutating func closeOpenIntervals() {
        for source in evidence.sources.indices { gap(source: source) }
    }

    /// A look that failed or showed no meeting: nothing may be stretched across it.
    mutating func gap(source: Int) {
        closeSpeaking(source)
        closeLines(source, keeping: [])
        if let span = covered.removeValue(forKey: source) {
            evidence.coverage.append(.init(start: span.start, end: span.last + (periods[source] ?? 0), source: source))
        }
    }

    mutating func add(_ reading: MeetingReading, source: Int, at time: Double, period: Double) {
        guard !evidence.truncated, time.isFinite, evidence.sources.indices.contains(source) else { return }
        periods[source] = period
        guard reading.inMeeting else {
            gap(source: source)
            return
        }
        let tolerance = max(2 * period, 1.5)
        if var span = covered[source], time - span.last <= tolerance {
            span.last = time
            covered[source] = span
        } else {
            gap(source: source)
            covered[source] = OpenInterval(name: "", start: time, last: time)
        }
        for raw in reading.roster + [reading.selfName].compactMap({ $0 }) {
            guard let name = MeetingNameNormalizer.normalize(raw) else { continue }
            if !evidence.roster.contains(name.name), evidence.roster.count < limits.roster { evidence.roster.append(name.name) }
            if name.isSelf || raw == reading.selfName, !selfMarked.contains(name.name) { selfMarked.append(name.name) }
        }
        if !reading.hasSpeakingMarker { note(.speakingMarkerUnavailable) }

        let marked = Set(reading.speaking.compactMap { MeetingNameNormalizer.normalize($0)?.name })
        if marked.count == 1, let name = marked.first {
            if var interval = speaking[source], interval.name == name, time - interval.last <= tolerance {
                interval.last = time
                speaking[source] = interval
            } else {
                closeSpeaking(source)
                speaking[source] = OpenInterval(name: name, start: time, last: time)
            }
        } else if marked.isEmpty {
            closeSpeaking(source)
        }
        // Several marked names at once (overlap, or a fading outline) say nothing about either.

        track(reading.captions, source: source, at: time)
    }

    private mutating func closeSpeaking(_ source: Int) {
        guard let interval = speaking.removeValue(forKey: source) else { return }
        guard evidence.speaking.count < limits.intervals else {
            evidence.truncated = true
            return
        }
        evidence.speaking.append(.init(name: interval.name, start: interval.start,
                                       end: interval.last + (periods[source] ?? 0), source: source))
    }

    private mutating func track(_ captions: [MeetingReading.Caption], source: Int, at time: Double) {
        var open = lines[source] ?? []
        var kept: [OpenLine] = []
        var used = Set<Int>()
        for caption in captions {
            guard let name = MeetingNameNormalizer.normalize(caption.name)?.name else { continue }
            let text = caption.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty else { continue }
            if let index = open.indices.first(where: { !used.contains($0) && open[$0].name == name
                && Self.continues(open[$0].text, text) }) {
                used.insert(index)
                if open[index].text != text {
                    captionGrowth[source, default: 0] += 1
                    open[index].text = text
                }
                open[index].last = time
                kept.append(open[index])
            } else {
                kept.append(OpenLine(name: name, text: text, start: time, last: time))
            }
        }
        lines[source] = open
        closeLines(source, keeping: used)
        lines[source] = kept
    }

    /// The same caption a moment later: it grew, or the meeting app corrected a few of its words.
    private static func continues(_ earlier: String, _ later: String) -> Bool {
        if later.hasPrefix(earlier) || earlier.hasPrefix(later) { return true }
        let common = zip(earlier, later).prefix { $0 == $1 }.count
        return common * 10 >= min(earlier.count, later.count) * 6
    }

    /// Emits the tracked lines that are no longer visible.
    private mutating func closeLines(_ source: Int, keeping: Set<Int>) {
        guard let open = lines[source] else { return }
        for (index, line) in open.enumerated() where !keeping.contains(index) {
            // Static text that never changed is a list or a chat, not live captions.
            guard captionGrowth[source, default: 0] >= 2 else { continue }
            guard evidence.captions.count < limits.lines,
                  captionCharacters + line.text.count <= limits.captionCharacters else {
                evidence.truncated = true
                break
            }
            captionCharacters += line.text.count
            evidence.captions.append(.init(name: line.name, text: line.text, start: line.start,
                                           end: line.last + (periods[source] ?? 0), source: source))
        }
        lines[source] = nil
    }

    /// The collected evidence with times moved to the audio timeline: `origin` is the
    /// sample-clock time of the recording's first audio sample.
    func finished(origin: Double, duration: Double?) -> MeetingEvidence {
        var copy = self
        copy.closeOpenIntervals()
        var result = copy.evidence
        result.selfName = selfMarked.count == 1 ? selfMarked[0] : nil
        let limit = duration.map { max(0, $0) } ?? .infinity
        func place(_ start: Double, _ end: Double) -> (Double, Double)? {
            let from = max(0, start - origin), to = min(limit, end - origin)
            return from.isFinite && to.isFinite && to > from ? ((from * 100).rounded() / 100, (to * 100).rounded() / 100) : nil
        }
        result.speaking = result.speaking.compactMap { item in
            place(item.start, item.end).map { .init(name: item.name, start: $0.0, end: $0.1, source: item.source) }
        }.sorted { $0.start < $1.start }
        result.captions = result.captions.compactMap { item in
            place(item.start, item.end).map { .init(name: item.name, text: item.text, start: $0.0, end: $0.1, source: item.source) }
        }.sorted { $0.start < $1.start }
        result.coverage = result.coverage.compactMap { item in
            place(item.start, item.end).map { .init(start: $0.0, end: $0.1, source: item.source) }
        }.sorted { $0.start < $1.start }
        return result
    }
}

/// A participant label as shown by a meeting app, reduced to the person's name.
struct MeetingDisplayName: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case person
        /// A shared device or room ("Boardroom", "iPhone van Sarah"): several people may sit behind it.
        case device
    }

    let name: String
    /// Case-, diacritic- and width-insensitive form used for comparisons.
    let key: String
    let kind: Kind
    /// The label carried a marker such as "(me)" or "(jij)".
    let isSelf: Bool
}

/// Display names are chosen by participants themselves: treat them as untrusted text.
enum MeetingNameNormalizer {
    static let maximumLength = 64

    private static let selfMarkers: Set<String> = ["me", "you", "ik", "jij", "u", "mij", "myself", "mezelf"]
    private static let genericNames: Set<String> = [
        "guest", "gast", "unknown", "onbekend", "participant", "deelnemer", "user", "gebruiker",
        "anonymous", "anoniem", "caller", "beller", "attendee", "host", "organisator", "presenter", "presentator",
    ]
    private static let deviceWords: Set<String> = [
        "iphone", "ipad", "android", "galaxy", "pixel", "macbook", "imac", "laptop", "pc", "phone", "telefoon",
        "room", "zaal", "kamer", "ruimte", "boardroom", "vergaderruimte", "vergaderzaal", "conference",
        "tv", "display", "hub", "device", "apparaat", "rooms",
    ]
    private static let separators = [" | ", " - ", " – ", " — ", " @ ", " / "]

    static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
    }

    static func normalize(_ raw: String) -> MeetingDisplayName? {
        var isSelf = false
        // Drop "(Guest)", "[External]", "(jij)" and note the ones that mean "this is you".
        var text = ""
        var depth = 0
        var group = ""
        for character in raw.prefix(256) {
            if character == "(" || character == "[" {
                depth += 1
                group = ""
            } else if character == ")" || character == "]" {
                if depth > 0 {
                    depth -= 1
                    // Also "(Host, me)": any short group that says "me" marks the local user.
                    let words = key(group).split(separator: " ").map(String.init)
                    if words.count <= 3, words.contains(where: selfMarkers.contains) { isSelf = true }
                }
            } else if depth > 0 {
                group.append(character)
            } else {
                text.append(character)
            }
        }
        for separator in separators {
            if let range = text.range(of: separator) { text = String(text[..<range.lowerBound]) }
        }
        guard !text.contains("@") else { return nil }   // an e-mail address is not a display name
        let allowed: (Character) -> Bool = { character in
            character.isLetter || character.isNumber || character == " " || character == "-"
                || character == "'" || character == "’" || character == "." || character == ","
        }
        text = String(text.map { $0.isWhitespace ? " " : $0 }.filter(allowed))
        text = text.split(separator: " ").joined(separator: " ")
        text = swappingLastFirst(text)
        text = String(text.replacingOccurrences(of: ",", with: " ").split(separator: " ").joined(separator: " ")
            .prefix(maximumLength)).trimmingCharacters(in: CharacterSet(charactersIn: " -.'"))
        let tokens = key(text).split(separator: " ").map(String.init)
        guard !tokens.isEmpty, tokens.contains(where: { $0.contains(where: \.isLetter) }) else { return nil }
        let digits = text.filter(\.isNumber).count
        guard digits * 2 < text.filter({ $0.isLetter || $0.isNumber }).count else { return nil }   // phone numbers
        if tokens.count == 1, genericNames.contains(tokens[0]) { return nil }
        let isDevice = tokens.contains(where: deviceWords.contains) || digits > 0
        return MeetingDisplayName(name: text, key: tokens.joined(separator: " "),
                                  kind: isDevice ? .device : .person, isSelf: isSelf)
    }

    /// "Jansen, Sarah" and "Berg, Jan van den" are directory order; show them as people say them.
    private static func swappingLastFirst(_ text: String) -> String {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard parts.count == 2, parts.allSatisfy({ part in
            let words = part.split(separator: " ")
            return (1...3).contains(words.count) && !part.contains(where: \.isNumber)
        }) else { return text }
        return parts[1] + " " + parts[0]
    }

    enum Match: Equatable, Sendable { case exact, partial, none }

    /// Partial: one name's words all occur in the other ("Sarah" in "Sarah Jansen"),
    /// allowing initials ("S. Jansen"). A partial match is a hint, never an identity.
    static func match(_ lhs: String, _ rhs: String) -> Match {
        let left = key(lhs).split(separator: " ").map(String.init)
        let right = key(rhs).split(separator: " ").map(String.init)
        guard !left.isEmpty, !right.isEmpty else { return .none }
        if left == right { return .exact }
        let (short, long) = left.count <= right.count ? (left, right) : (right, left)
        var remaining = long
        var matchedWord = false
        for word in short {
            if let index = remaining.firstIndex(of: word) {
                remaining.remove(at: index)
                if word.count >= 3 { matchedWord = true }
            } else if word.count == 1, let index = remaining.firstIndex(where: { $0.hasPrefix(word) }) {
                remaining.remove(at: index)
            } else {
                return .none
            }
        }
        return matchedWord ? .partial : .none
    }

    /// The one candidate this name refers to: an exact match, else a single partial one.
    static func resolve(_ name: String, among candidates: [String]) -> String? {
        if let exact = candidates.first(where: { match(name, $0) == .exact }) { return exact }
        let partial = candidates.filter { match(name, $0) == .partial }
        return Set(partial.map(key)).count == 1 ? partial.first : nil
    }
}
