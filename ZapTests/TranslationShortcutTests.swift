import CoreGraphics
import XCTest
@testable import Zap

final class TranslationShortcutTests: XCTestCase {
    func testRepeatingRecognitionUsesCurrentSampleAndPair() {
        var router = TranslationLanguages.Router()
        let prefix = String(repeating: "The application is ready. ", count: 22)
        let english = prefix + "first suffix"
        let second = prefix + "another suffix"
        let custom = TranslationPair(first: "en", second: "ja")
        for (text, pair) in [(english, .default), (second, .default), (second, custom),
                             ("今天天气很好。", .default), ("", .default)] {
            XCTAssertEqual(router.route(for: text, pair: pair), TranslationLanguages.route(for: text, pair: pair))
        }
    }

    func testPairDirectionFollowsTheSystemLanguageCode() {
        let pair = TranslationPair.default
        XCTAssertEqual(
            TranslationLanguages.route(detected: "zh-Hans", pair: pair),
            .translate(from: "zh-Hans", to: "en")
        )
        XCTAssertEqual(
            TranslationLanguages.route(detected: "zh", pair: pair),
            .translate(from: "zh-Hans", to: "en")
        )
        XCTAssertEqual(
            TranslationLanguages.route(detected: "en", pair: pair),
            .translate(from: "en", to: "zh-Hans")
        )
        XCTAssertEqual(TranslationLanguages.route(detected: "ru", pair: pair), .outside(detected: "ru"))
        XCTAssertEqual(TranslationLanguages.route(detected: nil, pair: pair), .undetected)
        XCTAssertEqual(TranslationLanguages.route(detected: "", pair: pair), .undetected)
        let japanese = TranslationPair(first: "ja", second: "ko")
        XCTAssertEqual(
            TranslationLanguages.route(detected: "ko", pair: japanese),
            .translate(from: "ko", to: "ja")
        )
        XCTAssertEqual(
            TranslationLanguages.outsideMessage(detected: "ru", pair: pair),
            "检测到\(TranslationLanguages.displayName(of: "ru"))，当前仅支持\(TranslationLanguages.displayName(of: pair.first))与\(TranslationLanguages.displayName(of: pair.second))互译"
        )
    }

    func testShortLatinWordsStayOnTheEnglishSide() {
        let pair = TranslationPair.default
        for word in ["apple", "app", "container"] {
            XCTAssertEqual(
                TranslationLanguages.route(for: word, pair: pair),
                .translate(from: "en", to: "zh-Hans"),
                word
            )
        }
    }

    func testConfidentForeignScriptStaysOutsideThePair() {
        let russian = TranslationLanguages.route(for: "Сегодня хорошая погода, мы идём гулять.", pair: .default)
        guard case .outside = russian else {
            return XCTFail("expected Russian to fall outside the pair, got \(russian)")
        }
        let french = TranslationLanguages.route(for: "Bonjour, comment allez-vous aujourd'hui?", pair: .default)
        guard case .outside = french else {
            return XCTFail("expected French to fall outside the pair, got \(french)")
        }
    }

    func testSystemDetectorAgreesWithTheDefaultPair() {
        let pair = TranslationPair.default
        let chinese = TranslationLanguages.detectedIdentifier(for: "今天天气很好，我们一起去公园散步。")
        XCTAssertEqual(TranslationLanguages.languageCode(of: chinese ?? ""), "zh")
        XCTAssertEqual(
            TranslationLanguages.route(detected: chinese, pair: pair),
            .translate(from: "zh-Hans", to: "en")
        )
        let english = TranslationLanguages.detectedIdentifier(for: "The weather is nice and we are going for a walk in the park.")
        XCTAssertEqual(TranslationLanguages.languageCode(of: english ?? ""), "en")
        XCTAssertEqual(
            TranslationLanguages.route(detected: english, pair: pair),
            .translate(from: "en", to: "zh-Hans")
        )
    }

    @MainActor
    func testTranslationPairIsSavedAndWillNotUseOneLanguageTwice() throws {
        let domain = "ZapTests.Pair." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = SettingsStore(defaults: defaults) { _, _ in true }
        XCTAssertEqual(store.translationPair, .default)
        store.setTranslationPair(first: "ja")
        XCTAssertEqual(store.translationPair, TranslationPair(first: "ja", second: "en"))
        store.setTranslationPair(second: "ja")
        XCTAssertEqual(store.translationPair.second, "en")
        XCTAssertEqual(SettingsStore(defaults: defaults) { _, _ in true }.translationPair.first, "ja")
        store.restoreDefaultTranslationPair()
        XCTAssertEqual(store.translationPair, .default)
        XCTAssertEqual(SettingsStore(defaults: defaults) { _, _ in true }.translationPair, .default)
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


@available(macOS 15, *)
@MainActor
final class TranslationRequestReuseTests: XCTestCase {
    func testDuplicateSubmissionsShareWorkAndDirectionSeparatesCachedResults() async throws {
        var statusChecks = 0
        let engine = TranslationEngine { _, _ in
            statusChecks += 1
            return .installed
        }
        let fromEnglish = TranslationRoute.translate(from: "en", to: "zh-Hans")
        let toEnglish = TranslationRoute.translate(from: "zh-Hans", to: "en")
        let source = "test"
        engine.submit(text: source, route: fromEnglish, pair: .default)
        engine.submit(text: source, route: fromEnglish, pair: .default)
        try await waitUntilRunning(engine)

        var calls = 0
        let first = Task {
            await engine.perform(translate: { text in
                calls += 1
                try await Task.sleep(for: .milliseconds(30))
                XCTAssertEqual(text, source)
                return "测试"
            })
        }
        for _ in 0..<100 where calls == 0 { await Task.yield() }
        XCTAssertEqual(calls, 1)
        let duplicate = Task {
            engine.submit(text: source, route: fromEnglish, pair: .default)
            await engine.perform(translate: { _ in
                calls += 1
                return "unexpected"
            })
        }
        await first.value
        await duplicate.value
        XCTAssertEqual(engine.phase, .result("测试"))
        XCTAssertEqual(statusChecks, 1)
        XCTAssertEqual(calls, 1)

        engine.submit(text: source, route: fromEnglish, pair: .default)
        XCTAssertEqual(engine.phase, .result("测试"))
        XCTAssertEqual(statusChecks, 1)
        engine.submit(text: source, route: toEnglish, pair: .default)
        try await waitUntilRunning(engine)
        await engine.perform(translate: { _ in "different direction" })
        XCTAssertEqual(engine.phase, .result("different direction"))
        XCTAssertEqual(statusChecks, 2)
        engine.submit(text: source, route: fromEnglish, pair: .default)
        XCTAssertEqual(engine.phase, .result("测试"))
    }

    private func waitUntilRunning(_ engine: TranslationEngine) async throws {
        for _ in 0..<100 where engine.phase == .checking {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(engine.phase, .running)
    }
}
