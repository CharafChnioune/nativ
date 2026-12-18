import Foundation
import Observation

enum DiscoverFitFilter: String, CaseIterable, Identifiable {
    case all, local, split

    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: String(localized: "All MLX models")
        case .local: String(localized: "Fits this Mac")
        case .split: String(localized: "Fits across Macs")
        }
    }
}

extension HuggingFaceModel {
    // Hub tags are a coarse prefilter. Only the server can confirm the pinned layout and rank budgets.
    var maySupportDistributedChat: Bool {
        guard NemoChonkNano(rawValue: id) == nil else { return false }
        guard capabilities.isDisjoint(with: [.drafter, .reranking, .embeddings, .speechToText, .textToSpeech,
                                             .imageGeneration, .imageEditing]) else { return false }
        if let type = supportConfiguration?.modelType?.lowercased(), !type.isEmpty {
            return Self.distributedFamilies.contains(type)
        }
        // A missing model_type isn't evidence against a split. The server will check config.json.
        return true
    }

    func matchesDiscoverFilters(capabilities: Set<LocalModelCapability>, access: HubAccessFilter,
                                bits: Int?, fit: DiscoverFitFilter, hasQuery: Bool) -> Bool {
        guard isMLXCatalogEligible || (hasQuery && fit == .all && isMLXSearchResult),
              bits == nil || bits == quantizationBits,
              fit != .split || maySupportDistributedChat,
              HuggingFaceCapabilityFilter.matches(self, capabilities: capabilities) else { return false }
        switch access {
        case .all: return true
        case .open: return !isGated && !isPrivate
        case .gated: return isGated
        }
    }
}

struct DiscoverCandidate: Hashable {
    let repo: String
    let revision: String?

    init(_ model: HuggingFaceModel) {
        repo = model.id
        revision = model.revision
    }
}

struct DiscoverFitQuery: Hashable {
    let mode: DiscoverFitFilter
    let candidates: [DiscoverCandidate]
    let peers: [String]
    let serverRunning: Bool
    let sharing: Bool
    let refresh: Int

    static let contextTokens = 4096

    var blocker: String? {
        guard mode != .all else { return nil }
        guard serverRunning else { return String(localized: "Start the local server to check which models fit.") }
        if mode == .split && (!sharing || peers.isEmpty) {
            return String(localized: "Pair another online Mac in Developer → MLX over Tailscale to check distributed models.")
        }
        return nil
    }
}

struct DiscoverFitReply: Decodable {
    struct Estimate: Decodable, Equatable {
        let state: String
        let requiredBytes: Int64?
        let rankCount: Int?
        var downloadBytes: Int64? = nil
    }
    struct Result: Decodable {
        let repo: String
        let revision: String?
        let local: Estimate?
        let split: Estimate?
    }
    let results: [Result]
}

struct DiscoverSplitChoice: Identifiable {
    let id: String
    let revision: String
    let missing: Int64

    init?(_ model: HuggingFaceModel, estimate: DiscoverFitReply.Estimate?) {
        guard model.isMLXCatalogEligible, model.maySupportDistributedChat,
              let revision = model.revision, revision.count == 40,
              revision.allSatisfy({ "0123456789abcdef".contains($0) }),
              let estimate, estimate.state == "fits", (estimate.rankCount ?? 0) > 1,
              let missing = estimate.downloadBytes, missing >= 0 else { return nil }
        id = model.id
        self.revision = revision
        self.missing = missing
    }

    var message: String {
        let size = ByteCountFormatter.string(fromByteCount: missing, countStyle: .file)
        let detail = String(localized: "About \(size) of model files are missing. Allow downloads for this revision on first use and set chat routing to Distributed. You can revoke approval in Developer.")
        return "\(id)\n\(revision)\n\n\(detail)"
    }
}

extension AmsiNetwork {
    func discoverFit(_ candidates: [DiscoverCandidate], mode: DiscoverFitFilter) async throws -> DiscoverFitReply {
        struct Input: Encodable {
            let repos: [String]
            let revisions: [String: String]
            let mode: String
            let contextTokens: Int
        }
        var revisions: [String: String] = [:]
        for item in candidates { revisions[item.repo] = item.revision }
        let input = Input(repos: candidates.map(\.repo), revisions: revisions, mode: mode.rawValue,
                          contextTokens: DiscoverFitQuery.contextTokens)
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try await request("discover-fit", body: encoder.encode(input))
    }
}

/// A fit belongs to an exact repository revision and a live set of Macs, never a model family.
@MainActor @Observable
final class DiscoverFitChecks {
    typealias Lookup = ([DiscoverCandidate], DiscoverFitFilter) async throws -> DiscoverFitReply
    private(set) var query: DiscoverFitQuery?
    private(set) var matches = [DiscoverCandidate: DiscoverFitReply.Estimate]()
    private(set) var checking = false
    private(set) var unknown = 0

    func reset() {
        query = nil
        matches.removeAll()
        unknown = 0
        checking = false
    }

    func check(_ input: DiscoverFitQuery, lookup: Lookup) async {
        guard !Task.isCancelled else { return }
        let first = query != input
        query = input
        if first {
            matches.removeAll()
            unknown = 0
        }
        guard input.mode != .all, input.blocker == nil, !input.candidates.isEmpty else {
            checking = false
            return
        }
        checking = true
        defer { if query == input && !Task.isCancelled { checking = false } }
        var confirmed = [DiscoverCandidate: DiscoverFitReply.Estimate]()
        var indeterminate = 0
        // Publish the first results progressively and replace old estimates atomically on refresh.
        let batchSize = input.mode == .split ? 3 : 6
        for offset in stride(from: 0, to: input.candidates.count, by: batchSize) {
            guard !Task.isCancelled, query == input else { return }
            let batch = Array(input.candidates[offset...].prefix(batchSize))
            let response = try? await lookup(batch, input.mode)
            guard !Task.isCancelled, query == input else { return }
            for item in batch {
                guard let result = response?.results.first(where: { $0.repo == item.repo }),
                      let revision = result.revision, !revision.isEmpty,
                      item.revision == nil || revision == item.revision,
                      let estimate = input.mode == .local ? result.local : result.split else {
                    indeterminate += 1
                    continue
                }
                if estimate.state == "does_not_fit" { continue }
                guard estimate.state == "fits", let bytes = estimate.requiredBytes, bytes > 0 else {
                    indeterminate += 1
                    continue
                }
                if input.mode == .split {
                    guard item.revision != nil, let ranks = estimate.rankCount, ranks >= 2,
                          ranks <= input.peers.count + 1 else {
                        indeterminate += 1
                        continue
                    }
                }
                confirmed[item] = estimate
            }
            if first {
                matches = confirmed
                unknown = indeterminate
            }
        }
        matches = confirmed
        unknown = indeterminate
    }
}
