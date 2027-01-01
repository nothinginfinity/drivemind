import Foundation
import SQLite3

/// Incremental local SQLite FTS5 + metadata indexer stored in the app container.
actor DriveIndexer {
    private let db: SQLiteDatabase
    private let dbURL: URL

    init(directory: URL? = nil) throws {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let folder = base.appendingPathComponent("DriveMindIndex", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        dbURL = folder.appendingPathComponent("drive_index.sqlite")
        db = try SQLiteDatabase(fileURL: dbURL)
        try Self.migrate(db: db)
    }

    var databaseURL: URL { dbURL }

    func requestCancel() {
        DriveIndexerCancelBox.shared.isCancelled = true
    }

    func resetCancel() {
        DriveIndexerCancelBox.shared.isCancelled = false
    }

    func clearAll() throws {
        try db.exec("DELETE FROM files;")
        try db.exec("DELETE FROM files_fts;")
        try db.exec("DELETE FROM drives;")
    }

    func upsertDrive(id: String, name: String, rootLabel: String) throws {
        let sql = """
        INSERT INTO drives(id, name, root_label, connected_at, last_indexed_at)
        VALUES(?,?,?,?,NULL)
        ON CONFLICT(id) DO UPDATE SET
          name=excluded.name,
          root_label=excluded.root_label,
          connected_at=excluded.connected_at;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: id)
        try db.bindText(statement, index: 2, value: name)
        try db.bindText(statement, index: 3, value: rootLabel)
        try db.bindText(statement, index: 4, value: ISO8601DateFormatter().string(from: Date()))
        _ = try db.step(statement)
    }

    func markIndexed(driveID: String) throws {
        let sql = "UPDATE drives SET last_indexed_at=? WHERE id=?;"
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: ISO8601DateFormatter().string(from: Date()))
        try db.bindText(statement, index: 2, value: driveID)
        _ = try db.step(statement)
    }

    /// Full re-index of currently reachable files via DriveIOActor.
    func reindex(
        driveID: String,
        driveName: String,
        rootLabel: String,
        io: DriveIOActor,
        onProgress: @Sendable (IndexProgress) -> Void
    ) async throws {
        DriveIndexerCancelBox.shared.isCancelled = false
        try upsertDrive(id: driveID, name: driveName, rootLabel: rootLabel)
        try clearFiles(for: driveID)

        var progress = IndexProgress(isRunning: true, message: "Scanning…")
        onProgress(progress)

        let liveEntries: [DriveEntry]
        do {
            liveEntries = try await io.enumerateFilesForIndex {
                DriveIndexerCancelBox.shared.isCancelled
            }
        } catch LocalReadError.cancelled {
            progress.isRunning = false
            progress.isCancelled = true
            progress.message = "Indexing cancelled"
            onProgress(progress)
            throw LocalReadError.cancelled
        }

        progress.message = "Indexing \(liveEntries.count) files…"
        onProgress(progress)

        let root = await io.currentRoot()
        guard let root else { throw LocalReadError.notConnected }

        for entry in liveEntries {
            if DriveIndexerCancelBox.shared.isCancelled {
                progress.isRunning = false
                progress.isCancelled = true
                progress.message = "Indexing cancelled"
                onProgress(progress)
                throw LocalReadError.cancelled
            }
            progress.currentPath = entry.relativePath
            onProgress(progress)

            do {
                let status = try await indexOne(
                    driveID: driveID,
                    entry: entry,
                    root: root,
                    io: io
                )
                if status.hasPrefix("skipped") {
                    progress.skipped += 1
                } else if status == "error" {
                    progress.errors += 1
                } else {
                    progress.indexed += 1
                }
            } catch {
                progress.errors += 1
            }
            progress.scanned = progress.indexed + progress.skipped + progress.errors
            onProgress(progress)
        }

        try markIndexed(driveID: driveID)
        progress.isRunning = false
        progress.currentPath = nil
        progress.message = "Indexed \(progress.indexed) files"
        onProgress(progress)
    }

    func searchFilenames(query: String, limit: Int = 40) throws -> [IndexHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let like = "%\(escapeLike(trimmed))%"
        let sql = """
        SELECT relative_path, file_name, size_bytes, modified_at
        FROM files
        WHERE file_name LIKE ? ESCAPE '\\' OR relative_path LIKE ? ESCAPE '\\'
        ORDER BY file_name COLLATE NOCASE
        LIMIT ?;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: like)
        try db.bindText(statement, index: 2, value: like)
        try db.bindInt64(statement, index: 3, value: Int64(limit))

        var hits: [IndexHit] = []
        while try db.step(statement) == SQLITE_ROW {
            let path = db.columnText(statement, index: 0)
            let name = db.columnText(statement, index: 1)
            let size = db.columnInt64(statement, index: 2)
            let modified = parseDate(db.columnText(statement, index: 3))
            hits.append(
                IndexHit(
                    relativePath: path,
                    fileName: name,
                    snippet: nil,
                    sizeBytes: size,
                    modifiedAt: modified,
                    score: nil
                )
            )
        }
        return hits
    }

    func searchText(query: String, limit: Int = 40) throws -> [IndexHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let fts = ftsQuery(from: trimmed)
        let sql = """
        SELECT f.relative_path, f.file_name, f.size_bytes, f.modified_at,
               snippet(files_fts, 2, '«', '»', '…', 18) AS snip,
               bm25(files_fts) AS score
        FROM files_fts
        JOIN files f ON f.rowid = files_fts.rowid
        WHERE files_fts MATCH ?
        ORDER BY score
        LIMIT ?;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: fts)
        try db.bindInt64(statement, index: 2, value: Int64(limit))

        var hits: [IndexHit] = []
        while try db.step(statement) == SQLITE_ROW {
            hits.append(
                IndexHit(
                    relativePath: db.columnText(statement, index: 0),
                    fileName: db.columnText(statement, index: 1),
                    snippet: db.columnText(statement, index: 4),
                    sizeBytes: db.columnInt64(statement, index: 2),
                    modifiedAt: parseDate(db.columnText(statement, index: 3)),
                    score: db.columnDouble(statement, index: 5)
                )
            )
        }
        return hits
    }

    func fileCount() throws -> Int {
        let statement = try db.prepare("SELECT COUNT(*) FROM files;")
        defer { db.finalize(statement) }
        _ = try db.step(statement)
        return Int(db.columnInt64(statement, index: 0))
    }

    // MARK: - Private

    private func clearFiles(for driveID: String) throws {
        // FTS content mirrors files via external content table linkage by rowid.
        try db.exec("DELETE FROM files_fts;")
        let statement = try db.prepare("DELETE FROM files WHERE drive_id=?;")
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        _ = try db.step(statement)
    }

    private func indexOne(
        driveID: String,
        entry: DriveEntry,
        root: URL,
        io: DriveIOActor
    ) async throws -> String {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        let modified = entry.modifiedAt.map { ISO8601DateFormatter().string(from: $0) }
        let insertSQL = """
        INSERT INTO files(
          drive_id, relative_path, file_name, extension, size_bytes,
          modified_at, indexed_status, text_excerpt, updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?);
        """
        let statement = try db.prepare(insertSQL)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        try db.bindText(statement, index: 2, value: entry.relativePath)
        try db.bindText(statement, index: 3, value: entry.name)
        try db.bindText(statement, index: 4, value: ext)
        try db.bindInt64(statement, index: 5, value: entry.sizeBytes)
        if let modified {
            try db.bindText(statement, index: 6, value: modified)
        } else {
            try db.bindNull(statement, index: 6)
        }

        var status = "indexed_metadata"
        var excerpt: String?

        do {
            if PathSafety.textExtensions.contains(ext) {
                let approved = try await io.readExcerpt(relativePath: entry.relativePath)
                excerpt = approved.text
                status = "indexed_text"
            } else if ext == "pdf" {
                let url = try await io.absoluteURL(forRelativePath: entry.relativePath)
                excerpt = try ApprovedExcerptReader.extractPDFText(
                    fileURL: url,
                    approvedRoot: root
                )
                status = "indexed_text"
            } else {
                status = "skipped_binary"
            }
        } catch LocalReadError.unreadableText {
            status = "skipped_binary"
        } catch LocalReadError.emptyFile {
            status = "indexed_metadata"
        } catch {
            status = "error"
        }

        try db.bindText(statement, index: 7, value: status)
        if let excerpt {
            try db.bindText(statement, index: 8, value: excerpt)
        } else {
            try db.bindNull(statement, index: 8)
        }
        try db.bindText(statement, index: 9, value: ISO8601DateFormatter().string(from: Date()))
        _ = try db.step(statement)

        let rowID = db.lastInsertRowID()
        if let excerpt, status == "indexed_text" {
            let fts = try db.prepare(
                "INSERT INTO files_fts(rowid, relative_path, file_name, body) VALUES(?,?,?,?);"
            )
            defer { db.finalize(fts) }
            try db.bindInt64(fts, index: 1, value: rowID)
            try db.bindText(fts, index: 2, value: entry.relativePath)
            try db.bindText(fts, index: 3, value: entry.name)
            try db.bindText(fts, index: 4, value: excerpt)
            _ = try db.step(fts)
        }
        return status
    }

    private static func migrate(db: SQLiteDatabase) throws {
        try db.exec(
            """
            CREATE TABLE IF NOT EXISTS drives (
              id TEXT PRIMARY KEY,
              name TEXT NOT NULL,
              root_label TEXT,
              connected_at TEXT,
              last_indexed_at TEXT
            );

            CREATE TABLE IF NOT EXISTS files (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              drive_id TEXT NOT NULL,
              relative_path TEXT NOT NULL,
              file_name TEXT NOT NULL,
              extension TEXT,
              size_bytes INTEGER,
              modified_at TEXT,
              indexed_status TEXT NOT NULL,
              text_excerpt TEXT,
              updated_at TEXT NOT NULL,
              UNIQUE(drive_id, relative_path)
            );

            CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(
              relative_path,
              file_name,
              body,
              tokenize = 'porter unicode61'
            );
            """
        )
    }

    private func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private func ftsQuery(from raw: String) -> String {
        let tokens = raw
            .split{ !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" }
            .map(String.init)
            .filter { !$0.isEmpty }
        if tokens.isEmpty {
            return "\"\(raw.replacingOccurrences(of: "\"", with: ""))\""
        }
        return tokens.map { "\($0)*" }.joined(separator: " ")
    }

    private func parseDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        return ISO8601DateFormatter().date(from: value)
    }
}

/// Cross-isolation cancel flag for FileManager enumerator callbacks.
final class DriveIndexerCancelBox: @unchecked Sendable {
    static let shared = DriveIndexerCancelBox()
    var isCancelled = false
}
