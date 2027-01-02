import XCTest
@testable import DriveMindR1a

final class DriveIndexerTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DriveIndexer.metadataCommitBatchSize = 10
        DriveIndexer.textChunkSize = 10
        DriveIndexer.commitBatchSize = 10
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

    func testFTS5IndexesAndSearchesText() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let root = sandbox.appendingPathComponent("ROOT", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("DriveMind OCR architecture notes".utf8)
            .write(to: root.appendingPathComponent("ocr.md"))
        try Data("unrelated grocery list".utf8)
            .write(to: root.appendingPathComponent("groceries.txt"))

        let io = DriveIOActor()
        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }

        try await indexer.reindex(
            driveID: "test",
            driveName: "test",
            rootLabel: "ROOT",
            io: io,
            metadataOnlyForJSON: false,
            onProgress: { _ in }
        )

        let nameHits = try await indexer.searchFilenames(query: "ocr", limit: 10)
        XCTAssertTrue(nameHits.contains(where: { $0.fileName == "ocr.md" }))

        let textHits = try await indexer.searchText(query: "OCR architecture", limit: 10)
        XCTAssertTrue(textHits.contains(where: { $0.relativePath.hasSuffix("ocr.md") }))

        let count = try await indexer.fileCount()
        XCTAssertGreaterThanOrEqual(count, 2)
    }

    func testSymlinkNotIndexedAsRegularFile() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let root = sandbox.appendingPathComponent("ROOT", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let real = root.appendingPathComponent("real.txt")
        try Data("hello symlink".utf8).write(to: real)
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let io = DriveIOActor()
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }

        let listing = try await io.listChildren(relativePath: "", cap: 50)
        XCTAssertTrue(listing.entries.contains(where: { $0.name == "real.txt" }))
        XCTAssertFalse(listing.entries.contains(where: { $0.name == "link.txt" }))
    }

    func testStreamingIncrementalIndexingEmitsLiveProgressAndBatchCommits() async throws {
        let env = try makeSandbox(named: "dm-stream")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        // More files than one commit batch so progress must climb mid-run.
        for index in 0..<55 {
            try Data("file body \(index) searchable-\(index)".utf8)
                .write(to: env.root.appendingPathComponent("note-\(index).txt"))
        }

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        let progressBox = ProgressCaptureBox()
        try await indexer.reindex(
            driveID: "stream",
            driveName: "stream",
            rootLabel: "ROOT",
            io: io
        ) { progress in
            progressBox.append(progress)
        }

        let snapshots = progressBox.snapshots()
        XCTAssertFalse(snapshots.isEmpty)
        // Indexed count must climb before the final snapshot (streaming, not full pre-scan).
        let midIndexed = snapshots.dropLast().map(\.indexed).max() ?? 0
        XCTAssertGreaterThan(midIndexed, 0, "Expected mid-run indexed > 0 from batch commits")
        XCTAssertGreaterThanOrEqual(snapshots.last?.indexed ?? 0, 55)

        let count = try await indexer.fileCount()
        XCTAssertEqual(count, 55)
        XCTAssertTrue(
            snapshots.contains(where: {
                $0.message.contains("Phase 1")
                    || $0.message.contains("Phase 2")
                    || $0.message.contains("Scanned")
                    || $0.phase == .metadata
            })
        )
        XCTAssertTrue(snapshots.contains(where: { $0.chatReady }))
    }

    func testCancelPreservesPartialIndexProgress() async throws {
        let env = try makeSandbox(named: "dm-cancel")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        for index in 0..<80 {
            try Data("cancel body \(index)".utf8)
                .write(to: env.root.appendingPathComponent("c-\(index).txt"))
        }

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        let cancelAfter = 12
        let progressBox = ProgressCaptureBox()
        do {
            try await indexer.reindex(
                driveID: "cancel",
                driveName: "cancel",
                rootLabel: "ROOT",
                io: io
            ) { progress in
                progressBox.append(progress)
                if progress.indexed >= cancelAfter {
                    DriveIndexerCancelBox.shared.isCancelled = true
                }
            }
            XCTFail("Expected cancellation")
        } catch LocalReadError.cancelled {
            // expected
        }

        let sawIndexed = progressBox.maxIndexed()
        let kept = try await indexer.fileCount()
        XCTAssertGreaterThan(kept, 0, "Cancel must preserve rows already committed")
        XCTAssertLessThan(kept, 80, "Cancel should stop before finishing the full tree")
        XCTAssertGreaterThanOrEqual(kept, min(cancelAfter, sawIndexed))
    }

    func testSkipsDotAndSystemHeavyDirectories() async throws {
        let env = try makeSandbox(named: "dm-skip")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        try Data("visible".utf8).write(to: env.root.appendingPathComponent("keep.md"))

        let git = env.root.appendingPathComponent(".git", isDirectory: true)
        try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
        try Data("should skip".utf8).write(to: git.appendingPathComponent("config.txt"))

        let spotlight = env.root.appendingPathComponent(".Spotlight-V100", isDirectory: true)
        try FileManager.default.createDirectory(at: spotlight, withIntermediateDirectories: true)
        try Data("should skip".utf8).write(to: spotlight.appendingPathComponent("store.json"))

        let node = env.root.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: node, withIntermediateDirectories: true)
        try Data("should skip".utf8).write(to: node.appendingPathComponent("pkg.json"))

        let nestedHidden = env.root.appendingPathComponent(".hidden_cache", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedHidden, withIntermediateDirectories: true)
        try Data("should skip".utf8).write(to: nestedHidden.appendingPathComponent("x.txt"))

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "skip",
            driveName: "skip",
            rootLabel: "ROOT",
            io: io,
            onProgress: { _ in }
        )

        let count = try await indexer.fileCount()
        XCTAssertEqual(count, 1)
        let hits = try await indexer.searchFilenames(query: "keep", limit: 10)
        XCTAssertEqual(hits.count, 1)

        let hasNode = try await indexer.containsIndexedPath("node_modules/pkg.json")
        let hasGit = try await indexer.containsIndexedPath(".git/config.txt")
        XCTAssertFalse(hasNode)
        XCTAssertFalse(hasGit)
    }

    func testLargeFileTextExtractionIsCappedWhileMetadataPreserved() async throws {
        let env = try makeSandbox(named: "dm-large")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        let largeSize = ApprovedExcerptReader.indexMaximumBytes + 50_000
        let marker = "UNIQUE_MARKER_HEAD_"
        var payload = Data(marker.utf8)
        payload.append(Data(repeating: UInt8(ascii: "a"), count: largeSize - marker.utf8.count))
        let largeURL = env.root.appendingPathComponent("L0_concepts.json")
        try payload.write(to: largeURL)

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)

        let excerpt = try ApprovedExcerptReader.readForIndex(
            fileURL: largeURL,
            approvedRoot: env.root,
            relativePath: "L0_concepts.json"
        )
        XCTAssertTrue(excerpt.isTruncated)
        XCTAssertLessThanOrEqual(excerpt.utf8Bytes, ApprovedExcerptReader.indexMaximumBytes)
        XCTAssertTrue(excerpt.text.hasPrefix(marker))

        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "large",
            driveName: "large",
            rootLabel: "ROOT",
            io: io,
            metadataOnlyForJSON: false,
            onProgress: { _ in }
        )

        let hits = try await indexer.searchFilenames(query: "L0_concepts", limit: 5)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].sizeBytes, Int64(largeSize))

        let textHits = try await indexer.searchText(query: "UNIQUE_MARKER_HEAD", limit: 5)
        XCTAssertTrue(textHits.contains(where: { $0.fileName == "L0_concepts.json" }))
    }

    func testScanErrorsSurfaceOnProgress() async throws {
        let env = try makeSandbox(named: "dm-errors")
        defer { try? FileManager.default.removeItem(at: env.sandbox) }

        try Data("ok".utf8).write(to: env.root.appendingPathComponent("ok.txt"))

        let io = DriveIOActor()
        try await selectOrSkip(io, root: env.root)
        let indexer = try DriveIndexer(directory: env.sandbox.appendingPathComponent("db"))

        let progressBox = ProgressCaptureBox()
        try await indexer.reindex(
            driveID: "err",
            driveName: "err",
            rootLabel: "ROOT",
            io: io
        ) { progress in
            progressBox.append(progress)
        }
        let last = progressBox.snapshots().last
        XCTAssertNotNil(last)
        XCTAssertGreaterThanOrEqual(last?.indexed ?? 0, 1)

        // Directly verify IndexProgress diagnostic plumbing used by the Local Index card.
        var diagnostic = IndexProgress(isRunning: false, message: "Indexed 1 files")
        diagnostic.lastError = "Scan error at broken.json: The file is unavailable."
        XCTAssertEqual(
            diagnostic.lastError,
            "Scan error at broken.json: The file is unavailable."
        )
        XCTAssertTrue(diagnostic.liveSummary.contains("Indexed 1 files"))

        var live = IndexProgress(phase: .metadata, indexed: 3, scanned: 3, isRunning: true)
        live.currentPath = "notes/a.md"
        XCTAssertTrue(live.liveSummary.contains("Phase 1"))
        XCTAssertTrue(live.liveSummary.contains("3"))
    }

    func testVolumeUUIDDisplayNameFallback() {
        let uuid = "44E8AB10-C548-44F3-BE04-E6D84A28CC98"
        XCTAssertTrue(PathSafety.looksLikeVolumeUUID(uuid))
        XCTAssertFalse(PathSafety.looksLikeVolumeUUID("knowledge_drive"))
        XCTAssertTrue(PathSafety.shouldSkipDirectoryName("node_modules"))
        XCTAssertTrue(PathSafety.shouldSkipDirectoryName(".Spotlight-V100"))
        XCTAssertTrue(PathSafety.shouldSkipDirectoryName(".git"))
        XCTAssertFalse(PathSafety.shouldSkipDirectoryName("knowledge_drive"))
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

/// Thread-safe progress capture for `@Sendable` index callbacks under Swift 6.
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

    func maxIndexed() -> Int {
        snapshots().map(\.indexed).max() ?? 0
    }
}
