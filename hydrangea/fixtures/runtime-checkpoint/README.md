# Runtime checkpoint fixtures

Byte-exact vectors for `AgentStepCheckpoint` (`hydrangea/Sources/HydrangeaProtocol/AgentStepCheckpoint.swift`),
the step-boundary checkpoint of platform plan A4 (`hydrangea/docs/HYDRANGEA_RUNTIME_PORT.md` §4.3).
It travels on the transfer wire (B2), so its encoding is pinned like the protocol ABI, but in its
own corpus: `protocol-abi` is one vector per `ClientMsg`/`HostMsg` tag and its v2 is frozen.

`v1/` holds one `ProtocolJSON` document (sorted keys, `deferredToDate` dates) per variant:

| File | Variant |
|---|---|
| `minimal.json` | Claude, no pending work, every optional field nil |
| `claude-defer.json` | Claude, a pending tool call (the `defer`red `tool_use`), every field set |
| `codex-output.json` | Codex app-server, paused after a durable `function_call_output`, no pending call |
| `with-approvals.json` | Claude, a pending tool call plus two outstanding approvals |

`AgentStepCheckpointFixtureTests` (HydrangeaProtocolTests) checks every vector byte-for-byte,
decodes it back to the same value, and pins the file set. Regenerate after an intentional schema
change from the `hydrangea/` package root:

```sh
NUCLEIC_UPDATE_RUNTIME_CHECKPOINT=1 swift test --filter AgentStepCheckpointFixtureTests
```

Review the diff as a wire change. An additive optional key leaves these bytes alone (it encodes
only when set) and gets its own round-trip test. Anything else bumps
`AgentStepCheckpoint.currentVersion` and starts a `v2/` corpus; `v1/` is then frozen, because a
decoder refuses a checkpoint whose version is newer than it knows.
