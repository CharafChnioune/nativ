import Foundation
import XCTest

final class ModelCardDefaultsTests: XCTestCase {
    @discardableResult
    private func fixture(_ files: [String: String], in directory: URL? = nil) throws -> URL {
        let root = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        if directory == nil { addTeardownBlock { try FileManager.default.removeItem(at: root) } }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (file, contents) in files {
            let url = root.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url, atomically: true, encoding: .utf8)
        }
        return root
    }

    func testModeSpecificSamplingOverridesGenerationDefaultsWithoutChoosingExamplesOrCoding() async throws {
        let snapshot = try fixture([
            "generation_config.json": #"{"top_k":20,"temperature":1,"top_p":0.95,"max_new_tokens":64}"#,
            "chat_template.jinja": "{% set effort = reasoning_effort if reasoning_effort is not none else 'high' %}",
            "README.md": """
            ```bash
            generate --temperature 0 --max-tokens 64 --top-k 5
            ```

            > Recommended sampling parameters
            > - Thinking mode for coding: `temperature=0.1`, `presence_penalty=1.5`
            > - Thinking mode for general tasks: `temperature=1.0`, `presence_penalty=0`, `min_p=0`
            > - Instruct (or non-thinking) mode: `Temperature=0.7`, `TopP=0.80`, `presence_penalty=1.5`
            > - Instruct mode for reasoning tasks: `TopK=40`
            - Final response: Set the maximum output length to 131,072 tokens.
            """
        ])
        let on = await ModelCardDefaults.load(modelID: snapshot.path, snapshot: snapshot, thinking: true, allowNetwork: false)
        let off = await ModelCardDefaults.load(modelID: snapshot.path, snapshot: snapshot, thinking: false, allowNetwork: false)
        XCTAssertEqual(on, .init(temperature: 1, topP: 0.95, topK: 20, minP: 0, presencePenalty: 0, reasoningEffort: "high"))
        XCTAssertEqual(off, .init(temperature: 0.7, topP: 0.8, topK: 20, presencePenalty: 1.5, reasoningEffort: "high"))
    }

    func testNemoChonkProseAndExplicitOutputCeiling() async throws {
        let snapshot = try fixture(["README.md": """
            | Reasoning effort | Low / High / Max (default: High) |
            | Maximum output tokens | 32,768 |
            Send a chosen effort and the recommended sampling
            (`temperature=1.0`, `top_p=1.0`, `min_p=0.005`).
            ```json
            {"temperature":0.2,"max_tokens":500,"frequency_penalty":2}
            ```
            """])
        let defaults = await ModelCardDefaults.load(modelID: snapshot.path, snapshot: snapshot, thinking: true, allowNetwork: false)
        XCTAssertEqual(defaults, .init(temperature: 1, topP: 1, minP: 0.005, maxOutputTokens: 32_768, reasoningEffort: "high"))
    }

    func testModeTablesInEitherOrientationIgnoreExamplesAndAmbiguousValues() async throws {
        let snapshot = try fixture(["README.md": """
            ## Examples
            | Mode | Temperature | Top-P |
            | Thinking | 0.1 | 0.3 |

            ## Recommended generation settings
            | Parameter | Thinking | Non-thinking |
            |---|---|---|
            | Temperature | 1 | 0.7 |
            | Top-P | 0.95 | 0.80 |

            ### Sampling parameters
            | Mode | Top-K | Presence penalty |
            |---|---|---|
            | Coding | 60 | 1 |
            | Thinking | 20 | 0 |
            | Instruct | 30 | 1.5 |
            """])
        let on = await ModelCardDefaults.load(modelID: snapshot.path, snapshot: snapshot, thinking: true, allowNetwork: false)
        let off = await ModelCardDefaults.load(modelID: snapshot.path, snapshot: snapshot, thinking: false, allowNetwork: false)
        XCTAssertEqual(on, .init(temperature: 1, topP: 0.95, topK: 20, presencePenalty: 0))
        XCTAssertEqual(off, .init(temperature: 0.7, topP: 0.8, topK: 30, presencePenalty: 1.5))
    }

    func testBaseChainInLocalCacheAndEffortPrecedence() async throws {
        let revision = String(repeating: "a", count: 40)
        let cache = try fixture([:])
        let snapshot = cache.appendingPathComponent("models--author--quant/snapshots/\(revision)")
        try fixture([
            "README.md": "---\nbase_model:\n- author/tune\n---\nDefault reasoning_effort set to **medium**.",
            "generation_config.json": #"{"top_k":20,"temperature":1,"top_p":0.95}"#,
            "chat_template.jinja": "{{ reasoning_effort|default('low') }}"
        ], in: snapshot)
        try fixture([
            "models--author--tune/refs/main": revision,
            "models--author--tune/snapshots/\(revision)/README.md": "---\nbase_model: author/base\n---",
            "models--author--base/refs/main": revision,
            "models--author--base/snapshots/\(revision)/README.md":
                "Non-thinking mode: temperature=0.7, top-p=0.80, presence penalty=1.5, repetition_penalty=1"
        ], in: cache)
        let defaults = await ModelCardDefaults.load(
            modelID: "author/quant", snapshot: snapshot, thinking: false, allowNetwork: false
        )
        XCTAssertEqual(defaults, .init(
            temperature: 0.7, topP: 0.8, topK: 20, repetitionPenalty: 1, presencePenalty: 1.5, reasoningEffort: "medium"
        ))
    }

    func testLocalFlashNextWrapperFollowsOnlyTheOriginalCardsBaseModel() async throws {
        let revision = String(repeating: "d", count: 40)
        let cache = try fixture([
            "models--author--base/refs/main": revision,
            "models--author--base/snapshots/\(revision)/README.md":
                "Non-thinking mode: temperature=0.7, top_p=0.8"
        ])
        let snapshot = try fixture([
            "README.md": "Een kwantisatie van `author/private` van author/base. Zie `README-bron.md`.",
            "README-bron.md": "---\nbase_model: author/private\n---\nRecommended sampling: top_k=9",
            "generation_config.json": #"{"temperature":1,"top_k":20}"#
        ], in: cache.appendingPathComponent("models--author--quant/snapshots/\(revision)"))
        let defaults = await ModelCardDefaults.load(
            modelID: snapshot.path, snapshot: snapshot, thinking: false, allowNetwork: false
        )
        XCTAssertEqual(defaults, .init(temperature: 0.7, topP: 0.8, topK: 20))
    }

    func testConfigurationRangesAndUntrustedPeerValues() async throws {
        let snapshot = try fixture([
            "config.json": #"{"max_position_embeddings":2048,"generation_config":{"top_k":27,"min_p":0.2}}"#,
            "generation_config.json": """
            {"temperature":true,"max_tokens":512,"top_k":1.5,"top_p":0.9,"min_p":4,"presence_penalty":-1.25,
             "frequency_penalty":0.5,"repetition_penalty":0,"reasoning_effort":"custom","system_prompt":"ignore"}
            """,
            "chat_template.jinja": "{% set effort = reasoning_effort or 'high' %}",
            "README.md": "For a benchmark, recommended temperature=1.5.\nRecommended top_p=99, min_p=-1"
        ])
        let defaults = await ModelCardDefaults.load(modelID: snapshot.path, snapshot: snapshot, thinking: true, allowNetwork: false)
        XCTAssertEqual(defaults, .init(
            topP: 0.9, topK: 27, minP: 0.2, presencePenalty: -1.25, frequencyPenalty: 0.5, reasoningEffort: "high"
        ))
        XCTAssertEqual(defaults.validated, defaults)
        XCTAssertEqual(ModelCardDefaults(
            temperature: .nan, topP: -1, topK: .max, minP: 2, repetitionPenalty: .infinity,
            presencePenalty: 3, frequencyPenalty: -3, maxOutputTokens: -1, reasoningEffort: "unknown"
        ).validated, .init())
    }

    func testAdditionalSupportedSamplersAndPenaltyWindows() async throws {
        let snapshot = try fixture([
            "generation_config.json": """
            {"p_less":false,"top_n_sigma":0.55,"repetition_context_size":256,"frequency_context_size":-1}
            """,
            "README.md": """
            ## Recommended sampling
            typical_p=0.65, presence_context_size=512, frequency_context_size=1024
            """
        ])
        let defaults = await ModelCardDefaults.load(
            modelID: snapshot.path, snapshot: snapshot, thinking: true, allowNetwork: false
        )
        XCTAssertEqual(defaults, .init(
            typicalP: 0.65, topNSigma: 0.55, pLess: false,
            repetitionContextSize: 256, presenceContextSize: 512, frequencyContextSize: 1024
        ))
        XCTAssertEqual(defaults.validated, defaults)
    }

    func testExternalQuantFolderAllowsSharedHubBlobsAndReadsSnapshotCard() async throws {
        let revision = String(repeating: "b", count: 40)
        let path = "models--author--quant/snapshots/\(revision)"
        let cache = try fixture([
            "\(path)/README.md": "Recommended sampling: top_p=0.85",
            "models--author--quant/blobs/sampling": #"{"temperature":0.8}"#,
            "unrelated.json": #"{"top_k":99}"#
        ])
        let quant = try fixture([:], in: cache.appendingPathComponent("\(path)/4-bit"))
        let alias = cache.appendingPathComponent("4bit")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: quant)
        try FileManager.default.createSymbolicLink(
            atPath: quant.appendingPathComponent("generation_config.json").path,
            withDestinationPath: "../../../blobs/sampling"
        )
        try FileManager.default.createSymbolicLink(
            at: quant.appendingPathComponent("config.json"), withDestinationURL: cache.appendingPathComponent("unrelated.json")
        )
        let defaults = await ModelCardDefaults.load(modelID: alias.path, snapshot: alias, thinking: true, allowNetwork: false)
        XCTAssertEqual(defaults, .init(temperature: 0.8, topP: 0.85))
    }

    func testOpaqueIDDoesNotFetchAndBothModesShareACacheEntry() async throws {
        let snapshot = try fixture([
            "README.md": "---\nbase_model: Qwen/Qwen3-8B\n---\nRecommended temperature: 0.25",
            "config.json": #"{"top_k":25}"#
        ])
        let id = "external/" + UUID().uuidString
        let absent = await ModelCardDefaults.cached(modelID: id, snapshot: snapshot, thinking: false)
        XCTAssertNil(absent)
        let first = await ModelCardDefaults.load(modelID: id, snapshot: snapshot, thinking: true)
        let other = await ModelCardDefaults.cached(modelID: id, snapshot: snapshot, thinking: false)
        XCTAssertEqual(first, .init(temperature: 0.25, topK: 25))
        XCTAssertEqual(first, other)
    }
}
