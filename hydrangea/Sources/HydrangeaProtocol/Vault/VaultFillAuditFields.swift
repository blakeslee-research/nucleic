import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The one spelling of what a fill's audit event carries in `VaultAuditEvent.fields` (credential vault plan §6.2.4, P1;
/// owner decision v, V3-Q3), so writers, readers and the corpus agree.
///
/// A fill event names the executor in clear and the website as a digest salted with the entry ID. Both ride inside the
/// event's existing `fields` list as tagged values and never as new stored fields of `VaultAuditEvent`: a V2 build
/// decodes an event by the fields it knows and recomputes its signature over those alone, so a new top-level field would
/// make it reject the event and hold every later event of that chain as a gap. Values in `fields` are signed like any
/// other, and a V2 build accepts them.
///
/// Every value is at most `VaultAuditEvent.maximumStringBytes` (128) UTF-8 bytes. A value whose tag and payload would
/// pass that is cut at a character boundary, so a writer never builds an event the audit chain refuses; the values the
/// broker writes (a UUID, a 64-digit digest, a field name, a breaker key) are far below it. Nothing here is derived
/// from a secret, a username or a TOTP code.
package enum VaultFillAuditFields {
    /// `executor:` + the executor ID, lowercase.
    package static let executorPrefix = "executor:"
    /// `site:` + 64 lowercase hex digits.
    package static let sitePrefix = "site:"
    /// `field:` + a `VaultFillField` raw value.
    package static let fieldPrefix = "field:"
    /// `key:` + `session`, `entry` or `device`.
    package static let keyPrefix = "key:"
    /// `stage:` + where a fill stood when its outcome was written; `released` is the only stage written (an outcome
    /// after the box was sent, which is audited outside any window).
    package static let stagePrefix = "stage:"
    /// The domain of the site digest (`site(origin:entryID:)`), without its trailing zero byte.
    package static let siteDigestDomain = "hydrangea-vault-site-v1"

    /// "executor:" + the executor ID, lowercase.
    package static func executor(_ executorID: String) -> String {
        clipped(executorPrefix + executorID.lowercased())
    }

    /// "site:" + lowercase hex of SHA-256("hydrangea-vault-site-v1" + 0x00 + entry ID lowercase + 0x00 + origin), where
    /// origin is the attested top origin in `VaultOriginMatcher`'s normal form (the caller normalises; this function
    /// hashes the string it is given). Salted with the entry ID, as `labelDigest` is: the same site on two entries
    /// digests differently, so a device that does not hold an entry cannot tell which sites the user keeps by
    /// matching common origins. A device that holds the entry matches the digest against its bindings.
    package static func site(origin: String, entryID: UUID) -> String {
        var bytes = Data(siteDigestDomain.utf8)
        bytes.append(0)
        bytes.append(Data(entryID.uuidString.lowercased().utf8))
        bytes.append(0)
        bytes.append(Data(origin.utf8))
        return sitePrefix + hex(Data(SHA256.hash(data: bytes)))
    }

    /// "field:" + a VaultFillField raw value.
    package static func filled(_ field: VaultFillField) -> String {
        clipped(fieldPrefix + field.rawValue)
    }

    /// "key:" + "session" | "entry" | "device" (breaker events).
    package static func breakerKey(_ key: String) -> String {
        clipped(keyPrefix + key)
    }

    /// "stage:" + a stage name; `stage(released)` is "stage:released". `parse` ignores it.
    package static func stage(_ name: String) -> String {
        clipped(stagePrefix + name)
    }

    /// "stage:released": the outcome of a fill whose sealed box was already sent to the executor.
    package static let released = stage("released")

    /// The executor ID, the site digest and the filled fields read back from an event's `fields`; values with other
    /// prefixes (V2's changed-field names) are ignored. When a prefix appears more than once the first value wins for
    /// the executor and the site (an event's `fields` are sorted, so that is the smallest); every `field:` value is
    /// returned, in the order read, without duplicates. A tag with nothing after it is ignored.
    package static func parse(
        _ fields: [String]?
    ) -> (executorID: String?, siteDigest: String?, filled: [VaultFillField]) {
        var executorID: String?
        var siteDigest: String?
        var filled: [VaultFillField] = []
        for value in fields ?? [] {
            if value.hasPrefix(executorPrefix) {
                let id = String(value.dropFirst(executorPrefix.count))
                if executorID == nil, !id.isEmpty { executorID = id }
            } else if value.hasPrefix(sitePrefix) {
                let digest = String(value.dropFirst(sitePrefix.count))
                if siteDigest == nil, !digest.isEmpty { siteDigest = digest }
            } else if value.hasPrefix(fieldPrefix) {
                let name = String(value.dropFirst(fieldPrefix.count))
                let field = VaultFillField(rawValue: name)
                if !name.isEmpty, !filled.contains(field) { filled.append(field) }
            }
        }
        return (executorID, siteDigest, filled)
    }

    // MARK: Private

    private static func clipped(_ value: String) -> String {
        guard value.utf8.count > VaultAuditEvent.maximumStringBytes else { return value }
        var result = ""
        var used = 0
        for character in value {
            let size = String(character).utf8.count
            guard used + size <= VaultAuditEvent.maximumStringBytes else { break }
            result.append(character)
            used += size
        }
        return result
    }

    private static func hex(_ data: Data) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }
}
