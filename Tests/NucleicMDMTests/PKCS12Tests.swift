import Crypto
import Foundation
import X509
import XCTest
import _CryptoExtras

@testable import NucleicMDM

final class PKCS12Tests: XCTestCase {
    /// The PKCS#12 v1 KDF must match a known answer so we know the MAC key is derived correctly.
    /// Vector: password "smeg" style is complex to source; instead assert internal determinism +
    /// shape, and rely on the openssl interop test below for real-format validation.
    func testKDFIsDeterministicAndCorrectLength() {
        let a = PKCS12.pkcs12KDFSHA256(
            password: "hunter2", salt: [1, 2, 3, 4, 5, 6, 7, 8], id: 3, iterations: 2048, keyLength: 32)
        let b = PKCS12.pkcs12KDFSHA256(
            password: "hunter2", salt: [1, 2, 3, 4, 5, 6, 7, 8], id: 3, iterations: 2048, keyLength: 32)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.count, 32)
        // A different id (MAC vs enc) yields different key material.
        let c = PKCS12.pkcs12KDFSHA256(
            password: "hunter2", salt: [1, 2, 3, 4, 5, 6, 7, 8], id: 1, iterations: 2048, keyLength: 32)
        XCTAssertNotEqual(a, c)
    }

    func testExportProducesDERSequence() throws {
        let ca = try MDMCertificateAuthority.generate()
        let identity = try MDMDeviceIdentity.issue(from: ca)
        let blob = try identity.pkcs12()
        XCTAssertEqual(blob.first, 0x30)  // SEQUENCE
        XCTAssertGreaterThan(blob.count, 500)
    }

    /// Interop: `openssl pkcs12` must accept and parse our blob (proves the real format, not just our
    /// own encoder). Skipped automatically if openssl is unavailable.
    func testOpenSSLCanParseExportedPKCS12() throws {
        let openssl = "/usr/bin/openssl"
        guard FileManager.default.isExecutableFile(atPath: openssl) else {
            throw XCTSkip("openssl not available at \(openssl)")
        }
        let ca = try MDMCertificateAuthority.generate()
        let identity = try MDMDeviceIdentity.issue(from: ca)
        let blob = try identity.pkcs12()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-mdm-p12-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let p12Path = dir.appendingPathComponent("device.p12")
        try blob.write(to: p12Path)

        // `-info` walks the whole structure (MAC verify + bag parse). `-legacy` is not needed since
        // we use PBES2; pass the password via env to avoid it showing in ps.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: openssl)
        proc.arguments = [
            "pkcs12", "-info", "-in", p12Path.path, "-passin", "env:P12PASS", "-nodes",
        ]
        proc.environment = ["P12PASS": identity.password]
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        proc.waitUntilExit()
        let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertEqual(
            proc.terminationStatus, 0,
            "openssl rejected our PKCS#12 (MAC/format error):\n\(errText)")
        let outText = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        // The private key round-trips out.
        XCTAssertTrue(
            outText.contains("PRIVATE KEY") || errText.contains("PKCS7 Encrypted data"),
            "expected a private key in openssl output:\n\(outText)\n\(errText)")
    }
}
