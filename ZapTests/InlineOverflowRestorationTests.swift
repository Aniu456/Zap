import AppKit
import XCTest
@testable import Zap

final class InlineOverflowRestorationTests: XCTestCase {
    private func slot(_ id: CGWindowID, _ x: CGFloat, _ width: CGFloat, host: pid_t = 12) -> OverflowSlot {
        OverflowSlot(id: id, rect: CGRect(x: x, y: 410, width: width, height: 33),
                     shown: true, name: "item-\(id)", host: host)
    }

    private func row(_ items: [OverflowSlot], display: CGDirectDisplayID = 1,
                     height: CGFloat = 33) -> OverflowRow {
        let screen = OverflowScreen(id: display, frame: CGRect(x: -1728, y: 410, width: 1728, height: 1117),
                                    top: 1152, left: -957, right: -772, scale: 2)
        return OverflowRow(screen: screen, bounds: CGRect(x: -1728, y: 410, width: 1728, height: height),
                           items: items)
    }

    private var anchor: OverflowSlot { slot(3, -600, 38) }
    private var right: OverflowSlot { slot(4, -562, 70) }
    private var original: OverflowRow {
        row([slot(1, -732, 32), slot(2, -700, 100), anchor, right])
    }

    private func checkThree(_ state: inout OverflowRestoration, _ sample: OverflowRow) {
        XCTAssertFalse(state.sample(sample))
        XCTAssertFalse(state.sample(sample))
        XCTAssertTrue(state.sample(sample))
    }

    func testFiftyRestorationsRequireThreeConsecutiveGoodSamples() {
        for shift in 200...249 {
            let dx = CGFloat(shift)
            var state = OverflowRestoration(row: original, anchor: anchor)
            let stretched = row([slot(1, -732 - dx, 32), slot(2, -700 - dx, 100),
                                 slot(3, -600 - dx, 38 + dx), right])
            for _ in 0..<5 { XCTAssertFalse(state.sample(stretched)) }
            checkThree(&state, original)
        }
    }

    func testQuickCancellationDoesNotAcceptFirstTwoFramesBeforeDelayedMovement() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        XCTAssertFalse(state.sample(original))
        XCTAssertFalse(state.sample(original))
        let moving = row([slot(1, -733, 32), slot(2, -701, 100), anchor, right])
        XCTAssertFalse(state.sample(moving))
        checkThree(&state, original)
    }

    func testMissingSampleAfterTwoGoodFramesRequiresThreeFreshFrames() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        XCTAssertFalse(state.sample(original))
        XCTAssertFalse(state.sample(original))
        XCTAssertFalse(state.sample(nil))
        checkThree(&state, original)
    }

    func testMissingInitialSamplesAllowRecovery() {
        for count in [1, 5] {
            var state = OverflowRestoration(row: original, anchor: anchor)
            for _ in 0..<count { XCTAssertFalse(state.sample(nil)) }
            checkThree(&state, original)
        }
    }

    func testIntermittentFailuresNeverAccumulateAcrossGaps() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        let samples: [OverflowRow?] = [original, nil, original, original, nil, nil, original, nil]
        for sample in samples {
            XCTAssertFalse(state.sample(sample))
        }
        checkThree(&state, original)
    }

    func testPersistentReadFailuresNeverSignalRestoration() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        for _ in 0..<100 { XCTAssertFalse(state.sample(nil)) }
    }

    @MainActor private func recovery() throws -> (OverflowAlignment, OverflowRow) {
        let hidden = OverflowSlot(id: 5, rect: CGRect(x: -769, y: 410, width: 37, height: 33),
                                  shown: false, name: "target", host: 42)
        let bar = row([hidden] + original.items)
        let protection = try XCTUnwrap(OverflowProtection(row: bar, ownFrame: anchor.rect, shift: 232, below: 7))
        // No window is shown and no real status item is changed by these tests.
        return (OverflowAlignment(protection: protection), bar)
    }

    @MainActor func testMissingLayoutDoesNotEndProtectionBeforeDeadline() async throws {
        let (lease, _) = try recovery()
        lease.monitorRestoration(isValid: { true }, read: { nil })
        try await Task.sleep(for: .milliseconds(170))
        XCTAssertFalse(lease.finished)
        try await Task.sleep(for: .milliseconds(900))
        XCTAssertTrue(lease.finished)
    }

    @MainActor func testPreviousRecoveryCannotRemoveNextCoverAndForcedCleanupIsImmediate() async throws {
        let (first, bar) = try recovery()
        let (second, _) = try recovery()
        first.monitorRestoration(isValid: { true }, read: { bar })
        second.monitorRestoration(isValid: { true }, read: { nil })
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertTrue(first.finished)
        XCTAssertFalse(second.finished)
        second.invalidate()
        XCTAssertTrue(second.finished)
        second.restore()
        XCTAssertTrue(second.finished)
    }

    @MainActor func testInvalidEnvironmentDoesNotWaitForMissingLayout() async throws {
        let (lease, _) = try recovery()
        lease.monitorRestoration(isValid: { false }, read: { nil })
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(lease.finished)
    }

    func testHiddenAnchorAlsoWaitsForVisibleIndicatorsOnItsRight() {
        let hidden = OverflowSlot(id: 6, rect: CGRect(x: -770, y: 410, width: 38, height: 33),
                                  shown: false, name: "zap", host: 42)
        let bar = row([hidden] + original.items)
        var state = OverflowRestoration(row: bar, anchor: hidden)
        let reordered = row([hidden, slot(2, -732, 100), slot(1, -632, 32), anchor, right])
        for _ in 0..<4 { XCTAssertFalse(state.sample(reordered)) }
        checkThree(&state, bar)
    }

    func testDynamicWidthOnlyShiftsEarlierItems() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        let wrong = row([slot(1, -732, 32), slot(2, -721, 121), anchor, right])
        for _ in 0..<3 { XCTAssertFalse(state.sample(wrong)) }
        let wider = row([slot(1, -753, 32), slot(2, -721, 121), anchor, right])
        checkThree(&state, wider)
        let narrower = row([slot(1, -710, 32), slot(2, -678, 78), anchor, right])
        XCTAssertTrue(state.sample(narrower))
    }

    func testDynamicWidthToRightMovesAnchorButNeverChangesItsWidth() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        let wider = row([slot(1, -742, 32), slot(2, -710, 100), slot(3, -610, 38), slot(4, -572, 80)])
        checkThree(&state, wider)
        let displaced = row([slot(1, -742, 32), slot(2, -710, 100), slot(3, -610, 38), right])
        for _ in 0..<3 { XCTAssertFalse(state.sample(displaced)) }
    }

    func testExitedNeighbourReleasesSpaceButMissingAnchorCannotProveRestoration() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        let remaining = row([slot(1, -632, 32), anchor, right])
        checkThree(&state, remaining)
        let lost = row([slot(1, -594, 32), right])
        let replacement = row([slot(1, -632, 32), slot(9, -600, 38), right])
        for _ in 0..<4 {
            XCTAssertFalse(state.sample(lost))
            XCTAssertFalse(state.sample(replacement))
        }
    }

    func testChangedOwnerDisplayOrRowInvalidatesSampleRun() {
        var state = OverflowRestoration(row: original, anchor: anchor)
        let changedOwner = row([slot(1, -732, 32), slot(2, -700, 100, host: 99), anchor, right])
        for invalid in [changedOwner, row(original.items, display: 2), row(original.items, height: 30)] {
            XCTAssertFalse(state.sample(original))
            XCTAssertFalse(state.sample(original))
            XCTAssertFalse(state.sample(invalid))
        }
        checkThree(&state, original)
    }
}
