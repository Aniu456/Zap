import AppKit
import AVFoundation
import NaturalLanguage
import SwiftUI
import Translation

extension L10n {
    static let appleTranslate = "Apple 翻译（Beta）"
    static let translationInput = "输入或粘贴要翻译的文本"
    static let languageSettings = "打开「语言与地区」"
    static let languageGuide = "离线翻译前，请在「系统设置 → 通用 → 语言与地区 → 翻译语言」下载两种语言。要始终在本机翻译，请开启「设备端模式」。"
    static let translate = "翻译 ⌘↩"
}

@available(macOS 14.4, *)
@MainActor
final class TranslationWindowController: NSObject, NSWindowDelegate {
    static let shared = TranslationWindowController()
    private var panel: NSPanel?
    private var host: NSHostingController<TranslationEditorSession>?

    private var selectionTask: Task<Void, Never>?

    func translateSelection() {
        selectionTask?.cancel()
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { show(); return }
        let pid = app.processIdentifier
        selectionTask = Task {
            let selected = await Task.detached(priority: .userInitiated) {
                SelectedTextReader.selection(in: pid)
            }.value
            guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            present(selected: selected, attemptedSelection: true)
        }
    }

    @objc func show() {
        selectionTask?.cancel()
        present(selected: nil, attemptedSelection: false)
    }

    private func present(selected: String?, attemptedSelection: Bool) {
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        NSApp.activate()
        if let panel {
            if selected != nil || (attemptedSelection && !panel.isVisible) {
                host?.rootView = TranslationEditorSession(selected: selected, attemptedSelection: attemptedSelection)
            }
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: TranslationEditorSession(selected: selected, attemptedSelection: attemptedSelection))
        self.host = host
        let panel = NSPanel(contentViewController: host)
        panel.title = L10n.appleTranslate
        panel.styleMask = [.titled, .closable, .utilityWindow]
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        self.panel = panel
        panel.center()
        panel.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        selectionTask?.cancel()
        host?.rootView = TranslationEditorSession()
    }
}

// Give each opening its own editor, undo stack and system popover.
@available(macOS 14.4, *)
private struct TranslationEditorSession: View {
    private let id = UUID()

    var selected: String? = nil
    var attemptedSelection = false

    var body: some View {
        TranslationInputView(selected: selected, attemptedSelection: attemptedSelection).id(id)
    }
}

enum TranslationInput {
    static func hasContent(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        let whitespace = CharacterSet.whitespacesAndNewlines
        if !whitespace.contains(first) { return true }
        return !text.trimmingCharacters(in: whitespace).isEmpty
    }
}

@available(macOS 14.4, *)
private struct TranslationInputView: View {
    @State private var text = ""
    @State private var submittedText = ""
    @State private var isPresented = false
    @State private var voice: AVSpeechSynthesizer?
    @FocusState private var editing: Bool
    @ObservedObject private var access = AccessibilityPermission.shared
    let selected: String?
    let attemptedSelection: Bool

    init(selected: String?, attemptedSelection: Bool) {
        self.selected = selected
        self.attemptedSelection = attemptedSelection
        _text = State(initialValue: selected ?? "")
        _submittedText = State(initialValue: selected ?? "")
    }

    private var editor: some View {
        TextEditor(text: $text)
            .font(.body)
            .focused($editing)
            .accessibilityLabel(L10n.translationInput)
            .border(.secondary.opacity(0.3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.translationInput)
            if #available(macOS 15, *) {
                editor.popover(isPresented: $isPresented) {
                    TranslationResultView(text: submittedText)
                }
            } else {
                editor.translationPresentation(isPresented: $isPresented, text: submittedText)
            }
            HStack {
                Button(L10n.paste) {
                    if let value = NSPasteboard.general.string(forType: .string) {
                        text = value
                    } else {
                        NSSound.beep()
                    }
                    editing = true
                }
                Button("朗读原文") {
                    let speaker = voice ?? AVSpeechSynthesizer()
                    voice = speaker
                    speaker.stopSpeaking(at: .immediate)
                    let utterance = AVSpeechUtterance(string: text)
                    if let language = NLLanguageRecognizer.dominantLanguage(for: String(text.prefix(256))) {
                        utterance.voice = AVSpeechSynthesisVoice(language: language.rawValue)
                    }
                    speaker.speak(utterance)
                }
                .disabled(!TranslationInput.hasContent(text))
                Spacer()
                Button(L10n.translate) {
                    submittedText = text
                    isPresented = true
                }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!TranslationInput.hasContent(text))
            }
            Text("⌘C 复制　⌘V 粘贴　⌘A 全选")
                .font(.caption)
                .foregroundStyle(.secondary)
            if !access.isTrusted {
                Button("允许读取其他应用的选中文字…") { access.requestAccess() }
            } else if attemptedSelection && selected == nil {
                Text("未读到选中文字，可复制后按 ⌘V 粘贴。").font(.caption)
            }
            Divider()
            Text(L10n.languageGuide)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link(L10n.languageSettings, destination: URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")!)
        }
        .padding(14)
        .frame(width: 360, height: 305)
        .onAppear { editing = true }
        .onDisappear { voice?.stopSpeaking(at: .immediate) }
        .task {
            guard selected != nil else { return }
            await Task.yield()
            if !Task.isCancelled { isPresented = true }
        }
    }
}
