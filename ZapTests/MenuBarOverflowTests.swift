import AppKit
import Carbon
import XCTest
@testable import Zap

final class MenuBarOverflowTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    private func window(_ x: CGFloat, width: CGFloat = 38, visible: Bool = false,
                        y: CGFloat = 1084) -> MenuBarGeometry.Window {
        .init(frame: CGRect(x: x, y: y, width: width, height: 33), visible: visible)
    }

    private func notched(first: CGFloat = 998) throws -> MenuBarGeometry {
        try XCTUnwrap(MenuBarGeometry(screen: screen, leftEnd: 771, rightStart: 956, windows: [
            window(first, visible: true), window(first - 56, width: 56), window(first - 94)
        ]))
    }

    func testOnlyContiguousHiddenSlotsWithMatchingAXFramesAreUsed() throws {
        let bar = try XCTUnwrap(MenuBarGeometry(screen: screen, leftEnd: 771, rightStart: 956, windows: [
            window(998, visible: true), window(866), window(942, width: 56), window(828),
            window(904), window(30), window(720, y: 100), window(1036, visible: true)
        ]))
        XCTAssertEqual(bar.hidden.map(\.minX), [828, 866, 904, 942])
        // The icon's center is already to the right of the camera, but part of it is obscured.
        XCTAssertEqual(bar.slot(for: CGRect(x: 941, y: 1088.5, width: 58, height: 24)), bar.hidden.last)
        XCTAssertEqual(bar.slot(for: CGRect(x: 873, y: 1088, width: 24, height: 24)), bar.hidden[1])
        XCTAssertNil(bar.slot(for: .zero))
        XCTAssertNil(bar.slot(for: CGRect(x: 1005, y: 1088, width: 24, height: 24)))
        XCTAssertNil(bar.slot(for: CGRect(x: 873, y: 200, width: 24, height: 24)))
    }

    func testNoOverlayForEmptyVisibleOrAutoHiddenBars() {
        for windows in [[], [window(828)], [window(998, visible: true)],
                        [window(904), window(998, visible: true)]] {
            XCTAssertNil(MenuBarGeometry(screen: screen, leftEnd: 771, rightStart: 956, windows: windows))
        }
    }

    func testRightHandleAndInlineIconsStayClearOfCamera() throws {
        let geometry = try notched()
        let handle = geometry.handle(menuEnd: 420)
        XCTAssertEqual(handle.minX, 956)
        XCTAssertLessThanOrEqual(handle.maxX, 998)
        let layout = geometry.strip(count: 4, handle: handle, screen: screen)
        XCTAssertFalse(layout.floating)
        XCTAssertEqual(layout.frame, CGRect(x: 643, y: 1084, width: 128, height: 33))
        XCTAssertFalse(layout.frame.intersects(handle))
    }

    func testNarrowGapMovesHandleAndKeepsApplicationMenusClickableWhenCollapsed() throws {
        let geometry = try notched(first: 966)
        let handle = geometry.handle(menuEnd: 410)
        XCTAssertEqual(handle.maxX, 771)
        XCTAssertEqual(geometry.strip(count: 3, handle: handle, screen: screen).frame.maxX, handle.minX)
        let fallback = geometry.handle(menuEnd: 761)
        XCTAssertLessThan(fallback.maxY, geometry.bar.minY)
        XCTAssertEqual(fallback, geometry.handle(menuEnd: nil))
        XCTAssertFalse(geometry.strip(count: 3, handle: fallback, screen: screen).floating)
    }

    func testExpandedIconsCoverWholeMenuTitlesAndRestoreSpaceForTheAppleMenu() throws {
        let geometry = try notched()
        let handle = geometry.handle(menuEnd: 751)
        let menus = [CGRect(x: 621, y: 1084, width: 44, height: 33),
                     CGRect(x: 0, y: 1084, width: 50, height: 33)]
        let inline = geometry.strip(count: 4, handle: handle, screen: screen, menus: menus)
        XCTAssertEqual(inline.frame.minX, 621)
        XCTAssertEqual(inline.frame.maxX, 771)
        XCTAssertTrue(geometry.strip(count: 23, handle: handle, screen: screen, menus: menus).floating)
    }

    func testWrapsAtMeasuredCapacityAndLeavesRoomForAppleMenu() throws {
        let geometry = try notched()
        let handle = geometry.handle(menuEnd: 760)
        XCTAssertFalse(geometry.strip(count: 22, handle: handle, screen: screen).floating)
        for n in [23, 65, 130] {
            let layout = geometry.strip(count: n, handle: handle, screen: screen)
            XCTAssertTrue(layout.floating)
            XCTAssertTrue(screen.contains(layout.frame))
            XCTAssertLessThan(layout.frame.maxY, geometry.bar.minY)
            XCTAssertGreaterThanOrEqual(layout.columns * Int(layout.frame.height / 32), n)
        }
    }

    func testScreenToTheLeftWithoutCameraUsesItsOwnBar() throws {
        let external = CGRect(x: -1440, y: 200, width: 1440, height: 900)
        let geometry = try XCTUnwrap(MenuBarGeometry(screen: external, leftEnd: nil, rightStart: nil, windows: [
            window(-900, visible: true, y: 1067), window(-938, y: 1067), window(998, visible: true)
        ]))
        let handle = geometry.handle(menuEnd: -950)
        XCTAssertEqual(handle.maxX, -900)
        let layout = geometry.strip(count: 22, handle: handle, screen: external)
        XCTAssertTrue(layout.floating)
        XCTAssertTrue(external.contains(layout.frame))
    }

    @MainActor
    func testPreferenceShortcutRegistrationRollbackAndUnbinding() throws {
        let domain = "ZapTests.Overflow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var registrations: [HotkeyChord?] = []
        var reject = false
        let store = SettingsStore(defaults: defaults, spotlight: .system, replaceOverflow: { next, _ in
            registrations.append(next)
            return !reject
        }, replaceLauncher: { _, _ in true })
        XCTAssertFalse(store.overflowEnabled)
        XCTAssertEqual(store.overflowHotkey?.displayString, "⌥⇧M")
        store.setOverflowEnabled(true)
        if #available(macOS 27, *) {
            XCTAssertFalse(store.overflowEnabled)
            XCTAssertTrue(registrations.isEmpty)
            return
        }
        XCTAssertTrue(SettingsStore(defaults: defaults).overflowEnabled)
        XCTAssertEqual(registrations, [.overflowDefault])
        store.setCaptureHotkey(.overflowDefault)
        store.setLauncherHotkey(.overflowDefault)
        store.setClipboardHotkey(.overflowDefault)
        store.setTranslationHotkey(.overflowDefault)
        XCTAssertEqual(store.captureWarning, L10n.hotkeyConflict)
        XCTAssertEqual(store.launcherWarning, L10n.hotkeyConflict)
        XCTAssertEqual(store.clipboardWarning, L10n.hotkeyConflict)
        XCTAssertEqual(store.translationWarning, L10n.hotkeyConflict)
        store.setOverflowHotkey(.captureDefault)
        XCTAssertEqual(store.overflowWarning, L10n.hotkeyConflict)
        XCTAssertEqual(registrations.count, 1)
        reject = true
        store.setOverflowHotkey(.captureFallback)
        XCTAssertEqual(store.overflowWarning, L10n.hotkeyRejected)
        XCTAssertEqual(store.overflowHotkey, .overflowDefault)
        reject = false
        store.setOverflowHotkey(.captureFallback)
        XCTAssertEqual(SettingsStore(defaults: defaults).overflowHotkey, .captureFallback)
        store.setOverflowHotkey(nil)
        XCTAssertNil(SettingsStore(defaults: defaults).overflowHotkey)
        store.setOverflowEnabled(false)
        XCTAssertFalse(SettingsStore(defaults: defaults).overflowEnabled)
        XCTAssertEqual(registrations, [.overflowDefault, .captureFallback, .captureFallback, nil, nil])
    }

    @MainActor
    func testDisabledExtensionDoesNotReserveShortcutOrStealItWhenEnabled() throws {
        let domain = "ZapTests.Overflow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = SettingsStore(defaults: defaults, spotlight: .system, replaceOverflow: { _, _ in
            XCTFail("Already used by the launcher")
            return false
        }, replaceLauncher: { _, _ in true })
        store.setLauncherHotkey(.overflowDefault)
        XCTAssertEqual(store.launcherHotkey, .overflowDefault)
        store.setOverflowEnabled(true)
        if MenuBarOverflowController.isSupported { XCTAssertEqual(store.overflowWarning, L10n.hotkeyConflict) }
    }

    @MainActor
    func testKeyboardSelectionAndEscapeOnPanel() throws {
        let geometry = try notched()
        let layout = geometry.strip(count: 3, handle: geometry.handle(menuEnd: 405), screen: screen)
        let panel = MenuBarPanel(frame: layout.frame, floating: false, interactive: true)
        defer { panel.close() }
        panel.populate(Array(repeating: .zap(slot: .zero), count: 3), layout: layout, keyboard: true)
        var selected: [Int] = []
        var dismissed = false
        panel.onSelect = { selected.append($0) }
        panel.onDismiss = { dismissed = true }
        for code in [kVK_LeftArrow, kVK_Return, kVK_RightArrow, kVK_Return, kVK_Escape] {
            panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))))
        }
        XCTAssertEqual(selected, [2, 0])
        XCTAssertTrue(dismissed)
    }
}
