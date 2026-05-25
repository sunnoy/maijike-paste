import Foundation
import SwiftData

@Model
final class Pinboard {
    var id: UUID = UUID()
    var name: String = ""
    var sortOrder: Int = 0
    var symbolName: String = "pin"

    @Attribute(.externalStorage) var shareData: Data?
    var roleRaw: String?
    var shareRecordName: String?
    var shareZoneName: String?

    @Relationship(deleteRule: .nullify, inverse: \ClipboardItem.pinboard)
    var items: [ClipboardItem]?

    init(
        id: UUID = UUID(),
        name: String,
        sortOrder: Int = 0,
        symbolName: String = "pin",
        shareData: Data? = nil,
        roleRaw: String? = nil,
        shareRecordName: String? = nil,
        shareZoneName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.symbolName = symbolName
        self.shareData = shareData
        self.roleRaw = roleRaw
        self.shareRecordName = shareRecordName
        self.shareZoneName = shareZoneName
        self.items = []
    }

    var role: PinboardRole? {
        get { roleRaw.flatMap(PinboardRole.init(rawValue:)) }
        set { roleRaw = newValue?.rawValue }
    }

    var isShared: Bool { shareData != nil }

    static let defaultSeed: [(name: String, symbol: String)] = [
        ("mima", "key"),
        ("暂存", "tray"),
        ("常用", "star"),
    ]
}
