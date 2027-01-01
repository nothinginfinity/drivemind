import Foundation
import Darwin
import PDFKit

/// Bounded, root-confined local reads. Never accepts a remote path.
enum ApprovedExcerptReader {
    static let maximumBytes = 16_384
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

        var coordinationError: NSError?
        var result: Result<ApprovedExcerpt, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordinationError) { coordinatedURL in
            result = Result {
                // Re-validate the coordinated URL — File Coordination may replace it.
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
                    relativePath: displayRelative
                )
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw LocalReadError.inaccessible }
        return try result.get()
    }

    /// Bounded PDF text extraction for indexing (not used for the approved chat excerpt path).
    static func extractPDFText(fileURL: URL, approvedRoot: URL, maxBytes: Int = maximumBytes) throws -> String {
        guard PathSafety.isStrictlyContained(file: fileURL, within: approvedRoot) else {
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
        relativePath: String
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

        var read = Data()
        while read.count < maximumBytes + 1 {
            let next = try handle.read(upToCount: maximumBytes + 1 - read.count) ?? Data()
            if next.isEmpty { break }
            read.append(next)
        }
        guard !read.isEmpty else { throw LocalReadError.emptyFile }
        let isTruncated = read.count > maximumBytes
        let prefix = Data(read.prefix(maximumBytes))
        guard !prefix.contains(0) else { throw LocalReadError.unreadableText }

        let trims: ClosedRange<Int> = isTruncated ? 0...3 : 0...0
        for trim in trims where prefix.count >= trim {
            let bounded = Data(prefix.prefix(prefix.count - trim))
            if let text = String(data: bounded, encoding: .utf8) {
                return ApprovedExcerpt(
                    relativePath: relativePath,
                    fileName: displayName,
                    text: text,
                    utf8Bytes: bounded.count,
                    isTruncated: isTruncated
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
