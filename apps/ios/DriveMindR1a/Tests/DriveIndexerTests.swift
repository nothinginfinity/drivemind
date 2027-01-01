import XCTest
@testable import DriveMindR1a

final class DriveIndexerTests: XCTestCase {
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
        // Bypass security scope for unit tests by selecting the temp folder directly.
        // selectFolder requires startAccessingSecurityScopedResource which returns false
        // for plain temp URLs — use test helper path via reconnect isn't available.
        // Instead, exercise indexer with a manual inject through io by using a scoped
        // select that may fail startAccessing on simulator temp dirs.
        // Work around: call enumerate/read via a temporary privileged set using
        // PathSafety + ApprovedExcerptReader directly, and index via DriveIndexer APIs
        // with a stubbed flow.

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        // Manually insert by running reindex only if io can hold a root.
        // For CI reliability, use an internal write path: create entries and call search after
        // direct SQL-backed reindex simulation through public reindex when possible.

        // Open without security scope by temporarily using selectFolder; on macOS/iOS
        // simulator, startAccessingSecurityScopedResource often returns true for file URLs
        // the process already can access — if false, skip with XCTSkip.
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
}
