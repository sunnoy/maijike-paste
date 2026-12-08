import AppKit
import Foundation
import Observation
import os
import SwiftData

@MainActor
@Observable
final class AppEnvironment {
    private let log = Logger(subsystem: "com.research.pasteclone", category: "AppEnvironment")
    private var notificationObservers: [NSObjectProtocol] = []

    let container: ModelContainer
    let context: ModelContext
    let excludes: ExcludeRuleStore
    let privacy: PrivacySettings
    let watcher: ClipboardWatcher
    let paster: Paster
    let hud: HUDWindowController
    let hotkeys: HotkeyCenter
    let sync: SyncCoordinator
    let sharing: PinboardSharingCoordinator
    let stack: PasteStack
    let stackInterceptor: CommandVInterceptor
    let storeChange: StoreChangePublisher
    let hudViewModel: HUDViewModel
    let autoBackup: AutoBackupCoordinator

    init() {
        let container = SharedModelContainer.shared
        self.container = container
        let context = ModelContext(container)
        self.context = context
        SharedModelContainer.seedIfNeeded(context: context)

        let excludes = ExcludeRuleStore()
        self.excludes = excludes
        let privacy = PrivacySettings.shared
        self.privacy = privacy

        let watcher = ClipboardWatcher(context: context, excludes: excludes, privacy: privacy)
        self.watcher = watcher

        let stack = PasteStack()
        self.stack = stack
        let interceptor = CommandVInterceptor()
        self.stackInterceptor = interceptor

        let paster = Paster(watcher: watcher, interceptor: interceptor)
        self.paster = paster

        let storeChange = StoreChangePublisher()
        self.storeChange = storeChange

        let viewModel = HUDViewModel(context: context)
        self.hudViewModel = viewModel

        let hud = HUDWindowController(viewModel: viewModel, paster: paster)
        self.hud = hud

        paster.onDidPaste = { [weak viewModel] id in
            guard let viewModel else { return }
            if let item = viewModel.items.first(where: { $0.id == id }) {
                item.lastUsedAt = .now
                try? item.modelContext?.save()
                viewModel.reload()
            }
        }

        let sync = SyncCoordinator()
        self.sync = sync
        let sharing = PinboardSharingCoordinator()
        self.sharing = sharing

        let hotkeys = HotkeyCenter(
            hud: hud,
            paster: paster,
            stack: stack,
            pasteLatestPlain: { [weak hud] in await hud?.pasteLatestPlain() },
            toggleStack: { [weak stack, weak interceptor, weak paster] in
                guard let stack, let interceptor else { return }
                if stack.isActive {
                    stack.deactivate()
                    interceptor.stop()
                } else {
                    stack.activate()
                    interceptor.onCommandVIntercept = { [weak stack, weak paster, weak interceptor] in
                        MainActor.assumeIsolated {
                            guard let stack, let paster, let interceptor else { return false }
                            guard let head = stack.popHead() else {
                                // Stack is empty — exit stack mode and pass user's ⌘V through.
                                stack.deactivate()
                                interceptor.stop()
                                return false
                            }
                            let payload = PastePayload(head)
                            if !stack.isActive {
                                // Last item popped — stop intercepting immediately.
                                interceptor.stop()
                            }
                            // Pause interception while pasting so our injected ⌘V isn't re-captured.
                            Task { @MainActor in
                                interceptor.pauseInterception()
                                defer { interceptor.resumeInterception() }
                                await paster.paste(payload)
                            }
                            return true
                        }
                    }
                    if !interceptor.start() {
                        stack.deactivate()
                        AppSettings.shared.playErrorSound()
                        Logger(subsystem: "com.research.pasteclone", category: "AppEnvironment")
                            .error("Failed to start CommandVInterceptor — Accessibility permission may be missing")
                    }
                }
            },
            cyclePinboard: { [weak viewModel] forward in
                viewModel?.cyclePinboard(forward: forward)
            }
        )
        self.hotkeys = hotkeys

        // Route new captures into Paste Stack while it's active.
        watcher.stackHandler = { [weak stack] item in
            stack?.append(item)
        }

        self.autoBackup = AutoBackupCoordinator(context: context)
    }

    func bootstrap() {
        _ = AppSettings.shared  // Boot the observer.
        LoginItem.syncWithUserDefaults()
        watcher.start()
        hotkeys.register()
        // 不主动 prompt 系统对话框 —— 已授权用户每次启动都被打扰；
        // 未授权时由 Onboarding / Settings 里的入口引导用户主动开启。
        HistoryPruner.prune(context: context)
        autoBackup.start()

        wireHUDNotifications()

        #if DEBUG
        // 调试入口：外部可通过 distributed notification 唤起 HUD
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.research.pasteclone.showHUD"),
            object: nil,
            queue: .main
        ) { [weak hud] _ in
            NSLog("[PasteClone] showHUD notification received")
            Task { @MainActor in hud?.show() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.research.pasteclone.pasteSelection"),
            object: nil,
            queue: .main
        ) { [weak hud] _ in
            NSLog("[PasteClone] pasteSelection notification received")
            Task { @MainActor in await hud?.pasteSelection() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.research.pasteclone.openPrefs"),
            object: nil,
            queue: .main
        ) { _ in
            NSLog("[PasteClone] openPrefs notification received")
            Task { @MainActor in
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
                NSApp.activate(ignoringOtherApps: true)
                try? await Task.sleep(for: .milliseconds(200))
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
        }
        #endif

        log.info("bootstrap done, ready; loginItem=\(String(describing: LoginItem.status), privacy: .public)")

        // 启动后 3s 起步,把没有缩略图的存量 item 后台补全 —— HUD 卡片墙从此都走 thumbnail 渲染。
        ThumbnailBackfill.scheduleIfNeeded(context: context)
    }

    private func resolveItem(id: UUID) -> ClipboardItem? {
        if let item = hudViewModel.items.first(where: { $0.id == id }) {
            return item
        }
        let desc = FetchDescriptor<ClipboardItem>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(desc).first
    }

    private func wireHUDNotifications() {
        let nc = NotificationCenter.default

        notificationObservers.append(
            nc.addObserver(forName: Notification.Name("PasteClone.pasteAsPlain"), object: nil, queue: .main) { [weak self] note in
                guard let id = note.object as? UUID else { return }
                Task { @MainActor [weak self] in
                    guard let self, let item = self.resolveItem(id: id) else { return }
                    await self.hud.pasteItem(item, asPlainText: true)
                }
            }
        )

        notificationObservers.append(
            nc.addObserver(forName: Notification.Name("PasteClone.copyItem"), object: nil, queue: .main) { [weak self] note in
                guard let id = note.object as? UUID else { return }
                Task { @MainActor [weak self] in
                    guard let self, let item = self.resolveItem(id: id) else { return }
                    self.paster.copy(item, asPlainText: false)
                    self.hudViewModel.reload()
                    self.hud.dismiss()
                }
            }
        )

        notificationObservers.append(
            nc.addObserver(forName: Notification.Name("PasteClone.copyAsPlain"), object: nil, queue: .main) { [weak self] note in
                guard let id = note.object as? UUID else { return }
                Task { @MainActor [weak self] in
                    guard let self, let item = self.resolveItem(id: id) else { return }
                    self.paster.copy(item, asPlainText: true)
                    self.hudViewModel.reload()
                    self.hud.dismiss()
                }
            }
        )

        notificationObservers.append(
            nc.addObserver(forName: Notification.Name("PasteClone.shareItem"), object: nil, queue: .main) { [weak self] note in
                guard let id = note.object as? UUID else { return }
                Task { @MainActor [weak self] in
                    guard let self, let item = self.resolveItem(id: id) else { return }
                    self.share(item)
                }
            }
        )

        notificationObservers.append(
            nc.addObserver(forName: Notification.Name("PasteClone.togglePause"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.watcher.isPaused {
                        self.watcher.resumePaste()
                    } else {
                        self.watcher.pause(for: .indefinite)
                    }
                }
            }
        )
    }

    private func share(_ item: ClipboardItem) {
        let shareItems: [Any]
        if !item.fileBookmarks.isEmpty {
            let urls = item.fileBookmarks.compactMap { bookmark -> URL? in
                var stale = false
                return try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            }
            shareItems = urls.isEmpty ? [item.plainText ?? item.preview] : urls
        } else if let imageData = item.imageFullData ?? item.imageData,
                  let image = NSImage(data: imageData) {
            shareItems = [image]
        } else if let urlString = item.webURLString, let url = URL(string: urlString) {
            shareItems = [url]
        } else {
            shareItems = [item.plainText ?? item.preview]
        }

        let picker = NSSharingServicePicker(items: shareItems)
        if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }),
           let view = window.contentView {
            let screenPoint = NSEvent.mouseLocation
            let windowPoint = window.convertPoint(fromScreen: screenPoint)
            let viewPoint = view.convert(windowPoint, from: nil)
            let anchor = view.bounds.contains(viewPoint)
                ? CGRect(origin: viewPoint, size: CGSize(width: 1, height: 1))
                : CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            picker.show(relativeTo: anchor, of: view, preferredEdge: .minY)
        }
    }
}
