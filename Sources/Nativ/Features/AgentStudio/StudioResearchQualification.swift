#if DEBUG
import Foundation
import NativServerKit

/// Signed, opt-in trial. Use a public pair with a common original release.
/// The model receives only verified public figures and chooses a recommendation.
/// Native code independently checks the answer before delivering the editable file.
@MainActor
enum StudioResearchQualification {
    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard let model = store.model, let modelID = StudioQualification.languageModel(model), !modelID.isEmpty else {
            throw StudioProblem("Kies eerst een MLX-taalmodel voor de onderzoeksproef.")
        }
        let manager = FileManager.default
        let evidence = folder.appendingPathComponent("research")
        try manager.createDirectory(at: evidence, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let local = try? await LocalModelLibrary.availableModels(searchPaths: model.clientSettings.localModelSearchPaths)
        let installed = (local ?? []).filter { $0.source != .peer && $0.sizeBytes != nil }
        // Never send the user's installed model list or project data to the Hub.
        let families = ["Qwen3-4B", "Qwen3-8B"]
        let family = families.first { name in
            installed.contains { $0.repoID == "mlx-community/\(name)-4bit" || $0.repoID == "mlx-community/\(name)-8bit" }
        } ?? families[0]
        let ids = [4, 8].map { "mlx-community/\(family)-\($0)bit" }
        var lookups = [StudioDiscovery.SearchResults]()
        for id in ids {
            let query = String(decoding: try JSONEncoder().encode(["query": id]), as: UTF8.self)
            let raw = try await StudioDiscovery.execute(StudioDiscovery.search, arguments: query)
            let found = try JSONDecoder().decode(StudioDiscovery.SearchResults.self, from: Data(raw.utf8))
            guard found.results.contains(where: { $0.repo_id == id }) else {
                throw StudioProblem("Geen openbare MLX-variant voor \(id) gevonden in Discover.")
            }
            lookups.append(found)
        }
        try JSONEncoder().encode(lookups).write(to: evidence.appendingPathComponent("search.json"), options: .atomic)
        let requested = String(decoding: try JSONEncoder().encode(["repo_ids": ids]), as: UTF8.self)
        let raw = try await StudioDiscovery.execute(StudioDiscovery.card, arguments: requested)
        try Data(raw.utf8).write(to: evidence.appendingPathComponent("cards.json"), options: .atomic)
        let cards = try JSONDecoder().decode(StudioDiscovery.Cards.self, from: Data(raw.utf8))
        guard cards.pages.count == ids.count, let original = cards.pages.first?.original,
              original.repo_id == "Qwen/" + family else {
            throw StudioProblem("Ontbrekende bronpublicatie of variant. " + cards.issues.joined(separator: "\n"))
        }
        var lines = [
            "# \(family) op MLX", "",
            "Gecontroleerd op \(StudioSync.localName) · \(cards.checked)", "",
            "## Bronpublicatie", "",
            "[\(original.repo_id)](\(original.url)) · versie \(original.revision)",
            "Hub-publicatie aangemaakt op \(original.created ?? "onbekend"). Laatste wijziging op \(original.updated ?? "onbekend").",
            "De oorspronkelijke releasedatum is onbekend als de modelkaart die niet afzonderlijk vermeldt.", "",
            "## Gewichten en werkgeheugen", "",
            "| MLX-variant | Parameters | Bits | Theoretisch | Bestanden op de Hub | Lokale bestanden | Raming van Amsi |",
            "| --- | ---: | ---: | ---: | ---: | ---: | ---: |"
        ]
        let memory = ProcessInfo.processInfo.physicalMemory
        var sources = [String]()
        var numbers = [String]()
        var verified = [(name: String, gib: Double)]()
        for (index, page) in cards.pages.enumerated() {
            let variant = page.variant
            guard variant.repo_id == ids[index], let hit = lookups[index].results.first(where: { $0.repo_id == variant.repo_id }),
                  hit.revision == variant.revision, page.original?.revision == original.revision,
                  page.original?.repo_id == original.repo_id, let parameters = page.parameters, parameters > 0,
                  page.origin == "safetensors van de bronpublicatie" || page.origin == "config.json",
                  let bits = page.bits, bits == [4, 8][index], let config = page.config,
                  let measured = page.theoretical_gib, let bytes = page.weight_file_bytes,
                  bytes > 0, abs(Double(parameters) / 8 * Double(bits) / 1_073_741_824 - measured) < 1e-10,
                  let date = variant.created, let updated = variant.updated else {
                throw StudioProblem("Controleer versie, parameterbron, bits en bestanden van \(variant.repo_id).")
            }
            let exact = installed.first { $0.repoID == variant.repo_id }
            let estimate = exact?.memoryEstimate() ?? LocalModelMemoryEstimate(
                downloadSizeBytes: bytes, capabilities: [.text], totalMemoryBytes: memory)
            let estimateLabel = estimate.map { gib(Double($0.workingSetBytes)) } ?? "onbekend"
            let localLabel = exact?.sizeBytes.map { gib(Double($0)) } ?? "onbekend"
            let theoretical = gib(measured * 1_073_741_824)
            lines.append("| [\(variant.repo_id)](\(variant.url)) | \(parameters) | \(bits) | \(theoretical) | \(gib(Double(bytes))) | \(localLabel) | \(estimateLabel) |")
            sources += ["", "### \(variant.repo_id)", "",
                        "Versie \(variant.revision) · Hub-publicatie aangemaakt op \(date) · bijgewerkt op \(updated).",
                        "Bitbreedte uit [config.json](\(config)). Parameters uit de \(page.origin).",
                        "\(parameters) × \(bits) / 8 / 2^30 = \(theoretical).",
                        "De Hub vermeldt \(bytes) bytes aan gewichten. Amsi rekent met \(exact == nil ? "de Hub-bestandsgrootte" : "de lokale installatie")."]
            sources += page.notes
            numbers.append("\(variant.repo_id) · \(parameters) parameters · \(bits) bits · \(theoretical) · \(bytes) bytes op de Hub.")
            verified.append((variant.repo_id, measured))
        }
        guard let best = verified.min(by: { $0.gib < $1.gib }) else { throw StudioProblem("Geen vergelijkbare modellen.") }
        let researcher = StudioNode(kind: .agent, title: "Onderzoeksbureau",
            prompt: "Kies de variant met de laagste theoretische geheugenvraag voor de gewichten. Antwoord uitsluitend met de exacte model-ID van de gekozen variant, zonder opmaak.",
            model: modelID, x: 0, y: 0)
        // Drive the same chat router, persisted session and Studio runner as the
        // composer, in private QA stores so no existing chat or draft is touched.
        let chat = ChatViewModel(
            projectStore: ChatProjectStore(storageURL: evidence.appendingPathComponent("projects.json")),
            sessionDirectory: evidence.appendingPathComponent("Chat"),
            searchLibrary: ChatSearchLibrary(storageURL: evidence.appendingPathComponent("search.sqlite")))
        let studio = StudioStore(url: evidence.appendingPathComponent("teams.json"))
        studio.model = model
        studio.chat = chat
        for _ in 0..<100 where chat.isLoadingSessions {
            try await Task.sleep(for: .milliseconds(50))
        }
        var team = StudioTeam(title: researcher.title)
        team.graph = StudioGraph(nodes: [researcher])
        try team.publish("Controle openbare MLX-kaarten")
        studio.library.teams = [team]
        studio.selected = team.id
        chat.draft = "/team start " + numbers.joined(separator: "\n")
        guard !chat.isLoadingSessions, studio.routeChat(chat), let id = studio.focusRun,
              let job = studio.jobs[id] else {
            throw StudioProblem("Onderzoek is niet vanuit de chat gestart. " + studio.message)
        }
        await job.value
        guard let run = studio.run(id), let step = run.steps[researcher.id], run.phase == .done,
              step.phase == .done, !run.simulated, chat.messages.contains(where: { $0.id == id && $0.content.contains(step.output) })
        else {
            throw StudioProblem("Het advies is niet terug in de chat. " +
                (studio.run(id)?.steps[researcher.id]?.detail ?? studio.run(id)?.detail ?? studio.message))
        }
        let decision = step.output
        try Data(decision.utf8).write(to: evidence.appendingPathComponent("recommendation.txt"), options: .atomic)
        let answer = decision.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "*\u{60}\"")))
        guard answer == best.name else {
            throw StudioProblem("Het advies wijkt af van de berekende laagste geheugenvraag. Controleer recommendation.txt.")
        }
        lines += ["", "## Advies", "",
                  "Voor de kleinste theoretische omvang van de gewichten kiest \(modelID) **\(answer)**. De uitvoerder heeft de berekening onafhankelijk herhaald.",
                  "De uiteindelijke kwaliteit en snelheid zijn niet gemeten.", "",
                  "De theoretische omvang gebruikt het aantal parameters × bits / 8 / 2^30. Schalen, metadata en ongequantiseerde lagen kunnen de bestanden groter maken.",
                  "Context en KV-cache groeien met de tekstlengte. Tussenresultaten vergen extra rekengeheugen. Ook macOS en andere apps gebruiken geheugen.",
                  "Deze Mac heeft \(gib(Double(memory))). De bestaande raming reserveert \(Int(LocalModelMemoryEstimate.headroomFraction * 100))% marge. Een volledige laadproef blijft nodig.",
                  "", "## Controle per versie"]
        let report = (lines + sources).joined(separator: "\n")
        let root = manager.temporaryDirectory.appendingPathComponent("Amsi-research-\(UUID().uuidString)")
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        let file = try await deliver(report, root: root, evidence: evidence)
        let reopened = try String(contentsOf: file, encoding: .utf8)
        guard reopened == report, reopened.contains(best.name), reopened.contains(original.url),
              cards.pages.allSatisfy({ reopened.contains($0.variant.url) }) else {
            throw StudioProblem("De opgeslagen vergelijking of een bronverwijzing wijkt af.")
        }
        let entry = try await studio.publishFile(file, runID: run.id, nodeID: researcher.id, final: true)
        guard studio.canReportDelivery(run), entry.belongs(to: run), entry.destination == StudioSync.nodeID else {
            throw StudioProblem("De vergelijking is niet beschikbaar in de chat.")
        }
        let document = try await StudioChatFileButton(store: studio, file: entry).open()
        try await StudioQualification.checkDocument(document, contains: best.name)
        let proof = ["run": run.id.uuidString, "team": run.team.uuidString, "version": run.version.id.uuidString,
                     "chat": run.chat?.uuidString ?? "", "model": modelID, "file": entry.name, "digest": entry.digest,
                     "source": "Chat /team start", "viewer": "TextEdit · AX", "computed": step.compute ?? ""]
        try JSONEncoder().encode(proof).write(to: evidence.appendingPathComponent("chat.json"), options: .atomic)
        return "Twee MLX-kaarten en de bronpublicatie gecontroleerd · \(answer) · \(file.lastPathComponent) vanuit chat geopend"
    }

    private static func gib(_ bytes: Double) -> String {
        String(format: "%.4f GiB", locale: Locale(identifier: "nl_NL"), bytes / 1_073_741_824)
    }

    private static func deliver(_ text: String, root: URL, evidence: URL) async throws -> URL {
        let name = "Vergelijking.md"
        let context = ChatToolExecutionContext(imageGenerationModelID: nil, baseURL: root, apiKey: nil,
            imageReferences: [], modelSearchPath: "", additionalModelSearchPaths: [],
            fileReadRootPath: root.path, fileReadTracker: ChatReadFileTracker(), fileReadMaximumResultCharacters: 80_000,
            fileWriteRootPath: root.path)
        let write = try JSONEncoder().encode(["path": name, "content": text])
        let call = MLXChatToolCall(id: UUID().uuidString, function: .init(name: "write_file",
                                                                         arguments: String(decoding: write, as: UTF8.self)))
        let outcome = try await ChatToolDispatcher.execute(call: call, context: context)
        let receipt = try StudioToolReceipt(outcome, name: "write_file", root: root.path)
        guard let origin = receipt.files.first else { throw StudioProblem("Geen bevestigd bestand.") }
        let read = try JSONEncoder().encode(["path": name])
        let query = MLXChatToolCall(id: UUID().uuidString, function: .init(name: "read_file",
                                                                          arguments: String(decoding: read, as: UTF8.self)))
        let result = try await ChatToolDispatcher.execute(call: query, context: context)
        let numbered = text.components(separatedBy: "\n").enumerated().map { "\($0.offset + 1)|\($0.element)" }.joined(separator: "\n")
        guard let object = try JSONSerialization.jsonObject(with: Data(result.content.utf8)) as? [String: Any],
              object["content"] as? String == numbered, object["ok"] as? Bool == true else {
            throw StudioProblem("De onderzoeksproef kon de vergelijking niet volledig teruglezen.")
        }
        let destination = evidence.appendingPathComponent(name)
        try Data(contentsOf: origin).write(to: destination, options: .atomic)
        return destination
    }
}
#endif
