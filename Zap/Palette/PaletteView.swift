import AppKit
import SwiftUI

struct PaletteView: View {
    @ObservedObject private var palette = PaletteController.shared
    @ObservedObject private var apps = AppIndex.shared
    @ObservedObject private var clipboard = ClipboardStore.shared
    @ObservedObject private var access = AccessibilityPermission.shared
    @ObservedObject private var settings = SettingsStore.shared
    @State private var closingPreview: ClipboardItem?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            searchRow
            Divider().overlay(colors.separator)
            resultList
            if palette.mode == .clipboard, let warning = clipboard.limitWarning {
                pinnedLimitBanner(L10n.clipboardLimitWarning(warning))
            }
            if palette.mode == .clipboard && !access.isTrusted {
                permissionBanner
            }
            Divider().overlay(colors.separator)
            footer
        }
        .frame(width: 640, height: 480)
        .background(colors.background)
        .overlay(
            RoundedRectangle(cornerRadius: PaletteChrome.radius, style: .continuous)
                .strokeBorder(colors.separator, lineWidth: 1)
        )

    }

    private var searchRow: some View {
        HStack(spacing: 10) {
            Image(systemName: palette.mode == .launcher ? "magnifyingglass" : "doc.on.clipboard")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(colors.secondary)
                .frame(width: 20)
            PaletteSearchField(placeholder: placeholder, text: $palette.query, color: colors.primary)
                .frame(maxWidth: .infinity)
            if !palette.query.isEmpty {
                Button {
                    palette.query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(colors.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var placeholder: String {
        palette.mode == .launcher ? L10n.searchApps : L10n.searchClipboard
    }

    @ViewBuilder
    private var resultList: some View {
        switch palette.mode {
        case .launcher:
            launcherList
        case .clipboard:
            clipboardList
        }
    }

    private var launcherList: some View {
        let rows = apps.visibleRows
        let duplicates = apps.duplicateNames
        return Group {
            if rows.isEmpty {
                emptyState(
                    title: (apps.apps.isEmpty && apps.isScanning) || apps.hasPendingResults ? L10n.indexingApps : L10n.noAppMatch,
                    message: nil
                )
            } else {
                scrollList(count: rows.count) { index in
                    let row = rows[index]
                    resultButton(app: row.app, index: index, selected: safeIndex(rows.count) == index) {
                        appIcon(row.app)
                        VStack(alignment: .leading, spacing: 2) {
                            highlighted(row.app.name, indices: row.match.indices)
                                .lineLimit(1)
                                .foregroundStyle(colors.primary)
                            if duplicates.contains(row.app.name) {
                                Text(locationHint(row.app))
                                    .font(.caption)
                                    .foregroundStyle(colors.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    private var clipboardList: some View {
        let rows = clipboard.visibleRows
        return Group {
            if rows.isEmpty && clipboard.searchTask != nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                emptyState(
                    title: clipboard.items.isEmpty ? L10n.clipboardEmpty : L10n.noClipMatch,
                    message: clipboard.items.isEmpty ? L10n.clipboardEmptyHint : nil
                )
            } else {
                let preview: ClipboardItem? = rows.first { $0.id == palette.previewID }?.item ?? rows[safeIndex(rows.count)].item
                ClipboardSplitView(progress: preview == nil ? 0 : 1) {
                    scrollList(count: rows.count) { index in
                        let row = rows[index]
                        clipboardRow(index: index, item: row.item, indices: row.match.indices,
                            selected: palette.selectedClipIDs.isEmpty
                                ? (preview?.id ?? rows[safeIndex(rows.count)].id) == row.id
                                : palette.selectedClipIDs.contains(row.id))
                    }
                } detail: {
                    if let item = preview ?? closingPreview {
                        ClipboardDetail(item: item, store: clipboard, palette: palette)
                            .id(item.id)
                            .overlay(alignment: .leading) { Divider() }
                            .allowsHitTesting(preview != nil)
                            .accessibilityHidden(preview == nil)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: preview != nil)
                .onChange(of: preview?.id, initial: true) { _, _ in
                    if let preview { closingPreview = preview }
                }
                .onDisappear { closingPreview = nil }
            }
        }
        .onChange(of: rows.map(\.id)) { _, ids in palette.updateVisibleClips(ids) }
    }

    private func scrollList<Row: View>(count: Int, @ViewBuilder row: @escaping (Int) -> Row) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(0..<count, id: \.self) { index in
                        row(index)
                            .id(index)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background {
                    CompactScrollbar()
                }
            }
            .onChange(of: palette.query) { _, _ in proxy.scrollTo(0, anchor: .top) }
            .onChange(of: palette.fieldToken) { _, _ in proxy.scrollTo(0, anchor: .top) }
            .onReceive(palette.scrollRequests) { index in
                guard count > 0 else { return }
                proxy.scrollTo(min(index, count - 1), anchor: nil)
            }
        }
    }

    private func resultButton<Content: View>(app: LaunchableApp, index: Int, selected: Bool, @ViewBuilder content: () -> Content) -> some View {
        Button {
            palette.clickLauncherRow(app, index: index)
        } label: {
            HStack(spacing: 10) {
                content()
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(rowFill(selected: selected))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { inside in
            if inside && !apps.hasPendingResults { palette.selectHoveredRow(index) }
        }
    }

    private func clipboardRow(index: Int, item: ClipboardItem, indices: [Int], selected: Bool) -> some View {
        let title = item.displayText
        return ClipboardSource(bundleID: item.sourceBundleID) { source in
            HStack(spacing: 8) {
                Button {
                    palette.clickClipboardRow(item, index: index, modifiers: NSEvent.modifierFlags)
                } label: {
                    HStack(spacing: 10) {
                        if selected && !palette.selectedClipIDs.isEmpty {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(colors.accent)
                                .accessibilityHidden(true)
                        }
                        clipIcon(item)
                            .overlay(alignment: .bottomTrailing) {
                                if let source {
                                    Image(nsImage: source.icon)
                                        .resizable().frame(width: 15, height: 15)
                                        .background(colors.background, in: RoundedRectangle(cornerRadius: 3))
                                        .help(source.name)
                                }
                            }
                        VStack(alignment: .leading, spacing: 2) {
                            highlighted(title, indices: indices)
                                .lineLimit(1)
                                .foregroundStyle(colors.primary)
                            HStack(spacing: 6) {
                                if let name = source?.name ?? item.sourceBundleID { Text(verbatim: name) }
                                Text(RelativeTime.string(from: item.createdAt))
                                if ClipboardPolicy.showsStoredSize(of: item) {
                                    Text(DiskUsageFormat.bytes(item.byteCount))
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(colors.secondary)
                            .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if item.pinnedAt != nil {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(colors.accent)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(rowFill(selected: selected))
            .onHover { inside in
                if inside && palette.previewID == nil { palette.selectHoveredRow(index) }
            }
        }
    }

    private func appIcon(_ app: LaunchableApp) -> some View {
        PaletteLoadedIcon(id: app.path, symbol: "app", size: 28) {
            await apps.loadIcon(for: app)
        }
    }

    @ViewBuilder
    private func clipIcon(_ item: ClipboardItem) -> some View {
        if item.kind == .image {
            PaletteLoadedIcon(id: "\(item.imageFilename ?? item.id.uuidString):\(displayScale)", symbol: "photo", size: 32, visibleOnly: true) {
                await clipboard.loadThumbnail(for: item, scale: displayScale)
            }
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        } else {
            Image(systemName: "text.alignleft")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(colors.secondary)
                .frame(width: 32, height: 32)
                .background(colors.keycap, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func emptyState(title: String, message: String?) -> some View {
        VStack(spacing: 6) {
            Spacer()
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(colors.secondary)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(colors.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func pinnedLimitBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(colors.warning)
            Text(message)
                .font(.caption)
                .foregroundStyle(colors.primary)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.warning.opacity(0.14))
    }

    private var permissionBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(colors.warning)
            Text(L10n.accessibilityBanner)
                .font(.caption)
                .foregroundStyle(colors.primary)
            Spacer(minLength: 8)
            Button(L10n.grantAccess) {
                AccessibilityPermission.shared.requestAccess()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.warning.opacity(0.14))
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if palette.mode == .clipboard && !palette.selectedClipIDs.isEmpty {
                Text(L10n.selectedCount(palette.selectedClipIDs.count))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.primary)
                keyHint("↩", L10n.pasteInOrder)
                keyHint("esc", L10n.cancelSelection)
            } else {
                keyHint("↑↓", L10n.choose)
                keyHint("↩", palette.mode == .launcher ? L10n.open : L10n.paste)
                keyHint("esc", L10n.close)
            }
            if palette.mode == .clipboard {
                if palette.selectedClipIDs.isEmpty {
                    keyHint("⌘/⇧点击", L10n.multiSelect)
                    keyHint("⌘A", L10n.selectAll)
                    keyHint("⌘⌫", L10n.deleteItem)
                } else {
                    Button(role: .destructive) {
                        palette.deleteSelectedClipboardItem()
                    } label: {
                        Label(L10n.deleteSelection(palette.selectedClipIDs.count), systemImage: "trash.fill")
                            .fontWeight(.semibold)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.regular)
                }
            }
            Spacer()
            Text(palette.mode == .launcher ? settings.launcherHotkey.displayString : settings.clipboardHotkey.displayString)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(colors.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .foregroundStyle(colors.primary)
                .background(colors.keycap, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text(label)
                .foregroundStyle(colors.secondary)
        }
        .font(.system(size: 11))
    }

    private func highlighted(_ source: String, indices: [Int]) -> Text {
        guard !indices.isEmpty else { return Text(source) }
        var result = AttributedString()
        var cursor = source.startIndex
        var offset = 0
        var i = 0
        while i < indices.count {
            let first = indices[i]
            guard let start = source.index(cursor, offsetBy: first - offset, limitedBy: source.endIndex),
                  start < source.endIndex else { break }
            result.append(AttributedString(source[cursor..<start]))
            var last = first
            i += 1
            while i < indices.count, indices[i] == last + 1 {
                last += 1
                i += 1
            }
            let end = source.index(start, offsetBy: last - first + 1, limitedBy: source.endIndex) ?? source.endIndex
            var hit = AttributedString(source[start..<end])
            hit.font = .body.weight(.semibold)
            result.append(hit)
            cursor = end
            offset = last + 1
        }
        result.append(AttributedString(source[cursor...]))
        return Text(result)
    }

    private func locationHint(_ app: LaunchableApp) -> String {
        if app.path.hasPrefix("/System/") { return L10n.systemLocation }
        let parent = URL(fileURLWithPath: app.path).deletingLastPathComponent().lastPathComponent
        if parent == "Applications" { return L10n.applicationsLocation }
        return parent
    }

    private func safeIndex(_ count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(palette.selectedIndex, count - 1)
    }

    private var colors: ZapColors {
        ZapSwatch.colors(dark: colorScheme == .dark)
    }

    private func rowFill(selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? colors.selection : Color.clear)
    }

}

/// Both panes follow one divider throughout the animation. The detail keeps its
/// final layout while its visible width grows or shrinks from the right edge.
struct ClipboardSplitView<ListContent: View, Detail: View>: View, Animatable {
    var progress: CGFloat
    @ViewBuilder var list: ListContent
    @ViewBuilder var detail: Detail

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        GeometryReader { geometry in
            let fullDetailWidth = geometry.size.width * 0.6
            let visibleWidth = fullDetailWidth * min(1, max(0, progress))
            HStack(spacing: 0) {
                list
                    .frame(width: geometry.size.width - visibleWidth, height: geometry.size.height)
                    .clipped()
                    .contentShape(Rectangle())
                if visibleWidth > 0 {
                    detail
                        .frame(width: fullDetailWidth, height: geometry.size.height, alignment: .topLeading)
                        .frame(width: visibleWidth, alignment: .leading)
                        .clipped()
                        .contentShape(Rectangle())
                }
            }
            .transaction { $0.animation = nil }
        }
    }
}

private struct PaletteSearchField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    let color: Color

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let panel = window as? PalettePanel else { return }
            panel.searchField = self
            if panel.isKeyWindow { panel.focusSearch() }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            text.wrappedValue = field.stringValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 18)
        field.usesSingleLineMode = true
        field.lineBreakMode = .byClipping
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.placeholderString = placeholder
        field.textColor = NSColor(color)
        if field.stringValue != text { field.stringValue = text }
    }
}

private struct ClipboardSource<Content: View>: View {
    let bundleID: String?
    @ViewBuilder let content: ((name: String, icon: NSImage)?) -> Content
    @State private var source: (name: String, icon: NSImage)?

    var body: some View {
        content(source).task(id: bundleID) {
            source = nil
            guard let bundleID else { return }
            let loaded = await ClipboardStore.shared.sourceApp(bundleID)
            if !Task.isCancelled { source = loaded }
        }
    }
}

struct PaletteLoadedIcon: View {
    let id: String
    let symbol: String
    let size: CGFloat
    var visibleOnly = false
    let load: @MainActor () async -> NSImage?
    @State private var image: NSImage?
    @State private var loadedID: String?
    @State private var inViewport = false

    var body: some View {
        if visibleOnly {
            icon.onGeometryChange(for: Bool.self) { geometry in
                guard let viewport = geometry.bounds(of: .scrollView) else { return false }
                let local = geometry.frame(in: .scrollView)
                return CGRect(origin: .zero, size: viewport.size).intersects(local)
            } action: { inViewport = $0 }
                .task(id: inViewport ? id : nil) {
                    if inViewport { await loadImage() }
                }
        } else {
            icon.task(id: id) { await loadImage() }
        }
    }

    private var icon: some View {
        Group {
            if loadedID == id, let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: symbol).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipped()
    }

    private func loadImage() async {
        guard loadedID != id else { return }
        let loaded = await load()
        guard !Task.isCancelled else { return }
        loadedID = id
        image = loaded
    }
}

private struct CompactScrollbar: NSViewRepresentable {
    final class Scroller: NSScroller {
        override class var isCompatibleWithOverlayScrollers: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            // Draw only the thumb: the native legacy slot adds a wide gutter.
            drawKnob()
        }

        override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

        override func drawKnob() {
            guard knobProportion < 1 else { return }
            let knob = rect(for: .knob)
            guard knob.height > 0 else { return }
            // Keep AppKit's full hit target and scrolling geometry.
            let thumb = NSRect(x: knob.midX - 1.5, y: knob.minY,
                               width: 3, height: knob.height)
            NSColor.secondaryLabelColor.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: thumb, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }

    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            configureScroller()
        }

        override func layout() {
            super.layout()
            // SwiftUI can attach or replace its scroller after the probe mounts.
            configureScroller()
        }

        func configureScroller() {
            guard let scrollView = enclosingScrollView else { return }
            if scrollView.scrollerStyle != .overlay {
                scrollView.scrollerStyle = .overlay
            }
            guard let current = scrollView.verticalScroller else { return }
            guard !(current is Scroller) else { return }
            let scroller = Scroller(frame: current.frame)
            scroller.controlSize = .mini
            scroller.scrollerStyle = .overlay
            scroller.knobStyle = current.knobStyle
            scroller.doubleValue = current.doubleValue
            scroller.knobProportion = current.knobProportion
            scroller.target = current.target
            scroller.action = current.action
            scrollView.verticalScroller = scroller
        }
    }

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.configureScroller()
    }
}
