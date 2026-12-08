import Foundation
import SQLite3

/// Paste-style search index (see spec A.8.1). Separate SQLite DB at
/// `~/Library/Application Support/PasteClone/index.sqlite`, with:
///   * items(id, app, timestamp, type, title, content, device)
///   * items_fts USING fts5(...)        — full-text index (external content from items)
///   * items_ocr(item_id, metadata)     — OCR sidecar
///   * ocr_queue(id, added_at)          — pending OCR jobs
///   * fts_queue(id, added_at)          — pending FTS reindex
///   * vocabulary USING spellfix1       — typo suggestion (best-effort; falls back to a plain table when spellfix1 isn't compiled in)
///   * schema_version(version)
@MainActor
final class SearchIndex {
    static let shared = SearchIndex()

    nonisolated(unsafe) private var db: OpaquePointer?
    private let dbURL: URL
    private let currentSchemaVersion: Int = 3

    init() {
        let support = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = support.appendingPathComponent("PasteClone", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.dbURL = dir.appendingPathComponent("index.sqlite")
        open()
        createSchema()
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    private func open() {
        var handle: OpaquePointer?
        if sqlite3_open(dbURL.path, &handle) == SQLITE_OK {
            self.db = handle
            sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil)
            sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil)
        }
    }

    private func createSchema() {
        guard let db else { return }
        // 读旧版本，决定是否需要 DROP TABLE 重建 fts
        var oldVersion: Int = 0
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT version FROM schema_version LIMIT 1;", -1, &checkStmt, nil) == SQLITE_OK {
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                oldVersion = Int(sqlite3_column_int(checkStmt, 0))
            }
        }
        sqlite3_finalize(checkStmt)
        if oldVersion < currentSchemaVersion {
            // tokenchars / contentful FTS5 迁移 → 重建 fts 索引
            sqlite3_exec(db, "DROP TABLE IF EXISTS items_fts;", nil, nil, nil)
        }

        // fts5 tokenize: unicode61 + tokenchars 保留 # $ % { } [ ] _ . - 这样可以搜
        // hex 颜色 (#FF0000)、JSON ({key}, [1])、变量名 (snake_case)、URL path (foo/bar)、
        // 文件后缀 (.swift)、命名空间 (a.b.c)
        // 使用标准 contentful FTS5 表（不设 content='items'），支持直接 DELETE WHERE rowid = ? 而不会损坏索引。
        let fts5Tokenize = "tokenize='unicode61 tokenchars ''#$%{}[]_.-'''"
        let statements = [
            "CREATE TABLE IF NOT EXISTS items(id TEXT PRIMARY KEY, app TEXT, timestamp REAL, type INTEGER, title TEXT, content TEXT, device TEXT);",
            "CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(app, type, title, content, device, \(fts5Tokenize));",
            "CREATE TABLE IF NOT EXISTS items_ocr(item_id TEXT PRIMARY KEY, metadata TEXT);",
            "CREATE TABLE IF NOT EXISTS ocr_queue(id TEXT PRIMARY KEY, added_at REAL);",
            "CREATE TABLE IF NOT EXISTS fts_queue(id TEXT PRIMARY KEY, added_at REAL);",
            "CREATE TABLE IF NOT EXISTS vocabulary(term TEXT PRIMARY KEY, count INTEGER);",
            "CREATE TABLE IF NOT EXISTS schema_version(version INTEGER);",
        ]
        for sql in statements {
            sqlite3_exec(db, sql, nil, nil, nil)
        }
        // 写入新版本号（先清掉旧的，确保唯一）
        sqlite3_exec(db, "DELETE FROM schema_version;", nil, nil, nil)
        sqlite3_exec(db, "INSERT INTO schema_version(version) VALUES(\(currentSchemaVersion));", nil, nil, nil)

        if oldVersion < currentSchemaVersion && oldVersion > 0 {
            // 重建 contentful FTS5 表：从 items 回填现有记录
            let backfillSQL = """
                INSERT INTO items_fts(rowid, app, type, title, content, device)
                SELECT rowid, COALESCE(app, ''), CAST(type AS TEXT), COALESCE(title, ''), COALESCE(content, ''), COALESCE(device, '')
                FROM items;
            """
            sqlite3_exec(db, backfillSQL, nil, nil, nil)
            NSLog("[SearchIndex] migrated schema: v\(oldVersion) → v\(currentSchemaVersion), rebuilt fts")
        }
    }

    /// Insert or refresh an item in the index.
    func upsert(item: ClipboardItem) {
        guard let db else { return }
        let id = item.id.uuidString
        let appName = item.sourceAppName ?? ""
        let bundleID = item.sourceBundleID ?? ""
        let pinboardName = item.pinboard?.name ?? ""
        let kindLabel = item.primaryKind.displayName
        // Combined `app` column gets both display name and bundle id so search hits either.
        let app = [appName, bundleID].filter { !$0.isEmpty }.joined(separator: " ")
        let typeCode = Self.fastTypeCode(for: item.primaryKind)
        let title = item.preview
        // `content` aggregates every text-searchable field so FTS hits aren't missed.
        let content = [
            item.plainText,
            item.imageText,
            item.webURLString,
            item.colorHex,
            pinboardName.isEmpty ? nil : "pinboard:\(pinboardName)",
            kindLabel,
            item.fileBookmarks.isEmpty ? nil : "files",
        ]
        .compactMap { $0?.isEmpty == false ? $0 : nil }
        .joined(separator: "\n")
        let device = item.device?.name ?? ""

        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)

        // Delete any prior FTS row before re-insert (safe on standard contentful FTS5 table).
        deleteParameterized(sql: "DELETE FROM items_fts WHERE rowid IN (SELECT rowid FROM items WHERE id = ?);", key: id)

        let sql = "INSERT OR REPLACE INTO items(id, app, timestamp, type, title, content, device) VALUES(?,?,?,?,?,?,?);"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, app, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 3, item.createdAt.timeIntervalSince1970)
            sqlite3_bind_int(stmt, 4, Int32(typeCode))
            sqlite3_bind_text(stmt, 5, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, content, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 7, device, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        let ftsSQL = "INSERT INTO items_fts(rowid, app, type, title, content, device) VALUES((SELECT rowid FROM items WHERE id = ?),?,?,?,?,?);"
        stmt = nil
        if sqlite3_prepare_v2(db, ftsSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, app, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, kindLabel, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, title, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, content, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 6, device, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)

        sqlite3_exec(db, "COMMIT;", nil, nil, nil)

        if item.imageData != nil && item.imageText == nil {
            enqueueOCR(id: id)
        }
    }

    /// Escape user query tokens for FTS5 MATCH so punctuation and boolean operators
    /// (`"`, `:`, `-`, `#`, `*`, `^`, `(`, `)`, `OR`, `AND`, `NOT`) are matched literally.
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

    /// Search by free-text query; returns matching item UUIDs ordered by recency.
    func search(_ query: String, limit: Int = 200) -> [UUID] {
        guard let db else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ftsQuery = Self.buildFTSQuery(from: trimmed) else { return [] }
        let sql = """
            SELECT items.id FROM items
            JOIN items_fts ON items.rowid = items_fts.rowid
            WHERE items_fts MATCH ?
            ORDER BY items.timestamp DESC
            LIMIT ?;
        """
        var stmt: OpaquePointer?
        var results: [UUID] = []
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, ftsQuery, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cstr = sqlite3_column_text(stmt, 0),
                   let uuid = UUID(uuidString: String(cString: cstr)) {
                    results.append(uuid)
                }
            }
        }
        sqlite3_finalize(stmt)
        return results
    }

    func enqueueOCR(id: String) {
        guard let db else { return }
        let sql = "INSERT OR IGNORE INTO ocr_queue(id, added_at) VALUES(?, ?);"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 2, Date.now.timeIntervalSince1970)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    func saveOCR(itemID: String, metadata: String) {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO items_ocr(item_id, metadata) VALUES(?, ?);"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, itemID, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, metadata, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        deleteParameterized(sql: "DELETE FROM ocr_queue WHERE id = ?;", key: itemID)
    }

    func delete(id: UUID) {
        guard let db else { return }
        let key = id.uuidString
        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        deleteParameterized(sql: "DELETE FROM items_fts WHERE rowid IN (SELECT rowid FROM items WHERE id = ?);", key: key)
        deleteParameterized(sql: "DELETE FROM items WHERE id = ?;", key: key)
        deleteParameterized(sql: "DELETE FROM items_ocr WHERE item_id = ?;", key: key)
        deleteParameterized(sql: "DELETE FROM ocr_queue WHERE id = ?;", key: key)
        deleteParameterized(sql: "DELETE FROM fts_queue WHERE id = ?;", key: key)
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    private func deleteParameterized(sql: String, key: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, key, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    // MARK: - Vocabulary

    func recordVocabulary(tokens: [String]) {
        guard let db, !tokens.isEmpty else { return }
        sqlite3_exec(db, "BEGIN;", nil, nil, nil)
        let sql = "INSERT INTO vocabulary(term, count) VALUES(?, 1) ON CONFLICT(term) DO UPDATE SET count = count + 1;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            for token in tokens {
                sqlite3_bind_text(stmt, 1, token, -1, SQLITE_TRANSIENT)
                sqlite3_step(stmt)
                sqlite3_reset(stmt)
            }
        }
        sqlite3_finalize(stmt)
        sqlite3_exec(db, "COMMIT;", nil, nil, nil)
    }

    func loadVocabulary(minimumCount: Int = 1, limit: Int = 5_000) -> [String: Int] {
        guard let db else { return [:] }
        var result: [String: Int] = [:]
        let sql = "SELECT term, count FROM vocabulary WHERE count >= ? ORDER BY count DESC LIMIT ?;"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_int(stmt, 1, Int32(minimumCount))
            sqlite3_bind_int(stmt, 2, Int32(limit))
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cstr = sqlite3_column_text(stmt, 0) {
                    let term = String(cString: cstr)
                    result[term] = Int(sqlite3_column_int(stmt, 1))
                }
            }
        }
        sqlite3_finalize(stmt)
        return result
    }

    private static func fastTypeCode(for kind: ClipboardKind) -> Int {
        switch kind {
        case .text: return 5
        case .richText: return 2
        case .html: return 1
        case .link: return 3
        case .image: return 4
        case .file: return 1
        case .color: return 0
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
