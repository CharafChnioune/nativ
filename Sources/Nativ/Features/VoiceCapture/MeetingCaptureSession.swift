import AppKit
import Foundation

/// Collects what is known about a meeting while it is recorded and stores it
/// with the recording when it stops. Owned by `AudioCaptureLibrary`.
@MainActor
final class MeetingCaptureSession {
    /// The online meeting being recorded appears to be over (only with "Stop when the meeting ends").
    var onMeetingEnded: (() -> Void)?

    private let contexts: MeetingContextStore
    private let observation = MeetingObservationSession()
    private var isActive = false
    private var calendarEvent: MeetingContext.CalendarEvent?
    private var endWatch: Task<Void, Never>?

    init(contexts: MeetingContextStore = .shared) {
        self.contexts = contexts
        MeetingNamingPreferences.registerDefaults()
    }

    /// `meter` is set for recordings that include system audio, i.e. online meetings.
    func begin(knownNames: [String], meter: MeetingTrackActivityMeter?, timeline: MeetingRecordingTimeline) {
        isActive = true
        calendarEvent = MeetingNamingPreferences.useCalendar ? MeetingCalendar.currentEvent() : nil
        observation.start(knownNames: knownNames, timeline: timeline)
        endWatch?.cancel()
        endWatch = meter.map { meter in
            Task { [weak self] in
                var detector = MeetingEndDetector()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    guard !Task.isCancelled, MeetingNamingPreferences.stopWhenMeetingEnds else { continue }
                    if timeline.isPaused { detector = MeetingEndDetector(); continue }
                    let usesMicrophone = NSWorkspace.shared.runningApplications.contains { application in
                        application.bundleIdentifier.flatMap(MeetingHost.app(bundleID:)) != nil
                            && MeetingJoinMonitor.isInputRunning(forProcessIdentifier: application.processIdentifier)
                    }
                    if detector.update(now: timeline.activeTime(at: ProcessInfo.processInfo.systemUptime), meetingAppUsesMicrophone: usesMicrophone,
                                       systemSilentSeconds: meter.systemSilentSeconds()) {
                        self?.onMeetingEnded?()
                        return
                    }
                }
            }
        }
    }

    func pause() { observation.pause() }

    /// Stores the meeting's context next to the recording. Returns nil when there is nothing worth keeping.
    func finish(recordID: String, levels: MeetingTrackActivityMeter.Snapshot?, duration: TimeInterval?) async -> MeetingContext? {
        guard isActive else { return nil }
        isActive = false
        endWatch?.cancel()
        endWatch = nil
        var context = MeetingContext(recordID: recordID)
        context.levels = levels?.levels
        context.calendar = calendarEvent
        calendarEvent = nil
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
        calendarEvent = nil
        endWatch?.cancel()
        endWatch = nil
        observation.cancel()
    }
}
