import Foundation
import SwiftData
import os

@MainActor
final class AutoBackupCoordinator {
    private struct ScheduleState: Equatable {
        let enabled: Bool
        let folder: URL?
        let intervalHours: Int
    }

    private let context: ModelContext
    private let settings: AppSettings
    nonisolated(unsafe) private var timer: Timer?
    nonisolated(unsafe) private var defaultsObserver: (any NSObjectProtocol)?
    private var lastScheduleState: ScheduleState?
    private var isRunning = false
    private let log = Logger(subsystem: "com.research.pasteclone", category: "AutoBackup")

    init(context: ModelContext, settings: AppSettings = .shared) {
        self.context = context
        self.settings = settings
    }

    deinit {
        timer?.invalidate()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    func start() {
        rescheduleTimerIfNeeded()
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification,
                object: UserDefaults.standard,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.rescheduleTimerIfNeeded() }
            }
        }

        // 启动时如果到点就立刻跑一次,否则等到下一次定时
        if shouldRunNow() { Task { await runBackup() } }
    }

    /// 用户在 Settings 点 "Backup Now" 时调用
    @discardableResult
    func runBackupNow() async -> Result<URL, any Error> {
        await runBackup()
    }

    // MARK: - Private

    private func rescheduleTimerIfNeeded() {
        let current = ScheduleState(
            enabled: settings.autoBackupEnabled,
            folder: settings.autoBackupFolder,
            intervalHours: settings.autoBackupIntervalHours
        )
        guard current != lastScheduleState else { return }
        lastScheduleState = current
        rescheduleTimer()
    }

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
        guard !isRunning else {
            return .failure(BackupError.alreadyInProgress)
        }
        guard let folder = settings.autoBackupFolder else {
            return .failure(BackupError.noFolderConfigured)
        }
        isRunning = true
        defer { isRunning = false }

        // Snapshot Sendable DTOs on MainActor, then encode & write off-main.
        let snapshot = ImportExport.snapshot(from: context)
        let keepCount = max(1, settings.autoBackupKeepCount)
        let stamp = Self.timestampFormatter.string(from: .now)

        do {
            let (url, byteCount) = try await Task.detached(priority: .utility) { () throws -> (URL, Int) in
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let data = try ImportExport.encode(snapshot)
                let url = folder.appendingPathComponent("PasteClone-\(stamp).json")
                try Self.writeAtomicallyWithOwnerPermissions(data, to: url)

                // latest copy: atomically replaced without deleting first
                let latest = folder.appendingPathComponent("PasteClone-latest.json")
                try? Self.writeAtomicallyWithOwnerPermissions(data, to: latest)

                Self.rotate(in: folder, keep: keepCount)
                return (url, data.count)
            }.value

            settings.recordAutoBackup(at: .now)
            log.info("backup written: \(url.path, privacy: .public) (\(byteCount) bytes)")
            return .success(url)
        } catch {
            log.error("backup failed: \(error.localizedDescription, privacy: .public)")
            return .failure(error)
        }
    }

    /// Write data to a 0600 temp file in the destination directory and atomically rename into place.
    private nonisolated static func writeAtomicallyWithOwnerPermissions(_ data: Data, to destination: URL) throws {
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(tempURL.path, destination.path) != 0 {
            let err = errno
            try? FileManager.default.removeItem(at: tempURL)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    /// 保留最新 N 份带时间戳的备份,删除多余的(不动 latest.json)
    private nonisolated static func rotate(in folder: URL, keep: Int) {
        let effectiveKeep = max(1, keep)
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
        guard candidates.count > effectiveKeep else { return }
        for url in candidates.dropFirst(effectiveKeep) {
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
        case alreadyInProgress
        var errorDescription: String? {
            switch self {
            case .noFolderConfigured: return "No backup folder configured."
            case .alreadyInProgress: return "A backup is already in progress."
            }
        }
    }
}
