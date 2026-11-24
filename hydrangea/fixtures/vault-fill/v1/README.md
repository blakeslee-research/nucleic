# vault-fill/v1

Byte-for-byte pins for the credential vault's fill view and the executor contract's signed formats
(`HydrangeaProtocol/Vault/VaultFillMessages.swift`; vault plan §6.2.4, §8 items 4, 7 and 10). Every payload is
CBOR written by `CBOREncoder(wireDialect: .v1)`; every byte field is a CBOR byte string; nil fields are left out;
no number is a float. Every fixed value (keys from fixed seeds, the nonce, the fingerprint, the times) is in
`VaultFillTesting` (`Tests/HydrangeaProtocolTests/VaultFillMessagesTests.swift`). Nothing here holds a secret: the
one box is sealed, and its plaintext is an obviously fake sentinel.

| File | What it pins |
|---|---|
| `host.signing-public-key.hex` | the hosting device's Ed25519 key (it signs the executor record) |
| `executor.signing-public-key.hex`, `executor.sealing-public-key.hex` | the executor's Ed25519 and X25519 public keys |
| `executor-record.cbor.hex`, `executor-record.signature.hex` | the record's canonical bytes (every field but `signature`) and its stored signature over `"hydrangea-vault-executor-v1\0"` + those bytes |
| `attestation.cbor.hex`, `attestation.signature.hex`, `attestation.digest.hex` | the attestation's canonical bytes, its stored signature over `"hydrangea-vault-attestation-v1\0"` + them, and their SHA-256 (the AAD's `<attestationDigest>`) |
| `fill-request.cbor.hex`, `fill-request.aad.txt` | a `VaultFillRequest` whose box holds a fake payload sealed to the executor's sealing key, and the AAD string it was sealed under (the nonce, the attestation digest, the entry, its version, the requested fields as a sorted set, and `submit`). The box is random, so the file is written once and afterwards only checked |
| `receipt-filled.*`, `receipt-refused.*` | a receipt's canonical bytes (`.cbor.hex`) and stored signature (`.signature.hex`) over `"hydrangea-vault-receipt-v1\0"` + them |
| `input-<case>.cbor.hex`, `output-<case>.cbor.hex` | one message per case of `VaultFillInput` and `VaultFillOutput`, as `encodedMessage()` writes it: one map with a text key `type` |
| `<tamper>.cbor.hex`, `<tamper>.verdict` | a message that must not be accepted, and its verdict (`rejected`) |

The tamper cases are `changed-origin` (the attested top origin), `changed-nonce`, `changed-fingerprint` and
`changed-host` (the record's host device), each keeping the stored signature, so verification fails;
`truncated-signature` (63 bytes); and `oversized` (a `refused` whose reason is 257 bytes, refused on decode).

## Regenerating

From the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_VAULT_FILL_FIXTURES=1 swift test --filter VaultFillFixtureTests
```

The updater rebuilds every file from the fixed values except every `*.signature.hex` and `fill-request.cbor.hex`,
which it writes only when the file does not exist: Ed25519 signatures and sealed boxes are randomized, so
remaking them would change the corpus on every run. Each is created once and afterwards only verified, and the
updater fails if a stored signature no longer verifies or the stored request no longer opens to the fixed
payload. The input, output and tamper cases are derived from the stored values and so regenerate
deterministically.

If an intentional change to a canonical encoding breaks a stored value:

1. Delete the affected stored files deliberately.
2. Run the updater again.
3. Review the diff as a wire change.

A change that is not additive starts a `v2/` corpus with new signing domains.
