import AppKit
import AVFoundation
import SwiftUI
import Translation

/// Content of a system popover. The popover supplies the material, arrow, and anchor.
/// TranslationSession is given the pair explicitly, which the system popover cannot accept.
@available(macOS 15, *)
struct TranslationResultView: View {
    let text: String
    let from: String
    let to: String
    @State private var phase: TranslationPhase = .checking
    @State private var voice: AVSpeechSynthesizer?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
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
        case .needsDownload:
            notice(L10n.translationNeedsDownload(
                TranslationLanguages.displayName(of: from),
                TranslationLanguages.displayName(of: to)
            ))
            Button(L10n.translationDownload) { phase = .running(prepare: true) }
                .controlSize(.small)
        case .unsupported:
            notice(L10n.translationUnsupported(
                TranslationLanguages.displayName(of: from),
                TranslationLanguages.displayName(of: to)
            ))
        case .running(let prepare):
            ProgressView(prepare ? L10n.translationPreparing : L10n.translationWorking)
                .frame(maxWidth: .infinity, alignment: .leading)
                .translationTask(
                    source: Locale.Language(identifier: from),
                    target: Locale.Language(identifier: to)
                ) { session in
                    await run(session, prepare: prepare)
                }
        case .result(let value):
            Text("\(TranslationLanguages.displayName(of: from)) → \(TranslationLanguages.displayName(of: to))")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(verbatim: text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: value)
                .font(.title3)
                .textSelection(.enabled)
                .lineLimit(8)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 14) {
                Spacer(minLength: 0)
                Button { copy(value) } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
                Button { speak(value) } label: {
                    Label("朗读", systemImage: "speaker.wave.2")
                }
            }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(.secondary)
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

    private func resolve() async {
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: from),
            to: Locale.Language(identifier: to)
        )
        switch status {
        case .installed:
            phase = .running(prepare: false)
        case .supported:
            phase = .needsDownload
        case .unsupported:
            phase = .unsupported
        @unknown default:
            phase = .unsupported
        }
    }

    private func run(_ session: TranslationSession, prepare: Bool) async {
        do {
            if prepare {
                try await session.prepareTranslation()
            }
            let translated = try await session.translate(text)
            if Task.isCancelled { return }
            let value = translated.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            phase = value.isEmpty ? .failed(L10n.translationFailed) : .result(value)
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            if prepare {
                phase = .needsDownload
                return
            }
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            phase = .failed(message.isEmpty ? L10n.translationFailed : message)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func speak(_ value: String) {
        let speaker = voice ?? AVSpeechSynthesizer()
        voice = speaker
        speaker.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: value)
        utterance.voice = AVSpeechSynthesisVoice(language: to)
        speaker.speak(utterance)
    }
}

private enum TranslationPhase {
    case checking
    case needsDownload
    case unsupported
    case running(prepare: Bool)
    case result(String)
    case failed(String)
}
