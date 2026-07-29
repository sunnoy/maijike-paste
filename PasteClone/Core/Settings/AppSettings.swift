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

    private var observers: [NSObjectProtocol] = []
    private var bag = Set<AnyCancellable>()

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

        // Mirror writes from SwiftUI AppStorage back into @Published streams.
        observe(Keys.pasteDestination) { [weak self] in
            guard let self else { return }
            let raw = UserDefaults.standard.string(forKey: Keys.pasteDestination) ?? "active-app"
            self.pasteDestination = PasteDestination(rawValue: raw) ?? .activeApp
        }
        observe(Keys.alwaysPlainText) { [weak self] in self?.alwaysPlainText = UserDefaults.standard.bool(forKey: Keys.alwaysPlainText) }
        observe(Keys.soundEffects) { [weak self] in self?.soundEffects = UserDefaults.standard.bool(forKey: Keys.soundEffects) }
        observe(Keys.showMenuBar) { [weak self] in self?.showMenuBar = UserDefaults.standard.bool(forKey: Keys.showMenuBar) }
        observe(Keys.runInBackground) { [weak self] in self?.runInBackground = UserDefaults.standard.bool(forKey: Keys.runInBackground) }
        observe(Keys.historyForever) { [weak self] in self?.historyForever = UserDefaults.standard.bool(forKey: Keys.historyForever) }
        observe(Keys.historyRetentionDays) { [weak self] in
            self?.historyRetentionDays = UserDefaults.standard.integer(forKey: Keys.historyRetentionDays)
        }
        observe(Keys.compactMode) { [weak self] in self?.compactMode = UserDefaults.standard.bool(forKey: Keys.compactMode) }
        observe(Keys.autoBackupEnabled) { [weak self] in self?.autoBackupEnabled = UserDefaults.standard.bool(forKey: Keys.autoBackupEnabled) }
        observe(Keys.autoBackupFolder) { [weak self] in
            let raw = UserDefaults.standard.string(forKey: Keys.autoBackupFolder)
            self?.autoBackupFolder = raw.flatMap { URL(fileURLWithPath: $0) }
        }
        observe(Keys.autoBackupIntervalHours) { [weak self] in
            self?.autoBackupIntervalHours = max(1, UserDefaults.standard.integer(forKey: Keys.autoBackupIntervalHours))
        }
        observe(Keys.autoBackupKeepCount) { [weak self] in
            self?.autoBackupKeepCount = max(1, UserDefaults.standard.integer(forKey: Keys.autoBackupKeepCount))
        }
        observe(Keys.autoBackupLastAt) { [weak self] in
            self?.autoBackupLastAt = UserDefaults.standard.object(forKey: Keys.autoBackupLastAt) as? Date
        }

        // 只在 launchAtLogin 真的变了才碰 SMAppService ——
        // UserDefaults.didChangeNotification 会在任意 key 变化时广播，盲目 register/unregister 会搞挂登录项。
        var lastLaunchAtLogin = d.bool(forKey: Keys.launchAtLogin)
        observe(Keys.launchAtLogin) {
            let on = UserDefaults.standard.bool(forKey: Keys.launchAtLogin)
            guard on != lastLaunchAtLogin else { return }
            lastLaunchAtLogin = on
            do {
                try LoginItem.setEnabled(on)
            } catch {
                NSLog("[PasteClone] LoginItem.setEnabled(\(on)) failed: \(error.localizedDescription)")
                // 注册失败时把开关拨回与系统一致，避免 UI 显示已开但实际没注册
                let actuallyOn = LoginItem.isEnabled
                if actuallyOn != on {
                    lastLaunchAtLogin = actuallyOn
                    UserDefaults.standard.set(actuallyOn, forKey: Keys.launchAtLogin)
                }
            }
        }
    }

    private func observe(_ key: String, action: @escaping @MainActor () -> Void) {
        let token = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { _ in Task { @MainActor in action() } }
        observers.append(token)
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
