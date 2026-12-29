import AppKit

/// Status-window and AX bounds are different. Both are already expressed in
/// Quartz points. Move by the same delta, preserving the original AX insets.
struct OverflowAnchor: Sendable {
    let shift: CGFloat
    let destination: CGRect

    init?(row: OverflowRow, source: OverflowSlot, destination: CGRect) {
        let dx = source.rect.minX - destination.minX
        // On an unnotched screen the arrow itself can be the entire shift.
        let minimumShift: CGFloat = row.screen.left == nil ? 16 : 24
        guard row.hidden.contains(source), row.bounds.contains(destination),
            destination.size == source.rect.size, destination.minY == source.rect.minY,
            destination.maxX <= (row.screen.left ?? row.bounds.maxX),
            dx.isFinite, dx >= minimumShift, dx < row.bounds.width / 2
        else { return nil }
        shift = dx
        self.destination = destination
    }

    func matches(originalAX: CGRect, movedAX: CGRect) -> Bool {
        abs(originalAX.minX - shift - movedAX.minX) <= 1 && abs(originalAX.minY - movedAX.minY) <= 1
            && abs(originalAX.width - movedAX.width) <= 1 && abs(originalAX.height - movedAX.height) <= 1
    }
}

/// A hidden Zap can still move items to its left. It must belong to the
/// same contiguous run, on the display that owns the real status window.
enum OverflowLimitation: Equatable {
    case inactiveDisplay, moveZap, unsupported

    static func check(
        row: OverflowRow, ownFrame: CGRect?, source: OverflowSlot, canResize: Bool
    ) -> Self? {
        guard let ownFrame, row.bounds.contains(ownFrame) else { return .inactiveDisplay }
        guard canResize, let own = OverflowProtection.localAnchor(in: row, frame: ownFrame),
            row.hidden.contains(source)
        else { return .unsupported }
        return own.rect.minX >= source.rect.maxX ? nil : .moveZap
    }
}

struct OverflowProtection: Equatable, Sendable {
    let row: OverflowRow
    let anchor: OverflowSlot
    let rect: CGRect
    let below: CGWindowID

    static func localAnchor(in row: OverflowRow, frame: CGRect) -> OverflowSlot? {
        let own = row.items.filter { $0.rect == frame }
        guard let first = row.first, own.count == 1, let slot = own.first, row.bounds.contains(frame),
            slot.shown ? frame.minX >= first.rect.minX : row.hidden.contains(slot)
        else { return nil }
        return slot
    }

    init?(row: OverflowRow, ownFrame: CGRect, shift: CGFloat, below: CGWindowID) {
        guard let first = row.first, let slot = Self.localAnchor(in: row, frame: ownFrame),
            row.hidden.contains(where: { $0.rect.maxX <= slot.rect.minX }),
            shift.isFinite, shift > 0, below != kCGNullWindowID
        else { return nil }
        // A hidden anchor can reorder visible system indicators on this
        // display. Protect the visible run up to the fixed rightmost item.
        let end = slot.shown ? slot.rect.maxX : row.items.last(where: { $0.shown })?.rect.minX ?? first.rect.maxX
        let start = max(row.screen.right ?? row.bounds.minX, first.rect.minX - shift - 2)
        guard start < end else { return nil }
        self.row = row
        anchor = slot
        rect = CGRect(x: start, y: row.bounds.minY, width: end - start, height: row.bounds.height)
        self.below = below
    }

    func capture() -> CGImage? {
        guard !Task.isCancelled, CGPreflightScreenCaptureAccess(), below != kCGNullWindowID,
            let image = CGWindowListCreateImage(rect, .optionOnScreenBelowWindow, below, .bestResolution),
            abs(CGFloat(image.width) - rect.width * row.screen.scale) <= 1,
            abs(CGFloat(image.height) - rect.height * row.screen.scale) <= 1
        else { return nil }
        return image
    }

    // Inherit cancellation from the gesture even on a cold capture.
    func captureForPress() async -> CGImage? { capture() }
}

/// A transient widening of Zap's own status window affects the active screen
/// only. NSStatusItem.length and inserting a new item would reflow *all* bars.
@MainActor
final class OverflowAlignment {
    private let protection: OverflowProtection
    private let windowIndex: OverflowWindowIndex
    private let cover: OverflowStrip
    private var restoreWidth: (() -> Void)?
    private var cleanup: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var refreshShield: Task<Void, Never>?
    private(set) var finished = false

    init(protection: OverflowProtection, windowIndex: OverflowWindowIndex = OverflowWindowIndex()) {
        self.protection = protection
        self.windowIndex = windowIndex
        cover = OverflowStrip(rect: protection.row.screen.cocoa(protection.rect))
    }

    static func widthConstraint(for button: NSStatusBarButton) -> NSLayoutConstraint? {
        guard let window = button.window, let content = window.contentView, let container = button.superview,
            content.frame.size == window.frame.size
        else { return nil }
        // This AppKit constraint is implementation-dependent. Only touch
        // the width constraint on this app's button and restore it exactly.
        let constraints = content.constraints.filter {
            $0.isActive && $0.firstAttribute == .width && $0.secondAttribute == .width
                && $0.secondItem === container
        }
        return constraints.count == 1 ? constraints.first : nil
    }

    /// The active menu bar can switch displays while a capture is in flight.
    /// Require both AppKit's display identity and the original Quartz bounds.
    private func ownsAnchor(_ window: NSWindow) -> Bool {
        let screen = protection.row.screen
        guard let id = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return false }
        return id.uint32Value == screen.id && screen.cocoa(window.frame) == protection.anchor.rect
    }

    func begin(plan: OverflowAnchor, button: NSStatusBarButton, image: CGImage) -> Bool {
        let screen = protection.row.screen
        let rect = screen.cocoa(protection.rect)
        guard !finished, restoreWidth == nil, cleanup == nil,
            let window = button.window, let content = window.contentView,
            ownsAnchor(window),
            let constraint = Self.widthConstraint(for: button)
        else { return false }
        cover.view.stationaryImage = image
        cover.view.setAccessibilityElement(false)
        guard cover.present(rect, below: Int(protection.below)) else { return false }
        cover.displayIfNeeded()
        CATransaction.flush()
        guard cover.isVisible, cover.frame == rect, coverIsOnScreen(),
            window === button.window, ownsAnchor(window),
            Self.widthConstraint(for: button) === constraint, !Task.isCancelled
        else {
            removeCover()
            return false
        }

        let size = content.frame.size
        restoreWidth = {
            window.setContentSize(size)
            constraint.isActive = true
        }
        constraint.isActive = false
        window.setContentSize(NSSize(width: size.width + plan.shift, height: size.height))
        refreshShield = Task.detached(priority: .utility) { [protection, weak view = cover.view] in
            guard var shield = OverflowShield(protection) else { return }
            while !Task.isCancelled {
                // Include capture and presentation in the budget, just like
                // the live strip. Never queue additional frames on a slow read.
                let interval = OverflowFrameInterval()
                if let update = shield.changedFrame() {
                    await MainActor.run { [weak view] in
                        guard !Task.isCancelled, let view, view.stationaryImage != nil else { return }
                        view.shieldFrame = update.frame
                        for rect in update.dirty { view.setNeedsDisplay(rect) }
                    }
                }
                await interval.wait()
            }
        }
        return true
    }

    private func coverIsOnScreen() -> Bool {
        let info =
            CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(cover.windowNumber))
            as? [[String: Any]]
        guard let window = info?.first, window[kCGWindowIsOnscreen as String] as? Bool == true,
            let data = window[kCGWindowBounds as String] as? [String: Any],
            let bounds = CGRect(dictionaryRepresentation: data as CFDictionary)
        else { return false }
        return bounds == protection.rect
    }

    /// Normal success, timeout and cancellation all take this path. The
    /// transaction outlives the click, and owns only its own cover.
    func restore() {
        guard let restoreWidth else { return }
        self.restoreWidth = nil
        restoreWidth()
        let screen = protection.row.screen
        monitorRestoration(
            isValid: {
                CGDisplayIsOnline(screen.id) != 0 && CGPreflightScreenCaptureAccess() && AXIsProcessTrusted()
            },
            read: { [windowIndex] in
                var index = windowIndex
                return index.rows(on: [screen], rescan: false).first
            }
        )
    }

    func monitorRestoration(
        isValid: @escaping @MainActor () -> Bool,
        read: @escaping @Sendable () -> OverflowRow?
    ) {
        guard !finished, cleanup == nil, restoreWidth == nil else { return }
        // A stalled WindowServer read must not keep the click shield alive.
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self?.removeCover()
        }
        cleanup = Task { [self] in
            let row = protection.row
            var state = OverflowRestoration(row: row, anchor: protection.anchor)
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
                guard !Task.isCancelled else { return }
                guard isValid() else { break }
                let actual = await Task.detached(priority: .userInitiated, operation: read).value
                guard !Task.isCancelled else { return }
                if state.sample(actual) { break }
            }
            removeCover()
        }
    }

    /// Forced teardown is reserved for lost permissions, screen/space changes,
    /// capture start, session suspension and application shutdown.
    func invalidate() {
        cleanup?.cancel()
        restoreWidth?()
        restoreWidth = nil
        removeCover()
    }

    // A closing strip still needs the stationary cover until restoration,
    // but no new pixel reads are necessary during that interval.
    func stopRefreshing() {
        refreshShield?.cancel()
        refreshShield = nil
    }

    private func removeCover() {
        stopRefreshing()
        expiry?.cancel()
        expiry = nil
        cleanup?.cancel()
        cover.orderOut(nil)
        cover.view.stationaryImage = nil
        cover.view.shieldFrame = nil
        finished = true
        cleanup = nil
    }
}
