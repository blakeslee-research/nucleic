# HydrangeaRuntime port (platform plan A1)

Status: LANDED, 2026-10-09. Checklist steps 1–6 are in (step 6's outcomes are in
[§7.4](#74-step-6-the-nucleic-adapters-and-the-composed-host)); step 7 is the plan tracker. The
owner has answered §6, and decision 1 went against the
recommendation, so §3's step sink is superseded (see
[§7](#7-implementation-record-2026-10-09)). Item A1 of
[HYDRANGEA_PLATFORM_PLAN.md](HYDRANGEA_PLATFORM_PLAN.md#track-a-agent-runtime-in-the-sdk-needs-f2-staffed-first-alongside-b).
It is the foundation for A2 (backends become plugins), A3 (approvals and session control in the
SDK), A4 (step boundaries) and A5 (`resume(at:)`).

Inputs: [SDK_DESIGN §11](HYDRANGEA_SDK_DESIGN.md#11-platform) and the 2026-10-08 owner decision
(the SDK gets an agent-runtime port, the backends become plugins, `hydrangead` runs agents with no
Nucleic process); the [§10.9 purity gate](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate); and
the F4 spikes [F4_CLAUDE_RESUME](../../docs/spikes/F4_CLAUDE_RESUME.md) and
[F4_CODEX_RESUME](../../docs/spikes/F4_CODEX_RESUME.md).

## 0. What the survey found

The facts below shape the design. Paths are as of `cd8a449c3` (the Phase 8 structural cutover).

1. **`AgentEvent` is already in the SDK.** The vocabulary is
   `hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift`. `ToolCall`, `ToolResult`,
   `SessionStarted` and `RunFinished` are there, and so are `ApprovalRequest`, `ApprovalResolved`,
   `Decision`, `AlwaysScope` and `Risk` (`Approval.swift`). `SessionID`, `ApprovalID`, `BackendID`,
   `WorktreePath` and `AgentInput` are in `CoreIdentifiers.swift`. All of them travel on the sync
   wire (`TranscriptSyncMessages`, `WireMessages.recentEvents`). A1 does not move them. They stay in
   `HydrangeaProtocol`, the leaf, and `HydrangeaRuntime` depends on it.
2. **The wire decoders are strict.** `AgentEvent.Kind.init(from:)` throws `Unknown event kind` for
   any tag it does not know, and `RunFinished.InterruptionReason` is a strict `String` enum. A new
   event kind or a new interruption reason is therefore an ABI change: an older peer fails to
   decode the whole transcript batch. This decides where A4's step marks go (§4).
3. **The single type universe exists now.** The structural cutover means the app path-depends on
   `hydrangea/` and `NucleicCore` re-exports `HydrangeaProtocol` (`ProtocolExports.swift`). The
   plan's "the runtime port waits for Phase 8" constraint was about two duplicate type universes,
   and that part is done. The wire/store flip still waiting on the fleet gate does not block A1.
4. **`SessionController` uses only the protocol surface.** It calls `start`, `resume`, `send`,
   `respond`, `interrupt`, `skipToolCall`, `resolveProcessStall`, `stopArmedMonitors` and
   `shutdown`, and never casts to a concrete backend. Backends are built by one
   `AppStore.BackendFactory = @Sendable (Session) -> any AgentBackend`. The factory is supplied in
   `Sources/NucleicApp/NucleicApp.swift:153` and `Sources/NucleicCore/NucleicHeadless.swift:140`.
   The protocol boundary is already clean. All the coupling is inside the backends and inside
   `RunSpec`.
5. **`RunSpec`/`ResumeSpec` carry Nucleic product closures.** These are the eight
   `orchestra*`/`blockingWorkerSpawner` handlers, `orchestraActive`, `meshMessaging`, `knowledge`,
   `obsidian`, `obsidianEvents`, `pullRequestReview`, `monitorEventSink` and `mcp`. They are typed
   as app types (`KnowledgeToolHandlers`, `ObsidianToolHandlers`, `PullRequestReviewHandlers`,
   `MCPLaunchSpec`) or as `@MainActor` closures over Orchestra DTOs, and several names hit
   purity stems (`orchestra`, `obsidian`). So `RunSpec` cannot move verbatim.
6. **The Nucleic tool runtime lives inside `ClaudeCodeBackend`.** `CodexAppServerBackend`,
   `CodexExecBackend`, `GrokBuildBackend` and `ACPBackend` each build a nested `ClaudeCodeBackend`
   (`platformToolRuntime`). They use it to serve `host_exec`, the VM tools, `linux_container`,
   `nucleic_monitor` and the product MCP tools, and they forward `resolveProcessStall` to it. This
   is A2's hardest seam: a "Codex plugin" cannot ship without either the Claude plugin or an
   extracted tool runtime. The port puts the tool runtime on the host side (§3.4).
7. **Host services the backends reach into directly.** Counts are references per file.

   | Service | Claude | Codex app-server | Codex exec | Grok build | ACP |
   |---|---|---|---|---|---|
   | `MCPApprovalServer` / `ApprovalServerRegistry` | 108 | 17 | 17 | 12 | 15 |
   | `ApprovalCoordinator` (`waitForDecision`, `cachedDecision`, `resolve`, `cancelOutstanding`) | 3 types, ~18 calls | 4 | 5 | 3 | 6 |
   | `ProcessHost.launch` / `ProcessHandle` | 21 | 5 | 5 | 5 | 5 |
   | `ContainerManager` (`ensureRunning`, `exec`, `finished`, `registerContainerAttachedRun`, `diagnoseContainerKill`, `requestNetworkRecovery`) + `ContainerControlPlane.bringUp` | 19 | 4 | 4 | 3 | 4 |
   | `CommandInterceptor` (`hookEnv`, shell argv) | 11 | 1 | 1 | 1 | 1 |
   | `ConflictCoordinator` (`arbitrate`, `arbitrateShellWrites`, `checkProjectScope`, `observe*`) | 8 | 2 (+7 calls) | 2 | 2 | 2 (+7 calls) |
   | `RiskClassifier` / `NucleicApprovalPolicy` / publish gates | 15 | 11 | 6 | 6 | 11 |
   | `MacVMManager` | 15 | via nested runtime | same | same | same |
   | `ProcessStallMonitor` | 6 | via nested runtime | same | same | same |
   | Credentials (`oauthTokenProvider`, `ClaudeTokenProxy`, `CodexAuthFile`) | broker closure + proxy | `CodexAuthFile` read | — | — | — |

   No backend touches `AppStore` or `SessionController` in code (only in comments).
   `ConflictCoordinator`, the lock-arbitration edit gate, is a sixth concern the A1 brief did not
   list. The port has to carry it (§3.6).
8. **Credentials already have an SDK vocabulary.** `CredentialKind` (`claudeOAuth`, `codexAuth`,
   `grokAuth`, `anthropicAPIKey`, …) is in `HydrangeaProtocol/Sync/RunnerMessages.swift`, and
   `HydrangeaCredentialDelegate` (`HydrangeaNode`) lands sealed credential material from the mesh.
   Today the backends see credentials only through env merged into `ContainerSpec` by
   `SessionController` (`claudeCredentialBroker.prepare(container:)`), the Claude host-run
   `oauthTokenProvider`, the per-request `ClaudeTokenProxy` token provider and
   `CodexAuthFile.currentSubscriptionPlanType()`. Login flows (`*CredentialBroker` OAuth,
   `AgentLoginCoordinator`) are UI-driven and stay app-side. A headless host gets its material
   from the mesh.
9. **The transports are portable.** `ControlSocketServer` (the transport under `MCPApprovalServer`
   and `ClaudeTokenProxy`) is NIO, and `ProcessHost` uses Foundation `Process` with
   `Darwin`/`Glibc`/`Musl` legs. None of it needs Apple frameworks.

## 1. Target layout

```
HydrangeaProtocol            (leaf, unchanged) AgentEvent, Approval DTOs, identifiers, CredentialKind
    ▲
HydrangeaRuntime             NEW. Foundation + HydrangeaProtocol only. No NIO, no Network, no
    ▲                        Apple frameworks, no conditional platform code in A1.
    │                          Backend/      AgentBackend, BackendCapabilities, SandboxMode,
    │                                        ApprovalPolicy, BackendError
    │                          Specs/        RunSpec, ResumeSpec, RunExtensions (typed bag)
    │                          Process/      ProcessSpec, StdinMode, ProcessHandle, ProcessStallConfig
    │                          Workspace/    ContainerSpec, WorkspacePlacement, PreparedWorkspace
    │                          Host/         HydrangeaRuntimeHost and its six concern ports + DTOs
    │                          Steps/        (A4) StepBoundarySupport, StepMark, pause types
    │
HydrangeaTestSupport         gains a dependency on HydrangeaRuntime: FakeRuntimeHost, ScriptedAgentBackend
(later) hydrangea/Plugins/*  A2: Claude, Codex, Grok, ACP plugin targets → HydrangeaRuntime
(later) HydrangeaDaemon      D1: links HydrangeaNode + HydrangeaRuntime + plugins
```

Layering rules:

- `HydrangeaRuntime` depends only on `HydrangeaProtocol`. It does **not** depend on
  `HydrangeaNode`, `HydrangeaMesh` or `HydrangeaCore`: a runtime host can be the app, `hydrangead`
  or a test, and the node is wired to it by whoever owns both. `HydrangeaNode` does not depend on
  `HydrangeaRuntime` either. B2/B6 meet at the transfer seam through the checkpoint DTO, which
  lives in `HydrangeaProtocol` (§4.4).
- **Purity.** `HydrangeaRuntime` is under `hydrangea/Sources`, so §10.9 applies in full. A1 adds
  **zero** new hits to `tools/hydrangea-purity` (HEAD: 178 hits, 8 pre-existing UNCLASSIFIED).
  That is why every product closure on `RunSpec` moves into an app-owned extension bag (§2.2), and
  why no Nucleic tool name is spelled in SDK code.
- **Darwin companion: none for A1.** Nothing that moves in A1 uses an Apple framework. Later items
  bring platform code, but none of it is Darwin-only:
  - The process launcher behind §3.3 (today's `ProcessHost`/`ChildProcess`) is POSIX with libc
    legs. If A2/D1 moves it into the SDK, it goes in a `HydrangeaRuntimeProcess` target with
    per-OS `#if` legs, not a Darwin companion.
  - The MCP/control endpoint transport (`ControlSocketServer`) is NIO, so `hydrangead` on Linux can
    serve it. It goes in a `HydrangeaRuntimeEndpoint` target (NIO dependency) when A2/A3 move
    `MCPApprovalServer`.
  - The container/VM engines are Darwin-only, but they are C1's `HydrangeaWorkspacesDarwin`, not
    the runtime's. The runtime sees them only through the workspace-exec port (§3.3).
- **Re-export.** `Sources/NucleicCore/ProtocolExports.swift` gains `@_exported import
  HydrangeaRuntime`, alongside the existing `HydrangeaProtocol` re-export. The roughly 15 files and
  test helpers that name `AgentBackend`, `RunSpec` or `ProcessHandle` then compile unchanged.

## 2. What moves

### 2.1 Type table

"Verbatim" means a byte-for-byte move plus `public` access where it was internal. "DTO-ify" means
the type moves, but must stop naming the listed app types.

| Type | Current file | Disposition | Notes / replacement |
|---|---|---|---|
| `AgentEvent` + all payloads, `ToolCall`, `ToolResult`, `SessionStarted`, `RunFinished`, `NoteEvent`, … | `hydrangea/Sources/HydrangeaProtocol/AgentEvent.swift` | **stays** (already SDK) | Wire type. Not renamed, not extended in A1. |
| `ApprovalRequest`, `ApprovalResolved`, `Decision`, `AlwaysScope`, `Risk`, `ResponderLabel` | `HydrangeaProtocol/Approval.swift` | **stays** (already SDK) | — |
| `SessionID`, `ApprovalID`, `BackendID`, `WorktreePath`, `AgentInput` | `HydrangeaProtocol/CoreIdentifiers.swift` | **stays** (already SDK) | `BackendID` is a closed enum (see risks). |
| `AgentBackend` protocol + default `skipToolCall` / `resolveProcessStall` / `stopArmedMonitors` | `Sources/NucleicCore/Backend.swift:1533–1589` | **verbatim** | A4 adds `pauseAtNextStep()`, A5 adds `resume(at:)`, both with defaults (§4). |
| `BackendCapabilities` | `Backend.swift:10` | **verbatim** | A4 adds `stepBoundaries` with a defaulted init parameter. |
| `SandboxMode` | `Backend.swift:44` | **verbatim** | — |
| `ApprovalPolicy` (+ `FixedRule`) | `Backend.swift:1141` | **verbatim** | — |
| `BackendError` | `Backend.swift:1591` | **verbatim** | — |
| `RunSpec` | `Backend.swift:1213` | **DTO-ify** | Drops `orchestraActive`, the 7 Orchestra handlers, `blockingWorkerSpawner`, `meshMessaging`, `knowledge`, `obsidian`, `obsidianEvents`, `pullRequestReview`, `monitorEventSink` and `mcp` (`MCPLaunchSpec`) into `extensions: RunExtensions` (§2.2). Keeps `sessionID`, `worktree`, `prompt`, `model`, `effort`, `autoApprove`, `approvalPolicy`, `sandbox`, `container`, the six platform grants (`allowHostExec`, `allowMacVMExec`, `allowMacVMComputer`, `allowLinuxVMExec`, `allowLinuxVMComputer`, `allowAgentContainers`), `vmShareRoots`, `appendSystemPrompt`, `extraEnv` and `extraArgs`. `isUnattendedOrchestraRun` becomes an app-side computed property. |
| `ResumeSpec` | `Backend.swift:1399` | **DTO-ify** | Same split as `RunSpec`. Keeps `backendSessionID` and `fork`. |
| `ContainerSpec` (+ `Mount`) | `Backend.swift:55` | **DTO-ify (light)** | Its default params read `ContainerServiceSettings.defaultContainerCPUs/MemoryGiB` (app, `Project.swift:459`). Replace them with `ContainerSpec.defaultCPUs = 4` / `defaultMemoryGiB = 4` in the SDK, plus an app test asserting equality. Otherwise verbatim. C1 later re-homes it to `HydrangeaWorkspaces` behind a typealias. |
| `ProcessSpec`, `StdinMode`, `ProcessHandle` (+ public defaults) | `Sources/NucleicCore/ProcessHost.swift:13–84` | **verbatim** | `ProcessHost`, `ChildProcess`, `ActivityClock`, `LineSplitter` and the internal `terminate*`/`interruptThenKill` extension stay app-side in A1. |
| `ProcessStallConfig` | `Sources/NucleicCore/ProcessStallMonitor.swift:11` | **verbatim** | `ProcessStallMonitor` itself stays app-side behind §3.5. |
| `ApprovalCoordinator.ResolveOutcome` | `Sources/NucleicCore/ApprovalCoordinator.swift:8` | **DTO-ify** → `ApprovalResolveOutcome` | App keeps `typealias ResolveOutcome = ApprovalResolveOutcome`. |
| `MCPApprovalServer.ApprovalCall` / `Reply` | `MCPApprovalServer.swift:12–40` | **DTO-ify** → `PermissionPromptCall` / `PermissionPromptReply` | Plus nested typealiases in the app. `wireJSON()` stays app-side; it is the MCP encoding. |
| `MCPApprovalServer.PreToolUseCall` / `PreToolUseDecision` | `MCPApprovalServer.swift:598–640` | **DTO-ify** → `PreToolUseCall` / `PreToolUseDecision` | A4 adds `.defer` (§4). |
| `ApprovalCoordinator` | `ApprovalCoordinator.swift` | **stays app-side (A3 moves)** | Its `cachedDecision` and `forbidsRememberedAllow` call `RiskClassifier`, `NucleicApprovalPolicy` and the Obsidian/publish-gate tool names. Conforms to the approvals port in A1 (§3.1). |
| `RiskClassifier`, `ShellLexer` | `RiskClassifier.swift`, `ShellLexer.swift` | **stays app-side (A2/A3 split)** | `ShellLexer` is pure and moves verbatim later. `RiskClassifier` spells Obsidian tool names (`RiskClassifier.swift:28–37`), so it splits into a generic shell/tool classifier plus a host-supplied tool-risk table (`HydrangeaApprovalPolicy.risk`). |
| `NucleicApprovalPolicy` | `Backend.swift:1162` | **stays app-side** | Product policy, exposed through `HydrangeaApprovalPolicy` (§3.1). |
| `BackendDiagnostics` | `Backend.swift:1600` | **stays app-side (A2 moves with plugins)** | Message text names "Settings → Sandbox" and takes `ContainerKillDiagnosis` (an engine type, C1). |
| All `Orchestra*` DTOs and typealiases, `AskUserResult`, `PlanReviewResult`, `MonitorEventSink` | `Backend.swift:245–1137` | **stays app-side** | Product vocabulary, carried through `RunExtensions`. `MonitorEventSink` is really "re-invoke the session" and becomes A3's session-control port. `AskUser`/`PlanReview` are provider-neutral and are A3 candidates. |
| `MCPLaunchSpec`, `KnowledgeToolHandlers`, `ObsidianToolHandlers`, `PullRequestReviewHandlers`, `MeshMessagingHandlers` | MCP/, Knowledge/, Obsidian/, PRReview/, `HydrangeaContinuity/MeshMessaging.swift` | **stays** | Carried through `RunExtensions`. `MeshMessagingHandlers` is already SDK (Continuity), but `HydrangeaRuntime` must not depend on Continuity, so it rides the bag too. |
| `MCPApprovalServer`, `ApprovalServerRegistry`, `ControlSocketServer`, `ClaudeTokenProxy`, `CommandInterceptor`, `ContainerControlPlane`, `ContainerManager`/`Engine`, `ContainerizedProcessHandle`, `MacVMManager`, `ConflictCoordinator`, `LoginShellPATH`/`LoginShellEnv`, `*CredentialBroker`, `AgentLoginCoordinator` | various | **stays app-side** | Each becomes an implementation of one port concern (§3). |
| The five backends and their decoders/decision mappings | `Claude/`, `Codex/`, `Grok/` | **stays app-side** | A2 moves them to `hydrangea/Plugins/*`. |

### 2.2 `RunExtensions`: how the product fields leave `RunSpec`

```swift
/// A key into a run's host-defined extensions. The host that builds a `RunSpec` (Nucleic, a
/// daemon) defines its own keys; the runtime and plugins never see their value types.
public protocol RunExtensionKey {
    associatedtype Value: Sendable
    static var defaultValue: Value { get }
}

/// Typed, Sendable, host-owned extension values on a run (environment-values pattern).
public struct RunExtensions: Sendable {
    private var storage: [ObjectIdentifier: any Sendable] = [:]
    public init() {}
    public subscript<K: RunExtensionKey>(key: K.Type) -> K.Value {
        get { (storage[ObjectIdentifier(key)] as? K.Value) ?? K.defaultValue }
        set { storage[ObjectIdentifier(key)] = newValue }
    }
}
```

`RunSpec` and `ResumeSpec` gain `public var extensions: RunExtensions`. The app adds one file,
`Sources/NucleicCore/Runtime/NucleicRunExtensions.swift`, with three parts:

- one key per removed field (`OrchestraWorkerSpawnerKey`, `KnowledgeToolsKey`, `MCPLaunchKey`, …);
- `extension RunSpec { public var orchestraWorkerSpawner: OrchestraWorkerSpawner? {
  extensions[OrchestraWorkerSpawnerKey.self] } … }`, so every read site in the backends compiles
  unchanged;
- a convenience `init` with today's exact labelled parameter list, which builds the bag, so the
  roughly 20 construction sites (`SessionController`, the four `runSpec(resuming:)` helpers, tests)
  compile unchanged.

`isUnattendedOrchestraRun` moves into the same extension. A1 is therefore a **type move with no
call-site churn**. A2 then retires the bag's tool closures in favor of host-side registration
behind the tool endpoint (§3.4), at which point plugins read no product key at all.

## 3. The `HydrangeaRuntimeHost` port

Discipline for every port:

- All protocols are `Sendable`, every effectful requirement is `async`, and no requirement is
  `@MainActor`. Adapters hop to the main actor themselves. Today's product closures are
  `@MainActor` and stay inside the bag.
- Protocols are not `Actor`-constrained, so actors, final classes and structs can all conform.
  `ApprovalCoordinator`, an actor, conforms through an extension whose isolated methods satisfy the
  `async` requirements.
- Callbacks are `@Sendable` closures, never delegate references, so a plugin cannot retain the
  host.
- No requirement throws for policy outcomes. A denied call is a value (`.deny`). `throws` means
  only "the service is unavailable" (spawn failed, endpoint down), which the backend maps to
  `BackendError.spawnFailed`.
- Cancellation keeps today's semantics. A wait on an approval ends only through `resolve` or
  `cancelOutstanding`. Cancelling the waiting task does not resolve the approval, which is what
  the MCP per-call teardown relies on today.

```swift
public protocol HydrangeaRuntimeHost: Sendable {
    /// Per-session approval broker. Today: one fresh `ApprovalCoordinator` per backend instance.
    func approvals(for session: SessionID) -> any HydrangeaApprovalBroker
    var approvalPolicy: any HydrangeaApprovalPolicy { get }
    var credentials: any HydrangeaCredentialPort { get }
    var workspaces: any HydrangeaWorkspaceExecPort { get }
    var toolEndpoint: any HydrangeaToolEndpointPort { get }
    var supervision: any HydrangeaProcessSupervisionPort { get }
    /// Lock arbitration and observation. nil = no lock system (tests, hosts without one).
    var editGate: (any HydrangeaEditGatePort)? { get }
    /// A4: where adapters report step marks (§4). Default no-op sink.
    var steps: any HydrangeaStepSink { get }
}
```

Nucleic implements it as **`NucleicRuntimeHost`** (`Sources/NucleicCore/Runtime/`), a struct built
once next to the backend factory in `NucleicApp.swift` and `NucleicHeadless.swift`. It holds the
very instances the factory already passes to each backend: `ContainerManager`,
`ApprovalServerRegistry`, `MacVMManager`, `ConflictCoordinator`, the three credential brokers and a
`ProcessHost`. `AppStore` owns its lifetime (it already owns the brokers and `containerManager`). In
A2 the factory becomes `plugin.makeBackend(for: session.backend, host: runtimeHost)`.

### 3.1 Approvals

Used today: `waitForDecision` (all five backends), `cachedDecision` (Claude, Codex app-server,
ACP), `resolve` (backend `respond`), `cancelOutstanding` (teardown), `outstandingRequests` (needed
by the A4 checkpoint), `RiskClassifier.classify`, and
`NucleicApprovalPolicy.requiresExplicitUserDecision` / `shouldAutoApprove`.

```swift
public enum ApprovalResolveOutcome: Sendable, Equatable { case resolved, alreadyResolved, unknownID }

public protocol HydrangeaApprovalBroker: Sendable {
    /// A remembered decision that answers this call without surfacing it, or nil.
    func cachedDecision(toolName: String, input: JSONValue) async -> ApprovalResolved?
    /// Suspend until a responder (or `cancelOutstanding`) resolves `request`.
    func waitForDecision(_ request: ApprovalRequest) async -> ApprovalResolved
    func resolve(_ id: ApprovalID, _ decision: Decision, by responder: String) async
        -> ApprovalResolveOutcome
    func cancelOutstanding(reason: String) async
    func outstandingRequests() async -> [ApprovalRequest]
}

/// Pure host policy, synchronous because it is consulted inline while classifying a call.
public protocol HydrangeaApprovalPolicy: Sendable {
    func risk(toolName: String, input: JSONValue) -> Risk
    /// Calls that bypass remembered allows and auto mode (AskUser, plan review, publishing).
    func requiresExplicitUserDecision(toolName: String, input: JSONValue) -> Bool
}

extension HydrangeaApprovalPolicy {
    public func shouldAutoApprove(autoApprove: Bool, toolName: String, input: JSONValue) -> Bool
    // body = today's NucleicApprovalPolicy.shouldAutoApprove over risk(...) and requires...(...)
}
```

How Nucleic implements it: `extension ApprovalCoordinator: HydrangeaApprovalBroker {}`, a
zero-body conformance once `ResolveOutcome` is the typealias. `NucleicApprovalPolicyAdapter` wraps
`RiskClassifier.classify` and `NucleicApprovalPolicy.requiresExplicitUserDecision`. A3 then moves
the coordinator itself into the SDK, with `forbidsRememberedAllow` delegated to the policy port.

### 3.2 Credentials

Used today: Claude's host-run `oauthTokenProvider` (`freshAccessToken`), the `ClaudeTokenProxy`
per-request `TokenProvider`, container env merged by `SessionController`
(`CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY`), Codex's `CODEX_HOME`/`auth.json`, and
`CodexAuthFile.currentSubscriptionPlanType()`.

```swift
public protocol HydrangeaCredentialPort: Sendable {
    /// A short-lived bearer, refreshed by the host; nil = none (API-key mode or signed out).
    /// Safe to call per request (the token proxy does).
    func freshAccessToken(_ kind: CredentialKind) async -> String?
    /// Env to merge into an agent process for `backend` at `placement`: API keys, tokens, and
    /// `*_HOME` paths pointing at host-materialized auth files. Never includes a refresh token.
    func agentEnvironment(for backend: BackendID, placement: WorkspacePlacement) async throws
        -> [String: String]
    /// Provider plan facts the adapter needs (e.g. Codex "pro" gates `max` effort).
    func subscriptionPlan(_ kind: CredentialKind) async -> String?
}
```

How Nucleic implements it: over the three `*CredentialBroker`s already held by `AppStore`
(`AppStore+ProviderCredentialSync.swift` already maps them to `CredentialKind`). On `hydrangead`
the same store backs both this port and the node's `HydrangeaCredentialDelegate`: the mesh lands
material, and the runtime consumes it. This reuses the SDK credential vocabulary rather than
inventing one. Login and OAuth flows are not on the port; a headless host has no browser. The
`SessionController` env merge moves behind `agentEnvironment` in A2. In A1 the adapter exists and
is contract-tested.

### 3.3 Workspace exec

Used today: `ProcessHost.launch(ProcessSpec)` (host runs);
`ContainerControlPlane.bringUp(spec:manager:server:)` → `Ready{containerName, hostShellSocketPath}`;
`ContainerManager.exec(name:workdir:env:argv:uid:gid:)`, `finished(name:)`,
`registerContainerAttachedRun`, `diagnoseContainerKill`, `requestNetworkRecovery`;
`CommandInterceptor.hookEnv` / `hostShellArgv` / `agentShellArgv`.

```swift
public enum WorkspacePlacement: Sendable, Equatable {
    case host
    case container(ContainerSpec)
    // C1 adds .macVM / .linuxVM / .lease(...) — additive.
}

public struct PreparedWorkspace: Sendable, Equatable {
    public let placement: WorkspacePlacement
    public let workdir: String
    /// Logical container name when containerized (today's `Ready.containerName`).
    public let containerName: String?
    /// Env that instruments commands in this workspace (interceptor hook URL/token, shell socket).
    public let instrumentationEnv: [String: String]
    public let hostShellSocketPath: String?
}

public protocol HydrangeaWorkspaceExecPort: Sendable {
    /// Bring the workspace up and bind it to `endpoint` (today: ContainerControlPlane.bringUp).
    func prepare(_ placement: WorkspacePlacement, session: SessionID,
                 endpoint: ToolEndpointLease?) async throws -> PreparedWorkspace
    func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace,
                runAs: (uid: Int, gid: Int)?) async throws -> any ProcessHandle
    /// The run in `workspace` ended (today: ContainerManager.finished → idle timer).
    func release(_ workspace: PreparedWorkspace) async
    /// Kill post-mortem text input for an abnormal exit; nil for host runs.
    func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis?
    /// Register a live run so a workspace generation loss settles it (today:
    /// registerContainerAttachedRun). The returned token is passed to `release`.
    func attachRun(_ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void)
        async -> WorkspaceRunAttachment?
}
```

How Nucleic implements it: `NucleicWorkspaceExec` over `ProcessHost`, `ContainerManager` and
`ContainerControlPlane`, with `CommandInterceptor.hookEnv` folded into `instrumentationEnv`.
`WorkspaceExitDiagnosis` is a DTO copy of today's `ContainerKillDiagnosis` fields. The VM tools are
not on this port: they are host-side tool handlers (§3.4). C1 makes this port the seam that the
engines in `HydrangeaWorkspaces*` implement.

### 3.4 MCP approval endpoint (tool endpoint)

Used today: `MCPApprovalServer.start(host:)` / `start(unixSocketPath:)`; `register(token:handler:)`
(Claude's `--permission-prompt-tool approve`); `registerPreToolUse` (Codex, and Claude from A4);
`registerGitReport` / `GitGate` / `GhReport` / `GhGate` / `CommandReport` / `ShellReport`
(interceptor shims); the roughly 25 `registerX` for platform and product tools; `unregister(token:)`;
`mcpConfigJSON(...)`; `skipToolCall(name:command:)`; and `ApprovalServerRegistry.server(for:)` /
`acquireTokenProxy`.

The port inverts today's shape. Today the backend registers every tool handler with the server,
including the product tools, which is why `RunSpec` carries their closures, and the four non-Claude
backends nest a `ClaudeCodeBackend` to get the platform tools. Under the port:

- The **host** owns the endpoint and every Nucleic tool (platform and product).
- The backend leases a per-run endpoint and contributes only what is genuinely its own: the
  permission-prompt and pre-tool-use callbacks, and its observation hooks.

```swift
public struct ToolEndpointRequest: Sendable {
    public let sessionID: SessionID
    public let backend: BackendID
    public let placement: WorkspacePlacement
    public let grants: PlatformToolGrants        // the six allow* flags + vmShareRoots
    public let extensions: RunExtensions         // host resolves its own product tools from these
}

public struct AdvertisedTool: Sendable, Equatable {
    public let name: String            // e.g. "host_exec"
    public let qualifiedName: String   // provider-facing spelling
    public let approvalGated: Bool
    public let replacesNative: [String] // native tools this one supersedes (Task, Monitor, …)
}

public struct ToolEndpointLease: Sendable, Equatable {
    public let token: String
    /// Ready-to-pass client config: Claude --mcp-config JSON, Codex/Grok TOML/JSON bodies are
    /// rendered by the plugin from `url` + `token`.
    public let url: String
    public let mcpConfigJSON: String
    public let tools: [AdvertisedTool]
    /// Env for hook/interceptor shims (same shape as PreparedWorkspace.instrumentationEnv).
    public let hookEnv: [String: String]
}

public struct ToolEndpointCallbacks: Sendable {
    public var permissionPrompt: (@Sendable (PermissionPromptCall) async -> PermissionPromptReply)?
    public var preToolUse: (@Sendable (PreToolUseCall) async -> PreToolUseDecision)?
    public var shellObserved: (@Sendable ([ShellObservation]) async -> Void)?
    public init(...)
}

public protocol HydrangeaToolEndpointPort: Sendable {
    func lease(_ request: ToolEndpointRequest, callbacks: ToolEndpointCallbacks) async throws
        -> ToolEndpointLease
    func release(_ lease: ToolEndpointLease) async
    /// User tapped Skip on an in-flight long-running platform tool call.
    func skipToolCall(_ lease: ToolEndpointLease, call: ToolCall) async
}
```

How Nucleic implements it, in two stages:

- **A1:** `NucleicToolEndpoint` wraps `ApprovalServerRegistry` / `MCPApprovalServer`. `lease`
  selects the per-container server exactly as Claude's `runServer` does today, registers the
  callbacks under a fresh token, and fills `tools`/`mcpConfigJSON` from the existing builders. The
  backends keep their own registration code, and the adapter is contract-tested against the same
  server.
- **A2:** the platform-tool runtime (host/VM/container exec, monitors, stall alerts) is extracted
  from `ClaudeCodeBackend` into a host-side `NucleicPlatformTools` behind this endpoint. That
  removes the nested-backend pattern (§0.6). Orchestra, knowledge, Obsidian, mesh messaging, PR
  review and monitor sinks register host-side from `request.extensions`, so no plugin ever names
  them.

### 3.5 Process supervision

Used today:

- `ProcessStallMonitor` with `ProcessStallConfig`: the hang detector over host and scratch-container
  exec;
- `resolveProcessStall(stallID:kill:)`;
- `ProcessHandle.terminateTree` / `interruptThenKill`;
- Claude's first-output spawn watchdog (`firstOutputTimeoutNanos`) and the container spawn watchdog;
- `autoKillStalledPlatformCommands` for unattended runs.

```swift
public struct ProcessStallReport: Sendable, Equatable {
    public let stallID: String
    public let label: String          // command summary for the alert
    public let idleNanos: UInt64
}

public protocol HydrangeaProcessSupervisionPort: Sendable {
    /// Watch `handle`; `onStall` fires once per suspected hang. Returns a token for `end`.
    func supervise(_ handle: any ProcessHandle, session: SessionID, label: String,
                   config: ProcessStallConfig,
                   onStall: @escaping @Sendable (ProcessStallReport) async -> Void) -> SupervisionToken
    func end(_ token: SupervisionToken) async
    /// Signal escalation the host owns (process groups, guest process groups).
    func terminate(_ handle: any ProcessHandle, tree: Bool, graceNanos: UInt64) async
    func interruptThenKill(_ handle: any ProcessHandle, graceNanos: UInt64) async
}
```

How Nucleic implements it: `NucleicProcessSupervision` over `ProcessStallMonitor` and the internal
`ProcessHandle` escalation extension. Most of today's stall handling is in the platform tool
runtime, so in A2 it moves host-side with §3.4. The backend's own concern shrinks to supervising
its agent CLI process (spawn watchdog plus stall).

### 3.6 Edit gate (lock arbitration): the concern the brief did not list

Used today by all five backends: `ConflictCoordinator.arbitrate(sessionID:task:files:toolUseID:)`,
`arbitrateShellWrites(sessionID:command:workdir:toolUseID:)`, `checkProjectScope(...)` (returns
`ProjectMisrouteMatch`, whose name contains the purity stem `misroute`), and `observeGitOp`,
`observeGhOp`, `observeCommand` and `observeShellEvents`.

```swift
public enum EditClearance: Sendable, Equatable {
    case clear
    case wait(note: String)          // the host will report when the lock frees
    case deny(reason: String)
}
public struct ScopeMismatch: Sendable, Equatable { public let message: String; public let paths: [String] }

public protocol HydrangeaEditGatePort: Sendable {
    func clearEdit(session: SessionID, task: String, files: [String], toolCallID: String?) async
        -> EditClearance
    func clearShellWrites(session: SessionID, command: String, workdir: String?,
                          toolCallID: String?) async -> EditClearance
    func checkScope(session: SessionID, paths: [String]) async -> ScopeMismatch?
    func observe(_ observation: WorkspaceObservation, session: SessionID) async
}
```

How Nucleic implements it: `NucleicEditGate` over `ConflictCoordinator`, mapping
`ArbitrationOutcome`/`ShellWriteClearance`/`ProjectMisrouteMatch` to the generic DTOs. The locks
themselves are already SDK-side (`HydrangeaCore`, SDK_DESIGN §5.7). A later item can implement this
port directly in the SDK, with product checks (misroute) supplied by the host.

### 3.7 Not on the port (and where it goes)

| Need | Where |
|---|---|
| Re-invoke a session with a fired monitor or Obsidian event (`MonitorEventSink`) | A3 session-control port (`injectTurn`); A1 keeps it in `RunExtensions` |
| Interrupt / skip / stop monitors | Already `AgentBackend` methods; A3 moves their host halves |
| Login PATH (`LoginShellPATH`, `LoginShellEnv`) | Inside the process launcher (§3.3). A plugin asks to launch `claude`, and the host resolves PATH |
| Translation proxy / `ClaudeTokenProxy` | Claude plugin internals (A2), fed by `credentials.freshAccessToken(.claudeOAuth)` |

## 4. Step boundaries (A4) and the checkpoint

### 4.1 Where things go

| Piece | Lives on | Why |
|---|---|---|
| `BackendCapabilities.stepBoundaries: StepBoundarySupport` | backend | Static fact the host reads before offering a live move (B2 lifts `.notQuiescent` only when this is not `.none`) |
| `pauseAtNextStep()` | `AgentBackend` (host → backend) | Only the adapter knows its native pause mechanism |
| `stepStarted` / `stepCompleted` | `HydrangeaStepSink` on the **host port** (backend → host), **not** new `AgentEvent.Kind` cases | §0.2: a new kind breaks every older peer's transcript decode. The sink feeds B5 streaming, C3 trace correlation and the pause machinery without touching the wire. A transcript-visible projection can come later as a capability-gated additive change (owner decision 1) |
| `resume(at:)` (A5) | `AgentBackend` | Native resume differs per backend |

```swift
public enum StepBoundarySupport: Sendable, Equatable {
    case none
    /// A durable boundary at each tool call. Claude: PreToolUse `defer` marker. Codex app-server:
    /// `function_call_output` landed in the rollout.
    case toolCall
}

public struct StepMark: Sendable, Equatable, Codable {
    public let sessionID: SessionID
    public let turnIndex: Int
    public let stepIndex: Int            // 0-based within the turn
    public let toolCall: ToolCall?
    public let transcriptSeq: UInt64     // last AgentEvent seq emitted before the mark
    /// Set on stepCompleted only once the native record is durable (see adapters below).
    public let nativePosition: NativeTranscriptPosition?
}

public protocol HydrangeaStepSink: Sendable {
    func stepStarted(_ mark: StepMark) async
    func stepCompleted(_ mark: StepMark) async
}

// on AgentBackend, with defaults:
func pauseAtNextStep() async throws -> AgentStepCheckpoint   // default: throws .unsupported
func resume(at checkpoint: AgentStepCheckpoint, spec: ResumeSpec)
    -> AsyncThrowingStream<AgentEvent, Error>                 // A5; default: finishes with .unsupported
```

`pauseAtNextStep()` arms the pause and returns when the backend is parked at a durable boundary
with its process gone. On return the event stream has finished **without** a `RunFinished`: the
turn is not over, it is paused. The host holds that state. It does not emit a new
`RunFinished.InterruptionReason`, because that enum is also strict on the wire (§0.2).

### 4.2 Adapter mapping (from F4)

**Claude** ([F4_CLAUDE_RESUME](../../docs/spikes/F4_CLAUDE_RESUME.md)):
- The plugin adds a `PreToolUse` hook that posts to the endpoint's existing `/pre-tool-use` path,
  the same path Codex already uses through `registerPreToolUse` (`MCPApprovalServer.preToolUsePath`).
  Claude today gates through `--permission-prompt-tool` only.
- `stepStarted` fires from that hook. `stepCompleted` for call N fires when the hook for call N+1
  arrives (results 1..N are persisted by then), or at the turn result.
- `PostToolUse` is not used: the result is not yet in the JSONL.
- When paused, the hook answers `PreToolUseDecision.defer`. That case is new; today the enum has
  only `allow`/`deny`. The adapter then treats the `result` with
  `terminal_reason: "tool_deferred"` as "checkpoint reached", and closes stdin or kills the CLI if
  it is in stream-json input mode. The `deferred_tool_use` becomes `pendingToolCall`.
- Resume runs `claude -p --resume <id>` with no prompt, re-passing the permission and settings
  flags. The re-fired `PreToolUse` uses `updatedInput` to rewrite absolute paths from
  `worktree.originalPath` to the new worktree.
- Known limits: `defer` only works at tool-call boundaries; parallel calls drop all but the last;
  and the marker format is undocumented. The CLI version is pinned, and A4 adds a contract test
  that runs `scripts/spikes/claude-midturn-resume.sh halt,resume,step`.

**Codex app-server** ([F4_CODEX_RESUME](../../docs/spikes/F4_CODEX_RESUME.md)):
- `stepStarted` fires on `item/started` for `commandExecution`/`fileChange`/`mcpToolCall`.
- `item/completed` is only a hint. `stepCompleted` fires when the tailed `nativeTranscriptPath`
  rollout gains the matching `function_call_output` line.
- The pause kills the process at that moment. It does not use `turn/interrupt`, which injects
  `<turn_aborted>`. There is no `pendingToolCall`: Codex pauses between calls.
- Resume ships the rollout, either without the sqlite or with `threads.rollout_path` rewritten,
  then `thread/resume {cwd: new}` and `turn/start {input: []}`. Today's "re-attach-only resume
  skips `turn/start`" branch must change for this path.
- A crash between `item/completed` and the durable record must not auto-resume a write tool.
- `CodexExecBackend`, Grok and ACP report `.none`.

### 4.3 `AgentStepCheckpoint`: first sketch

```swift
public struct AgentStepCheckpoint: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public let version: Int
    public let sessionID: SessionID
    /// The per-session owner generation this checkpoint was cut under (fence for B2/B6).
    public let ownerGeneration: UInt64
    public let backend: BackendID
    public let turn: TurnPosition
    public let stepIndex: Int                    // steps durably completed in this turn
    public let transcriptSeq: UInt64             // last durable AgentEvent seq in the Nucleic transcript
    public let native: NativeTranscriptPosition
    public let pendingToolCall: ToolCall?        // Claude's deferred call; nil for Codex
    public let pendingApprovals: [ApprovalRequest]  // from HydrangeaApprovalBroker.outstandingRequests()
    public let worktree: WorktreePin
    public let resume: ResumeContext             // enough to rebuild a ResumeSpec at the destination
    public let createdAt: Date
}

public struct TurnPosition: Codable, Sendable, Equatable {
    public let turnIndex: Int                    // Nucleic turn counter
    public let nativeTurnID: String?             // Codex turn id; nil for Claude
}

public struct NativeTranscriptPosition: Codable, Sendable, Equatable {
    public enum Boundary: Codable, Sendable, Equatable {
        case claudeDeferMarker(toolUseID: String)
        case codexFunctionCallOutput(callID: String)
    }
    public let backendSessionID: String
    /// Relative to the backend's home (e.g. "projects/<hash>/<id>.jsonl",
    /// "sessions/2026/10/09/rollout-…jsonl"); the bytes travel separately (transfer chunks / shards).
    public let relativePath: String
    public let byteLength: UInt64                // the file is valid up to here
    public let sha256: String                    // of bytes [0, byteLength)
    public let boundary: Boundary
}

public struct WorktreePin: Codable, Sendable, Equatable {
    public let originalPath: WorktreePath        // for PreToolUse updatedInput path rewrites
    public let branch: String?
    public let baseCommit: String
    public let uncommittedDigest: String?        // digest of the uncommitted-tree snapshot B2 ships
}

public struct ResumeContext: Codable, Sendable, Equatable {
    public let model: String?
    public let effort: String?
    public let autoApprove: Bool
    public let sandbox: SandboxMode?
}
```

The `Boundary` enum is closed at version 1. A new backend's boundary bumps `version`, and a decoder
that sees a higher version refuses the checkpoint, so the transfer falls back to a quiescent move.

This creates one placement dependency. `ResumeContext` names `SandboxMode`, so if the checkpoint
lives in `HydrangeaProtocol`, `SandboxMode` must too. Recommended: move `SandboxMode` to
`HydrangeaProtocol` rather than `HydrangeaRuntime` in A1. It is already `Codable`, and
`HydrangeaRuntime` re-uses it from there.

### 4.4 Where it lives and where its fixtures go

The checkpoint **does go on the wire**: B2 carries it as an additive `TransferOffer` context, and
B5/B6 stream it to the standby. So:

- **Type home:** `hydrangea/Sources/HydrangeaProtocol/Runtime/AgentStepCheckpoint.swift`, not
  `HydrangeaRuntime`. Protocol is the leaf; `TransferOffer` cannot name a Runtime type.
- **Fixtures:** a dedicated corpus,
  `hydrangea/fixtures/runtime-checkpoint/v1/{claude-defer,codex-output,with-approvals,minimal}.json`,
  pinned byte-for-byte by `AgentStepCheckpointFixtureTests` in `HydrangeaProtocolTests`, with a
  file-count pin like the ABI corpus's.
- **Not in `protocol-abi`:** that corpus is one vector per `ClientMsg`/`HostMsg` discriminator, and
  v2 is frozen at 264 files. When B2 adds the optional context key to `TransferOffer`, the existing
  vectors stay byte-identical (additive optional keys pin at their nil default, per the README),
  and B2 adds non-default round-trip vectors in its own tests (HYDRANGEA_RUNNER §11.4 recipe).
- If the owner prefers an opaque blob (decision 2), the type moves to `HydrangeaRuntime` and the
  fixtures to `hydrangea/Tests/HydrangeaRuntimeTests/Fixtures/checkpoint-v1/`. `TransferOffer` then
  carries `Data`.

### 4.5 What landed (2026-10-09)

The owner's A4 decisions (§7.1: step marks on the wire, capability-gated; the checkpoint a typed
wire DTO) supersede §4.1's sink row and the `StepMark`/`StepBoundarySupport` sketch.

**Events.** `AgentEvent.Kind` gained `stepStarted(StepStarted)` and `stepCompleted(StepCompleted)`
(`HydrangeaProtocol/AgentEvent.swift`). Payloads: `stepIndex` (0-based per turn), `toolCallID?`,
`toolName?`; the completed one adds `durability: StepDurabilityMarker {source: claudeJSONL |
codexRollout, byteOffset?}`. Every existing tag is unchanged. `Kind.isStepBoundary` names the two.

**Gate.** `WireClientCapabilities.canReceiveStepEvents` (Hello), default `false`, encoded only when
`true`, so every `protocol-abi` vector is byte-identical and neither corpus was regenerated.
`PeerClient`'s node/app overlay sets it; protocol-only clients (iOS, `nucleic-smoke`) keep `false`.
No host-side bit: transcript events only flow host → client. `ConnectionHandler.outboundMessage`
runs every frame through `downconvertingStepEvents(in:)`, which for a non-advertising client turns
step events in `events`, `snapshot.recentEvents` and `transcriptChunk` into `raw` (the marker's JSON,
same seq and `nativeType`). Downconverted, not dropped: `TranscriptMirrorStore.append` accepts only
seq-contiguous runs, so a dropped seq would stall an older peer's mirror for good.

**Checkpoint.** `HydrangeaProtocol/AgentStepCheckpoint.swift`, as §4.3 with these changes: no
`ownerGeneration` or `transcriptSeq` (an adapter cannot know them; B2 adds them as optional keys);
`TurnPosition.turnIndex`, `WorktreePin.headCommit`/`uncommittedDigest` and the native `byteLength`/
`sha256`/`relativePath` are optional for the same reason; `PendingToolCall` and `PendingApproval`
are the checkpoint's own sub-DTOs rather than `ToolCall`/`ApprovalRequest`; `WorktreePin` is a new
minimal type (`HydrangeaMaterializationPin` pins a project, not a worktree). A decoder refuses a
version above `currentVersion` and an unknown `Boundary`. Corpus:
`hydrangea/fixtures/runtime-checkpoint/v1/{minimal,claude-defer,codex-output,with-approvals}.json`,
pinned by `AgentStepCheckpointFixtureTests` (regenerate with `NUCLEIC_UPDATE_RUNTIME_CHECKPOINT=1`).

**Port.** `AgentBackend.supportsStepBoundaries` (default `false`), `pauseAtNextStep()` (default
throws `.unsupported`) and A5's `resume(at:spec:)` (default stream finishes with `.unsupported`).
`BackendCapabilities` is unchanged; the flag is per instance because the adapters gate it on
configuration.

**Claude** (`Sources/NucleicCore/Claude/ClaudeStepBoundary.swift`). With
`ClaudeCodeBackend.Configuration.stepBoundaries` on, the run's `--settings` (merged with any
configured settings, written `0600` beside the MCP config because it names the bearer token) adds a
`PreToolUse` hook of type `http` posting to `MCPApprovalServer`'s new `/claude-pre-tool-use` route.
The hook answers `{}` (no decision, so `--permission-prompt-tool` still gates the call; `allow` would
bypass it) or `defer`. `stepStarted(N)` fires at hook N; `stepCompleted(N)` at hook N+1 or at the
turn's `result` line, with the JSONL size as the offset: those are the moments results 1..N are
observably on disk. `PostToolUse` is not used (F4: the result is flushed only after it returns).
`pauseAtNextStep()` arms the next hook to `defer`; the `tool_deferred` result becomes the checkpoint
(`pendingToolCall` = `deferred_tool_use`), its `turnCompleted`/`runFinished` are suppressed, stdin is
closed, and the waiter gets the checkpoint at run teardown.

**Codex app-server** (`Sources/NucleicCore/Codex/CodexStepBoundary.swift`). With
`CodexAppServerBackend.Configuration.stepBoundaries` on and the thread's rollout readable from this
process, `stepStarted` fires on `item/started` for `commandExecution`/`fileChange`/`mcpToolCall`,
and `stepCompleted` when a 20 ms rollout tail sees the matching `function_call_output` (or
`custom_tool_call_output`) line, with the offset just past it. `item/completed` closes nothing. A
pause kills the app-server (SIGKILL, not `turn/interrupt`) on that record; the stream ends without
`runFinished` or an error, and the checkpoint has no pending call.

**Default off.** Both flags default to `false` and `supportsStepBoundaries` reports them. The
mechanisms are CLI-version coupled (`ClaudeStepBoundary.verifiedCLIVersion` 2.1.293, pinned to the
F4 evidence by `ClaudeStepBoundaryTests`; `CodexStepBoundary.verifiedCLIVersion` 0.161.0, mock model
only). B2 turns them on after a real-CLI Darwin end-to-end. Known limits: subagent tool calls count
as parent steps (Claude); parallel calls lose all but the last deferred call (Claude, F4); a Codex
run whose rollout lives only inside a container gets no step events.

**Tests.** `StepEventWireTests`, `AgentStepCheckpointFixtureTests` (HydrangeaProtocolTests);
`StepEventGateSyncTests` (HydrangeaMeshTests: legacy vs capable client over a real `SyncHost` for
snapshot and live batches, the gate function for `transcriptChunk`); `ClaudeStepBoundaryTests`
(the F4 `h-predefer2` hook order, result line and JSONL; the control-server route over HTTP);
`CodexStepBoundaryTests` (F4-shaped rollout lines, and a scripted `sh` app-server that the pause
must kill on the record rather than the notification).

### 4.6 A5: `resume(at:spec:)` (2026-10-13)

F4 showed both backends resume a paused turn natively, so neither gets a Hydrangea-native loop. A5 is
the destination half of the A4 pause: `AgentBackend.resume(at: AgentStepCheckpoint, spec: ResumeSpec)`
continues the *same turn* with no new user message. Both implementations sit behind the same
default-off `Configuration.stepBoundaries` flag as A4 (flag off: the stream finishes with
`BackendError.unsupported`; `supportsStepBoundaries` reports the flag). B2 turns them on after the
real-CLI Darwin end-to-end. The sender ships the native transcript first (B2); A5 assumes it is in
place under the destination's config home.

**Claude** (`ClaudeStepBoundary.ResumePlan`, entry point `ClaudeCodeBackend.resume(at:spec:)`).

| Checkpoint field | Becomes |
|---|---|
| `native.backendSessionID` | `claude -p … --resume <id>`, nothing else (no prompt written, stdin closed; no `--fork-session`) |
| `native.relativePath` | `<CLAUDE_CONFIG_DIR or ~/.claude>/projects/<hash>/<id>.jsonl`, read for the pre-flight marker check only (`--resume <id>` finds the session under either project-hash dir, F4) |
| `native.boundary = .claudeDeferMarker(toolUseID)` + `pendingToolCall` | the `tool_use` id the CLI re-fires `PreToolUse` for; the first hook of the run is matched against it |
| `stepIndex` | `Tracker(resumingAfter:)`, so `stepStarted` for the replayed call is step `stepIndex` and numbering continues |
| `worktree.path` vs `spec.worktree` | when they differ, the re-fired hook answers `updatedInput` with every string that is an absolute path under the source worktree moved to the destination (F4: otherwise the write lands in the old host's path) |
| `spec.autoApprove`, model, effort, tools, MCP | re-derived by the normal launch (`runSpec(forResume:)`): permission mode, `--allowedTools` and the `--settings` hook do not persist across `--resume` |

The run is an ordinary `runLoop`, so the event stream, `stepStarted`/`stepCompleted`, a second
`pauseAtNextStep()` and the stderr-to-`error` mapping all work unchanged. **Hook answer.** With no
path rewrite the hook answers `{}` (no decision), so `--permission-prompt-tool` still gates the
replayed call: the `defer` fired *before* the permission gate, so the call was never approved, and
an unconditional `allow` (what the F4 script did under `bypassPermissions`) would approve it on the
user's behalf. A rewrite must carry a decision, so it answers `allow` when the run is auto-approve
and `ask` otherwise (`ask` + `updatedInput` keeps the gate; **not yet verified against the real
CLI**, F4 only exercised `allow`).

**Codex app-server** (`CodexStepBoundary.ResumePlan`, entry point
`CodexAppServerBackend.resume(at:spec:)`).

| Checkpoint field | Becomes |
|---|---|
| `native.backendSessionID` | `thread/resume {threadId}` (with the usual per-turn overrides), then `turn/start {threadId, input: []}` (+ model/effort); no `thread/start`, no user message |
| `native.relativePath` | `<CODEX_HOME>/sessions/…/rollout-….jsonl`, checked before spawning: present, at least `byteLength` long, SHA-256 of its first `byteLength` bytes equal to `sha256`, and the `boundary` call's output record inside that prefix |
| `native.boundary = .codexFunctionCallOutput(callID)` | the pre-flight check above; Codex rebuilds history from the rollout and continues after its last `response_item` |
| `stepIndex` | `Tracker(resumingAfter:)` for the tailed rollout, so step numbers continue |
| `worktree.path` vs `spec.worktree` | `cwd` on `thread/resume` only when they differ (Codex then appends an `<environment_context>` and runs later calls there) |

`turn/start` opens a new turn id (F4: the old one stays interrupted), which is why the existing
"no prompt means re-attach only, skip `turn/start`" rule in `runLoop` has one exception: a run that
came from `resume(at:)`. **Rollout path.** The checkpoint records only the *relative* rollout path.
The destination absolute path is `<its CODEX_HOME>/<relative>`; an app-server resumes by thread id
through `state_5.sqlite`'s absolute `threads.rollout_path`, so B2 must ship only `sessions/` (no
sqlite, F4 §5.1: the sqlite is rebuildable) or rewrite that column; a different `CODEX_HOME` with a
stale sqlite fails `thread/resume` with `no rollout found`. A5 does not rewrite sqlite or pass the
unstable `path` param of `thread/resume` (unverified on codex-cli 0.161.0). Bytes past `byteLength`
are tolerated by the pre-flight, but the sender should ship exactly `byteLength` bytes: a call that
began after the boundary resumes as a synthetic `"aborted"`.

**Errors** (`StepResumeError`, public, shared; the stream finishes by *throwing* it before any
process is spawned, never a crash): `wrongBackend`, `wrongBoundary`, `missingPendingCall`,
`sessionMismatch`, `promptNotAllowed` (a step resume takes no new message), `forkNotAllowed`,
`markerMissing` (Claude: no live `hook_deferred_tool` marker for the call in a readable transcript,
either never shipped or already consumed, which is the double-execution guard), `rolloutMissing`,
`rolloutMismatch`, `boundaryMissing` (Codex). A transcript that is not readable from this process
(container-only) skips the pre-flight, and the CLI's own `No deferred tool marker found` surfaces as
the usual non-recoverable `error` event with the stderr tail
(`ClaudeStepBoundary.isMarkerMissingMessage` names it). A flag-off backend throws
`BackendError.unsupported`.

**Not done / owned elsewhere.** Nothing calls `resume(at:spec:)` yet and the real-CLI end-to-end is
B2's. Claude's `ask`+`updatedInput` and Codex's `input: []` against a *real model* are unverified
(F4 §8). Parallel tool calls lose all but the last deferred call; sudden death leaves no marker
(prompted, at-least-once resume is the degraded path, not built here).

**Tests.** `ClaudeStepBoundaryTests` (resume plan from the `h-predefer2` checkpoint; the
`r-D2-diffnew-rewrite` hook sequence: same tool_use id re-fired, `updatedInput` equal to the
recorded one, step numbering; no-rewrite means no decision; marker dropped and stale-marker
transcripts are `markerMissing`; every refusal; path-rewrite edge cases; the route serving an
`updatedInput` answer), `CodexStepBoundaryTests` (the plan, the rollout checks against F4-shaped
lines, and a scripted `sh` app-server that records its requests: `thread/resume` with the
destination `cwd`, then `turn/start` with `input: []`, no `thread/start`, steps continuing at the
checkpoint's index), and `AgentBackendStepBoundaryDefaultsTests` (HydrangeaRuntimeTests: a plugin
with no step support reports `supportsStepBoundaries == false` and its `resume(at:)` stream throws
`.unsupported` with no events).

**Validation (2026-10-13).** Darwin (macOS VM, local-disk copy without `.git`, `GIT_CONFIG_COUNT=0`,
local scratch, `-j 2`): the full `swift build --build-tests` compiled `NucleicCore` and every test
target but failed to link the unrelated `nucleic-smoke` executable (undefined
`NIOCore.ByteBuffer.readData(length:)` from `HydrangeaProtocol`, in-progress sibling work, not
touched here), so `NucleicCoreTests` was built with `swift build --target NucleicCoreTests` and run
with `swift test --skip-build --disable-xctest --filter
'ClaudeStepBoundary|CodexStepBoundary|ClaudeCodeBackend|Codex'`: 150 tests in 20 suites pass (the
other test bundles were not built, so `--disable-xctest` was needed to skip them). Linux:
`swift build --build-tests` for `hydrangea/` and `swift test --filter
'AgentBackendStepBoundaryDefaultsTests|AgentBackendDefaultsTests'` (6 tests) pass. No sibling
manifest target was commented out.

## 5. A1 implementation checklist

Each step is one worker, has disjoint file scopes, and leaves the tree green. Common validation:

- **L-SDK** (Linux scratch container, worktree mount):
  `swift build --package-path hydrangea --scratch-path hydrangea/.build/a1 && swift test --package-path hydrangea --scratch-path hydrangea/.build/a1 --filter 'HydrangeaRuntimeTests|HydrangeaProtocolTests'`
- **L-ROOT** (Linux scratch container; NucleicCore's Linux leg):
  `swift build --scratch-path .build/a1-linux --target NucleicCore && swift test --scratch-path .build/a1-linux --filter '<listed suites>'`
- **PURITY:** `python3 tools/hydrangea-purity/check.py --mode warn --strict-baseline` must report
  no hit under `hydrangea/Sources/HydrangeaRuntime/`, and the summary must still show 178 / 8.
- **MAC** (macOS VM): `make test-compile` (convergence check plus a full test build), then
  `swift test --filter '<listed suites>'`, then the app build (`make dev`). Suspend the VM after.

| # | Step | Write scope | Validation | Tests added |
|---|---|---|---|---|
| 1 | **Scaffold.** Add the `HydrangeaRuntime` target, product and `HydrangeaRuntimeTests` test target. Add a `hydrangea("HydrangeaRuntime")` dependency to every root target that lists `HydrangeaProtocol` alongside NucleicCore, and `@_exported import HydrangeaRuntime` in `ProtocolExports.swift`. Placeholder `HydrangeaRuntime.swift` (module doc only). | `hydrangea/Package.swift`, `hydrangea/Sources/HydrangeaRuntime/HydrangeaRuntime.swift`, `hydrangea/Tests/HydrangeaRuntimeTests/ModuleTests.swift`, root `Package.swift`, `Sources/NucleicCore/ProtocolExports.swift` | L-SDK, L-ROOT (build only), PURITY | `ModuleTests`: target links, depends on Protocol only (asserts a Protocol type is visible) |
| 2 | **Process vocabulary.** Move `StdinMode`, `ProcessSpec`, the `ProcessHandle` protocol and its public defaults (`ProcessHost.swift:13–84`), and `ProcessStallConfig`. App keeps `ProcessHost`, `ChildProcess` and the internal escalation extension. | `hydrangea/Sources/HydrangeaRuntime/Process/{ProcessSpec,ProcessHandle,ProcessStallConfig}.swift`; delete those decls only from `Sources/NucleicCore/ProcessHost.swift` and `Sources/NucleicCore/ProcessStallMonitor.swift` | L-SDK, L-ROOT with `ProcessHostTests\|ProcessStallMonitorTests`, MAC build | `ProcessSpecTests` (defaults, `removeFromEnvironment`), `ProcessStallConfigTests` (`.default` values pinned) |
| 3 | **Backend core.** Move `BackendCapabilities`, `ApprovalPolicy`, `BackendError` and `AgentBackend` (+ defaults) verbatim; move `SandboxMode` to `HydrangeaProtocol` (§4.3). | `hydrangea/Sources/HydrangeaRuntime/Backend/*.swift`, `hydrangea/Sources/HydrangeaProtocol/SandboxMode.swift`; `Sources/NucleicCore/Backend.swift` (delete exactly those decls, lines 8–48 and 1141–1159 and 1531–1596) | L-SDK, L-ROOT with `BackendRoutingTests\|ApprovalCoordinatorTests`, PURITY, MAC full test build | `SandboxModeCodableTests` (raw values pinned); `AgentBackendDefaultsTests` (a minimal conformer gets the no-op defaults) |
| 4 | **Specs + bag.** Move `ContainerSpec` (SDK default constants). Add `RunExtensions`/`RunExtensionKey`. Move DTO-ified `RunSpec`/`ResumeSpec` with `extensions`. Add the app compat file: keys, read accessors, legacy-label convenience inits, `isUnattendedOrchestraRun`. | `hydrangea/Sources/HydrangeaRuntime/{Specs,Workspace}/*.swift`; `Sources/NucleicCore/Backend.swift` (delete `ContainerSpec`, `RunSpec`, `ResumeSpec` only); new `Sources/NucleicCore/Runtime/NucleicRunExtensions.swift` | L-SDK, L-ROOT with `ContainerSpecTests\|CodexAppServerBackendTests\|MCPBackendApprovalTests`, PURITY, MAC full suite subset plus app build | SDK: `RunExtensionsTests` (default, set/get, independent keys, copy semantics). App: `RunSpecCompatTests` (every legacy label round-trips; `runSpec(resuming:)` helpers carry every extension, the regression this step can cause; `isUnattendedOrchestraRun` parity); `ContainerSpecDefaultsTests` (SDK defaults == `ContainerServiceSettings`) |
| 5 | **Port protocols + DTOs.** §3 in code: `HydrangeaRuntimeHost`, the six concern protocols, `ApprovalResolveOutcome`, `PermissionPromptCall`/`Reply`, `PreToolUseCall`/`Decision` (allow/deny only; `defer` is A4), `WorkspacePlacement`, `PreparedWorkspace`, `WorkspaceExitDiagnosis`, `ToolEndpointRequest`/`Lease`/`Callbacks`, `AdvertisedTool`, `PlatformToolGrants`, `ProcessStallReport`, `EditClearance`, `ScopeMismatch`, `WorkspaceObservation`, and a no-op `HydrangeaStepSink` default. `FakeRuntimeHost` in test support. | `hydrangea/Sources/HydrangeaRuntime/Host/*.swift`; `hydrangea/Sources/HydrangeaTestSupport/FakeRuntimeHost.swift`; `hydrangea/Package.swift` (TestSupport deps line only) | L-SDK, PURITY | `RuntimeHostPortTests` against `FakeRuntimeHost`: approval first-responder wins, `cancelOutstanding` resumes waiters with deny, `outstandingRequests` order; lease/release bookkeeping; supervision `end` stops reports |
| 6 | ✅ done 2026-10-09 (§7.4). **Nucleic adapters (no behavior change).** `extension ApprovalCoordinator: HydrangeaApprovalBroker` (+ `ResolveOutcome` typealias). `NucleicApprovalPolicyAdapter`, `NucleicCredentialPort`, `NucleicWorkspaceExec`, `NucleicToolEndpoint`, `NucleicProcessSupervision`, `NucleicEditGate`, and the `NucleicRuntimeHost` composition. Built in `NucleicApp.swift` / `NucleicHeadless.swift` next to the factory and held by `AppStore`, but **not yet passed to backends**. Typealiases for the three DTO-ified `MCPApprovalServer` nested types. | `Sources/NucleicCore/Runtime/*.swift` (new); `Sources/NucleicCore/ApprovalCoordinator.swift` (`ResolveOutcome` → typealias only); `Sources/NucleicCore/Claude/MCPApprovalServer.swift` (the three nested decls → typealiases only); `Sources/NucleicApp/NucleicApp.swift` and `Sources/NucleicCore/NucleicHeadless.swift` (construct host; factory region untouched) | L-ROOT with `ApprovalCoordinatorTests\|MCPBackendApprovalTests`, MAC full suite plus app build, PURITY | `NucleicRuntimeHostContractTests`: the SDK's shared port contract suite (exported from TestSupport as a generic test helper) run against the Nucleic adapters, with the tool endpoint leased against a real in-process `MCPApprovalServer` on a temp unix socket (macOS leg) and the workspace port in `.host` placement launching `/bin/echo` |
| 7 | **Docs/tracker.** Mark A1 done in the plan and link this doc; record knowledge-graph entities (`HydrangeaRuntime`, `HydrangeaRuntimeHost`, relation to `AgentBackend`). | `hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md` (A1 row + paragraph), this doc's status line | — | — |

Ordering: 1 → 2 → 3 → 4 run in sequence, because they touch `Backend.swift` / `ProcessHost.swift`
in disjoint regions but each needs the previous step's types. Step 5 can run in parallel with 2–4
once 1 lands, since its files are all new. Step 6 needs 4 and 5.

**Out of A1, first slices of A2:** pass `NucleicRuntimeHost` into the backends one concern at a
time (approvals first, since it is a pure type swap), then extract `NucleicPlatformTools` out of
`ClaudeCodeBackend` behind the tool endpoint, then remove the nested `platformToolRuntime` from the
other four.

## 6. Risks and owner decisions

### Risks

- **The nested Claude tool runtime (§0.6)** is the critical path for A2. Until it is extracted,
  "Codex plugin" means "Codex plus Claude". The port is shaped so the extraction lands host-side,
  but the 6,163-line `ClaudeCodeBackend` and 6,154-line `MCPApprovalServer` make it XL as planned.
- **The extension bag trades compile-time checks for decoupling.** Typed keys keep it type-safe,
  but a forgotten key in a `runSpec(resuming:)` helper silently drops a tool. Step 4's compat tests
  enumerate every key, and the bag is meant to shrink to nothing in A2.
- **Strict wire decoders** (§0.2). Any step or pause signal routed through `AgentEvent` or
  `RunFinished` breaks older peers; the side-channel design avoids it.
- **`BackendID` is a closed wire enum.** Third-party plugins cannot add backends without a protocol
  change. `.acp` is the escape hatch, and A2 should decide whether plugin identity becomes an
  open string with `BackendID` as a known-values view.
- **`defer` and rollout semantics are CLI-version-coupled and partly undocumented.** Pin the CLI
  versions in the agent images and add the F4 contract tests in A4. The Codex real-model run is
  still pending (F4 §8.1).
- **`@_exported import HydrangeaRuntime`** hides the new dependency edge from readers of
  NucleicCore. It is acceptable for the migration; drop it when the backends leave NucleicCore.
- **Purity drift.** Product tool names leak easily into a policy table. `HydrangeaApprovalPolicy`
  and `AdvertisedTool` exist precisely so the names arrive as data from the host.

### Decisions for the owner

1. **Step marks off the wire.** Recommended: `stepStarted`/`stepCompleted` go through a host-port
   sink (`HydrangeaStepSink`), and the pause ends the stream without a `RunFinished`. The transcript
   and wire stay untouched, and making step marks transcript-visible becomes a later
   capability-gated additive change. The alternative is new `AgentEvent.Kind` cases now, which needs
   a capability gate and peer negotiation because older peers reject unknown kinds.
2. **Checkpoint as a typed wire DTO.** Recommended: `AgentStepCheckpoint` lives in
   `HydrangeaProtocol`, with a dedicated `hydrangea/fixtures/runtime-checkpoint/v1/` corpus and
   `SandboxMode` moved down to Protocol. B2 then adds it to `TransferOffer` as an optional key. The
   alternative is an opaque, Runtime-owned blob carried as `Data`: it can evolve more freely, but
   the transfer layer cannot validate or fence on it.
3. **Purity scope for plugins and the product tool surface.** Recommended: §10.9 extends to
   `hydrangea/Plugins/*`. Every Nucleic tool (platform and product) is then registered host-side
   behind the tool endpoint, and plugins learn tool names only from `ToolEndpointLease.tools`. That
   commits A2 to extracting the platform tool runtime from `ClaudeCodeBackend`, and makes `RunSpec`'s
   product bag a temporary A1 bridge rather than a permanent API. The alternative is exempting
   `Plugins/`: a cheaper A2, but `hydrangead` would ship Nucleic product vocabulary.

Also needed: the owner's confirmation that A1 may start on the **structural** cutover (§0.3)
rather than waiting for the held wire/store flip, since A1 changes no wire or store bytes.

## 7. Implementation record (2026-10-09)

### 7.1 Owner decisions as implemented

The owner answered §6 on 2026-10-09 while A1 was in flight:

1. **Step marks go on the wire (overrides the recommendation).** `stepStarted`/`stepCompleted`
   become new `AgentEvent` kinds in A4, capability-gated with peer negotiation so an older peer
   never receives one. A1 therefore has **no** step sink on the host port and adds no
   `StepMark`/`StepBoundarySupport` type: §3's `steps` member and §4.1's sink row are superseded.
   No `AgentEvent` kind or `RunFinished.InterruptionReason` changed in A1, and
   `pauseAtNextStep()`/`resume(at:)` were not added (A4/A5).
2. **Checkpoint as a typed wire DTO (as recommended).** Only its prerequisite landed in A1:
   `SandboxMode` moved to `HydrangeaProtocol` (raw values pinned by `SandboxModeCodableTests`).
   The `AgentStepCheckpoint` DTO and its `hydrangea/fixtures/runtime-checkpoint/v1/` corpus are A4.
3. **Purity extends to plugins (as recommended).** `RunExtensions` is built as the temporary A1
   bridge this implies: no product key is defined in the SDK.

Taken as a working assumption, still unconfirmed: A1 proceeds on the structural cutover alone. It
changes no wire or store bytes.

### 7.2 What landed, by checklist step

| Step | Landed | Files |
|---|---|---|
| 1 Scaffold | yes | `hydrangea/Package.swift` (target, product, test target), root `Package.swift` (NucleicCore, NucleicApp, NucleicCoreTests, NucleicAppTests), `ProtocolExports.swift` re-export |
| 2 Process vocabulary | yes | `HydrangeaRuntime/Process/` |
| 3 Backend core | yes | `HydrangeaRuntime/Backend/`, `HydrangeaProtocol/SandboxMode.swift` |
| 4 Specs + bag | yes | `HydrangeaRuntime/{Specs,Workspace}/`, `Sources/NucleicCore/Runtime/NucleicRunExtensions.swift` |
| 5 Port protocols + DTOs | yes | `HydrangeaRuntime/Host/`, `HydrangeaTestSupport/{FakeRuntimeHost,RuntimePortContract}.swift` |
| 6 Nucleic adapters | yes (see [§7.4](#74-step-6-the-nucleic-adapters-and-the-composed-host)) | `Sources/NucleicCore/Runtime/*.swift` (one file per concern), `AppStore+Runtime.swift`, the edit-gate conformance in `ConflictCoordinator.swift`, the typealiases in `MCPApprovalServer.swift` |

Step 6 first landed its approvals slice (`extension ApprovalCoordinator: HydrangeaApprovalBroker`, whose
`ResolveOutcome` is now a typealias, and `NucleicApprovalPolicyAdapter`); the rest followed the same day.

### 7.3 Deviations from the sketches above

- **`RunSpec`/`ResumeSpec.init` take `extensions:` with no default.** The app's legacy-label
  initializer defaults every product label, so a defaulted `extensions:` would make any call that
  passes neither ambiguous. SDK callers pass `RunExtensions()`; app callers are unchanged.
- **`extensions` is the specs' only `var`.** Everything else stays `let`, as before.
- **`RunExtensions` gained `contains(_:)`, `count` and `isEmpty`.** The app bag sets a key only
  when its value is not the default, so `contains` answers "was this field set", which the compat
  tests use to enumerate keys.
- **The legacy accessors live on one app protocol,** `NucleicRunExtensionReading`, adopted by both
  specs. A side effect: `ResumeSpec` now also answers `isUnattendedOrchestraRun`.
- **The resume helpers keep their per-backend subsets.** §5 step 4 asked for a test that the
  `runSpec(resuming:)` helpers "carry every extension". They never did: Codex app-server, Codex
  exec and ACP carry the nine Orchestra fields, mesh messaging and MCP; Grok build adds the monitor
  sink; only Claude carries all sixteen. `RunSpecCompatTests` pins each helper's current set, so a
  dropped key fails and the existing behavior does not change.
- **Workspace port:** `launch(_:in:as:)` takes a `WorkspaceUser?` instead of a `(uid:gid:)` tuple;
  `release(_:attachment:)` takes the `WorkspaceRunAttachment` that `attachRun` returned (the sketch
  said the token is passed to `release` but gave `release` no parameter for it).
  `WorkspaceExitDiagnosis` is `running`/`probeUnanswered`/`oomKills` plus a two-field
  `WorkspaceResourceSample`; that is all `BackendDiagnostics` reads.
- **Supervision:** `supervise` is `async` like every other effectful requirement.
- **Observations:** `ShellObservation` carries the shell event's wire JSON. Typing it is left to
  the item that moves the shell-event schema.
- **`ContainerSpec` doc comments** no longer name app types; the constants and behavior are
  unchanged. Its CPU/memory defaults are `ContainerSpec.defaultCPUs`/`defaultMemoryGiB` (both 4),
  pinned equal to `ContainerServiceSettings` by `ContainerSpecDefaultsTests`.
- **L-ROOT could not run.** NucleicCore does not build on Linux at `cd8a449c3`, independent of
  A1: `MacVM/MacVMEngine+QuietNotifications.swift` imports `os` and extends the excluded
  `MacVMEngine` but is missing from the root manifest's Linux/Windows exclude list, and once that is
  excluded, `MCP/Client/MCPHTTPTransport.swift` calls `URLSession.bytes`, which corelibs Foundation
  lacks. Neither was fixed here; the macOS build is the NucleicCore compile gate for A1.


### 7.4 Step 6: the Nucleic adapters and the composed host

All six concerns now have a Nucleic implementation, composed into `NucleicRuntimeHost`. No backend
reads any of it yet (A2 swaps them in, one concern at a time), so nothing about a running session
changed. Each adapter is a view over the service the app already runs.

| Concern | Adapter | Wraps |
|---|---|---|
| Approvals | `ApprovalCoordinator: HydrangeaApprovalBroker`; `NucleicApprovalBrokers` | One fresh coordinator per session, created on first use (today's one per backend instance); `discard(_:)` when the session ends |
| Approval policy | `NucleicApprovalPolicyAdapter` | `RiskClassifier.classify`, `NucleicApprovalPolicy.requiresExplicitUserDecision` |
| Credentials | `NucleicCredentialPort` (`Sources` struct of closures) | `ClaudeCredentialBroker` (`freshAccessToken`, `prepare(container:)`) and `CodexAuthFile.currentSubscriptionPlanType`. `agentEnvironment` builds exactly the `CLAUDE_CODE_OAUTH_TOKEN` merge that `SessionController.preparedContainerSpec` and the Claude host launch do; API keys and the Codex/Grok homes stay in `SessionController` until A2. The mesh's `HydrangeaCredentialDelegate` lands and seals the same `CredentialKind`s; the port is the consuming half and does not call the delegate |
| Workspace exec | `NucleicWorkspaceExec` | `ProcessHost.launch` for `.host`; `ContainerControlPlane.bringUp`, `ContainerManager.exec`, `registerContainerAttachedRun`/`unregisterContainerAttachedRun` (macOS), `finished(name:)` and `diagnoseContainerKill` for `.container` |
| Tool endpoint | `NucleicToolEndpoint` (actor) | `ApprovalServerRegistry` and `MCPApprovalServer`: shared control containers join the registry's server, any other run gets a server of its own that `release` stops |
| Supervision | `NucleicProcessSupervision` | `ProcessStallMonitor` (host CPU/IO samplers for host children, output-idle for guest handles) and the handle's `terminate`/`terminateTree`/`interruptThenKill` |
| Edit gate | `extension ConflictCoordinator: HydrangeaEditGatePort` | `arbitrate`, `arbitrateShellWrites`, `checkProjectScope`, `observeGitOp`/`GhOp`/`Command`/`ShellEvents`, with the backends' own denial texts |
| Composition | `NucleicRuntimeHost` | A struct of references, so a lease taken through one read of `toolEndpoint` is released through another |

**Where it is built.** `AppStore.init` makes one (`AppStore.makeRuntimeHost`, `AppStore+Runtime.swift`)
and holds it as `runtimeHost`, from the container manager, Claude broker, Codex plan provider and
conflict coordinator it was handed: the same instances the backend factory gives each backend. That is
one construction for both entry points: `NucleicApp.swift` and `NucleicHeadless.makeStore` (and so
`nucleicd`) both build an `AppStore`. The step-6 sketch said to build it in those two files next to the
factory; neither needed an edit.

**Deviations and assumptions.**

- **The host's `ApprovalServerRegistry` is its own.** `AppStore` is not handed the registry that the
  app and the headless entry point each build for their backend factory, so the composed host gets a
  fresh, unbound one (it binds nothing until a lease asks). A2 must pass the factory's shared registry
  into `makeRuntimeHost(approvalServers:)`, so that backends and the host share one server per control
  container; a second registry on the same container would fight over its single relayed socket.
- **The lease serves the native gates only.** `lease` registers the permission prompt (`approve`), the
  pre-tool-use gate and the shell-event report from the callbacks, and `tools` advertises only what is
  served (`approve`). The platform and product tools are still registered by the backends; A2's
  `NucleicPlatformTools` moves them behind this endpoint, and `tools` then lists them.
- **No `NucleicEditGate` type.** The coordinator conforms to the port directly, which is where the
  mapping from `ArbitrationOutcome`/`ShellWriteClearance`/`ProjectMisrouteMatch` lives. `.wait` is never
  produced: real contention parks inside `arbitrate`, as it does for the backends today.
- **`attachRun` learns the session from `prepare`.** The port's `attachRun` carries no session id, but
  the manager's registration needs one, so `prepare` records it in the workspace's instrumentation env
  under a private key that `launch` strips before spawning. A cleaner fix (a session on
  `PreparedWorkspace`) is an SDK change for A2.
- **Spawn-boundary watchdogs stay in the backends.** `prepare` is a plain `bringUp`; the Claude
  backend's phase watchdog and `ContainerTurnActivityPublisher` are backend concerns until A2.
- **Container-stall sampling is not on the supervision port.** `supervise` samples host children from
  the process table and guest handles by output-idle only; the container resource sampler the backend
  adds for scratch-container execs moves with the platform-tool runtime.
- **`ShellObservation`'s wire shape.** `ShellReportCall.observation` / `ShellObservation.shellReportCall()`
  (`Runtime/NucleicShellObservation.swift`) are exact inverses over every kind `parseShellBatch` produces,
  with the batch envelope fields riding on each event.
- **The DTO typealiases.** `MCPApprovalServer.ApprovalCall`, `Reply`, `PreToolUseCall` and
  `PreToolUseDecision` are typealiases of `PermissionPromptCall`, `PermissionPromptReply`,
  `PreToolUseCall` and `PreToolUseDecision`; their MCP and hook-program encodings (`wireJSON()`) are app
  extensions in `Runtime/NucleicApprovalWire.swift`.

**Contract.** `RuntimePortContract` gained `checkCredentials`, `checkWorkspaceExec`,
`checkToolEndpoint`, `checkProcessSupervision`, `checkEditGate` and `checkRuntimeHost`, plus
`ContractProcessHandle` (a silent process that exits only when signalled), all additive. They run
against `FakeRuntimeHost`'s concerns on Linux (`RuntimeFakeContractTests`) and against every Nucleic
adapter and the composed host on Darwin (`NucleicRuntimeHostContractTests`, which also leases a real
`MCPApprovalServer` on loopback and drives `approve`, `/pre-tool-use` and `/shell-event` over HTTP, and
runs a real process through the host workspace). The unix-socket leg (a container's relayed control
socket) needs a container engine and is not covered here.

**Validation (2026-10-09).** Darwin (macOS VM, local-disk copy, taken while A4's new `AgentEvent`
kinds were still being threaded through the app's exhaustive switches, so those switches and A4's
Claude emission site were patched or reverted in the copy only): `swift build --build-tests`,
`NUCLEIC_CHANNEL=dev swift build --product nucleic-local`, and `swift test --skip-build --filter
'NucleicRuntimeHostContract|AppStoreRuntimeHost|RunSpecCompat|Approval|ConflictCoordinator|MCPApproval|ProcessStall|ClaudeCodeBackend'`
all pass; the 23 new runtime-host tests pass. Linux: `swift build --build-tests` for `hydrangea/` and
`swift test --no-parallel --filter HydrangeaRuntime` (39 tests). Purity unchanged at 178 hits / 8
unclassified, none under `HydrangeaRuntime/` or `RuntimePortContract.swift`.
