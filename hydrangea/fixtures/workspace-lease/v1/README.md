# Workspace-lease fixtures (v1)

Byte-exact vectors for the cross-host workspace lease channel
(`hydrangea/Sources/HydrangeaProtocol/Workspace/WorkspaceLeaseMessages.swift`), platform plan C5
slice P1 (`hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md` §2.2 #5, §2.4). Lease traffic rides a live view
under the SDK namespace `org.hydrangea.workspace.lease`, not a `ClientMsg`/`HostMsg` kind, so
`protocol-abi` is untouched (270 files per tree); this corpus pins the namespace's own payloads.

Each file is one `ProtocolJSON` document (sorted keys, unescaped slashes, `deferredToDate` dates, nil
optionals and defaulted values omitted): the form a `viewOpen.params`, `viewInput.body` or
`viewFrames` body is parsed from. Bulk bytes (stdin, output) ride the frame's `blob` and are not part
of a body.

| File | Payload |
|---|---|
| `channel-params.json` | `WorkspaceLeaseChannelParams`, the `viewOpen.params` (`channelVersion`) |
| `input-offer.json` | `offer`: every field set, including a full spec, a worktree and an adoption |
| `input-exec.json` | `exec`: env, user, memory limit, stdin closed, lane cursor |
| `input-run.json` | `exec` with the optional P11 `run`: backend ID and portable start specification |
| `input-run-resume.json` | `exec` with `run`: native resume ID, model, effort, fixed approval rules, environment and fork |
| `input-stdin.json` | `stdin`: an offset with `eof` |
| `input-signal.json` | `signal` |
| `input-release.json` | `release` |
| `input-ack.json` | `ack`: one output position (the borrower's acknowledgement and liveness) |
| `event-grant.json` | `grant`: the grantor's hold, an emulated architecture, the guest worktree path |
| `event-refuse.json` | `refuse`: `capacity` with a detail |
| `event-output.json` | `output`: a stderr header (the `append`/`replace` frame body) |
| `event-exit.json` | `exit`: a write-back op, write-back pending, a parked path |
| `event-heartbeat.json` | `heartbeat`: the epoch and two live leases |
| `event-heartbeat-causal.json` | `heartbeat` from a grantor that stamps its write-back lanes (C5 P9): the optional `writeBackCausal` key, two stamps (the forward position the checkout applied, the write-back position before it). Added after `v1` froze its first 14 vectors; every one of those is byte-identical |
| `input-ack-trace.json` | `ack` carrying the owner's trace-ring acknowledgement (C5 §8.18): the additive optional `trace` key, two `{leaseID, through}` positions beside an output position. Added after `v1` froze; every earlier vector is byte-identical |
| `event-heartbeat-stdin.json` | `heartbeat` carrying the grantor's stdin positions (C5 §8.19): the additive optional `stdin` key, one closed and one open position (lease, exec, bytes applied in order, whether stdin closed). Added after `v1` froze |
| `event-grant-trace-through.json` | `grant` of an adopting lease (C5 §8.18): the additive optional `traceThrough`, the fenced lease's trace-ring position the grant promises. Added after `v1` froze |
| `event-trace.json` | `trace`: one minimal trace event (the `trace/v1` processExec minimum) |
| `event-revoke.json` | `revoke`: `fenced` with a detail |

`WorkspaceLeaseMessagesTests` (HydrangeaProtocolTests) checks every vector byte for byte, decodes it
back to the same value, pins the file set (these 20 plus this README), and round-trips each payload
through a `JSONValue` live-view body over CBOR. Regenerate after an intentional change from the
`hydrangea/` package root:

```sh
HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1 swift test --filter WorkspaceLeaseMessagesTests
```

Review the diff as a wire change. An additive key leaves these bytes alone (it is encoded only when
set) and gets its own round-trip test; a new message type is additive too, because both envelopes
keep an unknown `type` verbatim. Anything that breaks an existing field bumps
`WorkspaceLeaseChannel.currentVersion` and starts a `v2/` corpus; `v1/` is then frozen.
