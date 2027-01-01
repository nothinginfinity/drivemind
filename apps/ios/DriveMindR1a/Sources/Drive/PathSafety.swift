import Foundation
import Darwin

/// Unicode/case-safe path helpers for root confinement on external volumes.
enum PathSafety {
    static let textExtensions: Set<String> = ["txt", "md", "json", "csv", "log"]
    static let indexableExtensions: Set<String> = textExtensions.union(["pdf"])

    /// NFC + lowercase comparison key. External volumes are typically case-insensitive.
    static func normalizedComparablePath(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func normalizedURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Returns true when `file` is strictly inside `root` after symlink resolution.
    static func isStrictlyContained(file: URL, within root: URL) -> Bool {
        let rootURL = normalizedURL(root)
        let fileURL = normalizedURL(file)
        let rootKey = normalizedComparablePath(rootURL.path)
        let fileKey = normalizedComparablePath(fileURL.path)
        guard fileKey != rootKey else { return false }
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
        let rootURL = normalizedURL(root)
        let fileURL = normalizedURL(file)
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
