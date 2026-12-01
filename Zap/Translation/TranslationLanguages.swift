import Foundation
import NaturalLanguage

/// The two languages a translation can move between. Default is Simplified Chinese and English.
struct TranslationPair: Codable, Equatable {
    var first: String
    var second: String

    static let `default` = TranslationPair(first: "zh-Hans", second: "en")
}

enum TranslationRoute: Equatable {
    /// Translate along the configured pair. `from` and `to` are the pair's own identifiers.
    case translate(from: String, to: String)
    case outside(detected: String)
    case undetected
}

/// Direction for one piece of text. Detection is whatever `NLLanguageRecognizer` returns.
/// A language matches a side of the pair when the system language code is the same.
enum TranslationLanguages {
    static func languageCode(of identifier: String) -> String {
        Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier
    }

    static func detectedIdentifier(for text: String) -> String? {
        let sample = String(text.prefix(512))
        guard TranslationInput.hasContent(sample) else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        return recognizer.dominantLanguage?.rawValue
    }

    static func route(detected identifier: String?, pair: TranslationPair) -> TranslationRoute {
        guard let identifier, !identifier.isEmpty else { return .undetected }
        let code = languageCode(of: identifier)
        if code == languageCode(of: pair.first) {
            return .translate(from: pair.first, to: pair.second)
        }
        if code == languageCode(of: pair.second) {
            return .translate(from: pair.second, to: pair.first)
        }
        return .outside(detected: identifier)
    }

    static func displayName(of identifier: String) -> String {
        let locale = Locale(identifier: "zh-Hans")
        return locale.localizedString(forIdentifier: identifier)
            ?? locale.localizedString(forLanguageCode: languageCode(of: identifier))
            ?? identifier
    }

    static func pairTitle(_ pair: TranslationPair) -> String {
        "\(displayName(of: pair.first))⇄\(displayName(of: pair.second))"
    }

    static func outsideMessage(detected: String, pair: TranslationPair) -> String {
        "检测到\(displayName(of: detected))，当前语言对是\(pairTitle(pair))"
    }
}
