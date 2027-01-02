import Foundation
import SQLite3

/// Incremental local SQLite FTS5 + metadata indexer stored in the app container.
actor DriveIndexer {
    /// Legacy single-pass batch size (kept for older call sites / tests).
    /// Tests may lower these; production reads are single-threaded via the indexer actor.
    nonisolated(unsafe) static var commitBatchSize = 40
    /// Phase 1 metadata commits — larger batches keep the USB walk fast.
    nonisolated(unsafe) static var metadataCommitBatchSize = 750
    /// Phase 2 full-text chunk size — yield between chunks so Chat stays responsive.
    nonisolated(unsafe) static var textChunkSize = 350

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
        DriveIndexerCancelBox.shared.isPaused = false
    }

    func requestPause() {
        DriveIndexerCancelBox.shared.isPaused = true
    }

    func requestResume() {
        DriveIndexerCancelBox.shared.isPaused = false
    }

    func resetCancel() {
        DriveIndexerCancelBox.shared.isCancelled = false
        DriveIndexerCancelBox.shared.isPaused = false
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

    /// Two-phase re-index:
    /// Phase 1 — metadata-only walk (large SQLite commits; Chat tools usable immediately).
    /// Phase 2 — prioritized, resumable, chunked full-text extraction with yields.
    func reindex(
        driveID: String,
        driveName: String,
        rootLabel: String,
        io: DriveIOActor,
        excludedTopLevelFolders: Set<String> = [],
        metadataOnlyForJSON: Bool = IndexSettings.metadataOnlyForJSON,
        jsonTextSizeCapBytes: Int = IndexSettings.jsonTextSizeCapBytes,
        resumeTextOnly: Bool = false,
        onProgress: @Sendable (IndexProgress) -> Void
    ) async throws {
        DriveIndexerCancelBox.shared.isCancelled = false
        DriveIndexerCancelBox.shared.isPaused = false
        try upsertDrive(id: driveID, name: driveName, rootLabel: rootLabel)

        var progress = IndexProgress(phase: .metadata, isRunning: true, message: "Phase 1: Metadata…")
        onProgress(progress)

        do {
            if !resumeTextOnly {
                try clearFiles(for: driveID)
                try await runMetadataPhase(
                    driveID: driveID,
                    io: io,
                    excludedTopLevelFolders: excludedTopLevelFolders,
                    progress: &progress,
                    onProgress: onProgress
                )
            } else {
                progress.indexed = try fileCount(for: driveID)
                progress.scanned = progress.indexed
                progress.chatReady = progress.indexed > 0
                progress.phase = .text
                progress.message = progress.liveSummary
                onProgress(progress)
            }

            try await runTextPhase(
                driveID: driveID,
                io: io,
                metadataOnlyForJSON: metadataOnlyForJSON,
                jsonTextSizeCapBytes: jsonTextSizeCapBytes,
                progress: &progress,
                onProgress: onProgress
            )

            try markIndexed(driveID: driveID)
            progress.isRunning = false
            progress.isPaused = false
            progress.phase = .idle
            progress.currentPath = nil
            progress.message = "Indexed \(progress.indexed) files · text \(progress.textIndexed)/\(progress.textTotal)"
            if let lastError = progress.lastError {
                progress.message += " · last issue: \(lastError)"
            }
            onProgress(progress)
        } catch LocalReadError.cancelled {
            progress.isRunning = false
            progress.isCancelled = true
            progress.isPaused = false
            progress.message = "Indexing cancelled — kept \(progress.indexed) files"
            onProgress(progress)
            await io.endIndexWalk()
            throw LocalReadError.cancelled
        } catch {
            progress.isRunning = false
            progress.isPaused = false
            progress.lastError = error.localizedDescription
            progress.message = "Indexing failed: \(error.localizedDescription)"
            onProgress(progress)
            await io.endIndexWalk()
            throw error
        }
    }

    func pendingTextCount(driveID: String) throws -> Int {
        let statement = try db.prepare(
            "SELECT COUNT(*) FROM files WHERE drive_id=? AND text_status='pending';"
        )
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        _ = try db.step(statement)
        return Int(db.columnInt64(statement, index: 0))
    }

    func fileCount(for driveID: String) throws -> Int {
        let statement = try db.prepare("SELECT COUNT(*) FROM files WHERE drive_id=?;")
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        _ = try db.step(statement)
        return Int(db.columnInt64(statement, index: 0))
    }

    /// Priority rank used by Phase 2 ordering — lower is earlier.
    /// `.md`/`.txt`/`.pdf` → 0, `.csv`/`.log` → 1, `.json` → 2, else → 3.
    static func textPriority(forExtension ext: String) -> Int {
        switch ext.lowercased() {
        case "md", "txt", "pdf": return 0
        case "csv", "log": return 1
        case "json": return 2
        default: return 3
        }
    }

    func searchFilenames(
        query: String,
        limit: Int = 40,
        fileTypes: Set<String> = []
    ) throws -> [IndexHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let like = "%\(escapeLike(trimmed))%"
        let types = fileTypes.sorted()
        let sql = """
        SELECT relative_path, file_name, size_bytes, modified_at
        FROM files
        WHERE (file_name LIKE ? ESCAPE '\\' OR relative_path LIKE ? ESCAPE '\\')
          \(typeClause(types, column: "extension"))
        ORDER BY file_name COLLATE NOCASE
        LIMIT ?;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: like)
        try db.bindText(statement, index: 2, value: like)
        let next = try bindTypes(types, to: statement, from: 3)
        try db.bindInt64(statement, index: next, value: Int64(limit))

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

    /// Finds files holding every word, or any of them with `matchAny`.
    func searchText(
        query: String,
        limit: Int = 40,
        fileTypes: Set<String> = [],
        matchAny: Bool = false
    ) throws -> [IndexHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let fts = ftsQuery(from: trimmed, matchAny: matchAny)
        let types = fileTypes.sorted()
        let sql = """
        SELECT f.relative_path, f.file_name, f.size_bytes, f.modified_at,
               snippet(files_fts, 2, '«', '»', '…', 18) AS snip,
               bm25(files_fts) AS score
        FROM files_fts
        JOIN files f ON f.rowid = files_fts.rowid
        WHERE files_fts MATCH ?
          \(typeClause(types, column: "f.extension"))
        ORDER BY score
        LIMIT ?;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: fts)
        let next = try bindTypes(types, to: statement, from: 2)
        try db.bindInt64(statement, index: next, value: Int64(limit))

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

    /// Text saved by the indexer (up to 256 KB), readable while the drive is unplugged.
    func indexedText(relativePath: String) throws -> String? {
        let statement = try db.prepare(
            "SELECT text_excerpt FROM files WHERE relative_path = ? AND text_excerpt IS NOT NULL LIMIT 1;"
        )
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: relativePath)
        guard try db.step(statement) == SQLITE_ROW else { return nil }
        return db.columnText(statement, index: 0)
    }

    func recentFiles(limit: Int = 15, fileTypes: Set<String> = []) throws -> [IndexHit] {
        let capped = min(max(limit, 1), 40)
        let types = fileTypes.sorted()
        let sql = """
        SELECT relative_path, file_name, size_bytes, modified_at
        FROM files
        WHERE 1=1 \(typeClause(types, column: "extension"))
        ORDER BY
          CASE WHEN modified_at IS NULL OR modified_at = '' THEN 1 ELSE 0 END,
          modified_at DESC,
          relative_path COLLATE NOCASE
        LIMIT ?;
        """
        return try fetchHits(sql: sql, bindLimit: capped, types: types)
    }

    func folderSummary(relativePath: String, sampleLimit: Int = 12) throws -> FolderSummarySnapshot {
        let aliases = (try? rootAliases()) ?? []
        let normalized = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        let sampleCap = min(max(sampleLimit, 1), 30)

        if !normalized.isEmpty && !folderExistsInIndex(normalized) {
            return FolderSummarySnapshot(
                relativePath: normalized,
                fileCount: 0,
                totalBytes: 0,
                subfolders: [],
                extensions: [],
                sampleFilenames: []
            )
        }

        let fileCount: Int
        let totalBytes: Int64
        if normalized.isEmpty {
            let statement = try db.prepare(
                """
                SELECT COUNT(*), COALESCE(SUM(size_bytes), 0)
                FROM files
                WHERE instr(relative_path, '/') = 0;
                """
            )
            defer { db.finalize(statement) }
            _ = try db.step(statement)
            fileCount = Int(db.columnInt64(statement, index: 0))
            totalBytes = db.columnInt64(statement, index: 1)
        } else {
            let likePrefix = "\(escapeLike(normalized))/%"
            let statement = try db.prepare(
                """
                SELECT COUNT(*), COALESCE(SUM(size_bytes), 0)
                FROM files
                WHERE relative_path = ?
                   OR (
                     relative_path LIKE ? ESCAPE '\\'
                     AND instr(substr(relative_path, length(?) + 2), '/') = 0
                   );
                """
            )
            defer { db.finalize(statement) }
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: likePrefix)
            try db.bindText(statement, index: 3, value: normalized)
            _ = try db.step(statement)
            fileCount = Int(db.columnInt64(statement, index: 0))
            totalBytes = db.columnInt64(statement, index: 1)
        }

        let extensions = try folderExtensionCounts(normalized: normalized, limit: 16)
        let subfolders = try folderChildFolderCounts(normalized: normalized, limit: 20)
        let samples = try folderSampleFiles(normalized: normalized, limit: sampleCap)

        return FolderSummarySnapshot(
            relativePath: DriveToolPath.displayPath(normalized),
            fileCount: fileCount,
            totalBytes: totalBytes,
            subfolders: subfolders,
            extensions: extensions,
            sampleFilenames: samples
        )
    }

    /// Lists immediate children from the SQLite index (no live disk I/O).
    /// Returns `nil` when the index has no rows at all (caller should fall back to disk).
    func listFolders(
        relativePath: String,
        cap: Int = 100
    ) throws -> (entries: [DriveEntry], truncated: Bool, totalEligible: Int, folderMissing: Bool)? {
        let totalIndexed = try fileCount()
        guard totalIndexed > 0 else { return nil }

        let aliases = try rootAliases()
        let normalized = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        if !normalized.isEmpty && !folderExistsInIndex(normalized) {
            return ([], false, 0, true)
        }

        var collected: [DriveEntry] = []

        // Immediate subfolders derived from indexed file paths.
        let folderNames = try immediateChildFolderNames(normalized: normalized)
        for name in folderNames {
            let childPath = normalized.isEmpty ? name : "\(normalized)/\(name)"
            collected.append(
                DriveEntry(
                    relativePath: childPath,
                    name: name,
                    isDirectory: true,
                    sizeBytes: 0,
                    modifiedAt: nil
                )
            )
        }

        // Immediate files in this folder.
        let files = try immediateChildFiles(normalized: normalized)
        collected.append(contentsOf: files)

        let sorted = collected.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let total = sorted.count
        let limit = max(1, cap)
        if sorted.count > limit {
            return (Array(sorted.prefix(limit)), true, total, false)
        }
        return (sorted, false, total, false)
    }

    func topLevelFolderNames(limit: Int = 24) throws -> [String] {
        try immediateChildFolderNames(normalized: "", limit: limit)
    }

    func rootAliases() throws -> [String] {
        let statement = try db.prepare(
            "SELECT name, root_label FROM drives ORDER BY connected_at DESC LIMIT 8;"
        )
        defer { db.finalize(statement) }
        var aliases: [String] = []
        var seen = Set<String>()
        while try db.step(statement) == SQLITE_ROW {
            for index: Int32 in 0..<2 {
                let value = db.columnText(statement, index: index)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { continue }
                let key = value.lowercased()
                if seen.insert(key).inserted {
                    aliases.append(value)
                }
            }
        }
        return aliases
    }

    func containsIndexedPath(_ relativePath: String) throws -> Bool {
        let aliases = (try? rootAliases()) ?? []
        let trimmed = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        guard !trimmed.isEmpty else { return false }
        let statement = try db.prepare("SELECT 1 FROM files WHERE relative_path = ? LIMIT 1;")
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: trimmed)
        return try db.step(statement) == SQLITE_ROW
    }

    /// Inserts a metadata (+ optional text) row without live disk I/O — used by tests and offline tooling.
    func upsertIndexedFile(
        driveID: String,
        relativePath: String,
        sizeBytes: Int64 = 0,
        modifiedAt: Date? = nil,
        textExcerpt: String? = nil
    ) throws {
        let aliases = (try? rootAliases()) ?? []
        let path = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        guard !path.isEmpty else { return }
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension.lowercased()
        let status = textExcerpt == nil ? "indexed_metadata" : "indexed_text"
        let textStatus = textExcerpt == nil ? "pending" : "done"
        let modified = modifiedAt.map { ISO8601DateFormatter().string(from: $0) }

        let insertSQL = """
        INSERT INTO files(
          drive_id, relative_path, file_name, extension, size_bytes,
          modified_at, indexed_status, text_status, text_excerpt, updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(drive_id, relative_path) DO UPDATE SET
          file_name=excluded.file_name,
          extension=excluded.extension,
          size_bytes=excluded.size_bytes,
          modified_at=excluded.modified_at,
          indexed_status=excluded.indexed_status,
          text_status=excluded.text_status,
          text_excerpt=excluded.text_excerpt,
          updated_at=excluded.updated_at;
        """
        let statement = try db.prepare(insertSQL)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        try db.bindText(statement, index: 2, value: path)
        try db.bindText(statement, index: 3, value: name)
        try db.bindText(statement, index: 4, value: ext)
        try db.bindInt64(statement, index: 5, value: sizeBytes)
        if let modified {
            try db.bindText(statement, index: 6, value: modified)
        } else {
            try db.bindNull(statement, index: 6)
        }
        try db.bindText(statement, index: 7, value: status)
        try db.bindText(statement, index: 8, value: textStatus)
        if let textExcerpt {
            try db.bindText(statement, index: 9, value: textExcerpt)
        } else {
            try db.bindNull(statement, index: 9)
        }
        try db.bindText(statement, index: 10, value: ISO8601DateFormatter().string(from: Date()))
        _ = try db.step(statement)

        if let textExcerpt, status == "indexed_text" {
            // Keep FTS in sync for newly inserted rowids.
            let rowSQL = try db.prepare(
                "SELECT rowid FROM files WHERE drive_id=? AND relative_path=? LIMIT 1;"
            )
            defer { db.finalize(rowSQL) }
            try db.bindText(rowSQL, index: 1, value: driveID)
            try db.bindText(rowSQL, index: 2, value: path)
            guard try db.step(rowSQL) == SQLITE_ROW else { return }
            let rowID = db.columnInt64(rowSQL, index: 0)
            try db.exec("DELETE FROM files_fts WHERE rowid=\(rowID);")
            let fts = try db.prepare(
                "INSERT INTO files_fts(rowid, relative_path, file_name, body) VALUES(?,?,?,?);"
            )
            defer { db.finalize(fts) }
            try db.bindInt64(fts, index: 1, value: rowID)
            try db.bindText(fts, index: 2, value: path)
            try db.bindText(fts, index: 3, value: name)
            try db.bindText(fts, index: 4, value: textExcerpt)
            _ = try db.step(fts)
        }
    }

    // MARK: - Two-phase helpers

    private func runMetadataPhase(
        driveID: String,
        io: DriveIOActor,
        excludedTopLevelFolders: Set<String>,
        progress: inout IndexProgress,
        onProgress: @Sendable (IndexProgress) -> Void
    ) async throws {
        progress.phase = .metadata
        progress.message = "Phase 1: Metadata…"
        onProgress(progress)

        try await io.beginIndexWalk(
            metadataOnly: true,
            excludedTopLevelFolders: excludedTopLevelFolders
        )

        var pendingInTransaction = 0
        var lastProgressEmit = ContinuousClock.now
        var transactionOpen = false
        let batchSize = max(1, Self.metadataCommitBatchSize)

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
                if progress.indexed > 0 {
                    progress.chatReady = true
                }
            }
        }

        do {
            while true {
                try await waitIfPaused(progress: &progress, onProgress: onProgress)
                if DriveIndexerCancelBox.shared.isCancelled {
                    try commitTransaction()
                    await io.endIndexWalk()
                    throw LocalReadError.cancelled
                }

                let batch = try await io.pullIndexBatch(
                    limit: batchSize,
                    isCancelled: { DriveIndexerCancelBox.shared.isCancelled }
                )

                if let walkError = batch.lastError {
                    progress.lastError = walkError
                }

                for file in batch.files {
                    try await waitIfPaused(progress: &progress, onProgress: onProgress)
                    if DriveIndexerCancelBox.shared.isCancelled {
                        try commitTransaction()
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
                        }
                    } catch {
                        progress.errors += 1
                        progress.lastError = "\(file.entry.relativePath): \(error.localizedDescription)"
                    }
                    pendingInTransaction += 1
                    progress.scanned = progress.indexed + progress.skipped + progress.errors
                    emitProgress(force: progress.scanned == 1)

                    if pendingInTransaction >= batchSize {
                        try commitTransaction()
                        emitProgress(force: true)
                        await Task.yield()
                    }
                }

                if batch.done {
                    break
                }
            }

            try commitTransaction()
            emitProgress(force: true)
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
            await io.endIndexWalk()
            throw error
        }
    }

    private func runTextPhase(
        driveID: String,
        io: DriveIOActor,
        metadataOnlyForJSON: Bool,
        jsonTextSizeCapBytes: Int,
        progress: inout IndexProgress,
        onProgress: @Sendable (IndexProgress) -> Void
    ) async throws {
        progress.phase = .text
        progress.chatReady = true
        progress.currentPath = nil

        if metadataOnlyForJSON {
            try markJSONMetadataOnly(driveID: driveID)
        }

        let totalPending = try pendingTextCount(driveID: driveID)
        progress.textTotal = totalPending
        progress.textIndexed = 0
        progress.message = progress.liveSummary
        onProgress(progress)

        if totalPending == 0 {
            return
        }

        let chunkSize = max(1, Self.textChunkSize)
        var transactionOpen = false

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
            }
        }

        do {
            while true {
                try await waitIfPaused(progress: &progress, onProgress: onProgress)
                if DriveIndexerCancelBox.shared.isCancelled {
                    try commitTransaction()
                    throw LocalReadError.cancelled
                }

                let pending = try fetchPendingTextFiles(driveID: driveID, limit: chunkSize)
                if pending.isEmpty {
                    break
                }

                for row in pending {
                    try await waitIfPaused(progress: &progress, onProgress: onProgress)
                    if DriveIndexerCancelBox.shared.isCancelled {
                        try commitTransaction()
                        throw LocalReadError.cancelled
                    }

                    progress.currentPath = row.relativePath
                    progress.message = progress.liveSummary
                    onProgress(progress)

                    // Optional JSON size cap when full-text JSON indexing is enabled.
                    if row.fileExtension == "json",
                       !metadataOnlyForJSON,
                       jsonTextSizeCapBytes > 0,
                       row.sizeBytes > Int64(jsonTextSizeCapBytes) {
                        try ensureTransaction()
                        try updateTextStatus(
                            rowID: row.rowID,
                            indexedStatus: "indexed_metadata",
                            textStatus: "skipped_json_size",
                            textExcerpt: nil
                        )
                        progress.textIndexed += 1
                        continue
                    }

                    do {
                        let file = try await io.readTextForIndex(relativePath: row.relativePath)
                        try ensureTransaction()
                        try updateTextStatus(
                            rowID: row.rowID,
                            indexedStatus: file.indexedStatus,
                            textStatus: file.textStatus,
                            textExcerpt: file.textExcerpt,
                            relativePath: row.relativePath,
                            fileName: row.fileName
                        )
                        if let readError = file.readError {
                            progress.lastError = readError
                        }
                    } catch {
                        try ensureTransaction()
                        try updateTextStatus(
                            rowID: row.rowID,
                            indexedStatus: "indexed_metadata",
                            textStatus: "error",
                            textExcerpt: nil
                        )
                        progress.errors += 1
                        progress.lastError = "\(row.relativePath): \(error.localizedDescription)"
                    }
                    progress.textIndexed += 1
                }

                try commitTransaction()
                progress.message = progress.liveSummary
                onProgress(progress)
                await Task.yield()
            }
        } catch LocalReadError.cancelled {
            if transactionOpen {
                try? commitTransaction()
            }
            throw LocalReadError.cancelled
        } catch {
            if transactionOpen {
                try? db.exec("ROLLBACK;")
                transactionOpen = false
            }
            throw error
        }
    }

    private func waitIfPaused(
        progress: inout IndexProgress,
        onProgress: @Sendable (IndexProgress) -> Void
    ) async throws {
        if DriveIndexerCancelBox.shared.isPaused && !DriveIndexerCancelBox.shared.isCancelled {
            progress.isPaused = true
            progress.message = "Paused — \(progress.liveSummary)"
            onProgress(progress)
            while DriveIndexerCancelBox.shared.isPaused && !DriveIndexerCancelBox.shared.isCancelled {
                try await Task.sleep(nanoseconds: 120_000_000)
            }
            progress.isPaused = false
            progress.message = progress.liveSummary
            onProgress(progress)
        }
        if DriveIndexerCancelBox.shared.isCancelled {
            throw LocalReadError.cancelled
        }
    }

    private struct PendingTextRow: Sendable {
        let rowID: Int64
        let relativePath: String
        let fileName: String
        let fileExtension: String
        let sizeBytes: Int64
    }

    private func fetchPendingTextFiles(driveID: String, limit: Int) throws -> [PendingTextRow] {
        let sql = """
        SELECT rowid, relative_path, file_name, COALESCE(extension, ''), COALESCE(size_bytes, 0)
        FROM files
        WHERE drive_id=? AND text_status='pending'
        ORDER BY
          CASE lower(COALESCE(extension, ''))
            WHEN 'md' THEN 0
            WHEN 'txt' THEN 0
            WHEN 'pdf' THEN 0
            WHEN 'csv' THEN 1
            WHEN 'log' THEN 1
            WHEN 'json' THEN 2
            ELSE 3
          END,
          relative_path COLLATE NOCASE
        LIMIT ?;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: driveID)
        try db.bindInt64(statement, index: 2, value: Int64(max(1, limit)))
        var rows: [PendingTextRow] = []
        while try db.step(statement) == SQLITE_ROW {
            rows.append(
                PendingTextRow(
                    rowID: db.columnInt64(statement, index: 0),
                    relativePath: db.columnText(statement, index: 1),
                    fileName: db.columnText(statement, index: 2),
                    fileExtension: db.columnText(statement, index: 3),
                    sizeBytes: db.columnInt64(statement, index: 4)
                )
            )
        }
        return rows
    }

    private func markJSONMetadataOnly(driveID: String) throws {
        let sql = """
        UPDATE files
        SET text_status='skipped_json_metadata_only',
            indexed_status='indexed_metadata',
            updated_at=?
        WHERE drive_id=? AND text_status='pending' AND lower(COALESCE(extension, ''))='json';
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: ISO8601DateFormatter().string(from: Date()))
        try db.bindText(statement, index: 2, value: driveID)
        _ = try db.step(statement)
    }

    private func updateTextStatus(
        rowID: Int64,
        indexedStatus: String,
        textStatus: String,
        textExcerpt: String?,
        relativePath: String? = nil,
        fileName: String? = nil
    ) throws {
        let sql = """
        UPDATE files
        SET indexed_status=?, text_status=?, text_excerpt=?, updated_at=?
        WHERE rowid=?;
        """
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        try db.bindText(statement, index: 1, value: indexedStatus)
        try db.bindText(statement, index: 2, value: textStatus)
        if let textExcerpt {
            try db.bindText(statement, index: 3, value: textExcerpt)
        } else {
            try db.bindNull(statement, index: 3)
        }
        try db.bindText(statement, index: 4, value: ISO8601DateFormatter().string(from: Date()))
        try db.bindInt64(statement, index: 5, value: rowID)
        _ = try db.step(statement)

        try db.exec("DELETE FROM files_fts WHERE rowid=\(rowID);")
        if let textExcerpt, indexedStatus == "indexed_text", let relativePath, let fileName {
            let fts = try db.prepare(
                "INSERT INTO files_fts(rowid, relative_path, file_name, body) VALUES(?,?,?,?);"
            )
            defer { db.finalize(fts) }
            try db.bindInt64(fts, index: 1, value: rowID)
            try db.bindText(fts, index: 2, value: relativePath)
            try db.bindText(fts, index: 3, value: fileName)
            try db.bindText(fts, index: 4, value: textExcerpt)
            _ = try db.step(fts)
        }
    }

    // MARK: - Private

    private func folderExistsInIndex(_ normalized: String) -> Bool {
        do {
            let likePrefix = "\(escapeLike(normalized))/%"
            let statement = try db.prepare(
                """
                SELECT 1 FROM files
                WHERE relative_path = ? OR relative_path LIKE ? ESCAPE '\\'
                LIMIT 1;
                """
            )
            defer { db.finalize(statement) }
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: likePrefix)
            return try db.step(statement) == SQLITE_ROW
        } catch {
            return false
        }
    }

    private func immediateChildFolderNames(normalized: String, limit: Int = 10_000) throws -> [String] {
        let sql: String
        let statement: OpaquePointer
        if normalized.isEmpty {
            sql = """
            SELECT DISTINCT
              substr(relative_path, 1, instr(relative_path, '/') - 1) AS folder
            FROM files
            WHERE instr(relative_path, '/') > 0
            ORDER BY folder COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            try db.bindInt64(statement, index: 1, value: Int64(max(1, limit)))
        } else {
            sql = """
            SELECT DISTINCT
              substr(
                substr(relative_path, length(?) + 2),
                1,
                instr(substr(relative_path, length(?) + 2), '/') - 1
              ) AS folder
            FROM files
            WHERE relative_path LIKE ? ESCAPE '\\'
              AND instr(substr(relative_path, length(?) + 2), '/') > 0
            ORDER BY folder COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            let likePrefix = "\(escapeLike(normalized))/%"
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: normalized)
            try db.bindText(statement, index: 3, value: likePrefix)
            try db.bindText(statement, index: 4, value: normalized)
            try db.bindInt64(statement, index: 5, value: Int64(max(1, limit)))
        }
        defer { db.finalize(statement) }

        var names: [String] = []
        while try db.step(statement) == SQLITE_ROW {
            let name = db.columnText(statement, index: 0)
            if !name.isEmpty {
                names.append(name)
            }
        }
        return names
    }

    private func immediateChildFiles(normalized: String) throws -> [DriveEntry] {
        let sql: String
        let statement: OpaquePointer
        if normalized.isEmpty {
            sql = """
            SELECT relative_path, file_name, size_bytes, modified_at
            FROM files
            WHERE instr(relative_path, '/') = 0
            ORDER BY file_name COLLATE NOCASE;
            """
            statement = try db.prepare(sql)
        } else {
            sql = """
            SELECT relative_path, file_name, size_bytes, modified_at
            FROM files
            WHERE relative_path LIKE ? ESCAPE '\\'
              AND instr(substr(relative_path, length(?) + 2), '/') = 0
            ORDER BY file_name COLLATE NOCASE;
            """
            statement = try db.prepare(sql)
            let likePrefix = "\(escapeLike(normalized))/%"
            try db.bindText(statement, index: 1, value: likePrefix)
            try db.bindText(statement, index: 2, value: normalized)
        }
        defer { db.finalize(statement) }

        var files: [DriveEntry] = []
        while try db.step(statement) == SQLITE_ROW {
            let path = db.columnText(statement, index: 0)
            let name = db.columnText(statement, index: 1)
            files.append(
                DriveEntry(
                    relativePath: path,
                    name: name,
                    isDirectory: false,
                    sizeBytes: db.columnInt64(statement, index: 2),
                    modifiedAt: parseDate(db.columnText(statement, index: 3))
                )
            )
        }
        return files
    }

    private func folderExtensionCounts(normalized: String, limit: Int) throws -> [DriveExtensionCount] {
        let sql: String
        let statement: OpaquePointer
        if normalized.isEmpty {
            sql = """
            SELECT COALESCE(extension, ''), COUNT(*) AS c
            FROM files
            WHERE instr(relative_path, '/') = 0
            GROUP BY COALESCE(extension, '')
            ORDER BY c DESC, COALESCE(extension, '') COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            try db.bindInt64(statement, index: 1, value: Int64(max(1, limit)))
        } else {
            sql = """
            SELECT COALESCE(extension, ''), COUNT(*) AS c
            FROM files
            WHERE relative_path = ?
               OR (
                 relative_path LIKE ? ESCAPE '\\'
                 AND instr(substr(relative_path, length(?) + 2), '/') = 0
               )
            GROUP BY COALESCE(extension, '')
            ORDER BY c DESC, COALESCE(extension, '') COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            let likePrefix = "\(escapeLike(normalized))/%"
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: likePrefix)
            try db.bindText(statement, index: 3, value: normalized)
            try db.bindInt64(statement, index: 4, value: Int64(max(1, limit)))
        }
        defer { db.finalize(statement) }

        var extensions: [DriveExtensionCount] = []
        while try db.step(statement) == SQLITE_ROW {
            extensions.append(
                DriveExtensionCount(
                    fileExtension: db.columnText(statement, index: 0),
                    count: Int(db.columnInt64(statement, index: 1))
                )
            )
        }
        return extensions
    }

    private func folderChildFolderCounts(normalized: String, limit: Int) throws -> [DriveFolderCount] {
        let sql: String
        let statement: OpaquePointer
        if normalized.isEmpty {
            sql = """
            SELECT
              substr(relative_path, 1, instr(relative_path, '/') - 1) AS folder,
              COUNT(*) AS c,
              COALESCE(SUM(size_bytes), 0) AS bytes
            FROM files
            WHERE instr(relative_path, '/') > 0
            GROUP BY folder
            ORDER BY c DESC, folder COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            try db.bindInt64(statement, index: 1, value: Int64(max(1, limit)))
        } else {
            sql = """
            SELECT
              ? || '/' || substr(
                substr(relative_path, length(?) + 2),
                1,
                instr(substr(relative_path, length(?) + 2), '/') - 1
              ) AS folder,
              COUNT(*) AS c,
              COALESCE(SUM(size_bytes), 0) AS bytes
            FROM files
            WHERE relative_path LIKE ? ESCAPE '\\'
              AND instr(substr(relative_path, length(?) + 2), '/') > 0
            GROUP BY folder
            ORDER BY c DESC, folder COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            let likePrefix = "\(escapeLike(normalized))/%"
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: normalized)
            try db.bindText(statement, index: 3, value: normalized)
            try db.bindText(statement, index: 4, value: likePrefix)
            try db.bindText(statement, index: 5, value: normalized)
            try db.bindInt64(statement, index: 6, value: Int64(max(1, limit)))
        }
        defer { db.finalize(statement) }

        var results: [DriveFolderCount] = []
        while try db.step(statement) == SQLITE_ROW {
            let folder = db.columnText(statement, index: 0)
            guard !folder.isEmpty else { continue }
            results.append(
                DriveFolderCount(
                    folder: folder,
                    fileCount: Int(db.columnInt64(statement, index: 1)),
                    totalBytes: db.columnInt64(statement, index: 2)
                )
            )
        }
        return results
    }

    private func folderSampleFiles(normalized: String, limit: Int) throws -> [String] {
        let sql: String
        let statement: OpaquePointer
        if normalized.isEmpty {
            sql = """
            SELECT relative_path
            FROM files
            WHERE instr(relative_path, '/') = 0
            ORDER BY relative_path COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            try db.bindInt64(statement, index: 1, value: Int64(max(1, limit)))
        } else {
            sql = """
            SELECT relative_path
            FROM files
            WHERE relative_path = ?
               OR (
                 relative_path LIKE ? ESCAPE '\\'
                 AND instr(substr(relative_path, length(?) + 2), '/') = 0
               )
            ORDER BY relative_path COLLATE NOCASE
            LIMIT ?;
            """
            statement = try db.prepare(sql)
            let likePrefix = "\(escapeLike(normalized))/%"
            try db.bindText(statement, index: 1, value: normalized)
            try db.bindText(statement, index: 2, value: likePrefix)
            try db.bindText(statement, index: 3, value: normalized)
            try db.bindInt64(statement, index: 4, value: Int64(max(1, limit)))
        }
        defer { db.finalize(statement) }
        var samples: [String] = []
        while try db.step(statement) == SQLITE_ROW {
            samples.append(db.columnText(statement, index: 0))
        }
        return samples
    }

    private func fetchHits(sql: String, bindLimit: Int, types: [String] = []) throws -> [IndexHit] {
        let statement = try db.prepare(sql)
        defer { db.finalize(statement) }
        let next = try bindTypes(types, to: statement, from: 1)
        try db.bindInt64(statement, index: next, value: Int64(bindLimit))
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
          modified_at, indexed_status, text_status, text_excerpt, updated_at
        ) VALUES(?,?,?,?,?,?,?,?,?,?);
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
        let textStatus = file.textStatus
        let excerpt = file.textExcerpt

        try db.bindText(statement, index: 7, value: status)
        try db.bindText(statement, index: 8, value: textStatus)
        if let excerpt {
            try db.bindText(statement, index: 9, value: excerpt)
        } else {
            try db.bindNull(statement, index: 9)
        }
        try db.bindText(statement, index: 10, value: ISO8601DateFormatter().string(from: Date()))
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
              text_status TEXT NOT NULL DEFAULT 'pending',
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

            CREATE INDEX IF NOT EXISTS idx_files_relative_path ON files(relative_path);
            CREATE INDEX IF NOT EXISTS idx_files_file_name ON files(file_name COLLATE NOCASE);
            CREATE INDEX IF NOT EXISTS idx_files_size_bytes ON files(size_bytes DESC);
            CREATE INDEX IF NOT EXISTS idx_files_modified_at ON files(modified_at);
            CREATE INDEX IF NOT EXISTS idx_files_extension ON files(extension);
            CREATE INDEX IF NOT EXISTS idx_files_text_status ON files(text_status);
            """
        )
        try ensureColumn(
            db,
            table: "files",
            column: "text_status",
            ddl: "TEXT NOT NULL DEFAULT 'pending'"
        )
        // Backfill rows from pre-v0.3.0 indexes.
        try db.exec(
            """
            UPDATE files
            SET text_status='done'
            WHERE indexed_status='indexed_text'
              AND (text_status IS NULL OR text_status='' OR text_status='pending')
              AND text_excerpt IS NOT NULL;
            """
        )
        try db.exec(
            """
            UPDATE files
            SET text_status='skipped'
            WHERE indexed_status='skipped_binary'
              AND (text_status IS NULL OR text_status='' OR text_status='pending');
            """
        )
    }

    private static func ensureColumn(
        _ db: SQLiteDatabase,
        table: String,
        column: String,
        ddl: String
    ) throws {
        let statement = try db.prepare("PRAGMA table_info(\(table));")
        defer { db.finalize(statement) }
        var exists = false
        while try db.step(statement) == SQLITE_ROW {
            if db.columnText(statement, index: 1) == column {
                exists = true
                break
            }
        }
        if !exists {
            try db.exec("ALTER TABLE \(table) ADD COLUMN \(column) \(ddl);")
        }
    }

    private func escapeLike(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// Quotes each word, so hyphens and words like AND or NOT are text rather than FTS5 syntax.
    private func ftsQuery(from raw: String, matchAny: Bool) -> String {
        let tokens = raw
            .split { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" }
            .map(String.init)
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
        if tokens.isEmpty {
            return "\"\(raw.replacingOccurrences(of: "\"", with: ""))\""
        }
        return tokens.map { "\"\($0)\"*" }.joined(separator: matchAny ? " OR " : " ")
    }

    private func typeClause(_ types: [String], column: String) -> String {
        guard !types.isEmpty else { return "" }
        return "AND \(column) IN (\(types.map { _ in "?" }.joined(separator: ",")))"
    }

    /// Returns the next free parameter index.
    private func bindTypes(_ types: [String], to statement: OpaquePointer, from index: Int32) throws -> Int32 {
        var next = index
        for type in types {
            try db.bindText(statement, index: next, value: type)
            next += 1
        }
        return next
    }

    private func parseDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        return ISO8601DateFormatter().date(from: value)
    }
}

/// Cross-isolation cancel / pause flags for FileManager enumerator callbacks and Phase 2 chunks.
final class DriveIndexerCancelBox: @unchecked Sendable {
    static let shared = DriveIndexerCancelBox()
    var isCancelled = false
    var isPaused = false
}
