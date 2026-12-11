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

/// Direction for one piece of text.
/// In-pair text is recognized with the recognizer limited to that pair, so a short
/// English word is not reported as some other Latin language. A language outside the
/// pair is reported only when the unconstrained guess is confident.
enum TranslationLanguages {
    /// Reopening the same translation card only needs a new language decision
    /// if the recognition sample or the configured pair changed.
    struct Router {
        private var last: (sample: String, pair: TranslationPair, route: TranslationRoute)?

        mutating func route(for text: String, pair: TranslationPair) -> TranslationRoute {
            let sample = TranslationLanguages.sample(text)
            if let last, last.pair == pair, last.sample == sample { return last.route }
            let route = TranslationLanguages.recognize(sample, pair: pair)
            last = (sample, pair, route)
            return route
        }
    }

    static func languageCode(of identifier: String) -> String {
        Locale.Language(identifier: identifier).languageCode?.identifier ?? identifier
    }

    static func detectedIdentifier(for text: String) -> String? {
        hypothesis(in: text, constrainedTo: nil)?.language
    }

    /// Recognizes `text` and picks a direction for `pair`.
    static func route(for text: String, pair: TranslationPair) -> TranslationRoute {
        recognize(sample(text), pair: pair)
    }

    private static func sample(_ text: String) -> String { String(text.prefix(512)) }

    private static func recognize(_ sample: String, pair: TranslationPair) -> TranslationRoute {
        guard TranslationInput.hasContent(sample) else { return .undetected }
        // Asking for one hypothesis makes its probability 1, so confidence would be useless.
        let open = hypothesis(in: sample, constrainedTo: nil)
        if let open, case .outside = route(detected: open.language, pair: pair), open.confidence >= 0.8 {
            return .outside(detected: open.language)
        }
        guard let limited = hypothesis(in: sample, constrainedTo: [pair.first, pair.second]) else {
            return .undetected
        }
        return route(detected: limited.language, pair: pair)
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
        "检测到\(displayName(of: detected))，当前仅支持\(displayName(of: pair.first))与\(displayName(of: pair.second))互译"
    }

    private struct Guess {
        var language: String
        var confidence: Double
    }

    private static func hypothesis(in text: String, constrainedTo identifiers: [String]?) -> Guess? {
        let recognizer = NLLanguageRecognizer()
        let limiting = identifiers?.isEmpty == false
        if limiting, let identifiers {
            recognizer.languageConstraints = identifiers.map { NLLanguage(rawValue: $0) }
        }
        recognizer.processString(text)
        if let best = recognizer.languageHypotheses(withMaximum: 8).max(by: { $0.value < $1.value }) {
            return Guess(language: best.key.rawValue, confidence: best.value)
        }
        guard let language = recognizer.dominantLanguage else { return nil }
        // No probabilities: an open guess is not confident, a constrained one still names a side.
        return Guess(language: language.rawValue, confidence: limiting ? 1 : 0)
    }
}
