import AppKit
import Carbon
import Combine
import SwiftUI
import Translation

extension L10n {
    static let appleTranslate = "Apple 翻译（Beta）"
    static let translationInput = "输入要翻译的文字，按 ↩ 翻译"
    static let translationHint = "按 ↩ 翻译"
    static let translationGrantAccess = "允许读取其他应用的选中文字…"
    static let translationChangePair = "更改语言对"
    static let translationDownload = "下载"
    static let translationSection = "翻译 Beta"
    static let translationLanguageA = "语言 A"
    static let translationLanguageB = "语言 B"
    static let translationDownloaded = "已下载"
    static let translationRestorePair = "恢复默认"
    static let translationPairFooter = "自动识别输入语言，在两种语言之间双向翻译。"
    static let translationUndetected = "无法识别这段文字的语言。"
    static let translationWorking = "正在翻译…"
    static let translationPreparing = "正在准备语言…"
    static let translationFailed = "无法翻译这段文字。"
    static func translationNeedsDownload(_ first: String, _ second: String) -> String {
        "需要下载\(first)和\(second)后才能翻译。"
    }
    static func translationUnsupported(_ first: String, _ second: String) -> String {
        "系统不能在\(first)和\(second)之间翻译。"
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

/// One reused anchor panel. macOS 15+ shows a system popover whose content is translated
/// with an explicit language pair. macOS 14.4 uses the system translation popover.
@available(macOS 14.4, *)
@MainActor
final class TranslationWindowController: NSObject, ObservableObject, NSPopoverDelegate {
    static let shared = TranslationWindowController()

    @Published fileprivate private(set) var focusToken = 0
    @Published fileprivate private(set) var anchorToken = 0

    private var panel: TranslationPanel?
    private var chrome: NSView?
    private var host: ClearHostingView<TranslationSessionView>?
    private var selectionTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var generation = UUID()
    private var mode: Mode = .idle
    private var presented = false
    private var composerText = ""
    private var lastComposerHeight: CGFloat?
    private var router = TranslationLanguages.Router()
    private var card: NSPopover?
    private var closingCard = false
    /// Kept for the life of the process so the translation session is not rebuilt every popover.
    private var cardHostStorage: NSViewController?
    private var cardSizeObservation: NSKeyValueObservation?

    private enum Mode: Equatable {
        case idle
        case compose
        case prompt
        case popover
    }

    func translateSelection() {
        selectionTask?.cancel()
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            show()
            return
        }
        let pid = app.processIdentifier
        let mouse = NSEvent.mouseLocation
        selectionTask = Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                SelectedTextReader.selection(in: pid)
            }.value
            guard let self, !Task.isCancelled,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            if let snapshot {
                self.presentPopover(text: snapshot.text, anchor: self.anchorRect(for: snapshot.axBounds, mouse: mouse))
            } else {
                self.presentComposer(mouse: mouse)
            }
        }
    }

    @objc func show() {
        selectionTask?.cancel()
        presentComposer(mouse: NSEvent.mouseLocation)
    }

    /// Hides the panel without activating another app. Used when Zap resigns or another Zap surface opens.
    func dismiss() {
        hide(returnFocus: false)
    }

    fileprivate func dismissFromKeyboard() {
        hide(returnFocus: true)
    }

    fileprivate func dismissForAccessibilityPrompt() {
        hide(returnFocus: false)
        AccessibilityPermission.shared.requestAccess()
    }

    fileprivate func shouldPresentPopover(_ generation: UUID, after ticket: Int) -> Bool {
        guard presented, generation == self.generation, anchorToken == ticket else { return false }
        if case .popover = mode { return true }
        return false
    }

    fileprivate func popoverDidDismiss(_ generation: UUID) {
        guard presented, generation == self.generation, case .popover = mode else { return }
        hide(returnFocus: true)
    }

    func popoverDidClose(_ notification: Notification) {
        guard !closingCard, presented else { return }
        hide(returnFocus: true)
    }

    fileprivate func noteComposerText(_ value: String, generation: UUID) {
        guard generation == self.generation, case .compose = mode else { return }
        composerText = value
    }

    private func presentComposer(mouse: CGPoint) {
        closeCard()
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        let generation = UUID()
        self.generation = generation
        mode = .compose
        let panel = ensurePanel()
        panel.ignoresMouseEvents = false
        panel.hasShadow = true
        host?.rootView = TranslationSessionView(kind: .compose(generation: generation), generation: generation)
        composerText = ""
        placeComposer(mouse: mouse)
        reveal(panel, generation: generation) { [weak self] panel in
            guard let self else { return }
            self.adjustFittedHeight()
            // makeKey on the same turn as installing the hosting view throws on newer AppKit.
            panel.makeKey()
            self.focusToken &+= 1
        }
    }

    private func presentPopover(text: String, anchor: CGRect) {
        guard TranslationInput.hasContent(text) else { return }
        let pair = SettingsStore.shared.translationPair
        let route = router.route(for: text, pair: pair)
        if #available(macOS 15, *), !Self.useSystemPopover {
            presentCard(text: text, route: route, pair: pair, anchor: anchor)
            return
        }
        switch route {
        case .undetected:
            presentPrompt(.undetected(pair), near: anchor)
        case .outside(let detected):
            presentPrompt(.outside(detected: detected, pair: pair), near: anchor)
        case .translate:
            presentSystemTranslation(text: text, anchor: anchor)
        }
    }

    /// Hidden. Defaults to false. Set `zap.translation.useSystemPopover` to use `.translationPresentation` on macOS 15+.
    private static var useSystemPopover: Bool {
        UserDefaults.standard.bool(forKey: "zap.translation.useSystemPopover")
    }

    /// macOS 14.4 has no TranslationSession, so this is the system popover.
    private func presentSystemTranslation(text: String, anchor: CGRect) {
        closeCard()
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        let generation = UUID()
        self.generation = generation
        mode = .popover
        let panel = ensurePanel()
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        let ticket = anchorToken &+ 1
        host?.rootView = TranslationSessionView(
            kind: .system(text: text, presentAfter: ticket),
            generation: generation
        )
        apply(anchor)
        reveal(panel, generation: generation) { [weak self] panel in
            guard let self else { return }
            panel.makeKey()
            panel.ignoresMouseEvents = true
            self.anchorToken = ticket
        }
    }

    @available(macOS 15, *)
    private func presentCard(text: String, route: TranslationRoute, pair: TranslationPair, anchor: CGRect) {
        if card?.isShown == true, TranslationEngine.shared.isProcessing(text: text, route: route) {
            TranslationEngine.shared.submit(text: text, route: route, pair: pair)
            apply(anchor)
            return
        }
        closeCard()
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        TranslationEngine.shared.submit(text: text, route: route, pair: pair)
        let generation = UUID()
        self.generation = generation
        mode = .popover
        let panel = ensurePanel()
        panel.ignoresMouseEvents = false
        panel.hasShadow = false
        host?.rootView = TranslationSessionView(kind: .idle, generation: generation)
        apply(anchor)
        reveal(panel, generation: generation) { [weak self] panel in
            guard let self else { return }
            let positioning: NSView
            if let chrome = self.chrome {
                positioning = chrome
            } else if let host = self.host {
                positioning = host
            } else {
                return
            }
            panel.makeKey()
            self.showCard(relativeTo: positioning)
            panel.ignoresMouseEvents = true
        }
    }

    @available(macOS 15, *)
    private func showCard(relativeTo anchor: NSView) {
        let content = ensureCardHost()
        let popover = card ?? NSPopover()
        popover.contentViewController = content
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        card = popover
        content.view.layoutSubtreeIfNeeded()
        let fitted = content.view.fittingSize
        popover.contentSize = NSSize(
            width: max(fitted.width, 300),
            height: min(max(fitted.height, 80), 520)
        )
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    @available(macOS 15, *)
    private func ensureCardHost() -> NSHostingController<TranslationResultView> {
        if let existing = cardHostStorage as? NSHostingController<TranslationResultView> {
            return existing
        }
        let content = NSHostingController(rootView: TranslationResultView())
        content.sizingOptions = .preferredContentSize
        cardSizeObservation = content.observe(\.preferredContentSize, options: [.new]) { [weak self] _, change in
            let size = change.newValue ?? .zero
            Task { @MainActor in
                guard let self, size.width > 40, size.height > 40 else { return }
                self.card?.contentSize = NSSize(width: max(size.width, 280), height: min(size.height, 520))
            }
        }
        cardHostStorage = content
        return content
    }

    private func closeCard() {
        guard let card, card.isShown else { return }
        if #available(macOS 15, *) {
            TranslationEngine.shared.stopSpeech()
        }
        closingCard = true
        card.close()
        closingCard = false
    }

    private func presentPrompt(_ prompt: TranslationPrompt, near anchor: CGRect) {
        closeCard()
        if PaletteController.shared.isPresented { PaletteController.shared.hide() }
        let generation = UUID()
        self.generation = generation
        mode = .prompt
        let panel = ensurePanel()
        panel.ignoresMouseEvents = false
        panel.hasShadow = true
        host?.rootView = TranslationSessionView(kind: .prompt(prompt), generation: generation)
        place(size: CGSize(width: 320, height: 96), near: CGPoint(x: anchor.midX, y: anchor.midY))
        reveal(panel, generation: generation) { [weak self] panel in
            self?.adjustFittedHeight()
            panel.makeKey()
        }
    }

    private func reveal(_ panel: TranslationPanel, generation: UUID, then: @escaping (TranslationPanel) -> Void) {
        presented = true
        if !NSApp.isActive { NSApp.activate() }
        panel.orderFrontRegardless()
        installKeyMonitor()
        // The click that opened the panel (menu item) is still in flight. Watch later clicks only.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, let panel, self.presented, self.generation == generation else { return }
            self.installClickMonitors()
            then(panel)
        }
    }

    private func hide(returnFocus: Bool) {
        selectionTask?.cancel()
        selectionTask = nil
        guard presented else { return }
        presented = false
        mode = .idle
        generation = UUID()
        composerText = ""
        panel?.ignoresMouseEvents = false
        if #available(macOS 15, *) {
            TranslationEngine.shared.stopSpeech()
        }
        closeCard()
        removeMonitors()
        host?.rootView = TranslationSessionView(kind: .idle, generation: generation)
        panel?.orderOut(nil)
        guard returnFocus else { return }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              let target = FrontmostTracker.shared.targetApp() else { return }
        NSApp.yieldActivation(to: target)
        _ = target.activate(from: .current, options: [])
    }

    private func ensurePanel() -> TranslationPanel {
        if let panel { return panel }
        let panel = TranslationPanel()
        let chrome = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 44))
        chrome.wantsLayer = true
        chrome.layer?.backgroundColor = NSColor.clear.cgColor
        let host = ClearHostingView(rootView: TranslationSessionView(kind: .idle, generation: generation))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = chrome.bounds
        host.autoresizingMask = [.width, .height]
        chrome.addSubview(host)
        panel.contentView = chrome
        self.chrome = chrome
        self.host = host
        self.panel = panel
        return panel
    }

    private func placeComposer(mouse: CGPoint) {
        place(size: CGSize(width: 320, height: 72), near: mouse, fittedHeight: lastComposerHeight)
    }

    private func place(size: CGSize, near mouse: CGPoint, fittedHeight: CGFloat? = nil) {
        guard panel != nil else { return }
        let visible = (NSScreen.screens.first { $0.visibleFrame.contains(mouse) } ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: mouse.x - 160, y: mouse.y, width: 320, height: 80)
        let frame = TranslationAnchorGeometry.composerFrame(size: size, mouse: mouse, visible: visible)
        if let fittedHeight {
            apply(fittedFrame(frame, height: fittedHeight, within: visible))
        } else {
            apply(frame)
        }
    }

    private func adjustFittedHeight() {
        guard mode == .compose || mode == .prompt, let panel, let host else { return }
        let previous = host.frame
        if host.frame.width != 320 { host.frame.size.width = 320 }
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        if host.frame != previous { host.frame = previous }
        guard fitted.height.isFinite, fitted.height >= 36, fitted.height <= 260 else { return }
        let height = fitted.height.rounded()
        if mode == .compose { lastComposerHeight = height }
        guard abs(panel.frame.height - height) > 1 else { return }
        let screen = NSScreen.screens.first { $0.visibleFrame.intersects(panel.frame) } ?? NSScreen.main
        apply(fittedFrame(panel.frame, height: height, within: screen?.visibleFrame))
    }

    private func fittedFrame(_ original: CGRect, height: CGFloat, within visibleFrame: CGRect?) -> CGRect {
        var frame = original
        frame.origin.y += frame.height - height
        frame.size = CGSize(width: 320, height: height)
        if let visible = visibleFrame?.insetBy(dx: 4, dy: 4) {
            if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
            if frame.minY < visible.minY { frame.origin.y = visible.minY }
            if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
            if frame.minX < visible.minX { frame.origin.x = visible.minX }
        }
        return frame
    }

    private func composerAnchorRect() -> CGRect? {
        guard let panel, panel.isVisible else { return nil }
        let frame = panel.frame
        return CGRect(x: frame.minX, y: frame.maxY - 4, width: max(frame.width, 2), height: 4)
    }

    private func commitComposer() {
        guard case .compose = mode else { return }
        let visible = composerPlainText()
        let text = TranslationInput.hasContent(visible) ? visible : composerText
        guard TranslationInput.hasContent(text) else {
            NSSound.beep()
            return
        }
        let anchor = composerAnchorRect() ?? anchorRect(for: nil, mouse: NSEvent.mouseLocation)
        presentPopover(text: text, anchor: anchor)
    }

    private func anchorRect(for axBounds: CGRect?, mouse: CGPoint) -> CGRect {
        let screens = NSScreen.screens
        let selection = axBounds.flatMap { raw -> CGRect? in
            let height = screens.first { $0.frame.origin == .zero }?.frame.height ?? 0
            guard height > 0 else { return nil }
            return TranslationAnchorGeometry.appKitRect(fromAX: raw, mainDisplayHeight: height)
        }
        return TranslationAnchorGeometry.anchorRect(selection: selection, mouse: mouse, visibleFrames: screens.map(\.visibleFrame))
    }

    private func apply(_ frame: CGRect) {
        guard let panel else { return }
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        chrome?.layoutSubtreeIfNeeded()
        if let chrome, let host, host.frame != chrome.bounds { host.frame = chrome.bounds }
    }

    private func composerPlainText() -> String {
        if let editor = panel?.firstResponder as? NSTextView { return editor.string }
        if let field = panel?.firstResponder as? NSTextField {
            return field.currentEditor()?.string ?? field.stringValue
        }
        return findText(in: panel?.contentView)?.string ?? ""
    }

    private func isComposing() -> Bool {
        if let client = panel?.firstResponder as? any NSTextInputClient, client.hasMarkedText() { return true }
        return findText(in: panel?.contentView)?.hasMarkedText() ?? false
    }

    private func findText(in view: NSView?) -> NSTextView? {
        guard let view else { return nil }
        if let text = view as? NSTextView, text.isEditable { return text }
        for subview in view.subviews {
            if let found = findText(in: subview) { return found }
        }
        return nil
    }

    private func handleKey(code: UInt16, modifierRaw: UInt, isRepeat: Bool) -> Bool {
        guard presented, let panel else { return false }
        let flags = NSEvent.ModifierFlags(rawValue: modifierRaw).intersection([.command, .option, .control, .shift])
        let key = Int(code)
        let isEscape = key == kVK_Escape && flags.isEmpty
        let isCommit = key == kVK_Return || key == kVK_ANSI_KeypadEnter
        guard isEscape || isCommit else { return false }
        if isComposing() { return false }
        if isEscape {
            // The system translation popover is its own window and handles Esc itself.
            guard panel.isKeyWindow else { return false }
            hide(returnFocus: true)
            return true
        }
        guard panel.isKeyWindow, case .compose = mode else { return false }
        if flags == .shift { return false }
        if !flags.isEmpty { return false }
        if isRepeat { return true }
        commitComposer()
        return true
    }

    private func dismissIfPointerOutside() {
        guard presented else { return }
        if ownsWindow(at: NSEvent.mouseLocation) { return }
        switch mode {
        case .compose, .prompt:
            hide(returnFocus: false)
        default:
            break
        }
    }

    private func ownsWindow(at point: NSPoint) -> Bool {
        if NSApp.windows.contains(where: { $0.isVisible && $0.frame.insetBy(dx: -2, dy: -2).contains(point) }) {
            return true
        }
        let number = NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0)
        return number != 0 && NSApp.window(withWindowNumber: number) != nil
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            let modifiers = event.modifierFlags.rawValue
            let isRepeat = event.isARepeat
            let consumed = MainActor.assumeIsolated {
                let controller = TranslationWindowController.shared
                guard let panel = controller.panel, event.window === panel else { return false }
                return controller.handleKey(code: code, modifierRaw: modifiers, isRepeat: isRepeat)
            }
            return consumed ? nil : event
        }
    }

    private func installClickMonitors() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        TranslationWindowController.shared.dismissIfPointerOutside()
                    }
                } else {
                    Task { @MainActor in
                        TranslationWindowController.shared.dismissIfPointerOutside()
                    }
                }
            }
        }
        if localClickMonitor == nil {
            localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
                MainActor.assumeIsolated {
                    TranslationWindowController.shared.dismissIfPointerOutside()
                }
                return event
            }
        }
    }

    private func removeMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
    }
}

@available(macOS 14.4, *)
private enum TranslationPrompt {
    case outside(detected: String, pair: TranslationPair)
    case undetected(TranslationPair)

    var message: String {
        switch self {
        case .outside(let detected, let pair):
            return TranslationLanguages.outsideMessage(detected: detected, pair: pair)
        case .undetected(let pair):
            return "\(L10n.translationUndetected)当前仅支持\(TranslationLanguages.displayName(of: pair.first))与\(TranslationLanguages.displayName(of: pair.second))互译"
        }
    }
}

@available(macOS 14.4, *)
private enum TranslationSessionKind {
    case idle
    case compose(generation: UUID)
    case system(text: String, presentAfter: Int)
    case prompt(TranslationPrompt)
}

@available(macOS 14.4, *)
private struct TranslationSessionView: View {
    let kind: TranslationSessionKind
    let generation: UUID

    var body: some View {
        Group {
            switch kind {
            case .idle:
                Color.clear.frame(width: 1, height: 1)
            case .compose(let generation):
                TranslationComposer(generation: generation)
            case .system(let text, let presentAfter):
                TranslationSystemPopover(text: text, generation: generation, presentAfter: presentAfter)
            case .prompt(let prompt):
                TranslationPromptView(prompt: prompt)
            }
        }
        .id(generation)
        .environment(\.locale, Locale(identifier: "zh-Hans-SG"))
    }
}

@available(macOS 14.4, *)
private struct TranslationComposer: View {
    @ObservedObject private var controller = TranslationWindowController.shared
    @ObservedObject private var access = AccessibilityPermission.shared
    @FocusState private var editing: Bool
    @State private var text = ""
    let generation: UUID

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField(L10n.translationInput, text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1...5)
                .focused($editing)
                .accessibilityLabel(L10n.translationInput)
                .onChange(of: text) { _, value in controller.noteComposerText(value, generation: generation) }
            if !access.isTrusted {
                Button(L10n.translationGrantAccess) { controller.dismissForAccessibilityPrompt() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.translationHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .onAppear { editing = true }
        .onChange(of: controller.focusToken) { _, _ in editing = true }
        .onExitCommand { controller.dismissFromKeyboard() }
    }
}

@available(macOS 14.4, *)
private struct TranslationSystemPopover: View {
    @ObservedObject private var controller = TranslationWindowController.shared
    let text: String
    let generation: UUID
    let presentAfter: Int
    @State private var isPresented = false

    var body: some View {
        // Apple documents attaching this modifier to the text. It still accepts no language.
        Text(verbatim: text)
            .font(.body)
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityHidden(true)
            .translationPresentation(isPresented: $isPresented, text: text)
        .task(id: controller.anchorToken) {
            guard controller.shouldPresentPopover(generation, after: presentAfter) else { return }
            await Task.yield()
            guard !Task.isCancelled, controller.shouldPresentPopover(generation, after: presentAfter) else { return }
            guard !isPresented else { return }
            isPresented = true
        }
        .onChange(of: isPresented) { _, shown in
            if !shown { controller.popoverDidDismiss(generation) }
        }
    }
}

@available(macOS 14.4, *)
private struct TranslationPromptView: View {
    let prompt: TranslationPrompt

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(prompt.message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(L10n.translationChangePair) {
                SettingsWindowController.shared.show()
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

@available(macOS 14.4, *)
final class TranslationPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        TranslationWindowController.shared.dismissFromKeyboard()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = firstResponder as? NSTextView, editor.isEditable,
              !editor.hasMarkedText() else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (flags, key) {
        case (.command, "a"): editor.selectAll(nil)
        case (.command, "c"): editor.copy(nil)
        case (.command, "x"): editor.cut(nil)
        case (.command, "v"): editor.paste(nil)
        case (.command, "z"): editor.undoManager?.undo()
        case ([.command, .shift], "z"): editor.undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .popUpMenu
        WindowSpaces.apply(to: self)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        animationBehavior = .none
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovable = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        contentMinSize = NSSize(width: 1, height: 1)
        minSize = NSSize(width: 1, height: 1)
        identifier = NSUserInterfaceItemIdentifier("zap.translation")
    }
}
