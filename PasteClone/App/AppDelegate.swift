import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var statusBar: StatusBarController?
    @Published var environment: AppEnvironment?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = AppEnvironment()
        env.bootstrap()
        environment = env
        statusBar = StatusBarController(environment: env)
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        environment?.hud.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        environment?.watcher.stop()
    }
}
