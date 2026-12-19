#if DEBUG
import Foundation
import NativServerKit

/// Opt-in, signed-app qualification of a cold local MLX speech request and
/// automatic idle retirement. Never starts a server, records a mic or unloads.
@MainActor
enum StudioIdleQualification {
    private struct Pin: Decodable {
        let revision: String
        let sha256: [String: String]
    }

    private struct Memory: Decodable {
        struct Loaded: Decodable {
            let kind, model: String
            let idleSeconds: Int
            let weightsBytes, estimatedBytes: Int64
        }
        struct Claim: Decodable {
            let owner: String
            let estimatedBytes, residentBytes: Int64
        }
        let idleTimeoutSeconds, activeCount: Int
        let reservedBytes: Int64
        let capacityBytes, activeMlxBytes: Int64?
        let pressure: String
        let loadedModels: [Loaded]
        let reservations: [Claim]

        var speech: Loaded? { loadedModels.first { $0.kind == "stt" } }
        var claims: [Claim] { reservations.filter { $0.owner == "stt" } }
    }

    private struct Sample: Encodable {
        var time: String
        var loaded: Bool
        var idleSeconds: Int?
        var weightsBytes: Int64?
        var speechReservedBytes, speechResidentBytes, totalReservedBytes: Int64
        var activeMlxBytes: Int64?
        var pressure: String
    }

    private struct Evidence: Encodable {
        var stage = "preflight"
        var model = ""
        var revision = ""
        var timeoutSeconds = 0
        var transcriptCharacters: Int?
        var samples = [Sample]()

        mutating func record(_ memory: Memory, stage: String, to url: URL) throws {
            self.stage = stage
            timeoutSeconds = memory.idleTimeoutSeconds
            samples.append(Sample(time: Date().ISO8601Format(), loaded: memory.speech != nil,
                idleSeconds: memory.speech?.idleSeconds, weightsBytes: memory.speech?.weightsBytes,
                speechReservedBytes: memory.claims.reduce(0) { $0 + $1.estimatedBytes },
                speechResidentBytes: memory.claims.reduce(0) { $0 + $1.residentBytes },
                totalReservedBytes: memory.reservedBytes, activeMlxBytes: memory.activeMlxBytes,
                pressure: memory.pressure))
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        }
    }

    /// Resolve only a complete pinned snapshot. Sending its absolute path to
    /// the local transcription endpoint avoids Hub fallback and peer routing.
    private static func checkpoint(_ roots: [String]) throws -> (String, URL, Int64) {
        let manifest = try Nativ.distributionURL()
            .appendingPathComponent("python/lib/python3.12/site-packages/nativ_generation/command_models.json")
        let pins = try JSONDecoder().decode([String: Pin].self, from: Data(contentsOf: manifest))
        let preferred = CommandRecognizer.preferred(memory: ProcessInfo.processInfo.physicalMemory)
        for option in [preferred, preferred == .nano ? .cohere : .nano] {
            let repo = option.rawValue
            guard let pin = pins[repo], pin.sha256["model.safetensors"] != nil else { continue }
            let name = "models--" + repo.replacingOccurrences(of: "/", with: "--")
            for root in roots {
                let folder = URL(filePath: (root as NSString).expandingTildeInPath)
                    .appendingPathComponent(name).appendingPathComponent("snapshots").appendingPathComponent(pin.revision)
                guard !folder.path.contains("\n"), !folder.path.contains("\r"),
                      pin.sha256.keys.allSatisfy({ FileManager.default.isReadableFile(atPath: folder.appendingPathComponent($0).path) }),
                      let bytes = try? folder.appendingPathComponent("model.safetensors").resolvingSymlinksInPath()
                        .resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else { continue }
                return (repo, folder, Int64(bytes))
            }
        }
        throw StudioProblem("Geen volledige lokale Cohere-opnameherkenner gevonden. Er is niets gedownload.")
    }

    /// Two synthetic vowel sounds at 16 kHz, mono, signed PCM16. No stored
    /// media, system voice, microphone, external program or natural language command.
    private static func fixture() -> Data {
        let rate = 16000
        var data = Data("RIFF".utf8)
        func number<T: FixedWidthInteger>(_ x: T) {
            var little = x.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        number(UInt32(36 + rate * 2))
        data.append(contentsOf: "WAVEfmt ".utf8)
        number(UInt32(16))
        number(UInt16(1))
        number(UInt16(1))
        number(UInt32(rate))
        number(UInt32(rate * 2))
        number(UInt16(2))
        number(UInt16(16))
        data.append(contentsOf: "data".utf8)
        number(UInt32(rate * 2))
        for index in 0..<rate {
            let t = Double(index % (rate / 2)) / Double(rate)
            let phase = 2 * Double.pi * t * 125
            let envelope = pow(sin(2 * Double.pi * t), 2)
            let vowel = index < rate / 2 ? sin(phase * 6) + sin(phase * 10) : sin(phase * 3) + sin(phase * 18)
            number(Int16(6000 * envelope * (sin(phase) + vowel)))
        }
        return data
    }

    static func run(using store: StudioStore, folder: URL) async throws -> String {
        guard CommandLine.arguments.contains("--amsi-studio-idle"),
              let model = store.model, model.isRunning, let connection = model.generationConnection(),
              ["127.0.0.1", "localhost", "::1"].contains(connection.baseURL.host(percentEncoded: false)) else {
            throw StudioProblem("De lokale proef vereist een actieve Amsi-server en de expliciete startoptie.")
        }
        let target = folder.appendingPathComponent("idle-evidence.json")
        let (repo, snapshot, weightBytes) = try checkpoint(model.clientSettings.modelSearchRoots)
        var evidence = Evidence(model: repo, revision: snapshot.lastPathComponent)
        let client = try await model.prepareAudioAnalysisServer()
        func sample() async throws -> Memory {
            guard model.isRunning, model.generationConnection() == connection else {
                throw StudioProblem("Server gewijzigd tijdens de geheugenproef.")
            }
            let status: Memory = try await AmsiNetwork.shared.request("memory", connection: connection, timeout: 12)
            guard status.idleTimeoutSeconds == 900 else { throw StudioProblem("De inactiviteitslimiet is geen 15 minuten.") }
            return status
        }

        let cold = try await sample()
        try evidence.record(cold, stage: "before", to: target)
        guard cold.speech == nil, cold.claims.isEmpty else {
            throw StudioProblem("Er is al een spraakmodel geladen. De proef laat het ongemoeid.")
        }
        guard cold.activeCount == 0, cold.pressure == "normal",
              (cold.capacityBytes ?? 0) >= weightBytes + max(1 << 30, weightBytes) else {
            throw StudioProblem("De lokale server is bezig of heeft te weinig vrije ruimte voor de geheugenproef.")
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Amsi MLX idle qualification")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        do {
            let text = try await client.transcribe(audioData: fixture(), fileName: "synthetic.wav",
                                                  model: snapshot.path, language: "nl")
            evidence.transcriptCharacters = text.text.count
        } catch NativAudioTranscriptionError.emptyTranscript {
            // Empty speech is valid here. Only measured memory lifecycle is under test.
            evidence.transcriptCharacters = 0
        } catch NativAudioTranscriptionError.httpStatus(let status, _) {
            throw StudioProblem("Lokale spraakproef geweigerd (HTTP \(status)).")
        }
        let loaded = try await sample()
        try evidence.record(loaded, stage: "loaded", to: target)
        guard let entry = loaded.speech, entry.model == snapshot.lastPathComponent,
              entry.weightsBytes == weightBytes, loaded.claims.count == 1, let claim = loaded.claims.first,
              claim.estimatedBytes == entry.estimatedBytes, claim.estimatedBytes >= weightBytes,
              entry.idleSeconds <= 10 else {
            throw StudioProblem("Het lokale model en zijn geheugenreservering zijn niet samen aangetoond.")
        }
        let started = ContinuousClock.now
        let limit = started.advanced(by: .seconds(975))
        var previous = entry.idleSeconds
        while ContinuousClock.now < limit {
            let delay = previous < 860 ? 30 : previous < 894 ? 3 : 1
            try await Task.sleep(for: .seconds(delay))
            let status = try await sample()
            try evidence.record(status, stage: "observing", to: target)
            if let current = status.speech {
                guard current.model == entry.model, current.idleSeconds >= previous,
                      status.claims.count == 1, status.claims.first?.estimatedBytes == claim.estimatedBytes else {
                    throw StudioProblem("De spraakherkenner is opnieuw gebruikt of vervangen tijdens de proef.")
                }
                previous = current.idleSeconds
                continue
            }
            guard status.claims.isEmpty else { continue }
            guard previous >= 895, started.duration(to: .now) >= .seconds(899 - entry.idleSeconds),
                  status.pressure == "normal" else {
                throw StudioProblem("Het spraakmodel verdween te vroeg of onder geheugendruk.")
            }
            try evidence.record(status, stage: "released", to: target)
            return "Lokale MLX-proef geslaagd · \(repo) · \(claim.estimatedBytes) bytes gereserveerd · na 15 minuten vrijgegeven."
        }
        throw StudioProblem("De spraakherkenner of reservering bleef na 15 minuten en 75 seconden aanwezig.")
    }
}
#endif
