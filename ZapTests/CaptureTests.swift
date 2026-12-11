import AppKit
import XCTest
@testable import Zap

final class CaptureHotkeyPressTests: XCTestCase {
    func testHoldingChordDoesNotCancelStartingOrVisibleCapture() {
        var state = CaptureHotkeyPressState()
        XCTAssertTrue(state.press())
        for _ in 0..<10 {
            XCTAssertFalse(state.press())
        }
        state.release()
        XCTAssertTrue(state.press(), "A separate press must still toggle capture")
    }

    func testResetDuringShortcutReregistrationAllowsNextPress() {
        var state = CaptureHotkeyPressState()
        XCTAssertTrue(state.press())
        state.release()
        state.release()
        XCTAssertTrue(state.press())
    }
}

final class WindowSpacesTests: XCTestCase {
    func testOverlayDoesNotUseTheMacOS26CrashCombination() {
        let behavior = WindowSpaces.overlay
        XCTAssertTrue(behavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(behavior.contains(.ignoresCycle))
        XCTAssertFalse(behavior.contains(.moveToActiveSpace))
        XCTAssertFalse(behavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(behavior.contains(.stationary))
    }

    func testSanitizerDropsMoveToActiveSpaceWhenJoiningAllSpaces() {
        let behavior = WindowSpaces.sanitized([
            .canJoinAllSpaces,
            .moveToActiveSpace,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle
        ])
        XCTAssertTrue(behavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(behavior.contains(.ignoresCycle))
        XCTAssertFalse(behavior.contains(.moveToActiveSpace))
        XCTAssertFalse(behavior.contains(.fullScreenAuxiliary))
        XCTAssertFalse(behavior.contains(.stationary))
    }
}

final class CaptureOverlayInputTests: XCTestCase {
    @MainActor
    func testFirstDragCreatesSelection() async throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: 320, pixelsHigh: 180, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let shot = ScreenGrabber.Shot(displayID: 1, frame: CGRect(x: 100, y: 100, width: 320, height: 180),
                                      image: try XCTUnwrap(bitmap.cgImage))
        let session = CaptureSession(shots: [shot]) { _ in }
        session.begin()
        defer { session.cancel() }
        let presented = expectation(description: "capture presentation event completed")
        DispatchQueue.main.async { presented.fulfill() }
        await fulfillment(of: [presented], timeout: 2)
        let view = try XCTUnwrap(NSApp.windows.compactMap { $0.contentView as? CaptureOverlayView }
            .first { $0.session === session })
        let window = try XCTUnwrap(view.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.firstResponder === view)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let down = try event(.leftMouseDown, CGPoint(x: 20, y: 30))
        XCTAssertTrue(view.acceptsFirstMouse(for: down))
        window.sendEvent(down)
        let end = CGPoint(x: 140, y: 110)
        window.sendEvent(try event(.leftMouseDragged, end))
        window.sendEvent(try event(.leftMouseUp, end))
        XCTAssertEqual(session.canvasState(for: 1)?.selection, CGRect(x: 20, y: 30, width: 120, height: 80))
        XCTAssertFalse(session.usesCrosshair(on: 1))
    }
}

final class CaptureGeometryTests: XCTestCase {
    func testNormalizedRectIgnoresDragDirection() {
        let forward = CGRect(x: 10, y: 20, width: 30, height: 40)
        let backward = CGRect(x: 40, y: 60, width: -30, height: -40)
        XCTAssertEqual(CaptureGeometry.normalized(forward), CaptureGeometry.normalized(backward))
    }

    func testTinySelectionIsNotUsable() {
        XCTAssertFalse(CaptureGeometry.isUsable(CGRect(x: 0, y: 0, width: 7, height: 40)))
        XCTAssertTrue(CaptureGeometry.isUsable(CGRect(x: 0, y: 0, width: 8, height: 8)))
    }

    func testCropPixelsFlipsAppKitYAndScales() {
        let selection = CGRect(x: 10, y: 20, width: 30, height: 10)
        let pixels = CaptureGeometry.cropPixels(
            selection: selection,
            screenSize: CGSize(width: 100, height: 80),
            imageSize: CGSize(width: 200, height: 160)
        )
        XCTAssertEqual(pixels, CaptureGeometry.PixelRect(x: 20, y: 100, width: 60, height: 20))
    }

    func testCropPixelsClampsToTheImage() {
        let pixels = CaptureGeometry.cropPixels(
            selection: CGRect(x: -10, y: -10, width: 50, height: 40),
            screenSize: CGSize(width: 100, height: 80),
            imageSize: CGSize(width: 100, height: 80)
        )
        XCTAssertEqual(pixels.x, 0)
        XCTAssertGreaterThan(pixels.width, 0)
        XCTAssertLessThanOrEqual(pixels.x + pixels.width, 100)
        XCTAssertLessThanOrEqual(pixels.y + pixels.height, 80)
    }

    func testViewAndPixelRoundTrip() {
        let selection = CGRect(x: 10, y: 20, width: 40, height: 30)
        let imageSize = CGSize(width: 80, height: 60)
        let corners = [
            CGPoint(x: 10, y: 50),
            CGPoint(x: 50, y: 20),
            CGPoint(x: 30, y: 35)
        ]
        for point in corners {
            let pixel = CaptureGeometry.cropPixel(fromViewPoint: point, selection: selection, imageSize: imageSize)
            let back = CaptureGeometry.viewPoint(fromCropPixel: pixel, selection: selection, imageSize: imageSize)
            XCTAssertEqual(back.x, point.x, accuracy: 0.001)
            XCTAssertEqual(back.y, point.y, accuracy: 0.001)
        }
    }

    func testBottomUpRectMovesTheTopToTheBufferBottom() {
        let rect = CaptureGeometry.PixelRect(x: 2, y: 10, width: 4, height: 20)
        let flipped = CaptureGeometry.bottomUpRect(fromTopLeft: rect, imageHeight: 100)
        XCTAssertEqual(flipped, CaptureGeometry.PixelRect(x: 2, y: 70, width: 4, height: 20))
    }

    func testToolbarSitsOnTheBottomRightEdge() {
        let origin = CaptureGeometry.toolbarOrigin(
            selection: CGRect(x: 40, y: 100, width: 200, height: 80),
            toolbarSize: CGSize(width: 120, height: 44),
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(origin, CGPoint(x: 120, y: 49))
        XCTAssertEqual(origin.x + 120, 240, accuracy: 0.001)
        XCTAssertEqual(origin.y + 44 + 7, 100, accuracy: 0.001)
    }

    func testToolbarWiderThanTheSelectionStaysRightAligned() {
        let origin = CaptureGeometry.toolbarOrigin(
            selection: CGRect(x: 100, y: 100, width: 50, height: 40),
            toolbarSize: CGSize(width: 120, height: 44),
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(origin.x + 120, 150, accuracy: 0.001)
        XCTAssertEqual(origin.y + 44 + 7, 100, accuracy: 0.001)
    }

    func testBottomRightToolbarIsPulledBackOntoTheScreen() {
        let origin = CaptureGeometry.toolbarOrigin(
            selection: CGRect(x: 40, y: 10, width: 200, height: 80),
            toolbarSize: CGSize(width: 120, height: 44),
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertEqual(origin, CGPoint(x: 120, y: 97))
    }

    func testFullScreenSelectionKeepsToolbarInsideAndFlushRight() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 300)
        let size = CGSize(width: 410, height: 32)
        let origin = CaptureGeometry.toolbarOrigin(selection: bounds, toolbarSize: size, bounds: bounds)
        XCTAssertEqual(origin, CGPoint(x: 90, y: 7))
    }

    func testDraggedToolbarStaysPutUntilItWouldLeaveTheScreen() {
        let size = CGSize(width: 120, height: 44)
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 300)
        let parked = CaptureGeometry.clampedToolbarOrigin(CGPoint(x: 40, y: 40), toolbarSize: size, bounds: bounds)
        XCTAssertEqual(parked, CGPoint(x: 40, y: 40))

        let clipped = CaptureGeometry.clampedToolbarOrigin(CGPoint(x: -40, y: 500), toolbarSize: size, bounds: bounds)
        XCTAssertEqual(clipped, CGPoint(x: 8, y: 248))
    }

    func testCropViewRectLinesUpWithAnAlignedSelection() {
        let selection = CGRect(x: 10, y: 20, width: 30, height: 10)
        let screen = CGSize(width: 100, height: 80)
        let image = CGSize(width: 200, height: 160)
        let pixels = CaptureGeometry.cropPixels(selection: selection, screenSize: screen, imageSize: image)
        let frame = CaptureGeometry.viewRect(forCrop: pixels, screenSize: screen, imageSize: image)
        XCTAssertEqual(frame.origin.x, selection.origin.x, accuracy: 0.001)
        XCTAssertEqual(frame.origin.y, selection.origin.y, accuracy: 0.001)
        XCTAssertEqual(frame.width, selection.width, accuracy: 0.001)
        XCTAssertEqual(frame.height, selection.height, accuracy: 0.001)
    }
}

final class ArrowGeometryTests: XCTestCase {
    func testHeadSitsBehindARightwardTip() {
        let head = ArrowGeometry.headPoints(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 10, y: 0), length: 4, degrees: 28)
        XCTAssertNotNil(head)
        XCTAssertLessThan(head!.0.x, 10)
        XCTAssertLessThan(head!.1.x, 10)
        XCTAssertGreaterThan(head!.0.y, 0)
        XCTAssertLessThan(head!.1.y, 0)
        XCTAssertEqual(head!.0.y, -head!.1.y, accuracy: 0.001)
    }

    func testZeroLengthArrowHasNoHead() {
        XCTAssertNil(ArrowGeometry.headPoints(from: CGPoint(x: 3, y: 3), to: CGPoint(x: 3, y: 3)))
    }
}

final class MosaicBufferTests: XCTestCase {
    func testDirectBufferPreservesRowPadding() {
        var pixels: [UInt8] = [
            10, 20, 30, 255, 30, 40, 50, 255, 99, 98, 97, 96,
            50, 60, 70, 255, 70, 80, 90, 255, 95, 94, 93, 92
        ]
        pixels.withUnsafeMutableBufferPointer { buffer in
            MosaicBuffer.pixelate(
                pixels: buffer,
                width: 2,
                height: 2,
                bytesPerRow: 12,
                rect: CaptureGeometry.PixelRect(x: 0, y: 0, width: 2, height: 2),
                block: 2
            )
        }
        XCTAssertEqual(pixels, [
            40, 50, 60, 255, 40, 50, 60, 255, 99, 98, 97, 96,
            40, 50, 60, 255, 40, 50, 60, 255, 95, 94, 93, 92
        ])
    }

    func testBlockAverageFillsTheRect() {
        var pixels: [UInt8] = [
            255, 0, 0, 255, 0, 0, 255, 255,
            0, 0, 0, 255, 0, 255, 0, 255
        ]
        MosaicBuffer.pixelate(
            pixels: &pixels,
            width: 2,
            height: 2,
            bytesPerRow: 8,
            rect: CaptureGeometry.PixelRect(x: 0, y: 0, width: 2, height: 2),
            block: 2
        )
        let expected: [UInt8] = [63, 63, 63, 255]
        for index in stride(from: 0, to: pixels.count, by: 4) {
            XCTAssertEqual(Array(pixels[index..<(index + 4)]), expected)
        }
    }

    func testPartialBlockLeavesPixelsOutsideTheRect() {
        var pixels = [UInt8](repeating: 0, count: 16)
        pixels[0] = 10
        pixels[1] = 20
        pixels[2] = 30
        pixels[3] = 255
        MosaicBuffer.pixelate(
            pixels: &pixels,
            width: 2,
            height: 2,
            bytesPerRow: 8,
            rect: CaptureGeometry.PixelRect(x: 0, y: 0, width: 1, height: 1),
            block: 4
        )
        XCTAssertEqual(Array(pixels[0..<4]), [10, 20, 30, 255])
        XCTAssertEqual(pixels[4], 0)
    }

    func testOutOfBoundsRectIsIgnored() {
        var pixels: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        let original = pixels
        MosaicBuffer.pixelate(
            pixels: &pixels,
            width: 2,
            height: 1,
            bytesPerRow: 8,
            rect: CaptureGeometry.PixelRect(x: 9, y: 9, width: 2, height: 2),
            block: 2
        )
        XCTAssertEqual(pixels, original)
    }
}

final class CaptureRendererOrientationTests: XCTestCase {
    @MainActor
    func testFrozenOverlayKeepsTheSameTopAndBottomAsTheCrop() throws {
        let image = makeImage(width: 80, height: 64) { _, row in
            row < 32 ? (255, 0, 0, 255) : (0, 0, 255, 255)
        }
        let frame = CGRect(x: 0, y: 0, width: 80, height: 64)
        let shot = ScreenGrabber.Shot(displayID: 1, frame: frame, image: image)
        let session = CaptureSession(shots: [shot]) { _ in }
        let view = CaptureOverlayView(displayID: shot.displayID)
        view.frame = frame
        view.session = session
        view.layoutSubtreeIfNeeded()
        view.prepareCanvasForDisplay()

        let context = try XCTUnwrap(CGContext(data: nil, width: 80, height: 64,
            bitsPerComponent: 8, bytesPerRow: 320, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let layer = try XCTUnwrap(view.layer)
        layer.render(in: context)
        let overlay = try XCTUnwrap(context.makeImage())
        let top = try XCTUnwrap(sample(overlay, x: 4, yFromTop: 4))
        let bottom = try XCTUnwrap(sample(overlay, x: 4, yFromTop: 59))
        XCTAssertGreaterThan(top.0, top.2)
        XCTAssertGreaterThan(bottom.2, bottom.0)
    }

    func testEmptyMarksKeepTheSameImage() {
        let image = makeImage(width: 2, height: 2) { _, _ in (10, 20, 30, 255) }
        let rendered = CaptureRenderer.render(base: image, marks: [])
        XCTAssertTrue(rendered === image)
    }

    func testAnnotationsDoNotFlipTheScreenshot() {
        let image = makeImage(width: 8, height: 8) { _, y in
            y == 0 ? (255, 0, 0, 255) : (0, 0, 255, 255)
        }
        let rendered = CaptureRenderer.render(
            base: image,
            marks: [.box(CGRect(x: 3, y: 3, width: 2, height: 2))]
        )
        let top = sample(rendered, x: 0, yFromTop: 0)
        let bottom = sample(rendered, x: 0, yFromTop: 7)
        XCTAssertNotNil(top)
        XCTAssertNotNil(bottom)
        XCTAssertGreaterThan(top!.0, 200)
        XCTAssertLessThan(top!.2, 40)
        XCTAssertLessThan(bottom!.0, 40)
        XCTAssertGreaterThan(bottom!.2, 200)
    }

    func testMosaicStaysInTheTopLeftOfAnUprightImage() {
        let image = makeImage(width: 8, height: 8) { x, y in
            (UInt8(x * 30), UInt8(y * 30), 0, 255)
        }
        let rendered = CaptureRenderer.render(
            base: image,
            marks: [.mosaic(CGRect(x: 0, y: 0, width: 4, height: 4))]
        )
        let topLeft = sample(rendered, x: 0, yFromTop: 0)
        let bottomLeft = sample(rendered, x: 0, yFromTop: 7)
        XCTAssertNotNil(topLeft)
        XCTAssertNotNil(bottomLeft)
        XCTAssertGreaterThan(Int(topLeft!.0) + Int(topLeft!.1), 0)
        XCTAssertEqual(bottomLeft!.0, 0)
        XCTAssertGreaterThan(bottomLeft!.1, 180)
    }

    func testOverlappingMosaicPatchesMatchExportPixels() throws {
        let base = makeImage(width: 33, height: 24) { x, y in (UInt8(x * 7), UInt8(y * 9), 20, 255) }
        let rects = [CGRect(x: 3, y: 2, width: 19, height: 13),
                     CGRect(x: 11, y: 7, width: 15, height: 15)]
        let export = try XCTUnwrap(CaptureRenderer.render(base: base, marks: rects.map(CaptureMark.mosaic)))
        var patches: [CaptureRenderer.MosaicPatch] = []
        for rect in rects {
            patches.append(try XCTUnwrap(CaptureRenderer.mosaicPatch(base: base, rect: rect, after: patches)))
        }
        for y in 0..<base.height {
            for x in 0..<base.width {
                let point = CGPoint(x: x, y: y)
                let patch = patches.last { $0.rect.contains(point) }
                let actual = patch.map {
                    sample($0.image, x: x - Int($0.rect.minX), yFromTop: y - Int($0.rect.minY))
                } ?? sample(base, x: x, yFromTop: y)
                let expected = sample(export, x: x, yFromTop: y)
                XCTAssertEqual(actual.map { [$0.0, $0.1, $0.2, $0.3] },
                               expected.map { [$0.0, $0.1, $0.2, $0.3] })
            }
        }
    }

    func testPreviewAndDirectRenderMatchEveryPixelIncludingAlphaAndAnnotations() throws {
        let base = makeImage(width: 41, height: 37) { x, y in
            let alpha = UInt8((x + y) % 4 * 85)
            return (min(UInt8(x * 5), alpha), min(UInt8(y * 6), alpha), alpha / 2, alpha)
        }
        let rects = [CGRect(x: 2.5, y: -1.5, width: 28.3, height: 19),
                     CGRect(x: 11, y: 7, width: 32, height: 24)]
        var patches: [CaptureRenderer.MosaicPatch] = []
        for rect in rects {
            patches.append(try XCTUnwrap(CaptureRenderer.mosaicPatch(base: base, rect: rect, after: patches)))
        }
        let marks: [CaptureMark] = [.mosaic(rects[0]), .box(CGRect(x: 12, y: 5, width: 23, height: 21)), .mosaic(rects[1])]
        let expected = try XCTUnwrap(CaptureRenderer.render(base: base, marks: marks))
        for candidate in [patches, Array(patches.prefix(1))] {
            let image = try XCTUnwrap(CaptureRenderer.render(base: base, marks: marks,
                                                              mosaicPreview: CaptureMosaicPreview(patches: candidate)))
            for y in 0..<base.height {
                for x in 0..<base.width {
                    let (r, g, b, a) = try XCTUnwrap(sample(image, x: x, yFromTop: y))
                    let (er, eg, eb, ea) = try XCTUnwrap(sample(expected, x: x, yFromTop: y))
                    XCTAssertEqual([r, g, b, a], [er, eg, eb, ea], "pixel (\(x), \(y))")
                }
            }
        }
    }

    private func makeImage(width: Int, height: Int, fill: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = fill(x, y)
                let index = (y * width + x) * 4
                bytes[index] = pixel.0
                bytes[index + 1] = pixel.1
                bytes[index + 2] = pixel.2
                bytes[index + 3] = pixel.3
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
    }

    private func sample(_ image: CGImage?, x: Int, yFromTop: Int) -> (UInt8, UInt8, UInt8, UInt8)? {
        guard let image, image.bitsPerPixel >= 32, let data = image.dataProvider?.data else { return nil }
        let length = CFDataGetLength(data)
        guard let pointer = CFDataGetBytePtr(data) else { return nil }
        let offset = yFromTop * image.bytesPerRow + x * 4
        guard offset >= 0, offset + 3 < length else { return nil }
        return (pointer[offset], pointer[offset + 1], pointer[offset + 2], pointer[offset + 3])
    }
}

final class PixelSampleTests: XCTestCase {
    func testSamplingScaledImageAndFormattingFlutterAlpha() throws {
        // Top-left pixel is half-transparent red. Bottom-left is opaque green.
        let bytes: [UInt8] = [128, 0, 0, 128, 0, 0, 0, 255, 0, 255, 0, 255, 0, 0, 0, 255]
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 8, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bounds = CGRect(x: 0, y: 0, width: 6, height: 6)
        let red = try XCTUnwrap(PixelSample(image: image, point: CGPoint(x: 1, y: 5), bounds: bounds))
        XCTAssertEqual(red.value(.hex), "#FF0000")
        XCTAssertEqual(red.value(.rgba), "RGBA(255, 0, 0, 128)")
        XCTAssertEqual(red.value(.flutterHex), "Color(0x80FF0000)")
        XCTAssertEqual(red.value(.flutterDecimal), "Color.fromARGB(128, 255, 0, 0)")
        let green = try XCTUnwrap(PixelSample(image: image, point: CGPoint(x: 1, y: 1), bounds: bounds))
        XCTAssertEqual(green.value(.rgb), "rgb(0, 255, 0)")
    }
}
