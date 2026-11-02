# CBOR byte-string fixtures (v1)

Byte-exact vectors for the two CBOR spellings of `Data`
(`hydrangea/Sources/HydrangeaProtocol/CBOR/CBOREncoder.swift`):

- **Integer array.** `Data`'s own `Codable` form is an unkeyed container of `UInt8`, which CBOR writes
  as an array (major 4) of unsigned integers (major 0). Each value from 0 to 23 costs one byte and
  each value above costs two. Every encoder writes this by default, and `protocol-abi` pins it.
- **Byte string.** A major-2 item, one byte per byte. `CBOREncoder(options: .dataAsByteString)` writes
  every `Data` this way. A host seals with it only toward a client whose `Hello` advertised
  `WireClientCapabilities.canReceiveByteStrings`. `CBORByteString` is a byte string under both
  spellings, because it is the per-field opt-in.

For sealed, uniformly distributed bytes, the integer array costs (24 × 1 + 232 × 2) / 256 = 1.906 bytes
per byte. Canary 1027 measured this ratio: lane frames of 5,331,818 wire bytes carried 2,796,879 sealed
bytes. The byte string costs 1.0.

`CBORDecoder` reads either spelling into any `Data`: at the top level, optional, in lists and
dictionaries, and nested. It also reads a byte string wherever the integer array would decode, so
`JSONValue` and `[UInt8]` see the same value from either one. The change is additive for receivers.
A sender may use the byte string only toward a peer that advertised it, because an older decoder
fails the whole frame on one.

Each vector has three files:

| File | Contents |
|---|---|
| `<name>.json` | The value both spellings carry, as one `ProtocolJSON` document: sorted keys, unescaped slashes, nil optionals omitted, `Data` as base64 |
| `<name>.integer-array.cbor.hex` | `CBOREncoder(wireDialect:)` with no options, as lowercase hex plus a newline |
| `<name>.byte-string.cbor.hex` | The same encoder with `.dataAsByteString` |

| Vector | Value | Dialect | `Data` values |
|---|---|---|---|
| `lane-frame` | `LaneFrame` with `sealedOps` (`00 17 18 7f 80 ff`) and `traceTail` (`7b 7d`) | v1 | 2 |
| `lane-frame-host-msg` | The same frame as `HostMsg.laneFrame`. The tag has no legacy spelling, so v1 and v2 agree | v1 | 2 |
| `blob-data` | `HydrangeaBlobData` with `blob` `00 17 18 7f 80 ff` | v1 | 1 |
| `shard-data-host-msg-v1` | That blob as `HostMsg.hydrangeaShardData`, `carbon*` spellings | v1 | 1 |
| `shard-data-host-msg-v2` | The same message, `hydrangea*` spellings | v2 | 1 |
| `mesh-roster` | `MeshRosterPush` with one `MeshMember` (`staticPublicKey`, `signingPublicKey`) and one tombstone | v1 | 2 |
| `nested-shapes` | `ByteShapes`, described below | v1 | 11 |
| `top-level-data` | A bare `Data`, `00 17 18 ff` | v1 | 1 |
| `byte-string-wrapper` | `CBORByteString` of `00 17 18 ff`, identical in both spellings | v1 | 0 |

`ByteShapes` is the corpus's own shape. It is a struct with synthesized `Codable`, and its keys are:

- `bytes`: `Data`
- `empty`: `Data`, empty
- `optional`: `Data?`, present
- `absent`: `Data?`, nil and therefore omitted
- `list`: `[Data]`
- `optionals`: `[Data?]`, with a nil encoded as CBOR null
- `byName`: `[String: Data]`
- `inner`: `Inner`
- `inners`: `[Inner]`

`Inner` has `bytes: Data` and `optional: Data?`.

`CBORByteStringCorpusTests` (HydrangeaProtocolTests) checks the following:

- Every file matches byte for byte.
- Both spellings decode back to the value.
- The byte-string spelling holds exactly one byte string per `Data`, plus one per `CBORByteString`.
- Spelling those byte strings as integer arrays gives the integer-array tree.
- The byte string is never longer.
- The file set is exactly these 27 files plus this README.

To regenerate after an intentional change, run this from the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_CBOR_BYTESTRING_FIXTURES=1 swift test --filter CBORByteStringCorpusTests
```

Review the diff as a wire change. These bytes change only for an intentional change to either
spelling. Never update them to make a failing test pass. Once a build that seals with
`.dataAsByteString` ships, `v1/` is frozen, and a change to either spelling starts `v2/`.
