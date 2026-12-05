import Foundation

struct KnowledgeChunkRef: Hashable, Sendable {
    let collection: UUID
    let id: Int64
}

/// A passage as stored, without its vector.
struct KnowledgeStoredChunk: Equatable, Sendable {
    let ref: KnowledgeChunkRef
    let sourceID: Int64
    /// Position among the passages of the same source and modality.
    let ordinal: Int
    let modality: KnowledgeModality
    let location: KnowledgeLocation
    let speaker: String?
    let header: String
    let text: String
    let overlap: Int
    let media: String?
}

/// Everything Knowledge keeps on disk: a registry of collections and one index per collection.
///
///     <root>/registry.sqlite
///     <root>/Collections/<uuid>/index.sqlite     sources, passages, vectors, word index
///     <root>/Collections/<uuid>/media/*.jpg      page pictures, video frames, resized photos
///
/// Deleting a collection is deleting its folder; the user's own files are never touched.
actor KnowledgeStore {
    static let schemaVersion = "1"
    /// A passage whose vector failed this often is left alone until the model changes.
    static let vectorAttempts = 3

    let root: URL
    private let registry: KnowledgeDatabase
    private var handles: [UUID: KnowledgeDatabase] = [:]
    private var recentHandles: [UUID] = []
    private var matrices: [MatrixKey: KnowledgeMatrix] = [:]
    private var recentMatrices: [MatrixKey] = []

    private struct MatrixKey: Hashable {
        let collection: UUID
        let modality: KnowledgeModality
        let tag: String
    }

    init(root: URL) throws {
        let registry = try KnowledgeDatabase(url: root.appendingPathComponent("registry.sqlite"))
        try registry.execute("""
            CREATE TABLE IF NOT EXISTS collections(
                id TEXT PRIMARY KEY, kind TEXT NOT NULL, name TEXT NOT NULL,
                created_at REAL NOT NULL, pending INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID
            """)
        self.root = root
        self.registry = registry
    }

    // MARK: - Collections

    func collections() throws -> [KnowledgeCollection] {
        try registry.rows("SELECT id, kind, name, created_at FROM collections ORDER BY created_at, id").compactMap(Self.decodeCollection)
    }

    func collection(_ id: UUID) throws -> KnowledgeCollection? {
        try registry.rows("SELECT id, kind, name, created_at FROM collections WHERE id = ?", [.text(id.uuidString)])
            .first.flatMap(Self.decodeCollection)
    }

    /// Creates the collection, or returns the one that already has this ID.
    @discardableResult
    func createCollection(id: UUID = UUID(), kind: KnowledgeCollectionKind, name: String) throws -> KnowledgeCollection {
        if let existing = try collection(id) { return existing }
        let collection = KnowledgeCollection(id: id, kind: kind, name: name, createdAt: Date())
        try registry.execute("INSERT INTO collections(id, kind, name, created_at) VALUES (?,?,?,?)", [
            .text(id.uuidString), .text(kind.rawValue), .text(name), .real(collection.createdAt.timeIntervalSinceReferenceDate),
        ])
        _ = try database(for: id)
        return collection
    }

    func renameCollection(_ id: UUID, to name: String) throws {
        try registry.execute("UPDATE collections SET name = ? WHERE id = ?", [.text(name), .text(id.uuidString)])
    }

    /// Removes the collection and everything it stored.
    func deleteCollection(_ id: UUID) throws {
        close(id)
        try registry.execute("DELETE FROM collections WHERE id = ?", [.text(id.uuidString)])
        let directory = directory(for: id)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// Removes chat collections whose chat is gone, and index folders no collection owns.
    /// Returns the IDs of the removed chat collections.
    @discardableResult
    func sweep(keepingChats chats: Set<UUID>) throws -> [UUID] {
        let all = try collections()
        let orphans = all.filter { $0.kind == .chat && !chats.contains($0.id) }.map(\.id)
        for id in orphans { try deleteCollection(id) }
        let known = Set(all.map(\.id.uuidString)).subtracting(orphans.map(\.uuidString))
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: collectionsDirectory.path)) ?? []
        for folder in folders where UUID(uuidString: folder) != nil && !known.contains(folder) {
            try? FileManager.default.removeItem(at: collectionsDirectory.appendingPathComponent(folder))
        }
        return orphans
    }

    /// Collections with sources or passages that still need work, so a restart need not open every index.
    func pendingCollections() throws -> [UUID] {
        try registry.rows("SELECT id FROM collections WHERE pending = 1 ORDER BY kind = 'chat' DESC, created_at")
            .compactMap { UUID(uuidString: $0[0].string) }
    }

    func setPending(_ pending: Bool, for id: UUID) throws {
        try registry.execute("UPDATE collections SET pending = ? WHERE id = ?", [.integer(pending ? 1 : 0), .text(id.uuidString)])
    }

    func setAllPending() throws {
        try registry.execute("UPDATE collections SET pending = 1")
    }

    nonisolated func mediaDirectory(for collection: UUID) -> URL {
        directory(for: collection).appendingPathComponent("media", isDirectory: true)
    }

    /// Bytes on disk of one collection: its index and its pictures.
    func diskUsage(of collection: UUID) -> Int64 {
        let files = FileManager.default.enumerator(at: directory(for: collection), includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let url = files?.nextObject() as? URL {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    // MARK: - Sources

    /// Records a source. Returns `true` when it is new or its stamp changed, so its content must be read again.
    /// The stamp must change whenever anything that ends up in a passage changes, the title included.
    @discardableResult
    func upsertSource(_ input: KnowledgeSourceInput, kind: KnowledgeSourceKind, stamp: String, in collection: UUID) throws -> Bool {
        let database = try database(for: collection)
        var path: KnowledgeSQLValue = .null
        var mime = ""
        if case .file(let url, let mimeType) = input.content {
            path = .text(url.path)
            mime = mimeType
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let meta = String(decoding: try encoder.encode(input.metadata), as: UTF8.self)
        let folder: KnowledgeSQLValue = input.folder.map { .text($0) } ?? .null

        if let row = try database.rows("""
            SELECT stamp, state, EXISTS(SELECT 1 FROM chunks WHERE source_id = sources.id) FROM sources WHERE key = ?
            """, [.text(input.key)]).first {
            // A file that was missing and is back unchanged becomes searchable again without rereading it.
            let wasMissing = row[1].int == Int64(KnowledgeSourceState.missing.rawValue)
            let mustRead = row[0].string != stamp || (wasMissing && row[2].int == 0)
            let state = mustRead ? Int64(KnowledgeSourceState.pending.rawValue)
                : (wasMissing ? Int64(KnowledgeSourceState.ready.rawValue) : row[1].int)
            try database.execute("""
                UPDATE sources SET kind = ?, title = ?, path = ?, mime = ?, folder = ?, meta = ?, stamp = ?, state = ?,
                    error = CASE WHEN ? THEN '' ELSE error END WHERE key = ?
                """, [.text(kind.rawValue), .text(input.title), path, .text(mime), folder, .text(meta), .text(stamp),
                      .integer(state), .integer(mustRead || wasMissing ? 1 : 0), .text(input.key)])
            return mustRead
        }
        try database.execute("""
            INSERT INTO sources(key, kind, title, path, mime, folder, meta, stamp, added) VALUES (?,?,?,?,?,?,?,?,?)
            """, [.text(input.key), .text(kind.rawValue), .text(input.title), path, .text(mime), folder, .text(meta),
                  .text(stamp), .real(Date().timeIntervalSinceReferenceDate)])
        return true
    }

    func sources(in collection: UUID, textTag: String = "", imageTag: String = "") throws -> [KnowledgeSource] {
        try sources(in: collection, where: "", [], textTag: textTag, imageTag: imageTag)
    }

    func source(_ key: String, in collection: UUID) throws -> KnowledgeSource? {
        try sources(in: collection, where: "WHERE s.key = ?", [.text(key)]).first
    }

    /// Sources of these kinds waiting to be read, oldest first.
    func pendingSources(in collection: UUID, kinds: [KnowledgeSourceKind], limit: Int = 1) throws -> [KnowledgeSource] {
        try sources(in: collection, where: "WHERE s.state = 0 AND s.kind IN (\(Self.marks(kinds.count)))",
                    kinds.map { .text($0.rawValue) }, limit: limit)
    }

    func setState(_ state: KnowledgeSourceState, error: String = "", of key: String, in collection: UUID) throws {
        try database(for: collection).execute("UPDATE sources SET state = ?, error = ? WHERE key = ?", [
            .integer(Int64(state.rawValue)), .text(error), .text(key),
        ])
    }

    /// Marks files as gone from their folder without forgetting what was read from them.
    func markMissing(_ keys: [String], in collection: UUID) throws {
        let database = try database(for: collection)
        try database.transaction {
            for key in keys {
                try database.execute("UPDATE sources SET state = ?, error = 'missing' WHERE key = ?", [
                    .integer(Int64(KnowledgeSourceState.missing.rawValue)), .text(key),
                ])
            }
        }
    }

    /// Makes every failed source pending again. Returns how many there were.
    @discardableResult
    func retryFailedSources(in collection: UUID) throws -> Int {
        let database = try database(for: collection)
        let count = try database.rows("SELECT count(*) FROM sources WHERE state = 2")[0][0].int
        try database.execute("UPDATE sources SET state = 0, error = '' WHERE state = 2")
        try database.execute("UPDATE chunks SET attempts = 0, retry = 0 WHERE attempts > 0")
        return Int(count)
    }

    func removeSources(_ keys: [String], in collection: UUID) throws {
        guard !keys.isEmpty else { return }
        let database = try database(for: collection)
        var media: [String] = []
        try database.transaction {
            for key in keys {
                guard let id = try database.rows("SELECT id FROM sources WHERE key = ?", [.text(key)]).first?[0].int else { continue }
                media += try Self.mediaNames(ofSource: id, in: database)
                try database.execute("DELETE FROM chunks WHERE source_id = ?", [.integer(id)])
                try database.execute("DELETE FROM sources WHERE id = ?", [.integer(id)])
            }
        }
        removeMedia(media, in: collection)
        dropMatrices(of: collection)
    }

    /// Stores the passages of a source in place of any earlier ones and marks the source ready.
    /// Picture passages name a file the caller already wrote to `mediaDirectory(for:)`.
    /// With `stamp`, nothing is stored when the source changed or went away while it was being read.
    func replaceChunks(
        of key: String, with drafts: [KnowledgeChunkDraft], characters: Int, note: String = "", stamp: String? = nil, in collection: UUID
    ) throws {
        let database = try database(for: collection)
        let fresh = drafts.compactMap(\.media)
        // Stays `nil` when the source changed or is gone: the new pictures then belong to nothing.
        var stale: [String]?
        do {
            try database.transaction {
                guard let row = try database.rows("SELECT id, stamp FROM sources WHERE key = ?", [.text(key)]).first,
                      stamp == nil || row[1].string == stamp else { return }
                let source = row[0].int
                let old = try Self.mediaNames(ofSource: source, in: database)
                try database.execute("DELETE FROM chunks WHERE source_id = ?", [.integer(source)])
                var ordinals: [KnowledgeModality: Int64] = [:]
                for draft in drafts {
                    let ordinal = ordinals[draft.modality, default: 0]
                    ordinals[draft.modality] = ordinal + 1
                    let location = Self.columns(for: draft.location)
                    try database.execute("""
                        INSERT INTO chunks(source_id, ordinal, modality, loc_kind, loc_start, loc_end, loc_name,
                            speaker, header, text, overlap, media) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
                        """, [.integer(source), .integer(ordinal), .text(draft.modality.rawValue),
                              .text(location.kind), location.start, location.end, location.name,
                              draft.speaker.map { .text($0) } ?? .null, .text(draft.header), .text(draft.text),
                              .integer(Int64(draft.overlap)), draft.media.map { .text($0) } ?? .null])
                }
                try database.execute("UPDATE sources SET state = 1, error = ?, chars = ? WHERE id = ?", [
                    .text(note), .integer(Int64(characters)), .integer(source),
                ])
                stale = old.filter { !fresh.contains($0) }
            }
        } catch {
            removeMedia(fresh, in: collection)
            throw error
        }
        removeMedia(stale ?? fresh, in: collection)
        dropMatrices(of: collection)
    }

    func progress(of collection: UUID, textTag: String, imageTag: String) throws -> KnowledgeProgress {
        let database = try database(for: collection)
        var progress = KnowledgeProgress()
        for row in try database.rows("SELECT state, count(*) FROM sources GROUP BY state") {
            let count = Int(row[1].int)
            progress.sources += count
            switch KnowledgeSourceState(rawValue: Int(row[0].int)) {
            case .ready: progress.ready += count
            case .failed: progress.failed += count
            case .missing: progress.missing += count
            case .pending, nil: break
            }
        }
        // A passage that gave up counts as done: waiting for it would never end.
        let row = try database.rows("""
            SELECT count(*), coalesce(sum(vector_model = CASE modality WHEN 'image' THEN ?2 ELSE ?1 END OR attempts >= ?3), 0)
            FROM chunks WHERE CASE modality WHEN 'image' THEN ?2 ELSE ?1 END != ''
            """, [.text(textTag), .text(imageTag), .integer(Int64(Self.vectorAttempts))])[0]
        progress.chunks = Int(row[0].int)
        progress.embedded = Int(row[1].int)
        return progress
    }

    // MARK: - Folders

    func folders(in collection: UUID) throws -> [String] {
        try database(for: collection).rows("SELECT path FROM folders ORDER BY path").map { $0[0].string }
    }

    func addFolder(_ path: String, to collection: UUID) throws {
        try database(for: collection).execute(
            "INSERT OR IGNORE INTO folders(path, added) VALUES (?, ?)", [.text(path), .real(Date().timeIntervalSinceReferenceDate)])
    }

    /// Unlinks a folder and forgets what was found in it. The files themselves are not touched.
    func removeFolder(_ path: String, from collection: UUID) throws {
        let database = try database(for: collection)
        let keys = try database.rows("SELECT key FROM sources WHERE folder = ?", [.text(path)]).map { $0[0].string }
        try removeSources(keys, in: collection)
        try database.execute("DELETE FROM folders WHERE path = ?", [.text(path)])
    }

    /// The files recorded under a folder, by key, with what tells whether they changed.
    func files(inFolder path: String, in collection: UUID) throws -> [String: (stamp: String, state: KnowledgeSourceState)] {
        var files: [String: (stamp: String, state: KnowledgeSourceState)] = [:]
        try database(for: collection).each("SELECT key, stamp, state FROM sources WHERE folder = ?", [.text(path)]) { row in
            files[row[0].string] = (row[1].string, KnowledgeSourceState(rawValue: Int(row[2].int)) ?? .failed)
        }
        return files
    }

    /// Gives a moved file its new place and keeps everything read from it: its name and content are unchanged.
    func relocate(_ key: String, to url: URL, in collection: UUID) throws {
        try database(for: collection).execute(
            "UPDATE sources SET key = ?, path = ? WHERE key = ? AND NOT EXISTS (SELECT 1 FROM sources WHERE key = ?)",
            [.text(url.path), .text(url.path), .text(key), .text(url.path)])
        dropMatrices(of: collection)
    }

    // MARK: - Vectors

    /// Passages of one modality whose vector was not made by `tag`, oldest first.
    func chunksAwaitingVectors(
        in collection: UUID, modality: KnowledgeModality, tag: String, limit: Int, now: Date = Date()
    ) throws -> [KnowledgeStoredChunk] {
        let database = try database(for: collection)
        // Failures are counted per model: a new model gets a fresh start.
        let key = "tag.\(modality.rawValue)"
        if try database.rows("SELECT value FROM metadata WHERE key = ?", [.text(key)]).first?[0].string != tag {
            try database.transaction {
                try database.execute("UPDATE chunks SET attempts = 0, retry = 0 WHERE modality = ? AND attempts > 0", [.text(modality.rawValue)])
                try database.execute("INSERT OR REPLACE INTO metadata(key, value) VALUES (?, ?)", [.text(key), .text(tag)])
            }
        }
        return try chunks(in: collection, where: """
            WHERE modality = ? AND vector_model != ? AND attempts < ? AND retry <= ? ORDER BY id LIMIT ?
            """, [.text(modality.rawValue), .text(tag), .integer(Int64(Self.vectorAttempts)),
                  .real(now.timeIntervalSinceReferenceDate), .integer(Int64(limit))])
    }

    /// Stores vectors made by `tag`. A vector that cannot be compared counts as a failed attempt.
    func setVectors(_ vectors: [(id: Int64, vector: [Float])], tag: String, dimensions: Int?, in collection: UUID) throws {
        guard !vectors.isEmpty else { return }
        let database = try database(for: collection)
        try database.transaction {
            for (id, vector) in vectors {
                if let data = KnowledgeVectorCodec.encode(vector, dimensions: dimensions) {
                    try database.execute("UPDATE chunks SET vector = ?, vector_model = ?, attempts = 0, retry = 0 WHERE id = ?", [
                        .blob(data), .text(tag), .integer(id),
                    ])
                } else {
                    try database.execute("UPDATE chunks SET attempts = attempts + 1 WHERE id = ?", [.integer(id)])
                }
            }
        }
        // shortcut: the whole collection is reloaded on the next search; append to the cached matrix
        // instead when searching a large library while it is being indexed proves slow.
        dropMatrices(of: collection)
    }

    /// Counts a failed attempt for these passages and leaves them alone until `date`.
    func deferVectors(_ ids: [Int64], until date: Date, in collection: UUID) throws {
        let database = try database(for: collection)
        try database.transaction {
            for id in ids {
                try database.execute("UPDATE chunks SET attempts = attempts + 1, retry = ? WHERE id = ?", [
                    .real(date.timeIntervalSinceReferenceDate), .integer(id),
                ])
            }
        }
    }

    // MARK: - Search

    /// Word search. `expression` comes from `KnowledgeFTSQuery.make`. Best first; a lower score is better.
    func lexical(
        _ expression: String, in collection: UUID, limit: Int,
        sources keys: Set<String>? = nil, modalities: Set<KnowledgeModality> = [.text, .image]
    ) throws -> [(ref: KnowledgeChunkRef, score: Double)] {
        let database = try database(for: collection)
        var sql = """
            SELECT chunks.id, bm25(chunk_text, 0.5, 1.0) AS score FROM chunk_text
            JOIN chunks ON chunks.id = chunk_text.rowid WHERE chunk_text MATCH ?
            """
        var values: [KnowledgeSQLValue] = [.text(expression)]
        if let keys {
            sql += " AND chunks.source_id IN (SELECT id FROM sources WHERE key IN (\(Self.marks(keys.count))))"
            values += keys.map { .text($0) }
        }
        if modalities.count == 1, let modality = modalities.first {
            sql += " AND chunks.modality = ?"
            values.append(.text(modality.rawValue))
        }
        values.append(.integer(Int64(limit)))
        return try database.rows(sql + " ORDER BY score LIMIT ?", values).map {
            (ref: KnowledgeChunkRef(collection: collection, id: $0[0].int), score: $0[1].double ?? 0)
        }
    }

    /// How many passages the collection has, and how many of them contain each of these words.
    func frequencies(of tokens: [String], in collection: UUID) throws -> (total: Int, matches: [Int]) {
        let database = try database(for: collection)
        let total = try database.rows("SELECT count(*) FROM chunks")[0][0].int
        let matches = try tokens.map { token in
            Int(try database.rows("SELECT count(*) FROM chunk_text WHERE chunk_text MATCH ?", [.text(KnowledgeFTSQuery.expression(for: token))])[0][0].int)
        }
        return (Int(total), matches)
    }

    /// Vector search over the passages of one modality that `tag` made vectors for. Best first; cosine similarity.
    func dense(
        _ query: [Float], in collection: UUID, modality: KnowledgeModality, tag: String, limit: Int,
        floor: Float = -.infinity, sources keys: Set<String>? = nil
    ) throws -> [(ref: KnowledgeChunkRef, score: Float)] {
        var allowed: Set<Int64>?
        if let keys {
            allowed = Set(try database(for: collection).rows(
                "SELECT id FROM sources WHERE key IN (\(Self.marks(keys.count)))", keys.map { .text($0) }
            ).map { $0[0].int })
        }
        return try matrix(MatrixKey(collection: collection, modality: modality, tag: tag))
            .top(limit, for: query, floor: floor, sources: allowed)
            .map { (ref: KnowledgeChunkRef(collection: collection, id: $0.id), score: $0.score) }
    }

    func chunks(_ ids: [Int64], in collection: UUID) throws -> [Int64: KnowledgeStoredChunk] {
        guard !ids.isEmpty else { return [:] }
        let found = try chunks(in: collection, where: "WHERE id IN (\(Self.marks(ids.count)))", ids.map { .integer($0) })
        return Dictionary(uniqueKeysWithValues: found.map { ($0.ref.id, $0) })
    }

    /// The passages of one source in reading order.
    func chunks(
        ofSource source: Int64, modality: KnowledgeModality = .text, ordinals: ClosedRange<Int>? = nil, in collection: UUID
    ) throws -> [KnowledgeStoredChunk] {
        var sql = "WHERE source_id = ? AND modality = ?"
        var values: [KnowledgeSQLValue] = [.integer(source), .text(modality.rawValue)]
        if let ordinals {
            sql += " AND ordinal BETWEEN ? AND ?"
            values += [.integer(Int64(ordinals.lowerBound)), .integer(Int64(ordinals.upperBound))]
        }
        return try chunks(in: collection, where: sql + " ORDER BY ordinal", values)
    }

    /// Sources by their row ID, as passages refer to them.
    func sources(_ ids: Set<Int64>, in collection: UUID) throws -> [Int64: KnowledgeSource] {
        guard !ids.isEmpty else { return [:] }
        var result: [Int64: KnowledgeSource] = [:]
        try eachSource(in: collection, where: "WHERE s.id IN (\(Self.marks(ids.count)))", ids.map { .integer($0) }) { result[$0] = $1 }
        return result
    }

    func sourceID(of key: String, in collection: UUID) throws -> Int64? {
        try database(for: collection).rows("SELECT id FROM sources WHERE key = ?", [.text(key)]).first?[0].int
    }

    // MARK: - Private

    private var collectionsDirectory: URL { root.appendingPathComponent("Collections", isDirectory: true) }

    private nonisolated func directory(for collection: UUID) -> URL {
        root.appendingPathComponent("Collections", isDirectory: true).appendingPathComponent(collection.uuidString, isDirectory: true)
    }

    private func database(for id: UUID) throws -> KnowledgeDatabase {
        recentHandles.removeAll { $0 == id }
        recentHandles.append(id)
        if let open = handles[id] { return open }
        guard try collection(id) != nil else {
            recentHandles.removeLast()
            throw KnowledgeError.collectionNotFound(id)
        }
        let database = try KnowledgeDatabase(url: directory(for: id).appendingPathComponent("index.sqlite"))
        try Self.prepare(database)
        handles[id] = database
        // Each open index holds three file handles; a user can have hundreds of chats with one.
        if recentHandles.count > 24 { handles[recentHandles.removeFirst()] = nil }
        return database
    }

    private func close(_ id: UUID) {
        handles[id] = nil
        recentHandles.removeAll { $0 == id }
        dropMatrices(of: id)
    }

    private func dropMatrices(of collection: UUID) {
        matrices = matrices.filter { $0.key.collection != collection }
        recentMatrices.removeAll { $0.collection == collection }
    }

    private func matrix(_ key: MatrixKey) throws -> KnowledgeMatrix {
        recentMatrices.removeAll { $0 == key }
        recentMatrices.append(key)
        if let cached = matrices[key] { return cached }
        var matrix: KnowledgeMatrix?
        try database(for: key.collection).each(
            "SELECT id, source_id, vector FROM chunks WHERE modality = ? AND vector_model = ? AND vector IS NOT NULL",
            [.text(key.modality.rawValue), .text(key.tag)]
        ) { row in
            guard let data = row[2].data else { return }
            let vector = KnowledgeVectorCodec.decode(data)
            if matrix == nil { matrix = KnowledgeMatrix(dimensions: vector.count) }
            matrix?.append(id: row[0].int, source: row[1].int, vector: vector)
        }
        let loaded = matrix ?? KnowledgeMatrix(dimensions: 0)
        matrices[key] = loaded
        // Vectors are kept as 32-bit floats for speed: 4 KB per passage at 1024 dimensions.
        var total = matrices.values.reduce(0) { $0 + $1.byteCount }
        while total > 512 << 20, recentMatrices.count > 1 {
            total -= matrices.removeValue(forKey: recentMatrices.removeFirst())?.byteCount ?? 0
        }
        return loaded
    }

    private func removeMedia(_ names: [String], in collection: UUID) {
        // shortcut: pictures written for a source that was never stored (a crash while reading it) stay
        // behind until the collection is deleted; sweep the media folder if that ever adds up.
        for name in names {
            try? FileManager.default.removeItem(at: mediaDirectory(for: collection).appendingPathComponent(name))
        }
    }

    private static func mediaNames(ofSource source: Int64, in database: KnowledgeDatabase) throws -> [String] {
        try database.rows("SELECT media FROM chunks WHERE source_id = ? AND media IS NOT NULL", [.integer(source)]).map { $0[0].string }
    }

    private static func marks(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    private func sources(
        in collection: UUID, where clause: String, _ values: [KnowledgeSQLValue],
        textTag: String = "", imageTag: String = "", limit: Int? = nil
    ) throws -> [KnowledgeSource] {
        var result: [KnowledgeSource] = []
        try eachSource(in: collection, where: clause, values, textTag: textTag, imageTag: imageTag, limit: limit) { result.append($1) }
        return result
    }

    private func eachSource(
        in collection: UUID, where clause: String, _ values: [KnowledgeSQLValue],
        textTag: String = "", imageTag: String = "", limit: Int? = nil,
        _ body: (Int64, KnowledgeSource) -> Void
    ) throws {
        let decoder = JSONDecoder()
        try database(for: collection).each("""
            SELECT s.id, s.key, s.kind, s.title, s.path, s.folder, s.meta, s.state, s.error, s.chars, s.added, s.stamp,
                (SELECT count(*) FROM chunks c WHERE c.source_id = s.id),
                (SELECT count(*) FROM chunks c WHERE c.source_id = s.id AND c.vector_model IN (?, ?) AND c.vector_model != '')
            FROM sources s \(clause) ORDER BY s.added, s.id \(limit.map { "LIMIT \($0)" } ?? "")
            """, [.text(textTag), .text(imageTag)] + values
        ) { row in
            body(row[0].int, KnowledgeSource(
                key: row[1].string,
                kind: KnowledgeSourceKind(rawValue: row[2].string) ?? .document,
                title: row[3].string,
                path: row[4].optionalString,
                folder: row[5].optionalString,
                metadata: (try? decoder.decode([String: String].self, from: Data(row[6].string.utf8))) ?? [:],
                stamp: row[11].string,
                state: KnowledgeSourceState(rawValue: Int(row[7].int)) ?? .failed,
                error: row[8].string,
                characters: Int(row[9].int),
                chunkCount: Int(row[12].int),
                embeddedCount: Int(row[13].int),
                addedAt: Date(timeIntervalSinceReferenceDate: row[10].double ?? 0)
            ))
        }
    }

    private func chunks(in collection: UUID, where clause: String, _ values: [KnowledgeSQLValue]) throws -> [KnowledgeStoredChunk] {
        try database(for: collection).rows("""
            SELECT id, source_id, ordinal, modality, loc_kind, loc_start, loc_end, loc_name, speaker, header, text, overlap, media
            FROM chunks \(clause)
            """, values
        ).map { row in
            KnowledgeStoredChunk(
                ref: KnowledgeChunkRef(collection: collection, id: row[0].int),
                sourceID: row[1].int,
                ordinal: Int(row[2].int),
                modality: KnowledgeModality(rawValue: row[3].string) ?? .text,
                location: Self.location(kind: row[4].string, start: row[5].double, end: row[6].double, name: row[7].optionalString),
                speaker: row[8].optionalString,
                header: row[9].string,
                text: row[10].string,
                overlap: Int(row[11].int),
                media: row[12].optionalString
            )
        }
    }

    private static func decodeCollection(_ row: [KnowledgeSQLValue]) -> KnowledgeCollection? {
        guard let id = UUID(uuidString: row[0].string), let kind = KnowledgeCollectionKind(rawValue: row[1].string) else { return nil }
        return KnowledgeCollection(id: id, kind: kind, name: row[2].string, createdAt: Date(timeIntervalSinceReferenceDate: row[3].double ?? 0))
    }

    private static func columns(
        for location: KnowledgeLocation
    ) -> (kind: String, start: KnowledgeSQLValue, end: KnowledgeSQLValue, name: KnowledgeSQLValue) {
        switch location {
        case .page(let number): ("page", .real(Double(number)), .real(Double(number)), .null)
        case .slide(let number): ("slide", .real(Double(number)), .real(Double(number)), .null)
        case .lines(let first, let last): ("lines", .real(Double(first)), .real(Double(last)), .null)
        case .named(let name): ("named", .null, .null, .text(name))
        case .time(let start, let end): ("time", .real(start), .real(end), .null)
        case .whole: ("whole", .null, .null, .null)
        }
    }

    private static func location(kind: String, start: Double?, end: Double?, name: String?) -> KnowledgeLocation {
        switch kind {
        case "page": .page(Int(start ?? 0))
        case "slide": .slide(Int(start ?? 0))
        case "lines": .lines(Int(start ?? 0), Int(end ?? start ?? 0))
        case "named": .named(name ?? "")
        case "time": .time(start: start ?? 0, end: end ?? start ?? 0)
        default: .whole
        }
    }

    private static func prepare(_ database: KnowledgeDatabase) throws {
        // Deleted text is overwritten in the file, not merely unlinked.
        try database.execute("PRAGMA secure_delete=ON")
        try database.execute("CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID")
        let version = try database.rows("SELECT value FROM metadata WHERE key = 'schema'").first?[0].string
        if version == schemaVersion { return }
        if let version { throw KnowledgeError.unsupportedSchema(version) }
        try database.transaction {
            for statement in schema { try database.execute(statement) }
            try database.execute("INSERT INTO metadata(key, value) VALUES ('schema', ?)", [.text(schemaVersion)])
        }
    }

    private static let schema = [
        """
        CREATE TABLE folders(path TEXT PRIMARY KEY, added REAL NOT NULL) WITHOUT ROWID
        """,
        """
        CREATE TABLE sources(
            id INTEGER PRIMARY KEY, key TEXT NOT NULL UNIQUE, kind TEXT NOT NULL, title TEXT NOT NULL,
            path TEXT, mime TEXT NOT NULL DEFAULT '', folder TEXT, meta TEXT NOT NULL DEFAULT '{}',
            stamp TEXT NOT NULL DEFAULT '', state INTEGER NOT NULL DEFAULT 0, error TEXT NOT NULL DEFAULT '',
            chars INTEGER NOT NULL DEFAULT 0, added REAL NOT NULL)
        """,
        "CREATE INDEX sources_state ON sources(state)",
        "CREATE INDEX sources_folder ON sources(folder)",
        """
        CREATE TABLE chunks(
            id INTEGER PRIMARY KEY, source_id INTEGER NOT NULL, ordinal INTEGER NOT NULL, modality TEXT NOT NULL,
            loc_kind TEXT NOT NULL, loc_start REAL, loc_end REAL, loc_name TEXT, speaker TEXT,
            header TEXT NOT NULL DEFAULT '', text TEXT NOT NULL DEFAULT '', overlap INTEGER NOT NULL DEFAULT 0,
            media TEXT, vector BLOB, vector_model TEXT NOT NULL DEFAULT '',
            attempts INTEGER NOT NULL DEFAULT 0, retry REAL NOT NULL DEFAULT 0)
        """,
        "CREATE INDEX chunks_source ON chunks(source_id, modality, ordinal)",
        "CREATE INDEX chunks_vector ON chunks(modality, vector_model)",
        """
        CREATE VIRTUAL TABLE chunk_text USING fts5(
            header, text, content='chunks', content_rowid='id', tokenize='unicode61 remove_diacritics 2')
        """,
        // Removing a passage removes its words from the index instead of only hiding them.
        "INSERT INTO chunk_text(chunk_text, rank) VALUES('secure-delete', 1)",
        """
        CREATE TRIGGER chunks_ai AFTER INSERT ON chunks BEGIN
            INSERT INTO chunk_text(rowid, header, text) VALUES (new.id, new.header, new.text);
        END
        """,
        """
        CREATE TRIGGER chunks_ad AFTER DELETE ON chunks BEGIN
            INSERT INTO chunk_text(chunk_text, rowid, header, text) VALUES ('delete', old.id, old.header, old.text);
        END
        """,
        """
        CREATE TRIGGER chunks_au AFTER UPDATE OF header, text ON chunks BEGIN
            INSERT INTO chunk_text(chunk_text, rowid, header, text) VALUES ('delete', old.id, old.header, old.text);
            INSERT INTO chunk_text(rowid, header, text) VALUES (new.id, new.header, new.text);
        END
        """,
    ]
}
