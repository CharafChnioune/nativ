import SwiftUI

enum ModelsPageSection: String, CaseIterable, Identifiable {
    case installed = "Installed"
    case discover = "Discover"

    var id: String { rawValue }
}

enum HubAccessFilter: String, CaseIterable, Identifiable {
    case all = "All access"
    case open = "Open models"
    case gated = "Gated models"

    var id: String { rawValue }
}

enum ModelsTypeFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case language = "Language"
    case image = "Image"
    case speech = "Speech"
    case embeddings = "Embeddings"
    case reranking = "Reranking"

    var id: String { rawValue }

    func matches(_ capabilities: Set<LocalModelCapability>) -> Bool {
        switch self {
        case .all:
            true
        case .language:
            capabilities.contains(.text) && !capabilities.contains(.reranking)
        case .image:
            !capabilities.isDisjoint(with: [.imageGeneration, .imageEditing])
        case .speech:
            !capabilities.isDisjoint(with: [.audio, .speechToText, .textToSpeech])
        case .embeddings:
            capabilities.contains(.embeddings)
        case .reranking:
            capabilities.contains(.reranking)
        }
    }

}

struct HubSearchTaskID: Hashable {
    let section: ModelsPageSection
    let query: String
    let sort: HuggingFaceModelSort
    let direction: HuggingFaceSortDirection
    let capabilities: Set<LocalModelCapability>
    let access: HubAccessFilter
    let bits: Int?
    let fitFilter: DiscoverFitFilter
    let authenticationToken: String?
}

struct ModelReadmeSelection: Equatable {
    let repoID: String
    let provider: LocalModelProvider?
    let localSnapshotURL: URL?
}

@MainActor
@Observable
final class ModelsPageState {
    let localLibrary = LocalModelLibrary()
    let hubLibrary = HuggingFaceModelLibrary()
    let readmeStore = HuggingFaceModelReadmeStore()
    var installedScrollID: String?
    var discoverScrollID: String?
    var linkedDetailsID: String?
    var section: ModelsPageSection = .installed
    var renderedSection: ModelsPageSection = .installed
    var typeFilter: ModelsTypeFilter = .all
    var searchQuery = ""
    var hubSort: HuggingFaceModelSort = .trending
    var hubSortDirection: HuggingFaceSortDirection = .descending
    var hubCapabilityFilters = Set<LocalModelCapability>()
    var hubAccessFilter: HubAccessFilter = .all
    var fitFilter: DiscoverFitFilter = .all
    var quantizationBits: Int?
    var fitRefresh = 0
    let fitChecks = DiscoverFitChecks()
    var handledSpeechModelDiscoveryRequest = 0
    var handledImageModelDiscoveryRequest = 0
    var handledModelDiscoveryRequest = 0
    var handledDrafterModelDiscoveryRequest = 0
    var lastStartedHubSearchTaskID: HubSearchTaskID?
    var readmeSelection: ModelReadmeSelection?
}
