import Foundation
import HydrangeaProtocol

// The executor contract (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "Executor-facing contract", §3.5, §8
// item 7 as revised 2026-11-10 after the V0 spike, §6.2.4 P4).
//
// An executor is the part that touches a real surface: it resolves the broker's target in its own registry, attests
// what it found, and, when handed one sealed box, sets the value into that one element and says what happened in a
// signed receipt. The broker decides (table B); the executor attests truthfully and is the last check before the set.
// The contract and the wire values (`VaultAttestation`, `VaultFillReceipt`, the AAD string) are SDK API; the broker, the
// registry and the conformance suite are written against exactly this.
//
// What an executor can and cannot attest is what V0 measured (docs/spikes/VAULT_V0_RESULTS.md): the role or subrole of
// the field, the origin chain from the web areas, the process identity, the foreground state and a fingerprint of the
// element. It cannot tell that a web framework took a set (read-back proves length and masking only), so the fill mode
// is chosen at attestation per application and is part of the attestation and the receipt, never inferred from a
// return code.

/// An executor of vault fills. A value type or an actor, `Sendable` either way: the registry holds it and a transport
/// calls it from any task.
///
/// Time. `VaultAttestation.atMilliseconds` and `VaultFillReceipt.atMilliseconds` are the executor host's clock and are
/// informational only. The broker measures an attestation's age itself, from when it sent `attest` to when the answer
/// arrived, so an executor host whose clock is wrong is neither refused nor favoured. An implementation must not rely
/// on the broker reading either field.
public protocol HydrangeaVaultExecutor: Sendable {
    /// The executor's record: identity, class, tier and public keys, with an empty signature. The hosting device
    /// signs it when it is registered (`VaultExecutorRegistry.register`), and the same value is returned on every read
    /// (its keys do not change while it is registered).
    ///
    /// Its `tier` is, in V3, the tier of the executor's registration, and nothing more: the broker compares that value
    /// with the grant's `minTier`. The plan's "plus the workspace's current state, read at decision time" (a tier that
    /// follows what the workspace is doing now) is wave V5's.
    var record: VaultExecutorRecord { get async }

    /// Resolves `request.target` in the executor's own registry, never trusting a description from the agent, reads the
    /// element and returns a signed attestation that names `request.nonce` and `request.executorID`. A target it cannot
    /// resolve is a `VaultExecutorError`. The attestation says what is there, whatever it is: refusing a field that is
    /// not secure, an origin that does not match or an app that is not verified is the broker's decision (table B, B5
    /// to B7), so the broker can audit and count it.
    ///
    /// `App.signatureValid` says that the running app's code signature verifies (it satisfies its designated
    /// requirement); an unsigned app, or one whose signature does not verify, is false. It says nothing about WHO signed:
    /// an ad-hoc signature (which names no identity) verifies too, so the broker does not rely on `signatureValid` alone
    /// for identity. It requires it, and then identifies the app by the allowlist (`VaultBrowserAllowlist`): a bundle
    /// ID with its team ID, or an Apple platform binary by its executable path. Whether the app is a browser the user
    /// allows is the BROKER's decision (table B, B6), made from `bundleID`, `teamID` and `executable`, never the
    /// executor's.
    ///
    /// On macOS `App.executable` MUST be the executable path of the attested process itself (as the kernel reports it
    /// for that pid, `proc_pidpath`; for Safari, which ships in a cryptex, that is
    /// `/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari`), never a path the page or the agent
    /// supplied: the allowlist admits Safari as an Apple platform binary by that path (`VaultBrowserAllowlist`).
    func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError>

    /// Opens `request.box` with its own sealing key and the AAD of §3.4 (`VaultFillRequest.additionalData`, built from
    /// the request's nonce, attestation digest, entry ID, version, `fields` and `submit`, exactly as RECEIVED: a relay
    /// that changed `fields` or `submit` makes the box fail to open), re-attests, requires the same element
    /// fingerprint and a passing result, sets only the requested `fields`, reads back, submits when asked, starts the
    /// watch, zeroes its buffers, and returns a signed receipt. A box that does not open, a nonce that was cancelled
    /// or used, an attestation it did not issue or an element that changed is a receipt that says so, with nothing set
    /// (`executorFailed` or `elementChanged`). Never throws or returns a secret, a seed, a filled value or key material
    /// in any field, error, log line or description.
    func fill(_ request: VaultFillRequest) async -> VaultFillReceipt

    /// Abandons the fill for `nonce`: a `fill` that arrives later for it, or is still waiting to start, sets nothing. An
    /// unknown nonce is ignored.
    func cancel(nonce: Data) async
}

/// An executor could not do what was asked (it could not resolve a target, sign, or answer). `reason` is a short code
/// or phrase and never a secret, a seed, a filled value or key material; the broker audits it only as `executorFailed`.
public struct VaultExecutorError: Error, Sendable, Equatable {
    public var reason: String

    public init(reason: String) {
        self.reason = reason
    }
}

/// An executor's key pair, generated where it runs: Ed25519 to sign attestations and receipts, X25519 to open sealed
/// boxes. The private halves never leave the value: they are not readable, not printed and not reflected.
///
/// `package`: a real executor (V5, V6) generates its keys in its own process and decides its own key type then. V5
/// raises the public shape (plan §6.2.4, "Beyond §8", item 4).
package struct VaultExecutorKeys: Sendable {
    private let identity: DeviceIdentity

    /// Fresh Ed25519 and X25519 keys.
    package init() {
        identity = DeviceIdentity()
    }

    /// The Ed25519 public key, 32 bytes: `VaultExecutorRecord.signingKey`.
    package var signingPublicKey: Data { identity.signingPublicKey }

    /// The X25519 public key, 32 bytes: `VaultExecutorRecord.sealingKey`.
    package var sealingPublicKey: Data { identity.staticPublicKey }

    /// An Ed25519 signature over `data`.
    package func sign(_ data: Data) throws -> Data {
        try identity.sign(data)
    }

    /// The box's plaintext, or nil for any failure: a box sealed to another key, a changed AAD, a tampered or
    /// malformed box. Never says which.
    package func open(_ box: SealedCredentialBox, additionalData: Data) -> Data? {
        try? box.open(with: identity.staticKey, additionalData: additionalData)
    }
}

extension VaultExecutorKeys: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    package var description: String { "VaultExecutorKeys(redacted)" }
    package var debugDescription: String { description }
    /// No children: neither `dump` nor a `Mirror` reaches the key bytes.
    package var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// How the plaintext inside `VaultFillRequest.box` is spelled: `VaultFillPayload.canonicalBytes()` (P1: the CBOR map,
/// `CBOREncoder(wireDialect: .v1)`, of the values that are set), read back by `VaultFillPayload(canonicalBytes:)`. A thin
/// wrapper so the broker that seals it, an executor that opens it and the conformance suite that plays the broker name
/// one place. `package`: it adds no SDK surface.
package enum VaultFillPayloadCoding {
    /// The plaintext to seal. The caller zeroes or drops its copy after sealing.
    package static func plaintext(of payload: VaultFillPayload) throws -> Data {
        try payload.canonicalBytes()
    }

    /// The payload in `plaintext`; nil when it is not a payload within the caps.
    package static func payload(from plaintext: Data) -> VaultFillPayload? {
        try? VaultFillPayload(canonicalBytes: plaintext)
    }
}
