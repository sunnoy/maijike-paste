import CryptoKit
import Foundation
import SQLite3

extension Notification.Name {
    static let localStoreDidChange = Notification.Name("PasteClone.localStoreDidChange")
    static let localStoreDidReset = Notification.Name("PasteClone.localStoreDidReset")
}

enum LocalStoreError: Error, LocalizedError, Sendable {
    case databaseUnavailable
    case sqliteError(code: Int32, message: String)
    case itemNotFound(UUID)
    case invalidBackupData(String)

    var errorDescription: String? {
        switch self {
        case .databaseUnavailable:
            return "Local database is unavailable."
        case .sqliteError(let code, let message):
            return "SQLite error (\(code)): \(message)"
        case .itemNotFound(let id):
            return "Clipboard item not found: \(id.uuidString)"
        case .invalidBackupData(let reason):
            return "Invalid backup data: \(reason)"
        }
    }
}

/// Thread-safe via internal serial DispatchQueue; synchronous methods allow seamless calls from
/// @MainActor UI, ClipboardWatcher.pollOnce(synchronousCommit: true), and AppIntents.
/// Posts `.localStoreDidChange` / `.localStoreDidReset` on MainActor.
final class LocalStore: @unchecked Sendable {
    static let shared = LocalStore()

    let baseDirectory: URL
    let dbURL: URL
    let blobs: CASBlobStore

    private let queue = DispatchQueue(label: "com.research.pasteclone.localstore")
    nonisolated(unsafe) private var db: OpaquePointer?

    init(baseDirectory: URL? = nil) {
        let resolvedDir: URL
        if let baseDirectory {
            resolvedDir = baseDirectory
        } else {
            let support = (try? FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
            resolvedDir = support.appendingPathComponent("PasteClone", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: resolvedDir, withIntermediateDirectories: true)
        self.baseDirectory = resolvedDir
        self.dbURL = resolvedDir.appendingPathComponent("pasteclone.sqlite")
        self.blobs = CASBlobStore(rootDirectory: resolvedDir.appendingPathComponent("cas", isDirectory: true))

        queue.sync {
            openAndInitializeDatabaseLocked()
        }
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    // MARK: - Initialization & Self-Healing

    private func openAndInitializeDatabaseLocked() {
        if openAndVerifyLocked() {
            seedIfNeededLocked()
            return
        }

        // Database is corrupt or unreadable — move aside and rebuild cleanly.
        closeDatabaseLocked()
        quarantineCorruptFilesLocked()
        if openAndVerifyLocked() {
            seedIfNeededLocked()
        }
    }

    private func openAndVerifyLocked() -> Bool {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(dbURL.path, &handle, flags, nil)
        guard openRC == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return false
        }
        self.db = handle

        let pragmas = [
            "PRAGMA journal_mode=WAL;",
            "PRAGMA synchronous=NORMAL;",
            "PRAGMA foreign_keys=ON;",
            "PRAGMA busy_timeout=5000;",
        ]
        for sql in pragmas {
            let rc = sqlite3_exec(handle, sql, nil, nil, nil)
            if rc == SQLITE_CORRUPT || rc == SQLITE_NOTADB {
                return false
            }
        }

        // Integrity quick check before schema creation
        var checkStmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(handle, "PRAGMA quick_check;", -1, &checkStmt, nil)
        defer { sqlite3_finalize(checkStmt) }
        guard prepRC == SQLITE_OK else {
            return false
        }
        guard sqlite3_step(checkStmt) == SQLITE_ROW,
              let cstr = sqlite3_column_text(checkStmt, 0),
              String(cString: cstr).lowercased() == "ok" else {
            return false
        }

        return createSchemaLocked()
    }

    private func closeDatabaseLocked() {
        if let db {
            sqlite3_close_v2(db)
            self.db = nil
        }
    }

    private func quarantineCorruptFilesLocked() {
        let fm = FileManager.default
        let stamp = Int(Date().timeIntervalSince1970)
        for suffix in ["", "-wal", "-shm"] {
            let path = dbURL.path + suffix
            if fm.fileExists(atPath: path) {
                let backupPath = dbURL.path + ".corrupt-\(stamp)\(suffix)"
                try? fm.moveItem(atPath: path, toPath: backupPath)
            }
        }
    }

    private func createSchemaLocked() -> Bool {
        guard let db else { return false }
        let statements = [
            """
            CREATE TABLE IF NOT EXISTS meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS pinboards (
                id TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                sort_order INTEGER NOT NULL DEFAULT 0,
                symbol_name TEXT NOT NULL DEFAULT 'pin',
                color_token TEXT,
                is_private INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS items (
                id TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                last_used_at REAL NOT NULL,
                source_bundle_id TEXT,
                source_app_name TEXT,
                kinds_mask INTEGER NOT NULL,
                title TEXT,
                preview TEXT NOT NULL,
                plain_text TEXT,
                image_text TEXT,
                image_pixel_width INTEGER NOT NULL DEFAULT 0,
                image_pixel_height INTEGER NOT NULL DEFAULT 0,
                web_url TEXT,
                color_hex TEXT,
                content_hash TEXT NOT NULL UNIQUE,
                is_favorite INTEGER NOT NULL DEFAULT 0,
                pinboard_id TEXT REFERENCES pinboards(id) ON DELETE SET NULL,
                display_order_in_pinboard INTEGER,
                revision INTEGER NOT NULL DEFAULT 0,
                thumbnail_hash TEXT,
                image_full_hash TEXT,
                rtf_hash TEXT,
                html_hash TEXT,
                raw_items_hash TEXT,
                raw_uti_types TEXT,
                file_bookmarks_blob BLOB,
                file_names TEXT
            );
            """,
            "CREATE INDEX IF NOT EXISTS idx_items_last_used ON items(last_used_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_items_created ON items(created_at DESC);",
            "CREATE INDEX IF NOT EXISTS idx_items_pinboard ON items(pinboard_id, last_used_at DESC);",
            """
            CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
                item_id UNINDEXED,
                app,
                kind,
                title,
                content,
                pinboard,
                tokenize='unicode61 tokenchars ''#$%{}[]_.-'''
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS vocabulary (
                term TEXT PRIMARY KEY,
                count INTEGER NOT NULL DEFAULT 1
            );
            """,
            """
            CREATE TABLE IF NOT EXISTS ocr_queue (
                id TEXT PRIMARY KEY,
                added_at REAL NOT NULL
            );
            """,
            "INSERT OR REPLACE INTO meta(key, value) VALUES('schema_version', '1');",
        ]

        for sql in statements {
            let rc = sqlite3_exec(db, sql, nil, nil, nil)
            if rc != SQLITE_OK {
                return false
            }
        }
        return true
    }

    // MARK: - Pinboards

    func seedIfNeeded() {
        queue.sync {
            seedIfNeededLocked()
        }
    }

    private func seedIfNeededLocked() {
        guard let db else { return }
        var stmt: OpaquePointer?
        var count = 0
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM pinboards;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int(stmt, 0))
            }
        }
        sqlite3_finalize(stmt)
        guard count == 0 else { return }

        let now = Date.now.timeIntervalSince1970
        let insertSQL = """
            INSERT INTO pinboards(id, name, sort_order, symbol_name, color_token, is_private, created_at)
            VALUES(?, ?, ?, ?, ?, ?, ?);
        """
        try? inTransactionLocked {
            for (index, seed) in Pinboard.defaultSeed.enumerated() {
                var ins: OpaquePointer?
                guard sqlite3_prepare_v2(db, insertSQL, -1, &ins, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(ins) }
                bindText(ins, 1, UUID().uuidString)
                bindText(ins, 2, seed.name)
                sqlite3_bind_int(ins, 3, Int32(index))
                bindText(ins, 4, seed.symbol)
                bindText(ins, 5, seed.colorToken)
                sqlite3_bind_int(ins, 6, seed.isPrivate ? 1 : 0)
                sqlite3_bind_double(ins, 7, now + Double(index) * 0.001)
                guard sqlite3_step(ins) == SQLITE_DONE else {
                    throw lastSQLiteErrorLocked()
                }
            }
        }
    }

    func fetchPinboards() -> [Pinboard] {
        queue.sync {
            fetchPinboardsLocked()
        }
    }

    private func fetchPinboardsLocked() -> [Pinboard] {
        guard let db else { return [] }
        let sql = """
            SELECT id, name, sort_order, symbol_name, color_token, is_private, created_at
            FROM pinboards
            ORDER BY sort_order ASC, created_at ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var boards: [Pinboard] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr),
                  let name = columnText(stmt, 1) else {
                continue
            }
            let sortOrder = Int(sqlite3_column_int(stmt, 2))
            let symbolName = columnText(stmt, 3) ?? "pin"
            let colorToken = columnText(stmt, 4)
            let isPrivate = sqlite3_column_int(stmt, 5) != 0
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
            boards.append(Pinboard(
                id: id,
                name: name,
                sortOrder: sortOrder,
                symbolName: symbolName,
                colorToken: colorToken,
                isPrivate: isPrivate,
                createdAt: createdAt
            ))
        }
        return boards
    }

    func createPinboard(
        name: String,
        symbolName: String = "pin",
        colorToken: String? = nil,
        isPrivate: Bool = false
    ) throws -> Pinboard {
        let board = try queue.sync { () -> Pinboard in
            guard let db else { throw LocalStoreError.databaseUnavailable }
            var nextOrder = 0
            var maxStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM pinboards;", -1, &maxStmt, nil) == SQLITE_OK {
                if sqlite3_step(maxStmt) == SQLITE_ROW {
                    nextOrder = Int(sqlite3_column_int(maxStmt, 0))
                }
            }
            sqlite3_finalize(maxStmt)

            let created = Pinboard(
                id: UUID(),
                name: name,
                sortOrder: nextOrder,
                symbolName: symbolName,
                colorToken: colorToken,
                isPrivate: isPrivate,
                createdAt: .now
            )

            let sql = """
                INSERT INTO pinboards(id, name, sort_order, symbol_name, color_token, is_private, created_at)
                VALUES(?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, created.id.uuidString)
            bindText(stmt, 2, created.name)
            sqlite3_bind_int(stmt, 3, Int32(created.sortOrder))
            bindText(stmt, 4, created.symbolName)
            bindOptionalText(stmt, 5, created.colorToken)
            sqlite3_bind_int(stmt, 6, created.isPrivate ? 1 : 0)
            sqlite3_bind_double(stmt, 7, created.createdAt.timeIntervalSince1970)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteErrorLocked()
            }
            return created
        }
        postNotification(.localStoreDidChange)
        return board
    }

    func deletePinboard(id: UUID) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                // Capture affected item IDs so we can refresh their FTS pinboard field
                var affectedIDs: [UUID] = []
                var fetchStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT id FROM items WHERE pinboard_id = ?;", -1, &fetchStmt, nil) == SQLITE_OK {
                    bindText(fetchStmt, 1, id.uuidString)
                    while sqlite3_step(fetchStmt) == SQLITE_ROW {
                        if let str = columnText(fetchStmt, 0), let uuid = UUID(uuidString: str) {
                            affectedIDs.append(uuid)
                        }
                    }
                }
                sqlite3_finalize(fetchStmt)

                var updStmt: OpaquePointer?
                if sqlite3_prepare_v2(
                    db,
                    "UPDATE items SET pinboard_id = NULL, display_order_in_pinboard = NULL, revision = revision + 1 WHERE pinboard_id = ?;",
                    -1,
                    &updStmt,
                    nil
                ) == SQLITE_OK {
                    bindText(updStmt, 1, id.uuidString)
                    guard sqlite3_step(updStmt) == SQLITE_DONE else {
                        sqlite3_finalize(updStmt)
                        throw lastSQLiteErrorLocked()
                    }
                }
                sqlite3_finalize(updStmt)

                var delStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "DELETE FROM pinboards WHERE id = ?;", -1, &delStmt, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(delStmt) }
                bindText(delStmt, 1, id.uuidString)
                guard sqlite3_step(delStmt) == SQLITE_DONE else {
                    throw lastSQLiteErrorLocked()
                }

                for itemID in affectedIDs {
                    try refreshFTSLocked(forItemID: itemID)
                }
            }
        }
        postNotification(.localStoreDidChange)
    }

    func setPinboardPrivate(id: UUID, isPrivate: Bool) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE pinboards SET is_private = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, isPrivate ? 1 : 0)
            bindText(stmt, 2, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteErrorLocked()
            }
        }
        postNotification(.localStoreDidChange)
    }

    func reorderPinboards(orderedIDs: [UUID]) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                let existing = fetchPinboardsLocked()
                let orderedSet = Set(orderedIDs)
                let finalOrder = orderedIDs + existing.map(\.id).filter { !orderedSet.contains($0) }

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "UPDATE pinboards SET sort_order = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }

                for (idx, id) in finalOrder.enumerated() {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_int(stmt, 1, Int32(idx))
                    bindText(stmt, 2, id.uuidString)
                    guard sqlite3_step(stmt) == SQLITE_DONE else {
                        throw lastSQLiteErrorLocked()
                    }
                }
            }
        }
        postNotification(.localStoreDidChange)
    }

    // MARK: - Items CRUD

    func fetchItem(id: UUID) -> ClipboardItem? {
        queue.sync {
            fetchItemLocked(id: id)?.item
        }
    }

    func fetchItems(limit: Int = 120) -> [ClipboardItem] {
        queue.sync {
            guard let db else { return [] }
            let sql = "SELECT \(Self.itemColumnsSQL) FROM items ORDER BY last_used_at DESC LIMIT ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(0, limit)))
            var items: [ClipboardItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let item = Self.decodeItem(from: stmt) {
                    items.append(item)
                }
            }
            return items
        }
    }

    func fetchAllItemsForExport() -> [ClipboardItem] {
        queue.sync {
            guard let db else { return [] }
            let sql = "SELECT \(Self.itemColumnsSQL) FROM items ORDER BY created_at DESC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var items: [ClipboardItem] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let item = Self.decodeItem(from: stmt) {
                    items.append(item)
                }
            }
            return items
        }
    }

    func upsertCapture(_ snapshot: PasteboardSnapshot) throws -> (item: ClipboardItem, inserted: Bool) {
        let result = try queue.sync { () -> (item: ClipboardItem, inserted: Bool) in
            guard let db else { throw LocalStoreError.databaseUnavailable }

            if let existing = fetchItemByContentHashLocked(snapshot.contentHash) {
                var updated = existing.item
                updated.lastUsedAt = snapshot.capturedAt

                var bumpedRevision = false
                if updated.imagePixelWidth == 0 && snapshot.imagePixelWidth > 0 {
                    updated.imagePixelWidth = snapshot.imagePixelWidth
                    updated.imagePixelHeight = snapshot.imagePixelHeight
                    updated.revision += 1
                    bumpedRevision = true
                }

                let sql: String
                if bumpedRevision {
                    sql = """
                        UPDATE items
                        SET last_used_at = ?, image_pixel_width = ?, image_pixel_height = ?, revision = ?
                        WHERE id = ?;
                    """
                } else {
                    sql = "UPDATE items SET last_used_at = ? WHERE id = ?;"
                }

                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, updated.lastUsedAt.timeIntervalSince1970)
                if bumpedRevision {
                    sqlite3_bind_int(stmt, 2, Int32(updated.imagePixelWidth))
                    sqlite3_bind_int(stmt, 3, Int32(updated.imagePixelHeight))
                    sqlite3_bind_int(stmt, 4, Int32(updated.revision))
                    bindText(stmt, 5, updated.id.uuidString)
                } else {
                    bindText(stmt, 2, updated.id.uuidString)
                }
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw lastSQLiteErrorLocked()
                }
                return (updated, false)
            }

            let thumbHash = try snapshot.imageData.map { try blobs.put($0) }
            let fullHash = try snapshot.imageFullData.map { try blobs.put($0) }
            let rtfHash = try snapshot.rtfData.map { try blobs.put($0) }
            let htmlHash = try snapshot.htmlData.map { try blobs.put($0) }
            let rawHash = try snapshot.rawPasteboardItems.map { try blobs.put($0) }

            let bookmarks = snapshot.fileURLs.compactMap { try? $0.bookmarkData() }
            let fileNames = snapshot.fileURLs.map(\.lastPathComponent)

            let item = ClipboardItem(
                id: UUID(),
                createdAt: snapshot.capturedAt,
                lastUsedAt: snapshot.capturedAt,
                sourceBundleID: snapshot.sourceBundleID,
                sourceAppName: snapshot.sourceAppName,
                kinds: snapshot.kinds,
                title: nil,
                preview: snapshot.preview,
                plainText: snapshot.plainText,
                imageText: snapshot.imageText,
                imagePixelWidth: snapshot.imagePixelWidth,
                imagePixelHeight: snapshot.imagePixelHeight,
                webURLString: snapshot.webURL?.absoluteString,
                colorHex: snapshot.colorHex,
                contentHash: snapshot.contentHash.isEmpty ? "item-\(UUID().uuidString)" : snapshot.contentHash,
                isFavorite: false,
                pinboardID: nil,
                displayOrderInPinboard: nil,
                revision: 0,
                thumbnailHash: thumbHash,
                imageFullHash: fullHash,
                rtfHash: rtfHash,
                htmlHash: htmlHash,
                rawItemsHash: rawHash,
                rawUTITypes: snapshot.rawUTITypes,
                fileBookmarks: bookmarks,
                fileNames: fileNames
            )

            try inTransactionLocked {
                let rowid = try insertItemRowLocked(item)
                try upsertFTSLocked(item: item, rowid: rowid, pinboardName: nil)
                if item.kinds.contains(.image) && (fullHash ?? thumbHash) != nil && item.imageText == nil {
                    try enqueueOCRLocked(id: item.id, at: item.createdAt)
                }
            }
            return (item, true)
        }
        postNotification(.localStoreDidChange)
        return result
    }

    @discardableResult
    func insertItem(
        _ item: ClipboardItem,
        thumbnailData: Data? = nil,
        imageFullData: Data? = nil,
        rtfData: Data? = nil,
        htmlData: Data? = nil,
        rawPasteboardItems: Data? = nil
    ) throws -> ClipboardItem {
        let persisted = try queue.sync { () -> ClipboardItem in
            var copy = item
            if copy.contentHash.isEmpty {
                copy.contentHash = "item-\(copy.id.uuidString)"
            }
            if let thumbnailData {
                copy.thumbnailHash = try blobs.put(thumbnailData)
            }
            if let imageFullData {
                copy.imageFullHash = try blobs.put(imageFullData)
            }
            if let rtfData {
                copy.rtfHash = try blobs.put(rtfData)
            }
            if let htmlData {
                copy.htmlHash = try blobs.put(htmlData)
            }
            if let rawPasteboardItems {
                copy.rawItemsHash = try blobs.put(rawPasteboardItems)
            }
            if copy.fileNames.isEmpty && !copy.fileBookmarks.isEmpty {
                copy.fileNames = BookmarkResolver.resolve(copy.fileBookmarks).map(\.lastPathComponent)
            }

            try inTransactionLocked {
                let boardName = copy.pinboardID.flatMap { pinboardNameLocked(for: $0) }
                let rowid = try insertItemRowLocked(copy)
                try upsertFTSLocked(item: copy, rowid: rowid, pinboardName: boardName)
            }
            return copy
        }
        postNotification(.localStoreDidChange)
        return persisted
    }

    func touchItem(id: UUID, at date: Date = .now) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE items SET last_used_at = ? WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            bindText(stmt, 2, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteErrorLocked()
            }
        }
        postNotification(.localStoreDidChange)
    }

    func setFavorite(id: UUID, isFavorite: Bool) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(
                db,
                "UPDATE items SET is_favorite = ?, revision = revision + 1 WHERE id = ?;",
                -1,
                &stmt,
                nil
            ) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, isFavorite ? 1 : 0)
            bindText(stmt, 2, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteErrorLocked()
            }
        }
        postNotification(.localStoreDidChange)
    }

    func pin(itemIDs: [UUID], to pinboardID: UUID?) throws {
        guard !itemIDs.isEmpty else { return }
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                let boardName = pinboardID.flatMap { pinboardNameLocked(for: $0) }
                let sql = """
                    UPDATE items
                    SET pinboard_id = ?,
                        display_order_in_pinboard = CASE WHEN ? IS NULL THEN NULL ELSE display_order_in_pinboard END,
                        revision = revision + 1
                    WHERE id = ?;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }

                for id in itemIDs {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    bindOptionalText(stmt, 1, pinboardID?.uuidString)
                    bindOptionalText(stmt, 2, pinboardID?.uuidString)
                    bindText(stmt, 3, id.uuidString)
                    guard sqlite3_step(stmt) == SQLITE_DONE else {
                        throw lastSQLiteErrorLocked()
                    }
                    try refreshFTSLocked(forItemID: id, knownPinboardName: boardName)
                }
            }
        }
        postNotification(.localStoreDidChange)
    }

    func updateTitle(id: UUID, title: String?) throws {
        let normalized: String? = {
            guard let title else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(
                    db,
                    "UPDATE items SET title = ?, revision = revision + 1 WHERE id = ?;",
                    -1,
                    &stmt,
                    nil
                ) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }
                bindOptionalText(stmt, 1, normalized)
                bindText(stmt, 2, id.uuidString)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw lastSQLiteErrorLocked()
                }
                try refreshFTSLocked(forItemID: id)
            }
        }
        postNotification(.localStoreDidChange)
    }

    func updateContent(id: UUID, plainText: String, webURLString: String? = nil) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                guard let existing = fetchItemLocked(id: id) else {
                    throw LocalStoreError.itemNotFound(id)
                }
                var updated = existing.item

                let newPreview: String
                if !plainText.isEmpty {
                    newPreview = String(plainText.prefix(400))
                } else if let webURLString, !webURLString.isEmpty {
                    newPreview = String(webURLString.prefix(400))
                } else {
                    newPreview = "(empty)"
                }

                var newKinds = updated.kinds
                if let webURLString, !webURLString.isEmpty {
                    newKinds.remove(.richText)
                    newKinds.remove(.html)
                    newKinds.insert(.link)
                    if !plainText.isEmpty {
                        newKinds.insert(.text)
                    }
                    updated.rtfHash = nil
                    updated.htmlHash = nil
                    updated.webURLString = webURLString
                } else if newKinds.contains(.richText) || newKinds.contains(.html) {
                    newKinds.remove(.richText)
                    newKinds.remove(.html)
                    newKinds.insert(.text)
                    updated.rtfHash = nil
                    updated.htmlHash = nil
                } else if newKinds.isEmpty {
                    newKinds.insert(.text)
                }

                updated.plainText = plainText
                updated.preview = newPreview
                updated.kinds = newKinds
                updated.rawItemsHash = nil
                updated.rawUTITypes = []
                updated.revision += 1

                let candidateHash = Self.editedContentHash(plainText: plainText, webURLString: updated.webURLString)
                let finalHash: String
                if hasContentHashCollisionLocked(candidateHash, excludingID: id) {
                    finalHash = "edited-\(id.uuidString)"
                } else {
                    finalHash = candidateHash
                }
                updated.contentHash = finalHash

                let sql = """
                    UPDATE items
                    SET plain_text = ?,
                        web_url = ?,
                        preview = ?,
                        content_hash = ?,
                        kinds_mask = ?,
                        rtf_hash = ?,
                        html_hash = ?,
                        raw_items_hash = NULL,
                        raw_uti_types = NULL,
                        revision = ?
                    WHERE id = ?;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }
                bindOptionalText(stmt, 1, updated.plainText)
                bindOptionalText(stmt, 2, updated.webURLString)
                bindText(stmt, 3, updated.preview)
                bindText(stmt, 4, updated.contentHash)
                sqlite3_bind_int(stmt, 5, Int32(ClipboardKind.mask(for: updated.kinds)))
                bindOptionalText(stmt, 6, updated.rtfHash)
                bindOptionalText(stmt, 7, updated.htmlHash)
                sqlite3_bind_int(stmt, 8, Int32(updated.revision))
                bindText(stmt, 9, id.uuidString)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw lastSQLiteErrorLocked()
                }

                let boardName = updated.pinboardID.flatMap { pinboardNameLocked(for: $0) }
                try upsertFTSLocked(item: updated, rowid: existing.rowid, pinboardName: boardName)
            }
        }
        postNotification(.localStoreDidChange)
    }

    func updateOCRText(id: UUID, text: String) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(
                    db,
                    "UPDATE items SET image_text = ?, revision = revision + 1 WHERE id = ?;",
                    -1,
                    &stmt,
                    nil
                ) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, text)
                bindText(stmt, 2, id.uuidString)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw lastSQLiteErrorLocked()
                }

                var delOCR: OpaquePointer?
                if sqlite3_prepare_v2(db, "DELETE FROM ocr_queue WHERE id = ?;", -1, &delOCR, nil) == SQLITE_OK {
                    bindText(delOCR, 1, id.uuidString)
                    sqlite3_step(delOCR)
                }
                sqlite3_finalize(delOCR)

                try refreshFTSLocked(forItemID: id)
            }
        }
        postNotification(.localStoreDidChange)
    }

    func updateThumbnail(id: UUID, thumbnailData: Data, pixelWidth: Int, pixelHeight: Int) throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            let thumbHash = try blobs.put(thumbnailData)
            let sql = """
                UPDATE items
                SET thumbnail_hash = ?,
                    image_pixel_width = CASE WHEN image_pixel_width = 0 AND ? > 0 THEN ? ELSE image_pixel_width END,
                    image_pixel_height = CASE WHEN image_pixel_height = 0 AND ? > 0 THEN ? ELSE image_pixel_height END,
                    revision = revision + 1
                WHERE id = ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, thumbHash)
            sqlite3_bind_int(stmt, 2, Int32(pixelWidth))
            sqlite3_bind_int(stmt, 3, Int32(pixelWidth))
            sqlite3_bind_int(stmt, 4, Int32(pixelHeight))
            sqlite3_bind_int(stmt, 5, Int32(pixelHeight))
            bindText(stmt, 6, id.uuidString)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw lastSQLiteErrorLocked()
            }
        }
        postNotification(.localStoreDidChange)
    }

    func deleteItems(ids: [UUID]) throws {
        guard !ids.isEmpty else { return }
        try queue.sync {
            guard db != nil else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                for id in ids {
                    try deleteItemLocked(id: id)
                }
            }
        }
        postNotification(.localStoreDidChange)
    }

    // MARK: - Search & Vocabulary

    static func buildFTSQuery(from raw: String) -> String? {
        let tokens = raw
            .split(whereSeparator: { $0.isWhitespace })
            .map { token -> String in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
        guard !tokens.isEmpty else { return nil }
        return tokens.joined(separator: " ")
    }

    func search(_ query: SearchQuery, limit: Int) -> [SearchResultItem] {
        queue.sync {
            searchLocked(query, limit: max(0, limit))
        }
    }

    private func searchLocked(_ query: SearchQuery, limit: Int) -> [SearchResultItem] {
        guard let db, limit > 0 else { return [] }

        var whereClauses: [String] = []
        var bindings: [SQLiteBinding] = []

        let trimmedText = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ftsQuery = Self.buildFTSQuery(from: trimmedText)
        let matchedTerms = trimmedText
            .split(whereSeparator: { $0.isWhitespace })
            .map { rawToken -> String in
                let raw = String(rawToken)
                let stripped = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                return stripped.isEmpty ? raw : stripped
            }

        if let ftsQuery {
            whereClauses.append("items_fts MATCH ?")
            bindings.append(.text(ftsQuery))
        }

        appendFilterClauses(for: query, clauses: &whereClauses, bindings: &bindings)

        if ftsQuery != nil {
            let whereSQL = whereClauses.isEmpty ? "" : "WHERE " + whereClauses.joined(separator: " AND ")
            let sql = """
                SELECT \(Self.qualifiedItemColumnsSQL), snippet(items_fts, 4, '⟪', '⟫', '…', 10)
                FROM items
                JOIN items_fts ON items.rowid = items_fts.rowid
                \(whereSQL)
                ORDER BY items.last_used_at DESC
                LIMIT ?;
            """

            var results: [SearchResultItem] = []
            var seenIDs = Set<UUID>()
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var idx: Int32 = 1
                for binding in bindings {
                    bindValue(stmt, idx, binding)
                    idx += 1
                }
                sqlite3_bind_int(stmt, idx, Int32(limit))

                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let item = Self.decodeItem(from: stmt) {
                        let snippet = columnText(stmt, Self.itemColumnCount)
                        let cleanSnippet = (snippet?.isEmpty == false) ? snippet : nil
                        results.append(SearchResultItem(
                            item: item,
                            snippet: cleanSnippet,
                            matchedTerms: matchedTerms
                        ))
                        seenIDs.insert(item.id)
                    }
                }
            }
            sqlite3_finalize(stmt)

            // Substring fallback for partial mid-word / CJK matches when FTS5 returns fewer than `limit`.
            if results.count < limit && !matchedTerms.isEmpty {
                var fallbackClauses: [String] = []
                var fallbackBindings: [SQLiteBinding] = []
                appendFilterClauses(for: query, clauses: &fallbackClauses, bindings: &fallbackBindings)
                let fallbackWhere = fallbackClauses.isEmpty ? "" : "WHERE " + fallbackClauses.joined(separator: " AND ")
                let fallbackSQL = """
                    SELECT \(Self.qualifiedItemColumnsSQL)
                    FROM items
                    \(fallbackWhere)
                    ORDER BY items.last_used_at DESC
                    LIMIT ?;
                """
                let boardNames = Dictionary(uniqueKeysWithValues: fetchPinboardsLocked().map { ($0.id, $0.name) })
                var fbStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, fallbackSQL, -1, &fbStmt, nil) == SQLITE_OK {
                    var idx: Int32 = 1
                    for binding in fallbackBindings {
                        bindValue(fbStmt, idx, binding)
                        idx += 1
                    }
                    sqlite3_bind_int(fbStmt, idx, Int32(max(limit * 4, 400)))
                    while sqlite3_step(fbStmt) == SQLITE_ROW {
                        if results.count >= limit { break }
                        guard let item = Self.decodeItem(from: fbStmt), !seenIDs.contains(item.id) else {
                            continue
                        }
                        let corpus = Self.searchCorpus(
                            for: item,
                            pinboardName: item.pinboardID.flatMap { boardNames[$0] }
                        )
                        if matchedTerms.allSatisfy({ corpus.localizedStandardContains($0) }) {
                            results.append(SearchResultItem(
                                item: item,
                                snippet: nil,
                                matchedTerms: matchedTerms
                            ))
                            seenIDs.insert(item.id)
                        }
                    }
                }
                sqlite3_finalize(fbStmt)
                if results.count > 1 {
                    results.sort { $0.item.lastUsedAt > $1.item.lastUsedAt }
                }
            }

            return results
        } else {
            // Empty freeText — skip items_fts MATCH completely.
            var plainClauses: [String] = []
            var plainBindings: [SQLiteBinding] = []
            appendFilterClauses(for: query, clauses: &plainClauses, bindings: &plainBindings)
            let whereSQL = plainClauses.isEmpty ? "" : "WHERE " + plainClauses.joined(separator: " AND ")
            let sql = """
                SELECT \(Self.qualifiedItemColumnsSQL)
                FROM items
                \(whereSQL)
                ORDER BY items.last_used_at DESC
                LIMIT ?;
            """
            var results: [SearchResultItem] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var idx: Int32 = 1
                for binding in plainBindings {
                    bindValue(stmt, idx, binding)
                    idx += 1
                }
                sqlite3_bind_int(stmt, idx, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let item = Self.decodeItem(from: stmt) {
                        results.append(SearchResultItem(item: item, snippet: nil, matchedTerms: []))
                    }
                }
            }
            sqlite3_finalize(stmt)
            return results
        }
    }

    private func appendFilterClauses(
        for query: SearchQuery,
        clauses: inout [String],
        bindings: inout [SQLiteBinding]
    ) {
        if !query.pinboardIDs.isEmpty {
            let sortedIDs = query.pinboardIDs.map(\.uuidString).sorted()
            let placeholders = Array(repeating: "?", count: sortedIDs.count).joined(separator: ", ")
            clauses.append("items.pinboard_id IN (\(placeholders))")
            for id in sortedIDs {
                bindings.append(.text(id))
            }
        }
        if query.favoritesOnly {
            clauses.append("items.is_favorite = 1")
        }
        if let bundleID = query.sourceBundleID, !bundleID.isEmpty {
            clauses.append("items.source_bundle_id = ?")
            bindings.append(.text(bundleID))
        }
        if !query.kinds.isEmpty {
            let mask = ClipboardKind.mask(for: query.kinds)
            clauses.append("(items.kinds_mask & ?) != 0")
            bindings.append(.int(Int64(mask)))
        }
        if let dateFilter = query.dateFilter {
            let bounds = Self.dateBounds(for: dateFilter, now: .now)
            clauses.append("items.created_at >= ?")
            bindings.append(.double(bounds.start.timeIntervalSince1970))
            if let end = bounds.end {
                clauses.append("items.created_at < ?")
                bindings.append(.double(end.timeIntervalSince1970))
            }
        }
    }

    func sourceApps(limit: Int = 500) -> [SearchSourceApp] {
        queue.sync {
            guard let db else { return [] }
            let sql = """
                SELECT source_bundle_id,
                       COALESCE(NULLIF(MAX(source_app_name), ''), source_bundle_id) AS app_name
                FROM items
                WHERE source_bundle_id IS NOT NULL AND source_bundle_id != ''
                GROUP BY source_bundle_id
                ORDER BY MAX(last_used_at) DESC
                LIMIT ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(max(0, limit)))

            var apps: [SearchSourceApp] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let bundleID = columnText(stmt, 0), !bundleID.isEmpty else { continue }
                let name = columnText(stmt, 1) ?? bundleID
                apps.append(SearchSourceApp(bundleID: bundleID, name: name))
            }
            return apps
        }
    }

    func recordVocabulary(tokens: [String]) {
        guard !tokens.isEmpty else { return }
        queue.sync {
            guard let db else { return }
            try? inTransactionLocked {
                let sql = "INSERT INTO vocabulary(term, count) VALUES(?, 1) ON CONFLICT(term) DO UPDATE SET count = count + 1;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw lastSQLiteErrorLocked()
                }
                defer { sqlite3_finalize(stmt) }
                for token in tokens {
                    bindText(stmt, 1, token)
                    sqlite3_step(stmt)
                    sqlite3_reset(stmt)
                }
            }
        }
    }

    func loadVocabulary(minimumCount: Int = 1, limit: Int = 5_000) -> [String: Int] {
        queue.sync {
            guard let db else { return [:] }
            var result: [String: Int] = [:]
            let sql = "SELECT term, count FROM vocabulary WHERE count >= ? ORDER BY count DESC LIMIT ?;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int(stmt, 1, Int32(minimumCount))
                sqlite3_bind_int(stmt, 2, Int32(limit))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let term = columnText(stmt, 0) {
                        result[term] = Int(sqlite3_column_int(stmt, 1))
                    }
                }
            }
            sqlite3_finalize(stmt)
            return result
        }
    }

    func blobData(for hash: String?) -> Data? {
        guard let hash, !hash.isEmpty else { return nil }
        return blobs.get(hash)
    }

    // MARK: - Maintenance, Prune & Reset

    func prune(forever: Bool, maxAgeDays: Int, minRetainedCount: Int = 5000) throws -> Int {
        let deletedCount = try queue.sync { () -> Int in
            guard let db else { throw LocalStoreError.databaseUnavailable }
            var rows: [(id: UUID, createdAt: Date, isFavorite: Bool, pinboardID: String?)] = []
            let sql = "SELECT id, created_at, is_favorite, pinboard_id FROM items ORDER BY created_at DESC;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else { continue }
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
                let isFav = sqlite3_column_int(stmt, 2) != 0
                let pinID = columnText(stmt, 3)
                rows.append((id, createdAt, isFav, pinID))
            }
            sqlite3_finalize(stmt)

            guard rows.count > minRetainedCount else { return 0 }
            let extras = rows.dropFirst(minRetainedCount)
            let cutoff = Calendar.current.date(byAdding: .day, value: -max(1, maxAgeDays), to: .now) ?? .distantPast

            var toDelete: [UUID] = []
            for row in extras where !row.isFavorite && row.pinboardID == nil {
                if forever || row.createdAt < cutoff {
                    toDelete.append(row.id)
                }
            }
            guard !toDelete.isEmpty else { return 0 }

            try inTransactionLocked {
                for id in toDelete {
                    try deleteItemLocked(id: id)
                }
            }
            _ = try gcUnreferencedBlobsLocked()
            return toDelete.count
        }
        if deletedCount > 0 {
            postNotification(.localStoreDidChange)
        }
        return deletedCount
    }

    @discardableResult
    func gcUnreferencedBlobs() throws -> Int {
        try queue.sync {
            try gcUnreferencedBlobsLocked()
        }
    }

    private func gcUnreferencedBlobsLocked() throws -> Int {
        guard let db else { throw LocalStoreError.databaseUnavailable }
        var activeHashes = Set<String>()
        let sql = "SELECT thumbnail_hash, image_full_hash, rtf_hash, html_hash, raw_items_hash FROM items;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteErrorLocked()
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            for col: Int32 in 0..<5 {
                if let hash = columnText(stmt, col), !hash.isEmpty {
                    activeHashes.insert(hash)
                }
            }
        }
        return try blobs.deleteUnreferenced(keeping: activeHashes)
    }

    func resetAllLocalData() throws {
        try queue.sync {
            guard let db else { throw LocalStoreError.databaseUnavailable }
            try inTransactionLocked {
                for table in ["items_fts", "items", "pinboards", "vocabulary", "ocr_queue"] {
                    let rc = sqlite3_exec(db, "DELETE FROM \(table);", nil, nil, nil)
                    if rc != SQLITE_OK {
                        throw lastSQLiteErrorLocked()
                    }
                }
            }
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
            try blobs.wipeAll()
            removeLegacyFilesLocked()
            seedIfNeededLocked()
        }
        ThumbnailGenerator.clearCache()
        BookmarkResolver.clearCache()
        postNotification(.localStoreDidReset)
        postNotification(.localStoreDidChange)
    }

    private func removeLegacyFilesLocked() {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        let legacyPrefixes = ["default.store", "Default.store", "index.sqlite", "pasteclone.sqlite.corrupt"]
        for fileURL in contents {
            let name = fileURL.lastPathComponent
            if legacyPrefixes.contains(where: { name.hasPrefix($0) }) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    // MARK: - Backup Import Batch Helper

    @discardableResult
    func importItemsAndPinboards(
        pinboards importedPinboards: [Pinboard],
        items importedEntries: [(
            item: ClipboardItem,
            thumbnailData: Data?,
            imageFullData: Data?,
            rtfData: Data?,
            htmlData: Data?,
            rawPasteboardItems: Data?
        )],
        pinboardNamesByItemID: [UUID: String]
    ) throws -> Int {
        let insertedCount = try queue.sync { () -> Int in
            guard let db else { throw LocalStoreError.databaseUnavailable }

            var existingBoards = fetchPinboardsLocked()
            var boardByID = Dictionary(uniqueKeysWithValues: existingBoards.map { ($0.id, $0) })
            var boardByName = Dictionary(
                existingBoards.map { ($0.name, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            var existingHashes = Set<String>()
            var hashStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT content_hash FROM items;", -1, &hashStmt, nil) == SQLITE_OK {
                while sqlite3_step(hashStmt) == SQLITE_ROW {
                    if let hash = columnText(hashStmt, 0) {
                        existingHashes.insert(hash)
                    }
                }
            }
            sqlite3_finalize(hashStmt)

            var existingIDs = Set<UUID>()
            var idStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT id FROM items;", -1, &idStmt, nil) == SQLITE_OK {
                while sqlite3_step(idStmt) == SQLITE_ROW {
                    if let str = columnText(idStmt, 0), let uuid = UUID(uuidString: str) {
                        existingIDs.insert(uuid)
                    }
                }
            }
            sqlite3_finalize(idStmt)

            var count = 0
            try inTransactionLocked {
                // Upsert / restore pinboards preserving metadata
                for board in importedPinboards {
                    if let existing = boardByID[board.id] {
                        boardByName[board.name] = existing
                    } else if let existingByName = boardByName[board.name] {
                        boardByID[board.id] = existingByName
                    } else {
                        let sql = """
                            INSERT INTO pinboards(id, name, sort_order, symbol_name, color_token, is_private, created_at)
                            VALUES(?, ?, ?, ?, ?, ?, ?);
                        """
                        var stmt: OpaquePointer?
                        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                            throw lastSQLiteErrorLocked()
                        }
                        bindText(stmt, 1, board.id.uuidString)
                        bindText(stmt, 2, board.name)
                        sqlite3_bind_int(stmt, 3, Int32(board.sortOrder))
                        bindText(stmt, 4, board.symbolName)
                        bindOptionalText(stmt, 5, board.colorToken)
                        sqlite3_bind_int(stmt, 6, board.isPrivate ? 1 : 0)
                        sqlite3_bind_double(stmt, 7, board.createdAt.timeIntervalSince1970)
                        let rc = sqlite3_step(stmt)
                        sqlite3_finalize(stmt)
                        guard rc == SQLITE_DONE else {
                            throw lastSQLiteErrorLocked()
                        }
                        boardByID[board.id] = board
                        boardByName[board.name] = board
                        existingBoards.append(board)
                    }
                }

                for entry in importedEntries {
                    var item = entry.item
                    let hash = item.contentHash.isEmpty ? "import-\(item.id.uuidString)" : item.contentHash
                    guard !existingHashes.contains(hash) else { continue }
                    existingHashes.insert(hash)
                    item.contentHash = hash

                    if existingIDs.contains(item.id) {
                        item = ClipboardItem(
                            id: UUID(),
                            createdAt: item.createdAt,
                            lastUsedAt: item.lastUsedAt,
                            sourceBundleID: item.sourceBundleID,
                            sourceAppName: item.sourceAppName,
                            kinds: item.kinds,
                            title: item.title,
                            preview: item.preview,
                            plainText: item.plainText,
                            imageText: item.imageText,
                            imagePixelWidth: item.imagePixelWidth,
                            imagePixelHeight: item.imagePixelHeight,
                            webURLString: item.webURLString,
                            colorHex: item.colorHex,
                            contentHash: hash,
                            isFavorite: item.isFavorite,
                            pinboardID: item.pinboardID,
                            displayOrderInPinboard: item.displayOrderInPinboard,
                            revision: item.revision,
                            thumbnailHash: item.thumbnailHash,
                            imageFullHash: item.imageFullHash,
                            rtfHash: item.rtfHash,
                            htmlHash: item.htmlHash,
                            rawItemsHash: item.rawItemsHash,
                            rawUTITypes: item.rawUTITypes,
                            fileBookmarks: item.fileBookmarks,
                            fileNames: item.fileNames
                        )
                    }
                    existingIDs.insert(item.id)

                    // Resolve pinboardID by ID first, then by name
                    var resolvedBoard: Pinboard?
                    if let pid = item.pinboardID, let byID = boardByID[pid] {
                        resolvedBoard = byID
                    } else if let name = pinboardNamesByItemID[entry.item.id], !name.isEmpty {
                        if let byName = boardByName[name] {
                            resolvedBoard = byName
                        } else {
                            // Create missing pinboard referenced by v1 backup
                            let nextOrder = (existingBoards.map(\.sortOrder).max() ?? -1) + 1
                            let newBoard = Pinboard(name: name, sortOrder: nextOrder)
                            let sql = """
                                INSERT INTO pinboards(id, name, sort_order, symbol_name, color_token, is_private, created_at)
                                VALUES(?, ?, ?, ?, ?, ?, ?);
                            """
                            var bStmt: OpaquePointer?
                            if sqlite3_prepare_v2(db, sql, -1, &bStmt, nil) == SQLITE_OK {
                                bindText(bStmt, 1, newBoard.id.uuidString)
                                bindText(bStmt, 2, newBoard.name)
                                sqlite3_bind_int(bStmt, 3, Int32(newBoard.sortOrder))
                                bindText(bStmt, 4, newBoard.symbolName)
                                bindOptionalText(bStmt, 5, newBoard.colorToken)
                                sqlite3_bind_int(bStmt, 6, 0)
                                sqlite3_bind_double(bStmt, 7, newBoard.createdAt.timeIntervalSince1970)
                                sqlite3_step(bStmt)
                            }
                            sqlite3_finalize(bStmt)
                            boardByID[newBoard.id] = newBoard
                            boardByName[newBoard.name] = newBoard
                            existingBoards.append(newBoard)
                            resolvedBoard = newBoard
                        }
                    }
                    item.pinboardID = resolvedBoard?.id

                    if let thumb = entry.thumbnailData {
                        item.thumbnailHash = try blobs.put(thumb)
                    }
                    if let full = entry.imageFullData {
                        item.imageFullHash = try blobs.put(full)
                    }
                    if let rtf = entry.rtfData {
                        item.rtfHash = try blobs.put(rtf)
                    }
                    if let html = entry.htmlData {
                        item.htmlHash = try blobs.put(html)
                    }
                    if let raw = entry.rawPasteboardItems {
                        item.rawItemsHash = try blobs.put(raw)
                    }

                    let rowid = try insertItemRowLocked(item)
                    try upsertFTSLocked(item: item, rowid: rowid, pinboardName: resolvedBoard?.name)
                    count += 1
                }
            }
            return count
        }

        postNotification(.localStoreDidChange)
        return insertedCount
    }

    // MARK: - Private SQLite Helpers

    private static let itemColumnNames = [
        "id",
        "created_at",
        "last_used_at",
        "source_bundle_id",
        "source_app_name",
        "kinds_mask",
        "title",
        "preview",
        "plain_text",
        "image_text",
        "image_pixel_width",
        "image_pixel_height",
        "web_url",
        "color_hex",
        "content_hash",
        "is_favorite",
        "pinboard_id",
        "display_order_in_pinboard",
        "revision",
        "thumbnail_hash",
        "image_full_hash",
        "rtf_hash",
        "html_hash",
        "raw_items_hash",
        "raw_uti_types",
        "file_bookmarks_blob",
        "file_names",
    ]
    private static let itemColumnCount = Int32(itemColumnNames.count)
    private static let itemColumnsSQL = itemColumnNames.joined(separator: ", ")
    private static let qualifiedItemColumnsSQL = itemColumnNames.map { "items.\($0)" }.joined(separator: ", ")

    private func insertItemRowLocked(_ item: ClipboardItem) throws -> Int64 {
        guard let db else { throw LocalStoreError.databaseUnavailable }
        let placeholders = Array(repeating: "?", count: Self.itemColumnNames.count).joined(separator: ", ")
        let sql = "INSERT INTO items(\(Self.itemColumnsSQL)) VALUES(\(placeholders));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteErrorLocked()
        }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, item.id.uuidString)
        sqlite3_bind_double(stmt, 2, item.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 3, item.lastUsedAt.timeIntervalSince1970)
        bindOptionalText(stmt, 4, item.sourceBundleID)
        bindOptionalText(stmt, 5, item.sourceAppName)
        sqlite3_bind_int(stmt, 6, Int32(ClipboardKind.mask(for: item.kinds)))
        bindOptionalText(stmt, 7, item.title)
        bindText(stmt, 8, item.preview)
        bindOptionalText(stmt, 9, item.plainText)
        bindOptionalText(stmt, 10, item.imageText)
        sqlite3_bind_int(stmt, 11, Int32(item.imagePixelWidth))
        sqlite3_bind_int(stmt, 12, Int32(item.imagePixelHeight))
        bindOptionalText(stmt, 13, item.webURLString)
        bindOptionalText(stmt, 14, item.colorHex)
        bindText(stmt, 15, item.contentHash)
        sqlite3_bind_int(stmt, 16, item.isFavorite ? 1 : 0)
        bindOptionalText(stmt, 17, item.pinboardID?.uuidString)
        if let order = item.displayOrderInPinboard {
            sqlite3_bind_int(stmt, 18, Int32(order))
        } else {
            sqlite3_bind_null(stmt, 18)
        }
        sqlite3_bind_int(stmt, 19, Int32(item.revision))
        bindOptionalText(stmt, 20, item.thumbnailHash)
        bindOptionalText(stmt, 21, item.imageFullHash)
        bindOptionalText(stmt, 22, item.rtfHash)
        bindOptionalText(stmt, 23, item.htmlHash)
        bindOptionalText(stmt, 24, item.rawItemsHash)
        bindOptionalText(stmt, 25, Self.encodeUTITypes(item.rawUTITypes))
        bindOptionalBlob(stmt, 26, Self.encodeBookmarks(item.fileBookmarks))
        bindOptionalText(stmt, 27, item.fileNames.isEmpty ? nil : item.fileNames.joined(separator: "\n"))

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteErrorLocked()
        }
        return sqlite3_last_insert_rowid(db)
    }

    private func fetchItemLocked(id: UUID) -> (item: ClipboardItem, rowid: Int64)? {
        guard let db else { return nil }
        let sql = "SELECT \(Self.itemColumnsSQL), rowid FROM items WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW, let item = Self.decodeItem(from: stmt) else {
            return nil
        }
        let rowid = sqlite3_column_int64(stmt, Self.itemColumnCount)
        return (item, rowid)
    }

    private func fetchItemByContentHashLocked(_ hash: String) -> (item: ClipboardItem, rowid: Int64)? {
        guard let db, !hash.isEmpty else { return nil }
        let sql = "SELECT \(Self.itemColumnsSQL), rowid FROM items WHERE content_hash = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, hash)
        guard sqlite3_step(stmt) == SQLITE_ROW, let item = Self.decodeItem(from: stmt) else {
            return nil
        }
        let rowid = sqlite3_column_int64(stmt, Self.itemColumnCount)
        return (item, rowid)
    }

    private func hasContentHashCollisionLocked(_ hash: String, excludingID: UUID) -> Bool {
        guard let db else { return false }
        let sql = "SELECT 1 FROM items WHERE content_hash = ? AND id != ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, hash)
        bindText(stmt, 2, excludingID.uuidString)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func pinboardNameLocked(for id: UUID) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM pinboards WHERE id = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return columnText(stmt, 0)
    }

    private func refreshFTSLocked(forItemID id: UUID, knownPinboardName: String? = nil) throws {
        guard let entry = fetchItemLocked(id: id) else { return }
        let boardName = knownPinboardName ?? entry.item.pinboardID.flatMap { pinboardNameLocked(for: $0) }
        try upsertFTSLocked(item: entry.item, rowid: entry.rowid, pinboardName: boardName)
    }

    private func upsertFTSLocked(item: ClipboardItem, rowid: Int64, pinboardName: String?) throws {
        guard let db else { throw LocalStoreError.databaseUnavailable }

        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM items_fts WHERE rowid = ?;", -1, &delStmt, nil) == SQLITE_OK {
            sqlite3_bind_int64(delStmt, 1, rowid)
            sqlite3_step(delStmt)
        }
        sqlite3_finalize(delStmt)

        let app = [item.sourceAppName, item.sourceBundleID]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: " ")
        let kind = item.primaryKind.displayName
        let title = [item.title, item.preview]
            .compactMap { $0?.isEmpty == false ? $0 : nil }
            .joined(separator: "\n")
        let content = [
            item.title,
            item.plainText,
            item.imageText,
            item.webURLString,
            item.colorHex,
            item.fileNames.isEmpty ? nil : item.fileNames.joined(separator: "\n"),
            pinboardName.flatMap { $0.isEmpty ? nil : "pinboard:\($0)" },
            kind,
            item.fileBookmarks.isEmpty ? nil : "files",
        ]
        .compactMap { $0?.isEmpty == false ? $0 : nil }
        .joined(separator: "\n")
        let pinboard = pinboardName ?? ""

        let sql = """
            INSERT INTO items_fts(rowid, item_id, app, kind, title, content, pinboard)
            VALUES(?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteErrorLocked()
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, rowid)
        bindText(stmt, 2, item.id.uuidString)
        bindText(stmt, 3, app)
        bindText(stmt, 4, kind)
        bindText(stmt, 5, title)
        bindText(stmt, 6, content)
        bindText(stmt, 7, pinboard)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteErrorLocked()
        }
    }

    private func enqueueOCRLocked(id: UUID, at date: Date) throws {
        guard let db else { throw LocalStoreError.databaseUnavailable }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO ocr_queue(id, added_at) VALUES(?, ?);", -1, &stmt, nil) == SQLITE_OK else {
            throw lastSQLiteErrorLocked()
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id.uuidString)
        sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw lastSQLiteErrorLocked()
        }
    }

    private func deleteItemLocked(id: UUID) throws {
        guard let db else { throw LocalStoreError.databaseUnavailable }
        let key = id.uuidString

        var ftsStmt: OpaquePointer?
        if sqlite3_prepare_v2(
            db,
            "DELETE FROM items_fts WHERE rowid IN (SELECT rowid FROM items WHERE id = ?);",
            -1,
            &ftsStmt,
            nil
        ) == SQLITE_OK {
            bindText(ftsStmt, 1, key)
            sqlite3_step(ftsStmt)
        }
        sqlite3_finalize(ftsStmt)

        var itemStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM items WHERE id = ?;", -1, &itemStmt, nil) == SQLITE_OK else {
            throw lastSQLiteErrorLocked()
        }
        bindText(itemStmt, 1, key)
        let rc = sqlite3_step(itemStmt)
        sqlite3_finalize(itemStmt)
        guard rc == SQLITE_DONE else {
            throw lastSQLiteErrorLocked()
        }

        var ocrStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM ocr_queue WHERE id = ?;", -1, &ocrStmt, nil) == SQLITE_OK {
            bindText(ocrStmt, 1, key)
            sqlite3_step(ocrStmt)
        }
        sqlite3_finalize(ocrStmt)
    }

    private func inTransactionLocked<T>(_ body: () throws -> T) throws -> T {
        guard let db else { throw LocalStoreError.databaseUnavailable }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            throw lastSQLiteErrorLocked()
        }
        do {
            let value = try body()
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                throw lastSQLiteErrorLocked()
            }
            return value
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    private func lastSQLiteErrorLocked() -> LocalStoreError {
        guard let db else { return .databaseUnavailable }
        let code = sqlite3_errcode(db)
        let msg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown sqlite error"
        return .sqliteError(code: code, message: msg)
    }

    private func postNotification(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: name, object: nil)
            }
        }
    }

    // MARK: - Decode & Column Helpers

    private static func decodeItem(from stmt: OpaquePointer?) -> ClipboardItem? {
        guard let idStr = columnText(stmt, 0), let id = UUID(uuidString: idStr) else {
            return nil
        }
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        let lastUsedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
        let sourceBundleID = columnText(stmt, 3)
        let sourceAppName = columnText(stmt, 4)
        let kinds = ClipboardKind.fromMask(Int(sqlite3_column_int(stmt, 5)))
        let title = columnText(stmt, 6)
        let preview = columnText(stmt, 7) ?? ""
        let plainText = columnText(stmt, 8)
        let imageText = columnText(stmt, 9)
        let imagePixelWidth = Int(sqlite3_column_int(stmt, 10))
        let imagePixelHeight = Int(sqlite3_column_int(stmt, 11))
        let webURLString = columnText(stmt, 12)
        let colorHex = columnText(stmt, 13)
        let contentHash = columnText(stmt, 14) ?? ""
        let isFavorite = sqlite3_column_int(stmt, 15) != 0
        let pinboardID = columnText(stmt, 16).flatMap(UUID.init(uuidString:))
        let displayOrderInPinboard: Int? = sqlite3_column_type(stmt, 17) == SQLITE_NULL
            ? nil
            : Int(sqlite3_column_int(stmt, 17))
        let revision = Int(sqlite3_column_int(stmt, 18))
        let thumbnailHash = columnText(stmt, 19)
        let imageFullHash = columnText(stmt, 20)
        let rtfHash = columnText(stmt, 21)
        let htmlHash = columnText(stmt, 22)
        let rawItemsHash = columnText(stmt, 23)
        let rawUTITypes = decodeUTITypes(columnText(stmt, 24))
        let fileBookmarks = decodeBookmarks(columnBlob(stmt, 25))
        let fileNames = columnText(stmt, 26)?
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init) ?? []

        return ClipboardItem(
            id: id,
            createdAt: createdAt,
            lastUsedAt: lastUsedAt,
            sourceBundleID: sourceBundleID,
            sourceAppName: sourceAppName,
            kinds: kinds,
            title: title,
            preview: preview,
            plainText: plainText,
            imageText: imageText,
            imagePixelWidth: imagePixelWidth,
            imagePixelHeight: imagePixelHeight,
            webURLString: webURLString,
            colorHex: colorHex,
            contentHash: contentHash,
            isFavorite: isFavorite,
            pinboardID: pinboardID,
            displayOrderInPinboard: displayOrderInPinboard,
            revision: revision,
            thumbnailHash: thumbnailHash,
            imageFullHash: imageFullHash,
            rtfHash: rtfHash,
            htmlHash: htmlHash,
            rawItemsHash: rawItemsHash,
            rawUTITypes: rawUTITypes,
            fileBookmarks: fileBookmarks,
            fileNames: fileNames
        )
    }

    private static func editedContentHash(plainText: String, webURLString: String?) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("T:\(plainText)".utf8))
        if let webURLString, !webURLString.isEmpty {
            hasher.update(data: Data("U:\(webURLString)".utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func dateBounds(for filter: SearchDateFilter, now: Date) -> (start: Date, end: Date?) {
        let cal = Calendar.current
        switch filter {
        case .today:
            let start = cal.startOfDay(for: now)
            let end = cal.date(byAdding: .day, value: 1, to: start)
            return (start, end)
        case .yesterday:
            let todayStart = cal.startOfDay(for: now)
            let yesterdayStart = cal.date(byAdding: .day, value: -1, to: todayStart) ?? .distantPast
            return (yesterdayStart, todayStart)
        case .last7Days:
            let start = cal.date(byAdding: .day, value: -7, to: now) ?? .distantPast
            return (start, nil)
        case .last30Days:
            let start = cal.date(byAdding: .day, value: -30, to: now) ?? .distantPast
            return (start, nil)
        }
    }

    private static func searchCorpus(for item: ClipboardItem, pinboardName: String?) -> String {
        [
            item.title,
            item.preview,
            item.plainText,
            item.imageText,
            item.webURLString,
            item.colorHex,
            item.sourceAppName,
            item.sourceBundleID,
            item.primaryKind.displayName,
            pinboardName,
            item.fileNames.isEmpty ? nil : item.fileNames.joined(separator: "\n"),
        ]
        .compactMap { $0?.isEmpty == false ? $0 : nil }
        .joined(separator: "\n")
    }

    private static func encodeUTITypes(_ types: [String]) -> String? {
        guard !types.isEmpty,
              let data = try? JSONEncoder().encode(types),
              let str = String(data: data, encoding: .utf8) else {
            return nil
        }
        return str
    }

    private static func decodeUTITypes(_ json: String?) -> [String] {
        guard let json, let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func encodeBookmarks(_ bookmarks: [Data]) -> Data? {
        guard !bookmarks.isEmpty else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: bookmarks, format: .binary, options: 0)
    }

    private static func decodeBookmarks(_ data: Data?) -> [Data] {
        guard let data,
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let arr = plist as? [Data] else {
            return []
        }
        return arr
    }

    private enum SQLiteBinding {
        case text(String)
        case int(Int64)
        case double(Double)
    }

    private func bindValue(_ stmt: OpaquePointer?, _ index: Int32, _ value: SQLiteBinding) {
        switch value {
        case .text(let s):
            bindText(stmt, index, s)
        case .int(let i):
            sqlite3_bind_int64(stmt, index, i)
        case .double(let d):
            sqlite3_bind_double(stmt, index, d)
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
    }

    private func bindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalBlob(_ stmt: OpaquePointer?, _ index: Int32, _ data: Data?) {
        guard let data, !data.isEmpty else {
            sqlite3_bind_null(stmt, index)
            return
        }
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(stmt, index, bytes.baseAddress, Int32(data.count), SQLITE_TRANSIENT)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        Self.columnText(stmt, index)
    }

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let cstr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: cstr)
    }

    private static func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_blob(stmt, index) else {
            return nil
        }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: ptr, count: count)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
