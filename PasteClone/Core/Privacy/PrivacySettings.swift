import Foundation
import Combine

/// Mirrors Paste 6.5.2 Settings → Privacy panel.
/// Persisted in UserDefaults.
@MainActor
final class PrivacySettings: ObservableObject {
    static let shared = PrivacySettings()

    @Published var ignoreConfidential: Bool {
        didSet { UserDefaults.standard.set(ignoreConfidential, forKey: Keys.ignoreConfidential) }
    }
    @Published var ignoreTransient: Bool {
        didSet { UserDefaults.standard.set(ignoreTransient, forKey: Keys.ignoreTransient) }
    }
    @Published var generateLinkPreviews: Bool {
        didSet { UserDefaults.standard.set(generateLinkPreviews, forKey: Keys.generateLinkPreviews) }
    }
    @Published var showDuringScreenSharing: Bool {
        didSet { UserDefaults.standard.set(showDuringScreenSharing, forKey: Keys.showDuringScreenSharing) }
    }

    private enum Keys {
        static let ignoreConfidential = "privacy.ignoreConfidential"
        static let ignoreTransient = "privacy.ignoreTransient"
        static let generateLinkPreviews = "privacy.generateLinkPreviews"
        static let showDuringScreenSharing = "privacy.showDuringScreenSharing"
    }

    private init() {
        let d = UserDefaults.standard
        // Default ON, matching Paste defaults.
        self.ignoreConfidential = d.object(forKey: Keys.ignoreConfidential) as? Bool ?? true
        self.ignoreTransient = d.object(forKey: Keys.ignoreTransient) as? Bool ?? true
        self.generateLinkPreviews = d.object(forKey: Keys.generateLinkPreviews) as? Bool ?? true
        self.showDuringScreenSharing = d.object(forKey: Keys.showDuringScreenSharing) as? Bool ?? false
    }
}
