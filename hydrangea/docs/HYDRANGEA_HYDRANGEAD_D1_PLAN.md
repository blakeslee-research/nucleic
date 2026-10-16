# Hydrangea D1: `hydrangead`

Status: IN PROGRESS, 2026-10-16. The plan was PROPOSED and slice 1 built that day (committed in
fb553c68a). Slice 2 was built the same day, uncommitted, Linux only. Item D1 of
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
| 3 | Plugins run: link the plugin targets as A2 P9a-d land them, a daemon session controller (start/resume/send/stop through `AgentBackend`), sessions on the node's observation surface | todo, waits for A2 P9 |
| 4 | Credentials: A2 P10 provider login and OAuth refresh in the SDK, a daemon credential store, the node's credential delegate on it | todo |
| 5 | Host tools: the platform tools (`host_exec`, monitors, scratch containers) as SDK host tools registered on the server, once A2 P11 moves the process host | todo, waits for A2 P11 |
| 6 | Engines: L2 microVM and K2 host-kernel engines fill `LinuxHostEngines`; container leases bind relayed sockets through the server's binder; the gate attaches | todo, waits for L2/K2 |
| 7 | Packaging: systemd/launchd units, headless pairing by code, the `.deb` | todo |

Slices 2, 4 and 7 are independent of A2 and C1 progress; 3, 5 and 6 follow those items.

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
  generic approval policy (`GenericRiskClassifier`), a credential port holding nothing (slice 4),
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

**Session controller** (`HydrangeadSessionController`, which slice 3 fills in):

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
through the change. It is removed in slice 7.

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
   A2 P11's process host (slice 5).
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
11. **Unavailable sessions accumulate until stopped.** A start whose backend is not installed keeps
    its record, so input to it can answer `notInstalled`. It is the same state a session moved onto
    this host would be in. Records are in memory and forgotten by `sessionStop` or a restart. Slice
    3 should cap them, or reap unavailable ones on an idle timer, once real sessions share the table.

## 5. What slice 3 needs (from slice 2)

- **The `installed` arm of `HydrangeadSessionController`.** `start` should make the backend
  (`HydrangeadPluginRegistry.makeBackend` over the runtime host), lease the tool endpoint, launch
  through `host.workspaces`, and answer `sessionStarted`. `send` should deliver to it, and `stop`
  should end it. `requireDeliverable` already routes the node's `interrupt` and `skipToolCall`.
  Every verb and error code slice 3 needs exists in v1; the `running` state is already in the
  session list.
- **Session observation.** `HydrangeadNodeObservation` still returns no sessions. Slice 3 fills
  `sessionSummaries`, `sessionSnapshot` and `transcriptBatch` from the controller. A control-socket
  event stream would be an additive verb (`subscribe`, announced in `welcome.verbs`), with an
  `event` reply tag that older clients decode as unknown.
- **A cap or reaper for `unavailable` records** (finding 11).
- **No protocol change is expected.** If one is needed, add the tag, list it in
  `ControlRequest.tags` and `welcome.verbs`, and regenerate the corpus. The pin test fails until
  the vector exists.

## 6. What D2 and D3 need from D1

- **D2 (retire the old daemon):** D2 needs:
  - slice 2's control v1, now built: the runner control plane's client links `HydrangeadControl`;
  - slice 3, so dispatched chats execute;
  - slice 4, which puts the runner credential vault on the SDK credential port;
  - slice 7, which switches the image to the `.deb`/binary;
  - a store migration step beside the node's store, under the frozen `carbon/` rules;
  - the node's Linux inbound listener, so a runner can pair (finding 8).
- **D3 (Phases 10, 12, 13):** nothing from D1 beyond the package shape; the relay
  (`cloud/...-edge`) move can proceed independently. iOS (Phase 12) never links `HydrangeadCore`.
- **The app adopting the SDK server** (after D1): `NucleicToolEndpoint` registers its platform and
  product tools as `HostTool`s, bridged servers become `ToolServerLeaseExtras.servers`, the report
  routes become host routes (a slice-5 server addition), and `MCPApprovalServer`'s generic core is
  deleted. The lease golden is the contract that this changes nothing a plugin reads.
