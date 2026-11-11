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
