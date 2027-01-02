import Foundation

struct DriveExtensionCount: Hashable, Sendable {
    let fileExtension: String
    let count: Int
}

struct DriveFolderCount: Hashable, Sendable {
    let folder: String
    let fileCount: Int
    let totalBytes: Int64
}

struct LiveDriveMap: Hashable, Sendable {
    let rootName: String
    let totalFiles: Int
    let totalBytes: Int64
    let topFolders: [DriveFolderCount]
    let topExtensions: [DriveExtensionCount]
    let newestFiles: [IndexHit]

    var isEmpty: Bool { totalFiles == 0 }

    /// Compact system-instruction block for the ~3B on-device model.
    func systemPromptSection() -> String {
        var lines: [String] = [
            "LIVE DRIVE MAP (local index snapshot — prefer tools for fresh detail):",
            "Root: \(rootName)",
            "Indexed files: \(totalFiles)",
            "Total size: \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
        ]

        if isEmpty {
            lines.append("Index is empty. Use list_folders / drive_stats after the user indexes, or explore with list_folders.")
            return lines.joined(separator: "\n")
        }

        if !topFolders.isEmpty {
            lines.append("Top folders:")
            for folder in topFolders.prefix(8) {
                lines.append(
                    "- \(folder.folder): \(folder.fileCount) files (\(ByteCountFormatter.string(fromByteCount: folder.totalBytes, countStyle: .file)))"
                )
            }
        }

        if !topExtensions.isEmpty {
            let extLine = topExtensions.prefix(10).map { item in
                let label = item.fileExtension.isEmpty ? "(none)" : ".\(item.fileExtension)"
                return "\(label)=\(item.count)"
            }.joined(separator: ", ")
            lines.append("Top extensions: \(extLine)")
        }

        if !newestFiles.isEmpty {
            lines.append("Newest files:")
            for file in newestFiles.prefix(6) {
                let when = file.modifiedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
                lines.append("- \(file.relativePath) (\(when))")
            }
        }

        lines.append(
            "Tools: drive_stats, list_folders, search_filenames, search_text, largest_files, recent_files, folder_summary, read_file_excerpt, add_to_bundle."
        )
        return lines.joined(separator: "\n")
    }

    static func build(
        rootName: String,
        indexer: DriveIndexer,
        topFolderLimit: Int = 8,
        topExtensionLimit: Int = 10,
        newestLimit: Int = 6
    ) async throws -> LiveDriveMap {
        let stats = try await indexer.driveStats(
            topFolderLimit: topFolderLimit,
            topExtensionLimit: topExtensionLimit
        )
        let newest = try await indexer.recentFiles(limit: newestLimit)
        return LiveDriveMap(
            rootName: rootName.isEmpty ? "Drive" : rootName,
            totalFiles: stats.totalFiles,
            totalBytes: stats.totalBytes,
            topFolders: stats.topFolders,
            topExtensions: stats.topExtensions,
            newestFiles: newest
        )
    }
}

struct DriveStatsSnapshot: Hashable, Sendable {
    let totalFiles: Int
    let totalBytes: Int64
    let topFolders: [DriveFolderCount]
    let topExtensions: [DriveExtensionCount]
}

struct FolderSummarySnapshot: Hashable, Sendable {
    let relativePath: String
    let fileCount: Int
    let totalBytes: Int64
    let subfolders: [DriveFolderCount]
    let extensions: [DriveExtensionCount]
    let sampleFilenames: [String]
}
