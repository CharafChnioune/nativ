import Combine
import Foundation

/// An omni model for Translate: a GGUF build that hears and speaks, found on Hugging Face.
struct TranslationOmniModel: Codable, Equatable, Identifiable, Sendable {
    let repository: String
    let revision: String
    let downloads: Int
    let license: String?
    /// Model files by precision, plus "projector" (the audio projector the model speaks through).
    let artifacts: [String: TranslationModelArtifact]

    var id: String { repository }
    var isUncensored: Bool { TranslationOmniCatalog.isUncensored(repository) }
    var quantizations: [String] { TranslationOmniCatalog.quantizationOrder.filter { artifacts[$0] != nil } }
    var model: TranslationModelManifest.Model { .init(repository: repository, revision: revision, artifacts: artifacts) }
    func bytes(_ quantization: String) -> Int64? {
        guard let model = artifacts[quantization], let projector = artifacts["projector"] else { return nil }
        return model.size + projector.size
    }
}

/// Finds omni models the bundled llama.cpp can run with speech out. Only LFM3 builds qualify: the helper
/// speaks through LFM3's audio projector and no other (Qwen-Omni and others only listen there).
/// Uncensored builds (abliterated, heretic, uncensored) come first, as for the app's language models.
struct TranslationOmniCatalog: Sendable {
    static let quantizationOrder = ["Q8_0", "Q6_K", "Q5_K_M", "Q4_K_M", "Q4_0", "F16", "BF16"]
    static let projectorOrder = ["Q8_0", "F16", "BF16", "Q6_K", "Q4_K_M"]
    static let searchTerms = ["LFM3", "omni", "audio"]
    /// Tasks that mean the model cannot speak back, such as LFM3-VL or the d1 decision models.
    static let silentTasks: Set<String> = ["image-text-to-text", "audio-text-to-text", "text-generation", "image-to-text"]

    var fetch: @Sendable (URL) async throws -> Data = TranslationOmniCatalog.download

    static func isUncensored(_ repository: String) -> Bool {
        repository.range(of: "abliter|heretic|uncensor", options: [.regularExpression, .caseInsensitive]) != nil
    }

    struct Listing: Decodable {
        let id: String
        let sha: String?
        let downloads: Int
        let pipelineTag: String?
        let isPrivate: Bool
        let isGated: Bool
        let architecture: String?
        let files: [String]
        let license: String?

        private enum Keys: String, CodingKey { case id, sha, downloads, pipeline_tag, `private`, gated, gguf, siblings, cardData }
        private enum CardKeys: String, CodingKey { case license, license_name }
        private struct GGUF: Decodable { let architecture: String? }
        private struct Sibling: Decodable { let rfilename: String }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            sha = try? values.decode(String.self, forKey: .sha)
            downloads = (try? values.decode(Int.self, forKey: .downloads)) ?? 0
            pipelineTag = try? values.decode(String.self, forKey: .pipeline_tag)
            isPrivate = (try? values.decode(Bool.self, forKey: .private)) ?? false
            // "gated" is false, or a string such as "auto" or "manual".
            isGated = (try? values.decode(Bool.self, forKey: .gated)) ?? ((try? values.decode(String.self, forKey: .gated)) != nil)
            architecture = (try? values.decode(GGUF.self, forKey: .gguf))?.architecture
            files = ((try? values.decode([Sibling].self, forKey: .siblings)) ?? []).map(\.rfilename)
            let card = try? values.nestedContainer(keyedBy: CardKeys.self, forKey: .cardData)
            license = (try? card?.decode(String.self, forKey: .license_name)) ?? (try? card?.decode(String.self, forKey: .license))
        }
    }

    struct Blobs: Decodable {
        struct File: Decodable {
            struct LFS: Decodable { let sha256: String?; let size: Int64? }
            let rfilename: String
            let size: Int64?
            let lfs: LFS?
        }
        let sha: String
        let siblings: [File]
    }

    static func isCandidate(_ listing: Listing) -> Bool {
        let name = listing.id.lowercased()
        guard !listing.isPrivate, !listing.isGated, listing.sha?.count == 40, listing.architecture == "lfm3",
              name.contains("omni") || name.contains("audio"), !name.contains("d1-omni"),
              !silentTasks.contains(listing.pipelineTag ?? "") else { return false }
        let ggufs = listing.files.map { $0.lowercased() }.filter { $0.hasSuffix(".gguf") }
        return ggufs.contains { $0.contains("mmproj") } && ggufs.contains { !$0.contains("mmproj") }
    }

    /// Precision names as separate tokens, so "F16" does not match "BF16".
    static func names(_ quantization: String, in filename: String) -> Bool {
        filename.range(of: "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: quantization) + "(?![A-Za-z0-9])",
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func model(listing: Listing, blobs: Blobs) -> TranslationOmniModel? {
        let ggufs = blobs.siblings.filter { $0.rfilename.lowercased().hasSuffix(".gguf") && !$0.rfilename.contains("/") }
        let weights = ggufs.filter { !$0.rfilename.lowercased().contains("mmproj") }
        let projectors = ggufs.filter { $0.rfilename.lowercased().contains("mmproj") }
        // Two files with one precision means two different models in one repository: skip that precision.
        func unique(_ files: [Blobs.File], _ quantization: String) -> Blobs.File? {
            let matches = files.filter { names(quantization, in: $0.rfilename) }
            return matches.count == 1 ? matches[0] : nil
        }
        func artifact(_ file: Blobs.File) -> TranslationModelArtifact? {
            guard let sha256 = file.lfs?.sha256, let size = file.lfs?.size ?? file.size else { return nil }
            let artifact = TranslationModelArtifact(filename: file.rfilename, size: size, sha256: sha256)
            return (try? artifact.validate()) == nil ? nil : artifact
        }
        var artifacts: [String: TranslationModelArtifact] = [:]
        for quantization in quantizationOrder {
            if let file = unique(weights, quantization), let found = artifact(file) { artifacts[quantization] = found }
        }
        let projector = projectorOrder.lazy.compactMap { unique(projectors, $0) }.first ?? (projectors.count == 1 ? projectors[0] : nil)
        guard !artifacts.isEmpty, let projector, let projectorArtifact = artifact(projector) else { return nil }
        artifacts["projector"] = projectorArtifact
        let found = TranslationOmniModel(repository: listing.id, revision: blobs.sha, downloads: listing.downloads,
                                         license: listing.license, artifacts: artifacts)
        return (try? found.model.validate()) == nil ? nil : found
    }

    static func ranked(_ models: [TranslationOmniModel]) -> [TranslationOmniModel] {
        models.sorted { ($0.isUncensored ? 0 : 1, -$0.downloads, $0.repository) < ($1.isUncensored ? 0 : 1, -$1.downloads, $1.repository) }
    }

    /// Three searches plus one file list per candidate (at most `limit`), about 15 requests.
    func scan(limit: Int = 12) async throws -> [TranslationOmniModel] {
        var listings: [String: Listing] = [:]
        for term in Self.searchTerms {
            let data = try await fetch(Self.listingURL(term))
            for listing in try JSONDecoder().decode([Listing].self, from: data) where Self.isCandidate(listing) {
                listings[listing.id] = listing
            }
        }
        let candidates = listings.values
            .sorted { (Self.isUncensored($0.id) ? 0 : 1, -$0.downloads) < (Self.isUncensored($1.id) ? 0 : 1, -$1.downloads) }
            .prefix(limit)
        var models: [TranslationOmniModel] = []
        for listing in candidates {
            guard let sha = listing.sha else { continue }
            let data: Data
            // A repository whose page is refused is skipped. A lost connection fails the scan instead,
            // so a half-fetched list never replaces the previous one.
            do { data = try await fetch(Self.blobsURL(listing.id, revision: sha)) }
            catch let error as URLError where error.code == .badServerResponse { continue }
            guard let blobs = try? JSONDecoder().decode(Blobs.self, from: data),
                  let model = Self.model(listing: listing, blobs: blobs) else { continue }
            models.append(model)
        }
        return Self.ranked(models)
    }

    static func listingURL(_ term: String) -> URL {
        var components = URLComponents(string: "https://huggingface.co/api/models")!
        components.queryItems = [.init(name: "search", value: term), .init(name: "filter", value: "gguf"),
                                 .init(name: "sort", value: "downloads"), .init(name: "direction", value: "-1"),
                                 .init(name: "limit", value: "100")]
            + ["gguf", "siblings", "pipeline_tag", "gated", "private", "downloads", "sha", "cardData"]
                .map { .init(name: "expand[]", value: $0) }
        return components.url!
    }

    static func blobsURL(_ repository: String, revision: String) -> URL {
        URL(string: "https://huggingface.co/api/models/\(repository)/revision/\(revision)?blobs=true")!
    }

    static let download: @Sendable (URL) async throws -> Data = { url in
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}

/// The scanned list, kept in Application Support and refreshed at most daily.
@MainActor
final class TranslationOmniModels: ObservableObject {
    @Published private(set) var models: [TranslationOmniModel] = []
    @Published private(set) var refreshedAt: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var failed = false
    private let catalog: TranslationOmniCatalog
    private let url: URL
    private struct Saved: Codable { let refreshedAt: Date; let models: [TranslationOmniModel] }

    init(catalog: TranslationOmniCatalog = .init(),
         url: URL = NativBuildIdentity.applicationSupportDirectory().appendingPathComponent("TranslationOmniModels.json")) {
        self.catalog = catalog
        self.url = url
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            models = saved.models
            refreshedAt = saved.refreshedAt
        }
    }

    func refreshIfStale(now: Date = .init()) async {
        if refreshedAt.map({ now.timeIntervalSince($0) > 86_400 }) ?? true { await refresh() }
    }

    /// A failed scan keeps the previous list.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let found = try await catalog.scan()
            let now = Date()
            models = found; refreshedAt = now; failed = false
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(Saved(refreshedAt: now, models: found)) { try? data.write(to: url, options: .atomic) }
        } catch { failed = !Task.isCancelled } // leaving the page cancels the scan; that is not a failure
    }
}
