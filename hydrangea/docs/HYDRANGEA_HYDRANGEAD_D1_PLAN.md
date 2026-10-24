# Hydrangea D1: `hydrangead`

Status: IN PROGRESS, 2026-10-20. The plan was PROPOSED and slice 1 built on 2026-10-16 (committed
in fb553c68a). Slices 2 and 3 were built the same day, uncommitted, Linux only (3 is the
host-kernel rung; the old "plugins run" slice is now 4). Slice 7 (packaging) was built on
2026-10-17, committed in d1095f98f, Linux only. Slice 4a (plugins linked) was built on 2026-10-18
(fdb386d96) and slice 4b (plugins run) on 2026-10-20 (committed in 1e31334f2), Linux only. Slice 5
(a stored key into every run, durable sessions, session observation, rung-2 placement; §3.14) was built
the same day, uncommitted, Linux only. Slice 5b (provider login and OAuth refresh: the daemon's
credential store for the OAuth kinds, refresh before a run and on a timer, `hydrangead login`, the
`--check` credentials report; §3.17) was built on 2026-10-21, uncommitted, Linux only. Item D1 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-d-daemon-and-platform-third-priority).

Inputs, all owner decisions already taken:

- 2026-10-08: the SDK gets an agent-runtime port with the backends as plugins, so `hydrangead` runs
  agents with no host-app process (supersedes SDK_DESIGN §5.10's companion executor).
- 2026-10-09 (A2): backends register in a registry keyed by the closed `BackendID` enum, with no
  wire change; a backend this build does not link reports "not installed on this host". Provider
  login and OAuth refresh move as part of D1 (optional for A2). D1 waits for C1.
- 2026-10-09 (tool endpoint): **the SDK owns the generic MCP server core** (transport, session
  binding, auth tokens, tool registry, approval round-trip) so a host runs a plugin backend with no
  MCP code of its own; **approvals are the only SDK-provided tool**; every other tool is
  host-registered; the server move is part of D1. A2 designed the lease contract so an SDK server
  implements it later with no plugin change ([A2 plan](HYDRANGEA_PLUGINS_A2_PLAN.md) decision 1,
  §2.3).
- 2026-10-14 (C1 §9): `hydrangead` may start after D5 + L3, shell-only until L2.
- 2026-10-16 (A2 P9 / D1): a host without a plugin reports `notInstalled(backendID)` from the
  registry. No "unavailable backend" stub type is generated, and `AgentBackend.id` stays static.
- [SDK_DESIGN §4](HYDRANGEA_SDK_DESIGN.md#4-daemon-readiness): the local control endpoint is "the
  SDK surface, serialized", with its own compatibility version and fixtures, authenticated by peer
  credentials.

## 1. What D1 delivers

An executable in the SDK package that links the node, the runtime port and its plugins, the
workspaces and the trace, and runs agents on a Linux (later any) host with no host app:

1. The SDK tool-endpoint server (`HydrangeaToolServer`), which an embedding app can later adopt in
   place of its own server core.
2. `hydrangead` itself: its `WorkspaceHost`, its `HydrangeaRuntimeHost`, its plugin registry, a
   headless node, a configuration file and `--check`.
3. A local control endpoint (versioned, with fixtures, peer-credential auth).
4. Provider login and OAuth refresh in the SDK (A2 P10), so a headless host can hold credentials.
5. systemd and launchd units, headless pairing by code, and a `.deb` in the hydrangeaOS apt repo.

D2 (retire the old daemon, migrate its stores, switch the runner image) and D3 (SDK Phases 10, 12,
13) follow.

## 2. Slices

| Slice | Content | Status |
|---|---|---|
| **1** | SDK tool server core; `hydrangead` shell-only skeleton (WorkspaceHost, binder, adapter, registry, node, config, `--check`, control v0) | built 2026-10-16, committed fb553c68a, Linux green |
| **2** | Control endpoint v1: the SDK surface over the CBOR envelope, its own version and corpus, `SO_PEERCRED`/`LOCAL_PEERCRED` auth; node control scope (pairing approvals, input, starts) | built 2026-10-16, uncommitted, Linux green (§3.5) |
| **3** | The host-kernel rung (K2's engine in the daemon): rung-2 `--check`, the container exec provider over `HostKernelContainerEngine`, a daemon-owned gate coordinator, relayed sockets bound before start, the cap on unavailable sessions, a `posix_spawn` host launcher | built 2026-10-16, uncommitted, Linux green (§3.7) |
| **4a** | Plugins linked: `HydrangeadPluginRegistry` on the SDK's `AgentPluginRegistry` with the four plugin manifests (no backend constructors), the `--check` plugin report, the control start path's `notInstalled` text, the LAN port rooted with the node (finding 22) | built 2026-10-18, committed in fdb386d96, Linux green; Darwin not run (§3.11) |
| **4b** | Plugins run (host side): the daemon's `BackendHostFactory`, the four plugins linked with per-session constructors, the session controller's installed arm (start, queued follow-ups by resume, interrupt, stop) streaming `AgentEvent`s over control v1 (one additive verb, `sessionEvents`), approvals on the existing verbs | built 2026-10-20, committed in 1e31334f2, Linux green; Darwin not run (§3.12, §3.13). The container placement on rung 2 and sessions on the node's observation surface, left from the original 4b, are in slice 5 |
| **5** | Credentials and what 4b left: a stored provider key into every run (host or container, first turn or resumed) through the kit's credential port; sessions persisted under the node's rooted persistence and resumable after a restart; the node's session summaries, snapshot and transcript; rung-2 container placement for sessions. **Not yet:** the node's credential delegate on a daemon store | built 2026-10-20 (the stored-key half), uncommitted, Linux green incl. a real-crun session exec; Darwin not run (§3.14, §3.15); the login half is slice 5b |
| **5b** | Provider login and OAuth refresh (A2 P10 on the daemon): OAuth kinds stored as the provider's own credential file in the rooted secrets, served by the credential port (Claude's token in `CLAUDE_CODE_OAUTH_TOKEN`, a daemon-kept `CODEX_HOME`/`GROK_HOME`), refreshed through each plugin's `AgentLoginFlow.refresh` before a run and on a timer, a rejected refresh token marked `needsLogin`, `hydrangead login <provider>` (paste flow, no browser on the host), the `--check` credentials section. **Not yet:** a Codex or Grok login inside a session container; the node's credential delegate on this store | built 2026-10-21, uncommitted, Linux green incl. a real-binary login and refresh against a fake token server; Darwin not run (§3.17) |
| 6 | Host tools: the platform tools (`host_exec`, monitors, scratch containers) as SDK host tools registered on the server, once A2 P11 moves the process host | todo, waits for A2 P11 |
| **7** | Packaging: the node's persistence rooted at `stateDirectory`, a systemd unit and rung-2 drop-in, a launchd plist, `hydrangead pair --open/--code`, the `.deb` | built 2026-10-17, committed in d1095f98f, Linux green; Darwin and a running systemd not run (§3.9) |

L2's microVM engine needs no slice of its own: when it lands, the daemon fills `LinuxHostEngines.microVM`
the way slice 3 fills `hostKernel`, behind the same container provider.

Slices 2, 5 and 7 are independent of A2 and C1 progress; 4 and 6 follow those items.

## 3. Slice 1 as built (2026-10-16)

### 3.1 `HydrangeaToolServer` (new SDK target)

Depends on `HydrangeaRuntime`, `HydrangeaWorkspaces`, `HydrangeaProtocol`, `HydrangeaPluginKit` (its
NIO `ControlSocketServer`, which the kit already notes the host endpoint would reuse) and `NIOCore`.
No product vocabulary: the MCP server name, token env var and implementation name are a host-supplied
`ToolServerIdentity`.

- **`ToolEndpointServer`** (actor) implements `HydrangeaToolEndpointPort` and is its own
  `ToolEndpointServerHandle`.
  - *Transport.* Streamable-HTTP MCP on any number of listeners: one loopback TCP listener bound on
    the first host-placed lease, and Unix sockets added by the host (`listen(unixSocketPath:)`) or
    by a workspace binder. Every listener serves every lease; the bearer token picks it.
  - *Session binding.* `lease` binds a fresh token (injectable `tokenSource`) to the request's
    session, backend and placement, the plugin's callbacks, and a snapshot of the host tools offered
    to it. `release` revokes it and cancels its in-flight calls on every listener; `endSession`
    revokes every lease of a session.
  - *Placements.* `.host`: loopback URL. `.container`: the guest bridge port from the configuration
    (`guestBridgePort`; none = refused). `.vm`: refused, as the app does (exec-only until L2/D6).
  - *Routes.* `POST /mcp` (initialize, ping, tools/list, tools/call, notifications 202), `POST
    /pre-tool-use` (the plugin's `preToolUse`), `POST /shell-event` (`shellObserved`,
    fire-and-forget). An unknown token gets 401 everywhere (fail-closed for the hook programs); a
    token with only hook routes has no `/mcp` surface. A `tools/call` from an SSE-capable client is
    streamed: head at once, `: keepalive` comments while it blocks, then one `data:` event.
- **Tools.** `HostTool` (name, description, input schema, `approvalGated`, `replacesNative`,
  `longRunning`, `risk`, an `offered(request)` predicate, the handler) and `HostToolRegistry` the host
  fills; `approve` is reserved. The permission prompt `approve` is the only SDK tool, served only when
  the plugin hands a `permissionPrompt` callback.
- **Approval round-trip.** `InMemoryApprovalBroker` (first responder wins, `cancelOutstanding`,
  request observers); `ToolServerApprovals.permissionPrompt(...)` builds a plugin's
  `permissionPrompt` callback over any broker and policy (auto mode via `shouldAutoApprove`,
  `cancelRun` support); `ToolServerApprovals.decide(...)` raises one card (cached decision first,
  `approvalRequested`/`approvalResolved` through `emit`). An approval-gated host tool runs only after
  `decide` allows it (an edited input replaces the arguments); with no broker configured it fails
  closed with `{"denied":true,...}`.
- **`ToolServerEndpointBinder`** implements `WorkspaceEndpointBinder`: a `.unixSocket` channel becomes
  a listener on the same server, held while any lease that bound it lives; `.tcp` is refused for now.
- **`ToolEndpointLeaseCoding`**: the lease's canonical JSON (version 1, sorted keys, absent optionals
  omitted) and its exact inverse; `JSONValue.prettyCanonical` is the corpus file format.

**Lease golden.** `hydrangea/fixtures/tool-endpoint-lease/v1/` pins three vectors
(`host-permission-prompt`, `container-hook-only`, `container-full`): the lease plus every plugin-kit
rendering of it (`codexHostServerArgs`, `codexArgs`, `grokSections`, `acpServers`). A host lease's
ephemeral port is written as `PORT`. A transcription test pins that a permission-prompt lease equals
the app endpoint's shape field for field (URL `http://127.0.0.1:<port>/mcp`, the canonical MCP
document, `approve` / `mcp__<name>__approve` ungated, `serverName`/`tokenEnvVar` as data). Regenerate
with `HYDRANGEA_UPDATE_TOOL_ENDPOINT_LEASE=1 swift test --filter ToolEndpointLeaseGoldenTests`.

No `ToolEndpoint.swift` change was needed: the port's defaulted requirements already cover what the
server implements.

### 3.2 `hydrangead` (new `HydrangeadCore` library + `hydrangead` executable)

- **Configuration** (JSON, version 1, every field but `version` optional): `hostName`, `hostID`
  (else generated once into `stateDirectory/host-id`), `stateDirectory`, `runtimeDirectory` (0700;
  `tools.sock` and `control.sock`), `workdir`, `naming` (`prefix`, `channelSuffix`,
  `nonReleaseSuffixes`; default prefix `hydrangea`), `policy` (`gateMode`, idle, done-reap grace,
  scratch retention, VM caps), `toolEndpoint` (`serverName` `hydrangea`, `tokenEnvVar`
  `HYDRANGEA_MCP_TOKEN`, `loopbackHost`, `socketName`), `node` (`kind` `cloud`, `transports` `[]`,
  `inboundPairingPolicy`, `traceEnabled`). Unknown versions and bad prefixes are refused.
- **`HydrangeadWorkspaceHost`** (`WorkspaceHost`): naming and policy from the configuration (policy
  replaceable on reload), a `HydrangeadWorkspaceDelegate` over the `HydrangeadSessionTable` (ranks
  only finished sessions' VMs, stalest first), no provisioner, no spawn-timeout source, a guest
  contract with nothing relayed, and **no gate** (`gateAttachment` is nil on the shell-only rung).
- **`LinuxHostProbe(engines: .none)`** feeds `--check`: the ladder report and the host profile (the
  host class offered, shell-only coverage, every other class unavailable with its reason).
- **`WorkspaceExecAdapter`** with only `HydrangeadHostLauncher` (Foundation `Process`, line-framed
  pipes) and the `ToolServerEndpointBinder`: host placements only.
- **`HydrangeadRuntimeHost`** (`HydrangeaRuntimeHost`): per-session `InMemoryApprovalBroker`s, the
  generic approval policy (`GenericRiskClassifier`), a credential port holding nothing (slice 5),
  `HydrangeadProcessSupervision` (SIGTERM/SIGINT then SIGKILL after the grace; no stall sampling
  until A2 P11), the adapter, the tool server, no edit gate.
- **`HydrangeadPluginRegistry`** keyed by `BackendID` (an exhaustive switch keeps it in step with the
  enum): all nine backends report "<id> is not installed on this host" and `makeBackend` throws
  `BackendError.unsupported` with that reason.
- **Node**: a `.headless` `HydrangeaNode` with an observation-only delegate (no control scope yet),
  a fail-closed durability source, `alwaysOnHint`, the store at `stateDirectory/node`, started by
  `start()`.
- **Control socket v0** (`hydrangead-control/v0`, JSON over HTTP on `control.sock`, filesystem auth
  only): `GET /v0/status`, `GET /v0/check`, `POST /v0/leases` (a host lease whose permission prompt
  raises cards on the session's broker), `POST /v0/leases/release`, `GET /v0/approvals`, `POST
  /v0/approvals/resolve`. It exists so an out-of-process plugin under development, and the
  end-to-end check, can lease and answer approvals; v1 (slice 2) replaces it.
- **CLI**: `hydrangead [--config <path>] [--check] [--version]`; without `--config` it reads
  `/etc/hydrangead/config.json` when present, else the defaults.

`hydrangead --check` in the hydrangeaos-agent scratch container (no KVM, securityfs not mounted):

```
hydrangead check
config: /tmp/hydd/config.json
host: d1-e2e

host ladder (linux)
  kernel: 6.12.28 (arm64)
  kvm: unusable (no /dev/kvm: enable nested virtualization on this instance)
  gate: securityfs not mounted; no writer parameter; securityfs is not mounted at /sys/kernel/security, so the host kernel's gate cannot be checked
  rung 1 microVM: skipped: no /dev/kvm: enable nested virtualization on this instance
  rung 2 hostKernel: skipped: securityfs is not mounted at /sys/kernel/security, so the host kernel's gate cannot be checked
  rung 3 shellOnly: CHOSEN
  containers: unavailable: no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS
  linux VM: unavailable: no /dev/kvm: enable nested virtualization on this instance

host profile
  offer host: engine host, arch [arm64], coverage shellOnly [shellCommands], kernel gate not applicable, capacity unbounded, in use 0
  unavailable sessionContainer: no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS
  unavailable controlContainer: no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS
  unavailable scratchContainer: no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS
  unavailable macOSVM: macOS guests need an Apple silicon Mac
  unavailable linuxVM: no /dev/kvm: enable nested virtualization on this instance

workspaces
  naming: prefix hydd, channel suffix "", session container e.g. hydd-01234567
  policy: gate observe (no gate on the shell-only rung), idle 900s, done-reap grace 300s, max VMs 4
  launchers: host

tool endpoint
  server hydrangea, token env HYDRANGEA_MCP_TOKEN
  socket /tmp/hydd/run/tools.sock, loopback 127.0.0.1
  SDK tools: approve

plugins
  claudeCode: claudeCode is not installed on this host
  codex: codex is not installed on this host
  ... (all nine)

node
  profile headless, kind cloud, transports [], store /tmp/hydd/state/node
control socket /tmp/hydd/run/control.sock
```

### 3.3 Purity

No new Swift file under `hydrangea/` spells the brand word: every product name the daemon and the
server use is configuration (`hydrangea` defaults). The purity tool does not yet brand-gate the new
directories (it gates `hydrangea/Plugins` and `HydrangeaWorkspace*`); extending
`tools/hydrangea-purity/check.py` to `HydrangeaToolServer` and `Hydrangead*` is a one-line follow-up
outside this slice's scope.

### 3.4 Validation (slice 1)

Linux only, in a scratch hydrangeaos-agent container with `--scratch-path hydrangea/.build/d1`.
Darwin was not run.

- `swift build --build-tests` of the whole package: green.
- HydrangeaToolServerTests and HydrangeadCoreTests: 32 tests in 8 suites pass.
  - Server: the MCP surface, 401s, the hook-only token, the approval round-trip over a Unix socket
    (allow with edited input, deny), SSE, pre-tool-use, shell-event, host tools, the gated host tool
    with and without a broker, registry names, placements, `endSession`.
  - Binder: bind, listen and release; a socket shared by two leases.
  - Golden: 3 vectors, file set, round-trip, the transcribed app shape.
  - Daemon: configuration, host and delegate, registry, check, an in-process end-to-end over both
    sockets, host-id persistence, a host launch through the adapter, SIGKILL escalation.
- **Real end-to-end** with the built binary (a Python fake plugin over the Unix sockets):
  1. `--check` prints the report above and exits 0.
  2. The daemon starts with `run/` at 0700 and both sockets at 0600.
  3. The client leases over `control.sock`. It gets `serverName` `hydrangea`, tools
     `[mcp__hydrangea__approve]` and a loopback URL.
  4. A bogus bearer gets a 401. MCP `initialize` and `tools/list` succeed over `tools.sock`.
  5. `tools/call approve` for `Bash {"command":"make test"}` blocks.
  6. `GET /v0/approvals` shows the card (title "Run: make test", risk execute).
  7. Resolving it with an edited input returns `{"behavior":"allow","updatedInput":{"command":"make test -j2"}}`.
  8. Release 401s the token. SIGTERM exits 0 and unlinks both sockets. `host-id` persists.
- Gates: purity 178 hits / 8 unclassified, unchanged, with zero hits in the new directories (they
  spell no brand word). Convergence is 549 PASS / 0 DRIFT, with protocol-abi 541/541
  byte-identical. No existing corpus changed.

### 3.5 Slice 2 as built (2026-10-16): control protocol v1

**`HydrangeadControl`** (new SDK target, on `HydrangeaProtocol` alone, so a client links no daemon
code) is the protocol: messages, codec, framing and a client.

- **Envelope.** A frame is a 4-byte big-endian length, then one CBOR map from the SDK's
  deterministic encoder. Requests are `{"t": tag, "id": n, "body": {...}}`, with `body` omitted
  for verbs that take none. Replies have the same shape and echo `id`. Key spellings follow the v2
  wire dialect. There is no Noise layer: the socket is local and the kernel authenticates the peer.
  Frames are capped at 4 MiB.
- **Handshake.** The first request is `hello {api: "hydrangead-control", versions, client}` with
  id 0. The daemon answers `welcome` with:
  - the chosen `version`;
  - the daemon's version string;
  - `hostID` and `hostName`;
  - `verbs`, every request tag it serves;
  - `peer`, the caller as authenticated: uid, gid, pid and grant.

  With no common version the daemon answers `error unsupportedVersion` and closes. If the first
  frame is anything else, it answers `error helloRequired` and closes.
- **Concurrency.** After the handshake, each request runs as its own task and is answered by `id`.
  So a `pairingJoin` waiting on another host's approval blocks nothing else on the connection.
- **Request tags (19).** `hello`, `ping`, `status`, `check`, `leaseOpen`, `leaseRelease`,
  `approvals`, `approvalResolve`, `pairingOpen`, `pairingClose`, `pairingRequests`,
  `pairingRespond`, `pairingJoin`, `pairedDevices`, `pairedDeviceRevoke`, `sessions`,
  `sessionStart`, `sessionInput`, `sessionStop`.
- **Reply tags (20).** `welcome`, `pong`, `status`, `check`, `lease`, `leaseReleased`, `approvals`,
  `approvalResolved`, `pairingWindow`, `done`, `pairingRequests`, `pairingResponded`,
  `pairingJoined`, `pairedDevices`, `pairedDeviceRevoked`, `sessions`, `sessionStarted`,
  `inputAccepted`, `sessionStopped`, `error`.
- **Bodies.** SDK wire types are reused as is: `SessionID`, `BackendID`, `ApprovalRequest`,
  `Decision`, `AgentInput`, `PeerKind`, `DeviceScope`. The lease is carried as its canonical
  `ToolEndpointLeaseCoding` document. Node projections get small bodies of their own, so a node DTO
  that grows a field never moves these bytes. Those projections are the pairing window, the inbound
  request (with the authenticated static key in hex), the paired device and the mesh peer.
- **Errors.** `error {code, message, backend?, sessionID?}`. The codes are `malformed`,
  `unsupportedVersion`, `unauthorized`, `helloRequired`, `unknownVerb`, `invalidRequest`,
  `notInstalled`, `unknownSession`, `nodeUnavailable`, `pairingFailed` and `failed`. A malformed
  body is still answered against its `id`, which is read from the frame header.
- **Evolution.** Unknown tags decode as `.unknown`, and the daemon answers them `unknownVerb`.
  Every state string is an open `RawRepresentable`: `state`, `availability`, `outcome`, `grant` and
  `code`. Optionals are omitted when nil. These changes stay version 1:
  - a new optional field;
  - a new tag announced in `welcome.verbs`.

  Anything else starts version 2.
- **Client.** `HydrangeadControlClient.connect(path:client:)` sends the handshake. It has a reader
  thread and an async `send`, plus a typed method per verb that throws `ControlError`.
  `ControlStreamSocket` is the POSIX socket wrapper that the daemon's listener shares.

**Corpus.** `hydrangea/fixtures/hydrangead-control/v1/` holds one vector per tag: `request/` (19)
and `reply/` (20), each as `.cbor.hex` (the wire bytes) and `.json` (`ProtocolJSON`). That is 78
files plus a README. `ControlFixtureTests` checks:

- both encodings byte for byte;
- both decodes;
- the file set and the tree shape;
- that the tag lists equal the enums'.

Regenerate with `HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1 swift test --filter
ControlFixtureTests`. `protocol-abi` is untouched.

**Auth.** `HydrangeadControlListener` is plain POSIX: one accept thread and a reader thread per
connection. It reads each connection's peer from the kernel before reading a byte:

- Linux: `SO_PEERCRED`, plus `SO_PEERGROUPS` for supplementary groups.
- Darwin: `LOCAL_PEERCRED` for the `xucred` groups, plus `LOCAL_PEERPID`.

`HydrangeadControlAuthorizer` admits two kinds of peer:

- the daemon's own effective uid (`sameUser`);
- a peer whose primary or supplementary group is in `control.allowedGroups`, given as names or
  numbers (`group`).

Anyone else gets one `error unauthorized` frame with id 0 and a closed connection, and the daemon
logs `control: refused uid … gid … pid …`. The filesystem agrees with the check:

- With no groups, `control.sock` is 0600 in the 0700 runtime directory.
- With groups, the runtime directory is 0710 and the socket 0660, both group-owned by the first
  allowed group. Members can traverse the directory and connect; they cannot list it or reach
  `tools.sock`, which stays 0600.

The credential source is a protocol, `HydrangeadPeerCredentialSource`, so tests substitute a
stranger. The real second uid is exercised end to end (§3.6).

**Node control scope.** The node now gets `HydrangeadNodeControl` as its `hostControl`:

- Inbound pairing confirmations wait in `HydrangeadPairingRequests` until `pairingRespond` answers
  them through `respondToInboundPairing`. The node's own close event retires them.
- Approvals resolve on the session brokers.
- A peer's `sendInput`, `interrupt` and `skipToolCall` go through the session controller.
- A peer's `startChat` also goes through the session controller. Its backend comes from
  `BackendID.forModel(model)`, else the configured `sessions.defaultBackend` (default `claudeCode`).
- Every other act throws `unsupported on this host`.

**Session controller** (`HydrangeadSessionController`, which slice 4 fills in):

- A start records the session as `unavailable` and answers `notInstalled(backend)` with its
  `sessionID`. This follows the owner decision: the registry reports it, and there is no stub type.
- Input to that session answers `notInstalled` too. So does input to a leased session, because the
  daemon holds no backend to deliver it to.
- `sessionStop` forgets an unavailable session. For a leased one it revokes the leases and denies
  the waiting approvals.
- `sessions` lists each session as `leased`, `unavailable`, `running` or `finished`.

**v0.** The slice-1 JSON-over-HTTP API stays for one release behind `control.legacyV0`, which is off
by default. It runs on `control-v0.sock`, keeps filesystem auth only and has no peer-credential
check. The plan said v1 replaces it; the switch exists so a plugin under development keeps working
through the change. Slice 7 did not remove it (nothing in the packaging uses it, it stays off by
default and a test pins it); it goes with D2, once the old runner control plane no longer needs it.

**Configuration** (additive, still version 1):

- `control.allowedGroups` and `control.legacyV0`;
- `sessions.defaultBackend`.

**`--check`** adds a `control` section: the socket, the API version, who may connect, and the v0
state.

**`status`** now reports the node's `server` and `client` states. It also reports `problems`: one
line for each server, client or durability error, and one for each failed persistence gate.

**CLI.** `hydrangead control [--config|--socket] <verb> …` is a v1 client for operators and
scripts. Its verbs are `status`, `check`, `ping`, `sessions`, `start`, `input`, `stop`, `lease`,
`release`, `approvals`, `approve`, `deny`, and `pair open|close|requests|accept|decline|join|devices|revoke`.
It prints the reply as JSON. An `error` reply goes to stderr as `<code>: <message>` with exit
status 1.

### 3.6 Validation (slice 2)

Linux only, in a scratch hydrangeaos-agent container with `-j 2` and `--scratch-path
hydrangea/.build/d1s2`. Darwin was not run; the `LOCAL_PEERCRED` path is compiled for Darwin but
untested.

- `swift build --build-tests` of the whole package: green.
- HydrangeadControlTests, HydrangeadCoreTests and HydrangeaToolServerTests pass 52 tests in 12
  suites, three runs in a row.
  - Corpus pins, tag coverage and the tree shape.
  - Unknown tags and open strings from a newer peer, the `id` of a malformed body, framing across
    7-byte chunks, the oversize refusal.
  - The authorizer's grants and group resolution. The kernel's credentials on a `socketpair`
    report this process: uid, gid and pid.
  - The configuration's new sections.
  - An in-process v1 end-to-end:
    - welcome and status;
    - a lease's approval round trip with an edited input over the tool socket;
    - `alreadyResolved` and `unknownID` outcomes;
    - `notInstalled` for input to a leased session, for a start, and for input to a started
      session;
    - `unknownSession` after a stop;
    - a peer's start through the node control scope;
    - an inbound pairing request listed and answered;
    - `pairingOpen` answering `nodeUnavailable`.
  - Twenty concurrent pairs of requests on one connection.
  - A stranger refused. An allowed group admitted, with the directory at 0710, the socket at 0660
    and both group-owned.
  - `unsupportedVersion`, `helloRequired` with a close, `unknownVerb`, and a `malformed` request
    answered by id with the connection kept.
  - Stop closes connected clients.
  - The v0 test now runs with `legacyV0` on.
- **Real end-to-end with the built binary: 45 checks pass, 0 fail.** The client is a Python v1
  client with its own minimal CBOR codec, so a non-Swift implementation of the corpus is exercised.
  A fake plugin speaks over `tools.sock`. A real second uid comes from a forked child that drops to
  uid 65534.
  1. `--check` reports `api hydrangead-control v1, peer credentials: the daemon's user and groups
     [4343]` and `v0 socket: off`.
  2. The daemon starts. The runtime directory is 0710 with group 4343, `control.sock` is 0660 with
     group 4343, `tools.sock` is 0600, and there is no v0 socket.
  3. The welcome peer is `{uid 0, gid 0, pid <client pid>, grant sameUser}`, with 18 verbs. `status`
     reports `shellOnly`, all nine plugins `notInstalled`, and the node running headless. `ping`
     works, and `subscribe` answers `unknownVerb`.
  4. As uid 65534:
     - Outside the group, the filesystem refuses the connect with EACCES.
     - With the modes opened for the test, the peer-credential check refuses it with
       `unauthorized` at id 0, closes it, and the daemon logs `control: refused uid 65534 gid
       65534`.
     - With supplementary group 4343, the peer is admitted with grant `group`.
  5. A lease is opened over v1. A bogus bearer gets a 401, and the plugin's `initialize` and
     `tools/list` succeed. A `tools/call approve` for `Bash make test` blocks, and the card shows on
     `approvals` as "Run: make test", risk execute. `approvalResolve` with an edited input returns
     `{"behavior":"allow","updatedInput":{"command":"make test -j2"}}` to the plugin.
  6. Input to the leased session answers `notInstalled(claudeCode)`. Starting `codex` as S-2
     answers `notInstalled(codex)` naming S-2. `sessions` then shows S-1 leased and S-2 unavailable.
     Input to S-2 answers `notInstalled(codex)`. Starting each of the other eight backends answers
     `notInstalled` with that backend. A stop works, and input after it answers `unknownSession`.
  7. `pairingOpen` answers `nodeUnavailable`, and `pairingJoin` with a bad code is refused.
  8. The Swift CLI works on the same socket. `control input S-1 hello` exits 1 with
     `notInstalled: claudeCode is not installed on this host`.
  9. Release makes the token 401. SIGTERM exits 0 and unlinks both sockets.
- Gates:
  - **Purity:** 180 hits, 8 UNCLASSIFIED, unchanged; MIGRATE goes from 44 to 46. The two new hits
    are the SDK delegate's own method names, `setSessionAutoShip` and `setSessionShipBranch`, which
    any `HydrangeaHostControlDelegate` conformer must spell. They are baselined MIGRATE like the
    delegate's own rows (finding 9). There are no other hits in the new or changed directories.
  - **Convergence:** 549 PASS, 0 DRIFT, with protocol-abi 541/541 byte-identical.
  - **Other corpora:** `ProtocolABIFixtureTests`, `ToolEndpointLeaseGoldenTests` and
    `AgentStepCheckpointFixtureTests` pass, 37 tests. No existing corpus changed.

### 3.7 Slice 3 as built (2026-10-16): the host-kernel rung

K2's engine is in the daemon. The ladder takes rung 2 when the host kernel, the writer, the
daemon's cgroup and `crun` line up, and the daemon is shell-only, as any user, everywhere else.

- **`HydrangeadHostKernel`** (Linux; `Workspaces/HydrangeadHostKernel.swift`) builds K2's
  `HostKernelRung`: the engine over `crun`, the one host gate, and the gate probe.
  - State root `stateDirectory/workspaces`; bundles, clones and crun's state live under it.
  - `configuredWriter` is `workspaces.writerCgroup`.
  - The container cgroups are `workspaces.cgroupParent`, outside the daemon's own service
    cgroup and outside the writer's subtree (the probe refuses a parent inside it).
  - The guest contract relays the control socket at `workspaces.controlSocketGuestPath`, bridge
    port `workspaces.controlBridgePort`.
  - The probe is `LinuxHostProbe` over the rung's engine, with K2's `HostKernelGateProbe` wrapped in
    one more daemon check: **uid 0**. Without it an ordinary user holding `CAP_MAC_ADMIN` and
    `CAP_DAC_OVERRIDE` would pass the kernel's writer test and be offered a rung it cannot run.
  - Every host fact is read through `workspaces.hostRoot` (default `/`), so a test points the
    probe at a directory tree that stands for procfs, sysfs and securityfs.
- **`HydrangeadContainerExecProvider`** (`WorkspaceExecProvider`, portable) over any
  `ContainerWorkspaceEngine`:
  - Holds are counted per container, and a lease carries the engine's physical name and generation.
  - Bind before start: with an engine that says `bindBeforeStart` (K2's), the endpoint is bound to
    the control socket's host path first, which creates the listening socket. Every other relayed
    socket file that does not exist is created empty, so **every relayed socket exists before
    `ensureRunning`**. A relay-after-start engine gets the SDK's default order.
  - A running, unheld container whose relayed socket changed identity is stopped and recreated
    (finding 12).
  - The last release starts the spec's idle timer; the container stops when it expires unheld.
  - An attached run is told when its container stops or is replaced (polled once a second; the engine has
    no change stream).
  - Every start is reported to the gate attachment (idempotent).
- **The daemon's gate.** `HydrangeadWorkspaceHost` builds the one `HydrangeaGateCoordinator`
  (`naming:policy:sink:log:`, the policy read live so a reload reaches the next push) and passes it
  as the engine's `execGate` and, through `gateAttachment(for:)`, as the host-kernel engine's
  attachment. `HydrangeadGateDelegate` answers from the session table (a session's worktree, which
  defaults to the daemon's workdir; no lock table, so the gate observes). On start the daemon
  installs the delegate and drains the event stream (`gateEventsSeen`). On stop it stops every
  container, so none outlives the gate that watches it.
- **`WorkspaceExecAdapter`** gets the container provider only if the ladder, read once at
  construction, chose rung 2 (finding 17). A container placement on a shell-only daemon answers
  `noProvider(.sessionContainer)`. The tool server gets `guestBridgePort`
  (`workspaces.controlBridgePort`), so container leases can be made.
- **`HydrangeadHostLauncher`** spawns with `posix_spawn`, a closed-above-stdio descriptor table
  and `waitpid` (finding 15). `cwd` and the exact environment are applied in the spawn.
- **Unavailable sessions** are capped at `sessions.maxUnavailable` (default 32): a start past it
  reaps the oldest, and a reaped session answers `unknownSession` (finding 11).
- **Control v1, additive:** `ControlStatus.rungBlocker` (optional): why rung 2 is not in use, as
  `--check` spells it. Only `reply/status` changed in the corpus (the vector sets the field), and
  the other 77 vectors are byte-identical; an older client decodes the new reply.

**Configuration** (additive, still version 1):

| Key | Default | Meaning |
|---|---|---|
| `workspaces.cgroupParent` | `/hydrangea.workspaces` | where container cgroups live, outside the service's cgroup |
| `workspaces.writerCgroup` | none | the service's cgroup as the kernel's `hydrangeaos_gate.writer=`; compared after the kernel's trimming; none skips the comparison |
| `workspaces.cgroupMount` | `/sys/fs/cgroup` | the cgroup2 mount |
| `workspaces.runtime` | `crun` | the OCI runtime |
| `workspaces.image` | `hydrangea-agent` | the default image name |
| `workspaces.rootfsDirectories` | `{}` | image name to an unpacked rootfs directory |
| `workspaces.imageLayouts` | `{}` | image name to a local OCI image layout (unpacked per manifest digest) |
| `workspaces.network` | `host` | `host` or `none` |
| `workspaces.controlSocketGuestPath` / `controlBridgePort` | `/run/hydrangea/control.sock` / `9099` | the image's ABI for the relayed control socket |
| `workspaces.hostRoot` | `/` | test and chroot knob: the root host facts are read under |
| `sessions.maxUnavailable` | `32` | unavailable records kept before the oldest are reaped |

`--check` gains a `host kernel rung` section, says `host, container (host-kernel engine)` under
`launchers` and the host kernel's gate under `policy` when rung 2 is in use, and gives the reason
when it is not.

`hydrangead --check`, rung 2 in use (a root daemon, a hydrangeaOS host tree under `hostRoot`):

```
  gate: present (mode observe); writer cgroup /system.slice/hydrangead.service
  rung 1 microVM: skipped: no /dev/kvm: enable nested virtualization on this instance
  rung 2 hostKernel: CHOSEN
  rung 3 shellOnly: skipped: not reached
  containers: available
  policy: gate observe (the host kernel's gate), idle 900s, done-reap grace 300s, max VMs 4
  launchers: host, container (host-kernel engine)
host kernel rung
  cgroups /sys/fs/cgroup/hydrangea.workspaces, writer cgroup /system.slice/hydrangead.service, runtime /bin/sh, network host
  IN USE
```

Rung 2 blocked, the writer configured differently from the kernel's (the daemon stays on rung 3):

```
  gate: present (mode observe); writer cgroup /system.slice/hydrangead.service; the kernel's hydrangeaos_gate.writer is /system.slice/hydrangead.service (as trimmed at boot), but this daemon is configured for /other.slice/hydrangead.service
  rung 2 hostKernel: skipped: the kernel's hydrangeaos_gate.writer is /system.slice/hydrangead.service (as trimmed at boot), but this daemon is configured for /other.slice/hydrangead.service
  rung 3 shellOnly: CHOSEN
  launchers: host
  not in use: the kernel's hydrangeaos_gate.writer is /system.slice/hydrangead.service (as trimmed at boot), but this daemon is configured for /other.slice/hydrangead.service
```

On the real scratch container (no gate kernel) the same line reads `rung 2 hostKernel: skipped:
securityfs is not mounted at /sys/kernel/security, so the host kernel's gate cannot be checked`.

### 3.8 Validation (slice 3)

Linux only, in a scratch hydrangeaos-agent container with `-j 2`, `crun` 1.21 and `busybox-static`
from apt, and a container-local `TMPDIR`. The shared checkout had siblings' in-flight edits that
broke the whole-package build, so the build ran from a HEAD snapshot with this slice's files laid
over it (`swift build --build-tests`, whole package, green). Darwin was not run; the non-Linux
branches are compiled out of the Linux build and were reasoned only.

- **71 tests in 18 suites pass** (HydrangeadControlTests + HydrangeadCoreTests +
  HydrangeaToolServerTests; was 52 in 12), three clean runs in a row. New:
  - *Provider (5, fake engine):* bind before start with every socket present, the SDK order for a
    relaying engine, the refusals (no control socket, a VM spec), the stale-mount restart and the
    unchanged case, idle stop and its cancellation, exec and loss.
  - *Cap (2):* the oldest of five starts reaped at a cap of 3 and leased sessions kept; a cap of 0;
    the default 32.
  - *Launcher (3):* a child that leaves a background job does not hang `wait()`; `cwd` and the
    exact environment; a missing executable, and the signal number.
  - *Configuration (2):* the defaults, every key read and round-tripped, and seven refusals.
  - *Rung (5):* a fake host tree takes rung 2 with the exact `--check` text; nine blockers (no
    writer parameter, no gate in the kernel, a configured writer that differs, a trailing slash
    that is not a difference, workspace cgroups inside the writer, a daemon outside the writer
    cgroup, no `CAP_MAC_ADMIN`, capabilities but uid 1000, a missing runtime), each named in the
    gate line, the rung line and the rung section; the provider registered only on rung 2 and
    `rungBlocker` in the status; the gate attachment only for the host-kernel engine.
  - *Real crun (1):* see below.
  - The fixture suite pins the new `status` vector; the control refusal test no longer flakes.
- **What ran for real.** In the root scratch container, with the real binary and real crun:
  - `hydrangead --check` (no gate kernel here) reports rung 2 blocked with the exact reason and
    shell-only; with the fake host tree it reports rung 2 CHOSEN, and the three blocked variants
    above print their reasons.
  - The daemon as uid 65534 (`setpriv`) starts, answers `status` with `rung shellOnly` and the
    `rungBlocker`, serves a v1 lease, and keeps two of three unavailable starts at
    `maxUnavailable: 2`.
  - `HydrangeadRungTwoCrunTests`, a daemon with a fake securityfs under `hostRoot` and the real
    cgroup2 mount:
    1. `status` over v1 answers `hostKernel` with no blocker, and `check` shows `rung 2 hostKernel: CHOSEN`
       and a `sessionContainer` offer from `linux.hostKernel`.
    2. A v1 `leaseOpen` and `leaseRelease` work.
    3. A container lease and `prepare(.container)` bind the tool server to the control socket and
       start a crun container from a busybox rootfs.
    4. An exec as uid 1000 runs in its own `0::/exec-…` cgroup, sees the control socket bind-mounted
       at `/run/hydrangea/control.sock`, and exits 0; the coordinator holds the container's gate.
    5. `release` drops the lease, and `daemon.stop()` stops the container and removes its cgroup.
  - Not run: a hydrangeaOS host kernel (no gate here, so the writer test is the probe's fake and
    the kernel's own verdict is K2's QEMU item), and a registry pull.
- **Gates.** Purity 180 hits / 8 unclassified, unchanged, with zero hits under the new files.
  Convergence 549 PASS / 0 DRIFT, protocol-abi 541/541 byte-identical; no other corpus changed.

### 3.9 Slice 7 as built (2026-10-17): packaging

**The node's persistence root.** `HydrangeaPersistenceRuntime.live` derived every path from the
account running the process: Application Support, the user defaults domain and the platform secret
medium. A daemon needs the opposite.

- *Two daemons under one user* collided on the host identity.
- *A daemon under a service account with no home* (uid 65534, `HOME=/nonexistent`) could not create
  those paths, and its paired-devices gate reported `persistence file.paired-devices.v1 …
  verificationFailed`. That was the whole cause: a path problem, not a permission model problem.

The fix is additive:

- `HydrangeaNode.Configuration.persistenceRoot: URL?` (nil by default, omitted when encoded, so the
  app's configuration bytes and its `.live` path are unchanged). `HydrangeaNode.init(configuration:
  delegates:)` passes it to `HydrangeaNodeServerDependencies.live(…, persistenceRoot:)`, which uses
  the new `HydrangeaPersistenceRuntime.live(root:)` when it is set.
- `live(root:)` (new file `Persistence/HydrangeaRootedPersistence.swift`) puts everything below
  `<root>/hydrangea/`, the same document subtree the app uses below its store root:
  `identity/paired-devices.json` and the other node documents (`HydrangeaPersistencePaths`);
  `secrets/<account>` (0600 files in a 0700 directory, every platform, no keychain);
  `legacy/*.json` for what the app keeps in user defaults (session mirrors, settings, credential
  tombstones) and `legacy/paired-devices.json`. `HydrangeaRootedLegacyPersistencePort` has the
  standalone port's shapes and validation, over files, so the user defaults are never touched.
- `hydrangead` sets `persistenceRoot = nodeStoreRoot` (`stateDirectory/node`). `--check` says so.
  Nothing is read from `HOME`, `XDG_*` or `NUCLEIC_SECRETS_DIR` for the persistence gates.

**Units.** All under `hydrangea/packaging/`.

| File | What |
|---|---|
| `systemd/hydrangead.service` | the default host: `User=hydrangead`, `ExecStart=/usr/bin/hydrangead --config /etc/hydrangead/config.json`, `StateDirectory=hydrangead` (0700), `RuntimeDirectory=hydrangead` (0710), `KillMode=mixed`, `NoNewPrivileges=yes`; shell-only rung, nothing privileged |
| `systemd/hydrangead-rung2.conf` | the opt-in drop-in for rung 2: `User=root`, `Group=hydrangead`, `Delegate=yes`, `TasksMax=infinity`; sets nothing the gate probe or crun needs removed (no `CapabilityBoundingSet`, `PrivateUsers`, `RestrictNamespaces`, `ProtectControlGroups`, `SystemCallFilter`) |
| `config/config.json`, `config/config.rung2.json` | the packaged configuration (LAN transport, the `hydrangead` group may use the control socket) and its rung-2 variant (`workspaces.writerCgroup` `/system.slice/hydrangead.service`) |
| `launchd/xyz.blakeslee.hydrangea.hydrangead.plist`, `launchd/config.json`, `launchd/README.md` | a LaunchDaemon as `_hydrangead` with `/var/db/hydrangead` for state and runtime; the `admin` group may use the control socket |

*The writer cgroup.* systemd places the service in `/system.slice/hydrangead.service`. That path
must be the kernel's `hydrangeaos_gate.writer=` (boot parameter) and `workspaces.writerCgroup`. The
containers' cgroups live at `workspaces.cgroupParent` (`/hydrangea.workspaces`), at the cgroup2 root
and outside the writer's subtree, because the kernel trusts "this cgroup or below". `Delegate=yes`
gives the daemon its own subtree (the exec cgroups it registers as gate subjects) without systemd
reclaiming it. Rung 2 is a different identity (uid 0 with `CAP_MAC_ADMIN` in the initial user
namespace, user namespaces available for crun), so it is a drop-in the operator installs, never
something the package does for them. A test pins that the base unit has no `Delegate` and no
capabilities and that the drop-in restricts nothing.

**The CLI.** `hydrangead pair` is first class, over the existing v1 verbs (`pairingOpen`,
`pairingRequests`, `pairingRespond`, `pairingJoin`, `pairedDevices`, `pairingClose`); no protocol
change.

- `hydrangead pair --open [--no-wait] [--timeout s]` opens a window and prints the code alone on
  stdout (unbuffered, so `code=$(hydrangead pair --open --no-wait)` works). Unless `--no-wait`, it
  then waits. Each request is shown with its authenticated key and answered `y/N` at a terminal;
  with no terminal it leaves the request pending and says how to answer it (`hydrangead control
  pair accept <id>`). It exits 0 when a new device is paired, closes the window on Ctrl-C or the
  timeout (default 300 s) and exits 1.
- `hydrangead pair --code <code>` joins another host's mesh and prints the peer.
- `--config <path>` / `--socket <path>` as for `control`. `hydrangead control pair …` still works.

**The `.deb`.** `packaging/deb/build.sh [--binary p | --build] [--version v] [--arch a] [--out d]
[--scratch-path d] [--no-strip]` produces `hydrangead_<version>_<arch>.deb`; the version is read from
`hydrangead --version`. By default it builds `swift build -c release --product hydrangead
--static-swift-stdlib` (the Swift runtime and Foundation are linked in, so the package needs system
libraries only) and strips the binary.

- *Depends* come from `dpkg-shlibdeps` on the binary, so they are exact for the build host's
  distribution (a hard-coded noble set is the fallback), plus `adduser`. Built on swift:6.3-noble:
  `libarchive13t64, libbz2-1.0, libc6, libcurl4t64, libgcc-s1, liblzma5, libssl3t64, libstdc++6,
  zlib1g, adduser`.
- *Recommends:* `crun, cloud-hypervisor, virtiofsd, util-linux`.
- *Contents:* `/usr/bin/hydrangead`, `/usr/lib/systemd/system/hydrangead.service`,
  `/etc/hydrangead/config.json` (a conffile), `/usr/share/doc/hydrangead/{README.packaging.md,
  copyright, examples/rung2.conf, examples/config.rung2.json}`.
- *postinst* creates the `hydrangead` system user and group and `/var/lib/hydrangead` (and `work/`)
  at 0700, then, when systemd is running, `daemon-reload`, `enable` and `restart`; it prints a
  notice when the kernel command line carries `hydrangeaos_gate.writer`. *prerm* stops and disables.
  *postrm* `remove` keeps the node's identity, `purge` deletes the state, the configuration and the
  account.

### 3.10 Validation (slice 7)

Linux only, in a scratch swift:6.3-noble container with `-j 2`, `--scratch-path` under `hydrangea/
.build`, root there, and `libarchive-dev libbz2-dev liblzma-dev zlib1g-dev libssl-dev`. A sibling's
in-flight test file broke the whole-package test build, so the build ran from a HEAD snapshot with
this slice's files laid over it. No VM was used; Darwin was not run.

- **Tests.**
  - HydrangeadControlTests + HydrangeadCoreTests + HydrangeaToolServerTests: 77 tests in 19 suites
    (was 71 in 18), three runs in a row. New in `HydrangeadPackagingTests` (6): the unit, the
    drop-in, the configurations agreeing with the unit's directories and the writer, the plist
    parsing and agreeing with its configuration, the maintainer scripts, and two in-process daemons
    with different state directories whose persistence both verify with different identities.
  - HydrangeaNodeTests `HydrangeaRootedPersistenceTests` (6): every gate verified with 0600 secrets
    in a 0700 directory and nothing outside `hydrangea/`; two roots hold different identities and
    paired-devices files; a restart keeps the identity; the legacy port round trips and refuses
    malformed documents; the configuration field is absent by default and round-trips; two real
    in-process nodes with different roots verify and hold different identities.
  - 165 tests in 36 suites pass over the persistence suites, `NIOLANTransportTests`,
    `LinuxNodePairingEndToEndTests`, `HydrangeaNodeProfileTests` and the above.
- **The package, installed.** `dpkg -i hydrangead_0.4.0_arm64.deb` (27 MB; the unstripped binary was
  291 MB) created the account `hydrangead` (uid 100) and `/var/lib/hydrangead` (0700). As that
  account with `env -i`, `hydrangead --check` printed the ladder (shell-only here, no KVM and no
  securityfs), `launchers: host`, `node: profile headless, kind cloud, transports [lan], store
  /var/lib/hydrangead/node` and `control: socket /run/hydrangead/control.sock, api hydrangead-control
  v1, peer credentials: the daemon's user and groups [hydrangead]`.
- **The unit's `ExecStart`, run directly.** systemd itself is not running in the container, so the
  `ExecStart` line was read out of the installed unit and run as `hydrangead` with the directories
  systemd would prepare (`/run/hydrangead` 0710). The daemon came up (`running; tool endpoint
  /run/hydrangead/tools.sock, control /run/hydrangead/control.sock`) with `control.sock` 0660,
  `tools.sock` 0600 and `node/` populated. A v1 `status` from uid 65534 with supplementary group
  `hydrangead` answered `hydrangead 0.4.0 (D1 slice 7, packaging)`, `node.server`/`client`
  `running` and `problems: []`. Root, which is not in the group, got `unauthorized`.
- **The non-root failure, fixed.** The same daemon as uid 65534 with no `HOME` (`env -i`) and its own
  state directory: `problems: []`. Before the change the same run reported `persistence
  file.paired-devices.v1 … verificationFailed`.
- **Two daemons, one user, one `HOME`.** Two installed `hydrangead` processes as the `hydrangead`
  user, `HOME=/var/lib/hydrangead` for both, only their state directories differing. `pair --open`
  on A (stdout is the 553-character code), `pair --code` on B; A's request lists B's authenticated
  key, `control pair accept` (and, in a second run under a pty, `y` at the prompt) approves it, and
  both exit 0. Each lists the other in `pair devices`, both report `server`/`client` `running` with
  no problems, and each state directory holds its own `secrets/com.nucleic.host.identity`.
- **Gates.** Purity 180 hits / 8 unclassified, unchanged, with no hit in the new files (the two
  `setSession…` MIGRATE rows are slice 2's). Convergence 549 PASS / 0 DRIFT, protocol-abi 541/541
  byte-identical. No `fixtures/hydrangead-control/v1` vector changed (no body gained a field), and
  `ProtocolABIFixtureTests` and the lease golden pass.
- **Not run:** systemd running the unit (so the `RuntimeDirectory`/`StateDirectory` handling,
  `KillMode`, and `Delegate=yes` are as written, not observed); rung 2 under the unit on a hydrangeaOS
  kernel; the launchd plist on macOS; an amd64 package; publishing to the apt repository.

### 3.11 Slice 4a as built (2026-10-18): plugins linked, not yet running

The four plugin targets (Claude, Codex, Grok, ACP) hold the pure halves of their backends; the
backends themselves construct app-side until A2 P11. So `hydrangead` links what exists, the
manifests, and holds no constructor.

- **`HydrangeadPluginRegistry` is an `AgentPluginRegistry`** (A2 P9e), replacing the daemon-local
  "not installed for every backend" switch and its `BackendError.unsupported` text. `claims` holds
  only runnable plugins, so the SDK's shared resolution (`installed`, `availability`,
  `makeBackend(_:)`, `backend(_:)`) is exact: an id nobody can build throws
  `AgentPluginRegistryError.notInstalled(id)`, `"<id> is not installed on this host"`. The four
  manifests (`ClaudePlugin`, `CodexPlugin`, `GrokPlugin`, `ACPPlugin`) are linked as `pending`, a
  second list of manifests with no factory, because `LinkedAgentPlugin.Factory` cannot throw or
  return nil and a trapping factory behind a flag would make the SDK's own `makeBackend` crash.
  `init(linking:log:)` (the protocol's) makes every plugin runnable; `init(linking:pending:log:)`
  mixes; the default `init(log:)` is today's daemon (four pending, none runnable); `unlinked()` is
  none at all. An id served twice across both lists is a precondition failure, as in the SDK.
  When P11 lands, the daemon passes each plugin's `LinkedAgentPlugin` instead of its manifest and
  nothing else changes. `HydrangeadCore` gained the four plugin targets as dependencies only (the
  kit was already one); the daemon's new hydrangea-side imports add no brand word.
- **`--check`** prints a `linked <plugin>: serves [<ids>], <availability>` line per plugin, then
  each id's availability:

  ```
  plugins
    linked claude: serves [claudeCode], not available: backend constructor lands with A2 P11
    linked codex: serves [codex, codexExec], not available: ...
    linked grok: serves [grok], not available: ...
    linked acp: serves [opencode, openclaw, hermes, cursorAgent, acp], not available: ...
    claudeCode: claudeCode is not installed on this host
    ...
  ```
- **Control path.** No verb changed. `HydrangeadSessionController.start` (and input to a session)
  builds its `notInstalled` error from the registry's SDK text and the requested id
  (`HydrangeadPluginRegistry.notInstalledError`), which is byte-for-byte what `ControlError.
  notInstalled` already produced, so the corpus (`fixtures/hydrangead-control/v1`) is unchanged and
  the status verb still lists nine plugins `notInstalled`. A test starts every id.
- **Finding 22's LAN port.** `HydrangeaLANPortStore` (load/save) is a defaulted field of
  `HydrangeaListenerFactory`; the default reads and writes `UserDefaults.standard
  ["nucleic.sync.lanPort"]` exactly as before. `HydrangeaPersistenceRuntime.lanPortStore(root:)`
  keeps the port in `<root>/hydrangea/legacy/lan-port`, and `HydrangeaNodeServerDependencies.live
  (… persistenceRoot:)` passes it when a root is set.

Validation (Linux, scratch swift:6.3-noble container, `-j 2`): `hydrangead` built; `hydrangead
--check` prints the report above. HydrangeadCoreTests + HydrangeadControlTests +
HydrangeaToolServerTests + `HydrangeaLANPortPersistenceTests` (3) + the rooted-persistence suites +
`NIOLANTransport`/`HydrangeaNodeServerTests`: 128 tests in 26 suites, twice. Whole-package
`swift test` could not link because a sibling's `*OAuthTests` do not compile on Linux
(`HTTPURLResponse` without FoundationNetworking), so the run was in a snapshot without those files.
Purity 180 / 8, convergence 549 / 0, protocol-abi and control corpora unchanged. Darwin not run.

### 3.12 Slice 4b as built (2026-10-20): plugins run

A2 P11b (359493253) moved the five backends into their plugins behind `AgentBackendHost`. Slice 4b
builds what `hydrangead` hands them and what runs them. The daemon carries no product data: the host
data is the plugins' plain defaults plus the configuration file.

**The factory.** `HydrangeadBackendHostFactory` (Runtime/) is a `BackendHostFactory` over the daemon's
`HydrangeadRuntimeHost`:

- the runtime host is the daemon's own: per-session `InMemoryApprovalBroker`s (`HydrangeadApprovalBrokers`),
  the generic approval policy, the SDK `ToolEndpointServer` as endpoint and approval server, the
  `WorkspaceExecAdapter`, and the process supervision;
- credentials are a `HydrangeadCredentialPort` over the node's rooted secrets directory
  (`HydrangeadConfiguration.secretsDirectory` = `<stateDirectory>/node/hydrangea/secrets`, the rooted
  layout of slice 7). A file `credential.<kind>` holds a static key (`anthropic-api-key`,
  `openai-api-key`, `xai-api-key`); `agentEnvironment` maps it to the provider's own variable
  (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `XAI_API_KEY`). OAuth kinds answer nil until slice 5;
- the log sink is `HydrangeadLogSink` (standard error, `hydrangead: plugin: <level>: <line>`);
- the host policy is data: `AgentHostPolicy(gatedServerName: toolEndpoint.serverName, clientName:
  "hydrangead")`, step boundaries off, no scope guard, no lock system for ask-time edits, the
  backends' own wording. With these defaults Claude keeps its own CLI credentials (no model proxy)
  and runs without step boundaries, and derives its permission tool from the lease as
  `mcp__<serverName>__approve`, which the daemon's tool server serves;
- `agentHost(for: session)` is the `AgentBackendHost` a backend gets: the factory as runtime host,
  the session's broker from `approvals(for:)`, no adoption seam (the tool server already raises
  cards on that broker, so a card a backend raises is the card the control socket lists, and an
  answer from the control socket resolves the broker the backend's `respond` resolves).

*Deviation from the P11b report:* host runs launch through the daemon's `HydrangeadHostLauncher`
(`posix_spawn` + `addclosefrom_np`, §3.2) instead of the factory's Foundation `AgentProcessHost`,
by using `AgentBackendHost.init(runtime:hostRuns:…)` rather than `init(factory:…)`.
`HydrangeadHostLauncher` conforms to `AgentHostRunLauncher`. The reason is the same one the launcher
exists: an agent CLI that leaves a helper behind (an MCP server, a shell job) must not keep the
daemon's exit watch from firing. `makeProcessHost()` still returns an `AgentProcessHost` for code
written against the factory shape.

**The registry.** `HydrangeadPluginRegistry` links the four plugins as `LinkedAgentPlugin`s whose
constructors are the P11b ones:

| Plugin | Constructor, per id |
|---|---|
| Claude | `ClaudeCodeBackend(configuration: .init(), backendHost: host, hostData: ClaudeHostData())` |
| Codex | `codexExec`: `CodexExecBackend(…, hostData: CodexHostData())`; `codex`: `CodexAppServerBackend(…)` |
| Grok | `GrokBuildBackend(…, hostData: GrokHostData())` |
| ACP | the built-in `ACPAgent` for the id, else `ACPAgent.custom(executable:arguments:)` from the configuration; `ACPBackend(…, hostData: ACPHostData())` |

`LinkedAgentPlugin.Factory` is `(BackendID) -> any AgentBackend`, so the constructors are built per
session: `bound(to: session)` returns the registry with closures that capture that session. The
registry the daemon holds for availability and `--check` is bound to a placeholder session; the
session controller binds a fresh one per start. `init(host:settings:log:)` is the daemon's;
`init(log:)` (four manifests, no constructor) and `unlinked()` stay for embedders and tests, and
`HydrangeadDaemon.init(plugins:)` takes an optional registry that defaults to the real one. The
pending text is now "not available: linked without a backend constructor".

**Configuration** (all optional, all inert by default):

```json
"sessions": { "eventBacklog": 2048 },
"plugins": {
  "executables": { "codexExec": "/opt/codex/bin/codex" },
  "acp": { "executable": "my-agent", "arguments": "--stdio" }
}
```

`plugins.executables` maps a backend id to the command its plugin runs (a name on `PATH` or an
absolute path); without an entry the plugin's default (`claude`, `codex`, `grok`, `opencode`, …) runs.
`plugins.acp` is the catch-all `acp` agent. Both are validated (an unknown id or an empty command is
a configuration error). The packaged `config.json` files are unchanged: a default install runs the
plugins' own commands from the service's `PATH`.

**The controller's installed arm** (`HydrangeadSessionController`):

- `start` makes the backend for the session, records it in the session table with its worktree (the
  request's `workdir`, else `workdir`; it must exist, else `invalidRequest`), and begins the opening
  turn when the request carries input. Without input the session sits idle until its first `send`.
  The agent runs on the host (`.host` placement; see §5 for the container placement).
- Every backend runs one process per turn (`followUpWhileRunning` is false for all five), so the
  first turn is `start(RunSpec)` and every later one `resume(ResumeSpec)` on the native session id
  the first `sessionStarted` reported. `send` therefore begins a turn when the session is idle and
  queues the input (at most 32, else `failed`) when one is running; the next turn starts when the
  stream of the current one ends. `AgentBackend.send(_:)` is not used: it exists for backends that
  take input mid-turn, and none of the five does. An attachment part is refused with
  `invalidRequest` (the host folds attachments into text before a backend sees them, and this host
  does not do so yet).
- Every `AgentEvent` is filed in a per-session log under a cursor of the daemon's own (monotonic
  from 1, independent of the provider-stamped `seq`), `sessions.eventBacklog` events deep. A stream
  that throws files an `error` event. The log is closed by `stop`, after which it stays readable
  (the 64 most recent finished sessions' logs are kept).
- `interrupt` and `skipToolCall` reach the backend (the node's `interrupt` and `skipToolCall`
  now call them; a skip needs a tool call the session has open). `stop` interrupts and shuts the
  backend down, drops the queue, denies the session's waiting approvals, ends its tool-server leases
  and finishes the log. `HydrangeadDaemon.stop()` stops every running session first.
- A session leased by an out-of-process client still has no backend in the daemon: input to it
  answers `failed` ("leased to an out-of-process client").

**Control v1: one additive verb, `sessionEvents`.** The brief asked for events over the existing
verbs. None carries a stream (a reply answers one request), so the daemon serves a *read from a
cursor*, which is what the D1 plan's §5 had anticipated ("an additive verb… announced in
`welcome.verbs`"):

- request `sessionEvents {sessionID, after?, waitSeconds?, limit?}`; reply `sessionEvents {sessionID,
  events: [{cursor, event}], next, finished, missed?}`. `waitSeconds` (capped at 60) parks the read
  until an event past `after` exists or the session ends; requests run concurrently on a
  connection, so a parked read blocks nothing. `limit` defaults to 256, at most 1024. `missed` is
  present only when the backlog moved past events the reader had not seen. `finished` means no more
  will come.
- It stays version 1: a new tag listed in `welcome.verbs`, and bodies whose optionals are omitted
  when absent. `ControlRequest.tags` and `ControlReply.tags` gained `sessionEvents` at the end.
- **Corpus:** 4 new vectors (`request/sessionEvents`, `reply/sessionEvents`, each `.cbor.hex` and
  `.json`). **One existing vector changed:** `reply/welcome`, because its `verbs` list is derived
  from `ControlRequest.tags` and gained the tag. The other 76 vectors are byte-identical. Regenerated
  with `HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1`; the README counts are now 20 requests and
  21 replies. `protocol-abi` is untouched.
- `HydrangeadControlClient.sessionEvents(_:after:waitSeconds:limit:)`; `hydrangead control events
  <session> [after [wait-seconds]]` (one read) and `hydrangead control follow <session>` (prints each
  event as a JSON line until the session ends).

**Approvals** use the existing verbs unchanged. `approvals` lists every broker's outstanding cards
(oldest first) and `approvalResolve` resolves on whichever broker holds the id; the cards a backend
raises are on the session's broker (above).

### 3.13 Validation (slice 4b)

Linux, scratch `swift:6.3-noble` container, container-local copy, `-j 2`, `--no-parallel`. The
whole-package test bundle cannot link (the sibling `*OAuthTests`, §3.11), so the run is a
container-local package declaring the Hydrangead, ToolServer and Convergence test targets only.

- `swift build --product hydrangead` and `--build-tests` build clean.
- **Tests:** 14 new in `HydrangeadSessionTests` / `HydrangeadPluginConfigurationTests` /
  `HydrangeadPurityTests`, plus the existing suites adapted (the ones that count on an absent backend
  now build the daemon over `HydrangeadPluginRegistry()`): 102 tests in 24 suites over
  `Hydrangead|HydrangeaToolServer|ControlFixture|ControlEnvelope`, three runs clean:
  - the registry's real factories build all nine ids (and the right backend type for the other
    plugins' ids); an unlinked registry still answers `notInstalled` with the SDK text; `--check`
    reports the plugins installed;
  - a `codex exec` session over a shell fake: events carry cursors 1…n, the second turn runs
    `exec resume <thread>`, a follow-up sent mid-turn is queued, a start with no input waits, the
    refusals (`invalidRequest`: duplicate id, missing workdir, attachment), a parked read returns on
    the first event and is released by `stop` with `finished`, the backlog drops the oldest and
    reports `missed`;
  - the same over the real control socket from a `HydrangeadControlClient`;
  - a Claude session whose fake CLI calls the leased server's `approve` tool: the card appears on
    `approvals`, `approvalResolve` answers it, the fake sees `allow`, the turn replays a recorded
    capture and finishes, and the argv carries `--permission-prompt-tool mcp__<serverName>__approve`;
  - an ACP session over a Python JSON-RPC fake: the host run leases the daemon's tool server (the
    server is named in `session/new`), the second turn is `session/load`, and stop releases the lease;
  - the credential port reads `credential.<kind>` and nothing else;
  - the purity test: no brand or product stem (`tools/hydrangea-purity`'s list plus `nucleic`)
    appears in `Sources/HydrangeadCore` or `Sources/hydrangead` outside comments, except the two
    delegate requirements the SDK spells (§3.3).
- **Real-binary end to end** (the debug `hydrangead`, a fake `codex` shell script first on `PATH`,
  `hydrangead control` as the client): `--check` reports the four plugins and all nine ids
  installed; `control start codexExec "say pong"` answers a session id; `control events` returns
  the cursors 1–5 (`sessionStarted` with the native id `thread-e2e-1`, `assistantText` `pong 1`,
  `turnCompleted`, `runFinished` completed); `control input` runs `exec resume thread-e2e-1`
  (`pong 2`, cursors up to 10); `control follow` printed all 10 events and exited 0 when `control
  stop` finished the session; `sessions` shows `running`, then `finished`; SIGTERM stops the daemon
  (exit 0).
- Purity 180 / 8 (unchanged), convergence 549 PASS / 0 DRIFT with `protocol-abi` 541/541 byte-identical.
  Darwin not run.

### 3.14 Slice 5 as built (2026-10-20): credentials into every run, durable sessions, observation, rung-2 placement

The first half of the original credential slice (a stored provider key reaches a run) plus the three
items slice 4b left: sessions across a restart, sessions on the node's observation surface, and the
container placement on rung 2. Provider login and OAuth refresh (A2 P10) are not part of it (§5). No
plugin changed, and no body of the control protocol gained a field.

**1. A stored key reaches every run** (finding 28). `HydrangeadBackendHostFactory.agentHost(for:
backend:)` builds each backend's `AgentBackendHost` with two wrappers over the daemon's ports:
`HydrangeadCredentialHostRuns` around the host launcher, and a `HydrangeadScopedRuntimeHost` whose
`workspaces` is a `HydrangeadCredentialWorkspaces` around the workspace adapter. Both call the kit's
existing `HydrangeaCredentialPort.agentEnvironment(for:placement:)` for the backend and merge the
result underneath the spec's own `env` (`HydrangeadCredentialEnvironment.merged`). The registry's
constructors pass the backend id, so a first turn, a resumed one, a host run and a container exec all
carry the key; with no stored key nothing changes. The daemon holds no provider vocabulary beyond the
credential port's existing variable names.

**2. Sessions survive a restart** (findings 26, 29, 31, 32). `HydrangeadSessionStore` keeps, under
`<stateDirectory>/node/hydrangea/sessions/` (0700; `HydrangeadConfiguration.sessionsDirectory`, beside
the secrets directory, no change to `HydrangeaNode/Persistence`):

| File | Holds | Written |
|---|---|---|
| `<id>.session.json` | `HydrangeadStoredSession`: id, backend, working directory, model, effort, title, the provider's session id, start and finish times | at start, when the provider's session id arrives, at stop (atomic replace) |
| `<id>.events.jsonl` | the session's `ControlSessionEvent`s under their daemon cursors | one appended line per event; the complete transcript, never trimmed (§3.16) |

(Files 0600; an id is percent-encoded into the name, so it can never name a path.) The cursor to
continue from is the last stored event's plus one, so cursors stay monotonic across a restart.

- `HydrangeadSessionController.stopAll()` (the daemon's `stop()`) ends the agents but does not finish
  the sessions; they are `resumable`. A crash needs no code: the records are already on disk.
- `HydrangeadDaemon.start()` calls `sessionController.rehydrate()` before the sockets open. A stopped
  session returns finished with its log readable; any other returns with a backend built for it, no
  process, and the new state `ControlSessionState.resumable` (additive open string). Its first input
  is a `resume(ResumeSpec)` on the stored provider session id (a `start` if the session died before
  it had one), with the stored model and effort. A record whose backend this build no longer links
  returns `unavailable`.
- A turn that was running at shutdown and the inputs queued behind it are not carried over; events
  before the restart stay readable from their cursors (§3.16). At most 64 finished sessions are kept (the existing
  cap), the oldest dropped from the store too.

**3. The node lists the daemon's sessions** (`HydrangeadNodeObservation`). It now holds the session
controller. `sessionSummaries()` maps each session to the existing `SessionSummary` (no new field; the
pin is untouched): project id the working directory and project name its last component, the title
the opening input's first line, status `running` mid-turn, `awaitingApproval` with an open card
(`pendingApprovalCount`, `firstApprovalID`, `firstApprovalIsHighRisk`), `awaitingInput` between turns
or while resumable, `idle` before any turn, `finished`; `lastSeq`, `model`, `effort`,
`worktreePath`, `createdAt` and `updatedAt` from the log. Sessions whose backend is not installed are
not listed. `sessionSnapshot` carries the summary, the last 200 events and the open approvals;
`transcriptBatch` answers `afterSeq` from the same ring.

**4. Rung-2 placement.** When the ladder took rung 2 the daemon gives its controller a
`HydrangeadSessionPlacement`; a session's `RunSpec` and `ResumeSpec` then carry a `ContainerSpec`:
the container named by `naming.sessionContainer(for:)`, image `workspaces.image`, the working
directory mounted at its own path and as the working directory, role `.sessionContainer`, the idle
timer from the policy, and one relayed `control` socket at `<runtimeDirectory>/ws/<container>.sock`
(0700 directory, short enough for `sun_path`). The plugins containerize a run exactly when the
workspace port serves containers and the spec carries a relayed control socket, so each calls
`prepare(.container(spec), session:, endpoint:)` with the session as owner; the adapter attributes
every exec to that session's lease, which is what binds the exec to the session's subject in the
kernel gate, and the provider binds the control socket before the container starts. The container's
name is recorded on the session table (the gate delegate, `reclaim` and `teardown` read it). `stop`
tears the session's containers down through the workspace host (waiting up to the drain timeout for
holds); a daemon stop does not, so a resumed session reuses its container. On the shell-only rung there
is no placement and the agent runs on the host, as before.

### 3.15 Validation (slice 5)

Linux, a scratch container (aarch64, Swift 6.3.3, root, `crun` 1.21, `busybox-static`, cgroup2), a
container-local copy of `hydrangea/` built from `HEAD` plus this slice's own directories (a sibling's
in-progress move of the Claude translation files was in the shared worktree and broke the Claude
plugin's build, so the tree was not built as found), `-j 2`, `--no-parallel`, the OAuth tests and the
unrelated test targets dropped as in §3.13.

- `swift build --product hydrangead` and `--build-tests` build clean.
- **Tests:** 116 tests in 25 suites over `Hydrangead|HydrangeaToolServer|ControlFixture|
  ControlEnvelope`, three clean runs (14 new in `HydrangeadDurableSessionTests`; one existing test
  changed: a daemon stop now leaves `[.resumable]`):
  - a `credential.openai-api-key` file under the rooted secrets lands in the fake `codex exec`'s
    environment on the first turn and on the resumed one; with no file the variable is unset; the
    merge keeps a value the spec sets; a container launch carries the key and the wrapper answers
    `servesContainers` as the wrapped port does;
  - the store: round trip, trimming to the backlog (in the file as well), a torn last line skipped,
    modes 0600/0700, ids that cannot name a path, the files below `node/hydrangea/sessions`;
  - restart in process: start, one turn, `daemon.stop()` (the list is `[.resumable]`), a new
    daemon over the same state directory: `[.resumable]` with the original start time, the events
    equal to those before (same cursors), the next input runs `exec resume thread-fake-1 … -m
    gpt-fake`, the cursors continue 6…, `stop`, another restart: `[.finished]`, events readable and
    finished, input refused with `unknownSession`;
  - the same over the real control socket from a `HydrangeadControlClient` (`sessions`
    `resumable`, the old cursor reads nothing new and nothing missed, `sendInput` resumes, `stopSession`);
  - a crash leftover (a record and events written by a store with no shutdown, plus a record for a
    backend the build does not link and a corrupt file): resumable, the cursors continue from the
    stored ones, the input resumes `native-from-before`;
  - the node: summaries before and after a restart, a snapshot, `transcriptBatch` from a sequence;
  - placement: the spec's name, mount, working directory, role, idle timeout and socket path
    (< 104 bytes); a fake-host-root daemon on rung 2 places the session in a container (the agent
    never ran on the host; the container is in the session table); a shell-only daemon does not.
- **Real crun** (`sessionExecInItsContainer`, enabled as root with `crun`, busybox and a writable
  cgroup2; it ran, 4.3 s): a rung-2 daemon over a busybox rootfs whose `/usr/local/bin/codex` is a
  shell fake; a stored key; one session turn execs in the session's container (`id -u` 0, the exec
  cgroup `0::/exec-…`, the control socket present at its guest path, `OPENAI_API_KEY` set to the stored
  key); the engine lists exactly that container and the gate holds it; the second turn resumes
  `thread-box-1`; `stop` removes the container; the daemon stops clean.
- **Real binary, restart transcript** (debug `hydrangead`, fake `codex` first in `plugins.executables`,
  a key file under the secrets directory):
  ```
  run 1: control start codexExec "say pong"  -> sessionStarted 6A5D…   (state running)
         control events <id>                 -> cursors 1-5 (sessionStarted, assistantText, usage, turnCompleted, runFinished), next 5
         SIGTERM                             -> sessions/<id>.session.json {"nativeSessionID":"thread-e2e-1","title":"say pong",…}, <id>.events.jsonl
  run 2: control sessions                    -> state resumable, same startedAt
         control events <id>                 -> cursors 1-5, next 5, finished false, missed absent
         control input <id> again            -> state running; events 6-10
         fake codex argv                     -> "… exec resume thread-e2e-1 --json … again"; key=sk-e2e-key on both runs
         control stop <id>; SIGTERM
  run 3: control sessions                    -> state finished; events 6-10 readable, finished true
  ```
- Purity 180 / 8 (`HydrangeadPurityTests` green, no brand stems in `HydrangeadCore`), convergence
  549 PASS / 0 DRIFT, `protocol-abi` 541/541 and `hydrangead-control/v1` byte-identical (no body gained
  a field, so no vector was regenerated). Darwin not run.
- Darwin, in `hydrangea/`: `swift build --product hydrangead -j 2`; `swift test --no-parallel -j 2
  --filter 'Hydrangead|HydrangeaToolServer|ControlFixture|ControlEnvelope'`. The rung-2 tests are
  Linux-only (`#if os(Linux)`); the rest run as they are.

### 3.16 The durable transcript (built 2026-10-20, after slice 5)

**DECIDED 2026-10-21:** Retain the complete transcript until the session is removed (the 82c7e1101
default stands); `sessions.eventBacklog` bounds only the in-memory ring.

**Storage.** `<id>.events.jsonl` is append-only and untrimmed. Per transcript the store keeps, in
memory, a sparse index of (cursor, byte offset) every 64 events plus the file's whole-line size, first
and last cursor. `load()` scans each file once (256 KiB chunks, nothing but the newest `backlog`
events retained) to build it and returns that tail as the controller's ring; the cursor to continue
from is the last stored cursor plus one, so cursors stay monotonic across restarts.

**Read.** `HydrangeadSessionController.events` serves from the ring when the reader's cursor is inside
it; when `after + 1` is below the ring's first cursor it asks `store.events(id, after:, limit:)`,
which seeks to the last index entry at or before `after + 1` and scans forward, so a read costs at
most one stride of lines plus the page, wherever it starts. `transcript(_:afterSeq:)` (the node's
`transcriptBatch`) pages the same way when the ring does not reach back to the start of the file.
`missed` is now computed from the first event actually returned: it appears only when the cursor
predates what disk holds (a gap after a failed write, or a store-less daemon's ring), which a
session retained until removal does not otherwise produce.

**Crash repair.** A final record without its newline (a crash mid-append) is dropped on load, the
file truncated back to the last whole line, and a line named to stderr
(`dropped a N-byte partial last record`). Appends also write at the whole-line size, so a cut record
can never be glued to. A corrupt record in the middle is skipped and named; the rest stand.

**Removal.** `store.remove` deletes the record and the transcript. The controller calls it when a
start reuses a finished id, when the oldest finished sessions are dropped past 64
(`maxFinishedLogs`), and when a stop forgets a session restored for a backend the build no longer
serves. A `stop` of a live or resumable session finishes it and keeps its transcript readable (late
readers and a restart still see it) until one of those; deleting at the stop itself would take the
final events from a reader parked on the session.

**Disk growth.** One file per session, one line per event; no per-session or global byte cap. The
steady state is bounded by 64 finished transcripts plus the live and resumable ones (a resumable
session that nobody stops is kept indefinitely). A long agent session is typically MBs, not GBs, but
`/var/lib/hydrangead` should be sized for it and an operator removes space by stopping sessions. An
index of 64-event stride costs 16 bytes per 64 events in memory.

**Wire.** No body gained a field (`missed`, `next`, `finished` already existed); the
`hydrangead-control/v1` corpus is byte-identical.

**Tests** (`HydrangeadDurableSessionTests`): `storeRoundTrip` (changed: the file keeps all ten, a
torn tail is cut), `storeServesAnyCursor` (365 events across several strides and reopens; reads from
0, on/before/after index entries and the last cursor, in pages of 7, 25 and 1000: complete, ordered,
duplicate-free), `partialTailIsRepaired` (half a record without a newline; dropped with the log line,
the file shrinks, later appends and reads are whole), `removalDeletesTranscript`,
`transcriptBeyondTheRing` (backlog 3, three turns across two restarts: any cursor reads whole in
pages of 2, no `missed`, cursors 1…n, the node transcript from disk, stop then restart still reads
finished, a new start under the id begins at cursor 1).

### 3.17 Slice 5b as built (2026-10-21): provider login and OAuth refresh

The credential half of D2 (A2 P10 on the daemon). Every provider fact is the plugin's: the daemon
drives each linked manifest's `AgentLoginFlow` (`HydrangeadLoginProvider.linked`) and names no
endpoint, client id or credential-file field. The purity test still reads zero brand or product stems
in `HydrangeadCore` and `hydrangead`; the only provider spellings are the variable names the port
already carried (`CLAUDE_CODE_OAUTH_TOKEN`, `CODEX_HOME`, `GROK_HOME`).

**Control protocol: CLI only.** §5 named no login verb, so none was added. `hydrangead login` is a
local command, not a control-v1 verb: the secret it handles must not cross a socket that a group may
reach. `hydrangead-control/v1` is byte-identical (no tag, no body field; `welcome.verbs` unchanged);
the one visible effect on the wire is a string in the existing `status.node.problems` list
(`credentials <provider>: NEEDS LOGIN: …`).

**The store** (`Credentials/HydrangeadCredentialStore.swift`). The rooted secrets directory
(`<stateDirectory>/node/hydrangea/secrets`, 0700, files 0600), one file per kind, `credential.<kind>`:
a static key stays UTF-8 text; an OAuth kind (`claude-oauth`, `codex-auth`, `grok-auth`) is the
provider's own credential file as its plugin codec writes it, so it is a login the provider's CLI
would use. Beside it: `credential.<kind>.status` (JSON: `state` signedIn|needsLogin, `refreshedAt`,
`attemptedAt`, `detail`; never a token), and for Codex and Grok `home/<kind>/auth.json`, the home the
CLI is pointed at. Every write is a 0600 temporary file in the same directory, `fsync`ed and renamed
over the target.

**The port** (`HydrangeadCredentialPort`, now `init(directory:oauth:)`). A stored API key still
outranks the subscription login (as in the CLIs), then:

| Backend | Subscription login | Placement |
|---|---|---|
| Claude | `CLAUDE_CODE_OAUTH_TOKEN` = the access token, only while unexpired | host and container |
| Codex (`codex`, `codexExec`) | `CODEX_HOME` = the daemon-kept home holding `auth.json` | host only |
| Grok | `GROK_HOME` likewise | host only |

`freshAccessToken(.claudeOAuth/.grokAuth)` and `subscriptionPlan(.codexAuth)` answer from the same
store; `secret()` answers nil for an OAuth kind, so a refresh token is never handed out. A kind that
needs a new sign-in is served as nothing (the CLI then emits its own authentication diagnostic). The
existing launch wrappers (`HydrangeadCredentialHostRuns`, `HydrangeadCredentialWorkspaces`) merge the
port's environment unchanged, so a host run, a resumed turn and a container run all get it; no plugin
changed and the wrapper still forwards every requirement.

**Refresh** (`HydrangeadOAuthCredentials`, an actor). `ensureFresh(kind)` runs before a run (the
port calls it) and `startTimer(interval:)` runs `refreshAll()` on `credentials.refreshCheckSeconds`
(default 600), plus once at `start()`. A login is due when `credentials.refreshAfterSeconds` (default
3600) have passed since its last sign-in or refresh. The call goes through the plugin's
`AgentLoginFlow.refresh`; a success is validated with the codec, written, and the CLI's home copy
rewritten if one exists.

- Concurrent callers for one kind share one in-flight refresh (a rotating refresh token is spent once).
- `invalidGrant` (the plugin's `refreshRejected`: 400/401 for all three) marks the kind `needsLogin`:
  the port serves nothing for it, no further request is made for it, `--check` and `control status`
  say so. A credential file written after the rejection (a copied or migrated login) clears the mark.
- A transient failure (network, 5xx, an unusable body) keeps the login in use, records the attempt and
  retries after 60 s.
- A copy the CLI refreshed in its home that the plugin codec judges newer (`shouldReplace`) is adopted
  before anything is refreshed, so the daemon does not spend a token the CLI already rotated away.

**Login** (`HydrangeadLogin`, `hydrangead login [--config p] [--port n] [--paste v] [<provider>]`).
`begin` makes the plugin's PKCE material and consent URL; the command prints it, the person opens it
on any machine, and pastes back what the browser got: the code the provider's hosted page shows
(Claude, whose flow has `pasteRedirectURI`; `code#state` is checked by the plugin), or the whole
address the browser was sent to (Codex's pinned `localhost:1455` redirect, Grok's loopback with any
port; the address will not load, which is the point). A bare code is accepted too, a state that came
back must be the attempt's, an `error=` redirect is reported, the exchange goes through
`AgentLoginFlow.exchange`, the result must be a login the codec accepts, and only then is it stored
(status signedIn; the CLI's stale home copy removed). No flow here has a device-authorization grant,
so there is no device-code mode. Nothing listens: no browser and no listener on the host. The
command checks the secrets directory is writable before printing the address, because it must run as
the daemon's account (`sudo -u hydrangead hydrangead login codex`). With no provider it lists the
providers and the state of each login.

**`--check`** gains a `credentials` section (`HydrangeadCredentialReport`): per login `signed in,
refreshed 12m ago` / `NEEDS LOGIN: … ; run \`hydrangead login codex\`` / `not signed in; run …`,
and per static key `stored` / `not stored`. It reads files only (no request, no secret printed).

**Configuration** (`credentials`, all optional): `refreshAfterSeconds` (3600), `refreshCheckSeconds`
(600), and the test knob `endpointOverride` (`scheme://host[:port]`) that replaces the origin of every
login and refresh request, so the real binary can be run against a stand-in token server. Package.swift
did not change: `HydrangeadCore` already linked the three plugin products.

**Tests** (34 in 8 suites, `HydrangeadCoreTests`): the store (0600/0700, atomic replace, status,
`prepare`); codec round-trips for Claude, Codex and Grok through each plugin's own decoder (valid,
refresh token, freshness, newest-wins, byte-for-byte storage); refresh success, a response without a
refresh token (lineage kept), rejection (state, port serves nothing, one request only, a newer file
re-arms it), transient failure with back-off, single-flight, adoption of the CLI's copy, the timer,
and a never-signed-in kind; the port (Claude's token in host and container, expiry, API key outranks,
Codex and Grok homes, nothing in a container, `secret()` nil for OAuth kinds, plan, daemon wiring);
login (begin per provider, address/query/bare-code paste, Claude `code#state`, wrong state, denied,
empty paste, exchange refused, unusable body, clears `needsLogin`, the parser); the real `URLSession`
transport over a loopback fake token server for all three providers (sign-in, refresh, rejection,
unreachable); the `--check` report and `status` problem; the configuration.

**Validation** (Linux, scratch container, a `git archive HEAD` tree plus this slice's files, `-j 2`,
`--no-parallel`). `swift build --product hydrangead`; `swift test --filter
'Hydrangead|HydrangeaToolServer|ControlFixture|ControlEnvelope|LoginFlow|AgentLoginFlow'`: 176 tests in
37 suites green (the 34 new ones three consecutive clean runs). A real-binary run (`/tmp` Python fake
token server, `credentials.endpointOverride`): `hydrangead login codex|claude|grok` each signed in
by pasting (the Codex and Grok redirect addresses, Claude's `code#state`), a wrong state refused with
the stored login untouched, files 0600 in a 0700 directory, `--check` showing the logins and no secret;
then the daemon refreshed all three on its timer, the server was switched to answer 400, `--check`
and `control status` reported NEEDS LOGIN for all three, no further requests were made, and a new
`login codex` brought it back (25 checks, 7 clean runs). Purity 180 / 8, convergence 549 / 0,
protocol-abi 541 / 541, `fixtures/hydrangead-control/v1` untouched. Darwin not run. The Darwin
commands, from `hydrangea/` on a Mac (the code is portable: `FoundationNetworking` and `Glibc` are
conditional, the loopback server in the tests uses plain BSD sockets):

```sh
swift build --product hydrangead
swift test --no-parallel --filter 'HydrangeadCredential|HydrangeadOAuth|HydrangeadLogin|HydrangeadCoreTests|HydrangeadControl|ControlFixture|ControlEnvelope|LoginFlow|AgentLoginFlow'
# and the real-binary pass: a config with credentials.endpointOverride at a local stand-in token
# server, then `.build/debug/hydrangead login --config <cfg> codex`, paste the redirect address
python3 -B ../tools/hydrangea-purity/check.py && python3 -B ../tools/hydrangea-convergence/check.py
```

## 4. Findings

1. **No `UnavailableBackend` stub is possible as A2 §4.1 sketches it**: `AgentBackend.id` is a
   `static` requirement, so one stub type cannot stand for nine ids. The daemon's registry throws
   instead. *Resolved by owner decision 2026-10-16:* the registry reports `notInstalled(backendID)`,
   there is no stub type, and `id` stays static. Slice 2's session controller and the control
   protocol's `notInstalled` error carry that answer.
2. **The SDK server multiplexes one server per host**, where the app creates a server per
   host-placed lease. Token revocation on release (`ControlSocketServer.cancel(token:)` on every
   listener) gives the same isolation; a released lease's in-flight calls end.
3. The approval wire encodings (`behavior`/`updatedInput`, `decision`/`reason`) exist twice now: the
   app's `NucleicApprovalWire.swift` extensions and `ToolServerWire`. They are pinned to the same
   bytes; the app copy goes when the app adopts the server.
4. Linux test discovery needs the index store: `swift build --build-tests --disable-index-store`
   fails at the discovered-tests step, so test builds keep the index on (and `-j 1` on a 3-4 GiB
   scratch container; `-j 3` was OOM-killed).
5. `HydrangeadProcessSupervision.terminate` signals the process, not its tree. A child that
   outlives a killed shell keeps its pipes open. Tree kill (a process group per launch) comes with
   A2 P11's process host (slice 6).
6. In the hydrangeaos-agent image, `/bin/sh`, `bash` and `dash` are all hydrashell, and `$!` is empty
   there. The end-to-end script therefore drives start and stop from Python.
7. A top-level `Task {}` in `main.swift` runs on the main actor, so `--check` must not block the main
   queue on a semaphore (it deadlocked once). It uses `dispatchMain()`.
8. **A Linux daemon cannot pair yet, because the node has no inbound listener on Linux.**
   `HydrangeaListenerFactory.live` builds the LAN listener only `#if canImport(Network)`. With
   `node.transports: ["lan"]`, the server stays `off` with "LAN transport is unavailable in this
   build". The outbound mesh client is also `off`, so `pairingOpen` answers `nodeUnavailable` and so
   does `pairingJoin`. Tailnet needs TailscaleKit, which is not built for Linux, and relay needs a
   relay. The control surface for pairing is built and answers correctly. The inbound-confirmation
   path is tested in process through the node control delegate. What is missing is a node change:
   a NIO LAN `SyncListener` and LAN address enumeration for Linux. That is a prerequisite of
   headless pairing (slice 7) and of D2, and it belongs to the node, not D1.

   *Resolved 2026-10-16 (node, uncommitted).* `HydrangeaMesh/NIOLANTransport.swift` adds
   `NIOLANListener` (a `SyncListener`) and `NIOLANChannel` (a `FrameChannel`, accepted or dialed)
   over SwiftNIO. They are compiled where Network.framework is absent and Glibc or Musl is present.
   They carry the same bytes as `LANListener`/`LANDialChannel`: 4-byte length-prefixed frames, with
   Noise and CBOR above them. Keepalive is 15 s idle, 15 s interval and 3 probes; `TCP_NODELAY` is
   on.
   - `HydrangeaListenerFactory.live` builds the NIO listener off Darwin. `MacPeerDialer` dials
     `.lan` endpoints through `NIOLANChannel`.
   - The interface scan (`LANAddress`, getifaddrs) now runs on Linux too. It prefers
     `eth*`/`en*`/`wl*` and ranks `docker0`/`br-*`/`veth*` and the like last.
   - `TransportSelection.lanListener` (`LANListenerConfiguration`: `bindHost`, a strict `port`, and
     `advertisedHosts`) is additive and is not encoded when nil. It lets a headless host say where
     to bind and what to publish. `hydrangead`'s configuration does not expose it yet; that is a
     slice-3/7 item.
   - **Discovery stays manual.** Off Darwin there is no Bonjour advertisement and no browse, and a
     `.bonjour` endpoint is undialable. Peers reach the node through the addresses it publishes:
     the pairing payload's LAN candidates, the paired-device row's `PeerAddresses`, and the
     rendezvous record. Rendezvous discovery is portable.
   - A real two-node e2e passes on Linux:
     `HydrangeaNodeTests/Linux/LinuxNodePairingEndToEndTests`. It uses the production factory and
     dialer, real TCP on loopback, and the full XXpsk0 → IK ceremony, and it syncs one session
     summary.
   - Two real `hydrangead` processes in one container also pair through `hydrangead control pair
     open | requests | accept | join`. The code carried the container's IPv4 and its IPv6 ULA.
     Both list each other in `pair devices`, and both report `server`/`client` `running` with no
     node problems.
   - **Caveat for a second daemon under the same user.** The node's `.live` persistence ignores
     `stateDirectory`: Application Support, user defaults and the secret directory are per user.
     So a second daemon run by the same user collides on the host identity ("startup persistence
     preparation did not verify"). The e2e isolates each daemon with its own `HOME`,
     `XDG_DATA_HOME`, `XDG_CONFIG_HOME` and `NUCLEIC_SECRETS_DIR`. *Resolved in slice 7 (§3.9):*
     the node's persistence is rooted at `stateDirectory/node`, and the e2e now needs only two state
     directories. That e2e had also run as root; as a non-root user it exposed finding 20.
9. **The node control delegate spells two gated stems.** `HydrangeaHostControlDelegate` requires
   `setSessionAutoShip` and `setSessionShipBranch`, so every conformer carries `autoship` and
   `shipBranch` identifiers. They are baselined MIGRATE in
   `tools/hydrangea-purity/baseline.json`. That is the migration debt: renaming the two
   requirements on the SDK delegate is a wire-neutral SDK rename (§10.9) for a later slice, and it
   retires these rows together with the `HydrangeaHostDelegate.swift` ones.
10. **Durability does not construct on Linux.** `status.problems` shows "Couldn't construct
    Hydrangea durability: HydrangeaProjectKeyStoreError error 14". The daemon holds no projects, so
    this harms nothing yet. D2 (stores) and C5 (leases) will meet it; it is a node and key-store
    item.

    *Root cause and fix, 2026-10-16 (uncommitted; a decision for owner review).* Error 14 is
    `HydrangeaProjectKeyStoreError.inventoryReconciliationRequired`. It is not a filesystem,
    permission or xattr problem. (The virtiofs-`TMPDIR` failure of `HydrangeaKeyCustodyTests` is
    unrelated; it is a test-environment issue.)
    - Without the Security framework, `HydrangeaDurabilityEscrowSeam.live` is the recover-only
      `.runner(recoverGeneration: nil)` seam. That seam mints nothing, so the factory installs no
      producer inventory.
    - The standalone release closure,
      `HydrangeaService.releaseStandaloneProjectKeyCustodyAfterReconstruction`, threw whenever the
      inventory was nil. That was by design, and a test pinned it. Every standalone Linux node
      therefore failed durability construction.
    - The fix: with no inventory, a **self-contained receiver** may release. That is a custody
      that cannot mint and has no external key source
      (`HydrangeaKeyCustody.hasExternalKeySource`, new). Its reconstruction is custody's own:
      retry suppression persistence, suppress and purge suppressed or unresolved slots, purge
      everything if `purgePending`, then release. It never mints. It serves only keys delivered
      into its own `keys/`.
    - Two cases still fail closed with error 14:
      - a producer without an inventory;
      - a runner whose seam reads a vault, because the vault's revocations live where Core cannot
        prove them.

    `HydrangeaDurabilityEscrowSeamTests` pins all three cases.
11. **Unavailable sessions accumulate until stopped.** A start whose backend is not installed keeps
    its record, so input to it can answer `notInstalled`. It is the same state a session moved onto
    this host would be in. Records are in memory and forgotten by `sessionStop` or a restart.
    *Resolved in slice 3:* `sessions.maxUnavailable` (default 32) caps them and the oldest are
    reaped (§3.7).
12. **A relayed socket is a bind mount of one inode, and a listener that comes back is another.**
    On rung 2 the container bind-mounts the control socket's file. The tool server stops a
    socket's listener (and unlinks the file) when the last lease that bound it goes, and the next
    turn's lease binds a new one at the same path. A container left running across those turns
    would keep the old, dead inode. `HydrangeadContainerExecProvider` therefore records each
    relayed socket's identity at start, as device, inode and change time (a deleted file's inode
    number may go to its replacement, so the inode alone is not enough), and stops and recreates
    an idle container whose socket changed. A *held* container is never touched: the socket
    outlives its leases there. Nothing in K2 or the server had to change.
13. **The v1 `leaseOpen` verb is host-placement only.** Rung 2 container leases are made through
    the daemon API (`leaseForClient(placement: .container(spec))`) and the workspace adapter,
    because a `ContainerSpec` has no wire form. The session controller of slice 4 builds the spec
    itself, so the wire needs no change for it. A control client that wants a container lease
    would need a spec-by-name verb; none is planned.
14. **A signaled host child reports the signal number, as `Process` did.** The `posix_spawn`
    launcher keeps that convention (`wait()` is 9 for SIGKILL), unlike the container engine
    (`128 + signal`, as K2's handle reports). The two differ today; consumers that classify an exit
    must read both, or A2 P11's process host should settle one.
15. **`Process` on Linux hangs on a child that leaves a daemon behind** (swift-corelibs-foundation
    detects exit through an inherited socket; see the K2 note on `CorelibsProcessInheritedSocketHang`).
    `HydrangeadHostLauncher` now spawns with `posix_spawn`, closes every descriptor above stdio in
    the child and reaps with `waitpid`. A test launches a shell that leaves a background job and
    requires `wait()` to answer while the job still runs. The Darwin branch keeps `Process`
    (compiled, not run).
16. **The control listener's refusal could be lost to a reset.** It wrote the `unauthorized` frame
    and closed with the peer's `hello` still unread, so the kernel could reset the connection and
    the peer never read the frame (one failure in about six full-suite runs, under load). The
    listener now half-closes, discards what the peer sends for up to a second, then closes.
17. **Rung 2 decides once, at construction.** The daemon reads the ladder when it is built and
    registers the container provider only if rung 2 was chosen. A kernel that gains its writer
    parameter, a `crun` installed after start, or a changed cgroup is noticed at the next restart,
    and `--check` (which probes again) shows it before then.
18. **An ordinary-user daemon with `CAP_MAC_ADMIN` and `CAP_DAC_OVERRIDE` would pass the kernel's
    writer check**, but rung 2 also needs uid 0 (crun without a user namespace, cgroups created
    under the cgroup2 mount). The daemon's gate probe adds that: "run hydrangead as uid 0 (this
    process is uid N)".

19. **A daemon under an account with no home failed its paired-devices gate (slice 3's "node
    persistence problem").** The cause was the per-user paths, not permissions: `nobody`'s home is
    `/nonexistent`, so Application Support (`~/.local/share`) and the legacy paired-devices file
    could not be created. Rooting the persistence at the state directory removes the dependence
    (§3.9). The same rooting makes the secrets 0600 files below the state directory on every
    platform, including Darwin, where a LaunchDaemon account has no login keychain.
20. **TCP_NODELAY was set at the wrong socket level in the NIO LAN transport, so a non-root node
    could neither dial nor accept.** `NIOLANTransport` used `ChannelOptions.socketOption(.tcp_nodelay)`,
    which NIO applies at `SOL_SOCKET`. There the value 1 is `SO_DEBUG`, which needs
    `CAP_NET_ADMIN`. A root process set `SO_DEBUG` silently (so the slice-2 root e2e and the node
    pairing test passed); any other uid got `EACCES` in channel initialisation: `strace` showed
    `setsockopt(SOL_SOCKET, SO_DEBUG, [1]) = -1 EACCES`, then `close`, and a dialer never reached
    `connect()` (`pair --code` answered `pairingFailed: unreachable` at once). The accepted-child
    option had the same flaw. Fixed in `NIOLANTransport.swift` (both options are now
    `ChannelOptions.tcpOption(.tcp_nodelay)`); proven by the non-root two-daemon e2e (§3.10). No unit
    test: the option is applied inside NIO's channel initialiser and `NIOLANChannel` keeps its
    channel private, so an in-process test as root cannot see the difference; only a non-root
    process fails.
21. **Even root cannot use the control socket unless it is in the allowed group.** The authorizer
    admits the daemon's own uid or a member of `control.allowedGroups`. Root is neither, so
    `sudo hydrangead control …` answers `unauthorized` (§3.10). That is deliberate and consistent
    with the kernel-checked model; the packaged README says to `usermod -aG hydrangead <user>`.
22. **The LAN port is still remembered in user defaults.** *Resolved in slice 4a (§3.11): a rooted
    node keeps it in `<root>/hydrangea/legacy/lan-port`; the app path is unchanged. The other
    `HydrangeaMesh` defaults readers named below remain.* `HydrangeaTransportManager` reads and
    writes `nucleic.sync.lanPort` in `UserDefaults.standard`, so daemons that share a user share that
    preference: the second falls to an ephemeral port because the remembered one is taken. It is
    harmless (the pairing code carries the real port), but it is the one remaining per-user
    persistence the rooted runtime does not cover, in `Server/`, outside slice 7's scope. Likewise
    the other `UserDefaults.standard` readers in `HydrangeaMesh` (tailnet transport set, relay
    access, wide-area discovery) are not rooted; none of them is on the headless path today.
23. **Events needed a verb the brief did not list (slice 4b).** The control protocol had no
    stream and no verb a backend's events could ride, and a reply answers one request. A
    read-from-cursor verb (`sessionEvents`, §3.12) is the smallest addition that serves a follower
    with one request in flight; it is additive and stays version 1, but it did change one existing
    vector: `reply/welcome`, whose `verbs` list is derived from the tag list. A true server push
    (an `event` reply tag with the subscription's id) would be a larger change to the client, which
    owns one reply per request id, and was not needed.
24. **Host runs use the daemon's launcher, not the factory's process host (slice 4b).** The P11b
    report builds the backend host with `init(factory:…)`, which launches through the factory's
    `AgentProcessHost` (Foundation `Process`). The daemon uses `init(runtime:hostRuns:…)` with
    `HydrangeadHostLauncher` so an agent CLI that leaves a helper behind cannot hold the daemon's
    exit watch open (the corelibs `Process` socket gotcha, §3.2). `makeProcessHost()` is kept for
    the factory shape. If P11 later gives the SDK one process host with that property, the daemon
    can drop its launcher.
25. **A stored provider key did not reach a cold host run (slice 4b).** *Resolved in slice 5
    (§3.14).* The credential port was wired and read `credential.<kind>` from the rooted secrets
    directory, but the backends consult `credentials.agentEnvironment` only on their prewarm paths
    (Claude, Codex app-server); a cold host run started the CLI with the daemon's own environment.
    The daemon now merges the port's environment into every process spec its backends launch (host
    run or container exec). What remains of this finding is provider *login* and OAuth refresh
    (A2 P10): OAuth kinds still answer nil, and the packaged service account has no home, so a CLI
    login there still needs `CLAUDE_CONFIG_DIR`/`CODEX_HOME`-style variables in the unit.
26. **Sessions did not survive a daemon restart (slice 4b).** *Resolved in slice 5 (§3.14).* The
    sessions, their queues and their event logs were in memory; a restart ended the agents and
    forgot the sessions. The session table and the latest `sessions.eventBacklog` events of each
    are now on disk under the node's rooted persistence, and a restart brings them back
    `resumable`. What is still lost is a turn that was running and the inputs queued behind it,
    (events past the backlog were lost until the durable transcript, §3.16).
27. **One process per turn means `AgentBackend.send` is unused.** None of the five backends takes a
    follow-up mid-turn (`followUpWhileRunning` is false for all), so the controller queues and
    resumes. If a backend gains mid-turn input, the controller's queue is where it would be used.
28. **Credentials ride on the ports, not in the plugins (slice 5).** The brief was a host-neutral
    way for every run to see a stored key. The backends already take their credential port from
    their `AgentBackendHost`, so the daemon wraps the two ports a launch passes through:
    `hostRuns` (`HydrangeadCredentialHostRuns`) and the runtime host's workspace port
    (`HydrangeadScopedRuntimeHost`, whose `workspaces` is a `HydrangeadCredentialWorkspaces`). Each
    merges `credentials.agentEnvironment(for: backend, placement:)` into the `ProcessSpec`
    underneath its own `env`, so a value a backend sets deliberately wins. A wrapper over a port with
    defaulted requirements must forward every requirement, defaults included (`servesContainers`,
    `launch(observing:)`, `probeControlPlane`, `requestRecovery`, `noteRunActivity`, `detachRun`,
    `attachRun(onLoss:)`), or the wrapped port silently answers the protocol's default instead of
    its own; a test pins `servesContainers`. The Claude and Codex app-server prewarm paths still
    ask the port themselves and get the same value, so the merge is idempotent. No plugin changed.
29. **A daemon that stops no longer finishes its sessions (slice 5).** `HydrangeadSessionController.
    stopAll()` used to run the same path as `stop`: finish the session, close its log. With a
    store that would erase the sessions the store exists to keep, so `stopAll()` now ends only the
    agents (interrupt, shut down, end the tool-server leases, deny the waiting approvals), leaves the
    records unfinished and the session `resumable`, and wakes parked readers with nothing new. A
    crash takes the same road with no code at all: the records written at start and at the
    provider's session id are on disk, and unfinished means resumable. `stop` (the verb) is the only
    thing that finishes a session. The slice-4b test that expected `[.finished]` after a daemon stop
    now expects `[.resumable]`.
30. **`ControlSessionState.resumable` is an additive open-string value (slice 5).** A client that
    predates it reads an unknown state, as the open-string rule says. No body gained a field, so
    the corpus (`hydrangead-control/v1`) is byte-identical and `welcome.verbs` is unchanged.
31. **The event ring is written through, one append per event (slice 5).** The store appends each
    event as a JSON line and trims the file to the backlog when it passes twice that, so a long
    session costs one small write per event and a rewrite every `eventBacklog` events. A torn last
    line (a crash mid-write) is skipped on read; an unreadable record is skipped and named on
    standard error rather than keeping the others from coming back. A disk that cannot be written
    reports once per failing call and the session runs on from memory: a full disk must not stop an
    agent.
32. **A rehydrated session has a backend but no process.** The controller builds the backend through
    the registry (bound to the session, so the session's broker and credential scope are right) and
    holds it idle; the next input is a `resume(ResumeSpec)` on the stored provider session id, or a
    `start` when the session died before it reported one. A record whose backend this build no longer
    links comes back `unavailable`, like a start for an absent backend, and `stop` forgets it and its
    files.

33. **A daemon-kept `CODEX_HOME` also relocates Codex's session files (slice 5b).** Codex reads its
    login from `$CODEX_HOME/auth.json` and writes its rollouts under the same directory, so a host
    run pointed at the daemon's home (`.../secrets/home/codex-auth/`) keeps `sessions/…` there, one
    home shared by every session. Resume works (every run gets the same home). The Codex plugin's
    step-boundary reader finds a rollout under the container's `CODEX_HOME`, else *this process's*
    `CODEX_HOME`, else `~/.codex`; it does not read the spec's env, so a checkpoint on a daemon-login
    host looks in the wrong place. Step boundaries are off by default and unexercised on the daemon;
    when they are wanted, either the daemon sets `CODEX_HOME` in its own environment to the same
    directory or the plugin reads the run's env.
34. **Two writers can rotate one refresh lineage (slice 5b).** The daemon's refresh and a CLI that
    refreshes inside its home both spend the same refresh token. The daemon adopts a newer copy from
    the home before it refreshes (the plugin codec's `shouldReplace`) and rewrites the home after it
    refreshes, which closes the sequential case. A CLI that is mid-turn while the daemon rotates the
    token keeps the old one in memory until it re-reads the file; a provider that rejects the stale
    token on the CLI's next refresh is the residual window. The default refresh interval (an hour,
    far below the providers' token lifetimes) keeps the daemon's rotations rare.
35. **A Codex or Grok login does not reach a session container (slice 5b).** The home variable names
    a directory on the host, which means nothing inside a container, so the port answers nothing for
    those backends in a container placement (Claude's token is an env var and works anywhere). Serving
    it needs the home mounted into the session container (read-write, so a CLI refresh lands in the
    daemon's copy) from `HydrangeadSessionPlacement`, per backend so a Claude session does not see
    Codex's login. Not built: rung 2 sessions on those two backends run without a subscription login
    until then, and with a stored API key as before.
36. **`credentials.endpointOverride` is a test knob, not a product feature (slice 5b).** The plugins
    hard-code their token endpoints (correctly: they are the provider's), so the only way to run the
    real binary against a stand-in server is to rewrite the origin in the daemon's transport. It
    rewrites scheme, host and port and keeps the path, and is absent in the packaged configuration.
    The consent URL is not rewritten (nothing fetches it).
37. **`hydrangead login` has to run as the daemon's account (slice 5b).** The secrets directory is
    0700 and owned by the service account, so the command probes it for a write before printing the
    consent address, rather than after the person has signed in, and says to use `sudo -u hydrangead`.
    The daemon needs no restart: it reads the files at use and on its timer.
38. **The immediate refresh at `start()` runs before the control socket is bound (slice 5b).** It is
    a background task, so a `hydrangead control status` issued in the first moments of a start can
    find no socket yet, as it could before; the refresh does not delay readiness.

## 5. What remains after slice 5b

Slice 4b built the host side of "plugins run" (§3.12); slice 5 built the rest of the original
slice-4 list (the container placement, session observation) and the stored-key half of the credential
slice (§3.14); slice 5b built provider login and OAuth refresh (§3.17). What is left:

- ~~**Subscription logins in session containers, and the node's credential delegate** (finding 35).
  Codex and Grok logins reach host runs only; mounting the daemon's home into the session container
  on rung 2 is the missing piece. The mesh side (`HydrangeaCredentialDelegate`, which lands sealed
  credentials by kind) is not backed by this store yet: a credential a peer pushes does not reach
  `credential.<kind>`. Neither is needed to run D2's host-placed sessions; both are needed before a
  rung 2 runner drops its app-managed logins.~~ **Built 2026-10-24 (committed on dev):** per-session
  homes in rung-2 containers (fa71a9e63, below) and the node's credential delegate on the store
  (5e1912b94, below). Not yet run on a real mesh pairing.
- **Per-session Codex and Grok homes (fa71a9e63, 2026-10-24; owner decision 2026-10-23).** Claude
  needs no home (`CLAUDE_CODE_OAUTH_TOKEN` works in any placement); Codex and Grok are served as
  `CODEX_HOME`/`GROK_HOME` pointing at a host directory, which a container could not see. One shared
  home mounted read-write into every container would let each session read the others' (`CODEX_HOME`
  also holds Codex's rollouts), so each session gets its own: `secrets/session-homes/<kind-stem>/
  <session>/auth.json` (session ids restricted to `[A-Za-z0-9-_.]`; `.` and `..` get none), a
  sibling of the daemon's own home, mounted read-write at `credentialHomeGuestPath(kind)` =
  `/run/hydrangea/credentials/<kind-stem>` for `.codex`/`.codexExec`/`.grok` only.
  `HydrangeadSessionPlacement` holds `credentialHome` and `discardCredentialHomes` closures; the
  controller computes the home before building the spec at start and rehydrate and discards it on
  stop and in `finishSession` (`stopAll` keeps it: the session can resume). The port's container
  branch answers `CODEX_HOME`/`GROK_HOME` = the guest path when the spec carries the mount and the
  login is usable (a stored API key still wins); `.vm` answers nothing. OAuth refresh runs
  `followStoredLogin` on every pass: a session copy is rewritten only when the stored login is
  newer, and a copy at least as new is the CLI's and is adopted (`adoptCLICopy` picks the newest
  across the daemon's home and every session home). `hydrangead login` removes only the daemon
  home's login file, so a running container's mount stays valid. **Residual:** a container's mounts
  are fixed at creation, so a login made after the container exists reaches it only after stop and
  recreate. Tests: 71 in 12 suites on Linux, including the real-crun `sessionExecInItsContainer`
  with a fake codex printing `$CODEX_HOME/auth.json` byte-equal to the stored login.
- **The node's credential delegate (5e1912b94, 2026-10-24; D1 §5, C5 §8.16).**
  `HydrangeadCredentialDelegate` (a `HydrangeaCredentialDelegate` over `HydrangeadCredentialStore`)
  was missing from `HydrangeadNodeFactory.make`, so the node offered and landed nothing.
  `credentialNeed` lists the linked login kinds that are absent or `needsLogin`, and a provider's
  API key only when that provider has no usable login (a provisioned key cannot outrank the
  daemon's subscription login), minus tombstoned kinds, plus the daemon's X25519 sealing public key
  (`secrets/credential-sealing.key`, 0600, created on first use, never logged).
  `landCredentialProvision`/`Update` open each `SealedCredentialRecord` with the private key and the
  kind as additional data, refuse project-key bundles, unknown kinds, blank text, unopenable boxes
  and logins the plugin codec rejects, write only what is newer, mark the status signed in, delete
  only the daemon home's CLI copy, rewrite every per-session home in place, and return the landed
  kinds. Both seals return nil (the daemon hands out no material); `beginAgentLogin` finishes at
  once with a "run `hydrangead login <provider>`" failure (login stays CLI-only, §3.17).
  `HydrangeadNodeObservation` advertises `canReceiveSealedCredentials`, so a connecting Mac or peer
  sends its `credentialManifest` and the daemon answers with `credentialNeeded`. The app seals the
  provider's own credential-file bytes (Codex and Grok `auth.json`; the Claude Keychain item in
  `.credentials.json` layout; API keys as UTF-8); the node pins the sending device at handshake and
  requires `approve` scope on the provision path. Tests: `HydrangeadCredentialDelegateTests`.
  `hydrangead-control/v1` is unchanged.
- **Opt-in workspace lending (5e1912b94, 2026-10-24; owner decision 2026-10-23: the daemon lends
  only on opt-in, the app grantor never serves runs, no app UI).** `HydrangeadNodeFactory.make`
  threads `credentials`, `workspaceLeases` and `leaseServing`. The enabling config stanza:

  ```json
  "leases": { "serve": ["sessionContainer"], "servesRuns": true }
  ```

  on a rung-2 daemon. `HydrangeadConfiguration.leases { serve: [WorkspaceClass] = [], guestBridgePort
  (defaults to the control bridge port), servesRuns = false }`; an absent section is tolerated, a
  host is rejected, and classes with no provider on this host are dropped. A default config lends
  nothing and keeps its bytes. The resolver and `configureRunLeases` are described in the C5 plan
  §8.22.
- **Open question — refresh-token rotation (OWNER-GATED, recorded 2026-10-24).** Once `hydrangead`
  refreshes a login it was given, the provider rotates the refresh token and the Mac's copy loses
  it. Should the daemon send rotations back to the granting Mac (both seals return nil today, so
  there is no path), or should refreshing stay with the Mac and the daemon only be handed fresh
  access tokens? Not decided; nothing in the code depends on the answer yet.
- **D2 residuals (2026-10-24).** `approve` scope suffices for provisioning a credential on the
  daemon (a paired device with `approve` can land a login), which is wider than a dedicated scope
  would be. `providerAuthStatuses` maps the stored statuses and claims a provider installed without
  checking that its CLI exists on the host.
- **A real provider login.** Every test and the real-binary run used a stand-in token server; no
  production sign-in was performed from `hydrangead login`, so the consent URLs, the Codex pinned
  redirect and Claude's paste page are exercised only through the plugins' parity tests (A2 P10).
- **Transcript policy.** The store keeps each session's complete transcript until the session is
  removed (§3.16). That is the supervisor's default pending the owner's call (platform plan open
  decision 6: retain until removal, or a per-session cap with a truncation marker); a cap would be a
  rewrite step in the store, since reads already tolerate a first cursor above 1 and report `missed`.
  The store has no size cap of its own: disk use is bounded by the 64 finished sessions kept plus the
  live ones.
- **Other plugins' container branches.** Only `codexExec` was run in a session container under real
  crun (§3.15). The Claude, Codex app-server, Grok and ACP container branches read a spec the daemon
  now hands them (the same `ContainerSpec`), but each expects its CLI in the image and was not
  exercised under crun. The agent runs as the image's default user (the daemon sets no
  `runAsUID`).
- **A running turn across a restart.** A turn that was in flight when the daemon stopped, and the
  inputs queued behind it, are dropped; the session is resumable on its next input. Re-running the
  interrupted turn would need the backend's partial-turn state, which none of the five exposes.
- **Host tools** (`host_exec`, monitors, scratch containers) as SDK host tools: slice 6. The plugins'
  leases advertise only `approve` until then.
- **Gate events to the trace.** The daemon drains the coordinator's event stream and counts it
  (`gateEventsSeen`). When the daemon records traces, the drain becomes the sink that maps
  `HydrangeaGateEvent`s to `HydrangeaTrace` observations.
- **Locks.** The gate delegate reports no lock table, so the gate only observes writes under each
  session's checkout. Enforcement needs a lock domain, which is a product concern.
- **One image.** `workspaces.rootfsDirectories` / `imageLayouts` name a rootfs today; the shared pull
  and cache arrive with L2 (the engine's `HostKernelRootfsSource` is the seam).
- **Protocol.** Slice 4b added `sessionEvents` (§3.12). If another change is needed, add the tag,
  list it in `ControlRequest.tags` and `welcome.verbs`, and regenerate the corpus; the pin test
  fails until the vector exists. Mind that `reply/welcome` follows the tag list.

## 6. What D2 and D3 need from D1

- **D2 (retire the old daemon):** the software half is built as of slice 5 (control v1, the rung-2
  runner with sessions in their own gated containers, plugin backends, a stored key into every run,
  sessions across a restart, sessions on the node's surface, the package). What is left to run D2 is
  not code in this daemon: publish the `.deb` to the apt repository and build `amd64`, run the unit
  under a real systemd and the launchd plist on a Mac, move the runner control plane's client to the
  v1 verbs, the store migration, and the rest of the credential half (slice 5b built login and
  refresh; the container mount and the node's credential delegate are below). D2 needs:
  - slice 2's control v1, now built: the runner control plane's client links `HydrangeadControl`;
  - slice 3 (built): the runner's containers run on rung 2 under crun, gated by the host kernel;
  - slice 4 (built in 4b and slice 5): a dispatched chat runs on a plugin backend, in the session's
    own gated container on rung 2 (§3.14), and a control client follows it with `sessionEvents`;
    a paired app sees it through the node's session summaries; a restart keeps it. This is the
    software half of D2's runner switch, now built. What D2 still needs from it:
    - (built, §3.16) a durable transcript beside the node's store, so a late reader is not limited
      to the event ring;
    - the old runner control plane's client moved from v0 to the v1 `sessionStart`, `sessionInput`,
      `sessionEvents`, `approvals`, `approvalResolve` and `sessionStop` verbs (`sessions` now also
      reports `resumable`);
  - slice 5 and 5b (built): a stored key into every run (finding 25) and provider login and OAuth
    refresh on the SDK credential port (§3.17): `hydrangead login <provider>` on a headless host, a
    refresh before every run and on a timer, a rejected token reported by `--check` and `control
    status`. What D2's credential half still needs from the daemon:
    - ~~Codex and Grok logins inside a rung 2 session container (finding 35: mount the daemon's home
      per backend), so the runner's subscription sessions run in their own gated containers;~~
      **built 2026-10-24 (fa71a9e63): per-session homes, not the daemon's home (§5);**
    - ~~the node's credential delegate on this store, so a credential a peer seals and pushes lands in
      `credential.<kind>` (the files already are the providers' own formats, so a migrated login is
      a file copy: the store treats a credential file written after a rejection as a new login);~~
      **built 2026-10-24 (5e1912b94, §5); open: the refresh-rotation question (§5);**
    - one real provider sign-in with `hydrangead login` (every run so far used a stand-in server);
    - Darwin: the commands in §3.17, run once;
  - slice 7 (built): the image switches to the `.deb`. What remains for D2 on the package side:
    - publish it to the hydrangeaOS apt repository (signing and the repository layout are not part
      of the build script) and build `amd64` as well as the `arm64` that was built;
    - confirm `crun`, `cloud-hypervisor` and `virtiofsd` exist in that repository under those
      names (the `Recommends` are the C1 plan's names, unverified against an index);
    - run the unit under a real systemd: `RuntimeDirectory`/`StateDirectory` handling, `KillMode=
      mixed` on stop, and the rung-2 drop-in on a hydrangeaOS kernel booted with
      `hydrangeaos_gate.writer=/system.slice/hydrangead.service` (K2's QEMU item);
    - the runner image's boot sequence installs the drop-in and `config.rung2.json` itself (the
      package never does, by design), and adds the runner's operators to the `hydrangead` group;
    - `control.legacyV0` and `HydrangeadControlServer` go when the old runner control plane no
      longer needs them;
  - a store migration step beside the node's store, under the frozen `carbon/` rules (the rooted
    runtime puts the node documents at `stateDirectory/node/hydrangea/…`, the same relative layout
    as the app's store root, so a migrated `carbon/` tree drops in);
  - the node's Linux inbound listener, so a runner can pair (finding 8): built, and now proven for a
    non-root daemon (finding 20).
- **D3 (Phases 10, 12, 13):** nothing from D1 beyond the package shape; the relay
  (`cloud/...-edge`) move can proceed independently. iOS (Phase 12) never links `HydrangeadCore`.
- **The app adopting the SDK server** (after D1): `NucleicToolEndpoint` registers its platform and
  product tools as `HostTool`s, bridged servers become `ToolServerLeaseExtras.servers`, the report
  routes become host routes (a slice-6 server addition), and `MCPApprovalServer`'s generic core is
  deleted. The lease golden is the contract that this changes nothing a plugin reads.
