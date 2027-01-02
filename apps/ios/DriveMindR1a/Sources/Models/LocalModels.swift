import Foundation

/// A file or folder entry relative to the user-approved drive root.
struct DriveEntry: Identifiable, Hashable, Sendable {
    var id: String { relativePath }
    let relativePath: String
    let name: String
    let isDirectory: Bool
    let sizeBytes: Int64
    let modifiedAt: Date?
}

struct ApprovedExcerpt: Hashable, Sendable {
    let relativePath: String
    let fileName: String
    let text: String
    let utf8Bytes: Int
    let isTruncated: Bool
}

struct IndexHit: Identifiable, Hashable, Sendable {
    var id: String { relativePath + "|" + (snippet ?? "") }
    let relativePath: String
    let fileName: String
    let snippet: String?
    let sizeBytes: Int64
    let modifiedAt: Date?
    let score: Double?
}

struct IndexedFileRecord: Identifiable, Hashable, Sendable {
    var id: String { relativePath }
    let relativePath: String
    let fileName: String
    let fileExtension: String
    let sizeBytes: Int64
    let modifiedAt: Date?
    let indexedStatus: String
}

struct IndexProgress: Sendable, Equatable {
    var scanned: Int = 0
    var indexed: Int = 0
    var skipped: Int = 0
    var errors: Int = 0
    var currentPath: String?
    var isRunning: Bool = false
    var isCancelled: Bool = false
    var message: String = "Idle"
    /// Visible diagnostic when a scan/read error occurs — indexing must never fail silently.
    var lastError: String?

    var liveSummary: String {
        let current = currentPath.map { " · Current: \($0)" } ?? ""
        return "Scanned \(scanned) · Indexed \(indexed) · Skipped \(skipped)\(current)"
    }
}

enum LocalReadError: LocalizedError, Sendable {
    case outsideRoot
    case unsupportedType
    case invalidFile
    case inaccessible
    case unreadableText
    case emptyFile
    case notConnected
    case cancelled

    var errorDescription: String? {
        switch self {
        case .outsideRoot:
            return "File is outside the approved folder."
        case .unsupportedType:
            return "Only .txt, .md, .json, .csv, .log and extractable .pdf files are supported."
        case .invalidFile:
            return "Directories, links and non-regular files are not readable."
        case .inaccessible:
            return "The file is unavailable. Reconnect the drive and try again."
        case .unreadableText:
            return "The excerpt is not valid UTF-8 text."
        case .emptyFile:
            return "The file is empty."
        case .notConnected:
            return "No drive folder is connected."
        case .cancelled:
            return "Operation cancelled."
        }
    }
}

enum DriveConnectionState: Equatable, Sendable {
    case disconnected
    case bookmarkSavedDriveMissing
    case connecting
    case connected
}
