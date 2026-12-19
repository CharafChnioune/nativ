#if DEBUG
@preconcurrency import AVFoundation
import CryptoKit
import Foundation
import NativServerKit

/// The signed preview's explicit creative trial. The Air reads a verified
/// source package only. Nothing here changes model, network or tool settings.
@MainActor
enum StudioCreativeQualification {
    private static let video = "ltx-2.5-distilled-local"
    private static let music = "stable-audio-3-medium-local"

    private struct Story: Codable, Equatable {
        let scenes: [String]
        let image: String
        let music: String
    }

    private struct Package: Codable {
        let host: String
        var nodeID: String?
        let model: String
        let story: Story
        var imageProfile: String?
        var videoProfile: String?
        var musicProfile: String?
        var sources: [String: String] = [:]
        var jobs: [String: GenerationChatJobReference] = [:]
        var blocked: [String: String] = [:]
    }

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard CommandLine.arguments.contains("--amsi-studio-creative") else { throw CancellationError() }
        let output = folder.appendingPathComponent("creative")
        let manager = FileManager.default
        try manager.createDirectory(at: output, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let edit = CommandLine.arguments.contains("--amsi-studio-offline-edit")
        let offline = edit || ProcessInfo.processInfo.physicalMemory <= 32 * 1024 * 1024 * 1024
        let sources = offline ? folder.deletingLastPathComponent().appendingPathComponent("CreativeSource")
                              : output.appendingPathComponent("Sources")
        var report = ["mac": StudioSync.localName, "start": Date.now.ISO8601Format(),
                      "mode": offline ? "Lokale hermontage" : "Lokale productie", "status": "Bezig"]
        defer {
            report["finish"] = Date.now.ISO8601Format()
            try? write(report, to: output.appendingPathComponent("checks.json"))
        }
        do {
            if !offline { try await generate(using: store, output: output, sources: sources) }
            let manifest = sources.appendingPathComponent("manifest.json")
            guard manager.fileExists(atPath: manifest.path) else {
                throw StudioProblem("Lever de gecontroleerde map Sources van de Pro aan als Qualification/CreativeSource.")
            }
            let bytes = try SafeLocalFileReader(maximumBytes: 512_000).readSynchronously(url: manifest).data
            let package = try JSONDecoder().decode(Package.self, from: bytes)
            report["manifest"] = hash(bytes)
            report["sourceMac"] = package.host
            report["blocked"] = package.blocked.map { "\($0.key) · \($0.value)" }.sorted().joined(separator: "\n")
            guard package.story.scenes.count == 7, package.jobs.count == 8,
                  Set(package.jobs.values.map(\.jobID)).count == 8 else {
                throw StudioProblem("Onvolledige mediabronnen. " + (report["blocked"] ?? ""))
            }
            let before = try await montage(package, in: sources)
            let first = output.appendingPathComponent("Noordzee.mp4")
            let second = output.appendingPathComponent("Noordzee-alternatief.mp4")
            try write(before, to: output.appendingPathComponent("montage.json"))
            if !edit { try await before.export(to: first) }
            let alternate = try verified("scene7.mp4", in: sources, package: package)
            var replacement = try await StudioMontageClip.read(alternate, job: package.jobs["scene7.mp4"]?.jobID)
            replacement.duration = 5
            var expected = before
            expected.replace(before.clips[2].id, with: replacement)
            let after: StudioMontageProject
            if edit {
                report["mode"] = "Offline hermontage · Agent Studio"
                for file in package.sources.keys { _ = try verified(file, in: sources, package: package) }
                guard replacement.sourceDuration >= 5, package.sources["storyboard.img"] != nil, package.blocked.isEmpty else {
                    throw StudioProblem("De offline bronset is niet volledig.")
                }
                let trial = StudioMontageQualification(original: before, replacement: replacement, first: first, second: second)
                after = try await trial.run(using: store)
                report["editor"] = "Agent Studio · twee voorvertoningen tot scène 3 · scène 7 gekozen · twee exports via Toegankelijkheid"
            } else {
                after = expected
            }
            guard after == expected, after.seconds == 30, before.music == after.music,
                  before.clips.indices.allSatisfy({ $0 == 2 || before.clips[$0] == after.clips[$0] }) else {
                throw StudioProblem("De alternatieve scène veranderde de overige tijdcodes.")
            }
            try write(after, to: output.appendingPathComponent("alternatief.json"))
            if !edit { try await after.export(to: second) }
            let checks = try await compare(first, second)
            report.merge(checks, uniquingKeysWith: { _, new in new })
            try await playback(first)
            try await playback(second)
            report["playback"] = "AVPlayer · 0, 15 en 29 seconden · beide films"
            for (file, _) in package.sources { _ = try verified(file, in: sources, package: package) }
            guard package.sources["storyboard.img"] != nil, package.blocked.isEmpty else {
                throw StudioProblem("Beide films zijn geëxporteerd en gecontroleerd. De beeldproef is onvolledig. " +
                                    (report["blocked"] ?? ""))
            }
            report["status"] = "Gecontroleerd"
            return "Twee films van 30 seconden · scène 3 vervangen · beeld en audio vergeleken"
        } catch {
            report["status"] = error.localizedDescription
            throw error
        }
    }

    private static func generate(using store: StudioStore, output: URL, sources: URL) async throws {
        guard let model = store.model, let modelID = StudioQualification.languageModel(model), !modelID.isEmpty else {
            throw StudioProblem("Geen MLX-taalmodel voor het draaiboek.")
        }
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        let local = StudioStore(url: output.appendingPathComponent("teams.json"))
        local.model = model
        let readiness = try await prepareMedia(using: local, output: output)
        var team = StudioTemplate.production.make(host: StudioSync.nodeID)
        guard var director = team.graph.nodes.first(where: { $0.title == "Regisseur" }) else {
            throw StudioProblem("Het creatieve team mist een regisseur.")
        }
        director.model = modelID
        director.prompt = """
        Schrijf uitsluitend JSON met precies deze drie velden. scenes is een lijst van zeven verschillende
        Engelse videoprompts voor de Noordzee. De eerste zes zijn aaneengesloten beelden van elk vijf seconden.
        Nummer zeven vervangt scène drie door een sterk afwijkende kustscène. image is een Engelse
        storyboardprompt. music is een Engelse beschrijving voor originele, rustige instrumentale muziek.
        Gebruik concrete camerabeweging en natuurbeelden zonder mensen, tekst of logo’s. Maximaal 40 woorden per prompt.
        """
        let resume = CommandLine.arguments.contains("--amsi-studio-continue-creative")
        let prior = output.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CreativeResume")
        let answer: String
        if resume {
            let script = try SafeLocalFileReader(maximumBytes: 512_000).readSynchronously(url: prior.appendingPathComponent("draaiboek.txt"))
            answer = String(decoding: script.data, as: UTF8.self)
        } else {
            answer = try await local.perform(director, input: team.input)
        }
        try Data(answer.utf8).write(to: output.appendingPathComponent("draaiboek.txt"), options: .withoutOverwriting)
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}"), start < end,
              let story = try? JSONDecoder().decode(Story.self, from: Data(answer[start...end].utf8)),
              story.scenes.count == 7, Set(story.scenes).count == 7,
              (story.scenes + [story.image, story.music]).allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 2000
              }) else { throw StudioProblem("Het echte draaiboek bevat geen zeven verschillende bruikbare scènes.") }
        var package = Package(host: StudioSync.localName, nodeID: StudioSync.nodeID, model: modelID, story: story)
        let manifest = sources.appendingPathComponent("manifest.json")
        await local.refreshMediaProfiles()
        let settings = model.clientSettings
        let available = Set(local.definitions.map(\.function.name))
        let ready = Set(local.mediaProfiles.map(\.id))
        let installed = try? await LocalModelLibrary.availableModels(searchPaths: settings.localModelSearchPaths)
        let choices = (installed ?? []).filter {
            $0.source != .peer && $0.capabilities.contains(.imageGeneration)
        }.sorted { ($0.sizeBytes ?? .max, $0.repoID) < ($1.sizeBytes ?? .max, $1.repoID) }
        // Use the app's small MLX fallback for the storyboard when present.
        // This is a per-trial choice and never modifies the user's preferences.
        let selected = (choices.first { $0.represents(ImageGenerationViewModel.fallbackModelID) }
            ?? choices.first { $0.repoID == settings.imageGenerationModelID } ?? choices.first)?.repoID
        package.imageProfile = selected
        package.videoProfile = video
        package.musicProfile = music
        if resume {
            try await restore(from: prior.appendingPathComponent("Sources"), into: sources, model: model, package: &package)
        }
        var steps = [(StudioNode, String)]()
        func add(_ name: String, _ key: String, _ prompt: String, _ profile: String? = nil) {
            if name != "generate_image", let profile, !ready.contains(profile) {
                package.blocked[name] = readiness[profile] ?? "\(profile) is niet klaar."; return
            }
            guard available.contains(name) else { package.blocked[name] = "Tool ontbreekt of is uitgeschakeld."; return }
            let node = StudioNode(kind: .tool, title: key, prompt: prompt, x: Double(steps.count) * 270, y: 80,
                                  tool: name, target: StudioSync.nodeID, mediaProfile: profile)
            steps.append((node, key))
        }
        if let selected { add("generate_image", "storyboard.img", story.image, selected) }
        else { package.blocked["generate_image"] = "Er is geen geïnstalleerd lokaal MLX-beeldmodel." }
        add("generate_music", "music.wav", story.music, music)
        for (i, prompt) in story.scenes.enumerated() { add("generate_video", "scene\(i + 1).mp4", prompt, video) }
        try write(package, to: manifest)
        guard !steps.isEmpty else { throw StudioProblem(package.blocked.values.sorted().joined(separator: " ")) }
        let nodes = steps.map(\.0)
        let links = zip(nodes, nodes.dropFirst()).map { StudioEdge(from: $0.id, to: $1.id) }
        team.graph = StudioGraph(nodes: nodes, edges: links)
        team.learning = .off
        for (node, _) in steps { team.policy.tools[node.tool] = StudioRule(access: .automatic, host: StudioSync.nodeID) }
        try team.publish("Noordzee · zeven scènes en muziek")
        guard let version = team.active else { throw StudioProblem("Het creatieve team kon niet publiceren.") }
        local.library.teams = [team]
        local.selected = team.id
        for node in try version.graph.ordered() {
            let name = node.title
            try Task.checkCancellation()
            if package.blocked[node.tool] != nil || package.sources[name] != nil { continue }
            do {
                guard model.clientSettings.isToolEnabled(node.tool),
                      node.tool != "generate_image" || node.mediaProfile == selected
                else { throw StudioProblem("De tool of modelkeuze is gewijzigd.") }
                if node.tool == "generate_video" {
                    try await waitForVideoCapacity(model, log: output.appendingPathComponent("capacity.json"))
                }
                // Feed the director's own prompt through the real runner. Each
                // action has its own durable session, job and completion receipt.
                var run = StudioRun(team: team.id, version: version, input: node.prompt, host: StudioSync.nodeID, simulated: false)
                run.single = node.id
                let args = try JSONEncoder().encode(["prompt": node.prompt])
                run.steps[node.id] = StudioStep(input: node.prompt, arguments: String(decoding: args, as: UTF8.self))
                local.library.runs.append(run)
                guard local.save() else { throw StudioProblem(local.message) }
                local.resume(run.id)
                guard let job = local.jobs[run.id] else { throw StudioProblem("De mediataak is niet gestart.") }
                await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
                try Task.checkCancellation()
                guard let completed = local.run(run.id), completed.phase == .done,
                      let step = completed.steps[node.id], step.dispatched, step.phase == .done,
                      let file = local.library.files?.first(where: { $0.belongs(to: completed) && $0.node == node.id }),
                      let url = local.transfers.verified(file) else {
                    throw StudioProblem(local.run(run.id)?.steps[node.id]?.detail ?? "Geen geverifieerd mediabestand.")
                }
                if let kind = ChatGenerationToolRegistry.modality(for: node.tool) {
                    guard let ref = GenerationChatJobReference.parse(step.output), ref.modality == kind else {
                        throw StudioProblem("De mediataak mist een geldig bewijs.")
                    }
                    package.jobs[name] = ref
                }
                let destination = sources.appendingPathComponent(name)
                try SafeLocalFileReader.exportCopy(from: url, to: destination, replaceExisting: false)
                package.sources[name] = file.digest
                _ = try verified(name, in: sources, package: package)
            } catch is CancellationError { throw CancellationError() }
            catch { package.blocked[node.tool] = error.localizedDescription }
            try write(package, to: manifest)
        }
    }

    // Continue only after a confirmed admission failure, never an unknown
    // result. Bind every retained source to the same script and server record.
    private static func restore(from prior: URL, into sources: URL, model: NativModel, package: inout Package) async throws {
        let bytes = try SafeLocalFileReader(maximumBytes: 512_000).readSynchronously(url: prior.appendingPathComponent("manifest.json")).data
        let original = try JSONDecoder().decode(Package.self, from: bytes)
        let sameHost = original.nodeID.map { $0 == StudioSync.nodeID } ?? (original.host == package.host)
        guard original.story == package.story, original.model == package.model, sameHost,
              original.musicProfile == music, original.videoProfile == video, original.imageProfile == package.imageProfile,
              original.blocked.count == 1, let detail = original.blocked["generate_video"],
              let failedID = detail.components(separatedBy: " · ").last, UUID(uuidString: failedID) != nil,
              original.sources["storyboard.img"] != nil, original.jobs["music.wav"] != nil,
              Set(original.jobs.keys) == Set(original.sources.keys).subtracting(["storyboard.img"]),
              let connection = model.generationConnection(),
              ["127.0.0.1", "localhost", "::1"].contains(connection.baseURL.host(percentEncoded: false))
        else { throw StudioProblem("Deze bronset kan niet automatisch worden hervat.") }
        let client = NativGenerationClient(modality: .video, connection: connection)
        let failed = try await client.job(id: failedID)
        guard failed.jobID == failedID, failed.state == .failed, failed.error?.retryable == true,
              failed.error?.code == "insufficient_memory", failed.assetID == nil,
              try await client.jobs().items.first?.jobID == failedID else {
            throw StudioProblem("Geen bevestigde laatste weigering door de geheugenbewaking.")
        }
        for (name, digest) in original.sources {
            let file = try verified(name, in: prior, package: original)
            if let ref = original.jobs[name] {
                let reader = NativGenerationClient(modality: ref.modality, connection: connection.bound(to: ref.storeID))
                let job = try await reader.job(id: ref.jobID)
                guard job.jobID == ref.jobID, job.sessionID == ref.sessionID, job.storeID == ref.storeID,
                      job.state == .succeeded, job.modality == ref.modality, let assetID = job.assetID else {
                    throw StudioTransferError.damaged
                }
                let asset = try await reader.asset(id: assetID)
                guard !asset.trashed, asset.jobID == job.jobID, asset.assetID == assetID, asset.sha256.lowercased() == digest
                else { throw StudioTransferError.damaged }
            }
            try SafeLocalFileReader.exportCopy(from: file, to: sources.appendingPathComponent(name), replaceExisting: false)
            _ = try verified(name, in: sources, package: original)
        }
        package.jobs = original.jobs
        package.sources = original.sources
    }

    // Let the preceding video worker finish releasing memory before enqueuing
    // another HD job. The server still performs its own live admission check.
    private static func waitForVideoCapacity(_ model: NativModel, log: URL) async throws {
        struct Status: Codable { let pressure: String; let capacityBytes: Int64? }
        guard let connection = model.generationConnection(),
              ["127.0.0.1", "localhost", "::1"].contains(connection.baseURL.host(percentEncoded: false)) else {
            throw StudioProblem("De lokale videoserver is niet bereikbaar.")
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(300))
        var consecutive = 0
        repeat {
            try Task.checkCancellation()
            let state: Status = try await AmsiNetwork.shared.request("memory", connection: connection, timeout: 12)
            try write(state, to: log)
            consecutive = state.pressure == "normal" && (state.capacityBytes ?? 0) >= 64 * 1024 * 1024 * 1024 ? consecutive + 1 : 0
            if consecutive == 2 { return }
            try await Task.sleep(for: .seconds(5))
        } while .now < deadline
        throw StudioProblem("Er is nog onvoldoende vrij geheugen voor de volgende videoscène.")
    }

    /// Ask the embedded server about the two selected resources before MLX
    /// inference can claim its compute lease. A repair is separately opt-in.
    private static func prepareMedia(using store: StudioStore, output: URL) async throws -> [String: String] {
        let repair = CommandLine.arguments.contains("--amsi-studio-repair-media")
        let log = output.appendingPathComponent("readiness.json")
        var state = [String: String]()
        let targets: [(GenerationModality, String)] = [(.music, music), (.video, video)]
        for (kind, id) in targets {
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + .seconds(90)
            let tool = kind == .music ? "generate_music" : "generate_video"
            repeat {
                do {
                    guard let model = store.model, let connection = model.generationConnection(),
                          ["127.0.0.1", "localhost", "::1", "[::1]"].contains(connection.baseURL.host ?? "")
                    else { throw StudioProblem("De lokale generatieverbinding ontbreekt.") }
                    guard model.clientSettings.isToolEnabled(tool) else {
                        state[id] = "Tool uitgeschakeld."
                        break
                    }
                    let discovery = NativGenerationClient(modality: kind, connection: connection)
                    let info = try await discovery.info()
                    let client = NativGenerationClient(modality: kind, connection: connection.bound(to: info.storeID))
                    guard let profile = try await client.models().first(where: {
                        $0.id == id && $0.modality == kind && $0.deployment == "local"
                    }) else {
                        state[id] = "Lokaal profiel ontbreekt."
                        break
                    }
                    let reason = profile.unavailableReason ?? "Profiel niet gereed."
                    state[id] = profile.readiness == "ready" ? "Gereed" : reason
                    guard repair, profile.readiness == "unavailable",
                          reason == "Repair this runtime: it holds worker code from another Nativ build.",
                          let runtime = profile.runtime else { break }
                    let config = try await client.configuration()["profiles"]?.objectValue?[id]?.objectValue
                    let existing = try await runtimeStatus(client, id: id, runtime: runtime)
                    guard config?["enabled"]?.boolValue == true,
                          config?["license_accepted"]?.boolValue == true,
                          config?["experimental_enabled"]?.boolValue == true,
                          config?["runtime"]?.stringValue == runtime,
                          config?["unavailable_reason"]?.stringValue == reason,
                          existing?["status"]?.stringValue == "ready",
                          model.generationConnection()?.baseURL == connection.baseURL,
                          model.clientSettings.isToolEnabled(tool) else {
                        state[id] = "Alleen een bestaande, ingeschakelde installatie met aanvaarde licentie kan worden hersteld."
                        break
                    }
                    try Task.checkCancellation()
                    state[id] = "Herstel aangevraagd"
                    try write(state, to: log)
                    // Never repeat a request after an ambiguous acknowledgement.
                    do {
                        _ = try await client.runtimeAction(id: runtime, action: "repair", profileID: id)
                        let stop = ContinuousClock.now + .seconds(3600)
                        while ContinuousClock.now < stop {
                            try await Task.sleep(for: .seconds(3))
                            let row = try await runtimeStatus(client, id: id, runtime: runtime)
                            let stage = row?["stage"]?.stringValue ?? "Wacht op de lokale taak"
                            if let error = row?["error"]?.objectValue?["message"]?.stringValue {
                                state[id] = error
                                break
                            }
                            // An outdated installation still reports runtime
                            // status ready. Require the model itself to pass.
                            if try await client.models().contains(where: {
                                $0.id == id && $0.runtime == runtime && $0.readiness == "ready"
                            }) {
                                state[id] = "Hersteld en gereed"
                                break
                            }
                            state[id] = "Herstel · \(stage)"
                            try write(state, to: log)
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch {
                        state[id] = error.localizedDescription
                        try write(state, to: log)
                        throw StudioProblem("Controleer de herstelstatus van \(id) vóór een volgende actie.")
                    }
                    break
                } catch is CancellationError { throw CancellationError() }
                catch {
                    if state[id] != nil { throw error }
                    if ContinuousClock.now >= deadline {
                        state[id] = error.localizedDescription
                        break
                    }
                    try await Task.sleep(for: .seconds(3))
                }
            } while true
            try write(state, to: log)
        }
        await store.refreshMediaProfiles()
        return state
    }

    private static func runtimeStatus(_ client: NativGenerationClient, id: String,
                                      runtime: String) async throws -> [String: GenerationJSONValue]? {
        try await client.runtimes()["items"]?.arrayValue?.compactMap(\.objectValue).first {
            $0["profile_id"]?.stringValue == id && $0["id"]?.stringValue == runtime
        }
    }

    private static func verified(_ name: String, in directory: URL, package: Package) throws -> URL {
        let allowed = (1...7).map { "scene\($0).mp4" } + ["music.wav", "storyboard.img"]
        guard allowed.contains(name), let expected = package.sources[name] else { throw StudioTransferError.invalid }
        let file = directory.appendingPathComponent(name)
        let data = try SafeLocalFileReader(maximumBytes: 256 * 1024 * 1024).readSynchronously(url: file).data
        guard !data.isEmpty, hash(data) == expected else { throw StudioTransferError.damaged }
        return file
    }

    private static func montage(_ package: Package, in directory: URL) async throws -> StudioMontageProject {
        var project = StudioMontageProject()
        for i in 1...6 {
            let name = "scene\(i).mp4"
            let file = try verified(name, in: directory, package: package)
            guard let job = package.jobs[name], job.modality == .video else { throw StudioTransferError.invalid }
            var clip = try await StudioMontageClip.read(file, job: job.jobID)
            guard clip.sourceDuration >= 5 else { throw StudioProblem("Scène \(i) is korter dan vijf seconden.") }
            clip.duration = 5
            project.clips.append(clip)
        }
        let sound = try verified("music.wav", in: directory, package: package)
        guard let score = package.jobs["music.wav"], score.modality == .music,
              package.jobs["scene7.mp4"]?.modality == .video else { throw StudioTransferError.invalid }
        project.music = try await StudioMontageClip.read(sound, audio: true, job: score.jobID)
        guard let music = project.music else { throw StudioTransferError.invalid }
        return try StudioMontageTool.assemble(scenes: project.clips, music: music, seconds: 30)
    }

    private static func write<T: Encodable>(_ value: T, to file: URL) throws {
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func playback(_ file: URL) async throws {
        let player = AVPlayer(playerItem: AVPlayerItem(asset: try StudioMontageClip.asset(file)))
        player.isMuted = true
        defer { player.pause() }
        for time in [0.0, 15.0, 29.0] {
            try Task.checkCancellation()
            let position = CMTime(seconds: time, preferredTimescale: 30)
            guard await player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) else {
                throw StudioProblem("AVPlayer kon een tijdcode niet bereiken.")
            }
            player.playImmediately(atRate: 1)
            let deadline = ContinuousClock.now + .seconds(5)
            while player.currentTime().seconds < time + 0.15 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            player.pause()
            guard player.status == .readyToPlay, player.currentTime().seconds >= time + 0.15 else {
                throw StudioProblem("Het afspelen stopte bij \(time) seconden.")
            }
        }
    }

    private nonisolated static func compare(_ first: URL, _ second: URL) async throws -> [String: String] {
        let a = try await samples(first)
        let b = try await samples(second)
        var outside = [Double]()
        var inside = [Double]()
        for index in a.frames.indices {
            let delta = zip(a.frames[index], b.frames[index]).reduce(0.0) { $0 + abs(Double($1.0) - Double($1.1)) }
            let average = delta / Double(a.frames[index].count) / 255
            if (10..<15).contains(index) { inside.append(average) } else { outside.append(average) }
        }
        let audio = zip(a.audio, b.audio).map { abs($0 - $1) }.max() ?? .infinity
        guard let other = outside.max(), let changed = inside.max(), other < 0.06, changed > 0.025,
              changed > other, audio < 0.02 else {
            throw StudioProblem("De beeld- of geluidsvergelijking buiten de wissel voldoet niet.")
        }
        return ["duration": "\(a.duration) / \(b.duration)", "samplesPerFilm": "30",
                "maxFrameDifferenceOutside": String(other), "maxFrameDifferenceInside": String(changed),
                "maxAudioRMSDifference": String(audio)]
    }

    /// Decode frames across the entire timeline and compare the actual
    /// soundtrack energy each second, independent of container metadata.
    private nonisolated static func samples(_ url: URL) async throws -> (duration: Double, frames: [[UInt8]], audio: [Double]) {
        let asset = try StudioMontageClip.asset(url)
        let seconds = try await asset.load(.duration).seconds
        guard abs(seconds - 30) <= 1.0 / 30, try await asset.load(.isPlayable),
              let audio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw StudioProblem("De film is niet afspeelbaar, heeft geen geluid of wijkt meer dan één frame af.")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 128, height: 128)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 30)
        var frames = [[UInt8]]()
        for index in 0..<30 {
            try Task.checkCancellation()
            let frame = try await generator.image(at: CMTime(seconds: Double(index) + 0.5, preferredTimescale: 30)).image
            guard let context = CGContext(data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 64,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0), let pixels = context.data else {
                throw StudioProblem("Een videobeeld is onleesbaar.")
            }
            context.draw(frame, in: CGRect(x: 0, y: 0, width: 64, height: 36))
            frames.append(Array(UnsafeRawBufferPointer(start: pixels, count: 64 * 36)))
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw StudioProblem("Het geluidsspoor kan niet worden geopend.") }
        reader.add(output)
        guard reader.startReading() else { throw StudioProblem("De geluidscontrole kon niet starten.") }
        var squares = Array(repeating: 0.0, count: 30)
        var count = Array(repeating: 0, count: 30)
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            guard time.isFinite, (0..<30).contains(time), let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let index = Int(time)
            let bytes = CMBlockBufferGetDataLength(block)
            guard bytes > 0, bytes <= 1024 * 1024, bytes.isMultiple(of: 2) else { throw StudioProblem("Ongeldig geluidsblok.") }
            var values = Array(repeating: Int16.zero, count: bytes / 2)
            let status = values.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!)
            }
            guard status == noErr else { throw StudioProblem("Onleesbaar geluidsblok.") }
            squares[index] += values.reduce(0.0) { $0 + Double($1) * Double($1) }
            count[index] += values.count
        }
        guard reader.status == .completed, count.allSatisfy({ $0 > 0 }) else {
            throw StudioProblem("De geluidscontrole is onvolledig.")
        }
        let energy = zip(squares, count).map { sqrt($0 / Double($1)) / 32768 }
        guard energy.contains(where: { $0 > 0.0001 }) else { throw StudioProblem("Het geluidsspoor is stil.") }
        return (seconds, frames, energy)
    }
}
#endif
