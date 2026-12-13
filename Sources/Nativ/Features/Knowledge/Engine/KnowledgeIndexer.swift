import Foundation

/// Reads sources and makes their vectors in the background, one small step at a time.
///
/// Per collection the order is: documents, then the vectors of their text (so documents are searchable
/// by meaning first), then pictures and their vectors, then sound and video. Every step is recorded in
/// the index, so work resumes where it stopped after a pause or a restart.
actor KnowledgeIndexer {
    enum Priority: Sendable {
        /// A chat is waiting for this collection: it goes first and ignores `setPaused`.
        case interactive
        case background
        /// Sources found by a window, startup scan or file watcher. Defer inference until a request.
        case discovery
    }

    static let textBatch = 16
    /// A passage whose vector failed is left alone this long before the next try.
    static let retryDelay: TimeInterval = 60

    private let store: KnowledgeStore
    private var embedder: (any KnowledgeEmbedding)?
    private var transcriber: (any KnowledgeTranscribing)?
    private(set) var models = KnowledgeModelSelection()
    private var onProgress: (@Sendable (UUID, KnowledgeProgress) -> Void)?

    private var queue: [UUID] = []
    /// Counts the times a collection was queued, to notice sources added while a pass was finishing.
    private var queued: [UUID: Int] = [:]
    private var interactive: Set<UUID> = []
    private var isPaused = false
    /// The server did not answer: steps that need it are skipped until `wake()`.
    private var serverIsDown = false
    private var worker: Task<Void, Never>?

    /// How long to wait before asking a busy server again; it doubles up to half a minute.
    private let busyDelay: Duration

    init(store: KnowledgeStore, busyDelay: Duration = .seconds(1)) {
        self.store = store
        self.busyDelay = busyDelay
    }

    // MARK: - Setup

    /// Sets what the indexer works with. A different model makes every passage due again.
    func configure(embedder: (any KnowledgeEmbedding)?, transcriber: (any KnowledgeTranscribing)?, models: KnowledgeModelSelection) async {
        let changed = models != self.models
        self.embedder = embedder
        self.transcriber = transcriber
        self.models = models
        guard changed else { return }
        // Already-requested work must not start a new model just because a preference changed.
        worker?.cancel()
        queue.removeAll()
        queued.removeAll()
        interactive.removeAll()
        try? await store.setAllPending()
    }

    func observeProgress(_ observer: (@Sendable (UUID, KnowledgeProgress) -> Void)?) {
        onProgress = observer
    }

    /// Holds background work, for instance while a chat model is answering. Interactive work goes on.
    func setPaused(_ paused: Bool) {
        isPaused = paused
        if !paused { start() }
    }

    /// Explicitly resumes all pending collections.
    func wake() async {
        serverIsDown = false
        for collection in (try? await store.pendingCollections()) ?? [] where !queue.contains(collection) {
            queue.append(collection)
        }
        start()
    }

    // MARK: - Sources

    /// Records sources and queues their collection. Text and records are cut into passages at once;
    /// files are read in the background. A file that does not exist is skipped.
    func add(_ inputs: [KnowledgeSourceInput], to collection: UUID, priority: Priority = .background) async throws {
        for input in inputs {
            switch input.content {
            case .file(let url, _):
                guard let stamp = KnowledgeIngestion.stamp(ofFileAt: url) else { continue }
                try await store.upsertSource(input, kind: input.kind ?? KnowledgeIngestion.kind(ofFileAt: url), stamp: stamp, in: collection)
            case .text(let text):
                let stamp = KnowledgeIngestion.stamp(of: input.title + "\n" + text)
                guard try await store.upsertSource(input, kind: input.kind ?? .document, stamp: stamp, in: collection) else { continue }
                let lines = text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
                let drafts = KnowledgeChunker.chunks(title: input.title, sections: [.init(location: .lines(1, lines), text: text)])
                try await store.replaceChunks(of: input.key, with: drafts, characters: text.count, stamp: stamp, in: collection)
            case .records(let records):
                let body = records.map { "\($0.start ?? -1)|\($0.speaker ?? "")|\($0.text)" }.joined(separator: "\n")
                let stamp = KnowledgeIngestion.stamp(of: input.title + "\n" + body)
                guard try await store.upsertSource(input, kind: input.kind ?? .records, stamp: stamp, in: collection) else { continue }
                let drafts = KnowledgeChunker.chunks(title: input.title, records: records)
                try await store.replaceChunks(
                    of: input.key, with: drafts, characters: records.reduce(0) { $0 + $1.text.count }, stamp: stamp, in: collection)
            }
        }
        try await enqueue(collection, priority: priority)
    }

    func remove(_ keys: [String], from collection: UUID) async throws {
        try await store.removeSources(keys, in: collection)
        await report(collection)
    }

    func retryFailed(in collection: UUID) async throws {
        try await store.retryFailedSources(in: collection)
        try await enqueue(collection, priority: .background)
    }

    /// Waits until the collection is fully indexed or `timeout` has passed, and returns where it stands.
    /// The collection is treated as interactive meanwhile.
    func wait(for collection: UUID, timeout: Duration) async -> KnowledgeProgress? {
        try? await enqueue(collection, priority: .interactive)
        let deadline = ContinuousClock.now + timeout
        while true {
            let progress = try? await store.progress(of: collection, textTag: models.textTag, imageTag: models.imageTag)
            guard let progress, !progress.isComplete, !serverIsDown, ContinuousClock.now < deadline, !Task.isCancelled else {
                return progress
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    // MARK: - The worker

    private func enqueue(_ collection: UUID, priority: Priority) async throws {
        try await store.setPending(true, for: collection)
        guard priority != .discovery else { return }
        serverIsDown = false
        queued[collection, default: 0] += 1
        if !queue.contains(collection) { queue.append(collection) }
        if priority == .interactive { interactive.insert(collection) }
        start()
    }

    private func start() {
        guard worker == nil, next() != nil else { return }
        worker = Task { [weak self] in await self?.run() }
    }

    private func next() -> UUID? {
        queue.first { interactive.contains($0) } ?? (isPaused ? nil : queue.first)
    }

    private func run() async {
        defer {
            worker = nil
            start()
        }
        while !Task.isCancelled, let collection = next() {
            do {
                let mark = queued[collection]
                if try await step(collection) {
                    await report(collection)
                    continue
                }
                // Nothing left that can be done now. What waits for the server stays marked as due.
                try Task.checkCancellation()
                if !serverIsDown { try await store.setPending(false, for: collection) }
                if queued[collection] != mark {
                    // Sources arrived while this pass was finishing.
                    try await store.setPending(true, for: collection)
                    continue
                }
            } catch is CancellationError {
                return
            } catch {
                // The collection was deleted, or its index cannot be read: it has nothing more to do.
            }
            queue.removeAll { $0 == collection }
            queued[collection] = nil
            interactive.remove(collection)
            await report(collection)
        }
    }

    /// Does one piece of work for the collection. Returns `false` when nothing is left that can be done now.
    private func step(_ collection: UUID) async throws -> Bool {
        if let source = try await store.pendingSources(in: collection, kinds: [.document, .web, .records]).first {
            try await read(source, in: collection)
            return true
        }
        if try await server({ try await self.embedText(in: collection) }) { return true }
        if let source = try await store.pendingSources(in: collection, kinds: [.image]).first {
            try await read(source, in: collection)
            return true
        }
        if try await server({ try await self.embedPictures(in: collection) }) { return true }
        if !serverIsDown, let source = try await store.pendingSources(in: collection, kinds: [.audio, .video]).first {
            _ = try await server {
                try await self.read(source, in: collection)
                return true
            }
            return true
        }
        return false
    }

    /// Runs a step that needs the model server. An unreachable server is remembered instead of thrown,
    /// so work that does not need it goes on.
    private func server(_ work: () async throws -> Bool) async throws -> Bool {
        guard !serverIsDown else { return false }
        do {
            return try await work()
        } catch KnowledgeServerError.unreachable {
            serverIsDown = true
            return false
        }
    }

    private func read(_ source: KnowledgeSource, in collection: UUID) async throws {
        var ingestion = KnowledgeIngestion()
        if let transcriber, let model = models.speech {
            let delay = busyDelay
            ingestion.transcribe = { wav in try await Self.whenFree(delay) { try await transcriber.transcribe(wav: wav, model: model) } }
        }
        do {
            let output = try await ingestion.read(source, mediaDirectory: store.mediaDirectory(for: collection))
            try await store.replaceChunks(
                of: source.key, with: output.drafts, characters: output.characters, note: output.note, stamp: source.stamp, in: collection)
        } catch let failure as KnowledgeIngestion.Failure {
            try await store.setState(failure == .missing ? .missing : .failed, error: failure.rawValue, of: source.key, in: collection)
        } catch KnowledgeServerError.failed {
            try await store.setState(.failed, error: "failed", of: source.key, in: collection)
        }
    }

    private func embedText(in collection: UUID) async throws -> Bool {
        guard let embedder, let (model, profile) = models.textEmbedder else { return false }
        let tag = profile.tag(for: model)
        let chunks = try await store.chunksAwaitingVectors(in: collection, modality: .text, tag: tag, limit: Self.textBatch)
        guard !chunks.isEmpty else { return false }
        let texts = chunks.map { profile.document(for: $0.header.isEmpty ? $0.text : $0.header + "\n" + $0.text) ?? $0.text }
        do {
            let vectors = try await Self.whenFree(busyDelay) { try await embedder.embed(texts: texts, model: model) }
            try await store.setVectors(zip(chunks, vectors).map { (id: $0.ref.id, vector: $1) }, tag: tag, dimensions: profile.dimensions, in: collection)
        } catch KnowledgeServerError.failed {
            // One passage the model cannot take must not cost its neighbours their vectors.
            for (chunk, text) in zip(chunks, texts) {
                do {
                    let vector = try await Self.whenFree(busyDelay) { try await embedder.embed(texts: [text], model: model) }
                    try await store.setVectors([(id: chunk.ref.id, vector: vector.first ?? [])], tag: tag, dimensions: profile.dimensions, in: collection)
                } catch KnowledgeServerError.failed {
                    try await store.deferVectors([chunk.ref.id], until: Date().addingTimeInterval(Self.retryDelay), in: collection)
                }
            }
        }
        return true
    }

    private func embedPictures(in collection: UUID) async throws -> Bool {
        guard let embedder, let (model, profile) = models.imageEmbedder else { return false }
        let tag = profile.tag(for: model)
        let chunks = try await store.chunksAwaitingVectors(in: collection, modality: .image, tag: tag, limit: 4)
        for chunk in chunks {
            do {
                guard let media = chunk.media else { throw KnowledgeServerError.failed(0, "The passage has no picture.") }
                let picture = store.mediaDirectory(for: collection).appendingPathComponent(media)
                let vector = try await Self.whenFree(busyDelay) { try await embedder.embed(imageAt: picture, model: model) }
                try await store.setVectors([(id: chunk.ref.id, vector: vector)], tag: tag, dimensions: profile.dimensions, in: collection)
            } catch let error where !(error is CancellationError) && error as? KnowledgeServerError != .unreachable {
                try await store.deferVectors([chunk.ref.id], until: Date().addingTimeInterval(Self.retryDelay), in: collection)
            }
        }
        return !chunks.isEmpty
    }

    private func report(_ collection: UUID) async {
        guard let onProgress,
              let progress = try? await store.progress(of: collection, textTag: models.textTag, imageTag: models.imageTag) else { return }
        onProgress(collection, progress)
    }

    /// Runs `work`, waiting and trying again for as long as another job holds the computer's model capacity.
    /// A busy server is not a failure, so it is not counted as an attempt.
    static func whenFree<T: Sendable>(_ firstDelay: Duration, _ work: @Sendable () async throws -> T) async throws -> T {
        var delay = firstDelay
        while true {
            try Task.checkCancellation()
            do {
                return try await work()
            } catch KnowledgeServerError.busy {
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(30))
            }
        }
    }
}
