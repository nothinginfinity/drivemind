import Foundation

/// Shared relative-path normalization for chat tools.
/// Accepts root aliases such as the volume display name (`SSD1TB`) and common root tokens.
enum DriveToolPath {
    /// Normalizes folder/file tool inputs to a root-relative path.
    /// - `""`, `"/"`, `"."`, `"./"` → `""`
    /// - leading/trailing slashes stripped
    /// - root volume / folder display aliases (`SSD1TB`, `ROOT`) map to `""`
    /// - `SSD1TB/notes` → `notes` when `SSD1TB` is a known root alias
    static func normalize(_ relativePath: String, rootAliases: [String] = []) -> String {
        var value = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasPrefix("/") {
            value = String(value.dropFirst())
        }
        while value.hasSuffix("/") {
            value = String(value.dropLast())
        }
        if value.isEmpty || value == "." || value == "./" {
            return ""
        }
        while value.hasPrefix("./") {
            value = String(value.dropFirst(2))
        }

        var parts = value
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }

        let aliases = Set(
            rootAliases
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { $0.lowercased() }
        )
        if let first = parts.first, aliases.contains(first.lowercased()) {
            parts.removeFirst()
        }
        return parts.joined(separator: "/")
    }

    static func displayPath(_ normalized: String) -> String {
        normalized.isEmpty ? "." : normalized
    }
}

enum DriveToolErrorFormatter {
    static func message(for error: Error, tool: String) -> String {
        if let local = error as? LocalReadError {
            switch local {
            case .notConnected:
                return "No drive folder is connected. Connect a folder on the Drive tab, or rely on the local index for browse/search tools."
            case .inaccessible:
                return "The file or folder is unavailable. Reconnect the drive and try again. Indexed browse/search tools still work offline."
            case .outsideRoot:
                return "Path is outside the approved drive folder."
            case .unsupportedType:
                return "Only .txt, .md, .json, .csv, .log excerpts are supported for read_file_excerpt."
            case .invalidFile:
                return "That path is not a readable regular file."
            case .unreadableText:
                return "The file is not valid UTF-8 text."
            case .emptyFile:
                return "The file is empty."
            case .cancelled:
                return "Operation cancelled."
            }
        }
        let text = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return "\(tool) failed."
        }
        return "\(tool) failed: \(text)"
    }
}
