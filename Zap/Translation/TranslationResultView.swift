import AppKit
import AVFoundation
import SwiftUI
import Translation

/// One session per direction. The same configuration is invalidated for a new string,
/// so the system reuses the TranslationSession instead of building another.
@available(macOS 15, *)
@MainActor
final class TranslationEngine: ObservableObject {
    static let shared = TranslationEngine()

    @Published private(set) var phase: TranslationCardPhase = .idle
    @Published private(set) var configuration: TranslationSession.Configuration?
    @Published private(set) var token = 0
    private(set) var original = ""
    private(set) var source = ""
    private(set) var target = ""
    private(set) var pair = TranslationPair.default

    private var configurations: [String: TranslationSession.Configuration] = [:]
    private var request = 0
    private var translateTicket = 0
    private var prepare = false
    private var activeKey: String?

    func submit(text: String, route: TranslationRoute, pair: TranslationPair) {
        request += 1
        token += 1
        original = text
        self.pair = pair
        let id = request
        switch route {
        case .outside(let detected):
            phase = .outside(detected)
        case .undetected:
            phase = .undetected
        case .translate(let from, let to):
            source = from
            target = to
            prepare = false
            phase = .checking
            Task { await self.resolve(id: id, from: from, to: to) }
        }
    }

    func download() {
        prepare = true
        phase = .preparing
        arm()
    }

    func perform(_ session: TranslationSession) async {
        let id = translateTicket
        let text = original
        let shouldPrepare = prepare
        guard !text.isEmpty else { return }
        do {
            if shouldPrepare {
                try await session.prepareTranslation()
                guard id == request else { return }
            }
            let translated = try await session.translate(text)
            guard id == request else { return }
            let value = translated.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            phase = value.isEmpty ? .failed(L10n.translationFailed) : .result(value)
        } catch {
            guard id == request else { return }
            if Task.isCancelled || error is CancellationError { return }
            if shouldPrepare {
                phase = .needsDownload
                return
            }
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            phase = .failed(message.isEmpty ? L10n.translationFailed : message)
        }
    }

    private func resolve(id: Int, from: String, to: String) async {
        let status = await LanguageAvailability().status(
            from: Locale.Language(identifier: from),
            to: Locale.Language(identifier: to)
        )
        guard id == request else { return }
        switch status {
        case .installed:
            prepare = false
            phase = .running
            arm()
        case .supported:
            phase = .needsDownload
        case .unsupported:
            phase = .unsupported
        @unknown default:
            phase = .unsupported
        }
    }

    /// Reuses the configuration for this direction. A different direction switches sessions.
    private func arm() {
        let key = source + "\n" + target
        translateTicket = request
        if var existing = configurations[key] {
            let switching = activeKey != key
            if !switching { existing.invalidate() }
            configurations[key] = existing
            activeKey = key
            configuration = existing
        } else {
            let created = TranslationSession.Configuration(
                source: Locale.Language(identifier: source),
                target: Locale.Language(identifier: target)
            )
            configurations[key] = created
            activeKey = key
            configuration = created
        }
    }
}

enum TranslationCardPhase: Equatable {
    case idle
    case checking
    case outside(String)
    case undetected
    case needsDownload
    case unsupported
    case preparing
    case running
    case result(String)
    case failed(String)
}

@available(macOS 15, *)
struct TranslationResultView: View {
    @ObservedObject private var engine = TranslationEngine.shared
    @State private var voice: AVSpeechSynthesizer?
    @State private var speaking: SpeechRole?

    private enum SpeechRole {
        case source
        case target
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .environment(\.locale, Locale(identifier: "zh-Hans-SG"))
        .translationTask(engine.configuration) { session in
            await engine.perform(session)
        }
        .onChange(of: engine.token) { _, _ in stopSpeech() }
        .onDisappear { stopSpeech() }
    }

    @ViewBuilder
    private var content: some View {
        switch engine.phase {
        case .idle:
            EmptyView()
        case .outside(let detected):
            notice(TranslationLanguages.outsideMessage(detected: detected, pair: engine.pair))
            changePair
        case .undetected:
            notice("\(L10n.translationUndetected)当前仅支持\(TranslationLanguages.displayName(of: engine.pair.first))与\(TranslationLanguages.displayName(of: engine.pair.second))互译")
            changePair
        default:
            sourceBlock
            Divider()
            targetBlock
        }
    }

    private var sourceBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(TranslationLanguages.displayName(of: engine.source))
                .font(.subheadline.weight(.semibold))
            fitting(engine.original, font: .body)
                .foregroundStyle(.secondary)
            HStack {
                Spacer(minLength: 0)
                speakButton(engine.original, language: engine.source, role: .source)
            }
        }
    }

    @ViewBuilder
    private var targetBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(TranslationLanguages.displayName(of: engine.target))
                .font(.subheadline.weight(.semibold))
            switch engine.phase {
            case .preparing:
                ProgressView(L10n.translationPreparing)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .checking, .running:
                ProgressView(L10n.translationWorking)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .needsDownload:
                notice(L10n.translationNeedsDownload(
                    TranslationLanguages.displayName(of: engine.source),
                    TranslationLanguages.displayName(of: engine.target)
                ))
                Button(L10n.translationDownload) { engine.download() }
                    .controlSize(.small)
            case .unsupported:
                notice(L10n.translationUnsupported(
                    TranslationLanguages.displayName(of: engine.source),
                    TranslationLanguages.displayName(of: engine.target)
                ))
            case .failed(let message):
                notice(message)
            case .result(let value):
                fitting(value, font: .title3)
                HStack(spacing: 16) {
                    Spacer(minLength: 0)
                    speakButton(value, language: engine.target, role: .target)
                    Button { copy(value) } label: {
                        Label("复制", systemImage: "doc.on.doc")
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
            default:
                EmptyView()
            }
        }
    }

    private var changePair: some View {
        Button(L10n.translationChangePair) {
            SettingsWindowController.shared.show()
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Short text stays at its own height. Longer text scrolls instead of being clipped.
    private func fitting(_ text: String, font: Font) -> some View {
        ViewThatFits(in: .vertical) {
            paragraph(text, font: font)
            ScrollView { paragraph(text, font: font) }
                .frame(height: 120)
        }
    }

    private func paragraph(_ text: String, font: Font) -> some View {
        Text(verbatim: text)
            .font(font)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func speakButton(_ text: String, language: String, role: SpeechRole) -> some View {
        Button {
            toggleSpeech(text, language: language, role: role)
        } label: {
            Label("朗读", systemImage: "speaker.wave.2")
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(!TranslationInput.hasContent(text))
    }

    private func toggleSpeech(_ text: String, language: String, role: SpeechRole) {
        let speaker = voice ?? AVSpeechSynthesizer()
        voice = speaker
        if speaking == role, speaker.isSpeaking {
            speaker.stopSpeaking(at: .immediate)
            speaking = nil
            return
        }
        speaker.stopSpeaking(at: .immediate)
        speaking = role
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        speaker.speak(utterance)
    }

    private func stopSpeech() {
        voice?.stopSpeaking(at: .immediate)
        speaking = nil
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
