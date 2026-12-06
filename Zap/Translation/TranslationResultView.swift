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
    fileprivate private(set) var translateTicket = 0
    private var prepare = false
    private var activeKey: String?
    private lazy var speech = AVSpeechSynthesizer()
    private var speaking: SpeechRole?

    private struct RequestKey: Hashable {
        let text: String
        let source: String
        let target: String
    }

    private let clock = ContinuousClock()
    private var activeRequest: RequestKey?
    private var recent: [RequestKey: (value: String, expiry: ContinuousClock.Instant)] = [:]
    private var performing = Set<Int>()
    private var waiting: [Int: [CheckedContinuation<Void, Never>]] = [:]

    private let languageStatus: (String, String) async -> LanguageAvailability.Status

    init(languageStatus: @escaping (String, String) async -> LanguageAvailability.Status = { from, to in
        await LanguageAvailability().status(from: Locale.Language(identifier: from), to: Locale.Language(identifier: to))
    }) {
        self.languageStatus = languageStatus
    }

    func isProcessing(text: String, route: TranslationRoute) -> Bool {
        guard case .translate(let from, let to) = route,
              activeRequest == RequestKey(text: text, source: from, target: to) else { return false }
        return phase == .checking || phase == .preparing || phase == .running
    }

    enum SpeechRole {
        case source
        case target
    }

    func stopSpeech() {
        guard speaking != nil else { return }
        speech.stopSpeaking(at: .immediate)
        speaking = nil
    }

    func toggleSpeech(_ text: String, language: String, role: SpeechRole) {
        if speaking == role, speech.isSpeaking {
            stopSpeech()
            return
        }
        stopSpeech()
        speaking = role
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        speech.speak(utterance)
    }

    func submit(text: String, route: TranslationRoute, pair: TranslationPair) {
        stopSpeech()
        self.pair = pair
        guard !isProcessing(text: text, route: route) else { return }
        request += 1
        token += 1
        original = text
        activeRequest = nil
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
            let key = RequestKey(text: text, source: from, target: to)
            activeRequest = key
            let now = clock.now
            recent = recent.filter { $0.value.expiry > now }
            if let cached = recent[key] {
                phase = .result(cached.value)
                return
            }
            phase = .checking
            Task { await self.resolve(id: id, from: from, to: to) }
        }
    }

    func download() {
        prepare = true
        phase = .preparing
        arm()
    }

    func perform(_ session: TranslationSession, ticket: Int? = nil) async {
        await perform(ticket: ticket, prepareModels: { try await session.prepareTranslation() }) { text in
            try await session.translate(text).targetText
        }
    }

    func perform(ticket: Int? = nil, prepareModels: () async throws -> Void = {},
                 translate: (String) async throws -> String) async {
        let id = ticket ?? translateTicket
        if performing.contains(id) {
            await withCheckedContinuation { waiting[id, default: []].append($0) }
        }
        guard id == request, !Task.isCancelled, phase == .running || phase == .preparing,
              !performing.contains(id), let key = activeRequest, !key.text.isEmpty else { return }
        performing.insert(id)
        defer {
            performing.remove(id)
            waiting.removeValue(forKey: id)?.forEach { $0.resume() }
        }
        let shouldPrepare = prepare
        do {
            if shouldPrepare {
                try await prepareModels()
                guard id == request else { return }
            }
            let translated = try await translate(key.text)
            let value = translated.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                if recent.count >= 32, let oldest = recent.min(by: { $0.value.expiry < $1.value.expiry }) {
                    recent.removeValue(forKey: oldest.key)
                }
                recent[key] = (value, clock.now.advanced(by: .seconds(120)))
            }
            guard id == request else { return }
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
        let status = await languageStatus(from, to)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            content
        }
        .padding(16)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .environment(\.locale, Locale(identifier: "zh-Hans-SG"))
        .translationTask(engine.configuration) { [ticket = engine.translateTicket] session in
            await engine.perform(session, ticket: ticket)
        }
        .onChange(of: engine.token) { _, _ in engine.stopSpeech() }
        .onDisappear { engine.stopSpeech() }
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

    private func speakButton(_ text: String, language: String, role: TranslationEngine.SpeechRole) -> some View {
        Button {
            engine.toggleSpeech(text, language: language, role: role)
        } label: {
            Label("朗读", systemImage: "speaker.wave.2")
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(!TranslationInput.hasContent(text))
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
