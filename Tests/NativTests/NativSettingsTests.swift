import Darwin
import Network
import Security
import XCTest

@testable import NativServerKit

final class AmsiPairLaunchTests: XCTestCase {
    let peer = "nAbcd123CNTRL"
    let ip = "100.72.5.19"

    func testPairingRequiresOneExplicitDeviceAndTailnetAddress() throws {
        XCTAssertNil(try AmsiPairLaunch.parse(["--amsi-verify-update"]))
        let args = ["--amsi-pair", peer, ip]
        XCTAssertEqual(try AmsiPairLaunch.parse(args), AmsiPairLaunch(id: peer, ip: ip))
        XCTAssertEqual(try AmsiPairLaunch.parse(["-psn_0_123"] + args), try AmsiPairLaunch.parse(args))
        let update = ["--amsi-verify-update", String(repeating: "a", count: 40)]
        XCTAssertEqual(try AmsiPairLaunch.parse(update + args), try AmsiPairLaunch.parse(args))
        XCTAssertThrowsError(try AmsiPairLaunch.parse(["--amsi-verify-update", "invalid"] + args))
        for bad in [Array(args.dropLast()), args + args, ["--other"] + args,
                    ["--amsi-pair", "bad\nid", ip], ["--amsi-pair", peer, "https://100.72.5.19"],
                    ["--amsi-pair", peer, "127.0.0.1"], ["--amsi-pair", peer, "192.168.1.1"],
                    ["--amsi-pair", peer, "::1"], ["--amsi-pair", peer, "100.72.5.19%en0"]] {
            XCTAssertThrowsError(try AmsiPairLaunch.parse(bad), bad.description)
        }
    }

    func testDeviceAndAddressMustBeUnambiguousAndOnline() throws {
        let launch = AmsiPairLaunch(id: peer, ip: ip)
        func device(_ id: String, _ address: String, online: Bool = true) -> AmsiDevice {
            AmsiDevice(id: id, name: "Mac", online: online, ips: [address], catalog: nil)
        }
        let match = device(peer, ip)
        XCTAssertEqual(try launch.onlineDevice(in: [match]), match)
        XCTAssertNil(try launch.onlineDevice(in: []))
        XCTAssertNil(try launch.onlineDevice(in: [device(peer, ip, online: false)]))
        for collision in [[device("other", ip)], [device(peer, "100.71.2.3")], [match, device("other", ip)], [match, match]] {
            XCTAssertThrowsError(try launch.onlineDevice(in: collision))
        }
        let v6 = try XCTUnwrap(AmsiPairLaunch.parse(["--amsi-pair", peer, "fd7a:115c:a1e0::3"]))
        XCTAssertNotNil(try v6.onlineDevice(in: [device(peer, "fd7a:115c:a1e0:0:0:0:0:3")]))
    }

    func testConnectedRequiresTheTargetsCatalogAndLocalListener() throws {
        let launch = AmsiPairLaunch(id: peer, ip: ip)
        let memory = AmsiMemory(physicalBytes: nil, availableBytes: nil, budgetBytes: nil,
                                reservedBytes: nil, capacityBytes: nil, activeCount: nil, idleSeconds: nil, pressure: "normal")
        let catalog = AmsiCatalog(models: [], memory: memory, media: [], version: "fixture")
        let waiting = AmsiDevice(id: peer, name: "Mac", online: true, ips: [ip], catalog: nil)
        let ready = AmsiDevice(id: peer, name: "Mac", online: true, ips: [ip], catalog: catalog)
        XCTAssertFalse(try launch.connected(in: [waiting], listening: true))
        XCTAssertFalse(try launch.connected(in: [ready], listening: false))
        XCTAssertTrue(try launch.connected(in: [ready], listening: true))
    }

    func testEnablingOnePeerPreservesPreviouslyDisabledPairs() throws {
        let launch = AmsiPairLaunch(id: peer, ip: ip)
        XCTAssertNoThrow(try launch.checkSharing(enabled: false, pairedIDs: [peer]))
        XCTAssertNoThrow(try launch.checkSharing(enabled: true, pairedIDs: [peer, "other"]))
        XCTAssertThrowsError(try launch.checkSharing(enabled: false, pairedIDs: ["other"]))
    }

    func testRenewalOnlyAcceptsTheSoleEnabledPreviouslyPairedMac() throws {
        let args = ["--amsi-renew-pair", peer, ip]
        let renewal = try XCTUnwrap(AmsiPairLaunch.parse(args))
        XCTAssertTrue(renewal.renew)
        XCTAssertNoThrow(try renewal.checkSharing(enabled: true, pairedIDs: [peer]))
        XCTAssertThrowsError(try renewal.checkSharing(enabled: false, pairedIDs: [peer]))
        XCTAssertThrowsError(try renewal.checkSharing(enabled: true, pairedIDs: []))
        XCTAssertThrowsError(try renewal.checkSharing(enabled: true, pairedIDs: ["different"]))
        XCTAssertThrowsError(try renewal.checkSharing(enabled: true, pairedIDs: [peer, "different"]))
        XCTAssertThrowsError(try AmsiPairLaunch.parse(["--amsi-pair", peer, ip] + args))
        XCTAssertThrowsError(try AmsiPairLaunch.parse(["--amsi-renew-pair", peer, "127.0.0.1"]))
        let update = ["--amsi-verify-update", String(repeating: "a", count: 40)]
        XCTAssertEqual(try AmsiPairLaunch.parse(update + args), renewal)
    }

    func testPairConfigurationSendsOnlyStableDeviceIDsForAuthentication() throws {
        let config = AmsiNetwork.Configuration(
            enabled: true, sequence: 4, target: peer, paired: [peer: "Air", "n2": "Mini"]
        )
        let data = try JSONEncoder().encode(config)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["enabled", "sequence", "target", "paired", "grants", "models"])
        XCTAssertEqual(object["paired"] as? [String], ["n2", peer])
        XCTAssertEqual(object["target"] as? String, peer)
        XCTAssertEqual(object["sequence"] as? Int, 4)
    }

    func testDisabledSharingAndDiscoveryNeverAuthorizeSavedPeers() {
        let config = AmsiNetwork.Configuration(
            enabled: false, sequence: 5, target: peer, paired: [peer: "Air"],
            grants: ["repo/model": "revision"], models: [.init(id: "org/model", path: "local", bytes: 42, capabilities: [])]
        )
        XCTAssertFalse(config.enabled)
        XCTAssertEqual(config.target, "auto")
        XCTAssertTrue(config.paired.isEmpty)
        XCTAssertTrue(config.models.isEmpty)
        XCTAssertTrue(config.grants.isEmpty)
        let probe = AmsiNetwork.Configuration(enabled: true, sequence: 6)
        XCTAssertTrue(probe.enabled)
        XCTAssertTrue(probe.paired.isEmpty)
        XCTAssertTrue(probe.models.isEmpty)
    }
}

final class ServerAPIKeychainCacheTests: XCTestCase {
    func testMissingItemCanBeReadAgainOnlyOnExplicitRetry() throws {
        let cache = ServerAPIKeychain.ReadCache()
        let key = ServerAPIKeychain(service: "pairing", account: "air")
        XCTAssertNil(try cache.load(key) { nil })
        XCTAssertNil(try cache.load(key) { "unrequested" })
        cache.clearFailure(for: key, includingMissing: true)
        XCTAssertEqual(try cache.load(key) { "available" }, "available")
        cache.clearFailure(for: key, includingMissing: true)
        XCTAssertEqual(try cache.load(key) { "unexpected" }, "available")
    }

    func testRetryClearsOnlyTheSelectedServiceAndAccountFailure() throws {
        let cache = ServerAPIKeychain.ReadCache()
        let selected = ServerAPIKeychain(service: "pairing", account: "air")
        let otherPeer = ServerAPIKeychain(service: "pairing", account: "mini")
        let otherService = ServerAPIKeychain(service: "other", account: "air")
        for key in [selected, otherPeer, otherService] {
            XCTAssertThrowsError(try cache.load(key) { throw ServerAPICredentialPersistenceError.keychain(errSecAuthFailed) })
        }
        XCTAssertThrowsError(try cache.load(selected) { "unexpected automatic retry" })
        cache.clearFailure(for: selected)
        XCTAssertEqual(try cache.load(selected) { "allowed" }, "allowed")
        for key in [otherPeer, otherService] {
            XCTAssertThrowsError(try cache.load(key) { "unexpected retry" })
        }
    }

    func testSaveOrDeletionWhileWaitingForConsentWinsAndSurvivesRetry() throws {
        let key = ServerAPIKeychain(service: "pairing", account: "air")
        for replacement: String? in ["updated", nil] {
            let cache = ServerAPIKeychain.ReadCache()
            let loaded = try cache.load(key) {
                cache.store(replacement, for: key)
                return "stale"
            }
            XCTAssertEqual(loaded, replacement)
            cache.clearFailure(for: key)
            XCTAssertEqual(try cache.load(key) { "unexpected retry" }, replacement)
        }
    }
}

final class NativSettingsTests: XCTestCase {
    func testResetModelConfigurationKeepsFoldersSelectionsAndPersonalSettings() {
        var settings = NativSettings(modelSearchPath: "/Volumes/Models", additionalModelSearchPaths: ["/Users/shared/models"], languageModelID: "local/model", maxKVSize: 8192)
        settings.serverAPIKey = "existing-key"
        settings.disabledToolNames = ["terminal"]
        settings.personalization.profile.preferredName = "Alex"
        settings.temperature = 0.99
        settings.resetModelConfiguration()
        XCTAssertEqual(settings.modelSearchPath, "/Volumes/Models")
        XCTAssertEqual(settings.additionalModelSearchPaths, ["/Users/shared/models"])
        XCTAssertEqual(settings.languageModelID, "local/model")
        XCTAssertEqual(settings.serverAPIKey, "existing-key")
        XCTAssertEqual(settings.disabledToolNames, ["terminal"])
        XCTAssertEqual(settings.personalization.profile.preferredName, "Alex")
        XCTAssertEqual(settings.maxKVSize, NativSettings().maxKVSize)
        XCTAssertEqual(settings.temperature, NativSettings().temperature)
    }

    func testCachingAndCompactionDefaultsPreserveExplicitOptOuts() throws {
        for settings in [NativSettings(), try JSONDecoder().decode(NativSettings.self, from: Data("{}".utf8))] {
            XCTAssertTrue(settings.prefixCachingEnabled)
            XCTAssertTrue(settings.compactionEnabled)
            XCTAssertEqual(settings.launchEnvironment["APC_ENABLED"], "1")
            // A new chat reuses the system prompt of the one before only with a third checkpoint.
            XCTAssertEqual(settings.launchEnvironment["APC_CHECKPOINT_ENTRIES"], "3")
        }
        let optedOut = NativSettings(compactionEnabled: false, prefixCachingEnabled: false)
        let restored = try PropertyListDecoder().decode(NativSettings.self, from: PropertyListEncoder().encode(optedOut))
        XCTAssertFalse(restored.prefixCachingEnabled)
        XCTAssertFalse(restored.compactionEnabled)
    }

    func testLiveInferenceSettingsDoNotRequireRestart() {
        let original = NativSettings()
        let changed = NativSettings(
            maxTokens: 4096, maxKVSize: 32768, compactionEnabled: false,
            kvQuantizationEnabled: true, kvBits: 3.5, kvGroupSize: 128,
            quantizedKVStart: 64, turboQuantEnabled: true,
            speculativeDecodingEnabled: true, draftModelID: "org/draft", draftKind: "mtp",
            prefixCachingEnabled: false, prefixCacheBlocks: 4096, prefixCacheBlockSize: 32
        )
        XCTAssertTrue(original.hasSameLaunchConfiguration(as: changed))
        XCTAssertTrue(changed.hasSameLaunchConfiguration(as: original))
        XCTAssertEqual(changed.runtimeSettings["apc_enabled"], .bool(false))
        XCTAssertEqual(changed.runtimeSettings["apc_num_blocks"], .number(4096))
        XCTAssertEqual(changed.runtimeSettings["apc_block_size"], .number(32))
        XCTAssertEqual(changed.runtimeSettings["kv_bits"], .number(3.5))
        XCTAssertEqual(changed.runtimeSettings["kv_quant_scheme"], .string("turboquant"))
        XCTAssertEqual(changed.runtimeSettings["max_kv_size"], .number(32768))
        XCTAssertEqual(changed.runtimeSettings["draft_model"], .string("org/draft"))
        XCTAssertEqual(original.runtimeSettings["kv_bits"], .null)
        XCTAssertEqual(original.runtimeSettings["draft_model"], .null)
        XCTAssertEqual(original.runtimeSettings["max_kv_size"], .number(0))
        XCTAssertNil(original.runtimeSettings["max_tokens"])
        var blockSizeChanged = changed
        blockSizeChanged.draftBlockSize = 8
        XCTAssertFalse(original.hasSameLaunchConfiguration(as: blockSizeChanged))
    }

    func testFormattingPreferencesRoundTripIndependentlyAndInjectOnlySelectedPrompts() throws {
        for emoji in NativPersonalization.EmojiUsage.allCases {
            for markdown in NativPersonalization.MarkdownUsage.allCases {
                var settings = NativSettings()
                settings.personalization.profile.emojiUsage = emoji
                settings.personalization.profile.markdownUsage = markdown
                let decoded = try PropertyListDecoder().decode(
                    NativSettings.self, from: PropertyListEncoder().encode(settings)
                )
                XCTAssertEqual(decoded.personalization.profile.emojiUsage, emoji)
                XCTAssertEqual(decoded.personalization.profile.markdownUsage, markdown)
                var expected: [String] = []
                if emoji != .default { expected.append("Emoji usage:\n" + emoji.systemPrompt) }
                if markdown != .default { expected.append("Markdown usage:\n" + markdown.systemPrompt) }
                XCTAssertEqual(decoded.personalization.systemPrompt, expected.joined(separator: "\n\n"))
            }
        }
    }

    func testMissingOrUnknownFormattingPreferencesUseModelDefaults() throws {
        for fields in ["", ",\"emojiUsage\":\"unknown\",\"markdownUsage\":\"unknown\""] {
            let data = Data("{\"preferredName\":\"Alex\",\"conversationStyle\":\"friendly\"\(fields)}".utf8)
            let profile = try JSONDecoder().decode(NativPersonalization.Profile.self, from: data)
            XCTAssertEqual(profile.emojiUsage, .default)
            XCTAssertEqual(profile.markdownUsage, .default)
            XCTAssertEqual(profile.conversationStyle, .friendly)
            XCTAssertEqual(profile.preferredName, "Alex")
        }
    }

    func testPersonalInfoFieldsAreLimitedTo200CharactersIncludingUnicode() throws {
        let text = "First line\n" + String(repeating: "👩🏽‍💻", count: 210)
        let expected = String(text.prefix(200))
        let profile = NativPersonalization.Profile(
            preferredName: text, occupation: text, conversationStyle: .friendly, aboutYou: text
        )
        XCTAssertEqual(profile.preferredName, expected)
        XCTAssertEqual(profile.occupation, expected)
        XCTAssertEqual(profile.aboutYou, expected)
        XCTAssertEqual(profile.aboutYou.count, 200)
        XCTAssertTrue(profile.aboutYou.contains("\n"))

        let data = try JSONSerialization.data(withJSONObject: [
            "preferredName": text, "occupation": text, "aboutYou": text,
            "conversationStyle": "friendly",
        ])
        var decoded = try JSONDecoder().decode(NativPersonalization.Profile.self, from: data)
        XCTAssertEqual(decoded, profile)
        decoded.aboutYou = text
        decoded.limitFieldLengths()
        XCTAssertEqual(decoded, profile)
    }

    func testConversationStylesRoundTripAndOnlySelectedPromptIsIncluded() throws {
        for style in NativPersonalization.ConversationStyle.allCases {
            var settings = NativSettings()
            settings.personalization.profile.conversationStyle = style
            let decoded = try PropertyListDecoder().decode(
                NativSettings.self, from: PropertyListEncoder().encode(settings)
            )
            XCTAssertEqual(decoded.personalization.profile.conversationStyle, style)
            if style == .default {
                XCTAssertTrue(decoded.personalization.systemPrompt.isEmpty)
            } else {
                XCTAssertEqual(decoded.personalization.systemPrompt, "Conversation style:\n" + style.systemPrompt)
            }
        }
    }

    func testMissingOrUnknownConversationStyleDefaultsWithoutLosingProfile() throws {
        for styleField in ["\"responseStyle\":\"Old custom style\"", "\"conversationStyle\":\"unknown\""] {
            let data = Data("{\"preferredName\":\"Alex\",\"occupation\":\"Designer\",\"aboutYou\":\"Lives in Paris\",\(styleField)}".utf8)
            let profile = try JSONDecoder().decode(NativPersonalization.Profile.self, from: data)
            XCTAssertEqual(profile.conversationStyle, .default)
            XCTAssertEqual(profile.preferredName, "Alex")
            XCTAssertEqual(profile.occupation, "Designer")
            XCTAssertEqual(profile.aboutYou, "Lives in Paris")
        }
    }

    func testPersonalizationRoundTripsSeparatelyFromSystemPrompt() throws {
        var settings = NativSettings(systemPrompt: "Existing instructions")
        settings.personalization.profile = .init(
            preferredName: "Alex", occupation: "Designer",
            conversationStyle: .concise, aboutYou: "Lives in Paris"
        )
        let decoded = try PropertyListDecoder().decode(
            NativSettings.self, from: PropertyListEncoder().encode(settings)
        )
        XCTAssertEqual(decoded.personalization, settings.personalization)
        XCTAssertEqual(decoded.systemPrompt, "Existing instructions")
        XCTAssertTrue(settings.hasSameLaunchConfiguration(as: NativSettings(systemPrompt: "Existing instructions")))
    }

    func testLegacySettingsHaveEmptyPersonalization() throws {
        let settings = try JSONDecoder().decode(NativSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(settings.personalization, NativPersonalization())
        XCTAssertTrue(settings.personalization.systemPrompt.isEmpty)
    }

    func testPinnedModelsRoundTripInOrder() throws {
        let settings = NativSettings(
            pinnedModelIDs: ["org/most-used", "org/second"]
        )

        let data = try PropertyListEncoder().encode(settings)
        let decoded = try PropertyListDecoder().decode(NativSettings.self, from: data)

        XCTAssertEqual(decoded.pinnedModelIDs, ["org/most-used", "org/second"])
    }

    func testPinnedModelsNormalizeWhitespaceAndDuplicates() {
        let settings = NativSettings(
            pinnedModelIDs: [" org/model ", "", "org/model", "org/other"]
        ).normalized()

        XCTAssertEqual(settings.pinnedModelIDs, ["org/model", "org/other"])
    }

    func testMissingPinnedModelsDecodeAsEmptyForBackwardCompatibility() throws {
        let settings = try PropertyListDecoder().decode(
            NativSettings.self,
            from: PropertyListSerialization.data(
                fromPropertyList: ["modelSearchPath": NativSettings.defaultModelSearchPath],
                format: .xml,
                options: 0
            )
        )

        XCTAssertTrue(settings.pinnedModelIDs.isEmpty)
    }

    func testDisablingLegacyReadFileAlsoDisablesGroupedSearchTool() {
        let settings = NativSettings(disabledToolNames: ["read_file"]).normalized()

        XCTAssertFalse(settings.isToolEnabled("read_file"))
        XCTAssertFalse(settings.isToolEnabled("search_files"))
    }

    func testFileReadRootRoundTripsAndNormalizesWhitespace() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let settings = NativSettings(fileReadRootPath: "  \(directory.path)  ")
            .normalized()

        XCTAssertEqual(settings.fileReadRootPath, directory.path)

        let data = try PropertyListEncoder().encode(settings)
        let decoded = try PropertyListDecoder().decode(NativSettings.self, from: data)
        XCTAssertEqual(decoded.fileReadRootPath, directory.path)
    }

    func testFileWriteRootRoundTripsAndNormalizesWhitespace() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let settings = NativSettings(fileWriteRootPath: "  \(directory.path)  ")
            .normalized()

        XCTAssertEqual(settings.fileWriteRootPath, directory.path)

        let data = try PropertyListEncoder().encode(settings)
        let decoded = try PropertyListDecoder().decode(NativSettings.self, from: data)
        XCTAssertEqual(decoded.fileWriteRootPath, directory.path)
    }

    func testToolsAreEnabledByDefaultAndCanBeDisabled() throws {
        var settings = NativSettings()

        XCTAssertTrue(settings.isToolEnabled("get_system_stats"))

        settings.setToolEnabled(false, toolName: "get_system_stats")
        XCTAssertFalse(settings.isToolEnabled("get_system_stats"))
        XCTAssertEqual(settings.disabledToolNames, ["get_system_stats"])

        settings = try PropertyListDecoder().decode(
            NativSettings.self,
            from: PropertyListEncoder().encode(settings)
        )
        XCTAssertFalse(settings.isToolEnabled("get_system_stats"))

        settings.setToolEnabled(true, toolName: "get_system_stats")
        XCTAssertTrue(settings.isToolEnabled("get_system_stats"))
        XCTAssertTrue(settings.disabledToolNames.isEmpty)
    }

    func testDisablingAToolDoesNotCreateDuplicatePreferences() {
        var settings = NativSettings()

        settings.setToolEnabled(false, toolName: "get_system_stats")
        settings.setToolEnabled(false, toolName: "get_system_stats")

        XCTAssertEqual(settings.disabledToolNames, ["get_system_stats"])
    }

    func testLocalModelSearchPathsIncludeNormalizedAdditionalFolders() {
        let settings = NativSettings(
            modelSearchPath: "~/managed-models",
            additionalModelSearchPaths: [" ~/external-models ", "~/external-models", " "]
        )

        XCTAssertEqual(
            settings.localModelSearchPaths,
            LocalModelSearchPaths(
                primary: "~/managed-models",
                additional: ["~/external-models"]
            )
        )
    }

    func testSelectedModelsNeverLoadAtServerLaunch() {
        let settings = NativSettings(languageModelID: "org/chat", imageGenerationModelID: "org/image",
                                     textToSpeechModelID: "org/tts", speechToTextModelID: "org/stt", embeddingModelID: "org/embed")
        XCTAssertEqual(settings.launchArguments, NativSettings().launchArguments)
        XCTAssertTrue(settings.hasSameLaunchConfiguration(as: NativSettings()))
    }

    func testEmptyPreloadSelectionsAreOmitted() {
        let settings = NativSettings(
            languageModelID: " ",
            imageGenerationModelID: "",
            textToSpeechModelID: "\n",
            speechToTextModelID: nil,
            embeddingModelID: "  "
        )

        XCTAssertFalse(settings.launchArguments.contains("--model"))
        XCTAssertFalse(settings.launchArguments.contains("--image-model"))
        XCTAssertFalse(settings.launchArguments.contains("--tts-model"))
        XCTAssertFalse(settings.launchArguments.contains("--stt-model"))
        XCTAssertFalse(settings.launchArguments.contains("--embedding-model"))
    }

    func testEmbeddingModelSlotRoundTripsWithoutRestart() throws {
        var settings = NativSettings()
        settings.setModelID("org/embed", for: .embeddings)
        XCTAssertEqual(settings.modelID(for: .embeddings), "org/embed")
        XCTAssertEqual(settings.embeddingModelID, "org/embed")

        let decoded = try JSONDecoder().decode(
            NativSettings.self,
            from: JSONEncoder().encode(settings)
        )
        XCTAssertEqual(decoded.embeddingModelID, "org/embed")
        XCTAssertTrue(settings.hasSameLaunchConfiguration(as: NativSettings()))
    }

    func testImageEditModelIsNotPassedToGenerationPreloadFlag() {
        let settings = NativSettings(
            imageGenerationModelID: "microsoft/Mage-Flow-Edit-Turbo"
        )

        XCTAssertNil(settings.normalized().imageGenerationModelID)
        XCTAssertFalse(settings.launchArguments.contains("--image-model"))
    }

    func testServerHostIsNormalizedAndPassedToServer() {
        let settings = NativSettings(serverHost: "  0.0.0.0  ", serverPort: 9_001)

        XCTAssertEqual(settings.normalized().serverHost, "0.0.0.0")
        XCTAssertEqual(settings.serverBaseURL.absoluteString, "http://127.0.0.1:9001")
        XCTAssertTrue(settings.launchArguments.containsAdjacent("--host", "0.0.0.0"))
    }

    func testWildcardIPv6HostConnectsOverLoopback() {
        let settings = NativSettings(serverHost: "::", serverPort: 9_003)

        XCTAssertEqual(settings.normalized().serverHost, "::")
        XCTAssertEqual(settings.serverBaseURL.absoluteString, "http://[::1]:9003")
        XCTAssertTrue(settings.launchArguments.containsAdjacent("--host", "::"))
    }

    func testIPv6ServerHostProducesValidBaseURL() {
        let settings = NativSettings(serverHost: "[::1]", serverPort: 9_002)

        XCTAssertEqual(settings.normalized().serverHost, "::1")
        XCTAssertEqual(settings.serverBaseURL.absoluteString, "http://[::1]:9002")
        XCTAssertTrue(settings.launchArguments.containsAdjacent("--host", "::1"))
    }

    func testMissingServerHostUsesLoopbackDefault() throws {
        let settings = try JSONDecoder().decode(NativSettings.self, from: Data("{}".utf8))

        XCTAssertEqual(settings.serverHost, "127.0.0.1")
    }

    func testSavedPeersDoNotRestrictOrdinaryLocalOrWholeModelRequests() throws {
        var settings = NativSettings()
        settings.prefixCachingEnabled = true
        settings.kvQuantizationEnabled = true
        settings.speculativeDecodingEnabled = true
        settings.draftModelID = "org/draft"
        settings.clusterNodeURLs = [" http://100.81.146.84:8080/ ", "http://100.81.146.84:8080", "ftp://x", "nonsense",
                                    "http://192.168.178.96:8080", "http://100.128.0.1:8080"]
        XCTAssertEqual(NativSettings.normalizedClusterNodeURLs([
            "http://air.tail1234.ts.net:8080", "http://100.64.1.2.evil.example:8080", "http://[fd7a:115c:a1e0::5]:8080",
            "https://air.tail1234.ts.net:8080", "http://127.0.0.1:8080",
        ]), ["http://[fd7a:115c:a1e0::5]:8080", "https://air.tail1234.ts.net:8080", "http://127.0.0.1:8080"])

        let normalized = settings.normalized()
        XCTAssertEqual(normalized.clusterNodeURLs, ["http://100.81.146.84:8080"])
        XCTAssertTrue(normalized.clusterHostActive)
        let arguments = settings.launchArguments
        XCTAssertFalse(arguments.contains("--max-num-seqs"))
        XCTAssertTrue(arguments.contains("--kv-bits"))
        XCTAssertTrue(arguments.containsAdjacent("--draft-model", "org/draft"))
        XCTAssertEqual(settings.launchEnvironment["APC_ENABLED"], "1")
        XCTAssertNil(settings.launchEnvironment["NATIV_CLUSTER_CONFIG"])
        XCTAssertNil(settings.launchEnvironment["NATIV_CLUSTER_NODE"])
        XCTAssertEqual(settings.runtimeSettings["apc_enabled"], .bool(true))
        XCTAssertEqual(settings.runtimeSettings["kv_bits"], .number(settings.kvBits))
        XCTAssertEqual(settings.runtimeSettings["draft_model"], .string("org/draft"))

    }

    func testLegacyClusterRolesRemainDecodableWithoutOpeningAListener() throws {
        let original = NativSettings()
        XCTAssertFalse(original.clusterHostActive)
        XCTAssertNil(original.launchEnvironment["NATIV_CLUSTER_CONFIG"])
        var node = original
        node.clusterNodeEnabled = true
        XCTAssertNil(node.launchEnvironment["NATIV_CLUSTER_NODE"])
        XCTAssertTrue(original.hasSameLaunchConfiguration(as: node))
        var host = original
        host.clusterNodeURLs = ["http://100.81.146.84:8080"]
        XCTAssertTrue(original.hasSameLaunchConfiguration(as: host))

        let decoded = try PropertyListDecoder().decode(NativSettings.self, from: PropertyListEncoder().encode(host))
        XCTAssertEqual(decoded.clusterNodeURLs, host.clusterNodeURLs)
        XCTAssertFalse(decoded.clusterNodeEnabled)
    }

    func testServerHostRequiresServerRestart() {
        let original = NativSettings()
        var changed = original
        changed.serverHost = "0.0.0.0"

        XCTAssertFalse(original.hasSameLaunchConfiguration(as: changed))
    }

    func testServerAPITokenIsNormalizedMaskedAndPassedToServer() {
        let settings = NativSettings(serverAPIKey: "  nativ_1234567890abcdef\n")
        let normalized = settings.normalized()

        XCTAssertEqual(normalized.serverAPIKey, "nativ_1234567890abcdef")
        XCTAssertEqual(
            ServerAPIAuthentication.tokenInfo(normalized.serverAPIKey),
            ServerAPITokenInfo(
                maskedValue: "nativ_••••••••cdef",
                characterCount: 22
            )
        )
        XCTAssertEqual(
            normalized.launchEnvironment["MLX_VLM_SERVER_API_KEY"],
            "nativ_1234567890abcdef"
        )
    }

    func testBlankServerAPITokenIsOmitted() {
        let settings = NativSettings(serverAPIKey: " \n ").normalized()

        XCTAssertNil(settings.serverAPIKey)
        XCTAssertNil(settings.launchEnvironment["MLX_VLM_SERVER_API_KEY"])
    }

    func testGeneratedServerAPITokenHasNativPrefix() {
        let token = ServerAPIAuthentication.generateToken()

        XCTAssertTrue(token.hasPrefix("nativ_"))
        XCTAssertEqual(token, ServerAPIAuthentication.normalizedToken(token))
    }

    func testServerAPIKeyIsOmittedFromEncodedSettings() throws {
        let data = try PropertyListEncoder().encode(
            NativSettings(serverAPIKey: "nativ_secret")
        )
        let propertyList = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any]
        )

        XCTAssertNil(propertyList["serverAPIKey"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("nativ_secret"))
    }

    func testSavingSettingsStoresServerAPIKeyInCredentialStore() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentialStore = TestServerAPICredentialStore()

        NativSettings(serverAPIKey: "  nativ_secret\n").save(
            to: url,
            credentialStore: credentialStore
        )

        XCTAssertEqual(credentialStore.token, "nativ_secret")
        XCTAssertEqual(try propertyList(at: url)["serverAPIKey"] as? String, nil)
        XCTAssertEqual(
            NativSettings.load(from: url, credentialStore: credentialStore).serverAPIKey,
            "nativ_secret"
        )
    }

    func testModelChangesAfterDeniedReadsLeaveBothKeychainItemsAlone() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let server = TestServerAPICredentialStore(token: "saved", loadError: TestCredentialStoreError.unavailable)
        let hub = TestServerAPICredentialStore(token: "hf_saved", loadError: TestCredentialStoreError.unavailable)
        let original = NativSettings.load(from: url, credentialStore: server, huggingFaceStore: hub)
        var changed = original
        changed.languageModelID = "org/model"
        changed.save(to: url, replacing: original, credentialStore: server, huggingFaceStore: hub)
        XCTAssertEqual(try propertyList(at: url)["languageModelID"] as? String, "org/model")
        XCTAssertEqual(server.saves, 0)
        XCTAssertEqual(hub.saves, 0)
        XCTAssertEqual(server.token, "saved")
        XCTAssertEqual(hub.token, "hf_saved")
    }

    func testSettingsPersistOnlyExplicitCredentialChangesIncludingRemoval() {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let server = TestServerAPICredentialStore(token: "old")
        let hub = TestServerAPICredentialStore(token: "hf_saved")
        let original = NativSettings(serverAPIKey: "old", huggingFaceToken: "hf_saved")
        var changed = original
        changed.serverAPIKey = "new"
        changed.huggingFaceToken = "  hf_saved "
        changed.save(to: url, replacing: original, credentialStore: server, huggingFaceStore: hub)
        XCTAssertEqual(server.token, "new")
        XCTAssertEqual(server.saves, 1)
        XCTAssertEqual(hub.saves, 0)
        var cleared = changed
        cleared.huggingFaceToken = nil
        cleared.save(to: url, replacing: changed, credentialStore: server, huggingFaceStore: hub)
        XCTAssertEqual(server.saves, 1)
        XCTAssertEqual(hub.saves, 1)
        XCTAssertNil(hub.token)
    }

    func testOnlyTheAppFallsBackToTheLoginKeychain() {
        // The test runner must never write the login keychain, where the app keeps the user's keys.
        let keychain = ServerAPIKeychain(service: "io.github.charafchnioune.nativ.tests.\(UUID().uuidString)", account: "test")
        defer { try? keychain.save(nil) }
        try? keychain.save("nativ_test")

        let loginKeychain: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychain.service,
            kSecUseDataProtectionKeychain as String: false,
        ]
        XCTAssertEqual(SecItemCopyMatching(loginKeychain as CFDictionary, nil), errSecItemNotFound)
    }

    func testSavingWritesPropertyListEvenWhenCredentialStoreFails() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentialStore = TestServerAPICredentialStore(
            saveError: TestCredentialStoreError.unavailable
        )

        NativSettings(languageModelID: "org/model").save(
            to: url,
            credentialStore: credentialStore
        )

        XCTAssertEqual(
            try propertyList(at: url)["languageModelID"] as? String,
            "org/model",
            "a Keychain failure must not block persisting the rest of settings to disk"
        )
    }

    func testLoadingMigratesLegacyServerAPIKeyIntoCredentialStore() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try writeLegacySettings(serverAPIKey: "  nativ_legacy\n", to: url)
        let credentialStore = TestServerAPICredentialStore()

        let settings = NativSettings.load(from: url, credentialStore: credentialStore)

        XCTAssertEqual(settings.serverAPIKey, "nativ_legacy")
        XCTAssertEqual(credentialStore.token, "nativ_legacy")
        XCTAssertNil(try propertyList(at: url)["serverAPIKey"])
    }

    func testFailedLegacyMigrationRetainsRecoverableCredential() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try writeLegacySettings(serverAPIKey: "nativ_legacy", to: url)
        let credentialStore = TestServerAPICredentialStore(
            saveError: TestCredentialStoreError.unavailable
        )

        let settings = NativSettings.load(from: url, credentialStore: credentialStore)

        XCTAssertEqual(settings.serverAPIKey, "nativ_legacy")
        XCTAssertEqual(
            try propertyList(at: url)["serverAPIKey"] as? String,
            "nativ_legacy"
        )
    }

    func testKeychainCredentialTakesPrecedenceOverLegacyCredential() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try writeLegacySettings(serverAPIKey: "nativ_legacy", to: url)
        let credentialStore = TestServerAPICredentialStore(token: "nativ_keychain")

        let settings = NativSettings.load(from: url, credentialStore: credentialStore)

        XCTAssertEqual(settings.serverAPIKey, "nativ_keychain")
        XCTAssertEqual(credentialStore.token, "nativ_keychain")
        XCTAssertNil(try propertyList(at: url)["serverAPIKey"])
    }

    func testHuggingFaceTokenIsOmittedFromEncodedSettings() throws {
        let data = try PropertyListEncoder().encode(
            NativSettings(huggingFaceToken: "hf_secret")
        )
        let propertyList = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any]
        )

        XCTAssertNil(propertyList["huggingFaceToken"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("hf_secret"))
    }

    func testSavingSettingsStoresHuggingFaceTokenInCredentialStore() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let credentialStore = TestServerAPICredentialStore()

        NativSettings(huggingFaceToken: "  hf_secret\n").save(
            to: url,
            huggingFaceStore: credentialStore
        )

        XCTAssertEqual(credentialStore.token, "hf_secret")
        XCTAssertNil(try propertyList(at: url)["huggingFaceToken"] as? String)
    }

    func testSavingWritesPropertyListEvenWhenHuggingFaceStoreFails() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let huggingFaceStore = TestServerAPICredentialStore(
            saveError: TestCredentialStoreError.unavailable
        )

        NativSettings(languageModelID: "org/model").save(
            to: url,
            huggingFaceStore: huggingFaceStore
        )

        XCTAssertEqual(
            try propertyList(at: url)["languageModelID"] as? String,
            "org/model",
            "a Keychain failure must not block persisting the rest of settings to disk"
        )
    }

    func testLoadingMigratesLegacyHuggingFaceTokenIntoCredentialStore() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try writeLegacySettings(huggingFaceToken: "hf_legacy", to: url)
        let credentialStore = TestServerAPICredentialStore()

        let settings = NativSettings.load(from: url, huggingFaceStore: credentialStore)

        XCTAssertEqual(settings.huggingFaceToken, "hf_legacy")
        XCTAssertEqual(credentialStore.token, "hf_legacy")
        XCTAssertNil(try propertyList(at: url)["huggingFaceToken"])
    }

    func testFailedHuggingFaceMigrationRetainsRecoverableToken() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try writeLegacySettings(huggingFaceToken: "hf_legacy", to: url)
        let credentialStore = TestServerAPICredentialStore(
            saveError: TestCredentialStoreError.unavailable
        )

        let settings = NativSettings.load(from: url, huggingFaceStore: credentialStore)

        XCTAssertEqual(settings.huggingFaceToken, "hf_legacy")
        XCTAssertEqual(
            try propertyList(at: url)["huggingFaceToken"] as? String,
            "hf_legacy"
        )
    }

    func testHuggingFaceCredentialTakesPrecedenceOverLegacyToken() throws {
        let url = temporarySettingsURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try writeLegacySettings(huggingFaceToken: "hf_legacy", to: url)
        let credentialStore = TestServerAPICredentialStore(token: "hf_keychain")

        let settings = NativSettings.load(from: url, huggingFaceStore: credentialStore)

        XCTAssertEqual(settings.huggingFaceToken, "hf_keychain")
        XCTAssertEqual(credentialStore.token, "hf_keychain")
        XCTAssertNil(try propertyList(at: url)["huggingFaceToken"])
    }

    func testServerAuthorizationAddsBearerHeader() {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8080/health")!)

        NativServerAuthorization.authorize(&request, apiKey: "  nativ_test_token\n")

        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer nativ_test_token"
        )
    }

    func testServerAuthorizationOmitsBlankToken() {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8080/health")!)

        NativServerAuthorization.authorize(&request, apiKey: " \n ")

        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testChatClientConfiguresRequest() throws {
        let client = NativChatClient(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            apiKey: "nativ_chat_token"
        )
        let payload = MLXChatCompletionRequest(
            model: "org/model",
            messages: [MLXChatMessage(role: "user", content: "Hello")],
            maxTokens: 1,
            temperature: 0,
            topK: 0,
            topP: 1,
            minP: 0
        )

        let request = try client.makeURLRequest(payload: payload, accepts: "application/json")

        XCTAssertEqual(request.timeoutInterval, 600)
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer nativ_chat_token"
        )
    }

    func testPromptTokenCountRequestUsesServerTokenizerEndpoint() throws {
        let client = NativChatClient(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            apiKey: "nativ_chat_token"
        )
        let payload = MLXChatCompletionRequest(
            model: "org/model",
            messages: [MLXChatMessage(role: "user", content: "Hello")],
            maxTokens: 512,
            temperature: 0,
            topK: 0,
            topP: 1,
            minP: 0,
            enableThinking: true
        )

        let request = try client.makePromptTokenCountURLRequest(for: payload)
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])

        XCTAssertEqual(request.url?.path, "/v1/responses/input_tokens")
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"), "Bearer nativ_chat_token")
        XCTAssertEqual(json["model"] as? String, "org/model")
        XCTAssertEqual(json["enable_thinking"] as? Bool, true)
        XCTAssertNil(json["max_tokens"])
    }

    func testImageClientAddsServerAuthorization() throws {
        let client = NativImageClient(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            apiKey: "nativ_image_token"
        )
        let payload = MLXImageGenerationRequest(model: "org/model", prompt: "A lighthouse")

        let request = try client.makeURLRequest(payload, path: "v1/images/generations")

        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Authorization"),
            "Bearer nativ_image_token"
        )
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        XCTAssertEqual(object["model"] as? String, "org/model")
    }

    func testEveryModelSelectionAppliesWithoutRestart() {
        let original = NativSettings()

        for slot in ModelPreloadSlot.allCases {
            var changed = original
            changed.setModelID("org/model", for: slot)

            XCTAssertTrue(
                original.hasSameLaunchConfiguration(as: changed),
                "\(slot.displayName) should participate in restart detection"
            )
        }
    }

    func testChatFontScaleStepsClampAndReset() {
        var settings = NativSettings()
        XCTAssertEqual(settings.chatFontScale, 1.0)
        settings.stepChatFontScale(by: 1)
        XCTAssertEqual(settings.chatFontScale, 1.15)
        settings.stepChatFontScale(by: -5)
        XCTAssertEqual(settings.chatFontScale, NativSettings.minChatFontScale)
        settings.stepChatFontScale(by: 99)
        XCTAssertEqual(settings.chatFontScale, NativSettings.maxChatFontScale)
        settings.resetChatFontScale()
        XCTAssertEqual(settings.chatFontScale, 1.0)
    }

    func testChatFontScaleRoundTripsAndClamps() throws {
        var settings = NativSettings()
        settings.chatFontScale = 1.3
        let decoded = try JSONDecoder().decode(
            NativSettings.self,
            from: JSONEncoder().encode(settings)
        )
        XCTAssertEqual(decoded.chatFontScale, 1.3)

        var extreme = NativSettings()
        extreme.chatFontScale = 9.0
        XCTAssertEqual(extreme.normalized().chatFontScale, NativSettings.maxChatFontScale)
    }

    func testSidebarSectionCollapseRoundTrips() throws {
        var settings = NativSettings()
        XCTAssertFalse(settings.sidebarPinnedCollapsed)
        XCTAssertFalse(settings.sidebarProjectsCollapsed)
        XCTAssertFalse(settings.sidebarSessionsCollapsed)
        XCTAssertFalse(settings.allSidebarSectionsCollapsed)

        settings.sidebarPinnedCollapsed = true
        settings.sidebarProjectsCollapsed = true
        settings.sidebarSessionsCollapsed = true
        let decoded = try JSONDecoder().decode(
            NativSettings.self,
            from: JSONEncoder().encode(settings)
        )
        XCTAssertTrue(decoded.sidebarPinnedCollapsed)
        XCTAssertTrue(decoded.sidebarProjectsCollapsed)
        XCTAssertTrue(decoded.sidebarSessionsCollapsed)
        XCTAssertTrue(decoded.allSidebarSectionsCollapsed)
    }

    func testSetAllSidebarSectionsCollapsedTogglesEveryFlag() {
        var settings = NativSettings()
        settings.setAllSidebarSectionsCollapsed(true)
        XCTAssertTrue(settings.sidebarPinnedCollapsed)
        XCTAssertTrue(settings.sidebarProjectsCollapsed)
        XCTAssertTrue(settings.sidebarSessionsCollapsed)
        XCTAssertTrue(settings.allSidebarSectionsCollapsed)

        settings.setAllSidebarSectionsCollapsed(false)
        XCTAssertFalse(settings.sidebarPinnedCollapsed)
        XCTAssertFalse(settings.sidebarProjectsCollapsed)
        XCTAssertFalse(settings.sidebarSessionsCollapsed)
        XCTAssertFalse(settings.allSidebarSectionsCollapsed)
    }

    func testSidebarSectionCollapseDefaultsToExpandedForExistingInstalls() throws {
        let legacyJSON = Data(#"{"serverHost":"127.0.0.1","serverPort":8080}"#.utf8)
        let decoded = try JSONDecoder().decode(NativSettings.self, from: legacyJSON)
        XCTAssertFalse(decoded.sidebarPinnedCollapsed)
        XCTAssertFalse(decoded.sidebarProjectsCollapsed)
        XCTAssertFalse(decoded.sidebarSessionsCollapsed)
    }

    func testProjectToolsDefaultToEnabledAndRoundTripIndependently() throws {
        XCTAssertTrue(NativSettings().projectToolsEnabled)

        var settings = NativSettings()
        settings.projectToolsEnabled = false
        settings.disabledToolNames = ["terminal"]
        let decoded = try JSONDecoder().decode(
            NativSettings.self,
            from: JSONEncoder().encode(settings)
        )

        XCTAssertFalse(decoded.projectToolsEnabled)
        XCTAssertEqual(decoded.disabledToolNames, ["terminal"])
    }

    func testRememberProfileCapturesCurrentModelSettings() throws {
        var settings = NativSettings()
        settings.thinkingEnabled = true
        settings.thinkingBudgetEnabled = true
        settings.thinkingBudget = 1_024
        settings.speculativeDecodingEnabled = true
        settings.draftModelID = "org/drafter"
        settings.draftKind = "mtp"

        settings.rememberProfile(forModel: "org/main")

        let profile = try XCTUnwrap(settings.modelProfile(for: "org/main"))
        XCTAssertTrue(profile.thinkingEnabled)
        XCTAssertTrue(profile.thinkingBudgetEnabled)
        XCTAssertEqual(profile.thinkingBudget, 1_024)
        XCTAssertTrue(profile.speculativeDecodingEnabled)
        XCTAssertEqual(profile.draftModelID, "org/drafter")
        XCTAssertEqual(profile.draftKind, "mtp")
    }

    func testApplyProfileRestoresSavedValues() {
        var settings = NativSettings()
        settings.applyProfile(
            ModelConfigProfile(
                thinkingEnabled: false,
                thinkingBudgetEnabled: true,
                thinkingBudget: 2_048,
                speculativeDecodingEnabled: true,
                draftModelID: "org/drafter",
                draftKind: "ngram"
            )
        )

        XCTAssertFalse(settings.thinkingEnabled)
        XCTAssertTrue(settings.thinkingBudgetEnabled)
        XCTAssertEqual(settings.thinkingBudget, 2_048)
        XCTAssertTrue(settings.speculativeDecodingEnabled)
        XCTAssertEqual(settings.draftModelID, "org/drafter")
        XCTAssertEqual(settings.draftKind, "ngram")
    }

    func testModelConfigsRoundTripThroughCoding() throws {
        var settings = NativSettings()
        settings.thinkingEnabled = true
        settings.draftModelID = "org/drafter"
        settings.rememberProfile(forModel: "org/main")

        let decoded = try JSONDecoder().decode(
            NativSettings.self,
            from: JSONEncoder().encode(settings)
        )

        let profile = try XCTUnwrap(decoded.modelProfile(for: "org/main"))
        XCTAssertTrue(profile.thinkingEnabled)
        XCTAssertEqual(profile.draftModelID, "org/drafter")
    }

    func testModelProfileIsNilForUnconfiguredModel() {
        XCTAssertNil(NativSettings().modelProfile(for: "org/never-configured"))
    }

    func testRememberProfileIgnoresEmptyModelID() {
        var settings = NativSettings()
        settings.thinkingEnabled = true
        settings.rememberProfile(forModel: "")

        XCTAssertTrue(settings.modelConfigs.isEmpty)
    }

    func testModelConfigsAreExportedToServerLaunchEnvironment() throws {
        var settings = NativSettings()
        settings.thinkingEnabled = true
        settings.thinkingBudgetEnabled = true
        settings.thinkingBudget = 1_024
        settings.rememberProfile(forModel: "org/main")

        let json = try XCTUnwrap(settings.launchEnvironment["NATIV_MODEL_CONFIGS"])
        let decoded = try JSONDecoder().decode(
            [String: ModelConfigProfile].self,
            from: Data(json.utf8)
        )
        XCTAssertEqual(decoded["org/main"]?.thinkingEnabled, true)
        XCTAssertEqual(decoded["org/main"]?.thinkingBudget, 1_024)
    }

    func testLaunchEnvironmentOmitsModelConfigsWhenEmpty() {
        XCTAssertNil(NativSettings().launchEnvironment["NATIV_MODEL_CONFIGS"])
    }

    func testDeletedModelKeepsNoProfileAndNoRole() {
        var settings = NativSettings(languageModelID: "org/main", embeddingModelID: "org/embedder")
        settings.speculativeDecodingEnabled = true
        settings.draftModelID = "org/draft"
        settings.rememberProfile(forModel: "org/main")
        settings.rememberProfile(forModel: "org/draft")

        settings.forgetDeletedModel("org/draft")
        XCTAssertNil(settings.modelProfile(for: "org/draft"))
        XCTAssertEqual(settings.draftModelID, "")
        XCTAssertEqual(settings.modelProfile(for: "org/main")?.draftModelID, "")
        XCTAssertFalse(settings.speculativeDecodingActive)
        XCTAssertEqual(settings.embeddingModelID, "org/embedder")
        XCTAssertNotNil(settings.modelProfile(for: "org/main"))

        settings.forgetDeletedModel("org/embedder")
        XCTAssertNil(settings.embeddingModelID)
    }

    func testPromptCacheSweepRemovesIdleThenLeastRecentlyUsedAndKeepsTheNewest() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("apc-\(UUID().uuidString)")
        defer { try? files.removeItem(at: root) }
        let now = Date()
        func folder(_ name: String, file: String = "shard.safetensors", bytes: Int, daysAgo: Double) throws -> URL {
            let url = root.appendingPathComponent(name)
            try files.createDirectory(at: url, withIntermediateDirectories: true)
            try Data(count: bytes).write(to: url.appendingPathComponent(file))
            try files.setAttributes([.modificationDate: now.addingTimeInterval(-daysAgo * 86_400)], ofItemAtPath: url.appendingPathComponent(file).path)
            return url
        }
        let idle = try folder("idle", bytes: 10, daysAgo: 40)
        let older = try folder("older", bytes: 60, daysAgo: 2)
        let recent = try folder("recent", bytes: 60, daysAgo: 1)
        let newest = try folder("newest", bytes: 60, daysAgo: 0)
        let notACache = try folder("documents", file: "notes.txt", bytes: 500, daysAgo: 90)

        XCTAssertEqual(NativSettings.sweepPromptCache(root: root, capBytes: 130, now: now), 70)
        XCTAssertFalse(files.fileExists(atPath: idle.path), "unused for longer than the idle limit")
        XCTAssertFalse(files.fileExists(atPath: older.path), "least recently used while the total exceeded the cap")
        XCTAssertTrue(files.fileExists(atPath: recent.path))
        XCTAssertTrue(files.fileExists(atPath: notACache.path), "a folder with other files is never touched")

        XCTAssertEqual(NativSettings.sweepPromptCache(root: root, capBytes: 1, now: now), 60)
        XCTAssertTrue(files.fileExists(atPath: newest.path), "the newest stays even when it alone exceeds the cap")
        XCTAssertEqual(NativSettings.sweepPromptCache(root: nil), 0)
    }

    private func temporarySettingsURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("settings.plist")
    }

    private func propertyList(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String: Any]
        )
    }

    private func writeLegacySettings(
        serverAPIKey: String? = nil,
        huggingFaceToken: String? = nil,
        to url: URL
    ) throws {
        let encoded = try PropertyListEncoder().encode(NativSettings())
        var propertyList = try XCTUnwrap(
            PropertyListSerialization.propertyList(
                from: encoded,
                options: [],
                format: nil
            ) as? [String: Any]
        )
        if let serverAPIKey {
            propertyList["serverAPIKey"] = serverAPIKey
        }
        if let huggingFaceToken {
            propertyList["huggingFaceToken"] = huggingFaceToken
        }
        let data = try PropertyListSerialization.data(
            fromPropertyList: propertyList,
            format: .binary,
            options: 0
        )
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
    }
}

private enum TestCredentialStoreError: Error {
    case unavailable
}

private final class TestServerAPICredentialStore: ServerAPICredentialStoring,
    HuggingFaceCredentialStoring
{
    var token: String?
    private(set) var saves = 0
    var loadError: Error?
    var saveError: Error?

    init(
        token: String? = nil,
        loadError: Error? = nil,
        saveError: Error? = nil
    ) {
        self.token = token
        self.loadError = loadError
        self.saveError = saveError
    }

    func load() throws -> String? {
        if let loadError {
            throw loadError
        }
        return token
    }

    func save(_ token: String?) throws {
        saves += 1
        if let saveError {
            throw saveError
        }
        self.token = token
    }
}

final class NativChatToolProtocolTests: XCTestCase {
    func testChatRequestEncodesImageToolAndToolChoice() throws {
        let tool = MLXChatToolDefinition(
            function: MLXChatFunctionDefinition(
                name: "generate_image",
                description: "Generate an image",
                parameters: .object([
                    "type": .string("object"),
                    "required": .array([.string("prompt")]),
                ])
            ))
        let request = MLXChatCompletionRequest(
            model: "org/language",
            messages: [MLXChatMessage(role: "user", content: "Draw a lighthouse")],
            maxTokens: 512,
            temperature: 0.7,
            topK: 0,
            topP: 0.95,
            minP: 0,
            tools: [tool],
            toolChoice: "auto"
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
        )
        XCTAssertEqual(object["tool_choice"] as? String, "auto")
        let tools = try XCTUnwrap(object["tools"] as? [[String: Any]])
        let function = try XCTUnwrap(tools.first?["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "generate_image")
    }

    func testToolCallAndResultMessagesRoundTrip() throws {
        let call = MLXChatToolCall(
            id: "call_123",
            function: MLXChatFunctionCall(
                name: "generate_image",
                arguments: #"{"prompt":"A lighthouse"}"#
            )
        )
        let messages = [
            MLXChatMessage(
                role: "assistant",
                content: nil as String?,
                toolCalls: [call]
            ),
            MLXChatMessage(
                role: "tool",
                content: #"{"ok":true}"#,
                toolCallID: "call_123",
                name: "generate_image"
            ),
        ]

        let data = try JSONEncoder().encode(messages)
        XCTAssertEqual(try JSONDecoder().decode([MLXChatMessage].self, from: data), messages)
    }

    func testToolCallArgumentsAcceptObjectFormAndMissingDeltaRole() throws {
        let data = Data(
            #"""
            {
              "tool_calls": [{
                "index": 0,
                "id": "call_123",
                "type": "function",
                "function": {
                  "name": "generate_image",
                  "arguments": {"prompt": "A lighthouse"}
                }
              }]
            }
            """#.utf8
        )

        let message = try JSONDecoder().decode(MLXChatMessage.self, from: data)
        XCTAssertEqual(message.role, "assistant")
        XCTAssertEqual(message.toolCalls?.first?.function?.name, "generate_image")
        XCTAssertTrue(
            message.toolCalls?.first?.function?.arguments?.contains("A lighthouse") == true)
    }

    func testFragmentedToolCallsAccumulateByIndex() {
        var accumulator = MLXChatToolCallAccumulator()
        accumulator.merge([
            MLXChatToolCall(
                index: 0,
                id: "call_123",
                function: MLXChatFunctionCall(
                    name: "generate_image",
                    arguments: #"{"prompt":"A "#
                )
            )
        ])
        accumulator.merge([
            MLXChatToolCall(
                index: 0,
                id: nil,
                type: nil,
                function: MLXChatFunctionCall(
                    name: nil,
                    arguments: #"lighthouse"}"#
                )
            )
        ])

        XCTAssertEqual(accumulator.toolCalls.count, 1)
        XCTAssertEqual(accumulator.toolCalls[0].id, "call_123")
        XCTAssertEqual(accumulator.toolCalls[0].function?.name, "generate_image")
        XCTAssertEqual(
            accumulator.toolCalls[0].function?.arguments,
            #"{"prompt":"A lighthouse"}"#
        )
    }

    func testServerErrorMessageExtractsFastAPIDetail() {
        let body =
            #"{"detail":"Failed to load model: Model type bert not supported."}"#

        XCTAssertEqual(
            NativServerErrorMessage.detail(from: body),
            "Failed to load model: Model type bert not supported."
        )
        XCTAssertEqual(
            NativChatError.httpStatus(400, body).localizedDescription,
            "Failed to load model: Model type bert not supported."
        )
        XCTAssertEqual(
            NativImageError.httpStatus(400, body).localizedDescription,
            "Failed to load model: Model type bert not supported."
        )
    }

    func testServerErrorMessagePreservesHTTPFallback() {
        XCTAssertEqual(
            NativServerErrorMessage.endpointFailure(
                endpoint: "Chat endpoint",
                statusCode: 503,
                responseBody: ""
            ),
            "Chat endpoint returned HTTP 503"
        )
        XCTAssertEqual(
            NativServerErrorMessage.endpointFailure(
                endpoint: "Image endpoint",
                statusCode: 500,
                responseBody: "backend unavailable"
            ),
            "Image endpoint returned HTTP 500: backend unavailable"
        )
    }

    func testModelLoadFailureIsExtractedFromServerLogs() {
        let output = """
            INFO: Waiting for application startup.
            ERROR loading model mlx-community/BERT: Model type bert not supported.
            ERROR: Application startup failed.
            """

        XCTAssertEqual(
            NativServerErrorMessage.modelLoadFailure(in: output),
            "Failed to load model: Model type bert not supported."
        )
        XCTAssertNil(
            NativServerErrorMessage.modelLoadFailure(
                in: "Chat endpoint returned HTTP 400: Prompt is too long."
            )
        )
    }

    func testPortConflictFailureIsDetectedFromServerLogs() {
        let output = """
            INFO:     Application startup complete.
            ERROR:    [Errno 48] error while attempting to bind on address ('127.0.0.1', 8080): [errno 48] address already in use
            INFO:     Waiting for application shutdown.
            """

        XCTAssertTrue(NativServerErrorMessage.isPortConflictFailure(in: output))
        XCTAssertFalse(
            NativServerErrorMessage.isPortConflictFailure(
                in: "ERROR: Application startup failed."
            )
        )
    }
}

extension Array where Element == String {
    fileprivate func containsAdjacent(_ first: String, _ second: String) -> Bool {
        indices.dropLast().contains {
            self[$0] == first && self[index(after: $0)] == second
        }
    }
}

final class ServerPortProbeTests: XCTestCase {
    func testReservationsAdvancePastOccupiedPortsAndReleaseOnlyTheirOwnSockets() throws {
        let owner = try makeListener()
        defer { close(owner.descriptor) }
        var held: [ReservedServerPort] = []
        defer { held.forEach { $0.close() } }
        // Other listeners may already own some of the nearby ports on the test Mac.
        for _ in 0..<10 {
            do { held.append(try ServerPortProbe.reserve(host: "127.0.0.1", preferredPort: owner.port)) }
            catch ServerEndpointAvailability.addressInUse { break }
        }
        XCTAssertEqual(Set(held.map(\.port)).count, held.count)
        XCTAssertFalse(held.contains { $0.port == owner.port || abs($0.port - owner.port) > 10 })
        XCTAssertThrowsError(try ServerPortProbe.reserve(host: "127.0.0.1", preferredPort: owner.port)) {
            XCTAssertEqual($0 as? ServerEndpointAvailability, .addressInUse)
        }
        let released = try XCTUnwrap(held.popLast())
        released.close()
        let again = try ServerPortProbe.reserve(host: "127.0.0.1", preferredPort: released.port)
        defer { again.close() }
        XCTAssertEqual(again.port, released.port)
        XCTAssertEqual(ServerPortProbe.availability(host: "127.0.0.1", port: owner.port), .addressInUse)
    }

    func testWildcardAndLoopbackListenersConflictInBothOrders() throws {
        for (wildcard, loopback) in [("0.0.0.0", "127.0.0.1"), ("::", "::1")] {
            for (foreign, requested) in [(wildcard, loopback), (loopback, wildcard)] {
                let other = try makeListener(host: foreign)
                defer { close(other.descriptor) }
                XCTAssertEqual(ServerPortProbe.availability(host: requested, port: other.port), .addressInUse)
                let selected = try ServerPortProbe.reserve(host: requested, preferredPort: other.port)
                defer { selected.close() }
                XCTAssertNotEqual(selected.port, other.port)
                // A wildcard session also owns the precise address every in-app client uses.
                XCTAssertThrowsError(try makeListener(host: loopback, port: selected.port)) { error in
                    guard case SocketTestError.operation(_, EADDRINUSE) = error else {
                        return XCTFail("Expected EADDRINUSE, got \(error)")
                    }
                }
            }
        }
    }

    func testUpperLimitAndInvalidAddresses() throws {
        let endpoint = try ServerPortProbe.reserve(host: "::1", preferredPort: 65_535)
        defer { endpoint.close() }
        let next = try ServerPortProbe.reserve(host: "::1", preferredPort: 65_535)
        defer { next.close() }
        XCTAssertTrue((65_525..<endpoint.port).contains(next.port))
        for (host, port) in [("127.0.0.1", 0), ("::1", 65_536), ("[invalid", 8181)] {
            XCTAssertThrowsError(try ServerPortProbe.reserve(host: host, preferredPort: port)) {
                XCTAssertEqual($0 as? ServerEndpointAvailability, .invalidAddress)
            }
        }
    }

    func testProbeDetectsActiveListener() throws {
        let listener = try makeListener()
        defer { close(listener.descriptor) }

        XCTAssertEqual(
            ServerPortProbe.availability(host: "127.0.0.1", port: listener.port),
            .addressInUse
        )
    }

    func testProbeAllowsImmediateReuseAfterServerClosesConnection() throws {
        let listener = try makeListener()
        let client = try connectToLoopback(port: listener.port)
        let accepted = accept(listener.descriptor, nil, nil)
        guard accepted >= 0 else {
            close(client)
            close(listener.descriptor)
            throw SocketTestError.operation("accept", errno)
        }

        close(listener.descriptor)
        close(accepted)
        var byte: UInt8 = 0
        _ = recv(client, &byte, 1, 0)
        close(client)

        XCTAssertEqual(
            ServerPortProbe.availability(host: "127.0.0.1", port: listener.port),
            .available
        )
        XCTAssertEqual(ServerPortProbe.availability(host: "0.0.0.0", port: listener.port), .available)
    }

    private func makeListener(host: String = "127.0.0.1", port: Int = 0) throws -> (descriptor: Int32, port: Int) {
        var hints = addrinfo()
        hints.ai_family = host.contains(":") ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        var info: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &info) == 0, let info else {
            throw SocketTestError.operation("getaddrinfo", errno)
        }
        defer { freeaddrinfo(info) }
        let address = info.pointee
        let descriptor = socket(address.ai_family, SOCK_STREAM, IPPROTO_TCP)
        guard descriptor >= 0 else { throw SocketTestError.operation("socket", errno) }
        var reuse: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0,
              Darwin.bind(descriptor, address.ai_addr, address.ai_addrlen) == 0, listen(descriptor, 1) == 0 else {
            let error = errno
            close(descriptor)
            throw SocketTestError.operation("bind/listen", error)
        }
        var length = address.ai_addrlen
        var service = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        guard getsockname(descriptor, address.ai_addr, &length) == 0,
              getnameinfo(address.ai_addr, length, nil, 0, &service, socklen_t(service.count), NI_NUMERICSERV) == 0,
              let boundPort = Int(String(decoding: service.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)) else {
            close(descriptor)
            throw SocketTestError.operation("getsockname", errno)
        }
        return (descriptor, boundPort)
    }

    private func connectToLoopback(port: Int) throws -> Int32 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw SocketTestError.operation("socket", errno)
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port)).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(
                    descriptor,
                    $0,
                    socklen_t(MemoryLayout<sockaddr_in>.size)
                )
            }
        }
        guard result == 0 else {
            let error = errno
            close(descriptor)
            throw SocketTestError.operation("connect", error)
        }
        return descriptor
    }
}

@MainActor
final class ChatTimeoutTests: XCTestCase {
    func testPreferencesMigrateAndRoundTripWithoutChangingServerArguments() throws {
        for json in ["{}", "{\"chatResponseTimeout\":123}"] {
            let settings = try JSONDecoder().decode(NativSettings.self, from: Data(json.utf8))
            XCTAssertEqual(settings.chatResponseTimeout, .tenMinutes)
        }
        let defaults = NativSettings()
        for timeout in NativChatTimeout.allCases {
            var settings = defaults
            settings.chatResponseTimeout = timeout
            let decoded = try PropertyListDecoder().decode(
                NativSettings.self, from: PropertyListEncoder().encode(settings)
            ).normalized()
            XCTAssertEqual(decoded.chatResponseTimeout, timeout)
            XCTAssertEqual(decoded.launchArguments, defaults.normalized().launchArguments)
            if timeout == .unlimited {
                XCTAssertEqual(timeout.resourceTimeout, .greatestFiniteMagnitude)
            } else {
                XCTAssertGreaterThan(timeout.resourceTimeout, timeout.idleTimeout)
            }
        }
    }

    func testSelectedTimeoutReachesBothWireRequests() throws {
        let url = URL(string: "http://127.0.0.1:8080")!
        for timeout in NativChatTimeout.allCases {
            let responses = NativResponsesClient(
                baseURL: url, tenant: "test", idleTimeout: timeout.idleTimeout,
                resourceTimeout: timeout.resourceTimeout
            )
            let chat = NativChatClient(
                baseURL: url, idleTimeout: timeout.idleTimeout, resourceTimeout: timeout.resourceTimeout
            )
            XCTAssertEqual(try responses.makeResponseRequest(request, input: [], compactThreshold: 1000).timeoutInterval, timeout.idleTimeout)
            XCTAssertEqual(try chat.makeURLRequest(payload: request, accepts: "text/event-stream").timeoutInterval, timeout.idleTimeout)
            XCTAssertEqual(try chat.makePromptTokenCountURLRequest(for: request).timeoutInterval, 10)
        }
    }

    func testLongerIdleWaitAllowsSilentPrefillOnBothTransports() async throws {
        let server = try ChatTimeoutHTTPFixture(delays: [2])
        let url = try await server.start()
        defer { server.stop() }
        for responses in [true, false] {
            do {
                _ = try await completion(url: url, responses: responses, idle: 1, resource: 10)
                XCTFail("A silent prefill should exceed the short idle timeout")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .timedOut)
            }
            let result = try await completion(url: url, responses: responses, idle: 4, resource: 10)
            XCTAssertEqual(result.content, "Done")
        }
    }

    func testIncomingDataResetsIdleWaitAndResourceCapIsSeparate() async throws {
        let server = try ChatTimeoutHTTPFixture(delays: [0.6, 1.2, 1.8, 2.4])
        let url = try await server.start()
        defer { server.stop() }
        for responses in [true, false] {
            let result = try await completion(url: url, responses: responses, idle: 1.5, resource: 5)
            XCTAssertEqual(result.content, "Done")
            do {
                _ = try await completion(url: url, responses: responses, idle: 4, resource: 1)
                XCTFail("The overall resource cap should still be enforced")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .timedOut)
            }
        }
    }

    func testUnlimitedRequestsCanCompleteAndBeCancelled() async throws {
        let server = try ChatTimeoutHTTPFixture(delays: [2])
        let url = try await server.start()
        defer { server.stop() }
        let unlimited = NativChatTimeout.unlimited
        for responses in [true, false] {
            let result = try await completion(
                url: url, responses: responses, idle: unlimited.idleTimeout, resource: unlimited.resourceTimeout
            )
            XCTAssertEqual(result.content, "Done")
            let task = Task {
                try await completion(
                    url: url, responses: responses, idle: unlimited.idleTimeout, resource: unlimited.resourceTimeout
                )
            }
            try await Task.sleep(for: .milliseconds(200))
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("An unlimited request must remain cancellable")
            } catch is CancellationError {
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cancelled)
            }
        }
    }

    private var request: MLXChatCompletionRequest {
        .init(model: "test", messages: [.init(role: "user", content: "Hello")],
              maxTokens: 16, temperature: 0, topK: 0, topP: 1, minP: 0)
    }

    private func completion(url: URL, responses: Bool, idle: TimeInterval, resource: TimeInterval) async throws -> MLXChatCompletion {
        if responses {
            return try await NativResponsesClient(
                baseURL: url, tenant: "test", idleTimeout: idle, resourceTimeout: resource
            ).streamResponse(request, input: [], compactThreshold: 1000, onEvent: { _ in }).completion
        }
        return try await NativChatClient(
            baseURL: url, idleTimeout: idle, resourceTimeout: resource
        ).streamChat(request, onEvent: { _ in })
    }
}

@MainActor
final class ChatStreamMetricsTests: XCTestCase {
    func testServerDecodeRateTakesPrecedenceOverChunkArrivalRate() async throws {
        let events = try await stream(resuming: false, serverMetrics: true)
        XCTAssertEqual(events[1].decodeTokensPerSecond, 55)
        XCTAssertEqual(events[2].decodeTokensPerSecond, 55)
        XCTAssertEqual(events.last?.generatedTokens, 80)
        XCTAssertEqual(events.last?.decodeTokensPerSecond, 50)
    }

    func testResumingDoesNotResetCountsOrMeasureBufferedReplayAsDecoding() async throws {
        for serverMetrics in [false, true] {
            let events = try await stream(resuming: true, serverMetrics: serverMetrics)
            XCTAssertTrue(events.dropLast().allSatisfy { $0.generatedTokens == nil })
            XCTAssertNil(events[0].decodeTokensPerSecond)
            for event in events[1...2] {
                XCTAssertEqual(event.decodeTokensPerSecond, serverMetrics ? 55 : nil)
            }
            XCTAssertEqual(events.last?.generatedTokens, 80)
            XCTAssertEqual(events.last?.decodeTokensPerSecond, 50)
        }
    }

    func testFreshStreamsRetainFallbackMetricsForServersWithoutLiveTimings() async throws {
        let events = try await stream(resuming: false, serverMetrics: false)
        XCTAssertEqual(events[1].generatedTokens, 1)
        XCTAssertEqual(events[2].generatedTokens, 2)
        XCTAssertGreaterThan(try XCTUnwrap(events[2].decodeTokensPerSecond), 0)
    }

    private func stream(resuming: Bool, serverMetrics: Bool) async throws -> [MLXChatStreamDelta] {
        let checkpoint = #"{"id":"saved","cursor":20,"content":60,"reasoning":0,"responses":false}"#
        let metrics = serverMetrics ? #", "timings":{"predicted_per_second":55}"# : ""
        let body = """
        data: {"choices":[],"continuation":\(checkpoint)}

        data: {"choices":[{"delta":{"content":" more"}}]\(metrics)}

        data: {"choices":[{"delta":{"content":" text"}}]\(metrics)}

        data: {"choices":[],"usage":{"completion_tokens":80},"timings":{"predicted_per_second":50}}

        data: [DONE]


        """
        let server = try ChatTimeoutHTTPFixture(delays: [0], streamBody: body)
        let url = try await server.start()
        defer { server.stop() }
        var request = MLXChatCompletionRequest(
            model: "test", messages: [.init(role: "user", content: "Hello")],
            maxTokens: 100, temperature: 0, topK: 0, topP: 1, minP: 0
        )
        request.resumable = true
        if resuming {
            request.continuation = try JSONDecoder().decode(
                MLXGenerationContinuation.self, from: Data(checkpoint.utf8)
            )
        }
        let recorder = StreamEventRecorder()
        _ = try await NativChatClient(baseURL: url).streamChat(request, onEvent: { event in
            await recorder.append(event)
        })
        let events = await recorder.events
        XCTAssertEqual(events.count, 4)
        return events
    }
}

private actor StreamEventRecorder {
    private(set) var events: [MLXChatStreamDelta] = []
    func append(_ event: MLXChatStreamDelta) { events.append(event) }
}

@MainActor
final class ChatTimeoutHTTPFixture {
    private let listener: NWListener

    typealias Responder = @Sendable (String, Data) -> (status: Int, body: String)

    init(delays: [TimeInterval], streamBody: String? = nil, responder: Responder? = nil) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Self.receive(connection, buffered: Data(), delays: delays, streamBody: streamBody, responder: responder)
        }
    }

    func start() async throws -> URL {
        listener.start(queue: .global())
        for _ in 0..<500 {
            if case .ready = listener.state, let port = listener.port {
                return URL(string: "http://127.0.0.1:\(port.rawValue)")!
            }
            if case .failed(let error) = listener.state { throw error }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw URLError(.timedOut)
    }

    func stop() { listener.cancel() }

    nonisolated private static func receive(_ connection: NWConnection, buffered: Data, delays: [TimeInterval],
                                            streamBody: String?, responder: Responder?) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            let request = buffered + (data ?? Data())
            guard let headerRange = request.range(of: Data("\r\n\r\n".utf8)) else {
                if complete || error != nil { connection.cancel() }
                else { receive(connection, buffered: request, delays: delays, streamBody: streamBody, responder: responder) }
                return
            }
            let headers = String(decoding: request[..<headerRange.lowerBound], as: UTF8.self)
            let length = headers.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard request.count >= headerRange.upperBound + length else {
                if complete || error != nil { connection.cancel() }
                else { receive(connection, buffered: request, delays: delays, streamBody: streamBody, responder: responder) }
                return
            }
            let responses = headers.hasPrefix("POST /v1/responses ")
            let reply = responder?(headers, request.subdata(in: headerRange.upperBound..<(headerRange.upperBound + length)))
            let body = reply?.body ?? streamBody ?? (responses
                ? "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Done\"}]}]}}\n\n"
                : "data: {\"choices\":[{\"delta\":{\"content\":\"Done\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
            let status = reply?.status ?? 200
            let contentType = status == 200 ? "text/event-stream" : "application/json"
            connection.send(content: Data("HTTP/1.1 \(status) \(status == 200 ? "OK" : "Conflict")\r\nContent-Type: \(contentType)\r\nX-MLX-Continuation: 1\r\nConnection: close\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            for (index, delay) in delays.enumerated() {
                let last = index == delays.count - 1
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    connection.send(content: Data((last ? body : ": keep-alive\n\n").utf8), completion: .contentProcessed { _ in
                        if last { connection.cancel() }
                    })
                }
            }
        }
    }
}

private enum SocketTestError: Error {
    case operation(String, Int32)
}
