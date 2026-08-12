# Nucleic — Grok Build Adapter

Implementation notes for **Grok Build** (xAI's terminal coding agent) as a first-class
`AgentBackend` alongside Claude Code and Codex.

**Status:** shipped; doc updated 2026-08-07. The adapter is live for both host and containerized
runs; §§2, 4, 5 are the original plan and are kept for the reasoning, annotated with what actually
landed. §6 is authoritative for current behavior.

**Confidence key:** ✅ documented/stable · 🟡 observed/SDK-derived, pin before shipping ·
🔴 inferred, **a live-capture spike must record a real sample** (the M0 methodology —
see [M0_RESULTS](M0_RESULTS.md)). Every 🔴 below has since been settled against the real CLI
(§6.1) — read the remaining marks as version-drift risk, not as unbuilt work.

---

> ## ⚑ Update (2026-08-04): first-class headless backend
>
> Grok now uses its dedicated headless interface:
>
> - Invocation: `grok -p <prompt> --output-format streaming-json`.
> - Reasoning: the selected level is sent as `--reasoning-effort <level>`.
> - Resume: later turns use `--resume <session-id>` (and `--fork-session` when requested).
> - Approvals: a generated, per-turn `PreToolUse` hook blocks on Nucleic's ordinary approval
>   coordinator, preserving the same policy, conflict-locking, and UI flow as other backends.
> - Routing: `BackendID.grok` is constructed directly as `GrokBuildBackend`; Grok is no longer an
>   `ACPAgent` profile or routed through the generic `ACPBackend`.
>
> Older ACP notes below are retained as historical context; this update is authoritative.

---

## 0. Verdict — clean fit

The codebase was designed for this. There is a documented
[`AgentBackend`](../Sources/NucleicCore/Backend.swift) protocol, a `BackendID` enum that already
anticipates multiple agents (when this was written: `claudeCode`/`codex`/`codexExec`; today nine
cases — `claudeCode`, `codex`, `codexExec`, `grok`, `opencode`, `openclaw`, `hermes`,
`cursorAgent`, `acp` — see
[CoreIdentifiers.swift](../Sources/NucleicProtocol/CoreIdentifiers.swift)), a
per-session `BackendFactory` seam in `AppStore`, per-project `defaultBackend`
([Project.swift](../Sources/NucleicCore/Project.swift)), and an [ADAPTERS](ADAPTERS.md) doc whose
thesis is "wildly different wire formats converge by design." Codex was, when this was written,
stubbed in the enum and Settings as "coming soon"; Grok followed the same paved path. (Both have
since shipped: `CodexAppServerBackend` and `CodexExecBackend` are real backends, as is
`GrokBuildBackend`.)

Grok Build is unusually convenient because it deliberately mirrors Claude Code's CLI surface
(`grok -p --output-format streaming-json`, `--permission-mode default|plan|acceptEdits|…`, MCP
servers, PreToolUse hooks, reads `CLAUDE.md` natively, `--session` resume). The *shape* of the
integration is therefore nearly identical to [`ClaudeCodeBackend`](../Sources/NucleicCore/Claude/ClaudeCodeBackend.swift).
The differences are in the wire details — and those details are the validation backlog (§2).

The net-new code is small and localized: **one stream decoder + one backend actor + one approval
endpoint + UI/catalog/factory glue.** The hard infrastructure (process host, approval suspension,
conflict locks, containers, sync, persistence, transcripts) is backend-agnostic and reused
unchanged.

---

## 1. What Grok Build provides (confirmed from xAI + community docs)

- ✅ Headless: `grok -p "<prompt>" --output-format streaming-json` — runs once, prints, exits
  nonzero on refusal/tool failure.
- ✅ Permission modes: `--permission-mode {default, dontAsk, acceptEdits, bypassPermissions,
  plan}` — the same vocabulary as Claude Code; `[ui] permission_mode = ask|always-approve` in
  `~/.grok/config.toml` for persistent use.
- ✅ **PreToolUse hooks** (`.grok/hooks/pre_tool.sh`, `.grok/hooks.json`): execute at agent
  lifecycle events, **receive event JSON on stdin and return JSON on stdout, and can block/deny**
  a tool call — even when auto-approve is on. This is the interactive-approval seam.
- ✅ Tool-gating order: PreToolUse hooks → policy rules (deny > ask > allow) → built-in fast
  paths → prompt policy.
- ✅ MCP server support (`/mcps`, config) so the agent can call internal APIs, not just shell.
- ✅ Auth: `XAI_API_KEY=xai-…` env, or `grok auth login` (browser OAuth for SuperGrok); config
  under `~/.grok` (`config.toml`).
- ✅ Resume: conversations persist; `--session latest` / `--session <id>`.
- ✅ Reads existing `CLAUDE.md` (and `AGENTS.md`) project context natively — migration-friendly.
- 🟡 streaming-json event vocab is **xAI's own**, observed as `session.start`, `model.thinking`,
  `tool.call`, `tool.result`, `model.message`, `session.end` — **not** Anthropic's
  `{"type":"assistant","message":{content:[…]}}` envelope. Exact per-event fields must be pinned.

Sources (captured 2026-06-20): xAI "Introducing Grok Build", Mervin Praison "Grok Build CLI",
aimadetools "Grok Build Complete Guide", ContentBuffer "Headless Agentic Coding", xAI Enterprise
Docs.

---

## 2. Validation backlog — **settled** (kept for the reasoning)

> All five were settled against the real CLI and are recorded in §6.1; items 1–4 by
> `grok --help` + live turns (2026-06-21), item 5 by the container seeding that has since shipped
> (§5 Phase 4). Nothing here is outstanding.

The same five unknowns that the M0 spike settled for Claude, restated for Grok:

1. **streaming-json line schemas** — the exact field names inside each event
   (`session.start`/`model.message`/`model.thinking`/`tool.call`/`tool.result`/`session.end`),
   tool-call id + input shape, file-change signal, token-usage and cost reporting, and whether
   partial/delta events exist (the equivalent of Claude's `--include-partial-messages`).
2. **PreToolUse hook wire contract** — the exact JSON Grok writes to the hook's **stdin**, and
   the exact JSON it expects back on **stdout** to allow / deny / (possibly) modify a tool call.
   *This is the single most important unknown.* It decides whether we get full interactive
   approvals (Tier A, §4) or fall back to a fixed policy (Tier B).
3. **stdin follow-ups** — whether headless `grok -p` accepts streamed follow-up user turns on
   stdin (Claude's `--input-format stream-json`) or is strictly single-shot-per-process. (Claude
   is run single-shot-per-turn today and resumed via `--resume`; Grok will likely use the same
   model regardless.)
4. **resume flag** — exact form (`--session <id>` vs `--resume`/`--continue`), and how the
   resumable session id surfaces in the stream (so we can capture it into
   `SessionStarted.backendSessionID`).
5. **sandbox auth seeding** — where `grok auth login` stores credentials under `~/.grok`, so a
   containerized run can export them (the Grok analog of Claude's Keychain → `.credentials.json`
   dance in [`SessionController.containerSpec`](../Sources/NucleicCore/SessionController.swift)).

**Deliverable of the spike:** golden native streams under `fixtures/grok/<version>/` (see §8) and
a §6 addendum here that retags each item ✅ with verbatim samples, plus the Tier A/B decision.

---

## 3. Architecture mapping

Everything converges on the same `AgentBackend` → `AgentEvent` stream →
`ApprovalCoordinator.await` seam. Grok has its own `GrokBuildBackend`:

| Concern | Codex app-server | Grok Build |
| --- | --- | --- |
| Invocation | `codex app-server` | `grok -p <prompt> --output-format streaming-json` |
| Transport | `JSONRPCConnection` | NDJSON stdout + local HTTP hook |
| Stream decode | `CodexAppServerDecoder` | `GrokStreamDecoder` → the same `AgentEvent` kinds |
| Approval bridge | `…/requestApproval` request | `PreToolUse` → `ApprovalCoordinator` |
| Approval reply | `{decision}` | `{decision:"allow"}` / `{decision:"deny",reason}` |
| Resume | `thread/resume {threadId}` | `--resume <session-id>` |
| Interrupt | `turn/interrupt {threadId,turnId}` | SIGINT, then kill if needed |
| Auth | inherited | `~/.grok` login or `XAI_API_KEY` / `GROK_CODE_XAI_API_KEY` |

**Reused unchanged:** [`ProcessHost`](../Sources/NucleicCore/ProcessHost.swift),
[`ApprovalCoordinator`](../Sources/NucleicCore/ApprovalCoordinator.swift), the HTTP host inside
[`MCPApprovalServer`](../Sources/NucleicCore/Claude/MCPApprovalServer.swift),
[`RiskClassifier`](../Sources/NucleicCore/RiskClassifier.swift),
[`ContainerManager`](../Sources/NucleicCore/Container), `WorktreeManager`, the conflict/lock
system, transcripts, sync, and persistence. The new code is the decoder, the backend actor, the
approval-callback endpoint, and the catalog/UI/factory glue.

---

## 4. The pivotal decision — approval tier

> **Shipped resolution: Tier A.** A generated, per-turn PreToolUse hook sends each tool decision
> to Nucleic's bearer-token-protected local endpoint and blocks until the ordinary approval
> coordinator resolves it. `bypassPermissions` avoids a second CLI prompt, while Grok continues
> to enforce deny rules and hooks.

This determined scope. The plan was to **target the interactive hook bridge (Tier A), with a
non-interactive fallback (Tier B) if the spike forced it.** Tier A landed; Tier B was never built
and there is no `BackendID.grokExec`.

- **Tier A — interactive (target).** A generated PreToolUse hook posts each gated tool call to
  Nucleic's existing per-session, bearer-token-gated local HTTP server. The handler suspends on
  `ApprovalCoordinator.await` (emitting `AgentEvent.approvalRequested`), and the hook script
  emits the allow/deny JSON Grok expects on stdout. This gives Grok sessions the *same* Mac/iPhone
  approval UX as Claude → `interactiveApprovals: true`. Feasible because Grok hooks are explicitly
  blocking and JSON-in/JSON-out (§1). Paired with `--permission-mode default`.
- **Tier B — non-interactive fallback.** If the hook contract cannot carry a synchronous human
  allow/deny, run Grok like [`CodexExecAdapter`](ADAPTERS.md): `ApprovalPolicy.fixed` rules +
  `--permission-mode acceptEdits`/`plan`, `interactiveApprovals: false`, fail-closed for anything
  unmatched. Lower fidelity but ships, and matches a path the protocol already models. Add a
  `BackendID.grokExec` if both tiers end up coexisting.

Everything downstream of `ApprovalCoordinator.await` is identical either way — the tier only
changes the plumbing that feeds it.

---

## 5. Phased implementation plan

### Phase 0 — Validation spike (de-risk before the adapter)
Mirror the proven M0 methodology. Install `grok`, authenticate, run real headless turns against a
throwaway repo. Extend [`nucleic-spike`](../Sources/nucleic-spike/Spike.swift) (or a `grok-spike`
target) to capture: a simple turn, a tool-approval turn, a multi-file-edit turn, an interrupt, and
a resume. Record golden native streams under `fixtures/grok/<version>/` and retag §2 with verbatim
samples. **Settle Tier A vs B here.**

### Phase 1 — Protocol & identifiers (tiny, backward-compatible)
- Add `case grok` (and `grokExec` if Tier B is needed) to
  [`BackendID`](../Sources/NucleicProtocol/CoreIdentifiers.swift). Persistence already round-trips
  `BackendID` by rawValue and falls back to `.claudeCode` on unknown
  ([GRDBMetadataStore](../Sources/NucleicCore/Persistence/GRDBMetadataStore.swift)), so old DBs and
  the iOS client tolerate the new case for free.
- `AgentEvent.backend` and the sync wire
  ([WireMessages](../Sources/NucleicProtocol/Sync/WireMessages.swift)) carry it automatically — the
  phone gets Grok-labeled sessions with no protocol change.

### Phase 2 — `GrokStreamDecoder`
- New `Sources/NucleicCore/Grok/GrokStreamDecoder.swift`, structurally like
  [`ClaudeStreamDecoder`](../Sources/NucleicCore/Claude/ClaudeStreamDecoder.swift) but decoding
  xAI's vocab → the existing `AgentEvent.Kind`s: `session.start`→`sessionStarted`,
  `model.message`→`assistantText`, `model.thinking`→`thinking`,
  `tool.call`→`toolCallStarted`/`toolCallCompleted` (+ synthesize `fileChange` from
  `write_file`/edit tools, à la `inferredFileChange`), `tool.result`→`toolResult`,
  `session.end`→`turnCompleted`/`runFinished` + `usage`.
- Lenient by contract: unknown lines → `.raw` (the CLI-drift early warning). Unit-tested against
  the Phase 0 fixtures (decode → assert exact `AgentEvent[]`).

### Phase 3 — `GrokBuildBackend`
- New `Sources/NucleicCore/Grok/GrokBuildBackend.swift`, an actor mirroring `ClaudeCodeBackend`:
  - `static let id = BackendID.grok`; `capabilities` set from spike findings
    (`interactiveApprovals` per Tier; `nativeResume: true`; `emitsFileChangeEvents` per schema;
    `sandboxModes` likely `[]` initially).
  - `Configuration` with `executable: "grok"`, read-only tool pre-allow, single-shot-per-turn
    stdin handling (the model Claude already uses).
  - Build args: `-p <prompt> --output-format streaming-json --permission-mode bypassPermissions`,
    plus `--model`, `--reasoning-effort`, and `--resume <id>` when selected. Reuse the same `ProcessHost`,
    stderr-tail, optional raw capture, and exit-synthesis logic.
  - **Approval endpoint (Tier A):** add a hook handler to `MCPApprovalServer` that accepts Grok's
    hook POST and returns its allow/deny JSON, suspending on `ApprovalCoordinator` exactly like
    `handleApprovalCall`. Generate the `.grok/hooks` script + config at run start, pointed at
    `http://127.0.0.1:<port>` with the per-session bearer token (and the VM gateway host for
    containerized runs, mirroring the Claude path).
  - Reuse the same `ConflictCoordinator` arbitration in the approval path so Grok sessions
    participate in the lock system + Nucleic Control autoship just like Claude.

### Phase 4 — Auth & env
- **Host-spawned (default):** Grok auth is inherited naturally — host `~/.grok` login or
  `XAI_API_KEY` in the environment. Add a blank-key guard symmetric to the existing
  `ANTHROPIC_API_KEY` purge in [`NucleicApp` init](../Sources/NucleicApp/NucleicApp.swift) only if
  the spike shows a blank `XAI_API_KEY` causes the same 401-preference problem.
- **Sandboxed — ✅ shipped** (was "defer for v1"; the follow-up landed). The generalization went
  in as planned: [`SessionController`](../Sources/NucleicCore/SessionController.swift) seeds the
  agent home from the host's `.grok` for a `.grok` session (skipping `sessions`/`logs`, and
  `skills`/`plugins` unless externally allowed) via the same `seedAgentHome` the other backends
  use; [`ContainerManager`](../Sources/NucleicCore/Container/ContainerManager.swift) maps `.grok`
  to its own `xaiControlContainerName` control container; and `GrokBuildBackend` brings the
  container up through `ContainerControlPlane` so the PreToolUse hook reaches the approval server
  over the relayed vsock socket instead of loopback. Settings' per-agent auth model
  ([`ControlAuthMode`](../Sources/NucleicCore/Project.swift)) covers it.

### Phase 5 — Backend-aware model catalog
- [`ModelCatalog`](../Sources/NucleicApp/ModelCatalog.swift) is Claude-only and global. Refactor
  to key models/efforts/context-windows by `BackendID` (or add a parallel `GrokModelCatalog`):
  a single `grok-build` SKU with one "Auto" reasoning level. The home composer's model/effort pickers must
  switch catalogs based on the selected backend. Grok uses `--permission-mode` modes rather than
  Claude's `--effort`; the generic `RunSpec.effort`/`model` fields stay and each backend
  translates appropriately.

### Phase 6 — Wiring & UI
- **Factory dispatch:** change the
  [`backendFactory` closure](../Sources/NucleicApp/NucleicApp.swift) (and the AppStore call sites)
  to switch on `session.backend` → `ClaudeCodeBackend` or `GrokBuildBackend`. Today it ignores
  `session` and always returns Claude.
- **Agent picker:** `defaultBackend` exists on `Project` but has no selector yet. Add (a) a
  project-settings backend picker, and (b) ideally a per-chat agent picker in the home composer.
  `AppStore` already resolves `project.defaultBackend ?? .claudeCode` at session creation.
- **Settings:** replace the
  [Codex "coming soon" placeholder](../Sources/NucleicApp/SettingsView.swift) pattern with a real
  "Grok" section (default model, permission/auto mode, `XAI_API_KEY`/login status), mirroring the
  Claude section.
- **Branding:** the lavender-accent gating (Nucleic Control only) is orthogonal; Grok sessions
  render with the standard chrome plus a backend label/icon.

### Phase 7 — Testing
- **`fake-grok` stub:** add `Sources/fake-grok/` analog of
  [`FakeClaude`](../Sources/fake-claude/FakeClaude.swift) that replays fixture streams and honors
  hook callbacks, so backend tests run hermetically with no real `grok` binary (point
  `Configuration.executable` at it, as Claude tests do).
- Decoder unit tests (fixtures → `AgentEvent[]`), backend integration tests
  (run/approve/resume/interrupt), and an approval round-trip test asserting the exact hook-reply
  bytes Grok accepts. Build/test with `swift test`.

### Phase 8 — Quota
Shipped. Grok reports credit usage, so the indicator is live rather than gated off — see
[§6.2](#62-quota) for the endpoint and the polled shape.

---

## 6. Validated implementation

### 6.1 Implementation status

The Tier-A adapter is implemented against Grok 0.2.117's documented headless and hook surfaces;
the wiring, decoder, approval bridge, and tests are hermetic:

- **Phase 1 — identifiers.** `BackendID.grok` added (`forModel("grok-*") → .grok`); persistence,
  sync wire, and `StatusFeed`/`xAI` failover route it automatically.
- **Phase 2 — decoder.** [`GrokStreamDecoder`](../Sources/NucleicCore/Grok/GrokStreamDecoder.swift)
  maps native `thought`/`text`/`tool_call`/`tool_call_update`/`usage`/`end` records to
  `AgentEvent`s and preserves unknown records as `.raw`. Tests live in
  `Tests/NucleicCoreTests/GrokStreamDecoderTests.swift`.
  Two xAI additions to the ACP shape are consumed beyond the ACP fields: **`toolName`** on
  `tool_call`/`tool_call_update` names the call through
  [`GrokToolNames`](../Sources/NucleicCore/Grok/GrokToolNames.swift) (ACP `kind` only categorizes —
  MCP tool discovery and a code search are both `kind:"search"`), and **`rawOutput`** on
  `tool_call_update` supplies the result for tools that leave `content` empty. Both are
  fallbacks: an unrecognized `toolName` still resolves through the `kind` mapping, and `rawOutput`
  is read only when `content` yields no text.
- **Phase 3 — backend.** [`GrokBuildBackend`](../Sources/NucleicCore/Grok/GrokBuildBackend.swift),
  an actor mirroring `ClaudeCodeBackend`. **Tier A** approvals: a generated PreToolUse hook
  ([`GrokHookConfig`](../Sources/NucleicCore/Grok/GrokHookConfig.swift)) POSTs to the new
  `MCPApprovalServer` `/pre-tool-use` route, which suspends on the same `ApprovalCoordinator`. Joins
  the conflict-lock system like Claude. **Discovery is project-local `.grok/`** (✅ §1) — written
  into the worktree, git-excluded, restored/removed at teardown — NOT a CLI flag (an earlier
  `--hooks-config` guess made `grok` exit 2) and NOT a config-dir env (would relocate `~/.grok`
  and break auth).
- **Phase 4 — auth & containers.** Blank-`XAI_API_KEY` purge added to `NucleicApp` init. Container
  support is no longer deferred: `.grok` sessions seed a container agent home from the host `.grok`
  and run in their own control container, with the hook reaching the approval server over the
  vsock control plane (§5 Phase 4). Nucleic now also *originates* the login rather than only
  inheriting it — OAuth broker, signed-out detection, remote sign-in, mesh propagation, and the
  xAI API-key path are §6.3.
- **Phase 5 — catalog & effort.** `grok-4.5` and `grok-build` expose low/medium/high reasoning.
  The selected value is passed directly as `--reasoning-effort`; legacy Auto and Orchestra values
  resolve to high for CLI compatibility.
- **Phase 6 — wiring.** Factory dispatches `.grok → GrokBuildBackend`; Settings names Grok Build.
- **Phase 6.5 — the Nucleic MCP tool surface.** The hook is only the *approval* seam; it says
  nothing about what tools exist. `GrokBuildBackend` also calls the shared
  `ClaudeCodeBackend.registerNucleicTools` on both the container and host paths, so a Grok turn
  gets the same `nucleic_*` surface every other backend has — the knowledge quartet,
  `nucleic_ask_user`, `nucleic_review_plan`, `nucleic_monitor`, mesh messaging, `nucleic_worker`,
  and the host/VM/container execution tools. Advertisement is
  [`GrokMCPConfig`](../Sources/NucleicCore/Grok/GrokMCPConfig.swift): `grok` has **no MCP
  command-line flag**, so the only per-run route is a `[mcp_servers.nucleic]` entry in the
  worktree's `.grok/config.toml`. Unlike the hook, that is a *shared* file, so the entry is written
  inside sentinel markers — stripped and re-appended on generate (self-healing after a killed
  turn, since a duplicate table is a TOML parse error) and removed at teardown, leaving any config
  the user had untouched. Grok reports these calls to the hook under the qualified `server__tool`
  name (`nucleic__nucleic_knowledge_add`), which `concernsNucleicMCP` auto-allows because the
  handlers already gate themselves — otherwise every one would prompt twice.
  Note project MCP config, unlike project hooks, is **not** trust-gated: it loads with or without
  `GROK_FOLDER_TRUST=0` (verified against 0.2.117 with `grok inspect`).
- **Phase 7 — tests.** `fake-grok` stub replays a streaming-json fixture and performs the real
  `/pre-tool-use` round-trip; `FakeGrokContractTests` covers allow + deny end-to-end, plus an
  MCP round-trip in which the stub discovers the server from `.grok/config.toml` exactly as `grok`
  would and asserts `tools/list` offers the knowledge quartet. `GrokMCPConfigTests` covers the
  config file's blast radius on a worktree that already had one.
- **Phase 8 — quota.** Credit usage is polled and surfaced everywhere Claude's and Codex's are
  (§6.2).

**Resolved against the real CLI (`grok --help`, captured 2026-06-21):**
- **Invocation** — headless is `grok -p/--single "<prompt>"` (prints to stdout and exits);
  `--output-format streaming-json` ✅ (`plain|json|streaming-json`).
- **Resume** — `-r/--resume [<id>]` ✅ (the `--session` guess was wrong and would have been
  rejected; fixed).
- **Permission mode** — `--permission-mode` accepts `default|acceptEdits|auto|dontAsk|
  bypassPermissions|plan` ✅; Nucleic uses `bypassPermissions`, with PreToolUse remaining the
  human gate.
- **Effort** — `--reasoning-effort <effort>` is the canonical flag (with `--effort` retained by
  Grok as an alias). Nucleic always uses the canonical spelling.
- **Hook discovery** — project-local `.grok/` (no flag); verify with `grok inspect`.

**Upgrade discipline:** record the installed CLI version with fixtures and re-run decoder plus
fake-process contracts when Grok changes its native stream or hook schema.

### 6.2 Quota

Grok's native stream carries no quota record (its `usage` record is per-turn token counts), and
`GrokBuildBackend` owns a one-shot `grok -p` with no live JSON-RPC channel — so unlike Codex,
nothing can be *pushed*. Usage is therefore **polled like Claude's**, on the same
`AppStore.startQuotaPolling()` tick:

- **Source.** [`GrokUsageFetcher`](../Sources/NucleicCore/GrokUsageFetcher.swift) issues
  `GET {base}/billing?format=credits` with `Authorization: Bearer <token>`, where `base` is
  `https://cli-chat-proxy.grok.com/v1` (`GROK_CLI_CHAT_PROXY_BASE_URL` overrides). This is the
  endpoint behind grok's own `/usage` screen. The bearer token is read from `~/.grok/auth.json`
  (`GROK_HOME` relocates it) — a 0600 secret that is only ever sent as a header, never logged.
- **Model.** [`GrokUsage`](../Sources/NucleicProtocol/GrokUsage.swift): included-credit
  utilization for the billing period, its reset date, and the optional on-demand overage bucket
  (rendered only when the account actually has on-demand billing enabled).
- **Leniency.** The endpoint is grok-internal and unversioned, so `fromBillingResponse` accepts
  camelCase *and* snake_case, wrapped *and* bare payloads, numbers *and* numeric strings, derives
  the percentage from raw amounts when the server omits it, and returns `nil` when nothing is
  readable — a bad poll never displaces a good snapshot. `GrokUsageTests` locks each shape.
- **Surfaces.** `AppStore.grokUsage` → `DashboardSnapshot.grokUsage` → the macOS `GrokUsageCard`
  (dashboard + Settings ▸ Usage), the iOS `GrokQuotaCard`, the composer quota pill, and
  `IntelligenceRouter.Limits` (a spent credit pool excludes the `.grok` lane until it resets).

**Drift signal:** if the response shape changes, the card simply stops appearing rather than
showing a wrong number — check `fromBillingResponse` against a fresh `curl` of the endpoint.

### 6.3 Sign-in (2026-08-09)

Grok reached parity with Claude and Codex: Nucleic detects the signed-out state, brokers the
OAuth flow itself (no `grok login`, no terminal), persists the credential, can be driven from the
iPhone, and spreads the result across the credential mesh. Four defects closed at once — the
auth-error classifier didn't match Grok's message, the availability probe read `config.toml` (a
file that exists merely because `grok` *ran*) as proof of login, `login(forBackend:)` fell through
to `default: break` for `.grok`, and there was no `grok-auth` credential kind.

**The OAuth flow** ([`GrokOAuth`](../Sources/NucleicCore/Grok/GrokOAuth.swift)) is a byte-for-byte
copy of what the CLI itself performs — public-client Authorization-Code + PKCE (S256) against the
grok CLI's own client:

| | |
|---|---|
| issuer | `https://auth.x.ai` |
| authorize | `https://auth.x.ai/oauth2/authorize` |
| token | `https://auth.x.ai/oauth2/token` (`token_endpoint_auth_methods_supported` includes `none`) |
| client_id | `b1a00492-073a-47ea-816f-4c329264a828` |
| redirect | `http://127.0.0.1:<ephemeral>/callback` — **any** loopback port, RFC 8252 |
| extra query items | `state`, `nonce`, `referrer=grok-build` |
| scopes | `openid profile email offline_access grok-cli:access api:access conversations:read conversations:write workspaces:read workspaces:write` |

There is **no paste-code fallback** (x.ai publishes no console-redirect equivalent), so a device
that can't bind a loopback port fails the attempt with a clear message instead of degrading.

**`~/.grok/auth.json`** (0600, relocatable via `GROK_HOME`) is a map keyed by
`{issuer}::{client_id}` — `https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828`, exposed as
`GrokOAuth.scopeID` / `GrokCredentialFormat.xaiScopeID`. The older
`https://accounts.x.ai/sign-in` key in grok's own docs is the *legacy WebLogin scope*, which the
current CLI strips. Ground truth, probed against the CLI's own loader with throwaway tokens in an
isolated `GROK_HOME`:

- The entry deserializes into a 24-field Rust struct. Exactly four fields are **required** —
  `key`, `create_time`, `user_id`, `auth_mode` — and serde errors if any is absent. Everything
  else defaults, and unknown fields are tolerated.
- **`auth_mode` must be `oidc`.** Of the five variants (`grok | web_login | oidc | external |
  api_key`), only `oidc`/`external`/`api_key` are selectable; `grok`/`web_login` are filtered as
  legacy grok.com web sessions and the CLI behaves as signed out.
- `create_time` and `expires_at` must be **RFC 3339 strings**; an integer epoch is rejected.
- `oidc_issuer` + `oidc_client_id` gate refresh — without them the CLI logs
  `oidc try_refresh skipped: missing fields` and the credential simply dies at expiry.

[`GrokAuthFile`](../Sources/NucleicCore/Grok/GrokAuthFile.swift) therefore **merges rather than
replaces**: it parses any existing file, swaps only our scope's entry (preserving unknown fields
inside it), and leaves every foreign issuer entry alone, so an enterprise or OIDC entry survives a
Nucleic sign-in. Writes take grok's own `auth.json.lock` flock and land 0600 via
`SecretFile.restrictToOwner`. `expires_at` is the newest-wins freshness stamp. The
`NUCLEIC_DISABLE_LOGIN_SYNC=1` kill switch disables the whole persister, as it does for Codex.
The pure comparators live in `NucleicProtocol/Sync/CredentialFreshness.swift`
(`GrokCredentialFormat`) so the iOS `PhoneCredentialVault` reconciles by the same rules.

**Validate before persisting.** `GrokCredentialBroker` proves a freshly-exchanged token is live
(`GrokUsageFetcher.fetch`, the same `GET /billing?format=credits` §6.2 polls) before anything
touches disk; a 401/403 fails the sign-in with a message instead of writing a dud. The check is an
injectable `CredentialCheck` closure so tests exercise the flow without calling x.ai.

**Surfaces.** In-chat "Log in" on the Mac (`TranscriptRow.isAuthError` now matches Grok's
`Not signed in.` message); Settings ▸ Agents reports Connected from `~/.grok/auth.json`, never
`config.toml`; Settings ▸ Nucleic Control gains an "Authenticate Grok with: subscription / xAI API
key" picker backed by `XAIControlAPIKeyStore`; remote sign-in from the iPhone rides the existing
`agentLoginBegin`/`agentLoginCallback` verbs with no new capability bit
([REMOTE_AGENT_LOGIN.md](REMOTE_AGENT_LOGIN.md) §3); and the new `grok-auth` `CredentialKind`
lands to `~/.grok/auth.json` on runners and mirrors back, so one sign-in credentials the mesh and
"sign out on all devices" revokes it everywhere ([HYDRANGEA_RUNNER.md](HYDRANGEA_RUNNER.md) §6).

**API-key mode removes `auth.json`.** Grok's auth precedence is *per-model key → stored session
token → `XAI_API_KEY`*, so setting the env var is not enough: a stale session token would win.
When Nucleic Control's Grok mode is `apiKey`, `SessionController` adds `auth.json` to the seeding
skip list *and* deletes any container-side copy, then sets `XAI_API_KEY` from the store — exactly
what the Codex branch does for the same reason.

**Container token rotation.** Grok refreshes in the per-session container copy, which then
diverges from the host. `GrokAuthFile.copyIfNewer` provides the host→container push and
`SessionController.syncGrokLoginBack()` the post-turn write-back, mirroring Codex.

---

## 7. Effort & risk

- **Net-new code is small and localized:** one decoder, one backend actor, one approval endpoint,
  plus catalog/UI/factory glue. The hard infrastructure is reused untouched.
- **Backward/forward compatible:** the only protocol change is one enum case, which old DBs and
  the iOS client already tolerate.
- **Biggest risk was the PreToolUse hook contract (Tier A).** It carries a synchronous human
  decision, so Tier B was never needed.
- **Shipped shape:** all phases landed. The first PR was Phases 0–3 + 6–7 host-only behind the
  per-project backend picker; the Phase 4 container follow-up and Phase 8 quota have since shipped
  too, so Grok now runs host *and* containerized with the same approval, lock, and quota surfaces
  as Claude and Codex.

---

## 8. Fixtures harness

Planned as the same shape as [ADAPTERS §4](ADAPTERS.md) — a per-CLI-version directory of recorded
streams plus golden `AgentEvent[]` sidecars. **What actually landed is narrower:**

```
fixtures/grok/acp/
  01-simple-turn.jsonl
  02-file-change.jsonl
```

- `Tests/NucleicCoreTests/GrokACPDecoderTests.swift` reads those two files (`fixture(_:)` resolves
  `fixtures/grok/acp/<name>`) and asserts the decoded kinds and payloads. There are no
  `.events.json` sidecars, no version-stamped directory, and no `hook-call.json` /
  `hook-reply.json`.
- The **shipping** streaming-json path is covered without fixture files:
  `GrokStreamDecoderTests.swift` feeds `GrokStreamDecoder` inline NDJSON literals, and
  `FakeGrokContractTests.swift` drives the whole backend — real process I/O, session capture, and
  the blocking PreToolUse approval bridge — against the `fake-grok` CLI.

The intent still holds: decode a recorded native stream → assert exact event equality, and for
approvals assert the reply bytes the CLI accepts. Re-recording on a CLI upgrade remains the
protocol-drift regression signal; only the on-disk layout above is authoritative today.
