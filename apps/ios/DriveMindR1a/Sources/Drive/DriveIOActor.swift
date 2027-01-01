import Foundation

/// All security-scoped file I/O and NSFileCoordinator work runs off the main actor.
actor DriveIOActor {
    static let bookmarkKey = "drivemind.r1a.folderBookmark"
    static let listingCap = 200

    private var rootURL: URL?
    private var isAccessing = false

    var hasActiveRoot: Bool { rootURL != nil }

    func currentRoot() -> URL? { rootURL }

    func folderLabel() -> String? {
        rootURL?.lastPathComponent
    }

    func hasSavedBookmark() -> Bool {
        UserDefaults.standard.data(forKey: Self.bookmarkKey) != nil
    }

    /// Grants a new folder. Releases any previous scope first.
    func selectFolder(_ url: URL) throws -> (label: String, bookmarkSaved: Bool) {
        releaseScope()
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
        return (url.lastPathComponent, bookmarkSaved)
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
        return url.lastPathComponent
    }

    func disconnect(clearBookmark: Bool) {
        releaseScope()
        if clearBookmark {
            UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        }
    }

    /// Lists children under a relative path. Sorted, then optionally capped.
    func listChildren(
        relativePath: String,
        cap: Int? = listingCap
    ) throws -> (entries: [DriveEntry], truncated: Bool, totalEligible: Int) {
        guard let rootURL else { throw LocalReadError.notConnected }
        let directory = try PathSafety.resolveChild(root: rootURL, relativePath: relativePath)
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
        guard let rootURL else { throw LocalReadError.notConnected }
        let safe = try PathSafety.sanitizeRelativePath(relativePath)
        guard !safe.isEmpty else { throw LocalReadError.invalidFile }
        let fileURL = try PathSafety.resolveChild(root: rootURL, relativePath: safe)
        return try ApprovedExcerptReader.read(
            fileURL: fileURL,
            approvedRoot: rootURL,
            relativePath: safe
        )
    }

    /// Enumerates regular files recursively for indexing. Skips symlinks.
    func enumerateFilesForIndex(
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [DriveEntry] {
        guard let rootURL else { throw LocalReadError.notConnected }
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

        var results: [DriveEntry] = []
        while let next = enumerator.nextObject() as? URL {
            if isCancelled() { throw LocalReadError.cancelled }
            let name = next.lastPathComponent
            if name.hasPrefix(".") {
                enumerator.skipDescendants()
                continue
            }

            guard let resource = try? next.resourceValues(
                forKeys: [
                    .isRegularFileKey,
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .fileSizeKey,
                    .contentModificationDateKey
                ]
            ) else { continue }

            if resource.isSymbolicLink == true {
                // Do not follow symlink directories.
                if resource.isDirectory == true {
                    enumerator.skipDescendants()
                }
                continue
            }

            if resource.isDirectory == true { continue }
            guard resource.isRegularFile == true else { continue }

            let ext = next.pathExtension.lowercased()
            guard PathSafety.indexableExtensions.contains(ext) else { continue }
            guard PathSafety.isStrictlyContained(file: next, within: rootURL) else { continue }

            guard let relative = try? PathSafety.relativePath(for: next, root: rootURL) else {
                continue
            }
            results.append(
                DriveEntry(
                    relativePath: relative,
                    name: name,
                    isDirectory: false,
                    sizeBytes: Int64(resource.fileSize ?? 0),
                    modifiedAt: resource.contentModificationDate
                )
            )
        }
        return results
    }

    func absoluteURL(forRelativePath relativePath: String) throws -> URL {
        guard let rootURL else { throw LocalReadError.notConnected }
        return try PathSafety.resolveChild(root: rootURL, relativePath: relativePath)
    }

    private func releaseScope() {
        if isAccessing, let rootURL {
            rootURL.stopAccessingSecurityScopedResource()
        }
        isAccessing = false
        rootURL = nil
    }
}
