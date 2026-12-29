import AppKit
import Carbon
import XCTest
@testable import Zap

final class MenuBarOverflowTests: XCTestCase {
    // External primary, built-in screen to its left and below. AX and CGEvent
    // report y = 410 for the secondary menu bar, including at 2x backing scale.
    private let laptop = MenuBarGeometry(displayID: 2, row: CGRect(x: -1728, y: 410, width: 1728, height: 33),
                                         rightStart: -772)
    private let frame = CGRect(x: -758, y: 415, width: 20, height: 22)
    private let point = CGPoint(x: -748, y: 426)
    private let openID = "menu-bar-overflow-indicator-expanded"

    private func button(owner: pid_t = 72, role: String? = kAXButtonRole,
                        id: String? = "menu-bar-overflow-indicator-expanded",
                        rect: CGRect? = nil, click: CGPoint? = nil) -> NativeOverflowButton? {
        NativeOverflowButton(agentPID: 72, ownerPID: owner, role: role, identifier: id,
                             bar: laptop, frame: rect ?? frame, click: click ?? point)
    }

    func testRequiresExpandedButtonOwnedByMenuBarAgent() throws {
        let expanded = try XCTUnwrap(button())
        XCTAssertEqual(expanded.center, point)
        XCTAssertNil(button(owner: 73))
        XCTAssertNil(button(role: kAXMenuBarItemRole))
        XCTAssertNil(button(role: nil))
        XCTAssertNil(button(id: nil))
        XCTAssertNil(button(id: "menu-bar-overflow-indicator"))
        XCTAssertNil(button(id: "Show Hidden Menu Bar Items"))
        XCTAssertNil(button(id: openID + "-other"))
    }

    func testOnlyTheOriginalOnBarHitCanArmDismissal() {
        XCTAssertNil(button(rect: .zero))
        XCTAssertNil(button(click: CGPoint(x: -710, y: 426)))
        XCTAssertNil(button(click: CGPoint(x: 980, y: 16)))
        for offset in [CGPoint(x: -15, y: 0), CGPoint(x: -400, y: 0),
                       CGPoint(x: 0, y: -6), CGPoint(x: 0, y: 7), CGPoint(x: 0, y: 33)] {
            let rect = frame.offsetBy(dx: offset.x, dy: offset.y)
            XCTAssertNil(button(rect: rect, click: CGPoint(x: rect.midX, y: rect.midY)))
        }
    }

    func testManualToggleAndRealItemsAreLeftToTheSystem() throws {
        let expanded = try XCTUnwrap(button())
        XCTAssertEqual(expanded.click(at: point), .systemToggle)
        XCTAssertEqual(expanded.click(at: CGPoint(x: -1140, y: 420)), .menuBar)
        XCTAssertEqual(expanded.click(at: CGPoint(x: -715, y: 442)), .menuBar)
        XCTAssertEqual(expanded.click(at: CGPoint(x: -1140, y: 443)), .outside)
        XCTAssertEqual(expanded.click(at: CGPoint(x: 1205, y: 15)), .outside)
    }

    func testRelayoutAndDisplayOrAgentReplacementInvalidatePriorHit() throws {
        let original = try XCTUnwrap(button())
        let otherBar = MenuBarGeometry(displayID: 3, row: laptop.row, rightStart: laptop.rightStart)
        let replaced = try XCTUnwrap(NativeOverflowButton(agentPID: 72, ownerPID: 72, role: kAXButtonRole,
            identifier: openID, bar: otherBar, frame: frame, click: point))
        let restarted = try XCTUnwrap(NativeOverflowButton(agentPID: 73, ownerPID: 73, role: kAXButtonRole,
            identifier: openID, bar: laptop, frame: frame, click: point))
        XCTAssertNotEqual(original, replaced)
        XCTAssertNotEqual(original, restarted)
        XCTAssertNotEqual(original, try XCTUnwrap(button(rect: frame.offsetBy(dx: 2, dy: 0))))
        XCTAssertEqual(original, try XCTUnwrap(button(click: CGPoint(x: -752, y: 429))))
    }

    func testUnnotchedScreenAbovePrimaryUsesItsOwnActualButtonFrame() {
        let bar = MenuBarGeometry(displayID: 4, row: CGRect(x: 120, y: -900, width: 1440, height: 24),
                                  rightStart: nil)
        let rect = CGRect(x: 586, y: -900, width: 17.5, height: 24)
        XCTAssertTrue(bar.accepts(rect, click: CGPoint(x: 592, y: -892)))
        XCTAssertFalse(bar.accepts(rect, click: CGPoint(x: 592, y: 8)))
        XCTAssertFalse(laptop.accepts(rect, click: CGPoint(x: 592, y: -892)))
    }

    @MainActor
    func testLegacySettingsCannotEnableMonitoringOrReserveAHotkey() throws {
        let domain = "ZapTests.Overflow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let oldShortcut = HotkeyChord(keyCode: UInt16(kVK_ANSI_M),
                                      modifiers: NSEvent.ModifierFlags([.option, .shift]).rawValue)
        defaults.set(true, forKey: "zap.menuBar.overflow")
        defaults.set(try JSONEncoder().encode(oldShortcut), forKey: "zap.hotkey.overflow")
        let store = SettingsStore(defaults: defaults, replaceLauncher: { _, _ in true })
        XCTAssertFalse(store.overflowDismissalEnabled)
        store.setLauncherHotkey(oldShortcut)
        XCTAssertNil(store.launcherWarning)
        XCTAssertEqual(SettingsStore(defaults: defaults).launcherHotkey, oldShortcut)
    }

    @MainActor
    func testOnlySupportedVersionsCanOptIntoNativeDismissal() throws {
        let domain = "ZapTests.Overflow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertFalse(store.overflowDismissalEnabled)
        store.setOverflowDismissalEnabled(true)
        if #available(macOS 27.2, *) {
            XCTAssertTrue(SettingsStore(defaults: defaults).overflowDismissalEnabled)
            store.setOverflowDismissalEnabled(false)
        } else {
            XCTAssertFalse(store.overflowDismissalEnabled)
            defaults.set(true, forKey: "zap.menuBar.dismissNativeOverflow")
        }
        XCTAssertFalse(SettingsStore(defaults: defaults).overflowDismissalEnabled)
    }
}
