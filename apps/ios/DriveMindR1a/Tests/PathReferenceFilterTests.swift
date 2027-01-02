import XCTest
@testable import DriveMindR1a

final class PathReferenceFilterTests: XCTestCase {
    func testRejectsFolderCountSummaryStrings() {
        XCTAssertFalse(PathReferenceExtractor.isFilePathCandidate(".: 5 files"))
        XCTAssertFalse(PathReferenceExtractor.isFilePathCandidate(".: 5 files / 66952 bytes"))
        XCTAssertFalse(PathReferenceExtractor.isFilePathCandidate("Backup: 306220 files / 3200000000 bytes"))
        XCTAssertFalse(PathReferenceExtractor.isFilePathCandidate("5 files"))
        XCTAssertFalse(PathReferenceExtractor.isFilePathCandidate("."))
        XCTAssertFalse(PathReferenceExtractor.isFilePathCandidate(".."))
    }

    func testKeepsRealRelativeFilePaths() {
        XCTAssertTrue(PathReferenceExtractor.isFilePathCandidate("notes/a.md"))
        XCTAssertTrue(PathReferenceExtractor.isFilePathCandidate("README.md"))
        XCTAssertTrue(PathReferenceExtractor.isFilePathCandidate("docs/plan.txt"))
        XCTAssertTrue(PathReferenceExtractor.isFilePathCandidate("manual_backup/item.json"))
    }

    func testExtractFiltersSummaryLinesFromToolOutput() {
        let text = """
        indexed_files: 12
        top_folders:
        - .: 5 files / 66952 bytes
        - Backup: 100 files / 999 bytes
        - [file] notes/a.md (12 bytes)
        - notes/b.txt (3 bytes)
        file: README.md
        Queued docs/plan.md into Bundle Drawer
        """
        let paths = PathReferenceExtractor.extract(from: text)
        XCTAssertTrue(paths.contains("notes/a.md"))
        XCTAssertTrue(paths.contains("notes/b.txt"))
        XCTAssertTrue(paths.contains("README.md"))
        XCTAssertTrue(paths.contains("docs/plan.md"))
        XCTAssertFalse(paths.contains(where: { $0.contains("files") }))
        XCTAssertFalse(paths.contains(".: 5 files / 66952 bytes"))
        XCTAssertFalse(paths.contains("Backup: 100 files / 999 bytes"))
    }
}
