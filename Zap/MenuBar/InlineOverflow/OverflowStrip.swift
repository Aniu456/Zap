import AppKit

@MainActor final class OverflowStrip: NSPanel {
    let view = OverflowContents()
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ r: NSRect, to screen: NSScreen?) -> NSRect { r }
    init(rect: CGRect) {
        super.init(
            contentRect: rect, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        isMovable = false
        hasShadow = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        ignoresMouseEvents = false
        view.frame = NSRect(origin: .zero, size: rect.size)
        view.autoresizingMask = [.width, .height]
        contentView = view
        setFrame(rect, display: false)
    }
    func isUnobstructed(at point: CGPoint) -> Bool {
        guard windowNumber > 0,
            let windows = CGWindowListCopyWindowInfo(
                .optionOnScreenAboveWindow, CGWindowID(windowNumber)) as? [[String: Any]]
        else { return false }
        return !windows.contains { window in
            guard let raw = window[kCGWindowBounds as String] as? [String: Any],
                let rect = CGRect(dictionaryRepresentation: raw as CFDictionary)
            else { return false }
            return rect.contains(point)
        }
    }
    @discardableResult
    func present(_ rect: CGRect, below other: Int? = nil) -> Bool {
        if frame != rect { setFrame(rect, display: false) }
        guard frame == rect else {
            orderOut(nil)
            return false
        }
        view.needsDisplay = true
        if !isVisible {
            if let other { order(.below, relativeTo: other) } else { orderFrontRegardless() }
        }
        guard isVisible, frame == rect else {
            orderOut(nil)
            return false
        }
        return true
    }
}

@MainActor final class OverflowContents: NSView {
    struct Entry {
        let target: OverflowTarget
        let surface: OverflowSurface
        let limitation: OverflowLimitation?
    }
    var entries = [Entry]()
    var selected: Int? {
        didSet {
            guard oldValue != selected else { return }
            invalidateSelection(oldValue)
            invalidateSelection(selected)
        }
    }

    private func invalidateSelection(_ index: Int?) {
        guard let index, entries.indices.contains(index) else { return }
        let x = entries.prefix(index).reduce(leading) { $0 + $1.target.presentation.rect.width }
        setNeedsDisplay(CGRect(x: x, y: 0, width: entries[index].target.presentation.rect.width, height: bounds.height))
    }
    var expanded = false
    var color: (Bool, CGFloat) = (true, 1)
    var action: ((Int) -> Void)?
    var hover: ((Int?) -> Void)? {
        didSet {
            if let area, hover == nil {
                removeTrackingArea(area)
                self.area = nil
            }
            if area == nil, hover != nil {
                let track = NSTrackingArea(
                    rect: .zero,
                    options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved],
                    owner: self, userInfo: nil)
                addTrackingArea(track)
                area = track
            }
        }
    }
    private var area: NSTrackingArea?
    var prepare: ((Int) -> Void)?
    var cancelPreparation: (() -> Void)?
    var stationaryImage: CGImage?
    var shieldFrame: OverflowShield.Frame?
    var backdrop: CGImage?
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    var leading: CGFloat = 0
    private var down: (frame: CGRect, index: Int, target: OverflowTarget?)?

    /// Reveal the already positioned row from the notch. Only the clip
    /// changes, so a moving symbol can never cross another item's hit box.
    func revealFromRight() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !bounds.isEmpty else { return }
        wantsLayer = true
        guard let layer else { return }
        let clip = CALayer()
        clip.anchorPoint = CGPoint(x: 1, y: 0.5)
        clip.frame = bounds
        clip.backgroundColor = NSColor.white.cgColor
        let animation = CABasicAnimation(keyPath: "transform.scale.x")
        animation.fromValue = min(1, 32 / bounds.width)
        animation.toValue = 1
        animation.duration = 0.115
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak layer, weak clip] in
            if layer?.mask === clip { layer?.mask = nil }
        }
        layer.mask = clip
        clip.add(animation, forKey: "reveal")
        CATransaction.commit()
    }

    func updateHelp() {
        let help: String?
        switch entries.lazy.compactMap(\.limitation).first {
        case .moveZap: help = L10n.inlineOverflowMoveZap
        case .inactiveDisplay: help = L10n.inlineOverflowActivateDisplay
        case .unsupported: help = L10n.inlineOverflowUnavailable
        case nil: help = nil
        }
        if toolTip != help {
            toolTip = help
            setAccessibilityHelp(help)
        }
    }

    private func hit(_ point: NSPoint) -> Int? {
        guard bounds.contains(point), point.x >= leading else { return nil }
        if entries.isEmpty { return -1 }
        var x = leading
        for (i, e) in entries.enumerated() {
            x += e.target.presentation.rect.width
            if point.x < x { return i }
        }
        return nil
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        hover?(hit(convert(event.locationInWindow, from: nil)))
    }
    override func mouseExited(with event: NSEvent) { hover?(nil) }
    func observeMenuHover(at point: NSPoint) { hover?(hit(point)) }

    // A foreign NSMenu can consume the dismissing mouse-down. Route only
    // events inside our visible strip through the same hit test as local ones.
    func observeMenuClick(at point: NSPoint, pressed: Bool) {
        let index = hit(point)
        if pressed {
            if index != nil { startClick(index) }
        } else if down != nil {
            endClick(index)
        }
    }

    override func mouseDown(with event: NSEvent) {
        startClick(hit(convert(event.locationInWindow, from: nil)))
    }
    private func startClick(_ index: Int?) {
        down = nil
        guard let i = index, let window else { return }
        guard i < 0 || entries[i].limitation == nil else { return }
        layer?.mask = nil
        down = (window.frame, i, i < 0 ? nil : entries[i].target)
        if i >= 0 {
            prepare?(i)
        }
    }
    override func mouseUp(with event: NSEvent) {
        endClick(hit(convert(event.locationInWindow, from: nil)))
    }
    private func endClick(_ index: Int?) {
        guard down != nil else { return }
        var accepted = false
        defer {
            down = nil
            if !accepted {
                cancelPreparation?()
            }
        }
        guard let down, let i = index, i == down.index, window?.frame == down.frame else { return }
        // A live item may resize or exit between mouse-down and mouse-up.
        guard i < 0 || (entries[i].limitation == nil && down.target?.sameItem(as: entries[i].target) == true)
        else { return }
        accepted = true
        action?(i)
    }

    override func accessibilityPerformPress() -> Bool {
        guard entries.isEmpty, let action else { return false }
        action(-1)
        return true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.clear(bounds)
        if let stationaryImage {
            c.interpolationQuality = .none
            c.setBlendMode(.copy)
            c.draw(stationaryImage, in: bounds)
            if let shieldFrame {
                for tile in shieldFrame.tiles.values where needsToDraw(tile.rect) {
                    c.saveGState()
                    c.clip(to: tile.rect)
                    c.draw(shieldFrame.background, in: bounds)
                    c.setBlendMode(.normal)
                    c.draw(tile.image, in: tile.rect)
                    c.restoreGState()
                }
            }
            return
        }
        let ink = NSColor(white: color.0 ? 1 : 0, alpha: color.1)
        if entries.isEmpty {
            let symbol = expanded ? "chevron.right.2" : "chevron.left.2"
            guard
                let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12.2, weight: .medium))
            else { return }
            let r = CGRect(
                x: bounds.midX - img.size.width / 2, y: bounds.midY - img.size.height / 2,
                width: img.size.width, height: img.size.height)
            guard let mask = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
            c.saveGState()
            c.clip(to: r, mask: mask)
            c.setFillColor(ink.cgColor)
            c.fill(bounds)
            c.restoreGState()
            return
        }
        if let backdrop {
            c.saveGState()
            c.setBlendMode(.copy)
            c.interpolationQuality = .high
            c.draw(backdrop, in: bounds)
            c.restoreGState()
        }
        var x = leading
        for (index, entry) in entries.enumerated() {
            let image = entry.surface
            let width = entry.target.presentation.rect.width
            defer { x += width }
            guard needsToDraw(CGRect(x: x, y: 0, width: width, height: bounds.height)) else { continue }
            let s = window?.backingScaleFactor ?? 1
            let rect = CGRect(
                x: x, y: ((bounds.height - image.height) * s / 2).rounded() / s,
                width: width, height: image.height)
            c.saveGState()
            if selected == index {
                let hit = CGRect(x: x, y: 0, width: width, height: bounds.height).insetBy(dx: 1, dy: 3)
                let radius = min(11, hit.height * 0.5)
                c.addPath(CGPath(roundedRect: hit, cornerWidth: radius, cornerHeight: radius, transform: nil))
                c.setFillColor(NSColor(white: color.0 ? 1 : 0, alpha: 0.15).cgColor)
                c.fillPath()
            }
            c.interpolationQuality = .high
            let enabled: CGFloat = entry.limitation == nil ? 1 : 0.42
            if image.template && (color.0 != image.white || color.1 > image.opacity + 0.15) {
                c.clip(to: rect, mask: image.image)
                c.setFillColor(
                    NSColor(white: color.0 ? 1 : 0, alpha: enabled * min(1, color.1 / image.opacity)).cgColor)
                c.fill(rect)
            } else {
                c.setAlpha(enabled * min(1, color.1 / max(image.opacity, 0.01)))
                c.draw(image.image, in: rect)
            }
            c.restoreGState()
        }
    }
}
