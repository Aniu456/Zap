import XCTest
@testable import Zap

final class TranslationShortcutTests: XCTestCase {
    func testShortWordAndExplicitLanguagePreferences() {
        XCTAssertEqual(TranslationLanguages.source(for: "apple", preference: ""), "en")
        XCTAssertEqual(TranslationLanguages.source(for: "apple", preference: "de"), "de")
        XCTAssertEqual(TranslationLanguages.target(for: "en", preference: ""), "zh-Hans")
        XCTAssertEqual(TranslationLanguages.target(for: "zh-Hant", preference: ""), "en")
        XCTAssertEqual(TranslationLanguages.target(for: "en", preference: "ja"), "ja")
    }

    func testTranslationInputPreservesWhitespaceRules() {
        for text in ["", " ", "\t\r\n", "\u{00A0}\u{2028}", " 中 ", "👩🏽‍💻", "日\n", " ß"] {
            XCTAssertEqual(TranslationInput.hasContent(text),
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @available(macOS 14.4, *)
    @MainActor
    func testSavedTranslationShortcutAndLauncherCannotClaimEachOthersKeys() throws {
        let domain = "ZapTests.Translation." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        XCTAssertNil(SettingsStore(defaults: defaults).translationHotkey)
        let translation = HotkeyChord.captureFallback
        defaults.set(try JSONEncoder().encode(translation), forKey: "zap.hotkey.translationBeta")
        let store = SettingsStore(defaults: defaults) { _, _ in
            XCTFail("A conflicting chord should be rejected before registration")
            return true
        }

        store.setLauncherHotkey(translation)
        XCTAssertEqual(store.launcherWarning, L10n.hotkeyConflict)
        XCTAssertEqual(store.launcherHotkey, .launcherDefault)

        store.setTranslationHotkey(.launcherDefault)
        XCTAssertEqual(store.translationWarning, L10n.hotkeyConflict)
        XCTAssertEqual(store.translationHotkey, translation)
        XCTAssertEqual(SettingsStore(defaults: defaults).translationHotkey, translation)
    }
}
