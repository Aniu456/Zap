import AppKit
import Combine
import OSLog

@MainActor
final class CaptureController {
    static let shared = CaptureController()

    var reservesToolShortcuts: Bool { coordinator.reservesToolShortcuts }
    var acquiringImages: AnyPublisher<Bool, Never> { coordinator.acquiringImages }
    private var pins: [PinWindowController] = []
    private let logger = Logger(subsystem: "com.aniu456.Zap", category: "Capture")
    private enum StartupError: Error { case permissionDenied }

    private lazy var coordinator = CaptureCoordinator(
        prepare: {
            if PaletteController.shared.isPresented { PaletteController.shared.hide() }
            if #available(macOS 14.4, *) {
                TranslationWindowController.shared.dismiss()
            }
            let permission = ScreenRecordingPermission.shared
            permission.refresh()
            if !permission.isTrusted {
                permission.prompt()
            }
            guard permission.isTrusted else { throw StartupError.permissionDenied }
        },
        capture: CaptureController.acquire,
        makePresentation: { result, completion in
            CaptureSession(shots: result.shots, preparedWindows: result.windows, onFinish: completion)
        },
        onOutcome: { [weak self] in self?.handle($0) },
        onFailure: { [weak self] in self?.handleFailure($0) }
    )

    private init() {}

    private static func acquire() async throws -> CaptureCoordinator.Acquisition {
        let screens = ScreenGrabber.screenLayout()
        // The windows stay hidden and contain no screen pixels until acquisition succeeds.
        async let shots = ScreenGrabber.captureAll(in: screens)
        let windows = CaptureWindowGroup(displays: screens.map { ($0.displayID, $0.frame) })
        do {
            return try await CaptureCoordinator.Acquisition(shots: shots, windows: windows)
        } catch {
            windows.close()
            throw error
        }
    }

    func toggle() { coordinator.toggle() }
    func begin() { coordinator.begin() }
    func cancel() { coordinator.cancel() }

    private func handleFailure(_ error: Error) {
        logger.error("Capture failed: \(String(describing: error), privacy: .public)")
        ScreenRecordingPermission.shared.refresh()
        if error is StartupError || !ScreenRecordingPermission.shared.isTrusted {
            SettingsWindowController.shared.show()
        }
    }

    private func handle(_ outcome: CaptureSession.Outcome) {
        switch outcome {
        case .copied(let data):
            _ = ClipboardStore.shared.publishCapturedPNG(data, caption: L10n.captureCaption)
            restorePreviousApp()
        case .colorCopied:
            restorePreviousApp()
        case .saved:
            restorePreviousApp()
        case .pinned(let snapshot, let screenFrame):
            let pin = PinWindowController(snapshot: snapshot, screenFrame: screenFrame)
            pin.onClose = { [weak self, weak pin] in
                guard let self, let pin else { return }
                self.pins.removeAll { $0 === pin }
            }
            pins.append(pin)
        }
    }

    private func restorePreviousApp() {
        guard NSApp.isActive, let target = FrontmostTracker.shared.targetApp() else { return }
        NSApp.yieldActivation(to: target)
        _ = target.activate(from: .current, options: [])
    }
}
