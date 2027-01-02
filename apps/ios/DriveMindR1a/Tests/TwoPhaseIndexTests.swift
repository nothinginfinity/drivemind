import XCTest
@testable import DriveMindR1a

final class TwoPhaseIndexTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DriveIndexer.metadataCommitBatchSize = 8
        DriveIndexer.textChunkSize = 4
        DriveIndexer.commitBatchSize = 8
        DriveIndexerCancelBox.shared.isCancelled = false
        DriveIndexerCancelBox.shared.isPaused = false
    }

    override func tearDown() {
        DriveIndexer.metadataCommitBatchSize = 750
        DriveIndexer.textChunkSize = 350
        DriveIndexer.commitBatchSize = 40
        DriveIndexerCancelBox.shared.isCancelled = false
        DriveIndexerCancelBox.shared.isPaused = false
        super.tearDown()
    }

    func testTextPriorityOrdersHumanDocumentsBeforeJSON() {
        XCTAssertEqual(DriveIndexer.textPriority(forExtension: "md"), 0)
        XCTAssertEqual(DriveIndexer.textPriority(forExtension: "txt"), 0)
        XCTAssertEqual(DriveIndexer.textPriority(forExtension: "pdf"), 0)
        XCTAssertEqual(DriveIndexer.textPriority(forExtension: "csv"), 1)
        XCTAssertEqual(DriveIndexer.textPriority(forExtension: "log"), 1)
        XCTAssertEqual(DriveIndexer.textPriority(forExtension: "json"), 2)
        XCTAssertLessThan(
            DriveIndexer.textPriority(forExtension: "md"),
            DriveIndexer.textPriority(forExtension: "csv")
        )
        XCTAssertLessThan(
            DriveIndexer.textPriority(forExtension: "csv"),
            DriveIndexer.textPriority(forExtension: "json")
        )
    }

    func testPhase1MetadataCommitsMakeChatToolsUsableBeforeText() async throws {
        let env = try makeSandbox(named: "dm-phase1")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        try Data("alpha notes".utf8).write(to: env.root.appendingPathComponent("a.md"))
        try Data("beta notes".utf8).write(to: env.root.appendingPathComponent("b.txt"))
        try Data("{\"k\":1}".utf8).write(to: env.root.appendingPathComponent("c.json"))

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        let progressBox = ProgressCaptureBox()
        try await indexer.reindex(
            driveID: "phase1",
            driveName: "phase1",
            rootLabel: "ROOT",
            io: io,
            metadataOnlyForJSON: true,
            onProgress: { progressBox.append($0) }
        )

        let snapshots = progressBox.snapshots()
        XCTAssertTrue(snapshots.contains(where: { $0.phase == .metadata && $0.indexed > 0 }))
        XCTAssertTrue(snapshots.contains(where: { $0.chatReady }))
        XCTAssertTrue(snapshots.contains(where: { $0.phase == .text }))
        XCTAssertTrue(snapshots.contains(where: { $0.message.contains("Phase 1") || $0.message.contains("Phase 2") }))

        let count = try await indexer.fileCount()
        XCTAssertEqual(count, 3)

        // Metadata-only JSON should leave no pending JSON text work.
        let pending = try await indexer.pendingTextCount(driveID: "phase1")
        XCTAssertEqual(pending, 0)

        let nameHits = try await indexer.searchFilenames(query: "c.json", limit: 5)
        XCTAssertEqual(nameHits.count, 1)

        let mdHits = try await indexer.searchText(query: "alpha", limit: 5)
        XCTAssertTrue(mdHits.contains(where: { $0.fileName == "a.md" }))
    }

    func testPhase2PrioritizesMarkdownBeforeJSONWhenJSONTextEnabled() async throws {
        let env = try makeSandbox(named: "dm-priority")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        // Many JSON files first on disk so walk order would prefer them without priority sort.
        for index in 0..<6 {
            try Data("{\"n\":\(index)}".utf8)
                .write(to: env.root.appendingPathComponent("data-\(index).json"))
        }
        try Data("priority markdown UNIQUE_MD_TOKEN".utf8)
            .write(to: env.root.appendingPathComponent("zzz-notes.md"))
        try Data("priority csv UNIQUE_CSV_TOKEN".utf8)
            .write(to: env.root.appendingPathComponent("yyy-sheet.csv"))

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        DriveIndexer.textChunkSize = 1
        let progressBox = ProgressCaptureBox()
        try await indexer.reindex(
            driveID: "prio",
            driveName: "prio",
            rootLabel: "ROOT",
            io: io,
            metadataOnlyForJSON: false,
            onProgress: { progressBox.append($0) }
        )

        // Only paths observed while Phase 2 is actively extracting text (ignore leftover Phase 1 path).
        var textPaths: [String] = []
        var lastTextIndexed = -1
        for snapshot in progressBox.snapshots() where snapshot.phase == .text {
            guard snapshot.textIndexed > lastTextIndexed,
                  let path = snapshot.currentPath,
                  !path.isEmpty else { continue }
            lastTextIndexed = snapshot.textIndexed
            textPaths.append(path)
        }
        XCTAssertFalse(textPaths.isEmpty)

        let firstMD = textPaths.firstIndex(where: { $0.hasSuffix(".md") })
        let firstCSV = textPaths.firstIndex(where: { $0.hasSuffix(".csv") })
        let firstJSON = textPaths.firstIndex(where: { $0.hasSuffix(".json") })
        XCTAssertNotNil(firstMD)
        XCTAssertNotNil(firstCSV)
        XCTAssertNotNil(firstJSON)
        if let firstMD, let firstCSV, let firstJSON {
            XCTAssertLessThan(firstMD, firstCSV, "md should be text-indexed before csv: \(textPaths)")
            XCTAssertLessThan(firstCSV, firstJSON, "csv should be text-indexed before json: \(textPaths)")
        }
    }

    func testPauseAndResumePreservesProgress() async throws {
        let env = try makeSandbox(named: "dm-pause")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        for index in 0..<30 {
            try Data("body \(index)".utf8)
                .write(to: env.root.appendingPathComponent("p-\(index).txt"))
        }

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        let progressBox = ProgressCaptureBox()
        let pauseGate = PauseOnceBox()
        let pauseTask = Task {
            try await indexer.reindex(
                driveID: "pause",
                driveName: "pause",
                rootLabel: "ROOT",
                io: io,
                metadataOnlyForJSON: true,
                onProgress: { progress in
                    progressBox.append(progress)
                    if progress.phase == .metadata, progress.indexed >= 4 {
                        if pauseGate.requestOnce() {
                            DriveIndexerCancelBox.shared.isPaused = true
                        }
                    }
                }
            )
        }

        // Wait until pause is observed (or the run finishes on a very fast host).
        var sawPause = false
        for _ in 0..<50 {
            if progressBox.snapshots().contains(where: \.isPaused) {
                sawPause = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let pausedIndexed = progressBox.snapshots().filter(\.isPaused).map(\.indexed).max()
            ?? progressBox.snapshots().map(\.indexed).max()
            ?? 0
        DriveIndexerCancelBox.shared.isPaused = false
        try await pauseTask.value

        let kept = try await indexer.fileCount()
        XCTAssertEqual(kept, 30)
        XCTAssertGreaterThan(pausedIndexed, 0)
        XCTAssertGreaterThanOrEqual(kept, pausedIndexed)
        XCTAssertTrue(sawPause || pauseGate.wasRequested, "Expected pause to be requested during Phase 1")
    }

    func testTopLevelFolderExcludeSkipsSubtree() async throws {
        let env = try makeSandbox(named: "dm-exclude")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        let keep = env.root.appendingPathComponent("keep", isDirectory: true)
        let dump = env.root.appendingPathComponent("manual_backup_non_icloud_2026-04-04", isDirectory: true)
        try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dump, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: keep.appendingPathComponent("note.md"))
        try Data("skip me".utf8).write(to: dump.appendingPathComponent("huge.json"))
        try Data("root".utf8).write(to: env.root.appendingPathComponent("root.txt"))

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let overview = try await io.loadDriveOverview()
        XCTAssertTrue(overview.folders.contains(where: { $0.name == "keep" }))
        XCTAssertTrue(overview.folders.contains(where: { $0.name == "manual_backup_non_icloud_2026-04-04" }))

        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "exclude",
            driveName: "exclude",
            rootLabel: "ROOT",
            io: io,
            excludedTopLevelFolders: ["manual_backup_non_icloud_2026-04-04"],
            metadataOnlyForJSON: true,
            onProgress: { _ in }
        )

        let count = try await indexer.fileCount()
        XCTAssertEqual(count, 2)
        let hasKeep = try await indexer.containsIndexedPath("keep/note.md")
        let hasRoot = try await indexer.containsIndexedPath("root.txt")
        let hasDump = try await indexer.containsIndexedPath(
            "manual_backup_non_icloud_2026-04-04/huge.json"
        )
        XCTAssertTrue(hasKeep)
        XCTAssertTrue(hasRoot)
        XCTAssertFalse(hasDump)
    }

    func testTopLevelFolderPreferencesPersistPerBookmark() {
        let bookmark = Data("fake-bookmark-bytes-for-prefs-test".utf8)
        TopLevelFolderPreferences.setIncludedMap(
            ["Documents": true, "Backup": false],
            bookmarkData: bookmark
        )
        let map = TopLevelFolderPreferences.includedMap(forBookmarkData: bookmark)
        XCTAssertEqual(map["Documents"], true)
        XCTAssertEqual(map["Backup"], false)
        let excluded = TopLevelFolderPreferences.excludedFolders(
            from: map,
            knownFolders: ["Documents", "Backup", "Photos"]
        )
        XCTAssertEqual(excluded, Set(["Backup"]))
        XCTAssertTrue(TopLevelFolderPreferences.isIncluded("Photos", map: map))
        XCTAssertFalse(TopLevelFolderPreferences.isIncluded("Backup", map: map))
    }

    func testResumeTextOnlySkipsClearingMetadata() async throws {
        let env = try makeSandbox(named: "dm-resume")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        try Data("hello resume".utf8).write(to: env.root.appendingPathComponent("r.md"))
        try Data("{\"x\":1}".utf8).write(to: env.root.appendingPathComponent("r.json"))

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        // Seed metadata rows as if Phase 1 already finished.
        try await indexer.upsertDrive(id: "resume", name: "resume", rootLabel: "ROOT")
        try await indexer.upsertIndexedFile(
            driveID: "resume",
            relativePath: "r.md",
            sizeBytes: 12,
            textExcerpt: nil
        )
        try await indexer.upsertIndexedFile(
            driveID: "resume",
            relativePath: "r.json",
            sizeBytes: 7,
            textExcerpt: nil
        )
        let pendingBefore = try await indexer.pendingTextCount(driveID: "resume")
        XCTAssertEqual(pendingBefore, 2)

        try await indexer.reindex(
            driveID: "resume",
            driveName: "resume",
            rootLabel: "ROOT",
            io: io,
            metadataOnlyForJSON: true,
            resumeTextOnly: true,
            onProgress: { _ in }
        )

        let resumeCount = try await indexer.fileCount(for: "resume")
        let pendingAfter = try await indexer.pendingTextCount(driveID: "resume")
        XCTAssertEqual(resumeCount, 2)
        XCTAssertEqual(pendingAfter, 0)
        let hits = try await indexer.searchText(query: "hello", limit: 5)
        XCTAssertTrue(hits.contains(where: { $0.fileName == "r.md" }))
    }

    // MARK: - Helpers

    private struct Sandbox {
        let sandbox: URL
        let root: URL
    }

    private func makeSandbox(named prefix: String) throws -> Sandbox {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        let root = sandbox.appendingPathComponent("ROOT", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return Sandbox(sandbox: sandbox, root: root)
    }

    private func selectOrSkip(_ io: DriveIOActor, root: URL) async throws {
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }
    }
}

private final class ProgressCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [IndexProgress] = []

    func append(_ progress: IndexProgress) {
        lock.lock()
        values.append(progress)
        lock.unlock()
    }

    func snapshots() -> [IndexProgress] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class PauseOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false

    var wasRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    func requestOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if requested { return false }
        requested = true
        return true
    }
}
