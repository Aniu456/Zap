import AppKit
import Sparkle

@MainActor
final class UpdateController: NSObject, @preconcurrency SPUStandardUserDriverDelegate, NSMenuItemValidation {
    private lazy var driver = UpdateUserDriver(hostBundle: .main, delegate: self)
    private lazy var updater = SPUUpdater(hostBundle: .main, applicationBundle: .main,
                                          userDriver: driver, delegate: nil)
    private var startupError: Error?

    func start() {
        do {
            try updater.start()
            #if DEBUG
            updater.automaticallyChecksForUpdates = false
            #endif
        } catch {
            startupError = error
            driver.showErrorNotice(error)
        }
    }

    @objc func checkForUpdates(_ sender: Any?) {
        if let startupError {
            driver.showErrorNotice(startupError)
        } else if updater.canCheckForUpdates {
            driver.notice.close()
            updater.checkForUpdates()
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        startupError != nil || updater.canCheckForUpdates
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        driver.notice.close()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func standardUserDriverWillFinishUpdateSession() {
        if NSApp.activationPolicy() == .regular { NSApp.setActivationPolicy(.accessory) }
    }
}

/// Sparkle owns checking, download and installation. Terminal messages live in
/// an independent window so Sparkle can immediately retire its progress UI.
@MainActor
final class UpdateUserDriver: SPUStandardUserDriver {
    let notice = NoticePresenter(windowTitle: L10n.updates)

    override func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let error = error as NSError
        var link: (String, URL)?
        if let item = error.userInfo[SPULatestAppcastItemFoundKey] as? SUAppcastItem,
           let rawReason = error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber {
            switch SPUNoUpdateFoundReason(rawValue: rawReason.int32Value) {
            case .onLatestVersion, .onNewerThanLatestVersion:
                if let url = item.fullReleaseNotesURL ?? item.releaseNotesURL { link = ("版本历史", url) }
            case .systemIsTooOld, .systemIsTooNew, .hardwareDoesNotSupportARM64:
                if let url = item.infoURL { link = ("了解更多", url) }
            default: break
            }
        }
        notice.show(error.localizedDescription, detail: error.localizedRecoverySuggestion, link: link)
        acknowledgement()
    }

    override func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        showErrorNotice(error)
        acknowledgement()
    }

    override func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        super.dismissUpdateInstallation()
        if !relaunched { notice.show("一闪已完成更新") }
        acknowledgement()
    }

    func showErrorNotice(_ error: Error) {
        let error = error as NSError
        notice.show(error.localizedDescription, detail: error.localizedRecoverySuggestion)
    }
}
