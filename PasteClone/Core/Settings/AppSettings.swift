import AppKit
import Foundation
import Combine
import ServiceManagement

/// Centralized observable for global behavior toggles that runtime code reads.
/// Bridges AppStorage values consumed by SwiftUI Settings into Combine `@Published`
/// streams that imperative code (Paster, StatusBarController, ClipboardWatcher) can
/// observe without re-querying UserDefaults each call.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var pasteDestination: PasteDestination
    @Published var alwaysPlainText: Bool
    @Published var soundEffects: Bool
    @Published var showMenuBar: Bool
    @Published var runInBackground: Bool
    @Published var historyForever: Bool
    @Published var historyRetentionDays: Int
    @Published var compactMode: Bool
    @Published var autoBackupEnabled: Bool
    @Published var autoBackupFolder: URL?
    @Published var autoBackupIntervalHours: Int
    @Published var autoBackupKeepCount: Int
    @Published var autoBackupLastAt: Date?

    enum PasteDestination: String, CaseIterable {
        case activeApp = "active-app"
        case clipboard

        var sendsCommandV: Bool { self == .activeApp }
    }

    private enum Keys {
        static let pasteDestination = "pasteDestination"
        static let alwaysPlainText = "alwaysPlainText"
        static let soundEffects = "soundEffects"
        static let showMenuBar = "showMenuBarIcon"
        static let runInBackground = "runInBackground"
        static let historyForever = "historyForever"
        static let historyRetentionDays = "historyRetentionDays"
        static let launchAtLogin = "launchAtLogin"
        static let compactMode = "compactMode"
        static let autoBackupEnabled = "autoBackupEnabled"
        static let autoBackupFolder = "autoBackupFolderPath"
        static let autoBackupIntervalHours = "autoBackupIntervalHours"
        static let autoBackupKeepCount = "autoBackupKeepCount"
        static let autoBackupLastAt = "autoBackupLastAt"
    }

    nonisolated(unsafe) private var defaultsObserver: (any NSObjectProtocol)?
    private var lastLaunchAtLogin: Bool

    private init() {
        let d = UserDefaults.standard
        d.register(defaults: [
            Keys.pasteDestination: "active-app",
            Keys.alwaysPlainText: false,
            Keys.soundEffects: false,
            Keys.showMenuBar: true,
            Keys.runInBackground: true,
            Keys.historyForever: false,
            Keys.historyRetentionDays: 30,
            Keys.launchAtLogin: false,
            Keys.compactMode: false,
            Keys.autoBackupEnabled: false,
            Keys.autoBackupIntervalHours: 6,
            Keys.autoBackupKeepCount: 7
        ])

        self.pasteDestination = PasteDestination(rawValue: d.string(forKey: Keys.pasteDestination) ?? "active-app") ?? .activeApp
        self.alwaysPlainText = d.bool(forKey: Keys.alwaysPlainText)
        self.soundEffects = d.bool(forKey: Keys.soundEffects)
        self.showMenuBar = d.bool(forKey: Keys.showMenuBar)
        self.runInBackground = d.bool(forKey: Keys.runInBackground)
        self.historyForever = d.bool(forKey: Keys.historyForever)
        self.historyRetentionDays = d.integer(forKey: Keys.historyRetentionDays)
        self.compactMode = d.bool(forKey: Keys.compactMode)
        self.autoBackupEnabled = d.bool(forKey: Keys.autoBackupEnabled)
        self.autoBackupFolder = (d.string(forKey: Keys.autoBackupFolder)).flatMap { URL(fileURLWithPath: $0) }
        self.autoBackupIntervalHours = max(1, d.integer(forKey: Keys.autoBackupIntervalHours))
        self.autoBackupKeepCount = max(1, d.integer(forKey: Keys.autoBackupKeepCount))
        self.autoBackupLastAt = d.object(forKey: Keys.autoBackupLastAt) as? Date
        self.lastLaunchAtLogin = d.bool(forKey: Keys.launchAtLogin)

        // Single observer mirrors writes from SwiftUI AppStorage back into @Published streams
        // only when values actually change.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.syncFromDefaults() }
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    private func syncFromDefaults() {
        let d = UserDefaults.standard

        let newPasteDestination = PasteDestination(rawValue: d.string(forKey: Keys.pasteDestination) ?? "active-app") ?? .activeApp
        if pasteDestination != newPasteDestination { pasteDestination = newPasteDestination }

        let newAlwaysPlainText = d.bool(forKey: Keys.alwaysPlainText)
        if alwaysPlainText != newAlwaysPlainText { alwaysPlainText = newAlwaysPlainText }

        let newSoundEffects = d.bool(forKey: Keys.soundEffects)
        if soundEffects != newSoundEffects { soundEffects = newSoundEffects }

        let newShowMenuBar = d.bool(forKey: Keys.showMenuBar)
        if showMenuBar != newShowMenuBar { showMenuBar = newShowMenuBar }

        let newRunInBackground = d.bool(forKey: Keys.runInBackground)
        if runInBackground != newRunInBackground { runInBackground = newRunInBackground }

        let newHistoryForever = d.bool(forKey: Keys.historyForever)
        if historyForever != newHistoryForever { historyForever = newHistoryForever }

        let newHistoryRetentionDays = d.integer(forKey: Keys.historyRetentionDays)
        if historyRetentionDays != newHistoryRetentionDays { historyRetentionDays = newHistoryRetentionDays }

        let newCompactMode = d.bool(forKey: Keys.compactMode)
        if compactMode != newCompactMode { compactMode = newCompactMode }

        let newAutoBackupEnabled = d.bool(forKey: Keys.autoBackupEnabled)
        if autoBackupEnabled != newAutoBackupEnabled { autoBackupEnabled = newAutoBackupEnabled }

        let newAutoBackupFolder = d.string(forKey: Keys.autoBackupFolder).flatMap { URL(fileURLWithPath: $0) }
        if autoBackupFolder != newAutoBackupFolder { autoBackupFolder = newAutoBackupFolder }

        let newAutoBackupIntervalHours = max(1, d.integer(forKey: Keys.autoBackupIntervalHours))
        if autoBackupIntervalHours != newAutoBackupIntervalHours { autoBackupIntervalHours = newAutoBackupIntervalHours }

        let newAutoBackupKeepCount = max(1, d.integer(forKey: Keys.autoBackupKeepCount))
        if autoBackupKeepCount != newAutoBackupKeepCount { autoBackupKeepCount = newAutoBackupKeepCount }

        let newAutoBackupLastAt = d.object(forKey: Keys.autoBackupLastAt) as? Date
        if autoBackupLastAt != newAutoBackupLastAt { autoBackupLastAt = newAutoBackupLastAt }

        // 只在 launchAtLogin 真的变了才碰 SMAppService ——
        // UserDefaults.didChangeNotification 会在任意 key 变化时广播，盲目 register/unregister 会搞挂登录项。
        let on = d.bool(forKey: Keys.launchAtLogin)
        if on != lastLaunchAtLogin {
            lastLaunchAtLogin = on
            do {
                try LoginItem.setEnabled(on)
            } catch {
                NSLog("[PasteClone] LoginItem.setEnabled(\(on)) failed: \(error.localizedDescription)")
                // 注册失败时把开关拨回与系统一致，避免 UI 显示已开但实际没注册
                let actuallyOn = LoginItem.isEnabled
                if actuallyOn != on {
                    lastLaunchAtLogin = actuallyOn
                    d.set(actuallyOn, forKey: Keys.launchAtLogin)
                }
            }
        }
    }

    /// Play the paste/copy sound when `soundEffects` is on.
    func playPasteSound() {
        guard soundEffects else { return }
        NSSound(named: "Pop")?.play()
    }

    /// Copy 时的提示音 —— 原版会有，但比 paste 更轻
    func playCopySound() {
        guard soundEffects else { return }
        NSSound(named: "Tink")?.play()
    }

    /// Stack pop 时的提示音
    func playStackPopSound() {
        guard soundEffects else { return }
        NSSound(named: "Bottle")?.play()
    }

    /// 错误提示
    func playErrorSound() {
        guard soundEffects else { return }
        NSSound(named: "Funk")?.play()
    }

    /// 持久化自动备份目录(普通 path,sandbox 关时可直接用)
    func setAutoBackupFolder(_ url: URL?) {
        UserDefaults.standard.set(url?.path, forKey: Keys.autoBackupFolder)
        autoBackupFolder = url
    }

    /// 记录最近一次成功备份时间
    func recordAutoBackup(at date: Date) {
        UserDefaults.standard.set(date, forKey: Keys.autoBackupLastAt)
        autoBackupLastAt = date
    }
}
