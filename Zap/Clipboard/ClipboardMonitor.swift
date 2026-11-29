import AppKit
import ImageIO

@MainActor
final class ClipboardMonitor {
    static let shared = ClipboardMonitor()

    private var timer: Timer?
    private var lastChangeCount: Int

    private init() {
        lastChangeCount = NSPasteboard.general.changeCount
    }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 0.4, repeats: true) { _ in
            MainActor.assumeIsolated {
                ClipboardMonitor.shared.poll()
            }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func poll() {
        let pasteboard = NSPasteboard.general
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        if ClipboardStore.shared.isApplyingPasteboard { return }
        if ClipboardStore.shared.consumeIgnored(count) { return }
        ClipboardStore.shared.discardPasteFiles()
        ClipboardStore.shared.clearPasteboardSelection()
        ingest(pasteboard)
    }

    private func ingest(_ pasteboard: NSPasteboard) {
        if shouldSkip(pasteboard) { return }
        let source = pasteboard.string(forType: .init("org.nspasteboard.source"))
            ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let string = pasteboard.string(forType: .string)
        let count = pasteboard.changeCount
        let png = pasteboard.data(forType: .png).flatMap { ClipboardPolicy.acceptsImageByteCount($0.count) ? $0 : nil }
        let jpeg = png == nil ? pasteboard.data(forType: .init("public.jpeg")) : nil
        let tiff = png == nil ? pasteboard.data(forType: .tiff) : nil
        let urls = string.map(ClipboardPolicy.acceptsText) != true && png == nil
            ? pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] : nil
        let store = ClipboardStore.shared
        store.enqueueInput {
            var image = png
            if image == nil, jpeg != nil || tiff != nil {
                image = await Task.detached(priority: .utility) {
                    for case let bytes? in [jpeg, tiff] {
                        guard let data = Self.convertToPNG(bytes),
                              ClipboardPolicy.acceptsImageByteCount(data.count) else { continue }
                        return data
                    }
                    return nil as Data?
                }.value
            }
            if let image, !((string?.count ?? 0) > 300 && image.count < 32_000) {
                let caption = string.flatMap { !$0.isEmpty && $0.count <= 300 ? $0 : nil }
                await store.ingestPNG(image, caption: caption, source: source, changeCount: count)
            } else if let string, ClipboardPolicy.acceptsText(string) {
                store.recordText(string, source: source, changeCount: count)
            } else if let urls, !urls.isEmpty {
                let text = urls.map { $0.isFileURL ? $0.path : $0.absoluteString }.joined(separator: "\n")
                store.recordText(text, source: source, changeCount: count)
            }
        }
    }

    nonisolated static func convertToPNG(_ bytes: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? Int,
              let height = metadata[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let image: CGImage?
        if (metadata[kCGImagePropertyOrientation] as? Int ?? 1) == 1 {
            image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        } else {
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height)
            ] as CFDictionary)
        }
        return image.flatMap(CaptureRenderer.pngData)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func shouldSkip(_ pasteboard: NSPasteboard) -> Bool {
        let blocked: Set<NSPasteboard.PasteboardType> = [
            NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
            NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
        ]
        return pasteboard.types?.contains(where: { blocked.contains($0) }) ?? false
    }

}
