import Foundation

/// What the app should look up before the model answers.
struct SearchPlan: Equatable, Sendable {
    enum Intent: String, CaseIterable, Sendable {
        case search
        case file
        case summarizeFile
        case folder
        case overview
        case largest
        case recent
        case clutter
    }

    var intent: Intent
    var keywords: [String] = []
    var fileTypes: Set<String> = []
    /// A file or folder named in the question.
    var target: String?
    var wantsBundle = false
}

enum FileTypeFilter {
    /// Accepts `.md`, `*.md`, `md`, `markdown`, or a comma-separated list.
    static func parse(_ raw: String) -> Set<String> {
        Set(
            raw.lowercased()
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
                .compactMap { word in
                    switch word {
                    case "markdown": return "md"
                    case "text": return "txt"
                    case "any", "all", "none", "files", "file": return nil
                    default: return word
                    }
                }
        )
    }
}

/// Rules that need no model. They supply the file type and bundle flags, and stand in
/// when the model can't produce a plan.
enum QuestionParser {
    private static let extensions = "txt|md|json|csv|log|pdf"

    static func plan(for question: String) -> SearchPlan {
        let types = fileTypes(in: question)
        var plan = SearchPlan(
            intent: .search,
            keywords: keywords(in: question, excluding: types),
            fileTypes: types,
            target: fileMention(in: question),
            wantsBundle: matches(question, #"\b(bundle|hand-?off|slop (talk|chat))\b"#)
        )
        let asksForSummary = matches(question, #"\b(summar\w+|overview|tl;?dr|key points|main points)\b"#)
        if plan.target != nil {
            plan.intent = asksForSummary ? .summarizeFile : .file
        } else if matches(question, #"\b(duplicates?|clutter|clean ?up)\b"#) {
            plan.intent = .clutter
        } else if matches(question, #"\b(largest|biggest) files?\b"#) {
            plan.intent = .largest
        } else if matches(question, #"\b(recent|newest|latest|last modified)( \w+)? files?\b"#) {
            plan.intent = .recent
        } else if matches(question, #"\b(map|overview of|what'?s on|summarize) (this|my|the) drive\b"#) {
            plan.intent = .overview
        }
        return plan
    }

    /// Combines the model's reading with facts the question states outright.
    static func merge(model: SearchPlan, question: String) -> SearchPlan {
        let rules = plan(for: question)
        var merged = model
        merged.fileTypes = rules.fileTypes
        merged.wantsBundle = rules.wantsBundle
        merged.keywords = clean(model.keywords, excluding: rules.fileTypes)
        if merged.keywords.isEmpty { merged.keywords = rules.keywords }
        let target = model.target?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        merged.target = target.isEmpty ? nil : target
        if let named = rules.target {
            merged.target = named
            merged.intent = model.intent == .summarizeFile ? .summarizeFile : rules.intent
        }
        return merged
    }

    static func fileTypes(in question: String) -> Set<String> {
        var found: Set<String> = []
        for ext in extensions.split(separator: "|").map(String.init)
        where matches(question, #"(?<![^\s("'`])\*?\."# + ext + #"\b"#)
            || matches(question, #"\b"# + ext + #" (files?|docs?|documents?|notes?)\b"#) {
            found.insert(ext)
        }
        if matches(question, #"\bmarkdown (files?|docs?|documents?|notes?)\b"#) { found.insert("md") }
        if matches(question, #"\btext files?\b"#) { found.insert("txt") }
        if matches(question, #"\bpdfs\b"#) { found.insert("pdf") }
        if matches(question, #"\bcsvs\b"#) { found.insert("csv") }
        return found
    }

    /// A named file such as `notes/plan.md` or "Tax plan.md". A bare `.md` is a type, not a file.
    static func fileMention(in question: String) -> String? {
        let suffix = #"\.("# + extensions + #")\b"#
        let quoted = #"(?<=["“`])[^"”`\n]*[^"”`\n*\s]"# + suffix + #"(?=["”`])"#
        let bare = #"[^\s"“”`'(),*]*[^\s"“”`'(),*/.]"# + suffix
        for pattern in [quoted, bare] {
            if let range = question.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                return String(question[range])
            }
        }
        return nil
    }

    static func keywords(in question: String, excluding types: Set<String> = []) -> [String] {
        let words = question
            .split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }
            .map(String.init)
        return clean(words, excluding: types)
    }

    private static func clean(_ words: [String], excluding types: Set<String>) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in words {
            let word = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            let key = word.lowercased()
            let longEnough = word.count >= 3 || (word.count >= 2 && !word.allSatisfy(\.isASCII))
                || (word.count == 2 && word.allSatisfy { $0.isUppercase || $0.isNumber })
            guard longEnough, !stopWords.contains(key), !types.contains(key),
                  seen.insert(key).inserted else { continue }
            result.append(word)
        }
        return Array(result.prefix(6))
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static let stopWords: Set<String> = [
        "the", "and", "for", "from", "with", "that", "this", "these", "those", "what", "which",
        "where", "when", "who", "why", "how", "are", "was", "were", "has", "have", "had", "does",
        "did", "can", "could", "would", "should", "will", "you", "your", "mine", "about", "into",
        "any", "all", "some", "every", "each", "there", "their", "them", "then", "than", "its",
        "not", "but", "out", "get", "give", "got", "let", "please", "want", "need", "like",
        "search", "find", "show", "tell", "look", "list", "read", "open", "summarize", "summary",
        "add", "put", "top", "best", "most", "more", "file", "files", "folder", "folders", "drive",
        "document", "documents", "docs", "markdown", "text", "bundle", "handoff", "slop", "talk",
        "one", "two", "three", "related", "relevant", "mention", "mentions", "mentioning", "say", "says"
    ]
}
