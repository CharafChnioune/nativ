import Foundation
import XCTest

final class LocalModelDiscoveryTests: XCTestCase {
    private var temporaryCache: URL!

    private var searchPaths: LocalModelSearchPaths {
        LocalModelSearchPaths(primary: temporaryCache.path)
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        temporaryCache = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryCache,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: temporaryCache)
        temporaryCache = nil
        try super.tearDownWithError()
    }

    func testADownloadPinnedToACommitGetsItsMainReference() throws {
        let revision = String(repeating: "b", count: 40)
        let repo = temporaryCache.appendingPathComponent("models--gradium--phonon-40m-nl")
        let ref = repo.appendingPathComponent("refs/main")
        // Nothing on disk for this commit, or a branch name: no reference.
        try HuggingFaceMainReference.publish(revision, repoID: "gradium/phonon-40m-nl", cachePath: temporaryCache.path)
        try HuggingFaceMainReference.publish("main", repoID: "gradium/phonon-40m-nl", cachePath: temporaryCache.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ref.path))
        try write("{}", to: repo.appendingPathComponent("snapshots/\(revision)/config.json"))
        try HuggingFaceMainReference.publish(revision, repoID: "gradium/phonon-40m-nl", cachePath: temporaryCache.path)
        XCTAssertEqual(try String(contentsOf: ref, encoding: .utf8), revision)
    }

    func testNanoDownloadsPublishOnlyCompleteSnapshotsAndAppearInTheLanguagePicker() async throws {
        let revision = String(repeating: "a", count: 40)
        for release in NemoChonkNano.allCases {
            let snapshot = snapshotURL(repoID: release.rawValue).deletingLastPathComponent().appendingPathComponent(revision)
            let ref = snapshot.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("refs/main")
            try write("previous", to: ref)
            try writeJSON([
                "dim": 3072, "n_layers": 72, "max_position_embeddings": 1_048_576,
                "moe": ["experts_fake_quant": "mxfp4"],
                "converted": ["PackMxfp4RoutedExperts": true],
                "vision_encoder": ["image_token_id": 10],
            ] as [String: Any], to: snapshot.appendingPathComponent("params.json"))
            if release == .duckets {
                try writeJSON(["model_type": "mistral5"], to: snapshot.appendingPathComponent("config.json"))
                try writeJSON([:], to: snapshot.appendingPathComponent("tokenizer_config.json"))
            }
            let shards = release.shardNames.sorted()
            let weights = Dictionary(uniqueKeysWithValues: shards.enumerated().map { ("weight.\($0.offset)", $0.element) })
            let shard = "packed weights"
            try writeJSON(["weight_map": weights, "metadata": ["total_size": shard.utf8.count * shards.count]] as [String: Any],
                          to: snapshot.appendingPathComponent(release.indexName))
            for name in shards { try write(shard, to: snapshot.appendingPathComponent(name)) }
            XCTAssertThrowsError(try release.publishDownloadedRevision(revision, cachePath: temporaryCache.path))
            try writeJSON([:], to: snapshot.appendingPathComponent("tekken.json"))
            let first = snapshot.appendingPathComponent(shards[0])
            try write("truncated", to: first)
            XCTAssertThrowsError(try release.publishDownloadedRevision(revision, cachePath: temporaryCache.path))
            XCTAssertEqual(try String(contentsOf: ref, encoding: .utf8), "previous")
            XCTAssertTrue(LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path)
                .contains { $0.repoID == release.rawValue })
            let before = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
            XCTAssertFalse(before.contains { $0.repoID == release.rawValue })
            try write(shard, to: first)
            try release.publishDownloadedRevision(revision, cachePath: temporaryCache.path)
            await LocalModelDiscovery.invalidateAfterDownload(cachePath: temporaryCache.path)
            let after = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
            XCTAssertTrue(after.contains { $0.repoID == release.rawValue && $0.isEligibleForLanguageModelPicker })
            XCTAssertEqual(try String(contentsOf: ref, encoding: .utf8), revision)
        }
        try makeTextModelSnapshot(repoID: "unsupported/NemoChonk-Nano-MLX", modelType: "mistral5",
                                  architectures: [], sentenceTransformer: false)
        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        XCTAssertEqual(Set(models.map(\.repoID)), Set(NemoChonkNano.allCases.map(\.rawValue)))
        for model in models {
            XCTAssertTrue(model.isEligibleForLanguageModelPicker)
            XCTAssertEqual(model.provider, .mistral)
            XCTAssertEqual(model.capabilities, [.text, .vision, .tools, .reasoning])
            XCTAssertEqual(model.reasoningEfforts, ["low", "high", "max"])
            XCTAssertFalse(model.supportsThinkingToggle)
            XCTAssertEqual(model.parameterCount, 95_000_000_000)
            XCTAssertEqual(model.quantizationBits, 4)
            XCTAssertEqual(model.quantizationLabel, NemoChonkNano(rawValue: model.repoID)?.quantizationLabel)
            XCTAssertEqual(model.contextSize, 1_048_576)
            let metadata = await LocalModelDiscovery.configurationMetadata(repoID: model.repoID, path: temporaryCache.path)
            XCTAssertEqual(metadata?.contextSize, model.contextSize)
        }
    }

    func testNativeEffortsRequireAnExplicitValidatedList() {
        let qwen = """
            {%- set resolved_reasoning_effort = reasoning_effort|default('medium') %}
            {%- if resolved_reasoning_effort not in ('xhigh', 'medium', 'low') %}
              {{- raise_exception('Unexpected effort') }}
            {%- endif %}
            """
        let other = """
            {% if reasoning_strength not in ['low', 'high'] %}
              {{ raise_exception('Unsupported') }}
            {% endif %}
            """
        XCTAssertEqual(LocalModelDiscovery.declaredReasoningEfforts(in: qwen), ["low", "medium", "xhigh"])
        XCTAssertEqual(LocalModelDiscovery.declaredReasoningEfforts(in: other), ["low", "high"])
        XCTAssertEqual(LocalModelDiscovery.declaredReasoningEfforts(in: qwen + other), [])
        XCTAssertEqual(LocalModelDiscovery.declaredReasoningEfforts(in:
            "{% if reasoning_effort not in ['low', 'max'] %}formatting{% endif %}"), [])
        XCTAssertEqual(LocalModelDiscovery.declaredReasoningEfforts(in:
            "{{ 'plain' if reasoning_effort == 'none' else 'thinking' }}"), ["none"])
    }

    func testEffortsUseActiveTemplateAndKeepTheClassicThinkingToggle() async throws {
        let named = "test/named", classic = "test/classic"
        for id in [named, classic] {
            try makeDrafterSnapshot(repoID: id, config: ["model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"]])
            try writeJSON(["chat_template": [
                ["name": "other", "template": "{{ enable_thinking }}"],
                ["name": "default", "template": "{% if reasoning_effort not in ['high', 'low'] %}{{ raise_exception('bad') }}{% endif %}"],
            ]], to: snapshotURL(repoID: id).appendingPathComponent("tokenizer_config.json"))
        }
        try write("{{ enable_thinking }}", to: snapshotURL(repoID: classic).appendingPathComponent("chat_template.jinja"))
        try writeJSON(["top_k": 27], to: snapshotURL(repoID: classic).appendingPathComponent("generation_config.json"))
        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let mandatory = try XCTUnwrap(models.first(where: { $0.repoID == named }))
        XCTAssertTrue(mandatory.capabilities.contains(.reasoning))
        XCTAssertEqual(mandatory.reasoningEfforts, ["low", "high"])
        XCTAssertFalse(mandatory.supportsThinkingToggle)
        let toggle = try XCTUnwrap(models.first(where: { $0.repoID == classic }))
        XCTAssertTrue(toggle.supportsThinkingToggle)
        XCTAssertTrue(toggle.reasoningEfforts.isEmpty)
        let record = await AmsiNetwork.Configuration.Model.record(for: toggle)
        XCTAssertEqual(record?.defaults?.topK, 27)
        XCTAssertEqual(record?.defaultsWithoutThinking?.topK, 27)
    }

    @MainActor
    func testExternalQwen4CatalogPreservesEffortsContextAndSamplingAcrossRefreshes() async throws {
        let directory = temporaryCache.appendingPathComponent("Qwen4")
        try writeJSON(["model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"], "max_position_embeddings": 131072],
                      to: directory.appendingPathComponent("config.json"))
        try writeJSON(["temperature": 1.0, "top_k": 20, "top_p": 0.95], to: directory.appendingPathComponent("generation_config.json"))
        try write("weights", to: directory.appendingPathComponent("model.safetensors"))
        try write("""
            {%- set enable_thinking = enable_thinking | default(none) -%}
            {%- if reasoning_effort is not none and reasoning_effort not in ('xhigh', 'high', 'low', 'off') -%}
              {{- raise_exception('Unexpected reasoning effort') -}}
            {%- endif -%}
            """, to: directory.appendingPathComponent("chat_template.jinja"))
        let local = try await LocalModelDiscovery.scan(searchPaths: .init(primary: temporaryCache.path, additional: [directory.path]))
        let source = try XCTUnwrap(local.first)
        XCTAssertEqual(source.source, .external)
        let record = await AmsiNetwork.Configuration.Model.record(for: source)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object["id"] = "external/qwen4-test"
        object["path"] = nil
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let remote = try decoder.decode(AmsiCatalog.Model.self, from: JSONSerialization.data(withJSONObject: object))
        defer { LocalModelLibrary.setPeerModels([]) }
        let library = LocalModelLibrary()
        let grant = LocalModel.peer(repoID: remote.id, capabilities: [.text])
        LocalModelLibrary.setPeerModels([grant, remote.peerModel])
        let peer = try XCTUnwrap(library.models.first)
        XCTAssertEqual(peer.contextSize, 131072)
        XCTAssertEqual(peer.reasoningEfforts, ["off", "low", "high", "xhigh"])
        XCTAssertTrue(peer.supportsThinkingToggle)
        XCTAssertTrue(peer.capabilities.contains(.reasoning))
        XCTAssertEqual(peer.peerDefaults?.temperature, 1)
        XCTAssertEqual(peer.peerDefaultsWithoutThinking?.topK, 20)
        var update = remote
        update.defaults?.topP = 0.8
        update.defaults?.topK = -1
        update.defaults?.reasoningEffort = "invalid"
        LocalModelLibrary.setPeerModels([grant, update.peerModel])
        XCTAssertEqual(library.models.first?.peerDefaults?.topP, 0.8)
        XCTAssertNil(library.models.first?.peerDefaults?.topK)
        XCTAssertNil(library.models.first?.peerDefaults?.reasoningEffort)
    }

    func testLegacyPeerInventoriesKeepCapabilityFallbacks() throws {
        let json = #"{"id":"test/old","capabilities":["text","reasoning"]}"#
        let peer = try JSONDecoder().decode(AmsiCatalog.Model.self, from: Data(json.utf8)).peerModel
        XCTAssertTrue(peer.supportsThinkingToggle)
        XCTAssertTrue(peer.reasoningEfforts.isEmpty)
        XCTAssertNil(peer.peerDefaults)
        XCTAssertNil(peer.contextSize)
        let nano = LocalModel.peer(repoID: NemoChonkNano.openUncensored.rawValue, capabilities: [.text, .tools])
        XCTAssertEqual(nano.reasoningEfforts, ["low", "high", "max"])
        XCTAssertTrue(nano.capabilities.contains(.reasoning))
        XCTAssertFalse(nano.supportsThinkingToggle)
    }

    func testScanStartedBeforeDownloadCannotReplaceNewerModels() async throws {
        let cache = LocalModelDiscovery.ScanCache()
        let paths = searchPaths
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let oldScan = Task {
            try await cache.scan(paths) {
                started.continuation.finish()
                for await _ in release.stream { break }
                return []
            }
        }
        for await _ in started.stream { break }
        await cache.invalidate(primary: paths.primary)
        let installed = [LocalModel.peer(repoID: "test/new", capabilities: [.text])]
        let fresh = try await cache.scan(paths) { installed }
        release.continuation.finish()
        let previous = try await oldScan.value
        let cached = try await cache.scan(paths) { [] }
        XCTAssertEqual(fresh, installed)
        XCTAssertEqual(previous, installed)
        XCTAssertEqual(cached, installed)
    }

    @MainActor
    func testPeerInventoryUpdatesAllLibrariesAndPrefersAnInstalledReplica() async throws {
        defer { LocalModelLibrary.setPeerModels([]) }
        let first = LocalModelLibrary()
        let second = LocalModelLibrary()
        LocalModelLibrary.setPeerModels([
            .peer(repoID: "test/peer", capabilities: [.text]),
            .peer(repoID: "test/peer", capabilities: [.vision]),
        ])
        XCTAssertEqual(first.models, second.models)
        XCTAssertEqual(first.models.count, 1)
        XCTAssertEqual(first.models.first?.capabilities, [.text, .vision])
        XCTAssertEqual(first.models.first?.isDeletable, false)
        XCTAssertNil(first.models.first?.snapshotURL)
        let local = makeModel(repoID: "test/peer", capabilities: [.text])
        XCTAssertEqual(LocalModelLibrary.includingPeers([local]), [local])
        let unavailable = try await LocalModelLibrary.availableModels(searchPaths: .init(primary: temporaryCache.appendingPathComponent("empty").path))
        XCTAssertEqual(unavailable, first.models)
        LocalModelLibrary.setPeerModels([])
        XCTAssertTrue(first.models.isEmpty)
        XCTAssertTrue(second.models.isEmpty)
    }

    func testDiscoversMageFlowComponentLayoutAsImageGenerationModel() async throws {
        try makeMageFlowSnapshot(repoID: "microsoft/Mage-Flow-Turbo")

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        let model = try XCTUnwrap(models.first)
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(model.repoID, "microsoft/Mage-Flow-Turbo")
        XCTAssertEqual(model.provider, .microsoft)
        XCTAssertTrue(model.capabilities.contains(.imageGeneration))
        XCTAssertFalse(model.capabilities.contains(.imageEditing))
    }

    func testDiscoversMageFlowEditComponentLayoutAsImageEditingModel() async throws {
        try makeMageFlowSnapshot(repoID: "microsoft/Mage-Flow-Edit-Turbo")

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        let model = try XCTUnwrap(models.first)
        XCTAssertEqual(models.count, 1)
        XCTAssertEqual(model.repoID, "microsoft/Mage-Flow-Edit-Turbo")
        XCTAssertEqual(model.provider, .microsoft)
        XCTAssertTrue(model.capabilities.contains(.imageEditing))
        XCTAssertFalse(model.capabilities.contains(.imageGeneration))
    }

    func testDiscoversFlux2ConversionWithoutRootConfiguration() async throws {
        let repoID = "mlx-community/FLUX.2-Klein-4B-4bit"
        let snapshot = snapshotURL(repoID: repoID)
        let repository = snapshot.deletingLastPathComponent().deletingLastPathComponent()

        try write(snapshot.lastPathComponent, to: repository.appendingPathComponent("refs/main"))
        for component in ["transformer", "text_encoder", "vae"] {
            try write(
                "weights",
                to: snapshot.appendingPathComponent("\(component)/0.safetensors")
            )
        }
        try write(
            "{}",
            to: snapshot.appendingPathComponent("tokenizer/tokenizer.json")
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        let model = try XCTUnwrap(models.first { $0.repoID == repoID })
        XCTAssertTrue(model.capabilities.contains(.imageGeneration))
        XCTAssertTrue(model.capabilities.contains(.imageEditing))
        XCTAssertFalse(model.capabilities.contains(.text))
    }

    func testDiscoversFlux3RootPackageAsGenerationAndEditingModel() async throws {
        let repoID = "black-forest-labs/flux-3-image-klein"
        let snapshot = snapshotURL(repoID: repoID)
        try writeJSON(
            [
                "model": "flux-3-image-klein",
                "dit": ["in_channels": ["image": 128, "image_cond": 128, "text": 20480]],
            ],
            to: snapshot.appendingPathComponent("config.json")
        )
        for filename in [
            "model.safetensors", "ae.safetensors", "text_encoder/config.json",
            "text_encoder/tokenizer.json", "text_encoder/model.safetensors",
        ] {
            try write("{}", to: snapshot.appendingPathComponent(filename))
        }

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first { $0.repoID == repoID })

        XCTAssertEqual(model.provider, .blackForestLabs)
        XCTAssertTrue(model.capabilities.contains(.imageGeneration))
        XCTAssertTrue(model.capabilities.contains(.imageEditing))
        XCTAssertFalse(model.capabilities.contains(.text))
    }

    func testDiscoversMiniMaxH3ImageAsGenerationAndEditingModel() async throws {
        let repositories = [
            ("MiniMaxAI/MiniMax-H3-Image", false),
            ("mlx-community/MiniMax-H3-Image-4bit", true),
        ]
        for (repoID, converted) in repositories {
            let snapshot = snapshotURL(repoID: repoID)
            try writeJSON(
                ["_class_name": "MiniMaxH3ImagePipeline"],
                to: snapshot.appendingPathComponent("model_index.json")
            )
            let transformer = converted ? "transformer" : "transformer_diffusers"
            let vae = converted ? "vae" : "vae_diffusers"
            for component in [transformer, vae, "text_encoder"] {
                try write("weights", to: snapshot.appendingPathComponent("\(component)/model.safetensors"))
            }
            try writeJSON(
                ["_class_name": "MiniMaxH3ImageTransformer2DModel"],
                to: snapshot.appendingPathComponent("\(transformer)/config.json"))
            try writeJSON(
                ["_class_name": "AutoencoderKLMiniMaxH3Image"],
                to: snapshot.appendingPathComponent("\(vae)/config.json"))
            try writeJSON(["model_type": "qwen3_vl"], to: snapshot.appendingPathComponent("text_encoder/config.json"))
            try writeJSON([:], to: snapshot.appendingPathComponent("tokenizer/tokenizer.json"))
        }

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        XCTAssertEqual(models.count, repositories.count)
        for (repoID, _) in repositories {
            let model = try XCTUnwrap(models.first { $0.repoID == repoID }, repoID)

            XCTAssertEqual(model.provider, .miniMax)
            XCTAssertTrue(model.capabilities.contains(.imageGeneration))
            XCTAssertTrue(model.capabilities.contains(.imageEditing))
            XCTAssertFalse(model.capabilities.contains(.text))
            XCTAssertFalse(model.isEligibleForLanguageModelPicker)
        }
    }

    func testDiscoversMOSSImagePipelineAsGenerationOnlyModel() async throws {
        let repoID = "OpenMOSS-Team/MOSS-Image-SFT"
        let snapshot = snapshotURL(repoID: repoID)
        try writeJSON(
            [
                "_class_name": "MOSSImagePipeline",
                "transformer": ["pipeline_moss_image", "MOSSImageTransformer2DModel"],
                "vae": ["diffusers", "AutoencoderKLFlux2"],
            ],
            to: snapshot.appendingPathComponent("model_index.json")
        )
        for component in ["transformer", "text_encoder", "vae"] {
            try writeJSON([:], to: snapshot.appendingPathComponent("\(component)/config.json"))
            try write("weights", to: snapshot.appendingPathComponent("\(component)/model.safetensors"))
        }
        try writeJSON(
            ["_class_name": "AutoencoderKLFlux2"],
            to: snapshot.appendingPathComponent("vae/config.json")
        )
        try writeJSON([:], to: snapshot.appendingPathComponent("scheduler/scheduler_config.json"))
        try writeJSON([:], to: snapshot.appendingPathComponent("tokenizer/tokenizer.json"))

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first { $0.repoID == repoID })

        XCTAssertEqual(model.provider, .openMOSS)
        XCTAssertTrue(model.capabilities.contains(.imageGeneration))
        XCTAssertFalse(model.capabilities.contains(.imageEditing))
        XCTAssertFalse(model.capabilities.contains(.text))
    }

    func testDiscoversModelFromAdditionalSearchFolder() async throws {
        let externalModel = temporaryCache.appendingPathComponent(
            "external/owner/model",
            isDirectory: true
        )
        try writeJSON(
            ["model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"]],
            to: externalModel.appendingPathComponent("config.json")
        )
        try write("weights", to: externalModel.appendingPathComponent("model.safetensors"))

        let models = try await LocalModelDiscovery.scan(
            searchPaths: LocalModelSearchPaths(
                primary: temporaryCache.path,
                additional: [externalModel.path]
            )
        )

        let model = try XCTUnwrap(models.first { $0.repoID == externalModel.standardizedFileURL.path })
        XCTAssertEqual(model.source, .external)
        XCTAssertTrue(model.capabilities.contains(.text))
    }

    func testAnImageModelKnownByItsFolderNameIsOneModelInALocalFolder() async throws {
        // Qwen-Image 2.1 as it lies on disk: a pipeline class the app has no name for, weights in component folders,
        // and a text encoder that is a language model with vision by itself.
        let folder = temporaryCache.appendingPathComponent("Local Models", isDirectory: true)
        let root = folder.appendingPathComponent("Qwen-Image-2.1-Test", isDirectory: true)
        try writeJSON(["_class_name": "QwenImage21Pipeline"], to: root.appendingPathComponent("model_index.json"))
        try writeJSON(["model_type": "qwen2_5_vl", "vision_config": ["hidden_size": 1280]], to: root.appendingPathComponent("text_encoder/config.json"))
        try write("weights", to: root.appendingPathComponent("text_encoder/model.safetensors"))
        for part in ["transformer", "vae"] {
            try writeJSON(["_class_name": part], to: root.appendingPathComponent("\(part)/config.json"))
            try write("weights", to: root.appendingPathComponent("\(part)/diffusion_pytorch_model.safetensors"))
        }
        try writeJSON([:], to: root.appendingPathComponent("processor/tokenizer.json"))

        let models = try await LocalModelDiscovery.scan(searchPaths: .init(primary: temporaryCache.path, additional: [folder.path]))
            .filter { $0.repoID.hasPrefix(folder.standardizedFileURL.path) }
        XCTAssertEqual(models.map(\.repoID), [root.standardizedFileURL.path])   // the model, and not its parts
        let model = try XCTUnwrap(models.first)
        XCTAssertTrue(model.capabilities.contains(.imageGeneration))
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
    }

    func testEmptyVisionConfigDoesNotMakeATextModelVisionCapable() async throws {
        // What the converter writes for a text-only model (Flint) against a model with a vision tower.
        let configs: [String: [String: Any]] = ["fixture/text-only": [:], "fixture/with-tower": ["hidden_size": 1152]]
        for (repoID, visionConfig) in configs {
            let snapshot = snapshotURL(repoID: repoID)
            try writeJSON(["model_type": "flint", "vision_config": visionConfig], to: snapshot.appendingPathComponent("config.json"))
            try write("", to: snapshot.appendingPathComponent("model.safetensors"))
        }
        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        XCTAssertEqual(models.count, configs.count)
        for model in models {
            XCTAssertEqual(model.capabilities.contains(.vision), model.repoID == "fixture/with-tower", model.repoID)
        }
    }

    func testNemotronOmniModelsAreSelectableAndNotRejectedAtStartup() async throws {
        let repoIDs = [
            "nativ-community/NVIDIA-Nemotron-3.5-Bolt-74B-A9B-NVFP4",
            "nativ-community/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4",
        ]
        for repoID in repoIDs {
            try makeTextModelSnapshot(
                repoID: repoID,
                modelType: "nemotron_h_omni",
                architectures: ["NemotronH_Omni_Reasoning_V3"],
                sentenceTransformer: false
            )
        }
        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        XCTAssertEqual(models.count, repoIDs.count)
        for model in models {
            XCTAssertTrue(model.capabilities.contains(.text), model.repoID)
            XCTAssertTrue(model.isEligibleForLanguageModelPicker, model.repoID)
            XCTAssertFalse(LocalModelDiscovery.isKnownNonLanguageModel(
                repoID: model.repoID, searchPaths: searchPaths.all
            ))
        }
    }

    func testSparkTTSPreservesSpeechRoleWithQwen2Backbone() async throws {
        let repoID = "mlx-community/Spark-TTS-0.5B-bf16"
        try makeTextModelSnapshot(
            repoID: repoID,
            modelType: "qwen2",
            architectures: ["Qwen2ForCausalLM"],
            sentenceTransformer: false
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first { $0.repoID == repoID })

        XCTAssertTrue(model.capabilities.contains(.textToSpeech))
        XCTAssertFalse(model.capabilities.contains(.text))
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
    }

    func testNemotronStreamingRemainsSpeechToText() async throws {
        let repoID = "nvidia/nemotron-speech-streaming-en-0.6b"
        try makeTextModelSnapshot(
            repoID: repoID,
            modelType: "nemotron_asr_streaming",
            architectures: ["NemotronAsrStreamingForRNNT"],
            sentenceTransformer: false
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first { $0.repoID == repoID })

        XCTAssertTrue(model.capabilities.contains(.speechToText))
        XCTAssertEqual(
            LocalModelDiscovery.speechToTextModelID(in: models, selectedModelID: repoID),
            repoID
        )
    }

    func testStartupRejectsEncoderFromAdditionalRootAndDirectPath() async throws {
        try makeTextModelSnapshot(
            repoID: "org/encoder", modelType: "bert",
            architectures: ["BertModel"], sentenceTransformer: false
        )
        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first)
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
        XCTAssertTrue(model.capabilities.contains(.embeddings))
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
        let snapshot = try XCTUnwrap(model.snapshotURL)
        for repoID in [model.repoID, snapshot.path] {
            XCTAssertTrue(LocalModelDiscovery.isKnownNonLanguageModel(
                repoID: repoID, searchPaths: [temporaryCache.appendingPathComponent("missing").path, temporaryCache.path]
            ))
        }
        XCTAssertFalse(LocalModelDiscovery.isKnownNonLanguageModel(
            repoID: "org/missing", searchPaths: searchPaths.all
        ))
    }

    func testClassifiesEncoderWithPoolingAsEmbeddingModel() async throws {
        try makeTextModelSnapshot(
            repoID: "org/xlm-roberta-embed",
            modelType: "xlm_roberta",
            architectures: ["XLMRobertaModel"],
            sentenceTransformer: true
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first)
        XCTAssertTrue(model.capabilities.contains(.embeddings))
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
    }

    func testDoesNotClassifyCausalLanguageModelAsEmbeddingModel() async throws {
        try makeTextModelSnapshot(
            repoID: "org/qwen3-chat",
            modelType: "qwen3",
            architectures: ["Qwen3ForCausalLM"],
            sentenceTransformer: false
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first)
        XCTAssertFalse(model.capabilities.contains(.embeddings))
        XCTAssertTrue(model.capabilities.contains(.text))
    }

    func testClassifiesGraniteSpeech5CTCAsSpeechToText() async throws {
        try makeTextModelSnapshot(
            repoID: "ibm-granite/granite-speech-5.0-470m-turboctc",
            modelType: "granite_speech5_ctc",
            architectures: ["GraniteSpeech5ForCTC"],
            sentenceTransformer: false
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first)

        XCTAssertTrue(model.capabilities.contains(.audio))
        XCTAssertTrue(model.capabilities.contains(.speechToText))
        XCTAssertFalse(model.capabilities.contains(.text))
    }

    func testClassifiesLLMBasedEmbedderWithPoolingAsEmbeddingModel() async throws {
        try makeTextModelSnapshot(
            repoID: "org/qwen3-embedding",
            modelType: "qwen3",
            architectures: ["Qwen3ForCausalLM"],
            sentenceTransformer: true
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first)
        XCTAssertTrue(model.capabilities.contains(.embeddings))
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
    }

    func testClassifiesStampedModelAsEmbeddingModel() async throws {
        try makeTextModelSnapshot(
            repoID: "org/stamped-embedding",
            modelType: "qwen3",
            architectures: ["Qwen3ForCausalLM"],
            sentenceTransformer: false,
            stamp: ["kind": "embedding", "modality": "text"]
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let model = try XCTUnwrap(models.first)
        XCTAssertTrue(model.capabilities.contains(.embeddings))
        XCTAssertFalse(model.isEligibleForLanguageModelPicker)
    }

    func testRequiresEveryShardReferencedBySafetensorsIndex() async throws {
        try makeShardedTextModelSnapshot(
            repoID: "org/incomplete-sharded-model",
            shardFilenames: [
                "model-00001-of-00002.safetensors",
                "model-00002-of-00002.safetensors",
            ],
            availableShardFilenames: ["model-00001-of-00002.safetensors"]
        )
        try makeShardedTextModelSnapshot(
            repoID: "org/complete-sharded-model",
            shardFilenames: [
                "model-00001-of-00002.safetensors",
                "model-00002-of-00002.safetensors",
            ],
            availableShardFilenames: [
                "model-00001-of-00002.safetensors",
                "model-00002-of-00002.safetensors",
            ]
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertFalse(models.contains { $0.repoID == "org/incomplete-sharded-model" })
        XCTAssertTrue(models.contains { $0.repoID == "org/complete-sharded-model" })
    }

    func testRejectsMalformedOrEmptySafetensorsIndex() async throws {
        try makeShardedTextModelSnapshot(
            repoID: "org/malformed-index",
            shardFilenames: ["model-00001-of-00001.safetensors"],
            availableShardFilenames: ["model-00001-of-00001.safetensors"]
        )
        try write(
            "{ not valid JSON",
            to: snapshotURL(repoID: "org/malformed-index")
                .appendingPathComponent("model.safetensors.index.json")
        )

        try makeShardedTextModelSnapshot(
            repoID: "org/empty-index",
            shardFilenames: ["model-00001-of-00001.safetensors"],
            availableShardFilenames: ["model-00001-of-00001.safetensors"]
        )
        let emptyIndex: [String: [String: String]] = ["weight_map": [:]]
        try writeJSON(
            emptyIndex,
            to: snapshotURL(repoID: "org/empty-index")
                .appendingPathComponent("model.safetensors.index.json")
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertFalse(models.contains { $0.repoID == "org/malformed-index" })
        XCTAssertFalse(models.contains { $0.repoID == "org/empty-index" })
    }

    func testAcceptsCompletedHuggingFaceShardSymlinks() async throws {
        let repoID = "org/symlinked-sharded-model"
        let shardFilename = "model-00001-of-00001.safetensors"
        try makeShardedTextModelSnapshot(
            repoID: repoID,
            shardFilenames: [shardFilename],
            availableShardFilenames: []
        )

        let snapshot = snapshotURL(repoID: repoID)
        let repository = snapshot
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let blobURL = repository.appendingPathComponent("blobs/completed-shard")
        try write("weights", to: blobURL)
        try FileManager.default.createSymbolicLink(
            at: snapshot.appendingPathComponent(shardFilename),
            withDestinationURL: blobURL
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertTrue(models.contains { $0.repoID == repoID })
    }

    func testDiscoversCompleteSnapshotWhoseIndexDescribesAnotherBuild() async throws {
        try makeSnapshotWithIndependentShardIndex(
            repoID: "org/stale-index-complete",
            indexedShardFilenames: (1...13).map {
                String(format: "model-%05d-of-00013.safetensors", $0)
            },
            onDiskShardFilenames: (1...4).map {
                String(format: "model-%05d-of-00004.safetensors", $0)
            }
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertTrue(models.contains { $0.repoID == "org/stale-index-complete" })
    }

    func testHidesPartialDownloadWhoseIndexDescribesAnotherBuild() async throws {
        try makeSnapshotWithIndependentShardIndex(
            repoID: "org/stale-index-partial",
            indexedShardFilenames: (1...13).map {
                String(format: "model-%05d-of-00013.safetensors", $0)
            },
            onDiskShardFilenames: (1...2).map {
                String(format: "model-%05d-of-00004.safetensors", $0)
            }
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertFalse(models.contains { $0.repoID == "org/stale-index-partial" })
    }

    func testHidesSnapshotWithShardIndexButNoWeightsYet() async throws {
        try makeSnapshotWithIndependentShardIndex(
            repoID: "org/index-without-weights",
            indexedShardFilenames: [
                "model-00001-of-00002.safetensors",
                "model-00002-of-00002.safetensors",
            ],
            onDiskShardFilenames: []
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertFalse(models.contains { $0.repoID == "org/index-without-weights" })
    }

    func testReportsSnapshotWithMissingShardsAsIncompleteDownload() throws {
        try makeShardedTextModelSnapshot(
            repoID: "org/missing-shard",
            shardFilenames: [
                "model-00001-of-00002.safetensors",
                "model-00002-of-00002.safetensors",
            ],
            availableShardFilenames: ["model-00001-of-00002.safetensors"]
        )

        let downloads = LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path)

        XCTAssertEqual(downloads.map(\.repoID), ["org/missing-shard"])
    }

    func testReportsShardsWithoutIndexAsIncompleteDownloadUntilTheSeriesIsWhole() throws {
        let snapshot = snapshotURL(repoID: "org/index-comes-last")
        let repository = snapshot.deletingLastPathComponent().deletingLastPathComponent()
        try writeJSON(["model_type": "qwen3"], to: snapshot.appendingPathComponent("config.json"))
        try write("weights", to: snapshot.appendingPathComponent("model-00001-of-00002.safetensors"))
        try write("x", to: repository.appendingPathComponent("blobs/abc.incomplete"))

        XCTAssertEqual(
            LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path).map(\.repoID),
            ["org/index-comes-last"]
        )

        try write("weights", to: snapshot.appendingPathComponent("model-00002-of-00002.safetensors"))

        XCTAssertEqual(LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path), [])
    }

    func testAHugeShardTotalInAFileNameIsOnlyCounted() throws {
        let snapshot = snapshotURL(repoID: "org/huge-total")
        let repository = snapshot.deletingLastPathComponent().deletingLastPathComponent()
        try writeJSON(["model_type": "qwen3"], to: snapshot.appendingPathComponent("config.json"))
        try write("weights", to: snapshot.appendingPathComponent("model-1-of-9000000000000000000.safetensors"))
        try write("x", to: repository.appendingPathComponent("blobs/abc.incomplete"))

        XCTAssertEqual(
            LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path).map(\.repoID),
            ["org/huge-total"]
        )
    }

    func testReportsRepositoryWithOnlyPartialBlobsAsIncompleteDownload() throws {
        let repository = temporaryCache.appendingPathComponent("models--org--no-snapshot-yet")
        try write(String(repeating: "x", count: 4096), to: repository.appendingPathComponent("blobs/abc.incomplete"))
        let sharedBlob = temporaryCache.appendingPathComponent("shared/blob")
        try write(String(repeating: "x", count: 1_000_000), to: sharedBlob)
        try FileManager.default.createSymbolicLink(
            at: repository.appendingPathComponent("blobs/linked"),
            withDestinationURL: sharedBlob
        )

        let downloads = LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path)

        XCTAssertEqual(downloads, [IncompleteModelDownload(repoID: "org/no-snapshot-yet", sizeBytes: 4096)])
    }

    func testDoesNotReportInstalledOrUnrelatedRepositoriesAsIncompleteDownloads() throws {
        try makeShardedTextModelSnapshot(
            repoID: "org/complete",
            shardFilenames: ["model-00001-of-00001.safetensors"],
            availableShardFilenames: ["model-00001-of-00001.safetensors"]
        )
        try write(
            "stale",
            to: temporaryCache.appendingPathComponent("models--org--complete/blobs/old.incomplete")
        )
        try write(
            "weights",
            to: snapshotURL(repoID: "org/pytorch-only").appendingPathComponent("pytorch_model.bin")
        )
        try write("x", to: temporaryCache.appendingPathComponent("datasets--org--data/blobs/a.incomplete"))

        let downloads = LocalModelDiscovery.incompleteDownloadsSynchronously(path: temporaryCache.path)

        XCTAssertEqual(downloads, [])
    }

    @MainActor
    func testDeletingIncompleteDownloadRemovesRepositoryAndLocks() async throws {
        let repository = temporaryCache.appendingPathComponent("models--org--partial")
        let locks = temporaryCache.appendingPathComponent(".locks/models--org--partial")
        try write("x", to: repository.appendingPathComponent("blobs/abc.incomplete"))
        try write("", to: locks.appendingPathComponent("abc.lock"))
        let library = LocalModelLibrary()
        library.scan(searchPaths: searchPaths)
        while library.isScanning { try await Task.sleep(for: .milliseconds(10)) }
        let download = try XCTUnwrap(library.incompleteDownloads.first)

        library.delete(repoID: download.repoID, path: temporaryCache.path, volumeIdentifier: nil) {}
        while !library.deletingModelIDs.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertNil(library.error)
        XCTAssertEqual(library.incompleteDownloads, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: repository.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: locks.path))
    }

    func testAutomaticSpeechToTextIsParakeetOnMLXEvenWithOtherModelsInstalled() {
        let models = [
            makeModel(repoID: "owner/text-only", capabilities: [.text]),
            makeModel(repoID: "owner/alpha-custom-listener", capabilities: [.speechToText]),
        ]

        XCTAssertEqual(
            LocalModelDiscovery.speechToTextModelID(in: models, selectedModelID: nil),
            "mlx-community/parakeet-tdt-0.6b-v3"
        )
        XCTAssertEqual(
            LocalModelDiscovery.speechToTextModelID(in: models, selectedModelID: "owner/text-only"),
            "mlx-community/parakeet-tdt-0.6b-v3"
        )
    }

    func testPreservesASelectedSpeechModelAcrossDiscoveryChanges() {
        let models = [
            makeModel(repoID: "owner/alpha-listener", capabilities: [.speechToText]),
            makeModel(repoID: "owner/user-choice", capabilities: [.speechToText]),
        ]

        XCTAssertEqual(
            LocalModelDiscovery.speechToTextModelID(
                in: models,
                selectedModelID: "owner/user-choice"
            ),
            "owner/user-choice"
        )
        XCTAssertEqual(
            LocalModelDiscovery.speechToTextModelID(
                in: models,
                selectedModelID: "owner/not-installed"
            ),
            "owner/not-installed"
        )
    }

    func testDictationWithoutLocalCacheStillAddressesTheSelectedModel() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-cache-" + UUID().uuidString).path
        let modelID = try await LocalModelDiscovery.speechToTextModelID(
            searchPaths: LocalModelSearchPaths(primary: missing, additional: []),
            selectedModelID: "owner/user-choice"
        )
        XCTAssertEqual(modelID, "owner/user-choice")
    }

    func testSpeechToTextPreloadIssueFlagsMissingPreprocessorConfig() throws {
        let repoID = "aufklarer/Qwen3-ASR-1.7B-MLX-8bit"
        try makeSpeechSnapshot(
            repoID: repoID,
            modelType: "qwen3_asr",
            includesPreprocessorConfig: false
        )

        let issue = LocalModelDiscovery.speechToTextPreloadIssue(
            repoID: repoID,
            path: temporaryCache.path
        )

        let message = try XCTUnwrap(issue)
        XCTAssertTrue(message.contains("preprocessor_config.json"))
        XCTAssertTrue(message.contains(repoID))
    }

    func testSpeechToTextPreloadIssueAcceptsCompleteSnapshot() throws {
        let repoID = "aufklarer/Qwen3-ASR-0.6B-MLX-4bit"
        try makeSpeechSnapshot(
            repoID: repoID,
            modelType: "qwen3_asr",
            includesPreprocessorConfig: true
        )

        XCTAssertNil(
            LocalModelDiscovery.speechToTextPreloadIssue(
                repoID: repoID,
                path: temporaryCache.path
            )
        )
    }

    func testSpeechToTextPreloadIssueIgnoresModelTypesWithoutPreprocessor() throws {
        let repoID = "mlx-community/whisper-tiny"
        try makeSpeechSnapshot(
            repoID: repoID,
            modelType: "whisper",
            includesPreprocessorConfig: false
        )

        XCTAssertNil(
            LocalModelDiscovery.speechToTextPreloadIssue(
                repoID: repoID,
                path: temporaryCache.path
            )
        )
    }

    func testSpeechToTextPreloadIssueIgnoresUnknownModel() {
        XCTAssertNil(
            LocalModelDiscovery.speechToTextPreloadIssue(
                repoID: "nobody/not-installed",
                path: temporaryCache.path
            )
        )
    }

    private func makeSpeechSnapshot(
        repoID: String,
        modelType: String,
        includesPreprocessorConfig: Bool
    ) throws {
        let repository = temporaryCache.appendingPathComponent(
            "models--" + repoID.replacingOccurrences(of: "/", with: "--"),
            isDirectory: true
        )
        let revision = "speech-test-revision"
        let snapshot =
            repository
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)

        try write(revision, to: repository.appendingPathComponent("refs/main"))
        try writeJSON(
            ["model_type": modelType, "architectures": ["Qwen3ASRForConditionalGeneration"]],
            to: snapshot.appendingPathComponent("config.json")
        )
        if includesPreprocessorConfig {
            try writeJSON(
                ["feature_extractor_type": "WhisperFeatureExtractor"],
                to: snapshot.appendingPathComponent("preprocessor_config.json")
            )
        }
    }

    private func makeMageFlowSnapshot(repoID: String) throws {
        let repository = temporaryCache.appendingPathComponent(
            "models--" + repoID.replacingOccurrences(of: "/", with: "--"),
            isDirectory: true
        )
        let revision = "mage-flow-test-revision"
        let snapshot =
            repository
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)

        try write(revision, to: repository.appendingPathComponent("refs/main"))
        try writeJSON(
            [
                "_class_name": "MageFlowPipeline",
                "scheduler": [
                    "diffusers",
                    "FlowMatchEulerDiscreteScheduler",
                ],
                "text_encoder": [
                    "transformers",
                    "Qwen3VLForConditionalGeneration",
                ],
                "transformer": ["mage_flow", "MageFlow"],
                "vae": ["mage_flow", "MageVAE"],
            ],
            to: snapshot.appendingPathComponent("model_index.json")
        )
        for component in ["transformer", "text_encoder", "vae"] {
            try writeJSON(
                [:],
                to: snapshot.appendingPathComponent(
                    "\(component)/config.json"
                )
            )
            try write(
                "",
                to: snapshot.appendingPathComponent(
                    "\(component)/model.safetensors"
                )
            )
        }
        try write(
            "",
            to: snapshot.appendingPathComponent(
                "text_encoder/tokenizer.json"
            )
        )
    }

    private func makeTextModelSnapshot(
        repoID: String,
        modelType: String,
        architectures: [String],
        sentenceTransformer: Bool,
        stamp: [String: String]? = nil
    ) throws {
        let repository = temporaryCache.appendingPathComponent(
            "models--" + repoID.replacingOccurrences(of: "/", with: "--"),
            isDirectory: true
        )
        let revision = "text-model-test-revision"
        let snapshot =
            repository
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)

        try write(revision, to: repository.appendingPathComponent("refs/main"))
        var config: [String: Any] = [
            "model_type": modelType, "architectures": architectures,
        ]
        if let stamp {
            config["mlx_embeddings"] = stamp
        }
        try writeJSON(config, to: snapshot.appendingPathComponent("config.json"))
        try write("", to: snapshot.appendingPathComponent("model.safetensors"))
        if sentenceTransformer {
            try writeJSON(
                ["pooling_mode_mean_tokens": true, "word_embedding_dimension": 768],
                to: snapshot.appendingPathComponent("1_Pooling/config.json")
            )
        }
    }

    private func makeShardedTextModelSnapshot(
        repoID: String,
        shardFilenames: [String],
        availableShardFilenames: Set<String>
    ) throws {
        let snapshot = snapshotURL(repoID: repoID)
        let repository = snapshot
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let revision = snapshot.lastPathComponent

        try write(revision, to: repository.appendingPathComponent("refs/main"))
        try writeJSON(
            ["model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"]],
            to: snapshot.appendingPathComponent("config.json")
        )

        var weightMap: [String: String] = [:]
        for (index, filename) in shardFilenames.enumerated() {
            weightMap["model.layers.\(index).weight"] = filename
            if availableShardFilenames.contains(filename) {
                try write("weights", to: snapshot.appendingPathComponent(filename))
            }
        }
        try writeJSON(
            ["weight_map": weightMap],
            to: snapshot.appendingPathComponent("model.safetensors.index.json")
        )
    }

    /// Builds a snapshot whose shard index and on-disk shards are unrelated,
    /// which is what a quantized repo looks like when it ships the source
    /// model's `model.safetensors.index.json`.
    private func makeSnapshotWithIndependentShardIndex(
        repoID: String,
        indexedShardFilenames: [String],
        onDiskShardFilenames: [String]
    ) throws {
        let snapshot = snapshotURL(repoID: repoID)
        let repository = snapshot
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let revision = snapshot.lastPathComponent

        try write(revision, to: repository.appendingPathComponent("refs/main"))
        try writeJSON(
            ["model_type": "qwen3", "architectures": ["Qwen3ForCausalLM"]],
            to: snapshot.appendingPathComponent("config.json")
        )

        var weightMap: [String: String] = [:]
        for (index, filename) in indexedShardFilenames.enumerated() {
            weightMap["model.layers.\(index).weight"] = filename
        }
        try writeJSON(
            ["weight_map": weightMap],
            to: snapshot.appendingPathComponent("model.safetensors.index.json")
        )

        for filename in onDiskShardFilenames {
            try write("weights", to: snapshot.appendingPathComponent(filename))
        }
    }

    private func snapshotURL(repoID: String) -> URL {
        temporaryCache
            .appendingPathComponent(
                "models--" + repoID.replacingOccurrences(of: "/", with: "--"),
                isDirectory: true
            )
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent("test-revision", isDirectory: true)
    }

    private func writeJSON(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
    }

    func testDrafterKindDetection() {
        XCTAssertEqual(LocalModelDiscovery.drafterKind(fromModelType: "qwen3_5_mtp"), "mtp")
        XCTAssertEqual(LocalModelDiscovery.drafterKind(fromModelType: "gemma4_assistant"), "mtp")
        XCTAssertEqual(LocalModelDiscovery.drafterKind(fromModelType: "eagle3"), "eagle3")
        XCTAssertEqual(LocalModelDiscovery.drafterKind(fromModelType: "qwen3_dflash"), "dflash")
        XCTAssertEqual(LocalModelDiscovery.drafterKind(fromModelType: "llama_eagle"), "eagle3")
        XCTAssertNil(LocalModelDiscovery.drafterKind(fromModelType: "qwen3_5"))
        XCTAssertNil(LocalModelDiscovery.drafterKind(fromModelType: nil))
        XCTAssertNil(LocalModelDiscovery.drafterKind(fromModelType: ""))
    }

    func testDrafterMetadataResolverUsesConfigInsteadOfRepositoryNames() throws {
        let resolver = MLXDrafterModelResolver(
            supportedDrafterKinds: [
                "qwen3_5_mtp": "mtp",
                "qwen3_dflash": "dflash",
                "dspark": "dflash",
                "eagle3": "eagle3",
            ]
        )
        let fixtures: [([String: Any], MLXDrafterMetadata)] = [
            (
                ["model_type": "qwen3_5_mtp"],
                MLXDrafterMetadata(loaderModelType: "qwen3_5_mtp", kind: "mtp")
            ),
            (
                [
                    "model_type": "qwen3",
                    "architectures": ["DFlashDraftModel"],
                    "dflash_config": [:],
                ],
                MLXDrafterMetadata(loaderModelType: "qwen3_dflash", kind: "dflash")
            ),
            (
                [
                    "model_type": "qwen3",
                    "architectures": ["DSparkDraftModel"],
                    "dflash_config": ["projector_type": "dspark"],
                    "markov_rank": 512,
                ],
                MLXDrafterMetadata(loaderModelType: "dspark", kind: "dflash")
            ),
            (
                ["architectures": ["Eagle3DraftModel"]],
                MLXDrafterMetadata(loaderModelType: "eagle3", kind: "eagle3")
            ),
        ]

        for (config, expected) in fixtures {
            let data = try JSONSerialization.data(withJSONObject: config)
            let decoded = try JSONDecoder().decode(DrafterModelConfiguration.self, from: data)
            XCTAssertEqual(resolver.metadata(for: decoded), expected)
        }

        let targetConfig = try JSONDecoder().decode(
            DrafterModelConfiguration.self,
            from: JSONSerialization.data(withJSONObject: [
                "model_type": "qwen3",
                "speculators_model_type": "eagle3",
                "num_nextn_predict_layers": 1,
            ])
        )
        XCTAssertNil(resolver.metadata(for: targetConfig))
    }

    func testScanClassifiesSupportedDrafterConfigFamilies() async throws {
        let fixtures: [(String, [String: Any], String)] = [
            ("org/mtp", ["model_type": "qwen3_5_mtp"], "mtp"),
            (
                "org/dflash",
                [
                    "model_type": "qwen3",
                    "architectures": ["DFlashDraftModel"],
                    "dflash_config": [:],
                ],
                "dflash"
            ),
            (
                "org/dspark",
                [
                    "model_type": "qwen3",
                    "architectures": ["DSparkDraftModel"],
                    "dflash_config": ["projector_type": "dspark"],
                    "markov_rank": 512,
                ],
                "dflash"
            ),
            (
                "org/eagle3",
                ["architectures": ["Eagle3DraftModel"]],
                "eagle3"
            ),
        ]
        for (repoID, config, _) in fixtures {
            try makeDrafterSnapshot(repoID: repoID, config: config)
        }

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        for (repoID, _, expectedKind) in fixtures {
            let model = try XCTUnwrap(models.first { $0.repoID == repoID })
            XCTAssertTrue(model.capabilities.contains(.drafter), repoID)
            XCTAssertEqual(model.drafterKind, expectedKind, repoID)
        }
    }

    func testDrafterExcludedFromLanguageModelPicker() {
        let drafter = makeModel(
            repoID: "mlx-community/Qwen3.5-4B-MTP-4bit",
            capabilities: [.text, .drafter]
        )
        let chatModel = makeModel(
            repoID: "mlx-community/Qwen3.5-4B-MLX-4bit",
            capabilities: [.text]
        )
        XCTAssertFalse(drafter.isEligibleForLanguageModelPicker)
        XCTAssertTrue(chatModel.isEligibleForLanguageModelPicker)
    }

    func testModelsSortByDisplayedTitleInsteadOfRepositoryOwner() async throws {
        for repoID in [
            "alpha/Zeta-2B",
            "zeta/Alpha-10B",
            "middle/Alpha-2B",
        ] {
            try makeTextModelSnapshot(
                repoID: repoID,
                modelType: "qwen3",
                architectures: ["Qwen3ForCausalLM"],
                sentenceTransformer: false
            )
        }

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)

        XCTAssertEqual(
            models.map(\.repoID),
            ["middle/Alpha-2B", "zeta/Alpha-10B", "alpha/Zeta-2B"]
        )
    }

    func testDrafterCompatibilityMatchesTargetNameAndHiddenSize() {
        let target = makeModel(
            repoID: "mlx-community/Qwen3.8-27B-4bit",
            capabilities: [.text],
            hiddenSize: 5_120
        )
        let matchingDFlash = makeModel(
            repoID: "z-lab/Qwen3.8-27B-DFlash2",
            capabilities: [.text, .drafter],
            drafterKind: "dflash",
            hiddenSize: 5_120
        )
        let olderMTP = makeModel(
            repoID: "mlx-community/Qwen3.6-27B-MTP-4bit",
            capabilities: [.text, .drafter],
            drafterKind: "mtp",
            hiddenSize: 5_120
        )
        let wrongHiddenSize = makeModel(
            repoID: "other/Qwen3.8-27B-EAGLE3",
            capabilities: [.text, .drafter],
            drafterKind: "eagle3",
            hiddenSize: 4_096
        )

        XCTAssertTrue(DrafterModelCompatibility.isCompatible(matchingDFlash, with: target))
        XCTAssertFalse(DrafterModelCompatibility.isCompatible(olderMTP, with: target))
        XCTAssertFalse(DrafterModelCompatibility.isCompatible(wrongHiddenSize, with: target))

        let abliterated = makeModel(
            repoID: "ailexleon/Huihui-Qwen3.8-27B-abliterated-mlx-8Bit",
            capabilities: [.text],
            hiddenSize: 5_120
        )
        XCTAssertTrue(DrafterModelCompatibility.isCompatible(matchingDFlash, with: abliterated))
        XCTAssertEqual(DrafterModelCompatibility.discoveryQuery(for: abliterated.repoID), "Qwen3.8-27B")
        XCTAssertEqual(
            DrafterModelCompatibility.discoveryQuery(for: "someone/Qwen4-35B-A3B-Uncensored-4bit"),
            "Qwen4-35B-A3B"
        )
    }

    func testDrafterDiscoveryQueryRemovesConversionAndDrafterSuffixes() {
        XCTAssertEqual(
            DrafterModelCompatibility.discoveryQuery(
                for: "mlx-community/Qwen3.8-27B-MLX-4bit"
            ),
            "Qwen3.8-27B"
        )
        XCTAssertEqual(
            DrafterModelCompatibility.discoveryQuery(
                for: "google/gemma-4-26B-A4B-it-assistant"
            ),
            "gemma-4-26B-A4B-it"
        )
    }

    func testRerankerIsClassifiedAndExcludedFromLanguageModelPicker() async throws {
        try makeTextModelSnapshot(
            repoID: "mlx-community/Qwen3-Reranker-0.6B-mxfp8",
            modelType: "qwen3",
            architectures: ["Qwen3ForCausalLM"],
            sentenceTransformer: false
        )

        let models = try await LocalModelDiscovery.scan(searchPaths: searchPaths)
        let reranker = try XCTUnwrap(models.first)
        XCTAssertTrue(reranker.capabilities.contains(.reranking))
        XCTAssertFalse(reranker.isEligibleForLanguageModelPicker)
    }

    private func write(_ string: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(string.utf8).write(to: url)
    }

    private func makeDrafterSnapshot(
        repoID: String,
        config: [String: Any]
    ) throws {
        let snapshot = snapshotURL(repoID: repoID)
        let repository =
            snapshot
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        try write(snapshot.lastPathComponent, to: repository.appendingPathComponent("refs/main"))
        try writeJSON(config, to: snapshot.appendingPathComponent("config.json"))
        try write("weights", to: snapshot.appendingPathComponent("model.safetensors"))
    }

    func testLanguagePickerPlacesRunningModelFirstWithoutReorderingOthers() {
        let first = makeModel(repoID: "test/first", capabilities: [.text])
        let second = makeModel(repoID: "test/second", capabilities: [.text])
        let audio = makeModel(repoID: "test/audio", capabilities: [.textToSpeech])
        let installed = [first, audio, second]
        XCTAssertEqual(LocalModel.languagePickerModels(installed, activeID: second.repoID).map(\.repoID),
                       [second.repoID, first.repoID])
        XCTAssertEqual(LocalModel.languagePickerModels(installed, activeID: nil).map(\.repoID),
                       [first.repoID, second.repoID])
    }

    func testAnExpertOffloadFolderIsNotJudgedTooLargeByItsFileSize() throws {
        let folder = temporaryCache.appendingPathComponent("DeepSeek-offload", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func model() -> LocalModel {
            LocalModel(repoID: folder.path, snapshotURL: folder, modifiedAt: nil, sizeBytes: 410_000_000_000,
                       parameterCount: nil, quantizationBits: 4, quantizationGroupSize: 32, contextSize: nil,
                       provider: nil, capabilities: [.text], drafterKind: nil, hiddenSize: nil)
        }
        let memory: UInt64 = 128 * 1024 * 1024 * 1024
        XCTAssertEqual(model().memoryEstimate(totalMemoryBytes: memory)?.isUsable, false)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("offload_index.json"))
        XCTAssertNil(model().memoryEstimate(totalMemoryBytes: memory))
    }

    @MainActor
    func testPreferredHostPublishesOnlyItsModelsAndRestoresDiskModels() {
        defer { LocalModelLibrary.setPeerModels([]) }
        let local = makeModel(repoID: "test/local", capabilities: [.text])
        let remote = LocalModel.peer(repoID: "test/remote", capabilities: [.text, .vision])
        LocalModelLibrary.setPeerModels([remote], exclusive: true)
        XCTAssertEqual(LocalModelLibrary.includingPeers([local]).map(\.repoID), ["test/remote"])
        LocalModelLibrary.setPeerModels([], exclusive: true)
        XCTAssertTrue(LocalModelLibrary.includingPeers([local]).isEmpty)
        LocalModelLibrary.setPeerModels([])
        XCTAssertEqual(LocalModelLibrary.includingPeers([local]), [local])
    }

    @MainActor
    func testOfflineChatKeepsInstalledSelectionAndIgnoresRemoteOrSpecialistModels() {
        let local = makeModel(repoID: "test/chat", capabilities: [.text])
        let other = makeModel(repoID: "test/other", capabilities: [.text])
        let models = [
            LocalModel.peer(repoID: "test/remote", capabilities: [.text]),
            makeModel(repoID: "test/embedding", capabilities: [.text, .embeddings]),
            other, local
        ]
        XCTAssertEqual(AmsiNetwork.offlineModel(models, selected: local.repoID, choice: other.repoID), local)
        XCTAssertEqual(AmsiNetwork.offlineModel(models, selected: "test/remote", choice: other.repoID), other)
        XCTAssertEqual(AmsiNetwork.offlineModel(models, selected: "test/remote", choice: ""), local)
        XCTAssertNil(AmsiNetwork.offlineModel(Array(models.prefix(2)), selected: "test/remote", choice: ""))
    }

    private func makeModel(
        repoID: String,
        capabilities: Set<LocalModelCapability>,
        drafterKind: String? = nil,
        hiddenSize: Int? = nil
    ) -> LocalModel {
        LocalModel(
            repoID: repoID,
            snapshotURL: nil,
            modifiedAt: nil,
            sizeBytes: nil,
            parameterCount: nil,
            quantizationBits: nil,
            quantizationGroupSize: nil,
            contextSize: nil,
            provider: nil,
            capabilities: capabilities,
            drafterKind: drafterKind,
            hiddenSize: hiddenSize
        )
    }
}
