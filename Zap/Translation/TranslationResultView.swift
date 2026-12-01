import AVFoundation
import NaturalLanguage
import SwiftUI
import Translation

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

@available(macOS 15, *)
struct TranslationResultView: View {
    let text: String
    @AppStorage("zap.translation.source") private var sourcePreference = ""
    @AppStorage("zap.translation.target") private var targetPreference = ""
    @State private var choices: [String] = []
    @State private var voice: AVSpeechSynthesizer?

    var body: some View {
        let source = TranslationLanguages.source(for: text, preference: sourcePreference)
        let target = TranslationLanguages.target(for: source, preference: targetPreference)
        VStack(alignment: .leading, spacing: 12) {
            languagePicker("原文", choice: $sourcePreference, resolved: source)
            languagePicker("译为", choice: $targetPreference, resolved: target)
            Divider()
            LocalTranslation(text: text, source: source, target: target) { result in
                let speaker = voice ?? AVSpeechSynthesizer()
                voice = speaker
                speaker.stopSpeaking(at: .immediate)
                let utterance = AVSpeechUtterance(string: result)
                utterance.voice = AVSpeechSynthesisVoice(language: target)
                speaker.speak(utterance)
            }
            .id([text, source, target])
        }
        .padding()
        .frame(width: 340)
        .task {
            choices = await LanguageAvailability().supportedLanguages.map { $0.minimalIdentifier }
                .sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
        }
        .onDisappear { voice?.stopSpeaking(at: .immediate) }
    }

    private func name(_ id: String) -> String {
        Locale(identifier: "zh-Hans").localizedString(forIdentifier: id) ?? id
    }

    private func languagePicker(_ title: String, choice: Binding<String>, resolved: String) -> some View {
        Picker(title, selection: choice) {
            Text(choice.wrappedValue.isEmpty ? "自动（\(name(resolved))）" : "自动").tag("")
            if !choice.wrappedValue.isEmpty && !choices.contains(choice.wrappedValue) {
                Text(name(choice.wrappedValue)).tag(choice.wrappedValue)
            }
            ForEach(choices, id: \.self) { id in Text(name(id)).tag(id) }
        }
    }
}

@available(macOS 15, *)
private struct LocalTranslation: View {
    let text: String
    let source: String
    let target: String
    let speak: (String) -> Void
    @State private var result: String?
    @State private var failure: String?

    var body: some View {
        if let result {
            ScrollView {
                Text(verbatim: result).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 150)
            HStack {
                Button("复制译文") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(result, forType: .string)
                }
                Button("朗读译文") { speak(result) }
            }
        } else if let failure {
            Text(failure).textSelection(.enabled)
        } else if Locale.Language(identifier: source).minimalIdentifier == Locale.Language(identifier: target).minimalIdentifier {
            ProgressView().task { result = text }
        } else {
            ProgressView("正在翻译…")
                .translationTask(source: Locale.Language(identifier: source), target: Locale.Language(identifier: target)) { session in
                    do {
                        let translated = try await session.translate(text)
                        if !Task.isCancelled { result = translated.targetText }
                    } catch {
                        if !Task.isCancelled { failure = error.localizedDescription }
                    }
                }
        }
    }
}
