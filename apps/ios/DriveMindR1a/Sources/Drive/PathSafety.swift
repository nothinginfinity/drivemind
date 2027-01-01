import Foundation
import Darwin

/// Unicode/case-safe path helpers for root confinement on external volumes.
enum PathSafety {
    static let textExtensions: Set<String> = ["txt", "md", "json", "csv", "log"]
    static let indexableExtensions: Set<String> = textExtensions.union(["pdf"])

    /// Dot / system / heavy directories that must never be crawled on USB FileProvider volumes.
    static let skippedDirectoryNames: Set<String> = [
        ".spotlight-v100",
        ".trashes",
        ".fseventsd",
        ".git",
        ".temporaryitems",
        ".documentrevisions-v100",
        ".trash",
        "node_modules",
        ".svn",
        ".hg",
        "__macosx"
    ]

    /// NFC + lowercase comparison key. External volumes are typically case-insensitive.
    static func normalizedComparablePath(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Standardize without resolving symlinks. Prefer this on external FileProvider /
    /// USB-C volumes — `resolvingSymlinksInPath()` can stall indefinitely there.
    static func standardizedURL(_ url: URL) -> URL {
        url.standardizedFileURL
    }

    static func normalizedURL(_ url: URL) -> URL {
        // Keep symlink resolution for security-critical chat reads; callers that walk
        // large external trees should use `isContainedSkippingSymlinkResolution`.
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Returns true when `file` is strictly inside `root` after symlink resolution.
    static func isStrictlyContained(file: URL, within root: URL) -> Bool {
        isContained(file: normalizedURL(file), within: normalizedURL(root), allowEqual: false)
    }

    /// Containment check that avoids `resolvingSymlinksInPath()` — safe when the caller
    /// has already rejected symbolic links via resource values / `O_NOFOLLOW`.
    static func isContainedSkippingSymlinkResolution(file: URL, within root: URL) -> Bool {
        isContained(file: standardizedURL(file), within: standardizedURL(root), allowEqual: false)
    }

    private static func isContained(file: URL, within root: URL, allowEqual: Bool) -> Bool {
        let rootKey = normalizedComparablePath(root.path)
        let fileKey = normalizedComparablePath(file.path)
        if fileKey == rootKey { return allowEqual }
        let prefix = rootKey.hasSuffix("/") ? rootKey : rootKey + "/"
        return fileKey.hasPrefix(prefix)
    }

    /// Rejects empty, absolute, parent, null, and control-bearing relative paths.
    static func sanitizeRelativePath(_ relativePath: String) throws -> String {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." {
            return ""
        }
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") || trimmed.contains("\0") {
            throw LocalReadError.outsideRoot
        }
        let parts = trimmed.split(separator: "/").map(String.init)
        var cleaned: [String] = []
        for part in parts {
            if part.isEmpty || part == "." { continue }
            if part == ".." { throw LocalReadError.outsideRoot }
            if part.contains("\\") { throw LocalReadError.outsideRoot }
            cleaned.append(part)
        }
        return cleaned.joined(separator: "/")
    }

    static func resolveChild(root: URL, relativePath: String) throws -> URL {
        let safe = try sanitizeRelativePath(relativePath)
        if safe.isEmpty { return root }
        let child = safe
            .split(separator: "/")
            .reduce(root) { partial, component in
                partial.appendingPathComponent(String(component), isDirectory: false)
            }
        guard isStrictlyContained(file: child, within: root) || normalizedURL(child) == normalizedURL(root) else {
            throw LocalReadError.outsideRoot
        }
        if !safe.isEmpty {
            guard isStrictlyContained(file: child, within: root) else {
                throw LocalReadError.outsideRoot
            }
        }
        return child
    }

    static func relativePath(for file: URL, root: URL) throws -> String {
        try relativePath(for: file, root: root, resolveSymlinks: true)
    }

    /// Relative path helper. Set `resolveSymlinks` to false when walking USB FileProvider trees.
    static func relativePath(for file: URL, root: URL, resolveSymlinks: Bool) throws -> String {
        let rootURL = resolveSymlinks ? normalizedURL(root) : standardizedURL(root)
        let fileURL = resolveSymlinks ? normalizedURL(file) : standardizedURL(file)
        let rootPath = rootURL.path
        let filePath = fileURL.path
        let rootKey = normalizedComparablePath(rootPath)
        let fileKey = normalizedComparablePath(filePath)
        guard fileKey == rootKey || fileKey.hasPrefix(rootKey.hasSuffix("/") ? rootKey : rootKey + "/") else {
            throw LocalReadError.outsideRoot
        }
        if fileKey == rootKey { return "" }
        let prefixCount = rootPath.count + (rootPath.hasSuffix("/") ? 0 : 1)
        let relative = String(filePath.dropFirst(prefixCount))
        return try sanitizeRelativePath(relative)
    }

    /// True when a directory name should be skipped during recursive indexing.
    static func shouldSkipDirectoryName(_ name: String) -> Bool {
        if name.hasPrefix(".") { return true }
        return skippedDirectoryNames.contains(name.lowercased())
    }

    /// Detects FileProvider volume UUID folder names such as `44E8AB10-C548-…`.
    static func looksLikeVolumeUUID(_ name: String) -> Bool {
        let pattern = #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    /// Uses Darwin `realpath` when available for an additional containment check.
    static func realPathContained(filePath: String, rootPath: String) -> Bool {
        let fileBuf = UnsafeMutablePointer<CChar>.allocate(capacity: Int(PATH_MAX))
        let rootBuf = UnsafeMutablePointer<CChar>.allocate(capacity: Int(PATH_MAX))
        defer {
            fileBuf.deallocate()
            rootBuf.deallocate()
        }
        guard realpath(filePath, fileBuf) != nil, realpath(rootPath, rootBuf) != nil else {
            return false
        }
        let resolvedFile = String(cString: fileBuf)
        let resolvedRoot = String(cString: rootBuf)
        let fileKey = normalizedComparablePath(resolvedFile)
        let rootKey = normalizedComparablePath(resolvedRoot)
        if fileKey == rootKey { return true }
        let prefix = rootKey.hasSuffix("/") ? rootKey : rootKey + "/"
        return fileKey.hasPrefix(prefix)
    }
}
