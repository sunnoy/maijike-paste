import Foundation
import Combine

@MainActor
final class ExcludeRuleStore: ObservableObject {
    private let storageKey = "excludedBundleIDs"
    private let defaults: UserDefaults
    @Published private(set) var bundleIDs: Set<String>

    static let defaultExcludes: Set<String> = [
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.1password.1password-launcher",
        "com.lastpass.LastPass",
        "com.lastpass.lastpassmacdesktop",
        "com.apple.keychainaccess",
        "com.apple.Passwords",
        "com.bitwarden.desktop",
        "com.dashlane.dashlanephonefinal",
    ]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let stored = defaults.array(forKey: storageKey) as? [String] {
            // Respect user's saved list (including explicit removals of default apps).
            self.bundleIDs = Set(stored)
        } else {
            // First launch only: seed default password-manager exclusions.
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
        defaults.set(Array(bundleIDs), forKey: storageKey)
    }
}
