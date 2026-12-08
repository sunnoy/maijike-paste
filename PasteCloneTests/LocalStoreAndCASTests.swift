import Foundation
import SQLite3
import XCTest
@testable import PasteClone

final class LocalStoreAndCASTests: XCTestCase {
    private var tempDir: URL!
    private var store: LocalStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasteCloneTests-Store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LocalStore(baseDirectory: tempDir)
    }

    override func tearDownWithError() throws {
        store = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    func testSQLiteJournalModeIsWALAndDefaultSeededPinboards() throws {
        var db: OpaquePointer?
        let rc = sqlite3_open_v2(store.dbURL.path, &db, SQLITE_OPEN_READONLY, nil)
        XCTAssertEqual(rc, SQLITE_OK)
        defer { sqlite3_close_v2(db) }

        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let mode = sqlite3_column_text(stmt, 0).map { String(cString: $0).lowercased() }
        XCTAssertEqual(mode, "wal")

        let boards = store.fetchPinboards()
        XCTAssertEqual(boards.map(\.name), ["mima", "暂存", "常用"])
        XCTAssertEqual(boards.first(where: { $0.name == "mima" })?.isPrivate, true)
        XCTAssertEqual(boards.first(where: { $0.name == "暂存" })?.isPrivate, false)
        XCTAssertEqual(boards.first(where: { $0.name == "常用" })?.isPrivate, false)
    }

    func testCASBlobStoreShardingDedupAndGC() throws {
        let casDir = tempDir.appendingPathComponent("isolated-cas", isDirectory: true)
        let cas = CASBlobStore(rootDirectory: casDir)

        let payloadA = Data("hello-cas-blob".utf8)
        let payloadB = Data("second-cas-blob".utf8)

        let hashA1 = try cas.put(payloadA)
        let hashA2 = try cas.put(payloadA)
        XCTAssertEqual(hashA1, hashA2)
        XCTAssertEqual(hashA1.count, 64)

        let urlA = cas.url(for: hashA1)
        XCTAssertEqual(urlA.deletingLastPathComponent().lastPathComponent, String(hashA1.prefix(2)))
        XCTAssertTrue(cas.contains(hashA1))
        XCTAssertEqual(cas.get(hashA1), payloadA)

        // Modify mtime/attrs check: second put skips write if target exists
        let attrsBefore = try FileManager.default.attributesOfItem(atPath: urlA.path)
        let inodeBefore = attrsBefore[.systemFileNumber] as? NSNumber
        _ = try cas.put(payloadA)
        let attrsAfter = try FileManager.default.attributesOfItem(atPath: urlA.path)
        let inodeAfter = attrsAfter[.systemFileNumber] as? NSNumber
        XCTAssertEqual(inodeBefore, inodeAfter)

        let hashB = try cas.put(payloadB)
        XCTAssertTrue(cas.contains(hashB))

        let deleted = try cas.deleteUnreferenced(keeping: [hashA1])
        XCTAssertEqual(deleted, 1)
        XCTAssertTrue(cas.contains(hashA1))
        XCTAssertFalse(cas.contains(hashB))

        try cas.wipeAll()
        XCTAssertFalse(cas.contains(hashA1))
        XCTAssertTrue(FileManager.default.fileExists(atPath: casDir.path))
    }

    func testClipboardItemCRUDAndUpsertDedup() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let snap1 = PasteboardSnapshot(
            capturedAt: t0,
            sourceBundleID: "com.apple.TextEdit",
            sourceAppName: "TextEdit",
            kinds: [.text],
            plainText: "Alpha snippet",
            rtfData: nil,
            htmlData: nil,
            imageData: nil,
            imageFullData: nil,
            imageText: nil,
            imagePixelWidth: 0,
            imagePixelHeight: 0,
            fileURLs: [],
            webURL: nil,
            colorHex: nil,
            contentHash: "hash-alpha",
            rawPasteboardItems: nil,
            rawUTITypes: ["public.utf8-plain-text"]
        )

        let first = try store.upsertCapture(snap1)
        XCTAssertTrue(first.inserted)
        XCTAssertEqual(first.item.plainText, "Alpha snippet")

        // Duplicate contentHash updates lastUsedAt without inserting a new row
        let t1 = t0.addingTimeInterval(30)
        let snapDup = PasteboardSnapshot(
            capturedAt: t1,
            sourceBundleID: "com.apple.TextEdit",
            sourceAppName: "TextEdit",
            kinds: [.text],
            plainText: "Alpha snippet",
            rtfData: nil,
            htmlData: nil,
            imageData: nil,
            imageFullData: nil,
            imageText: nil,
            imagePixelWidth: 0,
            imagePixelHeight: 0,
            fileURLs: [],
            webURL: nil,
            colorHex: nil,
            contentHash: "hash-alpha",
            rawPasteboardItems: nil
        )
        let second = try store.upsertCapture(snapDup)
        XCTAssertFalse(second.inserted)
        XCTAssertEqual(second.item.id, first.item.id)
        XCTAssertEqual(second.item.lastUsedAt.timeIntervalSince1970, t1.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(store.fetchItems(limit: 20).count, 1)

        // insertItem + touchItem ordering
        let beta = ClipboardItem(
            createdAt: t0.addingTimeInterval(10),
            lastUsedAt: t0.addingTimeInterval(10),
            kinds: [.text],
            preview: "Beta",
            plainText: "Beta",
            contentHash: "hash-beta"
        )
        let persistedBeta = try store.insertItem(beta, rawPasteboardItems: Data("raw-beta".utf8))
        XCTAssertNotNil(persistedBeta.rawItemsHash)
        XCTAssertEqual(store.fetchItems(limit: 20).first?.id, first.item.id)

        try store.touchItem(id: persistedBeta.id, at: t0.addingTimeInterval(60))
        XCTAssertEqual(store.fetchItems(limit: 20).first?.id, persistedBeta.id)

        // Favorite
        try store.setFavorite(id: first.item.id, isFavorite: true)
        let favItem = try XCTUnwrap(store.fetchItem(id: first.item.id))
        XCTAssertTrue(favItem.isFavorite)
        XCTAssertEqual(favItem.revision, 1)

        // Pin & unpin
        let boards = store.fetchPinboards()
        let board = try XCTUnwrap(boards.first(where: { $0.name == "暂存" }))
        try store.pin(itemIDs: [first.item.id], to: board.id)
        let pinned = try XCTUnwrap(store.fetchItem(id: first.item.id))
        XCTAssertEqual(pinned.pinboardID, board.id)
        XCTAssertEqual(pinned.revision, 2)

        // Rename (updateTitle) & clearing whitespace to nil
        try store.updateTitle(id: first.item.id, title: "  My Alias  ")
        let renamed = try XCTUnwrap(store.fetchItem(id: first.item.id))
        XCTAssertEqual(renamed.title, "My Alias")
        XCTAssertEqual(renamed.revision, 3)

        try store.updateTitle(id: first.item.id, title: "   ")
        XCTAssertNil(store.fetchItem(id: first.item.id)?.title)

        // updateContent + content_hash collision fallback
        let richItem = ClipboardItem(
            kinds: [.richText],
            preview: "Rich text",
            plainText: "Rich text",
            contentHash: "hash-rich",
            pinboardID: board.id
        )
        let insertedRich = try store.insertItem(richItem, rtfData: Data("{\\rtf1 Rich}".utf8))
        XCTAssertNotNil(insertedRich.rtfHash)

        // Edit rich item to match existing plain text of Beta -> triggers content_hash collision fallback
        let betaUpdated = try XCTUnwrap(store.fetchItem(id: persistedBeta.id))
        try store.updateContent(id: betaUpdated.id, plainText: "Unique Target Text")
        try store.updateContent(id: insertedRich.id, plainText: "Unique Target Text")

        let editedRich = try XCTUnwrap(store.fetchItem(id: insertedRich.id))
        XCTAssertEqual(editedRich.plainText, "Unique Target Text")
        XCTAssertEqual(editedRich.pinboardID, board.id)
        XCTAssertEqual(editedRich.contentHash, "edited-\(insertedRich.id.uuidString)")
        XCTAssertNil(editedRich.rtfHash)
        XCTAssertTrue(editedRich.kinds.contains(.text))
        XCTAssertFalse(editedRich.kinds.contains(.richText))

        // Delete + GC unreferenced blobs
        try store.deleteItems(ids: [persistedBeta.id])
        XCTAssertNil(store.fetchItem(id: persistedBeta.id))
        let gcRemoved = try store.gcUnreferencedBlobs()
        XCTAssertGreaterThanOrEqual(gcRemoved, 1)
    }

    func testPinboardCRUDReorderAndPrivacyFlag() throws {
        let initial = store.fetchPinboards()
        let custom = try store.createPinboard(name: "Secrets", symbolName: "lock", colorToken: "blue", isPrivate: true)
        XCTAssertTrue(custom.isPrivate)

        try store.setPinboardPrivate(id: custom.id, isPrivate: false)
        let updated = store.fetchPinboards().first(where: { $0.id == custom.id })
        XCTAssertEqual(updated?.isPrivate, false)

        let reversedIDs = (initial + [custom]).reversed().map(\.id)
        try store.reorderPinboards(orderedIDs: reversedIDs)
        let reordered = store.fetchPinboards()
        XCTAssertEqual(reordered.map(\.id), reversedIDs)

        let item = ClipboardItem(kinds: [.text], preview: "Pinned", plainText: "Pinned", contentHash: "pin-1", pinboardID: custom.id)
        try store.insertItem(item)
        try store.deletePinboard(id: custom.id)
        XCTAssertFalse(store.fetchPinboards().contains(where: { $0.id == custom.id }))
        XCTAssertNil(store.fetchItem(id: item.id)?.pinboardID)
    }

    func testImportExportV2RoundTripAndLegacyV1Compatibility() throws {
        let privBoard = try store.createPinboard(name: "Vault", symbolName: "lock", colorToken: "purple", isPrivate: true)
        let thumbBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x01, 0x02, 0x03])
        let fullBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x04, 0x05, 0x06, 0x07])
        let rtfBytes = Data("{\\rtf1\\ansi Hello}".utf8)

        let itemA = ClipboardItem(
            sourceBundleID: "com.apple.Safari",
            sourceAppName: "Safari",
            kinds: [.text, .richText],
            title: "VaultSecretAlias",
            preview: "Secret content",
            plainText: "Secret content",
            contentHash: "export-hash-a",
            isFavorite: true,
            pinboardID: privBoard.id,
            displayOrderInPinboard: 3,
            rawUTITypes: ["public.utf8-plain-text", "public.rtf"]
        )
        let itemImg = ClipboardItem(
            kinds: [.image],
            preview: "100 × 80",
            imagePixelWidth: 100,
            imagePixelHeight: 80,
            contentHash: "export-hash-img"
        )
        try store.insertItem(itemA, rtfData: rtfBytes)
        try store.insertItem(itemImg, thumbnailData: thumbBytes, imageFullData: fullBytes)

        let exportedData = try ImportExport.export(from: store)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedV2 = try decoder.decode(ImportExport.PortableBackup.self, from: exportedData)
        XCTAssertEqual(decodedV2.version, 2)
        XCTAssertTrue(decodedV2.pinboards.contains(where: { $0.name == "Vault" && $0.isPrivate }))

        // Import into a brand new isolated store
        let destDir = tempDir.appendingPathComponent("dest-store", isDirectory: true)
        let destStore = LocalStore(baseDirectory: destDir)
        let importedCount = try ImportExport.import(exportedData, into: destStore)
        XCTAssertEqual(importedCount, 2)

        let destBoards = destStore.fetchPinboards()
        let destVault = try XCTUnwrap(destBoards.first(where: { $0.name == "Vault" }))
        XCTAssertTrue(destVault.isPrivate)
        XCTAssertEqual(destVault.colorToken, "purple")

        let destItemA = try XCTUnwrap(destStore.fetchItem(id: itemA.id))
        XCTAssertEqual(destItemA.title, "VaultSecretAlias")
        XCTAssertTrue(destItemA.isFavorite)
        XCTAssertEqual(destItemA.pinboardID, destVault.id)
        XCTAssertEqual(destItemA.rawUTITypes, ["public.utf8-plain-text", "public.rtf"])
        XCTAssertEqual(destStore.blobData(for: destItemA.rtfHash), rtfBytes)

        let destImg = try XCTUnwrap(destStore.fetchItem(id: itemImg.id))
        XCTAssertEqual(destStore.blobData(for: destImg.thumbnailHash), thumbBytes)
        XCTAssertEqual(destStore.blobData(for: destImg.imageFullHash), fullBytes)

        // FTS5 index populated on import (alias searchable)
        let ftsHits = destStore.search(SearchQuery(text: "VaultSecretAlias"), limit: 10)
        XCTAssertEqual(ftsHits.map(\.item.id), [itemA.id])

        // Re-importing same backup deduplicates by contentHash
        let secondImport = try ImportExport.import(exportedData, into: destStore)
        XCTAssertEqual(secondImport, 0)

        // Legacy v1 [PortableItem] JSON array compatibility
        let legacyItemID = UUID()
        let legacyPNG = Data([0x89, 0x50, 0x4E, 0x47, 0xAA, 0xBB])
        let legacyItems = [
            ImportExport.PortableItem(
                id: legacyItemID,
                createdAt: .now,
                lastUsedAt: .now,
                sourceBundleID: "com.apple.Notes",
                sourceAppName: "Notes",
                kinds: ["image"],
                title: "LegacyPic",
                preview: "Legacy pic",
                plainText: nil,
                imageText: nil,
                webURLString: nil,
                colorHex: nil,
                contentHash: "legacy-v1-hash",
                isFavorite: false,
                pinboardID: nil,
                pinboardName: "LegacyBoard",
                imagePixelWidth: 64,
                imagePixelHeight: 64,
                displayOrderInPinboard: nil,
                thumbnailBase64: nil,
                imageBase64: legacyPNG.base64EncodedString(),
                rtfBase64: nil,
                htmlBase64: nil,
                rawItemsBase64: nil,
                rawUTITypes: nil
            )
        ]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let v1Data = try encoder.encode(legacyItems)

        let v1Store = LocalStore(baseDirectory: tempDir.appendingPathComponent("v1-store", isDirectory: true))
        let v1Count = try ImportExport.import(v1Data, into: v1Store)
        XCTAssertEqual(v1Count, 1)
        let v1Board = try XCTUnwrap(v1Store.fetchPinboards().first(where: { $0.name == "LegacyBoard" }))
        let v1Restored = try XCTUnwrap(v1Store.fetchItem(id: legacyItemID))
        XCTAssertEqual(v1Restored.pinboardID, v1Board.id)
        XCTAssertEqual(v1Store.blobData(for: v1Restored.imageFullHash), legacyPNG)
        XCTAssertEqual(v1Store.blobData(for: v1Restored.thumbnailHash), legacyPNG)
    }

    func testResetAllLocalDataWipesDBCASLegacyFilesAndReseeds() throws {
        // Create legacy SwiftData/index files in tempDir
        let legacyNames = ["default.store", "default.store-wal", "Default.store-shm", "index.sqlite", "index.sqlite-shm"]
        for name in legacyNames {
            try Data("legacy".utf8).write(to: tempDir.appendingPathComponent(name))
        }

        let customBoard = try store.createPinboard(name: "CustomBoard", isPrivate: false)
        let item = ClipboardItem(
            kinds: [.text],
            title: "WillBeWiped",
            preview: "Wipe me",
            plainText: "Wipe me",
            contentHash: "wipe-hash",
            pinboardID: customBoard.id
        )
        let inserted = try store.insertItem(item, rtfData: Data("{\\rtf1 wipe}".utf8))
        let rtfHash = try XCTUnwrap(inserted.rtfHash)
        XCTAssertTrue(store.blobs.contains(rtfHash))

        try store.resetAllLocalData()

        XCTAssertTrue(store.fetchItems(limit: 50).isEmpty)
        XCTAssertFalse(store.blobs.contains(rtfHash))
        for name in legacyNames {
            XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(name).path))
        }

        let reseededBoards = store.fetchPinboards()
        XCTAssertEqual(reseededBoards.map(\.name), ["mima", "暂存", "常用"])
        XCTAssertEqual(reseededBoards.first(where: { $0.name == "mima" })?.isPrivate, true)
    }
}
