import Foundation

/// Ends a capped excerpt at a natural break instead of mid-sentence.
enum ExcerptCutter {
    /// Cuts at the last heading or paragraph break. Uses the last line break when that would
    /// drop more than half the text, and leaves text with no usable break alone.
    static func cleanCut(_ text: String) -> String {
        var paragraphCut: String.Index?
        var lineCut: String.Index?
        var contentEnd: String.Index?
        var lastLineIsHeading = false
        var start = text.startIndex
        while true {
            let newline = text[start...].firstIndex(where: \.isNewline)
            let line = text[start..<(newline ?? text.endIndex)]
            let heading = isHeading(line)
            let blank = line.allSatisfy(\.isWhitespace)
            // A heading with nothing under it is left out, so it never ends the excerpt.
            if heading || blank, let contentEnd, !lastLineIsHeading {
                paragraphCut = contentEnd
            }
            guard let newline else { break }
            if !blank {
                contentEnd = newline
                lastLineIsHeading = heading
                lineCut = newline
            }
            start = text.index(after: newline)
        }
        let half = text.utf8.count / 2
        for cut in [paragraphCut, lineCut].compactMap({ $0 }) where text[..<cut].utf8.count >= half {
            return String(text[..<cut])
        }
        return text
    }

    private static func isHeading(_ line: Substring) -> Bool {
        let hashes = line.prefix { $0 == "#" }.count
        return (1...6).contains(hashes) && line.dropFirst(hashes).first == " "
    }
}
