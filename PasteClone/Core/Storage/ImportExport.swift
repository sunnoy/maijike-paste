import Foundation

enum ImportExport {
    struct PortablePinboard: Codable, Sendable, Equatable {
        let id: UUID
        let name: String
        let sortOrder: Int
        let symbolName: String
        let colorToken: String?
        let isPrivate: Bool
        let createdAt: Date
    }

    struct PortableItem: Codable, Sendable {
        let id: UUID
        let createdAt: Date
        let lastUsedAt: Date
        let sourceBundleID: String?
        let sourceAppName: String?
        let kinds: [String]
        let title: String?
        let preview: String
        let plainText: String?
        let imageText: String?
        let webURLString: String?
        let colorHex: String?
        let contentHash: String
        let isFavorite: Bool
        let pinboardID: UUID?
        let pinboardName: String?
        let imagePixelWidth: Int?
        let imagePixelHeight: Int?
        let displayOrderInPinboard: Int?
        let thumbnailBase64: String?
        let imageBase64: String?
        let rtfBase64: String?
        let htmlBase64: String?
        let rawItemsBase64: String?
        let rawUTITypes: [String]?
    }

    struct PortableBackup: Codable, Sendable {
        var version: Int = 2
        var exportedAt: Date = .now
        var pinboards: [PortablePinboard]
        var items: [PortableItem]
    }

    static func export(from store: LocalStore = .shared) throws -> Data {
        let boards = store.fetchPinboards()
        let boardByID = Dictionary(uniqueKeysWithValues: boards.map { ($0.id, $0) })
        let items = store.fetchAllItemsForExport()

        let portablePinboards = boards.map {
            PortablePinboard(
                id: $0.id,
                name: $0.name,
                sortOrder: $0.sortOrder,
                symbolName: $0.symbolName,
                colorToken: $0.colorToken,
                isPrivate: $0.isPrivate,
                createdAt: $0.createdAt
            )
        }

        let portableItems = items.map { item in
            let boardName = item.pinboardID.flatMap { boardByID[$0]?.name }
            return PortableItem(
                id: item.id,
                createdAt: item.createdAt,
                lastUsedAt: item.lastUsedAt,
                sourceBundleID: item.sourceBundleID,
                sourceAppName: item.sourceAppName,
                kinds: item.kinds.map(\.rawValue).sorted(),
                title: item.title,
                preview: item.preview,
                plainText: item.plainText,
                imageText: item.imageText,
                webURLString: item.webURLString,
                colorHex: item.colorHex,
                contentHash: item.contentHash,
                isFavorite: item.isFavorite,
                pinboardID: item.pinboardID,
                pinboardName: boardName,
                imagePixelWidth: item.imagePixelWidth,
                imagePixelHeight: item.imagePixelHeight,
                displayOrderInPinboard: item.displayOrderInPinboard,
                thumbnailBase64: store.blobData(for: item.thumbnailHash)?.base64EncodedString(),
                imageBase64: store.blobData(for: item.imageFullHash)?.base64EncodedString(),
                rtfBase64: store.blobData(for: item.rtfHash)?.base64EncodedString(),
                htmlBase64: store.blobData(for: item.htmlHash)?.base64EncodedString(),
                rawItemsBase64: store.blobData(for: item.rawItemsHash)?.base64EncodedString(),
                rawUTITypes: item.rawUTITypes.isEmpty ? nil : item.rawUTITypes
            )
        }

        let backup = PortableBackup(
            version: 2,
            exportedAt: .now,
            pinboards: portablePinboards,
            items: portableItems
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    @discardableResult
    static func `import`(_ data: Data, into store: LocalStore = .shared) throws -> Int {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let pinboards: [Pinboard]
        let portableItems: [PortableItem]

        if let v2 = try? decoder.decode(PortableBackup.self, from: data) {
            pinboards = v2.pinboards.map {
                Pinboard(
                    id: $0.id,
                    name: $0.name,
                    sortOrder: $0.sortOrder,
                    symbolName: $0.symbolName,
                    colorToken: $0.colorToken,
                    isPrivate: $0.isPrivate,
                    createdAt: $0.createdAt
                )
            }
            portableItems = v2.items
        } else {
            // Fallback to legacy v1 [PortableItem] array
            portableItems = try decoder.decode([PortableItem].self, from: data)
            pinboards = []
        }

        let boardNameByID = Dictionary(uniqueKeysWithValues: pinboards.map { ($0.id, $0.name) })
        var pinboardNamesByItemID: [UUID: String] = [:]
        var entries: [(
            item: ClipboardItem,
            thumbnailData: Data?,
            imageFullData: Data?,
            rtfData: Data?,
            htmlData: Data?,
            rawPasteboardItems: Data?
        )] = []
        entries.reserveCapacity(portableItems.count)

        for p in portableItems {
            let kinds = Set(p.kinds.compactMap(ClipboardKind.init(rawValue:)))
            let resolvedBoardName = p.pinboardName ?? p.pinboardID.flatMap { boardNameByID[$0] }
            if let resolvedBoardName, !resolvedBoardName.isEmpty {
                pinboardNamesByItemID[p.id] = resolvedBoardName
            }

            let thumbData = p.thumbnailBase64.flatMap { Data(base64Encoded: $0) }
            let imageData = p.imageBase64.flatMap { Data(base64Encoded: $0) }
            let rtfData = p.rtfBase64.flatMap { Data(base64Encoded: $0) }
            let htmlData = p.htmlBase64.flatMap { Data(base64Encoded: $0) }
            let rawData = p.rawItemsBase64.flatMap { Data(base64Encoded: $0) }

            let item = ClipboardItem(
                id: p.id,
                createdAt: p.createdAt,
                lastUsedAt: p.lastUsedAt,
                sourceBundleID: p.sourceBundleID,
                sourceAppName: p.sourceAppName,
                kinds: kinds,
                title: p.title,
                preview: p.preview,
                plainText: p.plainText,
                imageText: p.imageText,
                imagePixelWidth: p.imagePixelWidth ?? 0,
                imagePixelHeight: p.imagePixelHeight ?? 0,
                webURLString: p.webURLString,
                colorHex: p.colorHex,
                contentHash: p.contentHash,
                isFavorite: p.isFavorite,
                pinboardID: p.pinboardID,
                displayOrderInPinboard: p.displayOrderInPinboard,
                revision: 0,
                rawUTITypes: p.rawUTITypes ?? []
            )

            // For legacy v1 exports, `imageBase64` held the primary image data; store as full image
            // and also use as thumbnail if no dedicated thumbnailBase64 was present.
            let effectiveThumb = thumbData ?? (p.thumbnailBase64 == nil ? imageData : nil)
            entries.append((
                item: item,
                thumbnailData: effectiveThumb,
                imageFullData: imageData,
                rtfData: rtfData,
                htmlData: htmlData,
                rawPasteboardItems: rawData
            ))
        }

        return try store.importItemsAndPinboards(
            pinboards: pinboards,
            items: entries,
            pinboardNamesByItemID: pinboardNamesByItemID
        )
    }
}
