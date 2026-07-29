import AppKit
import Combine
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let environment: AppEnvironment
    private weak var hud: HUDWindowController?
    private var cancellables = Set<AnyCancellable>()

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
        // 左键弹 HUD，右键 / Control+左键 / 长按弹菜单
        button.target = self
        button.action = #selector(handleButtonClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        refreshButton()
    }

    private func observeStackAndWatcher() {
        // ClipboardWatcher 是 ObservableObject —— 暂停状态变化时刷新
        environment.watcher.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.refreshButton() }
            }
            .store(in: &cancellables)
        // PasteStack 是 @Observable，没有 objectWillChange；在 toggleStack 后手动刷新即可

        // 新条目入库 → 图标闪动
        NotificationCenter.default.publisher(for: .clipboardItemCaptured)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.pulseIcon()
            }
            .store(in: &cancellables)
    }

    private func refreshButton() {
        guard let button = statusItem.button else { return }
        let paused = environment.watcher.isPaused
        let stackOn = environment.stack.isActive

        // Stack 激活 → 实色 paperclip；暂停 → fill 形态；正常 → outline
        let symbol: String
        if stackOn {
            symbol = "doc.on.clipboard.fill"
        } else if paused {
            symbol = "clipboard.fill"  // fallback to doc.on.clipboard.fill if not available
        } else {
            symbol = "doc.on.clipboard"
        }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "PasteClone")
            ?? NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "PasteClone")
        button.image = img

        // Stack 激活时图标变 accent 色（非 template）以示强调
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

    /// 新条目入库时短暂闪动一下（淡出再淡入）
    func pulseIcon() {
        guard let button = statusItem.button else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.08
            button.animator().alphaValue = 0.35
        }, completionHandler: {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                button.animator().alphaValue = 1.0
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
            // 弹菜单：先填充再 popUp
            rebuildContextMenu()
            statusItem.menu = contextMenu
            statusItem.button?.performClick(nil)
            // popUp 关闭后清掉 menu 让左键回到弹 HUD
            DispatchQueue.main.async { [weak self] in
                self?.statusItem.menu = nil
            }
        } else {
            // 左键直接 toggle HUD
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

        menu.addItem(.separator())

        // 3. Pause Paste — 状态条目 + 子菜单 / Resume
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

        // 4. Recent Items 子菜单
        let recentMenu = NSMenuItem(title: "Recent Items", action: nil, keyEquivalent: "")
        recentMenu.submenu = recentItemsSubmenu()
        menu.addItem(recentMenu)

        menu.addItem(.separator())

        // 5. Settings… (⌘,)
        let prefsItem = NSMenuItem(title: "Settings…", action: #selector(openPreferences), keyEquivalent: ",")
        prefsItem.target = self
        menu.addItem(prefsItem)

        // 5. Accessibility 引导（仅在未授权时显示）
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
        environment.hudViewModel.reload()
        let recent = Array(environment.hudViewModel.items.prefix(10))
        if recent.isEmpty {
            let empty = NSMenuItem(title: "No clips yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return menu
        }
        for (idx, item) in recent.enumerated() {
            let title = item.preview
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
        let stack = environment.stack
        let interceptor = environment.stackInterceptor
        if stack.isActive {
            stack.deactivate()
            interceptor.stop()
        } else {
            stack.activate()
            interceptor.onCommandV = { [weak stack, weak interceptor, env = environment] in
                guard let stack else { return }
                if let head = stack.popHead() {
                    Task { @MainActor in
                        interceptor?.pauseInterception()
                        defer { interceptor?.resumeInterception() }
                        await env.paster.paste(head)
                    }
                } else {
                    interceptor?.stop()
                }
            }
            interceptor.start()
        }
        refreshButton()
    }

    @objc private func pause(_ sender: NSMenuItem) {
        guard let duration = sender.representedObject as? PauseDuration else { return }
        environment.watcher.pause(for: duration)
    }

    @objc private func resumePaste() {
        environment.watcher.resumePaste()
    }

    @objc private func pasteRecent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        let items = environment.hudViewModel.items
        guard let item = items.first(where: { $0.id == id }) else { return }
        Task { await environment.paster.paste(item) }
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openPreferences() {
        // SwiftUI Settings { } 在 LSUIElement App 里需要把 activation policy 提到 .regular
        // 才能正常弹窗。弹完之后保持 .regular 直到 settings 关掉再回 .accessory。
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)

        // Wait for activation policy transition to complete before sending the action!
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if #available(macOS 14, *) {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } else {
                NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
            }
            
            // 兜底:asyncAfter 强制找到 Settings 窗口并 makeKeyAndOrderFront
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                var found = false
                for window in NSApp.windows {
                    let title = window.title.lowercased()
                    if title.contains("settings") || title.contains("preferences") || title.contains("pasteclone") {
                        window.makeKeyAndOrderFront(nil)
                        window.center()
                        NSApp.activate(ignoringOtherApps: true)
                        found = true
                    }
                }
                if !found {
                    NSLog("[PasteClone] No settings window found after sendAction")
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
