import Foundation
import Combine

@MainActor
final class ExcludeRuleStore: ObservableObject {
    private let storageKey = "excludedBundleIDs"
    @Published private(set) var bundleIDs: Set<String>

    static let defaultExcludes: Set<String> = [
        "com.agilebits.onepassword7",
        "com.1password.1password",
        "com.lastpass.LastPass",
        "com.apple.keychainaccess",
    ]

    init(defaults: UserDefaults = .standard) {
        if let stored = defaults.array(forKey: storageKey) as? [String] {
            self.bundleIDs = Set(stored)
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
