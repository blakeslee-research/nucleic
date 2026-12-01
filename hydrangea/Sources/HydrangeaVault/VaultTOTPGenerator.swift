import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// TOTP codes for the fill broker (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.5 "TOTP", §6.2.1 item 5,
// §6.2.4 P3).
//
// Written from RFC 6238 (TOTP) over RFC 4226 (HOTP) with the package's own HMAC (CryptoKit on Apple platforms,
// swift-crypto off them, the same API). No third-party code. The broker generates the code at release and seals it to
// the executor with the other fields; the seed never leaves the broker.
//
// The seed, its decoded bytes and every code are secrets: nothing here logs, prints or returns them in an error. The
// decoded seed and the HMAC output are overwritten before the function returns.

package enum VaultTOTPGenerator {
    /// RFC 6238 over RFC 4226 with CryptoKit's HMAC; nil for a seed that does not decode or a parameter V1 refuses.
    ///
    /// - The seed is RFC 4648 base32 (`A-Z`, `2-7`, lowercase accepted, optional trailing `=`), at most
    ///   `VaultEntryCodec.maxSeedBytes` characters, as V1 validates it; an empty seed is refused.
    /// - `digits` 6 or 8 and `period` 1 to 300 seconds, as V1 validates them.
    /// - `T = floor(atMilliseconds / 1000 / period)`; a negative time is refused.
    /// - The algorithm is the entry's: HMAC-SHA-1, HMAC-SHA-256 or HMAC-SHA-512 (RFC 6238 §1.2).
    package static func code(_ totp: VaultTOTP, atMilliseconds: Int64) -> String? {
        guard totp.digits == 6 || totp.digits == 8, (1...300).contains(totp.period), atMilliseconds >= 0 else {
            return nil
        }
        guard var key = decodeBase32(totp.seedBase32), !key.isEmpty else { return nil }
        defer { wipe(&key) }
        let counter = UInt64(atMilliseconds / 1000) / UInt64(totp.period)
        return hotp(key: key, counter: counter, digits: totp.digits, algorithm: totp.algorithm)
    }

    /// RFC 4226 §5.3: HMAC over the 8-byte big-endian counter, dynamic truncation, modulo 10^digits, zero-padded.
    /// `package` so the tests can run RFC 4226 appendix D's HOTP vectors directly.
    package static func hotp(key: [UInt8], counter: UInt64, digits: Int, algorithm: VaultTOTP.Algorithm) -> String? {
        guard (6...8).contains(digits), !key.isEmpty else { return nil }
        var message = [UInt8](repeating: 0, count: 8)
        var value = counter
        for index in stride(from: 7, through: 0, by: -1) {
            message[index] = UInt8(value & 0xff)
            value >>= 8
        }
        var mac = hmac(key: key, message: message, algorithm: algorithm)
        defer { wipe(&mac) }
        guard let last = mac.last else { return nil }
        // Dynamic truncation (RFC 4226 §5.3): the low 4 bits of the last byte choose the offset.
        let offset = Int(last & 0x0f)
        guard offset + 3 < mac.count else { return nil }
        let binary = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        var modulus: UInt32 = 1
        for _ in 0..<digits { modulus *= 10 }
        var text = String(binary % modulus)
        while text.count < digits { text = "0" + text }
        return text
    }

    // MARK: Private

    private static func hmac(key: [UInt8], message: [UInt8], algorithm: VaultTOTP.Algorithm) -> [UInt8] {
        let symmetric = SymmetricKey(data: key)
        switch algorithm {
        case .sha1:
            return Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: symmetric))
        case .sha256:
            return Array(HMAC<SHA256>.authenticationCode(for: message, using: symmetric))
        case .sha512:
            return Array(HMAC<SHA512>.authenticationCode(for: message, using: symmetric))
        }
    }

    /// RFC 4648 §6 base32, lowercase accepted, trailing `=` padding allowed and nothing after it. nil for any other
    /// character, for a seed longer than V1 allows, or for leftover bits that are not zero padding of a whole
    /// character group (a seed that does not decode).
    private static func decodeBase32(_ text: String) -> [UInt8]? {
        guard text.utf8.count <= VaultEntryCodec.maxSeedBytes else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(text.utf8.count * 5 / 8)
        var buffer: UInt32 = 0
        var bits = 0
        var sawPadding = false
        for byte in text.utf8 {
            if byte == UInt8(ascii: "=") {
                sawPadding = true
                continue
            }
            guard !sawPadding else {
                wipe(&output)
                return nil
            }
            let digit: UInt32
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): digit = UInt32(byte - UInt8(ascii: "A"))
            case UInt8(ascii: "a")...UInt8(ascii: "z"): digit = UInt32(byte - UInt8(ascii: "a"))
            case UInt8(ascii: "2")...UInt8(ascii: "7"): digit = UInt32(byte - UInt8(ascii: "2")) + 26
            default:
                wipe(&output)
                return nil
            }
            buffer = (buffer << 5) | digit
            bits += 5
            if bits >= 8 {
                bits -= 8
                output.append(UInt8((buffer >> UInt32(bits)) & 0xff))
            }
            buffer &= (1 << UInt32(bits)) - 1
        }
        buffer = 0
        return output
    }

    private static func wipe(_ bytes: inout [UInt8]) {
        for index in bytes.indices { bytes[index] = 0 }
    }
}
