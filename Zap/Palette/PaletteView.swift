import AppKit
import SwiftUI

struct PaletteView: View {
    let palette: PaletteController
    let apps: AppIndex
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let colors = ZapSwatch.colors(dark: colorScheme == .dark)
        VStack(spacing: 0) {
            PaletteSearchRow(palette: palette, colors: colors)
            Divider().overlay(colors.separator)
            switch palette.mode {
            case .launcher:
                LauncherResults(palette: palette, apps: apps, colors: colors)
            case .clipboard:
                ClipboardResults(palette: palette, colors: colors)
            }
            Divider().overlay(colors.separator)
            PaletteFooter(palette: palette, colors: colors)
        }
        .frame(width: 640, height: 480)
        .background(colors.background)
        .overlay(
            RoundedRectangle(cornerRadius: PaletteChrome.radius, style: .continuous)
                .strokeBorder(colors.separator, lineWidth: 1)
        )
    }
}

private struct PaletteSearchRow: View {
    @Bindable var palette: PaletteController
    let colors: ZapColors

    var body: some View {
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
                .focusable(false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private var placeholder: String {
        palette.mode == .launcher ? L10n.searchApps : L10n.searchClipboard
    }
}

private struct LauncherResults: View {
    let palette: PaletteController
    @ObservedObject var apps: AppIndex
    let colors: ZapColors

    var body: some View {
        let rows = apps.visibleRows
        let duplicates = apps.duplicateNames
        if rows.isEmpty {
            PaletteEmptyState(
                title: (apps.apps.isEmpty && apps.isScanning) || apps.hasPendingResults ? L10n.indexingApps : L10n.noAppMatch,
                message: nil, colors: colors
            )
        } else {
            PaletteList(palette: palette, count: rows.count) { index in
                let row = rows[index]
                Button {
                    palette.clickLauncherRow(row.app, index: index)
                } label: {
                    HStack(spacing: 10) {
                        PaletteLoadedIcon(id: row.app.path, symbol: "app", size: 28, cached: apps.cachedIcon(for: row.app)) {
                            await apps.loadIcon(for: row.app)
                        }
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
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(LauncherHighlight(palette: palette, index: index, count: rows.count, color: colors.selection))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusable(false)
                .onHover { inside in
                    if inside && !apps.hasPendingResults { palette.selectHoveredRow(index) }
                }
            }
        }
    }

    private func locationHint(_ app: LaunchableApp) -> String {
        if app.path.hasPrefix("/System/") { return L10n.systemLocation }
        let parent = URL(fileURLWithPath: app.path).deletingLastPathComponent().lastPathComponent
        if parent == "Applications" { return L10n.applicationsLocation }
        return parent
    }
}

/// Arrow keys and hover only invalidate the row backgrounds.
private struct LauncherHighlight: View {
    let palette: PaletteController
    let index: Int
    let count: Int
    let color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(min(palette.selectedIndex, count - 1) == index ? color : .clear)
    }
}

private struct ClipboardResults: View {
    let palette: PaletteController
    let colors: ZapColors
    @ObservedObject private var clipboard = ClipboardStore.shared
    @ObservedObject private var access = AccessibilityPermission.shared

    var body: some View {
        clipboardList
        if let warning = clipboard.limitWarning {
            pinnedLimitBanner(L10n.clipboardLimitWarning(warning))
        }
        if !access.isTrusted { permissionBanner }
    }

    private var clipboardList: some View {
        let rows = clipboard.displayRows
        return Group {
            if rows.isEmpty && clipboard.searchTask != nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                PaletteEmptyState(
                    title: clipboard.items.isEmpty ? L10n.clipboardEmpty : L10n.noClipMatch,
                    message: clipboard.items.isEmpty ? L10n.clipboardEmptyHint : nil, colors: colors
                )
            } else {
                ClipboardSplitView(progress: 1) {
                    PaletteList(palette: palette, count: rows.count) { index in
                        ClipboardResultRow(palette: palette, colors: colors, row: rows[index], index: index)
                    }
                } detail: {
                    ClipboardPreview(palette: palette, rows: rows)
                        .overlay(alignment: .leading) { Divider() }
                }
                .disabled(clipboard.isReplacingResults)
            }
        }
        .onChange(of: clipboard.visibleRows.map(\.id)) { _, ids in
            if palette.isPresented, palette.mode == .clipboard { palette.updateVisibleClips(ids) }
        }
    }
}

private struct ClipboardPreview: View {
    let palette: PaletteController
    let rows: [RankedClip]

    var body: some View {
        let id = palette.previewID
        let preview = rows.first { $0.id == id } ?? rows[min(palette.selectedIndex, rows.count - 1)]
        ClipboardDetail(item: preview.item, selection: palette.orderedSelection, store: .shared, palette: palette)
            .id(preview.id)
    }
}

private struct ClipboardResultRow: View {
    let palette: PaletteController
    let colors: ZapColors
    let row: RankedClip
    let index: Int

    var body: some View {
        let item = row.item
        let multi = !palette.selectedClipIDs.isEmpty
        let selected = !multi
            ? (palette.previewID.map { $0 == item.id } ?? (palette.selectedIndex == index))
            : palette.selectedClipIDs.contains(item.id)
        Button {
            palette.clickClipboardRow(item, index: index, modifiers: NSEvent.modifierFlags)
        } label: {
            HStack(spacing: 10) {
                if selected && multi {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(colors.accent)
                        .accessibilityHidden(true)
                }
                ClipboardRowLabel(row: row, colors: colors)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? colors.selection : .clear))
        .onHover { inside in
            if inside && palette.previewID == nil && !ClipboardStore.shared.isReplacingResults {
                palette.selectHoveredRow(index)
            }
        }
    }
}

private struct ClipboardRowLabel: View {
    let row: RankedClip
    let colors: ZapColors
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let item = row.item
        let title = item.displayText
        let source = self.source
        HStack(spacing: 10) {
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
                highlighted(title, indices: row.match.indices)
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
        .task(id: item.sourceBundleID) {
            guard let id = item.sourceBundleID, source == nil else { return }
            let loaded = await ClipboardStore.shared.sourceApp(id)
            if !Task.isCancelled { loadedSource = loaded.map { (id, $0) } }
        }
    }

    @State private var loadedSource: (id: String, app: (name: String, icon: NSImage))?

    private var source: (name: String, icon: NSImage)? {
        guard let id = row.item.sourceBundleID else { return nil }
        if let loadedSource, loadedSource.id == id { return loadedSource.app }
        return ClipboardStore.shared.cachedSourceApp(id)
    }

    @ViewBuilder
    private func clipIcon(_ item: ClipboardItem) -> some View {
        if item.kind == .image {
            PaletteLoadedIcon(id: "\(item.imageFilename ?? item.id.uuidString):\(displayScale)", symbol: "photo", size: 32, visibleOnly: true) {
                await ClipboardStore.shared.loadThumbnail(for: item, scale: displayScale)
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
}

private extension ClipboardResults {
    func pinnedLimitBanner(_ message: String) -> some View {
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

    var permissionBanner: some View {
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
}

private struct PaletteFooter: View {
    let palette: PaletteController
    let colors: ZapColors
    @ObservedObject private var settings = SettingsStore.shared

    var body: some View {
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
}

private struct PaletteList<Row: View>: View {
    let palette: PaletteController
    let count: Int
    @ViewBuilder let row: (Int) -> Row
    @State private var scrolled = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(0..<count, id: \.self) { index in
                        row(index)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background { CompactScrollbar() }
                .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).minY < 0 } action: {
                    scrolled = $0
                }
            }
            .onReceive(palette.scrollRequests) { index in
                if index == 0 && !scrolled { return }
                proxy.scrollTo(min(index, count - 1), anchor: index == 0 ? .top : nil)
            }
        }
    }
}

private struct PaletteEmptyState: View {
    let title: String
    let message: String?
    let colors: ZapColors

    var body: some View {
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
}

private extension View {
    func highlighted(_ source: String, indices: [Int]) -> Text {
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
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        let ink = NSColor(color)
        if field.textColor != ink { field.textColor = ink }
        if field.stringValue != text { field.stringValue = text }
    }
}

struct PaletteLoadedIcon: View {
    let id: String
    let symbol: String
    let size: CGFloat
    var visibleOnly = false
    var cached: NSImage?
    let load: @MainActor () async -> NSImage?
    @State private var image: NSImage?
    @State private var loadedID: String?
    @State private var inViewport = false

    var body: some View {
        if let cached {
            Image(nsImage: cached).resizable().scaledToFill()
                .frame(width: size, height: size)
                .clipped()
        } else if visibleOnly {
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
