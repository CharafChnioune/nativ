import AppKit
@preconcurrency import ApplicationServices
import Foundation

/// Watches the meeting window while a meeting is recorded and collects who was
/// there and who was marked as speaking. Everything stays in memory until the
/// recording is saved; nothing is collected unless the user switched this on.
@MainActor
final class MeetingObservationSession {
    /// The most recent result, for the Developer panel.
    static private(set) var lastEvidence: MeetingEvidence?

    private let reader = MeetingAXReader()
    private let screen = MeetingWindowOCR()
    private var builder = MeetingEvidenceBuilder()
    private var knownNames: [String] = []
    private var task: Task<Void, Never>?
    private var teardown: Task<Void, Never>?
    private var generation = UUID()
    private var timeline = MeetingRecordingTimeline()
    private var pauseRevision = 0

    func pause() {
        pauseRevision += 1
        builder.closeOpenIntervals()
    }

    private var startedUptime: TimeInterval = 0

    var isRunning: Bool { task != nil }

    /// `knownNames`: people Nativ already has profiles for; their names on screen need no settling time.
    func start(knownNames: [String] = [], timeline: MeetingRecordingTimeline = MeetingRecordingTimeline()) {
        cancel()
        let id = UUID()
        generation = id
        builder = MeetingEvidenceBuilder()
        self.knownNames = knownNames
        self.timeline = timeline
        startedUptime = timeline.activeTime(at: ProcessInfo.processInfo.systemUptime)
        let previous = teardown
        task = Task { [weak self] in
            // A browser must not be switched back off by the previous session after this one switched it on.
            await previous?.value
            await self?.run(id)
        }
    }

    /// Ends the session and returns what was seen, on the audio timeline: `origin` is the
    /// uptime of the recording's first audio sample.
    func stop(origin: TimeInterval?, duration: TimeInterval?) -> MeetingEvidence? {
        guard task != nil else { return nil }
        let evidence = builder.finished(origin: origin ?? startedUptime, duration: duration)
        cancel()
        Self.lastEvidence = evidence
        return evidence.sources.isEmpty ? nil : evidence
    }

    func cancel() {
        guard task != nil else { return }
        generation = UUID()
        task?.cancel()
        task = nil
        let keep = NSWorkspace.shared.isVoiceOverEnabled
        let previous = teardown
        teardown = Task { [reader] in
            await previous?.value
            await reader.restoreWebAccessibility(keepForAssistiveTechnology: keep)
        }
    }

    // MARK: Loop

    private func run(_ id: UUID) async {
        var target: MeetingTarget?
        var provider = MeetingProvider.generic
        var source = 0
        var focus: [Int]?
        var lastFullScan = -Double.infinity
        var lastInMeeting = 0.0
        var webAccessibilityAttempts = 0
        var failures = 0
        // Screen fallback.
        var labels = MeetingOCRRoster()
        var screenSource: Int?
        var lastLook = -Double.infinity
        var lastTextPass = -Double.infinity
        var lastScreenSpeaker: String?
        var markerFromAccessibility = false

        while generation == id, !Task.isCancelled {
            if timeline.isPaused {
                focus = nil
                lastScreenSpeaker = nil
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            let scanRevision = pauseRevision
            let reads = MeetingNamingPreferences.readMeetingWindow
            guard reads || MeetingNamingPreferences.readScreen else {
                try? await Task.sleep(for: .seconds(5))
                continue
            }
            let trusted = reads && AXIsProcessTrusted()
            if reads, !trusted { builder.note(.accessibilityNotGranted) }

            if target == nil {
                guard let found = await Self.locate(trusted: trusted, reader: reader), generation == id else {
                    try? await Task.sleep(for: .seconds(5))
                    continue
                }
                target = found
                provider = MeetingProvider.named(found.provider) ?? .generic
                source = builder.source(.init(appName: found.appName, bundleID: found.bundleID, provider: provider.id,
                                              host: found.host, title: found.title, method: .accessibility,
                                              markerLag: provider.markerLag))
                focus = nil
                lastFullScan = -.infinity
                lastInMeeting = ProcessInfo.processInfo.systemUptime
                webAccessibilityAttempts = 0
                failures = 0
                labels = MeetingOCRRoster()
                screenSource = nil
                lastScreenSpeaker = nil
                markerFromAccessibility = false
            }
            guard let current = target else { continue }
            guard NSRunningApplication(processIdentifier: current.processID)?.isTerminated == false else {
                builder.gap(source: source)
                target = nil
                continue
            }

            if trusted, provider.readsAccessibility {
                let now = ProcessInfo.processInfo.systemUptime
                // Low power: look half as often.
                let relaxed = ProcessInfo.processInfo.isLowPowerModeEnabled
                let full = focus == nil || now - lastFullScan >= (relaxed ? 20 : 10)
                let scan = await reader.scan(processID: current.processID, windowTitle: current.title,
                                             path: full ? nil : focus, limits: full ? .init() : .focused)
                guard generation == id else { return }
                if timeline.isPaused || scanRevision != pauseRevision { continue }
                if let tree = scan.tree {
                    failures = 0
                    var reading = provider.parse(tree)
                    if full {
                        lastFullScan = now
                        focus = tree.pathToCommonAncestor(of: provider.isFocus)
                        if scan.truncated, reading.roster.isEmpty { builder.note(.treeTruncated) }
                        // Web content that is missing, or lacks the classes the marker lives in, has to be asked for.
                        let hasWebContent = tree.first { $0.role == "AXWebArea" } != nil
                        let needsRequest = !hasWebContent || (provider.needsDOMClasses && !reading.hasSpeakingMarker)
                        if needsRequest, current.engine == .chromium || current.engine == .electron {
                            if webAccessibilityAttempts < 2 {
                                webAccessibilityAttempts += 1
                                _ = await reader.enableWebAccessibility(processID: current.processID, engine: current.engine)
                                focus = nil
                                lastFullScan = now - 7   // the browser needs a moment; look again in about 3 s
                            } else {
                                builder.note(.webTreeUnavailable)
                            }
                        }
                    } else {
                        // The hang-up control lies outside the re-read part; participants or captions are proof enough.
                        reading.inMeeting = reading.inMeeting || !reading.roster.isEmpty || !reading.captions.isEmpty
                        if !reading.inMeeting { focus = nil }
                    }
                    guard !timeline.isPaused, scanRevision == pauseRevision else { continue }
                    builder.add(reading, source: source, at: timeline.activeTime(at: now), period: provider.period)
                    markerFromAccessibility = reading.inMeeting && reading.hasSpeakingMarker && !reading.roster.isEmpty
                    if reading.inMeeting {
                        lastInMeeting = now
                    } else if now - lastInMeeting > 30 {
                        // The call ended or the tab moved on; look for a meeting again.
                        target = nil
                    }
                } else {
                    builder.gap(source: source)
                    markerFromAccessibility = false
                    focus = nil
                    failures += 1
                    if scan.failure == .unresponsive {
                        builder.note(.targetUnresponsive)
                        try? await Task.sleep(for: .seconds(failures >= 3 ? 30 : 5))
                    } else if failures >= 3 {
                        target = nil
                    }
                }
            }

            // The screen fallback: only when accessibility gives no speaking marker for this window.
            let now = ProcessInfo.processInfo.systemUptime
            if MeetingNamingPreferences.readScreen, !markerFromAccessibility, now - lastLook >= 1 {
                // Without permission or a window there is nothing to see; try again in a few seconds.
                lastLook = now + 4
                if ProcessInfo.processInfo.isLowPowerModeEnabled {
                    builder.note(.lowPower)
                } else if let look = await screen.look(processID: current.processID, title: current.title,
                                                       recognizeText: now - lastTextPass >= 5) {
                    guard generation == id else { return }
                    if timeline.isPaused || scanRevision != pauseRevision { continue }
                    lastLook = now
                    let index = screenSource ?? builder.source(.init(
                        appName: current.appName, bundleID: current.bundleID, provider: "screen", host: current.host,
                        title: current.title, method: .screen, markerLag: 0.6))
                    screenSource = index
                    if look.isVisible {
                        if let texts = look.texts {
                            lastTextPass = now
                            labels.update(texts, at: now, knownNames: knownNames + builder.roster)
                        }
                        let speaker = look.frames.count == 1 ? labels.speaker(in: look.frames[0]) : nil
                        // A highlighted tile whose name has not settled yet: read the text again soon.
                        if look.frames.count == 1, speaker == nil { lastTextPass = min(lastTextPass, now - 3) }
                        // One look can catch a hand-over; the same name twice in a row is a speaker.
                        let confirmed = speaker != nil && speaker == lastScreenSpeaker ? speaker : nil
                        lastScreenSpeaker = speaker
                        builder.add(MeetingReading(inMeeting: true, roster: labels.names, speaking: confirmed.map { [$0] } ?? []),
                                    source: index, at: timeline.activeTime(at: now), period: 1)
                    } else {
                        builder.gap(source: index)
                        builder.note(.windowNotVisible)
                        lastScreenSpeaker = nil
                    }
                }
            }

            let period = provider.period * (ProcessInfo.processInfo.isLowPowerModeEnabled ? 2 : 1)
            try? await Task.sleep(for: .seconds(period))
        }
    }

    // MARK: Finding the meeting

    /// Titles of on-screen windows per app. Empty without Screen Recording permission.
    private static func windowTitles() -> [pid_t: [String]] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return [:] }
        var result: [pid_t: [String]] = [:]
        for window in list where (window[kCGWindowLayer as String] as? Int) == 0 {
            guard let processID = window[kCGWindowOwnerPID as String] as? pid_t,
                  let title = window[kCGWindowName as String] as? String, !title.isEmpty else { continue }
            result[processID, default: []].append(title)
        }
        return result
    }

    static func locate(trusted: Bool, reader: MeetingAXReader, suggestionInputs: [MeetingJoinMonitor.AudioInput]? = nil) async -> MeetingTarget? {
        let overrides = MeetingNamingPreferences.debugProviderOverride
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let inputs = suggestionInputs ?? MeetingJoinMonitor.activeInputs()
        if suggestionInputs != nil, inputs.isEmpty { return nil }
        let titles = windowTitles()
        var candidates: [MeetingWindowCandidate] = []
        for application in NSWorkspace.shared.runningApplications where application.activationPolicy == .regular {
            guard let bundleID = application.bundleIdentifier, MeetingHost.app(bundleID: bundleID) != nil else { continue }
            let processID = application.processIdentifier
            let usesMicrophone = MeetingJoinMonitor.usesInput(inputs, appID: bundleID, pid: processID)
            if suggestionInputs != nil && !usesMicrophone { continue }
            let windows: [String?] = titles[processID].map { $0.map(Optional.some) } ?? [nil]
            for title in windows {
                candidates.append(MeetingWindowCandidate(processID: processID, bundleID: bundleID, title: title,
                                                         usesMicrophone: usesMicrophone, isFrontmost: processID == frontmost))
            }
        }
        var shortlist = MeetingLocator.shortlist(candidates)
        if trusted {
            // For browsers the page decides; ask each shortlisted browser once for its windows' addresses.
            var windowsByProcess: [pid_t: [MeetingAXReader.Window]] = [:]
            for index in shortlist.indices where MeetingHost.app(bundleID: shortlist[index].bundleID)?.provider == nil {
                let processID = shortlist[index].processID
                if windowsByProcess[processID] == nil {
                    windowsByProcess[processID] = await reader.windows(of: processID, readAddress: true)
                }
                let windows = windowsByProcess[processID] ?? []
                let match = windows.first { $0.title != nil && $0.title == shortlist[index].title }
                    ?? (shortlist[index].title == nil ? windows.first { $0.isMain } ?? windows.first : nil)
                shortlist[index].address = match?.address
                shortlist[index].isMinimized = match?.isMinimized ?? false
                if shortlist[index].title == nil { shortlist[index].title = match?.title }
            }
        }
        return suggestionInputs != nil ? MeetingLocator.suggestion(for: shortlist) : MeetingLocator.choose(shortlist, overrides: overrides)
    }
}
