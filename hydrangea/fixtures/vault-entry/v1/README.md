# vault-entry/v1

Byte-for-byte pins for the canonical credential vault entry
(`hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` §3.2, §8 item 10). One vault entry is one secret-store
item (service `hydrangea.vault`, account `hydrangea.vault.entry.<lowercase uuid>`) holding exactly these bytes.

Each `<case>.json` is the output of `VaultEntryCodec.encodeCanonical`: `ProtocolJSON` with sorted keys and
unescaped slashes, dates as seconds since 2001-01-01 (a JSON number), `Data` as base64, and no trailing
newline. Every secret, username and label here is fake.

| Case | What it pins |
|---|---|
| `web-login.json` | Every field: two web bindings (exact host; registrable domain with port and path), `ssoOrigins`, two deliveries, a standing grant with products, a time window, `notAfter`, a lease, `authoredBy` and one history item |
| `app-login-macos.json` | An app binding for macOS (`bundleID`, `teamID`), a per-use grant at tier C |
| `app-login-linux.json` | An app binding for Linux (`executable`, `atspiName`), `revealUsername` |
| `totp.json` | A `totpSeed` entry: `totp` with sha256 and 8 digits, the secret as `value`, a disabled grant |
| `unknown-kind.json` | A `kind` this build does not know, kept as written |
| `unknown-field.json` | Two top-level fields this build does not know, one holding an integer above 2^53, kept as written |
| `minimal.json` | Only what is required, every other field at its default |

## Rules the corpus holds to

- The secret is one key out of `password`, `token` and `value`.
- UUIDs are lowercase.
- `delivery` is sorted by `deviceID` and `ssoOrigins` lexically; `bindings` keep the order given.
- Optional fields are left out when absent (`username`, `totp`, `grantLease`, `authoredBy`, `limits.window`,
  `limits.notAfter`, `grant.products`, a web binding's `port`, `path` and a false `allowInsecure`).
  `bindings`, `ssoOrigins`, `delivery`, `history`, `limits` and `revealUsername` are always written.
- Top-level fields this build does not know are written back unchanged, so a record written (and, from V2,
  signed) by a later version survives a read-modify-write here. The signing payload is the same record
  without `authoredBy`.

## Regenerating

`unknown-kind` and `unknown-field` are written verbatim from hand-written text in
`Tests/HydrangeaVaultTests/VaultTestSupport.swift`, never from typed values. The other cases are encoded from
values built there. From the `hydrangea/` package root:

    HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES=1 swift test --filter VaultEntryFixtureTests

Without the variable the test checks that each file is exactly what the code produces, decodes, re-encodes
byte-identically and validates. Review any diff as a format change: changing an existing file breaks every
stored entry and every V2 signature, so anything but an addition starts `v2/`.

## Signed entries (V2)

Added by wave V2 (`hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` §6.1.6). Every file above stays
byte-identical. `VaultSignedEntryFixtureTests` checks these files and pins the whole directory listing (V1's
files and these, nothing else).

**Signature.** An author signs, with its device identity's Ed25519 key, a domain followed by the signing
payload: the canonical record without `authoredBy`. Two domains, each an ASCII string ended by one `0x00`
byte: `hydrangea-vault-entry-v1` for a record a receiver may store, and `hydrangea-vault-withdrawal-v1` for
a withdrawal stub, which no one stores or applies. The signature is 64 bytes, the key 32. The payload leaves
out `authoredBy`, device ID included, so a receiver also requires `clock.deviceID == authoredBy.deviceID`.

| File | What it pins |
|---|---|
| `author.signing-public-key.hex` | The author's Ed25519 public key (32 bytes, lowercase hex), from the fixed seed in `Tests/HydrangeaVaultTests/VaultArrivalTestSupport.swift` (Ed25519 seed bytes `0x20` to `0x3f`). The author's device ID is `device-fixture-a`, `web-login`'s clock device |
| `signed-web-login.json` | `web-login`'s values signed under the entry domain: the canonical bytes a receiver stores. **Its signature is written once and never regenerated** |
| `signed-web-login.signing-payload.json` | `VaultEntryCodec.signingPayload` of it: the bytes after the domain |
| `signed-<case>.json`, `signed-<case>.verdict` | `signed-web-login.json` with one field changed and the stored signature kept; each verdict is `rejected` |
| `withdrawal-stub.json` | The withdrawal stub for `device-fixture-b`: version 4, the next clock tick, the secret's value emptied under its field, `username` and `history` cleared, `delivery` without `device-fixture-b`, signed under the withdrawal domain. **Its signature is written once and never regenerated** |
| `withdrawal-stub.verdict` | `entry: rejected` (it does not verify under the entry domain, and a device in its delivery refuses it) and `withdrawal: verified` |

The tamper cases are `widened-binding` (the exact-host binding relaxed to its registrable domain),
`raised-version`, `changed-secret`, `changed-delivery` (a device added with `autoAccept`),
`added-unknown-field`, `changed-author` (`authoredBy.deviceID` names `device-fixture-b`: the original key still
verifies the payload, but `device-fixture-b`'s key does not, and the clock does not name it) and
`truncated-signature` (63 bytes).

### Regenerating the signed files

From the `hydrangea/` package root:

    HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES=1 swift test --filter VaultSignedEntryFixtureTests

CryptoKit's Ed25519 signatures are randomized, so the updater writes `signed-web-login.json` and
`withdrawal-stub.json` only when the file does not exist. Afterwards it only checks them: it rebuilds their
unsigned content from the fixed values, compares it with the stored file minus its signature, and fails when
a stored signature no longer verifies. Every other file is derived deterministically, the tamper files from
the stored signed file. A deliberate format change deletes the two signed files, reruns the updater, and is
reviewed as a wire change; a change that is not additive starts `v2/` with new domains.

## A daemon's rotation (V3)

Added by wave V3 (`hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` §6.2.4, Corpora; owner decision t,
table P3 of §6.2.3). Every file above stays byte-identical. `VaultSignedEntryFixtureTests` pins the three new
names in its directory listing, and `VaultDaemonRotationFixtureTests` (`Tests/HydrangeaVaultTests/VaultRotationHoldTests.swift`)
checks them.

| File | What it pins |
|---|---|
| `daemon.signing-public-key.hex` | The daemon's Ed25519 public key (32 bytes, lowercase hex), from the fixed seed in `VaultArrivalFixture.corpusDaemon` (Ed25519 seed bytes `0x60` to `0x7f`). Its device ID is `device-fixture-d`, pinned by receivers as a member of kind `headless` |
| `signed-rotation-daemon.json` | `web-login`'s values at version 4 with a new password and lineage, the clock ticked once on `device-fixture-d`, signed by the daemon under the entry domain. **Its signature is written once and never regenerated** |
| `signed-rotation-daemon.verdict` | `held: rotation`: at a holder of `signed-web-login.json` (`device-fixture-b`) the version rotates and its author is not a trusted Mac, so it is held for the rotation (table P3) and the active record keeps filling until a Mac confirms |

The updater writes each of the three files only when it does not exist and afterwards only checks them
against the fixed values, as it does for the other signed files.
