import AppKit
import Combine
import Foundation

enum WatcherPollingTier: Equatable, Sendable {
    case suspended     // screen asleep or locked -> timer invalidated (0 wakeups)
    case stackActive   // PasteStack.isActive == true -> interval 0.15s, tolerance 0.03s
    case active        // recent clipboard change (<idleTimeout) or HUD visible -> interval 0.35s, tolerance 0.08s
    case idle          // >=idleTimeout without changeCount change & HUD closed & stack off -> interval 1.8s, tolerance 0.45s

    var pollInterval: TimeInterval {
        switch self {
        case .suspended: return 0
        case .stackActive: return 0.15
        case .active: return 0.35
        case .idle: return 1.8
        }
    }

    var timerTolerance: TimeInterval {
        switch self {
        case .suspended: return 0
        case .stackActive: return 0.03
        case .active: return 0.08
        case .idle: return 0.45
        }
    }
}

@MainActor
final class ClipboardWatcher: ObservableObject {
    private let reader: any PasteboardReading
    private let store: LocalStore
    private let excludes: ExcludeRuleStore
    private let privacy: PrivacySettings
    private let pasteboard: NSPasteboard
    private let nowProvider: () -> Date
    private let idleTimeout: TimeInterval

    private var lastChangeCount: Int
    private var lastActivityAt: Date
    private var timer: Timer?
    private var isStarted: Bool = false
    private var suspendCount: Int = 0
    private var isPasting: Bool { suspendCount > 0 }
    private var isIngesting: Bool = false
    private var pendingIngest: Bool = false

    private var isScreenAsleep: Bool = false
    private var isScreenLocked: Bool = false

    nonisolated(unsafe) private var workspaceObservers: [any NSObjectProtocol] = []
    nonisolated(unsafe) private var distributedObservers: [any NSObjectProtocol] = []

    /// Paste Stack interceptor; when set, new clips are routed into the stack.
    var stackHandler: ((ClipboardItem) -> Void)?
    var isStackActiveProvider: (() -> Bool)?
    var isHUDVisibleProvider: (() -> Bool)?

    @Published private(set) var pauseState: PauseState = .running
    @Published private(set) var pollingTier: WatcherPollingTier = .active

    var currentPollInterval: TimeInterval { pollingTier.pollInterval }
    var currentTimerTolerance: TimeInterval { pollingTier.timerTolerance }
    var isTimerScheduled: Bool { timer?.isValid == true }

    init(
        reader: any PasteboardReading = PasteboardReader(),
        store: LocalStore = .shared,
        excludes: ExcludeRuleStore,
        privacy: PrivacySettings = .shared,
        pasteboard: NSPasteboard = .general,
        nowProvider: @escaping () -> Date = Date.init,
        idleTimeout: TimeInterval = 30
    ) {
        self.reader = reader
        self.store = store
        self.excludes = excludes
        self.privacy = privacy
        self.pasteboard = pasteboard
        self.nowProvider = nowProvider
        self.idleTimeout = idleTimeout
        self.lastChangeCount = pasteboard.changeCount
        self.lastActivityAt = nowProvider()
    }

    deinit {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers {
            distCenter.removeObserver(observer)
        }
    }

    func start() {
        stop()
        isStarted = true
        installPowerAndLockObservers()
        evaluatePollingTier()
        scheduleTimerIfNeeded(for: pollingTier)
    }

    func stop() {
        isStarted = false
        invalidateTimer()
        removePowerAndLockObservers()
    }

    func suspend() {
        suspendCount += 1
    }

    func resume() {
        guard suspendCount > 0 else { return }
        suspendCount -= 1
        if suspendCount == 0 {
            lastChangeCount = pasteboard.changeCount
            pendingIngest = false
        }
    }

    // MARK: - Pause

    func pause(for duration: PauseDuration) {
        switch duration {
        case .indefinite:
            pauseState = .paused(until: nil)
        case .timed(let seconds):
            let until = nowProvider().addingTimeInterval(seconds)
            pauseState = .paused(until: until)
        }
    }

    func resumePaste() {
        pauseState = .running
    }

    var isPaused: Bool {
        switch pauseState {
        case .running:
            return false
        case .paused(let until):
            if let until, until <= nowProvider() {
                pauseState = .running
                return false
            }
            return true
        }
    }

    // MARK: - Adaptive Power-Saving State Machine

    func handleScreenSleep() {
        isScreenAsleep = true
        evaluatePollingTier()
    }

    func handleScreenWake() {
        isScreenAsleep = false
        evaluatePollingTier()
        if !isScreenLocked && !isPasting {
            pollOnce()
        }
    }

    func handleScreenLock() {
        isScreenLocked = true
        evaluatePollingTier()
    }

    func handleScreenUnlock() {
        isScreenLocked = false
        evaluatePollingTier()
        if !isScreenAsleep && !isPasting {
            pollOnce()
        }
    }

    @discardableResult
    func evaluatePollingTier(
        now: Date? = nil,
        isStackActive: Bool? = nil,
        isHUDVisible: Bool? = nil
    ) -> WatcherPollingTier {
        let currentTime = now ?? nowProvider()
        let stackActive = isStackActive ?? isStackActiveProvider?() ?? false
        let hudVisible = isHUDVisible ?? isHUDVisibleProvider?() ?? false

        let nextTier: WatcherPollingTier
        if isScreenAsleep || isScreenLocked {
            nextTier = .suspended
        } else if stackActive {
            nextTier = .stackActive
        } else if hudVisible || currentTime.timeIntervalSince(lastActivityAt) < idleTimeout {
            nextTier = .active
        } else {
            nextTier = .idle
        }

        if nextTier != pollingTier {
            pollingTier = nextTier
            if isStarted {
                scheduleTimerIfNeeded(for: nextTier)
            }
        } else if isStarted {
            // Ensure timer presence matches suspended/active state.
            if nextTier == .suspended && isTimerScheduled {
                invalidateTimer()
            } else if nextTier != .suspended && !isTimerScheduled {
                scheduleTimerIfNeeded(for: nextTier)
            }
        }
        return pollingTier
    }

    private func scheduleTimerIfNeeded(for tier: WatcherPollingTier) {
        invalidateTimer()
        guard tier != .suspended else { return }
        let interval = tier.pollInterval
        guard interval > 0 else { return }
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = tier.timerTolerance
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func invalidateTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func installPowerAndLockObservers() {
        removePowerAndLockObservers()
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleScreenSleep() }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleScreenWake() }
            }
        )

        let distCenter = DistributedNotificationCenter.default()
        distributedObservers.append(
            distCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleScreenLock() }
            }
        )
        distributedObservers.append(
            distCenter.addObserver(
                forName: NSNotification.Name("com.apple.screenIsUnlocked"),
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleScreenUnlock() }
            }
        )
    }

    private func removePowerAndLockObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers {
            distCenter.removeObserver(observer)
        }
        distributedObservers.removeAll()
    }

    // MARK: - Poll & Ingest

    private func tick() {
        _ = isPaused
        guard !isPasting else { return }
        evaluatePollingTier()
        guard pollingTier != .suspended else { return }
        pollOnce(synchronousCommit: false)
    }

    func pollOnce(synchronousCommit: Bool = false) {
        let current = pasteboard.changeCount
        let hasChange = current != lastChangeCount

        if synchronousCommit {
            // If neither changeCount changed nor an async ingest is still in flight, nothing to flush.
            guard hasChange || isIngesting else { return }
            lastChangeCount = current
            lastActivityAt = nowProvider()
            evaluatePollingTier()
            if isPaused { return }
            ingestSynchronously()
            return
        }

        guard hasChange else { return }
        lastActivityAt = nowProvider()
        evaluatePollingTier()

        if isIngesting {
            pendingIngest = true
            return
        }
        lastChangeCount = current
        if isPaused { return }
        ingest()
    }

    private func ingestSynchronously() {
        let hints = PasteboardHints(pasteboard: pasteboard)
        if privacy.ignoreTransient && (hints.isTransient || hints.isAutoGenerated) { return }
        if privacy.ignoreConfidential && hints.isConcealed { return }

        guard let draft = reader.captureDraft(from: pasteboard, hints: hints) else { return }
        if let bundle = draft.sourceBundleID, excludes.contains(bundle) { return }

        let signpost = HUDSignpost.begin(.captureIngest)
        let snapshot = PasteboardReader.enrich(draft)
        commit(snapshot)
        HUDSignpost.end(.captureIngest, signpost)
    }

    private func ingest() {
        guard !isIngesting else {
            pendingIngest = true
            return
        }
        let hints = PasteboardHints(pasteboard: pasteboard)
        if privacy.ignoreTransient && (hints.isTransient || hints.isAutoGenerated) { return }
        if privacy.ignoreConfidential && hints.isConcealed { return }

        // 主线程只拷贝 pasteboard；缩略图 / hash / 序列化丢后台。
        guard let draft = reader.captureDraft(from: pasteboard, hints: hints) else { return }
        if let bundle = draft.sourceBundleID, excludes.contains(bundle) { return }

        isIngesting = true
        let signpost = HUDSignpost.begin(.captureIngest)
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                PasteboardReader.enrich(draft)
            }.value
            await MainActor.run {
                guard let self else { return }
                self.commit(snapshot)
                self.isIngesting = false
                HUDSignpost.end(.captureIngest, signpost)
                if self.pendingIngest || self.pasteboard.changeCount != self.lastChangeCount {
                    self.pendingIngest = false
                    if !self.isPasting {
                        self.pollOnce()
                    }
                }
            }
        }
    }

    private func commit(_ snapshot: PasteboardSnapshot) {
        guard let result = try? store.upsertCapture(snapshot) else { return }
        let item = result.item

        if store === LocalStore.shared {
            VocabularySuggester.shared.record(
                [item.preview, item.plainText, item.sourceAppName]
                    .compactMap { $0 }
                    .joined(separator: " ")
            )
        }
        stackHandler?(item)
        NotificationCenter.default.post(name: .clipboardItemCaptured, object: item.id)

        // OCR 完全离开捕获关键路径；完成后回写并刷新 FTS。
        if result.inserted,
           snapshot.kinds.contains(.image),
           let png = snapshot.imageFullData ?? snapshot.imageData {
            let itemID = item.id
            let targetStore = self.store
            Task { [weak self] in
                let text = await Task.detached(priority: .utility) {
                    PasteboardReader.recognizeText(in: png)
                }.value
                guard let text else { return }
                await MainActor.run {
                    try? targetStore.updateOCRText(id: itemID, text: text)
                    if self != nil, targetStore === LocalStore.shared {
                        VocabularySuggester.shared.record(text)
                    }
                }
            }
        }
    }
}

extension Notification.Name {
    static let clipboardItemCaptured = Notification.Name("PasteClone.clipboardItemCaptured")
}

// MARK: - Pause types

enum PauseDuration {
    case indefinite
    case timed(TimeInterval)

    static let fiveMinutes: PauseDuration = .timed(5 * 60)
    static let fifteenMinutes: PauseDuration = .timed(15 * 60)
    static let thirtyMinutes: PauseDuration = .timed(30 * 60)
    static let oneHour: PauseDuration = .timed(60 * 60)
}

enum PauseState: Equatable {
    case running
    case paused(until: Date?)
}
