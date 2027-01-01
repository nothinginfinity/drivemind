import XCTest
@testable import DriveMindR1a

final class DriveToolsTests: XCTestCase {
    func testDriveStatsLargestRecentFolderSummaryAndAddToBundle() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let root = sandbox.appendingPathComponent("ROOT", isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try Data(String(repeating: "A", count: 1200).utf8)
            .write(to: notes.appendingPathComponent("big.md"))
        try Data("tiny recent note".utf8)
            .write(to: notes.appendingPathComponent("tiny.md"))
        try Data("root readme".utf8)
            .write(to: root.appendingPathComponent("README.txt"))

        let io = DriveIOActor()
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "test",
            driveName: "ROOT",
            rootLabel: "ROOT",
            io: io,
            onProgress: { _ in }
        )

        let queue = BundleHandoffQueue()
        let services = DriveToolServices(io: io, indexer: indexer, bundleQueue: queue)
        let dispatcher = services.dispatcher

        let stats = try await dispatcher.driveStats()
        XCTAssertTrue(stats.contains("indexed_files: 3"), stats)
        XCTAssertTrue(stats.contains("notes"), stats)
        XCTAssertTrue(stats.contains("md") || stats.contains("txt"), stats)

        let largest = try await dispatcher.largestFiles(limit: 2)
        XCTAssertTrue(largest.contains("notes/big.md"), largest)

        let recent = try await dispatcher.recentFiles(limit: 5)
        XCTAssertTrue(recent.contains("README.txt") || recent.contains("tiny.md") || recent.contains("big.md"), recent)

        let folder = try await dispatcher.folderSummary(relativePath: "notes")
        XCTAssertTrue(folder.contains("folder: notes"), folder)
        XCTAssertTrue(folder.contains("files: 2"), folder)
        XCTAssertTrue(folder.contains("notes/big.md") || folder.contains("notes/tiny.md"), folder)

        let queued = try await dispatcher.addToBundle(relativePath: "notes/tiny.md")
        XCTAssertTrue(queued.contains("Queued notes/tiny.md"), queued)
        let pending = await queue.drain()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.relativePath, "notes/tiny.md")

        let missing = try await dispatcher.addToBundle(relativePath: "no/such/file.md")
        XCTAssertTrue(missing.lowercased().contains("not found") || missing.lowercased().contains("outside"), missing)
    }

    func testDispatcherJSONArgumentAliases() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-tools-json-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let root = sandbox.appendingPathComponent("ROOT", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello tools".utf8).write(to: root.appendingPathComponent("hello.txt"))

        let io = DriveIOActor()
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "test",
            driveName: "ROOT",
            rootLabel: "ROOT",
            io: io,
            onProgress: { _ in }
        )

        let services = DriveToolServices(
            io: io,
            indexer: indexer,
            bundleQueue: BundleHandoffQueue()
        )
        let output = try await services.dispatcher.invoke(
            name: "search_filenames",
            argumentsJSON: #"{"q":"hello"}"#
        )
        XCTAssertTrue(output.contains("hello.txt"), output)

        let stats = try await services.dispatcher.invoke(
            name: "drive_stats",
            arguments: [:]
        )
        XCTAssertTrue(stats.contains("indexed_files: 1"), stats)
    }
}
