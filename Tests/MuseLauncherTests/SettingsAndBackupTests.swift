import XCTest
@testable import MuseLauncher

/// CredentialArchive (Sources/CredentialArchive.swift):
/// `encrypt(payload:password:) throws -> Data`,
/// `decrypt(data:password:) throws -> Payload`.
/// PBKDF2 is 600,000 iterations: three derivations here.
final class CredentialArchiveTests: XCTestCase {
    private func payload() -> CredentialArchive.Payload {
        CredentialArchive.Payload(
            version: 1,
            createdUtc: "2026-12-28T00:00:00Z",
            accounts: []
        )
    }

    func testEncryptDecryptRoundTripAndTamper() throws {
        let plain = payload()
        let data = try CredentialArchive.encrypt(
            payload: plain, password: "correct horse battery"
        )
        let back = try CredentialArchive.decrypt(
            data: data, password: "correct horse battery"
        )
        XCTAssertEqual(back.version, 1)
        XCTAssertEqual(back.createdUtc, plain.createdUtc)
        XCTAssertTrue(back.accounts.isEmpty)

        XCTAssertThrowsError(try CredentialArchive.decrypt(
            data: data, password: "wrong password"
        ))

        var tampered = data
        tampered[tampered.count - 1] ^= 0x01
        XCTAssertThrowsError(try CredentialArchive.decrypt(
            data: tampered, password: "correct horse battery"
        ))
    }
}
