# Project-settings fixtures (v1)

Byte-exact vectors for the shared project settings record and the `org.hydrangea.project.settings`
live view (`hydrangea/Sources/HydrangeaProtocol/Sync/SharedProjectSettings.swift`,
`SharedProjectSettingsChannel`). Track S, S3 (`hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md` §6):
the owner's per-project settings are the same on every Mac. A record holds one repo's shared fields
as a schema-blind map, each field a value under the stamp it was written with. The view rides the
SDK live-view mechanism under the reserved `org.hydrangea.` prefix, following the retention-roots
precedent (`hydrangea/fixtures/retention-roots/v1`). It does not use a `ClientMsg`/`HostMsg` kind, so
`protocol-abi` is untouched. This corpus pins the namespace's own payloads.

Each file is one `ProtocolJSON` document: sorted keys, unescaped slashes, and nil optionals omitted.
`page-blob.json` is the bytes of an `append` frame's `blob`. Every other file is the form a
`viewOpen.params`, a `viewFrames` body, or a record is parsed from.

| File | Payload |
|---|---|
| `channel-params.json` | `SharedProjectSettingsParams`, the `viewOpen.params` |
| `frame-header.json` | `SharedProjectSettingsHeader`, the `replace` body that starts (or restarts) a snapshot: the record count and the digest of the records the pages carry |
| `frame-page.json` | `SharedProjectSettingsPage`, an `append` body: the page's offset in the snapshot |
| `page-blob.json` | An `append` blob: the page's records as a JSON array, in key order |
| `record-empty.json` | A record with no fields, keyed by remote (`project.remote:<normalizedRemote>`) because no root commit is stated |
| `record-one-field.json` | One field under one stamp; keyed by root commit (`project.<rootCommitSHA>`) and carrying both identity facts |
| `record-multi-field.json` | Several fields: a counter above zero, two devices and incarnations, a number value, a `null` value (a cleared field, which travels as a tombstone), and a clock-zero value (pre-existing state at bootstrap) |
| `record-unknown-field.json` | A newer peer's record, the input of the forward-compatibility case: a later `v`, an unknown record key, an unknown entry key, a field this build has never heard of holding a nested value, and one entry too malformed to read |
| `record-unknown-field-read.json` | What a reader re-encodes that record to: the unknown keys dropped, the malformed entry dropped on its own, the unknown field and its value kept |

## Record

```
{ v, key, rootCommitSHA?, normalizedRemote?, fields: { <name>: { value, ms, counter, device, incarnation } } }
```

- `key` is `project.<rootCommitSHA>`, else `project.remote:<normalizedRemote>`. A record never
  re-keys: a repo that later states a root commit keeps the key it was first published under, and
  learns the new fact.
- A field's stamp orders by `(ms, counter, device, incarnation)`. The later wall clock wins, a tie
  goes to the larger device ID, and then to the larger incarnation. A write that has seen another
  carries a clock past it, so skew cannot make an old write beat a newer one.
- A clock-zero value (`ms` 0, `counter` 0) is pre-existing local state. It fills a field the
  receiver never set and never overrides one it has.
- `value` is a JSON string, number, bool, array or object; `null` clears the field.
- The receiver applies, per field, the newest stamp across every record whose identity matches a
  registered project (one agreeing fact and no disagreeing one). A record no project matches stays
  dormant. The SDK never names a field: which are shared, local-only, or held until confirmed is the
  host's policy.
- Decoding ignores unknown keys, so an additive key from a newer build is harmless. A field this
  build does not know stays in the map and is relayed, never applied or rewritten.

## Frames

A snapshot is one `replace` (the header) followed by `append` pages. The producer sends a fresh
snapshot behind a new `replace` when its records change or the mux asks for a resync; the consumer
discards what it held on every `replace`. The view never completes. A page is sized to a tenth of
the path's append cap (256 KiB local, 64 KiB relayed). A consumer drops a page out of order, past
the header's count, or after a header past `SharedProjectSettingsChannel.maxRecords`, and bounds
each record to `maxFieldsPerRecord` fields of at most `maxStringValueBytes` per string.

The view is served only to a paired Mac: the producer looks the opener up by device ID and answers
`forbidden` for a phone, a cloud runner, or a device it does not know.

## Regenerating

`SharedProjectSettingsCorpusTests` (HydrangeaProtocolTests) checks every vector byte for byte,
decodes each back, and pins the file set (these nine plus this README). To regenerate after an
intentional change, run this from the `hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_PROJECT_SETTINGS_FIXTURES=1 swift test --filter SharedProjectSettingsCorpusTests
```

Review the diff as a wire change. An additive key leaves these bytes alone, because it is encoded
only when set, and gets its own round-trip test. Anything that breaks an existing field bumps
`SharedProjectSettingsChannel.currentVersion` and starts a `v2/` corpus. `v1/` is then frozen.

The digest is `SharedProjectSettingsCodec.digest`: a lowercase hex SHA-256 over the line
`hydrangea-project-settings-v1\n`, followed by each record's `ProtocolJSON` encoding in key order,
each written as a netstring (`<utf8 length>:<value>,`).
