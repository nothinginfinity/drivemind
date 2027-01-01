import Foundation
import Combine

struct DistilledBundleItem: Identifiable, Hashable, Codable, Sendable {
    var id: String { relativePath + "#" + String(utf8Bytes) }
    let relativePath: String
    let fileName: String
    let excerpt: String
    let utf8Bytes: Int
    let isTruncated: Bool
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
            lines.append("Bytes: \(item.utf8Bytes)\(item.isTruncated ? " (truncated)" : "")")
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
        items.append(
            DistilledBundleItem(
                relativePath: excerpt.relativePath,
                fileName: excerpt.fileName,
                excerpt: excerpt.text,
                utf8Bytes: excerpt.utf8Bytes,
                isTruncated: excerpt.isTruncated
            )
        )
        statusText = "\(items.count) excerpt(s) • \(totalBytes) bytes"
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        statusText = items.isEmpty
            ? "No distilled excerpts yet"
            : "\(items.count) excerpt(s) • \(totalBytes) bytes"
    }

    func clear() {
        items = []
        statusText = "No distilled excerpts yet"
    }

    func setStatus(_ text: String) {
        statusText = text
    }

    func makeDocument() -> DistilledBundleDocument {
        DistilledBundleDocument(items: items)
    }
}
