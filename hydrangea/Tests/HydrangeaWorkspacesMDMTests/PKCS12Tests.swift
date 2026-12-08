#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import X509
import XCTest
import _CryptoExtras

#if canImport(Security)
    import Security
#endif

@testable import HydrangeaWorkspacesMDM
import HydrangeaWorkspaces

final class PKCS12Tests: XCTestCase {
    /// Known answers for the PKCS#12 v1 KDF (SHA-1). These are not self-generated: the same inputs
    /// were run through an independent implementation that was first proven to reproduce openssl's
    /// stored `MacData` HMAC and the key/IV that decrypt an
    /// `openssl pkcs12 -export -legacy` shrouded key bag. A refactor that silently changes the KDF —
    /// the exact failure that produced eleven runs of `-323` — breaks here.
    func testKDFMatchesCrossCheckedKnownAnswers() {
        let salt: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
        XCTAssertEqual(
            PKCS12.pkcs12KDF(
                password: "hunter2", salt: salt, id: 3, iterations: 2048, keyLength: 20),
            [
                0x9e, 0x31, 0xb2, 0x9e, 0x10, 0x31, 0xd2, 0x5e, 0x78, 0x0b,
                0x8d, 0xf6, 0xa3, 0x71, 0x26, 0x7b, 0x4d, 0xbe, 0x1b, 0xbb,
            ], "id=3 (MAC key)")
        XCTAssertEqual(
            PKCS12.pkcs12KDF(
                password: "hunter2", salt: salt, id: 1, iterations: 2048, keyLength: 24),
            [
                0x80, 0x1f, 0x7a, 0xc7, 0xe2, 0x2c, 0xb5, 0x10, 0x3a, 0x47, 0x97, 0x1d,
                0x4b, 0xaf, 0x23, 0x34, 0x19, 0xeb, 0xab, 0x43, 0x1a, 0xc5, 0x22, 0xf5,
            ], "id=1 (3DES key)")
        XCTAssertEqual(
            PKCS12.pkcs12KDF(
                password: "hunter2", salt: salt, id: 2, iterations: 2048, keyLength: 8),
            [0xaa, 0xaf, 0xdc, 0x4e, 0x5f, 0x7d, 0xf4, 0x76], "id=2 (CBC IV)")
    }

    func test3DESRejectsWrongSizedKeyAndIV() {
        XCTAssertThrowsError(
            try TripleDES.encryptCBC([0], key: [UInt8](repeating: 0, count: 16), iv: [UInt8](repeating: 0, count: 8)))
        XCTAssertThrowsError(
            try TripleDES.encryptCBC([0], key: [UInt8](repeating: 0, count: 24), iv: [UInt8](repeating: 0, count: 16)))
    }

    /// 3DES-CBC always pads (PKCS#7), so output is a whole number of blocks and strictly longer than
    /// the input even when the input is already block-aligned.
    func test3DESCBCPadsToWholeBlocks() throws {
        let key = [UInt8](repeating: 0x11, count: 24), iv = [UInt8](repeating: 0x22, count: 8)
        for inputLength in [0, 1, 7, 8, 9, 16] {
            let out = try TripleDES.encryptCBC(
                [UInt8](repeating: 0xAB, count: inputLength), key: key, iv: iv)
            XCTAssertEqual(out.count % 8, 0, "input \(inputLength)")
            XCTAssertGreaterThan(out.count, inputLength, "input \(inputLength)")
        }
    }

    #if canImport(Security)
    #endif
}
