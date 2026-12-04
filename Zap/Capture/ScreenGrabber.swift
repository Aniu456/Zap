import AppKit
import ScreenCaptureKit
import OSLog

enum ScreenGrabber {
    private static let logger = Logger(subsystem: "com.aniu456.Zap", category: "Capture")

    struct Shot: Equatable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let image: CGImage

        static func == (lhs: Shot, rhs: Shot) -> Bool {
            lhs.displayID == rhs.displayID && lhs.frame == rhs.frame && lhs.image === rhs.image
        }
    }

    enum CaptureError: Error {
        case noDisplays
        case displayUnavailable(CGDirectDisplayID)
        case invalidImageSize(CGDirectDisplayID)
        case displayLayoutChanged
    }

    struct ScreenRef: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let widthPx: Int
        let heightPx: Int
    }

    @MainActor
    static func screenLayout() -> [ScreenRef] {
        NSScreen.screens.compactMap { screen in
            let screenNumber = NSDeviceDescriptionKey(rawValue: "NSScreenNumber")
            guard let number = screen.deviceDescription[screenNumber] as? NSNumber else {
                return nil
            }
            let scale = screen.backingScaleFactor
            return ScreenRef(
                displayID: CGDirectDisplayID(number.uint32Value),
                frame: screen.frame,
                widthPx: max(1, Int((screen.frame.width * scale).rounded())),
                heightPx: max(1, Int((screen.frame.height * scale).rounded()))
            )
        }
    }

    /// Capture every display concurrently and fall back to ScreenCaptureKit if a
    /// Quartz image is unavailable or has an unexpected size.
    static func captureAll(in screens: [ScreenRef]) async throws -> [Shot] {
        try Task.checkCancellation()
        guard !screens.isEmpty else { throw CaptureError.noDisplays }

        var shots: [CGDirectDisplayID: Shot] = [:]
        await withTaskGroup(of: (CGDirectDisplayID, Shot?).self) { group in
            for screen in screens {
                group.addTask {
                    guard !Task.isCancelled else { return (screen.displayID, nil) }
                    // This deprecated Quartz API is the fast path; ScreenCaptureKit below remains the fallback.
                    let image = CGWindowListCreateImage(
                        CGDisplayBounds(screen.displayID),
                        .optionOnScreenOnly,
                        kCGNullWindowID,
                        [.bestResolution]
                    )
                    guard let image,
                          image.width == screen.widthPx,
                          image.height == screen.heightPx else {
                        return (screen.displayID, nil)
                    }
                    return (screen.displayID, Shot(displayID: screen.displayID, frame: screen.frame, image: image))
                }
            }
            for await (displayID, shot) in group {
                if let shot { shots[displayID] = shot }
            }
        }
        try Task.checkCancellation()

        let missing = screens.filter { shots[$0.displayID] == nil }
        if !missing.isEmpty {
            logger.notice("Quartz capture incomplete; retrying with ScreenCaptureKit; displays=\(missing.count)")
            for shot in try await captureWithScreenCaptureKit(missing) {
                shots[shot.displayID] = shot
            }
        }
        try Task.checkCancellation()
        guard await screenLayout() == screens else { throw CaptureError.displayLayoutChanged }
        return try screens.map { screen in
            guard let shot = shots[screen.displayID] else { throw CaptureError.displayUnavailable(screen.displayID) }
            return shot
        }
    }

    private static func captureWithScreenCaptureKit(_ screens: [ScreenRef]) async throws -> [Shot] {
        var shots: [CGDirectDisplayID: Shot] = [:]
        if #available(macOS 15.2, *) {
            await withTaskGroup(of: (CGDirectDisplayID, Shot?).self) { group in
                for screen in screens {
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            let image = try await SCScreenshotManager.captureImage(in: CGDisplayBounds(screen.displayID))
                            try Task.checkCancellation()
                            guard image.width == screen.widthPx, image.height == screen.heightPx else { return (screen.displayID, nil) }
                            return (screen.displayID, Shot(displayID: screen.displayID, frame: screen.frame, image: image))
                        } catch {
                            if !(error is CancellationError) {
                                logger.error("Direct display capture failed; trying filtered capture; display=\(screen.displayID), error=\(String(describing: error), privacy: .public)")
                            }
                            return (screen.displayID, nil)
                        }
                    }
                }
                for await (displayID, shot) in group {
                    if let shot { shots[displayID] = shot }
                }
            }
            try Task.checkCancellation()
        }

        let remaining = screens.filter { shots[$0.displayID] == nil }
        guard !remaining.isEmpty else { return screens.compactMap { shots[$0.displayID] } }

        try Task.checkCancellation()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let filters = try remaining.map { screen -> (ScreenRef, SCContentFilter, SCStreamConfiguration) in
            guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else {
                throw CaptureError.displayUnavailable(screen.displayID)
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.width = screen.widthPx
            configuration.height = screen.heightPx
            configuration.showsCursor = false
            return (screen, filter, configuration)
        }

        try await withThrowingTaskGroup(of: Shot.self) { group in
            for (screen, filter, configuration) in filters {
                group.addTask {
                    try Task.checkCancellation()
                    let image = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: configuration
                    )
                    try Task.checkCancellation()
                    guard image.width == screen.widthPx, image.height == screen.heightPx else {
                        throw CaptureError.invalidImageSize(screen.displayID)
                    }
                    return Shot(displayID: screen.displayID, frame: screen.frame, image: image)
                }
            }
            for try await shot in group { shots[shot.displayID] = shot }
        }
        return screens.compactMap { shots[$0.displayID] }
    }
}
