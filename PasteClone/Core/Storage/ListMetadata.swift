import Foundation
import SwiftData

/// Mirrors Paste's `ZLISTMETADATAENTITY`.
@Model
final class ListMetadata {
    var id: UUID = UUID()
    var displayIndex: Int = 0
    var listIdentifier: String = ""
    var createdAt: Date = Date.distantPast

    init(id: UUID = UUID(), displayIndex: Int, listIdentifier: String, createdAt: Date = .now) {
        self.id = id
        self.displayIndex = displayIndex
        self.listIdentifier = listIdentifier
        self.createdAt = createdAt
    }
}

/// Mirrors Paste's `ZOBJECTSHARE`.
@Model
final class ObjectShare {
    var id: UUID = UUID()
    var rootRecordName: String = ""
    var rootRecordType: String = ""
    var shareRecordName: String = ""
    var shareRecordOwner: String = ""
    var shareRecordData: Data?

    init(
        id: UUID = UUID(),
        rootRecordName: String,
        rootRecordType: String,
        shareRecordName: String,
        shareRecordOwner: String,
        shareRecordData: Data? = nil
    ) {
        self.id = id
        self.rootRecordName = rootRecordName
        self.rootRecordType = rootRecordType
        self.shareRecordName = shareRecordName
        self.shareRecordOwner = shareRecordOwner
        self.shareRecordData = shareRecordData
    }
}
