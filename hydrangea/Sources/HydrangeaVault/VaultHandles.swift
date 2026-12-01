import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// What an agent holds instead of an entry ID (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "Agent-facing
// tools", §6.2.3 "Handles", §6.2.4 P3).
//
//     leaseKey = HMAC-SHA256(brokerSecret, "hydrangea-vault-lease-v1|" + lease token)
//     handle   = "vh1_" + base32(HMAC-SHA256(leaseKey, entry ID lowercase))[0..<26]
//
// `brokerSecret` is 32 random bytes made when the value is made and never stored or shown. The key is derived from the
// lease's bearer token at each call, so no part needs a hook at lease or release:
// - a handle from another lease decodes to nothing (another token, another key);
// - a handle from a released lease names a token no call can present again;
// - a restarted broker (a new `VaultHandles`) invalidates every handle.
// All three answer `entryUnavailable` at B1. A handle is 26 base32 characters, 130 bits of an HMAC, so it cannot be
// guessed, and it is unrelated across sessions, so one session's handles cannot be correlated with another's.
//
// "Decoding" a handle is a lookup: the broker offers the IDs it could fill (the list index), and the one whose handle
// under this lease's key equals the presented one is the answer. The comparison does not stop early.

package struct VaultHandles: Sendable {
    package static let prefix = "vh1_"
    /// Base32 characters after the prefix.
    package static let length = 26
    /// The domain of the lease key.
    package static let leaseKeyDomain = "hydrangea-vault-lease-v1|"

    /// Kept as bytes (always `Sendable`) and wrapped in a `SymmetricKey` at each use.
    private let brokerSecret: Data

    /// A fresh broker secret: 32 random bytes from the system generator.
    package init() {
        brokerSecret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    /// The handle of `entryID` for the lease whose bearer token is `leaseToken`; nil for an empty token (a session with
    /// no lease token holds no handles).
    package func handle(for entryID: UUID, leaseToken: String) -> String? {
        guard let leaseKey = leaseKey(leaseToken) else { return nil }
        return Self.handle(for: entryID, leaseKey: leaseKey)
    }

    /// `VaultHandles.entryID`: the ID among `candidates` whose handle under this lease is `handle`; nil when none is (a
    /// handle of another lease, of a released lease, of an earlier broker, a guess, or an entry no longer offered).
    package func entryID(of handle: String, leaseToken: String, among candidates: [UUID]) -> UUID? {
        guard handle.utf8.count == Self.prefix.utf8.count + Self.length, handle.hasPrefix(Self.prefix),
            let leaseKey = leaseKey(leaseToken)
        else { return nil }
        let presented = Array(handle.utf8)
        var found: UUID?
        for candidate in candidates {
            let expected = Array(Self.handle(for: candidate, leaseKey: leaseKey).utf8)
            if Self.equalInConstantTime(expected, presented), found == nil { found = candidate }
        }
        return found
    }

    // MARK: Private

    private func leaseKey(_ leaseToken: String) -> SymmetricKey? {
        guard !leaseToken.isEmpty else { return nil }
        let message = Data((Self.leaseKeyDomain + leaseToken).utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: brokerSecret))
        return SymmetricKey(data: Data(mac))
    }

    private static func handle(for entryID: UUID, leaseKey: SymmetricKey) -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(entryID.uuidString.lowercased().utf8), using: leaseKey)
        return prefix + String(base32(Array(mac)).prefix(length))
    }

    /// RFC 4648 base32 in lowercase, without padding.
    private static func base32(_ bytes: [UInt8]) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
        var output: [UInt8] = []
        output.reserveCapacity((bytes.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                output.append(alphabet[Int((buffer >> UInt32(bits)) & 0x1f)])
            }
            buffer &= (1 << UInt32(bits)) - 1
        }
        if bits > 0 {
            output.append(alphabet[Int((buffer << UInt32(5 - bits)) & 0x1f)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func equalInConstantTime(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for index in a.indices { difference |= a[index] ^ b[index] }
        return difference == 0
    }
}

extension VaultHandles: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String { "VaultHandles(redacted)" }
    package var debugDescription: String { description }
    /// No children: neither `dump` nor a `Mirror` reaches the broker secret.
    package var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
