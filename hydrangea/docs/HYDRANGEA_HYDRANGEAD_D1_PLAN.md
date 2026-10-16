# Hydrangea D1: `hydrangead`

Status: IN PROGRESS, 2026-10-16 (PROPOSED and slice 1 built the same day, uncommitted, Linux
only). Item D1 of [HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-d-daemon-and-platform-third-priority).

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
| **1** | SDK tool server core; `hydrangead` shell-only skeleton (WorkspaceHost, binder, adapter, registry, node, config, `--check`, control v0) | built 2026-10-16, uncommitted, Linux green |
| 2 | Control endpoint v1: the SDK surface over the CBOR envelope, its own version and corpus, `SO_PEERCRED`/`LOCAL_PEERCRED` auth; node control scope (pairing approvals, input, starts) | todo |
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

## 4. Findings

1. **No `UnavailableBackend` stub is possible as A2 §4.1 sketches it**: `AgentBackend.id` is a
   `static` requirement, so one stub type cannot stand for nine ids. The daemon's registry throws
   instead. Before P9, either make the stub generic over per-id tag types, or move `id` to an
   instance requirement (a source change to every backend).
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

## 5. What D2 and D3 need from D1

- **D2 (retire the old daemon):** slice 2's control v1 (the runner control plane's client speaks
  it), slice 3 (dispatched chats execute), slice 4 (the runner credential vault on the SDK credential
  port), slice 7 (the image switches to the `.deb`/binary), and a store migration step beside the
  node's store (the frozen `carbon/` rules apply).
- **D3 (Phases 10, 12, 13):** nothing from D1 beyond the package shape; the relay
  (`cloud/...-edge`) move can proceed independently. iOS (Phase 12) never links `HydrangeadCore`.
- **The app adopting the SDK server** (after D1): `NucleicToolEndpoint` registers its platform and
  product tools as `HostTool`s, bridged servers become `ToolServerLeaseExtras.servers`, the report
  routes become host routes (a slice-5 server addition), and `MCPApprovalServer`'s generic core is
  deleted. The lease golden is the contract that this changes nothing a plugin reads.
