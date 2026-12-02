import Sparkle
import XCTest

@testable import VibePulse

final class UpdaterControllerTests: XCTestCase {
  func testDownloadedUpdateWaitsForTheUserToRestart() throws {
    let updaterController = UpdaterController()
    var installs = 0
    let handled = (updaterController as SPUUpdaterDelegate).updater?(
      makeUpdater(),
      willInstallUpdateOnQuit: try appcastItem(version: "0.10.5"),
      immediateInstallationBlock: { installs += 1 })

    XCTAssertEqual(handled, true, "Sparkle must leave the install to the menu")
    XCTAssertEqual(updaterController.pendingUpdate, .readyToInstall(version: "0.10.5"))
    XCTAssertEqual(installs, 0)

    updaterController.installPendingUpdate()

    XCTAssertEqual(installs, 1)
  }

  func testDownloadedUpdateStaysOfferedAfterSparkleSessionEnds() throws {
    let updaterController = UpdaterController()
    let delegate: SPUUpdaterDelegate & SPUStandardUserDriverDelegate = updaterController
    _ = delegate.updater?(
      makeUpdater(),
      willInstallUpdateOnQuit: try appcastItem(version: "0.10.5"),
      immediateInstallationBlock: {})

    delegate.standardUserDriverDidReceiveUserAttention?(
      forUpdate: try appcastItem(version: "0.10.5"))
    delegate.standardUserDriverWillFinishUpdateSession?()

    XCTAssertEqual(updaterController.pendingUpdate, .readyToInstall(version: "0.10.5"))
  }

  func testAbortedInstallStopsOfferingRestart() throws {
    let updaterController = UpdaterController()
    let delegate: SPUUpdaterDelegate = updaterController
    let updater = makeUpdater()
    var installs = 0
    _ = delegate.updater?(
      updater,
      willInstallUpdateOnQuit: try appcastItem(version: "0.10.5"),
      immediateInstallationBlock: { installs += 1 })

    delegate.updater?(
      updater, didFinishUpdateCycleFor: .updatesInBackground,
      error: NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationError.rawValue)))

    XCTAssertNil(updaterController.pendingUpdate)
    updaterController.installPendingUpdate()
    XCTAssertEqual(installs, 0, "Sparkle dropped the install, so the old handler must not run")
  }

  func testScheduledUpdateWithoutFocusIsLeftToTheMenu() throws {
    let delegate: SPUStandardUserDriverDelegate = UpdaterController()
    let update = try appcastItem(version: "0.10.5")

    XCTAssertEqual(delegate.supportsGentleScheduledUpdateReminders, true)
    XCTAssertEqual(
      delegate.standardUserDriverShouldHandleShowingScheduledUpdate?(
        update, andInImmediateFocus: false),
      false)
    XCTAssertEqual(
      delegate.standardUserDriverShouldHandleShowingScheduledUpdate?(
        update, andInImmediateFocus: true),
      true)
  }

  private func makeUpdater() -> SPUUpdater {
    SPUUpdater(
      hostBundle: .main, applicationBundle: .main,
      userDriver: SPUStandardUserDriver(hostBundle: .main, delegate: nil), delegate: nil)
  }
}

// Sparkle deprecates this initializer for app use. Tests need an appcast item
// without parsing a feed; calling it through a protocol keeps the warning out.
private protocol AppcastItemMaking {
  static func item(version: String) -> SUAppcastItem?
}

private enum AppcastItemMaker: AppcastItemMaking {
  @available(*, deprecated)
  static func item(version: String) -> SUAppcastItem? {
    SUAppcastItem(dictionary: [
      "sparkle:version": version,
      "sparkle:shortVersionString": version,
      "enclosure": [
        "url": "https://example.com/VibePulse-\(version).dmg",
        "length": "1",
        "type": "application/octet-stream",
      ],
    ])
  }
}

private func appcastItem(version: String) throws -> SUAppcastItem {
  try XCTUnwrap(makeItem(AppcastItemMaker.self, version: version))
}

private func makeItem<Maker: AppcastItemMaking>(_ maker: Maker.Type, version: String)
  -> SUAppcastItem?
{
  maker.item(version: version)
}
