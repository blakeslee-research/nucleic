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

    /// RFC 4226 appendix D: HOTP values for counters 0 to 9 (SHA-1, key "12345678901234567890", 6 digits).
    static let rfc4226 = [
        "755224", "287082", "359152", "969429", "338314", "254676", "287922", "162583", "399871", "520489",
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

    @Test("RFC 6238 appendix B: 6 digits are the last six of the same value")
    func rfc6238SixDigits() {
        for (seconds, sha1, sha256, sha512) in Self.rfc6238 {
            let ms = seconds * 1000 + 999  // any millisecond within the second gives the same step
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha1Key)), atMilliseconds: ms)
                == String(sha1.suffix(6)), "SHA-1 at \(seconds)")
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha256Key), algorithm: .sha256),
                                            atMilliseconds: ms) == String(sha256.suffix(6)), "SHA-256 at \(seconds)")
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha512Key), algorithm: .sha512),
                                            atMilliseconds: ms) == String(sha512.suffix(6)), "SHA-512 at \(seconds)")
        }
    }

    @Test("RFC 4226 appendix D: HOTP counters 0 to 9, directly and as TOTP steps")
    func rfc4226() {
        let key = Array(Self.sha1Key.utf8)
        for (counter, expected) in Self.rfc4226.enumerated() {
            #expect(VaultTOTPGenerator.hotp(key: key, counter: UInt64(counter), digits: 6, algorithm: .sha1) == expected,
                    "counter \(counter)")
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: Self.seed(Self.sha1Key)),
                                            atMilliseconds: Int64(counter) * 30_000) == expected, "step \(counter)")
        }
    }

    @Test("The period comes from the entry")
    func period() {
        // With a 60 s period, Unix second 119 is step 1: RFC 4226's counter 1.
        let totp = VaultTOTP(seedBase32: Self.seed(Self.sha1Key), period: 60)
        #expect(VaultTOTPGenerator.code(totp, atMilliseconds: 119_000) == Self.rfc4226[1])
        #expect(VaultTOTPGenerator.code(totp, atMilliseconds: 120_000) == Self.rfc4226[2])
    }

    @Test("Seeds: lowercase and padding are accepted; anything V1 refuses gives no code")
    func seeds() {
        let upper = Self.seed(Self.sha256Key)
        #expect(upper.hasSuffix("="), "the 32-byte key's base32 is padded")
        let at: Int64 = 59_000
        let expected = VaultTOTPGenerator.code(VaultTOTP(seedBase32: upper, algorithm: .sha256), atMilliseconds: at)
        #expect(expected != nil)
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: upper.lowercased(), algorithm: .sha256), atMilliseconds: at)
            == expected)
        let unpadded = String(upper.prefix { $0 != "=" })
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: unpadded, algorithm: .sha256), atMilliseconds: at)
            == expected)

        for bad in ["", "====", "GEZD=GNBV", "GEZD1GNB", "GEZD GNBV", "GEZD-GNBV", String(repeating: "A", count: 257)] {
            #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: bad), atMilliseconds: at) == nil, "seed case \(bad.count)")
        }
        let good = Self.seed(Self.sha1Key)
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: good, digits: 7), atMilliseconds: at) == nil, "7 digits")
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: good, digits: 9), atMilliseconds: at) == nil, "9 digits")
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: good, period: 0), atMilliseconds: at) == nil, "period 0")
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: good, period: 301), atMilliseconds: at) == nil, "period 301")
        #expect(VaultTOTPGenerator.code(VaultTOTP(seedBase32: good), atMilliseconds: -1) == nil, "before 1970")
    }

    @Test("A code is all digits, zero-padded to its length")
    func padding() {
        // RFC 6238 at 1111111109 with SHA-1 begins with a zero.
        let code = VaultTOTPGenerator.code(
            VaultTOTP(seedBase32: Self.seed(Self.sha1Key), digits: 8), atMilliseconds: 1_111_111_109_000)
        #expect(code?.count == 8)
        #expect(code?.first == "0")
        #expect(code?.allSatisfy(\.isNumber) == true)
    }
}
