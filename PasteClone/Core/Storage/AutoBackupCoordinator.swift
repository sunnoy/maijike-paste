import Foundation
import SwiftData
import os

@MainActor
final class AutoBackupCoordinator {
    private let context: ModelContext
    private let settings: AppSettings
    private var timer: Timer?
    private let log = Logger(subsystem: "com.research.pasteclone", category: "AutoBackup")

    init(context: ModelContext, settings: AppSettings = .shared) {
        self.context = context
        self.settings = settings
    }

    func start() {
        rescheduleTimer()
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.rescheduleTimer() } }

        // 启动时如果到点就立刻跑一次,否则等到下一次定时
        if shouldRunNow() { Task { await runBackup() } }
    }

    /// 用户在 Settings 点 "Backup Now" 时调用
    @discardableResult
    func runBackupNow() async -> Result<URL, any Error> {
        await runBackup()
    }

    // MARK: - Private

    private func rescheduleTimer() {
        timer?.invalidate()
        guard settings.autoBackupEnabled, settings.autoBackupFolder != nil else {
            timer = nil
            return
        }
        // 1 小时一次的 fast tick 检查是否到点,避免长睡眠后机器唤醒错过
        let tick = TimeInterval(60 * 60)
        timer = Timer.scheduledTimer(withTimeInterval: tick, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.shouldRunNow() { await self.runBackup() }
            }
        }
    }

    private func shouldRunNow() -> Bool {
        guard settings.autoBackupEnabled, settings.autoBackupFolder != nil else { return false }
        guard let last = settings.autoBackupLastAt else { return true }
        let interval = TimeInterval(settings.autoBackupIntervalHours * 60 * 60)
        return Date().timeIntervalSince(last) >= interval
    }

    @discardableResult
    private func runBackup() async -> Result<URL, any Error> {
        guard let folder = settings.autoBackupFolder else {
            return .failure(BackupError.noFolderConfigured)
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try ImportExport.export(from: context)
            let stamp = Self.timestampFormatter.string(from: .now)
            let url = folder.appendingPathComponent("PasteClone-\(stamp).json")
            try data.write(to: url, options: .atomic)

            // latest symlink-ish: 用户找最近一份不用挑
            let latest = folder.appendingPathComponent("PasteClone-latest.json")
            try? FileManager.default.removeItem(at: latest)
            try? data.write(to: latest, options: .atomic)

            settings.recordAutoBackup(at: .now)
            rotate(in: folder, keep: settings.autoBackupKeepCount)
            log.info("backup written: \(url.path, privacy: .public) (\(data.count) bytes)")
            return .success(url)
        } catch {
            log.error("backup failed: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    /// 保留最新 N 份带时间戳的备份,删除多余的(不动 latest.json)
    private func rotate(in folder: URL, keep: Int) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let candidates = entries
            .filter { $0.lastPathComponent.hasPrefix("PasteClone-") && $0.pathExtension == "json"
                && $0.lastPathComponent != "PasteClone-latest.json" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        guard candidates.count > keep else { return }
        for url in candidates.dropFirst(keep) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        return f
    }()

    enum BackupError: LocalizedError {
        case noFolderConfigured
        var errorDescription: String? {
            switch self {
            case .noFolderConfigured: return "No backup folder configured."
            }
        }
    }
}
