import CoreGraphics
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

    func testAccessibilityRectConvertsToAppKit() {
        let converted = TranslationAnchorGeometry.appKitRect(
            fromAX: CGRect(x: 10, y: 10, width: 100, height: 20),
            mainDisplayHeight: 1000
        )
        XCTAssertEqual(converted, CGRect(x: 10, y: 970, width: 100, height: 20))

        let belowMain = TranslationAnchorGeometry.appKitRect(
            fromAX: CGRect(x: 0, y: 1100, width: 40, height: 20),
            mainDisplayHeight: 1000
        )
        XCTAssertEqual(belowMain, CGRect(x: 0, y: -120, width: 40, height: 20))
        let screens = [CGRect(x: 0, y: 0, width: 1000, height: 1000), CGRect(x: 0, y: -200, width: 800, height: 200)]
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(selection: belowMain, mouse: CGPoint(x: 10, y: 10), visibleFrames: screens),
            belowMain
        )
    }

    func testSelectionAnchorPrefersTheTopOfATallSelectionAndThePointerOnAWideOne() {
        let visible = [CGRect(x: 0, y: 0, width: 1200, height: 800)]
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(
                selection: CGRect(x: 40, y: 100, width: 80, height: 200),
                mouse: CGPoint(x: 50, y: 50),
                visibleFrames: visible
            ),
            CGRect(x: 40, y: 278, width: 80, height: 22)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(
                selection: CGRect(x: 0, y: 100, width: 1000, height: 20),
                mouse: CGPoint(x: 500, y: 110),
                visibleFrames: visible
            ),
            CGRect(x: 470, y: 100, width: 420, height: 20)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(
                selection: CGRect(x: -10, y: 100, width: 40, height: 20),
                mouse: CGPoint(x: 5, y: 110),
                visibleFrames: visible
            ),
            CGRect(x: 0, y: 100, width: 30, height: 20)
        )
    }

    func testMissingSelectionBoundsFallBackToThePointer() {
        let visible = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(
                selection: CGRect(x: -4000, y: -4000, width: 30, height: 10),
                mouse: CGPoint(x: 12, y: 34),
                visibleFrames: visible
            ),
            CGRect(x: 12, y: 34, width: 2, height: 2)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(selection: .zero, mouse: CGPoint(x: 8, y: 9), visibleFrames: [CGRect(x: 0, y: 0, width: 100, height: 100)]),
            CGRect(x: 8, y: 9, width: 2, height: 2)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(selection: nil, mouse: CGPoint(x: -50, y: 9000), visibleFrames: visible),
            CGRect(x: 0, y: 898, width: 2, height: 2)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.anchorRect(selection: nil, mouse: CGPoint(x: 5, y: 6), visibleFrames: []),
            CGRect(x: 5, y: 6, width: 2, height: 2)
        )
    }

    func testComposerFrameStaysOnScreenAndOffThePointer() {
        let visible = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let size = CGSize(width: 320, height: 48)
        XCTAssertEqual(
            TranslationAnchorGeometry.composerFrame(size: size, mouse: CGPoint(x: 600, y: 400), visible: visible),
            CGRect(x: 440, y: 344, width: 320, height: 48)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.composerFrame(size: size, mouse: CGPoint(x: 100, y: 10), visible: visible),
            CGRect(x: 4, y: 18, width: 320, height: 48)
        )
        XCTAssertEqual(
            TranslationAnchorGeometry.composerFrame(size: size, mouse: CGPoint(x: 1180, y: 400), visible: visible),
            CGRect(x: 876, y: 344, width: 320, height: 48)
        )
    }
}
