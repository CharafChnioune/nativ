import AppKit
import AVFoundation
import NativTranslationKit
import SwiftUI

struct LiveTranslationView: View {
    @ObservedObject var coordinator: LiveTranslationCoordinator
    @ObservedObject private var preferences: LiveTranslationSettings
    @ObservedObject private var modelStore: TranslationModelStore
    @ObservedObject private var omniModels: TranslationOmniModels
    @ObservedObject private var inputs = AudioInputDevicePreferences.shared
    var titleLeadingInset: CGFloat = 0
    @State private var outputs: [TranslationOutputDevice] = []
    @State private var isRecordingShortcut = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(coordinator: LiveTranslationCoordinator, titleLeadingInset: CGFloat = 0) {
        self.coordinator = coordinator; preferences = coordinator.settings; modelStore = coordinator.modelStore
        omniModels = coordinator.omniModels; self.titleLeadingInset = titleLeadingInset
    }
    /// Languages LFM3 speaks; the translation is spoken, so both people need one of these.
    private var languages: [String] {
        LFMLanguageSupport.documentedSpeechLanguages
            .union([preferences.value.sourceLanguage, preferences.value.targetLanguage])
            .sorted { languageName($0) < languageName($1) }
    }
    private func languageName(_ code: String) -> String { Locale.current.localizedString(forLanguageCode: code) ?? code }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Translate").legacyTextStyle(.pageTitle)
                    Text("Private, local translation of a conversation, spoken by an omni model.").legacyTextStyle(.supporting).foregroundStyle(.secondary)
                }.padding(.leading, titleLeadingInset)
                sessionPanel
                speakersPanel
                modelPanel
                audioPanel
                transcriptPanel
                DisclosureGroup("This Mac and measurements") { measurementsPanel.padding(.top, 12) }
                    .textSelection(.disabled) // names the disclosure triangle for VoiceOver
                    .padding(18).nativPanelStyle()
                DisclosureGroup("Overlay and shortcut") { interactionPanel.padding(.top, 12) }
                    .textSelection(.disabled)
                    .padding(18).nativPanelStyle()
            }
            .padding(24).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .task {
            outputs = TranslationOutputDevice.available(); inputs.refresh()
            await omniModels.refreshIfStale()
        }
        .onChange(of: isRecordingShortcut) { _, capturing in
            coordinator.setShortcutCaptureActive(capturing)
            VoiceShortcutPreferences.shared.isCapturingShortcut = capturing
        }
        .onDisappear {
            if isRecordingShortcut {
                coordinator.setShortcutCaptureActive(false)
                VoiceShortcutPreferences.shared.isCapturingShortcut = false
            }
        }
        .sheet(isPresented: $isRecordingShortcut) {
            VStack(spacing: 18) {
                Text("Translation shortcut").legacyTextStyle(.sheetTitle)
                Text("Press a key with Control, Option, Shift or Command. Audio shortcuts remain separate.")
                    .legacyTextStyle(.supporting).frame(maxWidth: 360)
                TranslationShortcutRecorder { value in preferences.value.shortcut = value; isRecordingShortcut = false }
                    .frame(width: 320, height: 50)
                Button("Cancel") { isRecordingShortcut = false }.keyboardShortcut(.cancelAction)
            }.padding(24)
        }
    }
    private var sessionPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                if (coordinator.isListening || coordinator.isSpeaking) && !reduceMotion {
                    VoiceGradientOrb(level: coordinator.isSpeaking ? coordinator.outputLevel : coordinator.inputLevel, isRecording: true).frame(width: 46, height: 46).accessibilityHidden(true)
                } else {
                    Image(systemName: coordinator.isSpeaking ? "speaker.wave.2" : "waveform").font(.system(size: 25)).frame(width: 46, height: 46)
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(coordinator.status).legacyTextStyle(.cardTitle)
                    Text(verbatim: coordinator.providerTitle + " · " + (preferences.value.source == .microphone ? String(localized: "Microphone") : String(localized: "System audio")))
                        .legacyTextStyle(.metadata).foregroundStyle(.secondary)
                    Text(verbatim: (coordinator.selectedModelID ?? "—") + " · " + preferences.value.quantization)
                        .legacyTextStyle(.metadata).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                if coordinator.state == .preparing { ProgressView().controlSize(.small).accessibilityLabel(coordinator.status) }
            }
            HStack {
                if coordinator.state == .running {
                    Button("Pause", systemImage: "pause.fill") { coordinator.pause() }
                } else {
                    Button(coordinator.state == .paused ? "Resume" : "Start", systemImage: "play.fill", action: coordinator.start)
                        .buttonStyle(.borderedProminent).disabled(!coordinator.canStart || !(isDownloaded || coordinator.selectedPeerIsAvailable))
                }
                Button("Stop", systemImage: "stop.fill", action: coordinator.stop)
                    .disabled(coordinator.state == .idle || coordinator.state == .stopped)
                Button(coordinator.isMuted ? "Unmute speech" : "Mute speech", systemImage: coordinator.isMuted ? "speaker.slash" : "speaker.wave.2", action: coordinator.toggleMute)
                Spacer()
                Button("Interrupt speech") { coordinator.interruptSpeech() }.disabled(coordinator.state != .running)
            }
            if !isDownloaded && !coordinator.selectedPeerIsAvailable && coordinator.state != .running {
                Text("Download the model below to start.").legacyTextStyle(.supporting).foregroundStyle(.secondary)
            }
            HStack(spacing: 18) {
                Label(coordinator.isListening ? "Listening" : "Input paused", systemImage: "mic")
                Label(coordinator.isGenerating ? "Translating" : "No generation", systemImage: "cpu")
                Label(coordinator.isSpeaking ? "Speaking" : "Output quiet", systemImage: "speaker.wave.2")
            }.legacyTextStyle(.metadata).foregroundStyle(.secondary)
            if let error = coordinator.errorMessage {
                Label(error.uiLocalized, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled)
            }
            if coordinator.canRetry {
                Button("Retry retained turn (expires after 30 seconds)", action: coordinator.retryLastTurn)
                    .disabled(coordinator.isGenerating)
            }
            if coordinator.canReplay {
                HStack {
                    Button("Retranslate last recording") { coordinator.replayLastTurn() }
                    Button("Swap speakers and retranslate") { coordinator.replayLastTurn(swappingDirection: true) }
                }.disabled(coordinator.isGenerating)
                Text("One recording is kept in memory for up to 30 seconds. Stop or changing settings clears it.")
                    .legacyTextStyle(.metadata).foregroundStyle(.secondary)
            }
            if !coordinator.incompleteIntervals.isEmpty {
                Text("Incomplete input: \(coordinator.incompleteIntervals.count) interval(s). Repeat the affected speech; the transcript is not continuous.")
                    .legacyTextStyle(.supporting).foregroundStyle(.orange)
                ForEach(Array(coordinator.incompleteIntervals.suffix(4).enumerated()), id: \.offset) { _, interval in
                    if let start = interval.startCaptureTimestampNanoseconds, let end = interval.endCaptureTimestampNanoseconds {
                        Text("\(interval.sourceID?.uiLocalized ?? String(localized: "Input")): \(Double(start) / 1e9, specifier: "%.2f")–\(Double(end) / 1e9, specifier: "%.2f") s (capture clock)")
                            .legacyTextStyle(.metadata)
                    }
                }
            }
        }.padding(20).nativPanelStyle(isHighlighted: coordinator.state == .running)
    }

    private var speakersPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Speakers").legacyTextStyle(.sectionTitle)
            speakerRow("Person speaking", language: $preferences.value.sourceLanguage, voice: $preferences.value.sourceVoice)
            Button { preferences.value.swapSpeakers() } label: { Label("Swap speakers", systemImage: "arrow.up.arrow.down") }
                .controlSize(.small).help("The other person speaks next")
            speakerRow("Person listening", language: $preferences.value.targetLanguage, voice: $preferences.value.targetVoice)
            Text("The translation is spoken in the listener's language, in a voice that matches whoever is speaking.")
                .legacyTextStyle(.supporting).foregroundStyle(.secondary)
        }.padding(18).nativPanelStyle()
    }
    private func speakerRow(_ title: LocalizedStringKey, language: Binding<String>, voice: Binding<TranslationVoice>) -> some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 120, alignment: .leading)
            Picker("Language", selection: language) { ForEach(languages, id: \.self) { Text(languageName($0)).tag($0) } }
                .labelsHidden().frame(maxWidth: 220)
            Picker("Voice", selection: voice) {
                Text("Woman").tag(TranslationVoice.female)
                Text("Man").tag(TranslationVoice.male)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 160)
        }
    }

    /// The bundled model first, then the omni models found on Hugging Face (uncensored first).
    private struct ModelChoice: Identifiable {
        let model: TranslationModelManifest.Model
        let downloads: Int?
        let license: String?
        var id: String { model.repository }
    }
    private var modelChoices: [ModelChoice] {
        var choices: [ModelChoice] = []
        if let bundled = coordinator.bundledModel {
            let listed = omniModels.models.first { $0.repository == bundled.repository }
            choices.append(.init(model: bundled, downloads: listed?.downloads, license: listed?.license))
        }
        for found in omniModels.models where !choices.contains(where: { $0.id == found.repository }) {
            choices.append(.init(model: found.model, downloads: found.downloads, license: found.license))
        }
        // The current choice stays listed when a newer scan no longer finds it.
        if let chosen = preferences.value.model, !choices.contains(where: { $0.id == chosen.repository }) {
            choices.append(.init(model: chosen, downloads: nil, license: nil))
        }
        return choices
    }
    private var currentModel: TranslationModelManifest.Model? { preferences.value.peerModelID == nil ? (preferences.value.model ?? coordinator.bundledModel) : nil }
    private var isDownloaded: Bool {
        currentModel?.isDownloaded(in: coordinator.modelCacheURL, quantization: preferences.value.quantization) ?? false
    }
    private var modelSelection: Binding<String> {
        Binding(get: { coordinator.selectedModelID ?? "" }, set: { id in
            if let choice = modelChoices.first(where: { $0.id == id }) {
                coordinator.selectModel(choice.model)
            } else {
                coordinator.selectPeerModel(id)
            }
        })
    }
    private func choiceLabel(_ choice: ModelChoice) -> String {
        var parts = [choice.model.repository,
                     TranslationOmniCatalog.isUncensored(choice.model.repository) ? String(localized: "uncensored") : String(localized: "original")]
        if choice.model == coordinator.bundledModel { parts.append(String(localized: "default")) }
        if let downloads = choice.downloads { parts.append(String(localized: "\(downloads) downloads")) }
        return parts.joined(separator: " · ")
    }
    private func precisionLabel(_ quantization: String) -> String {
        guard let bytes = currentModel?.bytes(quantization) else { return quantization }
        return quantization + " · " + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var modelPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Model").legacyTextStyle(.sectionTitle)
                Spacer()
                if omniModels.isRefreshing { ProgressView().controlSize(.small) }
                Button("Refresh list") { Task { await omniModels.refresh() } }
                    .controlSize(.small).disabled(omniModels.isRefreshing)
            }
            Picker("Route", selection: $preferences.value.provider) {
                Text("Fast · speech straight from the model").tag(TranslationProviderID.lfm3OmniDirect)
                Text("Fixed voice · text first, then speech").tag(TranslationProviderID.lfm3OmniTwoPass)
            }
            Picker("Model", selection: modelSelection) {
                ForEach(modelChoices) { Text(verbatim: choiceLabel($0)).tag($0.id) }
                ForEach(Set(coordinator.peerModels.map(\.id) + [preferences.value.peerModelID].compactMap { $0 })
                    .subtracting(modelChoices.map(\.id)).sorted(), id: \.self) { id in
                    Text(verbatim: id).tag(id)
                }
            }
            Picker("Precision", selection: $preferences.value.quantization) {
                ForEach(TranslationOmniCatalog.quantizationOrder.filter { currentModel?.artifacts[$0] != nil || coordinator.peerPrecisions(for: coordinator.selectedModelID ?? "").contains($0) }, id: \.self) {
                    Text(verbatim: precisionLabel($0)).tag($0)
                }
            }
            HStack {
                if coordinator.selectedPeerIsAvailable {
                    Label("Available on a network peer", systemImage: "network").foregroundStyle(.secondary)
                } else if isDownloaded {
                    Label("Downloaded", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                } else if currentModel != nil {
                    Button("Download", systemImage: "arrow.down.circle", action: coordinator.prepareModels)
                        .disabled(coordinator.isPreparingModels || modelStore.isPreparing || coordinator.state == .running || coordinator.state == .preparing)
                }
                if coordinator.isPreparingModels { Button("Cancel", action: coordinator.stop) }
                if let message = modelStore.message { Text(message).legacyTextStyle(.metadata).foregroundStyle(.secondary) }
            }
            if modelStore.totalBytes > 0 && modelStore.isPreparing {
                ProgressView(value: Double(modelStore.completedBytes), total: Double(modelStore.totalBytes))
                Text("\(ByteCountFormatter.string(fromByteCount: modelStore.completedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: modelStore.totalBytes, countStyle: .file))")
                    .legacyTextStyle(.metadataNumeric)
            }
            Group {
                if let refreshed = omniModels.refreshedAt {
                    Text("Found on Hugging Face on \(refreshed.formatted(date: .abbreviated, time: .shortened)): omni models that hear and speak, uncensored builds first.")
                } else {
                    Text("Omni models that hear and speak are listed from Hugging Face, uncensored builds first.")
                }
                if omniModels.failed { Text("Hugging Face could not be reached; the previous list is shown.").foregroundStyle(.orange) }
            }.legacyTextStyle(.metadata).foregroundStyle(.secondary)
            if let repository = currentModel?.repository, let page = URL(string: "https://huggingface.co/" + repository) {
                Link(destination: page) {
                    Text("Model page and license on Hugging Face")
                }.legacyTextStyle(.metadata)
            }
        }.padding(18).nativPanelStyle()
    }

    private var measurementsPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(coordinator.resourceAssessment.hardwareLabel).legacyTextStyle(.supporting)
            Text(coordinator.resourceAssessment.explanation).legacyTextStyle(.metadata).foregroundStyle(.secondary)
            if let bytes = coordinator.resourceAssessment.selectedWeightBytes {
                Text("Selected model files: \(ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)). Runtime allocations and other applications require additional memory.")
                    .legacyTextStyle(.metadata).foregroundStyle(.secondary)
            }
            Button("Refresh", action: coordinator.refreshResourceAssessment).controlSize(.small)
            Divider()
            Text("Measured on an M3 Max on 6 December 2026 with spoken test sentences: Fast starts speaking about 0.24 seconds after a sentence ends, Fixed voice about 0.28 seconds. Translate first waits for 0.4 seconds of silence before a sentence counts as finished.")
            Text("Spoken languages: \(LFMLanguageSupport.documentedSpeechLanguages.map(languageName).sorted().joined(separator: ", "))")
            if !coordinator.latestMetrics.isEmpty {
                Text("Current session").legacyTextStyle(.supportingEmphasized)
                ForEach(coordinator.latestMetrics.keys.sorted { $0.rawValue < $1.rawValue }, id: \.self) { key in
                    Text("\(key.rawValue.uiLocalized): \(coordinator.latestMetrics[key] ?? 0, specifier: "%.1f")").monospacedDigit()
                }
            }
        }.legacyTextStyle(.supporting).foregroundStyle(.secondary).textSelection(.enabled)
    }
    private var audioPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Audio route").legacyTextStyle(.sectionTitle)
            Picker("Source", selection: $preferences.value.source) {
                Text("Microphone").tag(TranslationSource.microphone)
                Text("System audio · separate stream").tag(TranslationSource.systemAudio)
            }.onChange(of: preferences.value.source) { _, source in
                if source == .systemAudio { preferences.value.output = .captions }
            }
            if preferences.value.source == .microphone {
                Picker("Input", selection: $preferences.value.inputDeviceID) {
                    Text("System default").tag("")
                    ForEach(inputs.recordingDevices.filter { !$0.id.isEmpty }) { Text($0.name).tag($0.id) }
                }
            } else {
                Text("Screen Recording permission is requested only at Start. Microphone and Amsi Nativ's own output are excluded.").legacyTextStyle(.supporting).foregroundStyle(.secondary)
            }
            Picker("Output", selection: $preferences.value.output) {
                Text("Captions").tag(TranslationOutputMode.captions)
                Text("Speech and captions").tag(TranslationOutputMode.speechAndCaptions)
            }
            if preferences.value.output == .speechAndCaptions {
                Picker("Playback device", selection: $preferences.value.outputDeviceID) {
                    Text("System default").tag(UInt32(0))
                    ForEach(outputs) { Text($0.name).tag($0.id) }
                }
                Toggle("I am using headphones for speech playback", isOn: $preferences.value.headphones)
                Text(preferences.value.headphones ? "Ordered turns continue while speech plays; overload stops with an incomplete-input notice." : "Speaker mode pauses the microphone during speech. System-audio speech requires headphones.")
                    .legacyTextStyle(.supporting).foregroundStyle(.secondary)
            }
            Button("Refresh audio devices") { outputs = TranslationOutputDevice.available(); inputs.refresh() }.controlSize(.small)
        }.padding(18).nativPanelStyle()
    }
    private var transcriptPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Conversation").legacyTextStyle(.sectionTitle)
                Spacer()
                Button("Copy completed", action: coordinator.copyCompletedText).disabled(coordinator.turns.isEmpty)
                Button("Export…", action: coordinator.exportCompletedText).disabled(coordinator.turns.isEmpty)
                Button("Clear", action: coordinator.clearTranscript)
            }
            if coordinator.turns.isEmpty && coordinator.translatedText.isEmpty {
                Text("Completed turns appear here. Nothing is saved automatically.").foregroundStyle(.secondary)
            }
            if coordinator.discardedTranscriptTurnCount > 0 {
                Text("Only the latest 200 completed turns are retained. Earlier turns no longer available: \(coordinator.discardedTranscriptTurnCount).")
                    .legacyTextStyle(.metadata).foregroundStyle(.secondary)
            }
            ForEach(coordinator.turns, id: \.turnID) { turn in
                VStack(alignment: .leading, spacing: 5) {
                    if let source = turn.sourceText { Text(source).foregroundStyle(.secondary) }
                    Text(turn.translatedText)
                    if turn.incomplete { Text("Incomplete turn").foregroundStyle(.orange).legacyTextStyle(.metadata) }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                Divider()
            }
            if !coordinator.translatedText.isEmpty && !coordinator.currentTurnIsComplete {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Current turn · may be revised").legacyTextStyle(.metadata).foregroundStyle(.secondary)
                    if !coordinator.sourceText.isEmpty { Text(coordinator.sourceText).foregroundStyle(.secondary) }
                    Text(coordinator.translatedText).textSelection(.enabled)
                }
            }
        }.legacyTextStyle(.body).padding(18).nativPanelStyle()
    }
    private var interactionPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Show compact overlay during the session", isOn: $preferences.value.overlay)
            HStack { Text("Global toggle: \(preferences.value.shortcut.displayName)"); Button("Change…") { isRecordingShortcut = true } }
            if let message = coordinator.shortcutMessage { Text(message).foregroundStyle(.orange) }
            Text("All windows share this session. Sleep, lock and extension removal stop capture; resuming is always explicit.")
                .legacyTextStyle(.supporting).foregroundStyle(.secondary)
        }
    }
}

private struct TranslationShortcutRecorder: NSViewRepresentable {
    let onCapture: (VoiceShortcut) -> Void
    func makeNSView(context: Context) -> Recorder { let view = Recorder(); view.onCapture = onCapture; return view }
    func updateNSView(_ view: Recorder, context: Context) { view.onCapture = onCapture }
    final class Recorder: NSView {
        var onCapture: ((VoiceShortcut) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window?.makeFirstResponder(self) }
        override func keyDown(with event: NSEvent) {
            let modifiers = VoiceShortcutModifiers(eventFlags: event.modifierFlags)
            guard !modifiers.isEmpty, event.keyCode != 53 else { return }
            onCapture?(.init(keyCode: event.keyCode, keyDisplay: VoiceShortcut.keyDisplay(for: event), modifiers: modifiers))
        }
    }
}
