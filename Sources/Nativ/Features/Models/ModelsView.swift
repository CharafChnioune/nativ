import AppKit
import Combine
import SwiftUI

/// Filters the app-wide model publisher down to values that can actually
/// change the Models page. In particular, the one-second server metrics poll
/// must not invalidate the full Discover list just because uptime changed.
@MainActor
private final class ModelsNativState: ObservableObject {
    private struct Snapshot: Equatable {
        var settings: NativSettings
        var isRunning: Bool
        var isUnloadingIdleModels: Bool
        var inferenceActivityInProgress: Bool
        var modelLoadFailure: ModelLoadFailure?
        var systemHuggingFaceCredential: HuggingFaceCredential?
        var loadedModelID: String?
        var externalModelCacheState: ExternalModelCacheReference.State
    }

    @Published private var snapshot: Snapshot
    private let model: NativModel

    init(model: NativModel) {
        self.model = model
        snapshot = Snapshot(
            settings: model.settings,
            isRunning: model.isRunning,
            isUnloadingIdleModels: model.isUnloadingIdleModels,
            inferenceActivityInProgress: model.inferenceActivityInProgress,
            modelLoadFailure: model.modelLoadFailure,
            systemHuggingFaceCredential: model.systemHuggingFaceCredential,
            loadedModelID: model.metrics?.server.loadedModel,
            externalModelCacheState: model.externalModelCacheState
        )

        observeModel()
    }

    private func observeModel() {
        withObservationTracking { [weak self] in
            self?.captureModelSnapshot()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeModel() }
        }
    }

    private func captureModelSnapshot() {
        update {
            $0.settings = model.settings
            $0.isRunning = model.isRunning
            $0.isUnloadingIdleModels = model.isUnloadingIdleModels
            $0.inferenceActivityInProgress = model.inferenceActivityInProgress
            $0.modelLoadFailure = model.modelLoadFailure
            $0.systemHuggingFaceCredential = model.systemHuggingFaceCredential
            $0.loadedModelID = model.metrics?.server.loadedModel
            $0.externalModelCacheState = model.externalModelCacheState
        }
    }

    private func update(_ mutate: (inout Snapshot) -> Void) {
        var next = snapshot
        mutate(&next)
        guard next != snapshot else { return }
        snapshot = next
    }

    var settings: NativSettings { snapshot.settings }
    var isRunning: Bool { snapshot.isRunning }
    var isUnloadingIdleModels: Bool { snapshot.isUnloadingIdleModels }
    var inferenceActivityInProgress: Bool { snapshot.inferenceActivityInProgress }
    var modelLoadFailure: ModelLoadFailure? { snapshot.modelLoadFailure }
    var systemHuggingFaceCredential: HuggingFaceCredential? {
        snapshot.systemHuggingFaceCredential
    }
    var loadedModelID: String? { snapshot.loadedModelID }
    var externalModelCacheState: ExternalModelCacheReference.State {
        snapshot.externalModelCacheState
    }

    var effectiveHuggingFaceToken: String? {
        HuggingFaceAuthentication.effectiveToken(
            customToken: settings.huggingFaceToken,
            environmentToken: systemHuggingFaceCredential?.token
        )
    }
}

/// Stops unrelated `NativModel` publications in the parent control panel from
/// walking the Models subtree. Relevant model changes arrive through
/// `ModelsNativState` instead.
struct ModelsViewHost: View, @MainActor Equatable {
    let page: ModelsPageState
    let model: NativModel
    @Binding var showsConfiguration: Bool
    var titleLeadingInset: CGFloat = 0
    var speechModelDiscoveryRequest = 0
    var imageModelDiscoveryRequest = 0
    var imageModelDiscoveryCapability: LocalModelCapability = .imageGeneration
    var modelDiscoveryRequest = 0
    var modelDiscoveryRepositoryID: String?
    var drafterModelDiscoveryRequest = 0
    var drafterModelDiscoveryTargetID: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.page === rhs.page
            && lhs.model === rhs.model
            && lhs.showsConfiguration == rhs.showsConfiguration
            && lhs.titleLeadingInset == rhs.titleLeadingInset
            && lhs.speechModelDiscoveryRequest == rhs.speechModelDiscoveryRequest
            && lhs.imageModelDiscoveryRequest == rhs.imageModelDiscoveryRequest
            && lhs.imageModelDiscoveryCapability == rhs.imageModelDiscoveryCapability
            && lhs.modelDiscoveryRequest == rhs.modelDiscoveryRequest
            && lhs.modelDiscoveryRepositoryID == rhs.modelDiscoveryRepositoryID
            && lhs.drafterModelDiscoveryRequest == rhs.drafterModelDiscoveryRequest
            && lhs.drafterModelDiscoveryTargetID == rhs.drafterModelDiscoveryTargetID
    }

    var body: some View {
        ModelsView(
            model: model,
            page: page,
            showsConfiguration: $showsConfiguration,
            titleLeadingInset: titleLeadingInset,
            speechModelDiscoveryRequest: speechModelDiscoveryRequest,
            imageModelDiscoveryRequest: imageModelDiscoveryRequest,
            imageModelDiscoveryCapability: imageModelDiscoveryCapability,
            modelDiscoveryRequest: modelDiscoveryRequest,
            modelDiscoveryRepositoryID: modelDiscoveryRepositoryID,
            drafterModelDiscoveryRequest: drafterModelDiscoveryRequest,
            drafterModelDiscoveryTargetID: drafterModelDiscoveryTargetID
        )
    }
}

struct ModelsView: View {
    let model: NativModel
    @Binding var showsConfiguration: Bool
    var titleLeadingInset: CGFloat = 0
    var speechModelDiscoveryRequest = 0
    var imageModelDiscoveryRequest = 0
    var imageModelDiscoveryCapability: LocalModelCapability = .imageGeneration
    var modelDiscoveryRequest = 0
    var modelDiscoveryRepositoryID: String?
    var drafterModelDiscoveryRequest = 0
    var drafterModelDiscoveryTargetID: String?
    @StateObject private var modelState: ModelsNativState
    @Bindable private var page: ModelsPageState
    @ObservedObject private var localLibrary: LocalModelLibrary
    @ObservedObject private var hubLibrary: HuggingFaceModelLibrary
    @ObservedObject private var readmeStore: HuggingFaceModelReadmeStore
    @ObservedObject private var recommendations = ModelRecommendationStore.shared
    // Keep download progress observation in the banner and individual rows.
    // Observing the manager here invalidates the entire Models view for every
    // progress tick, which makes Discover scroll janky during downloads.
    private var downloadManager: HuggingFaceDownloadManager { .shared }
    @State private var installedModelSelection = NativBulkSelection<String>()
    @State private var pendingInstalledModelDeletion: [LocalModel] = []
    @State private var isConfirmingInstalledModelDeletion = false
    @State private var activeDownloadIDs = Set<String>()
    @State private var recentlyCompletedModelIDs = Set<String>()
    @State private var modelCacheErrorMessage = ""
    @State private var showsModelCacheError = false
    @State private var splitChoice: DiscoverSplitChoice?

    init(
        model: NativModel,
        page: ModelsPageState,
        showsConfiguration: Binding<Bool>,
        titleLeadingInset: CGFloat = 0,
        speechModelDiscoveryRequest: Int = 0,
        imageModelDiscoveryRequest: Int = 0,
        imageModelDiscoveryCapability: LocalModelCapability = .imageGeneration,
        modelDiscoveryRequest: Int = 0,
        modelDiscoveryRepositoryID: String? = nil,
        drafterModelDiscoveryRequest: Int = 0,
        drafterModelDiscoveryTargetID: String? = nil
    ) {
        self.model = model
        self.page = page
        localLibrary = page.localLibrary
        hubLibrary = page.hubLibrary
        readmeStore = page.readmeStore
        _showsConfiguration = showsConfiguration
        self.titleLeadingInset = titleLeadingInset
        self.speechModelDiscoveryRequest = speechModelDiscoveryRequest
        self.imageModelDiscoveryRequest = imageModelDiscoveryRequest
        self.imageModelDiscoveryCapability = imageModelDiscoveryCapability
        self.modelDiscoveryRequest = modelDiscoveryRequest
        self.modelDiscoveryRepositoryID = modelDiscoveryRepositoryID
        self.drafterModelDiscoveryRequest = drafterModelDiscoveryRequest
        self.drafterModelDiscoveryTargetID = drafterModelDiscoveryTargetID
        _modelState = StateObject(wrappedValue: ModelsNativState(model: model))
    }

    var body: some View {
        ModelConfigurationLayoutContent(
            settings: settingsBinding,
            settingsRequireRestart: model.settingsRequireRestart,
            runtimeSettings: model.runtimeSettings,
            isConfigurationVisible: $showsConfiguration,
            onReset: model.resetSettings
        ) {
            VStack(spacing: 0) {
                pageHeader
                activeDownloadBanner
                modelLoadFailureBanner
                externalModelCacheBanner
                runtimeConfigurationBanner

                modelsPage
            }
        }
        .alert(
            pendingInstalledModelDeletion.count == 1 ? "Delete 1 model?" : "Delete \(pendingInstalledModelDeletion.count) models?",
            isPresented: $isConfirmingInstalledModelDeletion
        ) {
            Button(
                pendingInstalledModelDeletion.count == 1 ? "Delete Model" : "Delete Models",
                role: .destructive
            ) {
                deleteInstalledModels(pendingInstalledModelDeletion)
                pendingInstalledModelDeletion = []
            }
            .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {
                pendingInstalledModelDeletion = []
            }
        } message: {
            Text("The selected models will be permanently removed from the local Hugging Face cache.")
        }
        .background(Color.nativMainContentBackground)
        .task(id: modelScanPath) {
            rescanLocalModels()
        }
        .onReceive(NotificationCenter.default.publisher(for: .localModelLibraryDidChange)) { _ in
            model.refreshExternalModelCacheState()
            rescanLocalModels()
        }
        .onReceive(downloadManager.rowUpdates) { updatedModelID in
            guard updatedModelID == nil else { return }
            synchronizeActiveDownloads()
        }
        .onReceive(downloadManager.completedDownloads) { modelID in
            recentlyCompletedModelIDs.insert(modelID)
        }
        .onAppear {
            synchronizeActiveDownloads()
            model.refreshExternalModelCacheState()
            openSpeechModelDiscoveryIfRequested()
            openImageModelDiscoveryIfRequested()
            openModelDiscoveryIfRequested()
            openDrafterModelDiscoveryIfRequested()
        }
        .onChange(of: speechModelDiscoveryRequest) { _, _ in
            openSpeechModelDiscoveryIfRequested()
        }
        .onChange(of: imageModelDiscoveryRequest) { _, _ in
            openImageModelDiscoveryIfRequested()
        }
        .onChange(of: modelDiscoveryRequest) { _, _ in
            openModelDiscoveryIfRequested()
        }
        .onChange(of: drafterModelDiscoveryRequest) { _, _ in
            openDrafterModelDiscoveryIfRequested()
        }
        .onChange(of: page.section) { _, newSection in
            if newSection == .installed { page.linkedDetailsID = nil }
            if newSection != .installed {
                installedModelSelection.finish()
                pendingInstalledModelDeletion = []
                isConfirmingInstalledModelDeletion = false
                clearRecentlyCompletedModels()
            }

            // Let the segmented control commit before replacing the toolbar
            // and active rows. This queues one main-loop turn with no fixed
            // delay and keeps only one section's content mounted at a time.
            DispatchQueue.main.async {
                guard page.section == newSection else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    page.renderedSection = newSection
                    if page.linkedDetailsID == nil { selectFirstReadme(in: newSection) }
                }
            }
        }
        .onChange(of: localLibrary.models.map(\.repoID)) { _, _ in
            selectFirstVisibleReadmeIfNeeded(in: .installed)
        }
        .onChange(of: filteredHubModels.map(\.id)) { _, _ in
            if let linked = page.linkedDetailsID,
               let match = filteredHubModels.first(where: { $0.id.caseInsensitiveCompare(linked) == .orderedSame }) {
                showReadme(repoID: match.id, provider: match.provider, localSnapshotURL: nil)
                page.linkedDetailsID = nil
                return
            }
            selectFirstVisibleReadmeIfNeeded(in: .discover)
        }
        .onChange(of: page.searchQuery) { _, query in
            if query != page.linkedDetailsID { page.linkedDetailsID = nil }
        }
        .task(id: hubSearchTaskID) {
            guard page.renderedSection == .discover else { return }
            let searchTaskID = hubSearchTaskID
            guard searchTaskID != page.lastStartedHubSearchTaskID else { return }
            page.lastStartedHubSearchTaskID = searchTaskID
            searchHub()
        }
        .task(id: discoverFitQuery) {
            guard let input = discoverFitQuery else {
                page.fitChecks.reset()
                return
            }
            await runFitChecks(input)
        }
        .task(id: page.readmeSelection?.repoID) {
            guard let selection = page.readmeSelection else {
                readmeStore.clearSelection()
                return
            }
            await readmeStore.load(
                repoID: selection.repoID,
                localSnapshotURL: selection.localSnapshotURL,
                token: modelState.effectiveHuggingFaceToken
            )
        }
        .onDisappear {
            page.fitChecks.reset()
            clearRecentlyCompletedModels()
            localLibrary.cancel()
        }
        .alert("Couldn’t Change Model Storage", isPresented: $showsModelCacheError) {
        } message: {
            Text(modelCacheErrorMessage)
        }
    }

    private func openSpeechModelDiscoveryIfRequested() {
        guard speechModelDiscoveryRequest > page.handledSpeechModelDiscoveryRequest else {
            return
        }
        page.handledSpeechModelDiscoveryRequest = speechModelDiscoveryRequest
        page.fitFilter = .all
        page.quantizationBits = nil
        page.section = .discover
        page.typeFilter = .speech
        page.searchQuery = ""
        page.hubCapabilityFilters = [.speechToText]
        page.hubAccessFilter = .all
    }

    private func openImageModelDiscoveryIfRequested() {
        guard imageModelDiscoveryRequest > page.handledImageModelDiscoveryRequest else {
            return
        }
        page.handledImageModelDiscoveryRequest = imageModelDiscoveryRequest
        page.fitFilter = .all
        page.quantizationBits = nil
        page.section = .discover
        page.typeFilter = .image
        page.searchQuery = ""
        page.hubSort = .downloads
        page.hubSortDirection = .descending
        page.hubCapabilityFilters = [imageModelDiscoveryCapability]
        page.hubAccessFilter = .all
    }

    private func openModelDiscoveryIfRequested() {
        guard modelDiscoveryRequest > page.handledModelDiscoveryRequest,
            let modelDiscoveryRepositoryID
        else {
            return
        }
        page.handledModelDiscoveryRequest = modelDiscoveryRequest
        page.section = .discover
        page.typeFilter = .all
        page.linkedDetailsID = modelDiscoveryRepositoryID
        page.readmeSelection = nil
        page.fitFilter = .all
        page.quantizationBits = nil
        page.searchQuery = modelDiscoveryRepositoryID
        page.hubCapabilityFilters = []
        page.hubAccessFilter = .all
    }

    private func openDrafterModelDiscoveryIfRequested() {
        guard drafterModelDiscoveryRequest > page.handledDrafterModelDiscoveryRequest,
              let drafterModelDiscoveryTargetID
        else {
            return
        }
        page.handledDrafterModelDiscoveryRequest = drafterModelDiscoveryRequest
        page.fitFilter = .all
        page.quantizationBits = nil
        page.section = .discover
        page.typeFilter = .all
        page.searchQuery = DrafterModelCompatibility.discoveryQuery(
            for: drafterModelDiscoveryTargetID
        )
        page.hubSort = .downloads
        page.hubSortDirection = .descending
        page.hubCapabilityFilters = [.drafter]
        page.hubAccessFilter = .all
    }

    @ViewBuilder
    private var runtimeConfigurationBanner: some View {
        if let error = ModelPrimaryTaskResolver.runtimeConfigurationError {
            ModelsNotice(
                title: String(localized: "Model runtime needs repair"),
                message: error,
                systemImage: "exclamationmark.triangle.fill",
                color: .orange
            )
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            Divider()
        }
    }

    @ViewBuilder
    private var modelLoadFailureBanner: some View {
        if let failure = modelState.modelLoadFailure {
            ModelsNotice(
                title: failure.title,
                message: failure.message,
                systemImage: "exclamationmark.triangle.fill",
                color: .orange,
                onDismiss: { model.clearModelLoadFailure() }
            )
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            Divider()
        }
    }

    @ViewBuilder
    private var activeDownloadBanner: some View {
        ActiveDownloadBannerView()
    }

    @ViewBuilder
    private var externalModelCacheBanner: some View {
        if case .unavailable(_, let reason) = modelState.externalModelCacheState {
            ModelsNotice(
                title: String(localized: "External model storage is unavailable"),
                message: reason.localizedDescription,
                systemImage: "externaldrive.badge.exclamationmark",
                color: .orange
            )
            .padding(.horizontal, 22)
            .padding(.vertical, 10)
            Divider()
        }
    }

    private var pageHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            pageTitle
            Spacer(minLength: 12)
            sectionPicker
        }
        .padding(.horizontal, 22)
        .padding(.leading, titleLeadingInset)
        .controlPanelDetailHeaderTopPadding()
        .padding(.bottom, 16)
    }

    private var modelsPage: some View {
        VStack(spacing: 0) {
            sectionToolbar
                .padding(.horizontal, 22)
                .padding(.vertical, 14)

            sectionResults
        }
    }

    @ViewBuilder
    private var sectionResults: some View {
        // Keep the results hierarchy mounted when details open. Replacing the
        // whole scroller here made a card click wait for the visible rows to
        // be rebuilt before SwiftUI could present the README loading state.
        VStack(spacing: 0) {
            if page.renderedSection == .installed {
                installedResultsHeader
                    .modelsListRow(top: 0)
            }

            GeometryReader { geometry in
                HStack(spacing: 0) {
                    sectionScroller(showsResultsHeader: false)

                    if let selection = page.readmeSelection, page.section == page.renderedSection {
                        Divider()
                        ModelReadmePanel(
                            selection: selection,
                            store: readmeStore,
                            onClose: { page.linkedDetailsID = nil; page.readmeSelection = nil }
                        )
                        .frame(width: geometry.size.width * 0.4)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
            }
        }
    }

    private var sectionToolbar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                DebouncedModelsSearchField(
                    prompt: page.renderedSection == .installed
                        ? String(localized: "Search installed models") : String(localized: "Search models on Hugging Face Hub"),
                    text: $page.searchQuery,
                    identity: page.renderedSection,
                    debounceMilliseconds: page.renderedSection == .installed ? 100 : 350
                )
                .frame(height: 32)

                if page.renderedSection == .discover, hubLibrary.isSearching {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 28)
                }
            }

            switch page.renderedSection {
            case .installed:
                installedFilterBar
                    .onChange(of: eligibleVisibleModelIDs) { _, visibleIDs in
                        installedModelSelection.retain(visibleIDs)
                    }
                if installedModelSelection.isActive {
                    installedSelectionBar(for: filteredLocalModels)
                }
            case .discover:
                discoverFilterBar
                discoverFitBar
            }
        }
    }

    @ViewBuilder
    private func sectionScroller(showsResultsHeader: Bool) -> some View {
        if page.section != page.renderedSection {
            ScrollView {
                Text("Opening \(page.section.rawValue.uiLocalized)…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
                    .modelsListRow(top: 0)
            }
        } else {
            switch page.renderedSection {
            case .installed:
                ScrollView {
                    LazyVStack(spacing: 0) {
                        installedRows(showsResultsHeader: showsResultsHeader)

                        Color.clear
                            .frame(height: 12)
                            .modelsListRow(top: 0, bottom: 0)
                    }
                    .scrollTargetLayout()
                }
                .scrollPosition(id: $page.installedScrollID, anchor: .top)
            case .discover:
                discoverScroller()
                    .alert(item: $splitChoice) { choice in
                        Alert(
                            title: Text("Use distributed chat?"),
                            message: Text(verbatim: choice.message),
                            primaryButton: .default(Text("Allow and use distributed chat")) {
                                let network = AmsiNetwork.shared
                                guard network.enabled, network.listening,
                                      filteredHubModels.contains(where: {
                                          $0.id == choice.id && $0.revision == choice.revision
                                      }), page.fitFilter == .split else { return }
                                network.allow(repo: choice.id, revision: choice.revision, on: model)
                                network.select("split", on: model)
                            },
                            secondaryButton: .cancel()
                        )
                    }
                    .task { await recommendations.refreshIfNeeded(token: modelState.effectiveHuggingFaceToken) }
            }
        }
    }

    @ViewBuilder
    private func installedRows(showsResultsHeader: Bool) -> some View {
        let visibleModels = filteredLocalModels.filter {
            !activeDownloadIDs.contains($0.repoID)
        }
        let normalizedSettings = modelState.settings.normalized()
        let pinnedIDs = Set(normalizedSettings.pinnedModelIDs)
            .intersection(visibleModels.lazy.map(\.repoID))

        if !activeDownloadIDs.isEmpty {
            InstalledActiveDownloadRows(
                token: modelState.effectiveHuggingFaceToken,
                hubModels: hubLibrary.models,
                onShowReadme: { repoID, provider in
                    showReadme(
                        repoID: repoID,
                        provider: provider,
                        localSnapshotURL: nil
                    )
                }
            )
        }

        if !installedFilterIsActive {
            ForEach(localLibrary.incompleteDownloads.filter { !activeDownloadIDs.contains($0.repoID) }) { download in
                let provider = LocalModelProviderResolver.resolve(
                    repoID: download.repoID,
                    modelType: nil,
                    architectures: []
                )
                IncompleteDownloadRow(
                    download: download,
                    provider: provider,
                    failure: downloadManager.errorByModelID[download.repoID],
                    isReadmeSelected: page.readmeSelection?.repoID == download.repoID,
                    isDeleting: localLibrary.deletingModelIDs.contains(download.repoID),
                    canDelete: canDeleteModel(download.repoID),
                    onShowReadme: {
                        showReadme(repoID: download.repoID, provider: provider, localSnapshotURL: nil)
                    },
                    onResume: {
                        downloadManager.download(
                            repoID: download.repoID,
                            sizeBytes: nil,
                            cachePath: modelState.settings.modelSearchPath,
                            volumeIdentifier: modelState.settings.externalModelCache?.volumeIdentifier,
                            token: modelState.effectiveHuggingFaceToken
                        ) {}
                        synchronizeActiveDownloads()
                    },
                    onDelete: { deleteModel(download.repoID) }
                )
                .modelsListRow()
            }
        }

        if let error = localLibrary.error {
            ModelsNotice(
                title: String(localized: "Couldn’t read the model cache"),
                message: error.uiLocalized,
                systemImage: "exclamationmark.triangle.fill",
                color: .orange
            )
            .modelsListRow()
        }

        if localLibrary.isScanning
            && localLibrary.models.isEmpty
            && activeDownloadIDs.isEmpty
        {
            ModelsLoadingState(title: "Scanning your Hugging Face cache…")
                .modelsListRow()
        } else if visibleModels.isEmpty && activeDownloadIDs.isEmpty {
            ModelsEmptyState(
                systemImage: installedFilterIsActive
                    ? "line.3.horizontal.decrease.circle" : "shippingbox",
                title: installedFilterIsActive
                    ? "No models match your filter" : "No MLX models installed",
                message: installedFilterIsActive
                    ? "Try a different search or model type."
                    : "Discover an MLX model on Hugging Face Hub and download it to this cache.",
                actionTitle: installedFilterIsActive ? nil : "Open Models",
                action: { page.section = .discover }
            )
            .modelsListRow()
        } else {
            if showsResultsHeader {
                installedResultsHeader
                    .modelsListRow(top: 0)
            }

            ForEach(Array(visibleModels.enumerated()), id: \.element.id) { index, localModel in
                if shouldShowPinnedHeading(at: index, in: visibleModels, pinnedIDs: pinnedIDs) {
                    ModelsPinnedSectionHeader(title: "Pinned", systemImage: "pin.fill")
                        .modelsListRow(top: 8, bottom: 2)
                }
                if shouldShowOtherModelsHeading(at: index, in: visibleModels, pinnedIDs: pinnedIDs) {
                    ModelsPinnedSectionHeader(title: "All models", systemImage: "square.stack.3d.up")
                        .modelsListRow(top: 12, bottom: 2)
                }
                let preloadSlots = preloadSlots(for: localModel)
                let selectedSlots = Set(
                    ModelPreloadSlot.allCases.filter {
                        normalizedSettings.modelID(for: $0) == localModel.repoID
                    }
                )
                InstalledModelRow(
                    localModel: localModel,
                    runtimeConfigurationError: ModelPrimaryTaskResolver.runtimeConfigurationError,
                    preloadSlots: preloadSlots,
                    selectedPreloadSlots: selectedSlots,
                    preferredPreloadSlot: preferredPreloadSlot(
                        among: preloadSlots
                    ),
                    isSelectionDisabled: modelState.isUnloadingIdleModels
                        || modelState.inferenceActivityInProgress,
                    isResident: localModel.represents(modelState.loadedModelID),
                    isReadmeSelected: page.readmeSelection?.repoID == localModel.repoID,
                    isNew: recentlyCompletedModelIDs.contains(localModel.repoID),
                    isDeleting: localLibrary.deletingModelIDs.contains(
                        localModel.repoID),
                    canDelete: localModel.isDeletable && !modelState.isUnloadingIdleModels
                        && !isModelInUse(localModel.repoID),
                    isSelecting: installedModelSelection.isActive,
                    isSelectedForDeletion: installedModelSelection.contains(localModel.repoID),
                    isPinned: pinnedIDs.contains(localModel.repoID),
                    onSetPreload: { slot, isEnabled in
                        model.selectModel(isEnabled ? localModel.repoID : nil, for: slot)
                    },
                    onShowReadme: {
                        showReadme(
                            repoID: localModel.repoID,
                            provider: localModel.provider,
                            localSnapshotURL: localModel.snapshotURL
                        )
                    },
                    onToggleSelection: { toggleInstalledModelSelection(localModel) },
                    onTogglePin: { togglePin(for: localModel.repoID) },
                    onDelete: { deleteInstalledModel(localModel) }
                )
                .equatable()
                .modelsListRow()
                .id(localModel.repoID)
            }
        }
    }

    private var installedResultsHeader: some View {
        let visibleModelIDs = Set(filteredLocalModels.map(\.repoID))
        let visibleCount = visibleModelIDs.union(activeDownloadIDs).count
        return HStack {
            Text(visibleCount == 1 ? "1 model" : "\(visibleCount) models")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Spacer()
            if localLibrary.isScanning {
                ProgressView().controlSize(.small)
            }
        }
    }

    private var installedFilterBar: some View {
        HStack(spacing: 10) {
            typeFilterPicker
            sourcesMenu
            Spacer(minLength: 0)
            refreshButton
            installedBulkSelectionButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var installedBulkSelectionButton: some View {
        Button {
            if !installedModelSelection.isActive {
                page.readmeSelection = nil
            }
            installedModelSelection.toggleMode()
        } label: {
            if installedModelSelection.isActive {
                Label("Done", systemImage: "checkmark")
            } else {
                Text("Select")
            }
        }
        .buttonStyle(.bordered)
        .disabled(
            !installedModelSelection.isActive
                && !localLibrary.models.contains(where: canSelectForDeletion)
        )
        .help(
            installedModelSelection.isActive
                ? "Finish selecting installed models"
                : "Select multiple installed models"
        )
    }

    private func installedSelectionBar(for visibleModels: [LocalModel]) -> some View {
        let eligibleVisibleModels = visibleModels.filter(canSelectForDeletion)
        let eligibleIDs = Set(eligibleVisibleModels.map(\.repoID))
        let selectedModels = selectedInstalledModels

        return NativBulkSelectionToolbar(
            selectedCount: selectedModels.count,
            allSelected: installedModelSelection.includesAll(eligibleIDs),
            isSelectAllEnabled: !eligibleVisibleModels.isEmpty,
            onToggleAll: {
                installedModelSelection.toggleAll(eligibleIDs)
            },
            onDelete: {
                pendingInstalledModelDeletion = selectedModels
                isConfirmingInstalledModelDeletion = true
            }
        )
    }

    private var refreshButton: some View {
        Button {
            clearRecentlyCompletedModels()
            rescanLocalModels()
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
        }
        .buttonStyle(.bordered)
        .disabled(localLibrary.isScanning)
        .help("Refresh installed models")
        .accessibilityLabel("Refresh installed models")
    }

    private func searchHub() {
        hubLibrary.search(
            query: page.searchQuery,
            sort: page.hubSort,
            direction: page.hubSortDirection,
            capabilities: page.hubCapabilityFilters,
            predicate: hubVisibilityPredicate,
            token: modelState.effectiveHuggingFaceToken,
            distributedOnly: page.fitFilter == .split
        )
    }

    @ViewBuilder
    private func discoverScroller() -> some View {
        if let error = hubLibrary.error {
            ScrollView {
                recommendedBlock(installedIDs: installedModelIDs)
                ModelsNotice(
                    title: String(localized: "Hugging Face Hub is unavailable"),
                    message: error,
                    systemImage: "wifi.exclamationmark",
                    color: .orange,
                    onRetry: searchHub
                )
                .modelsListRow()
            }
        } else if hubLibrary.isSearching && hubLibrary.models.isEmpty {
            ScrollView {
                recommendedBlock(installedIDs: installedModelIDs)
                ModelsLoadingState(
                    title: page.searchQuery.isEmpty
                        ? "Finding popular MLX models…" : "Searching Hugging Face Hub…")
                    .modelsListRow()
            }
        } else if hubLibrary.models.isEmpty {
            ScrollView {
                recommendedBlock(installedIDs: installedModelIDs)
                if page.hubCapabilityFilters.isEmpty && page.hubAccessFilter == .all &&
                    page.quantizationBits == nil && page.fitFilter == .all {
                    ModelsEmptyState(
                        systemImage: "magnifyingglass",
                        title: "No MLX models found",
                        message: "Try a model family, provider, or repository name.",
                        actionTitle: nil,
                        action: {}
                    )
                    .modelsListRow()
                } else if page.fitFilter != .all {
                    noConfirmedMatches
                } else {
                    ModelsEmptyState(
                        systemImage: "line.3.horizontal.decrease.circle",
                        title: "No models match these filters",
                        message:
                            "Try another model type, capability, or access filter, or continue to the next page.",
                        actionTitle: nil,
                        action: {}
                    )
                    .modelsListRow()
                }
                if hubLibrary.canGoToNextPage || hubLibrary.canGoToPreviousPage {
                    discoverPagination.modelsListRow(top: 13)
                }
            }
        } else {
            let installedIDs = installedModelIDs
            let models = filteredHubModels
            // Keep only visible Discover rows mounted. These rows contain
            // several badges and controls, so laying out the entire page on
            // every scroll pass is noticeably more expensive than Installed.
            ScrollView {
                LazyVStack(spacing: 0) {
                    recommendedBlock(installedIDs: installedIDs)
                    if models.isEmpty, let query = discoverFitQuery, query.blocker == nil {
                        if page.fitChecks.query != query || page.fitChecks.checking {
                            ModelsLoadingState(title: "Checking model sizes and memory…")
                                .modelsListRow()
                        } else {
                            noConfirmedMatches
                        }
                    }
                    ForEach(models) { hubModel in
                        hubRow(hubModel, installedIDs: installedIDs)
                            .id(hubModel.id)
                    }

                    discoverPagination
                        .modelsListRow(top: 13)

                    Color.clear
                        .frame(height: 12)
                        .modelsListRow(top: 0, bottom: 0)
                }
                .scrollTargetLayout()
            }
            .scrollPosition(id: $page.discoverScrollID, anchor: .top)
        }
    }

    private var noConfirmedMatches: some View {
        ModelsEmptyState(
            systemImage: "memorychip",
            title: "No confirmed matches on this page",
            message: "Try a different quantization, another page or all MLX models.",
            actionTitle: "All MLX models",
            action: { page.fitFilter = .all }
        )
        .modelsListRow()
    }

    private func hubRow(
        _ hubModel: HuggingFaceModel,
        badge: String? = nil,
        installedIDs: Set<String>,
        onDownloaded: @escaping () -> Void = {}
    ) -> some View {
        HubModelRowContainer(
            model: hubModel,
            token: modelState.effectiveHuggingFaceToken,
            isInstalled: installedIDs.contains(hubModel.id),
            isReadmeSelected: page.readmeSelection?.repoID == hubModel.id,
            badge: badge,
            fit: page.fitFilter == .all ? nil : page.fitChecks.matches[DiscoverCandidate(hubModel)],
            onShowReadme: {
                showReadme(
                    repoID: hubModel.id,
                    provider: hubModel.provider,
                    localSnapshotURL: nil
                )
            },
            onDownload: { downloadSizeBytes in
                guard hubModel.isMLXCatalogEligible else { return }
                if page.fitFilter == .split {
                    splitChoice = DiscoverSplitChoice(hubModel, estimate: page.fitChecks.matches[DiscoverCandidate(hubModel)])
                    return
                }
                downloadManager.download(
                    repoID: hubModel.id,
                    sizeBytes: downloadSizeBytes,
                    revision: hubModel.revision,
                    cachePath: modelState.settings.modelSearchPath,
                    volumeIdentifier: modelState.settings
                        .externalModelCache?.volumeIdentifier,
                    token: modelState.effectiveHuggingFaceToken,
                    onCompletion: onDownloaded
                )
            },
            onPauseResume: {
                if downloadManager.isPaused(for: hubModel.id) {
                    downloadManager.resumeDownload(hubModel.id)
                } else {
                    downloadManager.pauseDownload(hubModel.id)
                }
            },
            onRemoveDownload: {
                downloadManager.removeDownload(hubModel.id)
            }
        )
        .equatable()
        .modelsListRow()
    }

    /// The best small and large model per category for this Mac, above the results while the
    /// search field is empty; a capability filter narrows it to the matching categories.
    @ViewBuilder
    private func recommendedBlock(installedIDs: Set<String>) -> some View {
        let categories = ModelRecommendationCategory.allCases.filter {
            page.hubCapabilityFilters.isEmpty || page.hubCapabilityFilters.contains($0.capability)
        }
        if page.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !categories.isEmpty,
           page.fitFilter == .all, page.quantizationBits == nil, page.hubAccessFilter == .all {
            VStack(alignment: .leading, spacing: 0) {
                Text("Recommended for this Mac")
                    .font(.headline)
                    .modelsListRow(top: 14)
                if recommendations.snapshot == nil {
                    Label {
                        Text(recommendations.isRefreshing
                            ? "Finding models for this Mac…"
                            : recommendations.lastRefreshFailed
                                ? "Connect to the internet to see recommended models."
                                : "No recommended models are available right now.")
                    } icon: {
                        if recommendations.isRefreshing { ProgressView().controlSize(.small) } else { Image(systemName: "wifi.exclamationmark") }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .modelsListRow(top: 8)
                } else {
                    ForEach(categories) { category in
                        let items = recommendations.recommendations(for: category).filter { hubVisibilityPredicate($0.model) }
                        Label(category.title, systemImage: category.systemImage)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .modelsListRow(top: 12, bottom: 2)
                        if items.isEmpty {
                            Text("No recommended models are available right now.")
                                .font(.callout)
                                .foregroundStyle(.tertiary)
                                .modelsListRow()
                        }
                        ForEach(items) { item in
                            hubRow(item.model, badge: item.badge, installedIDs: installedIDs) {
                                finishRecommendedDownload(item.pick)
                            }
                        }
                        if let leaderboard = category.leaderboard {
                            Link(String(localized: "Ranking: \(leaderboard.name)"), destination: leaderboard.url)
                                .font(.caption)
                                .modelsListRow(top: 2)
                        }
                    }
                    if categories.contains(where: { $0.leaderboard == nil }), let attribution = recommendations.attribution {
                        Link(attribution, destination: ArenaLeaderboard.datasetURL)
                            .font(.caption)
                            .modelsListRow(top: 8)
                    }
                }
                Text("All models")
                    .font(.headline)
                    .modelsListRow(top: 18)
            }
        }
    }

    private func finishRecommendedDownload(_ pick: ModelRecommendation) {
        if pick.category == .embeddings {
            EmbeddingModelPreparer.prepare(repoID: pick.repoID, searchPath: model.settings.modelSearchPath)
        }
        NotificationCenter.default.post(name: .localModelLibraryDidChange, object: nil)
    }

    private var discoverPagination: some View {
        HStack(spacing: 12) {
            Spacer()

            HubPaginationButton(
                title: "Previous",
                systemImage: "chevron.left",
                isDisabled: !hubLibrary.canGoToPreviousPage,
                action: hubLibrary.goToPreviousPage
            )

            Text("Page \(hubLibrary.pageNumber) of up to 5")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 122)

            HubPaginationButton(
                title: "Next",
                systemImage: "chevron.right",
                isDisabled: !hubLibrary.canGoToNextPage
            ) {
                hubLibrary.goToNextPage(token: modelState.effectiveHuggingFaceToken)
            }

            Spacer()
        }
        .frame(height: 30)
    }

    private func isModelInUse(_ repoID: String) -> Bool {
        guard modelState.isRunning else { return false }
        let local = localLibrary.models.first { $0.repoID == repoID }
        if local?.represents(modelState.loadedModelID) == true { return true }
        return modelState.inferenceActivityInProgress
    }

    private func showReadme(
        repoID: String,
        provider: LocalModelProvider?,
        localSnapshotURL: URL?
    ) {
        let selection = ModelReadmeSelection(
            repoID: repoID,
            provider: provider,
            localSnapshotURL: localSnapshotURL
        )
        if page.readmeSelection == selection {
            return
        }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            page.readmeSelection = selection
        }
    }

    private func selectFirstVisibleReadmeIfNeeded(in targetSection: ModelsPageSection) {
        guard page.renderedSection == targetSection, page.linkedDetailsID == nil else { return }
        let visibleIDs: [String] = switch targetSection {
        case .installed:
            filteredLocalModels.map(\.repoID)
        case .discover:
            filteredHubModels.map(\.id)
        }
        guard page.readmeSelection == nil || !visibleIDs.contains(page.readmeSelection?.repoID ?? "") else {
            return
        }
        selectFirstReadme(in: targetSection)
    }

    private func selectFirstReadme(in targetSection: ModelsPageSection) {
        switch targetSection {
        case .installed:
            guard let model = filteredLocalModels.first else {
                page.readmeSelection = nil
                return
            }
            showReadme(
                repoID: model.repoID,
                provider: model.provider,
                localSnapshotURL: model.snapshotURL
            )
        case .discover:
            guard let model = filteredHubModels.first else {
                page.readmeSelection = nil
                return
            }
            showReadme(
                repoID: model.id,
                provider: model.provider,
                localSnapshotURL: nil
            )
        }
    }

    private func preloadSlots(for localModel: LocalModel) -> [ModelPreloadSlot] {
        var slots: [ModelPreloadSlot] = []
        if localModel.isEligibleForLanguageModelPicker {
            slots.append(.language)
        }
        if localModel.capabilities.contains(.imageGeneration) {
            slots.append(.imageGeneration)
        }
        if localModel.capabilities.contains(.textToSpeech) {
            slots.append(.textToSpeech)
        }
        if localModel.capabilities.contains(.speechToText) {
            slots.append(.speechToText)
        }
        if localModel.capabilities.contains(.embeddings) {
            slots.append(.embeddings)
        }
        return slots
    }

    private func preferredPreloadSlot(
        among slots: [ModelPreloadSlot]
    ) -> ModelPreloadSlot? {
        let preferredSlot: ModelPreloadSlot? =
            switch page.typeFilter {
            case .all:
                nil
            case .language:
                .language
            case .image:
                .imageGeneration
            case .speech:
                nil
            case .embeddings:
                .embeddings
            case .reranking:
                nil
            }
        if let preferredSlot, slots.contains(preferredSlot) {
            return preferredSlot
        }
        return slots.first
    }

    private func deleteInstalledModel(_ localModel: LocalModel) {
        guard canSelectForDeletion(localModel) else { return }
        deleteModel(localModel.repoID)
    }

    private func deleteModel(_ repoID: String) {
        guard canDeleteModel(repoID) else { return }
        localLibrary.delete(
            repoID: repoID,
            path: modelState.settings.modelSearchPath,
            volumeIdentifier: modelState.settings.externalModelCache?.volumeIdentifier
        ) {
            var settings = model.settings
            if settings.languageModelID == repoID {
                settings.languageModelID = nil
            }
            if settings.imageGenerationModelID == repoID {
                settings.imageGenerationModelID = nil
            }
            if settings.textToSpeechModelID == repoID {
                settings.textToSpeechModelID = nil
            }
            if settings.speechToTextModelID == repoID {
                settings.speechToTextModelID = nil
            }
            settings.pinnedModelIDs.removeAll { $0 == repoID }
            settings.forgetDeletedModel(repoID)
            model.settings = settings
            NotificationCenter.default.post(name: .localModelLibraryDidChange, object: nil)
        }
    }

    private var selectedInstalledModels: [LocalModel] {
        filteredLocalModels.filter {
            installedModelSelection.contains($0.repoID) && canSelectForDeletion($0)
        }
    }

    private var eligibleVisibleModelIDs: Set<String> {
        Set(filteredLocalModels.filter(canSelectForDeletion).map(\.repoID))
    }

    private func canSelectForDeletion(_ localModel: LocalModel) -> Bool {
        localModel.isDeletable && canDeleteModel(localModel.repoID)
    }

    private func canDeleteModel(_ repoID: String) -> Bool {
        !modelState.isUnloadingIdleModels && !isModelInUse(repoID)
    }

    private func toggleInstalledModelSelection(_ localModel: LocalModel) {
        guard canSelectForDeletion(localModel) else { return }
        installedModelSelection.toggle(localModel.repoID)
    }

    private func deleteInstalledModels(_ localModels: [LocalModel]) {
        localModels.forEach(deleteInstalledModel)
        installedModelSelection.finish()
    }

    private func togglePin(for modelID: String) {
        var settings = model.settings
        if settings.pinnedModelIDs.contains(modelID) {
            settings.pinnedModelIDs.removeAll { $0 == modelID }
        } else {
            settings.pinnedModelIDs.insert(modelID, at: 0)
        }
        model.settings = settings.normalized()
    }

    private func shouldShowPinnedHeading(
        at index: Int,
        in models: [LocalModel],
        pinnedIDs: Set<String>
    ) -> Bool {
        index == 0 && pinnedIDs.contains(models[index].repoID)
    }

    private func shouldShowOtherModelsHeading(
        at index: Int,
        in models: [LocalModel],
        pinnedIDs: Set<String>
    ) -> Bool {
        !pinnedIDs.isEmpty
            && !pinnedIDs.contains(models[index].repoID)
            && (index == 0 || pinnedIDs.contains(models[index - 1].repoID))
    }

    private var filteredLocalModels: [LocalModel] {
        let query = page.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var models =
            query.isEmpty
            ? localLibrary.models
            : localLibrary.models.filter {
                $0.repoID.localizedCaseInsensitiveContains(query)
                    || $0.displayName.localizedCaseInsensitiveContains(query)
                    || $0.provider?.displayName.localizedCaseInsensitiveContains(query) == true
            }

        models = models.filter { page.typeFilter.matches($0.capabilities) }

        let settings = modelState.settings.normalized()
        let pinOrder = Dictionary(
            uniqueKeysWithValues: settings.pinnedModelIDs.enumerated().map { ($1, $0) }
        )
        let selectedModelIDs = Set(
            ModelPreloadSlot.allCases.compactMap {
                settings.modelID(for: $0)
            })
        return models.enumerated().sorted { lhs, rhs in
            let lhsPinIndex = pinOrder[lhs.element.repoID]
            let rhsPinIndex = pinOrder[rhs.element.repoID]
            if lhsPinIndex != nil || rhsPinIndex != nil {
                if let lhsPinIndex, let rhsPinIndex {
                    return lhsPinIndex < rhsPinIndex
                }
                return lhsPinIndex != nil
            }
            let lhsIsNew = recentlyCompletedModelIDs.contains(lhs.element.repoID)
            let rhsIsNew = recentlyCompletedModelIDs.contains(rhs.element.repoID)
            if lhsIsNew != rhsIsNew {
                return lhsIsNew
            }
            let lhsIsSelected = selectedModelIDs.contains(lhs.element.repoID)
            let rhsIsSelected = selectedModelIDs.contains(rhs.element.repoID)
            if lhsIsSelected != rhsIsSelected {
                return lhsIsSelected
        }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private var installedModelIDs: Set<String> {
        Set(localLibrary.models.map(\.repoID))
    }

    private var pageTitle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Models")
                .font(.title2.weight(.semibold))
            Text("Manage local MLX models or find new ones on Hugging Face Hub.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
    }

    private var sectionPicker: some View {
        Picker("Section", selection: $page.section) {
            ForEach(ModelsPageSection.allCases) { section in
                Text(section.rawValue.uiLocalized).tag(section)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 230, alignment: .leading)
    }

    private var settingsBinding: Binding<NativSettings> {
        Binding(
            get: { modelState.settings },
            set: { model.settings = $0 }
        )
    }

    private var typeFilterPicker: some View {
        Picker("Filter", selection: $page.typeFilter) {
            ForEach(ModelsTypeFilter.allCases) { filter in
                Text(filter.rawValue.uiLocalized).tag(filter)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var discoverFitQuery: DiscoverFitQuery? {
        guard page.renderedSection == .discover, page.fitFilter != .all else { return nil }
        let network = AmsiNetwork.shared
        let split = page.fitFilter == .split
        let connected = split ? network.devices.filter {
            $0.online && $0.catalog != nil && network.paired[$0.id] != nil
        }.map(\.id).sorted() : []
        return DiscoverFitQuery(
            mode: page.fitFilter,
            candidates: hubLibrary.models.filter(hubVisibilityPredicate).map(DiscoverCandidate.init),
            peers: connected,
            serverRunning: modelState.isRunning,
            sharing: split && network.enabled && network.listening,
            refresh: page.fitRefresh
        )
    }

    private func runFitChecks(_ input: DiscoverFitQuery) async {
        let network = AmsiNetwork.shared
        while !Task.isCancelled {
            if input.serverRunning { network.refresh(model, visible: true) }
            await page.fitChecks.check(input) { batch, mode in
                try await network.discoverFit(batch, mode: mode)
            }
            guard input.serverRunning, !input.candidates.isEmpty else { return }
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
        }
    }

    private var discoverFitBar: some View {
        VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    fitPicker.pickerStyle(.segmented).fixedSize()
                    precisionPicker
                    Spacer(minLength: 0)
                }
                HStack(spacing: 12) {
                    fitPicker.pickerStyle(.menu)
                    precisionPicker
                }
            }
            if let query = discoverFitQuery {
                HStack(spacing: 8) {
                    if let blocker = query.blocker {
                        Label(blocker, systemImage: "info.circle")
                        if !query.serverRunning {
                            Button("Start server") { model.startServer() }
                        }
                    } else {
                        if page.fitChecks.checking {
                            ProgressView().controlSize(.small)
                        }
                        if query.mode == .split {
                            Label("\(query.peers.count + 1) Macs · per-layer estimate · 4,096 tokens",
                                  systemImage: "point.3.connected.trianglepath.dotted")
                        } else {
                            Label("Estimated memory for 4,096 tokens", systemImage: "memorychip")
                        }
                        if !page.fitChecks.checking, page.fitChecks.unknown > 0 {
                            Text("\(page.fitChecks.unknown) unverified variants hidden")
                                .help("Model metadata or current capacity could not be verified.")
                        }
                    }
                    Spacer(minLength: 0)
                    if query.serverRunning {
                        Button {
                            AmsiNetwork.shared.refresh(model, configure: true)
                            page.fitRefresh += 1
                        } label: {
                            Label("Recheck available memory", systemImage: "arrow.clockwise")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Recheck available memory")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var fitPicker: some View {
        Picker("Model fit", selection: $page.fitFilter) {
            ForEach(DiscoverFitFilter.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .labelsHidden()
    }

    private var precisionPicker: some View {
        Picker("Quantization", selection: $page.quantizationBits) {
            Text("All quantizations").tag(Int?.none)
            ForEach([2, 3, 4, 5, 6, 8, 16], id: \.self) { bits in
                Text(verbatim: "\(bits)-bit").tag(Optional(bits))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var discoverFilterBar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                hubSortPicker
                hubSortDirectionPicker
                hubCapabilityPicker
                hubAccessPicker
                Spacer(minLength: 8)
                shownModelCount
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    hubSortPicker
                    hubSortDirectionPicker
                    Spacer(minLength: 8)
                    shownModelCount
                }

                HStack(spacing: 12) {
                    hubCapabilityPicker
                    hubAccessPicker
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var hubSortPicker: some View {
        Picker("Sort by", selection: $page.hubSort) {
            ForEach(HuggingFaceModelSort.allCases) { sort in
                Label(sort.displayName, systemImage: sort.systemImage)
                    .tag(sort)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var hubSortDirectionPicker: some View {
        Picker("Order", selection: $page.hubSortDirection) {
            ForEach(HuggingFaceSortDirection.allCases) { direction in
                Label(direction.displayName, systemImage: direction.systemImage)
                    .tag(direction)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var hubCapabilityPicker: some View {
        HStack(spacing: 8) {
            Text("Capability")

            Menu {
                Button {
                    page.hubCapabilityFilters.removeAll()
                } label: {
                    if page.hubCapabilityFilters.isEmpty {
                        Label("All capabilities", systemImage: "checkmark")
                    } else {
                        Text("All capabilities")
                    }
                }

                Divider()

                Section("Tasks") {
                    ForEach(LocalModelCapability.discoverTaskFilters, id: \.self) { capability in
                        Toggle(
                            capability.displayName,
                            isOn: capabilitySelectionBinding(for: capability)
                        )
                    }
                }

                Section("Features") {
                    ForEach(LocalModelCapability.discoverFeatureFilters, id: \.self) { capability in
                        Toggle(
                            capability.displayName,
                            isOn: capabilitySelectionBinding(for: capability)
                        )
                    }
                }
            } label: {
                Text(capabilityFilterTitle)
                    .frame(minWidth: 130, alignment: .leading)
            }
            .menuStyle(.button)
        }
        .fixedSize()
    }

    private var capabilityFilterTitle: String {
        switch page.hubCapabilityFilters.count {
        case 0:
            String(localized: "All capabilities")
        case 1:
            page.hubCapabilityFilters.first?.displayName ?? String(localized: "All capabilities")
        default:
            String(localized: "\(page.hubCapabilityFilters.count) selected")
        }
    }

    private func capabilitySelectionBinding(
        for capability: LocalModelCapability
    ) -> Binding<Bool> {
        Binding(
            get: { page.hubCapabilityFilters.contains(capability) },
            set: { isSelected in
                if isSelected {
                    page.hubCapabilityFilters.insert(capability)
                } else {
                    page.hubCapabilityFilters.remove(capability)
                }
            }
        )
    }

    private var hubAccessPicker: some View {
        Picker("Access", selection: $page.hubAccessFilter) {
            ForEach(HubAccessFilter.allCases) { filter in
                Text(filter.rawValue.uiLocalized).tag(filter)
            }
        }
        .pickerStyle(.menu)
        .fixedSize()
    }

    private var shownModelCount: some View {
        Text("\(filteredHubModels.count) shown")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private var hubVisibilityPredicate: (HuggingFaceModel) -> Bool {
        let capabilities = page.hubCapabilityFilters
        let access = page.hubAccessFilter
        let fit = page.fitFilter
        let hasQuery = !page.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let bits = page.quantizationBits
        return { hubModel in
            hubModel.matchesDiscoverFilters(capabilities: capabilities, access: access, bits: bits,
                                             fit: fit, hasQuery: hasQuery)
        }
    }

    private var filteredHubModels: [HuggingFaceModel] {
        guard page.renderedSection == .discover else { return [] }
        if page.fitFilter == .all { return hubLibrary.models.filter(hubVisibilityPredicate) }
        guard let input = discoverFitQuery, input.blocker == nil, page.fitChecks.query == input else { return [] }
        return hubLibrary.models.filter { page.fitChecks.matches[DiscoverCandidate($0)] != nil }
    }

    private var installedFilterIsActive: Bool {
        page.typeFilter != .all
            || !page.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var modelScanPath: String {
        modelState.settings.localModelSearchPaths.cacheKey
    }

    private var sourcesMenu: some View {
        Menu {
            Section("Hugging Face Cache") {
                Text(abbreviatedPath(modelState.settings.normalized().modelSearchPath))
                externalModelCacheStatus
                Button(
                    "Choose External Location…",
                    systemImage: "externaldrive",
                    action: chooseExternalModelCache
                )
                if modelState.settings.externalModelCache != nil {
                    Button(
                        "Restore System Default",
                        systemImage: "arrow.counterclockwise",
                        action: restoreSystemModelCache
                    )
                }
            }
            Section("Model Folders") {
                ForEach(modelState.settings.normalized().additionalModelSearchPaths, id: \.self) {
                    path in
                    Menu(abbreviatedPath(path)) {
                        Button("Remove", role: .destructive) {
                            removeModelSourceFolder(path)
                        }
                    }
                }
                Button {
                    addModelSourceFolder()
                } label: {
                    Label("Add Folder…", systemImage: "plus")
                }
            }
        } label: {
            Label("Sources", systemImage: "folder")
        }
        .fixedSize()
        .help("Manage model storage and additional model folders")
    }

    @ViewBuilder
    private var externalModelCacheStatus: some View {
        switch modelState.externalModelCacheState {
        case .systemDefault:
            Label("System Default", systemImage: "internaldrive")
        case .available(_, let availableCapacity):
            Label("External Drive Connected", systemImage: "externaldrive.fill.badge.checkmark")
            if let availableCapacity {
                Text("\(availableCapacity.formatted(.byteCount(style: .file))) available")
            }
        case .unavailable:
            Label(
                "External Drive Unavailable",
                systemImage: "externaldrive.badge.exclamationmark"
            )
        }
    }

    private func rescanLocalModels() {
        localLibrary.scan(searchPaths: modelState.settings.localModelSearchPaths)
    }

    private func synchronizeActiveDownloads() {
        activeDownloadIDs = Set(downloadManager.downloads.map(\.modelID))
    }

    private func clearRecentlyCompletedModels() {
        recentlyCompletedModelIDs.removeAll()
    }

    private func addModelSourceFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Choose a folder containing MLX models.")
        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        model.settings.additionalModelSearchPaths.append(
            (url.path as NSString).abbreviatingWithTildeInPath
        )
    }

    private func chooseExternalModelCache() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(filePath: "/Volumes", directoryHint: .isDirectory)
        panel.prompt = String(localized: "Choose")
        panel.message = String(localized: "Choose a folder on an external APFS drive. Amsi Nativ will unload selected models and restart the server.")
        guard panel.runModal() == .OK, let selectedURL = panel.url else { return }

        do {
            try model.selectExternalModelCache(at: selectedURL)
        } catch {
            showModelCacheError(error)
        }
    }

    private func restoreSystemModelCache() {
        do {
            try model.restoreDefaultModelCache()
        } catch {
            showModelCacheError(error)
        }
    }

    private func showModelCacheError(_ error: Error) {
        modelCacheErrorMessage = error.localizedDescription
        showsModelCacheError = true
    }

    private func removeModelSourceFolder(_ path: String) {
        model.settings.additionalModelSearchPaths.removeAll { $0 == path }
    }

    private func abbreviatedPath(_ path: String) -> String {
        (LocalModelDiscovery.expandedPath(path) as NSString).abbreviatingWithTildeInPath
    }

    private var hubSearchTaskID: HubSearchTaskID {
        HubSearchTaskID(
            section: page.renderedSection,
            query: page.searchQuery,
            sort: page.hubSort,
            direction: page.hubSortDirection,
            capabilities: page.hubCapabilityFilters,
            access: page.hubAccessFilter,
            bits: page.quantizationBits,
            fitFilter: page.fitFilter,
            authenticationToken: modelState.effectiveHuggingFaceToken
        )
    }

}

/// Keeps the editor buffer inside AppKit so typing does not start a SwiftUI
/// transaction. Only a committed query reaches the Models view; remote search
/// uses a longer debounce while local filtering stays within a 100 ms response
/// window and coalesces repeated typing or deletion.
private struct DebouncedModelsSearchField: NSViewRepresentable {
    let prompt: String
    @Binding var text: String
    let identity: ModelsPageSection
    let debounceMilliseconds: Int

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            identity: identity,
            debounceMilliseconds: debounceMilliseconds
        )
    }

    func makeNSView(context: Context) -> NSSearchField {
        let searchField = NSSearchField()
        searchField.placeholderString = prompt
        searchField.stringValue = text
        searchField.delegate = context.coordinator
        searchField.target = context.coordinator
        searchField.action = #selector(Coordinator.commitFromAction(_:))
        searchField.sendsWholeSearchString = true
        searchField.sendsSearchStringImmediately = false
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return searchField
    }

    func updateNSView(_ searchField: NSSearchField, context: Context) {
        let identityChanged = context.coordinator.identity != identity
        let externalChange = context.coordinator.lastSynchronizedText != text
        if identityChanged || externalChange {
            context.coordinator.cancelPendingCommit()
            context.coordinator.identity = identity
        }
        context.coordinator.text = $text
        context.coordinator.lastSynchronizedText = text
        context.coordinator.debounceMilliseconds = debounceMilliseconds
        searchField.placeholderString = prompt

        // Do not overwrite an in-progress AppKit edit when an unrelated parent
        // update arrives before the query's debounce interval has elapsed.
        if identityChanged || externalChange {
            searchField.stringValue = text
            searchField.currentEditor()?.string = text
        } else if searchField.currentEditor() == nil, searchField.stringValue != text {
            searchField.stringValue = text
        }
    }

    static func dismantleNSView(_ searchField: NSSearchField, coordinator: Coordinator) {
        coordinator.finishPendingEdit(searchField.stringValue)
    }

    @MainActor
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var identity: ModelsPageSection
        var lastSynchronizedText: String
        var debounceMilliseconds: Int
        private var pendingCommit: Task<Void, Never>?

        init(
            text: Binding<String>,
            identity: ModelsPageSection,
            debounceMilliseconds: Int
        ) {
            self.text = text
            lastSynchronizedText = text.wrappedValue
            self.identity = identity
            self.debounceMilliseconds = debounceMilliseconds
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let searchField = notification.object as? NSSearchField else { return }
            scheduleCommit(searchField.stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let searchField = notification.object as? NSSearchField else { return }
            commit(searchField.stringValue)
        }

        @objc func commitFromAction(_ searchField: NSSearchField) {
            commit(searchField.stringValue)
        }

        func finishPendingEdit(_ value: String) {
            guard pendingCommit != nil, lastSynchronizedText == text.wrappedValue else { cancelPendingCommit(); return }
            commit(value)
        }

        func cancelPendingCommit() {
            pendingCommit?.cancel()
            pendingCommit = nil
        }

        private func scheduleCommit(_ value: String) {
            cancelPendingCommit()
            pendingCommit = Task { @MainActor [weak self] in
                if let debounceMilliseconds = self?.debounceMilliseconds,
                    debounceMilliseconds > 0
                {
                    do {
                        try await Task.sleep(
                            for: .milliseconds(Int64(debounceMilliseconds)))
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled else { return }
                self?.commit(value)
            }
        }

        private func commit(_ value: String) {
            cancelPendingCommit()
            lastSynchronizedText = value
            guard text.wrappedValue != value else { return }
            text.wrappedValue = value
        }
    }
}

private struct ModelReadmePanel: View {
    let selection: ModelReadmeSelection
    @ObservedObject var store: HuggingFaceModelReadmeStore
    let onClose: () -> Void
    @State private var isModelLinkHovered = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .background(Color.nativMainContentBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Model README")
    }

    private var header: some View {
        HStack(spacing: 12) {
            ModelProviderBadge(provider: selection.provider)

            VStack(alignment: .leading, spacing: 3) {
                if let hubURL {
                    Link(destination: hubURL) {
                        HStack(spacing: 4) {
                            Text(modelName(selection.repoID))
                                .font(.headline)
                                .foregroundStyle(.primary)
                                .underline(isModelLinkHovered)
                                .lineLimit(1)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.blue)
                                .opacity(isModelLinkHovered ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { isModelLinkHovered = $0 }
                    .help("Open \(selection.repoID) on Hugging Face Hub")
                    .accessibilityLabel("Open \(selection.repoID) on Hugging Face Hub")
                } else {
                    Text(modelName(selection.repoID))
                        .font(.headline)
                        .lineLimit(1)
                }
                Text(selection.repoID)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderless)
            .help("Close model details")
            .accessibilityLabel("Close model details")
        }
        .padding(16)
    }

    @ViewBuilder
    private var content: some View {
        if store.modelID != selection.repoID || store.isLoading {
            VStack(spacing: 10) {
                ProgressView()
                Text("Loading README…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let markdown = store.markdown {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    MarkdownRenderer(
                        content: MathPreprocessor.preprocess(
                            HuggingFaceModelReadmeFormatting.removingDuplicateLeadingTitle(
                                markdown,
                                modelTitle: modelName(selection.repoID)
                            )
                        ),
                        baseURL: readmeAssetBaseURL,
                        fontSize: 15,
                        imagePolicy: .document
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(18)
            }
        } else {
            ContentUnavailableView {
                Label("README unavailable", systemImage: "doc.text.magnifyingglass")
            } description: {
                Text(store.error ?? String(localized: "This model doesn’t include a README."))
            } actions: {
                if let hubURL {
                    Link("Open on Hugging Face Hub", destination: hubURL)
                }
            }
        }
    }

    private var hubURL: URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "huggingface.co"
        components.path = "/\(selection.repoID)"
        return components.url
    }

    private var readmeAssetBaseURL: URL {
        if let localSnapshotURL = selection.localSnapshotURL {
            return localSnapshotURL.appendingPathComponent("", isDirectory: true)
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "huggingface.co"
        components.path = "/\(selection.repoID)/resolve/main/"
        return components.url ?? URL(string: "https://huggingface.co/")!
    }
}

private struct InstalledModelRow: View, @MainActor Equatable {
    let localModel: LocalModel
    let runtimeConfigurationError: String?
    let preloadSlots: [ModelPreloadSlot]
    let selectedPreloadSlots: Set<ModelPreloadSlot>
    let preferredPreloadSlot: ModelPreloadSlot?
    let isSelectionDisabled: Bool
    let isResident: Bool
    let isReadmeSelected: Bool
    let isNew: Bool
    let isDeleting: Bool
    let canDelete: Bool
    let isSelecting: Bool
    let isSelectedForDeletion: Bool
    let isPinned: Bool
    let onSetPreload: (ModelPreloadSlot, Bool) -> Void
    let onShowReadme: () -> Void
    let onToggleSelection: () -> Void
    let onTogglePin: () -> Void
    let onDelete: () -> Void

    @State private var showsDeleteConfirmation = false
    @State private var showsUnsupportedModelInformation = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.localModel == rhs.localModel
            && lhs.runtimeConfigurationError == rhs.runtimeConfigurationError
            && lhs.preloadSlots == rhs.preloadSlots
            && lhs.selectedPreloadSlots == rhs.selectedPreloadSlots
            && lhs.preferredPreloadSlot == rhs.preferredPreloadSlot
            && lhs.isSelectionDisabled == rhs.isSelectionDisabled
            && lhs.isResident == rhs.isResident
            && lhs.isReadmeSelected == rhs.isReadmeSelected
            && lhs.isNew == rhs.isNew
            && lhs.isDeleting == rhs.isDeleting
            && lhs.canDelete == rhs.canDelete
            && lhs.isSelecting == rhs.isSelecting
            && lhs.isSelectedForDeletion == rhs.isSelectedForDeletion
            && lhs.isPinned == rhs.isPinned
    }

    var body: some View {
        HStack(spacing: 10) {
            if isSelecting {
                NativBulkSelectionCheckbox(
                    isSelected: isSelectedForDeletion,
                    isEnabled: canDelete
                )
                .help(
                    canDelete
                        ? "Select \(localModel.repoID)"
                        : "This model can’t be deleted while it is in use"
                )
            }

            Button(action: onShowReadme) {
                HStack(spacing: 14) {
                    ModelProviderBadge(provider: localModel.provider)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 7) {
                            Text(modelName(localModel.displayName))
                                .font(.body.weight(.semibold))
                                .lineLimit(1)
                            if isPinned {
                                ModelPill(
                                    title: String(localized: "Pinned"),
                                    systemImage: "pin.fill",
                                    color: .accentColor
                                )
                            }
                            if let sourceLabel = localModel.source.badgeLabel {
                                ModelPill(
                                    title: sourceLabel,
                                    systemImage: "cube",
                                    color: .purple
                                )
                            }
                            if isNew {
                                ModelPill(
                                    title: String(localized: "New"),
                                    systemImage: "sparkles",
                                    color: .green
                                )
                            }
                            if isResident {
                                ModelPill(title: String(localized: "Loaded on this Mac"), systemImage: "memorychip", color: .green)
                            }
                            if runtimeConfigurationError != nil {
                                ModelPill(title: String(localized: "Support unknown"), systemImage: "questionmark.circle")
                            } else if localModel.capabilities.contains(.imageEditing)
                                && !localModel.capabilities.contains(.imageGeneration)
                            {
                                ModelPill(
                                    title: String(localized: "Loads on demand"),
                                    systemImage: "photo.on.rectangle.angled",
                                    color: .accentColor
                                )
                            } else if preloadSlots.isEmpty && !localModel.capabilities.contains(.translation) {
                                ModelPill(
                                    title: String(localized: "Not supported"),
                                    systemImage: "exclamationmark.triangle",
                                    color: .orange
                                )
                            }
                            ForEach(
                                preloadSlots.filter(selectedPreloadSlots.contains)
                            ) { slot in
                                ModelPill(
                                    title: String(localized: "Selected for \(slot.displayName)"),
                                    systemImage: slot.systemImage,
                                    color: .accentColor
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipped()

                        Text(localModel.repoID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 6) {
                            if let contextSize = localModel.contextSize {
                                ModelPill(
                                    title: String(localized: "\(compactContextSize(contextSize)) context"),
                                    systemImage: "text.line.first.and.arrowtriangle.forward"
                                )
                            }
                            if let sizeBytes = localModel.sizeBytes {
                                ModelPill(
                                    title: ByteCountFormatter.string(
                                        fromByteCount: sizeBytes, countStyle: .file),
                                    systemImage: "internaldrive"
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipped()

                        HStack(spacing: 6) {
                            ForEach(LocalModelCapability.visibleModelTags, id: \.self) {
                                capability in
                                if localModel.capabilities.contains(capability) {
                                    CapabilityPill(capability: capability)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipped()
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    Spacer(minLength: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help("Show README for \(localModel.repoID)")
            .accessibilityLabel("Show details for \(localModel.repoID)")

            if !isSelecting {
                loadButton
                pinButton
                modelActionsMenu
            }
        }
        .padding(14)
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .modelRowBackground(isHighlighted: isReadmeSelected)
        .nativBulkSelectable(
            isSelecting: isSelecting,
            isSelected: isSelectedForDeletion,
            isEnabled: canDelete,
            accessibilityLabel: String(localized: "Select \(localModel.repoID)"),
            action: onToggleSelection
        )
        .contextMenu {
            Button(
                isPinned ? "Unpin Model" : "Pin Model",
                systemImage: isPinned ? "pin.slash" : "pin",
                action: onTogglePin
            )
        }
        .alert(runtimeConfigurationError == nil ? "Model isn’t supported" : "Model runtime needs repair", isPresented: $showsUnsupportedModelInformation) {
            Button("OK", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(
                runtimeConfigurationError ?? String(localized: "\(localModel.repoID) is installed in your Hugging Face cache, but Amsi Nativ can’t use it for chat, image generation, text-to-speech, or speech-to-text.")
            )
        }
        .alert("Delete \(modelName(localModel.repoID))?", isPresented: $showsDeleteConfirmation) {
            Button("Delete Model", role: .destructive, action: onDelete)
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes \(localModel.repoID) from the local Hugging Face cache.")
        }
    }

    @ViewBuilder
    private var modelActionsMenu: some View {
        if isDeleting {
            ProgressView()
                .controlSize(.small)
                .frame(width: 30, height: 30)
                .help("Deleting model")
        } else {
            Menu {
                Button(
                    isPinned ? "Unpin Model" : "Pin Model",
                    systemImage: isPinned ? "pin.slash" : "pin",
                    action: onTogglePin
                )

                Divider()

                if let snapshotURL = localModel.snapshotURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([snapshotURL])
                    } label: {
                        Label("Show in Finder", systemImage: "arrow.up.forward.square")
                    }

                    Divider()
                }

                Button(role: .destructive) {
                    showsDeleteConfirmation = true
                } label: {
                    Label("Delete Model…", systemImage: "trash")
                }
                .disabled(!canDelete)
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Actions for \(localModel.repoID)")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(
                canDelete
                    ? "Model actions"
                    : "Model actions — stop the server before deleting this model"
            )
        }
    }

    private var pinButton: some View {
        Button(
            isPinned ? "Unpin Model" : "Pin Model",
            systemImage: isPinned ? "pin.fill" : "pin",
            action: onTogglePin
        )
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
        .frame(width: 30, height: 30)
        .contentShape(Rectangle())
        .help(isPinned ? "Unpin from the top of the model list" : "Pin to the top of the model list")
        .accessibilityValue(isPinned ? "Pinned" : "Not pinned")
    }

    @ViewBuilder
    private var loadButton: some View {
        if let preferredPreloadSlot, runtimeConfigurationError == nil {
            let isSelected = selectedPreloadSlots.contains(preferredPreloadSlot)
            Button {
                guard !isSelectionDisabled else { return }
                onSetPreload(preferredPreloadSlot, !isSelected)
            } label: {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isSelected ? Color.accentColor : Color.secondary)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSelectionDisabled)
            .help(rowHelp)
            .accessibilityLabel(rowHelp)
            .fixedSize()
        } else {
            Button {
                showsUnsupportedModelInformation = true
            } label: {
                Label(runtimeConfigurationError == nil ? "Unavailable" : "Runtime error", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    )
            }
            .buttonStyle(.plain)
            .help(rowHelp)
            .fixedSize()
        }
    }

    private var rowHelp: String {
        if let runtimeConfigurationError { return runtimeConfigurationError }
        if let preferredPreloadSlot,
            selectedPreloadSlots.contains(preferredPreloadSlot)
        {
            return String(localized: "Clear \(localModel.repoID) selection for \(preferredPreloadSlot.displayName)")
        }
        if let preferredPreloadSlot {
            return String(localized: "Select \(localModel.repoID) for \(preferredPreloadSlot.displayName)")
        }
        return String(localized: "\(localModel.repoID) has no supported selection role")
    }
}

private struct InstalledActiveDownloadRows: View {
    @ObservedObject private var downloadManager = HuggingFaceDownloadManager.shared

    let token: String?
    let hubModels: [HuggingFaceModel]
    let onShowReadme: (String, LocalModelProvider?) -> Void

    var body: some View {
        ForEach(downloadManager.downloads) { download in
            if let hubModel = hubModels.first(where: { $0.id == download.modelID && $0.isMLXCatalogEligible }) {
                HubModelRowContainer(
                    model: hubModel,
                    token: token,
                    isInstalled: false,
                    isReadmeSelected: false,
                    onShowReadme: {
                        onShowReadme(download.modelID, hubModel.provider)
                    },
                    onDownload: { _ in },
                    onPauseResume: {
                        toggleDownload(download.modelID)
                    },
                    onRemoveDownload: {
                        downloadManager.removeDownload(download.modelID)
                    }
                )
                .equatable()
                .modelsListRow()
            } else {
                let provider = LocalModelProviderResolver.resolve(
                    repoID: download.modelID,
                    modelType: nil,
                    architectures: []
                )
                InstalledActiveDownloadRow(
                    download: download,
                    provider: provider,
                    onShowReadme: { onShowReadme(download.modelID, provider) },
                    onPauseResume: {
                        toggleDownload(download.modelID)
                    },
                    onRemoveDownload: {
                        downloadManager.removeDownload(download.modelID)
                    }
                )
                .modelsListRow()
            }
        }
    }

    private func toggleDownload(_ modelID: String) {
        if downloadManager.isPaused(for: modelID) {
            downloadManager.resumeDownload(modelID)
        } else {
            downloadManager.pauseDownload(modelID)
        }
    }
}

private struct InstalledActiveDownloadRow: View {
    let download: HuggingFaceDownloadManager.ActiveDownload
    let provider: LocalModelProvider?
    let onShowReadme: () -> Void
    let onPauseResume: () -> Void
    let onRemoveDownload: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onShowReadme) {
                HStack(spacing: 14) {
                    ModelProviderBadge(provider: provider)

                    VStack(alignment: .leading, spacing: 6) {
                        Text(modelName)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)

                        Text(download.modelID)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 6) {
                            if let totalBytes = download.metrics.totalBytes {
                                ModelPill(
                                    title: ByteCountFormatter.string(
                                        fromByteCount: totalBytes,
                                        countStyle: .file
                                    ),
                                    systemImage: "internaldrive"
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Color.clear
                            .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    Spacer(minLength: 12)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help("Show README for \(download.modelID)")
            .accessibilityLabel("Show details for \(download.modelID)")

            ModelDownloadProgressControl(
                progress: download.progress,
                isPaused: download.state == .paused,
                onPauseResume: onPauseResume,
                onRemove: onRemoveDownload
            )
        }
        .padding(14)
        .modelRowBackground(isHighlighted: false)
    }

    private var modelName: String {
        NativFormatting.truncateModelName(
            download.modelID.split(separator: "/").last.map(String.init) ?? download.modelID,
            maxLength: 44
        )
    }
}

private struct IncompleteDownloadRow: View {
    let download: IncompleteModelDownload
    let provider: LocalModelProvider?
    let failure: HuggingFaceDownloadFailure?
    let isReadmeSelected: Bool
    let isDeleting: Bool
    let canDelete: Bool
    let onShowReadme: () -> Void
    let onResume: () -> Void
    let onDelete: () -> Void

    @State private var isConfirmingDeletion = false

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onShowReadme) {
                HStack(spacing: 14) {
                    ModelProviderBadge(provider: provider)
                    details
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .help("Show README for \(download.repoID)")
            .accessibilityLabel("Show details for \(download.repoID)")

            actions
        }
        .padding(14)
        .modelRowBackground(isHighlighted: isReadmeSelected)
        .alert("Delete cache?", isPresented: $isConfirmingDeletion) {
            Button("Delete Cache", role: .destructive, action: onDelete)
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the partially downloaded files for \(download.repoID) from the local Hugging Face cache.")
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(NativFormatting.truncateModelName(modelName(download.repoID), maxLength: 44))
                .font(.body.weight(.semibold))
                .lineLimit(1)

            Text(download.repoID)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if let sizeBytes = download.sizeBytes {
                ModelPill(
                    title: ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file),
                    systemImage: "internaldrive"
                )
            }

            if let failure {
                Text(failure.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(NativStatusTone.warning.color)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var actions: some View {
        if isDeleting {
            ProgressView()
                .controlSize(.small)
                .frame(width: 30, height: 30)
                .help("Deleting cache")
        } else {
            Image(systemName: "circle.lefthalf.filled")
                .font(.system(size: 18))
                .foregroundStyle(NativStatusTone.warning.color)
                .frame(width: 30, height: 30)
                .help("Incomplete download")
                .accessibilityLabel("Incomplete download")

            Menu {
                Button("Finish Download", systemImage: "arrow.down.circle", action: onResume)
                Button("Delete Cache…", systemImage: "trash", role: .destructive) {
                    isConfirmingDeletion = true
                }
                .disabled(!canDelete)
            } label: {
                Image(systemName: "ellipsis")
                    .rotationEffect(.degrees(90))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
                    .accessibilityLabel("Actions for \(download.repoID)")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Download actions")
        }
    }
}

private struct ModelsPinnedSectionHeader: View {
    let title: LocalizedStringKey
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct ActiveDownloadBannerView: View {
    @ObservedObject private var downloadManager = HuggingFaceDownloadManager.shared

    var body: some View {
        if !downloadManager.downloads.isEmpty {
            VStack(spacing: 0) {
                ForEach(downloadManager.downloads) { download in
                    ActiveDownloadBannerRow(
                        download: download,
                        onPauseResume: { toggleDownload(download) },
                        onRemove: { downloadManager.removeDownload(download.modelID) }
                    )
                }
            }
            .background(.regularMaterial)

            Divider()
        }
    }

    private func toggleDownload(_ download: HuggingFaceDownloadManager.ActiveDownload) {
        if download.state == .paused {
            downloadManager.resumeDownload(download.modelID)
        } else {
            downloadManager.pauseDownload(download.modelID)
        }
    }
}

private struct ActiveDownloadBannerRow: View {
    let download: HuggingFaceDownloadManager.ActiveDownload
    let onPauseResume: () -> Void
    let onRemove: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isConfirmingRemoval = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(modelName)
                        .font(.headline)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        Text(statusText)
                            .foregroundStyle(.secondary)
                        Text("·")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("\(percentage)%")
                            .bold()
                            .monospacedDigit()
                    }
                    .font(.subheadline)
                }

                Spacer()

                HStack(spacing: 10) {
                    Button(pauseResumeTitle, systemImage: pauseResumeSymbol, action: onPauseResume)
                        .help(pauseResumeTitle)

                    Button(
                        "Remove Download",
                        systemImage: "xmark",
                        role: .destructive,
                        action: confirmRemoval
                    )
                    .help("Remove download")
                    .confirmationDialog(
                        "Remove download?",
                        isPresented: $isConfirmingRemoval
                    ) {
                        Button("Remove Download", role: .destructive, action: onRemove)
                            .keyboardShortcut(.defaultAction)
                        Button("Keep Download", role: .cancel) {}
                    } message: {
                        Text("The partial download for \(download.modelID) will be removed from the local cache.")
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.large)
            }

            ProgressView(value: displayedProgress)
                .animation(
                    reduceMotion ? nil : .linear(duration: 0.25),
                    value: displayedProgress
                )
                .accessibilityLabel("Download progress")
                .accessibilityValue("\(percentage) percent")
                .progressViewStyle(.linear)
                .tint(download.state == .paused ? .secondary : .accentColor)

            HStack(spacing: 6) {
                Text(byteProgress ?? String(localized: "Calculating download size…"))
                    .monospacedDigit()

                if let speed {
                    Text("·")
                        .accessibilityHidden(true)
                    Text(speed)
                        .monospacedDigit()
                }

                Spacer()
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding()
    }

    private var modelName: String {
        NativFormatting.truncateModelName(
            download.modelID.split(separator: "/").last.map(String.init) ?? download.modelID,
            maxLength: 44
        )
    }

    private var percentage: Int {
        ModelDownloadProgressPresentation.activePercentage(download.progress)
    }

    private var displayedProgress: Double {
        min(max(download.progress, 0), 0.99)
    }

    private var pauseResumeTitle: String {
        download.state == .paused ? String(localized: "Resume download") : String(localized: "Pause download")
    }

    private var pauseResumeSymbol: String {
        download.state == .paused ? "play.fill" : "pause.fill"
    }

    private var byteProgress: String? {
        ModelDownloadProgressPresentation.formattedByteProgress(download.metrics)
    }

    private var speed: String? {
        guard download.state == .downloading, download.phase == .downloading else { return nil }
        return ModelDownloadProgressPresentation.formattedSpeed(download.bytesPerSecond)
    }

    private var statusText: String {
        if download.state == .paused {
            return String(localized: "Paused")
        }
        switch download.phase {
        case .preparing: return String(localized: "Preparing")
        case .downloading: return String(localized: "Downloading")
        case .retrying: return String(localized: "Retrying")
        }
    }

    private func confirmRemoval() {
        isConfirmingRemoval = true
    }
}

private struct HubModelMemoryFitWarning: Equatable {
    let title: String
    let message: String

    var accessibilityText: String {
        "\(title). \(message)"
    }
}

private struct HubModelRow: View, @MainActor Equatable {
    let model: HuggingFaceModel
    let token: String?
    @State private var showsAccessForm = false
    let downloadSizeBytes: Int64?
    let isResolvingSize: Bool
    let isInstalled: Bool
    let isReadmeSelected: Bool
    var badge: String?
    let fit: DiscoverFitReply.Estimate?
    let isDownloading: Bool
    let downloadProgress: Double
    let isDownloadPaused: Bool
    let downloadError: HuggingFaceDownloadFailure?
    let onShowReadme: () -> Void
    let onDownload: () -> Void
    let onPauseResume: () -> Void
    let onRemoveDownload: () -> Void

    static func == (lhs: HubModelRow, rhs: HubModelRow) -> Bool {
        // Actions are intentionally excluded: they do not affect rendering,
        // while closures are recreated whenever the parent view is rebuilt.
        lhs.model == rhs.model
            && lhs.token == rhs.token
            && lhs.downloadSizeBytes == rhs.downloadSizeBytes
            && lhs.isResolvingSize == rhs.isResolvingSize
            && lhs.isInstalled == rhs.isInstalled
            && lhs.isReadmeSelected == rhs.isReadmeSelected
            && lhs.badge == rhs.badge
            && lhs.fit == rhs.fit
            && lhs.isDownloading == rhs.isDownloading
            && lhs.downloadProgress == rhs.downloadProgress
            && lhs.isDownloadPaused == rhs.isDownloadPaused
            && lhs.downloadError == rhs.downloadError
    }

    private var memoryFitWarning: HubModelMemoryFitWarning? {
        guard model.isMLXCatalogEligible, fit == nil else { return nil }
        guard let estimate = LocalModelMemoryEstimate(
            downloadSizeBytes: downloadSizeBytes,
            capabilities: model.capabilities
        ), !estimate.isUsable else {
            return nil
        }
        let required = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: estimate.workingSetBytes),
            countStyle: .memory
        )
        let total = ByteCountFormatter.string(
            fromByteCount: Int64(clamping: estimate.totalMemoryBytes),
            countStyle: .memory
        )
        return HubModelMemoryFitWarning(
            title: String(localized: "May not fit in memory"),
            message: String(localized: "Needs about \(required); this Mac has \(total). Try a smaller or quantized model.")
        )
    }

    private var fitLabel: String? {
        guard let fit, let memory = fit.requiredBytes else { return nil }
        let size = ByteCountFormatter.string(fromByteCount: memory, countStyle: .memory)
        if let count = fit.rankCount, count > 1 {
            return String(localized: "\(count) Macs · ~\(size) RAM")
        }
        return String(localized: "~\(size) RAM")
    }

    var body: some View {
        let sizeLabel = downloadSizeBytes.map {
            ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
        } ?? (isResolvingSize ? String(localized: "Checking size…") : String(localized: "Size unavailable"))
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Button(action: onShowReadme) {
                    HStack(spacing: 14) {
                        ModelProviderBadge(provider: model.provider)

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 7) {
                                Text(modelName(model.id))
                                    .font(.body.weight(.semibold))
                                    .lineLimit(1)
                                if let badge {
                                    ModelPill(title: badge, systemImage: "star", color: .accentColor)
                                }
                                if model.isGated {
                                    ModelPill(title: String(localized: "Gated"), systemImage: "lock")
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .clipped()

                            Text(model.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            HStack(spacing: 6) {
                                if let bits = model.quantizationBits {
                                    ModelPill(title: "\(bits)-bit", systemImage: "cpu")
                                }
                                if let fitLabel {
                                    ModelPill(title: fitLabel, systemImage: "memorychip", color: .green)
                                } else {
                                    ModelPill(
                                        title: NativFormatting.compactCount(model.downloads).display,
                                        systemImage: "arrow.down.circle"
                                    )
                                    ModelPill(
                                        title: NativFormatting.compactCount(model.likes).display,
                                        systemImage: "heart"
                                    )
                                }
                                ModelPill(title: sizeLabel, systemImage: "internaldrive")
                                if let memoryFitWarning {
                                    HubModelMemoryWarningBadge(warning: memoryFitWarning)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .clipped()

                            HStack(spacing: 6) {
                                ForEach(
                                    LocalModelCapability.visibleModelTags.filter(
                                        model.capabilities.contains
                                    ),
                                    id: \.self
                                ) { capability in
                                    CapabilityPill(capability: capability)
                                }
                            }
                            // Keep Discover rows the same height so the mounted page has
                            // stable geometry when capability pills are absent.
                            .frame(maxWidth: .infinity, minHeight: 19, alignment: .leading)
                            .clipped()
                        }
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                        Spacer(minLength: 12)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .help("Show README for \(model.id)")
                .accessibilityLabel("Show details for \(model.id)")
                .accessibilityValue([badge, model.quantizationBits.map { "\($0)-bit" }, fitLabel, sizeLabel]
                    .compactMap { $0 }.joined(separator: ", "))

                if model.support == .unsupported {
                    ModelPill(
                        title: String(localized: "Unsupported"),
                        systemImage: "exclamationmark.triangle.fill",
                        color: .orange
                    )
                    .help("This version of Amsi Nativ can’t run this MLX model. You can still read its model card.")
                } else if let fit, (fit.rankCount ?? 0) > 1, !isDownloading {
                    Button("Use across Macs…", action: onDownload)
                        .disabled(DiscoverSplitChoice(model, estimate: fit) == nil)
                } else if isInstalled {
                    Label("Installed", systemImage: "checkmark.circle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.green)
                        .fixedSize()
                } else if isDownloading {
                    ModelDownloadProgressControl(
                        progress: downloadProgress,
                        isPaused: isDownloadPaused,
                        onPauseResume: onPauseResume,
                        onRemove: onRemoveDownload
                    )
                } else {
                    HubModelDownloadButton(
                        isDisabled: model.isPrivate,
                        help: downloadHelp,
                        action: onDownload
                    )
                }
            }

            if model.isGated, !isInstalled, model.isMLXCatalogEligible {
                Button("Request model access") { showsAccessForm = true }
                    .buttonStyle(.link)
            }
            if let downloadError, model.isMLXCatalogEligible {
                downloadErrorView(downloadError)
            }
        }
        .sheet(isPresented: $showsAccessForm) {
            GatedModelAccessSheet(modelURL: modelHubURL, token: token)
        }
        .padding(14)
        .modelRowBackground(isHighlighted: isReadmeSelected)
    }

    private var downloadHelp: String {
        return model.isGated
            ? String(localized: "Gated models require Hugging Face authentication.")
            : String(localized: "Download to the configured cache")
    }

    @ViewBuilder
    private func downloadErrorView(_ error: HuggingFaceDownloadFailure) -> some View {
        switch error {
        case .gatedRepository:
            VStack(alignment: .leading, spacing: 6) {
                Label(error.localizedDescription, systemImage: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("Request access, then add or update the approved account’s token in Developer and retry.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !model.isGated {
                    Button("Request model access") { showsAccessForm = true }.buttonStyle(.link)
                }
            }
        case let .insufficientSpace(required, available, reservedByOtherDownloads):
            VStack(alignment: .leading, spacing: 6) {
                Label("Not enough disk space", systemImage: "externaldrive.badge.exclamationmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(
                    reservedByOtherDownloads > 0
                        ? "Needs \(Self.bytes(required)) · \(Self.bytes(available)) available · \(Self.bytes(reservedByOtherDownloads)) held by downloads in progress"
                        : "Needs \(Self.bytes(required)) · \(Self.bytes(available)) available"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                Link(destination: URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!) {
                    Label("Open Storage Settings", systemImage: "arrow.up.right")
                        .font(.caption.weight(.semibold))
                }
            }
        case .message:
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .textSelection(.enabled)
        }
    }

    private static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    private var modelHubURL: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "huggingface.co"
        components.path = "/\(model.id)"
        return components.url ?? URL(string: "https://huggingface.co/")!
    }
}

private struct HubModelMemoryWarningBadge: View {
    let warning: HubModelMemoryFitWarning

    @State private var isTooltipPresented = false
    @State private var pendingTooltip: Task<Void, Never>?

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.red)
            )
            .contentShape(Rectangle())
            .onHover(perform: handleHover)
            .popover(isPresented: $isTooltipPresented, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    Label(warning.title, systemImage: "memorychip")
                        .font(.subheadline.weight(.semibold))

                    Text(warning.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 230, alignment: .leading)
                .padding(10)
            }
            .accessibilityLabel("Memory warning")
            .accessibilityValue(warning.accessibilityText)
            .onDisappear {
                pendingTooltip?.cancel()
                pendingTooltip = nil
                isTooltipPresented = false
            }
    }

    private func handleHover(_ isHovering: Bool) {
        pendingTooltip?.cancel()
        pendingTooltip = nil

        guard isHovering else {
            isTooltipPresented = false
            return
        }

        pendingTooltip = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            isTooltipPresented = true
        }
    }
}

/// Avoid the platform bordered-button style inside every Discover row. On
/// macOS that style installs scroll-edge behavior and adds substantial view-list
/// work while the containing scroll view moves.
private struct HubModelDownloadButton: View {
    let isDisabled: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Download", systemImage: "arrow.down.circle")
                .font(.callout.weight(.medium))
                .foregroundStyle(isDisabled ? Color.secondary : Color.white)
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isDisabled ? Color.secondary.opacity(0.12) : Color.accentColor)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(help)
        .accessibilityLabel("Download model")
        .fixedSize()
    }
}

private struct HubPaginationButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let isDisabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.callout.weight(.medium))
                .foregroundStyle(isDisabled ? Color.secondary.opacity(0.55) : Color.primary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.secondary.opacity(isDisabled ? 0.06 : 0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 0.5)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityLabel(title)
        .fixedSize()
    }
}

/// Keeps download progress observation local to the affected row. The parent
/// Discover view remains stable while a download reports progress.
private struct HubModelRowContainer: View, @MainActor Equatable {
    private let downloadManager = HuggingFaceDownloadManager.shared
    @State private var downloadSnapshot: HuggingFaceDownloadManager.RowSnapshot

    @State private var resolvedSize: Int64?
    @State private var resolvedRequest: HubModelSizeResolver.Request?
    @State private var isResolvingSize = true

    private var sizeRequest: HubModelSizeResolver.Request {
        .init(repoID: model.id, revision: model.revision, token: token)
    }

    let token: String?
    let model: HuggingFaceModel
    let isInstalled: Bool
    let isReadmeSelected: Bool
    let badge: String?
    let fit: DiscoverFitReply.Estimate?
    let onShowReadme: () -> Void
    let onDownload: (Int64?) -> Void
    let onPauseResume: () -> Void
    let onRemoveDownload: () -> Void

    init(
        model: HuggingFaceModel,
        token: String?,
        isInstalled: Bool,
        isReadmeSelected: Bool,
        badge: String? = nil,
        fit: DiscoverFitReply.Estimate? = nil,
        onShowReadme: @escaping () -> Void,
        onDownload: @escaping (Int64?) -> Void,
        onPauseResume: @escaping () -> Void,
        onRemoveDownload: @escaping () -> Void
    ) {
        self.model = model
        self.token = token
        self.isInstalled = isInstalled
        self.isReadmeSelected = isReadmeSelected
        self.badge = badge
        self.fit = fit
        self.onShowReadme = onShowReadme
        self.onDownload = onDownload
        self.onPauseResume = onPauseResume
        self.onRemoveDownload = onRemoveDownload
        let request = HubModelSizeResolver.Request(repoID: model.id, revision: model.revision, token: token)
        let cached = HubModelSizeResolver.shared.cachedSize(for: request)
        _resolvedSize = State(initialValue: cached)
        _resolvedRequest = State(initialValue: cached == nil ? nil : request)
        _isResolvingSize = State(initialValue: cached == nil)
        _downloadSnapshot = State(
            initialValue: HuggingFaceDownloadManager.shared.rowSnapshot(for: model.id)
        )
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model == rhs.model
            && lhs.token == rhs.token
            && lhs.isInstalled == rhs.isInstalled
            && lhs.isReadmeSelected == rhs.isReadmeSelected
            && lhs.badge == rhs.badge
            && lhs.fit == rhs.fit
    }

    var body: some View {
        let downloadSizeBytes = resolvedRequest == sizeRequest ? resolvedSize : nil
        HubModelRow(
            model: model,
            token: token,
            downloadSizeBytes: downloadSizeBytes,
            isResolvingSize: resolvedRequest != sizeRequest || isResolvingSize,
            isInstalled: isInstalled,
            isReadmeSelected: isReadmeSelected,
            badge: badge,
            fit: fit,
            isDownloading: downloadSnapshot.isDownloading,
            downloadProgress: downloadSnapshot.progress,
            isDownloadPaused: downloadSnapshot.isPaused,
            downloadError: downloadSnapshot.error,
            onShowReadme: onShowReadme,
            onDownload: {
                onDownload(downloadSizeBytes)
            },
            onPauseResume: onPauseResume,
            onRemoveDownload: onRemoveDownload
        )
        .equatable()
        .task(id: sizeRequest) {
            let request = sizeRequest
            if let cached = HubModelSizeResolver.shared.cachedSize(for: request) {
                if resolvedRequest != request || resolvedSize != cached || isResolvingSize {
                    resolvedRequest = request
                    resolvedSize = cached
                    isResolvingSize = false
                }
                return
            }
            isResolvingSize = true
            resolvedSize = nil
            resolvedRequest = request
            let bytes = await HubModelSizeResolver.shared.resolveSize(
                for: request.repoID, revision: request.revision, token: request.token
            )
            guard !Task.isCancelled else { return }
            resolvedSize = bytes
            isResolvingSize = false
        }
        .onReceive(downloadManager.rowUpdates) { updatedModelID in
            guard updatedModelID == nil || updatedModelID == model.id else { return }
            let snapshot = downloadManager.rowSnapshot(for: model.id)
            guard snapshot != downloadSnapshot else { return }
            downloadSnapshot = snapshot
        }
    }
}

struct ModelDownloadProgressControl: View {
    let progress: Double
    let isPaused: Bool
    let onPauseResume: () -> Void
    let onRemove: () -> Void

    @State private var isHovering = false
    @State private var isConfirmingRemoval = false

    var body: some View {
        ZStack {
            if isHovering {
                HStack(spacing: 6) {
                    ModelDownloadActionButton(
                        title: isPaused ? "Resume download" : "Pause download",
                        systemImage: isPaused ? "play.fill" : "pause.fill",
                        tint: isPaused ? .green : .orange,
                        action: onPauseResume
                    )

                    ModelDownloadActionButton(
                        title: "Remove Download",
                        systemImage: "trash",
                        tint: .red,
                        action: { isConfirmingRemoval = true }
                    )
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                progressRing
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(width: 74, height: 36)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .animation(.snappy(duration: 0.16), value: isHovering)
        .animation(.easeOut(duration: 0.18), value: displayedProgress)
        .help(
            progressDescription
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(progressDescription)
        .accessibilityValue(
            "\(ModelDownloadProgressPresentation.activePercentage(progress)) percent"
        )
        .alert("Remove download?", isPresented: $isConfirmingRemoval) {
            Button("Remove Download", role: .destructive, action: onRemove)
                .keyboardShortcut(.defaultAction)
            Button("Keep Download", role: .cancel) {}
        } message: {
            Text("The partial download will be removed from the local cache.")
        }
    }

    private var displayedProgress: Double {
        ModelDownloadProgressPresentation.ringProgress(progress)
    }

    private var progressRing: some View {
        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.16), lineWidth: 3)

            Circle()
                .trim(from: 0, to: displayedProgress)
                .stroke(
                    isPaused ? Color.orange : Color.accentColor,
                    style: StrokeStyle(lineWidth: 3, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))

            if progress > 0 {
                Text("\(ModelDownloadProgressPresentation.activePercentage(progress))%")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
            } else {
                Image(systemName: isPaused ? "pause.fill" : "arrow.down")
                    .font(.system(size: 9, weight: .bold))
            }
        }
        .frame(width: 34, height: 34)
    }

    private var progressDescription: String {
        if isPaused {
            return String(localized: "Download paused")
        }
        return String(localized: "Downloading \(ModelDownloadProgressPresentation.activePercentage(progress)) percent")
    }
}

private struct ModelDownloadActionButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    let tint: Color
    var isDisabled = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))
                .foregroundStyle(
                    isDisabled
                        ? Color.secondary.opacity(0.45) : (isHovering ? tint : Color.secondary)
                )
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(
                            isHovering && !isDisabled
                                ? tint.opacity(0.13) : Color.secondary.opacity(0.10))
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovering = $0 && !isDisabled }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct ModelProviderBadge: View {
    let provider: LocalModelProvider?
    var isHighlighted = false
    @Environment(\.colorScheme) private var colorScheme

    private var color: Color {
        provider?.modelBadgeColor ?? .secondary
    }

    private var backgroundColor: Color {
        if provider?.needsLightIconBackgroundInDarkMode == true, colorScheme == .dark {
            return Color.white.opacity(0.92)
        }
        if isHighlighted {
            return Color(nsColor: .controlBackgroundColor)
        }
        if provider?.preservesIconColors == true {
            return Color.secondary.opacity(0.10)
        }
        return color.opacity(0.14)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(backgroundColor)

            if let provider, let image = LocalModelProviderIcon.image(for: provider) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(color)
                    .frame(width: 25, height: 25)
                    .accessibilityLabel(provider.displayName)
            } else if let provider {
                Text(provider.monogram)
                    .font(.system(size: provider.monogram.count > 2 ? 9 : 12, weight: .bold))
                    .foregroundStyle(color)
            } else {
                Image(systemName: "cube.transparent.fill")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 46, height: 46)
        .help(provider?.displayName ?? String(localized: "Unknown provider"))
    }
}

private struct ModelPill: View {
    let title: String
    let systemImage: String
    var color: Color = .secondary

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.10)))
            .fixedSize()
    }
}

private struct CapabilityPill: View {
    let capability: LocalModelCapability

    var body: some View {
        ModelPill(title: capability.displayName, systemImage: capability.systemImage)
    }
}

private struct ModelsNotice: View {
    let title: String
    let message: String
    let systemImage: String
    let color: Color
    var onRetry: (() -> Void)? = nil
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            if let onRetry {
                Button("Retry", systemImage: "arrow.clockwise", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.08)))
    }
}

private struct ModelsLoadingState: View {
    let title: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text(title).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 220)
    }
}

private struct ModelsEmptyState: View {
    let systemImage: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey?
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            if let actionTitle {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }
}

private struct ModelRowBackground: ViewModifier {
    let isHighlighted: Bool
    let isHovered: Bool

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(borderColor, lineWidth: borderWidth)
            )
    }

    private var backgroundColor: Color {
        if isHovered {
            return Color.accentColor.opacity(0.08)
        }
        return Color(nsColor: .controlBackgroundColor)
    }

    private var borderColor: Color {
        if isHighlighted {
            return Color.accentColor.opacity(0.90)
        }
        if isHovered {
            return Color.accentColor.opacity(0.40)
        }
        return Color(nsColor: .separatorColor)
    }

    private var borderWidth: CGFloat {
        isHighlighted ? 1.5 : (isHovered ? 1 : 0.5)
    }
}

extension View {
    fileprivate func modelRowBackground(isHighlighted: Bool, isHovered: Bool = false) -> some View {
        modifier(ModelRowBackground(isHighlighted: isHighlighted, isHovered: isHovered))
    }

    fileprivate func modelsListRow(
        top: CGFloat = 5,
        bottom: CGFloat = 5
    ) -> some View {
        padding(.horizontal, 22)
            .padding(.top, top)
            .padding(.bottom, bottom)
    }

}

extension LocalModelCapability {
    fileprivate static let visibleModelTags = allCases.filter { $0 != .text }

    fileprivate static let discoverTaskFilters: [Self] = [
        .text,
        .vision,
        .audio,
        .video,
        .imageGeneration,
        .imageEditing,
        .speechToText,
        .textToSpeech,
        .embeddings,
        .reranking,
    ]

    fileprivate static let discoverFeatureFilters: [Self] = [
        .reasoning,
        .tools,
        .drafter,
    ]

    fileprivate var systemImage: String {
        switch self {
        case .text: "text.alignleft"
        case .vision: "eye"
        case .audio: "waveform"
        case .video: "film"
        case .imageGeneration: "photo.badge.plus"
        case .imageEditing: "photo.on.rectangle.angled"
        case .speechToText: "captions.bubble"
        case .textToSpeech: "speaker.wave.2"
        case .embeddings: "circle.grid.3x3"
        case .reranking: "arrow.up.arrow.down.circle"
        case .reasoning: "brain.fill"
        case .tools: "hammer"
        case .translation: "translate"
        case .drafter: "hare"
        }
    }
}

extension LocalModelProvider {
    fileprivate var modelBadgeColor: Color {
        switch self {
        case .recursiveSI:
            .primary
        case .google:
            .primary
        case .openAI:
            .primary
        case .meta:
            Color(red: 0 / 255, green: 129 / 255, blue: 251 / 255)
        case .mistral:
            .primary
        case .qwen:
            Color(red: 0 / 255, green: 46 / 255, blue: 254 / 255)
        case .microsoft:
            .primary
        case .cohere:
            .primary
        case .deepSeek:
            Color(red: 79 / 255, green: 112 / 255, blue: 255 / 255)
        case .ai2:
            Color(red: 255 / 255, green: 103 / 255, blue: 170 / 255)
        case .openBMB:
            Color(red: 68 / 255, green: 119 / 255, blue: 255 / 255)
        case .openMOSS:
            .primary
        case .poolside:
            .primary
        case .prismML:
            .primary
        case .blackForestLabs:
            .primary
        case .nvidia:
            Color(red: 118 / 255, green: 185 / 255, blue: 0 / 255)
        case .apple:
            .primary
        case .ibm:
            Color(red: 15 / 255, green: 98 / 255, blue: 254 / 255)
        case .liquidAI:
            .primary
        case .zAI:
            .primary
        case .inclusionAI:
            .primary
        case .miniMax:
            .primary
        case .baidu:
            .primary
        case .moonshotAI:
            .primary
        case .stabilityAI:
            .primary
        case .thinkingMachines:
            .primary
        case .meituanLongCat:
            .primary
        case .huggingFace:
            .primary
        case .stepFun:
            .primary
        case .internLM:
            .primary
        case .gradium:
            .primary
        }
    }
}

private func modelName(_ repoID: String) -> String {
    repoID.split(separator: "/").last.map(String.init) ?? repoID
}

private func compactContextSize(_ value: Int) -> String {
    let million = 1024 * 1024
    if value >= million, value.isMultiple(of: million) { return "\(value / million)M" }
    if value >= 1024, value.isMultiple(of: 1024) { return "\(value / 1024)K" }
    return NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
}

#Preview {
    ModelsView(model: .init(), page: ModelsPageState(), showsConfiguration: .constant(true))
        .frame(width: 850, height: 680)
}
