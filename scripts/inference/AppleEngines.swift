import Foundation
import FoundationModels
import Translation

// Benchmark-only, local process. The system owns the weights and backend placement.
struct Trial: Codable {
    let source: String?
    let target: String?
    let text: String
}

enum Missing: Error { case assets, platform, language }

@available(macOS 26, *)
@MainActor
final class LocalModels {
    private var sessions = [String: TranslationSession]()

    func measure(_ request: Trial) async throws -> [String: Any] {
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
        if let source = request.source, let target = request.target {
            guard ["nl-es", "es-nl"].contains(source + "-" + target) else { throw Missing.language }
            if sessions[source] == nil {
                let from = Locale.Language(identifier: source)
                let to = Locale.Language(identifier: target)
                guard await LanguageAvailability().status(from: from, to: to) == .installed else {
                    throw Missing.assets
                }
                sessions[source] = TranslationSession(installedSource: from, target: to)
            }
            guard let session = sessions[source] else { throw Missing.assets }
            let response = try await session.translate(request.text)
            return ["ms": elapsed(), "text": response.targetText, "provider": "Translation"]
        }
        guard request.source == nil, request.target == nil else { throw Missing.language }
        guard SystemLanguageModel.default.isAvailable else { throw Missing.assets }
        let session = LanguageModelSession(model: SystemLanguageModel.default)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 192)
        var text = ""
        var frames = [Double]()
        for try await part in session.streamResponse(to: request.text, options: options) {
            if !part.content.isEmpty && part.content != text { frames.append(elapsed()) }
            text = part.content
        }
        return ["text": text, "ms": elapsed(), "frames_ms": frames, "provider": "SystemLanguageModel"]
    }
}

if #available(macOS 26, *) {
    let models = LocalModels()
    while let line = readLine() {
        var result: [String: Any]
        do {
            result = try await models.measure(JSONDecoder().decode(Trial.self, from: Data(line.utf8)))
        } catch {
            result = ["error": String(describing: type(of: error)), "code": (error as NSError).code]
        }
        let output = try JSONSerialization.data(withJSONObject: result)
        FileHandle.standardOutput.write(output + Data([10]))
    }
} else {
    throw Missing.platform
}
