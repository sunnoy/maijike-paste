import Foundation
import Combine

@MainActor
final class ExcludeRuleStore: ObservableObject {
    private let storageKey = "excludedBundleIDs"
    @Published private(set) var bundleIDs: Set<String>

    static let defaultExcludes: Set<String> = [
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.1password.1password-launcher",
        "com.lastpass.LastPass",
        "com.lastpass.lastpassmacdesktop",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
    ]

    init(defaults: UserDefaults = .standard) {
        if let stored = defaults.array(forKey: storageKey) as? [String] {
            // 已存在 → 合并 defaultExcludes，确保新版本补的密码管理器也在排除清单里。
            // 用户主动删除某条仍然生效（因为我们只 union，不强制保留）—— 但首次启动后用户
            // 没删过任何东西时，新增的 default 项会被静默补进去。
            var merged = Set(stored)
            let beforeCount = merged.count
            merged.formUnion(Self.defaultExcludes)
            self.bundleIDs = merged
            if merged.count != beforeCount {
                defaults.set(Array(merged), forKey: storageKey)
            }
        } else {
            self.bundleIDs = Self.defaultExcludes
            defaults.set(Array(Self.defaultExcludes), forKey: storageKey)
        }
    }

    func contains(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleIDs.contains(bundleID)
    }

    func add(_ bundleID: String) {
        guard !bundleID.isEmpty else { return }
        bundleIDs.insert(bundleID)
        persist()
    }

    func remove(_ bundleID: String) {
        bundleIDs.remove(bundleID)
        persist()
    }

    private func persist() {
        UserDefaults.standard.set(Array(bundleIDs), forKey: storageKey)
    }
}
