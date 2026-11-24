# Vault audit fixtures (v1)

Byte pins for `VaultAuditEvent` (`Sources/HydrangeaProtocol/Vault/VaultAuditEvent.swift`), the
payload of the `vault.audit` cast channel (`typeID` `hydrangea.vault.audit.v1`), and for the chain
rules of `AuditChainVerifier` (`Sources/HydrangeaProtocol/Audit/AuditChain.swift`). See the
credential vault plan, §6.1.4 (W3) and §6.1.6. `VaultAuditFixtureTests` checks every file here.
Use this corpus to check a non-Swift implementation of the canonical encoding, the hash chain and
the signature.

## The event

Each device that holds vault entries writes its own chain of events, one per vault outcome
(applied, held, refused, and so on). Fields:

- `origin`: the writing device's ID.
- `chainID`: 16 random bytes, new whenever the writer starts a new chain.
- `seq`: 1 for the first event of a chain, then +1 per event.
- `prevHash`: the hash of the event at `seq - 1`; 32 zero bytes at seq 1.
- `atMilliseconds`: milliseconds since 1970.
- `kind`: an open string. V2 writes `accepted`, `rotated`, `narrowed`, `held`, `heldSuperseded`,
  `confirmed`, `dismissed`, `refused`, `withdrawn`, `conflict`, `deleted`, `deletionRefused` and
  `chainStarted`. Any kind that starts with `fill` is a fill event (V3).
- Optional: `entryID` (a lowercase UUID), `entryVersion`, `labelDigest` (SHA-256 of the ASCII
  string `hydrangea-vault-label-v1`, a `0x00` byte, the entry's lowercase UUID in UTF-8, a `0x00`
  byte, then the label's UTF-8: salted with the entry ID so a dictionary of common labels cannot
  be matched across entries; the label itself is never written), `peerDeviceID`, `authorDeviceID`, `reason`,
  `fields` (policy field names), `requesterDeviceID`, `executorHostDeviceID`, `sessionID`.
- `signature`: an Ed25519 signature, 64 bytes.

An event never carries a secret, a username, a TOTP seed, an origin URL, a label, or anything
derived from them other than `labelDigest`.

**Canonical bytes** (`event-N.canonical.cbor.hex`) are a definite-length CBOR map of every field
except `signature`, produced by `CBOREncoder(wireDialect: .v1)`:

- Absent optional fields are left out of the map entirely.
- `fields` is sorted by UTF-8 bytes and has byte-identical duplicates removed. An empty list is
  left out, like an absent one. Event 2's input list is deliberately out of order and repeats an
  entry, so these files also pin the normalisation. Its wire form keeps the list as it was given.
- Map keys are ordered bytewise by their encoded form (RFC 8949 §4.2.1), which puts shorter keys
  first. For event 2 the order is `seq`, `kind`, `fields`, `origin`, `chainID`, `entryID`,
  `prevHash`, `labelDigest`, `entryVersion`, `peerDeviceID`, `atMilliseconds`, `authorDeviceID`.
- Byte fields (`chainID`, `prevHash`, `labelDigest`) are arrays of integers, which is `Data`'s
  `Codable` form.
- Integers use their shortest form. There are no floats and no tags.

**Hash** (`event-N.hash.hex`): SHA-256 of the canonical bytes. The next event's `prevHash` is this
hash. The signature is not hashed, so two signatures over the same canonical bytes are the same
event.

**Signature** (`event-N.signature.hex`): Ed25519 over the ASCII string `hydrangea-vault-audit-v1`,
then one `0x00` byte, then the canonical bytes. It is made with the writing device's signing key,
and the verifier checks it against that device's pinned signing key.

**Wire form** (`*.cbor.hex`): the cast payload exactly as `encodedCastPayload()` writes it
(`CBOREncoder()`). It holds every field, including `signature`, and byte fields are integer
arrays. A receiver also accepts byte fields as CBOR byte strings.

**Caps.** An event that breaks any of these cannot be signed, hashed or verified, and is refused
on decode:

| Field | Cap |
|---|---|
| `origin`, `kind` | 1 to 128 UTF-8 bytes |
| every other string, when present | 1 to 128 UTF-8 bytes |
| `reason` | 1 to 64 UTF-8 bytes |
| `fields` | at most 16 entries, counted before duplicates are removed, each 1 to 128 bytes |
| `chainID` | exactly 16 bytes |
| `prevHash`, `labelDigest` | exactly 32 bytes |
| `entryID` | a lowercase canonical UUID |
| `seq` | at least 1 |
| `signature` | at most 64 bytes on decode; verification requires exactly 64 |
| canonical bytes | at most 3072 bytes |
| wire payload | at most 4096 bytes (the channel's cap), refused before it is parsed |

Before the payload is parsed, it is checked to contain only definite-length integers, strings,
arrays, maps, booleans and null, nested at most 4 deep. No length or count may exceed the bytes
that remain.

## Chain rules (what the verdicts mean)

The verifier keeps one state per `origin`:

- An event that fails its signature, or breaks a cap, is `rejected`. So is a seq-1 event whose
  `prevHash` is not 32 zero bytes.
- The first event seen for an origin sets its baseline, at any seq: `appended`.
- On the origin's current chain:
  - An event at `through + 1` whose `prevHash` is the head's hash is `appended`. Any held events
    that now follow are appended too.
  - An event at `through + 1` that does not link is a `fork`.
  - An event at or below `through` is a `duplicate` if its hash is the one remembered there, and
    a `fork` if it is not. Below the baseline, or below the 4096 hashes the verifier remembers,
    it is `rejected`.
  - An event above `through + 1` is held: `heldGap`. At most 1000 events are held per origin.
- On another chain:
  - An event on a chain the origin already left is `rejected`, so an old chain cannot be
    replayed to move the origin back.
  - A seq-1 event whose `atMilliseconds` is later than the head's is a `restart`: the origin
    moves to the new chain. A seq-1 event no later than the head is a `fork` (kept as evidence):
    the origin stays on its chain and the other chain counts as one it left.
  - Any other event is held as a gap of that chain.
- Every `fork` and `restart` is to be shown to the user, never folded silently.

## Files

| File | Contents |
|---|---|
| `writer.signing-public-key.hex` | The writer's Ed25519 public key (32 bytes). It comes from a fixed test seed, and the writer's device ID (`origin`) is derived from its fixed static key. |
| `event-1.*` | Seq 1, `chainStarted`. |
| `event-2.*` | Seq 2, `held`: an entry, a version, a label digest, a peer and author, and `fields` `[grantMode, bindings, grantMode]` (canonically `[bindings, grantMode]`). |
| `event-3.*` | Seq 3, `refused`, with reason `badSignature`. |
| `event-N.canonical.cbor.hex` | The canonical bytes. |
| `event-N.hash.hex` | Their SHA-256: the next event's `prevHash`. |
| `event-N.signature.hex` | The stored signature. **It is written once and never regenerated.** |
| `event-N.cbor.hex` | The wire form, with the stored signature. |
| `<case>.cbor.hex` | A case in wire form. |
| `<case>.verdict` | The verdict `AuditChainVerifier.ingest` gives that case after appending events 1 to 3 with the writer's key. A payload that does not decode is `rejected`. |
| `<case>.signature.hex` | For the three cases that are new, validly signed events: their stored signature, written once. |
| `fill-event.cbor.hex`, `fill-event.signature.hex` | A `fillRequested` event, seq 4 of the chain, naming a requester (`c` × 64) and an executor host (`d` × 64). |
| `fill-event.guest-verdicts.json` | `admitsGuest` for its requester (`true`), its executor host (`true`) and a third device (`e` × 64, `false`). |

The cases are:

| Case | What it is | Verdict |
|---|---|---|
| `changed-kind` | Event 2 with `kind` changed to `accepted`; the original signature is kept. | `rejected` |
| `changed-prev-hash` | Event 2 with `prevHash` changed; the original signature is kept. | `rejected` |
| `truncated-signature` | Event 3 with its signature cut to 63 bytes. | `rejected` |
| `oversized-fields` | Event 3 with 17 `fields` entries. It is refused on decode. | `rejected` |
| `skipped-seq` | A validly signed event at seq 5 on the same chain. | `heldGap` |
| `forked-seq` | A second, different, validly signed event at seq 2 that links to event 1. | `fork` |
| `restarted-chain` | A validly signed `chainStarted` at seq 1 on a new chain ID. | `restart` |

## Regenerating

From the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES=1 swift test --filter VaultAuditFixtureTests
```

The updater rebuilds every file from the fixed values in `VaultAuditFixtureTests`, except the
`*.signature.hex` files. It writes each of those only when the file does not exist. CryptoKit's
Ed25519 signatures are randomized, so re-signing would change the corpus on every run. Each
signature is therefore created once and afterwards only verified, and the updater fails if a
stored signature no longer verifies. The tamper cases are derived from the stored signed events
and keep their signatures, so they regenerate deterministically.

If an intentional change to the canonical encoding breaks a stored signature:

1. Delete the affected `*.signature.hex` files deliberately.
2. Run the updater again.
3. Review the diff as a wire change.

A change that is not additive starts a `v2/` corpus with a new signing domain.

## Fill events (V3)

Added by vault wave V3 (credential vault plan §6.2.4, Corpora, and §6.2.6). `VaultAuditFillEventTests`
checks these files. No file above changed, and the events above are untouched.

The five events form a chain of their own: a fresh `chainID` (the 16 bytes `e0` to `ef`), seq 1 to
5, `prevHash` of seq 1 the genesis value, signed with the same writer key as the events above. Each
fill event carries V2's top-level `requesterDeviceID` (`c` × 64), `executorHostDeviceID` (`d` × 64)
and `sessionID`. What V3 adds rides as tagged values in the existing `fields` list, never as new
top-level fields: `executor:<executor ID>`, `site:<digest>`, `field:<username|password|totp>`,
on breaker events, `key:<session|entry|device>` and, on an outcome written after the sealed box
was sent to the executor, `stage:released` (no event in this corpus carries it).

**Site digest.** `site:` is followed by the lowercase hex SHA-256 of the ASCII string
`hydrangea-vault-site-v1`, a `0x00` byte, the entry's lowercase UUID, a `0x00` byte, then the
attested top origin. It is salted with the entry ID like `labelDigest`, so the origin itself is
never written. `fill-filled.site-digest.txt` gives the inputs and the result.

**V2 verdict.** `AuditChainVerifier` built before V3 appends each event unchanged: every event uses
only top-level keys V2 knows, and its signature covers the `fields` values like any other value.
`fill-filled.v2-verdict.txt` records the verdict for the first event (`appended`).

| File | Contents |
|---|---|
| `fill-filled.*` | Seq 1, `filled`: `fields` `executor:`, `site:`, `field:password`, `field:username`, given out of order. |
| `fill-refused.*` | Seq 2, `fillRefused`, reason `originMismatch`, `fields` `executor:`. |
| `fill-approval-requested.*` | Seq 3, `fillApprovalRequested`, `fields` `executor:`. |
| `breaker-tripped.*` | Seq 4, `breakerTripped`, reason `3`, `fields` `key:session`. |
| `held-rotation.*` | Seq 5, V2's `held` with reason `rotation` (table P3), entry version 6, a label digest, a peer and author, `fields` `bindings`. |
| `<event>.cbor.hex` | The wire form, with the stored signature. |
| `<event>.signature.hex` | The stored signature. **It is written once and never regenerated.** |
| `fill-filled.site-digest.txt` | The site digest rule, its inputs and its result. |
| `fill-filled.v2-verdict.txt` | V2's verdict for `fill-filled`: `appended`. |

These 12 files are written by a separate updater, which touches no other file:

```sh
HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES=1 swift test --filter VaultAuditFillEventTests
```
