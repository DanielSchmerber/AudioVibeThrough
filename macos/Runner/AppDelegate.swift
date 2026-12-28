import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // Without this, App Nap slows down discovery and streaming while the window
  // is hidden. The Mac may still go to sleep when nothing is streaming.
  private let activity = ProcessInfo.processInfo.beginActivity(
    options: .userInitiatedAllowingIdleSystemSleep, reason: "Reachable for audio streaming")

  // Closing the window keeps the app in the menu bar; Dart decides when to quit.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  // Clicking the Dock icon brings a hidden window back.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      mainFlutterWindow?.makeKeyAndOrderFront(self)
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
