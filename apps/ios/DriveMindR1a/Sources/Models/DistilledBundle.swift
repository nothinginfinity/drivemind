import Foundation
import Combine

struct DistilledBundleItem: Identifiable, Hashable, Codable, Sendable {
    var id: String { relativePath + "#" + String(utf8Bytes) }
    let relativePath: String
    let fileName: String
    let excerpt: String
    let utf8Bytes: Int
    let isTruncated: Bool
    /// Size of the whole file, when known.
    var originalBytes: Int64?
    /// One or two sentences on the whole file, not only the excerpt.
    var summary: String?

    /// For example "15873 of 48210 bytes (truncated)".
    var sizeLabel: String {
        guard isTruncated else { return "\(utf8Bytes) bytes" }
        guard let originalBytes else { return "\(utf8Bytes) bytes (truncated)" }
        return "\(utf8Bytes) of \(originalBytes) bytes (truncated)"
    }
}

struct DistilledBundleDocument: Codable, Sendable {
    let format: String
    let createdAt: String
    let source: String
    let note: String
    let items: [DistilledBundleItem]

    static let formatID = "drivemind.distilled.v1"

    init(items: [DistilledBundleItem]) {
        self.format = Self.formatID
        self.createdAt = ISO8601DateFormatter().string(from: Date())
        self.source = "DriveMind"
        self.note = "Locally distilled excerpts only. Ready for Slop Talk v2 POST /api/import/bundle or other cloud LLM import actions. The external drive itself was never uploaded."
        self.items = items
    }

    func jsonData(pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func markdown() -> String {
        var lines: [String] = [
            "# DriveMind Distilled Bundle",
            "",
            "_Local excerpts only. Hand off to Slop Talk v2 (`POST /api/import/bundle`), Perplexity, ChatGPT, or Grok via Shortcuts. The drive itself stays on device._",
            "",
            "Created: \(createdAt)",
            ""
        ]
        for (index, item) in items.enumerated() {
            lines.append("## \(index + 1). \(item.relativePath)")
            lines.append("")
            if let summary = item.summary {
                lines.append("Summary: \(summary)")
                lines.append("")
            }
            lines.append("Size: \(item.sizeLabel)")
            lines.append("")
            lines.append("```")
            lines.append(item.excerpt)
            lines.append("```")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Soft size budget for distilled handoff payloads.
    static let maximumTotalUTF8Bytes = 96_000
}

@MainActor
final class DistilledBundleStore: ObservableObject {
    @Published private(set) var items: [DistilledBundleItem] = []
    @Published private(set) var statusText = "No distilled excerpts yet"
    /// Items whose summary is still being written.
    @Published private(set) var summarizing: Set<String> = []

    /// Writes the summary line. Returns nil when no summary can be made.
    var summarizer: (@Sendable (_ relativePath: String, _ originalBytes: Int64?) async -> String?)?
    private var summaryQueue: Task<Void, Never>?

    var totalBytes: Int {
        items.reduce(0) { $0 + $1.utf8Bytes }
    }

    func add(_ excerpt: ApprovedExcerpt) {
        if items.contains(where: { $0.relativePath == excerpt.relativePath && $0.excerpt == excerpt.text }) {
            statusText = "Already in bundle"
            return
        }
        let nextTotal = totalBytes + excerpt.utf8Bytes
        guard nextTotal <= DistilledBundleDocument.maximumTotalUTF8Bytes else {
            statusText = "Bundle budget exceeded (\(DistilledBundleDocument.maximumTotalUTF8Bytes) UTF-8 bytes max)."
            return
        }
        let item = DistilledBundleItem(
            relativePath: excerpt.relativePath,
            fileName: excerpt.fileName,
            excerpt: excerpt.text,
            utf8Bytes: excerpt.utf8Bytes,
            isTruncated: excerpt.isTruncated,
            originalBytes: excerpt.originalBytes
        )
        items.append(item)
        statusText = "\(items.count) excerpt(s) • \(totalBytes) bytes"
        queueSummary(for: item)
    }

    /// Waits for summaries in progress, so an export includes them.
    func finishSummaries() async {
        while !summarizing.isEmpty, let summaryQueue {
            await summaryQueue.value
        }
    }

    /// One file at a time: the phone runs a single on-device model.
    private func queueSummary(for item: DistilledBundleItem) {
        guard let summarizer else { return }
        summarizing.insert(item.id)
        let previous = summaryQueue
        summaryQueue = Task {
            await previous?.value
            guard summarizing.contains(item.id) else { return }
            let summary = await summarizer(item.relativePath, item.originalBytes)
            summarizing.remove(item.id)
            if let index = items.firstIndex(where: { $0.id == item.id }) {
                items[index].summary = summary
            }
        }
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        summarizing.remove(id)
        statusText = items.isEmpty
            ? "No distilled excerpts yet"
            : "\(items.count) excerpt(s) • \(totalBytes) bytes"
    }

    func clear() {
        items = []
        summarizing = []
        statusText = "No distilled excerpts yet"
    }

    func setStatus(_ text: String) {
        statusText = text
    }

    func makeDocument() -> DistilledBundleDocument {
        DistilledBundleDocument(items: items)
    }
}
