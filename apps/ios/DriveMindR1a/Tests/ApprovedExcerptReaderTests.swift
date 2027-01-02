import XCTest
@testable import DriveMindR1a

final class ApprovedExcerptReaderTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testBoundedUTF8ExactLimits() throws {
        try write("a.txt", byteCount: 16_383, fill: 0x61)
        try write("b.txt", byteCount: 16_384, fill: 0x61)
        try write("c.txt", byteCount: 16_385, fill: 0x61)

        let a = try ApprovedExcerptReader.read(
            fileURL: root.appendingPathComponent("a.txt"),
            approvedRoot: root
        )
        XCTAssertEqual(a.utf8Bytes, 16_383)
        XCTAssertFalse(a.isTruncated)

        let b = try ApprovedExcerptReader.read(
            fileURL: root.appendingPathComponent("b.txt"),
            approvedRoot: root
        )
        XCTAssertEqual(b.utf8Bytes, 16_384)
        XCTAssertFalse(b.isTruncated)

        let c = try ApprovedExcerptReader.read(
            fileURL: root.appendingPathComponent("c.txt"),
            approvedRoot: root
        )
        XCTAssertEqual(c.utf8Bytes, 16_384)
        XCTAssertTrue(c.isTruncated)
    }

    func testRejectsNULAndInvalidUTF8() throws {
        let nul = root.appendingPathComponent("nul.txt")
        try Data([0x68, 0x00, 0x69]).write(to: nul)
        XCTAssertThrowsError(
            try ApprovedExcerptReader.read(fileURL: nul, approvedRoot: root)
        )

        let bad = root.appendingPathComponent("bad.txt")
        try Data([0x61, 0xFF, 0x62]).write(to: bad)
        XCTAssertThrowsError(
            try ApprovedExcerptReader.read(fileURL: bad, approvedRoot: root)
        )
    }

    func testRejectsSymlink() throws {
        let real = root.appendingPathComponent("real.txt")
        try Data("hello".utf8).write(to: real)
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        XCTAssertThrowsError(
            try ApprovedExcerptReader.read(fileURL: link, approvedRoot: root)
        )
    }

    func testRejectsOutsideRoot() throws {
        let outsideDir = root.deletingLastPathComponent()
            .appendingPathComponent("dm-out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outside = outsideDir.appendingPathComponent("x.txt")
        try Data("nope".utf8).write(to: outside)
        XCTAssertThrowsError(
            try ApprovedExcerptReader.read(fileURL: outside, approvedRoot: root)
        )
    }

    func testUTF8PrefixTrimsIncompleteTrailingScalar() {
        // 2-byte char straddling the limit: "é" = C3 A9
        var data = Data(repeating: 0x61, count: 16_383)
        data.append(contentsOf: [0xC3, 0xA9])
        let bounded = ApprovedExcerptReader.utf8Prefix(data, maxBytes: 16_384)
        XCTAssertEqual(bounded.count, 16_383)
        XCTAssertEqual(String(data: bounded, encoding: .utf8)?.count, 16_383)
    }

    func testReadForIndexCapsLargeFilesWithoutCoordinator() throws {
        let cap = ApprovedExcerptReader.indexMaximumBytes
        let url = root.appendingPathComponent("huge.json")
        try Data(repeating: 0x62, count: cap + 8_192).write(to: url)

        let excerpt = try ApprovedExcerptReader.readForIndex(
            fileURL: url,
            approvedRoot: root,
            relativePath: "huge.json"
        )
        XCTAssertTrue(excerpt.isTruncated)
        XCTAssertEqual(excerpt.utf8Bytes, cap)
        XCTAssertLessThanOrEqual(excerpt.text.utf8.count, cap)
    }

    func testCappedExcerptEndsAtBreakAndReportsFullSize() throws {
        let section = "## Section\n\n" + String(repeating: "Some words here. ", count: 60) + "\n\n"
        let text = String(repeating: section, count: 40)
        let url = root.appendingPathComponent("notes.md")
        try Data(text.utf8).write(to: url)
        let excerpt = try ApprovedExcerptReader.read(fileURL: url, approvedRoot: root)
        XCTAssertTrue(excerpt.isTruncated)
        XCTAssertTrue(excerpt.text.hasSuffix("Some words here. "))
        XCTAssertGreaterThan(excerpt.utf8Bytes, 14_000)
        XCTAssertEqual(excerpt.utf8Bytes, excerpt.text.utf8.count)
        XCTAssertEqual(excerpt.originalBytes, Int64(text.utf8.count))
    }

    func testCleanCutRules() {
        XCTAssertEqual(ExcerptCutter.cleanCut("one two\n\nthree four\n\nfiv"), "one two\n\nthree four")
        XCTAssertEqual(ExcerptCutter.cleanCut("one two three\n## Next\n\nfo"), "one two three")
        XCTAssertEqual(ExcerptCutter.cleanCut("one two three\r\n\r\nfour"), "one two three")
        XCTAssertEqual(ExcerptCutter.cleanCut("a\n\n1,2,3\n4,5,6\n7,"), "a\n\n1,2,3\n4,5,6")
        XCTAssertEqual(ExcerptCutter.cleanCut("no breaks at all"), "no breaks at all")
    }

    private func write(_ name: String, byteCount: Int, fill: UInt8) throws {
        let url = root.appendingPathComponent(name)
        try Data(repeating: fill, count: byteCount).write(to: url)
    }
}
