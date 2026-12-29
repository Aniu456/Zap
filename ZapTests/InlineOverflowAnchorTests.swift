import AppKit
import XCTest
@testable import Zap

final class InlineOverflowAnchorTests: XCTestCase {
    private let destination = CGRect(x: -1027, y: 410, width: 37, height: 33)
    // AX may describe the button inside the status window, with different insets.
    private let originalAX = CGRect(x: -803, y: 414.5, width: 39, height: 24)

    private func row(notched: Bool = true) -> OverflowRow {
        let screen = notched
            ? OverflowScreen(id: 1, frame: CGRect(x: -1728, y: 410, width: 1728, height: 1117),
                             top: 1152, left: -957, right: -772, scale: 2)
            : OverflowScreen(id: 2, frame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
                             top: 1152, left: nil, right: nil, scale: 1)
        let bar = CGRect(x: screen.frame.minX, y: screen.frame.minY,
                         width: screen.frame.width, height: notched ? 33 : 30)
        let start: CGFloat = notched ? -802 : 1100
        func item(_ id: CGWindowID, _ offset: CGFloat, _ width: CGFloat, shown: Bool) -> OverflowSlot {
            let rect = CGRect(x: start + offset, y: bar.minY, width: width, height: bar.height)
            return OverflowSlot(id: id, rect: rect, shown: shown, name: "item-\(id)", host: 12)
        }
        return OverflowRow(screen: screen, bounds: bar, items: [
            item(1, 0, 37, shown: false), item(2, 37, 32, shown: false), item(3, 69, 32, shown: true)
        ])
    }

    func testRetinaShiftUsesPointsAndPreservesAXInsets() throws {
        let bar = row()
        let anchor = try XCTUnwrap(OverflowAnchor(row: bar, source: bar.items[0], destination: destination))
        XCTAssertEqual(anchor.shift, 225)
        let moved = CGRect(x: -1028, y: 414.5, width: 39, height: 24)
        XCTAssertTrue(anchor.matches(originalAX: originalAX, movedAX: moved))
        XCTAssertFalse(anchor.matches(originalAX: originalAX, movedAX: destination))
        XCTAssertFalse(anchor.matches(originalAX: originalAX, movedAX: originalAX))
        XCTAssertFalse(anchor.matches(originalAX: originalAX, movedAX: originalAX.offsetBy(dx: -450, dy: 0)))
        XCTAssertFalse(anchor.matches(originalAX: originalAX, movedAX: moved.offsetBy(dx: 1728, dy: -410)))
    }

    func testAXToleranceIsOnePointOnEachAxisAndDimension() throws {
        let bar = row()
        let anchor = try XCTUnwrap(OverflowAnchor(row: bar, source: bar.items[0], destination: destination))
        let expected = originalAX.offsetBy(dx: -225, dy: 0)
        for sign: CGFloat in [-1, 1] {
            for key in [\CGRect.origin.x, \CGRect.origin.y, \CGRect.size.width, \CGRect.size.height] {
                var moved = expected
                moved[keyPath: key] += sign
                XCTAssertTrue(anchor.matches(originalAX: originalAX, movedAX: moved), "\(key) delta \(sign)")
                moved[keyPath: key] += sign * 0.5
                XCTAssertFalse(anchor.matches(originalAX: originalAX, movedAX: moved), "\(key) delta \(sign * 1.5)")
            }
        }
    }

    func testSourceMustBeHiddenAndBelongToThisRow() {
        let bar = row()
        let visible = bar.items[2]
        let target = visible.rect.offsetBy(dx: -300, dy: 0)
        XCTAssertNil(OverflowAnchor(row: bar, source: visible, destination: target))
        let absent = OverflowSlot(id: 90, rect: bar.items[0].rect, shown: false, name: "stale", host: 12)
        XCTAssertNil(OverflowAnchor(row: bar, source: absent, destination: destination))
        XCTAssertNil(OverflowAnchor(row: bar, source: row(notched: false).items[0], destination: destination))
    }

    func testDestinationMustFitEntirelyInTheLeftHandMenuBar() {
        let bar = row()
        let source = bar.items[0]
        let touchingNotch = CGRect(x: -994, y: 410, width: 37, height: 33)
        XCTAssertNotNil(OverflowAnchor(row: bar, source: source, destination: touchingNotch))
        for invalid in [
            touchingNotch.offsetBy(dx: 1, dy: 0),
            CGRect(x: -1729, y: 410, width: 37, height: 33),
            destination.offsetBy(dx: 0, dy: 33),
            destination.offsetBy(dx: 0, dy: -1),
            CGRect(x: -1027, y: 410, width: 36, height: 33),
            CGRect(x: -1027, y: 410, width: 37, height: 32)
        ] {
            XCTAssertNil(OverflowAnchor(row: bar, source: source, destination: invalid), "\(invalid)")
        }
    }

    func testUnnotchedDisplayAcceptsEveryNarrowArrowWidth() throws {
        let bar = row(notched: false)
        let edge = try XCTUnwrap(bar.first).rect.minX
        let width = bar.hidden.reduce(CGFloat.zero) { $0 + $1.rect.width }
        for gap in stride(from: CGFloat(16), through: 24, by: 0.5) {
            let arrow = try XCTUnwrap(bar.arrow(menuEnd: edge - gap))
            XCTAssertEqual(arrow.width, gap)
            let icons = try XCTUnwrap(bar.expanded(width: width, arrow: arrow))
            var x = icons.minX
            for source in bar.hidden {
                let destination = CGRect(x: x, y: icons.minY, width: source.rect.width, height: icons.height)
                let plan = try XCTUnwrap(OverflowAnchor(row: bar, source: source, destination: destination))
                XCTAssertEqual(plan.shift, gap)
                XCTAssertTrue(plan.matches(originalAX: source.rect, movedAX: destination))
                XCTAssertFalse(plan.matches(originalAX: source.rect, movedAX: source.rect))
                x = destination.maxX
            }
        }
        XCTAssertNil(bar.arrow(menuEnd: edge - 15.5))
        let source = bar.items[0]
        for dx: CGFloat in [-1101, -15.5, 0, 24] {
            XCTAssertNil(OverflowAnchor(row: bar, source: source, destination: source.rect.offsetBy(dx: dx, dy: 0)))
        }
    }

    func testNotchedDisplayStillRequiresTwentyFourPointsOfTravel() {
        let original = row()
        let slots = original.items.map {
            OverflowSlot(id: $0.id, rect: $0.rect.offsetBy(dx: -250, dy: 0),
                         shown: $0.shown, name: $0.name, host: $0.host)
        }
        let bar = OverflowRow(screen: original.screen, bounds: original.bounds, items: slots)
        let source = slots[0]
        XCTAssertNil(OverflowAnchor(row: bar, source: source, destination: source.rect.offsetBy(dx: -23.5, dy: 0)))
        XCTAssertNotNil(OverflowAnchor(row: bar, source: source, destination: source.rect.offsetBy(dx: -24, dy: 0)))
    }

    func testProtectionEndsAtLocalZapWindowAndDoesNotCoverClock() throws {
        let original = row()
        let zap = OverflowSlot(id: 4, rect: CGRect(x: -406, y: 410, width: 38, height: 33),
                               shown: true, name: "Zap", host: 42)
        let clock = OverflowSlot(id: 5, rect: CGRect(x: -90, y: 410, width: 90, height: 33),
                                 shown: true, name: "Clock", host: 43)
        let bar = OverflowRow(screen: original.screen, bounds: original.bounds, items: original.items + [zap, clock])
        let request = try XCTUnwrap(OverflowProtection(row: bar, ownFrame: zap.rect, shift: 232, below: 100))
        XCTAssertEqual(request.anchor, zap)
        XCTAssertEqual(request.rect, CGRect(x: -772, y: 410, width: 404, height: 33))
        XCTAssertFalse(request.rect.intersects(clock.rect))
        XCTAssertFalse(request.rect.intersects(row(notched: false).bounds))
    }

    func testProtectionRejectsMissingAmbiguousLeftmostAndWrongDisplayWindows() {
        let bar = row()
        let visible = bar.items[2]
        for frame in [bar.items[0].rect, row(notched: false).items[2].rect, visible.rect.offsetBy(dx: 1, dy: 0)] {
            XCTAssertNil(OverflowProtection(row: bar, ownFrame: frame, shift: 232, below: 100))
        }
        let duplicate = OverflowRow(screen: bar.screen, bounds: bar.bounds, items: bar.items + [visible])
        XCTAssertNil(OverflowProtection(row: duplicate, ownFrame: visible.rect, shift: 232, below: 100))
    }

    func testHiddenZapCanProtectItemsOnItsLeftAndKeepsClockLive() throws {
        let original = row()
        let clock = OverflowSlot(id: 5, rect: CGRect(x: -90, y: 410, width: 90, height: 33),
                                 shown: true, name: "Clock", host: 43)
        let bar = OverflowRow(screen: original.screen, bounds: original.bounds, items: original.items + [clock])
        let hiddenZap = bar.hidden[1]
        XCTAssertNil(OverflowLimitation.check(row: bar, ownFrame: hiddenZap.rect, source: bar.hidden[0], canResize: true))
        let protection = try XCTUnwrap(OverflowProtection(row: bar, ownFrame: hiddenZap.rect, shift: 225, below: 9))
        XCTAssertEqual(protection.anchor, hiddenZap)
        XCTAssertTrue(protection.rect.contains(bar.items[2].rect))
        XCTAssertFalse(protection.rect.intersects(clock.rect))
        XCTAssertEqual(protection.rect.minX, -772)
    }

    func testPreflightRejectsWrongSideDisplayAndUnsupportedLayout() {
        let bar = row()
        let source = bar.hidden[1]
        func check(_ ownFrame: CGRect?, _ canResize: Bool = true) -> OverflowLimitation? {
            OverflowLimitation.check(row: bar, ownFrame: ownFrame, source: source, canResize: canResize)
        }
        XCTAssertNil(check(bar.first?.rect))
        XCTAssertEqual(check(bar.hidden[0].rect), .moveZap)
        XCTAssertEqual(check(row(notched: false).first?.rect), .inactiveDisplay)
        XCTAssertEqual(check(nil), .inactiveDisplay)
        XCTAssertEqual(check(bar.first?.rect, false), .unsupported)
        XCTAssertEqual(check(bar.first?.rect.offsetBy(dx: -1, dy: 0)), .unsupported)
    }
}
