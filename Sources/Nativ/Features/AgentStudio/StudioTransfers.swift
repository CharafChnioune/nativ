import Foundation
import Observation

@MainActor @Observable
final class StudioTransfers {
    private struct Verified {
        let file: StudioFile
        let url: URL
        let modified: Date
    }

    private struct Replica {
        let file: StudioFile
        let state: StudioFileAvailability
    }
    private var remote: [String: [UUID: Replica]] = [:]
    @ObservationIgnored private var lastAttempt: [UUID: ContinuousClock.Instant] = [:]
    private var copies: [UUID: Verified] = [:]
    private(set) var progress: [UUID: Int64] = [:]
    private(set) var issues: [UUID: String] = [:]
    private(set) var conflicts = Set<UUID>()
    @ObservationIgnored private var storage: StudioFileVault?
    @ObservationIgnored private var tasks: [UUID: Task<URL?, Error>] = [:]

    func vault(_ url: URL) -> StudioFileVault {
        if let storage { return storage }
        let vault = StudioFileVault(root: url.deletingLastPathComponent().appending(path: "Bestanden"))
        storage = vault
        return vault
    }

    var offers: [StudioFileOffer] {
        copies.values.compactMap { copy in
            guard let url = verified(copy.file) else { return nil }
            return StudioFileOffer(file: copy.file, path: url.path)
        }
    }

    func availability(_ files: [StudioFile]) -> [StudioFileAvailability] {
        files.compactMap { file in
            let ready = verified(file) != nil
            guard ready || progress[file.id] != nil else { return nil }
            return StudioFileAvailability(id: file.id, digest: file.digest,
                transferred: ready ? file.bytes : progress[file.id] ?? 0, complete: ready)
        }
    }

    func receive(_ snapshots: [StudioLibrary]) {
        var next = [String: [UUID: Replica]]()
        for snapshot in snapshots {
            guard let node = snapshot.toolHost, node != StudioSync.nodeID else { continue }
            let files = Dictionary((snapshot.files ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for state in snapshot.availability ?? [] {
                guard let file = files[state.id], state.matches(file) else { continue }
                next[node, default: [:]][file.id] = Replica(file: file, state: state)
            }
        }
        remote = next
    }

    func status(_ file: StudioFile, on peer: String) -> StudioFileAvailability? {
        guard let copy = remote[peer]?[file.id], copy.file == file else { return nil }
        return copy.state
    }

    private func replicas(_ file: StudioFile) -> [String] {
        remote.keys.filter { status(file, on: $0)?.complete == true }
    }

    func verified(_ file: StudioFile) -> URL? {
        guard let copy = copies[file.id], copy.file == file else { return nil }
        // Use a fresh URL so Foundation cannot reuse the previous file stamp.
        let url = URL(filePath: copy.url.path)
        guard let info = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey,
                                                          .isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              info.contentModificationDate == copy.modified, info.fileSize.map(Int64.init) == file.bytes else { return nil }
        return copy.url
    }

    func confirm(_ url: URL, for file: StudioFile) throws {
        let info = try url.resourceValues(forKeys: [.contentModificationDateKey])
        guard let modified = info.contentModificationDate else { throw StudioTransferError.invalid }
        issues[file.id] = nil
        conflicts.remove(file.id)
        copies[file.id] = Verified(file: file, url: url, modified: modified)
    }

    func invalidate(_ file: StudioFile) {
        copies[file.id] = nil
        conflicts.remove(file.id)
    }

    func refresh(_ files: [StudioFile], vault: StudioFileVault, needed: (StudioFile) -> Bool) {
        var queue: [(StudioFile, Bool)] = []
        for file in files where tasks[file.id] == nil {
            if copies[file.id] != nil {
                if verified(file) != nil { continue }
                invalidate(file)
            }
            let fetch = needed(file) && (file.source != StudioSync.nodeID || !replicas(file).isEmpty)
            let local = FileManager.default.fileExists(atPath: file.location(in: vault.root).path)
            guard local || fetch || file.source == StudioSync.nodeID else { continue }
            queue.append((file, fetch))
        }
        // An unavailable or damaged source must not starve other files.
        let cutoff = ContinuousClock.now.advanced(by: .seconds(-10))
        let sorted = queue.sorted { left, right in
            let lhs = lastAttempt[left.0.id], rhs = lastAttempt[right.0.id]
            if (lhs == nil) != (rhs == nil) { return lhs == nil }
            if left.0.final != right.0.final, lhs == nil { return left.0.final }
            return (lhs ?? cutoff) < (rhs ?? cutoff)
        }
        for (file, fetch) in sorted where tasks.count < 2 {
            if let last = lastAttempt[file.id], last > cutoff, issues[file.id] != nil { continue }
            _ = start(file, vault: vault, fetch: fetch)
        }
    }

    func start(_ file: StudioFile, vault: StudioFileVault, fetch: Bool) -> Task<URL?, Error> {
        if let existing = tasks[file.id] { return existing }
        let available = replicas(file)
        lastAttempt[file.id] = .now
        progress[file.id] = 0
        let task = Task<URL?, Error> {
            defer {
                tasks[file.id] = nil
                progress[file.id] = nil
            }
            do {
                let local: URL
                if fetch && (file.source != StudioSync.nodeID || !available.isEmpty) {
                    local = try await vault.download(file, load: { offset in
                        try await StudioSync.chunk(file, offset: offset, replicas: available)
                    }, progress: { done in await self.report(done, for: file.id) })
                } else if let url = try await vault.verify(file) {
                    local = url
                } else {
                    throw StudioTransferError.unavailable
                }
                try confirm(local, for: file)
                return local
            } catch {
                invalidate(file)
                issues[file.id] = error.localizedDescription
                if case StudioTransferError.conflict = error { conflicts.insert(file.id) }
                throw error
            }
        }
        tasks[file.id] = task
        return task
    }

    private func report(_ offset: Int64, for file: UUID) { progress[file] = offset }
}

extension StudioStore {
    func refreshTransfers() {
        let files = (library.files ?? []).filter { file in
            file.valid && library.runs.contains { file.belongs(to: $0) }
        }
        transfers.refresh(files, vault: transfers.vault(url)) { file in
            (file.final && file.destination == StudioSync.nodeID) ||
                library.offlineTeams?.contains(file.project) == true || library.requestedFiles?.contains(file.id) == true
        }
    }

    /// Finishing a workflow and delivering its results are separate operations.
    /// A retry only checks recorded receipts. It never schedules a tool again.
    func finishDelivery(_ id: UUID) -> Bool {
        guard let run = run(id), run.host == StudioSync.nodeID,
              run.phase == .running || run.phase == .waiting else { return false }
        let files = (library.files ?? []).filter { $0.final && $0.belongs(to: run) }
        if run.phase == .waiting {
            let expected = run.graph.nodes.filter { run.single == nil || run.single == $0.id }
            guard !files.isEmpty, !expected.isEmpty,
                  expected.allSatisfy({ node in
                      guard let step = run.steps[node.id] else { return false }
                      return step.phase == .done || step.phase == .skipped
                  }) else { return false }
        }
        let delivered = files.allSatisfy { file in
            if file.destination == StudioSync.nodeID { return transfers.verified(file) != nil }
            return transfers.status(file, on: file.destination)?.complete == true
        }
        if !delivered {
            if run.phase == .running {
                update(id) {
                    $0.phase = .waiting
                    $0.detail = "Wacht op de gecontroleerde eindbestanden op de werk-Mac."
                }
            }
            return false
        }
        return update(id) {
            $0.phase = .done
            $0.detail = ""
        }
    }

    func finishReadyDeliveries() {
        for run in library.runs where run.host == StudioSync.nodeID && run.phase == .waiting && jobs[run.id] == nil {
            if finishDelivery(run.id) {
                preparations[run.id] = nil
                learnAfterExecution(run.id)
            }
        }
    }

    func canReportDelivery(_ run: StudioRun) -> Bool {
        guard run.phase == .done else { return false }
        return (library.files ?? []).allSatisfy { file in
            !file.final || file.destination != StudioSync.nodeID || !file.belongs(to: run) ||
                transfers.verified(file) != nil
        }
    }

    func offline(_ value: Bool, project: UUID) async throws {
        let files = (library.files ?? []).filter { $0.project == project }
        if value {
            try await transfers.vault(url).checkRoom(for: files)
            for item in files { transfers.invalidate(item) }
        }
        let prior = library.offlineTeams
        var pinned = prior ?? []
        if value { pinned.insert(project) } else { pinned.remove(project) }
        library.offlineTeams = pinned
        guard save() else {
            library.offlineTeams = prior
            throw StudioProblem("Offlinekeuze niet opgeslagen.")
        }
        refreshTransfers()
    }

    func localFile(_ item: StudioFile) async throws -> URL {
        guard item.valid, library.files?.contains(item) == true, library.runs.contains(where: { item.belongs(to: $0) })
        else { throw StudioTransferError.invalid }
        let prior = library.requestedFiles
        if prior?.contains(item.id) != true {
            library.requestedFiles = (prior ?? []).union([item.id])
            guard save() else {
                library.requestedFiles = prior
                throw StudioProblem("Aanvraag niet opgeslagen.")
            }
        }
        guard let file = try await transfers.start(item, vault: transfers.vault(url), fetch: true).value else {
            throw StudioTransferError.unavailable
        }
        return file
    }

    func releaseCache(_ file: StudioFile) async throws {
        guard let replica = transfers.status(file, on: file.source), replica.complete else {
            throw StudioTransferError.unavailable
        }
        let pinned = library.offlineTeams?.contains(file.project) == true
        try await transfers.vault(url).releaseCache(file, host: StudioSync.nodeID, replica: replica, pinned: pinned)
        transfers.invalidate(file)
        library.requestedFiles?.remove(file.id)
        save()
    }

    func saveChange(_ file: StudioFile) async throws {
        let vault = transfers.vault(url)
        let item = try await publishFile(file.location(in: vault.root), runID: file.run, nodeID: file.node,
                                         final: file.final, parent: file.id)
        try await vault.preserveChange(file, as: item)
        transfers.invalidate(file)
        refreshTransfers()
    }

    @discardableResult
    func publishFile(_ file: URL, runID: UUID, nodeID: UUID?, final: Bool, parent: UUID? = nil) async throws -> StudioFile {
        guard let owner = run(runID), !owner.simulated,
              nodeID == nil || owner.graph.nodes.contains(where: { $0.id == nodeID }) else {
            throw StudioTransferError.invalid
        }
        let vault = transfers.vault(url)
        let previous = (library.files ?? []).filter {
            $0.run == runID && $0.node == nodeID && $0.name == file.lastPathComponent && $0.final == final
        }
        let revisions = Set(previous.compactMap(\.parent))
        let heads = previous.filter { !revisions.contains($0.id) }
        let predecessor = parent ?? (heads.count == 1 ? heads.first?.id : nil)
        let item = try await vault.importFile(file, project: owner.team, run: runID, version: owner.version.id,
            node: nodeID, source: StudioSync.nodeID, destination: owner.deliveryHost ?? owner.host,
            final: final, parent: predecessor)
        let before = library.files
        library.files = (before ?? []) + [item]
        guard save() else {
            library.files = before
            throw StudioProblem("Bestand bewaard, maar de versie kon niet worden geregistreerd.")
        }
        try transfers.confirm(item.location(in: vault.root), for: item)
        return item
    }
}
