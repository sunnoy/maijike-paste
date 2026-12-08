import Foundation

struct Pinboard: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var name: String
    var sortOrder: Int
    var symbolName: String
    var colorToken: String?
    var isPrivate: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        sortOrder: Int = 0,
        symbolName: String = "pin",
        colorToken: String? = nil,
        isPrivate: Bool = false,
        createdAt: Date = .now
    ) {
        self.id = id
        self.name = name
        self.sortOrder = sortOrder
        self.symbolName = symbolName
        self.colorToken = colorToken
        self.isPrivate = isPrivate
        self.createdAt = createdAt
    }

    static let defaultSeed: [(name: String, symbol: String, colorToken: String, isPrivate: Bool)] = [
        ("mima", "key", "gray", true),
        ("暂存", "tray", "green", false),
        ("常用", "star", "red", false),
    ]
}
