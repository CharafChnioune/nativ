import Foundation

/// Only typed generation parameters cross the model-card boundary. A README is never a prompt or code.
struct ModelCardDefaults: Codable, Equatable, Sendable {
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repetitionPenalty: Double?
    var presencePenalty: Double?
    var frequencyPenalty: Double?
    var maxOutputTokens: Int?
    var reasoningEffort: String?
    var typicalP: Double?
    var topNSigma: Double?
    var pLess: Bool?
    var repetitionContextSize: Int?
    var presenceContextSize: Int?
    var frequencyContextSize: Int?

    static func load(
        modelID: String, snapshot: URL?, thinking: Bool, allowNetwork: Bool = true
    ) async -> Self {
        let key = CardCache.Key(id: modelID, snapshot: snapshot, allowNetwork: allowNetwork)
        let pair = await CardCache.shared.load(key)
        return thinking ? pair.on : pair.off
    }

    static func cached(modelID: String, snapshot: URL?, thinking: Bool) async -> Self? {
        let key = CardCache.Key(id: modelID, snapshot: snapshot, allowNetwork: true)
        guard let pair = await CardCache.shared.cached(key) else { return nil }
        return thinking ? pair.on : pair.off
    }

    /// Peer catalogs are decoded independently of the local model card parser.
    var validated: Self {
        var result = Self()
        result.pLess = pLess
        if let typicalP { result.set("typical_p", typicalP) }
        if let topNSigma { result.set("top_n_sigma", topNSigma) }
        if let repetitionContextSize { result.set("repetition_context_size", Double(repetitionContextSize)) }
        if let presenceContextSize { result.set("presence_context_size", Double(presenceContextSize)) }
        if let frequencyContextSize { result.set("frequency_context_size", Double(frequencyContextSize)) }
        if let temperature { result.set("temperature", temperature) }
        if let topP { result.set("top_p", topP) }
        if let topK { result.set("top_k", Double(topK)) }
        if let minP { result.set("min_p", minP) }
        if let repetitionPenalty { result.set("repetition_penalty", repetitionPenalty) }
        if let presencePenalty { result.set("presence_penalty", presencePenalty) }
        if let frequencyPenalty { result.set("frequency_penalty", frequencyPenalty) }
        if let maxOutputTokens { result.set("max_output_tokens", Double(maxOutputTokens)) }
        if let reasoningEffort, reasoningEffort.wholeMatch(of: /minimal|low|medium|high|xhigh|max/) != nil {
            result.reasoningEffort = reasoningEffort
        }
        return result
    }

    fileprivate static func validID(_ id: String) -> Bool {
        guard id.utf8.count <= 193, !id.lowercased().hasPrefix("external/"),
              !id.contains(".."), !id.contains("--"), !id.hasSuffix(".git") else { return false }
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy {
            $0.wholeMatch(of: /[a-zA-Z0-9_](?:[a-zA-Z0-9_.\-]{0,94}[a-zA-Z0-9_])?/) != nil
        }
    }

    fileprivate mutating func fill(from fallback: Self) {
        temperature = temperature ?? fallback.temperature
        topP = topP ?? fallback.topP
        topK = topK ?? fallback.topK
        minP = minP ?? fallback.minP
        repetitionPenalty = repetitionPenalty ?? fallback.repetitionPenalty
        presencePenalty = presencePenalty ?? fallback.presencePenalty
        frequencyPenalty = frequencyPenalty ?? fallback.frequencyPenalty
        maxOutputTokens = maxOutputTokens ?? fallback.maxOutputTokens
        reasoningEffort = reasoningEffort ?? fallback.reasoningEffort
        typicalP = typicalP ?? fallback.typicalP
        topNSigma = topNSigma ?? fallback.topNSigma
        pLess = pLess ?? fallback.pLess
        repetitionContextSize = repetitionContextSize ?? fallback.repetitionContextSize
        presenceContextSize = presenceContextSize ?? fallback.presenceContextSize
        frequencyContextSize = frequencyContextSize ?? fallback.frequencyContextSize
    }

    fileprivate mutating func set(_ key: String, _ value: Double) {
        guard value.isFinite else { return }
        let name = key.filter(\.isLetter).lowercased()
        switch name {
        case "typicalp": if value > 0 && value <= 1 { typicalP = value }
        case "topnsigma": if (0...10).contains(value) { topNSigma = value }
        case "repetitioncontextsize": if (1...1_048_576).contains(value) { repetitionContextSize = Int(exactly: value) }
        case "presencecontextsize": if (1...1_048_576).contains(value) { presenceContextSize = Int(exactly: value) }
        case "frequencycontextsize": if (1...1_048_576).contains(value) { frequencyContextSize = Int(exactly: value) }
        case "temperature", "temp": if (0...2).contains(value) { temperature = value }
        case "topp": if value > 0 && value <= 1 { topP = value }
        case "topk": if (0...10_000).contains(value) { topK = Int(exactly: value) }
        case "minp": if (0...1).contains(value) { minP = value }
        case "repetitionpenalty": if value > 0 && value <= 4 { repetitionPenalty = value }
        case "presencepenalty": if (-2...2).contains(value) { presencePenalty = value }
        case "frequencypenalty": if (-2...2).contains(value) { frequencyPenalty = value }
        case "maxoutputtokens", "maxoutputlength": if (1...16_777_216).contains(value) { maxOutputTokens = Int(exactly: value) }
        default: break
        }
    }

    fileprivate static func configuration(_ json: Data?) -> Self {
        guard let json, let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return Self()
        }
        var result = Self()
        for object in [root, root["generation_config"] as? [String: Any] ?? [:]] {
            if let flag = object["p_less"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
                result.pLess = flag.boolValue
            }
            for key in ["temperature", "top_p", "top_k", "min_p", "repetition_penalty",
                        "top_n_sigma", "typical_p", "presence_context_size", "frequency_context_size", "repetition_context_size",
                        "presence_penalty", "frequency_penalty", "max_output_tokens", "max_output_length"] {
                if let number = object[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                    result.set(key, number.doubleValue)
                }
            }
            if let effort = object["reasoning_effort"] as? String,
               effort.wholeMatch(of: /minimal|low|medium|high|xhigh|max/) != nil {
                result.reasoningEffort = effort
            }
            if let sample = object["do_sample"] as? NSNumber, CFGetTypeID(sample) == CFBooleanGetTypeID(),
               !sample.boolValue { result.temperature = 0 }
        }
        return result
    }
}

private struct CardRecommendations {
    var baseID: String?
    var general = ModelCardDefaults()
    var on = ModelCardDefaults()
    var off = ModelCardDefaults()

    private static func modeLabel(_ label: String) -> Bool? {
        switch label.filter(\.isLetter) {
        case "thinking", "thinkingmode", "reasoning", "enabled", "on": true
        case "nonthinking", "nonthinkingmode", "instruct", "instructmode", "disabled", "off": false
        default: nil
        }
    }

    /// Either the rows or the columns may label the two modes. Only use numeric cells
    /// with an unambiguous heading so one mode never borrows the other mode's values.
    private mutating func applyTableRow(_ cells: [String], columns: [String]) {
        guard let label = cells.first, columns.count == cells.count else { return }
        let byMode = columns[0] == "mode"
        for index in cells.indices.dropFirst() {
            guard let number = Double(cells[index]) else { continue }
            let modeName = byMode ? label : columns[index]
            let key = byMode ? columns[index] : label
            var value = ModelCardDefaults()
            value.set(key, number)
            switch Self.modeLabel(modeName) {
            case true: on.fill(from: value)
            case false: off.fill(from: value)
            case nil:
                if ["general", "default", "value", "recommended", "recommended value"].contains(modeName) {
                    general.fill(from: value)
                }
            }
        }
    }

    init(_ markdown: String) {
        let lines = markdown.split(maxSplits: 10_000, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.first == "---" {
            let metadata = lines.dropFirst().prefix(while: { $0 != "---" }).prefix(128)
            if let index = metadata.firstIndex(where: { $0.hasPrefix("base_model:") }) {
                var value = String(metadata[index].dropFirst("base_model:".count)).trimmingCharacters(in: .whitespaces)
                if value.isEmpty {
                    let entries = metadata.suffix(from: index + 1).map { $0.trimmingCharacters(in: .whitespaces) }
                        .prefix { $0.hasPrefix("- ") }
                    if entries.count == 1 { value = String(entries[0].dropFirst(2)) }
                }
                let id = value.trimmingCharacters(in: CharacterSet(charactersIn: " '[]\""))
                if ModelCardDefaults.validID(id) { baseID = id }
            }
        }

        // Require an explicit recommendation or sampling heading. Ignore command examples,
        // benchmark settings and per-task overrides when selecting defaults for general chat.
        var fenced = false
        var section = false
        var mode: Bool?
        var specialized = false
        var columns: [String]?
        var skipSection = false
        for raw in lines {
            guard raw.utf8.count <= 4096 else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { fenced.toggle(); continue }
            guard !fenced, !trimmed.isEmpty else { continue }
            let line = trimmed.lowercased().filter { !"*`\"".contains($0) }
            if line.hasPrefix("#") {
                skipSection = line.contains(/\b(benchmarks?|examples?|evaluation)\b/)
            }
            if line.hasPrefix("#") || line.contains("sampling parameters") {
                section = false
                mode = nil
                specialized = false
            }
            guard !skipSection, !line.contains("benchmark"), !line.contains("example"), !line.contains("evaluated") else { continue }
            if let match = line.firstMatch(of: /^(?:\|\s*)?max(?:imum)?[ _-]output[ _-](?:length|tokens)\s*[:=|]\s*([0-9][0-9,]*)(k)?(?:\s|\||$)/),
               let size = Double(match.1.replacingOccurrences(of: ",", with: "")) {
                general.set("max_output_tokens", size * (match.2 == nil ? 1 : 1024))
            }
            if line.contains("reasoning") && line.contains("effort") {
                if let match = line.firstMatch(of: /default\s+(?:reasoning[ _-]effort\s+)?(?:set to |is |[:=]\s*)?(minimal|low|medium|high|xhigh|max)\b/)
                    ?? line.firstMatch(of: /default\s*[:=]\s*(minimal|low|medium|high|xhigh|max)\b/) {
                    general.reasoningEffort = String(match.1)
                }
            }
            if line.contains(/\b(?:sampling (?:parameters|settings|configuration)|(?:recommended|default) (?:generation |inference )?(?:sampling|settings|parameters))\b/) {
                section = true
            }
            if line.hasPrefix("|") {
                let cells = line.dropFirst().split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                let explicit = cells.contains("recommended") || cells.contains("default")
                let modeTable = cells.first == "mode" || cells.contains { Self.modeLabel($0) != nil }
                if let first = cells.first, ["mode", "parameter", "setting"].contains(first),
                   explicit || (section && modeTable) {
                    columns = cells
                    continue
                }
                if let columns {
                    applyTableRow(cells, columns: columns)
                    continue
                }
            } else {
                columns = nil
            }
            if line.contains("non-thinking") || line.contains("non thinking") || line.contains("enable_thinking=false")
                || line.contains("instruct mode") || line.contains("without thinking") {
                mode = false
            } else if line.contains("thinking mode") || line.contains("thinking-mode")
                || line.contains("enable_thinking=true") || line.contains("thinking:") {
                mode = true
            }
            if line.contains(/\b(mode|tasks?)\b/) {
                specialized = line.contains(/\b(?:coding|(?:reasoning|math) tasks?)\b/)
            }
            guard !specialized, section || mode != nil || line.contains("recommend") || line.contains("default")
                || line.contains("suggest") else { continue }
            var values = ModelCardDefaults()
            for match in line.matches(of: #/
                \b(temperature|temp|top[\s_-]?[pk]|min[\s_-]?p|typical[\s_-]?p|top[\s_-]?n[\s_-]?sigma|(?:repetition|presence|frequency)[\s_-]?(?:penalty|context[\s_-]?size))\b
                \s*(?:[:=|]|of\b|to\b|is\b)?\s*
                (-?(?:\d+(?:\.\d+)?|\.\d+)(?:e[+-]?\d+)?)(?!\w|\.\d|\s*[-–~])
            /#) {
                if let number = Double(match.2) { values.set(String(match.1), number) }
            }
            if let flag = line.firstMatch(of: /\bp[ _-]less\s*[:=]\s*(true|false)\b/) {
                values.pLess = flag.1 == "true"
            }
            if let match = line.firstMatch(of: /reasoning[ _-]effort\s*(?:[:=]|of|to)\s*(minimal|low|medium|high|xhigh|max)\b/) {
                values.reasoningEffort = String(match.1)
            }
            switch mode {
            case true: on.fill(from: values)
            case false: off.fill(from: values)
            case nil: general.fill(from: values)
            }
        }
    }
}

private actor CardCache {
    static let shared = CardCache()
    struct Key: Hashable, Sendable {
        let id: String
        let snapshot: URL?
        let network: Bool

        init(id: String, snapshot: URL?, allowNetwork: Bool) {
            self.id = id
            self.snapshot = snapshot
            // A direct folder can name a public base. CardSource checks each ID again
            // before sending, so the folder itself is never sent over the network.
            let publicBase = id.hasPrefix("/") && snapshot?.isFileURL == true
            network = allowNetwork && (ModelCardDefaults.validID(id) || publicBase)
                && ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
                && NSClassFromString("XCTestCase") == nil
        }
    }
    typealias Pair = (on: ModelCardDefaults, off: ModelCardDefaults)
    private var recent: [Key: (expires: Date, pair: Pair)] = [:]
    private var pending: [Key: Task<Pair, Never>] = [:]

    func cached(_ key: Key) -> Pair? {
        guard let hit = recent[key], hit.expires > Date() else { return nil }
        return hit.pair
    }

    func load(_ key: Key) async -> Pair {
        if let hit = cached(key) { return hit }
        if let task = pending[key] { return await task.value }
        let task = Task.detached(priority: .utility) { await Self.read(key) }
        pending[key] = task
        let pair = await task.value
        pending[key] = nil
        if recent.count >= 64 { recent.removeAll(keepingCapacity: true) }
        let ttl: TimeInterval = pair == (ModelCardDefaults(), ModelCardDefaults()) ? 60 : 900
        recent[key] = (Date().addingTimeInterval(ttl), pair)
        return pair
    }

    private static func read(_ key: Key) async -> Pair {
        var result: Pair = (.init(), .init())
        var fallback = ModelCardDefaults()
        var id = key.id
        var seen = Set<String>()
        var originalBase: String?
        var snapshot = key.snapshot?.resolvingSymlinksInPath()
        let cache = snapshot.flatMap(CardSource.hubRoot)?
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

        // Two hops cover e.g. the MLX quantization of a fine-tune of the original model.
        for depth in 0...2 {
            guard seen.insert(id.lowercased()).inserted else { break }
            let local = snapshot
            let revision = local?.lastPathComponent.wholeMatch(of: /[0-9a-f]{40}/) == nil
                ? "main" : local?.lastPathComponent ?? "main"
            let source = CardSource(id: id, snapshot: local, revision: revision, network: key.network)
            async let markdown = source.read("README.md")
            async let generation = source.read("generation_config.json")
            async let config = source.read("config.json", remote: local == nil)
            async let template = source.read("chat_template.jinja", remote: local == nil && depth == 0)
            let readme = String(decoding: await markdown ?? Data(), as: UTF8.self)
            var card = CardRecommendations(readme)
            // Locally repackaged Flash Next keeps its original card beside the wrapper.
            // Read only the lineage. The intermediate fine-tune can be private.
            if depth == 0, id.hasPrefix("/"), card.baseID == nil, readme.contains("README-bron.md"),
               let original = await source.read("README-bron.md", remote: false) {
                card.baseID = CardRecommendations(String(decoding: original, as: UTF8.self)).baseID
                if let base = card.baseID,
                   let tail = readme.range(of: "`\(base)` van ")?.upperBound,
                   let match = readme[tail...].prefix(196).prefixMatch(of: /([\w.\-]+\/[\w.\-]*\w)\.?(?:\s|$)/) {
                    let ancestor = String(match.1)
                    if ModelCardDefaults.validID(ancestor) { originalBase = ancestor }
                }
            }
            var settings = ModelCardDefaults.configuration(await generation)
            settings.fill(from: .configuration(await config))
            if let data = await template,
               let match = String(decoding: data, as: UTF8.self).firstMatch(
                of: /\breasoning_effort\s*(?:\|\s*default\(\s*|or\s+|if\s+reasoning_effort\s+is\s+not\s+none\s+else\s+)['"](minimal|low|medium|high|xhigh|max)['"]/
               ) {
                settings.reasoningEffort = settings.reasoningEffort ?? String(match.1)
            }
            // Mode-specific advice takes precedence over a copied generation_config, which
            // often only describes the default mode of the unquantized model.
            result.on.fill(from: card.on)
            result.off.fill(from: card.off)
            if depth == 0 {
                result.on.fill(from: card.general)
                result.off.fill(from: card.general)
            } else {
                fallback.fill(from: card.general)
            }
            fallback.fill(from: settings)
            guard depth < 2, let base = card.baseID ?? (depth == 1 ? originalBase : nil) else { break }
            id = base
            snapshot = cache.flatMap { CardSource.snapshot(id: base, cache: $0) }
            if snapshot == nil && !key.network && originalBase == nil { break }
        }
        result.on.fill(from: fallback)
        result.off.fill(from: fallback)
        return result
    }
}

private struct CardSource: Sendable {
    let id: String
    let snapshot: URL?
    let revision: String
    let network: Bool
    private static let limit = 512 * 1024

    /// HF quantizations can live one directory below the repository's snapshot,
    /// e.g. snapshots/<revision>/4-bit, with a shared README and shared blob store.
    static func hubRoot(_ directory: URL) -> URL? {
        [directory, directory.deletingLastPathComponent()].first {
            $0.deletingLastPathComponent().lastPathComponent == "snapshots"
                && $0.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent.hasPrefix("models--")
        }
    }

    static func snapshot(id: String, cache: URL) -> URL? {
        let repo = cache.appendingPathComponent("models--" + id.replacingOccurrences(of: "/", with: "--"))
        guard let ref = localFile("refs/main", directory: repo),
              let revision = String(data: ref, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              revision.wholeMatch(of: /[0-9a-f]{40}/) != nil else { return nil }
        return repo.appendingPathComponent("snapshots/\(revision)", isDirectory: true)
    }

    private static func localFile(_ name: String, directory: URL) -> Data? {
        guard directory.isFileURL else { return nil }
        let root = directory.resolvingSymlinksInPath()
        let url = directory.appendingPathComponent(name).resolvingSymlinksInPath()
        let blobs = hubRoot(root)?.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("blobs")
        guard url.path.hasPrefix(root.path + "/") || blobs.map({ url.path.hasPrefix($0.path + "/") }) == true else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= limit,
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: limit + 1), data.count <= limit else { return nil }
        return data
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    // Keep only successful public downloads in a dedicated, bounded cache. Each file
    // can fall back independently if a later request times out or returns an error.
    private static let cache = URLCache(
        memoryCapacity: 2 << 20, diskCapacity: 16 << 20,
        directory: URL.cachesDirectory.appendingPathComponent(
            (Bundle.main.bundleIdentifier ?? "io.github.charafchnioune.nativ") + "/ModelCards"
        )
    )

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    func read(_ name: String, remote: Bool = true) async -> Data? {
        if let snapshot, let data = Self.localFile(name, directory: snapshot) { return data }
        if name == "README.md", let snapshot, let root = Self.hubRoot(snapshot), root != snapshot,
           let data = Self.localFile(name, directory: root) { return data }
        guard remote, network, ModelCardDefaults.validID(id),
              let url = URL(string: "https://huggingface.co/\(id)/raw/\(revision)/\(name)") else { return nil }
        let request = URLRequest(url: url)
        let cached = Self.cache.cachedResponse(for: request)
        if let fetched = cached?.userInfo?["fetched"] as? Date, fetched.timeIntervalSinceNow > -86_400 {
            return cached?.data
        }
        do {
            let (bytes, response) = try await Self.session.bytes(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  response.mimeType != "text/html",
                  response.expectedContentLength <= Self.limit else { return cached?.data }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.limit else { return cached?.data }
                data.append(byte)
            }
            guard !data.isEmpty, String(data: data, encoding: .utf8) != nil,
                  !name.hasSuffix(".json") || (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
            else { return cached?.data }
            let value = CachedURLResponse(response: response, data: data, userInfo: ["fetched": Date()], storagePolicy: .allowed)
            Self.cache.storeCachedResponse(value, for: request)
            return data
        } catch { return cached?.data }
    }
}
