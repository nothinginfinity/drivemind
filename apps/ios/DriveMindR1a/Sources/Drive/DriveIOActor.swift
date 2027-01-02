import Foundation

/// Candidate discovered during a streaming index walk, with optional pre-read text.
struct IndexWalkFile: Sendable {
    let entry: DriveEntry
    let textExcerpt: String?
    let indexedStatus: String
    let readError: String?
}

/// All security-scoped file I/O and NSFileCoordinator work runs off the main actor.
actor DriveIOActor {
    static let bookmarkKey = "drivemind.r1a.folderBookmark"
    static let listingCap = 200
    /// Files pulled per batch so the actor can release between SQLite commits / UI updates.
    static let indexBatchSize = 40
    static let indexTextByteCap = ApprovedExcerptReader.indexMaximumBytes

    private var rootURL: URL?
    private var isAccessing = false

    /// Stateful enumerator kept between `pullIndexBatch` calls so we never pre-scan the whole tree.
    private var indexEnumerator: FileManager.DirectoryEnumerator?
    private var indexWalkRoot: URL?
    private var indexWalkError: String?

    var hasActiveRoot: Bool { rootURL != nil }

    func currentRoot() -> URL? { rootURL }

    func folderLabel() -> String? {
        guard let rootURL else { return nil }
        return Self.displayName(for: rootURL)
    }

    /// Prefer localized / volume name when the last path component is a raw volume UUID.
    static func displayName(for url: URL) -> String {
        let last = url.lastPathComponent
        guard PathSafety.looksLikeVolumeUUID(last) else { return last }
        if let values = try? url.resourceValues(forKeys: [.volumeNameKey, .localizedNameKey]) {
            if let volume = values.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !volume.isEmpty {
                return volume
            }
            if let localized = values.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !localized.isEmpty,
               !PathSafety.looksLikeVolumeUUID(localized) {
                return localized
            }
        }
        return last
    }

    func hasSavedBookmark() -> Bool {
        UserDefaults.standard.data(forKey: Self.bookmarkKey) != nil
    }

    /// Grants a new folder. Releases any previous scope first.
    func selectFolder(_ url: URL) throws -> (label: String, bookmarkSaved: Bool) {
        releaseScope()
        endIndexWalk()
        guard url.isFileURL else { throw LocalReadError.inaccessible }

        // Document-picker URLs typically return true. Already-accessible URLs (unit tests,
        // app container) may return false — only pair stopAccessing with a successful start.
        let started = url.startAccessingSecurityScopedResource()
        isAccessing = started

        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            if started {
                url.stopAccessingSecurityScopedResource()
            }
            isAccessing = false
            throw LocalReadError.invalidFile
        }

        // Verify the directory is readable; fail closed if neither scoped nor readable.
        let readable = (try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) != nil
        guard started || readable else {
            throw LocalReadError.inaccessible
        }

        rootURL = url
        var bookmarkSaved = false
        do {
            let bookmark = try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: Self.bookmarkKey)
            bookmarkSaved = true
        } catch {
            bookmarkSaved = false
        }
        return (Self.displayName(for: url), bookmarkSaved)
    }

    /// Attempts to restore the saved bookmark without deleting it on transient failure.
    @discardableResult
    func reconnectSavedBookmark() throws -> String {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else {
            throw LocalReadError.notConnected
        }

        // Release any existing live scope before restoring.
        if isAccessing, let rootURL {
            rootURL.stopAccessingSecurityScopedResource()
            isAccessing = false
            self.rootURL = nil
        }
        endIndexWalk()

        var stale = false
        let url: URL
        do {
            url = try URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        } catch {
            // Keep bookmark — drive may simply be unplugged.
            throw LocalReadError.inaccessible
        }

        let started = url.startAccessingSecurityScopedResource()
        guard started else {
            // Do NOT call stopAccessing when start failed (balances start/stop).
            // Preserve bookmark for a later reconnect.
            throw LocalReadError.inaccessible
        }
        isAccessing = true

        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            url.stopAccessingSecurityScopedResource()
            isAccessing = false
            throw LocalReadError.invalidFile
        }

        rootURL = url

        // Refresh stale bookmarks after successful access.
        if stale {
            if let refreshed = try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                UserDefaults.standard.set(refreshed, forKey: Self.bookmarkKey)
            }
        }
        return Self.displayName(for: url)
    }

    func disconnect(clearBookmark: Bool) {
        endIndexWalk()
        releaseScope()
        if clearBookmark {
            UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        }
    }

    /// Ensures the current root security-scoped resource is active.
    /// Re-asserts access when the volume woke from sleep, or restores from the saved bookmark.
    func ensureRootAccess() throws {
        if let rootURL {
            if !isAccessing {
                let started = rootURL.startAccessingSecurityScopedResource()
                isAccessing = started
                if started { return }
            } else {
                return
            }
        }
        // No live root or startAccess failed — try bookmark restore.
        _ = try reconnectSavedBookmark()
    }

    /// Lists children under a relative path. Sorted, then optionally capped.
    func listChildren(
        relativePath: String,
        cap: Int? = listingCap
    ) throws -> (entries: [DriveEntry], truncated: Bool, totalEligible: Int) {
        try ensureRootAccess()
        guard let rootURL else { throw LocalReadError.notConnected }
        let aliases = [Self.displayName(for: rootURL)]
        let normalized = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        let directory = try PathSafety.resolveChild(root: rootURL, relativePath: normalized)
        guard PathSafety.isStrictlyContained(file: directory, within: rootURL)
                || PathSafety.normalizedURL(directory) == PathSafety.normalizedURL(rootURL) else {
            throw LocalReadError.outsideRoot
        }

        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw LocalReadError.invalidFile
        }

        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .contentModificationDateKey
                ],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw LocalReadError.inaccessible
        }

        var collected: [DriveEntry] = []
        for url in urls {
            let name = url.lastPathComponent
            guard !name.hasPrefix(".") else { continue }
            if PathSafety.shouldSkipDirectoryName(name) { continue }

            // Per-entry failures must not kill the whole listing.
            guard let resource = try? url.resourceValues(
                forKeys: [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .contentModificationDateKey
                ]
            ) else { continue }

            if resource.isSymbolicLink == true { continue }

            let childRelative: String
            do {
                childRelative = try PathSafety.relativePath(for: url, root: rootURL)
            } catch {
                continue
            }

            if resource.isDirectory == true {
                collected.append(
                    DriveEntry(
                        relativePath: childRelative,
                        name: name,
                        isDirectory: true,
                        sizeBytes: 0,
                        modifiedAt: resource.contentModificationDate
                    )
                )
                continue
            }

            guard resource.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            guard PathSafety.indexableExtensions.contains(ext) else { continue }
            guard PathSafety.isStrictlyContained(file: url, within: rootURL) else { continue }

            collected.append(
                DriveEntry(
                    relativePath: childRelative,
                    name: name,
                    isDirectory: false,
                    sizeBytes: Int64(resource.fileSize ?? 0),
                    modifiedAt: resource.contentModificationDate
                )
            )
        }

        let sorted = collected.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory && !$1.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        let total = sorted.count
        if let cap, sorted.count > cap {
            return (Array(sorted.prefix(cap)), true, total)
        }
        return (sorted, false, total)
    }

    func readExcerpt(relativePath: String) throws -> ApprovedExcerpt {
        do {
            try ensureRootAccess()
        } catch let error as LocalReadError {
            throw error
        } catch {
            throw LocalReadError.inaccessible
        }
        guard let rootURL else { throw LocalReadError.notConnected }
        let aliases = [Self.displayName(for: rootURL)]
        let normalized = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        let safe = try PathSafety.sanitizeRelativePath(normalized)
        guard !safe.isEmpty else { throw LocalReadError.invalidFile }
        let fileURL = try PathSafety.resolveChild(root: rootURL, relativePath: safe)
        do {
            return try ApprovedExcerptReader.read(
                fileURL: fileURL,
                approvedRoot: rootURL,
                relativePath: safe
            )
        } catch let error as LocalReadError {
            throw error
        } catch {
            // External volumes can report generic Cocoa errors when unplugged/asleep.
            throw LocalReadError.inaccessible
        }
    }

    /// Starts a streaming index walk. Must be paired with `pullIndexBatch` / `endIndexWalk`.
    func beginIndexWalk() throws {
        guard let rootURL else { throw LocalReadError.notConnected }
        endIndexWalk()
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .fileSizeKey,
                .contentModificationDateKey
            ],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            throw LocalReadError.inaccessible
        }
        indexEnumerator = enumerator
        indexWalkRoot = rootURL
        indexWalkError = nil
    }

    /// Pulls up to `limit` indexable files, reading bounded UTF-8 text inline (no NSFileCoordinator).
    /// Returns `done == true` when the walk is finished. Releases the actor between batches so
    /// the indexer can commit SQLite and update UI without holding I/O.
    func pullIndexBatch(
        limit: Int = indexBatchSize,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> (files: [IndexWalkFile], done: Bool, lastError: String?) {
        guard let rootURL = indexWalkRoot ?? rootURL else { throw LocalReadError.notConnected }
        guard let enumerator = indexEnumerator else {
            return ([], true, indexWalkError)
        }

        var batch: [IndexWalkFile] = []
        let cap = max(1, limit)

        while batch.count < cap {
            if isCancelled() { throw LocalReadError.cancelled }
            guard let next = enumerator.nextObject() as? URL else {
                endIndexWalk()
                return (batch, true, indexWalkError)
            }

            let name = next.lastPathComponent
            if PathSafety.shouldSkipDirectoryName(name) {
                enumerator.skipDescendants()
                continue
            }

            let resource: URLResourceValues
            do {
                resource = try next.resourceValues(
                    forKeys: [
                        .isRegularFileKey,
                        .isDirectoryKey,
                        .isSymbolicLinkKey,
                        .fileSizeKey,
                        .contentModificationDateKey
                    ]
                )
            } catch {
                indexWalkError = "Scan error at \(name): \(error.localizedDescription)"
                continue
            }

            if resource.isSymbolicLink == true {
                if resource.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            if resource.isDirectory == true {
                // Explicit heavy-folder skip even when not dot-prefixed (e.g. node_modules).
                if PathSafety.shouldSkipDirectoryName(name) {
                    enumerator.skipDescendants()
                }
                continue
            }

            guard resource.isRegularFile == true else { continue }

            let ext = next.pathExtension.lowercased()
            guard PathSafety.indexableExtensions.contains(ext) else { continue }
            guard PathSafety.isContainedSkippingSymlinkResolution(file: next, within: rootURL) else {
                continue
            }

            let relative: String
            do {
                relative = try PathSafety.relativePath(for: next, root: rootURL, resolveSymlinks: false)
            } catch {
                indexWalkError = "Path error at \(name): \(error.localizedDescription)"
                continue
            }

            let entry = DriveEntry(
                relativePath: relative,
                name: name,
                isDirectory: false,
                sizeBytes: Int64(resource.fileSize ?? 0),
                modifiedAt: resource.contentModificationDate
            )
            batch.append(readIndexCandidate(entry: entry, fileURL: next, root: rootURL))
        }

        return (batch, false, indexWalkError)
    }

    func endIndexWalk() {
        indexEnumerator = nil
        indexWalkRoot = nil
    }

    func lastIndexWalkError() -> String? { indexWalkError }

    /// Legacy helper used by older tests — still streams internally, never materializes
    /// `enumerator.allObjects`. Prefer `beginIndexWalk` + `pullIndexBatch` for production.
    func enumerateFilesForIndex(
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [DriveEntry] {
        try beginIndexWalk()
        defer { endIndexWalk() }
        var results: [DriveEntry] = []
        while true {
            let batch = try pullIndexBatch(limit: Self.indexBatchSize, isCancelled: isCancelled)
            results.append(contentsOf: batch.files.map(\.entry))
            if batch.done { break }
        }
        return results
    }

    func absoluteURL(forRelativePath relativePath: String) throws -> URL {
        try ensureRootAccess()
        guard let rootURL else { throw LocalReadError.notConnected }
        let aliases = [Self.displayName(for: rootURL)]
        let normalized = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        return try PathSafety.resolveChild(root: rootURL, relativePath: normalized)
    }

    private func readIndexCandidate(entry: DriveEntry, fileURL: URL, root: URL) -> IndexWalkFile {
        let ext = (entry.name as NSString).pathExtension.lowercased()
        do {
            if PathSafety.textExtensions.contains(ext) {
                let approved = try ApprovedExcerptReader.readForIndex(
                    fileURL: fileURL,
                    approvedRoot: root,
                    relativePath: entry.relativePath,
                    maximumBytes: Self.indexTextByteCap
                )
                return IndexWalkFile(
                    entry: entry,
                    textExcerpt: approved.text,
                    indexedStatus: "indexed_text",
                    readError: nil
                )
            }
            if ext == "pdf" {
                let text = try ApprovedExcerptReader.extractPDFText(
                    fileURL: fileURL,
                    approvedRoot: root,
                    maxBytes: Self.indexTextByteCap
                )
                return IndexWalkFile(
                    entry: entry,
                    textExcerpt: text,
                    indexedStatus: "indexed_text",
                    readError: nil
                )
            }
            return IndexWalkFile(
                entry: entry,
                textExcerpt: nil,
                indexedStatus: "skipped_binary",
                readError: nil
            )
        } catch LocalReadError.unreadableText {
            return IndexWalkFile(
                entry: entry,
                textExcerpt: nil,
                indexedStatus: "skipped_binary",
                readError: nil
            )
        } catch LocalReadError.emptyFile {
            return IndexWalkFile(
                entry: entry,
                textExcerpt: nil,
                indexedStatus: "indexed_metadata",
                readError: nil
            )
        } catch {
            // Metadata is still indexed; surface the read error for the Local Index card.
            return IndexWalkFile(
                entry: entry,
                textExcerpt: nil,
                indexedStatus: "indexed_metadata",
                readError: "\(entry.relativePath): \(error.localizedDescription)"
            )
        }
    }

    private func releaseScope() {
        if isAccessing, let rootURL {
            rootURL.stopAccessingSecurityScopedResource()
        }
        isAccessing = false
        rootURL = nil
    }
}
