import AppKit
import Foundation
import Sparkle

/// An update Sparkle found that the menu offers to the user.
enum PendingUpdate: Equatable {
  /// Found but not shown yet. Opening it shows Sparkle's update window.
  case available(version: String)
  /// Downloaded. Sparkle installs it when VibePulse quits or restarts.
  case readyToInstall(version: String)

  var version: String {
    switch self {
    case .available(let version), .readyToInstall(let version):
      return version
    }
  }
}

final class UpdaterController: NSObject, ObservableObject {
  @Published private(set) var pendingUpdate: PendingUpdate?

  // Only packaged builds carry a Sparkle feed. Dev builds (`swift run`) have no
  // Info.plist, and starting Sparkle there raises an error alert on every launch.
  private var controller: SPUStandardUpdaterController?
  private var installAndRelaunch: (() -> Void)?

  override init() {
    super.init()
    guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else {
      return
    }
    let controller = SPUStandardUpdaterController(
      startingUpdater: true,
      updaterDelegate: self,
      userDriverDelegate: self
    )
    if controller.updater.automaticallyChecksForUpdates {
      controller.updater.checkForUpdatesInBackground()
    }
    self.controller = controller
  }

  var isAvailable: Bool { controller != nil }

  var canCheckForUpdates: Bool {
    controller?.updater.canCheckForUpdates ?? false
  }

  func checkForUpdates() {
    // VibePulse runs without a Dock icon, so macOS never brings it forward on
    // its own. Without this, Sparkle's windows open behind the frontmost app.
    Self.bringToFront()
    controller?.checkForUpdates(nil)
  }

  func installPendingUpdate() {
    switch pendingUpdate {
    case .readyToInstall:
      installAndRelaunch?()
    case .available, nil:
      checkForUpdates()
    }
  }

  fileprivate static func bringToFront() {
    if #available(macOS 14.0, *) {
      NSApplication.shared.activate()
    } else {
      NSApplication.shared.activate(ignoringOtherApps: true)
    }
  }
}

extension UpdaterController: SPUUpdaterDelegate {
  // Sparkle downloads updates in the background and installs them on quit.
  // VibePulse lives in the menu bar and rarely quits, so take over the install
  // and let the menu offer a restart instead.
  func updater(
    _ updater: SPUUpdater,
    willInstallUpdateOnQuit item: SUAppcastItem,
    immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
  ) -> Bool {
    installAndRelaunch = immediateInstallHandler
    pendingUpdate = .readyToInstall(version: item.displayVersionString)
    return true
  }

  // Sparkle keeps the update session open while a downloaded update waits, so
  // the session only ends here if the install was dropped, for example when
  // the installer helper exits. The saved install action then does nothing,
  // and the menu should offer "Check for Updates…" again.
  func updater(
    _ updater: SPUUpdater,
    didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
    error: Error?
  ) {
    guard case .readyToInstall = pendingUpdate else { return }
    installAndRelaunch = nil
    pendingUpdate = nil
  }
}

extension UpdaterController: SPUStandardUserDriverDelegate {
  var supportsGentleScheduledUpdateReminders: Bool { true }

  // Sparkle shows scheduled updates for background apps behind other windows
  // unless it can take immediate focus. In that case the menu shows the update.
  func standardUserDriverShouldHandleShowingScheduledUpdate(
    _ update: SUAppcastItem,
    andInImmediateFocus immediateFocus: Bool
  ) -> Bool {
    immediateFocus
  }

  func standardUserDriverWillHandleShowingUpdate(
    _ handleShowingUpdate: Bool,
    forUpdate update: SUAppcastItem,
    state: SPUUserUpdateState
  ) {
    guard handleShowingUpdate else {
      pendingUpdate = .available(version: update.displayVersionString)
      return
    }
    // Give VibePulse a Dock icon while Sparkle's window is open so the window
    // comes to the front and can be found again with Command-Tab.
    NSApplication.shared.setActivationPolicy(.regular)
    Self.bringToFront()
  }

  func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
    if case .available = pendingUpdate {
      pendingUpdate = nil
    }
  }

  func standardUserDriverWillFinishUpdateSession() {
    if case .available = pendingUpdate {
      pendingUpdate = nil
    }
    // Sparkle calls this before it closes its window. Dropping the Dock icon
    // while that window is still open does not take effect.
    DispatchQueue.main.async {
      NSApplication.shared.setActivationPolicy(.accessory)
    }
  }
}
