import Foundation
import NativServerKit
import XCTest

final class ModelRecommendationTests: XCTestCase {
    private typealias Ranking = ModelRecommendationRanking
    private let gb: Int64 = 1_000_000_000
    private let mac128: UInt64 = 128 << 30
    private let mac16: UInt64 = 16 << 30

    func testNamesFromBothArenaFormatsShareOneKey() {
        XCTAssertEqual(Ranking.key("Gemma 4 31B"), "gemma-4-31b")
        XCTAssertEqual(Ranking.key("gemma-4-31b"), "gemma-4-31b")
        XCTAssertEqual(Ranking.key("Kimi K3 (Max)"), "kimi-k3")
        XCTAssertEqual(Ranking.key("DeepSeek-V4.1-Flash (High, 20260813)"), "deepseek-v41-flash")
        XCTAssertEqual(Ranking.key("FLUX.2 [klein] 4B"), "flux2-klein-4b")
        XCTAssertEqual(Ranking.key("Ideogram 4.0 (Quality)"), "ideogram-4")
        XCTAssertEqual(Ranking.key("some-model-20260101"), "some-model")
        XCTAssertEqual(Ranking.key("Some Model Preview"), "some-model")
    }

    func testRepositoriesMatchWholeTokensNearTheStart() {
        XCTAssertTrue(Ranking.matches("gemma-4-31b", repoID: "huihui-ai/Huihui-gemma-4-31b-it-abliterated"))
        XCTAssertTrue(Ranking.matches("gemma-4-31b", repoID: "mlx-community/gemma-4-31b-it-abliterated-4bit"))
        XCTAssertTrue(Ranking.matches("qwen35-122b-a10b", repoID: "x/Qwen3.5-122B-A10B-abliterated-mxfp4"))
        XCTAssertFalse(Ranking.matches("glm-5", repoID: "x/GLM-5.1-abliterated-4bit"))
        XCTAssertFalse(Ranking.matches("qwen35-9b", repoID: "x/DeepSeek-V4-Pro-Qwen3.5-9B-UNCENSORED"))
        XCTAssertTrue(Ranking.matches("gemma-4-31b", repoID: "x/gemma-4-31b-it-abliterated-v2-4-bit-mlx"))
        // A longer name is another model: a Flash or Mini variant, or a distill into another base.
        XCTAssertFalse(Ranking.matches("glm-53", repoID: "x/GLM-5.3-Flash-Abliterated-MLX-4bit"))
        XCTAssertTrue(Ranking.matches("glm-53-flash", repoID: "x/GLM-5.3-Flash-Abliterated-MLX-4bit"))
        XCTAssertFalse(Ranking.matches("deepseek-v4-pro", repoID: "x/DeepSeek-V4-Pro-Qwen3.5-9B-UNCENSORED-MLX-4bit"))
        XCTAssertFalse(Ranking.matches("inkling", repoID: "x/Inkling-2-Mini-Uncensored-4bit"))
        // Spelling differences between the leaderboard and the build.
        XCTAssertTrue(Ranking.matches(Ranking.key("Maya 1"), repoID: "mlx-community/maya1-4bit"))
        XCTAssertTrue(Ranking.matches("voxtral-small-24b-2507", repoID: "efficient-speech/Voxtral-Small-24B-2507-MLX-INT4"))
        XCTAssertFalse(Ranking.matches("glm-5", repoID: "x/GLM-51-abliterated-4bit"))
    }

    func testOnlyUncensoredBuildsWithFourBitsOrMoreCount() {
        XCTAssertEqual(Ranking.quantizationBits("x/m-abliterated-4bit"), 4)
        XCTAssertEqual(Ranking.quantizationBits("x/m-8bit"), 8)
        XCTAssertEqual(Ranking.quantizationBits("x/m-mxfp4"), 4)
        XCTAssertNil(Ranking.quantizationBits("x/m-bf16"))
        XCTAssertNil(Ranking.quantizationBits("x/m-3bit"))
        XCTAssertEqual(Ranking.quantizationBits("x/Voxtral-Small-24B-2507-MLX-INT4"), 4)
        XCTAssertEqual(Ranking.quantizationBits("x/m-int8"), 8)
        XCTAssertEqual(Ranking.precisionBits("x/m-bf16"), 16)
        XCTAssertNil(Ranking.precisionBits("x/m-3bit"))
        XCTAssertTrue(Ranking.isUncensored("x/Model-Heretic-4bit"))
        XCTAssertTrue(Ranking.isUncensored("x/model-abliterated"))
        XCTAssertFalse(Ranking.isUncensored("x/Model-4bit"))
    }

    func testBoardsOnDifferentScalesCombineFairly() {
        let coding = [row("A", 1500), row("B", 1400), row("C", 1300)]
        let webdev = [row("B", 1700), row("C", 1600)]
        // A: 1.0 (coding only); B: (0.5 + 1.0) / 2; C: 0.
        XCTAssertEqual(Ranking.ranking([coding, webdev]).map(\.key), ["a", "b", "c"])
    }

    func testArenaPagesDecodeAndTheFilterIsEncoded() throws {
        let page = Data("""
        {"features":[],"rows":[{"row_idx":0,"row":{"model_name":"Gemma 4 31B","rating":1502.4,"rank":83,\
        "leaderboard_publish_date":"2026-11-22","license":"Gemma"},"truncated_cells":[]}],"num_rows_total":1}
        """.utf8)
        XCTAssertEqual(try ArenaLeaderboard.decode(page), [ArenaRow(name: "Gemma 4 31B", rating: 1502.4, publishDate: "2026-11-22")])

        let url = ArenaLeaderboard.url(ArenaBoard("text_style_control", "coding"), offset: 100)
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "where" }?.value, "\"category\"='coding' AND \"license\"!='Proprietary'")
        XCTAssertEqual(items.first { $0.name == "offset" }?.value, "100")
        XCTAssertTrue(url.absoluteString.contains("%3D'coding'"), "an unencoded = would split the filter")
    }

    func testLanguagePicksAreUncensoredLargeThenSmall() async throws {
        let snapshot = try await ModelRecommendations.compute(languageFixture(), totalMemoryBytes: mac128)
        let coding = snapshot.picks.filter { $0.category == .coding }
        // Large is the most precise build of the best model that fits; small is a lighter, different model.
        XCTAssertEqual(coding.map(\.repoID), ["u/gemma-4-31b-it-abliterated-8bit", "u/Qwen3.8-27B-abliterated-4bit"])
        XCTAssertEqual(coding.map(\.size), [.large, .small])
        XCTAssertTrue(coding.allSatisfy(\.isUncensored))
        XCTAssertFalse(snapshot.picks.contains { $0.repoID == "mlx-community/Stock-9B-4bit" })
        XCTAssertEqual(snapshot.arenaDate, "2026-11-22")
    }

    func testASmallMacGetsOnlyWhatFits() async throws {
        let snapshot = try await ModelRecommendations.compute(languageFixture(), totalMemoryBytes: mac16)
        let coding = snapshot.picks.filter { $0.category == .coding }
        XCTAssertEqual(coding.map(\.repoID), ["u/Tiny-4B-heretic-4bit"])
        XCTAssertEqual(coding.map(\.size), [.large])
    }

    func testGatedOrUnsupportedBuildsAreSkipped() async throws {
        var data = languageData()
        data["u/gemma-4-31b-it-abliterated-8bit"] = hubJSON("u/gemma-4-31b-it-abliterated-8bit", gated: true)
        data["u/Qwen3.8-27B-abliterated-4bit"] = hubJSON("u/Qwen3.8-27B-abliterated-4bit", modelType: "not_a_known_architecture")
        let snapshot = try await ModelRecommendations.compute(languageFixture(data: data), totalMemoryBytes: mac128)
        let coding = snapshot.picks.filter { $0.category == .coding }
        XCTAssertEqual(coding.map(\.repoID), ["u/gemma-4-31b-it-abliterated-4bit", "u/Tiny-4B-heretic-4bit"])
    }

    func testChatPicksMustSeeImagesAndCallTools() async throws {
        var data = languageData()
        // Text only (no vision), and a vision build whose chat template cannot call tools: neither is offered.
        data["u/gemma-4-31b-it-abliterated-8bit"] = hubJSON("u/gemma-4-31b-it-abliterated-8bit", pipeline: "text-generation")
        data["u/gemma-4-31b-it-abliterated-4bit"] = hubJSON("u/gemma-4-31b-it-abliterated-4bit", toolTemplate: false)
        let snapshot = try await ModelRecommendations.compute(languageFixture(data: data), totalMemoryBytes: mac128)
        let picks = snapshot.picks.filter(\.category.isLanguage).map(\.repoID)
        XCTAssertFalse(picks.contains("u/gemma-4-31b-it-abliterated-8bit"))
        XCTAssertFalse(picks.contains("u/gemma-4-31b-it-abliterated-4bit"))
        XCTAssertFalse(picks.isEmpty)
        let model = try JSONDecoder().decode(HuggingFaceModel.self, from: hubJSON("u/x"))
        XCTAssertTrue(model.capabilities.isSuperset(of: [.text, .vision, .tools]))
    }

    func testVisionNeedsAVisionBuild() async throws {
        let index = [listing("u/gemma-4-31b-it-abliterated-4bit"), listing("u/gemma-4-31b-it-heretic-4bit", downloads: 1)]
        let sources = fixture(
            boards: [ArenaBoard("vision_style_control", "overall"): [row("Gemma 4 31B", 1265)]],
            index: index,
            sizes: ["u/gemma-4-31b-it-abliterated-4bit": 18 * gb, "u/gemma-4-31b-it-heretic-4bit": 19 * gb],
            data: [
                "u/gemma-4-31b-it-abliterated-4bit": hubJSON("u/gemma-4-31b-it-abliterated-4bit"),
                "u/gemma-4-31b-it-heretic-4bit": hubJSON(
                    "u/gemma-4-31b-it-heretic-4bit", pipeline: "image-text-to-text", modelType: "gemma4"),
            ]
        )
        let snapshot = try await ModelRecommendations.compute(sources, totalMemoryBytes: mac128)
        XCTAssertEqual(snapshot.picks.filter { $0.category == .vision }.map(\.repoID), ["u/gemma-4-31b-it-heretic-4bit"])
    }

    func testImageModelsFallBackToTheOriginal() async throws {
        let original = "black-forest-labs/FLUX.2-klein-4B"
        let sources = fixture(
            boards: [ArenaBoard("text_to_image", "overall"): [row("FLUX.2 [klein] 4B", 1187)]],
            index: [],
            search: ["flux2-klein-4b": [
                listing(original, downloads: 1000, tags: ["diffusers", "safetensors"]),
                listing("someone/flux2-klein-4b-lora", downloads: 5000, tags: ["diffusers"]),
                // A ComfyUI file, a GGUF and a third party's copy are not what the image runtime loads.
                listing("Comfy-Org/FLUX.2-klein-4B", downloads: 9000, tags: ["comfyui"]),
                listing("someone/FLUX.2-klein-4B-gguf", downloads: 8000, tags: ["gguf"]),
                listing("mirror/FLUX.2-klein-4B", downloads: 7000, tags: ["diffusers", "base_model:finetune:black-forest-labs/FLUX.2-klein-4B"]),
            ]],
            sizes: [original: 8 * gb],
            data: [original: hubJSON(original, pipeline: "text-to-image", modelType: "flux2")]
        )
        let snapshot = try await ModelRecommendations.compute(sources, totalMemoryBytes: mac128)
        let picks = snapshot.picks.filter { $0.category == .imageGeneration }
        XCTAssertEqual(picks.map(\.repoID), [original])
        XCTAssertEqual(picks.map(\.isUncensored), [false])
    }

    @MainActor
    func testTheStoreKeepsSavedPicksWhenARefreshFailsOrComesBackEmpty() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("ModelRecommendations.json")
        let sources = languageFixture()
        let fresh = ModelRecommendationStore(url: url, totalMemoryBytes: mac128) { _ in sources }
        await fresh.refreshIfNeeded(token: nil)
        XCTAssertEqual(fresh.recommendations(for: .coding).count, 2)

        // A day later and offline: the saved picks stay.
        var old = try JSONDecoder().decode(ModelRecommendationSnapshot.self, from: Data(contentsOf: url))
        old = ModelRecommendationSnapshot(fetchedAt: .now.addingTimeInterval(-2 * 86_400), arenaDate: old.arenaDate,
                                          totalMemoryBytes: old.totalMemoryBytes, picks: old.picks, videoRatings: old.videoRatings)
        try JSONEncoder().encode(old).write(to: url)
        let offline = ModelRecommendationStore(url: url, totalMemoryBytes: mac128) { _ in
            ModelRecommendationSources(arenaRows: { _ in throw URLError(.notConnectedToInternet) }, hubListing: { _, _, _ in [] },
                                       modelData: { _ in nil }, downloadSize: { _ in nil })
        }
        await offline.refreshIfNeeded(token: nil)
        XCTAssertTrue(offline.lastRefreshFailed)
        XCTAssertEqual(offline.recommendations(for: .coding).map { $0.pick.repoID }, fresh.recommendations(for: .coding).map { $0.pick.repoID })

        let empty = ModelRecommendationStore(url: url, totalMemoryBytes: mac128) { _ in
            ModelRecommendationSources(arenaRows: { _ in [] }, hubListing: { _, _, _ in [] }, modelData: { _ in nil }, downloadSize: { _ in nil })
        }
        await empty.refreshIfNeeded(token: nil)
        XCTAssertFalse(empty.lastRefreshFailed)
        XCTAssertEqual(empty.recommendations(for: .coding).count, 2)
    }

    @MainActor
    func testVideoProfilesFollowTheirFamilyRankingAndFitThisMac() throws {
        func profile(_ id: String, _ provider: String, deployment: String = "local") throws -> GenerationProfile {
            try JSONDecoder().decode(GenerationProfile.self, from: Data(#"{"id":"\#(id)","modality":"video","provider":"\#(provider)","deployment":"\#(deployment)","model":"m","qualification":"unqualified","profile_revision":"r","display_name":"\#(id)","capabilities":{},"defaults":{}}"#.utf8))
        }
        let profiles = [
            try profile("ltx-2.5-distilled-local", "ltx25_mlx"), try profile("ltx-2.3-heretic-local", "ltx_mlx"),
            try profile("wan2.2-ti2v-5b-q8-local", "wan_mlx"), try profile("minimax-h3-local", "minimax_h3_mlx"),
            try profile("ltx-cloud", "ltx_cloud", deployment: "hosted"),
        ]
        let bytes: [String: Int64] = [
            "ltx-2.5-distilled-local": 54 * gb, "ltx-2.3-heretic-local": 72 * gb, "wan2.2-ti2v-5b-q8-local": 20 * gb,
        ]
        let ratings = ["minimax-h3": 1.0, "ltx-2-19b": 0.4, "wan-22-a14b": 0.2, "hunyuanvideo-15": 0.5]

        // MiniMax H3 ranks first but has no known size; on equal LTX scores the heretic build goes first.
        let big = GenerationWorkspaceModel.recommendedProfiles(profiles, modelBytes: bytes, ratings: ratings, totalMemoryBytes: mac128)
        XCTAssertEqual(big.large, "ltx-2.3-heretic-local")
        XCTAssertEqual(big.small, "wan2.2-ti2v-5b-q8-local")

        let mid = GenerationWorkspaceModel.recommendedProfiles(profiles, modelBytes: bytes, ratings: ratings, totalMemoryBytes: 64 << 30)
        XCTAssertEqual(mid.large, "wan2.2-ti2v-5b-q8-local")
        XCTAssertNil(mid.small)
    }

    // MARK: - Phase 2: speech, read aloud, Knowledge, music

    func testOpenASRConfigIsReadPerLanguage() throws {
        let config = Data(#"""
        {"components":[
         {"props":{"value":{"headers":["Rank","model","Average WER ⬇️","RTFx ⬆️️"],"data":[
           [1,"<a href=\"https://huggingface.co/openai/whisper-large-v3\">w</a>",8.2,100],
           [2,"<a href=\"https://elevenlabs.io/\">scribe</a>",3.0,50],
           [3,"<a href=\"https://huggingface.co/x/fast\">f</a>","6.0",3000]]}}},
         {"props":{"value":{"headers":["Rank","Model","Average WER ⬇️","RTFx ⬆️️","Earnings21"],"data":[
           [1,"<a href=\"https://huggingface.co/x/longform\">l</a>",1.0,10,1.0]]}}},
         {"props":{"value":{"headers":["Rank","Model","Average ER ⬇️","Coverage","🇩🇪 German","🇳🇱 Dutch"],"data":[
           [1,"<a href=\"https://huggingface.co/mistralai/Voxtral-Small-24B-2507\">v</a>",5.0,"8/8",4.0,4.04],
           [2,"<a href=\"https://huggingface.co/openai/whisper-large-v3\">w</a>",6.0,"8/8",5.0,4.43],
           [3,"<a href=\"https://azure.microsoft.com\">azure</a>",3.0,"8/8",2.0,2.9],
           [4,"<a href=\"https://huggingface.co/x/nodutch\">n</a>",7.0,"6/8",5.0,null]]}}}
        ]}
        """#.utf8)
        // English uses the main table (not the long-form one); closed services are skipped.
        let english = try OpenASRLeaderboard.rows(config, language: "en")
        XCTAssertEqual(english.rows.map(\.name), ["fast", "whisper-large-v3"])
        XCTAssertEqual(english.language, "en")
        // Dutch uses its own column and skips a model without a Dutch score.
        let dutch = try OpenASRLeaderboard.rows(config, language: "nl")
        XCTAssertEqual(dutch.rows.map(\.name), ["Voxtral-Small-24B-2507", "whisper-large-v3"])
        XCTAssertEqual(dutch.language, "nl")
        // A language without a column falls back to the multilingual average.
        let swedish = try OpenASRLeaderboard.rows(config, language: "sv")
        XCTAssertEqual(swedish.rows.map(\.name), ["Voxtral-Small-24B-2507", "whisper-large-v3", "nodutch"])
        XCTAssertNil(swedish.language)
    }

    func testTTSArenaUsesTheLanguagesEloWhenItHasOne() throws {
        let data = Data(#"""
        {"models":[
         {"name":"Chatterbox","url":"","elo":1489,"preliminary":false,"suspended":false,"languages":{"en":{"elo":1500,"preliminary":false},"de":null}},
         {"name":"Kokoro v1.0","url":"https://huggingface.co/hexgrad/Kokoro-82M","elo":1476,"languages":{"en":{"elo":1510,"preliminary":false}}},
         {"name":"Eleven v3","url":"https://elevenlabs.io/","elo":1558,"languages":{"en":{"elo":1600}}},
         {"name":"New","url":"","elo":1700,"preliminary":true},
         {"name":"Gone","url":"","elo":1650,"suspended":true}
        ],"languages":[],"totals":{},"thresholds":{}}
        """#.utf8)
        // Closed services stay in the ranking; they drop out later for lack of an MLX build.
        XCTAssertEqual(try TTSArenaLeaderboard.rows(data, language: "en").map(\.name), ["Eleven v3", "Kokoro-82M", "Chatterbox"])
        XCTAssertEqual(try TTSArenaLeaderboard.rows(data, language: "nl").map(\.name), ["Eleven v3", "Chatterbox", "Kokoro-82M"])
    }

    func testMTEBKeepsOpenModelsKnowledgeCanUse() throws {
        let data = Data(#"""
        {"rows":[
         {"model":{"name":"microsoft/harrier-oss-v1-0.6b","openWeights":true},"meanTask":0.69},
         {"model":{"name":"Qwen/Qwen3-Embedding-8B","openWeights":true},"meanTask":0.70},
         {"model":{"name":"tencent/KaLM-Embedding-Gemma3-12B-2511","openWeights":true},"meanTask":0.72},
         {"model":{"name":"openai/text-embedding-3-large","openWeights":false},"meanTask":0.6},
         {"model":{"name":"Qwen/Qwen3-Embedding-4B","openWeights":true},"meanTask":null}
        ]}
        """#.utf8)
        XCTAssertEqual(try MTEBLeaderboard.rows(data).map(\.name), ["Qwen3-Embedding-8B", "harrier-oss-v1-0.6b"])
    }

    func testMusicArenaFilesKeepOpenModels() {
        let tsv = "Rank\tModel\tArena Score\t95% CI\t# Votes\taccess\n1\tLyria 3 Pro\t1394\t±58\t241\tProprietary\n"
            + "2\tStable Audio 3 (Medium)\t1333\t±38\t444\tOpen weights\n10\tACE-Step 1.5 Turbo (1.7B)\t894\t±55\t176\tOpen weights\n"
        let rows = MusicArenaLeaderboard.rows(tsv, folder: "20260731")
        XCTAssertEqual(rows.map(\.name), ["Stable Audio 3 (Medium)", "ACE-Step 1.5 Turbo (1.7B)"])
        XCTAssertEqual(rows.first?.publishDate, "2026-07-31")
        XCTAssertEqual(ModelRecommendationRanking.key(rows[1].name), "ace-step-15-turbo")
    }

    func testSpeechPicksNeedProcessorFilesAndFitBesideTheChatModel() async throws {
        let processor = ["config.json", "preprocessor_config.json", "tokenizer.json"]
        let sources = helperSources(
            search: [
                "Voxtral-Small-24B-2507": [
                    listing("x/Voxtral-Small-24B-2507-bf16"), listing("x/Voxtral-Small-24B-2507-4bit"), listing("x/Voxtral-Small-24B-2507-3bit"),
                ],
                "whisper-large-v3": [listing("x/whisper-large-v3-4bit"), listing("x/whisper-large-v3-8bit")],
            ],
            sizes: [
                "x/Voxtral-Small-24B-2507-bf16": 48 * gb, "x/Voxtral-Small-24B-2507-4bit": 13 * gb,
                "x/whisper-large-v3-4bit": gb, "x/whisper-large-v3-8bit": 1_600_000_000,
            ],
            data: [
                "x/Voxtral-Small-24B-2507-bf16": hubJSON("x/Voxtral-Small-24B-2507-bf16", modelType: "voxtral", files: processor),
                "x/Voxtral-Small-24B-2507-4bit": hubJSON("x/Voxtral-Small-24B-2507-4bit", modelType: "voxtral", files: processor),
                // Whisper without its processor files cannot transcribe.
                "x/whisper-large-v3-4bit": hubJSON("x/whisper-large-v3-4bit", modelType: "whisper", files: ["config.json"]),
                "x/whisper-large-v3-8bit": hubJSON("x/whisper-large-v3-8bit", modelType: "whisper", files: processor),
            ],
            speech: { _ in ([ArenaRow(name: "whisper-large-v3", rating: -4.43, publishDate: nil),
                             ArenaRow(name: "Voxtral-Small-24B-2507", rating: -4.04, publishDate: nil)], "nl") }
        )
        let big = try await ModelRecommendations.compute(sources, totalMemoryBytes: mac128, language: "nl")
        let speech = big.picks.filter { $0.category == .speechToText }
        // 48 GB is over the helper share; the 3-bit build is never considered.
        XCTAssertEqual(speech.map(\.repoID), ["x/Voxtral-Small-24B-2507-4bit", "x/whisper-large-v3-8bit"])
        XCTAssertEqual(speech.map(\.language), ["nl", "nl"])

        let small = try await ModelRecommendations.compute(sources, totalMemoryBytes: mac16, language: "nl")
        XCTAssertEqual(small.picks.filter { $0.category == .speechToText }.map(\.repoID), ["x/whisper-large-v3-8bit"])
    }

    func testReadAloudSpeaksTheMacLanguageOrSaysWhichItSpeaks() async throws {
        func sources(chatterboxTags: [String]) -> ModelRecommendationSources {
            helperSources(
                search: [
                    "Chatterbox": [listing("mlx-community/chatterbox-fp16", tags: chatterboxTags)],
                    "Kokoro-82M": [listing("mlx-community/Kokoro-82M-bf16", tags: ["mlx", "en"])],
                ],
                sizes: ["mlx-community/chatterbox-fp16": 2 * gb, "mlx-community/Kokoro-82M-bf16": 400_000_000],
                data: [
                    "mlx-community/chatterbox-fp16": hubJSON("mlx-community/chatterbox-fp16", pipeline: "text-to-speech", modelType: "chatterbox"),
                    "mlx-community/Kokoro-82M-bf16": hubJSON("mlx-community/Kokoro-82M-bf16", pipeline: "text-to-speech", modelType: "kokoro"),
                ],
                voices: { _ in [ArenaRow(name: "Kokoro-82M", rating: 1476, publishDate: nil), ArenaRow(name: "Chatterbox", rating: 1489, publishDate: nil)] }
            )
        }
        let dutch = try await ModelRecommendations.compute(sources(chatterboxTags: ["mlx", "nl", "en"]), totalMemoryBytes: mac128, language: "nl")
        XCTAssertEqual(dutch.picks.filter { $0.category == .textToSpeech }.map(\.repoID), ["mlx-community/chatterbox-fp16"])
        XCTAssertEqual(dutch.picks.first { $0.category == .textToSpeech }?.language, "nl")

        // Nothing speaks Dutch: English voices are recommended and say so.
        let english = try await ModelRecommendations.compute(sources(chatterboxTags: ["mlx", "en"]), totalMemoryBytes: mac128, language: "nl")
        let picks = english.picks.filter { $0.category == .textToSpeech }
        XCTAssertEqual(picks.map(\.repoID), ["mlx-community/chatterbox-fp16", "mlx-community/Kokoro-82M-bf16"])
        XCTAssertEqual(picks.map(\.language), ["en", "en"])
    }

    func testKnowledgePicksMustBeFiledAsEmbeddings() async throws {
        func sources(harrierFiles: [String]) -> ModelRecommendationSources {
            helperSources(
                search: [
                    "harrier-oss-v1-0.6b": [listing("majentik/harrier-oss-v1-0.6b-MLX-8bit")],
                    "Qwen3-Embedding-0.6B": [listing("mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ")],
                ],
                sizes: ["majentik/harrier-oss-v1-0.6b-MLX-8bit": 700_000_000, "mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ": 350_000_000],
                data: [
                    "majentik/harrier-oss-v1-0.6b-MLX-8bit": hubJSON("majentik/harrier-oss-v1-0.6b-MLX-8bit", modelType: "qwen3", files: harrierFiles),
                    "mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ": hubJSON("mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ", modelType: "qwen3"),
                ],
                knowledge: { [ArenaRow(name: "harrier-oss-v1-0.6b", rating: 0.69, publishDate: nil),
                              ArenaRow(name: "Qwen3-Embedding-0.6B", rating: 0.64, publishDate: nil)] }
            )
        }
        // Without the sentence-transformers files the app would file harrier as a chat model.
        let without = try await ModelRecommendations.compute(sources(harrierFiles: ["config.json"]), totalMemoryBytes: mac128)
        XCTAssertEqual(without.picks.filter { $0.category == .embeddings }.map(\.repoID), ["mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ"])
        let with = try await ModelRecommendations.compute(sources(harrierFiles: ["config.json", "modules.json"]), totalMemoryBytes: mac128)
        XCTAssertEqual(with.picks.filter { $0.category == .embeddings }.map(\.repoID),
                       ["majentik/harrier-oss-v1-0.6b-MLX-8bit", "mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ"])
    }

    func testAFailingSourceKeepsItsPreviousPicks() async throws {
        let oldSpeech = ModelRecommendation(category: .speechToText, size: .large, repoID: "x/old-whisper", arenaName: "whisper",
                                            isUncensored: false, downloadSizeBytes: gb, hubData: hubJSON("x/old-whisper"), language: "nl")
        let previous = ModelRecommendationSnapshot(fetchedAt: .now.addingTimeInterval(-86_400 * 2), arenaDate: nil,
                                                   totalMemoryBytes: mac128, picks: [oldSpeech], videoRatings: [:], language: "nl")
        let sources = helperSources(
            search: ["Qwen3-Embedding-0.6B": [listing("mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ")]],
            sizes: ["mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ": 350_000_000],
            data: ["mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ": hubJSON("mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ", modelType: "qwen3")],
            speech: { _ in throw URLError(.timedOut) },
            knowledge: { [ArenaRow(name: "Qwen3-Embedding-0.6B", rating: 0.64, publishDate: nil)] }
        )
        let snapshot = try await ModelRecommendations.compute(sources, totalMemoryBytes: mac128, language: "nl", previous: previous)
        XCTAssertEqual(snapshot.picks.filter { $0.category == .speechToText }.map(\.repoID), ["x/old-whisper"])
        XCTAssertEqual(snapshot.picks.filter { $0.category == .embeddings }.map(\.repoID), ["mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ"])
        XCTAssertEqual(snapshot.complete, false)
    }

    @MainActor
    func testAPhaseOneCacheLoadsAndIsRefreshedOnce() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ModelRecommendations.json")
        let pick = ModelRecommendation(category: .coding, size: .large, repoID: "u/m-abliterated-4bit", arenaName: "M",
                                       isUncensored: true, downloadSizeBytes: gb, hubData: hubJSON("u/m-abliterated-4bit"))
        // Encoded without the phase 2 fields, as phase 1 wrote it.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ModelRecommendationSnapshot(
            fetchedAt: .now, arenaDate: "2026-11-22", totalMemoryBytes: mac128, picks: [pick], videoRatings: [:]
        ))) as! [String: Any]
        json["picks"] = (json["picks"] as! [[String: Any]]).map { $0.filter { $0.key != "language" } }
        try JSONSerialization.data(withJSONObject: json).write(to: url)

        let store = ModelRecommendationStore(url: url, totalMemoryBytes: mac128, language: "nl") { _ in
            ModelRecommendationSources(arenaRows: { _ in [] }, hubListing: { _, _, _ in [] }, modelData: { _ in nil }, downloadSize: { _ in nil })
        }
        XCTAssertEqual(store.recommendations(for: .coding).map(\.pick.repoID), ["u/m-abliterated-4bit"])
        XCTAssertTrue(store.needsRefresh, "a cache without a language was made before speech recommendations")
    }

    @MainActor
    func testMusicIsRecommendedPerUse() throws {
        let profiles = [
            try profile("acestep-v15-turbo-local", provider: "acestep", vocals: true),
            try profile("minimax-music3-mxfp8-local", provider: "minimax_mlx", vocals: true),
            try profile("acestep-v15-xl-turbo-local", provider: "acestep_mlx", vocals: true),
            try profile("stable-audio-3-small-local", provider: "stable_audio_mlx", vocals: false),
            try profile("stable-audio-3-medium-local", provider: "stable_audio_mlx", vocals: false),
        ]
        let bytes: [String: Int64] = [
            "acestep-v15-turbo-local": 6 * gb, "minimax-music3-mxfp8-local": 14 * gb, "acestep-v15-xl-turbo-local": 23 * gb,
            "stable-audio-3-small-local": 1_700_000_000, "stable-audio-3-medium-local": 5_200_000_000,
        ]
        let ratings = MusicRatings(date: "2026-07-31", vocal: ["ace-step-15-turbo": 1, "ace-step": 0],
                                   instrumental: ["stable-audio-3": 1, "ace-step-15-turbo": 0.3])
        let big = GenerationWorkspaceModel.recommendedMusicProfiles(profiles, modelBytes: bytes, ratings: ratings, totalMemoryBytes: mac128)
        XCTAssertEqual(big.songs, "acestep-v15-xl-turbo-local", "The XL build on MLX; MiniMax-Music3 is not on the board and upstream's ACE-Step runtime is not MLX")
        XCTAssertEqual(big.instrumental, "stable-audio-3-medium-local")
        let small = GenerationWorkspaceModel.recommendedMusicProfiles(profiles, modelBytes: bytes, ratings: ratings, totalMemoryBytes: mac16)
        XCTAssertNil(small.songs, "23 GB is over the large share of a 16 GB Mac")
        XCTAssertEqual(small.instrumental, "stable-audio-3-medium-local")
        // A singing model that is ranked is recommended for songs within the memory share.
        let ranked = ["stable-audio-3-medium-local": "stable-audio-3", "minimax-music3-mxfp8-local": "ace-step-15-turbo"]
        let singing = profiles.filter { $0.capabilities["vocals"]?.boolValue == true }
        XCTAssertEqual(GenerationWorkspaceModel.recommendedProfiles(singing, modelBytes: bytes, ratings: ratings.vocal, families: ranked, totalMemoryBytes: mac128).large,
                       "minimax-music3-mxfp8-local")
        XCTAssertNil(GenerationWorkspaceModel.recommendedProfiles(singing, modelBytes: bytes, ratings: ratings.vocal, families: ranked, totalMemoryBytes: mac16).large,
                     "14 GB is over the large share of a 16 GB Mac")
    }

    func testOnlyImagePicksSayOriginal() throws {
        func badge(_ category: ModelRecommendationCategory) throws -> String {
            let pick = ModelRecommendation(category: category, size: .large, repoID: "x/m", arenaName: "M", isUncensored: false,
                                           downloadSizeBytes: gb, hubData: hubJSON("x/m"))
            return RecommendedModel(pick: pick, model: try JSONDecoder().decode(HuggingFaceModel.self, from: hubJSON("x/m"))).badge
        }
        XCTAssertTrue(try badge(.imageGeneration).contains(String(localized: "Original")))
        XCTAssertFalse(try badge(.speechToText).contains(String(localized: "Original")))
        XCTAssertFalse(try badge(.embeddings).contains(String(localized: "Original")))
    }

    // MARK: - Fixtures

    private func languageFixture(data: [String: Data]? = nil) -> ModelRecommendationSources {
        fixture(
            boards: [ArenaBoard("text_style_control", "coding"): [
                row("Huge 400B", 1600), row("Gemma 4 31B", 1500), row("Qwen3.8-27B", 1490), row("Stock 9B", 1480), row("Tiny 4B", 1400),
            ]],
            index: [
                listing("u/Huge-400B-abliterated-4bit", downloads: 900),
                listing("u/gemma-4-31b-it-abliterated-8bit", downloads: 10),
                listing("u/gemma-4-31b-it-abliterated-4bit", downloads: 50),
                listing("u/Qwen3.8-27B-abliterated-4bit", downloads: 40),
                listing("mlx-community/Stock-9B-4bit", downloads: 999),
                listing("u/Tiny-4B-heretic-4bit", downloads: 5),
            ],
            sizes: [
                "u/Huge-400B-abliterated-4bit": 230 * gb, "u/gemma-4-31b-it-abliterated-8bit": 34 * gb,
                "u/gemma-4-31b-it-abliterated-4bit": 18 * gb, "u/Qwen3.8-27B-abliterated-4bit": 16 * gb,
                "mlx-community/Stock-9B-4bit": 5 * gb, "u/Tiny-4B-heretic-4bit": 3 * gb,
            ],
            data: data ?? languageData()
        )
    }

    private func languageData() -> [String: Data] {
        Dictionary(uniqueKeysWithValues: [
            "u/Huge-400B-abliterated-4bit", "u/gemma-4-31b-it-abliterated-8bit", "u/gemma-4-31b-it-abliterated-4bit",
            "u/Qwen3.8-27B-abliterated-4bit", "mlx-community/Stock-9B-4bit", "u/Tiny-4B-heretic-4bit",
        ].map { ($0, hubJSON($0)) })
    }

    private func fixture(
        boards: [ArenaBoard: [ArenaRow]],
        index: [HubListing],
        search: [String: [HubListing]] = [:],
        sizes: [String: Int64],
        data: [String: Data]
    ) -> ModelRecommendationSources {
        ModelRecommendationSources(
            arenaRows: { boards[$0] ?? [] },
            hubListing: { term, filters, _ in
                filters == ["mlx"] ? (term == "abliterated" ? index : []) : (search[term] ?? [])
            },
            modelData: { data[$0] },
            downloadSize: { sizes[$0] }
        )
    }

    private func row(_ name: String, _ rating: Double) -> ArenaRow {
        ArenaRow(name: name, rating: rating, publishDate: "2026-11-22")
    }

    private func listing(_ id: String, downloads: Int = 0, tags: [String] = ["mlx", "safetensors"]) -> HubListing {
        HubListing(id: id, downloads: downloads, tags: tags)
    }

    /// A model that sees and calls tools by default, as chat picks must; tests that need less say so.
    private func hubJSON(
        _ id: String, pipeline: String = "image-text-to-text", modelType: String = "llama", gated: Bool = false,
        files: [String] = [], toolTemplate: Bool = true
    ) -> Data {
        var config: [String: Any] = ["model_type": modelType]
        if toolTemplate { config["chat_template_jinja"] = "{% if tools %}<tool_call>{{ tools }}</tool_call>{% endif %}" }
        return try! JSONSerialization.data(withJSONObject: [
            "id": id, "pipeline_tag": pipeline, "tags": ["mlx", "safetensors"], "private": false, "gated": gated,
            "sha": "0123456789abcdef", "config": config, "siblings": files.map { ["rfilename": $0] },
        ] as [String: Any])
    }

    /// Sources for the helper categories only: Arena answers with nothing, the rest is given.
    private func helperSources(
        search: [String: [HubListing]],
        sizes: [String: Int64],
        data: [String: Data],
        speech: (@Sendable (String) async throws -> (rows: [ArenaRow], language: String?))? = nil,
        voices: (@Sendable (String) async throws -> [ArenaRow])? = nil,
        knowledge: (@Sendable () async throws -> [ArenaRow])? = nil
    ) -> ModelRecommendationSources {
        var sources = ModelRecommendationSources(
            arenaRows: { _ in [] },
            hubListing: { term, filters, _ in ["abliterated", "heretic", "uncensored"].contains(term) ? [] : (search[term] ?? []) },
            modelData: { data[$0] },
            downloadSize: { sizes[$0] }
        )
        if let speech { sources.speechToTextRows = speech }
        if let voices { sources.textToSpeechRows = voices }
        if let knowledge { sources.embeddingRows = knowledge }
        return sources
    }

    private func profile(_ id: String, provider: String, vocals: Bool) throws -> GenerationProfile {
        try JSONDecoder().decode(GenerationProfile.self, from: Data(#"{"id":"\#(id)","modality":"music","provider":"\#(provider)","deployment":"local","model":"m","qualification":"unqualified","profile_revision":"r","display_name":"\#(id)","capabilities":{"vocals":\#(vocals)},"defaults":{}}"#.utf8))
    }
}
