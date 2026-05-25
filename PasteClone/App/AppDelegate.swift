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
        // What's New：小/大版本升级时弹一次，patch 升级不弹
        if WhatsNewState.shouldShow() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.presentWhatsNew()
                WhatsNewState.markShown()
            }
        } else {
            WhatsNewState.markShown()
        }
    }

    private var whatsNewWindow: NSWindow?
    private func presentWhatsNew() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        let view = NSHostingView(rootView: WhatsNewScene(version: WhatsNewState.currentVersion))
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.contentView = view
        win.title = "What's New"
        win.isReleasedWhenClosed = false
        win.center()
        win.makeKeyAndOrderFront(nil)
        whatsNewWindow = win
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        environment?.hud.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        environment?.watcher.stop()
    }
}
