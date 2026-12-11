import AppKit
import ImageIO

enum CaptureRenderer {
    static func render(base: CGImage, marks: [CaptureMark], mosaicPreview: CaptureMosaicPreview? = nil) -> CGImage? {
        if marks.isEmpty { return base }
        let width = base.width
        let height = base.height
        guard width > 0, height > 0, let context = makeContext(for: base) else { return nil }

        // Draw in the context's default space first. Flipping the CTM and then
        // drawing the screenshot turns the bitmap upside down, which is the jump
        // people see when the overlay swaps to this image. Annotations use a
        // top-left origin, so the flip happens only after the pixels are in place.
        context.interpolationQuality = .none
        context.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))

        let mosaics = marks.compactMap { mark -> CGRect? in
            if case .mosaic(let rect) = mark { return rect }
            return nil
        }
        if let mosaicPreview, mosaicPreview.patches.count == mosaics.count {
            // The session preview includes all preceding overlaps. Copy also preserves alpha.
            context.saveGState()
            context.setBlendMode(.copy)
            for patch in mosaicPreview.patches {
                let rect = patch.rect
                context.draw(patch.image, in: CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY,
                                                     width: rect.width, height: rect.height))
            }
            context.restoreGState()
        } else {
            for rect in mosaics { pixelate(context: context, imageWidth: width, imageHeight: height, rect: rect) }
        }

        context.saveGState()
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.clip(to: CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high

        let lineWidth = max(2, CGFloat(min(width, height)) / 240)
        let markColor = Self.markColor
        for mark in marks {
            switch mark {
            case .mosaic:
                break
            case .box(let rect):
                strokeBox(rect, lineWidth: lineWidth, color: markColor, in: context)
            case .arrow(let from, let to):
                strokeArrow(from: from, to: to, lineWidth: lineWidth, color: markColor, in: context)
            case .text(let string, let origin, let fontSize):
                drawText(string, at: origin, fontSize: fontSize, color: markColor, in: context)
            case .stroke(let points, let width, let alpha):
                strokePath(points, width: width, alpha: alpha, in: context)
            }
        }
        context.restoreGState()
        return context.makeImage()
    }

    struct MosaicPatch {
        let rect: CGRect
        let image: CGImage
    }

    /// Each patch uses the same block grid as export, including partial edge blocks.
    /// Earlier patches supply source pixels where mosaic marks overlap.
    static func mosaicPatch(base: CGImage, rect: CGRect, after patches: [MosaicPatch]) -> MosaicPatch? {
        let area = CaptureGeometry.pixelRect(from: rect, imageWidth: base.width, imageHeight: base.height)
        guard !area.isEmpty else { return nil }
        let pixels = CGRect(x: area.x, y: area.y, width: area.width, height: area.height)
        guard let cropped = base.cropping(to: pixels), let context = makeContext(for: cropped) else { return nil }
        let bounds = CGRect(origin: .zero, size: pixels.size)
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(cropped, in: bounds)
        for patch in patches where patch.rect.intersects(pixels) {
            let destination = CGRect(x: patch.rect.minX - pixels.minX, y: pixels.maxY - patch.rect.maxY,
                                     width: patch.rect.width, height: patch.rect.height)
            context.draw(patch.image, in: destination)
        }
        applyMosaic(context, width: area.width, height: area.height,
                    area: CaptureGeometry.PixelRect(x: 0, y: 0, width: area.width, height: area.height),
                    block: max(8, min(base.width, base.height) / 80))
        return context.makeImage().map { MosaicPatch(rect: pixels, image: $0) }
    }

    static func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    /// Encode an immutable render once, then use those bytes for copy and save.
    static func exportPNG(_ image: CGImage, to url: URL? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard let data = await CapturePNGCache.shared.data(for: image) else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        if let url { try data.write(to: url, options: .atomic) }
        return data
    }

    private static func makeContext(for base: CGImage) -> CGContext? {
        let width = base.width
        let height = base.height
        let colorSpace = base.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        if let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) {
            return context
        }
        return CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        )
    }

    private static func pixelate(context: CGContext, imageWidth: Int, imageHeight: Int, rect: CGRect) {
        let area = CaptureGeometry.pixelRect(from: rect, imageWidth: imageWidth, imageHeight: imageHeight)
        let block = max(8, min(imageWidth, imageHeight) / 80)
        applyMosaic(context, width: imageWidth, height: imageHeight, area: area, block: block)
    }

    private static func applyMosaic(_ context: CGContext, width: Int, height: Int,
                                    area: CaptureGeometry.PixelRect, block: Int) {
        guard !area.isEmpty, let data = context.data else { return }
        let bytesPerRow = context.bytesPerRow
        let count = bytesPerRow * height
        guard count > 0 else { return }
        let pixels = UnsafeMutableBufferPointer(
            start: data.assumingMemoryBound(to: UInt8.self),
            count: count
        )
        // The base image was drawn upright, so row 0 is the top. Mosaic rects use that origin.
        MosaicBuffer.pixelate(
            pixels: pixels,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            rect: area,
            block: block
        )
    }

    private static let markColor = CGColor(red: 0.90, green: 0.15, blue: 0.18, alpha: 1)

    private static func strokeBox(_ rect: CGRect, lineWidth: CGFloat, color: CGColor, in context: CGContext) {
        let rect = CaptureGeometry.normalized(rect).insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard rect.width > 0, rect.height > 0 else { return }
        context.setStrokeColor(color)
        context.setLineWidth(lineWidth)
        context.setLineJoin(.miter)
        context.stroke(rect)
    }

    private static func strokeArrow(from: CGPoint, to: CGPoint, lineWidth: CGFloat, color: CGColor, in context: CGContext) {
        context.setStrokeColor(color)
        context.setFillColor(color)
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.beginPath()
        context.move(to: from)
        context.addLine(to: to)
        context.strokePath()
        let headLength = max(14, lineWidth * 5)
        guard let head = ArrowGeometry.headPoints(from: from, to: to, length: headLength) else { return }
        context.beginPath()
        context.move(to: head.0)
        context.addLine(to: to)
        context.addLine(to: head.1)
        context.closePath()
        context.fillPath()
    }

    private static func strokePath(_ points: [CGPoint], width: CGFloat, alpha: CGFloat, in context: CGContext) {
        guard points.count >= 2 else { return }
        context.setStrokeColor(red: 0.90, green: 0.15, blue: 0.18, alpha: alpha)
        context.setLineWidth(max(1, width))
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.beginPath()
        context.move(to: points[0])
        for point in points.dropFirst() {
            context.addLine(to: point)
        }
        context.strokePath()
    }

    private static func drawText(_ string: String, at origin: CGPoint, fontSize: CGFloat, color: CGColor, in context: CGContext) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let font = NSFont.systemFont(ofSize: max(12, fontSize), weight: .semibold)
        let textColor = NSColor(cgColor: color) ?? NSColor(srgbRed: 0.90, green: 0.15, blue: 0.18, alpha: 1)
        let text = NSAttributedString(string: trimmed, attributes: [
            .font: font,
            .foregroundColor: textColor
        ])
        context.saveGState()
        // Core Text draws upward. Flip around the baseline so the glyphs run down the image.
        context.translateBy(x: origin.x, y: origin.y + font.pointSize)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.current = graphics
        text.draw(at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        context.restoreGState()
    }
}


private actor CapturePNGCache {
    static let shared = CapturePNGCache()

    // Keep the source alive so a recycled object address cannot identify another image.
    private final class Entry {
        let image: CGImage
        let data: Data

        init(image: CGImage, data: Data) {
            self.image = image
            self.data = data
        }
    }

    private let results: NSCache<CGImage, Entry> = {
        let cache = NSCache<CGImage, Entry>()
        cache.countLimit = 4
        cache.totalCostLimit = 96 * 1024 * 1024
        return cache
    }()
    private var pending: [ObjectIdentifier: Task<Data?, Never>] = [:]

    func data(for image: CGImage) async -> Data? {
        if let hit = results.object(forKey: image) { return hit.data }
        let key = ObjectIdentifier(image)
        if let task = pending[key] { return await task.value }
        let task = Task.detached(priority: .userInitiated) { CaptureRenderer.pngData(from: image) }
        pending[key] = task
        let encoded = await task.value
        pending[key] = nil
        if let encoded {
            results.setObject(Entry(image: image, data: encoded), forKey: image,
                              cost: image.bytesPerRow * image.height + encoded.count)
        }
        return encoded
    }
}
