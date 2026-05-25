import Foundation
import Security
import SwiftData

enum SharedModelContainer {
    /// Must match `SyncCoordinator.currentContainerID`.
    static let cloudKitContainerID = "iCloud.com.research.pasteclone.container.v1"

    /// 进程有 iCloud entitlement 才允许走 CloudKit-backed store；否则一访问 CKContainer 就被 abort。
    private static func hasCloudKitEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let key = "com.apple.developer.icloud-container-identifiers" as CFString
        guard let value = SecTaskCopyValueForEntitlement(task, key, nil) else { return false }
        if let array = value as? [String], !array.isEmpty {
            return true
        }
        return false
    }

    static let shared: ModelContainer = {
        let schema = Schema([
            ClipboardItem.self,
            Pinboard.self,
            Device.self,
            ListMetadata.self,
            ObjectShare.self,
        ])

        // 紧急逃生：上次启动若标记为正在启用 sync 但崩了，本次强制降级到本地
        let inFlightFlag = "syncBootInFlight"
        let defaults = UserDefaults.standard
        var cloudKitEnabled = defaults.bool(forKey: "syncEnabled")
        if cloudKitEnabled && defaults.bool(forKey: inFlightFlag) {
            NSLog("[PasteClone] Previous CloudKit boot crashed. Falling back to local-only.")
            defaults.set(false, forKey: "syncEnabled")
            defaults.set(true, forKey: "syncFellBackToLocal")
            cloudKitEnabled = false
        }
        // 未签名进程 carry not CloudKit entitlement —— 不允许走 CK，否则 dyld 阶段 abort
        if cloudKitEnabled && !hasCloudKitEntitlement() {
            NSLog("[PasteClone] CloudKit entitlement missing. Falling back to local-only.")
            defaults.set(false, forKey: "syncEnabled")
            defaults.set(true, forKey: "syncFellBackToLocal")
            cloudKitEnabled = false
        }
        if cloudKitEnabled {
            defaults.set(true, forKey: inFlightFlag)
            defaults.synchronize()
        }

        defer {
            // 成功走到最后说明没在 CK 装载阶段挂掉
            defaults.set(false, forKey: inFlightFlag)
            defaults.synchronize()
        }

        if let container = tryLoad(schema: schema, cloudKit: cloudKitEnabled) {
            return container
        }
        NSLog("[PasteClone] First ModelContainer load failed. Wiping local store and retrying.")
        wipeLocalStore()
        if let container = tryLoad(schema: schema, cloudKit: cloudKitEnabled) {
            return container
        }
        if cloudKitEnabled {
            NSLog("[PasteClone] CloudKit-backed store unavailable. Falling back to local-only.")
            defaults.set(false, forKey: "syncEnabled")
            defaults.set(true, forKey: "syncFellBackToLocal")
            if let container = tryLoad(schema: schema, cloudKit: false) {
                return container
            }
        }
        fatalError("Failed to create ModelContainer after all retries.")
    }()

    private static func tryLoad(schema: Schema, cloudKit: Bool) -> ModelContainer? {
        let config: ModelConfiguration
        if cloudKit {
            config = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .private(cloudKitContainerID)
            )
        } else {
            config = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .none
            )
        }
        do {
            let c = try ModelContainer(for: schema, configurations: [config])
            NSLog("[PasteClone] ModelContainer load OK (cloudKit=\(cloudKit))")
            return c
        } catch {
            NSLog("[PasteClone] tryLoad(cloudKit=\(cloudKit)) failed: \(error)")
            return nil
        }
    }

    /// 删除 SwiftData 默认 store 文件（schema 不兼容时兜底）
    private static func wipeLocalStore() {
        let fm = FileManager.default
        // SwiftData 默认 store 在 ApplicationSupportDirectory/default.store(.shm/.wal)
        guard let dir = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false) else { return }
        let candidates = [
            "default.store", "default.store-shm", "default.store-wal",
            // 兼容旧路径
            "Default.store", "Default.store-shm", "Default.store-wal",
        ]
        for name in candidates {
            let url = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
                NSLog("[PasteClone] Removed legacy store: \(url.lastPathComponent)")
            }
        }
        // 也清掉 bundle id 子目录
        if let bundleID = Bundle.main.bundleIdentifier {
            let sub = dir.appendingPathComponent(bundleID)
            if fm.fileExists(atPath: sub.path) {
                try? fm.removeItem(at: sub)
            }
        }
    }

    @MainActor
    static func seedIfNeeded(context: ModelContext) {
        ensureCurrentDevice(context: context)
        let descriptor = FetchDescriptor<Pinboard>()
        let existing = (try? context.fetch(descriptor)) ?? []
        if !existing.isEmpty {
            migrateDemoPinboardsIfNeeded(existing, context: context)
            return
        }
        for (idx, seed) in Pinboard.defaultSeed.enumerated() {
            let board = Pinboard(name: seed.name, sortOrder: idx, symbolName: seed.symbol)
            context.insert(board)
        }
        try? context.save()
    }

    @MainActor
    @discardableResult
    static func ensureCurrentDevice(context: ModelContext) -> Device? {
        let info = Device.current
        let identifier = info.identifier
        let descriptor = FetchDescriptor<Device>(
            predicate: #Predicate { $0.identifier == identifier }
        )
        if let existing = try? context.fetch(descriptor).first {
            if existing.appVersion != info.version {
                existing.appVersion = info.version
                existing.updatedAt = .now
                try? context.save()
            }
            return existing
        }
        let device = Device(name: info.name, identifier: identifier, appVersion: info.version)
        context.insert(device)
        try? context.save()
        return device
    }

    @MainActor
    private static func migrateDemoPinboardsIfNeeded(_ existing: [Pinboard], context: ModelContext) {
        let legacyNames = ["Personal", "Work", "Code"]
        let currentNames = Set(existing.map(\.name))
        guard existing.count == legacyNames.count,
              currentNames == Set(legacyNames) else { return }

        let ordered = existing.sorted { $0.sortOrder < $1.sortOrder }
        for (board, seed) in zip(ordered, Pinboard.defaultSeed) {
            board.name = seed.name
            board.symbolName = seed.symbol
        }
        try? context.save()
    }
}
