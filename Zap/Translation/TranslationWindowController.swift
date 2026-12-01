import AppKit
import SwiftUI
import Translation

extension L10n {
    static let appleTranslate = "Apple 翻译（Beta）"
    static let translationInput = "输入或粘贴要翻译的文本"
    static let languageSettings = "打开「语言与地区」"
    static let languageGuide = "离线翻译前，请在「系统设置 → 通用 → 语言与地区 → 翻译语言」下载原文和译文所用的两种语言。"
    static let translate = "翻译"
}

@available(macOS 14.4, *)
@MainActor
final class TranslationWindowController: NSObject, NSWindowDelegate {
    static let shared = TranslationWindowController()
    private var panel: NSPanel?
    private var host: NSHostingController<TranslationEditorSession>?

    @objc func show() {
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        NSApp.activate()
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: TranslationEditorSession())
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
        host?.rootView = TranslationEditorSession()
    }
}

// Give each opening its own editor, undo stack and system popover.
@available(macOS 14.4, *)
private struct TranslationEditorSession: View {
    private let id = UUID()

    var body: some View { TranslationInputView().id(id) }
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
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.translationInput)
            TextEditor(text: $text)
                .font(.body)
                .focused($editing)
                .accessibilityLabel(L10n.translationInput)
                .border(.secondary.opacity(0.3))
                .translationPresentation(isPresented: $isPresented, text: submittedText)
            HStack {
                Button(L10n.paste) {
                    if let value = NSPasteboard.general.string(forType: .string) {
                        text = value
                    } else {
                        NSSound.beep()
                    }
                    editing = true
                }
                Spacer()
                Button(L10n.translate) {
                    submittedText = text
                    isPresented = true
                }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!TranslationInput.hasContent(text))
            }
            Divider()
            Text(L10n.languageGuide)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link(L10n.languageSettings, destination: URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")!)
        }
        .padding(14)
        .frame(width: 360, height: 255)
        .onAppear { editing = true }
    }
}
