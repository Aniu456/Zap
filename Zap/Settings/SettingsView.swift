import AppKit
import Carbon
import SwiftUI
import Translation

struct SettingsView: View {
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var access = AccessibilityPermission.shared
    @ObservedObject private var screenRecording = ScreenRecordingPermission.shared
    @ObservedObject private var clipboard = ClipboardStore.shared
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: AppIconArtwork.image())
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: CGFloat(48) * 0.225, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.appName)
                            .font(.title2.bold())
                            .foregroundStyle(colors.primary)
                        Text(versionSubtitle)
                            .foregroundStyle(colors.secondary)
                    }
                }
                .padding(.vertical, 4)
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.aboutIntro)
                    Text(L10n.aboutLauncher)
                    Text(L10n.aboutClipboard)
                    Text(L10n.aboutCapture)
                    Text(L10n.aboutPrivacy)
                }
                .font(.callout)
                .foregroundStyle(colors.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.aboutCopyright)
                    .font(.caption)
                    .foregroundStyle(colors.secondary)
                HStack {
                    Button(L10n.checkForUpdates) {
                        (NSApp.delegate as? AppDelegate)?.checkForUpdates(nil)
                    }
                    if let github = URL(string: L10n.githubURL) {
                        Link(L10n.github, destination: github)
                    }
                }
            }

            Section {
                HotkeyRow(
                    title: L10n.launcher,
                    chord: settings.launcherHotkey,
                    warning: settings.launcherWarning
                ) { settings.setLauncherHotkey($0) }
                if let previous = settings.previousLauncher {
                    Button("恢复原快捷键（\(previous.displayString)）") {
                        HotkeyCapture.stopActive()
                        settings.setLauncherHotkey(previous)
                    }
                } else {
                    Button("用 ⌘ 空格打开 Zap（替代聚焦）") {
                        HotkeyCapture.stopActive()
                        settings.useCommandSpace()
                    }
                }
                HotkeyRow(
                    title: L10n.clipboard,
                    chord: settings.clipboardHotkey,
                    warning: settings.clipboardWarning
                ) { settings.setClipboardHotkey($0) }
                HotkeyRow(
                    title: L10n.capture,
                    chord: settings.captureHotkey,
                    warning: settings.captureWarning
                ) { settings.setCaptureHotkey($0) }
                if #available(macOS 14.4, *) {
                    HStack {
                        HotkeyRow(title: L10n.appleTranslate, chord: settings.translationHotkey,
                                  warning: settings.translationWarning) { settings.setTranslationHotkey($0) }
                        if settings.translationHotkey != nil {
                            Button("清除") { settings.setTranslationHotkey(nil) }
                        }
                    }
                }
                Text(L10n.hotkeyHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.defaultHotkeys)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(L10n.restoreDefaults) {
                    settings.restoreDefaultHotkeys()
                }
            } header: {
                Text(L10n.hotkeys)
            }

            if #available(macOS 27, *) {
                Section {
                    Text(L10n.overflowNative).foregroundStyle(.secondary)
                    if MenuBarOverflowController.supportsDismissal {
                        Toggle(L10n.overflowDismissal, isOn: Binding(
                            get: { settings.overflowDismissalEnabled },
                            set: settings.setOverflowDismissalEnabled
                        ))
                        .toggleStyle(.switch)
                        Text(L10n.overflowHelp).font(.callout).foregroundStyle(.secondary)
                        if settings.overflowDismissalEnabled && !access.isTrusted {
                            Button(L10n.grantAccess) { access.requestAccess() }
                        }
                    }
                } header: {
                    Text(L10n.overflow)
                }
            } else {
                Section {
                    Toggle(L10n.inlineOverflow, isOn: Binding(
                        get: { settings.inlineOverflowEnabled },
                        set: settings.setInlineOverflowEnabled
                    ))
                    .toggleStyle(.switch)
                    Text(L10n.inlineOverflowHelp).font(.callout).foregroundStyle(.secondary)
                    Text(L10n.inlineOverflowPermissions).font(.callout).foregroundStyle(.secondary)
                    if settings.inlineOverflowEnabled && (!access.isTrusted || !screenRecording.isTrusted) {
                        HStack {
                            if !access.isTrusted {
                                Button(L10n.grantOverflowAccessibility) { access.requestAccess() }
                            }
                            if !screenRecording.isTrusted {
                                Button(L10n.grantOverflowRecording) { screenRecording.prompt() }
                            }
                        }
                    }
                } header: {
                    Text(L10n.overflow)
                }
            }

            if #available(macOS 15, *) {
                TranslationBetaSettings()
            }

            Section {
                ForEach(settings.appShortcuts) { shortcut in
                    HStack {
                        PaletteLoadedIcon(id: shortcut.app.path, symbol: "app", size: 24) {
                            await AppIndex.shared.loadIcon(for: shortcut.app)
                        }
                        HotkeyRow(title: shortcut.app.name, chord: shortcut.chord,
                                  warning: settings.appWarnings[shortcut.id]) { chord in
                            settings.setApplicationHotkey(chord, for: shortcut.id)
                        }
                        Button(role: .destructive) {
                            settings.removeApplication(shortcut.id)
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("移除" + shortcut.app.name + "的快捷键")
                    }
                    .help(shortcut.app.path)
                }
                Button("添加应用…") {
                    SettingsWindowController.shared.chooseApplications()
                }
            } header: {
                Text("应用快捷键")
            }

            Section {
                LabeledContent(L10n.accessibilityTitle) {
                    Text(access.isTrusted ? "已授权" : "未授权")
                        .foregroundStyle(access.isTrusted ? .green : .orange)
                }
                Text(L10n.accessibilityBody)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(L10n.accessibilityPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.accessibilityRestart)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button(L10n.grantAccess) {
                        access.requestAccess()
                    }
                    .disabled(access.isTrusted)
                    Button(L10n.openSystemSettings) {
                        access.openSystemSettings()
                    }
                }
            } header: {
                Text(L10n.accessibilityTitle)
            }

            Section {
                LabeledContent(L10n.screenRecordingTitle) {
                    Text(screenRecording.isTrusted ? "已授权" : "未授权")
                        .foregroundStyle(screenRecording.isTrusted ? .green : .orange)
                }
                Text(L10n.screenRecordingBody)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(L10n.screenRecordingPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(L10n.screenRecordingRestart)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button(L10n.grantAccess) {
                        screenRecording.prompt()
                    }
                    .disabled(screenRecording.isTrusted)
                    Button(L10n.openSystemSettings) {
                        screenRecording.openSystemSettings()
                    }
                }
            } header: {
                Text(L10n.screenRecordingTitle)
            }

            Section {
                LabeledContent(L10n.diskUsage) {
                    Text(clipboard.usageLine)
                        .monospacedDigit()
                        .foregroundStyle(clipboard.limitWarning == nil ? Color.primary : Color.orange)
                }
                if let warning = clipboard.limitWarning {
                    Text(L10n.clipboardLimitWarning(warning))
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Text(L10n.clipboardLimit)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button(L10n.clearHistory, role: .destructive) {
                    SettingsWindowController.shared.confirmClearHistory()
                }
                .disabled(clipboard.items.isEmpty)
            } header: {
                Text(L10n.clipboardSection)
            }

            Section {
                Text(L10n.updatesHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(L10n.checkForUpdates) {
                    (NSApp.delegate as? AppDelegate)?.checkForUpdates(nil)
                }
            } header: {
                Text(L10n.updates)
            }
        }
        .formStyle(.grouped)
        .frame(width: 560)
        .tint(colors.accent)
        .scrollContentBackground(.hidden)
        .background(colors.background)
        .environment(\.locale, Locale(identifier: "zh-Hans-SG"))
        .onAppear {
            access.refresh()
            screenRecording.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access.refresh()
            screenRecording.refresh()
        }
    }

    private var colors: ZapColors {
        ZapSwatch.colors(dark: colorScheme == .dark)
    }

    private var versionSubtitle: String {
        AppVersion.subtitle(
            short: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
    }
}

private struct HotkeyRow: View {
    let title: String
    let chord: HotkeyChord?
    let warning: String?
    let onChange: (HotkeyChord) -> Void

    @StateObject private var capture = HotkeyCapture()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(title) {
                Button(capture.recording ? L10n.recording : (chord?.displayString ?? "录制快捷键")) {
                    capture.onCapture = onChange
                    capture.toggle()
                }
                .font(.system(.body, design: .rounded))
            }
            if let warning {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .onAppear { capture.onCapture = onChange }
        .onDisappear { capture.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if capture.recording, note.object as? NSWindow === capture.window { capture.stop() }
        }
    }
}

@MainActor
private final class HotkeyCapture: ObservableObject {
    @Published var recording = false
    var onCapture: ((HotkeyChord) -> Void)?
    private(set) weak var window: NSWindow?
    private var monitor: Any?
    private static weak var active: HotkeyCapture?

    static func stopActive() { active?.stop() }

    func toggle() {
        if recording {
            stop()
        } else {
            begin()
        }
    }

    func begin() {
        guard let owner = NSApp.keyWindow else { return }
        HotkeyCapture.active?.stop()
        window = owner
        recording = true
        HotkeyCapture.active = self
        HotkeyManager.shared.setSuspended(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let code = event.keyCode
            let modifiers = event.modifierFlags.rawValue
            let consumed = MainActor.assumeIsolated {
                guard let active = HotkeyCapture.active, let owner = active.window,
                      owner.isKeyWindow, event.window === owner else { return false }
                return active.consume(keyCode: code, modifierRaw: modifiers)
            }
            return consumed ? nil : event
        }
    }

    func stop() {
        let shouldRestore = HotkeyCapture.active === self || monitor != nil
        recording = false
        window = nil
        if HotkeyCapture.active === self {
            HotkeyCapture.active = nil
        }
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if shouldRestore {
            HotkeyManager.shared.setSuspended(false)
        }
    }

    fileprivate func consume(keyCode: UInt16, modifierRaw: UInt) -> Bool {
        guard recording else { return false }
        if keyCode == UInt16(kVK_Escape) {
            stop()
            return true
        }
        let modifiers = NSEvent.ModifierFlags(rawValue: modifierRaw).intersection([.command, .option, .shift, .control])
        if modifiers.isEmpty || HotkeyChord.isModifierOnly(keyCode) {
            NSSound.beep()
            return true
        }
        let chord = HotkeyChord(keyCode: keyCode, modifiers: modifiers.rawValue)
        stop()
        onCapture?(chord)
        return true
    }
}

@available(macOS 15, *)
private struct TranslationBetaSettings: View {
    private struct Choice: Identifiable {
        let id: String
        let name: String

        init(_ id: String) {
            self.id = id
            name = TranslationLanguages.displayName(of: id)
        }
    }

    @ObservedObject private var settings = SettingsStore.shared
    @State private var languages: [Choice] = []
    @State private var packs: [String: LanguageAvailability.Status] = [:]
    @State private var downloadConfig: TranslationSession.Configuration?
    @State private var preparing: String?

    var body: some View {
        let options = choices
        Section {
            languageRow(L10n.translationLanguageA, selection: first, other: settings.translationPair.second, options: options)
            languageRow(L10n.translationLanguageB, selection: second, other: settings.translationPair.first, options: options)
            Button(L10n.translationRestorePair) { settings.restoreDefaultTranslationPair() }
                .task { await loadLanguages() }
                .task(id: pairKey) { await refreshStatus() }
                .translationTask(downloadConfig) { session in
                    do {
                        try await session.prepareTranslation()
                    } catch {
                        // The system sheet was cancelled, or the languages cannot be fetched.
                    }
                    preparing = nil
                    await refreshStatus()
                }
        } header: {
            Text(L10n.translationSection)
        } footer: {
            Text(L10n.translationPairFooter)
        }
    }

    private var pairKey: String {
        settings.translationPair.first + "\n" + settings.translationPair.second
    }

    private var first: Binding<String> {
        Binding(get: { settings.translationPair.first }, set: { settings.setTranslationPair(first: $0) })
    }

    private var second: Binding<String> {
        Binding(get: { settings.translationPair.second }, set: { settings.setTranslationPair(second: $0) })
    }

    private func languageRow(_ title: String, selection: Binding<String>, other: String, options: [Choice]) -> some View {
        HStack {
            Picker(title, selection: selection) {
                ForEach(options) { choice in
                    Text(choice.name).tag(choice.id)
                }
            }
            status(for: selection.wrappedValue, other: other)
        }
    }

    @ViewBuilder
    private func status(for id: String, other: String) -> some View {
        if packs[id] == .installed {
            Text(L10n.translationDownloaded)
                .foregroundStyle(.secondary)
        } else if packs[id] == .supported {
            Button(L10n.translationDownload) { startDownload(from: id, to: other) }
                .disabled(preparing == id)
        }
    }

    private var choices: [Choice] {
        let pair = settings.translationPair
        let extra = Set([pair.first, pair.second]).filter { id in !languages.contains { $0.id == id } }
        guard !extra.isEmpty else { return languages }
        return Self.sorted(languages + extra.map(Choice.init))
    }

    private static func sorted(_ choices: [Choice]) -> [Choice] {
        choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func loadLanguages() async {
        let names = await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier)
        languages = Self.sorted(Set(names).map(Choice.init))
    }

    private func refreshStatus() async {
        let first = settings.translationPair.first
        let second = settings.translationPair.second
        async let forward = LanguageAvailability().status(
            from: Locale.Language(identifier: first),
            to: Locale.Language(identifier: second)
        )
        async let backward = LanguageAvailability().status(
            from: Locale.Language(identifier: second),
            to: Locale.Language(identifier: first)
        )
        packs[first] = await forward
        packs[second] = await backward
    }

    private func startDownload(from: String, to: String) {
        preparing = from
        downloadConfig = TranslationSession.Configuration(
            source: Locale.Language(identifier: from),
            target: Locale.Language(identifier: to)
        )
    }
}
