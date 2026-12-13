import AppKit
import Foundation
import NativServerKit
import Observation

struct SessionTokenActivitySample: Equatable, Sendable {
    let recordedAt: Date
    let promptTokens: Int
    let generatedTokens: Int

    var totalTokens: Int {
        promptTokens + generatedTokens
    }
}

private struct PendingModelPreloadSwitch {
    let modelID: String
    let slot: ModelPreloadSlot
    let onSelectionAccepted: () -> Void
}

private enum RequestedServerStopReason: String {
    case stopRequest = "a stop request"
    case modelSwitch = "a model switch"
    case configurationRestart = "a configuration restart"
    case externalStorageUnavailable = "external model storage became unavailable"
    case appTermination = "app termination"
}

struct ModelLoadFailure: Equatable, Identifiable, Sendable {
    let id = UUID()
    let modelID: String?
    let message: String
    private let titleOverride: String?

    init(modelID: String?, message: String, title: String? = nil) {
        self.modelID = modelID
        self.message = message
        titleOverride = title
    }

    var title: String {
        if let titleOverride {
            return titleOverride
        }
        guard let modelID else {
            return String(localized: "Couldn’t load model")
        }
        let name = modelID.split(separator: "/").last.map(String.init) ?? modelID
        return String(localized: "Couldn’t load \(name)")
    }
}

@MainActor
@Observable
final class ServerLogStore {
    private(set) var text = ""

    private let maxLogCharacters = 250_000

    func append(_ newOutput: String) {
        text.append(newOutput)
        if text.count > maxLogCharacters {
            text.removeFirst(text.count - maxLogCharacters)
        }
    }

    func clear() {
        text = ""
    }
}

@MainActor
@Observable
final class NativModel: ChatModelSwitchingSurface {
    let kitLibrary: NativKitLibrary
    private(set) var isRunning = false
    let serverLogs = ServerLogStore()
    private(set) var metrics: NativMetrics?
    private(set) var lastMetricsError: String?
    private(set) var lastMetricsFetchAt: Date?
    private(set) var allTimeStats = NativAllTimeStats.empty
    private(set) var sessionTokenActivity: [SessionTokenActivitySample] = []
    /// How long a model switch may stay unconfirmed before the controls unlock.
    nonisolated static let modelSwitchTimeout: TimeInterval = 180

    private(set) var modelSwitchInProgress = false
    private(set) var modelSwitchTargetID: String?
    private var modelSwitchWatchdog: Task<Void, Never>?
    @ObservationIgnored private var inferenceActivity: InferenceActivityCoordinator?
    private(set) var modelLoadingProgress: Double?
    private(set) var prefillProgress = NativPrefillProgressState()
    private var prefillCompletionTask: Task<Void, Never>?
    private(set) var modelLoadFailure: ModelLoadFailure?
    private(set) var modelPreloadMemoryWarning: ModelPreloadMemoryWarning?
    private(set) var metricsLoading = false
    private(set) var systemHuggingFaceCredential =
        HuggingFaceAuthentication.systemCredential()
    private(set) var externalModelCacheState = ExternalModelCacheReference.State.systemDefault
    private(set) var serverRestartCountdown: Int?
    var settings = NativSettings.load() {
        didSet {
            settings.save()
            runtimeSettings.setDesired(settings.runtimeSettings)
        }
    }
    let runtimeSettings = NativRuntimeSettingsController()

    var menuIsOpen = false
    var onMenuStateChanged: (() -> Void)?

    @ObservationIgnored var generationStopPreflight: (@MainActor (String) async -> Bool)?
    @ObservationIgnored private var explicitServerStopTask: Task<Void, Never>?
    private let server = NativProcessController()
    private var metricsClient = NativMetricsClient()
    private var metricsFetchTask: Task<Void, Never>?
    private var allTimeStatsLoadTask: Task<Void, Never>?
    private var metricsTimer: Timer?
    private var metricsStartupGraceUntil: Date?
    private var settingsAppliedAtServerStart: NativSettings?
    private var serverRunID = UUID()
    private var reservedServerPort: ReservedServerPort?
    private(set) var serverEndpointError: String?
    /// Opens the embedded server's music and video API to this app alone when no server API key is set.
    private var generationKeyAppliedAtServerStart: String?
    private var huggingFaceTokenAppliedAtServerStart: String?
    private var previousSessionPromptTokenCount: Int?
    private var previousSessionGeneratedTokenCount: Int?
    private var preservedSessionMetrics: NativMetrics?
    private var preservedSessionTokenActivity: [SessionTokenActivitySample] = []
    private var isStoppingForModelSwitch = false
    private var requestedServerStopReason: RequestedServerStopReason?
    private var pendingModelPreloadSwitch: PendingModelPreloadSwitch?
    private var pendingServerRestartID: UUID?
    private var serverRestartTask: Task<Void, Never>?
    private var currentServerOutput = ""
    private var workspaceObservers: [NSObjectProtocol] = []
    private var systemModelCachePath = NativSettings.defaultModelSearchPath

    private let maxCurrentServerOutputCharacters = 50_000
    private let maxSessionActivitySamples = 120

    init(kitLibrary: NativKitLibrary? = nil) {
        self.kitLibrary = kitLibrary ?? NativKitLibrary()
        NativAllTimeStats.removeLegacyStorage()
        observeExternalModelCacheVolume()
        refreshExternalModelCacheState()
        isRunning = server.isRunning
        refreshAllTimeStats()
        resolveHuggingFaceEnvironmentFromLoginShell()
        migrateCustomHuggingFaceCredentialIfNeeded()
    }

    func observeInferenceActivity(_ coordinator: InferenceActivityCoordinator) {
        inferenceActivity = coordinator
        observeInferenceActivityChanges()
    }

    var inferenceActivityInProgress: Bool {
        inferenceActivity?.hasActiveOperations == true
    }

    private func observeInferenceActivityChanges() {
        guard let inferenceActivity else {
            return
        }
        withObservationTracking {
            _ = inferenceActivity.hasActiveOperations
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }
                self.observeInferenceActivityChanges()
                self.notifyMenuStateChanged()
            }
        }
    }

    /// GUI apps inherit launchd's environment, which excludes exports from
    /// shell startup files. Probe the user's login shell once for any missing
    /// Hugging Face cache or authentication variables. Environment tokens stay
    /// in memory; only a token entered in Developer settings is persisted.
    private func resolveHuggingFaceEnvironmentFromLoginShell() {
        let processEnvironment = ProcessInfo.processInfo.environment
        let needsCacheEnvironment = !HuggingFaceCache.isConfigured(in: processEnvironment)
        let needsTokenEnvironment = HuggingFaceAuthentication.token(in: processEnvironment) == nil
        guard needsCacheEnvironment || needsTokenEnvironment else { return }

        var names: [String] = []
        if needsCacheEnvironment {
            names.append(contentsOf: HuggingFaceCache.environmentVariableNames)
        }
        if needsTokenEnvironment {
            for name in HuggingFaceAuthentication.discoveryEnvironmentVariableNames
            where !names.contains(name) {
                names.append(name)
            }
        }

        let environmentVariableNames = names
        Task { [weak self] in
            let shellEnvironment = await Task.detached(priority: .utility) {
                ShellEnvironment.resolveFromLoginShell(names: environmentVariableNames)
            }.value
            guard !shellEnvironment.isEmpty else { return }
            guard let self else { return }
            let effectiveEnvironment = processEnvironment.merging(shellEnvironment) {
                _, shellValue in shellValue
            }
            if needsCacheEnvironment {
                self.systemModelCachePath = HuggingFaceCache.defaultHubPath(
                    environment: effectiveEnvironment
                )
                let resolved = HuggingFaceCache.resolvedSearchPath(
                    stored: self.settings.modelSearchPath,
                    environment: effectiveEnvironment
                )
                if resolved != self.settings.modelSearchPath {
                    self.settings.modelSearchPath = resolved
                }
            }
            if needsTokenEnvironment {
                self.systemHuggingFaceCredential = HuggingFaceAuthentication.systemCredential(
                    in: effectiveEnvironment
                )
            }
        }
    }

    var effectiveHuggingFaceToken: String? {
        HuggingFaceAuthentication.effectiveToken(
            customToken: settings.huggingFaceToken,
            environmentToken: systemHuggingFaceCredential?.token
        )
    }

    func setCustomHuggingFaceToken(_ token: String?) {
        settings.huggingFaceToken = HuggingFaceAuthentication.normalizedToken(token)
        restartServerForHuggingFaceCredentialChangeIfNeeded()
    }

    func logInToHuggingFace(_ token: String) async throws {
        guard let token = HuggingFaceAuthentication.normalizedToken(token) else {
            throw HuggingFaceAuthenticationError.invalidResponse
        }

        let metadata = try await HuggingFaceAuthentication.tokenMetadata(for: token)
        guard let tokenName = metadata.name else {
            throw HuggingFaceAuthenticationError.invalidResponse
        }
        let credential = try HuggingFaceAuthentication.logIn(
            token: token,
            tokenName: tokenName
        )
        try? HuggingFaceTokenMetadataCache.save(metadata, for: token)

        settings.huggingFaceToken = nil
        if systemHuggingFaceCredential?.source != .environment {
            systemHuggingFaceCredential = credential
        }
        restartServerForHuggingFaceCredentialChangeIfNeeded()
    }

    func setServerAPIKey(_ token: String?) {
        let normalizedToken = ServerAPIAuthentication.normalizedToken(token)
        guard normalizedToken != settings.normalized().serverAPIKey else {
            return
        }

        settings.serverAPIKey = normalizedToken
        guard isRunning,
              normalizedToken != settingsAppliedAtServerStart?.serverAPIKey else {
            return
        }
        restartServer()
    }

    func logOutSystemHuggingFaceCredential() throws {
        guard let credential = systemHuggingFaceCredential else {
            return
        }
        try HuggingFaceAuthentication.logOut(credential: credential)
        systemHuggingFaceCredential = nil
        restartServerForHuggingFaceCredentialChangeIfNeeded()
    }

    private func restartServerForHuggingFaceCredentialChangeIfNeeded() {
        guard isRunning,
              effectiveHuggingFaceToken != huggingFaceTokenAppliedAtServerStart else {
            return
        }
        restartServer()
    }

    private func migrateCustomHuggingFaceCredentialIfNeeded() {
        guard let token = HuggingFaceAuthentication.normalizedToken(
            settings.huggingFaceToken
        ) else {
            return
        }

        Task { [weak self] in
            try? await self?.logInToHuggingFace(token)
        }
    }

    var metricsAreStale: Bool {
        guard let lastMetricsFetchAt else {
            return true
        }
        return Date().timeIntervalSince(lastMetricsFetchAt) >= 5
    }

    var loadedModelDisplay: String {
        metrics?.server.displayLoadedModel ?? NativFormatting.missingValue
    }

    var isModelLoading: Bool {
        modelSwitchInProgress
            || (settings.normalized().languageModelID != nil
                && (metricsLoading || modelLoadingProgress != nil))
    }

    var modelLoadingID: String? {
        if modelSwitchInProgress {
            return modelSwitchTargetID
        }
        guard metricsLoading || modelLoadingProgress != nil else {
            return nil
        }
        return settings.normalized().languageModelID
    }

    var modelLoadingPercentage: Int? {
        modelLoadingProgress.map { progress in
            min(max(Int((progress * 100).rounded()), 0), 100)
        }
    }

    var modelLoadingPercentageText: String? {
        modelLoadingPercentage.map { "\($0)%" }
    }

    var modelLoadingStatusText: String? {
        guard isModelLoading else { return nil }
        if modelSwitchInProgress && modelSwitchTargetID == nil { return String(localized: "Unloading model…") }
        if let modelLoadingPercentageText {
            return String(localized: "Loading model · \(modelLoadingPercentageText)")
        }
        return String(localized: "Loading model…")
    }

    var sessionStatsDisplayMetrics: NativMetrics? {
        metrics ?? preservedSessionMetrics
    }

    var sessionStatsDisplayTokenActivity: [SessionTokenActivitySample] {
        metrics == nil ? preservedSessionTokenActivity : sessionTokenActivity
    }

    var sessionStatsArePreserved: Bool {
        metrics == nil && preservedSessionMetrics != nil
    }

    var selectedModelDisplay: String {
        settings.normalized().languageModelID ?? "On demand"
    }

    var analyticsDatabaseURL: URL {
        currentAnalyticsDatabaseURL(runtimePath: metrics?.server.analyticsDatabasePath)
    }

    var unavailableMetricsText: String {
        lastMetricsError == nil ? String(localized: "Waiting for server…") : String(localized: "Metrics unavailable")
    }

    var settingsRequireRestart: Bool {
        guard isRunning, let settingsAppliedAtServerStart else {
            return false
        }
        return !settings.hasSameLaunchConfiguration(as: settingsAppliedAtServerStart)
            || effectiveHuggingFaceToken != huggingFaceTokenAppliedAtServerStart
    }

    var activeServerPort: Int? { isRunning ? reservedServerPort?.port : nil }

    var activeServerHost: String? { isRunning ? settingsAppliedAtServerStart?.serverHost : nil }

    /// Use current feature preferences with the address and credential of the actual process.
    var clientSettings: NativSettings {
        var result = settings.normalized()
        if let activeServerHost, let activeServerPort {
            result.serverHost = activeServerHost
            result.serverPort = activeServerPort
            result.serverAPIKey = settingsAppliedAtServerStart?.serverAPIKey
        }
        return result
    }

    var activeServerBaseURL: URL? { activeServerPort == nil ? nil : clientSettings.serverBaseURL }

    /// Snapshot the applied launch settings, never pending preference edits.
    func generationConnection() -> GenerationConnection? {
        guard let baseURL = activeServerBaseURL,
              let key = settingsAppliedAtServerStart?.serverAPIKey ?? generationKeyAppliedAtServerStart,
              !key.isEmpty else { return nil }
        return GenerationConnection(baseURL: baseURL, apiKey: key)
    }

    /// Called only by an explicit processing action or a newly completed meeting.
    /// Readiness is checked separately from process launch, including with native ASR.
    func prepareAudioAnalysisServer() async throws -> NativAudioClient {
        try Task.checkCancellation()
        if !isRunning { startServer() }
        guard isRunning, let baseURL = activeServerBaseURL, let launched = settingsAppliedAtServerStart else {
            throw NativAudioAnalysisError.serverNotRunning
        }
        let client = NativAudioClient(baseURL: baseURL, apiKey: launched.serverAPIKey, timeout: 7_200)
        let deadline = Date().addingTimeInterval(120)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        while Date() < deadline {
            try Task.checkCancellation()
            guard activeServerBaseURL == baseURL else { throw NativAudioAnalysisError.serverNotRunning }
            var request = URLRequest(url: baseURL.appendingPathComponent("health"))
            request.timeoutInterval = 2
            if let key = launched.serverAPIKey, !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            if let (_, response) = try? await session.data(for: request),
               let response = response as? HTTPURLResponse, response.statusCode == 200 {
                return client
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw NativAudioAnalysisError.serverNotRunning
    }

    func startServer() {
        guard !server.isRunning else { return }
        reservedServerPort = nil
        serverEndpointError = nil
        var shouldStartMetrics = false
        clearModelLoadFailure()
        currentServerOutput = ""
        guard prepareExternalModelCacheForUse() else {
            modelLoadingProgress = nil
            notifyMenuStateChanged()
            return
        }
        modelLoadingProgress = settings.normalized().languageModelID == nil ? nil : 0
        var launchArguments = settings.launchArguments
        if let languageModelID = settings.normalized().languageModelID,
           LocalModelDiscovery.isKnownNonLanguageModel(
               repoID: languageModelID, searchPaths: settings.normalized().modelSearchRoots
           ),
           let modelFlagIndex = launchArguments.firstIndex(of: "--model"),
           modelFlagIndex + 1 < launchArguments.count {
            // A stale, non-chat selection (e.g. a BERT encoder) would make the
            // server abort while pre-loading it. Start on-demand instead so it
            // still comes up.
            launchArguments.removeSubrange(modelFlagIndex...(modelFlagIndex + 1))
            modelLoadingProgress = nil
            settings.languageModelID = nil
            let modelName = languageModelID.split(separator: "/").last.map(String.init)
                ?? languageModelID
            setModelLoadFailure(
                modelID: languageModelID,
                message: String(localized: "The model is not supported and is not loaded."),
                title: String(localized: "Could not load \(modelName)"),
                logMessage: "\(languageModelID) is not a text-generation model — "
                    + "starting the server without pre-loading it. "
                    + "Choose a language model to load one."
            )
        }
        if let speechToTextModelID = settings.normalized().speechToTextModelID,
           let speechIssue = LocalModelDiscovery.speechToTextPreloadIssue(
               repoID: speechToTextModelID,
               path: settings.modelSearchPath
           ),
           let speechFlagIndex = launchArguments.firstIndex(of: "--stt-model"),
           speechFlagIndex + 1 < launchArguments.count {
            launchArguments.removeSubrange(speechFlagIndex...(speechFlagIndex + 1))
            appendLog("\n\(speechIssue) Starting the server without it — dictation stays unavailable until that model is replaced or repaired.\n")
        }
        do {
            let preferred = settings.normalized()
            let endpoint = try ServerPortProbe.reserve(host: preferred.serverHost, preferredPort: preferred.serverPort)
            defer { try? endpoint.handoff.close() }
            if let index = launchArguments.firstIndex(of: "--port") {
                launchArguments[index + 1] = String(endpoint.port)
            }
            let freed = NativSettings.sweepPromptCache()
            if freed > 0 {
                appendLog("\nRemoved \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) of prompt cache that was not used recently.\n")
            }
            var launchEnvironment = settings.launchEnvironment
            launchEnvironment["MLX_PLATFORM_ANALYTICS_DB_PATH"] = currentAnalyticsDatabaseURL().path
            let generationKey = ServerAPIAuthentication.generateToken()
            launchEnvironment["NATIV_GENERATION_API_KEY"] = generationKey
            if let effectiveHuggingFaceToken {
                launchEnvironment[HuggingFaceAuthentication.environmentVariableName] = effectiveHuggingFaceToken
            }
            serverRunID = UUID()
            requestedServerStopReason = nil
            configureServerCallbacks(for: serverRunID)
            try server.start(
                arguments: launchArguments,
                environment: launchEnvironment,
                listenerHandoff: endpoint.handoff
            )
            isRunning = true
            settingsAppliedAtServerStart = preferred
            reservedServerPort = endpoint
            metricsClient = NativMetricsClient(baseURL: clientSettings.serverBaseURL)
            generationKeyAppliedAtServerStart = generationKey
            huggingFaceTokenAppliedAtServerStart = effectiveHuggingFaceToken
            appendLog("\nStarted mlx-vlm-server at \(clientSettings.serverBaseURL.absoluteString).\n")
            shouldStartMetrics = true
        } catch let failure as ServerEndpointAvailability {
            modelLoadingProgress = nil
            let requested = settings.normalized()
            let address = "\(requested.serverHost):\(requested.serverPort)"
            let message = failure == .addressInUse
                ? String(localized: "No available server port near \(address). Change the preferred port and try again.")
                : String(localized: "Cannot bind the server to \(address). Check the configured host and port.")
            serverEndpointError = message
            appendLog("\n\(message)\n")
        } catch {
            modelLoadingProgress = nil
            appendLog("\nFailed to start mlx-vlm-server: \(error)\n")
        }

        if shouldStartMetrics {
            if let launched = settingsAppliedAtServerStart, let baseURL = activeServerBaseURL {
                let client = NativRuntimeSettingsClient(baseURL: baseURL, apiKey: launched.serverAPIKey)
                runtimeSettings.start(applied: launched.runtimeSettings) { values in
                    try await client.update(values)
                }
            }
            startMetricsPolling()
        }
        notifyMenuStateChanged()
    }

    func stopServer(preserveSessionStats: Bool = false) {
        guard let generationStopPreflight, server.isRunning else {
            stopServer(preserveSessionStats: preserveSessionStats, reason: .stopRequest)
            return
        }
        guard explicitServerStopTask == nil else { return }
        let connection = generationConnection()
        explicitServerStopTask = Task { [weak self] in
            guard let self else { return }
            defer { explicitServerStopTask = nil }
            guard await generationStopPreflight(String(localized: "Stop Server")), self.generationConnection() == connection else { return }
            self.stopServer(preserveSessionStats: preserveSessionStats, reason: .stopRequest)
        }
    }

    private func stopServer(
        preserveSessionStats: Bool,
        reason: RequestedServerStopReason
    ) {
        cancelPendingServerRestart()
        modelLoadingProgress = nil
        if preserveSessionStats {
            preserveCurrentSessionStats()
        } else {
            modelSwitchInProgress = false
            modelSwitchTargetID = nil
            clearPreservedSessionStats()
        }

        do {
            appendLog("\nStopping mlx-vlm-server…\n")
            requestedServerStopReason = reason
            try server.stop()
        } catch NativError.notRunning {
            requestedServerStopReason = nil
            appendLog("\nmlx-vlm-server is not running.\n")
        } catch {
            requestedServerStopReason = nil
            appendLog("\nFailed to stop mlx-vlm-server: \(error)\n")
        }

        isRunning = server.isRunning
        if !isRunning {
            reservedServerPort = nil
            generationKeyAppliedAtServerStart = nil
            settingsAppliedAtServerStart = nil
            huggingFaceTokenAppliedAtServerStart = nil
        }
        stopMetricsPolling(clearSession: true)
        notifyMenuStateChanged()
    }

    func toggleServer() {
        if isRunning {
            stopServer()
        } else {
            startServer()
        }
    }

    func restartServer() {
        guard server.isRunning else {
            return
        }

        if let generationStopPreflight {
            guard explicitServerStopTask == nil else { return }
            let connection = generationConnection()
            explicitServerStopTask = Task { [weak self] in
                guard let self else { return }
                defer { explicitServerStopTask = nil }
                guard await generationStopPreflight(String(localized: "Restart Server")), self.generationConnection() == connection else { return }
                self.stopServer(preserveSessionStats: false, reason: .configurationRestart)
                guard !server.isRunning else { return }
                startServer()
            }
            return
        }
        stopServer(preserveSessionStats: false, reason: .configurationRestart)
        guard !server.isRunning else {
            appendLog("\nCould not stop the current server to apply the configuration change.\n")
            return
        }
        startServer()
    }

    func scheduleServerRestartForEndpointChange() {
        cancelPendingServerRestart()
        guard isRunning else {
            return
        }

        let scheduledSettings = settings.normalized()
        let endpointHasChanged = scheduledSettings.serverHost != activeServerHost
            || scheduledSettings.serverPort != settingsAppliedAtServerStart?.serverPort
        guard endpointHasChanged else {
            return
        }

        let restartID = UUID()
        pendingServerRestartID = restartID
        serverRestartCountdown = 3
        serverRestartTask = Task { [weak self] in
            guard let self else {
                return
            }
            defer {
                self.clearPendingServerRestart(id: restartID)
            }

            for secondsRemaining in stride(from: 3, through: 1, by: -1) {
                guard !Task.isCancelled, self.isRunning else {
                    return
                }
                self.serverRestartCountdown = secondsRemaining
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
            }

            let currentSettings = self.settings.normalized()
            guard currentSettings.serverHost == scheduledSettings.serverHost,
                  currentSettings.serverPort == scheduledSettings.serverPort
            else {
                return
            }

            let endpointStillNeedsRestart = currentSettings.serverHost != self.activeServerHost
                || currentSettings.serverPort != self.settingsAppliedAtServerStart?.serverPort
            guard endpointStillNeedsRestart else {
                return
            }

            self.clearPendingServerRestart(id: restartID)
            self.restartServer()
        }
    }

    private func cancelPendingServerRestart() {
        serverRestartTask?.cancel()
        serverRestartTask = nil
        pendingServerRestartID = nil
        serverRestartCountdown = nil
    }

    private func clearPendingServerRestart(id: UUID) {
        guard pendingServerRestartID == id else {
            return
        }
        serverRestartTask = nil
        pendingServerRestartID = nil
        serverRestartCountdown = nil
    }

    func switchLanguageModel(to modelID: String?) {
        switchPreloadedModel(to: modelID, for: .language)
    }

    @discardableResult
    func requestPreloadedModelSwitch(
        to localModel: LocalModel,
        for slot: ModelPreloadSlot,
        availableModels: [LocalModel],
        onSelectionAccepted: @escaping () -> Void = {}
    ) -> Bool {
        guard !modelSwitchInProgress, !inferenceActivityInProgress else {
            return false
        }

        if let warning = preloadMemoryWarning(
            for: localModel,
            slot: slot,
            availableModels: availableModels
        ) {
            pendingModelPreloadSwitch = PendingModelPreloadSwitch(
                modelID: localModel.repoID,
                slot: slot,
                onSelectionAccepted: onSelectionAccepted
            )
            modelPreloadMemoryWarning = warning
            return true
        }

        onSelectionAccepted()
        switchPreloadedModel(to: localModel.repoID, for: slot)
        return false
    }

    func confirmPendingModelPreloadSwitch() {
        guard !inferenceActivityInProgress else {
            return
        }
        guard let pendingModelPreloadSwitch else {
            modelPreloadMemoryWarning = nil
            return
        }

        self.pendingModelPreloadSwitch = nil
        modelPreloadMemoryWarning = nil
        pendingModelPreloadSwitch.onSelectionAccepted()
        switchPreloadedModel(
            to: pendingModelPreloadSwitch.modelID,
            for: pendingModelPreloadSwitch.slot
        )
    }

    func cancelPendingModelPreloadSwitch() {
        pendingModelPreloadSwitch = nil
        modelPreloadMemoryWarning = nil
    }

    func switchPreloadedModel(
        to modelID: String?,
        for slot: ModelPreloadSlot
    ) {
        guard !modelSwitchInProgress, !inferenceActivityInProgress else {
            return
        }
        clearModelLoadFailure()

        var nextSettings = settings
        nextSettings.setModelID(modelID, for: slot)
        nextSettings = nextSettings.normalized()
        let normalizedModelID = nextSettings.modelID(for: slot)
        let selectionIsAlreadyApplied = settings.normalized().modelID(for: slot)
            == normalizedModelID
            && server.isRunning
            && !settingsRequireRestart
            && !(slot == .language && normalizedModelID == nil && metrics?.server.loadedModel != nil)
        guard !selectionIsAlreadyApplied else {
            return
        }

        modelSwitchInProgress = true
        modelSwitchTargetID = normalizedModelID
        armModelSwitchWatchdog()
        notifyMenuStateChanged()

        Task { @MainActor [weak self] in
            guard let self else {
                return
            }

            if self.server.isRunning {
                if let preflight = self.generationStopPreflight, !(await preflight(String(localized: "Switch Model"))) {
                    self.modelSwitchInProgress = false; self.modelSwitchTargetID = nil
                    self.modelSwitchWatchdog?.cancel(); self.modelSwitchWatchdog = nil
                    self.notifyMenuStateChanged()
                    return
                }
                self.isStoppingForModelSwitch = true
                self.stopServer(preserveSessionStats: true, reason: .modelSwitch)
                await Task.yield()
                self.isStoppingForModelSwitch = false
            }

            guard !self.server.isRunning else {
                self.appendLog("\nCould not stop the current server to switch models.\n")
                self.modelSwitchInProgress = false
                self.modelSwitchTargetID = nil
                self.clearPreservedSessionStats()
                self.notifyMenuStateChanged()
                return
            }
            var updatedSettings = self.settings
            updatedSettings.setModelID(normalizedModelID, for: slot)
            self.settings = updatedSettings.normalized()
            self.startServer()
            if !self.server.isRunning {
                self.modelSwitchInProgress = false
                self.modelSwitchTargetID = nil
                self.clearPreservedSessionStats()
                self.notifyMenuStateChanged()
            }
        }
    }

    private func preloadMemoryWarning(
        for candidate: LocalModel,
        slot: ModelPreloadSlot,
        availableModels: [LocalModel]
    ) -> ModelPreloadMemoryWarning? {
        // Split across cluster nodes; the server checks the combined memory when it plans the split.
        if slot == .language && settings.normalized().clusterHostActive {
            return nil
        }
        let totalMemoryBytes = ProcessInfo.processInfo.physicalMemory
        guard let candidateEstimate = candidate.memoryEstimate(
            totalMemoryBytes: totalMemoryBytes
        ) else {
            return nil
        }

        let workingSetBytesByModelID = availableModels.reduce(
            into: [String: UInt64]()
        ) { estimates, localModel in
            guard let estimate = localModel.memoryEstimate(
                totalMemoryBytes: totalMemoryBytes
            ) else {
                return
            }
            estimates[localModel.repoID] = max(
                estimates[localModel.repoID] ?? 0,
                estimate.workingSetBytes
            )
        }
        var currentSelections = [ModelPreloadSlot: String]()
        let normalizedSettings = settings.normalized()
        for selectionSlot in ModelPreloadSlot.allCases {
            currentSelections[selectionSlot] = normalizedSettings.modelID(for: selectionSlot)
        }

        return ModelPreloadMemoryWarning.evaluate(
            candidateModelID: candidate.repoID,
            candidateSlot: slot,
            currentSelections: currentSelections,
            workingSetBytesByModelID: workingSetBytesByModelID,
            memoryBudgetBytes: candidateEstimate.memoryBudgetBytes,
            totalMemoryBytes: candidateEstimate.totalMemoryBytes
        )
    }

    func applicationWillTerminate() {
        stopObservingExternalModelCacheVolume()
        allTimeStatsLoadTask?.cancel()
        allTimeStatsLoadTask = nil
        stopMetricsPolling(clearSession: true)
        if server.isRunning {
            requestedServerStopReason = .appTermination
            try? server.stop(timeout: 2)
        }
        isRunning = false
        reservedServerPort = nil
        generationKeyAppliedAtServerStart = nil
        settingsAppliedAtServerStart = nil
        huggingFaceTokenAppliedAtServerStart = nil
    }

    func resetSettings() {
        settings.resetModelConfiguration()
    }

    func selectExternalModelCache(at selectedURL: URL) throws {
        let resolved = try ExternalModelCacheReference.resolve(selectedURL)
        if settings.externalModelCache?.volumeIdentifier == resolved.reference.volumeIdentifier,
           settings.expandedModelSearchPath == resolved.url.path {
            var refreshedSettings = settings
            refreshedSettings.useExternalModelCache(resolved)
            if refreshedSettings != settings {
                settings = refreshedSettings
            }
            externalModelCacheState = .available(
                path: resolved.url.path,
                availableCapacity: resolved.availableCapacity
            )
            return
        }

        try ensureModelCacheCanChange()
        var updatedSettings = settings
        updatedSettings.useExternalModelCache(resolved)
        try switchModelCache(
            to: updatedSettings,
            state: .available(
                path: resolved.url.path,
                availableCapacity: resolved.availableCapacity
            )
        )
    }

    func restoreDefaultModelCache() throws {
        guard settings.externalModelCache != nil else { return }
        try ensureModelCacheCanChange()
        var updatedSettings = settings
        updatedSettings.restoreDefaultModelCache(to: systemModelCachePath)
        try switchModelCache(to: updatedSettings, state: .systemDefault)
    }

    private func ensureModelCacheCanChange() throws {
        guard HuggingFaceDownloadManager.shared.activeCount == 0 else {
            throw ExternalModelCacheReference.SwitchError.downloadsInProgress
        }
        guard !modelSwitchInProgress else {
            throw ExternalModelCacheReference.SwitchError.modelSwitchInProgress
        }
    }

    private func switchModelCache(
        to updatedSettings: NativSettings,
        state: ExternalModelCacheReference.State
    ) throws {
        let shouldRestartServer = server.isRunning
        if shouldRestartServer {
            stopServer(preserveSessionStats: false, reason: .configurationRestart)
            guard !server.isRunning else {
                throw ExternalModelCacheReference.SwitchError.serverCouldNotStop
            }
        }

        cancelPendingModelPreloadSwitch()
        modelSwitchWatchdog?.cancel()
        modelSwitchWatchdog = nil
        modelSwitchInProgress = false
        modelSwitchTargetID = nil
        modelLoadingProgress = nil
        clearPreservedSessionStats()
        stopMetricsPolling(clearSession: true)
        clearModelLoadFailure()

        var settingsForNewCache = updatedSettings
        settingsForNewCache.clearModelSelections()
        settings = settingsForNewCache
        externalModelCacheState = state
        NotificationCenter.default.post(name: .localModelLibraryDidChange, object: nil)

        if shouldRestartServer {
            startServer()
        }
    }

    func refreshExternalModelCacheState() {
        guard let reference = settings.externalModelCache else {
            externalModelCacheState = .systemDefault
            return
        }

        do {
            let resolved = try reference.resolve(lastKnownPath: settings.expandedModelSearchPath)
            var updatedSettings = settings
            updatedSettings.useExternalModelCache(resolved)
            if updatedSettings != settings {
                settings = updatedSettings
            }
            externalModelCacheState = .available(
                path: resolved.url.path,
                availableCapacity: resolved.availableCapacity
            )
        } catch let error as ExternalModelCacheReference.ValidationError {
            externalModelCacheState = .unavailable(
                path: settings.expandedModelSearchPath,
                reason: error
            )
        } catch {
            externalModelCacheState = .unavailable(
                path: settings.expandedModelSearchPath,
                reason: .unavailable
            )
        }
    }

    private func prepareExternalModelCacheForUse() -> Bool {
        guard settings.externalModelCache != nil else { return true }
        refreshExternalModelCacheState()
        guard case .unavailable(_, let reason) = externalModelCacheState else {
            return true
        }
        appendLog("\nCan’t start mlx-vlm-server: \(reason.localizedDescription)\n")
        return false
    }

    private func observeExternalModelCacheVolume() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.willUnmountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didMountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ] {
            let observer = center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let notificationName = notification.name
                let volumeURL = notification.userInfo?[
                    NSWorkspace.volumeURLUserInfoKey
                ] as? URL
                Task { @MainActor [weak self] in
                    self?.handleExternalVolumeChange(
                        notificationName,
                        volumeURL: volumeURL
                    )
                }
            }
            workspaceObservers.append(observer)
        }
    }

    private func stopObservingExternalModelCacheVolume() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach(center.removeObserver)
        workspaceObservers.removeAll()
    }

    private func handleExternalVolumeChange(
        _ notificationName: Notification.Name,
        volumeURL: URL?
    ) {
        guard settings.externalModelCache != nil else { return }

        switch notificationName {
        case NSWorkspace.willUnmountNotification, NSWorkspace.didUnmountNotification:
            guard let volumeURL,
                  ExternalModelCacheReference.path(
                    settings.expandedModelSearchPath,
                    isOnVolumeAt: volumeURL
                  ) else {
                return
            }
            makeExternalModelCacheUnavailable()
        case NSWorkspace.didMountNotification, NSWorkspace.didRenameVolumeNotification:
            let previousState = externalModelCacheState
            let previousPath = settings.modelSearchPath
            refreshExternalModelCacheState()
            if externalModelCacheState != previousState
                || settings.modelSearchPath != previousPath {
                NotificationCenter.default.post(
                    name: .localModelLibraryDidChange,
                    object: nil
                )
            }
        default:
            break
        }
    }

    private func makeExternalModelCacheUnavailable() {
        guard let reference = settings.externalModelCache else { return }
        let unavailableState = ExternalModelCacheReference.State.unavailable(
            path: settings.expandedModelSearchPath,
            reason: .unavailable
        )
        guard externalModelCacheState != unavailableState else { return }

        HuggingFaceDownloadManager.shared.stopDownloads(
            forVolumeIdentifier: reference.volumeIdentifier,
            reason: .unavailable
        )
        if server.isRunning {
            stopServer(
                preserveSessionStats: false,
                reason: .externalStorageUnavailable
            )
        }
        externalModelCacheState = unavailableState
        NotificationCenter.default.post(name: .localModelLibraryDidChange, object: nil)
        notifyMenuStateChanged()
    }

    func clearLogs() {
        serverLogs.clear()
    }

    func reportModelLoadFailure(modelID: String?, error: Error) {
        reportModelLoadFailure(modelID: modelID, message: error.localizedDescription)
    }

    func reportModelLoadFailure(modelID: String?, message: String) {
        guard let message = NativServerErrorMessage.modelLoadFailure(in: message) else {
            return
        }
        setModelLoadFailure(modelID: modelID, message: message)
    }

    func clearModelLoadFailure(for modelID: String? = nil) {
        guard let currentFailure = modelLoadFailure else {
            return
        }
        if let modelID,
           let failedModelID = currentFailure.modelID,
           failedModelID != modelID {
            return
        }
        self.modelLoadFailure = nil
        notifyMenuStateChanged()
    }

    func refreshMetricsIfRunning(force: Bool = false) {
        let serverIsRunning = server.isRunning
        if isRunning != serverIsRunning {
            isRunning = serverIsRunning
        }
        guard serverIsRunning else {
            stopMetricsPolling(clearSession: true)
            notifyMenuStateChanged()
            return
        }
        guard metricsFetchTask == nil else {
            return
        }
        guard force || metricsAreStale else {
            return
        }

        let client = metricsClient
        let serverAPIKey = settingsAppliedAtServerStart?.serverAPIKey
        metricsFetchTask = Task { [weak self] in
            do {
                let fetchedMetrics = try await client.fetchMetrics(apiKey: serverAPIKey)
                await MainActor.run {
                    self?.handleMetricsFetchSuccess(fetchedMetrics)
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.metricsFetchTask = nil
                }
            } catch {
                await MainActor.run {
                    self?.handleMetricsFetchFailure(error)
                }
            }
        }
    }

    private func configureServerCallbacks(for runID: UUID) {
        server.onPrefillProgress = { [weak self] events in
            Task { @MainActor [weak self] in
                guard let self, self.serverRunID == runID, self.server.isRunning else { return }
                for event in events {
                    self.prefillProgress.apply(event)
                }
                self.schedulePrefillCompletionCleanup()
            }
        }
        server.onOutput = { [weak self] text in
            Task { @MainActor [weak self] in
                guard let self, self.serverRunID == runID else { return }
                self.handleServerOutput(text)
            }
        }
        server.onTermination = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, self.serverRunID == runID else { return }
                let stopReason = self.requestedServerStopReason
                self.requestedServerStopReason = nil
                guard !self.server.isRunning else {
                    return
                }
                let wasLoadingModel = self.modelSwitchInProgress
                    || self.metricsLoading
                    || self.modelLoadingProgress != nil
                if wasLoadingModel,
                   status != 0,
                   !self.isStoppingForModelSwitch,
                   let message = NativServerErrorMessage.modelLoadFailure(
                       in: self.currentServerOutput
                    ) {
                    self.setModelLoadFailure(
                        modelID: self.modelSwitchTargetID,
                        message: message
                    )
                }
                if let stopReason {
                    self.appendLog(
                        "\nmlx-vlm-server stopped after Amsi Nativ requested \(stopReason.rawValue) (status \(status))\n"
                    )
                } else if NativServerErrorMessage.isPortConflictFailure(in: self.currentServerOutput) {
                    let target = self.settingsAppliedAtServerStart ?? self.settings.normalized()
                    self.appendLog(
                        "\nmlx-vlm-server couldn't start: \(target.serverHost):\(target.serverPort) is already in use by another process. Stop that process or choose a different port in Settings, then start the server again.\n"
                    )
                } else {
                    self.appendLog(
                        "\nmlx-vlm-server stopped unexpectedly (status \(status); Amsi Nativ did not request a stop)\n"
                    )
                }
                self.isRunning = false
                self.reservedServerPort = nil
                self.generationKeyAppliedAtServerStart = nil
                self.settingsAppliedAtServerStart = nil
                self.huggingFaceTokenAppliedAtServerStart = nil
                self.stopMetricsPolling(clearSession: true)
                self.metricsLoading = false
                self.modelLoadingProgress = nil
                if !self.isStoppingForModelSwitch {
                    self.modelSwitchInProgress = false
                    self.modelSwitchTargetID = nil
                    self.clearPreservedSessionStats()
                }
                self.notifyMenuStateChanged()
            }
        }
    }

    private func schedulePrefillCompletionCleanup() {
        guard prefillCompletionTask == nil,
              prefillProgress.requests.contains(where: \.isComplete) else { return }
        prefillCompletionTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                return
            }
            guard let self else { return }
            self.prefillProgress.removeCompleted(before: Date().addingTimeInterval(-1))
            self.prefillCompletionTask = nil
            self.schedulePrefillCompletionCleanup()
        }
    }

    private func startMetricsPolling() {
        prefillCompletionTask?.cancel()
        prefillCompletionTask = nil
        prefillProgress.apply(.reset)
        lastMetricsError = nil
        metrics = nil
        metricsLoading = true
        sessionTokenActivity = []
        previousSessionPromptTokenCount = nil
        previousSessionGeneratedTokenCount = nil
        metricsStartupGraceUntil = Date().addingTimeInterval(20)

        if metricsTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else {
                        return
                    }
                    self.refreshMetricsIfRunning(force: self.metricsLoading)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            metricsTimer = timer
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            self?.refreshMetricsIfRunning(force: true)
        }
    }

    private func stopMetricsPolling(clearSession: Bool) {
        runtimeSettings.stop()
        prefillCompletionTask?.cancel()
        prefillCompletionTask = nil
        prefillProgress.apply(.reset)
        metricsFetchTask?.cancel()
        metricsFetchTask = nil
        metricsTimer?.invalidate()
        metricsTimer = nil
        lastMetricsError = nil
        lastMetricsFetchAt = nil
        metricsStartupGraceUntil = nil
        metricsLoading = false
        modelLoadingProgress = nil

        if clearSession {
            metrics = nil
            sessionTokenActivity = []
            previousSessionPromptTokenCount = nil
            previousSessionGeneratedTokenCount = nil
        }
    }

    private func handleMetricsFetchSuccess(_ fetchedMetrics: NativMetrics) {
        metricsFetchTask = nil
        lastMetricsFetchAt = Date()
        guard server.isRunning else {
            isRunning = false
            metrics = nil
            notifyMenuStateChanged()
            return
        }

        if !isRunning {
            isRunning = true
        }
        lastMetricsError = nil
        metricsStartupGraceUntil = nil
        metricsLoading = false
        modelLoadingProgress = nil
        runtimeSettings.serverBecameReady()
        recordSessionActivity(
            promptTokenCount: fetchedMetrics.summary.promptTokensTotal,
            generatedTokenCount: fetchedMetrics.summary.generatedTokensTotal
        )
        metrics = fetchedMetrics
        modelSwitchInProgress = false
        modelSwitchTargetID = nil
        clearPreservedSessionStats()
        refreshAllTimeStats(runtimePath: fetchedMetrics.server.analyticsDatabasePath)

        if menuIsOpen {
            notifyMenuStateChanged()
        }
    }

    private func handleMetricsFetchFailure(_ error: Error) {
        metricsFetchTask = nil
        lastMetricsError = isTransientStartupMetricsError(error) ? nil : error.localizedDescription

        if !menuIsOpen {
            notifyMenuStateChanged()
        }
    }

    private func isTransientStartupMetricsError(_ error: Error) -> Bool {
        guard let metricsStartupGraceUntil, Date() < metricsStartupGraceUntil else {
            return false
        }
        guard let urlError = error as? URLError else {
            return false
        }

        switch urlError.code {
        case .cannotConnectToHost, .networkConnectionLost, .timedOut:
            return true
        default:
            return false
        }
    }

    private func appendLog(_ text: String) {
        serverLogs.append(text)
    }

    private func handleServerOutput(_ text: String) {
        let prefix = "__NATIV_MODEL_LOAD_PROGRESS__:"
        var visibleLines: [Substring] = []

        for line in text.split(omittingEmptySubsequences: false, whereSeparator: \Character.isNewline) {
            guard let markerRange = line.range(of: prefix) else {
                visibleLines.append(line)
                continue
            }

            let rawValue = line[markerRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let value = Double(rawValue) {
                modelLoadingProgress = min(max(value, 0), 1)
                if menuIsOpen {
                    notifyMenuStateChanged()
                }
            }

            let leadingText = line[..<markerRange.lowerBound]
            if !leadingText.isEmpty {
                visibleLines.append(leadingText)
            }
        }

        let visibleText = visibleLines.joined(separator: "\n")
        if !visibleText.isEmpty {
            appendLog(visibleText)
            currentServerOutput.append(visibleText)
            if currentServerOutput.count > maxCurrentServerOutputCharacters {
                currentServerOutput.removeFirst(
                    currentServerOutput.count - maxCurrentServerOutputCharacters
                )
            }
        }
    }

    private func setModelLoadFailure(
        modelID: String?,
        message: String,
        title: String? = nil,
        logMessage: String? = nil
    ) {
        modelLoadFailure = ModelLoadFailure(
            modelID: modelID,
            message: message,
            title: title
        )
        appendLog("\n\(logMessage ?? message)\n")
        notifyMenuStateChanged()
    }

    private func recordSessionActivity(promptTokenCount: Int, generatedTokenCount: Int) {
        let promptDelta = tokenDelta(
            current: promptTokenCount,
            previous: previousSessionPromptTokenCount
        )
        let generatedDelta = tokenDelta(
            current: generatedTokenCount,
            previous: previousSessionGeneratedTokenCount
        )

        sessionTokenActivity.append(SessionTokenActivitySample(
            recordedAt: Date(),
            promptTokens: promptDelta,
            generatedTokens: generatedDelta
        ))
        if sessionTokenActivity.count > maxSessionActivitySamples {
            sessionTokenActivity.removeFirst(sessionTokenActivity.count - maxSessionActivitySamples)
        }
        previousSessionPromptTokenCount = promptTokenCount
        previousSessionGeneratedTokenCount = generatedTokenCount
    }

    private func tokenDelta(current: Int, previous: Int?) -> Int {
        guard let previous, current >= previous else {
            return 0
        }
        return current - previous
    }

    private func preserveCurrentSessionStats() {
        if let metrics {
            preservedSessionMetrics = metrics
            preservedSessionTokenActivity = sessionTokenActivity
        }
    }

    private func clearPreservedSessionStats() {
        preservedSessionMetrics = nil
        preservedSessionTokenActivity = []
    }

    private func refreshAllTimeStats(runtimePath: String? = nil) {
        let databaseURL = currentAnalyticsDatabaseURL(runtimePath: runtimePath)
        allTimeStatsLoadTask?.cancel()
        allTimeStatsLoadTask = Task { [weak self] in
            let loadedStats = await Task.detached(priority: .utility) {
                NativAllTimeStats.load(from: databaseURL)
            }.value
            guard !Task.isCancelled, let self else { return }

            allTimeStats = loadedStats
            allTimeStatsLoadTask = nil
            if menuIsOpen {
                notifyMenuStateChanged()
            }
        }
    }

    private func currentAnalyticsDatabaseURL(runtimePath: String? = nil) -> URL {
        if let runtimePath = runtimePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runtimePath.isEmpty {
            return URL(fileURLWithPath: runtimePath).standardizedFileURL
        }
        return NativAnalyticsStore.defaultDatabaseURL()
    }

    private func notifyMenuStateChanged() {
        onMenuStateChanged?()
    }

    /// Unlocks the model controls if a switch never reports back.
    ///
    /// `modelSwitchInProgress` normally clears once metrics confirm the newly
    /// started server. When that server comes up but never serves metrics, the
    /// flag used to stay set forever, disabling the model picker and the
    /// start/stop buttons with no way to recover short of relaunching.
    ///
    /// Each switch replaces the previous watchdog, so only the newest one can
    /// fire. Comparing the target alone is not enough: switching away from a
    /// model and back again would otherwise let the first watchdog time out the
    /// second switch early.
    private func armModelSwitchWatchdog(
        timeout: TimeInterval = NativModel.modelSwitchTimeout
    ) {
        modelSwitchWatchdog?.cancel()
        let targetID = modelSwitchTargetID
        modelSwitchWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            // `try?` swallows the cancellation error, so check explicitly rather
            // than acting on a watchdog that has already been replaced.
            guard !Task.isCancelled,
                  let self,
                  self.modelSwitchInProgress,
                  self.modelSwitchTargetID == targetID
            else {
                return
            }
            self.appendLog(
                "\nModel switch did not confirm within \(Int(timeout))s; "
                    + "unlocking model controls.\n"
            )
            self.modelSwitchInProgress = false
            self.modelSwitchTargetID = nil
            self.clearPreservedSessionStats()
            self.notifyMenuStateChanged()
        }
    }
}
