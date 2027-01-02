import Foundation

/// Text handed to the model, with the files it came from.
struct LocalEvidence: Equatable, Sendable {
    var text: String
    var paths: [String] = []

    init(text: String, paths: [String] = []) {
        self.text = text
        self.paths = paths
    }

    init(listing: String) {
        self.init(text: listing, paths: PathReferenceExtractor.extract(from: listing))
    }
}

/// Drive lookups the app runs itself, each sized to a token allowance.
struct LocalLookup: Sendable {
    let services: DriveToolServices

    func search(
        keywords: [String],
        fileTypes: Set<String>,
        maxTokens: Int
    ) async throws -> LocalEvidence {
        guard !keywords.isEmpty else {
            return LocalEvidence(text: "No search words were given.")
        }
        let query = keywords.joined(separator: " ")
        var hits = try await services.indexer.searchText(query: query, limit: 6, fileTypes: fileTypes)
        if hits.count < 3, keywords.count > 1 {
            // Not enough files hold every word, so accept files that hold some of them.
            let known = Set(hits.map(\.relativePath))
            let looser = try await services.indexer.searchText(
                query: query,
                limit: 6,
                fileTypes: fileTypes,
                matchAny: true
            )
            hits += looser.filter { !known.contains($0.relativePath) }
            hits = Array(hits.prefix(6))
        }

        let nameRoom = hits.isEmpty ? maxTokens : maxTokens / 6
        let names = try await filenameMatches(
            keywords: keywords,
            fileTypes: fileTypes,
            excluding: Set(hits.map(\.relativePath)),
            maxTokens: nameRoom
        )
        var blocks: [String] = []
        var paths: [String] = []
        var left = maxTokens - TokenEstimator.estimate(names.text) - 2
        // Tied to the allowance even with few hits, so an overflow retry really sends less text.
        let perFile = min(450, max(80, min(maxTokens / 4, left / max(1, min(hits.count, 5)))))
        for hit in hits {
            let header = "file: \(hit.relativePath)\n"
            let room = min(perFile, left) - TokenEstimator.estimate(header) - 1
            guard room >= 30 else { break }
            let body = try await services.indexer.indexedText(relativePath: hit.relativePath) ?? hit.snippet ?? ""
            let passage = PassageExtractor.passages(
                in: body,
                terms: keywords,
                maxBytes: room * TokenEstimator.bytesPerToken,
                limit: 1
            ).first ?? ""
            let block = header + passage
            blocks.append(block)
            paths.append(hit.relativePath)
            left -= TokenEstimator.estimate(block) + 1
        }
        if !names.text.isEmpty { blocks.append(names.text) }
        guard !blocks.isEmpty else {
            let scope = fileTypes.isEmpty ? "" : " in .\(fileTypes.sorted().joined(separator: ", .")) files"
            return LocalEvidence(text: "Nothing in the index matched \"\(query)\"\(scope).")
        }
        return LocalEvidence(text: blocks.joined(separator: "\n\n"), paths: paths + names.paths)
    }

    /// The whole file when it fits, otherwise the parts that mention the search words.
    func file(path: String, keywords: [String], maxTokens: Int) async throws -> LocalEvidence {
        let body = try await fullText(path: path)
        let header = "file: \(path)\n"
        let room = max(30, maxTokens - TokenEstimator.estimate(header) - 20)
        if TokenEstimator.estimate(body) <= room {
            return LocalEvidence(text: header + body, paths: [path])
        }
        let perPassage = min(room, 400)
        let passages = PassageExtractor.passages(
            in: body,
            terms: keywords,
            maxBytes: perPassage * TokenEstimator.bytesPerToken - 8,
            limit: max(1, room / perPassage)
        )
        return LocalEvidence(
            text: header + "(selected parts of a longer file)\n" + passages.joined(separator: "\n…\n"),
            paths: [path]
        )
    }

    /// Indexed text covers up to 256 KB and works while the drive is unplugged.
    func fullText(path: String) async throws -> String {
        if let indexed = try await services.indexer.indexedText(relativePath: path), !indexed.isEmpty {
            return indexed
        }
        return try await services.io.readExcerpt(relativePath: path).text
    }

    func resolveFile(_ raw: String) async throws -> String? {
        let aliases = (try? await services.indexer.rootAliases()) ?? []
        let path = DriveToolPath.normalize(raw, rootAliases: aliases)
        guard !path.isEmpty else { return nil }
        if try await services.indexer.containsIndexedPath(path) { return path }
        let name = (path as NSString).lastPathComponent
        let hits = try await services.indexer.searchFilenames(query: name, limit: 20)
            .filter { PathSafety.indexableExtensions.contains(($0.fileName as NSString).pathExtension.lowercased()) }
        return (hits.first { $0.fileName.caseInsensitiveCompare(name) == .orderedSame } ?? hits.first)?.relativePath
    }

    func folders(target: String?, maxTokens: Int) async throws -> LocalEvidence {
        if let target, !target.isEmpty {
            return LocalEvidence(
                listing: TextChunker.clipLines(
                    try await services.dispatcher.folderSummary(relativePath: target),
                    maxTokens: maxTokens
                )
            )
        }
        let stats = try await services.indexer.driveStats(topFolderLimit: 4, topExtensionLimit: 1)
        let names = stats.topFolders.map(\.folder).filter { $0 != "." }
        guard !names.isEmpty else { return try await overview(maxTokens: maxTokens) }
        var blocks: [String] = []
        for name in names {
            blocks.append(
                TextChunker.clipLines(
                    try await services.dispatcher.folderSummary(relativePath: name),
                    maxTokens: maxTokens / names.count - 1
                )
            )
        }
        return LocalEvidence(listing: blocks.joined(separator: "\n\n"))
    }

    func overview(maxTokens: Int) async throws -> LocalEvidence {
        LocalEvidence(
            listing: TextChunker.clipLines(try await services.dispatcher.driveStats(), maxTokens: maxTokens)
        )
    }

    func largest(maxTokens: Int) async throws -> LocalEvidence {
        let files = try await services.dispatcher.largestFiles(limit: 12)
        return LocalEvidence(listing: TextChunker.clipLines("Largest files:\n" + files, maxTokens: maxTokens))
    }

    func recent(fileTypes: Set<String>, maxTokens: Int) async throws -> LocalEvidence {
        let files = try await services.dispatcher.recentFiles(limit: 12, fileTypes: fileTypes)
        return LocalEvidence(
            listing: TextChunker.clipLines("Most recently modified files:\n" + files, maxTokens: maxTokens)
        )
    }

    func clutter(maxTokens: Int) async throws -> LocalEvidence {
        let big = try await largest(maxTokens: maxTokens / 2)
        let names = try await filenameMatches(
            keywords: ["copy", "backup", "(1)"],
            fileTypes: [],
            excluding: Set(big.paths),
            maxTokens: maxTokens / 2 - 2
        )
        return LocalEvidence(
            text: [big.text, names.text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
            paths: big.paths + names.paths
        )
    }

    private func filenameMatches(
        keywords: [String],
        fileTypes: Set<String>,
        excluding known: Set<String>,
        maxTokens: Int
    ) async throws -> LocalEvidence {
        var seen = known
        var lines = ["Files with matching names:"]
        var paths: [String] = []
        var used = TokenEstimator.estimate(lines[0]) + 1
        for keyword in keywords.prefix(3) {
            let hits = try await services.indexer.searchFilenames(query: keyword, limit: 6, fileTypes: fileTypes)
            for hit in hits where !seen.contains(hit.relativePath) {
                let line = "- \(hit.relativePath) (\(hit.sizeBytes) bytes)"
                let size = TokenEstimator.estimate(line) + 1
                guard used + size <= maxTokens else { break }
                seen.insert(hit.relativePath)
                lines.append(line)
                paths.append(hit.relativePath)
                used += size
            }
        }
        return paths.isEmpty ? LocalEvidence(text: "") : LocalEvidence(text: lines.joined(separator: "\n"), paths: paths)
    }
}
