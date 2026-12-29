import XCTest
@testable import Zap

final class InlineOverflowSettingsTests: XCTestCase {
    @MainActor
    func testInlineOverflowRequiresSeparateConsentBeforeMacOS27() throws {
        let domain = "ZapTests.InlineOverflow." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "zap.menuBar.overflow")
        defaults.set(true, forKey: "zap.menuBar.dismissNativeOverflow")
        let store = SettingsStore(defaults: defaults)
        XCTAssertFalse(store.inlineOverflowEnabled)
        store.setInlineOverflowEnabled(true)
        if #available(macOS 27, *) {
            XCTAssertFalse(store.inlineOverflowEnabled)
            XCTAssertNil(defaults.object(forKey: "zap.menuBar.inlineOverflow"))
            defaults.set(true, forKey: "zap.menuBar.inlineOverflow")
        } else {
            XCTAssertTrue(store.inlineOverflowEnabled)
            XCTAssertTrue(SettingsStore(defaults: defaults).inlineOverflowEnabled)
            store.setInlineOverflowEnabled(false)
        }
        XCTAssertFalse(SettingsStore(defaults: defaults).inlineOverflowEnabled)
        XCTAssertTrue(defaults.bool(forKey: "zap.menuBar.dismissNativeOverflow"))
    }
}
