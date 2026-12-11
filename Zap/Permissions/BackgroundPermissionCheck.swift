import Foundation

/// Window activation can trigger several permission notifications together.
/// Explicit commands still check synchronously before using a permission.
@MainActor
final class BackgroundPermissionCheck {
    private var pending: Task<Void, Never>?
    private var requested = false

    func schedule(read: @escaping @Sendable () -> Bool, publish: @escaping @MainActor (Bool) -> Void) {
        requested = true
        guard pending == nil else { return }
        pending = Task {
            repeat {
                guard !Task.isCancelled else { return }
                requested = false
                let value = await Task.detached(priority: .utility, operation: read).value
                guard !Task.isCancelled else { return }
                if !requested { publish(value) }
            } while requested
            pending = nil
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
        requested = false
    }
}
