import AppKit
import ApplicationServices
import Foundation
import os

@MainActor
final class Paster {
    private weak var watcher: ClipboardWatcher?
    private weak var interceptor: CommandVInterceptor?
    private let store: LocalStore
    private let pasteboard: NSPasteboard
    private let log = Logger(subsystem: "com.research.pasteclone", category: "Paster")

    /// Serializes concurrent paste operations so rapid pastes don't clobber each other's
    /// pasteboard backup or prematurely resume watcher/interceptor.
    private var pendingPasteTask: Task<Void, Never>?

    /// Retains active lazy providers until the pasteboard replaces/finishes them.
    private var activeProviders: [PasteboardItemDataProvider] = []

    /// Called after a paste completes so caller/store can bump `lastUsedAt`.
    var onDidPaste: ((UUID) -> Void)?

    init(
        watcher: ClipboardWatcher?,
        interceptor: CommandVInterceptor? = nil,
        store: LocalStore = .shared,
        pasteboard: NSPasteboard = .general
    ) {
        self.watcher = watcher
        self.interceptor = interceptor
        self.store = store
        self.pasteboard = pasteboard
    }

    func paste(_ item: ClipboardItem, asPlainText: Bool = false, into target: NSRunningApplication? = nil) async {
        let forcePlain = asPlainText || AppSettings.shared.alwaysPlainText
        let payload = PastePayload(item, blobs: store.blobs)
        await enqueuePaste { [weak self] in
            await self?.executePaste(payload: payload, asPlainText: forcePlain, into: target)
        }
    }

    func paste(_ payload: PastePayload, asPlainText: Bool = false, into target: NSRunningApplication? = nil) async {
        let forcePlain = asPlainText || AppSettings.shared.alwaysPlainText
        await enqueuePaste { [weak self] in
            await self?.executePaste(payload: payload, asPlainText: forcePlain, into: target)
        }
    }

    func pasteSequence(_ items: [ClipboardItem], into target: NSRunningApplication? = nil) async {
        let payloads = items.map { PastePayload($0, blobs: store.blobs) }
        await pasteSequence(payloads, into: target)
    }

    func pasteSequence(_ payloads: [PastePayload], into target: NSRunningApplication? = nil) async {
        guard !payloads.isEmpty else { return }
        let forcePlain = AppSettings.shared.alwaysPlainText
        await enqueuePaste { [weak self] in
            await self?.executePasteSequence(payloads: payloads, asPlainText: forcePlain, into: target)
        }
    }

    func copy(_ item: ClipboardItem, asPlainText: Bool = false) {
        let forcePlain = asPlainText || AppSettings.shared.alwaysPlainText
        watcher?.suspend()
        _ = writeToPasteboard(payload: PastePayload(item, blobs: store.blobs), asPlainText: forcePlain)
        watcher?.resume()
        try? store.touchItem(id: item.id)
        AppSettings.shared.playCopySound()
    }

    func copySequence(_ items: [ClipboardItem], asPlainText: Bool = false) {
        guard !items.isEmpty else { return }
        let plain = asPlainText || AppSettings.shared.alwaysPlainText
        watcher?.suspend()
        pasteboard.clearContents()
        var providers: [PasteboardItemDataProvider] = []
        var pbItems: [NSPasteboardItem] = []
        providers.reserveCapacity(items.count)
        pbItems.reserveCapacity(items.count)

        for item in items {
            let payload = PastePayload(item, blobs: store.blobs)
            let provider = PasteboardItemDataProvider(payload: payload, asPlainText: plain)
            let pbItem = NSPasteboardItem()
            pbItem.setDataProvider(provider, forTypes: provider.declaredTypes)
            providers.append(provider)
            pbItems.append(pbItem)
        }
        activeProviders = providers
        pasteboard.writeObjects(pbItems)
        watcher?.resume()

        let now = Date.now
        for item in items {
            try? store.touchItem(id: item.id, at: now)
        }
        AppSettings.shared.playCopySound()
    }

    @discardableResult
    func writeToPasteboard(payload: PastePayload, asPlainText: Bool) -> [PasteboardItemDataProvider] {
        pasteboard.clearContents()

        if !asPlainText && !payload.fileBookmarks.isEmpty {
            let urls = BookmarkResolver.resolve(payload.fileBookmarks)
            if !urls.isEmpty {
                var providers: [PasteboardItemDataProvider] = []
                var pbItems: [NSPasteboardItem] = []
                providers.reserveCapacity(urls.count)
                pbItems.reserveCapacity(urls.count)

                for url in urls {
                    let provider = PasteboardItemDataProvider(payload: payload, asPlainText: false, fileURL: url)
                    let pbItem = NSPasteboardItem()
                    pbItem.setDataProvider(provider, forTypes: provider.declaredTypes)
                    providers.append(provider)
                    pbItems.append(pbItem)
                }
                activeProviders = providers
                pasteboard.writeObjects(pbItems)
                return providers
            }
        }

        let provider = PasteboardItemDataProvider(payload: payload, asPlainText: asPlainText)
        let pbItem = NSPasteboardItem()
        pbItem.setDataProvider(provider, forTypes: provider.declaredTypes)
        activeProviders = [provider]
        pasteboard.writeObjects([pbItem])
        return [provider]
    }

    // MARK: - Private Execution

    private func enqueuePaste(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = pendingPasteTask
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        pendingPasteTask = task
        await task.value
    }

    private func activateTargetIfNeeded(_ target: NSRunningApplication?) async {
        guard let target, !target.isTerminated else { return }
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: target)
        }
        _ = target.activate(options: [.activateAllWindows])
        let deadline = ContinuousClock.now + .milliseconds(400)
        while ContinuousClock.now < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func executePaste(payload: PastePayload, asPlainText: Bool, into target: NSRunningApplication?) async {
        await activateTargetIfNeeded(target)

        let trusted = AXIsProcessTrusted()
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
        log.debug("performPaste start front=\(front, privacy: .public) target=\(target?.bundleIdentifier ?? "nil", privacy: .public) trusted=\(trusted, privacy: .public) plain=\(asPlainText, privacy: .public)")

        if !trusted {
            log.error("Accessibility not trusted — ⌘V injection will fail")
        }
        if let target,
           !target.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            _ = target.activate(options: [.activateAllWindows])
            try? await Task.sleep(for: .milliseconds(80))
        }

        watcher?.suspend()
        interceptor?.pauseInterception()
        defer {
            interceptor?.resumeInterception()
            watcher?.resume()
        }

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(40))

        let destination = AppSettings.shared.pasteDestination
        let shouldBackup = destination.sendsCommandV && trusted
        let backup = shouldBackup ? backupPasteboard() : nil

        let didComplete = await pasteSingleStep(
            payload: payload,
            asPlainText: asPlainText,
            target: target,
            destination: destination,
            trusted: trusted
        )

        if let backup {
            restorePasteboard(backup)
            log.debug("pasteboard restored")
        }

        if didComplete {
            onDidPaste?(payload.id)
        }
    }

    private func executePasteSequence(payloads: [PastePayload], asPlainText: Bool, into target: NSRunningApplication?) async {
        await activateTargetIfNeeded(target)

        let trusted = AXIsProcessTrusted()
        if !trusted {
            log.error("Accessibility not trusted — ⌘V sequence injection will fail")
        }

        watcher?.suspend()
        interceptor?.pauseInterception()
        defer {
            interceptor?.resumeInterception()
            watcher?.resume()
        }

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(40))

        let destination = AppSettings.shared.pasteDestination
        let shouldBackup = destination.sendsCommandV && trusted
        let backup = shouldBackup ? backupPasteboard() : nil

        for (index, payload) in payloads.enumerated() {
            let didComplete = await pasteSingleStep(
                payload: payload,
                asPlainText: asPlainText,
                target: target,
                destination: destination,
                trusted: trusted
            )
            if didComplete {
                onDidPaste?(payload.id)
            }
            if !destination.sendsCommandV || !trusted {
                // Without active ⌘V injection, only leave the first item or stop after writing.
                break
            }
            if !didComplete {
                break
            }
            if index + 1 < payloads.count {
                try? await Task.sleep(for: .milliseconds(80))
            }
        }

        if let backup {
            restorePasteboard(backup)
            log.debug("pasteSequence pasteboard restored")
        }
    }

    private func pasteSingleStep(
        payload: PastePayload,
        asPlainText: Bool,
        target: NSRunningApplication?,
        destination: AppSettings.PasteDestination,
        trusted: Bool
    ) async -> Bool {
        let signal = PasteSignal()
        let providers = writeToPasteboard(payload: payload, asPlainText: asPlainText)
        for provider in providers {
            provider.onDataProvided = { _ in
                signal.signal()
            }
        }

        guard destination.sendsCommandV else {
            return true
        }
        guard trusted else {
            AppSettings.shared.playErrorSound()
            return true
        }

        if let target, !target.isTerminated {
            _ = target.activate(options: [.activateAllWindows])
            try? await Task.sleep(for: .milliseconds(30))
        }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
            log.warning("Still frontmost before ⌘V — aborting injection into self")
            AppSettings.shared.playErrorSound()
            return false
        }

        sendCommandV()
        AppSettings.shared.playPasteSound()

        await waitForPasteConsumption(providers: providers, signal: signal)
        return true
    }

    private func waitForPasteConsumption(
        providers: [PasteboardItemDataProvider],
        signal: PasteSignal
    ) async {
        let timeoutTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            signal.signal()
        }
        await signal.wait()
        timeoutTask.cancel()

        // Allow multi-type consumers (e.g. .rtf + .string) a 60ms settle window after first read.
        if providers.contains(where: { !$0.providedTypes.isEmpty }) {
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private func sendCommandV() {
        for state in [CGEventSourceStateID.hidSystemState, .combinedSessionState] {
            let src = CGEventSource(stateID: state)
            src?.localEventsSuppressionInterval = 0
            let keyV: CGKeyCode = 0x09
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: keyV, keyDown: false) else {
                continue
            }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return
        }
        log.error("failed to create CGEvent for ⌘V")
    }

    private struct PasteboardBackup {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private func backupPasteboard() -> PasteboardBackup? {
        guard let entries = pasteboard.pasteboardItems else { return nil }
        let copies = entries.map { item -> [NSPasteboard.PasteboardType: Data] in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
        return PasteboardBackup(items: copies)
    }

    private func restorePasteboard(_ backup: PasteboardBackup) {
        activeProviders.removeAll()
        pasteboard.clearContents()
        let items = backup.items.map { dict -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.writeObjects(items)
    }
}

private final class PasteSignal: @unchecked Sendable {
    private struct State {
        var fired: Bool = false
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func signal() {
        let continuation = state.withLock { s -> CheckedContinuation<Void, Never>? in
            if s.fired { return nil }
            s.fired = true
            let cont = s.continuation
            s.continuation = nil
            return cont
        }
        continuation?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let shouldResumeImmediately = state.withLock { s -> Bool in
                if s.fired {
                    return true
                }
                s.continuation = continuation
                return false
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
    }
}
