import Foundation
import SQLite3

/// Incremental local SQLite FTS5 + metadata indexer stored in the app container.
actor DriveIndexer {
    /// Commit to SQLite every N files so Cancel preserves partial progress and UI climbs.
    static let commitBatchSize = 40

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

    /// Streaming re-index: discovers files in small batches, writes SQLite incrementally,
    /// and emits live progress roughly every 200ms. Never waits on a full pre-scan.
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

        try await io.beginIndexWalk()

        var pendingInTransaction = 0
        var lastProgressEmit = ContinuousClock.now
        var transactionOpen = false

        func emitProgress(force: Bool = false) {
            let elapsed = ContinuousClock.now - lastProgressEmit
            if !force && elapsed < .milliseconds(200) {
                return
            }
            lastProgressEmit = ContinuousClock.now
            progress.message = progress.liveSummary
            onProgress(progress)
        }

        func ensureTransaction() throws {
            if !transactionOpen {
                try db.exec("BEGIN IMMEDIATE;")
                transactionOpen = true
            }
        }

        func commitTransaction() throws {
            if transactionOpen {
                try db.exec("COMMIT;")
                transactionOpen = false
                pendingInTransaction = 0
            }
        }

        do {
            while true {
                if DriveIndexerCancelBox.shared.isCancelled {
                    try commitTransaction()
                    progress.isRunning = false
                    progress.isCancelled = true
                    progress.message = "Indexing cancelled — kept \(progress.indexed) files"
                    onProgress(progress)
                    await io.endIndexWalk()
                    throw LocalReadError.cancelled
                }

                let batch = try await io.pullIndexBatch(
                    limit: Self.commitBatchSize,
                    isCancelled: { DriveIndexerCancelBox.shared.isCancelled }
                )

                if let walkError = batch.lastError {
                    progress.lastError = walkError
                }

                for file in batch.files {
                    if DriveIndexerCancelBox.shared.isCancelled {
                        try commitTransaction()
                        progress.isRunning = false
                        progress.isCancelled = true
                        progress.message = "Indexing cancelled — kept \(progress.indexed) files"
                        onProgress(progress)
                        await io.endIndexWalk()
                        throw LocalReadError.cancelled
                    }

                    progress.currentPath = file.entry.relativePath
                    try ensureTransaction()
                    do {
                        let status = try insertWalkFile(driveID: driveID, file: file)
                        if status.hasPrefix("skipped") {
                            progress.skipped += 1
                        } else if status == "error" {
                            progress.errors += 1
                        } else {
                            progress.indexed += 1
                        }
                        if let readError = file.readError {
                            progress.lastError = readError
                            // Metadata was still written; surface diagnostic without failing the row.
                        }
                    } catch {
                        progress.errors += 1
                        progress.lastError = "\(file.entry.relativePath): \(error.localizedDescription)"
                    }
                    pendingInTransaction += 1
                    progress.scanned = progress.indexed + progress.skipped + progress.errors
                    // Force the first update so the Local Index card leaves "Indexed files: 0" immediately.
                    emitProgress(force: progress.scanned == 1)

                    if pendingInTransaction >= Self.commitBatchSize {
                        try commitTransaction()
                        // Emit after each commit so Indexed files climbs immediately.
                        emitProgress(force: true)
                    }
                }

                if batch.done {
                    break
                }
            }

            try commitTransaction()
            try markIndexed(driveID: driveID)
            progress.isRunning = false
            progress.currentPath = nil
            progress.message = "Indexed \(progress.indexed) files"
            if let lastError = progress.lastError {
                progress.message += " · last issue: \(lastError)"
            }
            onProgress(progress)
            await io.endIndexWalk()
        } catch LocalReadError.cancelled {
            if transactionOpen {
                try? commitTransaction()
            }
            await io.endIndexWalk()
            throw LocalReadError.cancelled
        } catch {
            if transactionOpen {
                try? db.exec("ROLLBACK;")
                transactionOpen = false
            }
            progress.isRunning = false
            progress.lastError = error.localizedDescription
            progress.message = "Indexing failed: \(error.localizedDescription)"
            onProgress(progress)
            await io.endIndexWalk()
            throw error
        }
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

    func driveStats(topFolderLimit: Int = 8, topExtensionLimit: Int = 12) throws -> DriveStatsSnapshot {
        let countStatement = try db.prepare(
            "SELECT COUNT(*), COALESCE(SUM(size_bytes), 0) FROM files;"
        )
        defer { db.finalize(countStatement) }
        _ = try db.step(countStatement)
        let totalFiles = Int(db.columnInt64(countStatement, index: 0))
        let totalBytes = db.columnInt64(countStatement, index: 1)

        let extSQL = """
        SELECT COALESCE(extension, ''), COUNT(*) AS c
        FROM files
        GROUP BY COALESCE(extension, '')
        ORDER BY c DESC, COALESCE(extension, '') COLLATE NOCASE
        LIMIT ?;
        """
        let extStatement = try db.prepare(extSQL)
        defer { db.finalize(extStatement) }
        try db.bindInt64(extStatement, index: 1, value: Int64(max(1, topExtensionLimit)))
        var extensions: [DriveExtensionCount] = []
        while try db.step(extStatement) == SQLITE_ROW {
            extensions.append(
                DriveExtensionCount(
                    fileExtension: db.columnText(extStatement, index: 0),
                    count: Int(db.columnInt64(extStatement, index: 1))
                )
            )
        }

        let folderSQL = """
        SELECT
          CASE
            WHEN instr(relative_path, '/') > 0
              THEN substr(relative_path, 1, instr(relative_path, '/') - 1)
            ELSE '.'
          END AS folder,
          COUNT(*) AS c,
          COALESCE(SUM(size_bytes), 0) AS bytes
        FROM files
        GROUP BY folder
        ORDER BY c DESC, folder COLLATE NOCASE
        LIMIT ?;
        """
        let folderStatement = try db.prepare(folderSQL)
        defer { db.finalize(folderStatement) }
        try db.bindInt64(folderStatement, index: 1, value: Int64(max(1, topFolderLimit)))
        var folders: [DriveFolderCount] = []
        while try db.step(folderStatement) == SQLITE_ROW {
            folders.append(
                DriveFolderCount(
                    folder: db.columnText(folderStatement, index: 0),
                    fileCount: Int(db.columnInt64(folderStatement, index: 1)),
                    totalBytes: db.columnInt64(folderStatement, index: 2)
                )
            )
        }

        return DriveStatsSnapshot(
            totalFiles: totalFiles,
            totalBytes: totalBytes,
            topFolders: folders,
            topExtensions: extensions
        )
    }

    func largestFiles(limit: Int = 15) throws -> [IndexHit] {
        let capped = min(max(limit, 1), 40)
        let sql = """
        SELECT relative_path, file_name, size_bytes, modified_at
        FROM files
        ORDER BY size_bytes DESC, relative_path COLLATE NOCASE
        LIMIT ?;
        """
        return try fetchHits(sql: sql, bindLimit: capped)
    }

    func recentFiles(limit: Int = 15) throws -> [IndexHit] {
        let capped = min(max(limit, 1), 40)
        let sql = """
        SELECT relative_path, file_name, size_bytes, modified_at
        FROM files
        ORDER BY
          CASE WHEN modified_at IS NULL OR modified_at = '' THEN 1 ELSE 0 END,
          modified_at DESC,
          relative_path COLLATE NOCASE
        LIMIT ?;
        """
        return try fetchHits(sql: sql, bindLimit: capped)
    }

    func folderSummary(relativePath: String, sampleLimit: Int = 12) throws -> FolderSummarySnapshot {
        let normalized = normalizeFolderPath(relativePath)
        let likePrefix: String
        if normalized.isEmpty {
            likePrefix = "%"
        } else {
            likePrefix = "\(escapeLike(normalized))/%"
        }

        let fileSQL: String
        let bindFolder: Bool
        if normalized.isEmpty {
            fileSQL = """
            SELECT relative_path, file_name, extension, size_bytes
            FROM files
            ORDER BY relative_path COLLATE NOCASE
            LIMIT 5000;
            """
            bindFolder = false
        } else {
            fileSQL = """
            SELECT relative_path, file_name, extension, size_bytes
            FROM files
            WHERE relative_path = ? OR relative_path LIKE ? ESCAPE '\\'
            ORDER BY relative_path COLLATE NOCASE
            LIMIT 5000;
            """
            bindFolder = true
        }

        let statement = try db.prepare(fileSQL)
        defer { db.finalize(statement) }
        if bindFolder {
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: likePrefix)
        }

        var fileCount = 0
        var totalBytes: Int64 = 0
        var extensionTallies: [String: Int] = [:]
        var subfolderTallies: [String: (count: Int, bytes: Int64)] = [:]
        var samples: [String] = []
        let sampleCap = min(max(sampleLimit, 1), 30)

        while try db.step(statement) == SQLITE_ROW {
            let path = db.columnText(statement, index: 0)
            let name = db.columnText(statement, index: 1)
            let ext = db.columnText(statement, index: 2)
            let size = db.columnInt64(statement, index: 3)
            let remainder: String
            if normalized.isEmpty {
                remainder = path
            } else if path == normalized {
                // Exact folder path match as a file (rare); count as file in folder.
                remainder = name
            } else if path.hasPrefix(normalized + "/") {
                remainder = String(path.dropFirst(normalized.count + 1))
            } else {
                continue
            }

            if remainder.contains("/") {
                let sub = String(remainder.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                guard !sub.isEmpty else { continue }
                let key = normalized.isEmpty ? sub : "\(normalized)/\(sub)"
                let prior = subfolderTallies[key] ?? (0, 0)
                subfolderTallies[key] = (prior.count + 1, prior.bytes + size)
                continue
            }

            fileCount += 1
            totalBytes += size
            extensionTallies[ext, default: 0] += 1
            if samples.count < sampleCap {
                samples.append(path)
            }
        }

        let extensions = extensionTallies
            .map { DriveExtensionCount(fileExtension: $0.key, count: $0.value) }
            .sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.fileExtension.localizedCaseInsensitiveCompare($1.fileExtension) == .orderedAscending
            }
        let subfolders = subfolderTallies
            .map { DriveFolderCount(folder: $0.key, fileCount: $0.value.count, totalBytes: $0.value.bytes) }
            .sorted {
                if $0.fileCount != $1.fileCount { return $0.fileCount > $1.fileCount }
                return $0.folder.localizedCaseInsensitiveCompare($1.folder) == .orderedAscending
            }

        return FolderSummarySnapshot(
            relativePath: normalized.isEmpty ? "." : normalized,
            fileCount: fileCount,
            totalBytes: totalBytes,
            subfolders: Array(subfolders.prefix(20)),
            extensions: Array(extensions.prefix(16)),
            sampleFilenames: samples
        )
    }

    func containsIndexedPath(_ relativePath: String) throws -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let statement = try db.prepare("SELECT 1 FROM files WHERE relative_path = ? LIMIT 1;")
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: trimmed)
        return try db.step(statement) == SQLITE_ROW
    }

    // MARK: - Private

    private func fetchHits(sql: String, bindLimit: Int) throws -> [IndexHit] {
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindInt64(statement, index: 1, value: Int64(bindLimit))
        var hits: [IndexHit] = []
        while try db.step(statement) == SQLITE_ROW {
            hits.append(
                IndexHit(
                    relativePath: db.columnText(statement, index: 0),
                    fileName: db.columnText(statement, index: 1),
                    snippet: nil,
                    sizeBytes: db.columnInt64(statement, index: 2),
                    modifiedAt: parseDate(db.columnText(statement, index: 3)),
                    score: nil
                )
            )
        }
        return hits
    }

    private func normalizeFolderPath(_ relativePath: String) -> String {
        var value = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if value == "." || value == "./" {
            value = ""
        }
        while value.hasPrefix("./") {
            value = String(value.dropFirst(2))
        }
        while value.hasSuffix("/") {
            value = String(value.dropLast())
        }
        return value
    }

    private func clearFiles(for driveID: String) throws {
        // FTS content mirrors files via external content table linkage by rowid.
        try db.exec("DELETE FROM files_fts;")
        let statement = try db.prepare("DELETE FROM files WHERE drive_id=?;")
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        _ = try db.step(statement)
    }

    @discardableResult
    private func insertWalkFile(driveID: String, file: IndexWalkFile) throws -> String {
        let entry = file.entry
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

        let status = file.indexedStatus
        let excerpt = file.textExcerpt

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
