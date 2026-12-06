import Foundation

/// Background maintenance waits between work units while input is arriving.
@MainActor
enum InteractionActivity {
    private static let clock = ContinuousClock()
    private static var quietAfter = clock.now

    static func mark() {
        quietAfter = clock.now.advanced(by: .milliseconds(160))
    }

    static func waitForQuiet() async {
        while clock.now < quietAfter && !Task.isCancelled {
            try? await clock.sleep(until: quietAfter)
        }
    }
}
