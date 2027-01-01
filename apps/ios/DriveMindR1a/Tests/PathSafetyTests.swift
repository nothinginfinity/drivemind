import XCTest
@testable import DriveMindR1a

final class PathSafetyTests: XCTestCase {
    func testSanitizeRejectsParentSegments() {
        XCTAssertThrowsError(try PathSafety.sanitizeRelativePath("../etc/passwd"))
        XCTAssertThrowsError(try PathSafety.sanitizeRelativePath("a/../../b"))
        XCTAssertThrowsError(try PathSafety.sanitizeRelativePath("/absolute"))
    }

    func testSanitizeAllowsNestedRelative() throws {
        XCTAssertEqual(try PathSafety.sanitizeRelativePath("./docs/note.md"), "docs/note.md")
        XCTAssertEqual(try PathSafety.sanitizeRelativePath(""), "")
        XCTAssertEqual(try PathSafety.sanitizeRelativePath("."), "")
    }

    func testContainmentHandlesUnicodeNFC() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-root-\(UUID().uuidString)", isDirectory: true)
        let accent = "Cafe\u{0301}" // NFD
        let folder = root.appendingPathComponent(accent, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("note.txt")
        try Data("hello".utf8).write(to: file)

        XCTAssertTrue(PathSafety.isStrictlyContained(file: file, within: root))
        let relative = try PathSafety.relativePath(for: file, root: root)
        XCTAssertTrue(relative.hasSuffix("note.txt"))
        try? FileManager.default.removeItem(at: root)
    }

    func testContainmentRejectsSiblingEscape() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-escape-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("ROOT", isDirectory: true)
        let outside = base.appendingPathComponent("OUTSIDE", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: secret)
        XCTAssertFalse(PathSafety.isStrictlyContained(file: secret, within: root))
        try? FileManager.default.removeItem(at: base)
    }

    func testNonResolvingContainmentMatchesStandardizedPaths() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dm-nors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)
        XCTAssertTrue(PathSafety.isContainedSkippingSymlinkResolution(file: file, within: root))
        XCTAssertFalse(PathSafety.isContainedSkippingSymlinkResolution(file: root, within: root))
    }

    func testSkipDirectoryHelpers() {
        XCTAssertTrue(PathSafety.shouldSkipDirectoryName(".Trashes"))
        XCTAssertTrue(PathSafety.shouldSkipDirectoryName(".fseventsd"))
        XCTAssertTrue(PathSafety.shouldSkipDirectoryName("node_modules"))
        XCTAssertTrue(PathSafety.looksLikeVolumeUUID("44E8AB10-C548-44F3-BE04-E6D84A28CC98"))
        XCTAssertFalse(PathSafety.looksLikeVolumeUUID("Samsung SSD"))
    }
}
