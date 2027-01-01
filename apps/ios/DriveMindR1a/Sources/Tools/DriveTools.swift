import Foundation
import FoundationModels

/// Shared service handle for FoundationModels tools (actors are Sendable).
struct DriveToolServices: Sendable {
    let io: DriveIOActor
    let indexer: DriveIndexer
}

struct ListFoldersTool: Tool {
    let name = "list_folders"
    let description = "List folders and eligible files under a relative path on the connected local drive."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Relative folder path under the drive root. Use empty string or . for the root.")
        let relativePath: String
    }

    func call(arguments: Arguments) async throws -> String {
        let path = arguments.relativePath
        let result = try await services.io.listChildren(relativePath: path, cap: 100)
        var lines: [String] = [
            "path: \(path.isEmpty ? "." : path)",
            "count: \(result.entries.count)\(result.truncated ? " (truncated from \(result.totalEligible))" : "")"
        ]
        for entry in result.entries {
            let kind = entry.isDirectory ? "dir" : "file"
            lines.append("- [\(kind)] \(entry.relativePath) (\(entry.sizeBytes) bytes)")
        }
        return lines.joined(separator: "\n")
    }
}

struct SearchFilenamesTool: Tool {
    let name = "search_filenames"
    let description = "Search the local SQLite index for filenames or relative paths matching a query."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Filename or path substring to search.")
        let query: String
    }

    func call(arguments: Arguments) async throws -> String {
        let hits = try await services.indexer.searchFilenames(query: arguments.query, limit: 30)
        if hits.isEmpty { return "No filename matches for \(arguments.query)" }
        return hits.map { "- \($0.relativePath) (\($0.sizeBytes) bytes)" }.joined(separator: "\n")
    }
}

struct SearchTextTool: Tool {
    let name = "search_text"
    let description = "Full-text search the local FTS5 index and return matching files with short snippets."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Full-text search query.")
        let query: String
    }

    func call(arguments: Arguments) async throws -> String {
        let hits = try await services.indexer.searchText(query: arguments.query, limit: 20)
        if hits.isEmpty { return "No text matches for \(arguments.query)" }
        return hits.map { hit in
            let snip = hit.snippet ?? ""
            return "- \(hit.relativePath)\n  \(snip)"
        }.joined(separator: "\n")
    }
}

struct ReadFileExcerptTool: Tool {
    let name = "read_file_excerpt"
    let description = "Read a bounded UTF-8 excerpt (max 16,384 bytes) from a specific relative path on the connected drive."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Relative file path under the approved drive root.")
        let relativePath: String
    }

    func call(arguments: Arguments) async throws -> String {
        let excerpt = try await services.io.readExcerpt(relativePath: arguments.relativePath)
        var header = "file: \(excerpt.relativePath)\nbytes: \(excerpt.utf8Bytes)"
        if excerpt.isTruncated { header += " (truncated)" }
        return header + "\n\n" + excerpt.text
    }
}

enum DriveToolFactory {
    static func makeTools(services: DriveToolServices) -> [any Tool] {
        [
            ListFoldersTool(services: services),
            SearchFilenamesTool(services: services),
            SearchTextTool(services: services),
            ReadFileExcerptTool(services: services)
        ]
    }
}
