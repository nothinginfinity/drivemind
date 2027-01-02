import Foundation
import FoundationModels

enum LocalToolLimitError: LocalizedError {
    case exhausted

    var errorDescription: String? { "The on-device model used all its room for tool results." }
}

/// Meters tool output for one question, so tools can't overflow the model's window.
actor LocalToolKit {
    let services: DriveToolServices
    private var remaining: Int
    private let perCall: Int
    private var refusals = 0
    private var bundleCalls = 0
    private(set) var paths: [String] = []

    private static let callOverhead = 50
    private static let minimumUseful = 60

    init(services: DriveToolServices, allowance: Int) {
        self.services = services
        remaining = allowance
        perCall = max(Self.minimumUseful, allowance / 2)
    }

    func run(_ work: @Sendable (_ maxTokens: Int) async throws -> LocalEvidence) async throws -> String {
        let allowance = min(perCall, remaining - Self.callOverhead)
        guard allowance >= Self.minimumUseful else {
            refusals += 1
            if refusals > 2 { throw LocalToolLimitError.exhausted }
            return "No room for more results. Answer with what you have."
        }
        // Reserve before suspending: the model may call tools in parallel.
        remaining -= allowance + Self.callOverhead
        let text: String
        do {
            let evidence = try await work(allowance)
            paths.append(contentsOf: evidence.paths)
            text = TextChunker.clipLines(evidence.text, maxTokens: allowance)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            text = TextChunker.clip(
                DriveToolErrorFormatter.message(for: error, tool: "lookup"),
                maxTokens: allowance
            )
        }
        remaining += max(0, allowance - TokenEstimator.estimate(text))
        return text
    }

    func addToBundle(_ path: String) async throws -> String {
        bundleCalls += 1
        if bundleCalls > 8 { throw LocalToolLimitError.exhausted }
        let receipt = try await services.dispatcher.addToBundle(relativePath: path)
        if receipt.hasPrefix("Queued ") { paths.append(path) }
        let text = TextChunker.clip(receipt, maxTokens: 80)
        remaining -= TokenEstimator.estimate(text) + Self.callOverhead
        return text
    }
}

struct LocalSearchTextTool: Tool {
    let name = "search_text"
    let description = "Search inside files for words."
    let kit: LocalToolKit

    @Generable
    struct Arguments {
        let words: String
        @Guide(description: "File type such as md, or empty for any")
        let fileType: String
    }

    func call(arguments: Arguments) async throws -> String {
        let lookup = LocalLookup(services: kit.services)
        return try await kit.run { maxTokens in
            try await lookup.search(
                keywords: QuestionParser.keywords(in: arguments.words),
                fileTypes: FileTypeFilter.parse(arguments.fileType),
                maxTokens: maxTokens
            )
        }
    }
}

struct LocalReadPassageTool: Tool {
    let name = "read_passage"
    let description = "Read the part of one file about a topic."
    let kit: LocalToolKit

    @Generable
    struct Arguments {
        let path: String
        let topic: String
    }

    func call(arguments: Arguments) async throws -> String {
        let lookup = LocalLookup(services: kit.services)
        return try await kit.run { maxTokens in
            guard let path = try await lookup.resolveFile(arguments.path) else {
                return LocalEvidence(text: "File not found: \(arguments.path)")
            }
            return try await lookup.file(
                path: path,
                keywords: QuestionParser.keywords(in: arguments.topic),
                maxTokens: maxTokens
            )
        }
    }
}

struct LocalSearchFilenamesTool: Tool {
    let name = "search_filenames"
    let description = "Find files by name."
    let kit: LocalToolKit

    @Generable
    struct Arguments {
        let name: String
    }

    func call(arguments: Arguments) async throws -> String {
        let services = kit.services
        return try await kit.run { _ in
            LocalEvidence(listing: try await services.dispatcher.searchFilenames(query: arguments.name, limit: 10))
        }
    }
}

struct LocalFolderSummaryTool: Tool {
    let name = "folder_summary"
    let description = "Summarize what one folder holds."
    let kit: LocalToolKit

    @Generable
    struct Arguments {
        let path: String
    }

    func call(arguments: Arguments) async throws -> String {
        let services = kit.services
        return try await kit.run { _ in
            LocalEvidence(listing: try await services.dispatcher.folderSummary(relativePath: arguments.path))
        }
    }
}

struct LocalAddToBundleTool: Tool {
    let name = "add_to_bundle"
    let description = "Add one file to the user's bundle."
    let kit: LocalToolKit

    @Generable
    struct Arguments {
        let path: String
    }

    func call(arguments: Arguments) async throws -> String {
        try await kit.addToBundle(arguments.path)
    }
}

enum LocalToolSet {
    /// Apple advises at most 3–5 tools per request, so offer only those the question can use.
    static func tools(for plan: SearchPlan, kit: LocalToolKit) -> [any Tool] {
        var tools: [any Tool]
        switch plan.intent {
        case .overview, .folder, .clutter, .largest:
            tools = [
                LocalFolderSummaryTool(kit: kit),
                LocalSearchFilenamesTool(kit: kit),
                LocalReadPassageTool(kit: kit)
            ]
        case .search, .file, .summarizeFile, .recent:
            tools = [
                LocalSearchTextTool(kit: kit),
                LocalSearchFilenamesTool(kit: kit),
                LocalReadPassageTool(kit: kit)
            ]
        }
        if plan.wantsBundle { tools.append(LocalAddToBundleTool(kit: kit)) }
        return tools
    }

    static func count(for plan: SearchPlan) -> Int { plan.wantsBundle ? 4 : 3 }
}
