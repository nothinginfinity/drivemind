import Foundation

/// Conservative token estimate for budgeting before the model's own counter is available.
/// Apple documents 3–4 characters per token for Latin text and about 1 per character for
/// CJK text (3 UTF-8 bytes), so bytes / 3 is a safe ceiling for both.
enum TokenEstimator {
    static let bytesPerToken = 3

    static func estimate(_ text: String) -> Int {
        (text.utf8.count + bytesPerToken - 1) / bytesPerToken
    }
}

enum TextChunker {
    /// Splits text into pieces of at most `maxBytes` UTF-8 bytes, preferring line then word breaks.
    static func chunks(_ text: String, maxBytes: Int) -> [String] {
        let cap = max(32, maxBytes)
        var result: [String] = []
        var current = ""
        var currentBytes = 0
        for line in text.split(whereSeparator: \.isNewline) {
            for piece in pieces(of: line, cap: cap) {
                let pieceBytes = piece.utf8.count
                if currentBytes > 0, currentBytes + 1 + pieceBytes > cap {
                    result.append(current)
                    current = ""
                    currentBytes = 0
                }
                if currentBytes > 0 {
                    current += "\n"
                    currentBytes += 1
                }
                current += piece
                currentBytes += pieceBytes
            }
        }
        if currentBytes > 0 { result.append(current) }
        return result
    }

    /// Cuts text to a token allowance on a character boundary.
    static func clip(_ text: String, maxTokens: Int) -> String {
        let maxBytes = max(0, maxTokens) * TokenEstimator.bytesPerToken
        guard text.utf8.count > maxBytes else { return text }
        let marker = "…"
        let room = maxBytes - marker.utf8.count
        guard room > 0 else { return "" }
        var used = 0
        var end = text.startIndex
        while end < text.endIndex {
            let size = text[end].utf8.count
            if used + size > room { break }
            used += size
            end = text.index(after: end)
        }
        return String(text[..<end]) + marker
    }

    /// Keeps whole lines, so a path in a listing is never cut in half.
    static func clipLines(_ text: String, maxTokens: Int) -> String {
        guard TokenEstimator.estimate(text) > maxTokens else { return text }
        let marker = "(more results not shown)"
        let maxBytes = maxTokens * TokenEstimator.bytesPerToken - marker.utf8.count
        var kept: [Substring] = []
        var used = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let size = line.utf8.count + 1
            if used + size > maxBytes { break }
            kept.append(line)
            used += size
        }
        guard !kept.isEmpty else { return clip(text, maxTokens: maxTokens) }
        return kept.joined(separator: "\n") + "\n" + marker
    }

    private static func pieces(of line: Substring, cap: Int) -> [String] {
        if line.utf8.count <= cap { return [String(line)] }
        var result: [String] = []
        var current = ""
        var currentBytes = 0
        func flush() {
            if !current.isEmpty { result.append(current) }
            current = ""
            currentBytes = 0
        }
        for word in line.split(separator: " ") {
            let wordBytes = word.utf8.count
            if currentBytes > 0, currentBytes + 1 + wordBytes > cap { flush() }
            if wordBytes > cap {
                for character in word {
                    let size = character.utf8.count
                    if currentBytes + size > cap { flush() }
                    current.append(character)
                    currentBytes += size
                }
                continue
            }
            if currentBytes > 0 {
                current += " "
                currentBytes += 1
            }
            current += word
            currentBytes += wordBytes
        }
        flush()
        return result
    }
}

/// Picks the parts of a file that mention the search words.
enum PassageExtractor {
    static func passages(in body: String, terms: [String], maxBytes: Int, limit: Int) -> [String] {
        let chunks = TextChunker.chunks(body, maxBytes: maxBytes)
        guard let first = chunks.first else { return [] }
        let needles = terms.map(stem).filter { !$0.isEmpty }
        let scored = chunks.enumerated().compactMap { index, chunk -> (index: Int, score: Int)? in
            let haystack = chunk.lowercased()
            let matches = needles.filter { haystack.contains($0) }.count
            return matches > 0 ? (index, matches) : nil
        }
        guard !scored.isEmpty else { return [first] }
        return scored
            .sorted { $0.score == $1.score ? $0.index < $1.index : $0.score > $1.score }
            .prefix(max(1, limit))
            .sorted { $0.index < $1.index }
            .map { chunks[$0.index] }
    }

    /// The index stems words ("budgets" finds "budget"), so match on a shortened form here too.
    private static func stem(_ term: String) -> String {
        let word = term.lowercased()
        return word.count > 5 ? String(word.dropLast(2)) : word
    }
}

/// How one question's token window is divided. Everything scales with the phone's real limit.
struct LocalContextBudget: Equatable, Sendable {
    let response: Int
    let recap: Int
    let question: Int
    let evidence: Int
    let tools: Int

    static let instructionTokens = 220
    static let tokensPerToolDefinition = 130

    init(contextSize: Int, questionTokens: Int, toolCount: Int, scale: Double) {
        let window = max(1_024, contextSize)
        response = min(max(window / 6, 400), 1_200)
        let safety = window / 10
        let fixed = Self.instructionTokens + toolCount * Self.tokensPerToolDefinition
        let usable = max(300, window - response - safety - fixed)
        question = min(questionTokens, usable / 2)
        let rest = Double(usable - question) * scale
        recap = Int(rest * 0.12)
        tools = toolCount == 0 ? 0 : Int(rest * 0.33)
        evidence = max(80, Int(rest) - recap - tools)
    }
}

/// Short memory carried into the next question in place of the full transcript.
struct ConversationRecap: Equatable, Sendable {
    struct Turn: Equatable, Sendable {
        let question: String
        let answer: String
        let paths: [String]
    }

    private(set) var turns: [Turn] = []
    static let maximumTurns = 3

    mutating func record(question: String, answer: String, paths: [String]) {
        turns.append(
            Turn(
                question: TextChunker.clip(question, maxTokens: 60),
                answer: TextChunker.clip(answer, maxTokens: 130),
                paths: Array(paths.prefix(5))
            )
        )
        turns = Array(turns.suffix(Self.maximumTurns))
    }

    /// Newest turns win when there isn't room for all of them.
    func text(maxTokens: Int) -> String {
        var blocks: [String] = []
        var used = 0
        for turn in turns.reversed() {
            var block = "User: \(turn.question)\nYou: \(turn.answer)"
            if !turn.paths.isEmpty { block += "\nFiles: \(turn.paths.joined(separator: "; "))" }
            let size = TokenEstimator.estimate(block) + 1
            if used + size > maxTokens { break }
            blocks.append(block)
            used += size
        }
        return blocks.reversed().joined(separator: "\n")
    }
}
