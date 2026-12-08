import AppKit
import Foundation
import Observation
import os

@MainActor
@Observable
final class AppEnvironment {
    private let log = Logger(subsystem: "com.research.pasteclone", category: "AppEnvironment")
    private var notificationObservers: [any NSObjectProtocol] = []

    let store: LocalStore
    let excludes: ExcludeRuleStore
    let privacy: PrivacySettings
    let watcher: ClipboardWatcher
    let paster: Paster
    let hud: HUDWindowController
    let hotkeys: HotkeyCenter
    let stack: PasteStack
    let stackInterceptor: CommandVInterceptor
    let stackPanel: PasteStackWindowController
    let hudViewModel: HUDViewModel

    private final class ActionBridge: @unchecked Sendable {
        var onPasteLatestPlain: () async -> Void = {}
        var onToggleStack: () -> Void = {}
        var onPasteAllStack: () async -> Void = {}
        var onUndoStack: () -> Void = {}
        var onCyclePinboard: (Bool) -> Void = { _ in }
    }

    private let bridge = ActionBridge()
    private var isObservingStack = false

    init(store: LocalStore = .shared) {
        self.store = store
        store.seedIfNeeded()

        let excludes = ExcludeRuleStore()
        self.excludes = excludes
        let privacy = PrivacySettings.shared
        self.privacy = privacy

        let watcher = ClipboardWatcher(store: store, excludes: excludes, privacy: privacy)
        self.watcher = watcher

        let stack = PasteStack()
        self.stack = stack
        let interceptor = CommandVInterceptor()
        self.stackInterceptor = interceptor

        let paster = Paster(watcher: watcher, interceptor: interceptor, store: store)
        self.paster = paster

        let viewModel = HUDViewModel(store: store)
        self.hudViewModel = viewModel

        let hud = HUDWindowController(viewModel: viewModel, paster: paster)
        self.hud = hud

        let actionBridge = self.bridge
        self.stackPanel = PasteStackWindowController(
            stack: stack,
            paster: paster,
            store: store,
            onPasteAll: { await actionBridge.onPasteAllStack() },
            onUndo: { actionBridge.onUndoStack() }
        )

        self.hotkeys = HotkeyCenter(
            hud: hud,
            paster: paster,
            stack: stack,
            pasteLatestPlain: { await actionBridge.onPasteLatestPlain() },
            toggleStack: { actionBridge.onToggleStack() },
            pasteAllStack: { await actionBridge.onPasteAllStack() },
            cyclePinboard: { forward in actionBridge.onCyclePinboard(forward) }
        )

        actionBridge.onPasteLatestPlain = { [weak self] in
            await self?.hud.pasteLatestPlain()
        }
        actionBridge.onToggleStack = { [weak self] in
            self?.handlePasteStackShortcut()
        }
        actionBridge.onPasteAllStack = { [weak self] in
            await self?.pasteAllFromStack()
        }
        actionBridge.onUndoStack = { [weak self] in
            self?.undoPasteStack()
        }
        actionBridge.onCyclePinboard = { [weak viewModel] forward in
            viewModel?.cyclePinboard(forward: forward)
        }

        hud.onBeforeShow = { [weak watcher] in
            watcher?.pollOnce(synchronousCommit: true)
        }
        hud.onShow = { [weak watcher] in
            _ = watcher?.evaluatePollingTier(isHUDVisible: true)
        }
        hud.onDismiss = { [weak watcher] in
            _ = watcher?.evaluatePollingTier(isHUDVisible: false)
        }

        watcher.isStackActiveProvider = { [weak stack] in
            stack?.isActive == true
        }
        watcher.isHUDVisibleProvider = { [weak hud] in
            hud?.window?.isVisible == true
        }
        watcher.stackHandler = { [weak stack] item in
            stack?.append(item)
        }

        paster.onDidPaste = { [weak store, weak viewModel] id in
            try? store?.touchItem(id: id)
            viewModel?.reload()
        }

        startStackObservation()
    }

    private func startStackObservation() {
        guard !isObservingStack else { return }
        isObservingStack = true
        observeNextStackState()
    }

    private func observeNextStackState() {
        guard isObservingStack else { return }
        withObservationTracking {
            _ = stack.isActive
            _ = stack.canUndo
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingStack else { return }
                if !self.stack.isActive {
                    self.stackInterceptor.stop()
                }
                if !self.stack.isActive && !self.stack.canUndo {
                    self.stackPanel.hide()
                }
                _ = self.watcher.evaluatePollingTier()
                self.observeNextStackState()
            }
        }
    }

    func bootstrap() {
        _ = AppSettings.shared
        LoginItem.syncWithUserDefaults()
        watcher.start()
        hotkeys.register()
        HistoryPruner.prune(store: store)

        wireHUDNotifications()
        wireStoreNotifications()

        #if DEBUG
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.research.pasteclone.showHUD"),
            object: nil,
            queue: .main
        ) { [weak hud] _ in
            Task { @MainActor in hud?.show() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.research.pasteclone.pasteSelection"),
            object: nil,
            queue: .main
        ) { [weak hud] _ in
            Task { @MainActor in await hud?.pasteSelection() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.research.pasteclone.openPrefs"),
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                ActivationPolicyCoordinator.shared.promoteToRegular()
                try? await Task.sleep(for: .milliseconds(200))
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
        }
        #endif

        log.info("bootstrap done, ready; loginItem=\(String(describing: LoginItem.status), privacy: .public)")
        ThumbnailBackfill.scheduleIfNeeded(store: store)
    }

    // MARK: - Unified Paste Stack 2.0 Coordination

    func handlePasteStackShortcut() {
        if hud.window?.isVisible == true && !hudViewModel.multiSelection.isEmpty {
            let selected = hudViewModel.orderedMultiSelection()
            if !selected.isEmpty {
                activatePasteStack(with: selected)
                hudViewModel.clearMultiSelection()
                hud.dismiss()
                return
            }
        }
        togglePasteStack()
    }

    func togglePasteStack() {
        if stack.isActive {
            stack.deactivate()
            stackInterceptor.stop()
            syncStackPanelVisibility()
            _ = watcher.evaluatePollingTier()
        } else {
            activatePasteStack(with: [])
        }
    }

    func activatePasteStack(with items: [ClipboardItem]) {
        stack.activate(with: items)
        if !armStackInterceptor() {
            stack.deactivate()
            stackPanel.hide()
            AppSettings.shared.playErrorSound()
            log.error("Failed to start CommandVInterceptor — Accessibility permission may be missing")
            return
        }
        stackPanel.show()
        _ = watcher.evaluatePollingTier()
    }

    func undoPasteStack() {
        guard stack.undo() else { return }
        if stack.isActive {
            if !armStackInterceptor() {
                AppSettings.shared.playErrorSound()
            }
        }
        syncStackPanelVisibility()
        _ = watcher.evaluatePollingTier()
    }

    func pasteAllFromStack() async {
        let items = stack.popAllInOrder()
        guard !items.isEmpty else { return }
        stackInterceptor.stop()
        syncStackPanelVisibility()
        _ = watcher.evaluatePollingTier()

        let payloads = items.map { PastePayload($0, blobs: store.blobs) }
        if hud.window?.isVisible == true {
            hud.dismiss()
        }
        stackInterceptor.pauseInterception()
        defer { stackInterceptor.resumeInterception() }
        await paster.pasteSequence(payloads)
    }

    func resetAllLocalData() throws {
        try store.resetAllLocalData()
        stackInterceptor.stop()
        stack.resetForLocalDataWipe()
        stackPanel.hide()
        hudViewModel.reloadPinboards()
        hudViewModel.reload()
        _ = watcher.evaluatePollingTier()
    }

    private func armStackInterceptor() -> Bool {
        stackInterceptor.onCommandVIntercept = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return false }
                guard let head = self.stack.popHead() else {
                    self.stack.deactivate()
                    self.stackInterceptor.stop()
                    self.syncStackPanelVisibility()
                    _ = self.watcher.evaluatePollingTier()
                    return false
                }
                let payload = PastePayload(head, blobs: self.store.blobs)
                if !self.stack.isActive {
                    self.stackInterceptor.stop()
                }
                self.syncStackPanelVisibility()
                _ = self.watcher.evaluatePollingTier()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.stackInterceptor.pauseInterception()
                    defer { self.stackInterceptor.resumeInterception() }
                    await self.paster.paste(payload)
                }
                return true
            }
        }
        return stackInterceptor.start()
    }

    private func syncStackPanelVisibility() {
        if stack.isActive || stack.canUndo {
            stackPanel.show()
        } else {
            stackPanel.hide()
        }
    }

    // MARK: - Notifications & Sharing

    private func resolveItem(id: UUID) -> ClipboardItem? {
        if let item = hudViewModel.items.first(where: { $0.id == id }) {
            return item
        }
        return store.fetchItem(id: id)
    }

    private func wireStoreNotifications() {
        let nc = NotificationCenter.default

        notificationObservers.append(
            nc.addObserver(forName: .localStoreDidChange, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hudViewModel.reloadPinboards()
                    self.hudViewModel.reload()
                }
            }
        )

        notificationObservers.append(
            nc.addObserver(forName: .localStoreDidReset, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hudViewModel.reloadPinboards()
                    self.hudViewModel.reload()
                    self.syncStackPanelVisibility()
                }
            }
        )

        notificationObservers.append(
            nc.addObserver(forName: .clipboardItemCaptured, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.hudViewModel.reload()
                }
            }
        )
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
            let urls = BookmarkResolver.resolve(item.fileBookmarks)
            shareItems = urls.isEmpty ? [item.plainText ?? item.preview] : urls
        } else if let imageData = store.blobData(for: item.imageFullHash ?? item.thumbnailHash),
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
