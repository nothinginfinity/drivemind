import AppIntents
import Foundation

/// Shared accessors for App Intents — reopen the saved bookmark on demand.
enum IntentDriveAccess {
    static func connectedIO() async throws -> DriveIOActor {
        let io = DriveIOActor()
        if await io.hasActiveRoot {
            return io
        }
        _ = try await io.reconnectSavedBookmark()
        return io
    }

    static func indexer() throws -> DriveIndexer {
        try DriveIndexer()
    }
}

struct SearchDriveIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Drive"
    static let description = IntentDescription(
        "Search the local DriveMind FTS5/metadata index and return matching relative paths and snippets."
    )

    @Parameter(title: "Query")
    var query: String

    @Parameter(title: "Mode", default: .text)
    var mode: DriveSearchMode

    static var parameterSummary: some ParameterSummary {
        Summary("Search drive for \(\.$query) using \(\.$mode)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let indexer = try IntentDriveAccess.indexer()
        let hits: [IndexHit]
        switch mode {
        case .text:
            hits = try await indexer.searchText(query: query, limit: 25)
        case .filename:
            hits = try await indexer.searchFilenames(query: query, limit: 25)
        }
        if hits.isEmpty {
            return .result(value: "No matches for \(query)")
        }
        let body = hits.map { hit in
            if let snippet = hit.snippet, !snippet.isEmpty {
                return "\(hit.relativePath)\n\(snippet)"
            }
            return hit.relativePath
        }.joined(separator: "\n\n")
        return .result(value: body)
    }
}

enum DriveSearchMode: String, AppEnum {
    case text
    case filename

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Search Mode")
    static let caseDisplayRepresentations: [DriveSearchMode: DisplayRepresentation] = [
        .text: "Full text (FTS5)",
        .filename: "Filenames / paths"
    ]
}

struct ReadFileExcerptIntent: AppIntent {
    static let title: LocalizedStringResource = "Read File Excerpt"
    static let description = IntentDescription(
        "Read a bounded UTF-8 excerpt from a relative path on the connected DriveMind folder."
    )

    @Parameter(title: "Relative Path")
    var relativePath: String

    static var parameterSummary: some ParameterSummary {
        Summary("Read excerpt of \(\.$relativePath)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let io = try await IntentDriveAccess.connectedIO()
        let excerpt = try await io.readExcerpt(relativePath: relativePath)
        var value = "\(excerpt.relativePath) (\(excerpt.utf8Bytes) bytes"
        if excerpt.isTruncated { value += ", truncated" }
        value += ")\n\n" + excerpt.text
        return .result(value: value)
    }
}

struct BuildDistilledBundleIntent: AppIntent {
    static let title: LocalizedStringResource = "Build Distilled Bundle"
    static let description = IntentDescription(
        "Assemble selected relative paths into a distilled JSON bundle for Slop Talk v2 POST /api/import/bundle or cloud LLM Shortcuts."
    )

    @Parameter(title: "Relative Paths")
    var relativePaths: [String]

    static var parameterSummary: some ParameterSummary {
        Summary("Build distilled bundle from \(\.$relativePaths)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let io = try await IntentDriveAccess.connectedIO()
        var items: [DistilledBundleItem] = []
        var total = 0
        for path in relativePaths {
            let excerpt = try await io.readExcerpt(relativePath: path)
            total += excerpt.utf8Bytes
            if total > DistilledBundleDocument.maximumTotalUTF8Bytes {
                break
            }
            items.append(
                DistilledBundleItem(
                    relativePath: excerpt.relativePath,
                    fileName: excerpt.fileName,
                    excerpt: excerpt.text,
                    utf8Bytes: excerpt.utf8Bytes,
                    isTruncated: excerpt.isTruncated,
                    originalBytes: excerpt.originalBytes
                )
            )
        }
        let document = DistilledBundleDocument(items: items)
        let json = try document.jsonData()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("drivemind-distilled-bundle.json")
        try json.write(to: url, options: .atomic)
        let markdown = document.markdown()
        let mdURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("drivemind-distilled-bundle.md")
        try Data(markdown.utf8).write(to: mdURL, options: .atomic)
        return .result(
            value: """
            Wrote \(items.count) excerpt(s) (\(total) bytes).
            JSON: \(url.path)
            Markdown: \(mdURL.path)
            Ready for Slop Talk v2 POST /api/import/bundle.
            """
        )
    }
}

struct DriveMindShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SearchDriveIntent(),
            phrases: [
                "Search drive in \(.applicationName)",
                "Search my drive with \(.applicationName)"
            ],
            shortTitle: "Search Drive",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: ReadFileExcerptIntent(),
            phrases: [
                "Read drive excerpt in \(.applicationName)",
                "Read a file excerpt with \(.applicationName)"
            ],
            shortTitle: "Read Excerpt",
            systemImageName: "doc.text"
        )
        AppShortcut(
            intent: BuildDistilledBundleIntent(),
            phrases: [
                "Build distilled bundle in \(.applicationName)",
                "Make a drive bundle with \(.applicationName)"
            ],
            shortTitle: "Build Bundle",
            systemImageName: "shippingbox"
        )
    }
}
