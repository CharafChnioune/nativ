import AppKit
import Combine
import NativServerKit

@MainActor
final class VoiceCaptureCoordinator {
    var transcriptionConfigurationProvider:
        (@MainActor @Sendable () -> VoiceTranscriptionConfiguration?)?

    private let shortcutMonitor = FnControlShortcutMonitor()
    private let recorder = VoiceAudioRecorder()
    private let overlay = VoiceCaptureOverlayController()
    private let analytics = AudioAnalyticsStore.shared
    private let wakeWordMonitor = VoiceWakeWordMonitor.shared
    private let wakeWordPowerMonitor = VoiceWakeWordPowerMonitor()
    private var isWakeWordCapture = false
    private var wakeWordInsertionTarget: VoiceTranscriptInsertionTarget?
    private var observations = Set<AnyCancellable>()
    private var isActive = false
    private var isOtherAudioBusy = false
    private var isSystemSleeping = false
    private var isDisplaySleeping = false
    private var isSessionInactive = false
    private var permissionTask: Task<Void, Never>?
    private var transcriptionTasks: [UUID: Task<Void, Never>] = [:]
    private var audioDeletionTasks: [URL: Task<Void, Never>] = [:]
    private var activeOverlayTranscriptionID: UUID?
    private var isShortcutHeld = false
    private var isHandsFreeMode = false
    private var isPresentingAlert = false {
        didSet { updateWakeWordListening() }
    }
    private var hasShownInsertionPermissionAlert = false

    init() {
        wakeWordPowerMonitor.onChange = { [weak self] in self?.updateWakeWordListening() }
        shortcutMonitor.onChange = { [weak self] isHeld in
            self?.handleShortcutChange(isHeld)
        }
        shortcutMonitor.onRetry = { [weak self] in
            self?.retryLastTranscription()
        }
        overlay.setDictationCancelAction { [weak self] in
            self?.cancelCapture()
        }
        recorder.onMeterUpdate = { [weak self] level, elapsed in
            self?.overlay.update(level: level, elapsed: elapsed)
        }

        recorder.onRecordingFailure = { [weak self] error, savedURL in
            self?.recordingInterrupted(error, savedURL: savedURL)
        }
        wakeWordMonitor.confirm = { [weak self] audio in
            guard let self else { throw CancellationError() }
            return try await self.confirmWakeWord(audio)
        }
        wakeWordMonitor.onConfirmed = { [weak self] in
            guard let self, self.canListenForWakeWord else { return }
            guard (try? AudioInputDeviceResolver.captureDeviceID(
                preferredID: AudioInputDevicePreferences.shared.selectedDeviceID, passive: true
            )) != nil else {
                AudioInputDevicePreferences.shared.refresh()
                self.updateWakeWordListening()
                if AudioInputDevicePreferences.shared.effectiveDeviceID == nil {
                    self.overlay.showMicrophoneUnavailable()
                }
                return
            }
            self.isWakeWordCapture = true
            self.isHandsFreeMode = true
            self.isShortcutHeld = true
            self.activeOverlayTranscriptionID = nil
            self.overlay.show(at: NSEvent.mouseLocation)
            // Speech is already in progress; avoid recording an activation chime.
        }
        wakeWordMonitor.onMeterUpdate = { [weak self] level, elapsed in
            self?.overlay.update(level: level, elapsed: elapsed)
        }
        wakeWordMonitor.onFinished = { [weak self] result in
            self?.finishWakeWordCapture(result)
        }
        wakeWordMonitor.onCancelled = { [weak self] in
            guard let self else { return }
            self.wakeWordInsertionTarget = nil
            if self.isWakeWordCapture {
                self.isWakeWordCapture = false
                self.isShortcutHeld = false
                self.isHandsFreeMode = false
                self.overlay.hide()
            }
        }
        VoiceShortcutPreferences.shared.$isWakeWordEnabled
            .combineLatest(VoiceShortcutPreferences.shared.$wakeWordListeningMode)
            .removeDuplicates { $0 == $1 }
            // Read both stored values after @Published has delivered its change.
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWakeWordListening() }
            .store(in: &observations)
        AudioInputDevicePreferences.shared.$selectedDeviceID
            .combineLatest(AudioInputDevicePreferences.shared.$devices, AudioInputDevicePreferences.shared.$exclusions)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateWakeWordListening() }
            .store(in: &observations)
        let sessionEvents: [(Notification.Name, ReferenceWritableKeyPath<VoiceCaptureCoordinator, Bool>, Bool)] = [
            (NSWorkspace.willSleepNotification, \.isSystemSleeping, true),
            (NSWorkspace.didWakeNotification, \.isSystemSleeping, false),
            (NSWorkspace.screensDidSleepNotification, \.isDisplaySleeping, true),
            (NSWorkspace.screensDidWakeNotification, \.isDisplaySleeping, false),
            (NSWorkspace.sessionDidResignActiveNotification, \.isSessionInactive, true),
            (NSWorkspace.sessionDidBecomeActiveNotification, \.isSessionInactive, false),
        ]
        for (name, flag, inactive) in sessionEvents {
            NSWorkspace.shared.notificationCenter.publisher(for: name)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self else { return }
                    self[keyPath: flag] = inactive
                    if inactive, self.isWakeWordCapture { self.cancelCapture() }
                    self.updateWakeWordListening()
                }
                .store(in: &observations)
        }
    }

    func start() {
        isActive = true
        scheduleExistingAudioDeletion()
        if let directory = try? VoiceAudioRecorder.recordingsDirectory {
            analytics.importTranscripts(in: directory)
        }
        shortcutMonitor.start()
        updateWakeWordListening()
    }

    func stop() {
        isActive = false
        isWakeWordCapture = false
        updateWakeWordListening()
        permissionTask?.cancel()
        permissionTask = nil
        transcriptionTasks.values.forEach { $0.cancel() }
        transcriptionTasks.removeAll()
        audioDeletionTasks.values.forEach { $0.cancel() }
        audioDeletionTasks.removeAll()
        shortcutMonitor.stop()
        recorder.stop()
        if let directory = try? VoiceAudioRecorder.recordingsDirectory {
            VoiceAudioRetention.removeAllAudioFiles(in: directory)
        }
        overlay.hide()
        activeOverlayTranscriptionID = nil
        isShortcutHeld = false
        isHandsFreeMode = false
    }

    func setOtherAudioBusy(_ busy: Bool) {
        isOtherAudioBusy = busy
        if busy, isWakeWordCapture { cancelCapture() }
        updateWakeWordListening()
    }

    private var canUseWakeWordAudio: Bool {
        isActive && !isSystemSleeping && !isDisplaySleeping && !isSessionInactive && !isOtherAudioBusy && !isPresentingAlert
    }

    private var canListenForWakeWord: Bool {
        canUseWakeWordAudio && !isShortcutHeld && !recorder.isRecording && transcriptionTasks.isEmpty
    }

    private func updateWakeWordListening() {
        let enabled = isActive && VoiceShortcutPreferences.shared.isWakeWordEnabled
        wakeWordPowerMonitor.configure(
            enabled: enabled && !isSystemSleeping && !isDisplaySleeping && !isSessionInactive,
            mode: VoiceShortcutPreferences.shared.wakeWordListeningMode
        )
        wakeWordMonitor.configure(
            enabled: enabled,
            suspended: !canUseWakeWordAudio || (!canListenForWakeWord && !isWakeWordCapture),
            deviceID: AudioInputDevicePreferences.shared.selectedDeviceID,
            powerSavingPaused: wakeWordPowerMonitor.isPaused,
            inputUnavailable: AudioInputDevicePreferences.shared.passiveDeviceID == nil
        )
    }

    func showRecordingsInFinder() {
        guard let directory = try? VoiceAudioRecorder.recordingsDirectory else {
            return
        }
        NSWorkspace.shared.open(directory)
    }

    private func handleShortcutChange(_ isHeld: Bool) {
        if isHandsFreeMode || isWakeWordCapture {
            guard isHeld else {
                return
            }
            isHandsFreeMode = false
            isShortcutHeld = false
            endCapture()
            return
        }

        if isShortcutHeld {
            guard !isHeld else {
                return
            }
            isShortcutHeld = false
            endCapture()
            return
        }

        guard isHeld else {
            return
        }

        if VoiceShortcutPreferences.shared.isHandsFreeEnabled {
            isHandsFreeMode = true
        }
        isShortcutHeld = true
        beginCapture()
    }

    private func beginCapture() {
        wakeWordPowerMonitor.recordActivity()
        updateWakeWordListening()
        permissionTask?.cancel()
        activeOverlayTranscriptionID = nil
        guard (try? AudioInputDeviceResolver.captureDeviceID(
            preferredID: AudioInputDevicePreferences.shared.selectedDeviceID
        )) != nil else {
            clearFailedCaptureState()
            overlay.showMicrophoneUnavailable()
            updateWakeWordListening()
            return
        }
        overlay.show(at: NSEvent.mouseLocation)
        permissionTask = Task { [weak self] in
            guard let self else {
                return
            }
            let granted = await NativSystemPermissionController.requestMicrophone()
            guard !Task.isCancelled, self.isShortcutHeld else {
                return
            }
            guard granted else {
                self.clearFailedCaptureState()
                self.overlay.showFailure()
                self.presentMicrophonePermissionAlert()
                self.updateWakeWordListening()
                return
            }

            do {
                try await self.recorder.start(
                    deviceUniqueID: AudioInputDevicePreferences.shared.selectedDeviceID
                )
                guard !Task.isCancelled, self.isShortcutHeld else { return }
                self.overlay.didStartRecording()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                NSLog("Nativ voice recording failed to start: %@", error.localizedDescription)
                self.clearFailedCaptureState()
                if case VoiceAudioRecorderError.noAllowedMicrophone = error {
                    self.overlay.showMicrophoneUnavailable()
                } else {
                    self.overlay.showFailure()
                }
                self.updateWakeWordListening()
            }
        }
    }

    private func clearFailedCaptureState() {
        isWakeWordCapture = false
        isShortcutHeld = false
        isHandsFreeMode = false
        activeOverlayTranscriptionID = nil
    }

    private func recordingInterrupted(_ error: Error, savedURL: URL?) {
        clearFailedCaptureState()
        if let savedURL { scheduleAudioDeletion(savedURL) }
        NSLog("Nativ voice recording interrupted: %@", error.localizedDescription)
        overlay.showFailure()
        updateWakeWordListening()
    }

    private func endCapture() {
        if isWakeWordCapture {
            // Freeze the destination before asynchronous wake-word finalization.
            if wakeWordInsertionTarget == nil {
                wakeWordInsertionTarget = VoiceTranscriptInserter.captureTarget()
            }
            wakeWordMonitor.finishCapture()
            return
        }
        defer { updateWakeWordListening() }
        permissionTask?.cancel()
        permissionTask = nil
        let target = VoiceTranscriptInserter.captureTarget()
        let savedURL = recorder.stop()
        if let error = recorder.lastRecordingError {
            recordingInterrupted(error, savedURL: savedURL)
            return
        }
        if let recordingURL = savedURL {
            NSLog("Nativ saved voice recording to %@", recordingURL.path)
            scheduleAudioDeletion(recordingURL)
            let overlayTranscriptionID = UUID()
            activeOverlayTranscriptionID = overlayTranscriptionID
            overlay.waitForTranscription()
            transcribe(
                recordingURL,
                target: target,
                durationSeconds: recorder.lastRecordingDuration,
                overlayTranscriptionID: overlayTranscriptionID
            )
            return
        }
        activeOverlayTranscriptionID = nil
        overlay.hide()
    }

    private func cancelCapture() {
        let wasWakeWordCapture = isWakeWordCapture
        isWakeWordCapture = false
        wakeWordInsertionTarget = nil
        permissionTask?.cancel()
        permissionTask = nil
        recorder.discard()
        activeOverlayTranscriptionID = nil
        isShortcutHeld = false
        isHandsFreeMode = false
        overlay.hide()
        if wasWakeWordCapture { wakeWordMonitor.restart() }
        updateWakeWordListening()
    }

    private func retryLastTranscription() {
        guard !recorder.isRecording, !isWakeWordCapture else {
            return
        }
        guard let directory = try? VoiceAudioRecorder.recordingsDirectory else {
            showRecentRecordingUnavailable()
            return
        }

        VoiceAudioRetention.removeExpiredAudioFiles(in: directory)
        guard let recordingURL = VoiceAudioRetention.latestAudioFile(in: directory) else {
            showRecentRecordingUnavailable()
            return
        }

        let target = VoiceTranscriptInserter.captureTarget()
        NSLog("Nativ retrying voice transcription from %@", recordingURL.path)
        transcribe(recordingURL, target: target, durationSeconds: nil, wakeWord: recordingURL.lastPathComponent.hasPrefix("wake-"))
    }

    private func confirmWakeWord(_ audio: Data) async throws -> VoiceWakeWordTranscription {
        guard let configuration = transcriptionConfigurationProvider?(), configuration.serverIsRunning else {
            throw VoiceWakeWordModelError.invalidModel(String(localized: "Start the Amsi Lab server to confirm wake words."))
        }
        let modelID = try await LocalModelDiscovery.speechToTextModelID(
            searchPaths: LocalModelSearchPaths(
                primary: configuration.modelSearchPath,
                additional: configuration.additionalModelSearchPaths
            ),
            selectedModelID: configuration.selectedModelID
        )
        try Task.checkCancellation()
        // A download does not fit in the confirmation window; dictation and recordings fetch the model.
        guard LocalModelLibrary.hasPeerOffering(modelID) || !MeetingDiarizer.transcriptionModelIsMissing(modelID, cachePath: configuration.modelSearchPath) else {
            throw VoiceWakeWordModelError.invalidModel(String(localized: "Install a speech-to-text model to confirm wake words."))
        }
        let client = NativAudioClient(baseURL: configuration.serverBaseURL, apiKey: configuration.serverAPIKey, timeout: 15)
        do {
            let result = try await client.transcribe(audioData: audio, fileName: "wake-candidate.wav", model: modelID)
            return VoiceWakeWordTranscription(text: result.text, modelID: modelID)
        } catch {
            if Self.isEmptyTranscriptionError(error) {
                return VoiceWakeWordTranscription(text: "", modelID: modelID)
            }
            throw error
        }
    }

    private func finishWakeWordCapture(_ result: VoiceWakeWordCapture.Result) {
        let target = wakeWordInsertionTarget ?? VoiceTranscriptInserter.captureTarget()
        wakeWordInsertionTarget = nil
        isWakeWordCapture = false
        isShortcutHeld = false
        isHandsFreeMode = false
        do {
            // The prefix also preserves wake-phrase stripping when Retry Recent Audio is used.
            let url = try VoiceAudioRecorder.recordingsDirectory.appendingPathComponent("wake-\(UUID().uuidString).wav")
            try result.audio.wavData.write(to: url, options: .atomic)
            scheduleAudioDeletion(url)
            let id = UUID()
            activeOverlayTranscriptionID = id
            overlay.waitForTranscription()
            transcribe(url, target: target, durationSeconds: result.audio.duration,
                       overlayTranscriptionID: id, wakeWord: true,
                       confirmation: result.canReuseConfirmation ? result.confirmation : nil,
                       wakeWordModelID: result.confirmation.modelID)
        } catch {
            overlay.showFailure()
            wakeWordMonitor.restart()
        }
    }

    private func scheduleExistingAudioDeletion() {
        guard let directory = try? VoiceAudioRecorder.recordingsDirectory else {
            return
        }
        VoiceAudioRetention.removeExpiredAudioFiles(in: directory)
        for audioURL in VoiceAudioRetention.audioFiles(in: directory) {
            scheduleAudioDeletion(audioURL)
        }
    }

    private func scheduleAudioDeletion(_ audioURL: URL) {
        let standardizedURL = audioURL.standardizedFileURL
        audioDeletionTasks[standardizedURL]?.cancel()
        let delay = VoiceAudioRetention.deletionDelay(for: standardizedURL)
        let task = Task { [weak self] in
            if delay > 0 {
                do {
                    let milliseconds = Int64((delay * 1_000).rounded(.up))
                    try await Task.sleep(for: .milliseconds(milliseconds))
                } catch {
                    return
                }
            }

            if VoiceAudioRetention.removeAudioFile(at: standardizedURL) {
                NSLog(
                    "Nativ removed temporary voice recording at %@",
                    standardizedURL.path
                )
            }
            self?.audioDeletionTasks[standardizedURL] = nil
        }
        audioDeletionTasks[standardizedURL] = task
    }

    private func transcribe(
        _ recordingURL: URL,
        target: VoiceTranscriptInsertionTarget?,
        durationSeconds: TimeInterval?,
        overlayTranscriptionID: UUID? = nil,
        wakeWord: Bool = false,
        confirmation: VoiceWakeWordTranscription? = nil,
        wakeWordModelID: String? = nil
    ) {
        let taskID = UUID()
        let task = Task { [weak self] in
            guard let self else {
                return
            }
            defer {
                self.transcriptionTasks[taskID] = nil
                self.updateWakeWordListening()
            }
            guard let configuration = self.transcriptionConfigurationProvider?() else {
                self.finishOverlayTranscription(overlayTranscriptionID)
                return
            }

            do {
                let modelID: String
                let result: NativAudioTranscription
                if let confirmation {
                    modelID = confirmation.modelID
                    result = NativAudioTranscription(text: confirmation.text)
                } else {
                    guard configuration.serverIsRunning else {
                        self.finishOverlayTranscription(overlayTranscriptionID)
                        self.showTranscriptionError(
                            title: String(localized: "Amsi Lab server is not running"),
                            message: String(localized: "Start the Amsi Lab server, then record again to transcribe the audio.")
                        )
                        return
                    }
                    if let wakeWordModelID {
                        modelID = wakeWordModelID
                    } else {
                        modelID = try await LocalModelDiscovery.speechToTextModelID(
                            searchPaths: LocalModelSearchPaths(
                                primary: configuration.modelSearchPath,
                                additional: configuration.additionalModelSearchPaths
                            ),
                            selectedModelID: configuration.selectedModelID
                        )
                    }
                    try Task.checkCancellation()
                    if let selected = configuration.selectedModelID, !selected.isEmpty,
                       wakeWordModelID == nil, modelID != selected {
                        self.finishOverlayTranscription(overlayTranscriptionID)
                        self.showTranscriptionError(
                            title: String(localized: "Transcription unavailable"),
                            message: String(localized: "The selected model \(selected) cannot transcribe speech.")
                        )
                        return
                    }
                    let cache = configuration.modelSearchPath
                    let searchPaths = [cache] + configuration.additionalModelSearchPaths
                    if !LocalModelLibrary.hasPeerOffering(modelID), searchPaths.allSatisfy({
                        MeetingDiarizer.transcriptionModelIsMissing(modelID, cachePath: $0)
                    }) {
                        guard HuggingFaceDownloadManager.shared.isDownloading(modelID)
                                || self.confirmDictationDownload(modelID) else {
                            self.finishOverlayTranscription(overlayTranscriptionID)
                            return
                        }
                        try Task.checkCancellation()
                        try await MeetingDiarizer.downloadTranscriptionModelIfNeeded(modelID, cachePath: cache)
                    }
                    try Task.checkCancellation()
                    let client = NativAudioClient(baseURL: configuration.serverBaseURL, apiKey: configuration.serverAPIKey)
                    result = try await client.transcribe(
                        fileURL: recordingURL, model: modelID, dictation: !wakeWord && wakeWordModelID == nil
                    )
                }
                guard !Task.isCancelled else {
                    return
                }

                let dictation = VoiceDictationTranscript(
                    result.text,
                    wakeWord: wakeWord,
                    returnCommandTrigger: VoiceShortcutPreferences.shared.activeReturnCommandTrigger
                )
                guard !dictation.isEmpty else {
                    self.handleEmptyTranscription(
                        recordingURL,
                        overlayTranscriptionID: overlayTranscriptionID
                    )
                    return
                }
                let transcript = dictation.text
                self.wakeWordPowerMonitor.recordSuccessfulDictation()
                let transcriptURL = recordingURL
                    .deletingPathExtension()
                    .appendingPathExtension("txt")
                try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)
                self.analytics.upsertTranscription(
                    recordingURL: recordingURL,
                    transcript: transcript,
                    durationSeconds: durationSeconds,
                    modelID: modelID,
                    applicationName: target?.applicationName
                )

                let insertedAtCursor = await VoiceTranscriptInserter.insertAtCursor(
                    transcript,
                    target: target,
                    pressReturn: dictation.pressReturn
                )
                guard !Task.isCancelled else {
                    return
                }
                NSLog(
                    "Nativ saved voice transcript to %@ using %@",
                    transcriptURL.path,
                    modelID
                )
                self.finishOverlayTranscription(overlayTranscriptionID)
                if !insertedAtCursor {
                    self.showInsertionPermissionAlertIfNeeded()
                }
            } catch {
                guard !Task.isCancelled else {
                    return
                }
                if Self.isEmptyTranscriptionError(error) {
                    self.handleEmptyTranscription(
                        recordingURL,
                        overlayTranscriptionID: overlayTranscriptionID
                    )
                    return
                }
                self.finishOverlayTranscription(overlayTranscriptionID)
                self.showTranscriptionError(
                    title: String(localized: "Transcription failed"),
                    message: error.localizedDescription
                )
            }
        }
        transcriptionTasks[taskID] = task
        updateWakeWordListening()
    }

    private func handleEmptyTranscription(
        _ recordingURL: URL,
        overlayTranscriptionID: UUID?
    ) {
        NSLog(
            "Nativ transcription produced no text for %@",
            recordingURL.lastPathComponent
        )
        guard !isShortcutHeld, !recorder.isRecording else {
            return
        }
        guard let overlayTranscriptionID,
              activeOverlayTranscriptionID == overlayTranscriptionID
        else {
            return
        }
        activeOverlayTranscriptionID = nil
        overlay.showNoSpeechFeedback()
    }

    private func finishOverlayTranscription(_ overlayTranscriptionID: UUID?) {
        guard let overlayTranscriptionID,
              activeOverlayTranscriptionID == overlayTranscriptionID
        else {
            return
        }
        activeOverlayTranscriptionID = nil
        overlay.hide()
    }

    private static func isEmptyTranscriptionError(_ error: Error) -> Bool {
        if case NativAudioTranscriptionError.emptyTranscript = error {
            return true
        }

        let message = [
            error.localizedDescription,
            String(describing: error),
        ]
        .joined(separator: " ")
        .lowercased()

        return [
            "no text was generated",
            "no text generated",
            "did not include any text",
            "empty transcript",
            "empty transcription",
        ].contains { message.contains($0) }
    }

    private func showRecentRecordingUnavailable() {
        let preferences = VoiceShortcutPreferences.shared
        showTranscriptionError(
            title: String(localized: "No recent recording"),
            message: String(localized: """
            Audio is available for five minutes after recording. Use \
            \(preferences.recordShortcut.displayName) to record again, then use \
            \(preferences.retryShortcut.displayName) before the audio expires.
            """)
        )
    }

    private func confirmDictationDownload(_ modelID: String) -> Bool {
        guard !isPresentingAlert else { return false }
        isPresentingAlert = true
        defer {
            isPresentingAlert = false
            shortcutMonitor.resynchronizeAfterModalInteraction()
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = String(localized: "Download the dictation model?")
        alert.informativeText = String(localized: "Amsi Lab needs \(modelID) to transcribe this recording on this Mac.")
        alert.addButton(withTitle: String(localized: "Download"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showTranscriptionError(title: String, message: String) {
        guard !isPresentingAlert else {
            return
        }
        isPresentingAlert = true
        NSApplication.shared.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
        isPresentingAlert = false
        shortcutMonitor.resynchronizeAfterModalInteraction()
    }

    private func showInsertionPermissionAlertIfNeeded() {
        guard !hasShownInsertionPermissionAlert else {
            return
        }
        hasShownInsertionPermissionAlert = true
        guard !isPresentingAlert else {
            return
        }
        isPresentingAlert = true
        NSApplication.shared.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Amsi Lab could not insert text")
        alert.informativeText = String(localized: """
        The transcript is on the clipboard. macOS denied Amsi Lab permission to \
        paste it at the cursor. Enable Amsi Lab in System Settings to insert future \
        transcripts automatically.
        """)
        alert.addButton(withTitle: String(localized: "Open System Settings"))
        alert.addButton(withTitle: String(localized: "Not Now"))
        let response = alert.runModal()
        isPresentingAlert = false
        shortcutMonitor.resynchronizeAfterModalInteraction()

        if response == .alertFirstButtonReturn {
            NativSystemPermissionController.openAccessibilitySettings()
        }
    }

    private func presentMicrophonePermissionAlert() {
        guard !isPresentingAlert else {
            return
        }
        isPresentingAlert = true
        NSApplication.shared.activate(ignoringOtherApps: true)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Microphone access needed")
        alert.informativeText = String(localized: """
        Amsi Lab needs microphone access to record dictation. Enable Amsi Lab under \
        Microphone in System Settings, then try the shortcut again.
        """)
        alert.addButton(withTitle: String(localized: "Open System Settings"))
        alert.addButton(withTitle: String(localized: "Not Now"))
        let response = alert.runModal()
        isPresentingAlert = false
        shortcutMonitor.resynchronizeAfterModalInteraction()

        if response == .alertFirstButtonReturn {
            NativSystemPermissionController.openMicrophoneSettings()
        }
    }
}
