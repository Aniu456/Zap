import AppKit
import Translation
import QuartzCore
import XCTest
@testable import Zap

@MainActor
final class FeatureInteractionPerformanceTests: XCTestCase {
    private let clock = ContinuousClock()

    private func elapsed(_ start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: clock.now).components
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }

    private func sample(_ name: String, _ action: () async throws -> Double) async throws {
        var values = [Double]()
        for _ in 0..<23 { values.append(try await action()) }
        report(name, values)
    }

    private func report(_ name: String, _ values: [Double]) {
        let sorted = values.dropFirst(3).sorted()
        print("ZAP_INTERACTION \(name) first_ms=\(values[0]) n=20 p50_ms=\((sorted[9] + sorted[10]) / 2) p95_ms=\(sorted[18])")
    }

    private func waitForWindow(_ description: String, timeout: Duration = .seconds(2), _ ready: () -> Bool) async throws {
        let deadline = clock.now.advanced(by: timeout)
        while !ready() {
            guard clock.now < deadline else {
                throw NSError(domain: "FeatureInteractionPerformanceTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(description)"])
            }
            await Task.yield()
        }
    }

    func testPaletteOpenAndType() async throws {
        let palette = PaletteController.shared
        defer { palette.hide() }
        for (mode, name) in [(PaletteMode.launcher, "launcher"), (.clipboard, "clipboard")] {
            var typing = [Double]()
            var navigation = [Double]()
            try await sample(name + "_open") {
                let start = clock.now
                palette.show(mode)
                try await waitForWindow(name + " editor") {
                    guard let panel = NSApp.keyWindow as? PalettePanel, let editor = panel.searchField?.currentEditor() else { return false }
                    return panel.isVisible && panel.firstResponder === editor
                }
                let opening = elapsed(start)
                let panel = try XCTUnwrap(NSApp.keyWindow)
                let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
                if mode == .launcher { await AppIndex.shared.waitForResults() }
                let count = mode == .launcher ? AppIndex.shared.visibleRows.count : ClipboardStore.shared.visibleRows.count
                if typing.isEmpty { print("ZAP_INTERACTION_ROWS \(name) count=\(count)") }
                if count >= 2 {
                    let down = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\u{f701}",
                        charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: 125))
                    let move = clock.now
                    NSApp.sendEvent(down)
                    try await waitForWindow(name + " next row") { palette.selectedIndex == 1 }
                    panel.displayIfNeeded()
                    navigation.append(elapsed(move))
                    if mode == .clipboard { XCTAssertEqual(palette.previewID, ClipboardStore.shared.visibleRows[1].id) }
                }
                let term = "x" + String(typing.count)
                let input = clock.now
                editor.insertText(term, replacementRange: NSRange(location: NSNotFound, length: 0))
                XCTAssertEqual(palette.query, term)
                if mode == .launcher { await AppIndex.shared.waitForResults() }
                else { await ClipboardStore.shared.searchTask?.value }
                NSApp.keyWindow?.displayIfNeeded()
                typing.append(elapsed(input))
                palette.hide()
                return opening
            }
            report(name + "_type", typing)
            if navigation.count == 23 { report(name + "_down", navigation) }
        }
    }

    func testTranslationComposerOpenAndInput() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("Translation unavailable") }
        let controller = TranslationWindowController.shared
        defer { controller.dismiss() }
        try await sample("translation_open") {
            let start = clock.now
            controller.show()
            try await waitForWindow("translation editor") {
                guard let panel = NSApp.keyWindow as? TranslationPanel, panel.isVisible,
                      let editor = panel.firstResponder as? NSTextView else { return false }
                return editor.isEditable
            }
            let opening = elapsed(start)
            let editor = try XCTUnwrap(NSApp.keyWindow?.firstResponder as? NSTextView)
            XCTAssertEqual(editor.string, "")
            editor.insertText("Hello", replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertEqual(editor.string, "Hello")
            controller.dismiss()
            return opening
        }
    }

    func testSettingsOpenAndCancelConfirmation() async throws {
        let settings = SettingsWindowController.shared
        let title = L10n.settings.replacingOccurrences(of: "…", with: "")
        func window() throws -> NSWindow {
            try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title == title })
        }
        try await sample("settings_open") {
            let start = clock.now
            settings.show()
            let owner = try window()
            defer { owner.close() }
            owner.displayIfNeeded()
            return elapsed(start)
        }
        settings.show()
        let owner = try window()
        defer { owner.close() }
        try await sample("settings_confirmation") {
            let action = clock.now
            settings.confirmClearHistory()
            let sheet = try XCTUnwrap(owner.attachedSheet)
            sheet.displayIfNeeded()
            let time = elapsed(action)
            owner.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            try await waitForWindow("dismissed confirmation") { owner.attachedSheet == nil }
            return time
        }
    }

    func testComposerSubmitToTranslationResult() async throws {
        guard #available(macOS 15, *) else { throw XCTSkip("TranslationSession unavailable") }
        let pair = SettingsStore.shared.translationPair
        let text = "The application is ready."
        guard case .translate(let from, let to) = TranslationLanguages.route(for: text, pair: pair),
              !UserDefaults.standard.bool(forKey: "zap.translation.useSystemPopover"),
              await LanguageAvailability().status(from: .init(identifier: from), to: .init(identifier: to)) == .installed else {
            throw XCTSkip("Configured language pair requires an installed model and the Zap translation card")
        }
        let controller = TranslationWindowController.shared
        defer { controller.dismiss() }
        let engine = TranslationEngine.shared
        var previous: String?
        try await sample("translation_return_to_result") {
            controller.show()
            try await waitForWindow("translation input focus") {
                NSApp.keyWindow is TranslationPanel && (NSApp.keyWindow?.firstResponder as? NSTextView)?.isEditable == true
            }
            let panel = try XCTUnwrap(NSApp.keyWindow)
            let editor = try XCTUnwrap(panel.firstResponder as? NSTextView)
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "\r",
                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            let token = engine.token
            let start = clock.now
            NSApp.sendEvent(event)
            try await waitForWindow("submitted translation result", timeout: .seconds(10)) {
                if case .result = engine.phase { return engine.token != token && engine.original == text }
                return false
            }
            let time = elapsed(start)
            guard case .result(let value) = engine.phase else { throw CocoaError(.coderReadCorrupt) }
            XCTAssertFalse(value.isEmpty)
            if let previous { XCTAssertEqual(value, previous) }
            previous = value
            controller.dismiss()
            return time
        }
    }

    func testCaptureSelectionToolbarAndMosaicRedo() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 3840, height: 2160, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try XCTUnwrap(context.makeImage())
        let frame = CGRect(x: 50, y: 50, width: 960, height: 540)
        let shot = ScreenGrabber.Shot(displayID: 1, frame: frame, image: image)
        try await sample("capture_overlay_from_frozen_image") {
            let start = clock.now
            let group = CaptureWindowGroup(displays: [(1, frame)])
            let session = CaptureSession(shots: [shot], preparedWindows: group) { _ in }
            defer { session.cancel() }
            session.begin()
            try await waitForWindow("visible overlay") { group.state == .visible && group.windows[1]?.isVisible == true }
            return elapsed(start)
        }
        let group = CaptureWindowGroup(displays: [(1, frame)])
        let session = CaptureSession(shots: [shot], preparedWindows: group) { _ in }
        defer { session.cancel() }
        session.begin()
        try await waitForWindow("capture overlay") { group.state == .visible }
        let window = try XCTUnwrap(group.windows[1])
        let view = try XCTUnwrap(group.views[1])
        let selectionStart = CGPoint(x: 12, y: 12), end = CGPoint(x: 930, y: 510)
        session.mouseDown(displayID: 1, point: selectionStart)
        session.mouseDragged(displayID: 1, point: end)
        session.mouseUp(displayID: 1, point: end)
        let toolbar = try XCTUnwrap(view.subviews.compactMap { $0 as? CaptureToolbar }.first)
        var next: CaptureTool = .box
        try await sample("capture_tool_click") {
            let id = next == .box ? "box" : "arrow"
            let button = try XCTUnwrap(toolbar.subviews.first { $0.identifier?.rawValue == id })
            let point = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
            @MainActor func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            }
            let down = try mouse(.leftMouseDown), up = try mouse(.leftMouseUp)
            toolbar.mouseDown(with: down)
            let start = clock.now
            toolbar.mouseUp(with: up)
            let time = elapsed(start)
            XCTAssertEqual(session.tool, next)
            next = next == .box ? .arrow : .box
            return time
        }
        session.setTool(.mosaic)
        session.mouseDown(displayID: 1, point: CGPoint(x: 24, y: 24))
        session.mouseDragged(displayID: 1, point: CGPoint(x: 880, y: 490))
        session.mouseUp(displayID: 1, point: CGPoint(x: 880, y: 490))
        let marks = try XCTUnwrap(session.canvasState(for: 1)?.marks)
        XCTAssertEqual(marks.count, 1)
        var redoDisplay = [Double]()
        try await sample("capture_large_mosaic_redo") {
            session.undo()
            XCTAssertTrue(session.canvasState(for: 1)?.marks.isEmpty == true)
            window.displayIfNeeded()
            CATransaction.flush()
            let start = clock.now
            session.redo()
            let time = elapsed(start)
            window.displayIfNeeded()
            CATransaction.flush()
            redoDisplay.append(elapsed(start))
            XCTAssertEqual(session.canvasState(for: 1)?.marks, marks)
            XCTAssertEqual(session.canvasState(for: 1)?.preview?.patches.count, 1)
            return time
        }

        report("capture_redo_through_display", redoDisplay)
        let snapshot = CaptureSession.PinSnapshot(image: NSImage(cgImage: image, size: frame.size),
                                                 base: image, marks: [], undo: [], redo: [], rendered: image)
        session.cancel()
        var zoom = [Double]()
        try await sample("pin_open") {
            let start = clock.now
            let pin = PinWindowController(snapshot: snapshot, screenFrame: frame)
            defer { pin.close() }
            pin.window.displayIfNeeded()
            let time = elapsed(start)
            XCTAssertTrue(pin.window.isVisible)
            let menu = try XCTUnwrap(pin.window.contentView?.menu)
            let item = try XCTUnwrap(menu.items.firstIndex { $0.title == "放大" })
            let zoomStart = clock.now
            menu.performActionForItem(at: item)
            pin.window.displayIfNeeded()
            zoom.append(elapsed(zoomStart))
            XCTAssertGreaterThan(pin.window.frame.width, frame.width)
            return time
        }
        report("pin_zoom", zoom)
    }

    func testAnnotatedSelectionToPinnedWindow() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 3840, height: 2160, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for x in stride(from: 0, to: 3840, by: 16) {
            context.setFillColor(red: CGFloat(x % 256) / 255, green: 0.4, blue: 0.2, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 16, height: 2160))
        }
        let image = try XCTUnwrap(context.makeImage())
        let frame = CGRect(x: 50, y: 50, width: 960, height: 540)
        let shot = ScreenGrabber.Shot(displayID: 1, frame: frame, image: image)
        try await sample("capture_annotated_selection_to_pin") {
            var pin: PinWindowController?
            defer { pin?.close() }
            let group = CaptureWindowGroup(displays: [(1, frame)])
            let session = CaptureSession(shots: [shot], preparedWindows: group) { outcome in
                if case .pinned(let snapshot, let frame) = outcome {
                    XCTAssertEqual(snapshot.marks.count, 1)
                    pin = PinWindowController(snapshot: snapshot, screenFrame: frame)
                }
            }
            defer { session.cancel() }
            session.begin()
            try await waitForWindow("capture overlay") { group.state == .visible }
            @MainActor func drag(_ start: CGPoint, _ end: CGPoint) {
                session.mouseDown(displayID: 1, point: start)
                session.mouseDragged(displayID: 1, point: end)
                session.mouseUp(displayID: 1, point: end)
            }
            drag(CGPoint(x: 12, y: 12), CGPoint(x: 930, y: 510))
            session.setTool(.mosaic)
            drag(CGPoint(x: 24, y: 24), CGPoint(x: 880, y: 490))
            group.windows[1]?.displayIfNeeded()
            let start = clock.now
            session.commit(pin: true)
            let window = try XCTUnwrap(pin?.window)
            XCTAssertTrue(window.isVisible)
            window.displayIfNeeded()
            CATransaction.flush()
            return elapsed(start)
        }
    }

    func testScreenAcquisitionToReadyWithPermission() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ZAP_BENCH_REAL_CAPTURE"] == "1",
                          "Live capture benchmark opt-in is disabled")
        try XCTSkipUnless(CGPreflightScreenCaptureAccess(), "Test host lacks Screen Recording permission")
        let capture = CaptureController.shared
        defer { capture.cancel() }
        try await sample("capture_open_real") {
            let start = clock.now
            capture.begin()
            try await waitForWindow("key capture overlay") {
                guard let window = NSApp.keyWindow as? CaptureWindow, let view = window.contentView as? CaptureOverlayView else { return false }
                return window.isVisible && window.firstResponder === view
            }
            let time = elapsed(start)
            capture.cancel()
            await Task.yield()
            return time
        }
    }
}
