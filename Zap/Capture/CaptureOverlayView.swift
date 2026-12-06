import AppKit

final class CaptureWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

final class CaptureMosaicPreview {
    let patches: [CaptureRenderer.MosaicPatch]

    init(patches: [CaptureRenderer.MosaicPatch]) { self.patches = patches }
}

struct CaptureCanvasState {
    var background: CGImage
    var selection: CGRect?
    /// Mosaic-only composite of the crop. The selection hole itself always shows `background`.
    var preview: CaptureMosaicPreview?
    var marks: [CaptureMark]
    var draft: CaptureMark?
    var cropSize: CGSize?
    var hint: String
}

final class CaptureOverlayView: NSView {
    let displayID: CGDirectDisplayID
    weak var session: CaptureSession?

    private var pointerTracking: NSTrackingArea?
    private let screenshotLayer = CALayer()
    private let dimmingLayer = CAShapeLayer()
    private var displayedBackground: CGImage?
    private var previousSelection: CGRect?
    private var previousHint: String?
    private var previousMarks: [CaptureMark] = []
    private var previousMarkBounds: [CGRect] = []
    private var previousDraftBounds = CGRect.null
    private var previousPreview: CaptureMosaicPreview?
    private var previousCropSize: CGSize?
    private lazy var annotationView = CaptureOverlayAnnotationView(owner: self)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        session?.updateLoupe(in: self, point: convert(event.locationInWindow, from: nil))
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { session?.loupe.hide() }
    override func flagsChanged(with event: NSEvent) { session?.loupe.flagsChanged(event.modifierFlags) }

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(frame: .zero)

        wantsLayer = true
        // Keep the frozen screenshot separate so drag updates don't redraw its full-resolution pixels in AppKit.
        screenshotLayer.actions = ["contents": NSNull(), "contentsScale": NSNull(), "bounds": NSNull(), "position": NSNull()]
        dimmingLayer.actions = ["path": NSNull(), "bounds": NSNull(), "position": NSNull()]
        screenshotLayer.contentsGravity = .resize
        screenshotLayer.minificationFilter = .linear
        screenshotLayer.magnificationFilter = .linear
        dimmingLayer.fillColor = NSColor.black.withAlphaComponent(0.45).cgColor
        dimmingLayer.fillRule = .evenOdd
        layer?.addSublayer(screenshotLayer)
        layer?.addSublayer(dimmingLayer)
        annotationView.frame = bounds
        annotationView.autoresizingMask = [.width, .height]
        addSubview(annotationView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var needsPanelToBecomeKey: Bool { true }

    override func layout() {
        super.layout()
        annotationView.frame = bounds
        updateCanvasLayers()
        annotationView.setNeedsDisplay(bounds)
    }

    // The initial press may also activate Zap or switch the key display.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        discardCursorRects()
        let cursor: NSCursor = (session?.usesCrosshair(on: displayID) ?? true) ? .crosshair : .arrow
        addCursorRect(bounds, cursor: cursor)
    }

    func prepareCanvasForDisplay() {
        invalidateCanvas()
        annotationView.setNeedsDisplay(bounds)
    }

    func invalidateCanvas(strokeSegment: CaptureMark? = nil) {
        let state = session?.canvasState(for: displayID)
        updateCanvasLayers(state: state)
        let selection = state?.selection.flatMap { $0.width > 1 && $0.height > 1 ? $0 : nil }
        let hint = state?.hint ?? ""
        let preview = state?.preview
        let marks = state?.marks ?? []
        let cropSize = state?.cropSize
        let geometryChanged = previousSelection != selection || previousCropSize != cropSize
        if geometryChanged {
            if let previousSelection { invalidate(previousSelection.insetBy(dx: -48, dy: -48)) }
            if let selection { invalidate(selection.insetBy(dx: -48, dy: -48)) }
            previousMarkBounds.removeAll()
            previousDraftBounds = .null
        }
        if let selection, let cropSize {
            func markBounds(_ mark: CaptureMark) -> CGRect {
                Self.markBounds(mark, selection: selection, imageSize: cropSize)
            }
            if geometryChanged || previousMarks != marks {
                let first = geometryChanged ? 0 : zip(previousMarks, marks).prefix { $0 == $1 }.count
                let tail = geometryChanged ? 0 : zip(previousMarks.dropFirst(first).reversed(),
                                                     marks.dropFirst(first).reversed()).prefix { $0 == $1 }.count
                let before = previousMarkBounds.dropFirst(first).dropLast(tail)
                let after = marks.indices.dropFirst(first).dropLast(tail).map { index in
                    if !geometryChanged, previousMarks.indices.contains(index),
                       case .text(let text, let origin, let size) = marks[index],
                       case .text(text, let oldOrigin, size) = previousMarks[index] {
                        let dx = (origin.x - oldOrigin.x) * selection.width / cropSize.width
                        let dy = (oldOrigin.y - origin.y) * selection.height / cropSize.height
                        return previousMarkBounds[index].offsetBy(dx: dx, dy: dy)
                    }
                    return markBounds(marks[index])
                }
                if !geometryChanged {
                    before.forEach(invalidate)
                    after.forEach(invalidate)
                }
                previousMarkBounds.replaceSubrange(first..<(previousMarkBounds.count - tail), with: after)
            }
            if !geometryChanged, previousPreview !== preview {
                let old = previousPreview?.patches ?? []
                let new = preview?.patches ?? []
                let shared = zip(old, new).prefix { $0.image === $1.image }.count
                for patch in old.dropFirst(shared) + new.dropFirst(shared) {
                    invalidate(Self.viewRect(fromPixelRect: patch.rect, selection: selection, imageSize: cropSize)
                        .insetBy(dx: -1, dy: -1))
                }
            }
            if let strokeSegment {
                let damage = markBounds(strokeSegment)
                previousDraftBounds = previousDraftBounds.union(damage)
                invalidate(damage)
            } else {
                let next = state?.draft.map(markBounds) ?? .null
                if next != previousDraftBounds || state?.draft != nil {
                    invalidate(previousDraftBounds)
                    invalidate(next)
                }
                previousDraftBounds = next
            }
        }
        if previousHint != hint {
            invalidate(CGRect(x: 0, y: 0, width: bounds.width, height: 56))
        }
        previousSelection = selection
        previousCropSize = cropSize
        previousHint = hint
        previousMarks = marks
        previousPreview = preview
    }

    private func invalidate(_ rect: CGRect) {
        let damage = rect.integral.intersection(bounds)
        if !damage.isNull && !damage.isEmpty { annotationView.setNeedsDisplay(damage) }
    }

    private func updateCanvasLayers(state suppliedState: CaptureCanvasState? = nil) {
        guard let state = suppliedState ?? session?.canvasState(for: displayID) else { return }
        let resized = screenshotLayer.frame != bounds
        let imageChanged = displayedBackground !== state.background
        if resized {
            screenshotLayer.frame = bounds
            dimmingLayer.frame = bounds
        }
        if imageChanged {
            screenshotLayer.contents = state.background
            displayedBackground = state.background
        }
        if (resized || imageChanged), bounds.width > 0 {
            screenshotLayer.contentsScale = CGFloat(state.background.width) / bounds.width
        }
        let selection = state.selection.flatMap { $0.width > 1 && $0.height > 1 ? $0 : nil }
        guard resized || previousSelection != selection || dimmingLayer.path == nil else { return }
        let path = CGMutablePath()
        path.addRect(bounds)
        if let selection { path.addRect(selection) }
        dimmingLayer.path = path
    }

    fileprivate func drawAnnotations(in dirty: NSRect) {
        guard let state = session?.canvasState(for: displayID) else { return }
        if let selection = state.selection, selection.width > 1, selection.height > 1 {
            if let preview = state.preview, let cropSize = state.cropSize, dirty.intersects(selection) {
                NSGraphicsContext.current?.saveGraphicsState()
                NSBezierPath(rect: selection).addClip()
                NSGraphicsContext.current?.imageInterpolation = .none
                for patch in preview.patches {
                    let rect = Self.viewRect(fromPixelRect: patch.rect, selection: selection, imageSize: cropSize)
                    if rect.intersects(dirty) { drawImage(patch.image, in: rect) }
                }
                NSGraphicsContext.current?.restoreGraphicsState()
            }

            if dirty.intersects(selection) {
                NSColor.white.setStroke()
                let border = NSBezierPath(rect: selection.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 1
                border.stroke()
            }

            if let cropSize = state.cropSize {
                for (index, mark) in state.marks.enumerated() {
                    let region = previousMarkBounds.indices.contains(index) ? previousMarkBounds[index]
                        : Self.markBounds(mark, selection: selection, imageSize: cropSize)
                    if dirty.intersects(region) {
                        drawMark(mark, selection: selection, imageSize: cropSize, drafting: false)
                    }
                }
                if let draft = state.draft, dirty.intersects(previousDraftBounds) {
                    drawMark(draft, selection: selection, imageSize: cropSize, drafting: true)
                }
            }
            if dirty.intersects(selection.insetBy(dx: -8, dy: -40)) {
                drawSizeLabel(for: selection, cropSize: state.cropSize, background: state.background)
            }
        }
        if dirty.minY < 56 { drawHint(state.hint) }
    }

    override func mouseDown(with event: NSEvent) {
        session?.loupe.hide()
        session?.mouseDown(displayID: displayID, point: convert(event.locationInWindow, from: nil))
    }

    override func mouseDragged(with event: NSEvent) {
        session?.mouseDragged(displayID: displayID, point: convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        session?.mouseUp(displayID: displayID, point: convert(event.locationInWindow, from: nil))
    }

    override func keyDown(with event: NSEvent) {
        session?.keyDown(event)
    }

    private func drawImage(_ image: CGImage, in rect: CGRect) {
        NSImage(cgImage: image, size: rect.size).draw(
            in: rect,
            from: .zero,
            operation: .copy,
            fraction: 1
        )
    }

    private func drawMark(_ mark: CaptureMark, selection: CGRect, imageSize: CGSize, drafting: Bool) {
        let ink = NSColor(srgbRed: 0.90, green: 0.15, blue: 0.18, alpha: 1)
        switch mark {
        case .arrow(let from, let to):
            let start = CaptureGeometry.viewPoint(fromCropPixel: from, selection: selection, imageSize: imageSize)
            let end = CaptureGeometry.viewPoint(fromCropPixel: to, selection: selection, imageSize: imageSize)
            ink.setStroke()
            let line = NSBezierPath()
            line.move(to: start)
            line.line(to: end)
            line.lineWidth = 2
            line.lineCapStyle = .round
            line.stroke()
            if let head = ArrowGeometry.headPoints(from: start, to: end, length: 12) {
                let path = NSBezierPath()
                path.move(to: head.0)
                path.line(to: end)
                path.line(to: head.1)
                path.close()
                ink.setFill()
                path.fill()
            }
        case .box(let rect):
            let viewRect = Self.viewRect(fromPixelRect: rect, selection: selection, imageSize: imageSize)
            let path = NSBezierPath(rect: viewRect)
            path.lineWidth = 2
            ink.setStroke()
            path.stroke()
        case .mosaic(let rect):
            guard drafting else { return }
            let viewRect = Self.viewRect(fromPixelRect: rect, selection: selection, imageSize: imageSize)
            let path = NSBezierPath(rect: viewRect)
            path.lineWidth = 2
            path.setLineDash([5, 3], count: 2, phase: 0)
            NSColor.white.setStroke()
            path.stroke()
        case .text(let string, let origin, let fontSize):
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let topLeft = CaptureGeometry.viewPoint(fromCropPixel: origin, selection: selection, imageSize: imageSize)
            let pointSize = max(12, fontSize * selection.height / max(imageSize.height, 1))
            let font = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
            let text = trimmed as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: ink
            ]
            text.draw(at: NSPoint(x: topLeft.x, y: topLeft.y - font.ascender), withAttributes: attributes)
        case .stroke(let points, let width, let alpha):
            guard points.count >= 2 else { return }
            let path = NSBezierPath()
            let first = CaptureGeometry.viewPoint(fromCropPixel: points[0], selection: selection, imageSize: imageSize)
            path.move(to: first)
            for point in points.dropFirst() {
                path.line(to: CaptureGeometry.viewPoint(fromCropPixel: point, selection: selection, imageSize: imageSize))
            }
            path.lineWidth = max(1, width * selection.height / max(imageSize.height, 1))
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            ink.withAlphaComponent(alpha).setStroke()
            path.stroke()
        }
    }

    private func drawSizeLabel(for selection: CGRect, cropSize: CGSize?, background: CGImage) {
        let pixelSize: CGSize
        if let cropSize {
            pixelSize = cropSize
        } else {
            let pixels = CaptureGeometry.cropPixels(
                selection: selection,
                screenSize: bounds.size,
                imageSize: CGSize(width: background.width, height: background.height)
            )
            pixelSize = CGSize(width: pixels.width, height: pixels.height)
        }
        guard pixelSize.width > 0, pixelSize.height > 0 else { return }
        let text = "\(Int(pixelSize.width)) × \(Int(pixelSize.height))" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = text.size(withAttributes: attributes)
        let label = NSSize(width: textSize.width + 12, height: textSize.height + 6)
        var origin = NSPoint(x: selection.maxX - label.width, y: selection.minY - label.height - 6)
        if origin.y < 8 {
            origin.y = selection.minY + 6
        }
        if origin.x < 8 {
            origin.x = 8
        }
        let rect = NSRect(origin: origin, size: label)
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
        text.draw(at: NSPoint(x: rect.minX + 6, y: rect.minY + 3), withAttributes: attributes)
    }

    private func drawHint(_ hint: String) {
        guard !hint.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let text = hint as NSString
        let textSize = text.size(withAttributes: attributes)
        let rect = NSRect(
            x: (bounds.width - textSize.width) / 2 - 12,
            y: 18,
            width: textSize.width + 24,
            height: textSize.height + 10
        )
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
        text.draw(at: NSPoint(x: rect.minX + 12, y: rect.minY + 5), withAttributes: attributes)
    }

    static func markBounds(_ mark: CaptureMark, selection: CGRect, imageSize: CGSize) -> CGRect {
        func point(_ pixel: CGPoint) -> CGPoint {
            CaptureGeometry.viewPoint(fromCropPixel: pixel, selection: selection, imageSize: imageSize)
        }
        func extent(_ points: [CGPoint], padding: CGFloat) -> CGRect {
            points.reduce(CGRect.null) { $0.union(CGRect(origin: point($1), size: .zero)) }
                .insetBy(dx: -padding, dy: -padding)
        }
        switch mark {
        case .arrow(let start, let end):
            return extent([start, end], padding: 14)
        case .box(let rect), .mosaic(let rect):
            return viewRect(fromPixelRect: rect, selection: selection, imageSize: imageSize).insetBy(dx: -3, dy: -3)
        case .stroke(let points, let width, _):
            return extent(points, padding: max(1, width * selection.height / max(imageSize.height, 1)) / 2 + 2)
        case .text(let string, let origin, let fontSize):
            let topLeft = point(origin)
            let pointSize = max(12, fontSize * selection.height / max(imageSize.height, 1))
            let font = NSFont.systemFont(ofSize: pointSize, weight: .semibold)
            let text = string.trimmingCharacters(in: .whitespacesAndNewlines) as NSString
            let size = text.size(withAttributes: [.font: font])
            return CGRect(x: topLeft.x, y: topLeft.y - font.ascender, width: size.width, height: size.height)
                .insetBy(dx: -pointSize, dy: -pointSize)
        }
    }

    private static func viewRect(fromPixelRect rect: CGRect, selection: CGRect, imageSize: CGSize) -> CGRect {
        let rect = CaptureGeometry.normalized(rect)
        let topLeft = CaptureGeometry.viewPoint(
            fromCropPixel: CGPoint(x: rect.minX, y: rect.minY),
            selection: selection,
            imageSize: imageSize
        )
        let bottomRight = CaptureGeometry.viewPoint(
            fromCropPixel: CGPoint(x: rect.maxX, y: rect.maxY),
            selection: selection,
            imageSize: imageSize
        )
        return CaptureGeometry.normalized(
            CGRect(x: topLeft.x, y: topLeft.y, width: bottomRight.x - topLeft.x, height: bottomRight.y - topLeft.y)
        )
    }
}

private final class CaptureOverlayAnnotationView: NSView {
    private weak var owner: CaptureOverlayView?

    init(owner: CaptureOverlayView) {
        self.owner = owner
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        owner?.drawAnnotations(in: dirtyRect)
    }
}
