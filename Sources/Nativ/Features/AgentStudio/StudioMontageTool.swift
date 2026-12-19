import Foundation
import NativServerKit

/// Only combine verified, directly connected outputs of this execution.
/// The model controls the total duration, never the source or output paths.
enum StudioMontageTool {
    static let name = "studio_montage"
    static let definition = MLXChatToolDefinition(function: .init(
        name: name,
        description: "Export the connected video scenes in workflow order with the connected music as one MP4. Supply the requested total number of seconds.",
        parameters: .object([
            "type": .string("object"), "additionalProperties": .bool(false),
            "properties": .object(["seconds": .object(["type": .string("integer")])]),
            "required": .array([.string("seconds")])
        ])))

    static func seconds(_ args: String) throws -> Int {
        guard let fields = try? JSONDecoder().decode([String: Int].self, from: Data(args.utf8)),
              fields.count == 1, let length = fields["seconds"], (1...600).contains(length) else {
            throw StudioProblem("Kies een gehele filmduur van 1 tot 600 seconden.")
        }
        return length
    }

    static func inputs(_ node: StudioNode, in graph: StudioGraph) throws -> [StudioNode] {
        let direct = Set(graph.edges.filter { $0.to == node.id }.map(\.from))
        let inputs = try graph.ordered().filter {
            direct.contains($0.id) && $0.kind == .tool && ["generate_video", "generate_music"].contains($0.tool)
        }
        guard node.kind == .tool, node.tool == name, graph.node(node.id) != nil,
              inputs.filter({ $0.tool == "generate_music" }).count == 1,
              (1...60).contains(inputs.filter({ $0.tool == "generate_video" }).count) else {
            throw StudioProblem("Verbind de montage rechtstreeks met één muziekblok en één tot zestig videoscènes.", node.id)
        }
        return inputs
    }

    /// Reconstruct the exported cut on either Mac from the run, without
    /// replacing any edits already made in the local montage document.
    static func initialDurations(_ run: StudioRun) -> [UUID: Double] {
        guard !run.simulated else { return [:] }
        let completed = run.graph.nodes.filter {
            $0.kind == .tool && $0.tool == name && run.steps[$0.id]?.phase == .done
        }
        guard completed.count == 1, let node = completed.first,
              let step = run.steps[node.id], step.dispatched, let args = step.arguments,
              let total = try? seconds(args), let sources = try? inputs(node, in: run.graph) else { return [:] }
        let scenes = sources.filter { $0.tool == "generate_video" }
        let length = Double(total) / Double(scenes.count)
        guard length >= 0.1 else { return [:] }
        return Dictionary(uniqueKeysWithValues: scenes.map { ($0.id, length) })
    }

    static func assemble(scenes: [StudioMontageClip], music: StudioMontageClip, seconds: Int) throws -> StudioMontageProject {
        guard (1...60).contains(scenes.count), (1...600).contains(seconds), music.sourceDuration.isFinite,
              music.sourceDuration >= 0.1 else { throw StudioProblem("Controleer de scènes en de muziek.") }
        let length = Double(seconds) / Double(scenes.count)
        guard length >= 0.1 else { throw StudioProblem("Kies een langere speelduur voor deze scènes.") }
        let clips = try scenes.map { clip in
            guard clip.sourceDuration.isFinite, clip.sourceDuration >= length else {
                throw StudioProblem("Scène ‘\(clip.name)’ is te kort voor de gekozen filmduur. Gebruik langere scènes of verlaag de filmduur.")
            }
            var trimmed = clip
            trimmed.duration = length
            return trimmed
        }
        return StudioMontageProject(clips: clips, music: music, imported: Set((clips + [music]).compactMap(\.sourceJob)))
    }
}

extension StudioStore {
    func deliverMontage(_ args: String, run: StudioRun, node: StudioNode,
                        markDispatch: () throws -> Void) async throws -> StudioToolReceipt {
        let seconds = try StudioMontageTool.seconds(args)
        let nodes = try StudioMontageTool.inputs(node, in: run.graph)
        var scenes: [StudioMontageClip] = []
        var music: StudioMontageClip?
        let vault = transfers.vault(url)
        for source in nodes {
            let current = try checkedRun(run.id)
            guard !current.simulated, let step = current.steps[source.id], step.phase == .done, step.dispatched,
                  let ref = GenerationChatJobReference.parse(step.output),
                  ref.modality == ChatGenerationToolRegistry.modality(for: source.tool),
                  let file = library.files?.last(where: {
                      $0.belongs(to: current) && !$0.final && $0.node == source.id &&
                          step.evidence?.contains($0.name + " · " + $0.digest) == true
                  }), let verified = try await vault.verify(file) else {
                throw StudioProblem("De gecontroleerde bron voor ‘\(source.title)’ ontbreekt op deze Mac.", source.id)
            }
            let key = ref.storeID + "/" + ref.modality.rawValue + "/" + ref.jobID
            let clip = try await StudioMontageClip.read(verified, audio: ref.modality == .music, title: source.title, job: key)
            if ref.modality == .music { music = clip } else { scenes.append(clip) }
        }
        guard let music else { throw StudioProblem("De muziek ontbreekt.") }
        let project = try StudioMontageTool.assemble(scenes: scenes, music: music, seconds: seconds)
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = SafeLocalFileReader.systemAliasURL(directory).appendingPathComponent("Film.mp4")
        _ = try checkedRun(run.id)
        try await project.export(to: file)
        // The intermediate export stays private. Recheck approval and the
        // live run immediately before making a result available to the user.
        try markDispatch()
        let entry = try await publishFile(file, runID: run.id, nodeID: node.id, final: true)
        return StudioToolReceipt("\(entry.name) · \(seconds) s · \(scenes.count) scènes met muziek · SHA-256 \(entry.digest)")
    }
}
