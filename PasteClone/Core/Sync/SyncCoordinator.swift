import CloudKit
import Combine
import Foundation
import Security

/// CloudKit account + sync state observer.
///
/// We don't ship a full `CKSyncEngine`-driven sync stack (yet) — SwiftData's
/// CloudKit-backed `ModelConfiguration` already handles record replication.
/// This class exposes account status and last-synced timestamp the way Paste's
/// Settings → iCloud Sync panel does (see spec A.11).
///
/// Two containers, mirroring Paste's dual-container layout:
///   * `iCloud.com.research.pasteclone.container.v1` — current schema
///   * `iCloud.com.research.pasteclone` — legacy/migration container reserved for compatibility
@MainActor
final class SyncCoordinator: ObservableObject {
    @Published private(set) var accountStatus: CKAccountStatus = .couldNotDetermine
    @Published private(set) var lastError: String?
    @Published private(set) var lastSyncDate: Date?
    @Published private(set) var isSyncing: Bool = false

    static let currentContainerID = "iCloud.com.research.pasteclone.container.v1"
    static let legacyContainerID = "iCloud.com.research.pasteclone"

    private let lastSyncKey = "sync.lastDate"
    private var syncStack: Any?  // CKSyncStack on macOS 14+, untyped to keep file targetable

    init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accountChanged),
            name: .CKAccountChanged,
            object: nil
        )
        // SwiftData posts NSPersistentStoreRemoteChange when CloudKit pulls new records.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(remoteChange),
            name: Notification.Name("NSPersistentStoreRemoteChange"),
            object: nil
        )
        if let saved = UserDefaults.standard.object(forKey: lastSyncKey) as? Date {
            lastSyncDate = saved
        }
        Task { await refreshAccountStatus() }
    }

    @objc private func accountChanged() {
        Task { @MainActor in await refreshAccountStatus() }
    }

    @objc private func remoteChange() {
        Task { @MainActor in
            lastSyncDate = .now
            UserDefaults.standard.set(lastSyncDate, forKey: lastSyncKey)
        }
    }

    func refreshAccountStatus() async {
        guard UserDefaults.standard.bool(forKey: "syncEnabled") else {
            accountStatus = .couldNotDetermine
            stopSyncStack()
            return
        }
        // 未签名 / 缺 aps-environment entitlement 时碰 CKContainer 会被系统终止 —— 提前 short-circuit
        guard Self.hasCloudKitEntitlement() else {
            lastError = "CloudKit unavailable (entitlement missing — unsigned binary?)"
            accountStatus = .couldNotDetermine
            UserDefaults.standard.set(false, forKey: "syncEnabled")
            UserDefaults.standard.set(true, forKey: "syncFellBackToLocal")
            return
        }
        let container = CKContainer(identifier: Self.currentContainerID)
        do {
            accountStatus = try await container.accountStatus()
            lastError = nil
            if accountStatus == .available {
                startSyncStack()
            }
        } catch {
            lastError = error.localizedDescription
            accountStatus = .couldNotDetermine
        }
    }

    /// 通过 codesign 输出判断进程是否携带 aps-environment + iCloud 容器 entitlement。
    /// 未签名（adhoc）或缺权限时返回 false，避免触发 CKContainer 的 abort。
    private static func hasCloudKitEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let key = "com.apple.developer.icloud-container-identifiers" as CFString
        guard let value = SecTaskCopyValueForEntitlement(task, key, nil) else { return false }
        if let array = value as? [String], !array.isEmpty {
            return true
        }
        return false
    }

    private func startSyncStack() {
        if #available(macOS 14.0, *) {
            if syncStack == nil {
                let stack = CKSyncStack()
                stack.start()
                syncStack = stack
            }
        }
    }

    private func stopSyncStack() {
        if #available(macOS 14.0, *) {
            if let stack = syncStack as? CKSyncStack {
                stack.stop()
            }
        }
        syncStack = nil
    }
}
