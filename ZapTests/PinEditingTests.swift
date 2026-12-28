import AppKit
import XCTest
@testable import Zap

@MainActor
final class PinEditingTests: XCTestCase {
    func testPinZoomKeepsFullResolutionImageAndCloseControl() throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 240, height: 140, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 240, height: 70))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 70, width: 240, height: 70))
        let bitmap = try XCTUnwrap(context.makeImage())
        let frame = NSRect(x: 42, y: 50, width: 120, height: 70)
        let snapshot = CaptureSession.PinSnapshot(image: NSImage(cgImage: bitmap, size: frame.size),
            base: bitmap, marks: [], undo: [], redo: [], rendered: bitmap)
        let pin = PinWindowController(snapshot: snapshot, screenFrame: frame)
        defer { pin.close() }
        let reference = PinWindowController(snapshot: .init(image: snapshot.image, base: bitmap,
            marks: [], undo: [], redo: []), screenFrame: frame)
        defer { reference.close() }
        @MainActor func sample(_ window: NSWindow) throws -> [[CGFloat]] {
            let view = try XCTUnwrap(window.contentView)
            window.displayIfNeeded()
            let layer = try XCTUnwrap(view.layer)
            let target = try XCTUnwrap(CGContext(data: nil, width: Int(view.bounds.width), height: Int(view.bounds.height),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            layer.render(in: target)
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(target.makeImage()))
            return try [rep.pixelsHigh / 4, 3 * rep.pixelsHigh / 4].map { y in
                let color = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: y)?.usingColorSpace(.deviceRGB))
                return [color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent]
            }
        }
        let original = try sample(reference.window)
        XCTAssertNotEqual(original[0], original[1])
        let view = try XCTUnwrap(pin.window.contentView as? PinContentView)
        let menu = try XCTUnwrap(view.menu)
        for title in ["放大", "缩小", "恢复原始大小（100%）"] {
            menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
            pin.window.displayIfNeeded()
            let display = try XCTUnwrap(view.layer?.sublayers?.first { $0.contents as AnyObject? === bitmap })
            XCTAssertEqual(display.frame, view.bounds)
            XCTAssertTrue(view.subviews.contains { $0 is NSButton && view.bounds.contains($0.frame) })
            for (actual, expected) in zip(try sample(pin.window).joined(), original.joined()) {
                XCTAssertEqual(actual, expected, accuracy: 0.02)
            }
        }
        XCTAssertEqual(pin.window.frame, frame)
    }

    private func makePin() throws -> (PinWindowController, CaptureMark, NSRect) {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: 200, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let base = try XCTUnwrap(bitmap.cgImage)
        let mark = CaptureMark.box(CGRect(x: 12, y: 10, width: 16, height: 18))
        let frame = NSRect(x: 75, y: 90, width: 100, height: 50)
        let snapshot = CaptureSession.PinSnapshot(image: NSImage(cgImage: base, size: frame.size),
                                                  base: base, marks: [mark], undo: [[]], redo: [])
        return (PinWindowController(snapshot: snapshot, screenFrame: frame), mark, frame)
    }

    func testTrackpadZoomKeepsPointerAndAnnotationCoordinates() throws {
        let (pin, mark, frame) = try makePin()
        defer { pin.close() }
        let view = try XCTUnwrap(pin.window.contentView)
        XCTAssertTrue(view.gestureRecognizers.contains { $0 is NSMagnificationGestureRecognizer })
        let point = NSPoint(x: 20, y: 10)
        pin.updatePinch(.began, magnification: 0, at: point)
        pin.updatePinch(.changed, magnification: 0.5, at: point)
        pin.updatePinch(.changed, magnification: 1, at: NSPoint(x: 30, y: 15))
        pin.updatePinch(.ended, magnification: 1, at: NSPoint(x: 40, y: 20))
        XCTAssertEqual(pin.window.frame, NSRect(x: 55, y: 80, width: 200, height: 100))

        let menu = try XCTUnwrap(view.menu)
        menu.performActionForItem(at: menu.indexOfItem(withTitle: L10n.toolBox))
        let canvas = try XCTUnwrap(pin.window.contentView as? CaptureOverlayView)
        XCTAssertTrue(canvas.gestureRecognizers.contains { $0 is NSMagnificationGestureRecognizer })
        pin.updatePinch(.began, magnification: 0, at: NSPoint(x: 40, y: 20))
        pin.updatePinch(.changed, magnification: -0.5, at: point)
        pin.updatePinch(.ended, magnification: -0.5, at: point)
        XCTAssertEqual(pin.window.frame, frame)
        let state = try XCTUnwrap(canvas.session?.canvasState(for: canvas.displayID))
        XCTAssertEqual(state.selection, NSRect(origin: .zero, size: frame.size))
        XCTAssertEqual(state.marks, [mark])
    }

    func testPreciseScrollZoomIgnoresHorizontalSwipesAndMomentum() throws {
        let (pin, _, frame) = try makePin()
        defer { pin.close() }
        let view = try XCTUnwrap(pin.window.contentView)
        func scroll(x: Int32, y: Int32, momentum: Bool = false) throws {
            let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                           wheel1: y, wheel2: x, wheel3: 0))
            if momentum { cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 1) }
            view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: cg)))
        }
        try scroll(x: 30, y: 2)
        try scroll(x: 0, y: 20, momentum: true)
        XCTAssertEqual(pin.window.frame, frame)
        try scroll(x: 0, y: 20)
        XCTAssertGreaterThan(pin.window.frame.width, frame.width)
        XCTAssertLessThan(pin.window.frame.width, frame.width * 1.1)
    }

    func testSavingUsesTheOriginatingPinBeforeAndDuringEditing() async throws {
        let (pin, _, _) = try makePin()
        defer { pin.close() }
        let menu = try XCTUnwrap(pin.window.contentView?.menu)
        for editing in [false, true] {
            if editing { menu.performActionForItem(at: menu.indexOfItem(withTitle: L10n.toolBox)) }
            menu.performActionForItem(at: menu.indexOfItem(withTitle: L10n.saveCapture))
            for _ in 0..<100 where pin.window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
            let sheet = try XCTUnwrap(pin.window.attachedSheet)
            XCTAssertNil(NSApp.modalWindow)
            pin.window.endSheet(sheet, returnCode: .cancel)
            for _ in 0..<100 where pin.window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertTrue(pin.window.isVisible)
            XCTAssertEqual(pin.window.level, .floating)
        }
    }

    func testContextMenuCombinesPinControlsAndSelectedEditingActions() throws {
        let (pin, mark, frame) = try makePin()
        defer { pin.close() }

        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown,
            location: NSPoint(x: 10, y: 10), modifierFlags: [], timestamp: 0,
            windowNumber: pin.window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(pin.window.contentView?.menu(for: event))
        func choose(_ title: String) throws {
            menu.delegate?.menuNeedsUpdate?(menu)
            let item = try XCTUnwrap(menu.item(withTitle: title))
            XCTAssertTrue(item.isEnabled)
            XCTAssertFalse(item.isHidden)
            menu.performActionForItem(at: menu.index(of: item))
        }
        menu.delegate?.menuNeedsUpdate?(menu)
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem && !$0.isHidden }.map(\.title),
                       ["放大", "缩小", "恢复原始大小（100%）", "取色器", L10n.toolBox, L10n.toolArrow,
                        L10n.toolText, L10n.toolMosaic, L10n.undo, L10n.redo, L10n.copyCapture,
                        L10n.saveCapture, L10n.closePin])
        try choose(L10n.toolBox)
        let canvas = try XCTUnwrap(pin.window.contentView as? CaptureOverlayView)
        XCTAssertTrue(canvas.menu(for: event) === menu)
        XCTAssertFalse(canvas.subviews.contains { $0 is CaptureToolbar })
        XCTAssertFalse(pin.window.childWindows?.contains { $0.contentView is CaptureToolbar } ?? false)
        try choose(L10n.undo)
        XCTAssertEqual(canvas.session?.canvasState(for: canvas.displayID)?.marks, [])
        try choose("完成标注")
        XCTAssertTrue(pin.window.contentView is PinContentView)
        try choose(L10n.redo)
        let edited = try XCTUnwrap(pin.window.contentView as? CaptureOverlayView)
        XCTAssertEqual(edited.session?.canvasState(for: edited.displayID)?.marks, [mark])
        try choose("放大")
        XCTAssertGreaterThan(pin.window.frame.width, frame.width)
        XCTAssertTrue(pin.window.contentView is PinContentView)
        try choose("取色器")
        XCTAssertEqual((pin.window.contentView as? PinContentView)?.picking, true)
    }
}
