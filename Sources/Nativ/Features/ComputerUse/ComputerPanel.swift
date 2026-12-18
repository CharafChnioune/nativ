import AppKit
import NativServerKit
import ScreenCaptureKit
import SwiftUI

/// A nonactivating panel keeps focus on the intended app during confirmation.
@MainActor
final class ComputerPanel: NSObject, NSWindowDelegate {
    static let shared = ComputerPanel()
    private var window: NSPanel?
    private var session: ComputerSession?
    private var monitors: [Any] = []
    private let hotKey = ComputerHotKey()
    private var held = false

    func show(_ model: NativModel, chat: ChatViewModel? = nil) {
        close()
        let controller = ComputerSession(model: model, chat: chat)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 445, height: 580),
                            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = String(localized: "Computer Use")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.contentView = NSHostingView(rootView: ComputerPanelView(session: controller))
        panel.delegate = self
        if let frame = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(.init(x: frame.maxX - panel.frame.width - 22, y: frame.maxY - 30))
        }
        session = controller
        window = panel
        panel.orderFrontRegardless()
        controller.shortcutAvailable = hotKey.start { [weak self] isDown in
            guard let self, let session = self.session else { return }
            if isDown, session.idle && session.canStart {
                self.held = true
                session.begin(handsFree: false)
            } else if !isDown, self.held {
                self.held = false
                session.release()
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(stopForSleep),
                                               name: NSApplication.didHideNotification, object: nil)
        let mask: NSEvent.EventTypeMask = .keyDown
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.key(event) == true }
            return handled ? nil : event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            MainActor.assumeIsolated { _ = self?.key(event) }
        }) { monitors.append(global) }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.screensDidSleepNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(stopForSleep), name: name, object: nil)
        }
    }

    private func key(_ event: NSEvent) -> Bool {
        guard let session, !session.idle, event.keyCode == 53 else { return false }
        session.stop()
        held = false
        return true
    }

    @objc private func stopForSleep() { close() }
    func windowWillClose(_ notification: Notification) { detach() }
    func close() { window?.close(); detach() }

    private func detach() {
        hotKey.stop()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        held = false
        session?.stop()
        session = nil
        window = nil
    }
}

@MainActor @Observable
private final class ComputerSession {
    enum Phase { case idle, loading, recording, finishing, planning, review, executing }
    struct Proposal {
        let id = UUID()
        let actions: ComputerActions
        let command: ComputerCommand
        let description: String
    }

    let model: NativModel
    weak var chat: ChatViewModel?
    private let speech = ComputerSpeech(control: AmsiNetwork.shared.session)
    private var generation = UUID()
    private var task: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var hint: String?
    private var prefix = ""
    private var history: [String] = []
    private var planner: ComputerPlanner?
    private var browser: ChatWorkBrowser?
    private var actions: ComputerActions?
    private var proposal: Proposal?
    private var local: [LocalModel] = []
    private(set) var phase: Phase = .idle
    private(set) var transcript = ""
    private(set) var note = ""
    private(set) var handsFree = false
    var useBrowser = false
    private var imageChoices: [String: Bool] = [:]
    var image: Bool {
        get { imageChoices[peer] ?? UserDefaults.standard.bool(forKey: "amsi.command.image." + peer) }
        set {
            imageChoices[peer] = newValue
            UserDefaults.standard.set(newValue, forKey: "amsi.command.image." + peer)
        }
    }
    var shortcutAvailable = false
    private var choices: [String: CommandRecognizer] = [:]
    var localSpeech = false
    var peer = ""
    var selected = ""
    var speechPeer: String? { peer.isEmpty || localSpeech ? nil : peer }
    private var recognizerKey: String { "amsi.command.recognizer" + (speechPeer.map { "." + $0 } ?? "") }
    var recognizer: CommandRecognizer {
        get {
            let bytes = speechPeer.flatMap { id in peers.first { $0.id == id }?.catalog?.memory.physicalBytes }
            return choices[recognizerKey] ?? UserDefaults.standard.string(forKey: recognizerKey).flatMap(CommandRecognizer.init(rawValue:))
                ?? .preferred(memory: UInt64(clamping: bytes ?? Int64(ProcessInfo.processInfo.physicalMemory)))
        }
        set {
            choices[recognizerKey] = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: recognizerKey)
        }
    }

    init(model: NativModel, chat: ChatViewModel?) {
        self.model = model
        self.chat = chat
        // Honor the explicitly paired destination even while it reconnects.
        let network = AmsiNetwork.shared
        if network.enabled, network.paired[network.target] != nil { peer = network.target }
    }

    var idle: Bool { phase == .idle }
    var summary: String? { proposal?.description }
    var reviewID: UUID? { proposal?.id }
    var peers: [AmsiDevice] {
        let network = AmsiNetwork.shared
        return network.devices.filter { network.enabled && $0.online && $0.catalog != nil && network.paired[$0.id] != nil }
    }
    var models: [LocalModel] {
        if peer.isEmpty { return local }
        return peers.first { $0.id == peer }?.catalog?.models.compactMap {
            let item = LocalModel.peer(repoID: $0.id, capabilities: Set($0.capabilities.compactMap(LocalModelCapability.init(rawValue:))))
            return item.isEligibleForLanguageModelPicker ? item : nil
        } ?? []
    }
    var canStart: Bool {
        model.isRunning && models.contains { $0.repoID == selected }
    }
    var canSee: Bool { !useBrowser && models.first { $0.repoID == selected }?.capabilities.contains(.vision) == true }

    func refresh() async {
        do {
            let found = try await LocalModelDiscovery.scan(searchPaths: model.clientSettings.localModelSearchPaths)
            try Task.checkCancellation()
            local = LocalModel.languagePickerModels(found, activeID: model.clientSettings.languageModelID)
            if idle && !models.contains(where: { $0.repoID == selected }) { chooseDefault() }
        } catch { if !Task.isCancelled { note = error.localizedDescription } }
    }

    func chooseDefault() {
        let list = models
        let catalog = peers.first { $0.id == peer }?.catalog
        let capacity = catalog?.memory.capacityBytes ?? AmsiNetwork.shared.memory?.capacityBytes
        let candidates = list.filter { item in
            let remote = catalog?.models.first { $0.id == item.repoID }
            guard remote?.resident != true, let capacity, let size = remote?.bytes ?? item.sizeBytes else { return true }
            return Double(size) * 1.25 <= Double(capacity)
        }
        let available = candidates.isEmpty ? list : candidates
        selected = (available.first { $0.represents(model.clientSettings.languageModelID) }
            ?? available.first { $0.capabilities.contains(.tools) } ?? available.first)?.repoID ?? ""
    }

    func begin(handsFree: Bool) {
        guard idle else { return }
        guard let connection = model.generationConnection(), canStart else {
            note = String(localized: "Start the server and choose an installed language model.")
            return
        }
        if useBrowser {
            guard let chat, let page = ComputerActions.visibleBrowser(in: chat) else {
                note = String(localized: "Open a website in the Amsi browser first.")
                return
            }
            browser = page
        }
        let id = UUID()
        generation = id
        transcript = ""
        history = []
        note = ""
        self.handsFree = handsFree
        phase = .loading
        planner = ComputerPlanner(connection: connection, control: AmsiNetwork.shared.session, model: selected,
                                  peer: peer.isEmpty ? nil : peer, allowImage: canSee && image)
        task = Task {
            do {
                let actions = ComputerActions(browser: browser)
                self.actions = actions
                try await actions.bindTarget()
                guard generation == id, let planner else { return }
                try check(id, planner)
                try await speech.start(endpoint: connection.baseURL, apiKey: model.clientSettings.serverAPIKey,
                                       model: recognizer.id, handsFree: handsFree, peer: speechPeer) { [weak owner = self] event in
                    guard let self = owner, self.generation == id else { return }
                    switch event {
                    case .ready: self.phase = .recording
                    case let .partial(text, stable):
                        self.transcript = text
                        self.prepare(stable, id: id)
                    case .final(let text):
                        self.transcript = text
                        self.preparation?.cancel()
                        if !text.hasPrefix(self.prefix) { self.hint = nil }
                        self.plan(id)
                    case .error(let message): self.end(message)
                    }
                }
            } catch { if generation == id { end(error.localizedDescription) } }
        }
    }

    func release() {
        guard !handsFree else { return }
        if phase == .loading { end(String(localized: "Hold until the microphone is ready.")) }
        else if phase == .recording { phase = .finishing; speech.finish() }
    }

    private func prepare(_ stable: String, id: UUID) {
        guard let planner, planner.peer == nil, phase == .recording else { return }
        if !stable.hasPrefix(prefix) {
            preparation?.cancel()
            preparation = nil
            prefix = ""
            hint = nil
        }
        guard preparation == nil, stable.split(separator: " ").count >= 3, !ComputerSafety.sensitive(stable) else { return }
        prefix = stable
        preparation = Task {
            guard let result = try? await planner.complete(text: stable),
                  !Task.isCancelled, generation == id, prefix == stable, phase == .recording else { return }
            hint = result
        }
    }

    private func check(_ id: UUID, _ planner: ComputerPlanner) throws {
        try Task.checkCancellation()
        guard generation == id, model.generationConnection() == planner.connection,
              planner.peer == nil || peers.contains(where: { $0.id == planner.peer }) else {
            throw ComputerPlanner.Failure.denied
        }
        if let browser {
            guard let chat, ComputerActions.visibleBrowser(in: chat) === browser else { throw ComputerActionError.stale }
        }
    }

    private func plan(_ id: UUID) {
        guard let planner, let actions else { return }
        phase = .planning
        task = Task {
            do {
                try check(id, planner)
                guard !ComputerPlanner.needsClarification(transcript) else { throw ComputerPlanner.Failure.clarification }
                let scene = try await actions.observe()
                try check(id, planner)
                let picture = planner.allowImage ? try await Self.capture(actions) : nil
                try await actions.validateTarget()
                try check(id, planner)
                let output = try await planner.complete(text: transcript, scene: scene, history: history,
                                                        image: picture, hint: history.isEmpty ? hint : nil)
                try await actions.validateTarget()
                try check(id, planner)
                let command = try ComputerPlanner.parse(output)
                if command.action == "done" {
                    let result = command.text.map { String($0.prefix(480)) } ?? String(localized: "Finished")
                    let again = handsFree
                    end(result)
                    if again { begin(handsFree: true); note = result }
                    return
                }
                let description = try actions.proposal(for: command)
                guard history.count < 8, description != history.last else {
                    throw ComputerActionError.failed
                }
                proposal = Proposal(actions: actions, command: command, description: description)
                phase = .review
            } catch { if generation == id { end(error.localizedDescription) } }
        }
    }

    func confirm(_ reviewID: UUID?) {
        guard let planner, let proposal, phase == .review, reviewID == proposal.id else { return }
        self.proposal = nil
        let id = generation
        phase = .executing
        task = Task {
            do {
                try check(id, planner)
                let result = try await proposal.actions.execute(proposal.command)
                try check(id, planner)
                note = result
                history.append(proposal.description)
                try await Task.sleep(for: .milliseconds(500))
                try check(id, planner)
                plan(id)
            } catch { if generation == id { end(error.localizedDescription) } }
        }
    }

    func stop() {
        end("")
        transcript = ""
        if !models.contains(where: { $0.repoID == selected }) { chooseDefault() }
    }

    private func end(_ message: String) {
        actions = nil
        generation = UUID()
        task?.cancel()
        task = nil
        preparation?.cancel()
        preparation = nil
        speech.cancel()
        proposal = nil
        history = []
        planner = nil
        browser = nil
        handsFree = false
        prefix = ""
        hint = nil
        note = message
        phase = .idle
    }

    private static func capture(_ actions: ComputerActions) async throws -> Data {
        guard NativSystemPermissionController.hasScreenCaptureAccess(), let id = actions.windowID else {
            throw ComputerActionError.blocked
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let window = content.windows.first(where: { $0.windowID == id }), actions.windowID == id,
              window.frame.width > 0, window.frame.height > 0 else { throw ComputerActionError.stale }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(1, 1280 / max(window.frame.width, window.frame.height))
        config.width = Int(window.frame.width * scale)
        config.height = Int(window.frame.height * scale)
        config.showsCursor = false
        let cg = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard try await actions.validatedWindowID() == id, let bytes = NSBitmapImageRep(cgImage: cg).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else {
            throw ComputerActionError.stale
        }
        return bytes
    }
}

private struct ComputerPanelView: View {
    @Bindable var session: ComputerSession
    @GestureState private var pressed = false
    @State private var viewedThroughEnd: UUID?
    @State private var accessible = NativSystemPermissionController.hasAccessibilityAccess()

    private var status: LocalizedStringKey {
        switch session.phase {
        case .idle: "Ready"
        case .loading: "Preparing speech model…"
        case .recording: session.handsFree ? "Conversation active" : "Listening…"
        case .finishing: "Finishing transcript…"
        case .planning: "Reading the window and planning…"
        case .executing: "Checking the result…"
        case .review: "Review this action"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: session.phase == .recording ? "waveform" : "cursorarrow.rays")
                    .font(.title2).foregroundStyle(session.phase == .recording ? Color.red : Color.accentColor)
                    .frame(width: 34, height: 34).background(.quaternary, in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 3) {
                    Text(status).font(.headline)
                    Text("Each action needs your approval.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !session.idle && session.phase != .review && session.phase != .recording {
                    ProgressView().controlSize(.small)
                }
            }
            if session.idle {
                ScrollView { options }.scrollBounceBehavior(.basedOnSize)
            } else {
                Label(session.recognizer.title, systemImage: "mic")
                Label(LocalModel.displayTitle(for: session.selected), systemImage: "cpu")
                    .lineLimit(1).truncationMode(.middle)
                if !session.peer.isEmpty {
                    Label(session.peers.first { $0.id == session.peer }?.name ?? String(localized: "Mac offline"),
                          systemImage: "network")
                }
            }
            if session.transcript.isEmpty && session.note.isEmpty {
                Text(session.useBrowser ? "Keep the Amsi browser visible." :
                        (session.shortcutAvailable ? "Bring the app you want to control to the front, then hold ⌥⌘R to speak." :
                            "Bring the app to the front and hold the microphone button to speak."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if !session.transcript.isEmpty { Text(verbatim: session.transcript).font(.body) }
                        if !session.note.isEmpty { Text(verbatim: session.note).foregroundStyle(.secondary) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(minHeight: 40, maxHeight: session.idle ? 75 : 100)
            }
            if let summary = session.summary, let id = session.reviewID {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: summary).font(.system(.body, design: .monospaced))
                            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        Color.clear.frame(height: 4)
                            .onScrollVisibilityChange(threshold: 0.9) { visible in
                                if visible && session.reviewID == id { viewedThroughEnd = id }
                            }
                    }.padding(10)
                }
                .id(id)
                .scrollIndicators(.visible)
                .background(.quaternary, in: .rect(cornerRadius: 10))
                .frame(minHeight: 80).layoutPriority(1)
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                if session.idle || (!session.handsFree && [.loading, .recording].contains(session.phase)) {
                    Label("Hold to speak", systemImage: "mic.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 9)
                        .background(session.canStart ? Color.accentColor : .secondary, in: .rect(cornerRadius: 9))
                        .foregroundStyle(.white).contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).updating($pressed) { _, value, _ in value = true })
                        .onChange(of: pressed) { _, down in
                            if down && session.canStart { session.begin(handsFree: false) }
                            if !down { session.release() }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Hold to speak")
                        .accessibilityAction {
                            if session.idle { session.begin(handsFree: false) } else { session.release() }
                        }
                }
                if session.idle {
                    Button("Start conversation") { session.begin(handsFree: true) }
                        .disabled(!session.canStart)
                } else {
                    Button("Stop (Esc)", role: .cancel) { session.stop() }
                    if let id = session.reviewID {
                        Spacer()
                        Button(viewedThroughEnd == id ? "Approve once" : "Scroll to review") {
                            session.confirm(viewedThroughEnd)
                        }.buttonStyle(.borderedProminent).disabled(viewedThroughEnd != id)
                    }
                }
            }.controlSize(.large)
        }
        .padding(18).frame(width: 445, height: min(580, (NSScreen.main?.visibleFrame.height ?? 700) - 70))
        .task { await session.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .localModelLibraryDidChange)) { _ in
            Task { await session.refresh() }
        }
        .onChange(of: session.model.isRunning) { _, running in if !running { session.stop() } }
        .onChange(of: session.peers.map(\.id)) { _, ids in
            guard !session.peer.isEmpty else { return }
            if !ids.contains(session.peer) { session.stop() }
            else if session.idle && !session.models.contains(where: { $0.repoID == session.selected }) { session.chooseDefault() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in
            accessible = NativSystemPermissionController.hasAccessibilityAccess()
        }
    }

    @ViewBuilder private var options: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Control", selection: $session.useBrowser) {
                Text("Mac apps").tag(false)
                Text("Amsi browser").tag(true).disabled(session.chat == nil)
            }.pickerStyle(.segmented).labelsHidden()

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Speech")
                    Picker("Speech", selection: $session.recognizer) {
                        ForEach(CommandRecognizer.allCases) { Text(verbatim: $0.title).tag($0) }
                    }.labelsHidden()
                }
                GridRow {
                    Text("Compute on")
                    Picker("Compute on", selection: $session.peer) {
                        Text("On this Mac").tag("")
                        if !session.peer.isEmpty && !session.peers.contains(where: { $0.id == session.peer }) {
                            Text("Mac offline").tag(session.peer)
                        }
                        ForEach(session.peers) { peer in Text(verbatim: peer.name).tag(peer.id) }
                    }.labelsHidden().onChange(of: session.peer) { _, _ in
                        session.localSpeech = false
                        session.chooseDefault()
                    }
                }
                GridRow {
                    Text("Model")
                    Picker("Model", selection: $session.selected) {
                        if session.models.isEmpty { Text("No installed language model").tag("") }
                        ForEach(session.models) { model in Text(verbatim: model.displayTitle).tag(model.repoID) }
                    }.labelsHidden()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            if !session.peer.isEmpty {
                Toggle("Keep speech recognition on this Mac", isOn: $session.localSpeech)
                Text(session.localSpeech
                     ? "Only the final command and window controls go to the paired Mac."
                     : "The paired Mac receives microphone audio, the command and window controls.")
                    .fixedSize(horizontal: false, vertical: true)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.canSee {
                Toggle(session.peer.isEmpty ? "Include an image of the active window" : "Share an image of the active window",
                       isOn: Binding(get: { session.image }, set: {
                           session.image = $0 && NativSystemPermissionController.requestScreenCaptureAccess()
                       }))
            }
            if session.chat == nil {
                Text("Open Computer Use from a chat to control its browser.").font(.caption).foregroundStyle(.secondary)
            }
            if !session.model.isRunning {
                Text("Start the local server to use speech commands.").foregroundStyle(.orange)
            } else if !accessible && !session.useBrowser {
                Button("Allow Accessibility for Mac controls…") { NativSystemPermissionController.openAccessibilitySettings() }
            } else {
                Text("First use downloads up to \(session.recognizer.size).").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.trailing, 6)
    }
}
