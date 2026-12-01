import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The per-lease keys of one model token proxy listener: which agent session a request on a shared
/// container listener came from.
///
/// Every containerized agent reaches its container's one relayed proxy socket and, until this step,
/// sent the same staged bearer, so the listener could not tell one session from another: a per-token
/// cap was a per-container cap and a served credential was attributed to every lessee. The host
/// issues a key per lease and delivers it to that lease's agent (the `X-Hydrangea-Proxy-Lease`
/// header, through `ANTHROPIC_CUSTOM_HEADERS`); the proxy's admission resolver maps a presented key
/// back to its lease, counts the request against that lease, and strips the key before upstream.
///
/// A *lessee* is whatever string identifies a lease to the caller: in practice the route (genuine or
/// translated lane) plus the session. A lease taken without a session shares one key per route with
/// every other sessionless lease of that route, because nothing tells those leases apart.
///
/// Keys are reference-counted per lessee: ``issue(lessee:)`` returns the key already held for that
/// lessee and adds a holder, ``revoke(lessee:)`` removes one and forgets the key at zero. A key is
/// `hpl1_` followed by 32 bytes from the system generator in base64url without padding, so a leaked
/// one is recognisable. The table keeps the key (to hand it out again) and its SHA-256 digest (to
/// resolve a presented value in constant time). It lives in host memory only: never on disk, and
/// this type's description, debug description and mirror name only how many leases it holds.
public final class ClaudeProxyLeaseKeys: @unchecked Sendable {
    /// The prefix every issued key carries.
    public static let keyPrefix = "hpl1_"
    /// Random bytes behind each key.
    static let keyEntropyBytes = 32

    private struct Entry {
        /// What admission counts this lease's requests against: a UUID, never the secret.
        let leaseID: String
        let key: String
        let digest: [UInt8]
        var holders: Int
    }

    private let lock = NSLock()
    /// By lessee.
    private var entries: [String: Entry] = [:]
    /// Whether this table has ever issued a key. Set under the lock and never reset, ``revokeAll()``
    /// included: a listener that issues keys at all is one whose key-less requests mean something.
    private var issuedAny = false
    private let generateKey: @Sendable () -> String

    public init() {
        self.generateKey = ClaudeProxyLeaseKeys.randomKey
    }

    /// Tests only: a deterministic key source.
    init(generateKey: @escaping @Sendable () -> String) {
        self.generateKey = generateKey
    }

    /// The key for `lessee`, issuing one on the first holder; every call adds a holder.
    public func issue(lessee: String) -> String {
        lock.withLock {
            if var entry = entries[lessee] {
                entry.holders += 1
                entries[lessee] = entry
                return entry.key
            }
            let key = generateKey()
            issuedAny = true
            entries[lessee] = Entry(
                leaseID: UUID().uuidString, key: key, digest: Self.digest(key), holders: 1)
            return key
        }
    }

    /// One holder of `lessee`'s key is gone; at zero the key no longer resolves.
    public func revoke(lessee: String) {
        lock.withLock {
            guard var entry = entries[lessee] else { return }
            if entry.holders > 1 {
                entry.holders -= 1
                entries[lessee] = entry
            } else {
                entries.removeValue(forKey: lessee)
            }
        }
    }

    /// The key `lessee` holds now, without adding a holder (a holder re-acquiring after a listener
    /// repair asks this instead of issuing again).
    public func key(for lessee: String) -> String? {
        lock.withLock { entries[lessee]?.key }
    }

    /// Forget every key (the listener is torn down for good, not repaired).
    public func revokeAll() {
        lock.withLock { entries.removeAll() }
    }

    /// How many leases hold a key.
    public var count: Int {
        lock.withLock { entries.count }
    }

    /// Whether this table has issued at least one key in its lifetime (revoking does not undo it).
    /// A proxy whose table never did serves every request key-less by design, so it has no
    /// legacy-admission signal to report.
    public var hasEverIssued: Bool {
        lock.withLock { issuedAny }
    }

    /// The lease id a presented key belongs to, or nil. The presented value is hashed once and
    /// compared with every entry's digest, byte for byte with the differences accumulated, so the
    /// time taken does not depend on which entry (if any) matched or how much of it did.
    func resolve(presented: String) -> String? {
        resolveEntry(presented: presented, onCompare: nil)?.leaseID
    }

    /// The lessee a presented key belongs to, or nil (the same constant-time walk as ``resolve``).
    func lessee(presented: String) -> String? {
        resolveEntry(presented: presented, onCompare: nil)?.lessee
    }

    /// The counting seam behind ``resolve(presented:)``: `onCompare` runs once per entry compared.
    func resolve(presented: String, onCompare: (() -> Void)?) -> String? {
        resolveEntry(presented: presented, onCompare: onCompare)?.leaseID
    }

    private func resolveEntry(
        presented: String, onCompare: (() -> Void)?
    ) -> (leaseID: String, lessee: String)? {
        let candidate = Self.digest(presented)
        return lock.withLock {
            var found: (leaseID: String, lessee: String)?
            for (lessee, entry) in entries {
                onCompare?()
                if Self.constantTimeEqual(entry.digest, candidate), found == nil {
                    found = (entry.leaseID, lessee)
                }
            }
            return found
        }
    }

    // MARK: - Primitives

    static func randomKey() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: keyEntropyBytes)
        for index in bytes.indices { bytes[index] = generator.next() }
        return keyPrefix + base64URL(Data(bytes))
    }

    static func digest(_ value: String) -> [UInt8] {
        Array(SHA256.hash(data: Data(value.utf8)))
    }

    /// Equal-length digests compared without an early exit.
    static func constantTimeEqual(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var difference: UInt8 = 0
        for index in lhs.indices { difference |= lhs[index] ^ rhs[index] }
        return difference == 0
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// A key must never reach a log line, a health record, a trace or an error description through the
// table that holds it.
extension ClaudeProxyLeaseKeys: CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var description: String { "ClaudeProxyLeaseKeys(\(count) leases, keys redacted)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["leases": count], displayStyle: .class)
    }
}
