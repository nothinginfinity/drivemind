import XCTest
import FoundationModels
@testable import DriveMindR1a

final class LocalChatTests: XCTestCase {
    // MARK: - Search fixes

    func testTextSearchAcceptsHyphensAndOperatorWords() async throws {
        let indexer = try await makeIndexer([
            "notes/a.md": "The drive-mind plan covers taxes AND budgets.",
            "notes/b.md": "Nothing relevant."
        ])
        let hyphen = try await indexer.searchText(query: "drive-mind")
        XCTAssertEqual(hyphen.map(\.relativePath), ["notes/a.md"])
        let operators = try await indexer.searchText(query: "taxes AND budgets")
        XCTAssertEqual(operators.map(\.relativePath), ["notes/a.md"])
        let punctuation = try await indexer.searchText(query: "-- \"!")
        XCTAssertTrue(punctuation.isEmpty)
    }

    func testSearchesFilterByFileType() async throws {
        let indexer = try await makeIndexer([
            "plan.md": "budget plan",
            "plan.txt": "budget plan",
            "plan.json": "budget plan"
        ])
        let markdown = try await indexer.searchText(query: "budget", fileTypes: ["md"])
        XCTAssertEqual(markdown.map(\.relativePath), ["plan.md"])
        let two = try await indexer.searchText(query: "budget", fileTypes: ["md", "txt"])
        XCTAssertEqual(Set(two.map(\.relativePath)), ["plan.md", "plan.txt"])
        let names = try await indexer.searchFilenames(query: "plan", fileTypes: ["json"])
        XCTAssertEqual(names.map(\.relativePath), ["plan.json"])
        let recent = try await indexer.recentFiles(fileTypes: ["txt"])
        XCTAssertEqual(recent.map(\.relativePath), ["plan.txt"])
    }

    // MARK: - Question rules

    func testParserReadsFileTypesKeywordsAndBundle() {
        let plan = QuestionParser.plan(
            for: "Search my .md files for solar panels and add the top 3 files to my bundle."
        )
        XCTAssertEqual(plan.intent, .search)
        XCTAssertEqual(plan.fileTypes, ["md"])
        XCTAssertEqual(plan.keywords, ["solar", "panels"])
        XCTAssertNil(plan.target)
        XCTAssertTrue(plan.wantsBundle)
    }

    func testParserFindsNamedFiles() {
        XCTAssertEqual(QuestionParser.fileMention(in: "What does notes/plan.md say?"), "notes/plan.md")
        XCTAssertEqual(QuestionParser.fileMention(in: "Read \"Tax plan 2026.md\" please"), "Tax plan 2026.md")
        XCTAssertNil(QuestionParser.fileMention(in: "Look in *.md and .txt files"))
        XCTAssertEqual(QuestionParser.plan(for: "Summarize notes/plan.md").intent, .summarizeFile)
        XCTAssertEqual(QuestionParser.fileTypes(in: "What does plan.md say?"), [])
        XCTAssertEqual(FileTypeFilter.parse("*.md, .txt"), ["md", "txt"])
    }

    // MARK: - Text budgeting

    func testChunksStayWithinLimitAndKeepEveryWord() {
        let words = (0..<900).map { "word\($0)é" }
        let text = words.joined(separator: " ") + "\r\n" + String(repeating: "x", count: 500)
        let chunks = TextChunker.chunks(text, maxBytes: 200)
        XCTAssertTrue(chunks.allSatisfy { $0.utf8.count <= 200 })
        let joined = chunks.joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(Array(joined.prefix(900)), words)
        XCTAssertEqual(joined.dropFirst(900).joined(), String(repeating: "x", count: 500))
        XCTAssertLessThanOrEqual(TokenEstimator.estimate(TextChunker.clip(text, maxTokens: 50)), 50)
    }

    func testBudgetFitsSmallAndLargeWindows() {
        for window in [4_096, 8_192] {
            for scale in LocalChatEngine.scales {
                let budget = LocalContextBudget(
                    contextSize: window, questionTokens: 5_000, toolCount: 4, scale: scale
                )
                let fixed = LocalContextBudget.instructionTokens + 4 * LocalContextBudget.tokensPerToolDefinition
                let total = budget.response + budget.recap + budget.question + budget.evidence + budget.tools + fixed
                XCTAssertLessThan(total, window)
            }
        }
    }

    func testRecapKeepsNewestTurnsWithinAllowance() {
        var recap = ConversationRecap()
        for index in 1...6 {
            recap.record(
                question: "question \(index)",
                answer: String(repeating: "long answer ", count: 200),
                paths: ["f\(index).md"]
            )
        }
        XCTAssertEqual(recap.turns.count, ConversationRecap.maximumTurns)
        let text = recap.text(maxTokens: 200)
        XCTAssertTrue(text.contains("question 6"))
        XCTAssertFalse(text.contains("question 5"))
        XCTAssertLessThanOrEqual(TokenEstimator.estimate(text), 200)
    }

    func testToolKitStopsAtItsAllowance() async throws {
        let kit = LocalToolKit(services: try await makeServices([:]), allowance: 600)
        var total = 0
        var stopped = false
        for _ in 0..<12 {
            do {
                let output = try await kit.run { _ in
                    LocalEvidence(text: String(repeating: "- some/file.md\n", count: 500))
                }
                total += TokenEstimator.estimate(output)
            } catch {
                XCTAssertTrue(LocalChatEngine.isOverflow(error))
                stopped = true
                break
            }
        }
        XCTAssertTrue(stopped)
        XCTAssertLessThanOrEqual(total, 600)
    }

    // MARK: - Chat flow

    func testAnswerUsesShortPassagesAndFitsWindow() async throws {
        let filler = String(repeating: "Unrelated sentence about the weather.\n", count: 2_000)
        var files: [String: String] = [:]
        for index in 0..<8 {
            files["notes/file\(index).md"] = filler + "The solar panels cost \(index)00 dollars.\n" + filler
        }
        let client = FakeModel(contextSize: 4_096, plan: SearchPlan(intent: .search, keywords: ["solar", "panels"]))
        let engine = LocalChatEngine(client: client, services: try await makeServices(files))

        let answer = try await engine.answer(question: "What do solar panels cost?", recap: ConversationRecap())

        let calls = await client.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls[0].prompt.contains("solar panels cost"))
        XCTAssertLessThan(
            TokenEstimator.estimate(calls[0].instructions + calls[0].prompt) + calls[0].maximumResponseTokens,
            4_096
        )
        XCTAssertLessThanOrEqual(calls[0].toolCount, 5)
        XCTAssertFalse(answer.paths.isEmpty)
    }

    func testOverflowRetriesWithLessText() async throws {
        let body = String(repeating: "solar panels and more words here\n", count: 3_000)
        let client = FakeModel(
            contextSize: 8_192,
            plan: SearchPlan(intent: .search, keywords: ["solar"]),
            overflows: 2
        )
        let engine = LocalChatEngine(client: client, services: try await makeServices(["a.md": body, "b.md": body]))
        _ = try await engine.answer(question: "solar?", recap: ConversationRecap())
        let calls = await client.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertGreaterThan(calls[0].prompt.count, calls[1].prompt.count)
        XCTAssertGreaterThan(calls[1].prompt.count, calls[2].prompt.count)
        XCTAssertEqual(calls[2].toolCount, 0)
    }

    func testRepeatedOverflowEndsWithPlainMessage() async throws {
        let client = FakeModel(
            contextSize: 4_096, plan: SearchPlan(intent: .overview), overflows: 99
        )
        let engine = LocalChatEngine(client: client, services: try await makeServices(["a.md": "text"]))
        do {
            _ = try await engine.answer(question: "Map this drive", recap: ConversationRecap())
            XCTFail("Expected an error")
        } catch {
            XCTAssertTrue(error is LocalChatError)
        }
    }

    func testPlanFailureFallsBackToRules() async throws {
        let client = FakeModel(contextSize: 4_096, plan: nil)
        let engine = LocalChatEngine(
            client: client,
            services: try await makeServices(["a.md": "solar notes", "b.txt": "solar notes"])
        )
        let answer = try await engine.answer(question: "Find solar in my .md files", recap: ConversationRecap())
        XCTAssertEqual(answer.paths, ["a.md"])
    }

    func testLongFileIsSummarizedInPartsAndSaysWhatItSkipped() async throws {
        let body = (0..<3_000).map { "Line \($0) of the long meeting notes." }.joined(separator: "\n")
        let client = FakeModel(contextSize: 4_096, plan: SearchPlan(intent: .summarizeFile, target: "long.md"))
        let engine = LocalChatEngine(client: client, services: try await makeServices(["docs/long.md": body]))
        let answer = try await engine.answer(question: "Summarize long.md", recap: ConversationRecap())
        let calls = await client.calls
        XCTAssertEqual(calls.count, LocalChatEngine.maximumFileParts + 1)
        XCTAssertTrue(calls.allSatisfy { TokenEstimator.estimate($0.prompt) < 3_400 })
        XCTAssertTrue(answer.text.contains("I read the first 10 of"), answer.text)
        XCTAssertEqual(answer.paths, ["docs/long.md"])
    }

    func testUnknownFileFallsBackToSearch() async throws {
        let client = FakeModel(contextSize: 4_096, plan: SearchPlan(intent: .file, target: "garden.md"))
        let engine = LocalChatEngine(client: client, services: try await makeServices(["a.md": "garden layout"]))
        let answer = try await engine.answer(question: "What does garden.md say?", recap: ConversationRecap())
        XCTAssertEqual(answer.paths, ["a.md"])
    }

    // MARK: - Distilled bundle

    func testSummaryReadsWholeFileAndKeepsTwoSentences() async throws {
        let body = (0..<1_500).map { "Line \($0) of the long meeting notes." }.joined(separator: "\n") + "\nFINAL DECISION"
        let client = FakeModel(contextSize: 4_096, plan: nil, answer: "It is notes.\nIt has a plan. Extra words.")
        let summarizer = FileSummarizer(client: client, services: try await makeServices(["long.md": body]))
        let line = try await summarizer.summary(path: "long.md", originalBytes: Int64(body.utf8.count))
        XCTAssertEqual(line, "It is notes. It has a plan.")
        let calls = await client.calls
        XCTAssertGreaterThan(calls.count, 2)
        XCTAssertTrue(calls[calls.count - 2].prompt.contains("FINAL DECISION"))
        XCTAssertTrue(calls.allSatisfy { TokenEstimator.estimate($0.prompt) < 3_400 })
    }

    func testSummarySaysWhenItReadOnlyPartOfTheFile() async throws {
        let body = (0..<8_000).map { "Line \($0) of the long meeting notes." }.joined(separator: "\n")
        let client = FakeModel(contextSize: 4_096, plan: nil)
        let summarizer = FileSummarizer(client: client, services: try await makeServices(["long.md": body]))
        let line = try await summarizer.summary(path: "long.md", originalBytes: 900_000)
        XCTAssertTrue(line.contains("first 256 KB of 900000 bytes"), line)
        XCTAssertTrue(line.contains("24 sections"), line)
        let calls = await client.calls
        XCTAssertEqual(calls.count, FileSummarizer.maximumParts + 1)
    }

    @MainActor
    func testBundleWaitsForSummariesAndExportsThem() async throws {
        let store = DistilledBundleStore()
        store.summarizer = { path, _ in
            try? await Task.sleep(for: .milliseconds(20))
            return path == "b.md" ? nil : "About \(path)."
        }
        for name in ["a.md", "b.md", "c.md"] {
            store.add(
                ApprovedExcerpt(
                    relativePath: name, fileName: name, text: "text", utf8Bytes: 4,
                    isTruncated: true, originalBytes: 9_000
                )
            )
        }
        store.remove(id: store.items[2].id)
        await store.finishSummaries()
        XCTAssertTrue(store.summarizing.isEmpty)
        XCTAssertEqual(store.items.map(\.summary), ["About a.md.", nil])
        let document = store.makeDocument()
        let json = String(decoding: try document.jsonData(), as: UTF8.self)
        XCTAssertTrue(json.contains("\"originalBytes\" : 9000"), json)
        XCTAssertTrue(json.contains("\"summary\" : \"About a.md.\""), json)
        XCTAssertTrue(document.markdown().contains("Size: 4 of 9000 bytes (truncated)"))
    }

    // MARK: - Helpers

    private func makeIndexer(_ files: [String: String]) async throws -> DriveIndexer {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-local-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let indexer = try DriveIndexer(directory: directory)
        try await indexer.upsertDrive(id: "primary", name: "SSD", rootLabel: "SSD")
        for (path, text) in files {
            try await indexer.upsertIndexedFile(
                driveID: "primary",
                relativePath: path,
                sizeBytes: Int64(text.utf8.count),
                textExcerpt: text
            )
        }
        return indexer
    }

    private func makeServices(_ files: [String: String]) async throws -> DriveToolServices {
        DriveToolServices(
            io: DriveIOActor(),
            indexer: try await makeIndexer(files),
            bundleQueue: BundleHandoffQueue()
        )
    }
}

private actor FakeModel: LocalModelClient {
    struct Call: Sendable {
        let instructions: String
        let prompt: String
        let toolCount: Int
        let maximumResponseTokens: Int
    }

    struct ContextSizeExceeded: Error {}
    struct PlanFailed: Error {}

    nonisolated let contextSize: Int
    private let searchPlan: SearchPlan?
    private var overflows: Int
    private let answer: String
    private(set) var calls: [Call] = []

    init(contextSize: Int, plan: SearchPlan?, overflows: Int = 0, answer: String = "An answer.") {
        self.answer = answer
        self.contextSize = contextSize
        searchPlan = plan
        self.overflows = overflows
    }

    func plan(question: String, recap: String) async throws -> SearchPlan {
        guard let searchPlan else { throw PlanFailed() }
        return searchPlan
    }

    func respond(
        instructions: String,
        prompt: String,
        tools: [any Tool],
        maximumResponseTokens: Int
    ) async throws -> String {
        calls.append(
            Call(
                instructions: instructions,
                prompt: prompt,
                toolCount: tools.count,
                maximumResponseTokens: maximumResponseTokens
            )
        )
        if overflows > 0 {
            overflows -= 1
            throw ContextSizeExceeded()
        }
        return answer
    }

    func tokenCount(_ text: String, tools: [any Tool]) async -> Int? { nil }
}
