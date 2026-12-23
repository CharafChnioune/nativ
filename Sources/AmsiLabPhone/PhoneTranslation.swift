import Foundation

/// Keep what the speaker actually said for display and for the same checks the Mac performs.
struct PhoneTranslation {
    let text: String
    let source: String
    let target: String

    var prompt: String {
        let instructions = TranslationInterpreterPrompt.textTranslation(sourceLanguage: source, targetLanguage: target)
        let input = source == "nl" ? Self.clockNotation(text) : text
        return instructions + "\n\n" + input
    }

    // The small model reads Dutch "half vier" as English "half past four". Leave the day period as spoken.
    static func clockNotation(_ text: String) -> String {
        let hours = ["een", "twee", "drie", "vier", "vijf", "zes", "zeven", "acht", "negen", "tien", "elf", "twaalf"]
        return text.replacing(#/(?i)\bhalf\s*(\p{L}+|[0-9]{1,2})\b/#) { match in
            let word = String(match.1).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "nl"))
            guard let hour = Int(word) ?? hours.firstIndex(of: word).map({ $0 + 1 }), (1...12).contains(hour) else {
                return String(match.0)
            }
            return "\(hour == 1 ? 12 : hour - 1):30"
        }
    }

    func checked(_ result: String) throws -> String {
        let translation = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !translation.isEmpty else { throw InvalidTurn() }
        do {
            // Some models and speech recognizers join the two words in "half vier".
            let original = source == "nl" ? Self.clockNotation(text) : text
            let answer = target == "nl" ? Self.clockNotation(translation) : translation
            try TranslationContentGuard().validate(source: original, translation: answer, sourceLanguage: source, targetLanguage: target)
        } catch {
            throw InvalidTurn()
        }
        return translation
    }

    private struct InvalidTurn: LocalizedError {
        var errorDescription: String? {
            String(localized: "The translation may have changed what you said. Please repeat it or choose another model.")
        }
    }
}
