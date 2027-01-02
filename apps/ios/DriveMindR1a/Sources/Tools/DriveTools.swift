import Foundation
import FoundationModels

/// Shared service handle for FoundationModels tools (actors are Sendable).
struct DriveToolServices: Sendable {
    let io: DriveIOActor
    let indexer: DriveIndexer
    let bundleQueue: BundleHandoffQueue

    var dispatcher: DriveToolDispatcher {
        DriveToolDispatcher(services: self)
    }
}

struct ListFoldersTool: Tool {
    let name = "list_folders"
    let description = "List folders and eligible files under a relative path. Prefers the local SQLite index (works offline)."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Relative folder path under the drive root. Use empty string, ., /, or the volume name for the root.")
        let relativePath: String
    }

    func call(arguments: Arguments) async throws -> String {
        do {
            return try await services.dispatcher.listFolders(relativePath: arguments.relativePath)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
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
        do {
            return try await services.dispatcher.searchFilenames(query: arguments.query)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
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
        do {
            return try await services.dispatcher.searchText(query: arguments.query)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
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
        do {
            return try await services.dispatcher.readFileExcerpt(relativePath: arguments.relativePath)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
    }
}

struct DriveStatsTool: Tool {
    let name = "drive_stats"
    let description = "Summarize indexed file count, total bytes, extension breakdown, and top folders."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        /// FoundationModels requires a generable argument shape; value is ignored.
        @Guide(description: "Unused. Pass an empty string.")
        let unused: String
    }

    func call(arguments: Arguments) async throws -> String {
        _ = arguments
        do {
            return try await services.dispatcher.driveStats()
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
    }
}

struct LargestFilesTool: Tool {
    let name = "largest_files"
    let description = "Return the top N largest indexed files (bounded)."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Max files to return (1-40). Default 15.")
        let limit: Int
    }

    func call(arguments: Arguments) async throws -> String {
        do {
            let limit = arguments.limit == 0 ? 15 : arguments.limit
            return try await services.dispatcher.largestFiles(limit: limit)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
    }
}

struct RecentFilesTool: Tool {
    let name = "recent_files"
    let description = "Return the top N most recently modified indexed files (bounded)."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Max files to return (1-40). Default 15.")
        let limit: Int
    }

    func call(arguments: Arguments) async throws -> String {
        do {
            let limit = arguments.limit == 0 ? 15 : arguments.limit
            return try await services.dispatcher.recentFiles(limit: limit)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
    }
}

struct FolderSummaryTool: Tool {
    let name = "folder_summary"
    let description = "Summarize a specific relative folder: file count, size, subfolders, extensions, sample filenames."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Relative folder path under the drive root. Use empty string, ., /, or the volume name for the root.")
        let relativePath: String
    }

    func call(arguments: Arguments) async throws -> String {
        do {
            return try await services.dispatcher.folderSummary(relativePath: arguments.relativePath)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
    }
}

struct AddToBundleTool: Tool {
    let name = "add_to_bundle"
    let description = "Queue a verified relative path into the live handoff Bundle Drawer for user review/export/send."
    let services: DriveToolServices

    @Generable
    struct Arguments {
        @Guide(description: "Relative file path under the approved drive root.")
        let relativePath: String
    }

    func call(arguments: Arguments) async throws -> String {
        do {
            return try await services.dispatcher.addToBundle(relativePath: arguments.relativePath)
        } catch {
            return DriveToolErrorFormatter.message(for: error, tool: name)
        }
    }
}

enum DriveToolFactory {
    static func makeTools(services: DriveToolServices) -> [any Tool] {
        [
            ListFoldersTool(services: services),
            SearchFilenamesTool(services: services),
            SearchTextTool(services: services),
            ReadFileExcerptTool(services: services),
            DriveStatsTool(services: services),
            LargestFilesTool(services: services),
            RecentFilesTool(services: services),
            FolderSummaryTool(services: services),
            AddToBundleTool(services: services)
        ]
    }
}
