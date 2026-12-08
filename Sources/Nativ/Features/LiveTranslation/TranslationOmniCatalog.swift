import Combine
import Foundation

/// An omni model for Translate: an MLX build that hears and speaks, found on Hugging Face.
struct TranslationOmniModel: Codable, Equatable, Identifiable, Sendable {
    let repository: String
    let revision: String
    let downloads: Int
    let license: String?
    /// Per precision, the files of one MLX model folder.
    let artifacts: [String: [TranslationModelArtifact]]

    var id: String { repository }
    var isUncensored: Bool { TranslationOmniCatalog.isUncensored(repository) }
    var quantizations: [String] { TranslationOmniCatalog.quantizationOrder.filter { artifacts[$0] != nil } }
    var model: TranslationModelManifest.Model { .init(repository: repository, revision: revision, artifacts: artifacts) }
}

/// Finds omni models the bundled MLX runtime can run with speech out. Only LFM3-Omni builds qualify: the
/// speech helper speaks through LFM3's speech codec and was measured with LFM3-Omni's prompts and no other.
/// Uncensored builds (abliterated, heretic, uncensored) come first, as for the app's language models.
struct TranslationOmniCatalog: Sendable {
    /// MLX precisions, the default first. A repository holds one folder per precision, or names its own.
    static let quantizationOrder = ["8bit", "6bit", "5bit", "4bit", "bf16"]
    static let searchTerms = ["LFM3", "omni"]
    /// Where a model keeps its speech codec. Without one it only listens, like LFM3-VL.
    static let codecFolders = ["audio_tokenizer", "audio_detokenizer"]

    var fetch: @Sendable (URL) async throws -> Data = TranslationOmniCatalog.download

    static func isUncensored(_ repository: String) -> Bool {
        repository.range(of: "abliter|heretic|uncensor", options: [.regularExpression, .caseInsensitive]) != nil
    }

    struct Listing: Decodable {
        let id: String
        let sha: String?
        let downloads: Int
        let isPrivate: Bool
        let isGated: Bool
        let files: [String]
        let license: String?

        private enum Keys: String, CodingKey { case id, sha, downloads, `private`, gated, siblings, cardData }
        private enum CardKeys: String, CodingKey { case license, license_name }
        private struct Sibling: Decodable { let rfilename: String }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            sha = try? values.decode(String.self, forKey: .sha)
            downloads = (try? values.decode(Int.self, forKey: .downloads)) ?? 0
            isPrivate = (try? values.decode(Bool.self, forKey: .private)) ?? false
            // "gated" is false, or a string such as "auto" or "manual".
            isGated = (try? values.decode(Bool.self, forKey: .gated)) ?? ((try? values.decode(String.self, forKey: .gated)) != nil)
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
            let blobId: String?
            let lfs: LFS?
        }
        let sha: String
        let siblings: [File]
    }

    static func isCandidate(_ listing: Listing) -> Bool {
        let name = listing.id.lowercased()
        return !listing.isPrivate && !listing.isGated && listing.sha?.count == 40 && name.contains("lfm3")
            && name.contains("omni") && !name.contains("d1-omni")
            && listing.files.contains { file in codecFolders.contains { file.hasSuffix($0 + "/model.safetensors") } }
    }

    /// Precision names as separate tokens, so "4bit" does not match "24bit".
    static func names(_ quantization: String, in name: String) -> Bool {
        name.range(of: "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: quantization) + "(?![A-Za-z0-9])",
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// What the helper loads from a model folder: its JSON, chat template and weights, and those of the
    /// speech codec. Scripts and notes in the repository are never fetched. nil when the folder is no whole model.
    static func files(in folder: String, of blobs: Blobs) -> [TranslationModelArtifact]? {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var found: [TranslationModelArtifact] = []
        for file in blobs.siblings where file.rfilename.hasPrefix(prefix) {
            let parts = file.rfilename.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
            let kind = parts.last?.split(separator: ".").last.map(String.init) ?? ""
            guard parts.count == 1 && ["json", "jinja", "safetensors"].contains(kind)
                    || parts.count == 2 && codecFolders.contains(String(parts[0])) && ["json", "safetensors"].contains(kind)
            else { continue }
            guard let digest = file.lfs?.sha256 ?? file.blobId, let size = file.lfs?.size ?? file.size else { return nil }
            let artifact = TranslationModelArtifact(filename: file.rfilename, size: size, digest: digest)
            guard (try? artifact.validate()) != nil else { return nil }
            found.append(artifact)
        }
        let names = Set(found.map { String($0.filename.dropFirst(prefix.count)) })
        let whole = names.contains("config.json") && names.contains("tokenizer.json")
            && names.contains { !$0.contains("/") && $0.hasSuffix(".safetensors") }
            && codecFolders.contains { names.contains($0 + "/config.json") && names.contains($0 + "/model.safetensors") }
        return whole ? found : nil
    }

    static func model(listing: Listing, blobs: Blobs) -> TranslationOmniModel? {
        var artifacts: [String: [TranslationModelArtifact]] = [:]
        // One folder per precision, or else the whole repository at the precision its name gives.
        for quantization in quantizationOrder { artifacts[quantization] = files(in: quantization, of: blobs) }
        if artifacts.isEmpty, let quantization = quantizationOrder.first(where: { names($0, in: listing.id) }) {
            artifacts[quantization] = files(in: "", of: blobs)
        }
        let found = TranslationOmniModel(repository: listing.id, revision: blobs.sha, downloads: listing.downloads,
                                         license: listing.license, artifacts: artifacts)
        return (try? found.model.validate()) == nil ? nil : found
    }

    static func ranked(_ models: [TranslationOmniModel]) -> [TranslationOmniModel] {
        models.sorted { ($0.isUncensored ? 0 : 1, -$0.downloads, $0.repository) < ($1.isUncensored ? 0 : 1, -$1.downloads, $1.repository) }
    }

    /// Two searches plus one file list per candidate (at most `limit`), about 14 requests.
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
        components.queryItems = [.init(name: "search", value: term), .init(name: "filter", value: "mlx"),
                                 .init(name: "sort", value: "downloads"), .init(name: "direction", value: "-1"),
                                 .init(name: "limit", value: "100")]
            + ["siblings", "gated", "private", "downloads", "sha", "cardData"]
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
