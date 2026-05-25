import Foundation
import SwiftData

/// Mirrors Paste's `ZDEVICEENTITY`. Each item links to the device that captured it,
/// so cross-device sync can show "from iPhone" / "from MacBook Air" badges.
@Model
final class Device {
    var id: UUID = UUID()
    var name: String = ""
    var identifier: String = ""
    var deviceType: Int = 2
    var appVersion: String?
    var createdAt: Date = Date.distantPast
    var updatedAt: Date = Date.distantPast

    @Relationship(deleteRule: .nullify) var items: [ClipboardItem]?

    init(
        id: UUID = UUID(),
        name: String,
        identifier: String,
        deviceType: Int = 2,
        appVersion: String? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.identifier = identifier
        self.deviceType = deviceType
        self.appVersion = appVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.items = []
    }

    static var current: (name: String, identifier: String, version: String) {
        let name = Host.current().localizedName ?? "Mac"
        let id = UserDefaults.standard.string(forKey: "device.identifier") ?? {
            let new = UUID().uuidString
            UserDefaults.standard.set(new, forKey: "device.identifier")
            return new
        }()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        return (name, id, version)
    }
}
