import AppKit
import XCTest
@testable import Zap

@MainActor
final class CaptureSaveTests: XCTestCase {
    private func makeSession(secondDisplay: Bool = false, choose: @escaping CaptureSession.SaveDestinationPicker,
                             finish: @escaping (CaptureSession.Outcome?) -> Void) async throws -> (CaptureSession, NSWindow) {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: 320, pixelsHigh: 180, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let shot = ScreenGrabber.Shot(displayID: 1, frame: CGRect(x: 0, y: 0, width: 320, height: 180),
                                      image: try XCTUnwrap(bitmap.cgImage))
        var shots = [shot]
        if secondDisplay {
            shots.append(.init(displayID: 2, frame: shot.frame.offsetBy(dx: 320, dy: 0), image: shot.image))
        }
        let session = CaptureSession(shots: shots, chooseSaveURL: choose, onFinish: finish)
        session.begin()
        let presented = expectation(description: "presented")
        DispatchQueue.main.async { presented.fulfill() }
        await fulfillment(of: [presented], timeout: 2)
        let window = try XCTUnwrap(NSApp.windows.first {
            guard let view = $0.contentView as? CaptureOverlayView else { return false }
            return view.session === session && view.displayID == 1
        })
        session.mouseDown(displayID: 1, point: CGPoint(x: 20, y: 20))
        session.mouseUp(displayID: 1, point: CGPoint(x: 220, y: 140))
        return (session, window)
    }

    private func save(_ session: CaptureSession) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1))
        session.keyDown(event)
        await session.exportTask?.value
    }

    func testSuccessfulSaveWritesPNGAndClosesSessionOnce() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var saved = 0
        var calls = 0
        let (session, window) = try await makeSession(choose: { _, _, reply in calls += 1; reply(url) }) {
            if case .saved? = $0 { saved += 1 }
        }
        defer { session.cancel() }
        try await save(session)
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: url)))
        XCTAssertEqual(image.pixelsWide, 200)
        XCTAssertEqual(image.pixelsHigh, 120)
        XCTAssertEqual(saved, 1)
        XCTAssertFalse(window.isVisible)
        try await save(session)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(saved, 1)
    }

    func testCancelledSaveKeepsSelectionAndWindow() async throws {
        var completions = 0
        let (session, window) = try await makeSession(choose: { _, _, reply in reply(nil) }) { _ in completions += 1 }
        defer { session.cancel() }
        let selection = session.canvasState(for: 1)?.selection
        try await save(session)
        XCTAssertEqual(completions, 0)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.level, .screenSaver)
        XCTAssertEqual(session.canvasState(for: 1)?.selection, selection)
    }

    func testRealSavePanelIsAttachedAndClosesWithSession() async throws {
        var finished = 0
        let (session, window) = try await makeSession(choose: CaptureSession.presentSavePanel) { _ in finished += 1 }
        defer { session.cancel() }
        session.saveToFile()
        for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertTrue(session.isChoosingSaveLocation)
        session.cancel()
        for _ in 0..<100 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(window.attachedSheet)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(finished, 1)
    }

    func testOtherDisplayOverlayIsHiddenDuringSaveAndRestoredOnDismissal() async throws {
        var reply: ((URL?) -> Void)?
        let (session, owner) = try await makeSession(secondDisplay: true, choose: { _, _, completion in
            reply = completion
        }) { _ in }
        defer { session.cancel() }
        let other = try XCTUnwrap(NSApp.windows.first {
            guard let view = $0.contentView as? CaptureOverlayView else { return false }
            return view.session === session && view.displayID == 2
        })
        let selection = session.canvasState(for: 1)?.selection
        session.saveToFile()
        XCTAssertTrue(owner.isVisible)
        XCTAssertFalse(other.isVisible)
        reply?(nil)
        XCTAssertTrue(other.isVisible)
        XCTAssertEqual(owner.level, .screenSaver)
        XCTAssertEqual(session.canvasState(for: 1)?.selection, selection)
    }

    func testPendingPickerRejectsDuplicateSavesAndLateReplyAfterCancellation() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        var calls = 0
        var completions = 0
        var pickerOwner: NSWindow?
        var respond: ((URL?) -> Void)?
        let (session, window) = try await makeSession(choose: { _, owner, reply in
            calls += 1
            pickerOwner = owner
            respond = reply
        }) { _ in completions += 1 }
        defer { session.cancel() }
        try await save(session)
        try await save(session)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(pickerOwner === window)
        XCTAssertTrue(session.isChoosingSaveLocation)
        XCTAssertEqual(window.level, .normal)
        session.cancel()
        respond?(url)
        await session.exportTask?.value
        XCTAssertFalse(session.isChoosingSaveLocation)
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(completions, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testFailedSaveKeepsEditorAndAllowsRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("capture.png")
        defer { try? FileManager.default.removeItem(at: root) }
        var saved = 0
        let (session, window) = try await makeSession(choose: { _, _, reply in reply(url) }) {
            if case .saved? = $0 { saved += 1 }
        }
        defer { session.cancel() }
        try await save(session)
        XCTAssertEqual(saved, 0)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.level, .screenSaver)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await save(session)
        XCTAssertEqual(saved, 1)
        XCTAssertFalse(window.isVisible)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }
}
