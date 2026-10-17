# Trace fixtures

Byte-exact vectors for the `HydrangeaTrace` event model
(`hydrangea/Sources/HydrangeaProtocol/Trace/`), item C3 of the platform plan
(`hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md` §1.3). The trace is a storage format sealed into
`trace` shard streams, so its encoding is pinned like the protocol ABI, but in its own corpus:
`protocol-abi` is one vector per `ClientMsg`/`HostMsg` tag and is frozen.

Every line is one `ProtocolJSON` document (sorted keys, unescaped slashes, nil optionals omitted).
`v1/` holds:

| Files | What |
|---|---|
| `<type>.jsonl` (10) | One file per body type, two events each: every attribution field set, then the minimum |
| `segment-minimal.jsonl`, `segment-mixed.jsonl` | Whole segments: the `traceFormat` header line, then events. `mixed` carries every body type and a compaction record |
| `unknown-kinds.jsonl` | Hand-written lines a newer writer could produce: an unknown body type with every JSON value shape, and a known body whose enum values are all new. Both must re-encode byte for byte |
| `legacy-<case>-row.json`, `legacy-<case>-event.json` (10 pairs) | One legacy shell-event row in and the converted event out, per frozen `details` case label |

`HydrangeaTraceFixtureTests` (HydrangeaProtocolTests) checks the event, segment and unknown-kind
vectors byte-for-byte, decodes them back, and pins the file set (33 files).
`HydrangeaTraceLegacyRowTests` (HydrangeaTraceTests) checks the legacy pairs through the converter.
Regenerate after an intentional change from the `hydrangea/` package root:

```sh
NUCLEIC_UPDATE_TRACE_FIXTURES=1 swift test --no-parallel --filter 'HydrangeaTraceFixtureTests|HydrangeaTraceLegacyRowTests'
```

Review the diff as a storage-format change. An additive optional key leaves these bytes alone (it
encodes only when set) and gets its own round-trip test. A new body type, body field, attribution
field or enum value is additive too: an older reader keeps it verbatim. Anything that breaks an
existing field bumps `HydrangeaTraceFormat.current` and starts a `v2/` corpus; `v1/` is then frozen,
because a reader refuses a segment whose `traceFormat` is newer than it knows.
