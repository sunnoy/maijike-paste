import Foundation
import SwiftData

enum ImportExport {
    struct PortableItem: Codable {
        let id: UUID
        let createdAt: Date
        let lastUsedAt: Date
        let sourceBundleID: String?
        let sourceAppName: String?
        let kinds: [String]
        let preview: String
        let plainText: String?
        let imageText: String?
        let webURLString: String?
        let colorHex: String?
        let contentHash: String
        let isFavorite: Bool
        let pinboardName: String?
        let imageBase64: String?
    }

    @MainActor
    static func export(from context: ModelContext) throws -> Data {
        let items = (try? context.fetch(FetchDescriptor<ClipboardItem>())) ?? []
        let portable = items.map { item in
            PortableItem(
                id: item.id,
                createdAt: item.createdAt,
                lastUsedAt: item.lastUsedAt,
                sourceBundleID: item.sourceBundleID,
                sourceAppName: item.sourceAppName,
                kinds: item.kindsRaw,
                preview: item.preview,
                plainText: item.plainText,
                imageText: item.imageText,
                webURLString: item.webURLString,
                colorHex: item.colorHex,
                contentHash: item.contentHash,
                isFavorite: item.isFavorite,
                pinboardName: item.pinboard?.name,
                imageBase64: (item.imageFullData ?? item.imageData)?.base64EncodedString()
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(portable)
    }

    @MainActor
    static func `import`(_ data: Data, into context: ModelContext) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let portable = try decoder.decode([PortableItem].self, from: data)
        let pinboardCache: [String: Pinboard] = Dictionary(
            uniqueKeysWithValues: ((try? context.fetch(FetchDescriptor<Pinboard>())) ?? []).map { ($0.name, $0) }
        )
        var inserted: [ClipboardItem] = []
        for portableItem in portable {
            let hash = portableItem.contentHash
            let exists = (try? context.fetch(FetchDescriptor<ClipboardItem>(predicate: #Predicate { $0.contentHash == hash })))?.first
            guard exists == nil else { continue }
            let item = ClipboardItem(
                id: portableItem.id,
                createdAt: portableItem.createdAt,
                lastUsedAt: portableItem.lastUsedAt,
                sourceBundleID: portableItem.sourceBundleID,
                sourceAppName: portableItem.sourceAppName,
                kinds: Set(portableItem.kinds.compactMap(ClipboardKind.init(rawValue:))),
                preview: portableItem.preview,
                plainText: portableItem.plainText,
                imageData: portableItem.imageBase64.flatMap { Data(base64Encoded: $0) },
                imageText: portableItem.imageText,
                webURLString: portableItem.webURLString,
                colorHex: portableItem.colorHex,
                contentHash: portableItem.contentHash,
                isFavorite: portableItem.isFavorite,
                pinboard: portableItem.pinboardName.flatMap { pinboardCache[$0] }
            )
            context.insert(item)
            inserted.append(item)
        }
        try context.save()
        // Backfill the FTS index after the SwiftData transaction so relationships resolve.
        for item in inserted {
            SearchIndex.shared.upsert(item: item)
        }
    }

    /// Re-index every existing item. Call this on first launch of a new schema to
    /// repopulate `index.sqlite` after schema changes.
    @MainActor
    static func reindexAll(context: ModelContext) {
        let items = (try? context.fetch(FetchDescriptor<ClipboardItem>())) ?? []
        for item in items {
            SearchIndex.shared.upsert(item: item)
        }
    }
}
