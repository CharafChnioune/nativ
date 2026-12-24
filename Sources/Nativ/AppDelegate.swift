import AppKit
import NativServerKit
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, @MainActor UNUserNotificationCenterDelegate {
    private let model = NativModel()
    private lazy var amsiTasks = AmsiTaskServer(model: model)
    let softwareUpdater = SoftwareUpdater()
    private let generationShutdown = GenerationShutdownCoordinator()
    private let controlPanelDependencies = ControlPanelSharedDependencies()
    let windowRegistry = NativWindowRegistry()
    private let voiceDictationExtension = VoiceDictationExtension()
    private let liveTranslationExtension = LiveTranslationExtension()
    private(set) lazy var extensionManager = NativExtensionManager(
        builtInExtensions: [voiceDictationExtension, liveTranslationExtension, KnowledgeExtension(projects: controlPanelDependencies.projects)]
    )
    private let runtime = SystemRuntimeMonitor()
    private let routineStore = RoutineStore.shared
    private let routineSessionStore = ChatSessionStore()
    private lazy var routineRunner = RoutineRunner(
        model: model,
        store: routineStore,
        sessionStore: routineSessionStore
    )
    private lazy var routineScheduler = RoutineScheduler(
        store: routineStore,
        onFire: { [weak self] routine, source in
            self?.routineRunner.run(routine, source: source)
        }
    )
    private let systemMenuBarPreferences = SystemMenuBarPreferences.shared
    private var statusItem: NSStatusItem?
    private lazy var statusMenuController = StatusMenuController(
        model: model,
        extensionManager: extensionManager,
        performWindowIntent: { [weak self] intent in
            self?.performWindowIntent(intent)
        }
    )
    private var downloadShutdownTask: Task<Void, Never>?
    private var didFinishDownloadShutdown = false

    override init() {
        super.init()
        model.observeInferenceActivity(controlPanelDependencies.inferenceActivity)
        model.generationStopPreflight = { [weak self] reason in
            guard let self else { return true }
            return await self.generationShutdown.confirmAndPrepareStop(connection: self.model.generationConnection(), reason: reason)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        ComputerActions.trackApplications()
        model.appAPI.configure = { client, scope in
            if scope == .workspace { client.attachPages() }
        }
        amsiTasks.start()
        let audio = voiceDictationExtension.audioCaptureLibrary, documents = DocumentStudioStore.shared
        AmsiPhone.shared.resume(model, shared: controlPanelDependencies, library: AmsiPhoneLibrary(
            working: { audio.processingRecordIDs },
            owner: { audio.speakerNaming.ownerName },
            add: { file, kind, name, recordedAt, added in
                var came = false
                await audio.importAudio(from: file, kind: kind, named: name, recordedAt: recordedAt) { came = true; added($0) }
                return came ? nil : audio.lastErrorMessage
            },
            delete: { audio.delete($0) },
            documentName: { id in documents.library.documents.first { $0.id == id }.map(DocumentStudioStore.fileName(for:)) },
            documentFile: { id in
                guard let draft = documents.library.documents.first(where: { $0.id == id }) else { return nil }
                return try? await documents.file(for: draft).data
            }))
        AmsiPhone.shared.attachPages()
        runtime.onUpdate = { [weak self] in
            self?.updateStatusItemButton()
        }
        systemMenuBarPreferences.onChange = { [weak self] in
            self?.updateStatusItemButton()
        }
        runtime.start()
        setUpRoutines()
        KnowledgeHub.shared.start(model: model)
        model.onMenuStateChanged = { [weak self] in
            self?.statusMenuController.modelStateDidChange()
        }

        extensionManager.onRecordsChanged = { [weak self] in
            self?.statusMenuController.rebuildMenu()
        }
        configureStatusItem()
        statusMenuController.start()
        // The phone's Documents page works with no window open: the store gets here what a window gives it.
        DocumentStudioStore.shared.attach(model, extensions: extensionManager)
        extensionManager.launch(
            context: NativExtensionHostContext(
                transcriptionConfiguration: { [weak self] in
                    guard let self else {
                        return nil
                    }
                    let settings = self.model.settings.normalized()
                    return VoiceTranscriptionConfiguration(
                        modelSearchPath: settings.modelSearchPath,
                        additionalModelSearchPaths: settings.additionalModelSearchPaths,
                        selectedModelID: settings.speechToTextModelID,
                        languageModelID: settings.languageModelID,
                        maxTokens: settings.maxTokens,
                        serverBaseURL: self.model.activeServerBaseURL ?? settings.serverBaseURL,
                        serverAPIKey: self.model.generationConnection()?.apiKey ?? (self.model.isRunning ? nil : settings.serverAPIKey),
                        serverIsRunning: self.model.isRunning
                    )
                },
                audioServer: { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.model.prepareAudioAnalysisServer()
                },
                openSpeechModels: { [weak self] in
                    self?.performWindowIntent(.openSpeechModels)
                },
                showMainWindow: { [weak self] in
                    self?.performWindowIntent(.activate)
                }
            )
        )
        let launchPair: AmsiPairLaunch?
        do {
            launchPair = try AmsiPairLaunch.parse(Array(CommandLine.arguments.dropFirst()))
        } catch {
            launchPair = nil
            AmsiPairLaunch.report("failed invalid-arguments")
        }
        if WelcomePreferences.hasCompleted || launchPair != nil {
            model.startServer()
        }
        if let launchPair {
            AmsiNetwork.shared.pairAtLaunch(launchPair, on: model)
        }
        softwareUpdater.local?.isBusy = { [weak self] in
            guard let self else { return true }
            let translation = self.liveTranslationExtension.coordinator
            return self.voiceDictationExtension.audioCaptureLibrary.isBusy
                || self.controlPanelDependencies.inferenceActivity.hasActiveOperations
                || !HuggingFaceDownloadManager.shared.downloads.isEmpty
                || translation.isPreparingModels || [.preparing, .running].contains(translation.state)
        }
        // Give SwiftUI's restored or default window a chance to attach its registry reader.
        DispatchQueue.main.async { [softwareUpdater, windowRegistry] in
            if !NSApp.isHidden {
                windowRegistry.openInitialWindowIfNeeded()
            }
            softwareUpdater.start()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !didFinishDownloadShutdown else { return .terminateNow }
        if downloadShutdownTask == nil {
            downloadShutdownTask = Task { [weak self, weak sender] in
                guard let self, let sender else { return }
                guard await generationShutdown.confirmAndPrepareStop(connection: model.generationConnection(), reason: String(localized: "Quit Amsi Lab")) else {
                    softwareUpdater.local?.quitCancelled()
                    downloadShutdownTask = nil
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
                GenerationPlaybackCoordinator.shared.pause()
                await self.liveTranslationExtension.coordinator.shutdownForTermination()
                await HuggingFaceDownloadManager.shared.shutdownForTermination()
                do {
                    try softwareUpdater.local?.prepareForQuit()
                } catch {
                    softwareUpdater.local?.quitCancelled()
                    downloadShutdownTask = nil
                    sender.reply(toApplicationShouldTerminate: false)
                    NSAlert(error: error).runModal()
                    return
                }
                didFinishDownloadShutdown = true
                downloadShutdownTask = nil
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let intent = NativWindowIntent(modelURL: url) {
                performWindowIntent(intent)
            }
        }
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        // Let AppKit handle a very early Dock or Finder reopen if the scene isn't ready.
        !windowRegistry.perform(.activate)
    }

    func applicationWillTerminate(_ notification: Notification) {
        amsiTasks.stop()
        AmsiPhone.shared.quit()
        GenerationPlaybackCoordinator.shared.clear()
        statusMenuController.stop()
        extensionManager.shutdown()
        runtime.onUpdate = nil
        systemMenuBarPreferences.onChange = nil
        runtime.stop()
        model.applicationWillTerminate()
    }

    func makeWindowState() -> NativWindowState {
        NativWindowState(sharedDependencies: controlPanelDependencies)
    }

    func rootView(for windowState: NativWindowState) -> some View {
        WelcomeGateView(
            model: model,
            navigation: windowState.navigation,
            runtime: runtime,
            extensionManager: extensionManager,
            softwareUpdater: softwareUpdater,
            controlPanelDependencies: windowState.dependencies,
            onComplete: { [weak self] modelID, serverAPIKey in
                self?.completeWelcome(modelID: modelID, serverAPIKey: serverAPIKey)
            }
        )
    }

    private func setUpRoutines() {
        RoutineRunCoordinator.shared.configure(runner: routineRunner)
        routineRunner.onRunCompleted = { routine, run in
            Task { @MainActor in
                guard routine.notifyOnFinish else { return }
                await NativNotificationService.shared.deliver(
                    .scheduledTaskCompletion(routine: routine, run: run)
                )
            }
        }
        UNUserNotificationCenter.current().delegate = self
        routineStore.onRoutinesChanged = { [weak self] in
            self?.refreshRoutineAgents()
        }
        refreshRoutineAgents()
        routineScheduler.start()
    }

    private func refreshRoutineAgents() {
        RoutineLaunchAgent.refresh(routines: routineStore.routines)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let sessionID = (response.notification.request.content.userInfo["sessionID"] as? String)
            .flatMap(UUID.init(uuidString:))
        if let sessionID {
            performWindowIntent(.openChat(sessionID))
        } else {
            performWindowIntent(.openTab(.chat))
        }
        completionHandler()
    }

    func increaseChatFontSize() {
        stepChatFontSize(by: 1)
    }

    func decreaseChatFontSize() {
        stepChatFontSize(by: -1)
    }

    func resetChatFontSize() {
        var settings = model.settings
        settings.resetChatFontScale()
        model.settings = settings.normalized()
    }

    private func stepChatFontSize(by delta: Int) {
        var settings = model.settings
        settings.stepChatFontScale(by: delta)
        model.settings = settings.normalized()
    }

    func performWindowIntent(_ intent: NativWindowIntent) {
        windowRegistry.perform(intent)
    }

    private func completeWelcome(modelID: String?, serverAPIKey: String?) {
        var settings = model.settings
        settings.languageModelID = modelID
        settings.serverAPIKey = serverAPIKey
        model.settings = settings.normalized()
        WelcomePreferences.markCompleted()

        if !model.isRunning {
            model.startServer()
        }
        statusMenuController.rebuildMenu()
    }

    private func configureStatusItem() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            if let image = NSImage(named: "MenuBarLogo") {
                image.isTemplate = true
                image.size = NSSize(width: 18, height: 18)
                button.image = image
                button.imagePosition = .imageOnly
            } else {
                button.title = "Amsi Lab"
            }
            button.toolTip = "Amsi Lab Server"
        }

        statusItem.menu = statusMenuController.menu

        self.statusItem = statusItem
        updateStatusItemButton()
    }

    private func updateStatusItemButton() {
        guard let statusItem, let button = statusItem.button else { return }
        let items = systemMenuBarPreferences.orderedItems

        if items.isEmpty {
            statusItem.length = NSStatusItem.squareLength
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
            button.image = NSImage(named: "MenuBarLogo")
            button.image?.isTemplate = true
            button.image?.size = NSSize(width: 18, height: 18)
            button.imagePosition = .imageOnly
            button.toolTip = "Amsi Lab Server"
            return
        }

        let renderedItems = items.map { item in
            let usage = menuBarUsage(for: item.metric)
            let percent = Int((usage * 100).rounded())
            let description: String
            let image: NSImage

            switch item.style {
            case .percentage:
                description = "\(item.metric.title) \(percent)%"
                image = menuBarPercentageImage(
                    metricTitle: item.metric.menuBarLabel,
                    percent: percent
                )
            case .graph:
                description = String(localized: "\(item.metric.title) \(percent)% usage graph")
                image = menuBarGraphImage(
                    values: menuBarHistory(for: item.metric),
                    accessibilityDescription: String(localized: "\(item.metric.title) usage graph")
                )
            case .gigabytes:
                let value = menuBarMemoryUsedText()
                description = String(localized: "Memory \(value)")
                image = menuBarGigabytesImage(value: value)
            }
            return (image: image, description: description)
        }

        let accessibilityDescription = renderedItems
            .map { $0.description }
            .joined(separator: ", ")
        let compositeImage = menuBarCompositeImage(
            renderedItems.map { $0.image },
            accessibilityDescription: accessibilityDescription
        )

        statusItem.length = compositeImage.size.width + 6
        button.title = ""
        button.attributedTitle = NSAttributedString(string: "")
        button.image = compositeImage
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.toolTip = accessibilityDescription
    }

    private func menuBarCompositeImage(
        _ images: [NSImage],
        accessibilityDescription: String
    ) -> NSImage {
        let spacing: CGFloat = 4
        let height = images.map(\.size.height).max() ?? 20
        let contentWidth = images.reduce(CGFloat.zero) {
            $0 + $1.size.width
        }
        let width = contentWidth + (spacing * CGFloat(max(images.count - 1, 0)))
        let size = NSSize(width: width, height: height)
        let compositeImage = NSImage(size: size, flipped: false) { rect in
            var originX = rect.minX
            for image in images {
                let imageRect = NSRect(
                    x: originX,
                    y: rect.midY - (image.size.height / 2),
                    width: image.size.width,
                    height: image.size.height
                )
                image.draw(in: imageRect)
                originX += image.size.width + spacing
            }
            return true
        }
        compositeImage.isTemplate = true
        compositeImage.accessibilityDescription = accessibilityDescription
        return compositeImage
    }

    private func menuBarPercentageImage(
        metricTitle: String,
        percent: Int
    ) -> NSImage {
        let size = NSSize(width: 34, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = .center

            let labelAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 7, weight: .semibold),
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle,
            ]
            let valueAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(
                    ofSize: 10,
                    weight: .semibold
                ),
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle,
            ]
            let labelHeight = NSAttributedString(
                string: metricTitle,
                attributes: labelAttributes
            ).size().height
            let valueHeight = NSAttributedString(
                string: "\(percent)%",
                attributes: valueAttributes
            ).size().height
            let spacing: CGFloat = -2
            let contentHeight = labelHeight + spacing + valueHeight
            let originY = floor((rect.height - contentHeight) / 2)

            NSAttributedString(
                string: "\(percent)%",
                attributes: valueAttributes
            ).draw(
                in: NSRect(
                    x: rect.minX,
                    y: originY,
                    width: rect.width,
                    height: valueHeight
                )
            )
            NSAttributedString(
                string: metricTitle,
                attributes: labelAttributes
            ).draw(
                in: NSRect(
                    x: rect.minX,
                    y: originY + valueHeight + spacing,
                    width: rect.width,
                    height: labelHeight
                )
            )
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = String(localized: "\(metricTitle) \(percent) percent")
        return image
    }

    private func menuBarMemoryUsedText() -> String {
        guard runtime.usedMemoryBytes > 0 else {
            return NativFormatting.missingValue
        }
        let usedGigabytes = Double(runtime.usedMemoryBytes) / 1_073_741_824
        return usedGigabytes.formatted(
            .number.precision(.fractionLength(0))
        ) + "\u{2009}GB"
    }

    private func menuBarGigabytesImage(value: String) -> NSImage {
        let size = NSSize(width: 48, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.alignment = .center

            let labelAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 7, weight: .semibold),
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle,
            ]
            let valueAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(
                    ofSize: 9,
                    weight: .semibold
                ),
                .foregroundColor: NSColor.black,
                .paragraphStyle: paragraphStyle,
            ]
            let label = NSAttributedString(
                string: "MEM",
                attributes: labelAttributes
            )
            let valueLabel = NSAttributedString(
                string: value,
                attributes: valueAttributes
            )
            let spacing: CGFloat = -2
            let contentHeight = label.size().height
                + spacing
                + valueLabel.size().height
            let originY = floor((rect.height - contentHeight) / 2)

            valueLabel.draw(
                in: NSRect(
                    x: rect.minX,
                    y: originY,
                    width: rect.width,
                    height: valueLabel.size().height
                )
            )
            label.draw(
                in: NSRect(
                    x: rect.minX,
                    y: originY + valueLabel.size().height + spacing,
                    width: rect.width,
                    height: label.size().height
                )
            )
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = String(localized: "Memory \(value)")
        return image
    }

    private func menuBarUsage(for metric: SystemMenuBarMetric) -> Double {
        switch metric {
        case .nativ:
            0
        case .cpu:
            runtime.cpuUsage
        case .gpu:
            runtime.gpuUsage ?? 0
        case .ram:
            runtime.memoryUsageFraction
        }
    }

    private func menuBarHistory(for metric: SystemMenuBarMetric) -> [Double] {
        switch metric {
        case .nativ:
            []
        case .cpu:
            runtime.cpuHistory
        case .gpu:
            runtime.gpuHistory
        case .ram:
            runtime.memoryHistory
        }
    }

    private func menuBarGraphImage(
        values: [Double],
        accessibilityDescription: String
    ) -> NSImage {
        let size = NSSize(width: 42, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.labelColor.setStroke()

            let frame = NSBezierPath(
                roundedRect: rect.insetBy(dx: 0.75, dy: 0.75),
                xRadius: 3.5,
                yRadius: 3.5
            )
            frame.lineWidth = 1
            frame.stroke()

            guard values.count > 1 else { return true }
            let plotRect = rect.insetBy(dx: 3, dy: 3)
            let path = NSBezierPath()
            for (index, rawValue) in values.enumerated() {
                let fraction = CGFloat(index) / CGFloat(max(values.count - 1, 1))
                let value = min(max(rawValue, 0), 1)
                let point = NSPoint(
                    x: plotRect.minX + (plotRect.width * fraction),
                    y: plotRect.minY + (plotRect.height * CGFloat(value))
                )
                if index == 0 {
                    path.move(to: point)
                } else {
                    path.line(to: point)
                }
            }

            if let fillPath = path.copy() as? NSBezierPath {
                fillPath.line(to: NSPoint(x: plotRect.maxX, y: plotRect.minY))
                fillPath.line(to: NSPoint(x: plotRect.minX, y: plotRect.minY))
                fillPath.close()
                NSColor.labelColor.withAlphaComponent(0.22).setFill()
                fillPath.fill()
            }

            NSColor.labelColor.setStroke()
            path.lineWidth = 1.25
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            path.stroke()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}
