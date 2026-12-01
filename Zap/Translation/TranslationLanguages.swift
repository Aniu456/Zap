import Foundation
import NaturalLanguage

/// Source and target language ids. The system translation popover chooses languages
/// itself; these rules stay so TranslationShortcutTests can keep covering them.
enum TranslationLanguages {
    static func source(for text: String, preference: String) -> String {
        if !preference.isEmpty { return preference }
        let sample = String(text.prefix(512))
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        let detected = recognizer.dominantLanguage
        // Very short Latin identifiers and individual words are often ambiguous.
        if sample.utf8.allSatisfy({ $0 < 128 }), !sample.contains(where: \.isWhitespace),
           detected == nil || (recognizer.languageHypotheses(withMaximum: 1).values.first ?? 0) < 0.8 {
            return "en"
        }
        return detected?.rawValue ?? "en"
    }

    static func target(for source: String, preference: String) -> String {
        if !preference.isEmpty { return preference }
        return Locale.Language(identifier: source).languageCode?.identifier == "zh" ? "en" : "zh-Hans"
    }
}
