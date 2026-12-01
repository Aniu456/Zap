import AppKit
import AVFoundation
import SwiftUI
import Translation

/// Translation card for macOS 15+. The system popover cannot be told which language pair to use,
/// so this view asks TranslationSession directly and always shows a message when it cannot translate.
@available(macOS 15, *)
struct TranslationResultView: View {
    let text: String
    let pair: TranslationPair
    @State private var phase: TranslationPhase = .checking
    @State private var voice: AVSpeechSynthesizer?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .task(id: text) { await resolve() }
        .onDisappear { voice?.stopSpeaking(at: .immediate) }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .checking:
            ProgressView(L10n.translationWorking)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .outside(let detected):
            notice(TranslationLanguages.outsideMessage(detected: detected, pair: pair))
            changePairButton
        case .undetected:
            notice("\(L10n.translationUndetected)当前语言对是\(TranslationLanguages.pairTitle(pair))。")
            changePairButton
        case .needsDownload(let from, let to):
            notice(L10n.translationNeedsDownload(
                TranslationLanguages.displayName(of: from),
                TranslationLanguages.displayName(of: to)
            ))
            Button(L10n.translationDownload) {
                phase = .running(from: from, to: to, prepare: true)
            }
        case .unsupported:
            notice(L10n.translationUnsupported(
                TranslationLanguages.displayName(of: pair.first),
                TranslationLanguages.displayName(of: pair.second)
            ))
            changePairButton
        case .running(let from, let to, let prepare):
            TranslationRun(text: text, from: from, to: to, prepare: prepare) { phase = $0 }
        case .result(let value, let from, let to):
            Text("\(TranslationLanguages.displayName(of: from)) → \(TranslationLanguages.displayName(of: to))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: value)
                .font(.title3)
                .textSelection(.enabled)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack {
                Spacer(minLength: 0)
                Button("复制") { copy(value) }
                Button("朗读") { speak(value, language: to) }
            }
            .controlSize(.small)
        case .failed(let message):
            notice(message)
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var changePairButton: some View {
        Button(L10n.translationChangePair) {
            SettingsWindowController.shared.show()
        }
    }

    private func resolve() async {
        switch TranslationLanguages.route(detected: TranslationLanguages.detectedIdentifier(for: text), pair: pair) {
        case .undetected:
            phase = .undetected
        case .outside(let detected):
            phase = .outside(detected)
        case .translate(let from, let to):
            let status = await LanguageAvailability().status(
                from: Locale.Language(identifier: from),
                to: Locale.Language(identifier: to)
            )
            switch status {
            case .installed:
                phase = .running(from: from, to: to, prepare: false)
            case .supported:
                phase = .needsDownload(from: from, to: to)
            case .unsupported:
                phase = .unsupported
            @unknown default:
                phase = .unsupported
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func speak(_ value: String, language: String) {
        let speaker = voice ?? AVSpeechSynthesizer()
        voice = speaker
        speaker.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: value)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        speaker.speak(utterance)
    }
}

private enum TranslationPhase {
    case checking
    case outside(String)
    case undetected
    case needsDownload(from: String, to: String)
    case unsupported
    case running(from: String, to: String, prepare: Bool)
    case result(String, from: String, to: String)
    case failed(String)
}

@available(macOS 15, *)
private struct TranslationRun: View {
    let text: String
    let from: String
    let to: String
    let prepare: Bool
    let finish: (TranslationPhase) -> Void

    var body: some View {
        ProgressView(prepare ? L10n.translationPreparing : L10n.translationWorking)
            .frame(maxWidth: .infinity, alignment: .leading)
            .translationTask(
                source: Locale.Language(identifier: from),
                target: Locale.Language(identifier: to)
            ) { session in
                await run(session)
            }
    }

    private func run(_ session: TranslationSession) async {
        do {
            if prepare {
                try await session.prepareTranslation()
            }
            let translated = try await session.translate(text)
            if Task.isCancelled { return }
            let value = translated.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            finish(value.isEmpty ? .failed(L10n.translationFailed) : .result(value, from: from, to: to))
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            if prepare {
                finish(.needsDownload(from: from, to: to))
                return
            }
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            finish(.failed(message.isEmpty ? L10n.translationFailed : message))
        }
    }
}
