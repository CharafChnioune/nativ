import Foundation

enum MeetingNameTier: Int, Codable, Comparable, Sendable {
    /// Shown to the user to confirm or dismiss.
    case suggest = 0
    /// Strong enough to apply without asking.
    case auto = 1

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A name proposed for one diarized voice of a recording.
struct MeetingSpeakerCandidate: Equatable, Identifiable, Sendable {
    enum Source: String, Codable, CaseIterable, Sendable {
        /// Spoke into this Mac's microphone.
        case channel
        /// The meeting app marked this name as speaking while the voice spoke.
        case speaking
        /// The meeting app's captions for this name match what the voice said.
        case captions
        /// The only other participant the meeting showed.
        case roster
        /// The only other invitee in the calendar event.
        case calendar
        /// The conversation itself named the voice.
        case conversation
        /// Sounds like the known voice of someone who was in this meeting.
        case voice
    }

    let speakerID: Int
    let name: String
    let nameKey: String
    var tier: MeetingNameTier
    var score: Double
    var sources: [Source]
    /// Seconds of speech (or caption words) backing the proposal.
    var support = 0.0
    var isOwner = false
    /// A room or shared device: informative, never a person to link.
    var isDevice = false
    /// The same name fits this other voice better; the two may be one person split in two.
    var sharesNameWith: Int?

    var id: String { "\(speakerID):\(nameKey)" }
}

/// Turns what the meeting app showed into names for diarized voices. Pure: the
/// same evidence can be fused again after a recording is transcribed anew.
enum MeetingSpeakerFusion {
    struct Input: Sendable {
        var diarization: AudioDiarization
        var evidence: MeetingEvidence?
        var levels: MeetingTrackLevels?
        /// Calendar invitees, display names.
        var attendees: [String] = []
        var ownerName: String?
        var hints: [MeetingNameHint] = []
        /// Name keys the user rejected, per voice of the current segmentation.
        var dismissed: [Int: Set<String>] = [:]
    }

    /// First values, not calibrated. Tune here, on real recordings.
    struct Options: Sendable {
        var locality = MeetingTrackLevels.LocalityOptions()
        var soloTrim = 0.25
        var minimumSoloCore = 0.5
        var minimumVoiceSeconds = 3.0
        var ownerOtherVoiceSeconds = 10.0

        var lagRange: ClosedRange<Double> = -1...4
        var lagStep = 0.1
        var minimumLagSupport = 20.0

        var speakingAutoSeconds = 6.0
        var speakingAutoDominance = 0.75
        var speakingAutoRunnerUp = 0.20
        var speakingAutoSingleInterval = 15.0
        var speakingAutoCoverage = 0.30
        var speakingSuggestSeconds = 2.0
        var speakingSuggestDominance = 0.60
        var minimumIntervalOverlap = 0.5

        var captionMinimumTokens = 4
        var captionLineCoverage = 0.5
        var captionLookBehind = 20.0
        var captionLookAhead = 6.0
        var captionRivalShare = 0.8
        var captionAutoTokens = 20.0
        var captionAutoLines = 2
        var captionAutoDominance = 0.80
        var captionSuggestTokens = 8.0
        var captionSuggestDominance = 0.60

        init() {}
    }

    struct Output: Equatable, Sendable {
        /// At most one per voice, ordered by voice.
        var candidates: [MeetingSpeakerCandidate] = []
        var locality: [Int: MeetingSpeakerLocality] = [:]
        /// The one voice that spoke into this Mac's microphone, when that is unambiguous.
        var ownerSpeakerID: Int?
        /// Estimated delay of each evidence source's speaking marker, by source index.
        var lag: [Int: Double] = [:]
    }

    static func fuse(_ input: Input, options: Options = .init()) -> Output {
        var output = Output()
        let solos = soloCores(of: input.diarization, options: options)
        guard !solos.isEmpty else { return output }
        var soloSeconds: [Int: Double] = [:]
        for solo in solos { soloSeconds[solo.speaker, default: 0] += solo.end - solo.start }

        // The roster is authoritative: its entries stay distinct people. Other mentions
        // ("Sarah" in a caption) resolve to the one roster name they fit.
        var names = NameTable()
        for name in input.evidence?.roster ?? [] { names.register(name) }
        names.freeze()
        for name in input.attendees { names.register(name) }
        let owner = Owner(name: input.ownerName.flatMap(MeetingNameNormalizer.normalize),
                          selfKey: input.evidence?.selfName.flatMap { names.register($0) })

        // Who spoke into this Mac's microphone.
        if let levels = input.levels {
            output.locality = levels.locality(of: input.diarization, options: options.locality)
            let local = output.locality.filter { $0.value == .local }.map(\.key)
            let hasRemote = output.locality.contains {
                $0.value == .remote && soloSeconds[$0.key, default: 0] >= options.ownerOtherVoiceSeconds
            }
            let hasUnknown = output.locality.contains {
                $0.value == .unknown && soloSeconds[$0.key, default: 0] >= options.ownerOtherVoiceSeconds
            }
            if local.count == 1, hasRemote, !hasUnknown { output.ownerSpeakerID = local[0] }
        }

        // Whole solo turns, edges included: only they pin down how far the marker trails the voice.
        let turns = Self.solos(of: input.diarization, trim: 0, minimum: 0)
        var proposals: [Proposal] = []
        if let speaker = output.ownerSpeakerID, let key = owner.key(in: &names) {
            proposals.append(Proposal(speaker: speaker, key: key, tier: .auto, score: 0.97,
                                      support: soloSeconds[speaker] ?? 0, source: .channel, origin: "channel"))
        }
        if let evidence = input.evidence {
            for index in evidence.sources.indices {
                let (found, lag) = speakingProposals(source: index, evidence: evidence, solos: solos, turns: turns,
                                                     soloSeconds: soloSeconds, names: &names, options: options)
                proposals += found
                output.lag[index] = lag
            }
            proposals += captionProposals(evidence: evidence, diarization: input.diarization,
                                          names: &names, options: options)
        }
        proposals += twoPartyProposals(input: input, output: output, soloSeconds: soloSeconds,
                                       owner: owner, options: options)
        for hint in input.hints {
            guard let key = names.register(hint.name), let speaker = soloSpeaker(at: hint.time, in: input.diarization)
            else { continue }
            proposals.append(Proposal(speaker: speaker, key: key, tier: .suggest, score: 0.3, support: 0,
                                      source: .conversation, origin: "conversation"))
        }

        output.candidates = assign(proposals, input: input, output: output, names: names, owner: owner)
        return output
    }

    // MARK: Speech of one voice alone

    struct Solo: Equatable, Sendable {
        let speaker: Int
        let start: Double
        let end: Double
    }

    /// Stretches where exactly one voice speaks, without their imprecise edges.
    static func soloCores(of diarization: AudioDiarization, options: Options = .init()) -> [Solo] {
        solos(of: diarization, trim: options.soloTrim, minimum: options.minimumSoloCore)
    }

    private static func solos(of diarization: AudioDiarization, trim: Double, minimum: Double) -> [Solo] {
        ((try? diarization.transcriptionChunks(maximumDuration: 3600)) ?? []).compactMap { chunk in
            guard chunk.speakers.count == 1 else { return nil }
            let start = chunk.start + trim, end = chunk.end - trim
            return end > start && end - start >= minimum ? Solo(speaker: chunk.speakers[0], start: start, end: end) : nil
        }
    }

    static func soloSpeaker(at time: Double, in diarization: AudioDiarization) -> Int? {
        let active = Set(diarization.segments.filter { $0.start <= time && time < $0.end }.map(\.speaker))
        return active.count == 1 ? active.first : nil
    }

    // MARK: Names

    /// Maps every spelling of a participant to one key and remembers how to show it.
    struct NameTable: Sendable {
        private(set) var display: [String: MeetingDisplayName] = [:]
        private var frozen = false

        /// Returns the key for a raw label, or nil when it is not a usable name.
        @discardableResult
        mutating func register(_ raw: String) -> String? {
            guard let name = MeetingNameNormalizer.normalize(raw) else { return nil }
            return register(name)
        }

        @discardableResult
        mutating func register(_ name: MeetingDisplayName) -> String {
            if display[name.key] != nil { return name.key }
            if frozen, let match = MeetingNameNormalizer.resolve(name.name, among: display.values.map(\.name)) {
                return MeetingNameNormalizer.key(match)
            }
            display[name.key] = name
            return name.key
        }

        /// From here on a shorter spelling resolves to the one known name it fits.
        mutating func freeze() { frozen = true }

        /// Adds a name under its own spelling even when it resembles a known one.
        mutating func insert(_ name: MeetingDisplayName) -> String {
            if display[name.key] == nil { display[name.key] = name }
            return name.key
        }

        func name(_ key: String) -> MeetingDisplayName? { display[key] }
    }

    /// The person recording: their configured name and how the meeting labelled them.
    private struct Owner {
        let name: MeetingDisplayName?
        let selfKey: String?

        /// The key the owner's voice is proposed under; shown with the owner's own spelling.
        /// Without a name from this Mac the owner stays unnamed: a meeting label is not proof.
        func key(in names: inout NameTable) -> String? {
            name.map { names.insert($0) }
        }

        func matches(_ key: String, in names: NameTable) -> Bool {
            if key == selfKey { return true }
            guard let name, let other = names.name(key) else { return false }
            return MeetingNameNormalizer.match(name.name, other.name) != .none
        }

        var isKnown: Bool { name != nil }
    }

    // MARK: Proposals

    private struct Proposal {
        let speaker: Int
        let key: String
        var tier: MeetingNameTier
        var score: Double
        var support: Double
        let source: MeetingSpeakerCandidate.Source
        /// Proposals with different origins count as independent confirmation.
        let origin: String
    }

    private struct Span {
        let key: String
        let start: Double
        let end: Double
    }

    /// Keeps only the moments where exactly one name was marked.
    private static func exclusive(_ intervals: [Span]) -> [Span] {
        var events: [(time: Double, key: String, delta: Int)] = []
        for interval in intervals where interval.end > interval.start {
            events.append((interval.start, interval.key, 1))
            events.append((interval.end, interval.key, -1))
        }
        events.sort { $0.time == $1.time ? $0.delta < $1.delta : $0.time < $1.time }
        var active: [String: Int] = [:]
        var result: [Span] = []
        var previous: Double?
        for event in events {
            if let start = previous, event.time > start, active.count == 1, let key = active.keys.first {
                if let last = result.last, last.key == key, last.end == start {
                    result[result.count - 1] = Span(key: key, start: last.start, end: event.time)
                } else {
                    result.append(Span(key: key, start: start, end: event.time))
                }
            }
            let count = active[event.key, default: 0] + event.delta
            active[event.key] = count <= 0 ? nil : count
            previous = event.time
        }
        return result
    }

    private struct Tally {
        var seconds = 0.0
        var intervals = 0
        var longest = 0.0
    }

    /// Overlap of each voice's solo speech with each name's marker, with the marker moved `shift` seconds earlier.
    private static func overlaps(_ solos: [Solo], _ spans: [Span], shift: Double, minimum: Double) -> [Int: [String: Tally]] {
        var result: [Int: [String: Tally]] = [:]
        var first = 0
        for solo in solos {
            while first < spans.count, spans[first].end - shift <= solo.start { first += 1 }
            var index = first
            while index < spans.count, spans[index].start - shift < solo.end {
                let overlap = min(solo.end, spans[index].end - shift) - max(solo.start, spans[index].start - shift)
                if overlap > 0 {
                    var tally = result[solo.speaker, default: [:]][spans[index].key, default: Tally()]
                    tally.seconds += overlap
                    if overlap >= minimum { tally.intervals += 1 }
                    tally.longest = max(tally.longest, overlap)
                    result[solo.speaker, default: [:]][spans[index].key] = tally
                }
                index += 1
            }
        }
        return result
    }

    private static func speakingProposals(
        source: Int, evidence: MeetingEvidence, solos: [Solo], turns: [Solo], soloSeconds: [Int: Double],
        names: inout NameTable, options: Options
    ) -> ([Proposal], Double) {
        let hint = min(options.lagRange.upperBound, max(options.lagRange.lowerBound, evidence.sources[source].markerLag))
        var raw: [Span] = []
        for interval in evidence.speaking where interval.source == source {
            guard interval.start.isFinite, interval.end.isFinite, let key = names.register(interval.name) else { continue }
            raw.append(Span(key: key, start: interval.start, end: interval.end))
        }
        let spans = exclusive(raw)
        guard !spans.isEmpty else { return ([], hint) }

        // The marker trails the voice by an unknown, roughly constant delay: take the delay that explains most speech.
        var lag = hint, best = -1.0
        var shift = options.lagRange.lowerBound
        while shift <= options.lagRange.upperBound + 1e-9 {
            let score = overlaps(turns, spans, shift: shift, minimum: options.minimumIntervalOverlap)
                .values.reduce(0.0) { $0 + ($1.values.map(\.seconds).max() ?? 0) }
            if score > best + 1e-6 || (abs(score - best) <= 1e-6 && abs(shift - hint) < abs(lag - hint)) {
                best = score
                lag = shift
            }
            shift += options.lagStep
        }
        if best < options.minimumLagSupport { lag = hint }

        let matrix = overlaps(solos, spans, shift: lag, minimum: options.minimumIntervalOverlap)
        let observed = evidence.coverage.filter { $0.source == source }
            .map { Span(key: "", start: $0.start, end: $0.end) }.sorted { $0.start < $1.start }
        let observedSeconds = observed.isEmpty ? [:] : overlaps(solos, observed, shift: lag, minimum: 0)
        let origin = "speaking:\(source)"
        var proposals: [Proposal] = []
        for (speaker, tallies) in matrix {
            let ranked = tallies.sorted { $0.value.seconds == $1.value.seconds ? $0.key < $1.key : $0.value.seconds > $1.value.seconds }
            guard let top = ranked.first else { continue }
            let covered = tallies.values.reduce(0) { $0 + $1.seconds }
            guard covered > 0 else { continue }
            let dominance = top.value.seconds / covered
            let runnerUp = ranked.count > 1 ? ranked[1].value.seconds / covered : 0
            let visible = observed.isEmpty ? (soloSeconds[speaker] ?? covered)
                : (observedSeconds[speaker]?[""]?.seconds ?? 0)
            let coverage = visible > 0 ? covered / visible : 0
            let tier: MeetingNameTier
            if top.value.seconds >= options.speakingAutoSeconds, dominance >= options.speakingAutoDominance,
               runnerUp <= options.speakingAutoRunnerUp, coverage >= options.speakingAutoCoverage,
               top.value.intervals >= 2 || top.value.longest >= options.speakingAutoSingleInterval {
                tier = .auto
            } else if top.value.seconds >= options.speakingSuggestSeconds, dominance >= options.speakingSuggestDominance {
                tier = .suggest
            } else {
                continue
            }
            proposals.append(Proposal(speaker: speaker, key: top.key, tier: tier,
                                      score: 0.5 + 0.4 * dominance * min(1, top.value.seconds / 30),
                                      support: top.value.seconds, source: .speaking, origin: origin))
        }
        return (proposals, lag)
    }

    // MARK: Captions

    static func tokens(_ text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func trigrams(_ tokens: [String]) -> Set<String> {
        guard tokens.count >= 3 else { return [] }
        return Set((0...(tokens.count - 3)).map { tokens[$0...($0 + 2)].joined(separator: " ") })
    }

    /// How many of the caption's words lie in a three-word run that the turn also contains.
    /// Runs reject chance matches on common words that a bag-of-words score would accept.
    static func coveredTokens(caption: [String], turn: Set<String>) -> Int {
        guard caption.count >= 3 else { return 0 }
        var covered = [Bool](repeating: false, count: caption.count)
        for index in 0...(caption.count - 3) where turn.contains(caption[index...(index + 2)].joined(separator: " ")) {
            covered[index] = true
            covered[index + 1] = true
            covered[index + 2] = true
        }
        return covered.filter { $0 }.count
    }

    private static func captionProposals(
        evidence: MeetingEvidence, diarization: AudioDiarization, names: inout NameTable, options: Options
    ) -> [Proposal] {
        guard !evidence.captions.isEmpty else { return [] }
        // Consecutive transcript segments of the same voice form one turn.
        var turns: [(speakers: [Int], start: Double, end: Double, words: [String])] = []
        for segment in diarization.resolvedTranscriptSegments {
            let words = tokens(segment.text)
            if let last = turns.last, last.speakers == segment.speakers, segment.start - last.end < 2 {
                turns[turns.count - 1] = (last.speakers, last.start, segment.end, last.words + words)
            } else {
                turns.append((segment.speakers, segment.start, segment.end, words))
            }
        }
        let sets = turns.map { trigrams($0.words) }
        var votes: [Int: [String: (tokens: Double, lines: Int)]] = [:]
        for line in evidence.captions {
            let words = tokens(line.text)
            guard words.count >= options.captionMinimumTokens, let key = names.register(line.name) else { continue }
            var bestPerVoices: [[Int]: (index: Int, covered: Int)] = [:]
            for index in turns.indices where turns[index].end >= line.start - options.captionLookBehind
                && turns[index].start <= line.end + options.captionLookAhead {
                let covered = coveredTokens(caption: words, turn: sets[index])
                if covered > (bestPerVoices[turns[index].speakers]?.covered ?? 0) {
                    bestPerVoices[turns[index].speakers] = (index, covered)
                }
            }
            let order = bestPerVoices.values.sorted { $0.covered == $1.covered ? $0.index < $1.index : $0.covered > $1.covered }
            guard let best = order.first, best.covered >= options.captionMinimumTokens,
                  Double(best.covered) >= options.captionLineCoverage * Double(words.count),
                  turns[best.index].speakers.count == 1,
                  Double(order.dropFirst().first?.covered ?? 0) < options.captionRivalShare * Double(best.covered)
            else { continue }
            let speaker = turns[best.index].speakers[0]
            var vote = votes[speaker, default: [:]][key, default: (0, 0)]
            vote.tokens += Double(best.covered)
            vote.lines += 1
            votes[speaker, default: [:]][key] = vote
        }
        var proposals: [Proposal] = []
        for (speaker, tallies) in votes {
            let ranked = tallies.sorted { $0.value.tokens == $1.value.tokens ? $0.key < $1.key : $0.value.tokens > $1.value.tokens }
            guard let top = ranked.first else { continue }
            let total = tallies.values.reduce(0) { $0 + $1.tokens }
            let dominance = top.value.tokens / total
            let tier: MeetingNameTier
            if top.value.tokens >= options.captionAutoTokens, top.value.lines >= options.captionAutoLines,
               dominance >= options.captionAutoDominance {
                tier = .auto
            } else if top.value.tokens >= options.captionSuggestTokens, dominance >= options.captionSuggestDominance {
                tier = .suggest
            } else {
                continue
            }
            proposals.append(Proposal(speaker: speaker, key: top.key, tier: tier,
                                      score: 0.5 + 0.45 * dominance * min(1, top.value.tokens / 60),
                                      support: top.value.tokens, source: .captions, origin: "captions"))
        }
        return proposals
    }

    // MARK: One-to-one meetings

    /// Two voices, one of them the owner, and only one other name on show: no marker needed.
    private static func twoPartyProposals(
        input: Input, output: Output, soloSeconds: [Int: Double], owner: Owner, options: Options
    ) -> [Proposal] {
        let voices = soloSeconds.filter { $0.value >= options.minimumVoiceSeconds }.map(\.key)
        guard voices.count == 2, let mine = output.ownerSpeakerID, voices.contains(mine),
              let other = voices.first(where: { $0 != mine }) else { return [] }
        func people(_ raw: [String]) -> (all: [MeetingDisplayName], others: [MeetingDisplayName]) {
            var seen = Set<String>()
            let all = raw.compactMap(MeetingNameNormalizer.normalize).filter { seen.insert($0.key).inserted }
            let others = all.filter { name in
                guard name.kind == .person, !name.isSelf else { return false }
                guard let ownerName = owner.name else { return true }
                return MeetingNameNormalizer.match(ownerName.name, name.name) == .none
            }
            return (all, others)
        }
        let shown = people(input.evidence?.roster ?? [])
        if shown.others.count == 1, shown.all.count <= 2 {
            return [Proposal(speaker: other, key: shown.others[0].key, tier: .auto, score: 0.9,
                             support: soloSeconds[other] ?? 0, source: .roster, origin: "roster")]
        }
        let invited = people(input.attendees)
        if shown.all.isEmpty, invited.others.count == 1, invited.all.count == 2 {
            return [Proposal(speaker: other, key: invited.others[0].key, tier: .auto, score: 0.85,
                             support: soloSeconds[other] ?? 0, source: .calendar, origin: "calendar")]
        }
        return []
    }

    // MARK: Assignment

    private struct Pair: Hashable {
        let speaker: Int
        let key: String
    }

    private struct Standing {
        var speaker = 0
        var key = ""
        var tier = MeetingNameTier.suggest
        var score = 0.0
        var support = 0.0
        var sources: [MeetingSpeakerCandidate.Source] = []
        /// Independent kinds of evidence behind this name; hearsay from the conversation does not count.
        var origins = Set<String>()

        static func stronger(_ lhs: Standing, _ rhs: Standing) -> Bool {
            if lhs.tier != rhs.tier { return lhs.tier > rhs.tier }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.speaker != rhs.speaker ? lhs.speaker < rhs.speaker : lhs.key < rhs.key
        }
    }

    private static func assign(
        _ proposals: [Proposal], input: Input, output: Output, names: NameTable, owner: Owner
    ) -> [MeetingSpeakerCandidate] {
        var merged: [Pair: Standing] = [:]
        for proposal in proposals {
            if input.dismissed[proposal.speaker]?.contains(proposal.key) == true { continue }
            // The owner's name belongs to the microphone, never to a voice that came in over the call.
            if output.locality[proposal.speaker] == .remote, owner.matches(proposal.key, in: names) { continue }
            let pair = Pair(speaker: proposal.speaker, key: proposal.key)
            var standing = merged[pair] ?? Standing(speaker: proposal.speaker, key: proposal.key)
            standing.tier = max(standing.tier, proposal.tier)
            standing.score = max(standing.score, proposal.score)
            standing.support = max(standing.support, proposal.support)
            if !standing.sources.contains(proposal.source) { standing.sources.append(proposal.source) }
            if proposal.source != .conversation { standing.origins.insert(proposal.origin) }
            merged[pair] = standing
        }
        // Per voice: independent sources that agree confirm each other; ones that disagree weaken the winner.
        var winners: [Standing] = []
        for (_, group) in Dictionary(grouping: merged.values, by: \.speaker) {
            let ranked = group.map { standing -> Standing in
                var standing = standing
                if standing.origins.count >= 2 {
                    standing.tier = .auto
                    standing.score = min(1, standing.score + 0.1 * Double(standing.origins.count - 1))
                }
                return standing
            }.sorted(by: Standing.stronger)
            guard var winner = ranked.first else { continue }
            if ranked.dropFirst().contains(where: { !$0.origins.isEmpty }) { winner.tier = .suggest }
            // Someone else's name on the one local voice needs a human look.
            if winner.speaker == output.ownerSpeakerID, owner.isKnown, !owner.matches(winner.key, in: names) {
                winner.tier = .suggest
            }
            winners.append(winner)
        }
        var holder: [String: Int] = [:]
        var result: [MeetingSpeakerCandidate] = []
        for winner in winners.sorted(by: Standing.stronger) {
            guard let display = names.name(winner.key) else { continue }
            var candidate = MeetingSpeakerCandidate(
                speakerID: winner.speaker, name: display.name, nameKey: winner.key, tier: winner.tier,
                score: winner.score, sources: winner.sources, support: winner.support,
                isOwner: winner.speaker == output.ownerSpeakerID && owner.matches(winner.key, in: names),
                isDevice: display.kind == .device)
            if candidate.isDevice {
                candidate.tier = .suggest
            } else if let first = holder[winner.key] {
                // One name, two voices: a shared account, or one person diarized twice.
                candidate.tier = .suggest
                candidate.sharesNameWith = first
            } else {
                holder[winner.key] = winner.speaker
            }
            result.append(candidate)
        }
        return result.sorted { $0.speakerID < $1.speakerID }
    }
}

/// How long each person spoke, for the recording's overview.
enum MeetingTalkTime {
    struct Entry: Equatable, Identifiable, Sendable {
        let speakerID: Int
        let name: String
        let seconds: Double
        /// Share of all speaking time, 0...1.
        let share: Double
        var id: Int { speakerID }
    }

    static func compute(_ diarization: AudioDiarization) -> [Entry] {
        let grouped = diarization.groupedByProfile
        var seconds: [Int: Double] = [:]
        for segment in grouped.segments where segment.end > segment.start {
            seconds[segment.speaker, default: 0] += segment.end - segment.start
        }
        let total = seconds.values.reduce(0, +)
        guard total > 0 else { return [] }
        return seconds.map { Entry(speakerID: $0.key, name: grouped.displaySpeakerName($0.key), seconds: $0.value, share: $0.value / total) }
            .sorted { $0.seconds == $1.seconds ? $0.speakerID < $1.speakerID : $0.seconds > $1.seconds }
    }
}
