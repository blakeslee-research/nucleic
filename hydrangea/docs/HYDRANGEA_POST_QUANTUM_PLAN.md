# Hydrangea post-quantum transition: handover

Status: **handover, ready to implement.** Written 2026-12-08 for the main Hydrangea worker.
Owner decisions are in §2. The knowledge-graph entity is `PostQuantumTransition`.

## 1. Why now

In the first week of December 2026:

- **NSA advisory PP-26-4956, "Immediate Actions to Push Toward Post-Quantum"** (dated 1 Dec,
  published 2 Dec 2026). It tells National Security System owners and vendors to accelerate
  the move to post-quantum cryptography *immediately*. It cites undisclosed cryptanalytic
  results from frontier AI labs alongside the existing quantum threat. Its six actions include
  "Update software and firmware to enable PQC. Do not leave non-PQC defaults in place." On
  hybrid key exchange it points to IETF RFC 10024.
- **NSA / CISA / ONCD joint statement**, the same day. It says the new results "do not present
  an immediate and widespread threat" but urges industry to "expeditiously upgrade".
- **Joint statement from Amazon, Anthropic, Apple, Cloudflare, Google, Microsoft, OpenAI and
  Oracle** (2 Dec): move to the NIST PQC algorithms (FIPS 203 ML-KEM, FIPS 204 ML-DSA) "as soon
  as possible". It sets no deadline.
- **Cloudflare** (3 Dec, "Project Quantum Leap") moved its fully post-quantum target from 2029 to
  the end of 2027. On 1 Dec ("Post-quantum cryptography is still safe") it said deployed ML-KEM
  and ML-DSA are unaffected by the AI-assisted lattice results. Encryption comes first because of
  harvest-now-decrypt-later; authentication comes second, but sooner than previously planned.

CNSA 2.0 (ML-KEM-1024, ML-DSA-87, AES-256, SHA-384, no X25519 or EdDSA) binds only National
Security System acquisitions. We are not an NSS vendor. **The owner chose the NIST hybrid
target, not CNSA 2.0** (§2).

Sources: [NSA press release](https://www.nsa.gov/Press-Room/Press-Releases-Statements/Press-Release-View/Article/4662430/nsa-advises-immediate-transition-to-post-quantum-cryptography-to-protect-nation/),
[advisory PDF](https://media.defense.gov/2026/Dec/01/2004039413/-1/-1/0/CSA_Immediate_Actions_Push_Toward_PQC.PDF),
[Cloudflare: Project Quantum Leap](https://blog.cloudflare.com/project-quantum-leap/),
[CNBC on the joint statement](https://www.cnbc.com/2026/12/03/tech-microsoft-anthropic-quantum-crypto-nsa-warning.html),
[summary of the six actions and CNSA profile](https://dev.to/jamilxt/nsas-post-quantum-advisory-six-steps-and-one-catch-39hi).
The nsa.gov and defense.gov pages refuse automated fetches. The advisory wording above is taken
from secondary coverage, so check it against the PDF before quoting it externally.

## 2. Owner decisions (2026-12-08)

| # | Decision |
|---|----------|
| PQ-D1 | Target the **NIST hybrid**: X25519 + ML-KEM-768 on every key exchange. Keep ChaChaPoly, SHA-256 and the Ed25519 identities for this wave. Full CNSA 2.0 is explicitly out of scope. |
| PQ-D2 | **Raise NucleicRemote's iOS deployment target from 18.1 to 26.0**, so every phone does PQ through CryptoKit. No classical fallback on old iOS, and no vendored ML-KEM. |
| PQ-D3 | The main Hydrangea worker implements this from this document. |

## 3. Inventory (as of 0.10.31 / 1052)

| Use | Where | Today | Quantum status |
|-----|-------|-------|----------------|
| Mesh session (pairing) | `HydrangeaProtocol/Noise/NoiseHandshake.swift` | `Noise_XXpsk0_25519_ChaChaPoly_SHA256` | PSK (QR secret, 32 B) protects the pairing session itself. Exposed if the QR secret was captured. |
| Mesh session (reconnect) | same | `Noise_IK_25519_ChaChaPoly_SHA256` | **Exposed.** Classical DH only. This is every long-lived session: LAN, Tailnet, relay, punched, bridged. |
| Sealed credentials | `HydrangeaProtocol/Sync/SealedCredential.swift` and the recipients in `CredentialProvider`, `RunnerCredentialVault`, `HydrangeadCredentialDelegate`, iOS `PhoneCredentialVault` | X25519 + HKDF-SHA256 + ChaChaPoly (ECIES-shaped, `nucleic-sealed-credential-v1`) | **Exposed.** Boxes cross the relay, so a recorded box opens under a future break. |
| Relay enrollment PoP | `HydrangeaProtocol/Sync/RelayEnrollment.swift`, `cloud/nucleic-edge/src/relayEnroll.ts` | HMAC under X25519(static, Worker ephemeral) | Authentication only, with nothing to harvest. Low priority (§6). |
| Device and vault signatures | `DeviceIdentity.signingKey` (`SecureChannel.swift`), vault authorship, guest grants | Ed25519 | Authentication. A future break allows forgery, not decryption of the past. Later wave (§6). |
| At-rest shards | `HydrangeaCore/HydrangeaCrypto.swift` | AES-256-GCM, HKDF-SHA256, 256-bit project key | Fine (Grover leaves about 128-bit security). **But** project master keys travel inside Noise sessions, so the at-rest store is only as strong as the mesh handshake. |
| Mesh control-frame MACs | `MultipathFrameChannel` | HMAC keyed from the handshake hash | Inherits the handshake's strength. |
| Relay WebSocket TLS | URLSession (Darwin), NIOSSL (Linux) to Cloudflare | Cloudflare offers X25519MLKEM768 | Defence in depth only, since Noise runs inside. URLSession on iOS/macOS 26 offers the hybrid by default. Check whether NIOSSL's BoringSSL offers it on Linux, and enable it if not. |

The highest-value fix is the **IK reconnect handshake**: it protects every session and, through
key-bundle transfer, every project's at-rest data. Sealed credentials come second.

## 4. Already landed on this branch (`nucleic/sleek-glass-viper-idxp`, not yet committed)

A separate finding from the research: **GHSA-rch3-xxjq-365j** (critical, fixed only in
swift-crypto 5.1.2). On the BoringSSL backend (Linux, Windows), X25519 with a low-order peer key
returns an **all-zero shared secret**, where CryptoKit throws. We pin swift-crypto 3.15.1, which
is affected. A probe confirmed it returns all-zero for all 5 standard low-order points.

The fix is the advisory's documented mitigation:
`Curve25519.KeyAgreement.PrivateKey.checkedSharedSecret(with:)` in `NoisePrimitives.swift`
throws `LowOrderX25519PublicKey` on an all-zero result. `NoiseDH.agree`, `SealedCredentialBox`
seal and open, and `enrollmentPoP` all route through it. Tests are in
`Tests/HydrangeaProtocolTests/X25519LowOrderKeyTests.swift`. Wire bytes are unchanged.

Verification: the HydrangeaProtocolTests target compiles on Linux, and a standalone probe ran
the real `NoisePrimitives.swift` and `SealedCredential.swift` against swift-crypto 3.15.1 with
every check passing. **The full Linux and Darwin package suites have not been run.** A filtered
`swift test` on Linux needs a whole-package test build, which ran past 90 minutes.

**Invariant for this wave:** new X25519 code must call `checkedSharedSecret`, never
`sharedSecretFromKeyAgreement` directly. Worth a lint or grep tripwire.

## 5. Design

### 5.1 Dependencies (step 0, its own commit)

- **swift-crypto 3.15.1 → 4.x.** This is needed on Linux and Windows: 3.x has BoringSSL's
  ML-KEM but no Swift API. 4.0.0's "Update to WWDC25 release" mirrors the CryptoKit 26 surface
  (`MLKEM768`, `MLDSA65`, `XWingMLKEM768X25519`, and the HPKE PQ suites). **Verify against the
  4.x source before relying on it**, especially HPKE X-Wing on Linux. 5.x is blocked for now:
  `swift-certificates` and `swift-nio-extras` resolve swift-crypto `..<5.0.0` in our graph. 4.x
  renames `_CryptoExtras` to `CryptoExtras`, which hydrangea/Package.swift uses at lines 224 and
  237, and switches Foundation to FoundationEssentials. Expect import churn. 4.x is still
  affected by GHSA-rch3, so keep the §4 check.
- **iOS 26 floor** (PQ-D2): `ios/NucleicRemote/NucleicRemote.xcodeproj` (6 ×
  `IPHONEOS_DEPLOYMENT_TARGET = 18.1`), the root `Package.swift` platforms
  (`.iOS("18.1")`), and hydrangea/Package.swift if it declares iOS. macOS is already 27.
- The Linux scratch image needs the dev packages listed in the `ScratchContainerBuildGotchas`
  and `HydrangeaOSScratchImageMissingDevPackages` knowledge-graph entities.

### 5.2 Mesh handshake: Noise HFS with ML-KEM-768

Use the Noise **hybrid forward secrecy (`hfs`) modifier** (Noise extension "KEM-based hybrid
forward secrecy"). It adds the `e1` token (the initiator's KEM public key) and the `ekem1` token
(the responder encapsulates to `e1`, sends the ciphertext, and both sides `MixKey(ss)`). The DH
tokens already supply the classical half, so the KEM is **plain ML-KEM-768, not X-Wing**: X-Wing
would mix X25519 in twice.

```
Noise_XXpsk0hfs_25519+MLKEM768_ChaChaPoly_SHA256
  -> psk, e, e1
  <- e, ee, ekem1, s, es
  -> s, se

Noise_IKhfs_25519+MLKEM768_ChaChaPoly_SHA256
  <- s
  ...
  -> e, es, e1, s, ss
  <- e, ee, ekem1, se
```

- Check the token order against the HFS spec text, not this sketch. The rule: `e1` follows `e`
  in the same message, `ekem1` follows `ee`. `e1` (1,184 B) and the `ekem1` ciphertext
  (1,088 B) are `EncryptAndHash`ed once a key exists, like `s`, and carry +16 B tags then.
- In `NoiseHandshake.readMessage` the lengths are fixed per token (`e1` = 1184 or 1200,
  `ekem1` = 1088 or 1104). Add them beside the existing `s` 32/48 logic.
- With `psk` in XX, the existing `if pattern.usesPSK { mixKey(e) }` rule applies to `e` only,
  not to `e1`. Check this against the spec.
- **Prologue:** for the new patterns only, set prologue = the CBOR-encoded `HandshakePreamble`.
  The preamble is plaintext and unauthenticated today (`NoiseSession` passes no prologue). Binding
  it into `h` means tampering with the mode or capability makes the handshake fail. Don't change
  the classical patterns' prologue, because that would break deployed peers.
- `ML-KEM` keypairs are per-handshake (one-shot). Use the `OneTimePrivateKey` type where the
  backend has it. Never persist the KEM key or reuse it across handshakes.
- Handshake message 1 grows from about 96 B to about 1.3 KB. Check every handshake-path size cap:
  the `HandshakePreamble` cap of 4,096 B applies only to the preamble frame, but LAN, relay,
  RUDP-punch and bridge framing all carry handshake messages. The punch path (RUDP) is the one
  most likely to have a datagram-sized assumption.
- **Accepted limit:** HFS protects *session keys*, not identity hiding. A recorded IK message 1
  still exposes the initiator's static key to a future quantum adversary (which device
  connected, not what it said). Static-key authentication stays classical until §6.

### 5.3 Negotiation and downgrade protection

Old binaries must keep connecting during rollout, but an active attacker must not be able to
strip PQ from a pair that has done it before. A passive harvest-now recorder can't downgrade
anything; this is about active MITM only.

1. **Capability advertisement (reader-first).** Add an additive capability, e.g.
   `WireClientCapabilities.canNoiseHFS` (encoded only when true, like `canPageHydrangeaHeads`),
   and the matching host-side flag. Ship the *reader*, meaning the responder accepts the hfs
   patterns, one release before any initiator sends them. The pattern to follow is
   `HydrangeaCryptoFloor`'s reader-first rule.
2. **Preamble.** Add the new `HandshakeMode` cases (`pairHFS`, `reconnectHFS`) or a preamble
   field. Decide which by testing what an *old* host does with each. An unknown enum raw value
   fails CBOR decoding and closes the connection. That is acceptable only because of rule 3: the
   initiator never sends hfs to a host it hasn't seen advertise the capability.
3. **Initiator choice is driven by pinned state, never retry-on-failure.** Send hfs only when the
   paired-device record says the peer advertised `canNoiseHFS`. **Never fall back from a failed
   hfs attempt to classical within the same dial.** A fallback-on-failure loop is exactly the
   downgrade lever the NSA advisory's "do not leave non-PQC defaults" targets.
4. **Sticky per-peer bit.** After one successful hfs handshake with a peer, persist
   `requiresHFS = true` on both sides' paired-device records (`PairedDeviceStore` and its app
   twin). From then on, each side **refuses classical** from or to that peer. Clearing the bit
   takes an explicit re-pair.
5. **Pairing.** `PairingPayload` (the QR) gains an additive `hfs: true` flag so a new pairing
   between two current builds uses `XXpsk0hfs` from the first byte and sets the sticky bit at
   once. Only a flag goes in the QR, not a key, so QR density barely changes.
6. **Fleet floor (later, owner action).** Once every paired device has been seen advertising the
   capability, an owner action (mirroring `HydrangeaCryptoFloor`'s two conditions) makes the
   node refuse classical handshakes entirely. This is the "no non-PQC defaults" end state. Show
   it in Remote Access, e.g. "2 devices still use classical encryption", with the device names.

### 5.4 Sealed credentials v2

- Replace the bespoke ECIES with **RFC 9180 HPKE, base mode, X-Wing KEM**: CryptoKit's
  `HPKE.Ciphersuite` with `XWingMLKEM768X25519`, HKDF-SHA256 and an AEAD. Pick the X-Wing suite
  CryptoKit 26 and swift-crypto 4.x **both** expose, and pin it with a cross-backend vector.
  X-Wing is right here (unlike §5.2) because there is no separate DH.
- A new `SealedCredentialBox` version with an explicit version byte, and info and context
  `nucleic-sealed-credential-v2`. Keep the v1 *opener* indefinitely for boxes already at rest.
  Seal v1 only to recipients that haven't published a v2 key.
- Every sealing recipient publishes an X-Wing public key (1,216 B) alongside today's X25519 one:
  `CredentialProvider` and `RunnerCredentialVault` (Mac), `HydrangeadCredentialDelegate`
  (daemon), and `PhoneCredentialVault` (iOS, where the existing Secure Enclave wrap of the stored
  private key applies unchanged). Find every place the X25519 sealing public key is advertised
  (runner registration, guest grants, peer records) and add the new key there additively.
- Senders seal v2 whenever the recipient advertises a v2 key, and apply the sticky rule
  (§5.3-4) per recipient: once a v2 key is known, never seal v1 to that recipient again.

### 5.5 Fixtures and tripwires

- `fixtures/protocol-abi/` and `tools/hydrangea-convergence/check.py` must stay byte-identical
  for every existing message. New messages and fields get new fixture entries.
- Add **cross-backend vectors** for the hfs handshake (fixed ephemeral DH keys *and* fixed KEM
  seeds, using deterministic `MLKEM768` key generation from a seed where the API allows it) and
  for HPKE v2. Run them on Darwin (CryptoKit) and Linux (swift-crypto). This mirrors how the
  current Noise vectors pin both backends (CLOUD_RUNTIME §3.1).
- Interop matrix test on real nodes: old↔new, new↔new, new↔new after the sticky bit is set
  with an attacker-forced classical preamble (must be refused), and pairing with and without the
  QR flag.

## 6. Out of scope for this wave (record, don't build)

- **ML-DSA for identities** (Ed25519 → hybrid Ed25519 + ML-DSA-65 for `DeviceIdentity`,
  vault authorship and guest grants). Per Cloudflare's 3 Dec post, authentication is the next
  priority after encryption. It needs its own plan: signature sizes (3,309 B), fixture churn in
  `vault-entry`, `vault-audit` and `guest-grant`, and pinning.
- **Static-key PQ authentication / identity hiding** (PQNoise-style KEM patterns replacing `es`
  and `se`).
- **Relay enrollment PoP**: authentication only, with a TS Worker on the other end. Revisit
  alongside ML-DSA.
- **CNSA 2.0**: the owner declined (PQ-D1).
- **swift-crypto 5.x**: blocked by the `..<5.0.0` caps (§5.1). Moving would also pick up the
  upstream GHSA-rch3 fix.

## 7. Suggested order

1. Commit the §4 low-order-key fix. It is independent and wire-neutral.
2. Step 0 dependencies: swift-crypto 4.x and the iOS 26 floor. Get Linux and Darwin green.
3. The hfs reader: responder accepts both hfs patterns; capability advertised; vectors and fixtures.
4. The hfs writer: initiators send hfs to peers known to be capable; sticky bit; QR flag; UI count.
5. Sealed credentials v2: publish keys, then seal v2.
6. Owner soak across Mac ↔ Mac, Mac ↔ iPhone, Mac ↔ Linux daemon and relay, punched and bridged
   paths, then decide on the fleet floor.

## 8. Open questions for the worker

1. Does swift-crypto 4.x expose HPKE with an X-Wing KEM on Linux, with byte-identical output to
   CryptoKit 26? If not, either build HPKE v2 from `XWingMLKEM768X25519` encapsulate plus HKDF
   plus AEAD by hand (following RFC 9180), or defer §5.4.
2. Do any handshake transports (RUDP punch, bridge) cap handshake frames below about 1.4 KB?
3. Should the hfs mode be a new `HandshakeMode` case or a preamble field? Decide by testing an
   old host binary against each (§5.3-2).
4. Does NIOSSL on Linux offer X25519MLKEM768 to the Cloudflare relay by default?
