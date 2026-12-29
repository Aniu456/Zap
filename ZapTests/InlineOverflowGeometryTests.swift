import AppKit
import XCTest
@testable import Zap

final class InlineOverflowGeometryTests: XCTestCase {
    private let laptop = OverflowScreen(
        id: 1, frame: CGRect(x: -1728, y: 410, width: 1728, height: 1117),
        top: 1152, left: -957, right: -772, scale: 2
    )
    private let external = OverflowScreen(
        id: 2, frame: CGRect(x: 0, y: 0, width: 2048, height: 1152),
        top: 1152, left: nil, right: nil, scale: 1
    )

    // Slots are in the left-to-right order returned by the window reader.
    private func row(_ screen: OverflowScreen, _ slots: [(CGWindowID, CGFloat, CGFloat, Bool)]) -> OverflowRow {
        let bar = CGRect(x: screen.frame.minX, y: screen.frame.minY, width: screen.frame.width,
                         height: screen.right == nil ? 30 : 33)
        let items = slots.map { id, x, width, shown in
            OverflowSlot(id: id, rect: CGRect(x: x, y: bar.minY, width: width, height: bar.height),
                         shown: shown, name: "item-\(id)", host: 12)
        }
        return OverflowRow(screen: screen, bounds: bar, items: items)
    }

    func testNoControlWithoutOverflowOrWithoutAVisibleAnchor() {
        for bar in [row(laptop, []), row(laptop, [(1, -733, 32, true)]),
                    row(laptop, [(1, -765, 32, false)])] {
            XCTAssertTrue(bar.hidden.isEmpty)
            XCTAssertNil(bar.arrow(menuEnd: -1200))
        }
    }

    func testLiveSourceKeepsVerifiedFallbackWhenMirrorHasNoPixels() {
        let original = row(laptop, [(1, -830, 40, false)]).items[0]
        let peer = row(external, [(2, 1120, 40, true)]).items[0]
        var target = OverflowTarget(pid: 12, ax: nil, native: original, presentation: original, alternate: peer)
        let current = [original.id: original, peer.id: peer]
        XCTAssertEqual(target.sources(current, screen: laptop).first, peer)
        XCTAssertEqual(target.sources(current, screen: laptop).second, original)
        target.preferNative = true
        XCTAssertEqual(target.sources(current, screen: laptop).first, original)
        XCTAssertEqual(target.sources(current, screen: laptop).second, peer)
        XCTAssertEqual(target.sources([peer.id: peer], screen: laptop).second, peer)
    }

    func testLiveSourceRejectsReusedOwnerAndMovementToAnotherScreen() {
        let original = row(laptop, [(1, -830, 40, false)]).items[0]
        let moved = row(laptop, [(1, -1100, 40, false)]).items[0]
        let peer = row(external, [(2, 1120, 40, true)]).items[0]
        let target = OverflowTarget(pid: 12, ax: nil, native: original, presentation: original, alternate: peer)
        let shiftedPeer = row(external, [(2, 1150, 40, true)]).items[0]
        let crossScreen = row(external, [(1, 1100, 40, true)]).items[0]
        let reused = OverflowSlot(id: 1, rect: original.rect, shown: false, name: original.name, host: 13)
        let pair = target.sources([1: moved, 2: shiftedPeer], screen: laptop)
        XCTAssertNil(pair.first)
        XCTAssertEqual(pair.second, moved)
        XCTAssertNil(target.sources([1: crossScreen], screen: laptop).second)
        XCTAssertNil(target.sources([1: reused], screen: laptop).second)
    }

    func testEachDisplayUsesItsOwnVisibilityAndOrder() {
        let primary = row(external, [(7, 1500, 32, true), (4, 1532, 38, true), (2, 1570, 32, true)])
        let secondary = row(laptop, [(4, -803, 38, false), (7, -765, 32, false), (2, -733, 32, true)])
        XCTAssertNil(primary.arrow(menuEnd: 640))
        XCTAssertTrue(primary.hidden.isEmpty)
        XCTAssertEqual(secondary.hidden.map(\.id), [4, 7])
        XCTAssertNotNil(secondary.arrow(menuEnd: -1200))
    }

    func testOnlyTheContiguousHiddenRunBeforeFirstVisibleItemCounts() {
        let bar = row(laptop, [(3, -880, 32, false), (7, -765, 32, false), (2, -733, 32, true),
                               (9, -701, 32, false), (5, -669, 32, true)])
        XCTAssertEqual(bar.hidden.map(\.id), [7])
        let gap = row(laptop, [(3, -880, 32, false), (2, -733, 32, true)])
        XCTAssertNil(gap.arrow(menuEnd: -1200))
    }

    func testOversizedHiddenSpacerDoesNotCreateOverflow() {
        let bar = row(laptop, [(11, -1633, 900, false), (2, -733, 32, true)])
        XCTAssertTrue(bar.hidden.isEmpty)
        XCTAssertNil(bar.arrow(menuEnd: -1200))
    }

    func testArrowAndExpandedItemsStayOnTheSameRowOnOppositeSidesOfTheNotch() throws {
        let bar = row(laptop, [(3, -939, 166, false), (4, -773, 40, false), (2, -733, 32, true)])
        let arrow = try XCTUnwrap(bar.arrow(menuEnd: -1200))
        XCTAssertGreaterThanOrEqual(arrow.minX, -772)
        XCTAssertEqual(arrow.maxX, -733)
        XCTAssertEqual(arrow.minY, bar.bounds.minY)
        XCTAssertEqual(arrow.height, bar.bounds.height)
        let width = bar.hidden.reduce(CGFloat.zero) { $0 + $1.rect.width }
        let expanded = try XCTUnwrap(bar.expanded(width: width, arrow: arrow))
        XCTAssertEqual(expanded, CGRect(x: -1163, y: 410, width: 206, height: 33))
        XCTAssertEqual(laptop.cocoa(expanded), CGRect(x: -1163, y: 709, width: 206, height: 33))
    }

    func testInsufficientSpaceDoesNotMoveTheControlOrWrapItems() throws {
        let tight = row(laptop, [(1, -795, 32, false), (2, -763, 32, true)])
        XCTAssertNil(tight.arrow(menuEnd: -1200))
        let bar = row(laptop, [(1, -765, 32, false), (2, -733, 32, true)])
        XCTAssertNil(bar.arrow(menuEnd: -740))
        let arrow = try XCTUnwrap(bar.arrow(menuEnd: -1200))
        XCTAssertNil(bar.expanded(width: 0, arrow: arrow))
        XCTAssertNil(bar.expanded(width: 780, arrow: arrow))
    }

    func testUnnotchedScreenUsesMenuEndAndExpandsImmediatelyBeforeArrow() throws {
        let bar = row(external, [(1, 964, 36, false), (2, 1000, 32, true)])
        XCTAssertNil(bar.arrow(menuEnd: nil))
        XCTAssertNil(bar.arrow(menuEnd: 995))
        let arrow = try XCTUnwrap(bar.arrow(menuEnd: 980))
        XCTAssertGreaterThanOrEqual(arrow.minX, 980)
        XCTAssertEqual(arrow.maxX, 1000)
        let expanded = try XCTUnwrap(bar.expanded(width: 36, arrow: arrow))
        XCTAssertEqual(expanded.maxX, arrow.minX)
        XCTAssertEqual(expanded.minY, 0)
        XCTAssertEqual(expanded.height, 30)
        XCTAssertEqual(external.cocoa(expanded).minY, 1122)
    }
}
