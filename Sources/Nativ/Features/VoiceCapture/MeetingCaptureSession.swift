import Foundation

/// Collects what is known about a meeting while it is recorded and stores it
/// with the recording when it stops. Owned by `AudioCaptureLibrary`.
@MainActor
final class MeetingCaptureSession {
    private let contexts: MeetingContextStore
    private let observation = MeetingObservationSession()
    private var isActive = false

    init(contexts: MeetingContextStore = .shared) {
        self.contexts = contexts
        MeetingNamingPreferences.registerDefaults()
    }

    func begin() {
        isActive = true
        observation.start()
    }

    /// Stores the meeting's context next to the recording. Returns nil when there is nothing worth keeping.
    func finish(recordID: String, levels: MeetingTrackActivityMeter.Snapshot?, duration: TimeInterval?) async -> MeetingContext? {
        guard isActive else { return nil }
        isActive = false
        var context = MeetingContext(recordID: recordID)
        context.levels = levels?.levels
        if let evidence = observation.stop(origin: levels?.originUptime, duration: duration) {
            context.evidence = evidence
            // The source that actually read the meeting names it best; otherwise the first one found.
            let source = evidence.sources.first { $0.provider != MeetingProvider.generic.id } ?? evidence.sources.first
            context.appName = source?.appName
            context.windowTitle = source?.title
        }
        guard !context.isEmpty else { return nil }
        do {
            try contexts.save(context)
            return context
        } catch {
            // The recording itself is unaffected; it only loses automatic names.
            NSLog("Nativ could not save meeting context: %@", error.localizedDescription)
            return nil
        }
    }

    /// The recording was restarted, deleted or failed.
    func discard() {
        isActive = false
        observation.cancel()
    }
}
