import AppKit
import SwiftUI

struct ClipboardDetail: View {
    let item: ClipboardItem
    @ObservedObject var store: ClipboardStore
    @ObservedObject var palette: PaletteController
    @State private var draft = ""
    @State private var turns = 0
    @State private var saving = false
    @Environment(\.displayScale) private var displayScale
    @State private var failed = false
    @FocusState private var textFocused: Bool

    private var selection: [ClipboardItem] { palette.orderedSelection }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Spacer()
                button("trash", L10n.deleteItem) { palette.deleteSelectedClipboardItem() }
                if selection.isEmpty {
                    button(item.pinnedAt == nil ? "pin" : "pin.slash", item.pinnedAt == nil ? L10n.pin : L10n.unpin) {
                        store.togglePin(item.id)
                    }
                    if palette.editingClip && item.kind == .image {
                        button("rotate.right", "向右旋转") { turns = (turns + 1) % 4 }
                    }
                    button(palette.editingClip ? "checkmark" : "pencil", palette.editingClip ? "保存编辑" : "编辑", action: toggleEditing).disabled(saving)
                }
                button("clipboard", selection.isEmpty ? L10n.paste : L10n.pasteInOrder) {
                    palette.commitSelection()
                }
                .disabled(palette.editingClip)
            }
            if failed { Text("无法保存，请检查内容是否为空、重复或超过容量限制。").font(.caption) }
            if !selection.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(selection.enumerated()), id: \.element.id) { index, clip in
                            HStack(alignment: .top) {
                                Text("\(index + 1)").foregroundStyle(.secondary).monospacedDigit()
                                if clip.kind == .image, let url = store.imageURL(for: clip) {
                                    ClipboardPreviewBitmap(url: url, pixels: Int(160 * displayScale))
                                        .frame(maxWidth: 160, maxHeight: 96, alignment: .leading)
                                        .clipShape(RoundedRectangle(cornerRadius: 4))
                                } else {
                                    Text(verbatim: clip.text ?? clip.displayText)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if item.kind == .image, let url = store.imageURL(for: item) {
                ClipboardImagePreview(url: url, turns: palette.editingClip ? turns : 0).id(url)
            } else if palette.editingClip {
                TextEditor(text: $draft).focused($textFocused)
            } else {
                ScrollView {
                    Text(verbatim: item.text ?? "")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: palette.editingClip) { _, editing in textFocused = editing && item.kind == .text }
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 24, height: 22) }
            .buttonStyle(.bordered).accessibilityLabel(label)
    }

    private func toggleEditing() {
        failed = false
        if palette.editingClip {
            if item.kind == .image {
                saving = true
                PendingFileOperations.shared.start {
                    let saved = await store.rotate(item, quarterTurns: turns)
                    saving = false
                    guard palette.previewID == item.id else { return }
                    failed = !saved
                    if saved { palette.editingClip = false }
                }
                return
            }
            guard store.edit(item, text: draft) else { failed = true; return }
        } else {
            draft = item.text ?? ""
            turns = 0
        }
        palette.editingClip.toggle()
    }
}

private struct ClipboardPreviewBitmap: View {
    let url: URL
    let pixels: Int
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .task(id: url) {
            image = nil
            let next = await ClipboardStore.decodePreview(url: url, pixels: pixels)
            if !Task.isCancelled { image = next }
        }
    }
}

private struct ClipboardImagePreview: View {
    let url: URL
    let turns: Int
    @Environment(\.displayScale) private var displayScale
    @State private var image: NSImage?
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1

    var body: some View {
        GeometryReader { geometry in
            let pixels = max(1, Int(ceil(max(geometry.size.width, geometry.size.height) * displayScale * zoom)))
            Group {
                if let image, image.size.width > 0, image.size.height > 0 {
                    let rotated = !turns.isMultiple(of: 2)
                    let w = rotated ? image.size.height : image.size.width
                    let h = rotated ? image.size.width : image.size.height
                    let scale = min(geometry.size.width / w, geometry.size.height / h) * bounded(zoom * magnification)
                    ScrollView([.horizontal, .vertical]) {
                        Image(nsImage: image).resizable().interpolation(.high)
                            .frame(width: image.size.width * scale, height: image.size.height * scale)
                            .rotationEffect(.degrees(Double(turns) * 90))
                            .frame(width: w * scale, height: h * scale)
                            .accessibilityLabel(L10n.imagePreview)
                    }
                    .defaultScrollAnchor(.topLeading)
                    .gesture(MagnifyGesture()
                        .updating($magnification) { value, state, _ in state = value.magnification }
                        .onEnded { zoom = bounded(zoom * $0.magnification) })
                    .onTapGesture(count: 2) { zoom = zoom == 1 ? 2 : 1 }
                    .accessibilityAction(named: "放大") { zoom = bounded(zoom * 2) }
                    .accessibilityAction(named: "缩小") { zoom = bounded(zoom / 2) }
                } else {
                    Text(L10n.imagePreviewUnavailable).foregroundStyle(.secondary)
                }
            }
            .task(id: pixels) {
                let bitmap = await ClipboardStore.decodePreview(url: url, pixels: pixels)
                guard !Task.isCancelled else { return }
                image = bitmap.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            }
        }
    }

    private func bounded(_ value: CGFloat) -> CGFloat { min(8, max(1, value)) }
}
