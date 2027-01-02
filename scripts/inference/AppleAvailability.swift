import Foundation
import FoundationModels
import Speech
import Translation

// Query the OS only. A supported pair may still require an unapproved download.
if #available(macOS 26, *) {
    var pairs = [String: String]()
    for (from, to) in [("nl", "es"), ("es", "nl"), ("nl", "en"), ("en", "es")] {
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: from), to: Locale.Language(identifier: to))
        pairs["\(from)-\(to)"] = String(describing: status)
    }
    let report: [String: Any] = [
        "os": ProcessInfo.processInfo.operatingSystemVersionString,
        "translation": pairs,
        "speechTranscriber": await SpeechTranscriber.installedLocales.map(\.identifier).sorted(),
        "dictationTranscriber": await DictationTranscriber.installedLocales.map(\.identifier).sorted(),
        "systemLanguageModel": String(describing: SystemLanguageModel.default.availability)
    ]
    let output = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
    print(String(decoding: output, as: UTF8.self))
}
