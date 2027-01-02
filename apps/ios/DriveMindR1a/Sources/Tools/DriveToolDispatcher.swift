import Foundation

/// Canonical local tool names shared by FoundationModels and Cloud Brain.
enum DriveToolName: String, CaseIterable, Sendable {
    case listFolders = "list_folders"
    case searchFilenames = "search_filenames"
    case searchText = "search_text"
    case readFileExcerpt = "read_file_excerpt"
    case driveStats = "drive_stats"
    case largestFiles = "largest_files"
    case recentFiles = "recent_files"
    case folderSummary = "folder_summary"
    case addToBundle = "add_to_bundle"
}

/// Shared read-only local tool execution used by on-device and cloud chat loops.
struct DriveToolDispatcher: Sendable {
    let services: DriveToolServices

    static func openAIToolDefinitions() -> [[String: Any]] {
        DriveToolName.allCases.map { name in
            definition(for: name)
        }
    }

    func invoke(name: String, argumentsJSON: String) async throws -> String {
        guard let tool = DriveToolName(rawValue: name) else {
            return "Unknown tool: \(name)"
        }
        let args = (try? Self.parseObject(argumentsJSON)) ?? [:]
        return await invoke(tool, arguments: args)
    }

    func invoke(name: String, arguments: [String: Any]) async throws -> String {
        guard let tool = DriveToolName(rawValue: name) else {
            return "Unknown tool: \(name)"
        }
        return await invoke(tool, arguments: arguments)
    }

    func invoke(_ tool: DriveToolName, arguments: [String: Any]) async -> String {
        do {
            switch tool {
            case .listFolders:
                let path = stringArg(arguments, keys: ["relativePath", "relative_path", "path"]) ?? ""
                return try await listFolders(relativePath: path)
            case .searchFilenames:
                let query = stringArg(arguments, keys: ["query", "q"]) ?? ""
                return try await searchFilenames(query: query)
            case .searchText:
                let query = stringArg(arguments, keys: ["query", "q"]) ?? ""
                let types = stringArg(arguments, keys: ["fileType", "file_type"]) ?? ""
                return try await searchText(query: query, fileTypes: FileTypeFilter.parse(types))
            case .readFileExcerpt:
                let path = stringArg(arguments, keys: ["relativePath", "relative_path", "path"]) ?? ""
                return try await readFileExcerpt(relativePath: path)
            case .driveStats:
                return try await driveStats()
            case .largestFiles:
                let limit = intArg(arguments, keys: ["limit", "n"]) ?? 15
                return try await largestFiles(limit: limit)
            case .recentFiles:
                let limit = intArg(arguments, keys: ["limit", "n"]) ?? 15
                return try await recentFiles(limit: limit)
            case .folderSummary:
                let path = stringArg(arguments, keys: ["relativePath", "relative_path", "path"]) ?? ""
                return try await folderSummary(relativePath: path)
            case .addToBundle:
                let path = stringArg(arguments, keys: ["relativePath", "relative_path", "path"]) ?? ""
                return try await addToBundle(relativePath: path)
            }
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: tool.rawValue)
        }
    }

    // MARK: - Concrete tools

    func listFolders(relativePath: String, cap: Int = 100) async throws -> String {
        let aliases = await rootAliases()
        let path = DriveToolPath.normalize(relativePath, rootAliases: aliases)

        if let indexed = try await services.indexer.listFolders(relativePath: path, cap: cap) {
            if indexed.folderMissing {
                return await missingFolderMessage(path: path)
            }
            return formatListing(path: path, entries: indexed.entries, truncated: indexed.truncated, total: indexed.totalEligible)
        }

        // Index empty → live disk fallback.
        do {
            let result = try await services.io.listChildren(relativePath: path, cap: cap)
            return formatListing(path: path, entries: result.entries, truncated: result.truncated, total: result.totalEligible)
        } catch LocalReadError.invalidFile {
            return await missingFolderMessage(path: path)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: DriveToolName.listFolders.rawValue)
        }
    }

    func searchFilenames(query: String, limit: Int = 30) async throws -> String {
        let hits = try await services.indexer.searchFilenames(query: query, limit: limit)
        if hits.isEmpty { return "No filename matches for \(query)" }
        return hits.map { "- \($0.relativePath) (\($0.sizeBytes) bytes)" }.joined(separator: "\n")
    }

    func searchText(query: String, limit: Int = 20, fileTypes: Set<String> = []) async throws -> String {
        let hits = try await services.indexer.searchText(query: query, limit: limit, fileTypes: fileTypes)
        if hits.isEmpty { return "No text matches for \(query)" }
        return hits.map { hit in
            let snip = hit.snippet ?? ""
            return "- \(hit.relativePath)\n  \(snip)"
        }.joined(separator: "\n")
    }

    func readFileExcerpt(relativePath: String) async throws -> String {
        let aliases = await rootAliases()
        let path = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        guard !path.isEmpty else {
            return "relativePath is required for read_file_excerpt."
        }
        do {
            let excerpt = try await services.io.readExcerpt(relativePath: path)
            var header = "file: \(excerpt.relativePath)\nbytes: \(excerpt.utf8Bytes)"
            if excerpt.isTruncated { header += " (truncated)" }
            return header + "\n\n" + excerpt.text
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: DriveToolName.readFileExcerpt.rawValue)
        }
    }

    func driveStats() async throws -> String {
        let stats = try await services.indexer.driveStats()
        var lines: [String] = [
            "indexed_files: \(stats.totalFiles)",
            "total_bytes: \(stats.totalBytes)",
            "total_size: \(ByteCountFormatter.string(fromByteCount: stats.totalBytes, countStyle: .file))"
        ]
        if !stats.topFolders.isEmpty {
            lines.append("top_folders:")
            for folder in stats.topFolders {
                lines.append("- \(folder.folder): \(folder.fileCount) files / \(folder.totalBytes) bytes")
            }
        }
        if !stats.topExtensions.isEmpty {
            lines.append("extensions:")
            for item in stats.topExtensions {
                let label = item.fileExtension.isEmpty ? "(none)" : item.fileExtension
                lines.append("- \(label): \(item.count)")
            }
        }
        return lines.joined(separator: "\n")
    }

    func largestFiles(limit: Int = 15) async throws -> String {
        let hits = try await services.indexer.largestFiles(limit: limit)
        if hits.isEmpty { return "No indexed files yet." }
        return hits.map {
            "- \($0.relativePath) (\($0.sizeBytes) bytes)"
        }.joined(separator: "\n")
    }

    func recentFiles(limit: Int = 15, fileTypes: Set<String> = []) async throws -> String {
        let hits = try await services.indexer.recentFiles(limit: limit, fileTypes: fileTypes)
        if hits.isEmpty { return "No indexed files yet." }
        return hits.map { hit in
            let when = hit.modifiedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "unknown"
            return "- \(hit.relativePath) (\(hit.sizeBytes) bytes, modified \(when))"
        }.joined(separator: "\n")
    }

    func folderSummary(relativePath: String) async throws -> String {
        let aliases = await rootAliases()
        let path = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        let summary = try await services.indexer.folderSummary(relativePath: path)
        if summary.fileCount == 0,
           summary.subfolders.isEmpty,
           !path.isEmpty {
            let indexed = (try? await services.indexer.fileCount()) ?? 0
            if indexed > 0 {
                return await missingFolderMessage(path: path)
            }
        }
        var lines: [String] = [
            "folder: \(summary.relativePath)",
            "files: \(summary.fileCount)",
            "bytes: \(summary.totalBytes)",
            "size: \(ByteCountFormatter.string(fromByteCount: summary.totalBytes, countStyle: .file))"
        ]
        if !summary.subfolders.isEmpty {
            lines.append("subfolders:")
            for folder in summary.subfolders.prefix(12) {
                lines.append("- \(folder.folder): \(folder.fileCount) files")
            }
        }
        if !summary.extensions.isEmpty {
            lines.append("extensions:")
            for item in summary.extensions.prefix(12) {
                let label = item.fileExtension.isEmpty ? "(none)" : item.fileExtension
                lines.append("- \(label): \(item.count)")
            }
        }
        if !summary.sampleFilenames.isEmpty {
            lines.append("sample_files:")
            for path in summary.sampleFilenames {
                lines.append("- \(path)")
            }
        }
        return lines.joined(separator: "\n")
    }

    func addToBundle(relativePath: String) async throws -> String {
        let aliases = await rootAliases()
        let trimmed = DriveToolPath.normalize(relativePath, rootAliases: aliases)
        guard !trimmed.isEmpty else {
            return "relativePath is required"
        }

        let indexed = (try? await services.indexer.containsIndexedPath(trimmed)) ?? false
        if !indexed {
            // Still allow verified root reads when the index is stale/empty.
            do {
                _ = try await services.io.absoluteURL(forRelativePath: trimmed)
            } catch {
                return "Path not found in index or approved root: \(trimmed)"
            }
        }

        do {
            let excerpt = try await services.io.readExcerpt(relativePath: trimmed)
            await services.bundleQueue.enqueue(excerpt)
            return "Queued \(excerpt.relativePath) into Bundle Drawer (\(excerpt.utf8Bytes) UTF-8 bytes\(excerpt.isTruncated ? ", truncated" : ""))."
        } catch {
            return "Path not found in index or approved root: \(trimmed)"
        }
    }

    // MARK: - Helpers

    private func rootAliases() async -> [String] {
        var aliases = (try? await services.indexer.rootAliases()) ?? []
        if let label = await services.io.folderLabel() {
            aliases.append(label)
        }
        return aliases
    }

    private func missingFolderMessage(path: String) async -> String {
        let tops = (try? await services.indexer.topLevelFolderNames(limit: 24)) ?? []
        let display = DriveToolPath.displayPath(path)
        if tops.isEmpty {
            return "Folder '\(display)' not found."
        }
        return "Folder '\(display)' not found. Top-level folders: \(tops.joined(separator: ", "))"
    }

    private func formatListing(
        path: String,
        entries: [DriveEntry],
        truncated: Bool,
        total: Int
    ) -> String {
        var lines: [String] = [
            "path: \(DriveToolPath.displayPath(path))",
            "count: \(entries.count)\(truncated ? " (truncated from \(total))" : "")"
        ]
        for entry in entries {
            let kind = entry.isDirectory ? "dir" : "file"
            lines.append("- [\(kind)] \(entry.relativePath) (\(entry.sizeBytes) bytes)")
        }
        return lines.joined(separator: "\n")
    }

    private func stringArg(_ arguments: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = arguments[key] as? String {
                return value
            }
            if let value = arguments[key] as? NSNumber {
                return value.stringValue
            }
        }
        return nil
    }

    private func intArg(_ arguments: [String: Any], keys: [String]) -> Int? {
        for key in keys {
            if let value = arguments[key] as? Int {
                return value
            }
            if let value = arguments[key] as? Double {
                return Int(value)
            }
            if let value = arguments[key] as? NSNumber {
                return value.intValue
            }
            if let value = arguments[key] as? String, let parsed = Int(value) {
                return parsed
            }
        }
        return nil
    }

    static func parseObject(_ json: String) throws -> [String: Any] {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return [:] }
        guard let data = trimmed.data(using: .utf8) else { return [:] }
        let object = try JSONSerialization.jsonObject(with: data)
        return object as? [String: Any] ?? [:]
    }

    private static func definition(for name: DriveToolName) -> [String: Any] {
        let parameters: [String: Any]
        let description: String
        switch name {
        case .listFolders:
            description = "List folders and eligible files under a relative path on the connected local drive. Uses the local SQLite index first (works offline)."
            parameters = objectSchema(properties: [
                "relativePath": stringProperty("Relative folder path. Empty, ., /, or the volume name for root.")
            ])
        case .searchFilenames:
            description = "Search the local SQLite index for filenames or relative paths matching a query."
            parameters = objectSchema(
                properties: ["query": stringProperty("Filename or path substring.")],
                required: ["query"]
            )
        case .searchText:
            description = "Full-text search the local FTS5 index and return matching files with short snippets."
            parameters = objectSchema(
                properties: [
                    "query": stringProperty("Full-text search query."),
                    "fileType": stringProperty("Optional file type to search, such as md.")
                ],
                required: ["query"]
            )
        case .readFileExcerpt:
            description = "Read a bounded UTF-8 excerpt (max 16,384 bytes) from a relative path."
            parameters = objectSchema(
                properties: ["relativePath": stringProperty("Relative file path under the approved drive root.")],
                required: ["relativePath"]
            )
        case .driveStats:
            description = "Summarize indexed file count, total bytes, extension breakdown, and top folders."
            parameters = objectSchema(properties: [:])
        case .largestFiles:
            description = "Return the top N largest indexed files (bounded)."
            parameters = objectSchema(properties: [
                "limit": ["type": "integer", "description": "Max files to return (1-40)."]
            ])
        case .recentFiles:
            description = "Return the top N most recently modified indexed files (bounded)."
            parameters = objectSchema(properties: [
                "limit": ["type": "integer", "description": "Max files to return (1-40)."]
            ])
        case .folderSummary:
            description = "Summarize a specific relative folder: file count, size, subfolders, extensions, sample filenames."
            parameters = objectSchema(properties: [
                "relativePath": stringProperty("Relative folder path. Empty, ., /, or the volume name for root.")
            ])
        case .addToBundle:
            description = "Queue a verified relative path into the live handoff Bundle Drawer for user review/export."
            parameters = objectSchema(
                properties: ["relativePath": stringProperty("Relative file path to queue.")],
                required: ["relativePath"]
            )
        }

        return [
            "type": "function",
            "function": [
                "name": name.rawValue,
                "description": description,
                "parameters": parameters
            ] as [String: Any]
        ]
    }

    private static func stringProperty(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    private static func objectSchema(
        properties: [String: Any],
        required: [String] = []
    ) -> [String: Any] {
        var schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "additionalProperties": false
        ]
        if !required.isEmpty {
            schema["required"] = required
        }
        return schema
    }
}
