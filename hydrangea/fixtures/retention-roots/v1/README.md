# Retention-roots fixtures (v1)

Byte-exact vectors for the retention roots channel
(`hydrangea/Sources/HydrangeaProtocol/Sync/HydrangeaMessages.swift`, `HydrangeaRetentionRootsChannel`).
Owner decision 2026-10-31: a head's retained restore roots left the head, and every root is still kept.
A host sends each head with at most its newest 64 roots, plus the full `retainedRestoreRootCount` and
`retainedRestoreRootsDigest` for a client that advertised `canPageHydrangeaRetentionRoots`. The full
list rides a live view under the SDK namespace `org.hydrangea.retention.roots`, following the
workspace-lease precedent (`hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md` §2.2). It does not use a
`ClientMsg`/`HostMsg` kind, so `protocol-abi` is untouched. This corpus pins the namespace's own
payloads.

Each file is one `ProtocolJSON` document: sorted keys, unescaped slashes, and nil optionals omitted.
`page-blob.json` is the bytes of an `append` frame's `blob`. Every other file is the form a
`viewOpen.params` or `viewFrames` body is parsed from.

| File | Payload |
|---|---|
| `channel-params.json` | `HydrangeaRetentionRootsParams`, the `viewOpen.params`: a session lane's head, with nothing held |
| `channel-params-have.json` | The same for a writer lane, with a held prefix (`haveCount`, `haveDigest`) the host skips when it agrees |
| `frame-header.json` | `HydrangeaRetentionRootsHeader`, the `replace` body that starts (or restarts) a view: count, digest, and the `[start, end)` range the pages carry |
| `frame-page.json` | `HydrangeaRetentionRootsPage`, an `append` body: the page's offset in the full list |
| `page-blob.json` | An `append` blob: the page's roots as a JSON array |
| `head-retention-bounded.json` | `HydrangeaHeadRetention` as a host bounds it: the tail plus the additive optional `retainedRestoreRootCount` and `retainedRestoreRootsDigest` |

`HydrangeaRetentionRootsWireTests` (HydrangeaMeshTests) checks every vector byte for byte, decodes
them back, pins the file set (these six plus this README), and round-trips a header through a
`JSONValue` live-view body over CBOR. To regenerate after an intentional change, run this from the
`hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_RETENTION_ROOTS_FIXTURES=1 swift test --filter HydrangeaRetentionRootsWireTests
```

Review the diff as a wire change. An additive key leaves these bytes alone, because it is encoded
only when set, and gets its own round-trip test. Anything that breaks an existing field bumps
`HydrangeaRetentionRootsChannel.currentVersion` and starts a `v2/` corpus. `v1/` is then frozen.

The digest is `HydrangeaRetentionRoots.digest`. It is a lowercase hex SHA-256 over the line
`hydrangea-retention-roots-v1\n`, followed by each root's `manifestID`, `ownerGeneration`,
`snapshotSeq` and `successorCheckpointManifestID` in order, each written as a netstring
(`<utf8 length>:<value>,`). Integers are written in decimal. `HydrangeaRetentionRootsStreamTests`
pins its golden value.
