import AppKit
import ImageIO
import XCTest
@testable import Zap

@MainActor
final class PerformanceRegressionTests: XCTestCase {
    func testCancelledPermissionReadCannotOverwriteNewerResult() async {
        let check = BackgroundPermissionCheck()
        let started = expectation(description: "First read started")
        let published = expectation(description: "New permission published")
        let stale = expectation(description: "Cancelled read published")
        stale.isInverted = true
        let release = DispatchSemaphore(value: 0)
        check.schedule(read: {
            started.fulfill()
            _ = release.wait(timeout: .now() + 2)
            return false
        }, publish: { _ in stale.fulfill() })
        await fulfillment(of: [started], timeout: 2)
        check.cancel()
        check.schedule(read: { true }, publish: { value in
            XCTAssertTrue(value)
            published.fulfill()
        })
        release.signal()
        await fulfillment(of: [published], timeout: 2)
        await fulfillment(of: [stale], timeout: 0.1)
    }

    func testLatestSearchWinsAfterTypingAndHistoryChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ClipboardStore(testingDirectory: directory)
        store.recordText(String(repeating: "周会摘要 ", count: 2_000))
        store.search("absent")
        let obsolete = store.searchTask
        store.search("新版本")
        store.recordText("明天发布新版本")
        await store.searchTask?.value
        await obsolete?.value
        XCTAssertEqual(store.visibleRows.map(\.item.text), ["明天发布新版本"])
        let expected = store.ranked(matching: "新版本")
        XCTAssertEqual(store.visibleRows.map(\.match), expected.map(\.match))
        store.search("")
        XCTAssertEqual(store.visibleRows.count, 2)
        XCTAssertTrue(store.flush())
    }

    func testStartupLoadsBeforeCopiesAndClearsInSubmissionOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = ClipboardStore(testingDirectory: directory)
        old.recordText("before startup")
        XCTAssertTrue(old.flush())
        let store = ClipboardStore(testingDirectory: directory)
        store.startLoading()
        store.enqueueInput { store.recordText("during startup") }
        await store.pendingWork?.value
        XCTAssertEqual(store.items.compactMap(\.text), ["during startup", "before startup"])
        store.enqueueInput { store.recordText("before clear") }
        store.removeAll()
        store.enqueueInput { store.recordText("after clear") }
        await store.pendingWork?.value
        XCTAssertEqual(store.items.compactMap(\.text), ["after clear"])
        XCTAssertTrue(store.flush())
    }

    func testSearchPublicationWithLongHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let body = String(repeating: "周五 review notes for the project. ", count: 320)
        let items = (0..<200).map { index in
            ClipboardItem(id: UUID(), kind: .text, text: body + String(index), contentHash: String(index),
                          createdAt: Date(), byteCount: body.utf8.count + 3)
        }
        try JSONEncoder().encode(items).write(to: directory.appendingPathComponent("history.json"))
        let store = ClipboardStore(testingDirectory: directory)
        store.load(from: directory)
        var dispatchTimes = [Double](), publicationTimes = [Double]()
        for index in 0..<20 {
            let start = ProcessInfo.processInfo.systemUptime
            store.search(index.isMultiple(of: 2) ? "zzzz" : "zzzx")
            dispatchTimes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            await store.searchTask?.value
            publicationTimes.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
            XCTAssertTrue(store.visibleRows.isEmpty)
        }
        print("First uncached result (ms)", publicationTimes[0])
        dispatchTimes.sort()
        publicationTimes.sort()
        print("Long history search (ms), main-thread dispatch P50/P95",
              dispatchTimes[9], dispatchTimes[18], "result publication P50/P95",
              publicationTimes[9], publicationTimes[18])
    }

    func testJPEGConversionPreservesCameraOrientationAndPixelSize() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(bitmap.cgImage),
                                   [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let png = try XCTUnwrap(ClipboardMonitor.convertToPNG(jpeg as Data))
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(decoded.pixelsWide, 16)
        XCTAssertEqual(decoded.pixelsHigh, 32)
    }

    func testLargeImageCopyPreviewRotationAndReload() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("images"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(directory: directory, pasteboard: board)
        let (w, h) = (3840, 2160)
        let space = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: space,
            colors: [CGColor(red: 1, green: 0, blue: 0, alpha: 1), CGColor(red: 0, green: 0, blue: 1, alpha: 1)] as CFArray,
            locations: [0, 1]))
        context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: w, y: h), options: [])
        let image = try XCTUnwrap(context.makeImage())
        let start = ProcessInfo.processInfo.systemUptime
        let png = try await CaptureRenderer.exportPNG(image)
        let encoded = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(store.publishCapturedPNG(png, caption: "gradient"))
        let published = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(board.data(forType: .png), png)
        XCTAssertNotNil(board.data(forType: .tiff))
        await store.pendingWork?.value
        let item = try XCTUnwrap(store.items.first)
        let url = try XCTUnwrap(store.imageURL(for: item))
        let preview = await ClipboardStore.decodePreview(url: url, pixels: 640)
        let bitmap = try XCTUnwrap(preview)
        XCTAssertEqual(bitmap.width, 640)
        XCTAssertEqual(bitmap.height, 360)
        print("4K gradient PNG encode ms", (encoded - start) * 1000, "main pasteboard publication ms",
              (published - encoded) * 1000, "preview bytes", bitmap.height * bitmap.bytesPerRow)
        store.publishCapturedPNG(png, caption: "duplicate")
        await store.pendingWork?.value
        XCTAssertEqual(store.items.count, 1)
        let rotated = await store.rotate(item, quarterTurns: 1)
        XCTAssertTrue(rotated)
        let rotatedURL = try XCTUnwrap(store.items.first.flatMap(store.imageURL))
        let rotatedPreview = await ClipboardStore.decodePreview(url: rotatedURL, pixels: 640)
        XCTAssertEqual(rotatedPreview?.width, 360)
        XCTAssertEqual(rotatedPreview?.height, 640)
        XCTAssertTrue(store.flush())
        let restored = ClipboardStore(directory: directory, pasteboard: board)
        restored.load(from: directory)
        XCTAssertEqual(restored.items.first?.contentHash, store.items.first?.contentHash)
    }

    func testCopyPinHonorsNewerPasteboardAndDrainsToDisk() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("images"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardStore(directory: directory, pasteboard: board)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let image = try XCTUnwrap(bitmap.cgImage)
        store.copyPin(image)
        board.clearContents()
        board.setString("newer copy", forType: .string)
        await PendingFileOperations.shared.drain()
        XCTAssertEqual(board.string(forType: .string), "newer copy")
        XCTAssertTrue(store.items.isEmpty)

        store.copyPin(image)
        store.copyPin(image)
        await PendingFileOperations.shared.drain()
        await store.pendingWork?.value
        XCTAssertTrue(store.flush())
        XCTAssertNotNil(board.data(forType: .png))
        let restored = ClipboardStore(directory: directory, pasteboard: board)
        restored.load(from: directory)
        XCTAssertEqual(restored.items.count, 1)
        let item = try XCTUnwrap(restored.items.first)
        let url = try XCTUnwrap(restored.imageURL(for: item))
        XCTAssertEqual(try Data(contentsOf: url), board.data(forType: .png))
    }

    func testDragAcrossDisplaysKeepsSelectionOnOriginalCanvas() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 100,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let image = try XCTUnwrap(bitmap.cgImage)
        let shots = [1, 2].map { id in
            ScreenGrabber.Shot(displayID: UInt32(id), frame: CGRect(x: id * 200, y: 100, width: 200, height: 100), image: image)
        }
        let session = CaptureSession(shots: shots) { _ in }
        session.begin()
        defer { session.cancel() }
        let presented = expectation(description: "capture windows visible")
        DispatchQueue.main.async { presented.fulfill() }
        await fulfillment(of: [presented], timeout: 2)
        let canvases = NSApp.windows.compactMap { $0.contentView as? CaptureOverlayView }.filter { $0.session === session }
        let active = try XCTUnwrap(canvases.first { $0.displayID == 1 })
        let other = try XCTUnwrap(canvases.first { $0.displayID == 2 })
        session.mouseDown(displayID: 1, point: CGPoint(x: 5, y: 5))
        session.mouseDragged(displayID: 1, point: CGPoint(x: 100, y: 70))
        XCTAssertEqual(session.canvasState(for: active.displayID)?.selection, CGRect(x: 5, y: 5, width: 95, height: 65))
        XCTAssertNil(session.canvasState(for: other.displayID)?.selection)
        session.mouseDragged(displayID: 2, point: CGPoint(x: 10, y: 70))
        session.mouseUp(displayID: 2, point: CGPoint(x: 10, y: 70))
        XCTAssertEqual(session.canvasState(for: active.displayID)?.selection?.maxX, active.bounds.maxX)
        XCTAssertNotNil(session.canvasState(for: active.displayID)?.cropSize)
        XCTAssertEqual(session.canvasState(for: other.displayID)?.hint, "")
        XCTAssertNil(session.canvasState(for: other.displayID)?.selection)
    }

    func test4KMosaicPreviewIsReusedAcrossArrowAndUndo() throws {
        let w = 3840, h = 2160
        let context = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let base = try XCTUnwrap(context.makeImage())
        let frame = NSRect(x: 100, y: 100, width: 640, height: 360)
        let marks: [CaptureMark] = (0..<8).map { i in
            .mosaic(CGRect(x: i * 275, y: i * 155, width: 720, height: 400))
        }
        let snapshot = CaptureSession.PinSnapshot(image: NSImage(cgImage: base, size: frame.size),
            base: base, marks: marks, undo: [Array(marks.dropLast())], redo: [])
        let shot = ScreenGrabber.Shot(displayID: 1, frame: frame, image: base)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let session = CaptureSession(shots: [shot]) { _ in }
        defer { session.cancel(); window.orderOut(nil) }
        session.editPin(snapshot, in: window)
        let preview = try XCTUnwrap(session.canvasState(for: 1)?.preview)
        session.setTool(.arrow)
        let end = CGPoint(x: 110, y: 70)
        session.mouseDown(displayID: 1, point: CGPoint(x: 20, y: 20))
        session.mouseDragged(displayID: 1, point: end)
        session.mouseUp(displayID: 1, point: end)
        XCTAssertEqual(session.canvasState(for: 1)?.marks.count, 9)
        XCTAssertTrue(session.canvasState(for: 1)?.preview === preview)
        session.undo()
        XCTAssertTrue(session.canvasState(for: 1)?.preview === preview)
        session.undo()
        XCTAssertFalse(session.canvasState(for: 1)?.preview === preview)
        session.redo()
        XCTAssertEqual(session.canvasState(for: 1)?.marks, marks)
        let restored = try XCTUnwrap(session.canvasState(for: 1)?.preview)
        XCTAssertEqual(restored.patches.count, preview.patches.count)
        XCTAssertTrue(zip(restored.patches, preview.patches).allSatisfy { $0.image === $1.image })

        session.undo()
        session.setTool(.mosaic)
        session.mouseDown(displayID: 1, point: CGPoint(x: 300, y: 120))
        session.mouseDragged(displayID: 1, point: CGPoint(x: 416, y: 194))
        session.mouseUp(displayID: 1, point: CGPoint(x: 416, y: 194))
        let branch = try XCTUnwrap(session.canvasState(for: 1)?.preview)
        XCTAssertFalse(session.canRedo)
        XCTAssertEqual(branch.patches.count, marks.count)
        XCTAssertTrue(zip(branch.patches.dropLast(), preview.patches.dropLast()).allSatisfy { $0.image === $1.image })
        let final = try XCTUnwrap(branch.patches.last)
        XCTAssertFalse(final.image === preview.patches.last?.image)
        XCTAssertNotEqual(final.rect, preview.patches.last?.rect)
    }
}
