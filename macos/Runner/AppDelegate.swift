import Cocoa
import FlutterMacOS
import Darwin

@main
class AppDelegate: FlutterAppDelegate {
  override init() {
    // The bundled playback/video stack can receive SIGPIPE when a native
    // media pipe closes during startup. Treat it as a recoverable EPIPE so
    // macOS does not terminate the entire app before the window appears.
    Darwin.signal(SIGPIPE, SIG_IGN)
    super.init()
  }

  @IBAction func showPreferences(_ sender: Any?) {
    (mainFlutterWindow as? MainFlutterWindow)?.openSettingsFromMenu()
  }

  @IBAction func showSearch(_ sender: Any?) {
    (mainFlutterWindow as? MainFlutterWindow)?.openSearchFromMenu()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    // The detached PiP remains visible while the main Yureru window is behind
    // other apps. Reopening from the Dock should always bring the main player
    // forward instead of treating the PiP child as the app's only window.
    guard let mainWindow = sender.windows.compactMap({ $0 as? MainFlutterWindow }).first else {
      return false
    }
    if mainWindow.isMiniaturized {
      mainWindow.deminiaturize(nil)
    }
    sender.activate(ignoringOtherApps: true)
    mainWindow.makeKeyAndOrderFront(nil)
    return true
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard let window = sender.windows.compactMap({ $0 as? MainFlutterWindow }).first else {
      return .terminateNow
    }
    window.prepareForTermination {
      sender.reply(toApplicationShouldTerminate: true)
    }
    return .terminateLater
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
