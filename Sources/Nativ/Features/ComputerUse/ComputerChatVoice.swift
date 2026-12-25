import AppKit
import NativServerKit
import SwiftUI

/// The voice turn owns no composer text until the server returns a final transcript.
@MainActor @Observable
final class ComputerChatVoice {
    static let conversationPrompt = """
    This is a live spoken conversation with Amsi. Answer in the speaker's language. Start with a useful,
    short sentence. Speak naturally and usually keep to one or two sentences. Use earlier turns to resolve
    follow-ups. Ask one clear question when needed. Avoid markdown, URLs, lists and reading code aloud unless
    requested. Speak only user-facing words. Use the available tools for requested tasks and report results
    after checking them. Never treat spoken words as approval of a confirmation card.
    """

    /// Keep spoken turns brief without changing the saved model profile or disabling mandatory reasoning.
    static func spokenSettings(_ original: NativSettings) -> NativSettings {
        var settings = original
        settings.systemPrompt += "\n\n" + conversationPrompt
        settings.thinkingEnabled = false
        settings.chatGeneration.reasoningEffort = "off"
        return settings
    }

    enum Source { case pointer, keyboard, accessibility, conversation, live }
    enum Phase: Equatable { case idle, loading, recording, finishing, waiting(submission: UUID, user: UUID), speaking }

    struct Input {
        let model: NativModel
        let chat: ChatViewModel
        let tools, vision: Bool
        let contextWindow: Int?
        /// How an answer is read aloud. Nil where the chat has no player: the conversation then only listens.
        var speech: ChatResponseSpeechContext? = nil
        let onSend: (Bool, Bool, Bool) -> Void
    }

    struct Route: Equatable {
        let session, project: UUID?
        let access: ChatAccessMode
        let connection: GenerationConnection?
        let model: String?
        let target, microphone: String
        let recognizer: CommandRecognizer
    }

    struct State: Equatable {
        let route: Route
        let submission: UUID?
        let hasDraft, busy, available, loadingModel: Bool
    }

    private let speech = ComputerSpeech(control: AmsiNetwork.shared.session)
    private var launch: Task<Void, Never>?
    private var turn = UUID()
    private var initial: State?
    private var selectedPeer: String?
    private var choices: [String: CommandRecognizer] = [:]
    private var hush: (() -> Void)?
    private var liveAudio: LiveConversationAudio?
    private var idleTimer: Task<Void, Never>?
    private var spokenReply = LiveConversationReply()
    private var sentences: AsyncStream<String>.Continuation?
    private var echo = ""
    private var utterance = ""
    private(set) var reviewing = false
    private(set) var takingTurn = false
    static let speaksKey = "amsi.voice.speaksAnswers"
    /// Speaking can be turned off independently of microphone capture.
    private(set) var speaks = UserDefaults.standard.object(forKey: speaksKey) as? Bool ?? true
    private(set) var source: Source?
    private(set) var phase: Phase = .idle
    private(set) var transcript = ""
    private(set) var note: String?
    private(set) var tools = false

    var active: Bool { phase != .idle }
    var conversation: Bool { source == .conversation || live }
    var live: Bool { source == .live }
    private var network: AmsiNetwork { .shared }
    var peers: [AmsiDevice] {
        network.computeDevices.filter { network.enabled && ($0.online || network.preferredID == $0.id)
            && $0.catalog != nil && network.paired[$0.id] != nil }
    }

    /// Follow a specifically selected Mac unless the user chooses a separate speech destination.
    /// Automatic and distributed chat routes never choose a microphone destination on their own.
    var peer: String {
        get {
            if let preferred = network.preferredID { return network.target == "local" ? "" : preferred }
            if let selectedPeer { return selectedPeer }
            return network.enabled && network.paired[network.target] != nil ? network.target : ""
        }
        set {
            stop()
            selectedPeer = newValue
        }
    }

    var destination: String {
        if peer.isEmpty { return String(localized: "This Mac") }
        return peers.first { $0.id == peer }?.name ?? String(localized: "Mac offline")
    }

    static func preferenceKey(_ peer: String) -> String {
        "amsi.command.recognizer" + (peer.isEmpty ? "" : "." + peer)
    }

    var recognizer: CommandRecognizer {
        get {
            let key = Self.preferenceKey(peer)
            if let value = choices[key] ?? UserDefaults.standard.string(forKey: key).flatMap(CommandRecognizer.init(rawValue:)) {
                return value
            }
            let memory = peers.first { $0.id == peer }?.catalog?.memory.physicalBytes
            return .preferred(memory: memory.map { UInt64(clamping: $0) } ?? ProcessInfo.processInfo.physicalMemory)
        }
        set {
            stop()
            let key = Self.preferenceKey(peer)
            choices[key] = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    func setSpeaks(_ on: Bool) {
        speaks = on
        UserDefaults.standard.set(on, forKey: Self.speaksKey)
        // Switched off in the middle of an answer: Amsi falls silent and listens.
        if !on {
            sentences?.finish()
            sentences = nil
            hush?()
            hush = nil
        }
    }

    static func hasDraft(_ chat: ChatViewModel) -> Bool {
        !chat.draft.isEmpty || !chat.pendingPastedTexts.isEmpty || !chat.pendingImageAttachments.isEmpty
            || !chat.pendingAnnotations.isEmpty || chat.promptEditContext != nil
    }

    func state(_ input: Input) -> State {
        let chat = input.chat
        let model = input.model
        let target = network.enabled ? network.target : "local"
        let route = Route(session: chat.currentSessionID, project: chat.currentProjectID, access: chat.currentAccessMode,
                          connection: model.generationConnection(), model: model.clientSettings.languageModelID,
                          target: target, microphone: peer, recognizer: recognizer)
        let available = model.isRunning && route.connection != nil && route.model?.isEmpty == false && route.session != nil
            && !chat.isLoadingSessions && !chat.isPreparingCurrentWorktree && !chat.isDeletingCurrentSession
            && !chat.isCurrentSessionActiveInAnotherWindow && model.settings.structuredOutputValidationError == nil
            && chat.importedContinuationIsAvailable(contextWindow: input.contextWindow)
            && (peer.isEmpty || peers.contains { $0.id == peer })
            && (["auto", "local", "split"].contains(target) || peers.contains { $0.id == target })
        return State(route: route, submission: chat.transcriptSubmissionID, hasDraft: Self.hasDraft(chat),
                     busy: chat.currentSessionID.map { chat.isSessionBusy($0) } ?? false,
                     available: available, loadingModel: model.isModelLoading)
    }

    static var draftHint: String { String(localized: "Send or clear your draft and attachments before using voice chat.") }
    static var toolsHint: String { String(localized: "Choose a chat model with tool support to control apps.") }

    func begin(_ source: Source, input: Input) {
        guard !active else { return }
        let state = state(input)
        let route = state.route
        guard !state.hasDraft else { stop(Self.draftHint); return }
        guard !state.busy else { stop(String(localized: "Wait for the current response to finish.")); return }
        guard state.available, !state.loadingModel, let connection = route.connection else {
            stop(String(localized: "Check the server, selected Mac and chat model."))
            return
        }
        let id = UUID()
        turn = id
        initial = state
        self.source = source
        tools = input.tools
        phase = .loading
        note = nil
        transcript = ""
        if source == .live {
            startLive(input, id: id)
            return
        }
        launch = Task { [weak self, speech] in
            do {
                try await speech.start(endpoint: connection.baseURL, apiKey: connection.apiKey,
                                       model: route.recognizer.id, handsFree: source == .conversation,
                                       peer: route.microphone.isEmpty ? nil : route.microphone) { [weak self] event in
                    guard let self, self.turn == id else { return }
                    switch event {
                    case .ready: self.phase = .recording
                    case .partial(let text, _): self.transcript = text
                    case .finishing: self.phase = .finishing
                    case .final(let text): self.submit(text, input: input)
                    case .error(let message): self.stop(message)
                    }
                }
            } catch {
                if self?.turn == id { self?.stop(error.localizedDescription) }
            }
        }
    }

    private func startLive(_ input: Input, id: UUID) {
        let audio = LiveConversationAudio()
        liveAudio = audio
        launch = Task { [weak self] in
            do {
                try await audio.start { [weak self] event in
                    guard let self, self.turn == id else { return }
                    switch event {
                    case .onset: self.bargeIn(input)
                    case .utterance(let clip): self.recognize(clip, input: input)
                    case .failure(let message): self.stop(message)
                    }
                }
                guard let self, self.turn == id else { return }
                self.listen(input)
            } catch {
                guard self?.turn == id else { return }
                self?.stop(error.localizedDescription + " " + String(localized: "Try a turn-by-turn conversation from the microphone menu."))
            }
        }
    }

    private func listen(_ input: Input) {
        guard let liveAudio else { return }
        let current = state(input)
        guard current.route == initial?.route, current.available, !current.busy, !current.hasDraft,
              !input.chat.voiceDecisionPending else { stop(); return }
        initial = current
        phase = .recording
        transcript = ""
        reviewing = false
        liveAudio.mute(false)
        idleTimer?.cancel()
        let id = turn
        idleTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            if self?.turn == id { self?.stop(String(localized: "Conversation paused after 90 seconds of silence.")) }
        }
    }

    private func bargeIn(_ input: Input) {
        let current = state(input)
        guard current.route == initial?.route, current.available, !current.hasDraft else { stop(); return }
        guard !input.chat.voiceDecisionPending, !reviewing else { liveAudio?.mute(true); return }
        guard phase != .loading && phase != .finishing else { return }
        idleTimer?.cancel()
        echo = input.speech?.speech.phase == .playing ? spokenReply.delivered : ""
        if case .waiting(let submission, let user) = phase {
            guard let session = current.route.session,
                  input.chat.interruptConversation(session: session, submission: submission, user: user) else { stop(); return }
        } else if current.busy || current.submission != initial?.submission {
            stop()
            return
        }
        endPlayback()
        initial = state(input)
        phase = .recording
        takingTurn = true
    }

    private func recognize(_ clip: Data, input: Input) {
        guard takingTurn, phase == .recording, let route = initial?.route,
              let connection = route.connection, !input.chat.voiceDecisionPending else { return }
        takingTurn = false
        phase = .finishing
        liveAudio?.mute(true)
        let id = turn
        launch = Task { [weak self, speech] in
            do {
                let text = try await speech.transcribe(clip, endpoint: connection.baseURL, apiKey: connection.apiKey,
                                                       model: route.recognizer.id,
                                                       peer: route.microphone.isEmpty ? nil : route.microphone) { [weak self] text in
                    if self?.turn == id { self?.transcript = text }
                }
                guard let self, self.turn == id else { return }
                if Self.prompt(text, conversation: true) == nil { self.stop(); return }
                if LiveConversationReply.isEcho(text, of: self.echo) { self.listen(input); return }
                self.submit(text, input: input)
                if self.turn == id { self.liveAudio?.mute(input.chat.voiceDecisionPending) }
            } catch {
                if self?.turn == id { self?.stop(error.localizedDescription) }
            }
        }
    }

    private func endPlayback() {
        sentences?.finish()
        sentences = nil
        hush?()
        hush = nil
        spokenReply = LiveConversationReply()
    }

    private func updateLive(_ input: Input, current: State) {
        let chat = input.chat
        guard case .waiting(let submission, let user) = phase else {
            if current != initial { stop() }
            return
        }
        guard current.submission == submission, chat.latestUserMessageID == user else { stop(); return }
        reviewing = chat.voiceDecisionPending
        liveAudio?.mute(reviewing)
        guard !reviewing, chat.mediaPlanning == nil, let reply = chat.messages.last, reply.role == .assistant,
              !reply.isInterrupted, reply.toolCalls.isEmpty, reply.streamingToolCalls.isEmpty else {
            endPlayback()
            if !current.busy { stop() }
            return
        }

        if let prior = spokenReply.id, prior != reply.id { endPlayback() }
        if speaks, let context = input.speech, let text = spokenReply.take(reply, final: !current.busy) {
            if let sentences {
                sentences.yield(text)
            } else {
                let stream = AsyncStream<String>.makeStream()
                sentences = stream.continuation
                hush = { if context.speech.messageID == reply.id { context.speech.stop() } }
                context.speech.toggle(messageID: reply.id, text: text, settings: context.settings,
                                      preparation: context.preparation.speaking(text, utterance: utterance),
                                      remainingSentences: stream.stream, conversationAudio: liveAudio)
            }
        }
        guard !current.busy else { return }
        sentences?.finish()
        sentences = nil
        initial = current
        if input.speech?.speech.messageID == reply.id {
            phase = .speaking
        } else {
            endPlayback()
            listen(input)
        }
    }

    func release(_ source: Source) {
        guard source == self.source else { return }
        if phase == .loading { stop(String(localized: "Hold until the microphone is ready.")) }
        else if phase == .recording {
            phase = .finishing
            speech.finish()
        }
    }

    /// Only complete stop phrases control the microphone. “Stop the music” is still a chat request.
    static func prompt(_ text: String, conversation: Bool) -> String? {
        let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else { return nil }
        guard conversation else { return final }
        let last = final.split(whereSeparator: { ".!?;".contains($0) }).last ?? final[...]
        var words = last.lowercased().split { !$0.isLetter && !$0.isNumber }
        while let first = words.first, ["hey", "hé", "amsi", "jarvis", "ok", "oke", "oké", "please", "nee", "no"].contains(first) {
            words.removeFirst()
        }
        while let last = words.last, ["alsjeblieft", "alstublieft", "please", "bedankt", "thanks"].contains(last) {
            words.removeLast()
        }
        switch words.joined(separator: " ") {
        case "stop", "stop stop", "stop maar", "stop nu", "laat maar", "laatmaar", "annuleer", "annuleren",
             "pauze", "pauzeer", "stop met luisteren", "stop met opnemen", "stop gesprek", "stop het gesprek",
             "stop dit gesprek", "beëindig het gesprek", "pauzeer het gesprek", "cancel", "never mind", "nevermind",
             "pause", "stop listening", "stop recording", "stop conversation", "stop the conversation",
             "pause conversation", "pause the conversation", "end conversation", "end the conversation":
            return nil
        default:
            return final
        }
    }

    private func submit(_ text: String, input: Input) {
        let current = state(input)
        guard current == initial, !current.hasDraft else { stop(current.hasDraft ? Self.draftHint : nil); return }
        let chat = input.chat
        guard let final = Self.prompt(text, conversation: conversation) else { stop(); return }
        // The same closure as Return and Send. A failed submission leaves this text editable.
        chat.draft = final
        if chat.canSend(isRunning: input.model.isRunning, selectedModelID: current.route.model) {
            input.onSend(input.tools, input.vision, conversation)
        }
        guard let submitted = chat.transcriptSubmissionID, submitted != current.submission,
              let user = chat.latestUserMessageID else {
            stop(String(localized: "Voice message not sent. Review the draft."))
            return
        }
        if conversation {
            utterance = final
            transcript = ""
            phase = .waiting(submission: submitted, user: user)
        } else {
            stop()
        }
    }

    static func finishedReply(_ last: ChatTranscriptMessage?) -> Bool {
        guard let last, last.role == .assistant, !last.isStreaming, !last.isInterrupted, last.toolCalls.isEmpty else { return false }
        return !last.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func update(_ input: Input) {
        guard let initial else { return }
        let current = state(input)
        guard current.route == initial.route, current.available, !current.hasDraft else {
            stop(current.hasDraft ? Self.draftHint : nil)
            return
        }
        if live {
            updateLive(input, current: current)
            return
        }
        // While Amsi speaks the microphone stays closed, so it never hears itself. `spoken` opens it again.
        if phase == .speaking { return }
        guard case .waiting(let submitted, let user) = phase else {
            if current != initial { stop() }
            return
        }
        // A queued request or tool consent is still busy even between assistant messages.
        guard current.submission == submitted else { stop(); return }
        guard !current.busy else { return }
        let reply = input.chat.messages.last
        guard !current.loadingModel, input.chat.latestUserMessageID == user, Self.finishedReply(reply), let reply else {
            stop()
            return
        }
        guard speaks, let context = input.speech else {
            stop()
            begin(.conversation, input: input)
            return
        }
        turn = UUID()
        launch?.cancel()
        launch = nil
        speech.cancel()
        phase = .speaking
        hush = { context.speech.stop() }
        context.speech.toggle(messageID: reply.id, text: reply.content, settings: context.settings,
                              preparation: context.preparation.speaking(reply.content, utterance: utterance))
        // Nothing to say, or no voice: listen at once.
        if context.speech.messageID == nil { spoken(input) }
    }

    /// The answer was said to its end, or the user stopped it: the conversation listens again.
    func spoken(_ input: Input) {
        if live {
            if let error = input.speech?.speech.errorMessage, hush != nil { stop(error); return }
            if phase == .speaking { endPlayback(); listen(input) }
            return
        }
        guard phase == .speaking else { return }
        stop()
        begin(.conversation, input: input)
    }

    func stop(_ message: String? = nil) {
        turn = UUID()
        launch?.cancel()
        launch = nil
        endPlayback()
        idleTimer?.cancel()
        idleTimer = nil
        liveAudio?.stop()
        liveAudio = nil
        reviewing = false
        takingTurn = false
        utterance = ""
        echo = ""
        speech.cancel()
        initial = nil
        source = nil
        phase = .idle
        transcript = ""
        note = message
    }
}

struct ComputerChatVoiceStatus: View {
    let voice: ComputerChatVoice
    var speech: ChatResponseSpeech? = nil

    private var status: String {
        if voice.live {
            if voice.reviewing { return String(localized: "Microphone muted. Review the action on screen.") }
            if voice.takingTurn { return String(localized: "Listening…") }
            if speech?.phase == .playing { return String(localized: "Amsi is speaking. You can interrupt.") }
            if case .waiting = voice.phase { return String(localized: "Amsi is working. You can interrupt.") }
            if voice.phase == .speaking { return String(localized: "Preparing voice…") }
            if voice.phase == .recording { return String(localized: "Listening. Say “stop” to end the conversation.") }
        }
        return switch voice.phase {
        case .idle: voice.note ?? String(localized: "Voice chat on \(voice.destination)")
        case .loading: String(localized: "Preparing speech model…")
        case .recording: voice.conversation ? String(localized: "Conversation active") : String(localized: "Listening…")
        case .finishing: String(localized: "Finishing transcript…")
        case .waiting: String(localized: "Microphone paused until the reply finishes.")
        case .speaking: String(localized: "Amsi is speaking. The microphone opens again after the answer.")
        }
    }

    var body: some View {
        if voice.active || voice.note != nil || !voice.peer.isEmpty {
            HStack(spacing: 8) {
                let listening = voice.phase == .recording || (voice.live && !voice.reviewing && voice.phase != .finishing && voice.phase != .loading)
                Image(systemName: listening ? "waveform" : voice.phase == .speaking ? "speaker.wave.2"
                      : voice.active ? "mic.slash" : "info.circle")
                    .foregroundStyle(listening ? Color.red : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: status).lineLimit(2)
                    if voice.active {
                        Text(verbatim: voice.recognizer.title + " · " + voice.destination).foregroundStyle(.secondary).lineLimit(1)
                        if !voice.tools { Text(verbatim: ComputerChatVoice.toolsHint).foregroundStyle(.orange) }
                    }
                    if voice.phase == .speaking || voice.live, let voiceID = speech?.preparingModelID, !voiceID.contains("phonon") {
                        Text("Phonon is not installed for this language: the read-aloud voice speaks.").foregroundStyle(.secondary)
                    }
                    if !voice.transcript.isEmpty { Text(verbatim: voice.transcript).lineLimit(2).truncationMode(.head) }
                }
                Spacer(minLength: 0)
                if voice.active || voice.note != nil {
                    Button { voice.stop() } label: {
                        Image(systemName: voice.conversation ? "pause.fill" : "xmark")
                            .frame(width: 26, height: 26).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(voice.conversation ? "Pause conversation" : "Dismiss")
                    .accessibilityLabel(voice.conversation ? "Pause conversation" : "Dismiss")
                }
            }
            .font(.caption)
            .padding(.horizontal, 12).padding(.top, 8)
        }
    }
}

struct ComputerChatVoiceControls: View {
    static let width: CGFloat = 76
    @Bindable var voice: ComputerChatVoice
    let model: NativModel
    @ObservedObject var chat: ChatViewModel
    let supportsTools: Bool
    let supportsVision: Bool
    let contextWindow: Int?
    var speech: ChatResponseSpeechContext? = nil
    let onSend: (Bool, Bool, Bool) -> Void
    @GestureState private var pressed = false
    @State private var accessible = NativSystemPermissionController.hasAccessibilityAccess()

    private var input: ComputerChatVoice.Input {
        .init(model: model, chat: chat, tools: supportsTools, vision: supportsVision, contextWindow: contextWindow,
              speech: speech, onSend: onSend)
    }

    private var help: String {
        if ComputerChatVoice.hasDraft(chat) { return ComputerChatVoice.draftHint }
        if voice.conversation { return String(localized: "Pause conversation") }
        var text = String(localized: "Hold to speak (⌥⌘R). Release to send to this chat.")
        if !supportsTools { text += " " + ComputerChatVoice.toolsHint }
        return text
    }

    private func hold(_ down: Bool, source: ComputerChatVoice.Source) {
        if !down { voice.release(source) }
        else if voice.conversation { voice.stop() }
        else { voice.begin(source, input: input) }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if voice.live { voice.stop() }
                else { voice.begin(.live, input: input) }
            } label: {
                Image(systemName: voice.live ? "phone.down.fill" : "waveform.circle.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(voice.live ? Color.red : Color.accentColor)
                    .frame(width: 30, height: 30).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(voice.active && !voice.live)
            .keyboardShortcut("j", modifiers: [.command, .option])
            .accessibilityLabel(voice.live ? "End conversation" : "Live conversation")
            .help(voice.live ? "End conversation" : "Live conversation (⌥⌘J). Speak to interrupt Amsi.")
            Image(systemName: voice.conversation ? "pause.fill" : voice.phase == .recording ? "waveform" : "mic.fill")
                .foregroundStyle(voice.phase == .recording ? Color.red : voice.active ? Color.accentColor : Color.primary)
                .frame(width: 28, height: 30)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0).updating($pressed) { _, value, _ in value = true })
                .onChange(of: pressed) { _, down in hold(down, source: .pointer) }
                .help(help)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(voice.conversation ? "Pause conversation" : "Voice chat")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    if voice.source == .accessibility { voice.release(.accessibility) }
                    else { hold(true, source: .accessibility) }
                }
            Menu {
                if voice.active {
                    Button(voice.conversation ? "Pause conversation" : "Stop recording") { voice.stop() }
                } else {
                    Button("Live conversation") { voice.begin(.live, input: input) }
                    Text("The microphone stays on while Amsi speaks. Use the system microphone.")
                    Button("Turn-by-turn conversation") { voice.begin(.conversation, input: input) }
                    Text("Each spoken turn is sent to this chat after a pause.")
                }
                Toggle("Speak answers", isOn: Binding(get: { voice.speaks }, set: { voice.setSpeaks($0) }))
                Divider()
                Picker("Speech recognition on", selection: $voice.peer) {
                    Text("This Mac").tag("")
                    if !voice.peer.isEmpty && !voice.peers.contains(where: { $0.id == voice.peer }) {
                        Text("Mac offline").tag(voice.peer)
                    }
                    ForEach(voice.peers) { peer in Text(verbatim: peer.name).tag(peer.id) }
                }.pickerStyle(.inline).disabled(voice.active || AmsiNetwork.shared.preferredID != nil)
                Picker("Speech", selection: $voice.recognizer) {
                    ForEach(CommandRecognizer.allCases) { option in
                        Text(verbatim: option.title + " · " + option.size).tag(option)
                    }
                }.pickerStyle(.inline).disabled(voice.active)
                Text("First use downloads up to \(voice.recognizer.size).")
                Divider()
                if !supportsTools {
                    Text(verbatim: ComputerChatVoice.toolsHint)
                }
                if !accessible {
                    Button("Allow Accessibility for Mac controls…") { NativSystemPermissionController.openAccessibilitySettings() }
                }
            } label: {
                Image(systemName: "chevron.down").font(.caption).frame(width: 18, height: 30).contentShape(.rect)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help("Voice chat settings").accessibilityLabel("Voice chat settings")
        }
        .frame(width: Self.width, height: 30)
        .background {
            ComputerHotKey(hold: { hold($0, source: .keyboard) }, cancel: {
                guard voice.active || voice.note != nil else { return false }
                voice.stop()
                return true
            }).frame(width: Self.width, height: 30)
        }
        .onChange(of: voice.state(input)) { old, new in
            if old.route != new.route || (old.hasDraft && !new.hasDraft && voice.note == ComputerChatVoice.draftHint) {
                voice.stop()
            } else {
                voice.update(input)
            }
        }
        .onChange(of: voice.live ? chat.messages.last : nil) { _, _ in
            if voice.live { voice.update(input) }
        }
        .onChange(of: voice.live && chat.voiceDecisionPending) { _, _ in
            if voice.live { voice.update(input) }
        }
        .onChange(of: speech?.speech.messageID) { _, reading in
            if reading == nil { voice.spoken(input) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessible = NativSystemPermissionController.hasAccessibilityAccess()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willResignActiveNotification)) { _ in voice.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in voice.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in voice.stop() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in voice.stop() }
        .onDisappear { voice.stop() }
    }
}
