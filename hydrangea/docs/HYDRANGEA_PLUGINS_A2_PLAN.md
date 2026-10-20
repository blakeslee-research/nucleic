# Backends become plugins (platform plan A2)

Status: DONE 2026-10-20, pending the Darwin CI leg ([§5.4, P12](#54-progress) lists the exact CI
commands). *2026-10-20:* P8's remainder moves the token proxy and the translation engine into the Claude
plugin with a Linux streaming leg, the unused `PlatformToolEventPort` is gone, and P12's doc paths are
updated. History: 2026-10-14, P0, P1, the first half of P2 (threading the host), P3 (the platform
tools behind `NucleicPlatformTools`), P4 (the product tools and report routes), P5 (every backend leases)
and its follow-ups (one resolution path, backends hold only the port), P7 (the policy split) with its
follow-ups (approval title/detail on the policy, host-filled tool risk) and the credential half of P8 are done;
P6's launch wiring and P8's token-proxy move wait for C1's workspace model. *2026-10-17:* P9a–d's four
plugin targets hold the pure halves, P9e's SDK registry resolves every backend id with no fallback, and the
four backends stay app-side. *2026-10-18:* P10 splits provider sign-in (a kit `AgentLoginFlow` on each
manifest; storage, browser and brokers stay app-side), and the store keeps an unknown backend id instead of
retargeting it. P11a moves the process host and approval round-trip cores into the SDK, with a defaulted
host-factory seam. *2026-10-19:* P11b moves the five backend implementations into their plugins; each is
built from the kit's `AgentBackendHost` plus its plugin's host data, and the app keeps thin adapters. See
[§5.4](#54-progress) for the tracker and [§6](#6-risks-and-owner-decisions) for the owner decisions. Item A2 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-a-agent-runtime-in-the-sdk-needs-f2-staffed-first-alongside-b).
Builds on A1 ([HYDRANGEA_RUNTIME_PORT.md](HYDRANGEA_RUNTIME_PORT.md), commit `bdc8d7269`).

Inputs:

- The 2026-10-08 owner decision: Claude, Codex, Grok and ACP become plugins under
  `hydrangea/Plugins`, and `hydrangead` (D1) runs agents with no Nucleic process.
- The owner decisions of 2026-10-09:
  - The [§10.9 purity gate](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate) extends to
    `hydrangea/Plugins/*`.
  - Every Nucleic tool registers host-side. Plugins learn tool names only from
    `ToolEndpointLease.tools`.
  - Step markers are capability-gated `AgentEvent` kinds. That work is A4, running concurrently.
- A1's survey findings (RUNTIME_PORT §0), re-measured here at `9b1054d39`.

## 0. What the survey found

Paths are as of `9b1054d39`.

1. **There are five actors behind nine `BackendID`s.**

   | Actor | File (lines) | Backend IDs |
   |---|---|---|
   | `ClaudeCodeBackend` | `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift` (6,163) | `claudeCode` |
   | `CodexAppServerBackend` | `Codex/CodexAppServerBackend.swift` (1,296) | `codex` |
   | `CodexExecBackend` | `Codex/CodexExecBackend.swift` (713) | `codexExec` |
   | `GrokBuildBackend` | `Grok/GrokBuildBackend.swift` (773) | `grok` |
   | `ACPBackend` | `Grok/GrokACPBackend.swift` (1,149), with profiles in `ACP/ACPAgent.swift` | `opencode`, `hermes`, `cursorAgent`, `openclaw`, `acp` |

   The ACP actor lives in the `Grok/` directory, but it is generic. Its decoders are
   `GrokACPDecoder` and `GrokACPDecisionMapping`.
2. **The factory is a switch that is duplicated in two places.** It is in
   `Sources/NucleicApp/NucleicApp.swift:153-210` and again in
   `Sources/NucleicCore/NucleicHeadless.swift:136-175`. Both pass the same four shared services:
   `containerManager`, `macVMManager`, `conflictCoordinator` and `approvalServerRegistry`. Claude
   also gets `oauthTokenProvider`. The headless Grok case omits `macVMManager`.
   `AppStore.BackendFactory` is the only construction seam. It has five call sites in
   `AppStore.swift`. No code outside the factory names a concrete backend type, except tests and
   the nested runtimes described next.
3. **The hidden Claude runtime is real, and it is the whole platform-tool surface.** Codex
   app-server, Codex exec, Grok build and ACP each build a `ClaudeCodeBackend` (called
   `platformToolRuntime` or `nucleicToolRuntime`). They call four things on it:
   - `configurePlatformToolRuntime(for:eventSink:)`;
   - `registerNucleicTools(on:token:run:bridgedApproval:)`;
   - `resolveProcessStall`;
   - `interruptPlatformToolProcesses`.

   `registerNucleicTools` (`ClaudeCodeBackend.swift:1213-1433`) calls `registerPlatformTools`
   (`:1089-1203`) and then registers the following.

   **Platform tools.** These are gated by the six `allow*` grants plus the presence of a
   `macVMManager` or `containerManager`:
   - `copy_artifact` and `host_exec`;
   - `mac_vm_exec`, `mac_vm_computer` and `mac_vm_computer_batch`;
   - `mac_vm_request_operator` and `mac_vm_clear_notifications`;
   - `mac_vm_control`;
   - `linux_vm_exec`, `linux_vm_computer`, `linux_vm_computer_batch` and `linux_vm_control`;
   - `linux_container`.

   **Product tools.** These come from `RunExtensions`:
   - the user's bridged MCP servers (`MCPLaunchSpec.bridged`, through `MCPBridgeLocator`);
   - `nucleic_worker` in its Orchestra and blocking shapes;
   - `nucleic_delegate_plan`, `nucleic_supervise`, `nucleic_reply_to_worker`,
     `…_archive_subsession`, `…_update_worker` and `nucleic_ask_supervisor`;
   - `nucleic_ask_user` (for every run except a worker) and `nucleic_review_plan` (always);
   - `nucleic_send_message` and the other mesh tools;
   - the four `nucleic_knowledge_*` tools;
   - the 13 `obsidian_*` tools, whose watch is wrapped so shutdown can unsubscribe;
   - `nucleic_pull_request_review`;
   - `nucleic_monitor`.

   The handlers live in roughly 4,500 lines of `ClaudeCodeBackend`, between
   `// MARK: - Monitor bridge` (`:3259`) and `reapInFlightPlatformCommands` (`:5919`). They cover
   host exec with concurrency slots and conflicts, VM exec and computer use, VM lifecycle,
   container exec, monitors (process and WebSocket sources, deadlines, idle and stall watches),
   stall reports and kills, artifact copy, and the hydrashell VM spool drain.
4. **The MCP server is shared by every backend and holds the whole tool schema.**
   `MCPApprovalServer` (6,154 lines, NIO, `import HydrangeaContinuity`) has these registration
   points:
   - about 30 `registerX` entry points;
   - 85 `*ToolName` constants;
   - the native gates: `register(token:handler:)`, which is Claude's `--permission-prompt-tool
     approve`, and `registerPreToolUse` (the Codex and Grok hooks);
   - the interceptor routes: `registerGitReport`, `GhReport`, `GhGate`, `GitGate`,
     `CommandReport` and `ShellReport`.

   It serves one MCP server whose name is **`nucleic`**, so every tool's provider-facing spelling
   is `mcp__nucleic__<tool>`. That spelling is persisted in transcripts and shown in the UI.
   `ApprovalServerRegistry` multiplexes one server per shared control container and also leases
   `ClaudeTokenProxy` listeners.
5. **This is how each backend reaches app types.** Each item is an app type that is not in
   `HydrangeaRuntime` or `HydrangeaProtocol`, measured by identifier scan and then hand-filtered.
   The concern that absorbs each type is in §3.

   - **Claude** (`ClaudeCodeBackend`, `ClaudeStreamDecoder`, `ClaudeDecisionMapping`) reaches
     about 100 app types. They group as follows:
     - *Tool endpoint (host-side tools):* `MCPApprovalServer` (105 refs) and its roughly 35
       nested `*Call`/`*Reply` types, `ApprovalServerRegistry`, `MCPBridgeLocator`,
       `MCPBridgeProviding`, `MCPBridgeScope`, `MCPBridged*`, `MCPContainerServer`,
       `MCPContainerStatusBoard`, `MCPServerStatus`, `MCPToolRisk`, `MCPLaunchSpec`,
       `MCPHarnessEnvMerge`, `HostExecPolicy` (12), `HostCommandConflict*`,
       `HostCommandSummary`, `ArtifactCopier`, `MacVMManager` (15), `MacVMSpec` (14),
       `MacVMSettings` (24), `MacVMError`, `HydrashellEnvironment` (8), `MonitorEventSink`,
       `AskUserResult`, `PlanReviewResult`, `Orchestra*Request`, `ObsidianToolHandlers` and
       `ObsidianWatch*`.
     - *Workspace exec:* `ContainerManager` (9), `ContainerControlPlane` (`Ready`),
       `ContainerizedProcessHandle`, `ContainerAttachedRunRegistration`, `ContainerRestartOutcome`,
       `ContainerTurnActivityKind` and `ContainerTurnActivityRecord`, `ProjectSandbox`,
       `ContainerServiceSettings`, `HostShellSettings`, `CommandInterceptor` (11),
       `GitHubCredentialProvisioner` and `GitDirResolver`.
     - *Process supervision:* `ProcessHost`, `ProcessStallMonitor`, `ProcessResourceActivity` and
       `StallResolution`.
     - *Approvals and policy:* `ApprovalCoordinator`, `RiskClassifier`, `NucleicApprovalPolicy`,
       `GitPublishGate`, `GitHubPublishGate` and `NativeSubagentPolicy`.
     - *Edit gate:* `ConflictCoordinator`, `ShellWriteClearance`, `ProjectMisrouteMatch`,
       `ProjectMisroutePrompt` and `WorktreeMutationGuard`.
     - *Credentials:* `ClaudeTokenProxy`, `TranslationTarget` (8) and `TranslatingUpstream`.
     - *Stays app-side behind `RunExtensions`:* `AgentContextWindowSettings` and
       `ExternalAgentIntegrationSettings`, which the host should resolve into plain run fields
       instead, and `BackendDiagnostics`, whose text names Settings panes.
   - **Codex app-server** (with its decoder, `CodexToolGate`, `CodexGateOwnership`,
     `CodexRuntimeEnvironment` and `CodexDecisionMapping`) reaches the following:
     - *Tool endpoint:* `MCPApprovalServer` (31) and its `Git*`/`Gh*`/`CommandReport`/`ShellReport`
       calls, `ApprovalServerRegistry`, `MCPBridgedTool*`, `MCPLaunchSpec`, `MCPHarnessEnvMerge`
       and the nested `ClaudeCodeBackend`.
     - *Workspace exec:* `ContainerManager`, `ContainerControlPlane`, `ContainerizedProcessHandle`,
       `ContainerAttachedRunRegistration`, `ContainerRestartOutcome`,
       `ContainerTurnActivityPublisher` (defined in the Claude file), `CommandInterceptor`,
       `ContainerServiceSettings` and `GitHubCredentialProvisioner`.
     - *Process supervision:* `ProcessHost`.
     - *Approvals and policy:* `ApprovalCoordinator`, `RiskClassifier`, `NucleicApprovalPolicy`,
       `GitPublishGate`, `GitHubPublishGate` and `NativeSubagentPolicy`.
     - *Edit gate:* `ConflictCoordinator`, `ShellWriteClearance`, `ProjectMisroute*` and
       `WorktreeMutationGuard`.
     - *Credentials:* `CodexAuthFile`.
     - *Moves into the plugin kit:* `JSONRPCConnection`.
     - *Stays app-side, resolved into run fields:* `AgentContextWindowSettings`, `EffortLadder`
       and `ExternalAgentIntegrationSettings`.
   - **Codex exec** reaches the same groups minus the JSON-RPC connection, the edit-gate scope
     check and `RiskClassifier`. It adds `BackendDiagnostics`, and it uses `CodexGateOwnership` 11
     times. It shares `CodexToolGate`, `CodexGateOwnership` and `CodexRuntimeEnvironment` with the
     app-server backend.
   - **Grok build** (with `GrokStreamDecoder`, `GrokMCPConfig`, `GrokHookConfig` and
     `GrokToolNames`) reaches the same tool-endpoint, workspace, approval and edit-gate groups. It
     adds `MCPToolRisk`, `MCPBridgedToolPolicy`, `MCPContainerServer`, `OrchestrationMode`
     (a product type that `GrokHookConfig` reads), and `ToolSearchOutput`.
   - **ACP** (with `GrokACPDecoder`, `GrokACPDecisionMapping` and `ACPAgent`) reaches the same
     groups as Codex app-server, plus `GrokMCPConfig` and `GrokToolNames`. Its user-configured
     agent reads `ExternalAgentIntegrationSettings`.

   No backend touches `AppStore`, `SessionController` or any UI type. The coupling is broad but
   shallow: it is about services, not the product model.
6. **Purity-stem hits per future plugin.** The scan used `tools/hydrangea-purity/check.py`'s own
   lexer, which excludes comments.

   | Code bound for a plugin | `orchestra` | `obsidian` | `misroute` | total |
   |---|---|---|---|---|
   | Claude backend + decoder + mapping | 71 | 53 | 4 | **128** |
   | Codex app-server group | 17 | 14 | 6 | **37** |
   | Codex exec group | 16 | 0 | 0 | **16** |
   | Grok build group | 18 | 0 | 2 | **20** |
   | ACP group | 16 | 0 | 2 | **18** |
   | *(stays host-side)* `MCPApprovalServer` + registry | 179 | 253 | 0 | 432 |
   | *(splits)* `RiskClassifier` | 0 | 111 | 0 | 111 |
   | *(stays host-side)* `ConflictCoordinator` | 0 | 0 | 4 | 4 |
   | `ShellLexer`, `ControlSocketServer`, `ClaudeTokenProxy` + `Translation/`, the OAuth and broker files, `CommandInterceptor`, `ProcessHost`, `LoginShell*` and `JSONRPCConnection` | 0 | 0 | 0 | 0 |

   Every plugin-side hit comes from one of four patterns. Each is removed by a host-side move
   (§3), not by renaming in place:
   - reading `run.orchestra*` handlers or `isUnattendedOrchestraRun`;
   - `NativeSubagentPolicy.applies`;
   - the Obsidian watch wrapper;
   - `projectMisrouteMatch`.

   The SDK baseline is 178 hits, 8 of them UNCLASSIFIED (`--mode warn`, 246 files). **A2's exit
   bar is that `hydrangea/Plugins` adds zero hits.**
7. **The brand word `nucleic` is not a stem, but it appears throughout the code bound for
   plugins.** Some occurrences are live strings and some are only in comments (raw counts: Claude
   129, Codex app-server 120, ACP 54, Grok 53, `CommandInterceptor` 44). The live strings are:
   - the MCP server name `nucleic`;
   - env names `NUCLEIC_HOOK_TOKEN`, `NUCLEIC_CMD_HOOK_URL` and `NUCLEIC_SHELL_SOCKET`;
   - `/usr/local/lib/nucleic`;
   - `CodexGateOwnership.nucleicMCPArgs`;
   - the dummy key `"nucleic-translated"`;
   - user-facing denials such as "This Nucleic session has ended".

   `hydrangead` must work with no Nucleic process, so §3.3 makes all of these host-supplied data.
   Owner decision 3 asks whether the gate should enforce that.
8. **`BackendID` is a closed `String` enum in `HydrangeaProtocol`.** It is referenced in 49
   files, and there are 17 `case .claudeCode` sites. The wire and store decode it strictly:
   - `GRDBMetadataStore.swift:2611` silently maps an unknown raw value to `.claudeCode`;
   - `MeshCastChannels` already uses `compactMap(BackendID.init(rawValue:))`;
   - `AgentLoginProvider.forBackend` and `LiveActivity.backendTag` switch over it.

   `CredentialKind` is the precedent for an open `RawRepresentable` struct.
9. **Portability.**
   - `ControlSocketServer` is NIO, and the SDK already depends on swift-nio, so
     `HydrangeaMesh` links it.
   - `ProcessHost` has Darwin, Glibc and Musl legs, plus Windows legs through the app types
     `WindowsJobObject` and `WindowsEnvironment`.
   - `JSONRPCConnection`, `ShellLexer` and `RiskClassifier` are pure Foundation.
   - `ClaudeTokenProxy` streams through `URLSession` and `FoundationNetworking`. Its Linux leg is
     unproven, given A1's finding that corelibs lacks `URLSession.bytes`.
   - `ClaudeCodeBackend` has 13 `#if os(macOS)` blocks: the container attachment, the
     turn-activity publisher and the VM paths. Most of them leave with the host-side tools.
   - NucleicCore does **not** build on Linux at HEAD (RUNTIME_PORT §7.3). Plugin targets in the
     SDK can therefore become the first Linux-tested home of the backend code.
10. **The root `Plugins/` directory is a SwiftPM build-tool plugin** (`EmbedGitCommit`).
    `hydrangea/Plugins/` does not exist yet. SwiftPM's default path for `.plugin` targets is
    `Plugins/<name>`, so the plugin targets here must declare an explicit `path:` and must be
    ordinary `.target`s. They must never be `.plugin`s.
11. **A4 is editing the same files concurrently.** Its Claude `PreToolUse`/`defer` hook, the
    Codex rollout tail and the new `AgentEvent` kinds touch `ClaudeCodeBackend` and
    `CodexAppServerBackend`. A2's moves must therefore be sequenced after A4's in-place adapter
    edits, or rebased onto them (§6).
12. **A1 step 6 is landing at the same time.** It is uncommitted in the working tree as this plan
    is written. It adds:
    - `Sources/NucleicCore/Runtime/NucleicRuntimeHost.swift`, built by `AppStore+Runtime.swift`
      and not passed to backends;
    - `NucleicToolEndpoint` (an actor over `ApprovalServerRegistry`);
    - `NucleicWorkspaceExec`, `NucleicProcessSupervision` and `NucleicCredentialPort`;
    - `NucleicApprovalBrokers`;
    - `extension ConflictCoordinator: HydrangeaEditGatePort`, which is a direct conformance, not
      a separate `NucleicEditGate`.

    The slices below therefore assume these adapters **exist**. Where a slice says it "adds" an
    adapter, read it as *extending* the landed one. P2's main job becomes passing `runtimeHost`
    into the backends.

## 1. Target layout

```
hydrangea/
  Sources/
    HydrangeaProtocol          (leaf) AgentEvent, approvals, BackendID, CredentialKind, SandboxMode
    HydrangeaRuntime           A1: AgentBackend, specs, host port. A2 adds:
                                 Plugin/   HydrangeaAgentPlugin, AgentBackendDescriptor,
                                           AgentPluginRegistry, WorkspaceRequirements
                                 Policy/   ShellLexer, ShellCommandSummary, GenericRiskClassifier,
                                           ToolRiskTable (data, host-supplied)
    HydrangeaRuntimeProcess    NEW (slice P11, optional in A2, needed by D1). ProcessHost,
                               ChildProcess, LoginShellPATH, LoginShellEnv, ProcessStallMonitor,
                               per-OS legs (Darwin/Glibc/Musl/Windows). Foundation only.
  Plugins/
    HydrangeaPluginKit         NEW. Shared plugin code. Deps: HydrangeaRuntime, HydrangeaProtocol,
                               NIOCore/NIOPosix/NIOHTTP1 (the SDK already depends on swift-nio).
                                 JSONRPC/   JSONRPCConnection (Codex app-server, ACP)
                                 Endpoint/  ControlSocketServer (the listener under the Claude
                                            token proxy; the host endpoint reuses it in D1)
                                 MCPClientConfig/  render a lease to Claude JSON / Codex -c args /
                                            Grok project file / ACP mcpServers
                                 Spawn/     SpawnAttempt* watchdog, first-output timer, stderr tail
                                 Gates/     PreToolUse/permission-prompt helpers over the
                                            approvals + edit-gate ports; NativeToolRole mapping
                                 Diagnostics/  generic exit diagnosis text over WorkspaceExitDiagnosis
    HydrangeaPluginClaude      ClaudeCodeBackend, ClaudeStreamDecoder, ClaudeDecisionMapping,
                               ClaudeTokenProxy + Translation/, ClaudeOAuth flow (P10)
    HydrangeaPluginCodex       CodexAppServerBackend, CodexExecBackend, decoders, CodexToolGate,
                               CodexGateOwnership, CodexRuntimeEnvironment, CodexDecisionMapping,
                               CodexAuthFile, CodexOAuth flow (P10)
    HydrangeaPluginGrok        GrokBuildBackend, GrokStreamDecoder, GrokHookConfig, GrokMCPConfig,
                               GrokToolNames, GrokAuthFile, GrokOAuth flow (P10)
    HydrangeaPluginACP         ACPBackend (renamed file ACPBackend.swift), ACPDecoder,
                               ACPDecisionMapping, ACPAgent profiles
  Tests/
    HydrangeaPluginKitTests, HydrangeaPluginClaudeTests, …CodexTests, …GrokTests, …ACPTests
```

Each plugin directory is declared as an ordinary `.target(name:path:)`, with `path:
"Plugins/HydrangeaPluginClaude"` and so on. Each target gets one `.library` product.

**Dependencies.** Each plugin depends on `HydrangeaPluginKit`, `HydrangeaRuntime` and
`HydrangeaProtocol`, and on nothing else. In particular it does not depend on `HydrangeaNode`,
`HydrangeaMesh`, `HydrangeaContinuity` or `HydrangeaCore`. The ACP plugin depends on
`HydrangeaPluginGrok` only if the shared ACP decoder stays Grok-named. Recommended: rename the
`GrokACP*` files to `ACP*` when ACP moves, so the dependency disappears. Grok build reuses
`GrokACPDecoder` in exactly one place, which becomes a `HydrangeaPluginACP` dependency of the
Grok plugin. Alternatively, put the shared ACP decoding in the plugin kit.

**Layering rules.**

- Plugins never import a Nucleic module, and the purity gate scans them (§3.3, slice P0).
- Plugins reach the host **only** through `HydrangeaRuntimeHost`.
- Plugins never spell a host tool name, an interceptor env name or an MCP server name. Those
  arrive in `ToolEndpointLease`. The exception is native provider vocabulary, which belongs to
  the plugin: Claude's `Task`, Codex's `multi_agent` feature gate, Grok's `--no-subagents`.
- `HydrangeaRuntime` stays Foundation + Protocol only. It gains the plugin registry and the pure
  policy code, but no NIO.

**How Nucleic links them.**

- The root `Package.swift` adds `hydrangea("HydrangeaPluginKit")` and each
  `hydrangea("HydrangeaPlugin<X>")` to `NucleicCore`, `NucleicApp`, `NucleicCoreTests` and
  `NucleicAppTests` as each plugin lands.
- While a backend is mid-migration, `ProtocolExports.swift` gains a temporary `@_exported import
  HydrangeaPlugin<X>`, as A1 did. The few app sites and tests that name a concrete backend then
  compile unchanged. The re-exports are removed in P9.
- Construction moves from the two factory switches to one `NucleicPluginRegistry.make()`, which
  registers the four plugins. `AppStore` gets a factory closure built from
  `registry.makeBackend(session.backend, host: runtimeHost, configuration: …)` (§4).
- `hydrangead` (D1) links the same plugin products against its own `HydrangeaRuntimeHost`.

## 2. The hidden Claude runtime and how it goes away

### 2.1 The problem

The four non-Claude backends get their tools by nesting the Claude backend. The consequences:

- A "Codex plugin" cannot be built without the Claude plugin.
- Every plugin would transitively carry the whole platform-tool runtime, which needs
  `MacVMManager` and `ContainerManager`, both Darwin-only engines.
- The plugins would carry the Orchestra/Obsidian/knowledge vocabulary, which is 128 stem hits.

The owner's purity decision removes the option of "make the Claude plugin a dependency of the
others".

### 2.2 Resolution: the host serves every tool, and plugins only connect agents to it

The tools are host-side, which turns the inversion RUNTIME_PORT §3.4 sketched into a concrete
split:

| Today (inside `ClaudeCodeBackend`) | A2 home | Notes |
|---|---|---|
| `registerPlatformTools` and its handlers: `copy_artifact`, `host_exec`, `mac_vm_*`, `linux_vm_*`, `*_control`, `linux_container` | **`NucleicPlatformTools`** (new, `Sources/NucleicCore/Runtime/PlatformTools/`), one actor per session lease | Code moves verbatim out of `ClaudeCodeBackend.swift:3807-5998`. It owns `inFlightHostHandles`, the container handles, the stalled-handle maps, the session grants (`hostExecSessionGranted`, …), `vmShareRoots`, the VM shell drain poller, `agentContainerSpecs` and the auto-kill policy. C1 and D1 later move it into an SDK `HydrangeaPlatformTools` once the engines are SDK-side. |
| Monitors: `nucleic_monitor`, process and WebSocket sources, deadlines, the stall watch, `stopArmedMonitors` | **`NucleicPlatformTools`** (monitor part) | Delivery goes through the existing `MonitorEventSink`, read host-side from `RunExtensions`. It becomes A3's session-control port. |
| `nucleic_ask_user`, `nucleic_review_plan` | **`NucleicInteractionTools`** (host) | These are approval round-trips. The host owns the broker, so they suspend on `approvals(for:)` directly. Claude's native `AskUserQuestion`/`ExitPlanMode` still arrive through Claude's permission prompt, so the plugin keeps that mapping. |
| Orchestra (8 tools), mesh messaging, knowledge, Obsidian (13), PR review, the bridged user MCP servers | **`NucleicProductTools`** (host) | Registration code moves verbatim from `registerNucleicTools` and reads its handlers from the request's `RunExtensions`. It is the only code that reads the product keys, so the plugins read none. The Obsidian watch wrapper and `teardownObsidianWatches` move with it, released at `release(lease)`. |
| Interceptor routes: git/gh report, git/gh gate, command report, shell report | **`NucleicWorkspaceInstrumentation`** (host) | Every backend registers the same handlers today. They feed `ConflictCoordinator.observe*`, the publish gates and the merge queue. They emit transcript events through the lease's event callback (§2.3). |
| `register(token:)` (`approve`), `registerPreToolUse` | **stays plugin-side**, as `ToolEndpointCallbacks.permissionPrompt` / `.preToolUse` | This is the agent's native gate, so it is the plugin's own concern. A4's `defer` lives here. |

**What the host registers.** `NucleicToolEndpoint.lease` registers exactly what the nested runtime
registers today, computed from three inputs: `request.grants`, the host's managers, and the
product keys in `request.extensions`. The lease's `tools` are the result, so the plugin sees the
tools as data. For example:

- `AdvertisedTool(name: "host_exec", qualifiedName: "mcp__nucleic__host_exec", approvalGated: true)`;
- `AdvertisedTool(name: "nucleic_worker", …, replacesNative: [NativeToolRole.subagentSpawn])`;
- `AdvertisedTool(name: "nucleic_monitor", …, replacesNative: [.monitor])`.

### 2.3 What the lease must add to A1's shape

A1's `ToolEndpointLease`, `ToolEndpointCallbacks` and `HydrangeaToolEndpointPort` are new types
with no external consumers yet, so these changes are additive edits to them.

```swift
/// Provider-neutral roles a host tool can supersede. Plugins map roles to native spellings
/// (Claude: subagentSpawn → --disallowedTools Task,Agent; Codex: --disable multi_agent[_v2];
/// Grok: --no-subagents). Replaces A1's `replacesNative: [String]`.
public struct NativeToolRole: RawRepresentable, Sendable, Hashable, Codable {
    public static let subagentSpawn, monitor, askUser, planExit: NativeToolRole
}

public struct AdvertisedTool { …; public let replacesNative: [NativeToolRole]
                               public let risk: Risk          // default card risk, host-chosen
                               public let longRunning: Bool }  // eligible for Skip / stall UI

/// An MCP server the agent's client must connect to, beyond the host endpoint itself.
public struct AdvertisedServer: Sendable, Equatable {
    public enum Transport: Sendable, Equatable {
        case http(url: String, bearerEnv: String?)                         // bridged host server
        case stdio(command: String, args: [String], env: [String: String]) // in-workspace server
    }
    public let name: String
    public let transport: Transport
    public let autoApprove: Bool     // host gates it itself (bridged-tool approval)
}

public struct ToolEndpointLease { …
    public let serverName: String            // "nucleic" today; data, never spelled by plugins
    public let servers: [AdvertisedServer]   // replaces MCPBridgedRegistration.advertised(in:)
    public let skipped: [SkippedServer]      // replaces registration.skipped/reason (note text)
    public let tokenEnvVar: String           // replaces CodexGateOwnership.tokenEnvVar spelling
}

public struct ToolEndpointCallbacks { …
    /// Host tools report transcript activity through the plugin's stream (today's
    /// `platformToolEventSink`). The plugin owns seq numbering, so the host never emits directly.
    public var emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)?
    /// A host tool decided the run must stop (today's bridged-tool "cancel the run").
    public var cancelRun: (@Sendable (_ reason: String) async -> Void)?
}

public protocol HydrangeaToolEndpointPort { …
    func resolveProcessStall(_ lease: ToolEndpointLease, stallID: String, kill: Bool) async
    func interruptTools(_ lease: ToolEndpointLease) async        // Stop reaps host commands
    func stopMonitors(_ lease: ToolEndpointLease) async -> [String]
}
```

### 2.4 How each non-Claude plugin executes tools after A2

The plugin leases an endpoint, renders the lease into its client's configuration, and forwards
three `AgentBackend` methods to the port. The table shows what each plugin does today, what it
does after A2, and how it forwards control calls.

| Plugin | Today | After A2 | Control forwarding |
|---|---|---|---|
| **Codex app-server / exec** | `CodexGateOwnership.nucleicMCPArgs(port:)`, `mcpServerArgs`, `env[tokenEnvVar] = token`, nested `registerNucleicTools` | `MCPClientConfig.codexArgs(lease, port:)` renders the `-c mcp_servers.<lease.serverName>…` args and the bridged servers; the token comes from `lease.tokenEnvVar`; `preToolUse` is the plugin's callback | `resolveProcessStall`, `interrupt` and `stopArmedMonitors` call the port. The last one stops being a no-op, which fixes a gap for every non-Claude backend. |
| **Grok build** | `GrokMCPConfig.generate` writes the project file, and `GrokHookConfig` reads `OrchestrationMode` | `MCPClientConfig.grokProjectFile(lease)`; the hook config takes plain `nativeRolesBlocked` | same |
| **ACP** | `ACPBackend.mcpServers(serverURL:token:launchSpec:)` | `MCPClientConfig.acpServers(lease)` | same |
| **Claude** | registers everything on its own server and builds `--mcp-config` | uses `lease.mcpConfigJSON`; `--allowedTools` and `--disallowedTools` come from `lease.tools` (approvalGated / replacesNative) and its own `Configuration.allowedTools` | `skipToolCall` goes to `port.skipToolCall`; the rest as above |

Claude is no longer special. Its backend shrinks by about 4,500 lines, to the CLI driver (spawn,
stream decode, permission prompt, resume, token proxy).

**What `hydrangead` gets.** The tools are whatever its host registers. With no
`MacVMManager`/`ContainerManager`, the lease simply advertises fewer tools. The plugin code path
is the same.

## 3. Per-dependency disposition

"Move" means into a plugin or the plugin kit, or into an SDK target where noted. "Port" means the
dependency stays app-side as the implementation of a `HydrangeaRuntimeHost` concern. "Stay" means
it stays app-side and is unseen by plugins.

### 3.1 Table

| Dependency | Disposition | Destination / port | Purity words to remove from the plugin side | Slice |
|---|---|---|---|---|
| `MCPApprovalServer` (6,154 lines) + `ApprovalServerRegistry` | **Port.** It stays app-side as the engine behind `NucleicToolEndpoint`. Its nested call/reply DTOs for `approve`/pre-tool-use become A1's SDK DTOs (typealiases). Its tool schemas stay app-side. Its generic MCP-over-HTTP core (JSON-RPC, token multiplex, `/pre-tool-use`, `/approve`) is extracted into an SDK `HydrangeaToolEndpointServer` only for D1 (P11, optional in A2). | `HydrangeaToolEndpointPort` | `orchestra` ×179 and `obsidian` ×253 stay in app code. The plugins only lose their references. | P2–P5 |
| `ControlSocketServer` | **Move.** It is NIO and has no stems. | `HydrangeaPluginKit/Endpoint`, used by the Claude token proxy, and later by the host endpoint server | — | P1 |
| `CommandInterceptor` | **Port** (workspace exec plus tool endpoint). `hookEnv` → `PreparedWorkspace.instrumentationEnv` / `lease.hookEnv`. `agentShellArgv`/`hostShellArgv` → the workspace port wraps launches. `trace.sh`, `installScript` and `hydrashellPolicy*` are image/engine provisioning: they stay app-side and move to C1's `HydrangeaWorkspaces`. | `HydrangeaWorkspaceExecPort` | none are stems, but the `NUCLEIC_*` env names and `/usr/local/lib/nucleic` must not be spelled by plugins (§0.7) | P6 |
| Process hosting (`ProcessHost`, `ChildProcess`, escalation extension) | **Port** for plugins: they call `workspaces.launch` and `supervision.terminate`. **Move** to the SDK `HydrangeaRuntimeProcess` in P11 so D1 can host it. Replace the single `ContainerServiceSettings` read with an init parameter. Windows legs need `WindowsJobObject`/`WindowsEnvironment` to move alongside. | `HydrangeaWorkspaceExecPort`, `HydrangeaProcessSupervisionPort` | — | P6, P11 |
| `LoginShellPATH`, `LoginShellEnv` | **Port.** These are inside the launcher: a plugin asks to launch `claude`/`codex`/`grok` and the host resolves PATH. They move with `ProcessHost` in P11. Other app users (`GitRunner`, `GhCLITokenBridge`, `MCPConfigImporter`, `AppStore`) keep using them through the SDK module. | process launcher | — | P6, P11 |
| `ProcessStallMonitor` | **Port** (`NucleicProcessSupervision`). Its main users move host-side with `NucleicPlatformTools`. The plugin keeps only agent-CLI spawn supervision. | `HydrangeaProcessSupervisionPort` | — | P3, P11 |
| `RiskClassifier` (453 lines) | **Split.** The generic shell/file/tool classification (Bash via `ShellLexer`, Read/Edit/Write/WebFetch, `ToolSearchOutput`) moves to `HydrangeaRuntime/Policy/GenericRiskClassifier`. The Obsidian tool table (`RiskClassifier.swift:28-37`, 111 hits) and the host-tool risks become host data: `AdvertisedTool.risk` plus a `ToolRiskTable` that `NucleicApprovalPolicyAdapter` composes. Plugins call `host.approvalPolicy.risk(toolName:input:)` and never the classifier directly. | `HydrangeaApprovalPolicy` (A1, already landed as an adapter) | `obsidian` ×111 stays app-side in the table | P7 |
| `ShellLexer` (341 lines) + `ShellCommandSummary` + `GitCommandSummary` | **Move** verbatim. They are pure. `ShellCommandSummary` calls `GitCommandSummary.classify`, so the git summary moves with it (as built, P7). | `HydrangeaRuntime/Policy/` | `autoship` ×2 (comments only) | P7 |
| `NucleicApprovalPolicy`, `GitPublishGate`, `GitHubPublishGate`, `HostExecPolicy` | **Stay** behind the policy port and host tools. The publish gates fire from host-side instrumentation (git/gh gate routes), not from plugins. | `HydrangeaApprovalPolicy`, host tools | — | P4, P7 |
| `ApprovalCoordinator` | **Port** (A1 conformance landed). A3 moves it into the SDK. | `HydrangeaApprovalBroker` | — | P2 |
| `NativeSubagentPolicy` | **Split.** The `applies(to:)` predicate (which reads `orchestraActive`) is replaced by "the lease advertises a tool with `replacesNative ∋ .subagentSpawn`". The per-provider argument spellings move into each plugin. | `ToolEndpointLease.tools` | `orchestra` (via `run.orchestraActive`) | P5 |
| `ConflictCoordinator` (+ `ShellWriteClearance`, `ProjectMisroute*`, `WorktreeMutationGuard`) | **Port** (`extension ConflictCoordinator: HydrangeaEditGatePort`, landed with A1 step 6, §0.12). Plugins call `editGate.clearEdit`/`clearShellWrites`/`checkScope`, and the `ProjectMisroutePrompt` text arrives as `ScopeMismatch.message`. `WorktreeMutationGuard`, the pre-check, is folded into `clearEdit`. | `HydrangeaEditGatePort` | `misroute` (Claude 4, Codex app-server 6, Grok 2, ACP 2): `projectMisrouteMatch` → `editGate.checkScope` | P2 |
| `ContainerManager`, `ContainerControlPlane`, `ContainerizedProcessHandle`, `ContainerAttachedRunRegistration`, `ContainerTurnActivityPublisher` (now in the Claude file), `GitHubCredentialProvisioner` | **Port** (`NucleicWorkspaceExec`, landed with A1 step 6; P6 extends it). The turn-activity publisher moves host-side into `attachRun`. | `HydrangeaWorkspaceExecPort` | — | P6 |
| `MacVMManager`, `MacVMSpec`, `MacVMSettings`, `HydrashellEnvironment`, `ArtifactCopier`, `HostCommandConflict*` | **Stay**, used only by `NucleicPlatformTools` | host tools | — | P3 |
| `MCPLaunchSpec`, `MCPBridge*`, `MCPContainerServer`, `MCPContainerStatusBoard`, `MCPHarnessEnvMerge` | **Stay** (host). The lease's `servers` carries their rendered form. | `ToolEndpointLease.servers` | — | P4 |
| `JSONRPCConnection` | **Move** | `HydrangeaPluginKit/JSONRPC` | — | P1 |
| **Provider login** (`ClaudeOAuth`, `CodexOAuth`, `GrokOAuth`, `ClaudeLoginKeychain`, `AgentLoginCoordinator`, `OAuthLoopback`) | **Split (P10, owner decision 4).** The protocol halves (authorize URL, PKCE, code exchange, refresh, auth-file render/parse: `CodexAuthFile`, `GrokAuthFile`) move into each plugin as an `AgentLoginFlow` conformance. UI, browser/loopback, Keychain/`LinuxSecretStore` storage, remote-login capture (`RemoteLoginChallenge` is already SDK) and `AgentLoginCoordinator` stay host-side. | the plugin vends `AgentLoginFlow`; the host drives it | — | P10 |
| **Credential flows** (`ClaudeCredentialBroker`, `CodexCredentialBroker`, `GrokCredentialBroker`, the `SessionController` container env merge, `CodexAuthFile.currentSubscriptionPlanType`) | **Port** (`NucleicCredentialPort`, landed with A1 step 6; P8 extends it). `agentEnvironment(for:placement:)` absorbs `SessionController.preparedContainerSpec()`'s Claude token merge and the `"nucleic-translated"` dummy key. `subscriptionPlan(.codexAuth)` replaces the direct `CodexAuthFile` read. The brokers' refresh logic calls the plugin's `AgentLoginFlow.refresh` after P10. | `HydrangeaCredentialPort` | — (the dummy key string moves host-side) | P8 |
| **`ClaudeTokenProxy`** + `Translation/` (2,964 lines) | **Move** into `HydrangeaPluginClaude`. It is Anthropic-wire specific, and its translation lanes exist only so the Claude CLI can drive GPT and Grok models. Its credential reads (`claudeCredentialBroker.freshAccessToken`, `CodexControlAPIKeyStore`, `XAIControlAPIKeyStore` via `TranslationCredentials`) become `credentials.freshAccessToken(.claudeOAuth)` and `credentials.secret(.openAIAPIKey / .xaiAPIKey)` (a new port method, §3.2). Container relay: the plugin declares `WorkspaceRequirements.relayedSockets = ["model-proxy"]`, the host returns the host path in `PreparedWorkspace.relayedSockets`, and the plugin binds a `ControlSocketServer` there. The per-container proxy leasing moves from `ApprovalServerRegistry` into a plugin-side `ClaudeProxyRegistry` keyed by `PreparedWorkspace.containerName`. | Claude plugin + credential and workspace ports | — | P8 |
| `ConflictCoordinator`'s lock locations | **Already SDK** (`HydrangeaCore`) | — | — | — |
| `BackendDiagnostics` | **Split.** The generic text over `WorkspaceExitDiagnosis` moves to `PluginKit/Diagnostics`. Settings-pane wording ("Settings → Sandbox") becomes a host-supplied `remedyHint` on the diagnosis. | `WorkspaceExitDiagnosis` | — | P6 |
| `AgentContextWindowSettings`, `EffortLadder`, `ExternalAgentIntegrationSettings`, `OrchestrationMode`, `ContainerServiceSettings` (reads in backends) | **Stay.** The host resolves them into run fields or plugin configuration: `RunSpec.contextWindow`, `RunSpec.unattended`, `ACPPluginConfiguration.customAgent`, and so on. | `RunSpec` additions / `PluginBackendConfiguration` | `orchestra` via `OrchestrationMode` (Grok) | P5 |

### 3.2 Port additions A2 needs

All of these are additive to A1's new protocols. Each one lands together with its
`FakeRuntimeHost` and `RuntimePortContract` update.

- **Tool endpoint:** the lease and callback extensions in §2.3, and `NativeToolRole`.
- **Workspace:**
  - `WorkspaceRequirements` (relayed sockets, agent home staging), passed to `prepare`;
  - `PreparedWorkspace.relayedSockets: [String: String]`;
  - `WorkspaceExitDiagnosis.remedyHint: String?`.

  `ContainerSpec.controlSocketHostPath`/`proxySocketHostPath` then become host-internal. The
  Claude-named `ContainerSpec.claudeHomeStaging`/`claudeHomeWritable` fields generalize to
  `agentHome*` with app typealias accessors. That rename is optional, but cheap while there is
  one consumer.
- **Credentials:** `secret(_ kind: CredentialKind) async -> String?` for API keys. These are
  short-lived reads; refresh tokens are never exposed.
- **Specs:**
  - `RunSpec.unattended: Bool`, which replaces the app-side `isUnattendedOrchestraRun` for every
    plugin read;
  - `RunSpec.contextWindow: Int?` and `RunSpec.backendOptions: JSONValue`, the host-resolved
    per-backend settings that `AgentContextWindowSettings`/`ExternalAgentIntegrationSettings`
    supply today.

  These are defaulted init params, and the legacy-label app init fills them.

### 3.3 Purity enforcement for plugins

- **P0** extends `check.py`'s `scan()` roots to `hydrangea/Plugins` (production) and
  `hydrangea/Tests/HydrangeaPlugin*` (`--include-tests`). The baseline stays at 178/8, because no
  plugin file exists yet.
- Every move slice requires `--mode fail` to report no `MIGRATE`/`UNCLASSIFIED` row under
  `hydrangea/Plugins/`. There is no baseline allowance: plugins get **zero** classified rows.
- The words the plugin side must stop spelling, by source:
  - `orchestraActive`, `orchestraWorkerSpawner` and the 6 other `orchestra*Handler` accessors,
    `isUnattendedOrchestraRun`, and `OrchestrationMode` → host tool registration plus
    `RunSpec.unattended`;
  - `obsidian*` (the watch wrapper, `teardownObsidianWatches`, `obsidianWatchHandler`) → host
    product tools;
  - `projectMisrouteMatch` and `ProjectMisroute*` → `editGate.checkScope`.
- **Brand strings (owner decision 3):** recommended, a plugins-only stem list that adds `nucleic`.
  It is scoped to `hydrangea/Plugins`, because `HydrangeaMesh` legitimately reads
  `NUCLEIC_CHANNEL`. The live occurrences are listed in §0.7, and all of them become lease or host
  data. Comments are already excluded by the lexer.

## 4. `BackendID` and plugin registration

### 4.1 Recommendation: an open registry keyed by the closed enum now, and an open ID later

```swift
public struct AgentBackendDescriptor: Sendable {
    public let id: BackendID
    public let displayName: String
    public let capabilities: BackendCapabilities
    public let credentialKinds: [CredentialKind]        // what agentEnvironment must supply
    public let modelPrefixes: [String]                  // forModel routing data
    public let placements: Set<PlacementKind>           // host-only for ACP wrappers in v1
}

public protocol HydrangeaAgentPlugin: Sendable {
    var descriptors: [AgentBackendDescriptor] { get }
    func makeBackend(_ id: BackendID, host: any HydrangeaRuntimeHost,
                     configuration: PluginBackendConfiguration) -> (any AgentBackend)?
    func workspaceRequirements(_ id: BackendID, run: RunSpec) -> WorkspaceRequirements
    func loginFlow(_ id: BackendID) -> (any AgentLoginFlow)?     // P10; nil until then
}

public struct AgentPluginRegistry: Sendable {
    public init(_ plugins: [any HydrangeaAgentPlugin])   // duplicate claim on an id = precondition
    public func makeBackend(_ id: BackendID, host: …, configuration: …) -> any AgentBackend
        // unknown/unlinked id → UnavailableBackend: start() finishes with
        // BackendError.unavailable("<id> is not installed on this host")
    public func backend(forModel: String?) -> BackendID?   // descriptors first, then BackendID.forModel
    public var installed: [BackendID]                       // advertised in runner presence later
}
```

In A2, **`BackendID` stays the closed `String` enum on the wire and in the store.**

- **Wire impact: none.** No `HydrangeaProtocol` byte changes, so `protocol-abi` stays at 264
  files.
- **Persistence: one read-side fix.** `GRDBMetadataStore`'s `BackendID(rawValue:) ?? .claudeCode`
  silently retargets a session. Change it to keep the session and surface the unavailable-backend
  state. Without that fix, a host that does not link a plugin cannot preserve a session that names
  it, and with the enum still closed the case cannot otherwise arise.
  *2026-10-18 (P10):* done as option (b) of §5.4's P10 entry. A row whose stored id is unknown is not
  loaded as a `Session`, is kept byte for byte, is surfaced at restore, and is deleted with its project.
- **The `UnavailableBackend` stub is required even with a closed enum.** `hydrangead` builds may
  link a subset of plugins, so the factory stops being total.
  *Superseded by the owner, 2026-10-16:* no stub type (`AgentBackend.id` is static, so one stub cannot stand
  for nine ids). A registry miss is `notInstalled(backendID)`: `makeBackend` throws it, and the caller surfaces
  the session as unavailable. The app's `NucleicBackendRegistry` (P9a) and D1's `HydrangeadPluginRegistry`
  both answer that way; until P9e makes `AppStore.BackendFactory` able to carry it, the app's factory switches
  log the miss and build the backend themselves (§5.4, P9a). *2026-10-17 (P9e):* the factory is optional,
  both switches resolve through the SDK `AgentPluginRegistry` with no fallback, and a miss surfaces the
  session as unavailable with the `notInstalled` text.

`BackendID.forModel` stays in Protocol, because iOS uses it. The registry consults descriptors
first, so a plugin's `modelPrefixes` add routing without editing Protocol.

### 4.2 Later: an open ID (owner decision 2)

Convert `BackendID` to a `RawRepresentable` struct with `static let` cases, as `CredentialKind`
already is.

- **Encoding:** byte-identical, a JSON string.
- **Source impact:** the 17 exhaustive `switch`es gain a `default`. The compiler finds them all.
- **Older peers** still decode `BackendID` strictly, so a session on a new backend ID must not
  reach them. This needs a peer capability (`openBackendIDs`). Below that capability, the sender
  omits the session or downgrades it to `.acp`. The owner chooses which.
- `.acp` remains the escape hatch for third-party agents in the meantime.

Recommendation: defer the conversion until a real third-party plugin exists. A2's registry already
removes the code-level closure.

## 5. Implementation checklist

Every slice is one worker with a disjoint write scope, and leaves the app building and behaving
identically. Plugins are linked incrementally: each backend moves only after its last NucleicCore
type reference is behind a port. Ordering constraints follow the table.

### 5.1 Validation legs

- **L-SDK** (Linux scratch container, worktree mount): `swift build --package-path hydrangea
  --scratch-path hydrangea/.build/a2 && swift test --package-path hydrangea --scratch-path
  hydrangea/.build/a2 --filter '<suites>'`.
  Plugins are SDK targets, so their unit tests run on Linux even though NucleicCore does not
  (RUNTIME_PORT §7.3).
- **PURITY:**
  - `python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline` must still show
    178/8 after every slice.
  - After P0, `--mode fail` must show no row under `hydrangea/Plugins/`.
- **MAC** (macOS VM): `make test-compile`, then `swift test --filter '<suites>'`, then the app
  build (`make dev`). Suspend the VM after.
  - Backend suites: `MCPBackendApprovalTests`, `CodexAppServerBackendTests`, the
    `FakeClaude`/`FakeACP`/`FakeGrok` contract tests, `HostExecPolicyTests`,
    `HostExecAutoApprovalTests`, `ObsidianMCPTests`, `ACPMCPServersTests`, `CodexMCPArgsTests`,
    `GrokMCPConfigTests`, `ClaudeMCPLaunchTests`, `MCPBridgedToolApprovalTests`, `RunSpecCompatTests`.
- **SMOKE** (macOS VM, from slice P5 on): one real Claude turn and one Codex turn that call
  `host_exec` and `nucleic_monitor` through the app. This checks that the tool surface is identical
  across the refactor. The lease's `tools` list is compared with a golden captured before P3
  (`LeaseToolSetGoldenTests`).

### 5.2 Slices

| # | Slice | Write scope | Validation | Tests added |
|---|---|---|---|---|
| **P0** | **Scaffold and gate.** Add `hydrangea/Plugins/HydrangeaPluginKit` (a module-doc file only) and its target, product and test target. Add root `Package.swift` deps for `HydrangeaPluginKit`. Extend the purity scan roots to `hydrangea/Plugins` (and plugin tests under `--include-tests`), with a check.py unit test. | `hydrangea/Package.swift`, `hydrangea/Plugins/HydrangeaPluginKit/HydrangeaPluginKit.swift`, `hydrangea/Tests/HydrangeaPluginKitTests/ModuleTests.swift`, root `Package.swift` (deps lines only), `tools/hydrangea-purity/check.py`, `tools/hydrangea-purity/README.md` | L-SDK, PURITY (178/8 unchanged), MAC build | `ModuleTests`; a purity self-test that a planted `orchestra` identifier under a temp `Plugins/` dir is reported |
| **P1** | **Kit primitives move.** `git mv` `JSONRPCConnection.swift` and `Claude/ControlSocketServer.swift` into the kit (Endpoint/, JSONRPC/), made `public`. Add `@_exported import HydrangeaPluginKit` to `ProtocolExports.swift`. | the two moved files; `Sources/NucleicCore/ProtocolExports.swift` (one line); `hydrangea/Package.swift` (kit NIO deps) | L-SDK `HydrangeaPluginKitTests`, MAC with `ClaudeTokenProxyTransportTests\|CodexAppServerBackendTests\|FakeACPContractTests` | Move `ControlSocketServer` unit coverage and the JSON-RPC framing tests into `HydrangeaPluginKitTests` (Linux leg) |
| **P2** | **Thread the host in (approvals and the edit gate first).** The A1 step 6 composition has landed (§0.12): `NucleicRuntimeHost` is built by `AppStore+Runtime.swift`, and `ConflictCoordinator` conforms to `HydrangeaEditGatePort`. This slice hands that host to both factories. All five backend inits gain `host: any HydrangeaRuntimeHost`. Backends switch from `ApprovalCoordinator` / `ConflictCoordinator` / `projectMisrouteMatch` to `host.approvals(for:)` / `host.editGate`. Factories pass `runtimeHost`. | `Sources/NucleicCore/Runtime/*` (new files), backend init + approval/arbitration call sites in the five backend files (the regions that name `approvals`, `conflictCoordinator` and `projectMisroute*` only), `NucleicApp.swift` and `NucleicHeadless.swift` factory regions | MAC full backend suites, PURITY | `NucleicRuntimeHostContractTests` (edit gate against a real `ConflictCoordinator`: clear/wait/deny mapping, `ScopeMismatch` text equals today's `ProjectMisroutePrompt`) |
| **P3** | **Extract `NucleicPlatformTools` (verbatim).** Move `ClaudeCodeBackend.swift:3807-5998` (host exec, copy artifact, VM, container, stall handling) and the monitor bridge (`:3259-3806`) into `Sources/NucleicCore/Runtime/PlatformTools/` as one actor per run. `ClaudeCodeBackend.registerPlatformTools` delegates to it. The nested runtimes keep working unchanged, because they still call `registerNucleicTools`. | `ClaudeCodeBackend.swift` (those regions → delegation), new `Runtime/PlatformTools/*.swift` | MAC with `HostExec*`, `ProcessStallMonitorTests`, the monitor tests, `FakeClaudeContractTests`, `CodexAppServerBackendTests`; SMOKE baseline captured | `LeaseToolSetGoldenTests`: the registered tool names per grant combination, captured from the pre-move code and pinned |
| **P4** | **Host product, interaction and instrumentation tools.** Move `registerNucleicTools`'s product half (Orchestra, mesh, knowledge, Obsidian with its watch teardown, PR review, bridged MCP, ask-user, plan review) and every backend's duplicated git/gh/command/shell report and gate registrations into `NucleicProductTools`, `NucleicInteractionTools` and `NucleicWorkspaceInstrumentation`. Extend the landed `NucleicToolEndpoint.lease` so it registers platform + product + instrumentation, the §2.3 port additions (SDK), and `FakeRuntimeHost` updates. | `hydrangea/Sources/HydrangeaRuntime/Host/ToolEndpoint.swift`, `hydrangea/Sources/HydrangeaTestSupport/{FakeRuntimeHost,RuntimePortContract}.swift`; new `Sources/NucleicCore/Runtime/{ProductTools,InteractionTools,WorkspaceInstrumentation}.swift` and the landed `NucleicToolEndpoint.swift`; `ClaudeCodeBackend.swift` `registerNucleicTools` region (→ calls the host types) | L-SDK `HydrangeaRuntimeTests`, MAC full backend suites + `ObsidianMCPTests\|MCPBridgedToolApprovalTests`, PURITY | `ToolEndpointLeaseTests` (SDK: `NativeToolRole` and `AdvertisedServer` round-trips); `NucleicToolEndpointTests` (lease over a temp-socket `MCPApprovalServer`: the advertised set equals the P3 golden; `release` unregisters and cancels in-flight handlers; `emit` reaches the plugin's sink; Obsidian watches unsubscribe on release) |
| **P5** | **Backends lease instead of nesting.** In order: Codex exec → Codex app-server → Grok build → ACP → Claude, each as its own commit. Each backend drops `platformToolRuntime`, calls `host.toolEndpoint.lease` with its native callbacks, renders client config from the lease (`MCPClientConfig` in the kit), derives the native-subagent block from `replacesNative`, reads `run.unattended`, and forwards stall/interrupt/monitor control to the port. Delete `configurePlatformToolRuntime` and `registerNucleicTools` once Claude is done. | per backend file (one at a time) + `PluginKit/MCPClientConfig/*`; `NativeSubagentPolicy.swift` (delete `applies`, keep spellings until the move); `hydrangea/Sources/HydrangeaRuntime/Specs/RunSpec.swift` (`unattended`, `contextWindow`, `backendOptions`); `Runtime/NucleicRunExtensions.swift` (legacy init fills them) | MAC per backend + SMOKE, L-SDK kit tests, PURITY | `MCPClientConfigTests` (Linux: Codex args, Grok project file and ACP `mcpServers` from a fixed lease are byte-equal to today's `CodexMCPArgsTests`/`GrokMCPConfigTests`/`ACPMCPServersTests` goldens); `StopArmedMonitorsForwardingTests` (non-Claude backends now stop monitors) |
| **P6** | **Wire backends to the workspace and supervision adapters.** Extend the landed `NucleicWorkspaceExec` over `ProcessHost`/`ContainerManager`/`ContainerControlPlane`/`CommandInterceptor.hookEnv`, with `attachRun` absorbing `ContainerTurnActivityPublisher` and the attached-run registration, and with `WorkspaceRequirements`/relayed sockets, and the landed `NucleicProcessSupervision` as needed. Backends replace direct container/process calls with `host.workspaces` / `host.supervision`. The generic part of `BackendDiagnostics` → kit. | `Sources/NucleicCore/Runtime/{NucleicWorkspaceExec,NucleicProcessSupervision}.swift`; `HydrangeaRuntime/Host/WorkspaceExec.swift` (additions); backend launch regions; `Backend.swift` (`BackendDiagnostics` only); `PluginKit/Diagnostics/*` | MAC full + container suites (`BackendDiagnosticsTests`, the `ContainerManager` suites), SMOKE in container and host placements | Contract: `.host` launch of `/bin/echo` through the adapter; container `prepare` → `instrumentationEnv` equal to today's `hookEnv`; `diagnoseAbnormalExit` maps OOM |
| **P7** | **Policy split.** `ShellLexer` and `ShellCommandSummary` move verbatim to `HydrangeaRuntime/Policy`. `GenericRiskClassifier` moves to the SDK. The app keeps `RiskClassifier` as a thin composition over the generic classifier plus `ToolRiskTable` (Obsidian and host tools). Backends call `host.approvalPolicy.risk`. | `ShellLexer.swift`, `ShellCommandSummary.swift` (git mv), `RiskClassifier.swift` (split), new `HydrangeaRuntime/Policy/*`; backend `RiskClassifier.classify` call sites; `Runtime/NucleicRuntimeAdapters.swift` | L-SDK (`ShellLexerTests` + generic classifier tests move to `HydrangeaRuntimeTests`, Linux), MAC `RiskClassifierTests`, PURITY (SDK must add no `obsidian`) | Parity test: for the existing `RiskClassifierTests` corpus, app `RiskClassifier.classify` == composed policy risk |
| **P8** | **Credentials + token proxy.** Extend the landed `NucleicCredentialPort` with `secret`, and make `agentEnvironment` authoritative. Move `SessionController.preparedContainerSpec`'s Claude merge into `agentEnvironment`. Move `ClaudeTokenProxy` + `Translation/` behind `credentials` and `relayedSockets`. Move the proxy-lease half of `ApprovalServerRegistry` into a Claude-side registry. | `Sources/NucleicCore/Runtime/NucleicCredentialPort.swift`; `SessionController.swift` (`preparedContainerSpec` region + `proxySocketHostPath` lines only); `Claude/ClaudeTokenProxy.swift`, `Claude/Translation/*`, `Claude/ApprovalServerRegistry.swift` (proxy half); `ClaudeCodeBackend.swift` proxy region; `HydrangeaRuntime/Host/Credentials.swift` (`secret`) | MAC `ClaudeTokenProxy*Tests\|TranslationEngineTests\|TranslationProxyIntegrationTests\|ClaudeCredentialBrokerTests`, SMOKE (subscription Claude in a container; a translated GPT SKU) | `CredentialPortContractTests` (env merge parity with today's `preparedContainerSpec`; refresh tokens never in env) |
| **P9a** | **Move Codex.** `git mv` `Codex/{CodexAppServerBackend,CodexExecBackend,*Decoder,CodexToolGate,CodexGateOwnership,CodexRuntimeEnvironment,CodexDecisionMapping,CodexAuthFile}.swift` → `hydrangea/Plugins/HydrangeaPluginCodex/`. Add a `CodexPlugin: HydrangeaAgentPlugin`. Move decoder/mapping/gate unit tests to `HydrangeaPluginCodexTests`. Add a temporary re-export. | those files; `hydrangea/Package.swift`; root `Package.swift` deps; `ProtocolExports.swift` (one line); the listed tests | L-SDK `HydrangeaPluginCodexTests` (Linux), MAC + SMOKE, PURITY `--mode fail` clean under Plugins | — (moved tests) |
| **P9b** | **Move Grok build.** Same pattern; `GrokOAuth`/`GrokCredentialBroker` stay. | `Grok/{GrokBuildBackend,GrokStreamDecoder,GrokHookConfig,GrokMCPConfig,GrokToolNames,GrokAuthFile}.swift` | same | — |
| **P9c** | **Move ACP.** Rename `GrokACP*` → `ACP*`; add `ACPPlugin` with five descriptors. The custom `.acp` agent comes from `PluginBackendConfiguration`. | `Grok/GrokACP*.swift`, `ACP/ACPAgent.swift` | same | `ACPPluginDescriptorTests` (five IDs, host-only placement) |
| **P9d** | **Move Claude.** `ClaudeCodeBackend`, decoder, mapping, `ClaudeTokenProxy`, `Translation/` → `HydrangeaPluginClaude`. | `Claude/*` minus `MCPApprovalServer`, `ApprovalServerRegistry`, OAuth/broker/keychain | same; `TranslationEngineTests` move to Linux | — |
| **P9e** | **Registry + factory.** Add `AgentPluginRegistry` and `UnavailableBackend` to the SDK. Add `NucleicPluginRegistry.make()`. Replace both factory switches with one `registry.makeBackend`. Make the `GRDBMetadataStore` unknown-backend fix. Drop the four plugin re-exports and the kit re-export, and fix the imports that surfaces. | `HydrangeaRuntime/Plugin/*`; `Sources/NucleicCore/Runtime/NucleicPluginRegistry.swift`; `NucleicApp.swift`/`NucleicHeadless.swift` factory regions; `GRDBMetadataStore.swift:2611` region; `ProtocolExports.swift`; app/test import lines | L-SDK `HydrangeaRuntimeTests`, MAC full suite + app build + SMOKE, PURITY | `AgentPluginRegistryTests` (duplicate claim, unknown ID → unavailable stream, `forModel` precedence); `UnknownBackendPersistenceTests` |
| **P10** | **Provider login split** (owner decision 4). Each plugin vends an `AgentLoginFlow` (authorize URL / PKCE / exchange / refresh / auth-file codec); the brokers and `AgentLoginCoordinator` drive it. | `Claude/ClaudeOAuth.swift`, `Codex/CodexOAuth.swift`, `Grok/GrokOAuth.swift` → plugins; brokers updated in place | L-SDK OAuth tests (Linux), MAC `*OAuthTests\|*CredentialBrokerTests`, a manual login smoke | Flow parity tests per provider |
| **P11** | **D1 prep (optional in A2).** `HydrangeaRuntimeProcess` (`ProcessHost`, `ChildProcess`, `LoginShell*`, `ProcessStallMonitor`, Windows legs) and `HydrangeaToolEndpointServer` (the generic MCP-over-HTTP core extracted from `MCPApprovalServer`; product schemas stay app-side as registered tool definitions). | named files + manifests | L-SDK with the process tests on Linux, MAC full | moved tests |
| **P12** | **Docs/tracker.** Mark A2 done; update ADAPTERS/BACKEND_PROTOCOL paths; add knowledge-graph entities. | `hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md` (A2 row + paragraph), this doc's status line, `docs/ADAPTERS.md` path references | — | — |

### 5.3 Ordering and parallelism

- **Sequence:** P0 → P1 → P2 → P3 → P4 → P5. P3 and P4 must be serial: both carve
  `ClaudeCodeBackend.swift`, in disjoint regions, but P4 needs P3's actor.
- **After P2, in parallel with P3–P5:** P6, P7 and P8. Each touches different regions of the
  backend files, so their scopes must name exact regions, and they run after P5's commit for any
  backend they share.
- **Moves:** P9a–d start only after P5–P8 have removed every NucleicCore reference from the
  backend being moved. The pre-move gate is a §0.5-style identifier scan that finds zero app
  types. P9a–c can run in parallel, because their directories are disjoint. P9d goes last. P9e
  follows all four.
- **Optional for "A2 done":** P10 and P11. They are prerequisites of D1 (`hydrangead` without
  Nucleic needs SDK-side process hosting, a tool endpoint server, and refresh flows).

Rough size: P3 and P4 are L (about 5,000 lines moved, most of them verbatim). P5 is L across five
commits. P6 and P8 are M. Everything else is S.

### 5.4 Progress

- [x] **P0 Scaffold and gate.** `hydrangea/Plugins/HydrangeaPluginKit` is declared in
  `hydrangea/Package.swift` as an ordinary `.target(name:path:)` with `path: "Plugins/HydrangeaPluginKit"`,
  one `.library` product, and a `HydrangeaPluginKitTests` test target (`path: "Tests/HydrangeaPluginKitTests"`).
  The kit depends on `HydrangeaRuntime`, `HydrangeaProtocol` and `NIOCore`/`NIOPosix`/`NIOHTTP1`.
  Per-backend plugin targets are **not** declared yet: SwiftPM rejects a target with no sources and git
  does not track empty directories, so each of `HydrangeaPlugin{Claude,Codex,Grok,ACP}` is declared in
  the slice that lands its first file (P9a–d); `hydrangea/Plugins/README.md` records the layout. The
  purity gate scans `hydrangea/Plugins` with `nucleic` as a plugins-only stem
  ([tools/hydrangea-purity](../../tools/hydrangea-purity/README.md)); the production baseline is
  unchanged (178 hits, 8 `UNCLASSIFIED`), the kit has zero hits, and `tools/hydrangea-purity/test_check.py`
  pins that a planted `orchestra*` identifier or a `nucleic` string under a temp `Plugins/` is reported.
- [x] **P1 Kit primitives move.** `JSONRPCConnection` and `ControlSocketServer` (with
  `ControlSocketLimitPolicy`, `ControlSocketRejectionResponse`, `ControlSocketRequest`,
  `ControlSocketRequestBody`, `ControlSocketResponseWriter`, `ControlSocketKeepalive` and the two error
  enums) are `git mv`'d into `HydrangeaPluginKit/{JSONRPC,Endpoint}` and made `public` (the two value
  structs gained explicit public initializers). `ProtocolExports.swift` re-exports the kit, and the root
  `Package.swift` lists `HydrangeaPluginKit` on `NucleicCore` and `NucleicCoreTests`. Their unit tests moved
  to `HydrangeaPluginKitTests` and run on Linux. The debug-only counters (`debugConnectionCount`,
  `debugKeepaliveEmissions`, `debugIsOutputWritable`) stay internal and are reached with `@testable`.
- [~] **P2 Thread the host in** (first half; the lease contract is unchanged). All five backends take
  `host: (any HydrangeaRuntimeHost)? = nil`; the factories in `NucleicApp.swift` and `NucleicHeadless.swift`
  build **one** `NucleicRuntimeHost` over the shared `ApprovalServerRegistry` (the A1 follow-up) and hand
  it to `AppStore(runtimeHost:)` and to every backend, so the store and its backends share one set of
  adapters. Backends reach the lock system through the host's `HydrangeaEditGatePort`
  (`resolveBackendEditGate`) at the raw-shell write check, the edit arbitration (Claude and Grok build,
  whose texts the port reproduces exactly) and the git/gh observations. Deliberately **not** routed
  yet, each for a stated reason:
  - *approvals*: `NucleicApprovalBrokers` hands out one coordinator per session, but the store builds a
    new backend for the same session at a context switch or compaction and shuts the old one down, which
    cancels its outstanding approvals. A shared broker would let that cancel the new backend's waiters.
    Routing waits for A3's broker ownership;
  - *project-misroute*: the port's `checkScope(session:paths:)` has no `command:workdir:` form, which
    every backend's Bash check uses. It needs an SDK edit-gate addition first;
  - *Codex app-server and ACP file-change arbitration*: they pass the arbiter's optional
    `denialNotice` through (a bare deny when it is nil), which `clearEdit`'s generic text would change;
  - *command and shell observations*: `WorkspaceObservation.command`/`.shell` are a lossy view of the
    report DTOs the coordinator consumes.
- **Gotcha (found in P1): product-dependency conditions are package-wide.** SwiftPM's swiftbuild backend
  (Xcode 27 default) narrows a package product dependency to the platforms of the narrowest declaration
  anywhere in the *same package*. `HydrangeaProtocol` declared NIOCore/NIOPosix/NIOHTTP1 as
  `.when(platforms: [.linux, .windows])`, so `HydrangeaPluginKit`'s unconditional NIO dependency was
  dropped on macOS and its `import NIOCore` failed with "unable to resolve module dependency" (a bare
  repro package builds; the native backend also builds, which is what hid it from Linux). Fix:
  `.macOS` joined those three conditions in `hydrangea/Package.swift` (with a comment so nobody
  re-narrows them). `NIOFoundationCompat`/`NIOWebSocket`/`NIOSSL`/`Crypto` stay linux+windows, so
  `NIOClientFrameChannel`'s `canImport(NIOFoundationCompat)` gate still excludes it on macOS. Any future
  plugin target that needs another NIO product on macOS must widen that product's condition the same way.
- [x] **P3 Extract `NucleicPlatformTools` (verbatim).** `Sources/NucleicCore/Runtime/NucleicPlatformTools.swift`
  (an `actor`, one per session) now owns everything that was the platform half of `ClaudeCodeBackend`:
  the registrations and handlers for `copy_artifact`, `host_exec`, `mac_vm_exec`, `mac_vm_computer`,
  `mac_vm_computer_batch`, `mac_vm_request_operator`, `mac_vm_clear_notifications`, `mac_vm_control`,
  `linux_vm_exec`, `linux_vm_computer`, `linux_vm_computer_batch`, `linux_vm_control`,
  `linux_container` and `nucleic_monitor` (process and WebSocket sources, deadlines, idle and stall
  watches), plus the per-session state they used (grant flags, in-flight host and container handles,
  stalled-handle maps, scratch-container specs, VM shell-drain poller, armed monitors). The handler
  bodies were cut out of `ClaudeCodeBackend.swift` by anchor and pasted unchanged; the only edits to
  them are `handle?.sendSignal(SIGINT)` → `await cancelRun()` (six sites: the run-cancel callback),
  three `private` → internal on methods the backend and endpoint call, and one `ClaudeCodeBackend.` →
  `Self.`. `ClaudeCodeBackend` shrank from 6,349 to about 3,400 lines.
  - **Seams.** The handlers reach the app through `NucleicPlatformToolConfiguration` (the three limits
    they read from `Configuration`), `NucleicPlatformToolRun` (the `RunSpec` fields registration reads,
    under their `RunSpec` names), `NucleicPlatformToolRunLink` (the run's server, token, loopback control
    endpoint and relayed shell-socket path), and three closures: `emit`, `cancelRun`, `shellReport`.
    `emit` is a synchronous hand-off (`PlatformToolEventPort`, a lock around the stream continuation and
    a provisional sequence), not a `Task` per event, so a tool's start note still precedes its result;
    a nested runtime (Codex, Grok, ACP) still routes through its own `eventSink`.
  - **`ClaudeCodeBackend`** keeps `registerPlatformTools`, `registerNucleicTools`,
    `configurePlatformToolRuntime`, `interruptPlatformToolProcesses`, `resolveProcessStall` and
    `stopArmedMonitors` as thin delegates, so the nested runtimes keep working unchanged. Its own run loop
    still registers on its own server and token; it switches to the lease's list in P5, when Claude
    starts leasing (nothing leases yet).
  - **The lease.** `NucleicToolEndpoint` takes optional `PlatformServices` (built by `NucleicRuntimeHost`
    from the managers it already holds, plus an optional `macVMManager:`), registers the platform tools
    on the leased server through the same `NucleicPlatformTools`, and returns them in `tools` with
    `approvalGated`/`longRunning`/`replacesNative` (`nucleic_monitor` replaces `NativeToolRole.monitor`).
    The tools are held **per session**, not per lease, so grants, scratch containers and armed monitors
    persist across turns as they did on the Claude actor; `endSession(_:)` ends them. The port gained
    `resolveProcessStall`, `interruptTools` and `stopMonitors` (default no-ops in an extension, so
    `FakeRuntimeHost` and the contract needed no change). A containerized lease learns its relayed
    control-socket path from `NucleicWorkspaceExec.prepare` (`noteHostShellSocket`).
  - **§2.3 lease additions, SDK-typed and defaulted** (`hydrangea/Sources/HydrangeaRuntime/Host/ToolEndpoint.swift`):
    `NativeToolRole` (open `RawRepresentable`; `subagentSpawn`, `monitor`, `askUser`, `planExit`),
    `AdvertisedTool.replacesNative: [NativeToolRole]` and `longRunning`, `ToolEndpointLease.serverName`
    (`"nucleic"`) and `tokenEnvVar` (`NUCLEIC_MCP_TOKEN`), `ToolEndpointCallbacks.emit` and `cancelRun`.
    Not yet added (nothing consumes them before P4/P5): `AdvertisedServer`/`servers`/`skipped` and the
    `risk` field. `HydrangeaRuntimeTests` pass on Linux (41 tests).
  - **Golden.** `Tests/NucleicCoreTests/RegisteredToolListGoldenTests.swift` pins the `tools/list`
    names plus a SHA-256 of each tool's `inputSchema` and of its whole entry, for 13 grant, manager,
    monitor and worker combinations. It was captured from the **pre-move** code, and the same pinned
    values pass after the move. A second test leases the same combinations through
    `NucleicToolEndpoint` and checks that the lease serves the golden list minus the product tools and
    that `lease.tools` equals what the server serves. Plan deviation: the plan names this
    `LeaseToolSetGoldenTests`; the owner's slice named it `RegisteredToolListGoldenTests`.
  - **Left for P4/P5 (P4 has since landed; see below).** The lease did not serve the product tools (`nucleic_ask_user`,
    `nucleic_review_plan`, Orchestra, mesh, knowledge, Obsidian, PR review, bridged MCP) or the
    interceptor reports; `AppStore.makeRuntimeHost` does not pass a `macVMManager` yet, so a leased
    endpoint on the real host advertises no VM tools until P5 wires it; Claude still registers on its
    own server rather than leasing; `reportHostStall`'s auto-kill still keys off
    `isUnattendedOrchestraRun` (the run value is computed from the same keys) and becomes
    `RunSpec.unattended` in P5.
- [x] **P4 Host product tools and report routes (verbatim).** Two new files in
  `Sources/NucleicCore/Runtime/` took the rest of `registerNucleicTools` and every backend's duplicated
  interceptor registrations. This slice touched only app-side files (the SDK is untouched).
  - **`NucleicProductTools`** (an `actor`, one per session) now owns, with the handler bodies moved
    unchanged: the user's bridged MCP servers (the `MCPBridgeLocator` registration, the "unavailable this
    turn" note, and the `handleBridgedToolApproval` gate in both of its shapes); `nucleic_worker` (the
    Orchestra and the blocking shape, with the `else if` that ties the blocking worker to the plan
    handler's `if` kept as it was), `nucleic_delegate_plan`, `nucleic_supervise`,
    `nucleic_reply_to_worker`, `archive_subsession`, `nucleic_update_worker` and `nucleic_ask_supervisor`;
    `nucleic_send_message`, `nucleic_subscribe_topic` and `nucleic_wait_for_message`; the four
    `nucleic_knowledge_*` tools; the 13 `obsidian_*` tools with the watch wrapper, the armed-subscription
    set and `teardownObsidianWatches`; `nucleic_pull_request_review`; `nucleic_ask_user` and
    `nucleic_review_plan` (the approval round-trips, `askUserAnswers` included). It is the only code that
    reads the product keys of `RunExtensions`, through a `NucleicProductToolRun` that reads a `RunSpec` or a
    lease request the same way. `MCPBridgedRegistration` moved into the file with it. The only edits to the
    moved bodies: `interruptRequested = true; handle?.sendSignal(SIGINT)` is `await cancelRun()` (three
    sites: ask-user, plan review, the bridged gate's default), `self.configuration.now()` is `now()`, and
    the run's session id and auto-approve flag are set by `register` (they were backend fields).
  - **`NucleicReportRoutes`** (a `Sendable` struct of closures and services) owns the git, gh, command and
    shell report routes and the two publish gates (`GitPublishGate`, `GitHubPublishGate`), the six
    forwarding methods that every backend carried a private copy of, and `surface(forContainer:)`, the
    placement rule (full interceptors for a Control container, a hydrangeaOS host or a hydrashell host run;
    `shellOnly` for any other sandbox; none otherwise). A gate answers `deny` with its original text once
    `isAlive()` is false, which is what the `guard let self else` in each backend closure did.
  - **`ClaudeCodeBackend`** keeps `registerNucleicTools` as a thin delegate (platform, then product, then
    the monitor), so the nested Codex/Grok/ACP runtimes keep calling it unchanged; `handleBridgedToolApproval`
    (both shapes) and `askUserAnswers` forward. Its run loop registers the routes through
    `reportRoutes.register(on:token:surface:)`. The file lost about 640 lines.
  - **Codex app-server, Codex exec and ACP** each dropped their six registrations and their six private
    handler copies for `makeReportRoutes().register(...)`. Their gates' approval cards now reach `emit`
    through a `Task` hop (the same hop their nested platform tools already use), where they were a direct
    actor call.
  - **The lease.** `NucleicToolEndpoint.lease` now registers the report routes for the request's placement
    (a plugin's own `shellObserved` still replaces the default `/shell-event` handler), then the platform
    tools, then the product tools through a per-session `NucleicProductTools`, and returns all of them in
    `tools`. `NucleicProductTools.advertisedTools` states the registration's conditions, with
    `replacesNative`: `nucleic_worker` supersedes `.subagentSpawn`, `nucleic_ask_user` `.askUser`,
    `nucleic_review_plan` `.planExit`, and the ask and plan tools are `approvalGated`. The config document
    drops bridged servers whose registration was skipped (`MCPBridgedRegistration.advertised(in:)`).
    `endSession` also unsubscribes the session's Obsidian watches.
  - **Golden.** `RegisteredToolListGoldenTests` still pins the same 13 scenarios and 104 entries,
    unchanged (the pinned values were not touched), and the lease test now expects the **full** list
    instead of the golden minus the product tools. New tests there: the lease serves the same entries as
    the backend for a supervisor with every product capability and for a worker; the native roles and
    `approvalGated` flags; an Obsidian watch survives a lease and is unsubscribed by `endSession`; the
    report routes' surfaces and gates (accept, allow, deny after the session ends).
  - **Validation (macOS VM, local-disk copy).** Root `swift build --build-tests` and
    `NUCLEIC_CHANNEL=dev swift build --product nucleic-local` build. The filtered `swift test`
    (`RegisteredToolList|ClaudeCodeBackend|MCPApprovalServer|Orchestra|Knowledge|Obsidian|PlanReview|AskUser|PRReview|NucleicRuntimeHost|Codex|Grok|ACP`,
    635 tests) passes except three tests that this slice does not touch: two Orchestra chat-creation tests
    that throw `notPrepared([.sessionAttribution])` from `AppStore` (the node's persistence prerequisites),
    and `unixSocketStartSelfHealsAfterFileRemoved`, which passes when re-run alone (a load flake). The two
    Orchestra failures were not baselined against a clean HEAD. The copy omitted a sibling's in-progress
    `EvacuationPolicySettingTests.swift`, which did not compile at the time.
  - **Deviations.** (1) The plan puts the Obsidian teardown at `release(lease)`; it is at `endSession`,
    because the subscriptions deliver events as fresh turns across turns, which the Claude actor kept
    until shutdown. (2) The plan splits `NucleicInteractionTools` from `NucleicProductTools`; ask-user and
    plan review are the same approval round-trips over the same state, so they stayed in one actor, and
    the same goes for `NucleicWorkspaceInstrumentation`, which is `NucleicReportRoutes` here. (3) The SDK
    additions the plan lists for P4 (`AdvertisedServer`, `servers`, `skipped`, `risk`, `FakeRuntimeHost`
    updates) are not made: this slice was scoped to app-side files, and nothing consumes them before P5.
  - **Left for P5.** Claude still registers on its own server rather than leasing, and the nested runtimes
    still call `registerNucleicTools`; the lease has no `servers`/`skipped` fields, so a plugin gets bridged
    servers only inside `mcpConfigJSON`; fail-closed native-subagent blocking (`NativeSubagentPolicy.applies`
    is true for an Orchestra supervisor whose spawner is missing, when no `nucleic_worker` is advertised to
    carry `.subagentSpawn`) needs either a lease field or `RunSpec.unattended`-style resolved data;
    `.askUser` and `.planExit` are advertised but no plugin blocks the natives yet (Claude's `AskUserQuestion`
    and `ExitPlanMode` still arrive through the permission prompt); `reportHostStall`'s auto-kill still
    keys off `isUnattendedOrchestraRun`.
- [x] **P5 Backends lease instead of nesting** (all five legs landed; the nested legs and the `ContainerSpec` rename are tracker slice "P6", see below).
  - **How a leased Claude run acquires its endpoint.** `runLoop` builds a `ToolEndpointRequest`
    (`.container(spec)` when the run is sandboxed and a container manager exists, else `.host`;
    `PlatformToolGrants(run)`; `run.extensions.withPlatformToolRunScope(PlatformToolRunScope(run))`) and
    calls `lease` on the host's `NucleicToolEndpoint` (`host.toolEndpoint`; a backend built without a host
    gets a private endpoint over the services it was built with, whose brokers hand back its own
    coordinator). Its callbacks are the backend's own gate (`permissionPrompt` → `handleApprovalCall`), the
    ordered `emit` hand-off into the run's stream, and `cancelRun`. The lease picks the server (a shared
    Control container's registry server, or one of its own), mints the token, registers the platform tools,
    product tools, report routes and publish gates, and the backend consumes `token`, `mcpConfigJSON`,
    `hookEnv` (the interceptor env, empty unless the placement installs it), `tools` and `servers`. A
    container's control plane is brought up after the lease, bound to the leased server, and the relayed
    socket path goes back through `noteHostShellSocket`. `teardownRun` releases the lease; `shutdown` ends
    the session's tools (`endSession`). The step-boundary hook still registers on the leased server
    (`registerClaudePreToolUse`), untouched.
  - **Consumed from `tools`.** The `--allowedTools` pre-allow entries for host tools are filtered to what
    the lease advertises (`leasedAllowedTools`), so they no longer depend on the backend's own
    `macVMManager`/`containerManager` (a host with a VM manager advertises and pre-allows the VM tools even
    when the backend was built without one). The caller's own `allowedTools` pass through. The tool list was
    not turned into the pre-allow list itself: the pre-allow set is not derivable from `approvalGated`
    (Obsidian mutations are advertised but deliberately not pre-allowed; the legacy worker spelling is not
    advertised).
  - **Lease fields added** (`ToolEndpoint.swift`, additive, all defaulted so `FakeRuntimeHost` is
    unchanged): `AdvertisedServer` (`.http(url:bearerEnv:)` / `.stdio(command:args:env:)`, `autoApprove`),
    `SkippedServer`, `ToolEndpointLease.servers`, `.skipped`, `.unattended`, `.blockedNatives` (plus the
    computed `nativeRolesToBlock`, which unions it with what advertised tools replace), and
    `AdvertisedTool.risk` (optional; the host does not fill it yet, P7). Claude's bridged-server pre-allow
    and container-local harness env now come from `lease.servers`.
  - **Fail-closed rule.** `blockedNatives` holds `.subagentSpawn` whenever the request is an Orchestra
    supervisor (`orchestraActive`) or carries the blocking worker spawner, which is exactly
    `NativeSubagentPolicy.applies`, even when no `nucleic_worker` is advertised (spawner missing this
    turn). Claude renders `--disallowedTools Task,Agent` and the permission-time Task/Agent deny from it.
    `LeasedClaudeRunTests` pins the verdict and the launch arguments equal to the policy's for plain,
    supervisor, supervisor-without-spawner and worker runs.
  - **Unattended.** `PlatformToolRunScope.unattended` (filled from `RunSpec.isUnattendedOrchestraRun`)
    reaches `NucleicPlatformToolRun.unattended`, which is what `reportHostStall`'s auto-kill reads; the
    endpoint no longer reads Orchestra keys for it. `lease.unattended` carries the same value to plugins.
  - **Session-keyed control.** The port's control calls take a lease, which ends with the run, but armed
    monitors and in-flight commands outlive it. `NucleicToolEndpoint` gained session-keyed counterparts
    (`hasArmedMonitors`, `hasMonitorSink`, `noteStopRequested`, `interruptProcesses`, `stopArmedMonitors`,
    `resolveProcessStall`), which Stop, the stall alert's Kill, `stopArmedMonitors` and the
    `waitingOnBackground` check use; the port methods delegate to them. `adopt(approvals:configuration:for:)`
    lets a backend that owns its approval coordinator and tool limits hand them over before it leases, so
    the leased tools' cards are the ones `respond` resolves. A leased scratch container's hydrashell events
    fall back to the report route when the plugin passes no `shellObserved`.
  - **`macVMManager`.** `AppStore.makeRuntimeHost` takes it; the app and `AppStore.init`'s fallback pass it
    (headless has none, as before), so a lease on the real host advertises the VM tools.
  - **Nested legs landed (tracker slice "P6": Codex exec, Codex app-server, Grok build, ACP lease; the
    nesting and `claudeHome*` are gone).** Codex exec, Codex app-server, Grok build and every ACP agent no
    longer build a `ClaudeCodeBackend` to obtain tools. Each leases from the host's `NucleicToolEndpoint`
    through the shared `NucleicToolEndpoint.resolved(...)`/`leaseForRun(...)`
    (`Sources/NucleicCore/Runtime/NucleicBackendLease.swift`: the composed host's endpoint, else a private
    one over the services the backend was built with, whose brokers hand back the backend's own
    `ApprovalCoordinator`), contributes only its native gates (Codex's and Grok's `preToolUse` edit gate,
    the transcript `emit` hand-off, a `cancelRun` that stops its own agent), and renders the lease into its
    client's MCP configuration with the kit's `MCPClientConfig`. A containerized run leases first and then
    binds the leased server in `ContainerControlPlane.bringUp`; teardown releases the lease and `shutdown`
    ends the session's tools (`endSession`). The control calls (`interrupt`, `resolveProcessStall`) go to the
    endpoint by session, and all four backends now implement `stopArmedMonitors()` (they were no-ops).
  - **The kit surface** (`hydrangea/Plugins/HydrangeaPluginKit/MCPClientConfig/MCPClientConfig.swift`, pure
    and `Sendable`, no product words): `codexHostServerArgs(lease)`, `codexServerArgs(_:tokenEnvVar:exec:)`
    and `codexArgs(lease, hostServer:workspaceServers:exec:)` (Codex `-c mcp_servers.<name>…`, with the
    harness environment and collision warnings); `grokSections(lease)` (the `[mcp_servers.*]` tables, which
    `GrokMCPConfig.generate(inWorktree:sections:)` wraps in its markers); `acpServers(lease)` /
    `acpServers(endpoint:servers:)` (the `session/new` array); `harnessEnvironment(of:)`; and the TOML
    escapes (`tomlString/Key/Array` for Codex, `grokString/Key/Array` for Grok, which differ in how they
    spell `\b` and `\f`, kept byte-for-byte). The server name and the bearer env var come from the lease.
  - **The lease learned a workspace server's own launch** (`WorkspaceServerLaunch` on
    `AdvertisedServer.workspace`, defaulted nil): command, args, `cwd` and the literal env before any
    launch wrapper, plus `secretsPresent`. Codex needs the unwrapped command and the native `cwd` for a
    server without secrets, and Grok and ACP need the literal env; secrets still flow only through the
    `.stdio` wrapper's holder variables.
  - **Deleted.** `ClaudeCodeBackend.registerNucleicTools`, `configurePlatformToolRuntime`,
    `registerPlatformTools`, `interruptPlatformToolProcesses`, both `handleBridgedToolApproval` overloads, the
    `platformToolEventSink` and the lazy `platformTools`/`productTools`/`reportRoutes` (a Claude run's tools
    exist only on a lease). `NativeSubagentPolicy.applies` is gone: the policy keeps only the per-provider
    spellings, now `…LaunchArguments(blocking: Set<NativeToolRole>)`, and every backend reads the verdict
    from `lease.nativeRolesToBlock` (a run that takes no lease, such as a Codex host run with no bridged
    servers, uses `NucleicToolEndpoint.nativeRolesToBlock(for:backend:)`, the lease's own fail-closed rule).
    `CodexGateOwnership.nucleicMCPArgs/mcpServerArgs`, `GrokMCPConfig.block/tomlString/…` and
    `ACPBackend.mcpServers/mcpHarnessEnvironment` stay as thin adapters over the kit so
    `CodexMCPArgsTests`, `GrokMCPConfigTests` and `ACPMCPServersTests` keep pinning the same bytes.
  - **Rename.** `ContainerSpec.claudeHomeStaging/claudeHomeWritable` → `agentHomeStaging/agentHomeWritable`
    (owner decision), with every call site (`SessionController`, `NucleicPlatformTools`, `container-spike`,
    the SDK and app tests, `docs/WINDOWS_PORT.md`). No fixture pins the field name (`ContainerSpec` is not
    `Codable`), so no corpus changed.
  - **Behavior notes.** (1) Grok build's bridged-tool gate is now the shared `NucleicProductTools` one (the
    lease has no per-backend bridged-approval hook); its own `handleBridgedToolApproval` was deleted in the
    follow-up slice below. (2) A container run leases a server of its own for a non-Control container
    (the registry's shared server only for Control containers), as Claude's does. (3) The lease's
    `hookEnv` is merged for container runs only; a host run keeps no interceptor env, as before.
    (4) Nested runs do not call `noteHostShellSocket`; host shells they spawn post no hydrashell events, as
    before (the workspace port slice owns it).
  - **Left open by P5.** The backends reached the endpoint by its concrete type, and
    `ClaudeCodeBackend.resolveToolEndpoint` kept a copy of the resolution (both closed by the follow-up slice
    below); `.askUser`/`.planExit` natives are advertised but no plugin blocks them (still open).
  - **Validation (tracker slice "P6").** macOS VM, local-disk copy incl `.git`, `GIT_CONFIG_COUNT=0`, `-j 2`:
    root `swift build --build-tests` and `NUCLEIC_CHANNEL=dev swift build --product nucleic-local` build; the
    filtered `swift test` (564 tests in 59 suites) passes except
    `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`, which this slice does not touch
    (`SessionController.sandboxBuildGuidance(allowHostExec: false)` now mentions `host_exec` in its `copy_artifact`
    sentence). `RegisteredToolListGoldenTests` is unchanged byte-for-byte for 13 scenarios and gained
    `everyLeasedBackendServesThePinnedToolList` (all nine leasing backend ids). Linux: `swift test
    --no-parallel --filter 'PluginKit|HydrangeaRuntime'` passes (79 tests, including the new
    `MCPClientConfigTests` and the `WorkspaceServerLaunch` tests). Purity is unchanged (178 hits, 8
    UNCLASSIFIED, none under `hydrangea/Plugins`).
  - **Validation.** macOS VM, local-disk copy, `-j 2`: root `swift build --build-tests` and
    `NUCLEIC_CHANNEL=dev swift build --product nucleic-local` build. The filtered `swift test`
    (`RegisteredToolList|LeasedClaudeRun|ClaudeCodeBackend|MCPApprovalServer|NucleicRuntimeHost|NucleicBackendHostThreading|Orchestra|Codex|Grok|ACP|LinuxContainerExec|ProcessHost|FakeClaude|MCPBackendApproval|ClaudeMCPLaunch|PlanReview|ClaudeStepBoundary`,
    497 tests) passes; the one failure on the first run was this slice's own new test expecting a bridged
    server with no bridge wired, since corrected, and `LeasedClaudeRun|RegisteredToolList` (17 tests, the
    golden's 13 scenarios and 104 entries unchanged byte-for-byte, plus the lease-parity tests) passes
    after it. The VM copy needed a one-line `import HydrangeaConvergence` in
    `AppStore+ProjectConvergence.swift` (a sibling's unfinished convergence move; not in this slice's tree).
    Linux: `swift test --no-parallel --filter HydrangeaRuntime` passes (45 tests, including
    `ToolEndpointLeaseTests`). Purity is unchanged (178 hits, 8 UNCLASSIFIED).
- [x] **P5 follow-ups: one resolution path, backends hold only the port** (2026-10-14).
  - **One resolution path.** `ClaudeCodeBackend.resolveToolEndpoint` is now `NucleicToolEndpoint.resolved(...)`
    (`Runtime/NucleicBackendLease.swift`) and its run loop leases through `leaseForRun(...)`, like the other
    four. Both gained a `configuration: NucleicPlatformToolConfiguration` overload so Claude's private
    endpoint and the adopted session settings keep its command timeouts and stall thresholds (the `now:`
    overloads the others call are unchanged). `resolved` returns the port and uses any threaded host's
    endpoint (it used to fall back to a private one for a host whose endpoint was not Nucleic's; no app or
    test host hit that); `leaseForRun` is a `HydrangeaToolEndpointPort` extension that adopts the backend's
    coordinator only when the endpoint is Nucleic's (the one remaining cast, retired by A3's broker
    ownership). The step-boundary hook is untouched; it still registers on the lease's server.
  - **Backends hold only the port.** `HydrangeaToolEndpointPort` gained, additive and defaulted (so
    `FakeToolEndpoint` and `RuntimePortContract` are unchanged): `leasedServer(_:) -> (any
    ToolEndpointServerHandle)?` (a new opaque `AnyObject & Sendable` marker; `MCPApprovalServer` conforms
    app-side), `noteHostShellSocket(_:path:)`, and the session-keyed controls `noteStopRequested(session:)`,
    `interruptProcesses(session:)`, `resolveProcessStall(session:stallID:kill:)`,
    `stopArmedMonitors(session:)`, `hasArmedMonitors(session:)`, `hasMonitorSink(session:)` and
    `endSession(_:)`. Claude keeps `noteStopRequested` and `interruptProcesses` separate because it sends
    SIGINT between them. All five backends type `leasedEndpoint` as `(any HydrangeaToolEndpointPort)?`; none
    names `NucleicToolEndpoint` as a type (they still call its static helpers `nativeRolesToBlock`,
    `servers(for:port:)` and `serverName`, which are app data, not the endpoint). The handle's one cast back
    lives in `controlPlaneServer(_:)` (`NucleicBackendLease.swift`), which feeds
    `ContainerControlPlane.bringUp` and Claude's step hook.
  - **Grok build's gate deleted.** `GrokBuildBackend.handleBridgedToolApproval` (dead since P5) is gone.
    `MCPBackendApprovalTests` drives the shared `NucleicProductTools` gate through `ToolRuntimeHarness` (new
    `configureProductTools(sessionID:autoApprove:cancelRun:)`, which does what a lease does) and keeps every
    assertion: a server-claimed `readOnlyHint` still prompts (title, risk, qualified name, the session on the
    card, the user's deny reason), `.autoAllow` skips the prompt in both gate shapes, a caller's `onCancel`
    is what "cancel the run" calls, and a leased gate cancels through the bound `cancelRun` (which replaced
    Grok's direct interrupt of its own process).
  - **Tests added.** SDK: `controlRequirementsDispatchThroughTheExistential` (the new requirements reach a
    host's own versions through `any HydrangeaToolEndpointPort`), `sessionControlsDefaultToNothingHeld`
    (the fake host's defaults). App: `resolvedEndpointIsTheHostsWhenThreadedElseAPrivateOne` and
    `thePortCarriesTheServerAndTheSessionControls` (`LeasedClaudeRunTests`).
  - **Validation.** Linux (scratch container, HEAD plus this slice only, because a sibling's C1 move was
    half-landed in the shared tree): `swift build --build-tests` and `swift test --no-parallel --filter
    'PluginKit|HydrangeaRuntime'` pass (81 tests in 16 suites). Purity unchanged (178 hits, 8
    UNCLASSIFIED, none under `hydrangea/Plugins`). macOS VM (local-disk clone of HEAD plus this slice's
    files, `GIT_CONFIG_COUNT=0`, `-j 2`): root `swift build --build-tests` and `NUCLEIC_CHANNEL=dev swift
    build --product nucleic-local` build, and the filtered `swift test`
    (`RegisteredToolListGolden|PlanReview|MCPApprovalServer|ClaudeMCPLaunch|MCPBackendApproval|CodexMCPArgs|GrokMCPConfig|LeasedClaudeRun|OrchestrationMode|NucleicRuntimeHostContract`)
    passes, 178 tests in 13 suites. `RegisteredToolListGoldenTests` (13 scenarios, 104 entries),
    `CodexMCPArgsTests` and `GrokMCPConfigTests` were not edited and pass unchanged.
- [x] **P6 Backends launch their container runs through `host.workspaces`: landed 2026-10-16,
  uncommitted** (on C1 D5's exec half, `2c6b59f63`). As built:
  - **SDK port, additive and defaulted** (`HydrangeaRuntime/Host/WorkspaceExec.swift`):
    `attachRun(_:onLoss:)` hands the run a `WorkspaceRunLoss` (`attachment`, a retryable `message`, and
    `isCurrent`, which the run evaluates on its own executor); `noteRunActivity(_:_:atUptimeNanos:expectsActivity:)`
    feeds the host's expected-activity lease; `detachRun(_:attachment:)` ends supervision ahead of
    `release`. Defaults: `onLoss` over `onLost` with `WorkspaceRunLoss.genericMessage`, a no-op note, and
    a no-op detach (so `release` detaches). `noteRunActivity` is the port's one synchronous effectful
    requirement, on purpose: it runs on the decode path for every line and only records a timestamp. The
    activity vocabulary is the existing SDK `ContainerTurnActivityKind` (HydrangeaWorkspaces).
  - **`HydrangeaWorkspaceRuntime`**: `WorkspaceRunSupervisingProvider` refines `WorkspaceExecProvider` with
    `attach(_:onLoss:)` and `noteRunActivity`. `WorkspaceExecAdapter` forwards all three: it names every
    loss by the attachment it returned (lease id filled in), routes activity by the attachment's lease
    (dropped once the lease is released), and gives a plain provider's `onLost` the generic message.
  - **The attachment owns the publisher and the restart callback** (`NucleicContainerExecProvider`, a
    supervising provider). On macOS an attachment is `registerContainerAttachedRun` plus the
    `ContainerTurnActivityPublisher` it creates and starts; `exec` wires the handle's raw-output observer to
    it, and `detach` clears the observer, stops the publisher and unregisters, in the order the backends
    did. The manager's `ContainerRestartOutcome` becomes a loss only when its registration is still attached
    and its container, generation and handle id match; `isCurrent` is "still attached, and the lapsed
    activity epoch is still the publisher's current exhaustion". Those are the checks each backend's
    `deliverContainerRestartOutcome` made. The publisher class still lives in `ClaudeCodeBackend.swift`
    (macOS); only its ownership moved.
  - **The spec env still carries the spawn-attempt key.** The provider strips it into the exec's
    `spawnAttemptID` and phase observer, as before. Claude's generation stamp, which was
    `attempt.transition(to: .reserving, generation:)` right after registering, is now reported by the
    provider: just before it calls the manager, it reports `.reserving` with the attached generation for the
    exec's attempt key. `.reserving` has no deadline, so only the attempt record's timing moves.
  - **Attribution keeps the app-shaped rule.** An exec is bound to its session (kernel-gate subject, trace)
    only when its env carries a non-empty `NUCLEIC_SESSION_ID`, i.e. when the run's instrumentation
    installed it. The session is the lease owner. Otherwise the exec is unattributed, and the phase observer
    is installed either way. This is exactly `NucleicExecConventions.workspaceExec`. *Superseded 2026-10-16
    by the owner decision recorded under "P9 prerequisites, wave 2" below: every session exec is now
    attributed to the lease owner.* The owner decision as it was framed: That would gate-bind the sessions of
    projects that are not lock-controlled (`installGitInterceptor` off, so the lease's `hookEnv` is empty).
    The upside is trace coverage of every agent exec. The cost: in observe mode, those sessions' exec
    events start being recorded against a subject; under enforcement, sessions with no lock system would be
    gated for the first time.
  - **Backends** (Claude, Codex app-server, Codex exec, Grok build, ACP). Each container branch now resolves
    `NucleicWorkspaceExec.resolved(host:processHost:containerManager:endpoint:)`: the host's `workspaces`
    when one is threaded, else a private port over the backend's own manager, whose binder is the
    backend's own endpoint. It then calls `prepare(.container(spec), session:, endpoint: lease)`,
    `attachRun(_:onLoss:)` (macOS) and `launch(ProcessSpec(executable, args, cwd: spec.workdir, env,
    .pipe), in: workspace, as: nil)`. Teardown calls `detachRun` where `unregisterContainerAttachedRun`
    was, and `release(workspace, attachment:)` where `finished(name:)` was.
    - Gone from all five: every `ContainerControlPlane.bringUp`, `register`/`unregisterContainerAttachedRun`,
      the publisher construction, the `setRawActivityObserver` blocks and the backend `finished(name:)`.
    - The decode loops' `containerTurnActivityPublisher?.publish(...)` call sites are untouched: the
      property is now a `BackendRunActivity` (`NucleicBackendHost.swift`), which has the same
      `publish(_:at:expectsActivity:)` shape and forwards to `noteRunActivity`.
    - `deliverContainerRestartOutcome` became `deliverWorkspaceRunLoss`: it checks `loss.attachment ==
      runAttachment`, then `loss.isCurrent()`, then the backend's own flags.
    - Codex exec merged the interceptor env only with a coordinator, so without one it launches in a copy
      of the prepared workspace that has no instrumentation env.
  - **Claude's spawn watchdog block.** The `SpawnAttempt` is armed before `prepare`, as it was before
    `bringUp`, and its `SpawnBoundaryRace` and watchdog now race `workspaces.prepare` and, at exec,
    `workspaces.launch`. The explicit `endpoint.noteHostShellSocket` call is gone, because `prepare` notes
    the socket through the binder. The step hook's `registerClaudePreToolUse` is unchanged; its server is
    `endpoint.leasedServer(lease) as? MCPApprovalServer`, the one backend-side cast left (it goes when A4's
    hook moves onto `ToolEndpointCallbacks`).
  - `controlPlaneServer(_:)` is deleted from `NucleicBackendLease.swift`. Host placements are unchanged:
    they still launch on the backend's own `ProcessHost` (P11).
  - **`host.supervision` is not wired.** The row says "as needed", and nothing in the launch or teardown
    regions needs it: `terminate()` and `interruptThenKill()` are `ProcessHost.swift` extensions that move
    with P11. Routing through a threaded host would also change behaviour, because
    `FakeProcessSupervision.terminate` does not signal.
  - **The one deliberate behaviour change.** Codex app-server, Codex exec, Grok build and ACP container
    sessions now note the relayed control socket on the endpoint, as Claude's always did (the adapter's
    `prepare` does it). So `host_exec` under hydrashell posts shell events to it, and default-image
    `linux_container` scratch boxes reuse the session's socket. Everything else a running session sees is
    the same.
  - Tests:
    - SDK: `WorkspaceRunSupervisionTests` (6, `HydrangeaWorkspaceRuntimeTests`) and
      `runSupervisionDefaultsThroughTheHostsWorkspacePort` (`RuntimeHostPortTests`).
    - App: `BackendLaunchGoldenTests` (new), with 11 container cases: five backends × interceptor on/off,
      plus Codex exec without a coordinator. Each runs the backend against a recording engine and checks
      that the engine's `WorkspaceExec` equals, field for field, the pre-P6
      `ContainerManager.exec(name:workdir:env:argv:uid:gid:)` shape built from what the backend handed the
      port. It also pins per-backend argv and env structure, and a lifecycle of one prepare (socket noted),
      one launch, one release and no held lease. Five host cases check that a host run never reaches the
      port and that its argv and env shape is the same.
    - App `WorkspaceExecAdapterTests`: the attribution rule, port-vs-app-shaped exec parity over 30
      env × user combinations, and stale-attachment no-ops. `LeasedClaudeRunTests`: workspace resolution,
      plus the `controlPlaneServer` assertions moved to `leasedServer`. `ToolRuntimeHarness` holds the
      shared `RecordingContainerEngine`, `RecordingWorkspaces` and `RecordingRuntimeHost`.
  - **Left for P9** (what each move still meets; the first three are closed by "P9 prerequisites,
    wave 2" below):
    - ~~every backend still holds `ContainerManager` (the "is this run containerized" test, plus Claude's
      `diagnoseContainerKill`, `probeControlPlane` and `requestControlPlaneRecovery`, and Codex
      app-server's `requestNetworkRecovery`)~~; `ProcessHost` for host runs stays until P11;
    - ~~`NucleicWorkspaceExec.resolved` and `BackendRunActivity` are app-side~~;
    - ~~`SpawnAttempt` installs its observer through the app's `ContainerSpawnPhaseHooks`~~;
    - `ContainerTurnActivityPublisher` must move out of the Claude file;
    - `BackendDiagnostics` → kit is still open (independent).
  - **Validation (Linux only).** Run in a scratch container on a clean `git archive HEAD` copy with this
    slice's files overlaid, because siblings' in-progress edits broke the shared tree's
    `hydrangea/Package.swift`. C1 D6's `macVMManager` init hunk in `NucleicWorkspaceExec.swift` was backed
    out of the copy only; it is still in the tree.
    - SDK `swift build --build-tests` passes, and `swift test --no-parallel --filter
      'PluginKit|HydrangeaRuntime|WorkspaceRuntime'` passes 161 tests in 25 suites.
    - `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` type-checks, on the copy and on the shared
      tree.
    - Purity is 178 hits / 8 UNCLASSIFIED, with none in this slice's files. Convergence is 549 PASS /
      0 DRIFT, and the protocol-abi corpora are byte-identical (541 files).
    - `RegisteredToolListGoldenTests`, `CodexMCPArgsTests`, `GrokMCPConfigTests`,
      `AgentEnvironmentGoldenTests` and the verdict goldens were not edited.
    - Darwin: **not run (VMs disabled)**. CI must pass, from the repo root with `GIT_CONFIG_COUNT=0`:
      `swift build --build-tests -j 2`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`,
      and `swift test --no-parallel -j 2 --filter
      'BackendLaunchGolden|WorkspaceExecAdapter|LeasedClaudeRun|RegisteredToolListGolden|CodexMCPArgs|GrokMCPConfig|AgentEnvironmentGolden|RiskClassifier|MCPBackendApproval|ClaudeMCPLaunch|NucleicBackendHostThreading|NucleicRuntimeHostContract|Container|FakeACPContract'`.
- [x] **P7 Policy split: landed 2026-10-14, uncommitted.** As built:
  - `ShellLexer`, `ShellCommandSummary` and `GitCommandSummary` moved by `git mv` to
    `hydrangea/Sources/HydrangeaRuntime/Policy/`. `GitCommandSummary` had to move as well, because
    `ShellCommandSummary.summary` calls `GitCommandSummary.classify`. The changes are: `ShellLexer`'s
    access raised to `public` (the app's `CommandSummary`, `GhCommandSummary`, `HostCommandSummary`,
    `GitPublishGate`, `GitHubPublishGate` and `WorktreeMutationGuard` reach it through NucleicCore's
    `@_exported import HydrangeaRuntime`, with no edits); three brand comments in `GitCommandSummary`
    reworded; and a private copy of the word-boundary `clip` (12 lines) in place of the app's
    `HeuristicTitle.clip`.
  - New `GenericRiskClassifier` (`Policy/GenericRiskClassifier.swift`) holds the verbatim command
    classifier, the shared tools' risk (`risk(...) -> Risk?`), `editedPaths`/`referencedPaths`, and
    `title`/`detail` returning nil for tools it does not recognize, plus `fallbackDetail`. New
    `ToolRiskTable` (`Policy/ToolRiskTable.swift`) maps a host's tool names to risk rules.
    `classify(toolName:input:table:)` consults the built-in rows first, so a host table cannot relabel
    `Bash`. The discovery tool's name is `GenericRiskClassifier.toolSearchToolName`, pinned equal to
    `ToolSearchOutput.toolName` app-side.
  - The app's `RiskClassifier` keeps its public API. It is now `hostToolRisks` (the 26 Obsidian names as
    a `ToolRiskTable`) and the Obsidian titles and details, composed over the generic classifier.
    `NucleicApprovalPolicyAdapter` composes `GenericRiskClassifier` with `toolRisks`, which defaults to
    `hostToolRisks`, and gains `resolved(_ host:)`: the host's `approvalPolicy`, or Nucleic's own when a
    backend has no host.
  - Backend sites (the 15 are 5 `classify`, 6 path and 4 `title` calls): four `classify` calls
    (Claude ×2, Grok build, ACP) now call `NucleicApprovalPolicyAdapter.resolved(host).risk(...)`. The
    fifth, in Codex app-server's `static reviewApprovalFields`, has no `host` and stays on
    `RiskClassifier.classify`. The six `editedPaths`/`referencedPaths` calls go to
    `GenericRiskClassifier`. The four `title` calls stay on `RiskClassifier.title`, because the policy
    port has no title (P9 item, below). `CodexExecBackend` had no call site. `ApprovalCoordinator`,
    `SessionController`, `TranscriptProjection` and `SessionDetailView` keep calling `RiskClassifier`
    (the composition).
  - Verdict golden: a scratch generator ran the pre-move sources (from `HEAD`) and the post-move sources
    over a 1,178-row corpus. The corpus is every string literal in the classifier, lexer, both summary,
    worktree-guard and publish-gate tests run as `Bash`, the shared tools with and without their key
    arguments, and the 13 Obsidian tools by bare and qualified name against 24 inputs each. The output
    covers risk, title, detail, edited and referenced paths. Both runs gave byte-identical output
    (sha256 `465a0497…`), so zero verdicts changed. The 554 generic rows are pinned SDK-side in
    `hydrangea/Tests/HydrangeaRuntimeTests/Policy/RiskVerdictGolden.swift`
    (`GenericRiskClassifierTests`). The 624 Obsidian rows are pinned app-side in `RiskClassifierTests`,
    against both `RiskClassifier` and the composed `NucleicApprovalPolicyAdapter`, alongside a parity test
    (`adapter.risk == resolved(nil).risk == RiskClassifier.classify`).
  - The moved `ShellLexerTests`, `ShellCommandSummaryTests` and `GitCommandSummaryTests` run on Linux
    under `HydrangeaRuntimeTests`. Two literals were rewritten to drop brand words (a commit subject and a
    temp path); expectations are unchanged.
  - Validation: Linux `swift build --build-tests` passes, and the filter
    `PluginKit|HydrangeaRuntime|Policy|Risk|Shell` passes 193 tests in 38 suites. Purity is 178 hits /
    8 UNCLASSIFIED, with zero hits under `HydrangeaRuntime/Policy` including tests. Convergence is
    549/0, and the protocol-abi corpora are byte-identical. Darwin (root build, `nucleic-local`,
    `RiskClassifierTests`) is **unverified**: all six macOS VM attempts hit the host's VM cap.
  - Left for P9 at the time (closed by the follow-ups below): titles and details needed a host seam,
    Codex app-server's `static reviewApprovalFields` needed the policy, the host needed to fill
    `AdvertisedTool.risk`, and `HeuristicTitle.clip` needed a public SDK home.
- [x] **P7 follow-ups: titles, details and risk through the host** (2026-10-15, uncommitted).
  - **Hook shape: the policy, not `AdvertisedTool`.** `HydrangeaApprovalPolicy` (declared in
    `HydrangeaRuntime/Host/Approvals.swift`) gained `title(toolName:input:) -> String` and
    `detail(toolName:input:) -> String`, both defaulted in a protocol extension (the shared tools' text from
    `GenericRiskClassifier`, else the tool name or the pretty-printed input), so every existing conformer
    and `FakeApprovalPolicy` compile unchanged. They sit beside `risk` because a card's title and detail
    are functions of the call's input (a `Bash` command, a note path), which a per-tool `AdvertisedTool`
    cannot carry; `AdvertisedTool.risk` stays the static default for the tool as a whole. A requirement
    must be in the protocol body to dispatch through `any HydrangeaApprovalPolicy`, which is why
    `Approvals.swift` and not `ToolEndpoint.swift` changed.
  - `NucleicApprovalPolicyAdapter` overrides both with `RiskClassifier.title/detail` (the generic text,
    then the Obsidian text, then the fallback), so the composed policy agrees with the app classifier on
    every call: `composedPolicyMatchesClassifier` now checks title and detail too, and the 624-row
    Obsidian golden checks the adapter's title and detail.
  - **Call sites.** The four title calls (Claude's permission prompt, Grok build, ACP, Codex app-server's
    review fields) go through `NucleicApprovalPolicyAdapter.resolved(host)`. Codex app-server's
    `static reviewApprovalFields` takes `policy:` as a parameter, so the fifth classify call is the host's
    too. `CodexExecBackend` has no approval call site.
  - **`AdvertisedTool.risk` is filled by the host.** `NucleicToolEndpoint.withHostRisks` maps the lease's
    combined tool list through `RiskClassifier.hostToolRisks` (bare or qualified name). The default is the
    table's verdict for a call with no arguments, so Obsidian delete reports `.write` and the policy still
    escalates a `permanent` call. Only the 13 Obsidian tools carry one; platform, product and `approve`
    tools keep `nil` for the policy to decide at call time. `RegisteredToolListGoldenTests` compares names
    and schemas, so it is unaffected.
  - **`HeuristicTitle.clip`** forwards to the new public `WordBoundaryClip.clip(_:max:)` in
    `HydrangeaRuntime/Policy`, which also replaces `GitCommandSummary`'s private copy (one rule, one home).
    The clip lives in `Intelligence.swift`; there is no `HeuristicTitle.swift`.
  - Tests: SDK `ApprovalPolicyTextTests` (defaults, an override through the existential, the clip); app
    `RiskClassifierTests.hostFillsAdvertisedToolRisks`,
    `LeasedClaudeRunTests.leasedObsidianToolsCarryTheHostsDefaultRisk` and
    `codexReviewApprovalGoesThroughThePolicy`.
- [x] **P8 Credentials and the token proxy: the credential half landed 2026-10-15; the token-proxy move
  landed 2026-10-20 (see "P8 remainder" under P12 below).**
  - **Port.** `HydrangeaCredentialPort` gained `secret(_ kind: CredentialKind) async -> String?`, defaulted
    to nil (short-lived reads of static API keys; never a refresh token, never placed in a lease, log or
    fixture). `NucleicCredentialPort` serves `.openAIAPIKey` (`CodexControlAPIKeyStore`) and `.xaiAPIKey`
    (`XAIControlAPIKeyStore`) through new injectable `Sources`, and `freshAccessToken(.grokAuth)` returns the
    Grok subscription's access token (the logic that was in `TranslationCredentials.live`, kill switch
    included). Blank values are nil.
  - **`agentEnvironment` is authoritative for Claude.** A model-aware overload,
    `agentEnvironment(for:placement:model:)` (app-side, not on the SDK protocol, so `Credentials.swift` only
    gained `secret`), absorbs `SessionController.preparedContainerSpec`'s merge: a translated SKU yields
    only `ANTHROPIC_API_KEY = NucleicCredentialPort.translatedAPIKeyPlaceholder` (`"nucleic-translated"`)
    without consulting the broker; any other Claude model yields the broker's access token as
    `CLAUDE_CODE_OAUTH_TOKEN`; other backends yield nothing. `preparedContainerSpec` now builds a port over
    `claudeCredentialBroker` and merges its result. One nuance: a blank access token is no longer merged as
    an empty `CLAUDE_CODE_OAUTH_TOKEN` (the port already dropped blanks on the host path); the broker never
    produces one. The host launch's `applyTranslationEnvironment` spells the placeholder through the same
    constant, so the string has one home.
  - **Relay decision.** `NucleicCredentialPort.requiresModelProxyRelay(backend:isSharedContainer:translated:proxyEnabled:)`
    is the old `proxySocketHostPath` condition as a pure function (the host's answer to the plugin's future
    `WorkspaceRequirements.relayedSockets = ["model-proxy"]`); `SessionController.containerSpec` calls it.
  - **Translation reads through the port.** `TranslationCredentials.Sources.port(_:)` builds the sources from
    a credential port (Grok access token, stored xAI and OpenAI keys; the Codex-CLI tier stays unavailable)
    and `.live` is that over `NucleicCredentialPort.live`, so precedence and de-duplication are unchanged.
    `TranslatingUpstream.make(target:credentialPort:)` is the host-supplied form; Claude's host translation
    proxy uses the threaded host's credentials and falls back to the app's. The container-side proxy (built
    by `ApprovalServerRegistry`) still uses `.live`, which reads the same stores.
  - **The dummy key never reaches an upstream** (`CredentialPortContractTests`): driving
    `TranslatingUpstream` with the placeholder in both `x-api-key` and `Authorization`, no outbound header
    or body contains it, the single `Authorization` is `Bearer <provider key>`, no `x-api-key` or
    `anthropic-*` header survives, and with no provider key the request stops at the proxy (401) with the
    upstream never called. Both providers (OpenAI and xAI) are covered. Test keys are inert literals.
  - **Not done, and why (P9 prerequisites; none is D1-only, all are P6/P9d sequencing).**
    (1) Moving `ClaudeTokenProxy` and `Translation/` into `HydrangeaPluginClaude` is P9d: it needs the
    plugin target, and `ClaudeTokenProxy` still logs through the app's `claudeAuthLog`.
    (2) The per-container proxy lease half of `ApprovalServerRegistry`
    (`acquireTokenProxy`/`releaseTokenProxy`/`tokenProxyIsActive`) moving to a plugin-side
    `ClaudeProxyRegistry`, and the plugin binding the proxy's listener at
    `PreparedWorkspace.relayedSockets`, both wait for the backends to launch through `host.workspaces` (P6,
    blocked on C1 W5/D5; C1's `HydrangeaWorkspaces` guest contract already carries `relayedSockets`).
    (3) The Codex and Grok env merges in `SessionController` (API keys, `CODEX_HOME`/`GROK_HOME`) still come
    from the controller, not `agentEnvironment`. (4) `ClaudeTokenProxy.swift` and the kit needed no change:
    the plan places the proxy in the Claude plugin, not the kit, so this slice has no kit credential piece.
  - Tests: SDK `CredentialSecretDefaultTests`; app `CredentialPortContractTests` (secret, blank and missing
    keys, the Grok bearer, container-env parity with the old merge over every `Preparation`, a translated SKU
    never consulting the broker, no login secret in any env value, the relay decision over every
    backend/shared/translated/enabled combination, and the placeholder-never-upstream proofs).
  - Validation: Linux (scratch container, `--scratch-path hydrangea/.build/a2p8`, `-j 2`) `swift build
    --build-tests` and `swift test --no-parallel --filter 'PluginKit|HydrangeaRuntime|Policy|Risk|Shell'`
    pass (204 tests in 41 suites, which includes a sibling's workspace-VM policy suite). Purity 178 hits /
    8 UNCLASSIFIED with zero under `hydrangea/Plugins` and `HydrangeaRuntime/Policy`; convergence 549 PASS /
    0 DRIFT, with the protocol-abi fixtures (541 files) byte-identical. macOS VM (a local-disk clone of HEAD
    with this slice's 20 files overlaid, because a sibling's in-progress `HydrangeaNode` trace edit broke the
    shared tree; `GIT_CONFIG_COUNT=0`, `-j 2`): root `swift build --build-tests` and
    `NUCLEIC_CHANNEL=dev swift build --product nucleic-local` build; the filtered `swift test`
    (`Risk|Shell|RegisteredToolListGolden|CodexMCPArgs|GrokMCPConfig|LeasedClaudeRun|MCPBackendApproval|TokenProxy|Credential|TranslationProxy|NucleicRuntimeHost|IntelligenceTests|ToolSearchOutput`)
    passes 431 tests in 48 suites, and the targeted run of the touched suites passes 127 tests in 9 suites.
    `RegisteredToolListGoldenTests` (104 entries, SHA prefix `625b4866bb83f2f9`), `CodexMCPArgsTests`,
    `GrokMCPConfigTests` and the verdict goldens were not edited and pass byte-for-byte.
- [x] **P9 prerequisites that need neither D5 nor a plugin target** (2026-10-16, uncommitted). Closes P8's
  "not done" items (1) (the log half) and (3); items (1) (the move itself) and (2) remain.
  - [x] **Every backend's container env comes from the port.** `NucleicCredentialPort.agentEnvironment(for:placement:model:sharedContainer:)`
    now returns, for any backend in a container, `containerCredentialEnvironment(sharedContainer:)`: the
    forwarded ambient keys (`forwardedAmbientKeys`: `XAI_API_KEY`, `GROK_CODE_XAI_API_KEY`, `OPENCODE_API_KEY`,
    `CURSOR_API_KEY`, `HERMES_API_KEY`, `NOUS_API_KEY`, when set and not blank), then Codex's API-key mode
    (`OPENAI_API_KEY` + `CODEX_API_KEY`), then Grok's (`XAI_API_KEY` + `GROK_CODE_XAI_API_KEY`), then, in a shared
    control container, Control's `ANTHROPIC_API_KEY`. Claude adds its P8 login env over that; the broker is
    handed the spec with the shared env merged, because it reads a configured `ANTHROPIC_API_KEY` off the spec
    to decide `.ready(nil)`. New injectable `Sources`: `codexModeAPIKey`, `grokModeAPIKey`,
    `controlAnthropicAPIKey`, `ambientEnvironment` (live defaults read exactly what `containerSpec` read).
    A host placement still yields nothing for Codex/Grok (they inherit the app's environment).
    `SessionController.containerSpec` no longer writes any credential variable, and `preparedContainerSpec`
    asks the port for every backend (passing `project.usesSharedControlContainer`). There are no
    `CODEX_HOME`/`GROK_HOME` variables: those homes are seeded files under `$HOME`, which stays the
    controller's. One nuance: the mode keys are now read twice per turn (once for home seeding, once by the
    port), so a mode flipped between the two reads could disagree for one turn.
  - [x] **Byte-identity pin.** `AgentEnvironmentGoldenTests` transcribes the pre-move `containerSpec`
    credential lines and `preparedContainerSpec` merge and compares the final env (and every env the broker
    stub saw) over 3,456 cases: Claude, Codex and Grok × shared/per-session × four models (Claude, GPT, Grok,
    nil) × three ambient sets (blank, whitespace and never-forwarded keys included) × each mode key on/off ×
    six broker outcomes; the host placement is pinned for the same matrix with three host-key states; and
    five literal goldens pin the result independently of the transcription.
  - [x] **The container proxy reads through the host's port.** `ApprovalServerRegistry.acquireTokenProxy`
    gained a defaulted `credentialPort:`; the physical proxy's dispatching upstream resolves provider keys
    through `TranslationCredentials.Sources.port(credentialPort)` (nil = `.live`, the old behaviour), and
    `ClaudeCodeBackend.startContainerTokenProxy` passes `host?.credentials`. The app host's port reads the same
    stores as `.live`, so no lane changes. The lease half (`acquire`/`release`/`tokenProxyIsActive`) is untouched.
  - [x] **Log seam.** `HydrangeaRuntime/Host/Logging.swift` adds `HydrangeaLogLevel` (debug, info, notice,
    error), `HydrangeaLogSink` (one requirement, `log(_:_:)`, plus level helpers) and
    `HydrangeaDiscardingLogSink`. It sits in the runtime port, not the kit, because it is a host-supplied
    service like the other ports and both the host and plugins already see `HydrangeaRuntime`.
    `ClaudeTokenProxy`'s designated inits take `log: any HydrangeaLogSink` and its six `claudeAuthLog` sites
    (and the static `writeResponse`) log through it; the app's `NucleicLogSink.claudeAuth` (in
    `NucleicRuntimeAdapters.swift`) records each line as `privacy: .public` in the same "claudeauth" category,
    which is what every replaced site did. The app-side `ClaudeTokenProxy` init overloads without `log:`
    (public and the test `limitPolicy:` one) pass it, so no call site changed.
  - [x] **`Claude/Translation` and `ClaudeTokenProxy.swift` name no app type.** `TranslationCredentials.Sources.live`
    and `TranslatingUpstream.make(target:)` moved into an extension in `NucleicCredentialPort.swift`;
    `resolve(provider:sources:)` and `makeDispatching(activeTranslationTargets:credentials:...)` lost their
    `.live` defaults (every caller already passed them). Two doc comments in the proxy dropped the brand word.
  - [x] **Codex plan through the port.** Codex app-server's effort gate reads
    `host.credentials.subscriptionPlan(.codexAuth)` when a host is threaded (the app host's source is the same
    `CodexAuthFile.currentSubscriptionPlanType`), else the login file directly.
  - Tests: SDK `LogSinkTests` (in `HydrangeaPluginKitTests`); app `AgentEnvironmentGoldenTests`;
    `CredentialPortContractTests` gained the container-env contract, the control-key-reaches-the-broker case,
    the proxy logging through an injected sink (the exact former line, no token), and the container proxy's
    translated lane reading the leasing host's port over a real Unix socket (401 with no key, both reads seen).
  - Validation: Linux scratch container (a clean `git archive HEAD` copy with this slice's two SDK files
    overlaid, because siblings' in-progress edits broke the shared tree; `--scratch-path hydrangea/.build/a2p9p`,
    container-local `TMPDIR`, `-j 2`): `swift build --build-tests` passes, and `swift test --no-parallel
    --filter 'PluginKit|HydrangeaRuntime|Policy'` passes 199 tests in 39 suites. (`--disable-index-store`
    avoids a "too many open files" failure on the shared mount but breaks Linux test discovery, so the final
    run kept the index store.) Purity on the shared tree reads 179 / 9: the extra hit is a sibling's
    `isNucleicControlled` in `HydrangeaNode+Lanes.swift`; this slice adds none, and none under
    `hydrangea/Plugins` or `HydrangeaRuntime/Policy`. `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` from the repo
    root type-checks the whole target on Linux (after C1 D5's guards; the mode-key defaults became public
    `Sources.live*` functions because a public init's default argument may not read `SessionController`'s
    internal statics). App tests were not run on Linux. Darwin: **not run (VMs disabled)**;
    CI must pass, from the repo root with `GIT_CONFIG_COUNT=0`: `swift build --build-tests -j 2`,
    `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`, and `swift test --no-parallel -j 2 --filter
    'Credential|Translation|TokenProxy|RegisteredToolListGolden|CodexMCPArgs|GrokMCPConfig|LeasedClaudeRun|MCPBackendApproval|AgentEnvironment'`.
  - Left for P9: the proxy and `Translation/` move (P9d, with the plugin target; the app-side init overloads and
    `.live`/`make(target:)` extensions stay app-side and the plugin's `ClaudeTokenProxy` keeps `log:` required);
    the proxy-lease half to a plugin `ClaudeProxyRegistry` and the `relayedSockets` binding (D5/P6);
    `ClaudeCodeBackend`'s own two `claudeAuthLog` lines (proxy start failures) and `MCPApprovalServer`'s one need a
    logger handed to the plugin at construction (no `HydrangeaRuntimeHost.log` yet); the Claude host launch's
    mediated-token branch still reads `oauthTokenProvider` rather than the port (its API-key gate also consults
    the configuration's env, which the port's host case does not).
- [x] **P9 prerequisites, wave 2: the workspace port answers placement, post-mortem, recovery and spawn
  observation; every exec is attributed to the lease owner** (2026-10-16, uncommitted). Closes the first three
  "Left for P9" items under P6.
  - [x] **Lease attribution (owner decision 2026-10-16; reverses P6's rule).** `NucleicContainerExecProvider.exec`
    no longer reads `NUCLEIC_SESSION_ID`: it keeps the attribution the adapter built from the lease owner for
    every exec (adding the spawn attempt), and keeps `onPhaseReport`. **Gate-binding change:** a container
    session of a project that is not lock-controlled (`installGitInterceptor` off, so the lease's `hookEnv` and
    the exec env carry no session key) is now bound to its kernel-gate subject and attributed in the trace.
    In observe mode its exec events are recorded against the session; under enforcement it is gated for the
    first time. Interceptor-on sessions bind exactly as before (same session, same attempt id). Ripple on the
    app's `SandboxEngine` adapter path (wslc, test fakes): `sandboxArguments` now puts Claude's spawn-attempt
    key back into the env of interceptor-off runs too, because the attribution is no longer nil; no engine
    reads it for gating.
  - [x] **SDK port, additive and defaulted** (`HydrangeaRuntime/Host/WorkspaceExec.swift`):
    `servesContainers` (default `false`: a port that never says so is never handed a container);
    `launch(_:in:as:observing:)` with a `WorkspaceSpawnObservation { attemptID, onPhase }` (default: plain
    `launch`, nothing reported); `probeControlPlane(_:) -> WorkspaceControlPlaneProbe?` (default `nil`); and
    `requestRecovery(_:_:)` with `WorkspaceRecovery` `.controlPlane` / `.network(hostname:)` (default no-op).
    `diagnoseAbnormalExit` was already a requirement. Probe and recovery answer by workspace identity, so they
    work after `release`, like the post-mortem.
  - [x] **`HydrangeaWorkspaceRuntime`.** `WorkspaceExecAdapter.servesContainers` is "a container provider is
    configured"; the observed launch puts `attemptID` on the lease-owner attribution and `onPhase` on the exec's
    `onPhaseReport` (the plain `launch` now forwards to the same private path with no observation); probe and
    recovery forward by `WorkspaceID` to a new `WorkspaceRecoveringProvider` (refines `WorkspaceExecProvider`;
    new file, nothing in `HydrangeaWorkspaces/Lease` changed). `NucleicContainerExecProvider` conforms: probe is
    `ContainerManager.probeControlPlane(name:)`, recovery is `requestControlPlaneRecovery(name:)` /
    `requestNetworkRecovery(name:hostname:)`, so the manager's drain-and-re-probe policy is unchanged.
    `NucleicWorkspaceExec` forwards all four (the observed launch maps `WorkspaceExecError` to the same
    `spawnFailed` wording).
  - [x] **Backends stop asking the manager.** All five resolve the run's workspace port up front and place a run
    in a container only when `workspacePort.servesContainers` (plus the spec, and for Codex/ACP the control
    socket; ACP also `supportsContainerizedRuns`), where they tested `containerManager != nil`. In the app the
    host's port and the backend's manager are the same manager (`NucleicApp`/headless factories), so no run
    changes placement; a hostless backend's private port serves containers exactly when its own manager is
    set. Claude's kill message reads `diagnoseAbnormalExit` (rebuilt into the app's `ContainerKillDiagnosis` with
    the manager's zeroed CPU, so the text is byte-identical; a port with no post-mortem falls back to the
    generic abnormal-exit text), and its out-of-band spawn diagnostics read the port's post-mortem and probe and
    call `requestRecovery(_, .controlPlane)`; Codex app-server's DNS-failure path calls
    `requestRecovery(_, .network(hostname: "chatgpt.com"))`. The backends still store `ContainerManager` only to
    build their hostless private endpoint and workspace port (the platform tools need it), never to call it.
  - [x] **Host-neutral helpers in the plugin kit** (`Plugins/HydrangeaPluginKit/Workspace/RunWorkspaces.swift`):
    `RunWorkspaces.resolved(host:fallback:)` (the host's `workspaces`, else the embedder's fallback, built only
    when there is no host) and `WorkspaceRunActivity` (the decode loops' `publish(_:at:expectsActivity:)` over
    `noteRunActivity`). The app keeps thin aliases: `NucleicWorkspaceExec.resolved(...)` calls the kit with the
    app-shaped fallback, and `BackendRunActivity` is a typealias of `WorkspaceRunActivity`.
  - [x] **Spawn-phase seam.** Claude's `SpawnAttempt` no longer installs into `ContainerSpawnPhaseHooks` and
    puts no spawn-attempt key in its env: it hands the port a `WorkspaceSpawnObservation` at `launch` whose
    callback maps the engine phase with `ContainerSpawnPhaseHooks.spawnPhase(for:)` and transitions the attempt.
    The provider reports the attached generation's `.reserving` to the exec's own observer. The three
    `remove(id:)` calls are gone: every path that removed the observer had already settled the boundary, and
    `SpawnAttempt.transition` ignores a report once the boundary settled, so the drop is behaviour-identical.
    `ContainerSpawnPhaseHooks` itself stays (app env convention for `NucleicExecConventions` and the
    `SandboxEngine` adapter; `ContainerNamingGoldenTests` pins `spawnPhase(for:)`) and leaves the Claude file in
    P9d.
  - Test delta for the attribution change (deliberate): `WorkspaceExecAdapterTests`
    `anExecIsSessionBoundOnlyWhenItsEnvCarriesTheSessionKey` became `everyExecIsAttributedToTheLeaseOwner`
    (spawn key only → `(session, attempt)`; empty session key → `(session, nil)`; no key → `(session, nil)`);
    `thePortsExecEqualsTheAppShapedExec` now expects the lease owner's attribution over all 30 env × user cases
    and equality with the app-shaped exec wherever that one was bound. `BackendLaunchGoldenTests`: the 11
    container cases expect `attribution.sessionID == run.sessionID` in every case (before: `nil` when the
    interceptor env was not merged, i.e. 5 interceptor-off cases plus Codex exec without a coordinator), the
    app-shaped expectation still `nil` there, Claude's exec carrying a spawn attempt and an observer (macOS) and
    no other backend's, and no spawn key in any spec env. New: `aPortThatServesNoContainersKeepsTheRunOnTheHost`
    (5 cases), `theObservedLaunchCarriesTheSpawnObserver`, `capabilityProbeAndPostMortemGoThroughThePort` (the
    kill diagnosis rebuilt from the port equals the manager's), `LeasedClaudeRunTests.theKitResolutionBacksTheAppAlias`.
    SDK: `RunWorkspacesTests` (3, kit), `capabilityObservationAndRecoveryDefaults` (`RuntimeHostPortTests`),
    `WorkspaceRecoveryTests` (3). `ToolRuntimeHarness.RecordingWorkspaces` forwards the four new requirements.
  - Validation (Linux scratch container, a clean `git archive HEAD` copy with this slice's files overlaid,
    because a sibling's in-progress `hydrangea/Package.swift` names a missing test directory; `-j 2`):
    - SDK `swift build --build-tests` passes, and `swift test --no-parallel --filter
      'PluginKit|HydrangeaRuntime|WorkspaceRuntime'` passes 168 tests in 27 suites (P6's 161 plus 7).
    - `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` type-checks; no new warning in the touched files.
      Linux compiles neither the `#if os(macOS)` launch blocks nor `NucleicCoreTests`, so those were reviewed by eye.
    - On the copy: purity 178 / 8 UNCLASSIFIED with no hit in this slice's SDK files (the shared tree reads
      183 / 13 from a sibling's `HydrangeadCore`); convergence 549 PASS / 0 DRIFT; protocol-abi corpora
      byte-identical (541 files). `RegisteredToolListGoldenTests` (104 / `625b4866bb83f2f9`), `CodexMCPArgsTests`,
      `GrokMCPConfigTests`, `AgentEnvironmentGoldenTests` and `RiskVerdictGolden` were not edited.
    - Darwin: **not run (VMs disabled)**. CI must pass, from the repo root with `GIT_CONFIG_COUNT=0`:
      `swift build --build-tests -j 2`, `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`, and
      `swift test --no-parallel -j 2 --filter
      'BackendLaunchGolden|WorkspaceExecAdapter|LeasedClaudeRun|RegisteredToolListGolden|CodexMCPArgs|GrokMCPConfig|AgentEnvironmentGolden|RiskClassifier|MCPBackendApproval|ClaudeMCPLaunch|NucleicBackendHostThreading|NucleicRuntimeHostContract|ContainerNamingGolden|Container|FakeACPContract|CodexAppServerBackend'`.
  - **What P9a (Codex plugin) can move now.** Probed by compiling candidate files as a standalone target over
    `HydrangeaPluginKit`/`HydrangeaRuntime`/`HydrangeaProtocol` and running the purity gate with them under
    `hydrangea/Plugins/`:
    - **Move now (compile standalone, zero purity hits):** `Sources/NucleicCore/Codex/CodexAppServerDecoder.swift`,
      `Sources/NucleicCore/Codex/CodexExecDecoder.swift`, `Sources/NucleicCore/Codex/CodexDecisionMapping.swift`
      → `hydrangea/Plugins/HydrangeaPluginCodex/`, with their tests `Tests/NucleicCoreTests/CodexAppServerDecoderTests.swift`,
      `CodexExecDecoderTests.swift`, `CodexDecisionMappingTests.swift` → `hydrangea/Tests/HydrangeaPluginCodexTests/`
      (they name no other app type). The three types are already `public`; every member the app-side callers
      use must become `public` too (the two Codex backends, which stay app-side for now, and
      `ConversationCompaction.swift`/`DelegatedIntelligence.swift`, which build a `CodexExecDecoder`), through the temporary
      `@_exported import HydrangeaPluginCodex` in `ProtocolExports.swift`. Manifest: a `HydrangeaPluginCodex`
      target (deps `HydrangeaPluginKit`, `HydrangeaRuntime`, `HydrangeaProtocol`), its library product and test
      target in `hydrangea/Package.swift`, and the root `Package.swift` dep line.
    - **Not yet:** `CodexAppServerBackend.swift` (still names `ApprovalCoordinator`, `ConflictCoordinator`,
      `ApprovalServerRegistry`, `MacVMManager`, `ContainerManager`/`ProcessHost`/`NucleicToolEndpoint`/`NucleicWorkspaceExec`
      for the hostless fallbacks, `MCPApprovalServer`, `GitHubCredentialProvisioner`, `ExternalAgentIntegrationSettings`,
      `AgentContextWindowSettings`, `NativeSubagentPolicy`, `EffortLadder`, `ClaudeStepBoundary`/`StepBoundarySetting`,
      `ProjectMisroute*`, `WorktreeMutationGuard`, `NucleicApprovalPolicyAdapter`; 41 purity hits);
      `CodexExecBackend.swift` (the same family plus `BackendDiagnostics`; 20 hits); `CodexToolGate.swift`
      (`CommandInterceptor`, `ConflictCoordinator`, `ProjectMisroute*`, `WorktreeMutationGuard`, `MCPApprovalServer`,
      Nucleic text; 18 hits); `CodexGateOwnership.swift` (`NucleicToolEndpoint.serverName`/`servers(for:port:)`,
      `MCPLaunchSpec`, `NUCLEIC_MCP_TOKEN`; 4 hits); `CodexRuntimeEnvironment.swift` (product guidance text,
      `MCPApprovalServer.obsidian*` names; 26 hits; becomes host-supplied text); `CodexStepBoundary.swift` (app
      `StepResumeError` in `ClaudeStepBoundary.swift`; A4/A5); `CodexAuthFile.swift` (needs `CodexOAuth`, P10,
      and spells `NUCLEIC_DISABLE_LOGIN_SYNC`); `CodexOAuth.swift`/`CodexCredentialBroker.swift` (P10, stay).
    - So the backend move itself still waits on: the hostless-fallback constructors (an embedder-supplied
      factory instead of `ContainerManager`/`ProcessHost`/`ApprovalServerRegistry`/`MacVMManager` at init), A3's
      approval ownership (`ApprovalCoordinator`, `adopt`), the edit-gate/misroute text behind `host.editGate`,
      host-supplied guidance text, and P11 for host runs.
- [~] **P9a Codex plugin target: landed 2026-10-16, uncommitted; the two backends stay app-side.** The plugin is
  `hydrangea/Plugins/HydrangeaPluginCodex` (deps `HydrangeaPluginKit`, `HydrangeaRuntime`, `HydrangeaProtocol`, plus
  swift-crypto off Apple platforms for the step boundary's SHA-256, same condition as the SDK targets), with its
  library product and `HydrangeaPluginCodexTests`; the root `Package.swift` links it into `NucleicCore` and
  `NucleicCoreTests`, and `ProtocolExports.swift` re-exports it (temporary, dropped in P9e).
  - [x] **Moved by `git mv`** (`Sources/NucleicCore/Codex/` → the plugin): `CodexAppServerDecoder.swift`,
    `CodexExecDecoder.swift`, `CodexDecisionMapping.swift` (verbatim plus `import HydrangeaProtocol`;
    `fileChangeItemPaths` became `public`); `CodexStepBoundary.swift` (verbatim, made `public` where the app-side
    backend reads it: the enum, `pollInterval`, `LineReader`, `ResumePlan`, `Tracker`, `resumePlan`,
    `localRolloutPath` and the helpers they call); `CodexGateOwnership.swift`, split: the plugin keeps
    `launchArgs`, `toolTimeoutSeconds`, `hostMCPArgs(serverName:port:tokenEnvVar:)` and
    `mcpServerArgs(servers: [AdvertisedServer], tokenEnvVar:exec:)` (both over the kit's `MCPClientConfig`); the
    app keeps `tokenEnvVar = "NUCLEIC_MCP_TOKEN"`, `nucleicMCPArgs(port:)` and `mcpServerArgs(spec:port:tokenEnvVar:exec:)`
    as thin adapters in `Sources/NucleicCore/Codex/CodexGateOwnership+Nucleic.swift` (over
    `NucleicToolEndpoint.serverName`/`servers(for:port:)`), so `NucleicToolEndpoint`, `CodexMCPArgsTests` and
    `RegisteredToolListGoldenTests` read unchanged. New in the plugin: `CodexPlugin.manifest` (`"codex"`,
    `[.codex, .codexExec]`).
  - [x] **Kit, additive.** `Steps/StepResumeError.swift`: `StepResumeError` and its `LocalizedError` text cut
    verbatim from `ClaudeStepBoundary.swift` (the Codex boundary throws it; Claude keeps throwing the same type
    through the kit re-export). `Plugin/AgentPluginManifest.swift`: `{ name, backends: [BackendID] }`, the data a
    host registers a plugin under while its constructors still live host-side; P9e's SDK registry supersedes it.
  - [x] **Registry (owner decision 2026-10-16: a missing plugin is `notInstalled(backendID)`, no stub type).**
    `Sources/NucleicCore/Runtime/NucleicBackendRegistry.swift`: `install(_ manifest:factory:)` (a second claim
    is a precondition), `availability(_:)` → `.installed(plugin:)` / `.notInstalled(id)`,
    `makeBackend(_:) throws` → `Error.notInstalled(id)` ("<id> is not installed on this host"), and
    `makeBackend(_:fallback:)`, which logs the miss (category `backends`) and builds the fallback.
    `NucleicBackendRegistry.linked(codex:)` installs `CodexPlugin.manifest`. Both factory switches
    (`NucleicApp.swift`, `NucleicHeadless.swift`) now resolve `.codex`/`.codexExec` through it, with the same
    constructors as the factory and as the fallback, so a miss is logged and behaves exactly as before. The
    other ids keep their direct `case`s until P9b–d.
  - [x] **Tests.** `git mv` into `HydrangeaPluginCodexTests` (de-branded, every expected value kept):
    `CodexAppServerDecoderTests`, `CodexExecDecoderTests` (the input MCP server name `nucleic` → `host`; not
    asserted), `CodexDecisionMappingTests`; their two golden captures are copied beside them under
    `Fixtures/` (the target excludes it) so the SDK runs them on its own; the monorepo copies stay for
    `CodexToolGateTests` and `docs/ADAPTERS.md`. Split, pure halves to the plugin: `CodexStepBoundaryTests`
    (record detection, line reader, tracker, resume plan, rollout home; the scripted app-server end-to-end
    tests stay app-side with the backend) and `CodexGateOwnershipTests` (launch args, a de-branded host server,
    and `AdvertisedServer` rendering with `CodexMCPArgsTests`' expected strings; the `nucleic`/`NUCLEIC_MCP_TOKEN`
    spellings stay app-side). `CodexMCPArgsTests` stays in `NucleicCoreTests` byte-for-byte (it builds
    `MCPLaunchSpec`/`MCPBridgedServer`/`MCPContainerServer` and calls `CodexAppServerBackend.concernsNucleicMCP`),
    pinning the app adapter over the plugin core end to end. New `BackendRegistryTests` (4): Codex resolves to
    the plugin, unclaimed ids are `notInstalled`, a removed plugin answers `notInstalled` and the fallback logs
    once, an installed plugin logs nothing. `BackendLaunchGoldenTests` and `RegisteredToolListGoldenTests` are
    unchanged.
  - [x] **Validation (Linux scratch container, the shared tree, `-j 2`).** SDK `swift build --build-tests`
    passes; `swift test --filter 'PluginKit|HydrangeaRuntime|WorkspaceRuntime|Codex'` passes 222 tests in 35
    suites (the predecessor's `PluginKit|HydrangeaRuntime|WorkspaceRuntime` 168 / 27 unchanged; the plugin's own
    40 / 5). `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` type-checks (including `NucleicHeadless` and
    the registry); no new warning in the touched files. Purity: zero hits under `hydrangea/Plugins` (the shared
    tree reads 180 / 8, which is 178 / 8 plus a sibling's two `HydrangeadNodeControl.swift` rows). Convergence
    549 PASS / 0 DRIFT; protocol-abi corpora byte-identical (541 files); no `HydrangeaProtocol` change. Darwin:
    **not run (VMs disabled)**; CI, from the repo root with `GIT_CONFIG_COUNT=0`: `swift build --build-tests -j 2`,
    `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`, and `swift test --no-parallel -j 2 --filter
    'BackendRegistry|CodexMCPArgs|CodexGateOwnership|CodexStepBoundary|CodexAppServerBackend|CodexToolGate|ClaudeStepBoundary|StepHandoff|BackendLaunchGolden|RegisteredToolListGolden|NucleicBackendHostThreading|ConversationCompaction|DelegatedIntelligence'`.
  - **Stayed app-side, and why** (what P9a's backend half still needs; each is a host seam, not a rename):
    `CodexAppServerBackend.swift` / `CodexExecBackend.swift` (approvals via `ApprovalCoordinator`/`adopt`, A3;
    the hostless-fallback constructors over `ContainerManager`/`ProcessHost`/`ApprovalServerRegistry`/`MacVMManager`,
    which need an embedder-supplied fallback factory; `ConflictCoordinator`/`WorktreeMutationGuard`/misroute text
    behind `host.editGate`; `NativeSubagentPolicy`, `EffortLadder`, context-window and integration settings as
    `RunExtensions`/host data; `ClaudeCodeBackend.Configuration.StepBoundarySetting`; P11 for host runs);
    `CodexToolGate.swift` (`CommandInterceptor`, misroute and Nucleic text); `CodexRuntimeEnvironment.swift`
    (product guidance text and Obsidian tool names, to become host-supplied text); `CodexAuthFile.swift`,
    `CodexOAuth.swift`, `CodexCredentialBroker.swift` (P10). `CodexMCPArgsTests` follows the backend.
  - **For P9b/c/d (same pattern):** declare `HydrangeaPlugin<X>` with its first pure file, register its
    manifest in `NucleicBackendRegistry.linked(...)` (add a parameter) and route that backend's `case`s through
    `makeBackend(_:fallback:)`; carry golden captures into the test target's `Fixtures/`; split a test file where
    half of it drives an app-side backend. Grok build's pure files (`GrokStreamDecoder`, `GrokHookConfig`,
    `GrokToolNames`) and ACP's decoder/mapping are the likely first movers; `GrokMCPConfig.serverName = "nucleic"`
    needs the same adapter split as `CodexGateOwnership`. P9d's Claude step boundary already finds
    `StepResumeError` in the kit.
  - **For P9e:** make `AppStore.BackendFactory` (`AppStore.swift` typealias at ~`:672`) throwing or optional so a
    `notInstalled` surfaces the session as unavailable instead of falling back, at its five call sites (~`:5555`
    and ~`:14075` session-controller construction, ~`:20280` and ~`:20389` backend swaps, ~`:31331` the selected
    backend), then drop the factory switches' fallbacks; fold `NucleicBackendRegistry` and `AgentPluginManifest`
    into the SDK `AgentPluginRegistry`/`HydrangeaAgentPlugin` (D1's `HydrangeadPluginRegistry` is the
    `hydrangead` twin); drop the `HydrangeaPluginCodex` re-export.
- [~] **P9b Grok build and P9c ACP plugin targets: landed 2026-10-16, uncommitted; both backends stay
  app-side.** Owner decision (2026-10-16): one ACP plugin serves the five ACP ids, and the `GrokACP*` files are
  renamed `ACP*`. `hydrangea/Plugins/HydrangeaPluginACP` depends on the kit, runtime and protocol.
  `hydrangea/Plugins/HydrangeaPluginGrok` depends on those three and on `HydrangeaPluginACP`. This is the only
  plugin-to-plugin edge, and it exists because `GrokStreamDecoder` hands its `tool_call` events to the ACP
  decoder. Both plugins are under the purity root, so neither names a Nucleic module. Each has a library
  product and a test target in `hydrangea/Package.swift`. The root `Package.swift` links both into
  `NucleicCore` and `NucleicCoreTests`, and `ProtocolExports.swift` re-exports both (temporary, dropped in
  P9e).
  - [x] **Moved by `git mv` to the ACP plugin.** From `Sources/NucleicCore/Grok/`: `GrokACPDecoder.swift` →
    `ACPDecoder.swift` (type `ACPDecoder`; `locationPaths` made `public` for the backend's approval handler).
    `GrokACPDecisionMapping.swift` → `ACPDecisionMapping.swift` (type `ACPDecisionMapping`).
    `GrokToolNames.swift` keeps its name and moves to the ACP plugin, not Grok, because `ACPDecoder.toolName(forKind:rawName:)`
    consults it for any agent's native `toolName`. It is now `public`, so `ToolSearchOutputTests` reads it
    unchanged. `Sources/NucleicCore/ToolSearchOutput.swift` → kit `Tools/ToolSearchOutput.swift`
    (supervisor-approved; pure, already `public`; one comment de-branded). `GrokToolNames` and the moved Grok
    decoder test both name it, and app callers still reach it through the kit re-export.
  - [x] **New in the ACP plugin.** `ACPProtocol` holds `protocolVersion`, `initializeParams(clientName:clientVersion:)`,
    `sessionNewParams`/`sessionLoadParams` and `promptContent(for:systemPrompt:instructionsLabel:)`. It also
    holds `outcome(forStopReason:interrupted:)` and `concernsGatedServer(_:serverNames:)`, each cut verbatim
    from the backend, with brand strings turned into parameters. `ACPPlugin.manifest` is
    `"acp"` with `[.opencode, .openclaw, .hermes, .cursorAgent, .acp]`. The custom `.acp` agent's profile stays
    host-side until `PluginBackendConfiguration` exists.
  - [x] **Moved by `git mv` to the Grok plugin.** `GrokStreamDecoder.swift` (verbatim plus imports;
    `GrokACPDecoder()` → `ACPDecoder()`). `GrokHookConfig.swift`, split: the plugin takes a
    `GrokHookConfig.Naming` (`filePrefix`, `configEnvironmentKey`, `bridgeName`). The script's denial is now
    rendered through the same JSON `literal` as the URL. For `Nucleic`, that is byte-identical to the old
    literal. `GrokMCPConfig.swift`, split: the plugin keeps `generate(inWorktree:sections:markers:)`,
    `cleanup`, `block(sections:markers:)`, `stripping(_:markers:)` and the now-public `GrokWorktreeExclude`.
    New: `GrokCommandLine`, with `arguments(..., reasoningEffort:...)`, `promptText(_:systemPrompt:instructionsLabel:)`,
    `normalizedTool` and `concernsGatedServer(_:serverNames:)`, cut from `GrokBuildBackend`'s statics.
    `GrokPlugin.manifest` is `"grok"` with `[.grok]`.
  - [x] **App adapters** (`Sources/NucleicCore/Grok/`). `GrokHookConfig+Nucleic.swift` supplies the
    `nucleic-` prefix, `NUCLEIC_GROK_HOOK_CONFIG` (which `fake-grok` reads) and `Nucleic`.
    `GrokMCPConfig+Nucleic.swift` keeps `serverName = "nucleic"` (also `NucleicToolEndpoint.serverName`), the
    two marker lines, `generate(inWorktree:serverURL:token:launchSpec:)`, `generate(inWorktree:sections:)`,
    `renderedSections`/`block`/`bridgedServerURL` over `MCPLaunchSpec`, `stripping(_:)` and the `toml*`
    names. As a result, `GrokMCPConfigTests` and `RegisteredToolListGoldenTests` read unchanged.
    `GrokBuildBackend`'s `commandArguments`, `promptText`, `normalizedTool` and `concernsNucleicMCP` forward
    to `GrokCommandLine`; `reasoningEffort` (Orchestra-aware) stays. `Sources/NucleicCore/ACP/ACPBackend.swift`
    (`git mv` from `Grok/GrokACPBackend.swift`, supervisor-approved) builds its handshake from `ACPProtocol`.
    Its `promptContent`, `outcome` and `concernsNucleicMCP` forward there under the `Nucleic environment instructions`
    label and the `nucleic` server name, so `ACPMCPServersTests`, `FakeACPContractTests` and `RunSpecCompatTests`
    are unchanged.
  - [x] **Registry.** `NucleicBackendRegistry.linked(codex:grok:acp:log:)`: every factory is optional, and
    a `nil` factory leaves that plugin uninstalled. Both factory switches resolve `.grok` through
    `linked(grok:)` and the five ACP ids through `linked(acp:)`, each with the same constructor as factory and
    fallback (`ACPAgent.forBackend(id) ?? .opencode`, as before).
  - [x] **Tests.** These moved by `git mv` with every expected value kept. `GrokACPDecoderTests` →
    `HydrangeaPluginACPTests/ACPDecoderTests.swift`, renamed; its two captures are copied under `Fixtures/acp/`
    (excluded), and the monorepo `fixtures/grok/acp/` stays for `docs/GROK_ADAPTER.md`.
    `GrokStreamDecoderTests` → `HydrangeaPluginGrokTests/`; its hook test passes a de-branded `Naming`
    (`host`), and its prefix expectation follows that input. It also pins the env key and the denial line.
    New tests: `ACPPluginDescriptorTests` (7; five ids and not `.grok`, handshake, session params, prompt
    content, stop reasons, gated-server matching, never `allow_always`); `GrokPluginTests` (6; manifest,
    argument order, prompt label, name normalization, prefix-only matching, marker round trip over a user
    file); `BackendRegistryTests` +2 (Grok and the five ACP ids resolve to their plugins; with both plugins
    removed, every id answers `notInstalled` and each fallback logs once). Placement (host-only) is a
    property of the app-side `ACPAgent` profiles, so the plan's "host-only placement" check waits for them.
    `GrokMCPConfigTests`, `BackendLaunchGoldenTests`, `RegisteredToolListGoldenTests`, `ToolSearchOutputTests`,
    `ACPMCPServersTests`, `FakeACPContractTests` and `FakeGrokContractTests` were not edited.
  - [x] **Validation.** This ran in a Linux scratch container (`swift:6.3-noble`, `-j 2`) over a clean HEAD
    copy overlaid with this slice's files only, because a sibling's in-progress `HydrangeaWorkspacesLinux`
    (`accept4`) broke the shared tree. The SDK `swift build --build-tests` passes. `swift test --filter
    'PluginKit|HydrangeaRuntime|WorkspaceRuntime|Codex|Grok|ACP'` passes 265 tests in 43 suites. Of these,
    the two new plugins' own are 31 / 4, and the P9a filter still reads 222 / 35. `NUCLEIC_CHANNEL=dev swift
    build --target NucleicCore` type-checks, with no new warnings in touched files. Purity reads 180 / 8 on the
    shared tree, with zero hits under `hydrangea/Plugins`. Convergence is 549 PASS / 0 DRIFT, the
    protocol-abi corpora are byte-identical (541 files), and `HydrangeaProtocol` did not change. The scratch
    container's image lacked three packages for the SDK test link: `libarchive-dev`, `libssl-dev` and the
    compression `-dev`s. Darwin: **not run (VMs disabled)**. CI must pass these, from the repo root with
    `GIT_CONFIG_COUNT=0`: `swift build --build-tests -j 2`, `NUCLEIC_CHANNEL=dev swift build --product
    nucleic-local -j 2`, and `swift test --no-parallel -j 2 --filter
    'BackendRegistry|GrokMCPConfig|ToolSearchOutput|FakeGrokContract|FakeACPContract|ACPMCPServers|RunSpecCompat|BackendLaunchGolden|RegisteredToolListGolden|NucleicBackendHostThreading|AgentLoginCoordinator|GrokAuthFile|GrokOAuth|BackendRouting'`.
  - **Stayed app-side, and why** (per file):
    - `Grok/GrokBuildBackend.swift` uses approvals through `ApprovalCoordinator`/`adopt` (A3) and the hook
      bridge's `MCPApprovalServer.PreToolUseDecision`. Its hostless-fallback constructors run over
      `ContainerManager`/`ProcessHost`/`ApprovalServerRegistry`/`MacVMManager`. `ConflictCoordinator`
      handles the edit gate. Its `reasoningEffort` reads `OrchestrationMode` (purity stem `orchestra`), and
      the `Denied in Nucleic` texts remain. Host runs wait for P11.
    - `ACP/ACPBackend.swift` has the same family: `ApprovalCoordinator`/`adopt`, `ConflictCoordinator`,
      the hostless constructors and `ACPAgent`.
    - `ACP/ACPAgent.swift` (not edited) holds UserDefaults keys and the `NUCLEIC_ACP_EXECUTABLE`/`_ARGUMENTS`
      spellings. The custom agent waits for `PluginBackendConfiguration`, and the profiles answer
      placement (`supportsContainerizedRuns`).
    - `Grok/GrokAuthFile.swift` spells `NUCLEIC_DISABLE_LOGIN_SYNC` and pairs with the OAuth/broker files (P10).
    - `Grok/GrokOAuth.swift` and `Grok/GrokCredentialBroker.swift` wait for P10.
    - `GrokHookConfig+Nucleic.swift` and `GrokMCPConfig+Nucleic.swift` are the adapters described above.
  - **For P9d (Claude):** use the same pattern. A plugin may now depend on another plugin where they share
    a decoder; the Grok→ACP edge is the precedent. Claude's `ClaudeTokenProxy`/`Translation/` move is
    already app-type-free. Split the hook/approval text and server-name spellings the way
    `GrokHookConfig.Naming` and `GrokMCPConfig.Markers` do. Add a `claude:` parameter to
    `NucleicBackendRegistry.linked`. `ToolSearchOutput` is now in the kit if Claude's decoder needs it.
  - **For P9e:** fold `linked(codex:grok:acp:)` into the SDK `AgentPluginRegistry`. Make
    `AppStore.BackendFactory` throwing or optional (five call sites, above) and drop the per-case fallbacks.
    Drop the `HydrangeaPluginACP`/`HydrangeaPluginGrok` re-exports along with Codex's and the kit's; app files
    naming `ACPDecoder`, `GrokCommandLine`, `GrokHookConfig`, `GrokMCPConfig`, `ToolSearchOutput` and
    `GrokToolNames` will then need explicit imports. Retiring the `GrokMCPConfig+Nucleic` launch-spec helpers
    waits on `MCPLaunchSpec` leaving the tests.
- [~] **P9d Claude plugin target: landed 2026-10-17, committed in 315a2077b; the backend stays app-side.**
  `hydrangea/Plugins/HydrangeaPluginClaude` depends on the kit, runtime and protocol, plus swift-crypto off Apple
  platforms for the step boundary's transcript SHA-256 (the same condition as Codex). It has a library product
  and `HydrangeaPluginClaudeTests`. The root `Package.swift` links it into `NucleicCore` and `NucleicCoreTests`.
  Unlike P9a–c it was never re-exported.
  - [x] **Moved by `git mv`** (`Sources/NucleicCore/Claude/` → the plugin). `ClaudeStreamDecoder.swift` is
    verbatim plus `import HydrangeaProtocol`. `ClaudeDecisionMapping.swift` now returns the SDK's
    `PermissionPromptReply` (`MCPApprovalServer.Reply` was already a typealias of it) and gains
    `wireJSON(_:)`, Claude's encoding of that reply. `ClaudeStepBoundary.swift` is verbatim, made `public`
    where the app reads it, with one data split: `HookAnswer.wireJSON(deferReason:)` takes the `defer`'s
    `permissionDecisionReason` from the host. New `ClaudeCommandLine` holds `userMessageLine(for:)`,
    `nativeLaunchArguments(blocking:)`, `isBackgroundWaitCutoff(_:)` and
    `leasedAllowedTools(_:advertised:serverName:aliases:)`, cut from the backend's statics; the retired
    worker spelling is now alias data. New `ClaudePlugin.manifest` is `"claude"` with `[.claudeCode]`.
  - [x] **App adapters.** `Claude/ClaudeStepBoundary+Nucleic.swift` keeps Nucleic's defer wording
    (`nucleicDeferReason`) and the old `HookAnswer.wireJSON()`, so the control-server route answers the same
    bytes. `ClaudeCodeBackend`'s `userMessageLine`, `nativeLaunchArguments`, `isBackgroundWaitCutoff` and
    `leasedAllowedTools` forward to `ClaudeCommandLine`; `leasedAllowedTools` passes
    `qualifiedLegacyOrchestraWorkerToolName → qualifiedOrchestraWorkerToolName` as the alias. So
    `LeasedClaudeRunTests`, `ProcessHostTests`, `ClaudeMCPLaunchTests`, `BackendLaunchGoldenTests` and
    `RegisteredToolListGoldenTests` read unchanged. The `--mcp-config` document already comes from the lease
    (`ToolServerWire`/`NucleicToolEndpoint`), so no MCP launch rendering was left to move.
  - [x] **Tests.** `git mv` into `HydrangeaPluginClaudeTests`: `ClaudeStreamDecoderTests` (a private
    `#filePath` `Fixtures` reads copies of `Fixtures/claude/01–04`; the monorepo copies stay for the app's
    transcript tests) and `DecisionMappingTests` (a private `wireJSON()` forwards to
    `ClaudeDecisionMapping.wireJSON`). `ClaudeStepBoundaryTests` is split like Codex's. Its pure tests (15)
    are now a plugin file that reads the F4 evidence it needs, copied under `Fixtures/claude-midturn-resume`.
    `RunSpec` and `ResumeSpec` gain `extensions: RunExtensions()`, and the defer test also pins the
    host-supplied reason. The control-server route, the backend switch and resume-refusal tests (5) stay in
    `NucleicCoreTests/ClaudeStepBoundaryTests.swift`; the route test now also pins Nucleic's defer wording.
    New: `ClaudePluginTests` (5). Every moved expected value is unchanged.
  - **Stayed app-side, and why** (per file):
    - `Claude/ClaudeCodeBackend.swift`: approvals through `ApprovalCoordinator`/`adopt` (A3); the hostless
      constructors over `ContainerManager`/`ProcessHost`/`ApprovalServerRegistry`/`MacVMManager`;
      `ConflictCoordinator` and misroute text; product text (`nativeBackgroundToolDenial`, Obsidian and
      knowledge allow-lists over `MCPApprovalServer` names); `Configuration.StepBoundarySetting`
      (`NUCLEIC_STEP_BOUNDARIES`, a defaults key); `ContainerSpawnPhaseHooks`
      (`NUCLEIC_INTERNAL_SPAWN_ATTEMPT_ID`) and `ContainerTurnActivityPublisher`; the token-proxy wiring; host
      runs (P11); the launch region, not this slice's to cut.
    - `Claude/ClaudeTokenProxy.swift` and `Claude/Translation/*`: they are app-type-free, but they spell the
      queue label and `NUCLEIC_TRANSLATION_{OPENAI,XAI}_UPSTREAM`, which must become host data first. Their
      tests also run only on Darwin today, and the Linux `URLSession` streaming leg is unproven (§6). The
      proxy-lease half of `ApprovalServerRegistry` also waits on C1 D5/P6 (P8).
    - `Claude/MCPApprovalServer.swift` and `Claude/ApprovalServerRegistry.swift`: owner decision 1 (P11).
    - `Claude/ClaudeOAuth.swift`, `ClaudeCredentialBroker.swift` and `ClaudeLoginKeychain.swift`: P10.
- [~] **P9e Registry fold, nil-safe factory, re-exports dropped: landed 2026-10-17, committed in 315a2077b.**
  - [x] **SDK registry.** This lives in the kit (`Plugin/AgentPluginRegistry.swift`), not
    `HydrangeaRuntime`, because it builds on the kit's `AgentPluginManifest`. `LinkedAgentPlugin` pairs a
    manifest with its factory. `AgentPluginAvailability` is `.installed(plugin:)` or `.notInstalled(id)`.
    `AgentPluginRegistryError.notInstalled(id)` is a `LocalizedError` whose description is
    "<id> is not installed on this host". `protocol AgentPluginRegistry` requires `claims`, `log` and
    `init(linking:log:)`. Its extension supplies `claims(of:)` (a second claim is a precondition failure),
    `linked(_:log:)` (a `nil` entry is an unlinked plugin), `installed`, `availability`, `makeBackend(_:)
    throws`, and `backend(_:)`, which logs a miss and answers `nil`. `NucleicBackendRegistry` is the app
    conformer. Its `Error` and `Availability` are typealiases of the SDK types. It has
    `linked(claude:codex:grok:acp:log:)` and keeps `install(_:factory:)`. `makeBackend(_:fallback:)` is
    gone. D1's `HydrangeadPluginRegistry` is the other conformer-to-be (not touched here).
  - [x] **`AppStore.BackendFactory` is `(Session) -> (any AgentBackend)?`.** It is optional rather than
    throwing, so every existing test factory (non-optional closures and function values) converts unchanged.
    `nil` means no linked plugin serves `session.backend`, and the five call sites surface it as follows:
    - Session creation discards the worktree and transcript it just made and throws
      `notInstalled`, so the new-chat path shows "New chat failed: <id> is not installed on this host".
    - Reconstruction (`reconstructController` now `throws`): `installPreparedSession` keeps the row, sets
      `lastError` to the text with `lastErrorSessionID`, and installs no controller; a transferred arrival
      does the same.
    - The context switch fails its offer with "The engine switch could not be completed: …".
    - Compaction records "Could not compact this chat: …".
    - Model selection for a new chat leaves the creation-time backend, sends nothing, and sets `lastError`
      "New chat failed to start: …" with the session link.
    Both factory switches are gone: `NucleicApp.swift` and `NucleicHeadless.swift` build the four factories
    (Claude added) and return `NucleicBackendRegistry.linked(claude:codex:grok:acp:).backend(session.backend)`,
    with no fallback. The app links every plugin, so only a host missing one behaves differently.
  - [x] **Re-exports.** `ProtocolExports.swift` no longer re-exports `HydrangeaPluginCodex`/`ACP`/`Grok`
    (Claude was never re-exported); the kit's re-export stays. Explicit imports were added where a file names
    a plugin type. In `Sources/NucleicCore`: `ACP/ACPBackend`, `AppStore+Transfer`, `Claude/ClaudeCodeBackend`,
    `Claude/MCPApprovalServer`, `Codex/CodexAppServerBackend`, `Codex/CodexExecBackend`,
    `Codex/CodexGateOwnership+Nucleic`, `ConversationCompaction`, `DelegatedIntelligence`,
    `Grok/GrokBuildBackend`, `Grok/GrokHookConfig+Nucleic`, `Grok/GrokMCPConfig+Nucleic`,
    `Runtime/NucleicToolEndpoint` and `Runtime/NucleicBackendRegistry`. In `NucleicCoreTests`:
    `BackendRegistryTests`, `ClaudeStepBoundaryTests`, `CodexAppServerBackendTests`,
    `CodexGateOwnershipTests`, `CodexMCPArgsTests`, `CodexStepBoundaryTests`, `GrokMCPConfigTests`,
    `RealCaptureDriftTests`, `RegisteredToolListGoldenTests` (one import line, supervisor ruling; golden
    untouched), `Support`, `ToolSearchOutputTests` and `TranscriptTests`. `NucleicApp` names no plugin type.
  - [x] **Tests.** New `AgentPluginRegistryTests` in the kit (4: each plugin builds its own ids; a missing
    plugin is `notInstalled` with the sentence and logs once; an installed one resolves silently; an empty
    registry). `BackendRegistryTests`: the fallback assertions became the `backend(_:)` path (same log text
    prefix, `nil` instead of a fallback backend), plus `claudeResolvesToThePlugin` and
    `aRemovedClaudePluginAnswersNotInstalled`. The new `UnavailableBackendSessionTests` suite in the same
    file covers both paths. A new chat on an unlinked backend throws `notInstalled` and leaves no summary. A
    restored session keeps its row, surfaces "<id> is not installed on this host" linked to the session, and
    gets no controller.
  - [x] **Validation (Linux scratch container `swift:6.3-noble`, `-j 2`, the shared tree).** The SDK `swift build
    --build-tests` passes. `swift test --filter 'PluginKit|HydrangeaRuntime|WorkspaceRuntime|Codex|Grok|ACP|Claude|Registry'`
    passes 314 tests in 50 suites: the Claude plugin plus the kit registry are 45 / 5, and the P9a–c filter
    reads 269 / 44. `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` type-checks; it covers every edited
    NucleicCore file (`AppStore`, `NucleicHeadless`, the registry, the backends and the adapters), with no new
    warning in them. Purity reads 180 / 8 with zero hits under `hydrangea/Plugins` (with `--include-tests` too).
    Convergence is 549 PASS / 0 DRIFT, the protocol-abi corpora are byte-identical (541 files), and
    `HydrangeaProtocol` did not change. The root package's checkouts must sit on container-local disk:
    the share is case-insensitive, so the GRDB/swift-protobuf/argument-parser clones fail with "File exists".
    Darwin: **not run (VMs disabled)**. CI must pass these, from the repo root with `GIT_CONFIG_COUNT=0`:
    `swift build --build-tests -j 2`; `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`; and
    `swift test --no-parallel -j 2 --filter 'BackendRegistry|UnavailableBackendSession|ClaudeStepBoundary|ClaudeMCPLaunch|LeasedClaudeRun|FakeClaudeContract|ProcessHost|RealCaptureDrift|Transcript|StepBoundaryFlag|CodexStepBoundary|CodexMCPArgs|CodexGateOwnership|CodexAppServerBackend|GrokMCPConfig|ToolSearchOutput|BackendLaunchGolden|RegisteredToolListGolden|NucleicBackendHostThreading|OrchestraRebind|OrchestraRestartRecovery|KnowledgeExposure'`
    (the last three exercise the optional `BackendFactory` through test factories), plus `make dev`.
  - **Not done in P9e, and why.** `GRDBMetadataStore`'s `BackendID(rawValue:) ?? .claudeCode` (~`:2611`)
    was not in this slice's write scope; it needs its own slice to keep an unknown id and surface it through
    the same `notInstalled` path. *Done in P10 (2026-10-18).* `SessionController` needed no change, because it receives its backend from
    the factory.
- [~] **P10 Provider sign-in split, and the unknown-backend fix: landed 2026-10-18, committed in 789e4a663.** The owner
  allowed the pure parts of provider login to move within A2.
  - [x] **Kit protocol** (`HydrangeaPluginKit/Plugin/AgentLoginFlow.swift`, additive). `AgentLoginFlow` has:
    - `credentialKind`;
    - `redirect: AgentLoginRedirect` (loopback host and path, an optional fixed port, an optional
      provider paste page);
    - `credentialFile: any AgentCredentialFileCodec`;
    - `makePKCE() -> AgentLoginPKCE` (verifier, challenge, state, optional OIDC nonce);
    - `authorizationURL(pkce:redirectURI:)`;
    - `exchangeRequest(code:pkce:redirectURI:) throws -> URLRequest`, which throws `stateMismatch` for a
      bad pasted `code#state`, with `decodeExchange(_:now:)`;
    - `refreshRequest(refreshToken:)` with `decodeRefresh(_:now:refreshToken:)`;
    - `refreshRejected(status:)`.

    `AgentCredentialFileCodec` has `homeRelativePath`, `isValidLogin`, `freshness`, `shouldReplace` and
    `refreshToken`. A protocol extension drives one round-trip over a host `AgentLoginTransport`:
    `exchange(code:pkce:redirectURI:transport:now:)` throws `AgentLoginError` (`network`, `httpStatus`,
    `malformedResponse`, `stateMismatch`; the descriptions are the old ones, word for word), and
    `refresh(refreshToken:transport:now:)` answers `AgentLoginRefreshOutcome`
    (`refreshed`/`invalidGrant`/`transientFailure`). `AgentPluginManifest` gains
    `loginFlow: (any AgentLoginFlow)?`, defaulting to nil. Its `==` is now hand-written and compares name,
    backends and the flow's credential kind. The Claude, Codex and Grok manifests vend `ClaudeLoginFlow`,
    `CodexLoginFlow` and `GrokLoginFlow`; ACP has none.
  - [x] **Moved by `git mv`.** `Sources/NucleicCore/Claude/ClaudeOAuth.swift` →
    `HydrangeaPluginClaude/ClaudeOAuth.swift`, `Codex/CodexOAuth.swift` → `HydrangeaPluginCodex/`, and
    `Grok/GrokOAuth.swift` → `HydrangeaPluginGrok/`. Each keeps its public API, so the brokers read
    unchanged:
    - `OAuthError` is a typealias of `AgentLoginError`, and `Transport` of `AgentLoginTransport`.
    - `PKCE` gains `.login` and an init from the kit form.
    - `exchange` and `refresh` go through the flow's request builders and decoders, so the app and a
      headless host share one code path.
    - Claude's refresh logging takes a `HydrangeaLogSink`. The broker passes `NucleicLogSink.claudeAuth`,
      so the "claudeauth" lines are unchanged. `claudeAuthLog` now lives in `ClaudeCredentialBroker.swift`.
    - `CodexOAuth.base64URL`/`base64URLDecode` and `GrokOAuth.base64URL`/`base64URLDecode` are public,
      because app tests build JWTs with them.
    - The vendor constants (client ids, endpoints, scopes, `claude.ai`/`auth.openai.com`/`auth.x.ai`, the
      Codex 1455 port, the Grok `referrer`) stay in the plugins: they are the provider's, and the purity
      gate accepts them. The only Nucleic words left were in comments, which were reworded.
  - [x] **New codecs in the plugins.** Each is over `HydrangeaProtocol`'s `*CredentialFormat`:
    - `ClaudeCredentialFile` adds `accessToken` and `refreshMaterial`, cut from `ClaudeLoginKeychain` and
      `ClaudeCredentialBroker`, which now forward.
    - `CodexCredentialFile` adds `subscriptionPlanType`, cut from `CodexAuthFile`, which forwards.
    - `GrokCredentialFile` adds `accountLabel`, cut from `GrokAuthFile`, which forwards.
  - [x] **Package.** swift-crypto off Apple platforms is added to `HydrangeaPluginGrok` (the PKCE SHA-256)
    and to the Claude and Grok test targets (their OAuth tests hash). Codex had it already.
  - **Stayed app-side, and why.**
    - `ClaudeLoginKeychain`: the Keychain/`SecretStores` item, the Linux `.credentials.json` hub,
      `NUCLEIC_DISABLE_LOGIN_SYNC`, and export into session homes. This is storage, and it is host policy.
    - The three brokers: the FIFO gate, the mesh refresh lease, `open(1)`/`NSWorkspace`, the paste prompt,
      remote capture and the user-facing wording ("Nucleic could not open a local sign-in listener…").
      This is product behaviour.
    - `OAuthLoopback` (`Network.framework`): the listener is the host's.
    - `CodexAuthFile` and `GrokAuthFile`: file I/O, the Grok CLI's `flock`, `SecretFile` modes, `GROK_HOME`
      and the kill switch. They now delegate their pure reads to the plugin codecs.
    - `AgentLoginCoordinator`: the UI and remote-login transport.

    The app's construction sites (`NucleicApp.swift`, `NucleicHeadless.swift`, `AppStore`) needed no
    change, because the broker inits' defaults carry the log sink.
  - [x] **Tests.** `git mv` `ClaudeOAuthTests`, `CodexOAuthTests` and `GrokOAuthTests` into the plugin test
    targets. Every expected value is unchanged; only the accessor targets moved, for example
    `ClaudeLoginKeychain.accessToken(json)` → `ClaudeCredentialFile().accessToken(json)` and
    `CodexAuthFile.lastRefresh` → `CodexCredentialFile().freshness`. `FoundationNetworking` imports were
    added for Linux. Claude's two `OAuthLoopback` cases need the app listener, so they were split into
    `NucleicCoreTests/OAuthLoopbackTests.swift`. New tests:
    - `AgentLoginFlowTests` (kit, 5): the exchange classification, refresh dead-lineage versus transient,
      the loopback URI, and manifest equality.
    - `ClaudeLoginFlowTests` (7), `CodexLoginFlowTests` (5) and `GrokLoginFlowTests` (5): flow parity with
      the OAuth types (URL, request bodies, decoders as JSON-equal) and the codecs over decoded output.

    `AgentLoginCoordinatorTests`, `CodexAuthFileTests` and `GrokAuthFileTests` gain plugin imports only.
  - [x] **Unknown stored backend id** (`Persistence/GRDBMetadataStore.swift`). The choice is (b), not (a).
    `Session.backend` is the closed `BackendID`, so a `Session` cannot carry an id this build does not know
    without naming some other backend. A raw string beside the enum would still hand every consumer a
    fake backend. The `backend` column already stores the raw string, so no column or migration is
    needed.
    - `SessionRow.toSession()` returns nil for an unknown id instead of `.claudeCode`.
    - `loadSession(id:)`, `loadSessions(projectID:)` and `loadAllSessions()` skip the row. Nothing loads
      it, so nothing re-saves it, and the row survives byte for byte.
    - New `loadUnavailableBackendSessions() -> [UnavailableBackendSession]` (id, project, title, raw id).
    - `AppStore.loadSessions` sets `lastError` to "<title>: <raw id> is not installed on this host" for
      the first such row in an active project. The text is the same sentence as `notInstalled`. It calls
      through `(database as? GRDBMetadataStore)`, so `SessionMetadataStore` is untouched.
    - `deleteProject(id:)` also deletes the project's unknown-id rows, because `AppStore.deleteProject`
      deletes sessions one by one from `loadSessions(projectID:)`, which now skips them.
    - Write paths checked: `saveSession` upserts only loaded sessions. The `UPDATE session SET …` owner
      and generation passes touch columns by id and never rewrite `backend`. `writeArrivedSession` only
      inserts an arrived session or updates a tombstoned one. No maintenance pass deletes rows it did
      not load.
    - New `UnknownBackendPersistenceTests` (3): a byte-for-byte row survives a full load/save cycle and is
      reported raw; a project holding only unknown-id rows is deleted with no orphan, while another
      project's row stays; a restore surfaces "newer: future-agent is not installed on this host",
      shows no sidebar row, and leaves the row unchanged.
    - **Not done:** an unknown raw id gets no sidebar row. Every summary carries a `BackendID`, so
      showing one needs the open-ID conversion (§4.2). Until then `lastError` is the surface. P11, or
      whichever slice next touches `SessionMetadataStore`, should lift `loadUnavailableBackendSessions` onto
      the protocol and drop the cast.
  - [x] **Spellings made host data** (no behaviour change):
    - `TranslationTarget.forSKU(_:overrideKeys:environment:)` takes `UpstreamOverrideKeys`.
    - The old `forSKU(_:environment:)` lives in the new app-side
      `Claude/Translation/TranslationHostSpellings.swift` and passes `.nucleic`
      (`NUCLEIC_TRANSLATION_OPENAI_UPSTREAM`/`_XAI_UPSTREAM`), so every caller and the tests read
      unchanged.
    - The token proxy's upload-pump queue label (`xyz.blakeslee.nucleic.claude-token-proxy.upload-pump`) is
      `ClaudeTokenProxy.uploadPumpQueueLabel` in the same file, passed into both `BoundPairUploadPump`
      legs.

    `ClaudeTokenProxy.swift` and `Translation/*` now spell no brand word outside that file (comments
    included).
  - [x] **Validation** ran in a Linux scratch container (`swift:6.3-noble`, `-j 2`):
    - SDK `swift build --build-tests` passes.
    - `swift test --filter 'PluginKit|Codex|Grok|Claude|OAuth|Login|Registry'` passes 241 tests in 32
      suites.
    - `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` type-checks, with no warning in an edited file.
    - `NucleicCoreTests` is Darwin-only in the root manifest. The new and edited test files were
      type-checked with `swiftc -typecheck` against the built modules. They are clean apart from
      `AgentLoginCoordinatorTests`, whose existing `URLRequest`/`#require(state(…))` lines fail only on
      Linux.
    - Purity is 180 / 8, with zero hits under `hydrangea/Plugins` (with `--include-tests` too).
    - Convergence is 549 PASS / 0 DRIFT, and the protocol-abi corpora are byte-identical (541 files).
    - Darwin: **not run (VMs disabled)**. CI must pass these, from the repo root with `GIT_CONFIG_COUNT=0`:
      - `swift build --build-tests -j 2`
      - `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`
      - `swift test --no-parallel -j 2 --filter 'OAuthLoopback|ClaudeCredentialBroker|ClaudeLoginKeychain|CodexAuthFile|GrokAuthFile|AgentLoginCoordinator|CredentialMesh|ProviderCredentialSync|CredentialPortContract|UnknownBackendPersistence|GRDBMetadataStore|UnavailableBackendSession|BackendRegistry|TranslationEngine|TranslationProxyIntegration|BackendLaunchGolden|AgentEnvironmentGolden'`
      - in `hydrangea/`, the plugin filter above
      - `make dev`
      - a manual sign-in smoke for each provider
  - **For P11** (what still spells the host, so Claude's backend and proxy cannot move yet):
    - `ClaudeCodeBackend.Configuration.StepBoundarySetting.envKey = "NUCLEIC_STEP_BOUNDARIES"` (plus its
      defaults key).
    - `ContainerSpawnPhaseHooks.environmentKey = "NUCLEIC_INTERNAL_SPAWN_ATTEMPT_ID"` (`ClaudeCodeBackend.swift:258`).
    - Moving the proxy: `ClaudeTokenProxy.uploadPumpQueueLabel` and `TranslationTarget.UpstreamOverrideKeys`
      become init or configuration parameters of the plugin's proxy, and the app passes
      `TranslationHostSpellings`' values. `forSKU`'s wrapper stays app-side.
    - The proxy's credential reads (`TranslationCredentials`) move behind the credential port (P8).
    - The proxy tests still need a Linux streaming leg. `BoundPairUploadPump`'s corelibs leg compiles,
      but `TranslationProxyIntegrationTests` are Darwin-only.
    - `ClaudeCredentialBroker` could drive `ClaudePlugin.manifest.loginFlow` (the kit driver) instead of
      `ClaudeOAuth`; the same holds for Codex and Grok. That is a no-op today and is left for when D1's
      headless refresh needs it.
- [x] **P11a implementation built (2026-10-18, committed in 92eab9d5e0); validation below.**
  - `git mv Sources/NucleicCore/ProcessHost.swift` →
    `hydrangea/Sources/HydrangeaRuntime/Host/AgentProcessHost.swift`. The SDK owns spawn, cwd/env,
    stdin, stdout/stderr framing, `LineSplitter`, `ActivityClock`, exit observation, bounded shutdown,
    descendant-tree escalation and resource sampling. The app's small `ProcessHost` adapter supplies
    login-shell PATH/environment policy. The existing Windows process mechanics are available under
    `Runtime/Host/WindowsProcessSupport.swift`; the app's `Windows/{WindowsSupport,WindowsSignals,
    ProcessTree}.swift` originals remain because other app process sites use them and their product
    commentary is app-owned. Platforms without child processes fail explicitly on launch.
    The Windows broker's synchronous `ChildProcess(spec:)` stays as an app convenience initializer
    over the public SDK class, preserving environment policy without changing the broker.
  - `withTimeout` lives in Runtime/Host; `AFMRequestQueue.swift` forwards. WorkspacesDarwin can depend
    on Runtime without a cycle, so its W5 framing and timeout copies now forward to the SDK originals.
  - `HydrangeaToolServer.MCPServerCore` owns token/session binding, request/response framing, MCP
    initialize/ping/list/call dispatch and the approval round-trip. `approve` is the only built-in tool.
    The existing D1 `ToolEndpointServer` shares the approval schema/round-trip. The app registers its
    complete product listing and dispatch through `ApprovalServerRegistry.registerHostTools`.
    Product descriptions, schemas and execution bodies remain byte-identical; listener lifecycle,
    transport-pressure logging, bridging, product routes and skip behavior remain app-side. The Claude
    hook consumes the plugin's `HookCall`/`HookAnswer` directly, with app defer wording supplied as data.
  - `BackendHostFactory: HydrangeaRuntimeHost` adds `makeProcessHost() -> AgentProcessHost`.
    Credentials, workspace exec and approval/tool-server supply use the inherited ports, avoiding a
    Runtime → ToolServer cycle. All five backend constructors accept an optional factory; the existing
    public call shapes and app defaults keep working. Explicit `host` wins for runtime ports; a supplied
    factory supplies process launch. No spawn/prewarm/promotion regions changed in this slice.
  - `NucleicToolEndpoint` binds the session to the SDK core without changing its lease construction.
    The tool-endpoint lease corpus, launch goldens and tool-list expected values remain unchanged.
    The tool-list golden has Linux-only import compatibility additions; its 104 entries and SHA prefix
    `625b4866bb83f2f9` remain pinned. Four portable process tests were split into RuntimeTests;
    new tests cover environment removal, cwd/stdin/stderr, timeout, token isolation/revocation and framing.
  - Validation: Linux scratch `swift:6.3-noble`, `-j 2`, SDK scratch `hydrangea/.build/a2p11a`, root
    scratch `.build/a2p11a-root`. The full SDK build passed; all nine new/moved process/MCP tests compiled.
    The filtered test run stalled under shared container-host pressure before reporting results.
    The root build initially lacked sqlite headers (installed), then saw the older Runtime module before
    the final public `ChildProcess` compatibility initializer was added. That stale build was stopped.
    Per the supervisor, final incremental SDK/root verification and the root golden-test type-checks
    are deferred to the integrated wave verifier; no passing test-run count is claimed. Intended SDK
    command: `swift test --package-path hydrangea --scratch-path hydrangea/.build/a2p11a
    --disable-index-store --disable-xctest -j 2
    --filter 'Runtime|ToolServer|ProcessHost|Approval|PluginKit|Claude|Codex|Grok|ACP'`.
    Root: `GIT_CONFIG_COUNT=0 NUCLEIC_CHANNEL=dev swift build --target NucleicCore
    --scratch-path .build/a2p11a-root --disable-index-store -j 2`.
    The root manifest gained only the two ToolServer dependencies (applied by the supervisor);
    SwiftPM's generated Package.resolved originHash is left for supervisor reconciliation.
  - **Finding (wave 20 verifier, Linux):** corelibs-Foundation's `FileHandle.readabilityHandler` never
    delivers the final chunk or EOF (a 300 KB `sh` pipeline stalled at 270,336 bytes with the child
    exited), so the moved `ChildProcess.lineStream` hung `largeLineIsNotTruncatedAndStreamContinues` and
    `environmentPolicyRemovalsCwdAndStdio`. Fixed: under `#if os(Linux)` the stream reads with blocking
    `availableData` on a detached thread into the same `LineSplitter`/`ActivityClock`, flushing the
    partial tail at EOF; the Darwin `readabilityHandler` path is unchanged. Linux RuntimeTests then pass
    126/126 and every AgentProcessHost/ProcessHostPolicy test carries `.timeLimit(.minutes(1))`.
    The scratch container was stopped/removed and both build scratch directories were deleted.
    Purity is unchanged
    at 180 hits / 8 unclassified (the strict command still exits nonzero for the existing eight);
    moved code has zero brand hits. Convergence: 549 PASS / 0 DRIFT; 541 ABI fixture files byte-identical.
  - Darwin (CI only; no VM used): from the root, `GIT_CONFIG_COUNT=0 swift build --build-tests -j 2`,
    `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`, then
    `swift test --no-parallel -j 2 --filter 'ProcessHost|MCPApprovalServer|MCPBackendApproval|MCPBridgedToolApproval|RegisteredToolListGolden|BackendLaunchGolden|ClaudeMCPLaunch|LeasedClaudeRun|ClaudeStepBoundary'`;
    in `hydrangea/`, `swift test -j 2 --filter 'Runtime|ToolServer|ProcessHost|Approval|PluginKit|Claude|Codex|Grok|ACP'`;
    then `make dev`.
- [x] **P11b built (2026-10-19, uncommitted); validation below.**
  - **Moves** (`git mv`, then edited in place; the moved files have zero purity hits):
    - Claude: `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift` → `hydrangea/Plugins/HydrangeaPluginClaude/`.
    - Codex: `Codex/CodexAppServerBackend.swift` and `Codex/CodexExecBackend.swift` → `HydrangeaPluginCodex/`.
    - Grok: `Grok/GrokBuildBackend.swift` → `HydrangeaPluginGrok/`.
    - ACP: `ACP/ACPBackend.swift` and `ACP/ACPAgent.swift` (the four built-in profiles, plus
      `ACPAgent.custom(executable:arguments:)` for the user's agent) → `HydrangeaPluginACP/`.
  - **What a plugin backend is built from.** Each backend has one designated initializer,
    `init(configuration:backendHost:hostData:)`. The `backendHost:` label is required, so it never
    collides with the app's legacy initializers. The pieces, all in the plugin kit unless noted:
    - `AgentBackendHost` (`Backend/AgentBackendHost.swift`). It carries:
      - the runtime host's ports when one is threaded (approval policy, credentials, workspace exec,
        tool endpoint, edit gate);
      - otherwise the embedder's own ports, each built at most once, on first use;
      - the host-run launcher (`AgentHostRunLauncher`; `AgentProcessHost` and the app's `ProcessHost`
        conform);
      - the backend's own approval broker;
      - A3's adoption seam (`AgentLeaseAdoption`);
      - a log sink and the host's product policy.

      `init(factory:approvals:adoption:log:policy:)` builds it from a `BackendHostFactory`, whose
      process host launches host runs. `leaseRun(_:backend:placement:host:callbacks:)` lets the host
      adopt, then leases with `PlatformToolGrants(run)` and the host's run scope. The file also adds
      `ContainerSpec.relayedControlSocketPath` and `EditClearance.agentRefusal`.
    - `AgentHostPolicy` (`Backend/AgentHostPolicy.swift`) holds the host's guards, wording and run scope
      as data. Its defaults are a host with no product policy. It covers:
      - the lease extensions, and the native roles to block without a lease;
      - the project-scope guard (`AgentScopeProbe`) and the unlockable-write refusal;
      - ask-time edit arbitration (`AgentEditArbitration`) and explicit-decision calls;
      - external-MCP permission, the host-run environment and its cleanup, the debug-stderr key;
      - the abnormal-exit and container-kill wording;
      - the gated server name, the handshake client name, the instructions label and the ended-session
        edit refusal;
      - the step-boundary launch value.
    - `AgentModelProxy` and `AgentEventPort` (`Backend/AgentModelProxy.swift`). The first is the token
      proxy as a port: host and container spawn environments, and shutdown. The second is the ordered,
      synchronous hand-off from leased tools into a run's event stream.
    - `StepBoundarySwitch` (`Steps/StepBoundarySwitch.swift`), the tri-state developer switch. The app
      keeps `NUCLEIC_STEP_BOUNDARIES` and `nucleic.runtime.stepBoundaries` as `StepBoundarySetting` and
      hands its `launchValue` to each backend as `AgentHostPolicy.stepBoundaries`. A configuration's
      `stepBoundarySetting` is `nil` until a caller sets it, and the backend resolves `nil` from its host.
    - Per-plugin host data:
      - `ClaudeHostData`: the resume mapping, context-window arguments, pre-allowed host tools and
        aliases, the permission/host-exec/skippable tool names, the four refusals, the prewarm switch, the
        two private-file prefixes, the model proxy, the step-hook route (`ClaudeStepHookHost`,
        `ClaudeStepHookServer`) and the `system/init` line observer.
      - `CodexHostData` and `CodexSandbox`: the resume mapping, context window, developer instructions,
        the container `PreToolUse` gate, `max` effort, the hostless plan, lock-system membership and
        host-run leasing. `CodexSandbox` is the in-container isolation contract, which the app's
        `CodexRuntimeEnvironment` now forwards to.
      - `GrokHostData`: the resume mapping, effort mapping, hook naming, MCP markers, hook route and
        denial wording.
      - `ACPHostData`: the resume mapping.
  - **App side: adapters only.** `Claude/ClaudeCodeBackend+Nucleic.swift`, `Codex/CodexBackends+Nucleic.swift`,
    `Grok/GrokBuildBackend+Nucleic.swift` and `ACP/ACPBackend+Nucleic.swift` each hold a public typealias, the
    legacy initializers (every existing call shape still compiles), the Nucleic statics the app and its tests
    use, and the `.nucleic` host data.
    - `NucleicBackendServices` and `AgentHostPolicy.nucleic(conflictCoordinator:)`, in
      `Runtime/NucleicBackendRegistry.swift`, turn the app's services into the backend host. The result is
      what each backend used to resolve for itself:
      - without a runtime host, a private `NucleicToolEndpoint` and `NucleicWorkspaceExec` over the
        backend's services;
      - the misroute guard and edit arbitration on the backend's own `ConflictCoordinator`.
    - `NucleicToolEndpoint.Adoption` is the app's adoption seam, and `NucleicClaudeStepHooks` resolves the
      lease's `MCPApprovalServer` for Claude's hook. No backend casts to an app type any more.
    - The token proxy stays app-side as `NucleicClaudeModelProxy` in the Claude adapter, its code moved
      unchanged out of the backend. `Claude/ContainerSpawnSupport.swift` keeps `ContainerTurnActivityPublisher`
      and `ContainerSpawnPhaseHooks`, so `NUCLEIC_INTERNAL_SPAWN_ATTEMPT_ID` stays app-side; the plugin only
      observes spawn phases through the workspace port.
    - Both factory switches (`NucleicApp`, `NucleicHeadless`) pass `hostFactory: runtimeHost`. The factory's
      process host has the same login-shell policy as `ProcessHost()`, so host runs launch as before.
  - **Container token-proxy attribution, per lessee** (closes C3 A6's first-lessee limitation).
    `ApprovalServerRegistry.acquireTokenProxy(…session:…)` keeps a counted lessee set per container
    (`TokenProxyLessees`). The shared listener reports each serve to every current lessee, and release takes
    the session.
  - **Metadata store.** `SessionMetadataStore.loadUnavailableBackendSessions()` is a requirement with a
    defaulted `[]`. `GRDBMetadataStore`'s existing method witnesses it, and `AppStore.loadSessions` drops its
    `as? GRDBMetadataStore` cast.
  - **Deliberate differences**, all behavior-neutral in production:
    - Claude collects its harness environment through the kit's merge, which refuses a second claim as
      before but no longer logs the collision under `mcp.harness`.
    - The never-started `MCPApprovalServer.stop()` fallback at Claude shutdown is gone.
    - A shared container's proxy serves are attributed to every current lessee, not only the first.
    - Read directly, `Configuration().stepBoundaries` is `false` until set; backends resolve an unset value
      from their host, which in the app is the same launch value as before.
    - The app's `PlatformToolEventPort` is now unused; `AgentEventPort` replaced it.
    - The `#if os(macOS)` and `#if canImport(Network)` regions cannot compile on Linux. They were reviewed
      by eye, and a scan confirmed that every type the plugins' macOS-only regions name is defined in an
      SDK or plugin module the plugin can see.
  - **Tests added.**
    - SDK: `AgentBackendHostTests` (13), `ClaudeBackendHostTests` (4), `CodexHostDataTests` (7),
      `GrokHostDataTests` (4) and `ACPHostDataTests` (5). `ClaudeBackendHostTests` includes a backend built
      from a `BackendHostFactory` running a real child process (a shell script replaying
      `01-simple-turn`) through the lease, launch, model proxy and teardown. The four plugin test targets
      gained the `HydrangeaTestSupport` dependency.
    - App: `eachContainerLesseeIsAttributedToItsOwnSession` and (Network-only)
      `theRegistryAttributesASecondLesseeToItsOwnSession` in `BrokerCredentialAttributionTests`.
  - **Goldens and gates.** No golden file or expected value changed: `BackendLaunchGoldenTests`,
    `AgentEnvironmentGoldenTests`, `RegisteredToolListGoldenTests` (104 entries, `625b4866bb83f2f9`),
    `ClaudeMCPLaunchTests`, `LeasedClaudeRunTests`, the tool-endpoint lease golden, the step-boundary suites
    and the fake-CLI and prewarm contract tests are untouched. Purity is unchanged at 180 hits / 8
    unclassified, with zero hits under `hydrangea/Plugins` and in the plugin tests. Convergence is
    549 PASS / 0 DRIFT, and the 541 ABI fixture files are byte-identical.
  - **Validation (Linux, `swift:6.3-noble` scratch containers, container-local copies, `-j 2`).**
    - SDK: `swift build --build-tests` passed, and `swift test --no-parallel --filter
      'PluginKit|Claude|Codex|Grok|ACP|Runtime|ToolServer|Registry'` passed 480 tests in 77 suites.
    - Root: `NUCLEIC_CHANNEL=dev swift build -j 2 --target NucleicCore` passed.
    - App tests: `NucleicCoreTests` is Darwin-only, so its files were type-checked together with
      `swiftc -typecheck` against that Linux build (264 of 266 files; `MacVMTests` imports CoreGraphics
      unguarded, and `AgentLoginCoordinatorTests` fails on Linux for the reasons noted under P10). All
      41 files that name a moved backend, its statics or the registry type-check. The 73 errors that
      remain, in 17 files, are Linux-platform ones: `URLRequest` without FoundationNetworking, Glibc socket
      and `posix_spawn` types, the macOS-only VM and container-engine types, and corelibs' `Data.split`
      and `withLock` inference. None comes from P11b.
  - **Darwin (CI only; no VM used).** From the root:
    - `GIT_CONFIG_COUNT=0 swift build --build-tests -j 2`
    - `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`
    - `swift test --no-parallel -j 2 --filter 'BackendLaunchGolden|AgentEnvironmentGolden|RegisteredToolListGolden|ClaudeMCPLaunch|LeasedClaudeRun|ClaudeStepBoundary|CodexStepBoundary|StepBoundaryFlag|FakeClaudeContract|FakeGrokContract|FakeACPContract|BackendPrewarmContract|PrewarmControllerReuse|BrokerCredentialAttribution|ClaudeTokenProxy|TranslationProxyIntegration|CodexAppServerBackend|CodexRuntimeEnvironment|CodexMCPArgs|GrokMCPConfig|ACPMCPServers|RunSpecCompat|KnowledgeExposure|ObsidianMCP|HostExecCwdRecording|ContainerSpawnDeadline|WorkspaceExecAdapter|NucleicBackendHostThreading|BackendRegistry|BackendRouting|UnknownBackendPersistence|SessionController|OrchestrationMode|LinuxContainerExec|ProcessHost|MCPApprovalServer|MCPBackendApproval|MCPBridgedToolApproval|TranscriptActivityLine'`
    - in `hydrangea/`, `swift test -j 2 --filter 'PluginKit|Claude|Codex|Grok|ACP|Runtime|ToolServer|Registry'`
    - then `make dev`, and a host and a container turn for each provider.
- [x] **P12 and A2 DONE (2026-10-20, uncommitted), pending the Darwin CI leg.**
  - **P8 remainder: the token proxy is the Claude plugin's.**
    - Moves (`git mv`, then edited in place): `Sources/NucleicCore/Claude/ClaudeTokenProxy.swift` →
      `hydrangea/Plugins/HydrangeaPluginClaude/ClaudeTokenProxy.swift`, and every `Claude/Translation/*`
      file except `TranslationHostSpellings.swift` (`AnthropicWire`, `OpenAIResponsesSSEBridge`,
      `OpenAIResponsesTranslator`, `OpenAIResponsesWire`, `TranslatingUpstream`, `TranslationCredentials`,
      `TranslationEffort`, `TranslationErrors`, `TranslationTarget`, `TranslationTokenEstimator`,
      `XAIMessagesShim`) → `HydrangeaPluginClaude/Translation/`. Tests: `ClaudeTokenProxyTests`,
      `ClaudeTokenProxyTransportTests` and `TranslationEngineTests` → `hydrangea/Tests/HydrangeaPluginClaudeTests/`.
    - The model proxy: the app's former `NucleicClaudeModelProxy` is now the plugin's `ClaudeModelProxy`
      actor (`ClaudeModelProxy.swift`, the same code), the backend's `AgentModelProxy`. It is built from a
      `ClaudeModelProxyHost`, which carries every host-spelled piece as data: the mediated OAuth token
      provider, the token-proxy switch, a `TranslationTarget.Resolver` over the host's override keys, the
      credential port the translated host lanes read, the translated placeholder key, the container's
      in-guest base URL, the upload pump's queue label, the auth log sink, the A6 credential-served observer,
      and the container listener as a `ClaudeContainerModelProxyLeasing` port.
    - What stays app-side: `ApprovalServerRegistry`'s proxy half, behind that leasing port. The app's
      `NucleicContainerModelProxyLeases` forwards to `acquireTokenProxy`/`tokenProxyIsActive`/`releaseTokenProxy`,
      so per-lessee attribution is unchanged. `TranslationHostSpellings.swift` keeps the
      `NUCLEIC_TRANSLATION_*` keys, `TranslationTarget.nucleicResolver`, the upload-pump label and the app's
      overloads: `ClaudeTokenProxy(tokenProvider:upstream:)` (auth log and label), `TranslationTarget.forSKU(_:environment:)`,
      and `TranslatingUpstream.make`/`makeDispatching` without `resolveTarget:`. App call sites compile
      unchanged; the overloads formerly in `NucleicRuntimeAdapters.swift` moved there.
      `ClaudeModelProxyHost.nucleic(...)` in `ClaudeCodeBackend+Nucleic.swift` builds the host.
    - Plugin API changes: the proxy's designated init gains a defaulted `uploadPumpQueueLabel:`, and
      `TranslatingUpstream.make(…)`/`makeDispatching(…)` gain a required `resolveTarget:`, so the engine's
      per-request re-resolution reads the host's keys. `makeDispatching`, `ActiveTranslationTargets` and
      `liveProviderUpstream` are public. The kit gains `ContainerSpec.relayedModelProxySocketPath`
      (additive).
    - **The Linux streaming leg.** `LoopbackHTTPFake` (NIO) replaces the Darwin-only BSD-socket servers.
      The live-transport tests now run on both platforms: the 8 MiB burst into a slow consumer, a 3 MiB
      upload pumped to the upstream byte for byte with a streamed response back, 16 concurrent 1 MiB
      uploads, a bodyless request, and (new) a chunked upload past the body cap that must fail without
      hanging. The test target gained `NIOCore`/`NIOPosix`.
    - **Two Linux-only proxy defects found by the leg and fixed; Darwin is unchanged.**
      1. corelibs' `URLSessionTask.suspend()`/`resume()` makes libcurl re-deliver bytes, duplicating SSE
         content: the 8 MiB burst arrived as 14–93 MB in about 2 of 12 runs, and one run crashed. Under
         `FoundationNetworking` the bridge never suspends and buffers up to its 64 MiB hard cap (30/30
         green after the fix).
      2. corelibs runs every `URLSession` in a process on one shared work queue and reads an `httpBodyStream`
         synchronously from libcurl's callback on it. The Linux `InputStream` upload adapter blocked that
         queue while it waited for the client's next chunk. That deadlocked an in-process client (the
         concurrent-upload test hung in about half its runs) and, in production, would head-of-line-block
         all of the process's `URLSession` traffic. On Linux the live upstream now collects a declared body,
         inside the 32 MiB body cap and the input budget the transport already reserved, and sends it as
         `httpBody`. The adapter is deleted; Darwin keeps the bound-stream-pair pump.

      Both defects are recorded as `CorelibsURLSessionProxyGotcha` in the graph.
    - `TranslationProxyIntegrationTests` and `CredentialPortContractTests` stay app-side (they need the
      app's port, registry and placeholder). The registry's shared-listener test moved into the new
      `Tests/NucleicCoreTests/ClaudeTokenProxyRegistryTests.swift`. That file also checks that the app's
      `NUCLEIC_TRANSLATION_*` keys are honored (the plugin suite uses test keys) and keeps the
      `ClaudeTokenProxyTests.ScriptedReader`/`CollectingWriter` doubles that `BrokerCredentialAttributionTests`
      uses. The attribution tests' expectations are unchanged; four app test files gained an import line.
  - **`PlatformToolEventPort` removed** from `Runtime/NucleicPlatformTools.swift`. It had zero callers across
    `Sources/`, `Tests/`, `hydrangea/` and `ios/`; the kit's `AgentEventPort` replaced it in P11b.
  - **Comments.** Comments in the moved backends (Claude, Codex app-server and exec, Grok's decoder, ACP's
    backend, decoder and tool names) say "the host" or name the host's tool where they said "Nucleic". No
    code changed. The prewarm regions were not touched.
  - **Doc paths.** `docs/ADAPTERS.md` now gives the plugin paths for `CodexGateOwnership`, the Codex
    backends, `ACPBackend` and `ACPAgent`. `docs/BACKEND_PROTOCOL.md` names only bare file names, so it
    needed nothing. D1 slice 4b (the daemon runs the plugin backends) is committed (`1e31334f2`).
  - **Goldens and gates.** `BackendLaunchGoldenTests`, `AgentEnvironmentGoldenTests` (one import line,
    no value), `RegisteredToolListGoldenTests` and every other golden are untouched. Purity is unchanged at
    180 hits / 8 unclassified, with zero hits under `hydrangea/Plugins` with or without `--include-tests`.
    Convergence is 549 PASS / 0 DRIFT, and the 541 ABI fixture files are byte-identical.
  - **Validation (Linux, `swift:6.3-noble` scratch container, a container-local copy of the whole tree
    with every wave-22 sibling's edits, `-j 2`).**
    - SDK: `swift build --build-tests` passed. `swift test --no-parallel --filter
      'PluginKit|Claude|Codex|Grok|ACP|Runtime|ToolServer|Registry|Translation|Proxy'` passed 527 tests in
      83 suites. `ClaudeTokenProxyTransportTests` (11 tests) then passed 20 consecutive runs, with no
      failures or hangs; an earlier clean-copy run had passed 25.
    - Root: `NUCLEIC_CHANNEL=dev swift build --target NucleicCore` passed, as did `--target HydrangeaTestSupport`.
    - App tests: `NucleicCoreTests` (264 files; `MacVMTests` and `AgentLoginCoordinatorTests` excluded as
      before) type-checks against that build. It shows exactly P11b's Linux baseline, 73 errors in 17
      files: `URLRequest`/`URLSession` without FoundationNetworking, Glibc socket and spawn types,
      macOS-only engine members, `Data.split` and `withLock` inference. None names the proxy, the
      translation engine, the model proxy or the registry, and every file this slice touched type-checks.
  - **Darwin (CI only; no VM used).** This is what remains before A2 is closed. From the root:
    - `GIT_CONFIG_COUNT=0 swift build --build-tests -j 2`
    - `NUCLEIC_CHANNEL=dev swift build --product nucleic-local -j 2`
    - `swift test --no-parallel -j 2 --filter 'BackendLaunchGolden|AgentEnvironmentGolden|RegisteredToolListGolden|ClaudeMCPLaunch|LeasedClaudeRun|ClaudeStepBoundary|CodexStepBoundary|StepBoundaryFlag|FakeClaudeContract|FakeGrokContract|FakeACPContract|BackendPrewarmContract|PrewarmControllerReuse|BrokerCredentialAttribution|ClaudeTokenProxyRegistry|TranslationProxyIntegration|CredentialPortContract|CodexAppServerBackend|CodexRuntimeEnvironment|CodexMCPArgs|GrokMCPConfig|ACPMCPServers|RunSpecCompat|KnowledgeExposure|ObsidianMCP|HostExecCwdRecording|ContainerSpawnDeadline|WorkspaceExecAdapter|NucleicBackendHostThreading|BackendRegistry|BackendRouting|UnknownBackendPersistence|SessionController|OrchestrationMode|LinuxContainerExec|ProcessHost|MCPApprovalServer|MCPBackendApproval|MCPBridgedToolApproval|TranscriptActivityLine'`
    - in `hydrangea/`, `swift test --no-parallel -j 2 --filter 'PluginKit|Claude|Codex|Grok|ACP|Runtime|ToolServer|Registry|Translation|Proxy'`.
      On Darwin this runs the live-transport suite through CFNetwork: the bound-pair pump, the
      watermark suspension and the `#if os(macOS)`/`canImport(Network)` regions that were only read on
      Linux.
    - then `make dev`, and a host and a container turn for each provider, including a translated GPT SKU
      in a container.
  - Open beyond A2, none of which gates it: the open `BackendID` (§4.2). The translation lane's
    missing-credential message still points at the app's settings ("Settings ▸ Control"), which is
    product wording in plugin data rather than a purity stem; it could move to host data.

## 6. Risks and owner decisions

### Risks

- **A4 conflicts.** A4 edits the Claude permission/`PreToolUse` path and the Codex app-server
  event loop while A2 carves the same files. Mitigation: P5's Claude and Codex app-server commits,
  and every P9 move, wait for A4's adapter commits. P3 and P4 touch only the tool-runtime regions,
  which A4 does not. A `git mv` slice must not run while an A4 edit to that file is unmerged.
- **The tool surface regresses silently.** Moving roughly 30 tool registrations host-side can drop
  a tool for one grant combination or one backend. Examples: headless Grok has no `macVMManager`
  today, and a worker gets `nucleic_ask_supervisor` but not `nucleic_ask_user`. Two safeguards
  catch this. The P3 golden pins the registered set per grant combination and per `RunExtensions`
  key set before anything moves. SMOKE checks real turns.
- **Event ordering.** Host tools emit through the plugin's `emit` callback. Today's
  `platformToolEventSink` already hops through a `Task`, so ordering is unchanged. A test pins
  that a tool's start note precedes its result.
- **Lifetimes.** `release(lease)` must cancel in-flight handlers (parked `nucleic_worker` spawns)
  exactly as `teardownRun()`'s token unregister does today, or Orchestra slots leak. This is
  covered by `NucleicToolEndpointTests`.
- **Shared-container multiplexing.** One `MCPApprovalServer` per shared control container serves
  every session in it. Leases must keep per-token isolation, and the token proxy's per-container
  leasing must survive its move into the plugin (P8).
- **Linux claims.** `ClaudeTokenProxy` and `Translation/` use `URLSession` streaming, whose
  corelibs leg is unproven. P9d's Linux leg may need `#if canImport(FoundationNetworking)` gaps or
  an `AsyncHTTPClient` transport. That is an owner call if it grows a dependency. *Resolved 2026-10-20
  without a new dependency:* the Linux leg is NIO-faked, and the two corelibs defects it found are fixed
  under `FoundationNetworking` (no watermark suspension, and a collected upload body); see P12.
- **The `mcp__nucleic__*` spelling** is persisted in transcripts and in remembered allow rules
  (`toolNameWithPattern` scopes). It must stay byte-identical. That is why `serverName` is lease
  data and is not renamed.
- **The re-export bridges** (`@_exported import HydrangeaPlugin*`) hide dependency edges during
  P9. P9e removes them. Any app code still naming a plugin's internals surfaces then and must be
  rerouted through the registry.
- **Container images and managed configs** (Codex's root-owned config pointing at
  `/pre-tool-use`, the hook shims) encode endpoint paths. The paths stay host-owned and unchanged,
  so plugins must not hard-code them; they come from the lease.
- **Size.** P3 and P4 are the riskiest slices. They are verbatim moves with delegation shims, so a
  revert is cheap.

### Decisions for the owner

**Resolved by the owner, 2026-10-12.** The numbered options below keep their original wording; this
block records what was chosen.

| # | Decision | Chosen |
|---|---|---|
| 1 | Tool endpoint ownership | The MCP approval server stays app-side behind `NucleicToolEndpoint` for all of A2; its generic core moves into the SDK in D1, after C1. The endpoint **lease** contract is designed so an SDK-owned server can implement it later with no plugin change. Today (A1) a plugin hands `HydrangeaToolEndpointPort.lease` a `ToolEndpointRequest` (session, backend, placement, `PlatformToolGrants`, the typed `RunExtensions` bag) plus `ToolEndpointCallbacks` (permission prompt, pre-tool-use, shell-observed, all closures over SDK DTOs) and gets back a `ToolEndpointLease` of plain values (`token`, `url`, `mcpConfigJSON`, `tools: [AdvertisedTool]`, `hookEnv`); `release` and `skipToolCall` complete the port. Every input and output is a `Sendable` value or an SDK DTO; no plugin-visible type names `MCPApprovalServer`, `ApprovalServerRegistry`, a route path or a socket, and which server a lease lands on (a shared control-container server multiplexed by token, or a server of its own that the lease owns and stops) is decided inside `lease`. An SDK server therefore needs only to register the same three callbacks under a fresh token and fill the same struct. The §2.3 additions (`NativeToolRole`, `serverName`, `servers`, `skipped`, `tokenEnvVar`, `emit`/`cancelRun`, `resolveProcessStall`/`interruptTools`/`stopMonitors`) are additive data and port methods in the same style. One app-side seam to carry over: `NucleicWorkspaceExec.prepare` reaches the lease's concrete server (`NucleicToolEndpoint.server(forToken:)`) to bind a container's relayed control socket; an SDK endpoint pairs with an SDK workspace adapter the same way. **Approvals are the only SDK-provided tool; every other tool is host-registered** and arrives as data in `lease.tools`. |
| 2 | `BackendID` openness | A registry keyed by the closed `BackendID` enum, no wire change. An id with no linked plugin resolves to the `UnavailableBackend` stub, which reports `"<id> is not installed on this host"`. *2026-10-16:* no stub type; a miss is `notInstalled(backendID)` with that text (§4.1). The `GRDBMetadataStore` unknown-id fallback (`BackendID(rawValue:) ?? .claudeCode`, ~`:2611`) is fixed when the registry slice (P9e) reaches it, so a session naming an unlinked backend is kept and surfaced as unavailable instead of silently retargeted. *2026-10-18:* fixed in P10 (§5.4); an unknown raw id has no sidebar row until the open-ID conversion. The open-ID conversion stays deferred (§4.2). |
| 3 | Brand-word purity | `nucleic` is a gated stem for `hydrangea/Plugins` only (not for `hydrangea/Sources`, which legitimately reads `NUCLEIC_CHANNEL`). Landed in P0. |
| 4 | Provider login split (P10) | Moves with D1; optional for A2. "A2 done" does not require P10. Its pure parts may move within A2. *2026-10-18:* landed as P10 (§5.4). |
| 6 | `ContainerSpec` renames | `claudeHome*` → `agentHome*` in P6 (typealias accessors in the app). |
| 7 | ACP target identity | One `HydrangeaPluginACP` serves its five `BackendID`s; the `GrokACP*` files are renamed `ACP*`. |

Decision 5 (long-term home of the platform tools) was not part of this round and stays at its
recommendation: `NucleicPlatformTools` is app-side in A2.

1. **Tool endpoint ownership in A2.** *Recommended:* the MCP server stays app-side as the engine
   of `NucleicToolEndpoint` for all of A2. Its generic core moves to an SDK
   `HydrangeaToolEndpointServer` only in P11, as D1 prep. *Alternative:* do the SDK server
   extraction inside A2 before the moves. That makes A2 about 1.5× larger, but `hydrangead` gets a
   tool endpoint at the same time.
2. **`BackendID` openness.** *Recommended:* a registry keyed by the closed enum in A2 (no wire
   change), with the `UnavailableBackend` stub and the GRDB fallback fix. *Deferred:* convert
   `BackendID` to an open `RawRepresentable` struct behind an `openBackendIDs` capability. For
   older peers, the owner chooses between omitting such sessions and downgrading them to `.acp`.
3. **Brand-word purity for plugins.** *Recommended:* add `nucleic` as a plugins-only stem, so
   every brand string (server name, env names, paths, user-facing messages) must come from the
   host. *Alternative:* the §10.9 stems only, with the brand allowed in plugins. Code-wise this is
   cheaper, but `hydrangead` users would see "Nucleic" strings.
4. **Provider login split (P10).** *Recommended:* the protocol halves (OAuth/PKCE, refresh,
   auth-file codecs) move into the plugins, because a headless host must refresh tokens itself.
   UI, browser, storage and the remote-login transport stay host-side. Should P10 be part of
   "A2 done", or scheduled with D1?
5. **Platform tools' long-term home.** *Recommended:* `NucleicPlatformTools` is app-side in A2,
   and moves to an SDK `HydrangeaPlatformTools` after C1 moves the container/VM engines. Until
   then, `hydrangead` advertises only the tools its host registers. Please confirm that a reduced
   tool set on `hydrangead` is acceptable for D1's first cut.
6. **`ContainerSpec` field renames** (`claudeHome*` → `agentHome*`, socket paths host-internal).
   *Recommended:* do them in P6, while there is one consumer, with app typealias accessors.
7. **ACP target identity.** *Recommended:* one `HydrangeaPluginACP` that serves five
   `BackendID`s, with the `GrokACP*` files renamed to `ACP*` and Grok build depending on its
   decoder. *Alternative:* fold ACP into the Grok plugin, which keeps today's directory layout.
