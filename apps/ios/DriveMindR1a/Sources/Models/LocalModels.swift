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
    /// Size of the whole file on the drive, so a reader knows how much is missing.
    var originalBytes: Int64?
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

enum IndexPhase: String, Sendable, Equatable {
    case idle
    case metadata
    case text
}

struct DriveVolumeInfo: Sendable, Equatable {
    let volumeName: String
    let totalCapacityBytes: Int64?
    let availableCapacityBytes: Int64?
}

struct TopLevelFolderInfo: Identifiable, Hashable, Sendable, Equatable {
    var id: String { name }
    let name: String
    /// Immediate (non-recursive) child count.
    let itemCount: Int
    let isIncluded: Bool
}

struct DriveOverview: Sendable, Equatable {
    var volume: DriveVolumeInfo
    var folders: [TopLevelFolderInfo]
}

struct IndexProgress: Sendable, Equatable {
    var scanned: Int = 0
    var indexed: Int = 0
    var skipped: Int = 0
    var errors: Int = 0
    var textIndexed: Int = 0
    var textTotal: Int = 0
    var phase: IndexPhase = .idle
    var currentPath: String?
    var isRunning: Bool = false
    var isPaused: Bool = false
    var isCancelled: Bool = false
    /// True once Phase 1 has committed metadata — Chat tools can use the index.
    var chatReady: Bool = false
    var message: String = "Idle"
    /// Visible diagnostic when a scan/read error occurs — indexing must never fail silently.
    var lastError: String?

    init(
        scanned: Int = 0,
        indexed: Int = 0,
        skipped: Int = 0,
        errors: Int = 0,
        textIndexed: Int = 0,
        textTotal: Int = 0,
        phase: IndexPhase = .idle,
        currentPath: String? = nil,
        isRunning: Bool = false,
        isPaused: Bool = false,
        isCancelled: Bool = false,
        chatReady: Bool = false,
        message: String = "Idle",
        lastError: String? = nil
    ) {
        self.scanned = scanned
        self.indexed = indexed
        self.skipped = skipped
        self.errors = errors
        self.textIndexed = textIndexed
        self.textTotal = textTotal
        self.phase = phase
        self.currentPath = currentPath
        self.isRunning = isRunning
        self.isPaused = isPaused
        self.isCancelled = isCancelled
        self.chatReady = chatReady
        self.message = message
        self.lastError = lastError
    }

    var liveSummary: String {
        let current = currentPath.map { " · \($0)" } ?? ""
        switch phase {
        case .metadata:
            return "Phase 1: Metadata · \(indexed) files\(current)"
        case .text:
            let ready = chatReady ? " · Chat is ready!" : ""
            return "Phase 2: Text search \(textIndexed) / \(textTotal)\(ready)\(current)"
        case .idle:
            return message.isEmpty
                ? "Scanned \(scanned) · Indexed \(indexed) · Skipped \(skipped)\(current)"
                : message
        }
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
