import XCTest
@testable import MacStewardCore

final class SharedSpaceTests: XCTestCase {
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    private func write(_ name: String, _ byte: UInt8 = 1, size: Int = 2_000_000) throws -> String {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Not one repeated byte: APFS stores a run of zeros without using space.
        var data = Data(count: size); for index in stride(from: 0, to: size, by: 512) { data[index] = byte &+ UInt8(truncatingIfNeeded: index / 512) | 1 }
        try data.write(to: url)
        return url.path
    }
    func testOnlyUnsharedBlocksCount() throws {
        let original = try write("a/one.bin"), clone = root.appendingPathComponent("a/two.bin").path
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(SharedSpace.freeableBytes(file: original)), 2_000_000)
        XCTAssertEqual(clonefile(original, clone, 0), 0)
        XCTAssertEqual(SharedSpace.freeableBytes(file: original), 0)
        XCTAssertEqual(SharedSpace.freeableBytes(file: clone), 0)
        _ = try write("a/three.bin", 9)
        XCTAssertGreaterThanOrEqual(directoryBytes(root), 6_000_000)
        let freeable = SharedSpace.freeableBytes(root)
        XCTAssertTrue((2_000_000..<3_000_000).contains(freeable), "\(freeable)")
    }
    func testDuplicateGroupPromisesOnlyWhatComesBack() {
        let plain = DuplicateGroup(id: "a", files: ["/1", "/2", "/3"], size: 10)
        XCTAssertEqual(plain.potentialBytes, 20)
        let mixed = DuplicateGroup(id: "b", files: ["/1", "/2", "/3"], size: 10, sharedFiles: ["/1", "/2"])
        XCTAssertEqual(mixed.potentialBytes, 10, "only the separate copy frees its space")
        XCTAssertEqual(DuplicateGroup.extras([mixed], keeping: ["b": "/1"]), ["/3"])
        XCTAssertEqual(DuplicateGroup.oldestCopies([mixed])["b"].map(["/1", "/2"].contains), true)
        let shared = DuplicateGroup(id: "c", files: ["/1", "/2"], size: 10, sharedFiles: ["/1", "/2"])
        XCTAssertTrue(shared.alreadyShared)
        XCTAssertEqual(DuplicateGroup.extras([shared], keeping: [:]), [])
        let project = DuplicateGroup(id: "d", files: ["/1", "/p"], size: 10, projectFiles: ["/p"])
        XCTAssertEqual(project.potentialBytes, 10); XCTAssertEqual(project.shareableBytes, 10)
    }
    func testSharingKeepsEveryFileAsItWas() throws {
        let kept = try write("kept.bin"), copy = try write("copy.bin")
        XCTAssertEqual(chmod(copy, 0o640), 0)
        setxattr(copy, "com.example.own", "copy", 4, 0, 0); setxattr(kept, "com.example.kept", "kept", 4, 0, 0)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: copy)
        let before = try Data(contentsOf: URL(fileURLWithPath: copy))
        let result = SharedSpace.share(kept: kept, copies: [copy])
        XCTAssertGreaterThanOrEqual(result.freed, 2_000_000); XCTAssertEqual(result.skipped, [])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: copy)), before)
        XCTAssertEqual(SharedSpace.freeableBytes(file: copy), 0)
        let attributes = try FileManager.default.attributesOfItem(atPath: copy)
        XCTAssertEqual(attributes[.modificationDate] as? Date, date)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual(getxattr(copy, "com.example.own", nil, 0, 0, 0), 4)
        XCTAssertEqual(getxattr(copy, "com.example.kept", nil, 0, 0, 0), -1, "the kept file's own attributes don't spread")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["copy.bin", "kept.bin"])
        XCTAssertEqual(SharedSpace.share(kept: kept, copies: [copy]).skipped, [copy], "a second run finds nothing to share")
    }
    func testSharingLeavesAnythingUnclearAlone() throws {
        let kept = try write("kept.bin"), other = try write("other.bin", 7), linked = try write("linked.bin")
        XCTAssertEqual(link(linked, root.appendingPathComponent("second-name.bin").path), 0)
        let symlink = root.appendingPathComponent("symlink.bin").path
        XCTAssertEqual(Darwin.symlink(kept, symlink), 0)
        let result = SharedSpace.share(kept: kept, copies: [other, linked, symlink, kept, root.appendingPathComponent("gone.bin").path])
        XCTAssertEqual(result.freed, 0); XCTAssertEqual(result.skipped.count, 5)
        XCTAssertEqual(SharedSpace.share(kept: root.appendingPathComponent("gone.bin").path, copies: [kept]).skipped, [kept])
    }
}
