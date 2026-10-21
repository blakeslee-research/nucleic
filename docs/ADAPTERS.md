# Nucleic — Backend Adapter Internals (v0)

Message-by-message design for the production adapters that implement `AgentBackend`
([BACKEND_PROTOCOL](BACKEND_PROTOCOL.md)). There are **five**, behind nine `BackendID` cases:

| § | Adapter | Wire |
| --- | --- | --- |
| §1 | `ClaudeCodeBackend` | stream-json stdout + an in-process MCP approval server |
| §2 | `CodexAppServerBackend` | JSON-RPC 2.0 over stdio (duplex) |
| §3 | `CodexExecBackend` | `codex exec --json` JSONL, unattended fallback |
| [GROK_ADAPTER](GROK_ADAPTER.md) | `GrokBuildBackend` | `grok -p` streaming-json + an HTTP `PreToolUse` hook |
| §5 | `ACPBackend` | Agent Client Protocol — opencode / openclaw / hermes / cursorAgent / custom |

This is the deepest layer; everything here is adapter-private and absorbs CLI churn.

**Confidence key:** ✅ documented/stable · 🟡 observed/SDK-derived, pin before shipping ·
🔴 inferred, needs a real sample. All five adapters ship and are live-validated; the residual
🟡 marks are **drift risk on the next CLI upgrade**, not unbuilt work. Read them as "re-record
the fixture when the version moves," not as a validation backlog.

> **Source-validation pass (2026-06-11).** Most former 🔴/🟡 items are now resolved against
> primary sources and retagged ✅ inline. Key resolutions:
> - **Claude permission tool wire contract** — CONFIRMED from the official Claude Code SDK docs
>   ("Custom permission prompt tool", archived 2025-05-31) + the shipping
>   `@anthropic-ai/claude-agent-sdk` `sdk.d.ts` (`PermissionResult`): input `{tool_name, input,
>   tool_use_id?}` (snake_case), return a **JSON-stringified** `{behavior,…}` in an MCP text
>   block. `behavior`/`message`/`updatedInput` — *not* `decision`/`reason`.
> - **Codex app-server** — CONFIRMED verbatim from `openai/codex` source
>   (`codex-rs/app-server-protocol/src/protocol/`, commit `7a19b14`): real methods are
>   `thread/start`, `turn/start`, `turn/interrupt`, `thread/resume` (not `newThread`/`startTurn`)
>   and the v2 approval decision enum is `accept`/`acceptForSession`/`decline`/`cancel`.
> - **Codex exec** — CONFIRMED from `codex-rs/exec/src/exec_events.rs` (rust-v0.139.0): the
>   exec JSONL surface is **snake_case** and distinct from app-server's camelCase.
>
> The genuinely residual unknowns (need a live capture, not docs) are listed per adapter in
> §1.6, §2.8, and §3. §1.6 and §2.8 were since closed by live captures committed under
> `fixtures/claude/2.1.167/`, `fixtures/codex-appserver/{0.141.0,0.146.0}/`, and
> `fixtures/codex-exec/0.141.0/`; §3's fail-closed-approval path is the one still uncaptured
> (the exec fixture set is a single happy-path turn).

---

## 0. Shared infrastructure

### 0.1 ProcessHost contract

Every adapter spawns through `ProcessHost` (RUNTIME §3):

```swift
struct ProcessSpec { let executable: String; let args: [String]; let cwd: String
                     let env: [String:String]; let stdinMode: StdinMode }   // .pipe | .closed
protocol ProcessHandle: Sendable {
    var stdoutLines: AsyncThrowingStream<Data, Error> { get }   // NDJSON, one line per element
    var stderrLines: AsyncThrowingStream<Data, Error> { get }
    func writeLine(_ data: Data) async throws                   // appends '\n'
    func sendSignal(_ sig: Int32)                               // SIGINT / SIGTERM
    func wait() async -> Int32                                  // exit code
}
```

- **Line framing:** a buffered reader splits on `\n`, holding partial trailing bytes across
  reads (NDJSON messages can exceed a pipe-read). Lines are UTF-8 `Data`, decoded leniently.
- **Buffering:** child stdio is line-buffered; we never block the writer waiting on the reader
  (BACKEND_PROTOCOL note 7).

### 0.2 JSON-RPC client (Codex)

A small JSON-RPC 2.0 layer over `ProcessHandle` stdio:
- outbound **requests** correlated by `id` → `await`ed continuations;
- inbound **notifications** (no `id`) → event stream;
- inbound **server→client requests** (have `id` + `method`) → dispatched to handlers that must
  reply with a result keyed by the same `id`. **Approvals arrive this way.**

### 0.3 Lenient decoding

Every decoder tolerates unknown fields and unknown enum cases (→ `AgentEvent.raw`). No adapter
ever traps on an unrecognized native message; it logs + passes through.

### 0.4 `seq`

Adapters emit events in arrival order with a provisional local index; the **canonical `seq` is
assigned by `TranscriptWriter`** at append (RUNTIME §2.1). Adapters do not persist `seq`.

---

## 1. ClaudeCodeAdapter

### 1.1 Invocation ✅(flags) 🟡(exact combo)

```
claude
  -p
  --output-format stream-json
  --input-format  stream-json
  --verbose
  [--include-partial-messages]                  # when verbosity == .full
  --permission-prompt-tool mcp__nucleic__approve
  --mcp-config <generated.json>                 # registers our in-process server
  [--model <id>] [--append-system-prompt <s>]
  [--add-dir <path> ...]
  [--resume <backendSessionID> [--fork-session]]
cwd = worktree.path
stdin = open pipe (NDJSON user messages)
```

✅ The SDK option name is `permissionPromptToolName`; the CLI flag is `--permission-prompt-tool`.
✅ **Eval order** (official docs): `settings.json` / `--allowedTools` / `--disallowedTools` are
checked **before** the permission tool is invoked. Optimization: pre-allow cheap read-only tools
(`Read`/`Glob`/`Grep`) via `--allowedTools` so they never round-trip through our MCP server — the
`approve` tool only fires for genuinely gated actions.

### 1.2 In-process MCP approval server — the bridge ✅(contract) 🟡(transport choice)

The cleverest piece. Claude must call *our* code when a tool is gated, and that call must block
until a human (Mac or iPhone) answers. We do this with a **localhost HTTP MCP server hosted
inside the app**, registered via `--mcp-config`:

```jsonc
// generated.json
{
  "mcpServers": {
    "nucleic": {
      "type": "http",
      "url": "http://127.0.0.1:<ephemeralPort>/mcp",
      "headers": { "Authorization": "Bearer <perSessionToken>" }
    }
  }
}
```

- Bound to `127.0.0.1`, ephemeral port, **per-session bearer token** so only this `claude`
  process can call it. One server may serve all sessions, keyed by token → `SessionID`.
- Implements minimal MCP: `initialize`, `tools/list` (advertises one tool `approve`),
  `tools/call`.
- ✅ `approve` **input** schema (CONFIRMED — fields are snake_case on the wire):

```jsonc
{ "tool_name": "Bash", "input": { "command": "rm -rf build/" }, "tool_use_id": "toolu_…" }
// tool_use_id is optional; there is NO "description" field (earlier guess was wrong)
```

- Handler flow:

```
tools/call(approve, {tool_name, input, tool_use_id?}) arrives
  → look up SessionID from bearer token
  → consult always_rule (RUNTIME §5): match? return mapped allow immediately, no human
  → else: ApprovalCoordinator.await(ApprovalRequest)   // SUSPENDS the HTTP response
         (this is what emits AgentEvent.approvalRequested into the pipeline)
  → on resolve(Decision): map → reply text content (below), return tools/call result
```

- ✅ `approve` **return** (CONFIRMED): a normal MCP `CallToolResult` with **one text content
  block** whose `text` is the **JSON-stringified** decision object:

```jsonc
// the MCP result envelope:
{ "content": [ { "type": "text", "text": "<JSON-stringified object below>" } ] }

// allow — updatedInput is expected even when unchanged (echo the original input back):
{ "behavior": "allow", "updatedInput": { "command": "rm -rf build/" } }
// deny:
{ "behavior": "deny", "message": "Denied: publish not permitted" }
```

> ✅ **Resolved (was the top 🔴).** Keys are `behavior` (`"allow"`/`"deny"`), `message` on deny,
> `updatedInput` on allow — **not** `decision`/`reason`. The object must be JSON-stringified
> inside the text block. `updatedInput` is type-optional in the SDK `PermissionResult` but the
> docs direct you to always include it (echo the original if unmodified). Source: Claude Code
> SDK "Custom permission prompt tool" (archived 2025-05-31) + `@anthropic-ai/claude-agent-sdk`
> `sdk.d.ts`. The in-process `PermissionResult` also has `interrupt?`/`updatedPermissions?`/
> `toolUseID?`, but the MCP wire shape is the two cases above.

- **Cancel-run** maps to `behavior:deny` + `interrupt()` (§1.5).
- **Timeout/abandon:** if the session is killed while a call is suspended, the server returns
  `behavior:deny` so `claude` exits cleanly.

**User MCP servers** (distinct from the `nucleic` server above) ride the same `--mcp-config`
document and the same `approve` gate: bridged servers are listed as `/mcp/servers/<name>` virtual
entries, container-local servers as literal entries, and bridged tool names are pre-allowed via
`--allowedTools` so Claude's own permission layer never double-prompts on top of Nucleic's bridge
dispatch (`MCPApprovalServer.mcpConfigJSON`, `MCPApprovalServer.swift:1975-2009`). Full detail —
trust model, per-harness comparison, secrets, known limitations — in `MCP.md`.

### 1.3 stdin — prompts & follow-ups 🟡

Initial prompt and each follow-up turn are written as NDJSON user messages:

```jsonc
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Refactor the auth layer…"}]}}
```

(🟡 exact envelope — `{"type":"user","content":"…"}` vs. the nested `message.content` block
form — pin in M0.) `AgentInput.context` parts are rendered as additional text blocks with a
labeled prefix. We never feed `tool_result` on stdin — tools execute inside `claude` itself.

### 1.4 stdout — native → AgentEvent

Without `--include-partial-messages`, the canonical stream is **whole messages** (✅); with it,
additional `stream_event` partials interleave (🟡). The adapter handles both.

| Native line | Decode | → `AgentEvent.kind` |
| --- | --- | --- |
| `{"type":"system","subtype":"init","session_id":…}` | ✅ | `sessionStarted` (capture `session_id`, model, tools, cwd) |
| `{"type":"assistant","message":{content:[{type:"text",text}]}}` | ✅ | `assistantText(isPartial:false)` |
| …`content:[{type:"thinking",…}]` | 🟡 | `thinking` |
| …`content:[{type:"tool_use",id,name,input}]` | ✅ | `toolCallStarted` + `toolCallCompleted` |
| `{"type":"user","message":{content:[{type:"tool_result",tool_use_id,content,is_error}]}}` | ✅ | `toolResult` |
| `{"type":"stream_event","event":{type:"content_block_delta",delta:{type:"text_delta",text}}}` | 🟡 | `assistantText(isPartial:true)` |
| …`delta:{type:"input_json_delta",partial_json}` | 🟡 | `toolCallInputDelta` |
| `{"type":"system","subtype":"api_retry",…}` | 🟡 | `error(recoverable:true)` |
| `{"type":"result","result",usage,total_cost_usd,duration_ms,session_id}` | ✅ | `runFinished` + `usage` |

- **fileChange synthesis:** on `tool_use` for `Edit`/`Write`/`MultiEdit`/`NotebookEdit`, emit
  `fileChange` (path from input; `emitsFileChangeEvents=false` flags it inferred). Authoritative
  diff still comes from `WorktreeManager`.
- **Partial assembly:** `content_block_start(tool_use)` → accumulate `input_json_delta` →
  finalize on `content_block_stop` into `toolCallCompleted`.

### 1.5 resume / interrupt / shutdown

- **resume:** relaunch with `--resume <backendSessionID>` (+ `--fork-session` if
  `ResumeSpec.fork`); same stdin/stdout wiring; UI history already restored from our transcript.
- **interrupt:** `SIGINT` to the process; the stream closes; a final `result` may not arrive,
  so the adapter emits `runFinished(outcome:.interrupted)` itself.
- **shutdown:** close stdin, `SIGTERM`, await exit, tear down the MCP token.

### 1.6 Claude validation status (closed)
- ✅ **Resolved:** permission `approve` request + response schema (§1.2); `--mcp-config` accepts
  **both inline JSON strings and file paths**, and the `http` server entry with `headers`
  (Bearer) is the documented shape (`type:"http"`, `url`, `headers`); `sse` is deprecated.
- ✅ **Resolved by the M0 live capture (2026-06-12, claude 2.1.167 — see
  [M0_RESULTS](M0_RESULTS.md)):** stdin user-message envelope is the nested
  `{"type":"user","message":{role,content:[…]}}` form (§1.3); `thinking` block is
  `{type:"thinking",thinking,signature}`; `stream_event` partial shapes confirmed as tabled in
  §1.4; the `approve` call carries `tool_use_id` in practice; verbatim golden lines committed
  under `fixtures/claude/2.1.167/`.
- ⚠️ **New M0 findings:** (1) the adapter MUST pass `--permission-mode default` for interactive
  runs — a user-level `defaultMode:"auto"` auto-accepts edits *before* the permission tool is
  consulted; (2) CLI 2.1.167 emits unmodeled types passed through as `.raw`:
  `system/status`, `system/post_turn_summary`, `rate_limit_event`; (3) the child inherits the
  host's global plugins/MCP servers — consider `--strict-mcp-config`/curated `--settings` in M1.

---

## 2. CodexAppServerAdapter (default Codex path)

### 2.1 Why app-server

`codex exec` **cannot answer approvals** (fail-closed). Interactive approve/deny lives only in
`codex app-server`'s bidirectional JSON-RPC. So this is the default; `exec` is §3.

### 2.2 Process + framing ✅

```
codex app-server         # JSON-RPC 2.0 over stdio, newline-delimited (JSONL)
                         # "jsonrpc":"2.0" header is omitted on the wire; requests carry "id"
cwd / --cd = worktree.path ; model + sandbox via thread/turn params
```

✅ All method names, params, and enums below are **CONFIRMED verbatim** from `openai/codex`
source (`codex-rs/app-server-protocol/src/protocol/{common,v1,v2/*}.rs`, commit `7a19b14`). The
wire is **camelCase** (serde `rename_all="camelCase"`). The protocol has a current **v2**
(`thread/`,`turn/`,`item/`) surface and a deprecated **v1** surface; we target v2. You can
regenerate the exact schema for a pinned version: `codex app-server generate-ts` /
`generate-json-schema` (or read `codex-rs/app-server-protocol/schema/`).

### 2.3 Lifecycle ✅

```
→ initialize   {clientInfo:{name,title?,version}, capabilities?:{experimentalApi,…}}   (request)
← result       {userAgent, codexHome, platformFamily, platformOs}
→ initialized  (NOTIFICATION, no params)   ← REQUIRED before any other request
→ thread/start {model?, cwd?, approvalPolicy?, sandbox?|permissions?, ephemeral?, …}    (request)
← result       { thread: { id, sessionId, … } }            ← thread.id is the handle
   …also a thread/started notification
→ turn/start   { threadId, input:[UserInput], …per-turn overrides }                     (request)
← result       { turn: { id, … } }                         ← turn.id needed for interrupt/steer
←‹notifications›  thread/started · turn/started · item/* · turn/completed · thread/tokenUsage/updated
```

- `thread.id` → `SessionStarted.backendSessionID`. `turn.id` is needed for `turn/interrupt`
  and `turn/steer`.
- `UserInput` is `{type:"text",text,textElements?}` (also `image`/`localImage`/`skill`/`mention`).
- ⚠︎ Names you'd *expect* but that are **wrong/legacy**: `newThread`, `startTurn`,
  `sendUserTurn`, `sendUserMessage` are not current v2 methods.
- `turn/steer {threadId, input, expectedTurnId}` appends to an in-flight turn → sets
  `BackendCapabilities.followUpWhileRunning = true` for Codex.

### 2.4 Approvals — server→client requests ✅

The server *calls us*; we reply with the same JSON-RPC `id`. v2 methods (CONFIRMED):

| Inbound request `method` | → `AgentEvent` | Reply (result) |
| --- | --- | --- |
| `item/commandExecution/requestApproval` | `approvalRequested(risk: from command)` | `{ "decision": "accept" \| "acceptForSession" \| "decline" \| "cancel" }` |
| `item/fileChange/requestApproval` | `approvalRequested(risk:.write)` | same `decision` enum (accept/acceptForSession/decline/cancel) |
| `item/permissions/requestApproval` | `approvalRequested(risk:.unknown)` | **not** a `decision` — return `{ permissions:<granted subset>, scope:"turn"\|"session" }` |
| `mcpServer/elicitation/request` | surfaced as input/approval | elicitation response object |

`Decision` mapping (BACKEND_PROTOCOL §4.1): `.allow→"accept"`, `.allowAlways(.session)→
"acceptForSession"`, `.deny→"decline"`, `.cancelRun→"cancel"`.

- ✅ **Input rewrite:** the command enum *does* have `acceptWithExecpolicyAmendment` and
  `applyNetworkPolicyAmendment` struct variants — but these amend exec/network *policy*, not the
  command string. There is no arbitrary command-rewrite, so **`canModifyToolInput = false` for
  Codex** stands; the UI hides "edit & allow".
- ⚠︎ v1 (deprecated) path uses different camelCase methods `execCommandApproval`/
  `applyPatchApproval` with a `ReviewDecision` enum (`approved`/`approved_for_session`/`denied`/
  `abort`, snake_case). We do **not** use these — they only fire for legacy `sendUserTurn` turns.
- The handler suspends on `ApprovalCoordinator.await` exactly like Claude's — the two backends
  are identical above the adapter.

#### 2.4.1 Codex's own review layer is torn down for containerized runs ✅

Codex ships a **guardian** review layer (`features.guardian_approval` — *stable and ON by default*,
validated against codex-cli 0.146.0) that assesses actions including `mcp_tool_call` and can deny one
or demand a grant. Nucleic already gates every tool it exposes (`ApprovalCoordinator` + its own UI),
so for Nucleic's MCP tools that layer is pure interference — and it was **silently eating the platform
tools**: under `codex exec --ask-for-approval never` nothing can answer it, so `host_exec` / the VM
tools / `linux_container` came back as a bare `mcp_tool_call` with `status:"failed"` and no `result`
— a hazard badge and nothing else in the transcript, which the model reported to the user as the tool
not being "authorized".

`CodexGateOwnership` supplies the launch overrides, added in the **containerized** branch of both
Codex backends:

| Override | Why |
| --- | --- |
| `-c features.guardian_approval=false` | Nucleic is the only gate; matches the `approvalsReviewer:"user"` we already send per thread. |
| `-c mcp_servers.nucleic.default_tools_approval_mode="approve"` | Defaults to `auto`, which re-routes every call on our server through the approval layer *even with the guardian off*. Enum: `auto\|prompt\|writes\|approve`. |

Deliberately **not** applied to host runs: there Codex's native command/file approvals are not
interference, they *are* the seam Nucleic gates commands through, and the container is what makes
trusting our own gate reasonable in the first place.

`concernsNucleicMCP` is the belt-and-suspenders half — it auto-allows an approval concerning our
`nucleic` server. It matches nested payloads too, because a guardian permission request identifies
the call under `permissions[].mcpToolCall.{toolName,connectorName}` (snake_case in the core payloads)
rather than at the top level. A *bare* `nucleic` is accepted only under a server/connector key: this
project is itself named "nucleic", so matching a bare `name` could auto-allow an unrelated command
approval.

#### 2.4.2 The interaction tools are named in the developer instructions ✅

Registration alone is not availability. A containerized Codex run gets the full `nucleic_*` surface
(§2.4.1 wires it, `ClaudeCodeBackend.registerNucleicTools` registers it), so `nucleic_ask_user` was
in `tools/list`, pre-approved, and un-gated — and Codex still ended turns with a question written in
prose, which reaches nobody: the turn is over and nothing is waiting for a reply. Claude has
`AskUserQuestion` as a *native* tool with standing instructions behind it; Codex has only whatever
its tool list and our developer instructions say.

`CodexRuntimeEnvironment.interactionContract` closes that gap: the containerized contract now ends
with a paragraph stating that a question in the final message reaches nobody, and naming the tool
that actually blocks for an answer — `nucleic_ask_user`, plus `nucleic_review_plan` for plan
sign-off. The audience split matches the registration guard: a machine-spawned worker (marked by
`RunSpec.orchestraAskSupervisorHandler`) is *not* registered for `nucleic_ask_user` and is pointed at
`nucleic_ask_supervisor` instead, so the prompt never advertises a tool this run does not have.

Host (unsandboxed) Codex runs are unchanged and still have **no** Nucleic MCP surface at all, so they
have no question tool either — the standing "legacy host runs receive no Nucleic platform surface"
decision (`SessionController.environmentSystemPrompt`), not a Codex-specific gap. Grok's host branch
(`GrokACPBackend`, a loopback `MCPApprovalServer`) is the precedent if that is ever revisited.

#### 2.4.3 User MCP servers

Bridged (host) user servers are added as `-c mcp_servers.<name>.*` TOML overrides
(`CodexGateOwnership.mcpServerArgs`, `hydrangea/Plugins/HydrangeaPluginCodex/CodexGateOwnership.swift:68-75`),
each forced to `default_tools_approval_mode="approve"` so Codex's own approval prompt is skipped and
Nucleic's bridge (§ above) is the sole gate. Container-local user servers get the same TOML wiring
but are left on Codex's native approval path in `CodexAppServerBackend`, since a real interactive
approval channel exists there; under `codex exec` (no approval channel at all) they are pre-approved
the same way bridged servers are. See `MCP.md` for the full per-harness comparison, secrets handling,
and known limitations (including the `.claudeProject` trust gap and the harness-env key-folding
collision risk).

### 2.5 Item/event mapping ✅

Notifications are `{ "method": "...", "params": {...} }`; the per-item lifecycle is
`item/started → (deltas) → item/completed`.

| Notification | → `AgentEvent.kind` |
| --- | --- |
| `thread/started {threadId, thread}` | `sessionStarted` |
| `turn/started {threadId, turn}` | status only |
| `item/started`/`item/completed` `agentMessage {id,text}` | `assistantText` |
| `item/agentMessage/delta` | `assistantText(isPartial:true)` |
| `item/*` `reasoning {id,summary,content}` · `item/reasoning/textDelta` | `thinking` |
| `item/*` `commandExecution {command,cwd,status,aggregatedOutput?,exitCode?}` · `item/commandExecution/outputDelta` | `toolCallStarted` → `toolResult` (isError = exitCode≠0) |
| `item/*` `fileChange {changes:[{path,kind}],status}` · `item/fileChange/patchUpdated` | `fileChange` per change (native, authoritative) |
| `item/*` `mcpToolCall {server,tool,…}` | `toolCallStarted/Completed` + `toolResult` |
| `item/*` `webSearch {query}` | `toolCall*` name=web_search |
| `thread/tokenUsage/updated {tokenUsage:{total,last:{totalTokens,inputTokens,cachedInputTokens,outputTokens,reasoningOutputTokens}}}` | `usage` |
| `turn/completed {turn:{status}}` (status: completed/interrupted/failed) | `turnCompleted` |
| `turn/failed` / `error` | `error` |

- ✅ **Streaming deltas exist** (`item/agentMessage/delta`, `…/outputDelta`,
  `…/reasoning/textDelta`) → `BackendCapabilities.partialMessageStreaming = true` for Codex.
- ✅ **Token usage is a SEPARATE notification** (`thread/tokenUsage/updated`), *not* on
  `turn/completed` — different from exec (§3). Cost in dollars is not reported →
  `Usage.costUSD = nil`.

### 2.6 resume / interrupt / shutdown ✅

- **resume:** `thread/resume { threadId, path?, excludeTurns? }` → same shape as `thread/start`,
  returns the thread with `turns` populated. (`thread/fork` branches a new id; `thread/read`
  reads without resuming.)
- **Nucleic Control override:** every containerized `thread/resume` re-sends
  `sandbox:"danger-full-access"`, the current approval/reviewer settings, and Nucleic's developer
  instructions. This is not a reduction in isolation: the outer Control container is the sandbox,
  while Codex's inner bwrap/landlock sandbox cannot nest there. Reasserting it also repairs older
  rollouts that persisted `workspace-write` and would otherwise fail before running a command.
- **Model on resume:** `thread/resume` re-sends the session's current `model`, and `turn/start`
  restates it alongside `effort`. Codex persists the model in the rollout, so a resume that omits
  it runs whatever the thread was *created* with — which silently pinned the model when the user
  moved the in-session Intelligence rail (every follow-up turn is a resume, §2.6, and the rail
  writes `Session.model` → `RunSpec.model`). `effort` and `model` are both per-turn overrides
  ("this turn and subsequent turns"), so both are reasserted every turn.
- **interrupt:** `turn/interrupt { threadId, turnId }` → empty `{}` result; server then emits
  `turn/completed` with `status:"interrupted"`. Cleaner than a signal.
- **shutdown:** `SIGTERM` the process after closing the connection.

### 2.7 Edit gate — the `PreToolUse` hook ✅ (live-validated, codex-cli 0.146.0)

Codex's approval channel (§2.4) is **not** an edit gate, and treating it as one left every Codex edit
unlocked. Codex sends `item/fileChange/requestApproval` only when its approval policy doesn't already
allow the write; Nucleic runs it `on-request` with `sandbox: danger-full-access` inside a control
container (its bwrap sandbox can't nest there), so a patch in the writable roots was auto-applied
with no approval on the wire at all — and `codex exec` runs `--ask-for-approval never`, so it has no
approval channel to begin with. Meanwhile the *edit itself* is internal: `apply_patch` (the
`*** Update File:` envelope), which newer models invoke as `tools.apply_patch(…)` from inside a
code-mode `exec` isolate.

The gate is codex's Claude-Code-compatible **`PreToolUse` hook** — the analogue of Claude's
`canUseTool` (§1.2), and the one place where Codex can be told "not yet":

| Property | Behavior (verified against a live 0.146.0 turn) |
| --- | --- |
| When | **Synchronously before the tool runs**; codex waits for the hook, so a lock wait parks the tool call |
| Coverage | Top-level *and* nested code-mode tools — `tools.apply_patch(…)` fires it |
| Decisions honored | `permissionDecision: "deny"` (+ a non-empty reason) only; `allow`/`ask` are warned and ignored — deny-or-nothing, which is all a lock gate needs |
| Denial the model sees | `Script error: Command blocked by PreToolUse hook: <our reason>` — and the file is not written |
| Timeout | **Fails OPEN** (codex runs the tool), so the hook must answer inside its own shorter deadline |
| Payload | `{session_id, turn_id, cwd, hook_event_name, model, permission_mode, tool_name, tool_input, tool_use_id}` — golden capture at `fixtures/codex-appserver/0.146.0/02-pre-tool-use-hook.jsonl` |

`tool_name` normalizes onto Claude's vocabulary, which is what lets the lock logic be shared rather
than re-implemented: a patch arrives as `apply_patch` with the envelope in `tool_input.command`, and a
shell call arrives as **`Bash`** with the command line. Nucleic maps the first onto `arbitrate` (the
`Edit` path) and the second onto `arbitrateShellWrites` (HYDRASHELL §5.6) — see `CodexToolGate` and
LOCKING §4.6 for the semantics, trust model (a **root-owned** `/etc/codex/managed_config.toml`, so the
hook is `managed`/auto-trusted and the agent can't delete it), and failure posture (unwired → allow;
wired-but-unanswerable → deny).

### 2.8 Codex app-server validation status (closed; pin per version)
- ✅ **Resolved:** all method names, params, approval decision enums, event taxonomy, token
  usage, interrupt, resume — confirmed from source at commit `7a19b14`.
- 🟡 **Pin per version:** the schema is versioned and some methods are gated behind
  `capabilities.experimentalApi`; regenerate (`generate-json-schema`) against the pinned Codex
  release and keep a fixture. Capture one real run for verbatim byte-level confirmation.

> **Implementation status (v0, M3 — live-validated against codex-cli 0.141.0).** Built and
> tested in `hydrangea/Plugins/HydrangeaPluginCodex/`: `CodexJSONRPC` (transport), `CodexAppServerDecoder`
> (§2.5), `CodexDecisionMapping` (§2.4), `CodexAppServerBackend`, and the `CodexExecDecoder` /
> `CodexExecBackend` unattended fallback (§3). The factory routes `.codex` → app-server and
> `.codexExec` → exec; the model picker selects the backend (`BackendID.forModel`: `gpt-*` →
> Codex). Both Codex backends use the **per-turn process model** (`start` opens a thread; each
> `resume` re-spawns and `thread/resume`s by id) — `followUpWhileRunning = false`;
> persistent-connection `turn/steer` follow-ups are a later optimization. Item types are
> normalized onto Claude's tool vocabulary so the UI, `RiskClassifier`, and command summaries
> are shared.
>
> **Validated live** (against `/opt/homebrew/bin/codex` 0.141.0): the whole protocol was
> regenerated with `codex app-server generate-ts` and the wire shapes confirmed byte-for-byte —
> the `jsonrpc` header IS omitted on the wire; `initialize`/`thread.start`/`turn.start` param
> spelling; the `item/*` envelope is `{item, threadId, turnId}`; the v2 decision enum is
> `accept`/`acceptForSession`/`decline`/`cancel` (command + file change have dedicated response
> types; permissions returns `{permissions, scope}`); `PatchChangeKind` is a tagged object
> `{type, move_path}`; `UserInput.text` carries `text_elements`; there is no `turn/failed`
> (failure rides `turn/completed.turn.status="failed"` with `turn.error`); reasoning deltas are
> `item/reasoning/textDelta`·`summaryTextDelta`. A real turn + a real resume were driven
> end-to-end (agentMessage, `agentMessage/delta`, `tokenUsage`, `turn/completed`), and golden
> captures are committed at `fixtures/codex-appserver/0.141.0/` and `fixtures/codex-exec/0.141.0/`.
>
> **Nucleic Control parity** landed since: containers, the git/gh/command interceptor, `host_exec`
> and the Nucleic-owned MCP tools all run for Codex, and **conflict locks acquire** through the
> `PreToolUse` hook (§2.7) rather than the approval channel — which is what closed the gap this note
> used to describe (`item/fileChange/requestApproval` carries no path, only an `itemId`; that
> correlation exists and still runs, but as a second gate, because the approval itself almost never
> fires).
>
> **Not yet built (follow-ups)** — re-verified against source 2026-08-07, all three still open:
> persistent-connection `turn/steer` (only referenced in comments; `followUpWhileRunning = false`);
> auto-approve wiring for Codex (`Configuration.approvalPolicy` defaults to `"on-request"` and
> nothing constructs it otherwise); and the edit gate for **host** (unsandboxed) Codex runs —
> `registerPreToolUse` sits inside the `controlServer` branch, so a host run starts no control
> server and gets no hook, the same boundary the `git`/`gh` interceptors have (HYDRASHELL §1).

---

## 3. CodexExecAdapter (unattended fallback)

For `ApprovalPolicy.fixed`. No approval channel (`interactiveApprovals=false`).

```
codex exec --json [-o last.txt] [--output-schema schema.json] --sandbox <mode> \
  --ask-for-approval <never|untrusted|on-request> [-m <model>] [-C <worktree>]
# resume:  codex exec resume <SESSION_ID> | codex exec resume --last [--all]
```

For a Nucleic Control container the real launch uses Codex's
`--dangerously-bypass-approvals-and-sandbox` global flag instead of `--sandbox`: this is precisely
Codex's externally-sandboxed mode, and prevents a fresh or resumed exec from trying to create a
nested bwrap sandbox. `-C` is also passed as a global option so the same argv is valid for both
`exec` and `exec resume`. Nucleic's own MCP tools remain independently approval-gated by Nucleic.

> ✅ **Critical correction (CONFIRMED from `codex-rs/exec/src/exec_events.rs`, rust-v0.139.0):**
> the `codex exec` JSONL surface is **its own schema — snake_case — and is NOT the app-server
> v2 schema.** It needs a **separate decoder** from §2.5, not a shared one.

- ✅ Flag is `--json` (alias `--experimental-json`); "Print events to stdout as JSONL."
- ✅ Envelope `ThreadEvent` tagged by `"type"`: `thread.started {thread_id}`, `turn.started {}`,
  `turn.completed {usage}`, `turn.failed {error:{message}}`, `item.started/updated/completed
  {item}`, `error {message}`. **Note the dotted names** (`thread.started`) vs app-server's slash
  names (`thread/started`).
- ✅ `item` = `{ id, type, …}` snake_case: `agent_message {text}`, `reasoning {text}`,
  `command_execution {command, aggregated_output, exit_code?, status}`,
  `file_change {changes:[{path, kind:"add"|"delete"|"update"}], status}`, `mcp_tool_call {…}`,
  `web_search {query}`, `todo_list`, `error`.
- ✅ **Token usage is on `turn.completed.usage`** `{input_tokens, cached_input_tokens,
  output_tokens, reasoning_output_tokens}` — *inline*, unlike app-server's separate
  `thread/tokenUsage/updated` notification (§2.5).
- ✅ Approval flags: `--ask-for-approval` ∈ `untrusted|on-request|never` (`on-failure`
  deprecated); `--sandbox` ∈ `read-only|workspace-write|danger-full-access`. Rollout files at
  `~/.codex/sessions/YYYY/MM/DD/rollout-<ts>-<id>.jsonl` (suppressed by `--ephemeral`).
- A would-be approval fails closed → emit `toolResult(isError)` + `error(recoverable:false)` +
  UI banner (BACKEND_PROTOCOL §4.2). 🟡 The exact "fail-closed vs silently-skip" runtime path
  isn't quotable from source — capture one real run. `--json` is experimental → tolerate unknown
  `type`/fields and pin the version.

---

## 4. Validation fixtures harness

After the source-validation pass, the schemas are known; fixtures now exist to **lock byte-level
layout and detect drift**, not to discover the protocol. The M0 spike records, per pinned CLI
version, native streams + golden normalized output as adapter unit tests:

```
fixtures/claude/<version>/
  01-simple-turn.ndjson         + 01-simple-turn.events.json     (golden AgentEvent[])
  02-tool-approval.ndjson       + 02…events.json  + approval-call.json / reply.json
  03-partial-streaming.ndjson   + …
fixtures/codex-appserver/<version>/   01-turn.jsonrpc  02-approval.jsonrpc  03-file-change.jsonrpc
fixtures/codex-exec/<version>/        01-turn.jsonl    02-file-change.jsonl   # SEPARATE schema (§3)
```

- Codex needs **two** fixture sets — app-server (camelCase, slash methods) and exec (snake_case,
  dotted types) are different decoders.
- Each remaining 🟡 item (§1.6, §3) maps to a fixture that must exist before the adapter is
  "done"; the bulk that were 🔴 are already resolved from source.
- Adapter tests decode the recorded native stream → assert exact `AgentEvent[]` equality, and
  (for approvals) assert the reply bytes the CLI accepts.
- Re-recording on a CLI upgrade is the regression signal for protocol drift; for Codex, also
  re-run `codex app-server generate-json-schema` and diff.

---

## 5. Generic ACP agents

`ACPBackend` drives commands that implement Agent Client Protocol over newline-delimited JSON-RPC stdio. Built-in profiles cover OpenCode, OpenClaw, Hermes, and Cursor Agent. Grok is deliberately separate: its first-class `GrokBuildBackend` uses `grok -p` and streaming JSON so Nucleic can pass `--reasoning-effort` directly. Settings → Agents → Custom ACP agent adds a catch-all profile with an executable and shell-style argument field; arguments are split by Nucleic and passed directly, never evaluated by a shell.

OpenClaw is the one built-in profile that is not a self-contained harness. `openclaw acp` is a *bridge*: it speaks ACP over stdio but forwards each prompt over WebSocket to a running OpenClaw Gateway, which owns the model and the tools. Two consequences. First, a reachable Gateway is a prerequisite, and the Settings connection dot cannot see it — the probe only checks that `openclaw` is on `PATH` and that a Gateway token is present, so a green dot with a down Gateway still fails on the first turn. Second, the bridge never calls the client-side `fs/read_text_file`, `fs/write_text_file`, or `terminal/*` methods, so OpenClaw touches the working tree through its own tools rather than through Nucleic.

Headless runners configure the same profile with `NUCLEIC_ACP_EXECUTABLE` and `NUCLEIC_ACP_ARGUMENTS`. Generic executables run on the host unless a compiled profile explicitly declares that the binary is included in Nucleic’s sandbox image. The stable wire identity is `BackendID.acp`, and the model selector SKU is `acp-agent`.

**Where the code is.** One generic `public actor ACPBackend` serves every profile, and it still
lives at `hydrangea/Plugins/HydrangeaPluginACP/ACPBackend.swift` (formerly `Sources/NucleicCore/Grok/GrokACPBackend.swift`, a legacy filename from when ACP was
first explored as the Grok path). Grok does *not* use it (the file header says so at :13); Grok
runs `GrokBuildBackend`. Profiles are `ACPAgent` in `hydrangea/Plugins/HydrangeaPluginACP/ACPAgent.swift`.
Every ACP run is host-only today for a single mechanical reason: `ACPAgent.supportsContainerizedRuns`
defaults to `false` (:45) and no built-in profile overrides it (:66-103), so `SessionController`'s
containerization check never fires for them.

**User MCP servers over ACP** are advertised natively: `GrokACPBackend.mcpServers()`
(`hydrangea/Plugins/HydrangeaPluginACP/ACPBackend.swift`, through the kit's `MCPClientConfig.acpServers`) builds the `mcpServers` array passed on
`session/new`/`session/load` directly — HTTP entries as `{url, headers:[{name,value}]}`, stdio
entries as `{command, args, env:[{name,value}]}` — rather than through the `--mcp-config` /
TOML-override mechanisms Claude and Codex use. `GrokBuildBackend` (Grok's non-ACP, first-class path)
has no MCP flag at all and instead writes a marker-delimited block into the worktree's
`.grok/config.toml` (`GrokMCPConfig`). Both feed the same bridged/container-local split and the same
shared approval policy described in `MCP.md`.

---

## 6. Summary of cross-adapter symmetry

Despite wildly different wire formats, everything converges by design:

| Concern | Claude | Codex app-server | Codex exec (§3) | Grok (`-p`) | ACP (§5) | Above the adapter |
| --- | --- | --- | --- | --- | --- | --- |
| Transport | NDJSON stdout + HTTP-MCP callback | JSON-RPC stdio (duplex) | JSONL stdout, snake_case (one-shot) | streaming-json stdout + HTTP hook | JSON-RPC 2.0 over NDJSON stdio | — |
| Approval trigger | MCP `tools/call(approve)` | `…/requestApproval` request | **none** — fail-closed | `PreToolUse` hook | `session/request_permission` | `ApprovalCoordinator.await` |
| Edit gate (lock acquire) | `canUseTool` on every `Edit`/`Write`/`Bash` | `PreToolUse` hook on every `apply_patch`/`Bash` (§2.7) | same `PreToolUse` hook / `CodexToolGate` | `PreToolUse` on edit-class calls | edit-class `session/request_permission` | `ConflictCoordinator.arbitrate` |
| Approval reply | `{behavior,…}` text | `{decision}` result | n/a (`toolResult(isError)`) | `{decision: allow\|deny}` hook output | `{outcome:{outcome:"selected",optionId}}` | one `Decision` |
| Events | message/stream_event | thread/turn/item | `thread.started`/`item.*` (dotted) | thought/text/tool/usage/end | `session/update` notifications | one `AgentEvent` stream |
| Interrupt | SIGINT | `turn/interrupt {threadId,turnId}` | SIGINT → group SIGKILL | SIGINT | `session/cancel` notification | `interrupt()` |
| Resume | `--resume <id>` | `thread/resume {threadId}` | `codex exec resume <id>` | `--resume <id>` | `session/load` (cap-checked) | `ResumeSpec` |
| Containerized runs | ✅ | ✅ | ✅ | ✅ | ✗ host-only (§5) | `RunSpec.container` |

All cells above are source-confirmed (Claude via SDK docs/`.d.ts`; Codex via repo source at
`7a19b14`; Grok via the installed CLI's headless and hook documentation; ACP from
`GrokACPBackend.swift`/`ACPAgent.swift`).
The `ApprovalCoordinator.await(...) -> Decision` suspension point is the single seam that makes
these completely different approval mechanisms look identical to the rest of the app.
