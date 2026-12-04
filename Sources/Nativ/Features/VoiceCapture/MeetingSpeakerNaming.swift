import Combine
import Foundation

/// Applies names found by `MeetingSpeakerFusion` to a recording's voices and to
/// the voice-profile library, around the unchanged upstream voice matcher:
/// `prepare` runs before it, `reconcile` after it.
@MainActor
final class MeetingSpeakerNamer: ObservableObject {
    /// A name that needs the user's decision before it is used.
    struct Pending: Identifiable, Equatable, Sendable {
        enum Reason: Equatable, Sendable {
            /// Evidence is thin or sources disagree.
            case weakEvidence
            /// Strong evidence that has not been applied (automatic naming is off, or it has not run yet).
            case notApplied
            /// The voice matcher linked this voice to someone else.
            case voiceDisagrees(profileName: String)
            /// A profile with this name exists, but this voice does not sound like it.
            case voiceDoesNotMatch(profileName: String)
            /// A profile with this name is used in other recordings and has no voice to compare with.
            case cannotVerify(profileName: String)
            /// The name already went to another voice of this recording.
            case sharedName(otherSpeakerID: Int)
            /// The microphone says this is the owner, their known voice does not.
            case isThisYou
        }

        let candidate: MeetingSpeakerCandidate
        let reason: Reason
        var id: String { candidate.id }
    }

    struct Options: Sendable {
        /// Below this similarity a same-named profile is treated as a different person.
        var plausibleSimilarity = 0.40
        var ownerSimilarity = 0.50
        /// Choosing among the few people known to be present is far easier than among
        /// everyone ever recorded, so these sit below the open matcher's 0.75 / 0.15.
        var participantSimilarity = 0.55
        var participantMargin = 0.15
        var participantSuggestSimilarity = 0.40
        var participantSuggestMargin = 0.08
    }

    @Published private(set) var pending: [String: [Pending]] = [:]
    @Published var lastError: String?

    private let store: AudioAnalyticsStore
    private let contexts: MeetingContextStore
    private let audioURL: (AudioTranscriptionRecord) -> URL?
    private let extract: @Sendable (URL, AudioDiarization, Int) async throws -> SpeakerVoiceEmbedding
    private let preferences: UserDefaults
    private let options: Options
    /// Reasons found while applying (they need the voice model) and not derivable from a dry look.
    private var reviewReasons: [String: [String: Pending.Reason]] = [:]
    /// Voices that sound like a participant, but not clearly enough to link on their own.
    private var voiceSuggestions: [String: [MeetingSpeakerCandidate]] = [:]

    init(store: AudioAnalyticsStore, contexts: MeetingContextStore,
         audioURL: @escaping (AudioTranscriptionRecord) -> URL?,
         extract: @escaping @Sendable (URL, AudioDiarization, Int) async throws -> SpeakerVoiceEmbedding,
         preferences: UserDefaults = .standard, options: Options = .init()) {
        self.store = store
        self.contexts = contexts
        self.audioURL = audioURL
        self.extract = extract
        self.preferences = preferences
        self.options = options
        MeetingNamingPreferences.registerDefaults(preferences)
    }

    // MARK: Fusion

    private var appliesAutomatically: Bool { preferences.bool(forKey: MeetingNamingPreferences.applyAutomaticallyKey) }
    private var remembersVoices: Bool { preferences.bool(forKey: MeetingNamingPreferences.rememberVoicesKey) }

    /// The remembered profile of the person recording, if it still exists.
    var ownerProfile: AudioSpeakerProfile? {
        guard let id = preferences.string(forKey: MeetingNamingPreferences.ownerProfileIDKey) else { return nil }
        guard let profile = store.profile(withID: id) else {
            preferences.removeObject(forKey: MeetingNamingPreferences.ownerProfileIDKey)
            return nil
        }
        return profile
    }

    /// The owner's name comes from this Mac, never from a label in the meeting window:
    /// participants choose their own labels, including ones that say "(me)".
    var ownerName: String {
        ownerProfile?.name ?? MeetingNamingPreferences.explicitOwnerName(preferences) ?? NSFullUserName()
    }

    func fusion(for recordID: String) -> MeetingSpeakerFusion.Output? {
        guard let record = store.record(withID: recordID), record.resolvedKind == .meeting,
              let diarization = record.diarization, diarization.hasCompletedTranscription,
              let context = contexts.context(for: recordID) else { return nil }
        let fingerprint = try? AudioSpeakerReviewUndo.segmentationFingerprint(diarization)
        var dismissed: [Int: Set<String>] = [:]
        for item in context.dismissed where item.fingerprint == fingerprint {
            dismissed[item.speakerID, default: []].insert(item.nameKey)
        }
        return MeetingSpeakerFusion.fuse(.init(
            diarization: diarization, evidence: context.evidence, levels: context.levels,
            attendees: context.calendar?.attendees ?? [], ownerName: ownerName,
            hints: context.hints, dismissed: dismissed))
    }

    // MARK: Before voice matching

    /// Labels voices of people Nativ has no profile for yet, so the voice matcher
    /// creates their profile under the real name instead of "Unnamed speaker".
    func prepare(recordID: String) {
        guard appliesAutomatically, let output = fusion(for: recordID),
              let diarization = store.record(withID: recordID)?.diarization else { return }
        for candidate in output.candidates where candidate.tier == .auto && !candidate.isDevice
            && candidate.sharesNameWith == nil {
            let slot = String(candidate.speakerID)
            guard diarization.speakerProfileIDs?[slot] == nil,
                  (diarization.speakerNames?[slot] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  // A known person is recognised by voice first; `reconcile` handles a miss.
                  target(for: candidate, excluding: nil) == nil else { continue }
            store.updateSpeakerName(candidate.name, speakerID: candidate.speakerID, for: recordID)
        }
    }

    // MARK: After voice matching

    /// Applies every strong name and lists the rest for review. Safe to run again.
    func reconcile(recordID: String) async {
        guard let output = fusion(for: recordID) else {
            refresh(recordID: recordID)
            return
        }
        for candidate in output.candidates where appliesAutomatically && candidate.tier == .auto && !candidate.isDevice
            && candidate.sharesNameWith == nil {
            do {
                let reason = try await apply(candidate, recordID: recordID, confirmedByUser: false)
                reviewReasons[recordID, default: [:]][candidate.id] = reason
            } catch is CancellationError {
                return
            } catch {
                lastError = error.localizedDescription
            }
        }
        await matchParticipantVoices(recordID: recordID, named: Set(output.candidates.map(\.speakerID)))
        refresh(recordID: recordID)
    }

    // MARK: People known to be present

    /// Named profiles, for "Who was there?".
    var knownPeople: [AudioSpeakerProfile] {
        store.speakerProfiles.filter { !Self.isPlaceholder($0.name) }
    }

    /// Everyone known to be in this meeting: picked by the user, shown by the meeting app or invited.
    func participants(recordID: String) -> [AudioSpeakerProfile] {
        guard let context = contexts.context(for: recordID) else { return [] }
        let picked = Set(context.participantProfileIDs)
        let names = Set(((context.evidence?.roster ?? []) + (context.calendar?.attendees ?? []))
            .compactMap { MeetingNameNormalizer.normalize($0)?.key })
        return knownPeople.filter { picked.contains($0.id) || names.contains(MeetingNameNormalizer.key($0.name)) }
    }

    /// The user says who was (not) there; voices are then matched within that group.
    func setParticipant(_ profileID: String, present: Bool, recordID: String) async {
        do {
            try contexts.updateOrCreate(recordID) { context in
                context.participantProfileIDs.removeAll { $0 == profileID }
                if present { context.participantProfileIDs.append(profileID) }
            }
        } catch {
            lastError = error.localizedDescription
        }
        await reconcile(recordID: recordID)
    }

    /// Voices nothing else named are compared with the known voices of the people present only.
    private func matchParticipantVoices(recordID: String, named: Set<Int>) async {
        voiceSuggestions[recordID] = nil
        guard let diarization = store.record(withID: recordID)?.diarization else { return }
        let linkedHere = Set((diarization.speakerProfileIDs ?? [:]).values)
        let people = participants(recordID: recordID).filter { hasVoiceElsewhere($0, recordID) && !linkedHere.contains($0.id) }
        guard !people.isEmpty else { return }
        let fingerprint = try? AudioSpeakerReviewUndo.segmentationFingerprint(diarization)
        let dismissed = contexts.context(for: recordID)?.dismissed.filter { $0.fingerprint == fingerprint } ?? []

        struct Score {
            let speaker: Int
            let profile: AudioSpeakerProfile
            let best: Double
            let margin: Double
        }
        var scores: [Score] = []
        for speaker in diarization.speakerIDs where !named.contains(speaker) {
            let linked = diarization.speakerProfileIDs?[String(speaker)].flatMap(store.profile(withID:))
            // Only voices that are still anonymous: unlinked, or a placeholder made for this recording.
            guard linked == nil || (Self.isPlaceholder(linked!.name) && isFresh(linked!, recordID: recordID)) else { continue }
            guard let voice = try? await embedding(recordID: recordID, speakerID: speaker) else { continue }
            let ranked = people.compactMap { person in similarity(voice, to: person, excluding: recordID).map { (person, $0) } }
                .filter { pair in !dismissed.contains { $0.speakerID == speaker && $0.nameKey == MeetingNameNormalizer.key(pair.0.name) } }
                .sorted { $0.1 > $1.1 }
            guard let top = ranked.first else { continue }
            scores.append(Score(speaker: speaker, profile: top.0, best: top.1, margin: top.1 - (ranked.dropFirst().first?.1 ?? 0)))
        }
        var takenProfiles = Set<String>()
        var suggestions: [MeetingSpeakerCandidate] = []
        for score in scores.sorted(by: { $0.best > $1.best }) where takenProfiles.insert(score.profile.id).inserted {
            var candidate = MeetingSpeakerCandidate(
                speakerID: score.speaker, name: score.profile.name, nameKey: MeetingNameNormalizer.key(score.profile.name),
                tier: .suggest, score: score.best, sources: [.voice], support: score.best)
            if appliesAutomatically, score.best >= options.participantSimilarity, score.margin >= options.participantMargin {
                candidate.tier = .auto
                do {
                    if let reason = try await apply(candidate, recordID: recordID, confirmedByUser: false) {
                        reviewReasons[recordID, default: [:]][candidate.id] = reason
                        suggestions.append(candidate)
                    }
                } catch {
                    lastError = error.localizedDescription
                }
            } else if score.best >= options.participantSuggestSimilarity, score.margin >= options.participantSuggestMargin {
                suggestions.append(candidate)
            }
        }
        voiceSuggestions[recordID] = suggestions.isEmpty ? nil : suggestions
    }

    /// Recomputes what still needs the user, without changing anything.
    func refresh(recordID: String) {
        guard let output = fusion(for: recordID),
              let diarization = store.record(withID: recordID)?.diarization else {
            if pending[recordID] != nil { pending[recordID] = nil }
            return
        }
        var items: [Pending] = []
        let fromVoices = (voiceSuggestions[recordID] ?? []).filter { suggestion in
            diarization.speakerIDs.contains(suggestion.speakerID)
                && !output.candidates.contains { $0.speakerID == suggestion.speakerID }
        }
        for candidate in output.candidates + fromVoices where !candidate.isDevice && !isSatisfied(candidate, diarization) {
            let reason: Pending.Reason
            if let stored = reviewReasons[recordID]?[candidate.id] {
                reason = stored
            } else if let other = candidate.sharesNameWith {
                reason = .sharedName(otherSpeakerID: other)
            } else if let linked = diarization.speakerProfileIDs?[String(candidate.speakerID)].flatMap(store.profile(withID:)),
                      !Self.isPlaceholder(linked.name) {
                reason = .voiceDisagrees(profileName: linked.name)
            } else {
                reason = candidate.tier == .auto ? .notApplied : .weakEvidence
            }
            items.append(Pending(candidate: candidate, reason: reason))
        }
        if pending[recordID] != items { pending[recordID] = items.isEmpty ? nil : items }
    }

    func confirm(_ item: Pending, recordID: String) async {
        do {
            _ = try await apply(item.candidate, recordID: recordID, confirmedByUser: true)
            reviewReasons[recordID]?[item.candidate.id] = nil
            voiceSuggestions[recordID]?.removeAll { $0.id == item.candidate.id }
        } catch is CancellationError {
            return
        } catch {
            lastError = error.localizedDescription
        }
        refresh(recordID: recordID)
    }

    func confirmAll(recordID: String) async {
        for item in pending[recordID] ?? [] where item.reason == .notApplied || item.reason == .weakEvidence {
            await confirm(item, recordID: recordID)
        }
    }

    /// "This voice is not that person": the name is not proposed for it again.
    func dismiss(_ item: Pending, recordID: String) {
        reject(name: item.candidate.nameKey, speakerID: item.candidate.speakerID, recordID: recordID)
        reviewReasons[recordID]?[item.candidate.id] = nil
        voiceSuggestions[recordID]?.removeAll { $0.id == item.candidate.id }
        refresh(recordID: recordID)
    }

    /// Voices of this recording that still have no real name.
    func unnamedSpeakers(recordID: String) -> Set<Int> {
        guard let diarization = store.record(withID: recordID)?.diarization else { return [] }
        return Set(diarization.speakerIDs.filter { speaker in
            let name = diarization.speakerNames?[String(speaker)]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty || Self.isPlaceholder(name)
        })
    }

    /// Stores what the conversation itself revealed; shown as suggestions.
    func setHints(_ hints: [MeetingNameHint], recordID: String) {
        do {
            try contexts.updateOrCreate(recordID) { $0.hints = Array(hints.prefix(50)) }
        } catch {
            lastError = error.localizedDescription
        }
        refresh(recordID: recordID)
    }

    private func reject(name key: String, speakerID: Int, recordID: String) {
        guard let diarization = store.record(withID: recordID)?.diarization,
              let fingerprint = try? AudioSpeakerReviewUndo.segmentationFingerprint(diarization) else { return }
        do {
            try contexts.updateOrCreate(recordID) { context in
                let dismissal = MeetingContext.Dismissal(speakerID: speakerID, nameKey: key, fingerprint: fingerprint)
                if !context.dismissed.contains(dismissal) { context.dismissed.append(dismissal) }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Applying one name

    static func isPlaceholder(_ name: String) -> Bool {
        name.range(of: #"^unnamed speaker \d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The voice already carries this name (as a label or through its profile).
    private func isSatisfied(_ candidate: MeetingSpeakerCandidate, _ diarization: AudioDiarization) -> Bool {
        let slot = String(candidate.speakerID)
        if candidate.isOwner, let owner = ownerProfile, diarization.speakerProfileIDs?[slot] == owner.id { return true }
        guard let name = diarization.speakerNames?[slot] else { return false }
        return MeetingNameNormalizer.key(name) == candidate.nameKey
    }

    /// The existing profile this name refers to: the owner's for the owner, else the one with exactly this name.
    private func target(for candidate: MeetingSpeakerCandidate, excluding linkedID: String?) -> AudioSpeakerProfile? {
        if candidate.isOwner, let owner = ownerProfile, owner.id != linkedID { return owner }
        let matches = store.speakerProfiles.filter {
            $0.id != linkedID && MeetingNameNormalizer.key($0.name) == candidate.nameKey
        }
        // Prefer the profile that already knows the voice.
        return matches.first(where: \.hasCurrentVoiceSample) ?? matches.first
    }

    /// Created by the voice matcher for this recording alone: nothing else depends on it yet.
    private func isFresh(_ profile: AudioSpeakerProfile, recordID: String) -> Bool {
        store.records(linkedToProfileID: profile.id).allSatisfy { $0.id == recordID }
            && (profile.voiceSamples ?? []).allSatisfy { $0.recordID == recordID }
    }

    private func similarity(_ embedding: SpeakerVoiceEmbedding, to profile: AudioSpeakerProfile, excluding recordID: String) -> Double? {
        (profile.voiceSamples ?? []).filter { $0.recordID != recordID && (try? $0.embedding.validate()) != nil }
            .compactMap { AudioSpeakerMatcher.cosine(embedding.vector, $0.embedding.vector) }.max()
    }

    private func embedding(recordID: String, speakerID: Int) async throws -> SpeakerVoiceEmbedding? {
        if let saved = store.voiceEmbedding(recordID: recordID, speakerID: speakerID) { return saved }
        guard let record = store.record(withID: recordID), let diarization = record.diarization,
              (try? SpeakerVoiceEmbeddingExtractor.windows(diarization: diarization, speakerID: speakerID)) != nil,
              let url = audioURL(record) else { return nil }
        let result = try await extract(url, diarization, speakerID)
        try result.validate()
        try Task.checkCancellation()
        // The recording may have been edited or transcribed again while the voice model ran.
        guard store.record(withID: recordID)?.diarization?.hasSameSegmentation(as: diarization) == true else {
            throw AudioSpeakerProfileError.recordingChanged
        }
        return result
    }

    /// Returns a reason when the name must be reviewed instead of applied.
    private func apply(_ candidate: MeetingSpeakerCandidate, recordID: String, confirmedByUser: Bool) async throws -> Pending.Reason? {
        guard let diarization = store.record(withID: recordID)?.diarization,
              diarization.speakerIDs.contains(candidate.speakerID) else { return nil }
        let slot = String(candidate.speakerID)
        let linked = diarization.speakerProfileIDs?[slot].flatMap(store.profile(withID:))
        let target = target(for: candidate, excluding: linked?.id)

        if let linked {
            let carriesName = MeetingNameNormalizer.key(linked.name) == candidate.nameKey
                || (candidate.isOwner && linked.id == ownerProfile?.id)
            let fresh = isFresh(linked, recordID: recordID)
            if carriesName, target == nil || !fresh {
                if fresh { log(candidate, recordID: recordID, action: .created(profileID: linked.id), confirmedByUser) }
                rememberOwner(candidate, profileID: linked.id)
                return nil
            }
            if fresh, let target {
                // The voice matcher missed a person we know (another microphone, a cold): fold its new profile into theirs.
                let voice = store.voiceEmbedding(recordID: recordID, speakerID: candidate.speakerID, profileID: linked.id)
                if !confirmedByUser, let reason = mismatch(voice, target, candidate, recordID) { return reason }
                let voiced = target.hasCurrentVoiceSample
                let merged = try store.linkSpeaker(speakerID: candidate.speakerID, recordID: recordID,
                                                   profileID: target.id, expectedDiarization: diarization)
                if !voiced, remembersVoices, let voice, let current = store.record(withID: recordID)?.diarization {
                    try? store.enrollVoice(voice, profileID: target.id, recordID: recordID, speakerID: merged,
                                           expectedDiarization: current)
                }
                if store.records(linkedToProfileID: linked.id).isEmpty { try? store.deleteSpeakerProfile(id: linked.id) }
                log(candidate, recordID: recordID, speakerID: merged, action: .linked(profileID: target.id), confirmedByUser)
                rememberOwner(candidate, profileID: target.id)
                return nil
            }
            if Self.isPlaceholder(linked.name), target == nil {
                // A voice Nativ already knew without a name: every older recording gets the name too.
                try store.renameSpeakerProfile(id: linked.id, name: candidate.name)
                log(candidate, recordID: recordID, action: .renamed(profileID: linked.id, from: linked.name), confirmedByUser)
                rememberOwner(candidate, profileID: linked.id)
                return nil
            }
            guard confirmedByUser else { return .voiceDisagrees(profileName: linked.name) }
        }

        if let target {
            if !confirmedByUser {
                // The user unlinked this person from this voice before; do not put them back.
                if diarization.dismissedSpeakerSuggestions?[slot]?.contains(target.id) == true { return nil }
                let voice = hasVoiceElsewhere(target, recordID)
                    ? try await embedding(recordID: recordID, speakerID: candidate.speakerID) : nil
                if let reason = mismatch(voice, target, candidate, recordID) { return reason }
            }
            guard let current = store.record(withID: recordID)?.diarization,
                  current.hasSameSegmentation(as: diarization) else { throw AudioSpeakerProfileError.recordingChanged }
            let merged = try store.linkSpeaker(speakerID: candidate.speakerID, recordID: recordID,
                                               profileID: target.id, expectedDiarization: confirmedByUser ? nil : current)
            await enrollFirstVoice(profileID: target.id, recordID: recordID, speakerID: merged)
            log(candidate, recordID: recordID, speakerID: merged, action: .linked(profileID: target.id), confirmedByUser)
            rememberOwner(candidate, profileID: target.id)
        } else {
            let profile = try store.createAndLinkSpeakerProfile(name: candidate.name, speakerID: candidate.speakerID,
                                                                recordID: recordID)
            await enrollFirstVoice(profileID: profile.id, recordID: recordID, speakerID: candidate.speakerID)
            log(candidate, recordID: recordID, action: .created(profileID: profile.id), confirmedByUser)
            rememberOwner(candidate, profileID: profile.id)
        }
        return nil
    }

    private func hasVoiceElsewhere(_ profile: AudioSpeakerProfile, _ recordID: String) -> Bool {
        (profile.voiceSamples ?? []).contains { $0.recordID != recordID && (try? $0.embedding.validate()) != nil }
    }

    /// Display names are chosen by participants, so a name alone never binds a voice to
    /// an identity the library already relies on: the voice must sound like the profile,
    /// and a profile without a voice that other recordings use needs the user's word.
    private func mismatch(_ voice: SpeakerVoiceEmbedding?, _ target: AudioSpeakerProfile,
                          _ candidate: MeetingSpeakerCandidate, _ recordID: String) -> Pending.Reason? {
        guard hasVoiceElsewhere(target, recordID) else {
            // The owner is identified by this Mac's microphone, not by a label someone typed.
            if candidate.isOwner { return nil }
            let usedElsewhere = store.records(linkedToProfileID: target.id).contains { $0.id != recordID }
            return usedElsewhere ? .cannotVerify(profileName: target.name) : nil
        }
        let needed = candidate.isOwner ? options.ownerSimilarity : options.plausibleSimilarity
        if let voice, let score = similarity(voice, to: target, excluding: recordID), score >= needed { return nil }
        return candidate.isOwner ? .isThisYou : .voiceDoesNotMatch(profileName: target.name)
    }

    /// One sample per profile: the upstream matcher averages samples, so a second one from
    /// another microphone would lower the score of matches that work today.
    private func enrollFirstVoice(profileID: String, recordID: String, speakerID: Int) async {
        guard remembersVoices, store.profile(withID: profileID)?.hasCurrentVoiceSample == false else { return }
        do {
            guard let voice = try await embedding(recordID: recordID, speakerID: speakerID),
                  let current = store.record(withID: recordID)?.diarization else { return }
            try store.enrollVoice(voice, profileID: profileID, recordID: recordID, speakerID: speakerID,
                                  expectedDiarization: current)
        } catch {
            // The name is in place; a voice sample can be added from a later recording.
        }
    }

    private func rememberOwner(_ candidate: MeetingSpeakerCandidate, profileID: String) {
        guard candidate.isOwner, ownerProfile == nil else { return }
        preferences.set(profileID, forKey: MeetingNamingPreferences.ownerProfileIDKey)
    }

    private func log(_ candidate: MeetingSpeakerCandidate, recordID: String, speakerID: Int? = nil,
                     action: MeetingNamingLogEntry.Action, _ confirmedByUser: Bool) {
        guard let diarization = store.record(withID: recordID)?.diarization,
              let fingerprint = try? AudioSpeakerReviewUndo.segmentationFingerprint(diarization) else { return }
        let speaker = speakerID ?? candidate.speakerID
        do {
            try contexts.updateOrCreate(recordID) { context in
                // Running again must not rewrite what is already recorded.
                if context.log.contains(where: {
                    $0.speakerID == speaker && $0.fingerprint == fingerprint && $0.name == candidate.name && $0.action == action
                }) { return }
                // One entry per voice: a later step replaces what an earlier one recorded.
                context.log.removeAll { $0.speakerID == speaker && $0.fingerprint == fingerprint }
                context.log.append(MeetingNamingLogEntry(speakerID: speaker, fingerprint: fingerprint, name: candidate.name,
                                                         sources: candidate.sources, action: action,
                                                         confirmedByUser: confirmedByUser))
                if context.log.count > 200 { context.log.removeFirst(context.log.count - 200) }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Undo

    /// The naming steps that still describe this recording, newest last.
    func applied(for recordID: String) -> [MeetingNamingLogEntry] {
        guard let diarization = store.record(withID: recordID)?.diarization,
              let fingerprint = try? AudioSpeakerReviewUndo.segmentationFingerprint(diarization),
              let context = contexts.context(for: recordID) else { return [] }
        return context.log.filter { entry in
            entry.fingerprint == fingerprint && diarization.speakerIDs.contains(entry.speakerID)
                && MeetingNameNormalizer.key(diarization.speakerName(entry.speakerID)) == MeetingNameNormalizer.key(entry.name)
        }
    }

    /// Takes a naming step back and keeps the name from being proposed for that voice again.
    func undo(_ entry: MeetingNamingLogEntry, recordID: String) {
        guard applied(for: recordID).contains(where: { $0.id == entry.id }) else {
            lastError = String(localized: "This speaker changed after it was named. Undo is no longer available.")
            return
        }
        do {
            switch entry.action {
            case .labeled:
                store.updateSpeakerName("", speakerID: entry.speakerID, for: recordID)
            case .linked:
                try store.linkSpeaker(speakerID: entry.speakerID, recordID: recordID, profileID: nil)
            case .created(let profileID):
                try store.linkSpeaker(speakerID: entry.speakerID, recordID: recordID, profileID: nil)
                if store.records(linkedToProfileID: profileID).isEmpty { try store.deleteSpeakerProfile(id: profileID) }
            case .renamed(let profileID, let previous):
                try store.renameSpeakerProfile(id: profileID, name: previous)
            }
            if case .created(let profileID) = entry.action,
               preferences.string(forKey: MeetingNamingPreferences.ownerProfileIDKey) == profileID {
                preferences.removeObject(forKey: MeetingNamingPreferences.ownerProfileIDKey)
            }
            try contexts.update(recordID) { $0.log.removeAll { $0.id == entry.id } }
            reject(name: MeetingNameNormalizer.key(entry.name), speakerID: entry.speakerID, recordID: recordID)
        } catch {
            lastError = error.localizedDescription
        }
        refresh(recordID: recordID)
    }

    /// Removes everything Nativ kept about the meeting besides audio and transcript. Names already applied stay.
    func forget(recordID: String) {
        contexts.remove(recordID: recordID)
        reviewReasons[recordID] = nil
        refresh(recordID: recordID)
    }
}
