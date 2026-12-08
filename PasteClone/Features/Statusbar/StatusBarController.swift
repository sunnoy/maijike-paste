import AppKit
import Combine
import Observation
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let environment: AppEnvironment
    private weak var hud: HUDWindowController?
    private var cancellables = Set<AnyCancellable>()
    private var isObservingStack = false

    private let contextMenu = NSMenu()

    init(environment: AppEnvironment) {
        self.environment = environment
        self.hud = environment.hud
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        configureButton()
        configureContextMenu()
        observeVisibility()
        observeStackAndWatcher()
    }

    private func observeVisibility() {
        AppSettings.shared.$showMenuBar
            .receive(on: DispatchQueue.main)
            .sink { [weak self] visible in
                self?.statusItem.isVisible = visible
            }
            .store(in: &cancellables)
    }

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleButtonClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        refreshButton()
    }

    private func observeStackAndWatcher() {
        environment.watcher.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.refreshButton() }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .clipboardItemCaptured)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.pulseIcon()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .localStoreDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshButton()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .localStoreDidReset)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshButton()
            }
            .store(in: &cancellables)

        startStackObservation()
    }

    private func startStackObservation() {
        guard !isObservingStack else { return }
        isObservingStack = true
        scheduleStackObservation()
    }

    private func scheduleStackObservation() {
        guard isObservingStack else { return }
        withObservationTracking {
            _ = environment.stack.isActive
            _ = environment.stack.items.count
            _ = environment.stack.canUndo
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingStack else { return }
                self.refreshButton()
                self.scheduleStackObservation()
            }
        }
    }

    private func refreshButton() {
        guard let button = statusItem.button else { return }
        let paused = environment.watcher.isPaused
        let stackOn = environment.stack.isActive

        let symbol: String
        if stackOn {
            symbol = "doc.on.clipboard.fill"
        } else if paused {
            symbol = "clipboard.fill"
        } else {
            symbol = "doc.on.clipboard"
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "PasteClone")
            ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "PasteClone")
        button.image = img

        if stackOn {
            button.image?.isTemplate = false
            button.contentTintColor = NSColor.controlAccentColor
        } else {
            button.image?.isTemplate = true
            button.contentTintColor = nil
        }

        if stackOn {
            button.toolTip = "PasteClone — Paste Stack active (\(environment.stack.count))"
        } else if paused {
            button.toolTip = "PasteClone — Paused"
        } else {
            button.toolTip = "PasteClone"
        }
    }

    func pulseIcon() {
        guard let button = statusItem.button else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            button.animator().alphaValue = 0.35
        }, completionHandler: {
            Task { @MainActor in
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.18
                    button.animator().alphaValue = 1.0
                }
            }
        })
    }

    private func configureContextMenu() {
        contextMenu.delegate = self
        contextMenu.autoenablesItems = false
    }

    @objc private func handleButtonClick(_ sender: Any?) {
        let event = NSApp.currentEvent
        let rightClick = event?.type == .rightMouseUp
        let ctrlHeld = event?.modifierFlags.contains(.control) == true
        if rightClick || ctrlHeld {
            rebuildContextMenu()
            statusItem.menu = contextMenu
            statusItem.button?.performClick(nil)
            DispatchQueue.main.async { [weak self] in
                self?.statusItem.menu = nil
            }
        } else {
            hud?.toggle()
        }
    }

    private func rebuildContextMenu() {
        menuNeedsUpdate(contextMenu)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // 1. Show Paste (⇧⌘V)
        let showItem = NSMenuItem(title: "Show Paste", action: #selector(showHUD), keyEquivalent: "v")
        showItem.keyEquivalentModifierMask = [.shift, .command]
        showItem.target = self
        menu.addItem(showItem)

        // 2. Paste Stack (⇧⌘C)
        let stack = environment.stack
        let stackTitle = stack.isActive
            ? "Stop Paste Stack (\(stack.count))"
            : "Start Paste Stack"
        let stackItem = NSMenuItem(title: stackTitle, action: #selector(toggleStack), keyEquivalent: "c")
        stackItem.keyEquivalentModifierMask = [.shift, .command]
        stackItem.target = self
        menu.addItem(stackItem)

        if stack.isActive && !stack.items.isEmpty {
            let pasteAllItem = NSMenuItem(
                title: "Paste All from Stack (\(stack.count))",
                action: #selector(pasteAllFromStack),
                keyEquivalent: "v"
            )
            pasteAllItem.keyEquivalentModifierMask = [.control, .option, .command]
            pasteAllItem.target = self
            menu.addItem(pasteAllItem)
        }

        if stack.canUndo {
            let undoStackItem = NSMenuItem(
                title: "Undo Paste Stack",
                action: #selector(undoStack),
                keyEquivalent: ""
            )
            undoStackItem.target = self
            menu.addItem(undoStackItem)
        }

        menu.addItem(.separator())

        // 3. Pause Paste
        if environment.watcher.isPaused {
            let pausedLabel = NSMenuItem(title: pauseStateText(), action: nil, keyEquivalent: "")
            pausedLabel.isEnabled = false
            menu.addItem(pausedLabel)
            let resume = NSMenuItem(title: "Resume Paste", action: #selector(resumePaste), keyEquivalent: "")
            resume.target = self
            menu.addItem(resume)
        } else {
            let pauseMenu = NSMenuItem(title: "Pause Paste", action: nil, keyEquivalent: "")
            pauseMenu.submenu = pauseSubmenu()
            menu.addItem(pauseMenu)
        }

        menu.addItem(.separator())

        // 4. Recent Items
        let recentMenu = NSMenuItem(title: "Recent Items", action: nil, keyEquivalent: "")
        recentMenu.submenu = recentItemsSubmenu()
        menu.addItem(recentMenu)

        menu.addItem(.separator())

        // 5. Settings… (⌘,)
        let prefsItem = NSMenuItem(title: "Settings…", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        if !AXTrust.isTrusted {
            let axItem = NSMenuItem(
                title: "Grant Accessibility Access…",
                action: #selector(grantAX),
                keyEquivalent: ""
            )
            axItem.target = self
            menu.addItem(axItem)
        }

        menu.addItem(.separator())

        // 6. About
        let about = NSMenuItem(title: "About PasteClone", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        // 7. Quit
        let quit = NSMenuItem(title: "Quit PasteClone", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        refreshButton()
    }

    private func recentItemsSubmenu() -> NSMenu {
        let menu = NSMenu()
        let recent = environment.store.fetchItems(limit: 10)
        if recent.isEmpty {
            let empty = NSMenuItem(title: "No clips yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return menu
        }
        for (idx, item) in recent.enumerated() {
            let displaySource = environment.hudViewModel.isPrivacyMasked(item)
                ? "Private item"
                : item.preview
            let title = displaySource
                .replacingOccurrences(of: "\n", with: " ")
                .prefix(60)
            let mi = NSMenuItem(
                title: "\(idx + 1). \(title)",
                action: #selector(pasteRecent(_:)),
                keyEquivalent: idx < 9 ? "\(idx + 1)" : ""
            )
            mi.keyEquivalentModifierMask = [.command]
            mi.target = self
            mi.representedObject = item.id
            menu.addItem(mi)
        }
        return menu
    }

    private func pauseSubmenu() -> NSMenu {
        let menu = NSMenu()
        for (label, duration) in [
            ("Pause indefinitely", PauseDuration.indefinite),
            ("Pause for 5 minutes", .fiveMinutes),
            ("Pause for 15 minutes", .fifteenMinutes),
            ("Pause for 30 minutes", .thirtyMinutes),
            ("Pause for 1 hour", .oneHour),
        ] {
            let item = NSMenuItem(title: label, action: #selector(pause(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = duration
            menu.addItem(item)
        }
        return menu
    }

    private func pauseStateText() -> String {
        switch environment.watcher.pauseState {
        case .running:
            return "Paste Resumed"
        case .paused(let until):
            if let until {
                let fmt = DateFormatter()
                fmt.dateStyle = .none
                fmt.timeStyle = .short
                return "Paused until \(fmt.string(from: until))"
            }
            return "Paste Paused"
        }
    }

    // MARK: - Actions

    @objc private func showHUD() { hud?.toggle() }

    @objc private func toggleStack() {
        environment.togglePasteStack()
        refreshButton()
    }

    @objc private func pasteAllFromStack() {
        Task { await environment.pasteAllFromStack() }
    }

    @objc private func undoStack() {
        environment.undoPasteStack()
    }

    @objc private func pause(_ sender: NSMenuItem) {
        guard let duration = sender.representedObject as? PauseDuration else { return }
        environment.watcher.pause(for: duration)
    }

    @objc private func resumePaste() {
        environment.watcher.resumePaste()
    }

    @objc private func pasteRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let item = environment.store.fetchItem(id: id) else { return }
        Task { await environment.paster.paste(item) }
    }

    @objc private func showAbout() {
        ActivationPolicyCoordinator.shared.promoteToRegular()
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func openPreferences() {
        ActivationPolicyCoordinator.shared.promoteToRegular()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if #available(macOS 14, *) {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } else {
                NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                for window in NSApp.windows {
                    let title = window.title.lowercased()
                    if title.contains("settings") || title.contains("preferences") || title.contains("pasteclone") {
                        window.makeKeyAndOrderFront(nil)
                        window.center()
                        NSApp.activate(ignoringOtherApps: true)
                    }
                }
            }
        }
    }

    @objc private func grantAX() {
        AXTrust.requestIfNeeded(prompt: true)
        AXTrust.openSystemSettings()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
