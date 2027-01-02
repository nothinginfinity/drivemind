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

    func testListFoldersPrefersSQLiteIndexWhenDriveUnplugged() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-tools-offline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.upsertDrive(id: "primary", name: "SSD1TB", rootLabel: "SSD1TB")
        try await indexer.upsertIndexedFile(
            driveID: "primary",
            relativePath: "Projects/readme.md",
            sizeBytes: 42,
            textExcerpt: "hello projects"
        )
        try await indexer.upsertIndexedFile(
            driveID: "primary",
            relativePath: "Notes/todo.txt",
            sizeBytes: 12,
            textExcerpt: "buy milk"
        )
        try await indexer.upsertIndexedFile(
            driveID: "primary",
            relativePath: "root.txt",
            sizeBytes: 4,
            textExcerpt: "root"
        )

        // No live root — simulates an unplugged / asleep SSD after a successful index.
        let io = DriveIOActor()
        let dispatcher = DriveToolServices(
            io: io,
            indexer: indexer,
            bundleQueue: BundleHandoffQueue()
        ).dispatcher

        let listing = try await dispatcher.listFolders(relativePath: "")
        XCTAssertTrue(listing.contains("[dir] Projects"), listing)
        XCTAssertTrue(listing.contains("[dir] Notes"), listing)
        XCTAssertTrue(listing.contains("[file] root.txt"), listing)

        let nested = try await dispatcher.listFolders(relativePath: "Projects")
        XCTAssertTrue(nested.contains("[file] Projects/readme.md"), nested)

        let count = try await indexer.fileCount()
        XCTAssertEqual(count, 3)
    }

    func testRootPathNormalizationAliases() async throws {
        let aliases = ["SSD1TB", "ROOT"]
        XCTAssertEqual(DriveToolPath.normalize("", rootAliases: aliases), "")
        XCTAssertEqual(DriveToolPath.normalize("/", rootAliases: aliases), "")
        XCTAssertEqual(DriveToolPath.normalize(".", rootAliases: aliases), "")
        XCTAssertEqual(DriveToolPath.normalize("./", rootAliases: aliases), "")
        XCTAssertEqual(DriveToolPath.normalize("SSD1TB", rootAliases: aliases), "")
        XCTAssertEqual(DriveToolPath.normalize("/SSD1TB/", rootAliases: aliases), "")
        XCTAssertEqual(DriveToolPath.normalize("SSD1TB/Notes", rootAliases: aliases), "Notes")
        XCTAssertEqual(DriveToolPath.normalize("./Notes/", rootAliases: aliases), "Notes")

        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-tools-norm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.upsertDrive(id: "primary", name: "SSD1TB", rootLabel: "SSD1TB")
        try await indexer.upsertIndexedFile(driveID: "primary", relativePath: "Notes/a.txt", sizeBytes: 1)
        try await indexer.upsertIndexedFile(driveID: "primary", relativePath: "Photos/b.txt", sizeBytes: 1)

        let dispatcher = DriveToolServices(
            io: DriveIOActor(),
            indexer: indexer,
            bundleQueue: BundleHandoffQueue()
        ).dispatcher

        for rootToken in ["", "/", ".", "./", "SSD1TB", "/SSD1TB/", "SSD1TB/"] {
            let listing = try await dispatcher.listFolders(relativePath: rootToken)
            XCTAssertTrue(listing.contains("path: ."), "token \(rootToken): \(listing)")
            XCTAssertTrue(listing.contains("[dir] Notes"), "token \(rootToken): \(listing)")
            XCTAssertTrue(listing.contains("[dir] Photos"), "token \(rootToken): \(listing)")
        }

        let viaAlias = try await dispatcher.listFolders(relativePath: "SSD1TB/Notes")
        XCTAssertTrue(viaAlias.contains("path: Notes"), viaAlias)
        XCTAssertTrue(viaAlias.contains("[file] Notes/a.txt"), viaAlias)
    }

    func testMissingFolderAndUnavailableExcerptReturnNonThrowingStrings() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-tools-errors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.upsertDrive(id: "primary", name: "SSD1TB", rootLabel: "SSD1TB")
        try await indexer.upsertIndexedFile(driveID: "primary", relativePath: "Alpha/one.md", sizeBytes: 8)
        try await indexer.upsertIndexedFile(driveID: "primary", relativePath: "Beta/two.md", sizeBytes: 8)

        let io = DriveIOActor()
        let services = DriveToolServices(
            io: io,
            indexer: indexer,
            bundleQueue: BundleHandoffQueue()
        )
        let dispatcher = services.dispatcher

        let missing = try await dispatcher.listFolders(relativePath: "DoesNotExist")
        XCTAssertTrue(missing.contains("Folder 'DoesNotExist' not found"), missing)
        XCTAssertTrue(missing.contains("Top-level folders:"), missing)
        XCTAssertTrue(missing.contains("Alpha"), missing)
        XCTAssertTrue(missing.contains("Beta"), missing)

        // No connected root → excerpt must return a clean string (never throw to the chat turn).
        let excerpt = try await dispatcher.readFileExcerpt(relativePath: "Alpha/one.md")
        XCTAssertFalse(excerpt.isEmpty)
        XCTAssertTrue(
            excerpt.lowercased().contains("unavailable")
                || excerpt.lowercased().contains("reconnect")
                || excerpt.lowercased().contains("no drive"),
            excerpt
        )

        // Cloud / shared invoke path must also swallow tool failures into plain text.
        let invokedMissing = try await dispatcher.invoke(
            name: "list_folders",
            arguments: ["relativePath": "MissingFolder"]
        )
        XCTAssertTrue(invokedMissing.contains("not found"), invokedMissing)

        let invokedRead = try await dispatcher.invoke(
            name: "read_file_excerpt",
            arguments: ["relativePath": "Alpha/one.md"]
        )
        XCTAssertTrue(
            invokedRead.lowercased().contains("unavailable")
                || invokedRead.lowercased().contains("reconnect")
                || invokedRead.lowercased().contains("no drive"),
            invokedRead
        )
    }
}
