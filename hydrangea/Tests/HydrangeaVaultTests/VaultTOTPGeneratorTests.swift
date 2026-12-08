import Foundation
import Testing

@testable import HydrangeaVault

// TOTP (RFC 6238) over HOTP (RFC 4226), credential vault plan §3.5 "TOTP" and §6.2.4 P3. The vectors below are the
// RFCs' published test values, kept as data: RFC 6238 appendix B (SHA-1, SHA-256 and SHA-512, 8 digits; the 6-digit
// code is the same truncated value modulo 10^6, so its last six digits) and RFC 4226 appendix D (HOTP, SHA-1, 6
// digits). The seeds are the RFCs' ASCII keys, spelled in base32 by the test-side encoder.

@Suite("Vault TOTP generator")
struct VaultTOTPGeneratorTests {
    /// RFC 6238 appendix B: the keys per algorithm.
    static let sha1Key = "12345678901234567890"
    static let sha256Key = "12345678901234567890123456789012"
    static let sha512Key = "1234567890123456789012345678901234567890123456789012345678901234"

    /// RFC 6238 appendix B: (Unix seconds, SHA-1, SHA-256, SHA-512), 8 digits, period 30.
    static let rfc6238: [(Int64, String, String, String)] = [
        (59, "94287082", "46119246", "90693936"),
        (1_111_111_109, "07081804", "68084774", "25091201"),
        (1_111_111_111, "14050471", "67062674", "99943326"),
        (1_234_567_890, "89005924", "91819424", "93441116"),
        (2_000_000_000, "69279037", "90698825", "38618901"),
        (20_000_000_000, "65353130", "77737706", "47863826"),
    ]

    static func seed(_ ascii: String) -> String { TestBase32.encode(Array(ascii.utf8)) }

    @Test("RFC 6238 appendix B: SHA-1, SHA-256 and SHA-512, 8 digits")
    func rfc6238EightDigits() {
        for (seconds, sha1, sha256, sha512) in Self.rfc6238 {
            let ms = seconds * 1000
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha1Key), algorithm: .sha1, digits: 8),
                                            atMilliseconds: ms) == sha1, "SHA-1 at \(seconds)")
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha256Key), algorithm: .sha256, digits: 8),
                                            atMilliseconds: ms) == sha256, "SHA-256 at \(seconds)")
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha512Key), algorithm: .sha512, digits: 8),
                                            atMilliseconds: ms) == sha512, "SHA-512 at \(seconds)")
        }
    }

}
