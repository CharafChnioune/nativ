import AppKit
import Foundation
import NativServerKit

enum ChatGenerationToolRegistry {
    static let music = "generate_music"
    static let video = "generate_video"
    static func modality(for name: String?) -> GenerationModality? { name == music ? .music : name == video ? .video : nil }
    static func definitions(available: Set<GenerationModality> = []) -> [MLXChatToolDefinition] {
        GenerationModality.allCases.filter { available.contains($0) || GenerationToolAvailability.shared.contains($0) }.map { modality in
            let plan: GenerationChatPlan = modality == .music ? .music : .video
            let string: MLXJSONValue = .object(["type": .string("string")])
            var properties: [String: MLXJSONValue] = ["prompt": string]
            if modality == .music {
                for field in ["title", "lyrics", "arrangement", "production"] { properties[field] = string }
                properties["instrumental"] = .object(["type": .string("boolean")])
                properties["duration_seconds"] = .object(["type": .string("integer"), "minimum": .number(1), "maximum": .number(600)])
                properties["bpm"] = .object(["type": .string("integer"), "minimum": .number(30), "maximum": .number(300)])
            } else {
                for field in ["motion", "camera", "lighting", "soundscape"] { properties[field] = string }
                properties["orientation"] = .object(["type": .string("string"), "enum": .array([.string("landscape"), .string("portrait")])])
            }
            return MLXChatToolDefinition(function: MLXChatFunctionDefinition(name: modality == .music ? music : video,
                description: "Generate \(modality.rawValue) once. Amsi tracks the job. Never resubmit to check progress. " + plan.guidance,
                parameters: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object(properties), "required": .array([.string("prompt")])])))
        }
    }
}

struct ChatGenerationToolArguments: Decodable {
    let prompt: String
    let lyrics: String?
    let instrumental: Bool?
    let title: String?
    let durationSeconds: Int?
    let bpm: Int?
    let arrangement: String?
    let production: String?
    let camera: String?
    let motion: String?
    let lighting: String?
    let soundscape: String?
    let orientation: String?
    enum CodingKeys: String, CodingKey {
        case prompt, lyrics, instrumental, title, bpm, arrangement, production, camera, motion, lighting, orientation, soundscape
        case durationSeconds = "duration_seconds"
    }

    var wantsVocals: Bool {
        let text = (lyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if instrumental == true && text.lowercased() == "[instrumental]" { return false }
        return instrumental == false || !text.isEmpty
    }

    static func decode(_ call: MLXChatToolCall, modality: GenerationModality) throws -> Self {
        let fields = modality == .music ? GenerationChatPlan.music.required : GenerationChatPlan.video.required
        guard let raw = call.function?.arguments, let data = raw.data(using: .utf8), data.count <= 128 * 1024,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: fields) else {
            throw GenerationAPIError(code: "invalid_arguments", message: "Generation arguments may contain only supported description and lyric fields.")
        }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard !value.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw GenerationAPIError(code: "prompt_required", message: "A generation description is required.") }
        guard (30...300).contains(value.bpm ?? 120), (1...600).contains(value.durationSeconds ?? 60),
              (value.lyrics?.unicodeScalars.count ?? 0) <= 4096, !(value.instrumental == true && value.wantsVocals),
              ["portrait", "landscape"].contains(value.orientation ?? "landscape") else {
            throw GenerationAPIError(code: "invalid_arguments", message: "Het productieplan bevat ongeldige instellingen.")
        }
        return value
    }

    func supports(_ profile: GenerationProfile) -> Bool {
        if profile.modality == .music {
            return !wantsVocals || (profile.capabilities["vocals"]?.boolValue == true && profile.capabilities["lyrics"]?.boolValue == true)
        }
        return profile.stringList("operations").contains("text_to_video")
            && (orientation == nil || bestPreset(profile) != nil)
    }

    private func bestPreset(_ profile: GenerationProfile) -> String? {
        guard let orientation, let presets = profile.capabilities["presets"]?.objectValue else { return nil }
        return presets.compactMap { key, preset -> (String, Double)? in
            guard let size = preset.objectValue, let width = size["width"]?.numberValue,
                  let height = size["height"]?.numberValue, width > 0, height > 0,
                  size["operation"] == nil || size["operation"]?.stringValue == "text_to_video",
                  (height > width) == (orientation == "portrait") else { return nil }
            return (key, width * height)
        }.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }.first?.0
    }

    func musicCaption(nativeBPM: Bool) -> String {
        var parts = [prompt]
        if !nativeBPM, let bpm, prompt.range(of: #"\b\d+\s*bpm\b"#, options: [.regularExpression, .caseInsensitive]) == nil {
            parts.append("\(bpm) BPM")
        }
        parts += [arrangement, production].compactMap { $0 }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { $0.last?.isPunctuation == true ? $0 : $0 + "." }
            .joined(separator: " ")
    }

    var flashLength: Int {
        musicCaption(nativeBPM: false).unicodeScalars.count + (lyrics?.unicodeScalars.count ?? 0)
    }

    func request(for profile: GenerationProfile) throws -> [String: GenerationJSONValue] {
        var values = profile.defaults
        values["model"] = .string(profile.id)
        values["allow_remote"] = .bool(profile.deployment != "local")
        let detail: String
        if profile.modality == .music {
            guard profile.provider != "ace_music_mlx" || flashLength <= 4096 else {
                throw GenerationAPIError(code: "text_too_long", message: "Bij ACE Music V1 Flash mogen de beschrijving en songtekst samen maximaal 4096 tekens bevatten.")
            }
            if let title { values["title"] = .string(String(title.prefix(100))) }
            values["instrumental"] = .bool(!wantsVocals)
            if wantsVocals {
                guard supports(profile), let lyrics, !lyrics.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw GenerationAPIError(code: "lyrics_required", message: "Voor dit nummer is een zangmodel met songtekst nodig.")
                }
                values["lyrics"] = .string(lyrics)
            }
            if let durationSeconds, let range = profile.capabilities["duration"]?.objectValue,
               let lower = range["minimum"]?.integerValue, let upper = range["maximum"]?.integerValue {
                values["duration_seconds"] = .integer(min(upper, max(lower, Int64(durationSeconds))))
            }
            let nativeBPM = profile.stringList("options").contains("bpm")
            if let bpm, nativeBPM { values["bpm"] = .integer(Int64(bpm)) }
            detail = musicCaption(nativeBPM: nativeBPM)
        } else {
            values["operation"] = .string("text_to_video")
            if let preset = bestPreset(profile) { values["output_preset"] = .string(preset) }
            let shot = [prompt, motion, camera, lighting].compactMap { $0 }.joined(separator: " ")
            let audio = profile.defaults["audio_mode"]?.stringValue == "native_generated" ? soundscape ?? "" : ""
            if profile.provider == "minimax_h3_mlx" {
                detail = "integrated_multimodal_description: [Shot 1] \(shot)\n\noverall_soundscape: \(audio.isEmpty ? "None" : audio)\n\nnon_diegetic_music: None"
            } else {
                detail = audio.isEmpty ? shot : "\(shot) \(audio)"
            }
        }
        let limit = profile.provider.hasPrefix("acestep") ? 512 : profile.modality == .video ? 5000 : 10000
        guard detail.unicodeScalars.count <= limit else {
            throw GenerationAPIError(code: "text_too_long", message: "De beschrijving mag maximaal \(limit) tekens bevatten voor dit model.")
        }
        values["prompt"] = .string(detail)
        return values
    }
}

@MainActor
struct ChatGenerationToolExecutor {
    func execute(call: MLXChatToolCall, connection: GenerationConnection?, connectionIdentity: String?, intentID: String?,
                 localProfile: String? = nil, chat: GenerationChatRun? = nil) async throws -> String {
        guard let modality = ChatGenerationToolRegistry.modality(for: call.function?.name), let connection, let intentID else {
            throw GenerationAPIError(code: "configuration_required", message: "Connect to a configured generation server first.")
        }
        let identity = connectionIdentity ?? connection.baseURL.absoluteString
        let studio = intentID.hasPrefix("studio-")
        if studio, !["127.0.0.1", "localhost", "::1", "[::1]"].contains(connection.baseURL.host ?? "") {
            throw GenerationAPIError(code: "configuration_required", message: "Kies de lokale Amsi-server voor Agent Studio.")
        }
        let arguments = try ChatGenerationToolArguments.decode(call, modality: modality)
        let discovery = NativGenerationClient(modality: modality, connection: connection)
        let info = try await discovery.info()
        let bound = connection.bound(to: info.storeID)
        let client = NativGenerationClient(modality: modality, connection: bound)
        let existingIntent = try await GenerationIntentJournal.shared.intent(id: intentID)
        let request: [String: GenerationJSONValue]
        if let existing = existingIntent {
            guard existing.storeID == info.storeID, existing.connectionID == identity else { throw GenerationJournalError.identityMismatch }
            request = try JSONDecoder().decode([String: GenerationJSONValue].self, from: existing.request)
            if studio, request["allow_remote"]?.boolValue != false { throw GenerationJournalError.identityMismatch }
            if chat?.allowsProviderPicker == false, request["allow_remote"]?.boolValue != false { throw GenerationJournalError.identityMismatch }
        } else {
            let profiles = try await client.models().filter { $0.modality == modality && $0.readiness == "ready" && (!studio || $0.deployment == "local") && (chat == nil || arguments.supports($0)) }
            guard !profiles.isEmpty else { throw GenerationAPIError(code: "model_unavailable", message: "Set up a compatible model in the \(modality.rawValue.capitalized) workspace first.") }
            let chosen: GenerationProfile
            if studio, let localProfile, !localProfile.isEmpty {
                guard let selected = profiles.first(where: { $0.id == localProfile && $0.modality == modality }) else {
                    throw GenerationAPIError(code: "model_unavailable", message: "Het gekozen lokale mediamodel is niet beschikbaar.")
                }
                chosen = selected
            } else if let chat, chat.local == connection, let automatic = Self.localProfile(profiles, modality: modality,
                preferred: UserDefaults.standard.string(forKey: "nativ.generation.\(modality.rawValue).profile")) {
                chosen = automatic
            } else if chat?.allowsProviderPicker == false {
                throw GenerationAPIError(code: "local_model_required", message: "API chat requires a ready local media model.")
            } else {
                chosen = try studio && profiles.count == 1 ? profiles[0] : choose(profiles, modality: modality)
            }
            request = try arguments.request(for: chosen)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let intent = try await GenerationIntentJournal.shared.freeze(id: intentID, storeID: info.storeID, connectionID: identity, modality: modality.rawValue, request: encoder.encode(request))
        try Task.checkCancellation()
        let job: GenerationJob
        if let id = intent.jobID { job = try await client.job(id: id) }
        else {
            do { job = try await client.submit(request, idempotencyKey: intent.idempotencyKey) }
            catch {
                try await GenerationIntentJournal.shared.recordFailure(id: intent.id, storeID: info.storeID, error: error)
                throw error
            }
        }
        try await GenerationIntentJournal.shared.acknowledge(id: intent.id, storeID: info.storeID, jobID: job.jobID)
        let reference = GenerationChatJobReference(storeID: info.storeID, jobID: job.jobID, sessionID: job.sessionID, modality: modality)
        if let chat {
            return try await chat.wait(for: job, reference: reference, client: client, localWorker: request["allow_remote"]?.boolValue == false)
        }
        return String(decoding: try encoder.encode(reference), as: UTF8.self)
    }

    static func localProfile(_ profiles: [GenerationProfile], modality: GenerationModality, preferred: String?) -> GenerationProfile? {
        let local = profiles.filter { $0.modality == modality && $0.readiness == "ready" && $0.deployment == "local" }
        let order = [preferred].compactMap { $0 } + GenerationWorkspaceModel.defaultProfileIDs
        return order.lazy.compactMap { id in local.first { $0.id == id } }.first ?? local.first
    }
    private func choose(_ profiles: [GenerationProfile], modality: GenerationModality) throws -> GenerationProfile {
        let alert = NSAlert(); alert.messageText = modality == .music ? String(localized: "Choose a music model") : String(localized: "Choose a video model")
        alert.informativeText = String(localized: "The selected model receives this request. Remote providers may charge your configured account. This starts one generation; its result appears in the saved job card.")
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 440, height: 28))
        picker.addItems(withTitles: profiles.map { "\($0.displayName) · \($0.deploymentLabel)" })
        alert.accessoryView = picker; alert.addButton(withTitle: String(localized: "Generate with Selected Provider")); alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { throw CancellationError() }
        return profiles[picker.indexOfSelectedItem]
    }
}
