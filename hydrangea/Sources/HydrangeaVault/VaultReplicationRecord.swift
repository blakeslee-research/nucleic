import Foundation
import HydrangeaProtocol

// The replication record of a vault entry (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.3,
// §6.1.3 table R, §6.1.4 W2): an entry's canonical bytes sealed to one recipient's sealing key as a
// `SealedCredentialRecord` of kind `vault-entry/<uuid>`, and the checks a receiver runs on the
// plaintext before anything else looks at it.
//
// Everything a receiver checks here came from another device. Nothing traps: dates go through the
// failable `milliseconds(_:)`, sizes are checked before decoding, and the received bytes are kept
// exactly as received (row R3 makes re-encoding a check, never a step).

// MARK: - Order

/// The replication order of an entry's records: `version` first, then the hybrid clock
/// (`VaultEntryClock`, ordered by `(ms, counter, deviceID)`).
package struct VaultOrder: Sendable, Hashable, Comparable, Codable {
    package var version: UInt64
    package var clock: VaultEntryClock

    package init(version: UInt64, clock: VaultEntryClock) {
        self.version = version
        self.clock = clock
    }

    package init(_ entry: VaultEntry) {
        self.init(version: entry.version, clock: entry.clock)
    }

    package static func < (a: VaultOrder, b: VaultOrder) -> Bool {
        if a.version != b.version { return a.version < b.version }
        return a.clock < b.clock
    }

    // MARK: Descriptor encoding (review fixes 2026-11-13, item 4)

    /// The longest `provenanceDeviceID` a vault descriptor may carry and still be parsed.
    package static let maxDescriptorProvenanceBytes = 512

    /// The full order in a vault descriptor's `provenanceDeviceID`: `<author>#<version>.<counter>`. With the
    /// descriptor's `updatedAt` (the clock's milliseconds) it names the whole order, so two versions by one author in
    /// one millisecond differ. Vault descriptors never reach app code (`removingVaultEntryKinds()`), so the field's
    /// meaning for vault kinds is the vault's own; no wire field is added.
    package var descriptorProvenance: String {
        "\(clock.deviceID)#\(version).\(clock.counter)"
    }

    /// Parses `descriptorProvenance` and the descriptor's milliseconds back into an order. nil for anything else: a
    /// peer chose these bytes, so every part is bounded (length, a non-empty author, the last `#`, a version in
    /// `1...VaultReplicationRecord.maxVersion`, a counter in `0...SharedStateClock.maxCounter`, digits only).
    package static func parseDescriptor(provenance: String, milliseconds: Int64?) -> VaultOrder? {
        guard let milliseconds, milliseconds >= 0,
            provenance.utf8.count <= maxDescriptorProvenanceBytes,
            let hash = provenance.lastIndex(of: "#")
        else { return nil }
        let author = String(provenance[..<hash])
        let tail = provenance[provenance.index(after: hash)...]
        let parts = tail.split(separator: ".", omittingEmptySubsequences: false)
        guard !author.isEmpty, parts.count == 2,
            parts.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 20 && $0.utf8.allSatisfy { (48...57).contains($0) } }),
            let version = UInt64(parts[0]), (1...VaultReplicationRecord.maxVersion).contains(version),
            let counter = Int(parts[1]), (0...SharedStateClock.maxCounter).contains(counter)
        else { return nil }
        return VaultOrder(
            version: version, clock: VaultEntryClock(ms: milliseconds, counter: counter, deviceID: author))
    }
}

// MARK: - Arrival

/// A record that passed table R: the decoded entry and the plaintext exactly as received. Only
/// `VaultReplicationRecord.check` makes one in production.
package struct VaultArrival: Sendable, Equatable {
    package var entry: VaultEntry
    /// The plaintext exactly as received; what is stored and compared, never re-encoded.
    package var canonicalBytes: Data

    package var order: VaultOrder { VaultOrder(entry) }

    /// Equal when the received bytes are equal. Not the entry's `==`: a date that is not a number
    /// is never equal to itself, so value equality would call identical records different.
    package static func == (a: VaultArrival, b: VaultArrival) -> Bool {
        a.canonicalBytes == b.canonicalBytes
    }
}

extension VaultArrival: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String {
        "VaultArrival(id: \(entry.id.uuidString.lowercased()), version: \(entry.version))"
    }
    package var debugDescription: String { description }
    package var customMirror: Mirror {
        Mirror(
            self,
            children: ["id": entry.id.uuidString.lowercased(), "version": entry.version],
            displayStyle: .struct)
    }
}

// MARK: - Refusals

/// Why an arrival (or a deletion) is refused. The raw value is the log and audit reason.
package enum VaultArrivalRefusal: String, Error, Sendable, Codable, CaseIterable {
    case unauthenticated, malformedKind, senderUnknown, senderGuest, senderMayNotHold, senderMayNotAuthor, senderNoCapability
    case sealOpenFailed, oversize, undecodable, nonCanonical, kindMismatch, redated, lineageMismatch, clockOutOfBounds
    case unsigned, authorUnknown, authorKeyMissing, badSignature, stubForHolder, authorGuest, authorMayNotAuthor
    case clockNotAuthor, senderNotInDelivery, invalid, divergent
    case versionOutOfRange, versionJump
    /// (Review fixes 2026-11-13, item 5) The arriving record's author already has
    /// `VaultReplicator.maxPendingNewEntriesPerAuthor` new entries held here, unconfirmed.
    case tooManyHeld
}

// MARK: - Record

package enum VaultReplicationRecord {
    /// Row R1: the largest plaintext accepted (64 KiB).
    package static let maxPlaintextBytes = 65_536
    /// Row R7a: the largest version accepted (2^53).
    package static let maxVersion: UInt64 = 1 << 53
    /// Row O1a: the most an arrival's version may exceed the highest version held.
    package static let maxVersionStep: UInt64 = 65_536

    /// Milliseconds since 1970, rounded to the nearest. nil for a non-finite date or one outside
    /// `Int64`. Never the trapping `Int64(_:)`: the dates this converts arrive from the sender.
    package static func milliseconds(_ date: Date) -> Int64? {
        let scaled = (date.timeIntervalSince1970 * 1000).rounded()
        guard scaled.isFinite else { return nil }
        return Int64(exactly: scaled)
    }

    /// The date of a millisecond count.
    package static func date(milliseconds ms: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    /// Seals `canonicalBytes` (the bytes of `entry`, exactly as they will be stored) to one
    /// recipient: kind `vault-entry/<id>`, `updatedAt` the clock's millisecond, `lineage` the
    /// entry's, and the kind's UTF-8 as the box's additional data.
    package static func seal(
        canonicalBytes: Data, of entry: VaultEntry, to recipientSealingKey: Data
    ) throws -> SealedCredentialRecord {
        let kind = CredentialKind.vaultEntry(entry.id)
        let box = try SealedCredentialBox.seal(
            canonicalBytes, to: recipientSealingKey, additionalData: Data(kind.rawValue.utf8))
        return SealedCredentialRecord(
            kind: kind, updatedAt: date(milliseconds: entry.clock.ms), box: box,
            lineage: entry.lineage)
    }

    /// ``seal(canonicalBytes:of:to:)`` with the entry's canonical encoding.
    package static func seal(
        _ entry: VaultEntry, to recipientSealingKey: Data
    ) throws -> SealedCredentialRecord {
        let bytes = try VaultEntryCodec.encodeCanonical(entry)
        return try seal(canonicalBytes: bytes, of: entry, to: recipientSealingKey)
    }

    /// Table R, in order, on the opened plaintext of `record`. Does not verify the signature
    /// (table A) and does not run `VaultEntryCodec.validate` (row O5).
    package static func check(
        _ record: SealedCredentialRecord, plaintext: Data, nowMS: Int64
    ) -> Result<VaultArrival, VaultArrivalRefusal> {
        // R1, before anything parses the bytes.
        guard plaintext.count <= maxPlaintextBytes else { return .failure(.oversize) }

        // R2.
        let entry: VaultEntry
        do throws(VaultEntryDecodingError) {
            entry = try VaultEntryCodec.decode(plaintext)
        } catch {
            return .failure(.undecodable)
        }

        // R3: the bytes are the canonical encoding of what they decode to. This also refuses
        // nested keys this build does not know (decoding drops them, so the re-encoding differs).
        let reencoded: Data
        do throws(VaultEntryEncodingError) {
            reencoded = try VaultEntryCodec.encodeCanonical(entry)
        } catch {
            return .failure(.nonCanonical)
        }
        guard reencoded == plaintext else { return .failure(.nonCanonical) }

        // R4.
        guard let kindID = record.kind.vaultEntryID, kindID == entry.id else {
            return .failure(.kindMismatch)
        }

        // R5: compared as integer milliseconds; a date that does not convert refuses.
        guard let updatedMS = milliseconds(record.updatedAt), updatedMS == entry.clock.ms else {
            return .failure(.redated)
        }

        // R6.
        guard let recordLineage = record.lineage,
            let recordLineageMS = milliseconds(recordLineage),
            let entryLineageMS = milliseconds(entry.lineage),
            recordLineageMS == entryLineageMS
        else { return .failure(.lineageMismatch) }

        // R7.
        guard entry.clock.isWithinBounds(nowMS: nowMS) else { return .failure(.clockOutOfBounds) }

        // R7a.
        guard entry.version != 0, entry.version <= maxVersion else {
            return .failure(.versionOutOfRange)
        }

        return .success(VaultArrival(entry: entry, canonicalBytes: plaintext))
    }
}
