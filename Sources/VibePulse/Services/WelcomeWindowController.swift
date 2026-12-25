import AppKit
import SwiftUI

final class WelcomeWindowController: NSObject, NSWindowDelegate {
  private var window: NSWindow?
  private var onClose: (() -> Void)?

  func show(model: AppModel, onClose: @escaping () -> Void) {
    self.onClose = onClose
    if window == nil {
      let hostingController = NSHostingController(
        rootView: WelcomeView { [weak self] in
          self?.window?.close()
        }.environmentObject(model))
      let window = NSWindow(contentViewController: hostingController)
      window.title = "Welcome"
      window.styleMask = [.titled, .closable]
      window.setContentSize(NSSize(width: 380, height: 320))
      window.isReleasedWhenClosed = false
      window.delegate = self
      window.center()
      self.window = window
    }

    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    onClose?()
  }
}
