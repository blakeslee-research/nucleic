import Foundation
import HydrangeaProtocol

// Authorship signatures (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.2 `authoredBy`,
// §6.1.1 item 3, §6.1.3 table A, §6.1.4 W2).
//
// An author signs, with its device identity's Ed25519 key, a domain followed by
// `VaultEntryCodec.signingPayload(entry)` (the canonical record without `authoredBy`). Two domains,
// each a distinct ASCII string ended by a NUL byte, so no byte string is valid under both:
//
// - `hydrangea-vault-entry-v1\0` for an entry a receiver may store;
// - `hydrangea-vault-withdrawal-v1\0` for a withdrawal stub, which no one stores or applies (row A5).
//
// The payload leaves out all of `authoredBy`, so the signature does not name its signer. Row A8
// (`clock.deviceID == authoredBy.deviceID`, with the clock inside the signed bytes) is what ties
// a record to the key that verified it.

extension VaultAuthorship {
    package enum Domain: String, Sendable, Codable {
        case entry, withdrawal
    }

    package static let entryDomain = Data("hydrangea-vault-entry-v1".utf8) + Data([0])
    package static let withdrawalDomain = Data("hydrangea-vault-withdrawal-v1".utf8) + Data([0])
    package static let signatureByteCount = 64
    /// The length of an Ed25519 public key.
    static let signingPublicKeyByteCount = 32

    static func domainBytes(_ domain: Domain) -> Data {
        switch domain {
        case .entry: entryDomain
        case .withdrawal: withdrawalDomain
        }
    }

    /// The domain's bytes followed by `VaultEntryCodec.signingPayload(entry)`.
    package static func signedBytes(
        for entry: VaultEntry, domain: Domain
    ) throws(VaultEntryEncodingError) -> Data {
        domainBytes(domain) + (try VaultEntryCodec.signingPayload(entry))
    }

    /// A copy of `entry` with `authoredBy = VaultAuthorship(deviceID: deviceID, signature:
    /// sign(signedBytes))`. `sign` is Ed25519 by the author's `DeviceIdentity.signingKey`; the
    /// caller makes `deviceID` and `entry.clock.deviceID` name that device (row A8).
    package static func sign(
        _ entry: VaultEntry, domain: Domain, deviceID: String,
        with sign: (Data) throws -> Data
    ) throws -> VaultEntry {
        let bytes = try signedBytes(for: entry, domain: domain)
        var signed = entry
        signed.authoredBy = VaultAuthorship(deviceID: deviceID, signature: try sign(bytes))
        return signed
    }

    /// The domain `entry.authoredBy` verifies under with `signingPublicKey`, the entry domain tried
    /// first. nil when neither verifies, when `authoredBy` is nil, when the key is not 32 bytes or
    /// the signature not 64, or when the payload cannot be encoded.
    package static func verifiedDomain(of entry: VaultEntry, signingPublicKey: Data) -> Domain? {
        guard let authorship = entry.authoredBy,
            authorship.signature.count == signatureByteCount,
            signingPublicKey.count == signingPublicKeyByteCount
        else { return nil }
        for domain in [Domain.entry, Domain.withdrawal] {
            guard let bytes = try? signedBytes(for: entry, domain: domain) else { return nil }
            if DeviceIdentity.verify(authorship.signature, of: bytes, publicKey: signingPublicKey) {
                return domain
            }
        }
        return nil
    }
}
