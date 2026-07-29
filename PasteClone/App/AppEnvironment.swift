import AppKit
import Foundation
import Observation
import SwiftData

@MainActor
@Observable
final class AppEnvironment {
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
                    interceptor.onCommandV = { [weak stack, weak paster, weak interceptor] in
                        guard let stack, let paster, let interceptor else { return }
                        if let head = stack.popHead() {
                            // Pop head and paste it; pause interception so our injected
                            // ⌘V isn't re-captured by this same tap.
                            Task { @MainActor in
                                interceptor.pauseInterception()
                                await paster.paste(head)
                                interceptor.resumeInterception()
                            }
                        } else {
                            // Stack drained — exit stack mode and let the next paste be normal.
                            interceptor.stop()
                        }
                    }
                    interceptor.start()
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
        NSLog("[PasteClone] bootstrap done, ready; loginItem=\(String(describing: LoginItem.status))")

        // 启动后 3s 起步,把没有缩略图的存量 item 后台补全 —— HUD 卡片墙从此都走 thumbnail 渲染。
        ThumbnailBackfill.scheduleIfNeeded(context: context)
    }
}
