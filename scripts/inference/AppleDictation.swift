// Local comparison for benchmark_dictation.py. Only replay the synthetic Dutch WAVs it supplies.
import AVFAudio
import Darwin
import Foundation
import Speech

@main
struct AppleDictation {
    struct Result: Encodable {
        let transcript: String
        let firstPartialMs: Double?
        let finalMs: Double
        let processPeakRssBytes: Int?
    }

    static func main() async {
        guard #available(macOS 26, *) else { exit(77) }
        guard let locale = await DictationTranscriber.installedLocales.first(where: {
            $0.identifier.replacingOccurrences(of: "-", with: "_") == "nl_NL"
        }) else { exit(77) }
        do {
            let inputs = try JSONDecoder().decode([URL].self, from: FileHandle.standardInput.readDataToEndOfFile())
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            for input in inputs {
                guard input.isFileURL, input.pathExtension == "wav" else { exit(64) }
                let row = try await recognize(input, locale: locale)
                FileHandle.standardOutput.write(try encoder.encode(row) + Data([10]))
            }
        } catch {
            // Avoid exporting local paths or transcription contents in diagnostics.
            FileHandle.standardError.write(Data("SpeechAnalyzer failed with code \((error as NSError).code)\n".utf8))
            exit(1)
        }
    }

    @available(macOS 26, *)
    static func recognize(_ url: URL, locale: Locale) async throws -> Result {
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsedMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
        let audioFile = try AVAudioFile(forReading: url)
        let transcriber = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let results = transcriber.results
        var firstPartialMs: Double?
        var finalText = [String]()
        do {
            try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
            for try await result in results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if result.isFinal {
                    finalText.append(text)
                } else if firstPartialMs == nil {
                    firstPartialMs = elapsedMs()
                }
            }
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
        let finalMs = elapsedMs()
        var usage = rusage()
        let peak = getrusage(RUSAGE_SELF, &usage) == 0 ? usage.ru_maxrss : nil
        return Result(transcript: finalText.joined(separator: " "), firstPartialMs: firstPartialMs,
                      finalMs: finalMs, processPeakRssBytes: peak)
    }
}
