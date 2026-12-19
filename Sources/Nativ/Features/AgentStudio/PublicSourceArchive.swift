import CryptoKit
import Foundation

/// A snapshot contains only public versions. Never persist search terms or project data here.
actor PublicSourceArchive {
    struct Version: Codable, Sendable {
        let digest: String
        let endpoint: URL
        let link: String
        let edition: String
        let checked: Date
        let etag: String?
        let modified: String?
    }

    struct Snapshot: Codable, Sendable {
        var versions = [String: Version]()
        var failures = [String]()
    }

    struct Document: Sendable {
        let source: PublicSource
        let version: Version
        let passages: [PublicSource.Passage]
    }

    struct Library: Sendable {
        let documents: [Document]
        let unavailable: [String]
    }

    struct Response: Sendable {
        let data: Data?
        var etag: String?
        var modified: String?
    }

    typealias Fetch = @Sendable (URL, Version?) async throws -> Response

    static let shared = PublicSourceArchive(root: NativBuildIdentity.applicationSupportDirectory()
        .appending(path: "PublicSources/v1", directoryHint: .isDirectory))

    private let root: URL
    private let sources: [PublicSource]
    private let fetch: Fetch
    private var updating: Task<Snapshot, Error>?
    private var current: [String: Document] = [:]

    init(root: URL, sources: [PublicSource] = PublicSource.catalogue, fetch: @escaping Fetch = PublicPublisher.fetch) {
        self.root = root
        self.sources = sources
        self.fetch = fetch
    }

    /// One refresh for concurrent requests, one immutable edition list for every step and retry of a run.
    func library(runID: UUID?, now: Date = .now) async throws -> Library {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let pin = runID.map { root.appending(path: "\($0.uuidString).json") }
        let snapshot: Snapshot
        if let pin, FileManager.default.fileExists(atPath: pin.path) {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: pin))
        } else {
            if let updating {
                snapshot = try await updating.value
            } else {
                let latest = root.appending(path: "latest.json")
                let old = (try? JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: latest))) ?? Snapshot()
                let task = Task { [sources, root, fetch] in
                    var result = Snapshot()
                    await withTaskGroup(of: (String, Document?).self) { group in
                        for source in sources {
                            let previous = old.versions[source.code]
                            let cached = current[source.code]
                            group.addTask {
                                let document = try? await Self.refresh(source, old: previous, cached: cached, root: root,
                                                                       now: now, fetch: fetch)
                                return (source.code, document)
                            }
                        }
                        for await (code, document) in group {
                            if let document {
                                current[code] = document
                                result.versions[code] = document.version
                            } else {
                                result.failures.append(code)
                                result.versions[code] = old.versions[code]
                            }
                        }
                    }
                    // Do not replace good copies with error pages, empty PDFs or unverified laws.
                    try JSONEncoder().encode(result).write(to: latest, options: .atomic)
                    return result
                }
                updating = task
                defer { updating = nil }
                snapshot = try await task.value
            }
            if let pin {
                try JSONEncoder().encode(snapshot).write(to: pin, options: .atomic)
            }
        }
        try Task.checkCancellation()
        var documents = [Document]()
        var unavailable = Set(snapshot.failures)
        for source in sources {
            guard let version = snapshot.versions[source.code] else { unavailable.insert(source.code); continue }
            let passages: [PublicSource.Passage]
            if let cached = current[source.code], cached.version.digest == version.digest {
                passages = cached.passages
            } else {
                guard let data = Self.stored(version, at: root),
                      let loaded = try? source.passages(data, date: version.edition), !loaded.isEmpty else {
                    unavailable.insert(source.code)
                    continue
                }
                passages = loaded
            }
            let document = Document(source: source, version: version, passages: passages)
            if current[source.code] == nil { current[source.code] = document }
            documents.append(document)
        }
        return Library(documents: documents, unavailable: unavailable.sorted())
    }

    static func day(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Amsterdam")!
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    private static func digest(_ data: Data) -> String {
        SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func stored(_ version: Version, at root: URL) -> Data? {
        guard version.digest.count == 128, version.digest.allSatisfy(\.isHexDigit),
              let data = try? Data(contentsOf: root.appending(path: version.digest), options: .mappedIfSafe),
              digest(data) == version.digest else { return nil }
        return data
    }

    private static func refresh(_ source: PublicSource, old: Version?, cached: Document?, root: URL,
                                now: Date, fetch: Fetch) async throws -> Document {
        guard let base = URL(string: source.endpoint) else { throw source.invalid }
        var url = base
        var checksum: String?
        var edition = ""
        var link = source.endpoint
        switch source.format {
        case let .law(id):
            guard let manifest = try await fetch(base, nil).data else { throw source.invalid }
            let publication = try source.edition(manifest, on: day(now))
            url = publication.url
            edition = publication.start
            checksum = publication.sha512
            link = "https://wetten.overheid.nl/\(id)/\(edition)"
        case .publication:
            guard let landing = try await fetch(base, nil).data else { throw source.invalid }
            url = try source.attachment(landing)
            link = url.absoluteString
        default: break
        }
        let previous = old.flatMap { $0.endpoint == url ? $0 : nil }
        let local = previous.flatMap { stored($0, at: root) }
        let response: Response
        if let checksum, checksum == previous?.digest, local != nil {
            response = Response(data: nil)
        } else {
            response = try await fetch(url, local != nil && checksum == nil ? previous : nil)
        }
        guard let data = response.data ?? local, !data.isEmpty else { throw source.invalid }
        var hash = digest(data)
        if let checksum, checksum != hash { throw source.invalid }
        if source.codeIsLocal {
            let html = String(decoding: data, as: UTF8.self)
            guard let effective = html.firstMatch(of: #/Geldend van (\d\d-\d\d-\d{4}) t/m heden/#),
                  let version = html.firstMatch(of: #/https://lokaleregelgeving\.overheid\.nl/CVDR\d+/\d+/#),
                  version.0.hasPrefix(link + "/") else { throw source.invalid }
            edition = String(effective.1)
            link = String(version.0)
        }
        let passages: [PublicSource.Passage]
        if let cached, cached.version.digest == hash {
            passages = cached.passages
        } else {
            passages = try source.passages(data, date: edition)
        }
        guard !passages.isEmpty else { throw source.invalid }
        // Publishers sometimes vary a page token on every GET. Keep the existing raw copy if the
        // cited content, article anchors and publication date are unchanged.
        if url.pathExtension != "pdf", checksum == nil, let previous, previous.link == link,
           previous.edition == edition, previous.digest != hash, let local {
            let oldPassages = cached?.version.digest == previous.digest
                ? cached?.passages : try? source.passages(local, date: previous.edition)
            if oldPassages == passages { hash = previous.digest }
        }
        if previous?.digest != hash || local == nil {
            try data.write(to: root.appending(path: hash), options: .atomic)
        }
        let isCached = response.data == nil
        let version = Version(digest: hash, endpoint: url, link: link, edition: edition, checked: now,
                              etag: response.etag ?? (isCached ? previous?.etag : nil),
                              modified: response.modified ?? (isCached ? previous?.modified : nil))
        return Document(source: source, version: version, passages: passages)
    }
}

private final class PublicPublisher: NSObject, URLSessionTaskDelegate {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 35
        config.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: config, delegate: PublicPublisher(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, url.scheme == "https", url.host == task.originalRequest?.url?.host,
              url.port == nil, url.user == nil, url.password == nil else { completionHandler(nil); return }
        completionHandler(request)
    }

    static func fetch(_ url: URL, previous: PublicSourceArchive.Version?) async throws -> PublicSourceArchive.Response {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let etag = previous?.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let date = previous?.modified { request.setValue(date, forHTTPHeaderField: "If-Modified-Since") }
        let (data, reply) = try await session.data(for: request)
        guard let http = reply as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 304, previous != nil { return .init(data: nil) }
        guard http.statusCode == 200, (1...40_000_000).contains(data.count) else { throw URLError(.badServerResponse) }
        return .init(data: data, etag: http.value(forHTTPHeaderField: "ETag"),
                     modified: http.value(forHTTPHeaderField: "Last-Modified"))
    }
}
