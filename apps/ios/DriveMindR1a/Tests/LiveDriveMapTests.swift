import XCTest
@testable import DriveMindR1a

final class LiveDriveMapTests: XCTestCase {
    func testLiveDriveMapSystemPromptIncludesLayout() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-map-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let root = sandbox.appendingPathComponent("TravelSSD", isDirectory: true)
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: docs.appendingPathComponent("a.md"))
        try Data("beta".utf8).write(to: docs.appendingPathComponent("b.txt"))
        try Data("gamma".utf8).write(to: root.appendingPathComponent("root.log"))

        let io = DriveIOActor()
        do {
            _ = try await io.selectFolder(root)
        } catch {
            throw XCTSkip("Security-scoped startAccess unavailable in this test host: \(error)")
        }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        try await indexer.reindex(
            driveID: "map",
            driveName: "TravelSSD",
            rootLabel: "TravelSSD",
            io: io,
            onProgress: { _ in }
        )

        let map = try await LiveDriveMap.build(rootName: "TravelSSD", indexer: indexer)
        XCTAssertEqual(map.totalFiles, 3)
        XCTAssertFalse(map.isEmpty)
        XCTAssertTrue(map.topFolders.contains(where: { $0.folder == "docs" }))
        XCTAssertTrue(map.topExtensions.contains(where: { $0.fileExtension == "md" || $0.fileExtension == "txt" || $0.fileExtension == "log" }))

        let prompt = map.systemPromptSection()
        XCTAssertTrue(prompt.contains("LIVE DRIVE MAP"), prompt)
        XCTAssertTrue(prompt.contains("TravelSSD"), prompt)
        XCTAssertTrue(prompt.contains("Indexed files: 3"), prompt)
        XCTAssertTrue(prompt.contains("drive_stats"), prompt)
        XCTAssertTrue(prompt.contains("add_to_bundle"), prompt)
    }

    func testEmptyMapPromptGuidesIndexing() async throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-map-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let indexer = try DriveIndexer(directory: sandbox.appendingPathComponent("db"))
        let map = try await LiveDriveMap.build(rootName: "EmptyDrive", indexer: indexer)
        XCTAssertTrue(map.isEmpty)
        let prompt = map.systemPromptSection()
        XCTAssertTrue(prompt.contains("Index is empty"), prompt)
        XCTAssertTrue(prompt.contains("EmptyDrive"), prompt)
    }
}
