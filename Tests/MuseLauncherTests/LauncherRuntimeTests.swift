import XCTest
@testable import MuseLauncher

/// ZipArchive (Sources/ZipArchive.swift):
/// `makeStoredZip(entries:) -> Data?`,
/// `read(data:limits:) -> Result<[Entry], ReadError>`,
/// `isValidEntryPath(_:) -> Bool`.
final class ZipArchiveTests: XCTestCase {
    func testStoredZipRoundTrip() throws {
        let entries: [(path: String, data: Data)] = [
            ("dir/a.txt", Data("hello".utf8)),
            ("b.bin", Data([0, 1, 2, 3, 255]))
        ]
        let zip = try XCTUnwrap(
            ZipArchive.makeStoredZip(entries: entries)
        )
        guard case .success(let readBack) =
            ZipArchive.read(data: zip) else {
            return XCTFail("read failed")
        }
        XCTAssertEqual(readBack.map(\.path), entries.map(\.path))
        XCTAssertEqual(readBack.map(\.data), entries.map(\.data))
    }

    func testInvalidEntryPaths() {
        XCTAssertTrue(ZipArchive.isValidEntryPath("a/b/c.txt"))
        XCTAssertFalse(ZipArchive.isValidEntryPath(""))
        XCTAssertFalse(ZipArchive.isValidEntryPath("/abs/path"))
        XCTAssertFalse(ZipArchive.isValidEntryPath("../escape"))
        XCTAssertFalse(ZipArchive.isValidEntryPath("a/../b"))
        XCTAssertFalse(ZipArchive.isValidEntryPath("a//b"))
        // Drive prefixes: the reader rejects any name whose
        // second character is ":", so the writer must too.
        XCTAssertFalse(ZipArchive.isValidEntryPath("C:/drive"))
        XCTAssertFalse(ZipArchive.isValidEntryPath("C:drive"))
        XCTAssertFalse(ZipArchive.isValidEntryPath("back\\slash"))
        XCTAssertFalse(ZipArchive.isValidEntryPath("trailing/"))
    }

    func testCorruptedArchiveIsRejected() throws {
        let zip = try XCTUnwrap(ZipArchive.makeStoredZip(
            entries: [("a.txt", Data("hello".utf8))]
        ))
        var corrupted = zip
        corrupted[corrupted.count - 1] ^= 0xFF
        guard case .failure = ZipArchive.read(data: corrupted) else {
            return XCTFail(
                "corrupted central directory should not parse"
            )
        }
    }
}
