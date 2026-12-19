import CryptoKit
import Foundation
import NativServerKit

struct StudioConfirmedFailure: LocalizedError {
    let message: String
    let output: String
    var errorDescription: String? { message }
}

enum StudioActionCheck {
    static func scopeID(_ scope: ChatToolScope?) -> String? {
        guard let scope else { return nil }
        let parts = [scope.projectID?.uuidString ?? "", scope.fileReadRootPath ?? "",
                     scope.fileWriteRootPath ?? "", String(scope.projectToolsEnabled)]
        return Data(SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))).base64EncodedString()
    }

    /// The model's text cannot create a shareable URL. Require the built-in
    /// writer's receipt, a file in its authorized folder and a matching digest.
    static func verifiedFile(_ payload: [String: Any], root: String?) throws -> URL {
        guard payload["verified"] as? Bool == true, let root, !root.isEmpty,
              let name = payload["resolved_path"] as? String,
              let expected = payload["sha256"] as? String else {
            throw StudioProblem("Het schrijfbewijs is onvolledig. Controleer het bestand.")
        }
        let parent = URL(filePath: root).standardizedFileURL.resolvingSymlinksInPath()
        let file = URL(filePath: name, relativeTo: parent.appendingPathComponent("", isDirectory: true))
            .standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(parent.path + "/"),
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw StudioProblem("Het resultaat valt buiten de toegestane map.")
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        let actual = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else { throw StudioProblem("De inhoud is gewijzigd na de schrijfactie.") }
        return file
    }
}

struct StudioToolReceipt {
    let content: String
    var files: [URL] = []

    init(_ text: String) { content = text }

    func evidence(for tool: String) -> String {
        let bytes = Data(content.utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return "\(tool) · toolantwoord van \(bytes.count) bytes · SHA-256 \(hash)"
    }

    init(_ outcome: ChatToolExecutionOutcome, name: String, root: String?) throws {
        content = outcome.content
        let payload = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any]
        if name == "terminal" {
            guard let payload, payload["timed_out"] as? Bool == false,
                  let code = payload["exit_code"] as? Int else {
                throw StudioProblem("Proces onderbroken of eindstatus onbekend. Controleer de werkmap.")
            }
            if code != 0 || payload["ok"] as? Bool != true {
                throw StudioConfirmedFailure(message: "Opdracht mislukt met exitcode \(code). Controleer de uitvoer.",
                                             output: content)
            }
        }
        if payload?["ok"] as? Bool == false || payload?["isError"] as? Bool == true {
            let reason = payload?["error"] as? String ?? "De tool meldde een fout."
            throw StudioConfirmedFailure(message: reason, output: content)
        }
        if name == "write_file" || name == "patch" {
            let file = try StudioActionCheck.verifiedFile(payload ?? [:], root: root)
            if try file.resourceValues(forKeys: [.fileSizeKey]).fileSize != 0 { files.append(file) }
        }
        if name == "generate_image" {
            guard !outcome.attachments.isEmpty else { throw StudioProblem("Geen beeld ontvangen.") }
            for var image in outcome.attachments {
                _ = try image.externalize()
                guard let url = image.assetFileURL, image.imageData?.isEmpty == false else {
                    throw StudioProblem("De afbeelding is niet beschikbaar.")
                }
                files.append(url)
            }
        }
        if let kind = ChatGenerationToolRegistry.modality(for: name),
           GenerationChatJobReference.parse(content)?.modality != kind {
            throw StudioProblem("De mediataak gaf geen controleerbaar taaknummer terug.")
        }
    }
}

extension StudioStore {
    func pinnedTools(in graph: StudioGraph) -> [String: String] {
        var result: [String: String] = [:]
        for node in graph.nodes where node.kind == .tool {
            result[node.tool] = StudioToolCatalog.shared.version(node.tool)
        }
        return result
    }

    func completeMedia(id: UUID, node: StudioNode, state: StudioStep) async throws {
        var step = state
        _ = try checkedRun(id)
        guard let ref = state.pendingMedia, ref.modality == ChatGenerationToolRegistry.modality(for: node.tool),
              ref == GenerationChatJobReference.parse(state.output) else {
            throw StudioProblem("Onbekende mediataak.")
        }
        step.phase = .running
        step.detail = "Wacht op media · " + ref.jobID
        guard update(id, { $0.steps[node.id] = step }) else { throw CancellationError() }
        guard let connection = model?.generationConnection(), let host = connection.baseURL.host,
              ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else {
            throw StudioProblem("Start de lokale server om de mediataak te hervatten.")
        }
        let client = NativGenerationClient(modality: ref.modality, connection: connection.bound(to: ref.storeID))
        let deadline = ContinuousClock.now.advanced(by: .seconds(7200))
        while .now < deadline {
            let current = try checkedRun(id)
            let job = try await client.job(id: ref.jobID)
            _ = try checkedRun(id)
            guard job.jobID == ref.jobID, job.sessionID == ref.sessionID,
                  job.storeID == ref.storeID, job.modality == ref.modality else {
                throw StudioProblem("De mediataak hoort bij een andere bibliotheek.")
            }
            if job.state == .succeeded, let assetID = job.assetID {
                let media = try await client.asset(id: assetID)
                guard !media.trashed, media.jobID == ref.jobID, media.assetID == assetID,
                      media.modality == ref.modality, media.storeID == ref.storeID else {
                    throw StudioProblem("Het bronbestand is verwijderd of gewijzigd.")
                }
                let file = try await GenerationMediaCache.shared.acquire(asset: media, client: client)
                let clip = try await StudioMontageClip.read(file, audio: ref.modality == .music, title: node.title)
                _ = try checkedRun(id)
                let item = try await publishFile(file, runID: id, nodeID: node.id, final: false)
                _ = try checkedRun(id)
                guard item.bytes == media.byteSize, item.digest == media.sha256.lowercased() else {
                    throw StudioProblem("Het mediabestand is tijdens de overdracht gewijzigd.")
                }
                step.evidence = (step.evidence ?? []) + [item.name + " · " + item.digest]
                step.detail = String(format: "%.2f s · %@", clip.duration, ref.jobID)
                step.phase = .done
                step.pendingMedia = nil
                step.mediaStopRequested = nil
                step.finished = .now
                guard update(id, { $0.steps[node.id] = step }) else { throw CancellationError() }
                return
            }
            if job.state.isTerminal {
                let reason = job.error.map { " · " + String($0.message.prefix(600)) } ?? ""
                throw StudioProblem(GenerationPresentation.status(job) + reason + " · " + ref.jobID)
            }
            guard current.host == StudioSync.nodeID else { throw CancellationError() }
            try await Task.sleep(for: .seconds(3))
        }
        throw StudioProblem("De taak loopt nog. Hervat om dezelfde mediataak opnieuw te controleren.")
    }
}

extension StudioRun {
    var outstandingMedia: [UUID] {
        guard !simulated else { return [] }
        return graph.nodes.compactMap { node in
            guard node.kind == .tool, node.target == host, ChatGenerationToolRegistry.modality(for: node.tool) != nil,
                  let step = steps[node.id], step.dispatched, ![.done, .skipped, .cancelled].contains(step.phase)
            else { return nil }
            return node.id
        }
    }
}

extension StudioStore {
    /// Submission can finish while the user is pressing Pause or Stop. Store
    /// that receipt without ever promoting the interrupted workflow to running.
    func keepLateMediaReceipt(id: UUID, node: StudioNode, receipt: StudioStep) -> Bool {
        guard let value = run(id), value.phase != .running else { return false }
        guard value.phase == .uncertain, value.host == StudioSync.nodeID,
              let original = value.steps[node.id], let stop = original.mediaStopRequested,
              original.dispatched, original.actionID == receipt.actionID, original.pendingMedia == nil,
              let ref = receipt.pendingMedia, ref == GenerationChatJobReference.parse(receipt.output),
              ref.modality == ChatGenerationToolRegistry.modality(for: node.tool) else { return true }
        update(id) { value in
            var saved = receipt
            saved.mediaStopRequested = stop
            saved.phase = stop ? .waiting : .queued
            saved.detail = stop ? "Wacht op bevestiging van de mediaserver." : "Mediataak bewaard voor hervatting."
            value.steps[node.id] = saved
            if !stop && !value.steps.values.contains(where: { $0.phase == .uncertain }) {
                value.phase = .paused
                value.detail = "Hervat om dezelfde mediataak te controleren."
            }
        }
        return true
    }

    /// The normal Studio tick revisits unconfirmed stops after a restart or
    /// connection loss. A pending stop cannot resume or dispatch a new job.
    func followMediaStops() {
        guard let connection = model?.generationConnection() else { return }
        for value in library.runs where value.host == StudioSync.nodeID && value.phase == .uncertain && jobs[value.id] == nil {
            let ids = value.outstandingMedia.filter { value.steps[$0]?.mediaStopRequested == true }
            guard !ids.isEmpty else { continue }
            let runID = value.id
            jobs[runID] = Task { [weak self] in
                guard let self else { return }
                defer { jobs[runID] = nil }
                for nodeID in ids {
                    do {
                        try await reconcileMediaStop(runID, nodeID: nodeID, connection: connection)
                    } catch {
                        guard let current = run(runID), current.phase == .uncertain,
                              current.steps[nodeID]?.mediaStopRequested == true else { continue }
                        let detail = "Stop nog niet bevestigd. " + error.localizedDescription
                        if current.detail != detail { update(runID) { $0.detail = detail } }
                    }
                }
            }
        }
    }

    /// The local submission journal is independent of the shared Studio
    /// snapshot. A peer's job ID alone never authorizes cancellation.
    func reconcileMediaStop(_ id: UUID, nodeID: UUID, connection: GenerationConnection,
                            journal: GenerationIntentJournal = .shared, session: URLSession? = nil) async throws {
        guard let value = run(id), value.phase == .uncertain, value.host == StudioSync.nodeID,
              value.outstandingMedia.contains(nodeID), let node = value.graph.node(nodeID),
              let kind = ChatGenerationToolRegistry.modality(for: node.tool),
              let step = value.steps[nodeID], step.mediaStopRequested == true else { return }
        guard let host = connection.baseURL.host, ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host),
              let intent = try await journal.intent(id: "studio-\(id)-\(nodeID)"),
              intent.connectionID == "studio-local:" + connection.baseURL.absoluteString,
              intent.modality == kind.rawValue, let jobID = intent.jobID, !intent.storeID.isEmpty,
              let request = try? JSONDecoder().decode([String: GenerationJSONValue].self, from: intent.request),
              request["allow_remote"]?.boolValue == false else {
            throw StudioProblem("Controleer het lokale ontvangstbewijs van de mediataak.")
        }
        if let ref = step.pendingMedia {
            guard ref.jobID == jobID, ref.storeID == intent.storeID, ref.modality == kind,
                  ref == GenerationChatJobReference.parse(step.output) else {
                throw StudioProblem("Het taaknummer hoort bij een andere opdracht.")
            }
        }
        let client = NativGenerationClient(modality: kind, connection: connection.bound(to: intent.storeID), session: session)
        var job = try await client.job(id: jobID)
        let sessionID = step.pendingMedia?.sessionID ?? job.sessionID
        func verify(_ job: GenerationJob) throws {
            try Task.checkCancellation()
            guard let current = run(id), current.host == StudioSync.nodeID,
                  current.phase == .uncertain, current.steps[nodeID] == step,
                  job.jobID == jobID, job.storeID == intent.storeID, job.modality == kind,
                  job.sessionID == sessionID, !sessionID.isEmpty else {
                throw StudioProblem("De identiteit van de mediataak is gewijzigd.")
            }
        }
        try verify(job)
        if !job.state.isTerminal && job.state != .cancelRequested {
            job = try await client.cancel(jobID: jobID)
            try verify(job)
        }
        guard job.state.isTerminal, job.remoteReservation != "reserved" else { return }
        let status = GenerationPresentation.status(job) + " · " + jobID
        update(id) { current in
            var result = step
            result.phase = .cancelled
            result.mediaStopRequested = nil
            result.finished = Date()
            result.detail = status
            result.evidence = (result.evidence ?? []) + [status]
            current.steps[nodeID] = result
            if current.steps.values.allSatisfy({ $0.mediaStopRequested != true && $0.phase != .uncertain }) {
                current.phase = .cancelled
                current.detail = job.state == .succeeded
                    ? "Opdracht gestopt. Het mediaresultaat was al voltooid en blijft bewaard."
                    : "Opdracht gestopt. " + status
            }
        }
    }
}
