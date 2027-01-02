import Foundation
import Darwin
import PDFKit

/// Bounded, root-confined local reads. Never accepts a remote path.
enum ApprovedExcerptReader {
    /// Chat / user-approved excerpt cap.
    static let maximumBytes = 16_384
    /// Indexer FTS5 body cap — large enough for useful search, small enough to avoid stalls.
    static let indexMaximumBytes = 262_144
    static let allowedExtensions = PathSafety.textExtensions

    static func read(
        fileURL: URL,
        approvedRoot: URL,
        relativePath: String? = nil
    ) throws -> ApprovedExcerpt {
        guard fileURL.isFileURL, approvedRoot.isFileURL else {
            throw LocalReadError.outsideRoot
        }
        let ext = fileURL.pathExtension.lowercased()
        guard allowedExtensions.contains(ext) else {
            throw LocalReadError.unsupportedType
        }
        guard PathSafety.isStrictlyContained(file: fileURL, within: approvedRoot) else {
            throw LocalReadError.outsideRoot
        }

        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw LocalReadError.invalidFile
        }

        // User-approved chat reads still go through coordination when available, but we
        // never block forever: fall back to the direct bounded path on coordinator failure.
        var coordinationError: NSError?
        var result: Result<ApprovedExcerpt, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordinationError) { coordinatedURL in
            result = Result {
                guard PathSafety.isStrictlyContained(file: coordinatedURL, within: approvedRoot) else {
                    throw LocalReadError.outsideRoot
                }
                let displayRelative: String
                if let relativePath {
                    displayRelative = relativePath
                } else {
                    displayRelative = (try? PathSafety.relativePath(for: fileURL, root: approvedRoot))
                        ?? fileURL.lastPathComponent
                }
                return try readOpenedFile(
                    coordinatedURL,
                    displayName: fileURL.lastPathComponent,
                    relativePath: displayRelative,
                    maximumBytes: maximumBytes,
                    cleanCut: true
                )
            }
        }
        if let result {
            return try result.get()
        }
        // Coordinator returned no work unit (can happen on some FileProvider volumes).
        // Fall through to the non-stalling direct path used by the indexer.
        _ = coordinationError
        let displayRelative = relativePath
            ?? ((try? PathSafety.relativePath(for: fileURL, root: approvedRoot)) ?? fileURL.lastPathComponent)
        return try readOpenedFile(
            fileURL,
            displayName: fileURL.lastPathComponent,
            relativePath: displayRelative,
            maximumBytes: maximumBytes,
            cleanCut: true
        )
    }

    /// Direct bounded read for the indexer — never uses `NSFileCoordinator`, which can
    /// deadlock / stall on external USB-C FileProvider volumes during recursive walks.
    static func readForIndex(
        fileURL: URL,
        approvedRoot: URL,
        relativePath: String? = nil,
        maximumBytes: Int = indexMaximumBytes
    ) throws -> ApprovedExcerpt {
        guard fileURL.isFileURL, approvedRoot.isFileURL else {
            throw LocalReadError.outsideRoot
        }
        let ext = fileURL.pathExtension.lowercased()
        guard allowedExtensions.contains(ext) else {
            throw LocalReadError.unsupportedType
        }
        // Prefer non-resolving containment for USB FileProvider trees; we verify regular
        // file + reject symlinks via open(O_NOFOLLOW) + fstat below.
        guard PathSafety.isContainedSkippingSymlinkResolution(file: fileURL, within: approvedRoot)
                || PathSafety.isStrictlyContained(file: fileURL, within: approvedRoot) else {
            throw LocalReadError.outsideRoot
        }

        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw LocalReadError.invalidFile
        }

        let displayRelative = relativePath
            ?? ((try? PathSafety.relativePath(for: fileURL, root: approvedRoot, resolveSymlinks: false))
                ?? fileURL.lastPathComponent)
        return try readOpenedFile(
            fileURL,
            displayName: fileURL.lastPathComponent,
            relativePath: displayRelative,
            maximumBytes: maximumBytes
        )
    }

    /// Bounded PDF text extraction for indexing (not used for the approved chat excerpt path).
    static func extractPDFText(
        fileURL: URL,
        approvedRoot: URL,
        maxBytes: Int = indexMaximumBytes
    ) throws -> String {
        guard PathSafety.isContainedSkippingSymlinkResolution(file: fileURL, within: approvedRoot)
                || PathSafety.isStrictlyContained(file: fileURL, within: approvedRoot) else {
            throw LocalReadError.outsideRoot
        }
        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw LocalReadError.invalidFile
        }
        guard let document = PDFDocument(url: fileURL) else {
            throw LocalReadError.unreadableText
        }
        var collected = ""
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index), let pageText = page.string else { continue }
            collected += pageText
            if collected.utf8.count >= maxBytes { break }
        }
        let data = Data(collected.utf8)
        let bounded = utf8Prefix(data, maxBytes: maxBytes)
        guard let text = String(data: bounded, encoding: .utf8), !text.isEmpty else {
            throw LocalReadError.unreadableText
        }
        return text
    }

    private static func readOpenedFile(
        _ url: URL,
        displayName: String,
        relativePath: String,
        maximumBytes: Int,
        cleanCut: Bool = false
    ) throws -> ApprovedExcerpt {
        // O_NOFOLLOW blocks a final-component symlink swap; O_NONBLOCK avoids FIFO hang;
        // fstat verifies a regular file before reading.
        let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
        let descriptor = Darwin.open(url.path, flags)
        guard descriptor >= 0 else { throw LocalReadError.inaccessible }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw LocalReadError.invalidFile
        }

        // Clear O_NONBLOCK after confirming a regular file so reads behave normally.
        let currentFlags = fcntl(descriptor, F_GETFL)
        if currentFlags >= 0 {
            _ = fcntl(descriptor, F_SETFL, currentFlags & ~O_NONBLOCK)
        }

        let cap = max(1, maximumBytes)
        var read = Data()
        while read.count < cap + 1 {
            let next = try handle.read(upToCount: cap + 1 - read.count) ?? Data()
            if next.isEmpty { break }
            read.append(next)
        }
        guard !read.isEmpty else { throw LocalReadError.emptyFile }
        let isTruncated = read.count > cap
        let prefix = Data(read.prefix(cap))
        guard !prefix.contains(0) else { throw LocalReadError.unreadableText }

        let trims: ClosedRange<Int> = isTruncated ? 0...3 : 0...0
        for trim in trims where prefix.count >= trim {
            let bounded = Data(prefix.prefix(prefix.count - trim))
            if let decoded = String(data: bounded, encoding: .utf8) {
                let text = isTruncated && cleanCut ? ExcerptCutter.cleanCut(decoded) : decoded
                return ApprovedExcerpt(
                    relativePath: relativePath,
                    fileName: displayName,
                    text: text,
                    utf8Bytes: text.utf8.count,
                    isTruncated: isTruncated,
                    originalBytes: Int64(info.st_size)
                )
            }
        }
        throw LocalReadError.unreadableText
    }

    static func utf8Prefix(_ data: Data, maxBytes: Int) -> Data {
        let prefix = Data(data.prefix(maxBytes))
        if prefix.count < maxBytes { return prefix }
        for trim in 0...3 where prefix.count >= trim {
            let bounded = Data(prefix.prefix(prefix.count - trim))
            if String(data: bounded, encoding: .utf8) != nil {
                return bounded
            }
        }
        return Data(prefix.prefix(max(0, prefix.count - 3)))
    }
}
