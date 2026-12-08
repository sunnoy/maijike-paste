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
        ActivationPolicyCoordinator.shared.installIfNeeded()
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
        ActivationPolicyCoordinator.shared.promoteToRegular()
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
        environment?.stackInterceptor.stop()
    }
}

/// Manages switching NSApp between `.accessory` (no Dock icon) and `.regular`
/// when Settings, About, What's New, or Onboarding windows are shown, automatically
/// reverting to `.accessory` once no regular windows remain visible.
@MainActor
final class ActivationPolicyCoordinator {
    static let shared = ActivationPolicyCoordinator()
    nonisolated(unsafe) private var closeObserver: (any NSObjectProtocol)?

    private init() {}

    func installIfNeeded() {
        guard closeObserver == nil else { return }
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let closingWindow = note.object as? NSWindow
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                self?.revertToAccessoryIfNoRegularWindows(excluding: closingWindow)
            }
        }
    }

    func promoteToRegular() {
        installIfNeeded()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func revertToAccessoryIfNoRegularWindows(excluding closingWindow: NSWindow? = nil) {
        guard NSApp.activationPolicy() == .regular else { return }
        let hasVisibleRegularWindow = NSApp.windows.contains { win in
            guard win !== closingWindow, win.isVisible else { return false }
            if win is HUDPanel || win.styleMask.contains(.nonactivatingPanel) { return false }
            if win.level != .normal { return false }
            if !win.styleMask.contains(.titled) { return false }
            let className = String(describing: type(of: win))
            if className.contains("StatusBar") || className.contains("Popover") || className.contains("Tooltip") {
                return false
            }
            return true
        }
        if !hasVisibleRegularWindow {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    deinit {
        if let closeObserver {
            NotificationCenter.default.removeObserver(closeObserver)
        }
    }
}
