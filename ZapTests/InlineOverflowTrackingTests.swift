import AppKit
import XCTest
@testable import Zap

final class InlineOverflowTrackingTests: XCTestCase {
    let row = CGRect(x: -1728, y: 410, width: 1728, height: 33)
    let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))

    private func window(_ id: CGWindowID, x: CGFloat = -1240, y: CGFloat = 444, pid: pid_t = 112,
                        level: Int? = nil) -> OverflowTracking.Window {
        .init(id: id, pid: pid, frame: CGRect(x: x, y: y, width: 170, height: 260), level: level ?? menuLevel)
    }

    func testOnlyNewMenuForClickedOwnerAndScreenCanKeepSelection() {
        var check = OverflowTracking(pid: 112, row: row, before: [window(1)])
        let ignored = [window(1), window(2, pid: 300), window(3, x: 1024, y: 31),
                       window(4, x: 112), window(5, y: 768), window(6, level: 0)]
        XCTAssertFalse(check.isOpen(ignored))
        XCTAssertTrue(check.isOpen(ignored + [window(7)]))
        XCTAssertEqual(check.root, 7)
        XCTAssertTrue(check.isOpen([window(8, y: 543), window(7)]))
        XCTAssertTrue(check.isOpen([window(7)]))
        XCTAssertFalse(check.isOpen([window(8, y: 543)]))
    }

    func testTitleOverlapProtectsApplicationAndHidesOnlyWholeTitles() throws {
        let screen = OverflowScreen(id: 1, frame: CGRect(x: -1728, y: 410, width: 1728, height: 1117),
                                    top: 1152, left: -957, right: -772, scale: 2)
        let titles = [(-1718, 34), (-1684, 195), (-1489, 92), (-1397, 97), (-1300, 115)].map {
            CGRect(x: $0.0, y: 410, width: $0.1, height: 33)
        }
        let layout = try XCTUnwrap(OverflowTitles(titles, on: screen, screens: [screen]))
        XCTAssertNil(layout.reveal(CGRect(x: -1520, y: 410, width: 563, height: 33)))
        let icons = CGRect(x: -1262, y: 410, width: 305, height: 33)
        XCTAssertEqual(layout.reveal(icons), CGRect(x: -1300, y: 410, width: 343, height: 33))
        let short = CGRect(x: -1115, y: 410, width: 158, height: 33)
        XCTAssertEqual(layout.reveal(short), short)
    }

    func testHelperMenuIsTrackedOnlyForItsOwnHostNearTheAnchor() {
        let anchor = CGRect(x: -1336, y: 410, width: 55, height: 33)
        let level = Int(CGWindowLevelForKey(.floatingWindow))
        let menu = window(20, x: anchor.minX, y: 443, pid: 228, level: level)
        let other = window(21, x: anchor.minX, y: 443, pid: 229, level: level)
        let old = window(22, x: anchor.minX, y: 443, pid: 228, level: level)
        let away = window(23, x: -1104, y: 443, pid: 228, level: level)
        var tracking = OverflowTracking(pid: 112, row: row, before: [old], anchor: anchor, parent: 228)
        XCTAssertFalse(tracking.isOpen([old, other, away]))
        XCTAssertTrue(tracking.isOpen([menu, old]))
        XCTAssertTrue(tracking.isOpen([menu]))
        XCTAssertFalse(tracking.isOpen([other, away]))
    }

    func testParentRequiresActualNestedBundle() {
        let bundle = URL(fileURLWithPath: "/Applications/Example.app")
        let helper = bundle.appendingPathComponent("Contents/Frameworks/App.framework/Versions/A/Helpers/Helper.app")
        XCTAssertEqual(OverflowTracking.enclosingBundle(of: helper)?.path, bundle.path)
        XCTAssertNil(OverflowTracking.enclosingBundle(of: bundle))
        XCTAssertNil(OverflowTracking.enclosingBundle(of: bundle.appendingPathComponent("External/Helper.app")))
    }

    func testDoubleClickDuringOpenCoalescesWithoutCollapsing() {
        var selection = OverflowSelection()
        XCTAssertTrue(selection.begin(42))
        XCTAssertFalse(selection.begin(42))
        selection.releaseRepeat(at: 0)
        selection.sent()
        XCTAssertFalse(selection.begin(42))
        selection.releaseRepeat(at: 0.2)
        selection.opened()
        XCTAssertFalse(selection.takeDismissal(at: 1))
        XCTAssertTrue(selection.shouldKeepRow(pointerInStrip: false))
    }

    @MainActor func testPressDuringRevealUsesFinalHitBoxesAndEndsClipping() throws {
        let rect = CGRect(x: 0, y: 0, width: 110, height: 33)
        let panel = OverflowStrip(rect: rect)
        let view = panel.view
        let pixels = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage())
        let surface = OverflowSurface(image: pixels, white: true, opacity: 1, template: true, height: rect.height)
        view.leading = 10
        view.entries = [0, 1].map { index in
            let bounds = CGRect(x: 10 + 50 * index, y: 0, width: 50, height: 33)
            let slot = OverflowSlot(id: CGWindowID(index + 1), rect: bounds, shown: false, name: "test", host: getpid())
            let target = OverflowTarget(pid: getpid(), ax: nil, native: slot, presentation: slot, alternate: nil)
            return OverflowContents.Entry(target: target, surface: surface, limitation: nil)
        }
        var presses = [Int]()
        var releases = [Int]()
        view.prepare = { presses.append($0) }
        view.action = { releases.append($0) }
        view.revealFromRight()
        for x in [9, 59, 60] {
            let point = CGPoint(x: x, y: 16)
            view.observeMenuClick(at: point, pressed: true)
            view.observeMenuClick(at: point, pressed: false)
        }
        XCTAssertNil(view.layer?.mask)
        XCTAssertEqual(view.bounds, rect)
        XCTAssertEqual(presses, [0, 1])
        XCTAssertEqual(releases, [0, 1])
    }

    func testRepeatAfterPopupOpensCanOnlyToggleItOnce() {
        var selection = OverflowSelection()
        XCTAssertTrue(selection.begin(5))
        selection.sent()
        selection.opened()
        XCTAssertFalse(selection.begin(5))
        XCTAssertFalse(selection.takeDismissal(at: 0.5))
        selection.releaseRepeat(at: 1)
        XCTAssertFalse(selection.takeDismissal(at: 1.05))
        XCTAssertTrue(selection.takeDismissal(at: 1.2))
        XCTAssertFalse(selection.takeDismissal(at: 2))
        XCTAssertTrue(selection.shouldKeepRow(pointerInStrip: false))
        selection.dismissRowAfterMenu()
        XCTAssertFalse(selection.shouldKeepRow(pointerInStrip: true))
    }

    func testSwitchingWindowsOrCancellingDragDiscardsPendingToggle() {
        var selection = OverflowSelection()
        XCTAssertTrue(selection.begin(5))
        selection.opened()
        XCTAssertFalse(selection.begin(5))
        selection.cancelRepeat()
        selection.releaseRepeat(at: 1)
        XCTAssertFalse(selection.takeDismissal(at: 3))
        XCTAssertFalse(selection.begin(5))
        selection.releaseRepeat(at: 4)
        XCTAssertTrue(selection.begin(6))
        selection.opened()
        XCTAssertFalse(selection.takeDismissal(at: 5))
        XCTAssertFalse(selection.shouldKeepRow(pointerInStrip: false))
        XCTAssertTrue(selection.shouldKeepRow(pointerInStrip: true))
    }

    func testCustomPanelFollowsAnimatedBoundsButDoesNotFollowReusedWindowID() {
        let anchor = CGRect(x: -1336, y: 410, width: 55, height: 33)
        let level = Int(CGWindowLevelForKey(.floatingWindow))
        let first = window(20, x: anchor.minX, y: 443, pid: 228, level: level)
        let moved = window(20, x: anchor.minX, y: 445, pid: 228, level: level)
        var tracking = OverflowTracking(pid: 112, row: row, before: [], anchor: anchor, parent: 228)
        XCTAssertTrue(tracking.isOpen([first]))
        XCTAssertFalse(tracking.stableRoot)
        XCTAssertTrue(tracking.isOpen([moved]))
        XCTAssertFalse(tracking.stableRoot)
        XCTAssertEqual(tracking.rootWindow, moved)
        XCTAssertTrue(tracking.isOpen([moved]))
        XCTAssertTrue(tracking.stableRoot)
        XCTAssertFalse(tracking.isOpen([window(20, x: anchor.minX, y: 445, pid: 112, level: level)]))
    }
}
