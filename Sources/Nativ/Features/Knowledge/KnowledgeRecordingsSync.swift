import Combine
import Foundation

/// Meetings and voice notes as a library. It exists only while the user has switched it on;
/// dictations never go in, because they are text the user already put somewhere else.
@MainActor
final class KnowledgeRecordingsSync {
    private weak var hub: KnowledgeHub?
    private var subscription: AnyCancellable?

    init(hub: KnowledgeHub) {
        self.hub = hub
    }

    var isEnabled: Bool { hub?.collection(KnowledgeCollection.recordingsID) != nil }

    func setEnabled(_ enabled: Bool) async {
        guard let hub, let store = hub.store else { return }
        if enabled {
            try? await store.createCollection(id: KnowledgeCollection.recordingsID, kind: .recordings, name: String(localized: "Recordings"))
        } else {
            try? await store.deleteCollection(KnowledgeCollection.recordingsID)
        }
        await hub.reloadCollections()
        start()
    }

    /// Follows the recordings store while the library is switched on. A renamed speaker, a new
    /// transcription or a deleted recording reaches the index a few seconds later.
    func start() {
        guard isEnabled else {
            subscription = nil
            return
        }
        subscription = AudioAnalyticsStore.shared.$records
            .debounce(for: .seconds(10), scheduler: RunLoop.main)
            .prepend(AudioAnalyticsStore.shared.records)
            .sink { [weak self] records in
                Task { await self?.sync(records) }
            }
    }

    private func sync(_ records: [AudioTranscriptionRecord]) async {
        guard isEnabled, let hub, let store = hub.store, let indexer = hub.indexer else { return }
        let inputs = records.compactMap(Self.input)
        let keep = Set(inputs.map(\.key))
        let known = (try? await store.sources(in: KnowledgeCollection.recordingsID)) ?? []
        try? await indexer.remove(known.map(\.key).filter { !keep.contains($0) }, from: KnowledgeCollection.recordingsID)
        // Unchanged recordings are recognised by their content and skipped.
        try? await indexer.add(inputs, to: KnowledgeCollection.recordingsID, priority: .discovery)
    }

    /// A recording as timed turns with speaker names; `nil` for a dictation or a recording without words.
    nonisolated static func input(for record: AudioTranscriptionRecord) -> KnowledgeSourceInput? {
        guard record.resolvedKind != .dictation else { return nil }
        var turns: [KnowledgeRecord] = []
        if let diarization = record.diarization?.groupedByProfile {
            turns = diarization.resolvedTranscriptSegments.map { segment in
                KnowledgeRecord(
                    text: segment.text,
                    speaker: segment.speakers.isEmpty ? nil : segment.speakers.map(diarization.speakerName).joined(separator: " + "),
                    start: segment.start, end: segment.end)
            }
        }
        if turns.isEmpty {
            turns = record.transcript.components(separatedBy: "\n\n").map { KnowledgeRecord(text: $0) }
        }
        turns.removeAll { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !turns.isEmpty else { return nil }
        let date = record.recordedAt.formatted(date: .abbreviated, time: .shortened)
        var metadata = ["date": ISO8601DateFormatter().string(from: record.recordedAt)]
        metadata["application"] = record.applicationName
        return KnowledgeSourceInput(
            key: record.id, title: "\(record.displayTitle) (\(date))", metadata: metadata, content: .records(turns))
    }
}
