# Guest grant fixtures (v1)

Byte pins for `GuestGrant` (`Sources/HydrangeaProtocol/Sync/GuestGrant.swift`), the signed record
of what a guest device may do (node tenancy plan §3.3, §6 item 3). `GuestGrantFixtureTests` checks
every file here. Use this corpus to check a non-Swift implementation of the canonical encoding and
the signature.

## The record

A grant issued by a member device to a guest:

- `deviceID`: the guest's device ID.
- `grants`: an open string set. Known values: `mesh.view`, `mesh.dispatch`, `mesh.runner` and
  `credentials.receive`. Their scope floors are `view`, `control`, `control` and `approve`.
- `projects`: project identities, or `all` for every project.
- `kinds`: credential kinds, used with `credentials.receive`.
- `revision`: an unsigned integer. A strictly higher revision for the same guest replaces a
  lower one.
- `grantedBy`: the issuing member's device ID.
- `grantedAtMilliseconds`: milliseconds since 1970.
- `signature`: an Ed25519 signature.

**Canonical bytes** (`grant.canonical.cbor.hex`) are a definite-length CBOR map of the seven
fields other than `signature`. Each of the three lists is sorted by UTF-8 bytes and has
byte-identical duplicates removed. Map keys are ordered bytewise by their encoded form (RFC 8949
§4.2.1), which gives this order:

1. `kinds`
2. `grants`
3. `deviceID`
4. `projects`
5. `revision`
6. `grantedBy`
7. `grantedAtMilliseconds`

Integers use their shortest form, and there are no tags or floats.

**Signature:** Ed25519 over the ASCII string `hydrangea-guest-grant-v1`, then one `0x00` byte,
then the canonical bytes. The verifier checks it against the pinned signing key of `grantedBy`.

**Caps:** a record that breaks any of these is refused on decode, and verification fails.

| Field | Cap |
|---|---|
| `grants` | at most 16 entries |
| `projects` | at most 128 entries |
| `kinds` | at most 64 entries |
| each list entry | 1 to 256 UTF-8 bytes |
| `deviceID`, `grantedBy` | 1 to 128 UTF-8 bytes each |
| `signature` | at most 64 bytes on decode; verification requires exactly 64 |
| canonical encoding | at most 16 KiB |

List lengths are counted before duplicates are removed.

## Files

| File | Contents |
|---|---|
| `granter.signing-public-key.hex` | The granter's Ed25519 public key (32 bytes). It comes from a fixed test seed. |
| `grant.canonical.cbor.hex` | The canonical bytes, which are what gets signed (after the domain). |
| `grant.signature.hex` | The stored 64-byte signature. **It is written once and never regenerated** (see below). |
| `grant.json` | The signed grant as `ProtocolJSON`: sorted keys, and the signature in base64. |
| `grant.cbor.hex` | The signed grant in its wire form: `CBOREncoder(wireDialect: .v1)`, with the signature as an integer array. |
| `<case>.cbor.hex` | The signed grant with one field tampered and the original signature kept, in the same wire form. |
| `<case>.verdict` | The expected verdict for that case when verified with the granter's key: `rejected`. |

The tamper cases are:

- `widened-kinds`: a credential kind is added.
- `added-grant`: `mesh.runner` is added.
- `changed-device-id`: the grant is moved to another guest.
- `changed-granted-by`: a different issuer is claimed.
- `raised-revision`: the revision is incremented.
- `truncated-signature`: the signature is cut to 63 bytes.

The test inputs deliberately have out-of-order lists and a duplicate `mesh.dispatch`, so these
files also pin the normalization.

## Regenerating

From the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_GUEST_GRANT_FIXTURES=1 swift test --filter GuestGrantFixtureTests
```

The updater rewrites every file from the fixed seeds, with one exception: it writes
`grant.signature.hex` only when that file does not exist. CryptoKit's Ed25519 signatures are
randomized, so re-signing on Darwin would change the corpus on every run. The signature is
therefore created once and afterwards only verified. The updater fails if the stored signature
no longer verifies. If that happens after an intentional change to the canonical encoding,
delete `grant.signature.hex` deliberately, run the updater again, and review the diff as a wire
change. A change that is not additive starts a `v2/` corpus with a new signing domain.
