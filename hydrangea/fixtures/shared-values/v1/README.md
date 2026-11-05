# Shared-values fixtures (v1)

Byte-exact vectors for the shared preferences record and the `org.hydrangea.shared.values` live
view (`hydrangea/Sources/HydrangeaProtocol/Sync/SharedPreferences.swift`, `SharedPreferencesChannel`).
Track S, S2 (`hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md` §5): the owner's app preferences are
the same on every Mac. A record holds one Mac's shared preferences as a schema-blind map, each key a
value under the stamp it was written with. The view rides the SDK live-view mechanism under the
reserved `org.hydrangea.` prefix, following the retention-roots and project-settings precedents
(`hydrangea/fixtures/retention-roots/v1`, `hydrangea/fixtures/project-settings/v1`). It does not use
a `ClientMsg`/`HostMsg` kind, so `protocol-abi` is untouched. This corpus pins the namespace's own
payloads. The per-key entry (`value`, `ms`, `counter`, `device`, `incarnation`) is the one the
project-settings corpus pins, shared with it as a type.

Each file is one `ProtocolJSON` document: sorted keys, unescaped slashes, and nil optionals omitted.
`page-blob.json` is the bytes of an `append` frame's `blob`. Every other file is the form a
`viewOpen.params`, a `viewFrames` body, or a record is parsed from.

| File | Payload |
|---|---|
| `channel-params.json` | `SharedPreferencesParams`, the `viewOpen.params` |
| `frame-header.json` | `SharedPreferencesHeader`, the `replace` body that starts (or restarts) a snapshot: the record count and the digest of the records the pages carry |
| `frame-page.json` | `SharedPreferencesPage`, an `append` body: the page's offset in the snapshot |
| `page-blob.json` | An `append` blob: the page's records as a JSON array, in device order |
| `record-empty.json` | A record with no keys |
| `record-one-key.json` | One key under one stamp |
| `record-multi-key.json` | Several keys: a counter above zero, a number value, a bool, a `null` value (a reset key, which travels as a tombstone), and a clock-zero value (pre-existing state at bootstrap) |
| `record-unknown-key.json` | A newer peer's record, the input of the forward-compatibility case: a later `v`, an unknown record key, an unknown entry key, a preference this build has never heard of holding a nested value, and one entry too malformed to read |
| `record-unknown-key-read.json` | What a reader re-encodes that record to: the unknown keys dropped, the malformed entry dropped on its own, the unknown preference and its value kept |

## Record

```
{ v, device, values: { <key>: { value, ms, counter, device, incarnation } } }
```

- A record is one Mac's: `device` is the writer's device ID, and it is the record's key. A Mac
  publishes its own record and relays the records it holds of other Macs, each under the writers'
  original stamps, so a third Mac that missed the writer still converges. A Mac ignores a record
  naming itself: what it wrote it holds already.
- A key's stamp orders by `(ms, counter, device, incarnation)`. The later wall clock wins, a tie
  goes to the larger device ID, and then to the larger incarnation. A write that has seen another
  carries a clock past it, so skew cannot make an old write beat a newer one. A stamp more than a
  day ahead of the receiver's clock, or with a counter past `SharedStateClock.maxCounter`, is dropped.
- A clock-zero value (`ms` 0, `counter` 0) is pre-existing local state. It fills a key the receiver
  never set and never overrides one it has. Two Macs proposing different clock-zero values for a key
  nobody has stamped leave it unset on a Mac that holds none, until a stamped value arrives.
- `value` is a JSON string, number or bool; `null` resets the key (a tombstone, so the reset reaches
  the other Mac). The fold itself takes any JSON value.
- The receiver applies, per key, the newest stamp across every record it holds. The SDK never names
  a key: which are shared, which stay on one Mac, and which wait for a confirmation before they
  apply is the host's policy.
- Decoding ignores unknown keys, so an additive key from a newer build is harmless. A preference
  this build does not know stays in the map and is relayed, never applied or rewritten. An entry
  carrying a field this build lacks is left out of what it folds, so it is never relayed cut.

## Frames

A snapshot is one `replace` (the header) followed by `append` pages. The producer sends a fresh
snapshot behind a new `replace` when its records change or the mux asks for a resync; the consumer
discards what it held on every `replace`. The view never completes. A page is sized to a tenth of
the path's append cap (256 KiB local, 64 KiB relayed) and holds at most
`SharedPreferencesChannel.maxRecordsPerPage` records. A consumer drops a page out of order, past the
header's count, or after a header past `maxRecords`, and bounds each record to `maxKeysPerRecord`
keys of at most `maxKeyBytes` each and `maxStringValueBytes` per string.

The view is served only to a paired Mac: the producer looks the opener up by device ID and answers
`forbidden` for a phone, a cloud runner, or a device it does not know.

## Regenerating

`SharedPreferencesCorpusTests` (HydrangeaProtocolTests) checks every vector byte for byte, decodes
each back, and pins the file set (these nine plus this README). To regenerate after an intentional
change, run this from the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_SHARED_VALUES_FIXTURES=1 swift test --filter SharedPreferencesCorpusTests
```

Review the diff as a wire change. An additive key leaves these bytes alone, because it is encoded
only when set, and gets its own round-trip test. Anything that breaks an existing field bumps
`SharedPreferencesChannel.currentVersion` and starts a `v2/` corpus. `v1/` is then frozen.

The digest is `SharedPreferencesCodec.digest`: a lowercase hex SHA-256 over the line
`hydrangea-shared-values-v1\n`, followed by each record's `ProtocolJSON` encoding in device order,
each written as a netstring (`<utf8 length>:<value>,`).
