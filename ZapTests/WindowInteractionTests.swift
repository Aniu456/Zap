import AppKit
import Carbon
import Network
import Sparkle
import XCTest
@testable import Zap

@MainActor
final class WindowInteractionTests: XCTestCase {
    private func waitForWindow(_ predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(predicate())
    }

    // Deliver the same application-target event as a registered Carbon shortcut.
    private func pressHotkey(_ id: UInt32) throws {
        var event: EventRef?
        XCTAssertEqual(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed),
                                   0, 0, &event), noErr)
        let press = try XCTUnwrap(event)
        defer { ReleaseEvent(press) }
        var hotkey = EventHotKeyID(signature: 0x5A617031, id: id)
        XCTAssertEqual(SetEventParameter(press, EventParamName(kEventParamDirectObject),
                                         EventParamType(typeEventHotKeyID),
                                         MemoryLayout<EventHotKeyID>.size, &hotkey), noErr)
        XCTAssertEqual(SendEventToEventTarget(press, GetApplicationEventTarget()), noErr)
    }

    private func nextMainTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makePinWindow() -> PinWindow {
        let pin = PinWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 60),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        pin.isReleasedWhenClosed = false
        pin.hidesOnDeactivate = false
        return pin
    }

    func testFirstPaletteOpenDistinguishesWindowRestorationFromAClick() async throws {
        let pin = makePinWindow()
        let opening = PaletteController(launcher: .shared) { _ in }
        let cancelled = PaletteController(launcher: .shared) { _ in }
        defer { opening.hide(); cancelled.hide(); pin.close() }
        pin.orderFrontRegardless()

        opening.show(.clipboard)
        pin.makeKey() // A key-window change alone does not cancel the shortcut.
        await nextMainTurn()
        let panel = try XCTUnwrap(NSApp.keyWindow as? PalettePanel)
        XCTAssertTrue(panel.palette === opening)
        opening.hide()

        pin.makeKey()
        cancelled.show(.clipboard)
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 10, y: 10),
            modifierFlags: [], timestamp: 0, windowNumber: pin.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1))
        NSApp.sendEvent(click)
        await nextMainTurn()
        XCTAssertFalse(cancelled.isPresented)
        XCTAssertTrue(pin.isKeyWindow)
    }

    func testPaletteHotkeyTakesKeyboardImmediatelyAndRespectsLaterWindowChanges() async throws {
        let palette = PaletteController.shared
        let pin = makePinWindow()
        defer { palette.hide(); pin.close() }
        palette.hide()
        palette.prepareForFirstOpen()
        await nextMainTurn()

        for id in [HotkeyManager.launcherID, HotkeyManager.clipboardID] {
            pin.orderFrontRegardless()
            pin.makeKey()
            XCTAssertTrue(pin.isKeyWindow)
            try pressHotkey(id)
            // No waiting or manually focusing the field before the first keystroke.
            let panel = try XCTUnwrap(NSApp.keyWindow as? PalettePanel)
            XCTAssertTrue(panel.isKeyWindow)
            let editor = try XCTUnwrap(panel.searchField?.currentEditor())
            XCTAssertTrue(panel.firstResponder === editor)
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "x",
                charactersIgnoringModifiers: "x", isARepeat: false, keyCode: UInt16(kVK_ANSI_X)))
            NSApp.sendEvent(key)
            XCTAssertEqual(palette.query, "x")

            pin.makeKey()
            await nextMainTurn()
            XCTAssertTrue(pin.isKeyWindow)
            try pressHotkey(id)
            XCTAssertTrue(NSApp.keyWindow === panel)
            XCTAssertEqual(palette.query, "x")
            palette.hide()
        }
    }

    func testUpdateNoticeStaysOpenWhileBothGlobalPaletteActionsAndOtherWindowKeysWork() async throws {
        let driver = UpdateUserDriver(hostBundle: .main, delegate: nil)
        let palette = PaletteController.shared
        defer { palette.hide(); driver.notice.close() }
        palette.hide()
        var acknowledgements = 0
        let result = NSError(domain: "ZapTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "您使用的就是最新版！",
            NSLocalizedRecoverySuggestionErrorKey: "一闪 1.1.5 是当前的最新版本。"
        ])
        driver.showUpdateNotFoundWithError(result) { acknowledgements += 1 }
        let notice = try XCTUnwrap(driver.notice.window)
        XCTAssertEqual(acknowledgements, 1)
        XCTAssertNil(NSApp.modalWindow)
        for (id, mode) in [(HotkeyManager.launcherID, PaletteMode.launcher),
                           (HotkeyManager.clipboardID, PaletteMode.clipboard)] {
            try pressHotkey(id)
            try await waitForWindow { NSApp.keyWindow is PalettePanel }
            XCTAssertEqual(palette.mode, mode)
            XCTAssertTrue(palette.isPresented)
            XCTAssertTrue(notice.isVisible)
        }

        // Arrow keys addressed to another window must reach its responder.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let receiver = KeyReceiver()
        window.contentView = receiver
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(receiver)
        try await waitForWindow { window.isKeyWindow }
        let arrow = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{f701}",
            charactersIgnoringModifiers: "\u{f701}", isARepeat: false, keyCode: UInt16(kVK_DownArrow)))
        NSApp.postEvent(arrow, atStart: false)
        try await waitForWindow { receiver.lastKey != nil }
        XCTAssertEqual(receiver.lastKey, UInt16(kVK_DownArrow))
        XCTAssertTrue(palette.isPresented)
        XCTAssertTrue(notice.isVisible)
    }

    func testUpdateErrorAndInstallResultAreModelessAndAcknowledgeOnce() throws {
        let driver = UpdateUserDriver(hostBundle: .main, delegate: nil)
        defer { driver.notice.close() }
        var replies = 0
        driver.showUpdaterError(CocoaError(.fileReadUnknown)) { replies += 1 }
        let window = try XCTUnwrap(driver.notice.window)
        XCTAssertEqual(replies, 1)
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(NSApp.modalWindow)
        driver.showUpdateInstalledAndRelaunched(false) { replies += 1 }
        XCTAssertEqual(replies, 2)
        XCTAssertTrue(window === driver.notice.window)
        XCTAssertTrue(window.isVisible)
        XCTAssertNil(NSApp.modalWindow)
        driver.notice.close()
        driver.showUpdateInstalledAndRelaunched(true) { replies += 1 }
        XCTAssertEqual(replies, 3)
        XCTAssertNil(driver.notice.window)
    }

    func testLocalFeedCompletesWithLatestVersionNoticeStillOpen() async throws {
        let id = "ZapTests.Update." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        let app = directory.appendingPathComponent("Fixture.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        let xml = """
        <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
        <channel><title>Fixture</title><item><title>1.1.5</title><sparkle:version>1.1.5</sparkle:version>
        <enclosure url="https://example.invalid/fixture.zip" length="1" type="application/octet-stream"/>
        </item></channel></rss>
        """
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let ready = expectation(description: "loopback appcast ready")
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
        }
        let queue = DispatchQueue(label: "ZapTests.appcast")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: \(xml.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((headers + xml).utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port)
        let feed = "http://127.0.0.1:\(port.rawValue)/appcast.xml"
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleName": "Fixture",
            "CFBundleVersion": "1.1.5", "CFBundleShortVersionString": "1.1.5", "CFBundlePackageType": "APPL",
            "SUFeedURL": feed, "SUEnableAutomaticChecks": false,
            "SUPublicEDKey": try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let host = try XCTUnwrap(Bundle(url: app))
        let delegate = FeedResult()
        let driver = UpdateUserDriver(hostBundle: host, delegate: nil)
        let updater = SPUUpdater(hostBundle: host, applicationBundle: .main, userDriver: driver, delegate: delegate)
        defer { driver.notice.close() }
        try updater.start()
        updater.checkForUpdates()
        await fulfillment(of: [delegate.checked], timeout: 10)
        try await waitForWindow { !updater.sessionInProgress && driver.notice.window?.isVisible == true }
        XCTAssertEqual(delegate.reason, SPUNoUpdateFoundReason.onLatestVersion.rawValue)
        XCTAssertNil(NSApp.modalWindow)
        XCTAssertTrue(updater.canCheckForUpdates)
    }

    func testSettingsSheetsLeaveLauncherAvailable() async throws {
        let settings = SettingsWindowController.shared
        settings.show()
        let parent = try XCTUnwrap(NSApp.windows.first { $0.title == L10n.settings.replacingOccurrences(of: "…", with: "") })
        defer { PaletteController.shared.hide(); parent.close() }
        for openSheet in [settings.chooseApplications, settings.confirmClearHistory] {
            openSheet()
            try await waitForWindow { parent.attachedSheet != nil }
            let sheet = try XCTUnwrap(parent.attachedSheet)
            XCTAssertNil(NSApp.modalWindow)
            try pressHotkey(HotkeyManager.launcherID)
            try await waitForWindow { NSApp.keyWindow is PalettePanel }
            XCTAssertTrue(parent.attachedSheet === sheet)
            PaletteController.shared.hide()
            parent.endSheet(sheet, returnCode: .cancel)
            try await waitForWindow { parent.attachedSheet == nil }
        }
    }
}

private final class KeyReceiver: NSView {
    var lastKey: UInt16?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) { lastKey = event.keyCode }
}

private final class FeedResult: NSObject, SPUUpdaterDelegate {
    let checked = XCTestExpectation(description: "Sparkle selected the installed version")
    var reason: Int32?
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        reason = ((error as NSError).userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber)?.int32Value
        checked.fulfill()
    }
}
