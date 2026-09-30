# Nucleic — GPT and Grok models in the Claude Code harness

> **Status: implemented, unit- and integration-tested against fakes; not yet live-verified against
> a real provider.** The routing policy is
> [`HarnessRouting.swift`](../Sources/NucleicCore/HarnessRouting.swift), the translation engine is
> [`Sources/NucleicCore/Claude/Translation/`](../Sources/NucleicCore/Claude/Translation), and the
> spawn-time wiring is in
> [`ClaudeCodeBackend.swift`](../Sources/NucleicCore/Claude/ClaudeCodeBackend.swift) and
> [`SessionController.swift`](../Sources/NucleicCore/SessionController.swift). No request has ever
> been sent to `api.openai.com` or `api.x.ai` from this code — every test in the suite drives a
> local fake upstream. §7 is the smoke test that closes that gap. When this doc and the code
> disagree, the code wins.

Normally a model's SKU decides both *who* serves it and *which agent CLI drives it*: `claude-*`
runs on the Claude Code CLI, `gpt-*` on Codex, `grok-*` on Grok Build. This feature separates
those two questions. With a toggle on, a `gpt-*` or `grok-*` SKU keeps its provider identity but
is **executed by the Claude Code CLI**, which talks to a first-party loopback proxy that
translates between the Anthropic Messages wire format and the provider's own API.

You get the Claude Code harness — its tool loop, its approval hooks, Nucleic's MCP tools,
Orchestra, subagents — driving a GPT or Grok model.

---

## 1. Enabling it

**Settings ▸ Agents ▸ Claude Code harness** — two independent toggles, both default **off**:

| Toggle | Effect |
|---|---|
| Run GPT models in the Claude Code harness | New sessions/workers on a `gpt-*`/`o3*`/`o4*`/`*codex*` SKU run under `ClaudeCodeBackend` instead of Codex |
| Run Grok models in the Claude Code harness | New sessions/workers on a `grok-*` SKU run under `ClaudeCodeBackend` instead of Grok Build |

Backing `UserDefaults` keys (`ContainerServiceSettings`): `nucleic.harness.gptViaClaude` and
`nucleic.harness.grokViaClaude`. For scripted runs and tests, `NUCLEIC_HARNESS_GPT_VIA_CLAUDE` and
`NUCLEIC_HARNESS_GROK_VIA_CLAUDE` (`1/true/yes/on`, `0/false/no/off`) override the defaults.

Two behaviors worth knowing:

- **A session binds its backend at creation.** Flipping a toggle later affects only *new* sessions
  and workers. An existing routed session keeps translating even if you turn the toggle back off,
  because its backend and model are already bound.
- **Translation is decided by the run's model, not by the toggle.** `ClaudeCodeBackend` asks
  `TranslationTarget.forSKU(run.model)` on every spawn, so a genuine `claude-*` session can never
  accidentally translate, and a routed session survives resume with no new persisted state.

The toggles are Mac-local policy. They are not part of the phone wire catalog. Orchestra workers
and phone-initiated sessions inherit routing automatically, because both funnel through the same
two session-creation sites.

---

## 2. Credentials

The proxy resolves a **prioritized list** of upstream credentials and, on a 401 before anything
has been streamed, retries once with the next one. It never sends a ChatGPT subscription OAuth
token to `api.openai.com` — those tokens are not valid there and using them that way is a ToS
hazard. See
[`TranslationCredentials.swift`](../Sources/NucleicCore/Claude/Translation/TranslationCredentials.swift).

### xAI (Grok)

1. **Grok subscription login** — the token the Grok CLI already stores, read through `GrokAuthFile`
   / `GrokCredentialFormat`. Preferred because most users already have it.
   ⚠️ Whether that token is accepted by `api.x.ai` *inference* is **unverified** — it is a CLI
   login credential, not necessarily an inference key. The fallback tiers exist precisely for that
   case.
2. **Settings ▸ Control ▸ xAI API key** (`XAIControlAPIKeyStore`).
3. `XAI_API_KEY`, then `GROK_CODE_XAI_API_KEY` from the environment.

### OpenAI (GPT)

1. *(Reserved)* An API-key login inside `~/.codex/auth.json`. **Currently always unavailable** —
   `CodexAuthFile` exposes only ChatGPT subscription metadata and refresh lineage, and this tier
   deliberately returns `nil` rather than parsing OAuth tokens out of it.
2. **Settings ▸ Control ▸ OpenAI API key** (`CodexControlAPIKeyStore`) — in practice the primary
   source.
3. `OPENAI_API_KEY` from the environment.

**A ChatGPT subscription login is not usable here.** ChatGPT Plus/Pro auth grants access to the
Codex product, not to the `api.openai.com` platform API. Routing GPT models through this feature
requires a platform API key with its own metered billing.

With no credential at all, the proxy answers `/v1/messages` with an Anthropic-shaped `401`
`authentication_error` whose message names the fix, so the failure shows up legibly in the
transcript instead of as a silent hang:

```text
No OpenAI credential is available. Add a OpenAI API key in Settings ▸ Control, then try again.
No xAI credential is available. Add a xAI API key in Settings ▸ Control or sign in to Grok, then try again.
```

---

## 3. Architecture

```text
Nucleic session (BackendID.claudeCode, model "gpt-6.1-sol")
        │
        │  spawn env: ANTHROPIC_BASE_URL=http://127.0.0.1:<port>
        │             ANTHROPIC_API_KEY=nucleic-translated   (dummy)
        │             CLAUDE_CODE_OAUTH_TOKEN removed
        ▼
  claude CLI  ──POST /v1/messages?beta=true (Anthropic Messages)─────────┐
                                                                          ▼
                              ClaudeTokenProxy (loopback, 127.0.0.1, per-target)
                                  upstream = TranslatingUpstream.make(target:)
                                    • strips inbound Authorization / x-api-key
                                    • attaches the real provider credential
                                    • translates request, streams back Anthropic SSE
                                                          │
                        ┌─────────────────────────────────┴──────────────────────────┐
                        ▼                                                            ▼
     POST https://api.openai.com/v1/responses                POST https://api.x.ai/v1/messages
     full translation (Responses API):                       thin shim (native Anthropic shape):
       stream:<requested>, store:false,                        rewrite `model` → upstream id,
       include:["reasoning.encrypted_content"],                strip beta-only fields,
       Anthropic blocks → input items,                         normalize errors,
       thinking → reasoning.effort                             validate/pass through SSE
```

The proxy is the existing [`ClaudeTokenProxy`](../Sources/NucleicCore/Claude/ClaudeTokenProxy.swift)
transport, unchanged, with a different `Upstream` closure. Translating proxies are kept in a
separate per-`TranslationTarget` map from the ordinary OAuth-rotation token proxy, so a genuine
Claude session stays on its untouched path. Routes the proxy answers:

| Route | Behavior |
|---|---|
| `POST /v1/messages` (± `?beta=true`) | `stream:true`: translate and stream Anthropic SSE incrementally. Missing/`false`: return one `application/json` Anthropic Message. |
| `POST /v1/messages/count_tokens` | Local conservative estimate, `{"input_tokens": N}` |
| `HEAD /api/hello` | `200`, empty (Claude Code's warming probe) |
| `GET /v1/models` | `200` with an empty `data` list |
| anything else | `404` in an Anthropic-shaped error envelope |

Streaming responses are never fully buffered: Claude Code aborts a silent stream after 300 s, so
the translator emits `ping` keepalives through long upstream reasoning gaps. For a non-streaming
OpenAI request, the provider's JSON response passes through the same SSE bridge and its canonical
frames are aggregated into one Anthropic Message, preserving block order, stop reason and usage.
xAI receives `stream:false` and its native Anthropic Message is passed through with model and usage
normalization.

Both spawn paths are covered — host and container. Host runs keep their separate per-target
translation proxies, each with no Anthropic token provider. A container has one fixed relayed proxy
socket, so its physical proxy uses a stable dispatcher and the registry tracks logical leases by
`(containerName, target)`. The dispatcher reads that live lease state on every request:

- With **zero translated leases**, every request is passed opaquely to the original Anthropic
  token-injecting upstream. Bodies remain streaming and `/api/hello` plus `/v1/models` are forwarded
  exactly as on a default install.
- With **one or more translated leases**, requests are buffered up to 32 MiB and dispatched by the
  body model. Matching is case-insensitive. A foreign model reaches a provider when it matches an
  active lease's requested SKU, upstream model ID, or background model ID, or when it is a catalog
  SKU for a provider with an active lease. The latter mirrors host-lane same-provider retargeting
  during a model switch. A catalog SKU whose provider has no lease, plus every missing, malformed,
  or unknown model, gets an Anthropic-shaped 400/404 and never reaches the OAuth-bearing lane.
- In that mixed mode, `HEAD /api/hello` is answered locally with 200 and `GET /v1/models` with an
  empty list. Legitimate `claude-*` uploads are also buffered. This is the accepted mixed-container
  tradeoff; pure-Anthropic containers retain the pre-feature streaming behavior.
  Routing explicit `claude-*` requests to the OAuth-bearing Anthropic lane in a translated-only
  container is a deliberate policy choice because the shared container may host mixed sessions.

Neither spawn path stages a `CLAUDE_CODE_OAUTH_TOKEN` or calls the Anthropic OAuth broker for a
translated session. Platform gates match the existing token proxy (no Windows).

---

## 4. Model mapping

`TranslationTarget.forSKU` maps the requested SKU to an upstream model id (identity by default)
plus a background model for Claude Code's `haiku`/small-fast alias. Aliases are then injected as
environment variables so every alias the harness might reach for resolves to something real:

| Claude Code alias | Env var | Resolves to |
|---|---|---|
| `opus` | `ANTHROPIC_DEFAULT_OPUS_MODEL` | `target.upstreamModelID` (the session's model) |
| `sonnet` | `ANTHROPIC_DEFAULT_SONNET_MODEL` | `target.upstreamModelID` |
| `fable` | `ANTHROPIC_DEFAULT_FABLE_MODEL` | `target.upstreamModelID` |
| `haiku` / background | `ANTHROPIC_DEFAULT_HAIKU_MODEL` | `target.backgroundModelID` |
| small-fast (deprecated) | `ANTHROPIC_SMALL_FAST_MODEL` | `target.backgroundModelID` |

The container dispatcher recognizes all three target identifiers—requested, upstream, and
background—case-insensitively. It also accepts another catalog SKU when its provider has an active
lease, matching the host lane's same-provider retargeting behavior.

Per provider:

| Provider | Base URL | Background model | SKU rewrites |
|---|---|---|---|
| OpenAI | `https://api.openai.com` | `gpt-6-luna` | identity |
| xAI | `https://api.x.ai` | `grok-4.3` | `grok-build` → `grok-code-fast-1` |

`CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS=1` is also set, to keep the harness from negotiating beta
features the translator does not implement.

Base URLs are overridable for tests with `NUCLEIC_TRANSLATION_OPENAI_UPSTREAM` and
`NUCLEIC_TRANSLATION_XAI_UPSTREAM` — this is how the integration suite points the proxy at a local
fake.

The research recommendation behind the background choices (`research-claude-gateway.md` §6) is
`gpt-6.1-sol` for main / `gpt-6-astra` for adversarial review / `gpt-6-luna` for background on OpenAI,
and `grok-4.6` main / `grok-4.3` background on xAI. The catalog SKUs Nucleic actually offers are
`gpt-6-astra`, `gpt-6.1-sol`, `gpt-6-luna`, `gpt-5.5`, `gpt-5.4`, `gpt-5.4-mini`, `grok-4.7`
and `grok-build`; each is passed upstream as-is (except `grok-build`).

---

## 5. What degrades on a foreign model

A routed session is not a Claude session. Expect these differences:

- **Anthropic server tools are gone.** Server-side web search, web fetch, and computer use are
  Anthropic-hosted capabilities, not wire-format features — there is nothing to translate them
  into. They are deliberately **not emulated**; if the harness requests one it fails cleanly rather
  than silently returning nothing. Ordinary local tools (file read/write, bash, MCP, Nucleic's own
  tools) are unaffected, because those execute in the harness, not on the model's server.
- **Prompt caching semantics do not carry over.** `cache_control` markers are an Anthropic
  concept. Cache usage is reported honestly — zero when unknown — and cache-write tokens are never
  synthesized. Cost and latency will not match a Claude session's caching profile.
- **`/fast` does not apply.** It is a Claude-model serving mode.
- **Remote Control is not expected to work** against a routed session.
- **Cost accounting is not synthesized.** `total_cost_usd` is never fabricated; provider spend
  shows up on your OpenAI/xAI bill, not in Nucleic's Claude cost table.
- **Non-streaming responses are buffered up to 4 MiB.** A larger provider JSON response terminates
  with an Anthropic-shaped 502 instead of being aggregated into one Message.
- **Reasoning fidelity varies.** Thinking maps to `reasoning.effort` (+ `summary: "auto"`) on
  OpenAI, with encrypted reasoning round-tripped via `include: ["reasoning.encrypted_content"]` and
  `store: false`. Explicit `none` through `max` map directly, and Nucleic's `ultra` maps to OpenAI
  `max`; legacy token budgets use the documented low/medium/high heuristic. OpenAI reasoning
  summaries are emitted only when non-empty and are never given a fabricated Anthropic signature.
- **Grok effort selection currently has no effect on this lane.** xAI's published native
  `MessageRequest` does not advertise top-level `thinking` or `output_config`; forwarding either
  risks a 400, so the shim deliberately strips both. Supporting Grok effort requires a verified
  native field or moving this lane to xAI Responses.
- **The routed effort ladder can still disagree with provider capability.** The shared
  `IntelligenceRouting.effortCap` remains keyed by the model's provider backend rather than the
  Claude execution harness. Per design §D10 it is intentionally unchanged in this release.
- **Sampling parameters are gated per model.** `gpt-5*` and `codex` models reject
  temperature/top-p/stop, so the translator drops them rather than sending a 400.

### Policy note (read this before shipping)

Claude Code's custom-base-URL mechanism is **officially documented** by Anthropic as the way to
put a gateway in front of the CLI, and this feature uses nothing but that documented mechanism.
However, Anthropic's gateway documentation **explicitly states that routing Claude Code to
non-Claude models is not supported**. That is the accurate statement of the current policy and
should not be paraphrased as affirmative permission.

Accordingly this feature is **opt-in, default off**, per provider, and it runs entirely against
**the user's own provider credentials and billing**. Nucleic proxies nothing on the user's behalf
and adds no credential of its own.

---

## 6. Where it plugs into the codebase

| Concern | File |
|---|---|
| Toggle → backend resolution | `Sources/NucleicCore/HarnessRouting.swift` |
| Settings keys | `Sources/NucleicCore/Project.swift` (`ContainerServiceSettings`) |
| Settings UI | `Sources/NucleicApp/SettingsView.swift` (Agents tab, "Claude Code harness") |
| Model menu inclusion | `Sources/NucleicApp/ModelCatalog.swift` (`models(for: .claudeCode)`) |
| SKU → provider/target | `.../Claude/Translation/TranslationTarget.swift` |
| Credential resolution | `.../Claude/Translation/TranslationCredentials.swift` |
| Proxy upstream + routing | `.../Claude/Translation/TranslatingUpstream.swift` |
| OpenAI translation | `.../Claude/Translation/OpenAIResponses{Translator,SSEBridge,Wire}.swift` |
| xAI shim | `.../Claude/Translation/XAIMessagesShim.swift` |
| Error envelopes | `.../Claude/Translation/TranslationErrors.swift` |
| Spawn env injection | `Sources/NucleicCore/Claude/ClaudeCodeBackend.swift` |
| Container proxy lease | `Sources/NucleicCore/Claude/ApprovalServerRegistry.swift` |

`BackendID.forModel` is deliberately **unchanged** — it still encodes provider identity (quota
families, status feed, model-menu grouping, availability). Harness routing is a separate layer on
top, so no mirror edit in `HydrangeaProtocol/CoreIdentifiers.swift` is required.

---

## 7. Live smoke test

**None of the steps below have been run.** Development and CI used fakes only, so the first person
to try this is validating the provider contract for real. Run §7.1 and §7.2 first — they isolate
"is my key good and does the provider's wire format match what we assume?" from "does Nucleic wire
it up correctly?" — and only then do §7.3.

### 7.1 xAI key, direct, Anthropic-shaped and streaming

This is exactly the shape the xAI shim forwards.

```bash
export XAI_API_KEY="xai-..."

curl -N -sS https://api.x.ai/v1/messages \
  -H "Authorization: Bearer $XAI_API_KEY" \
  -H "content-type: application/json" \
  -d '{
        "model": "grok-4.7",
        "max_tokens": 128,
        "stream": true,
        "messages": [
          {"role": "user", "content": "Reply with the single word: ok"}
        ]
      }'
```

Pass criteria:

- The **first** SSE event is `event: message_start` with a valid Anthropic `message` object.
- Text arrives through a complete `content_block_start` → `content_block_delta` →
  `content_block_stop` lifecycle, followed by `message_delta` and `message_stop`.
- `usage` fields parse as integers (cache fields may be absent — that is fine, they are reported
  as zero).
- No 400/422 from the fields we forward.

If the first event is anything else, the shim's "pass through with validation" assumption is wrong
and it needs to re-frame the stream — report that, don't work around it.

Also worth checking, since we depend on the fallback behaving:

```bash
# Should be a 401 in an Anthropic-shaped envelope, not an HTML error page.
curl -sS -o /dev/null -w '%{http_code}\n' https://api.x.ai/v1/messages \
  -H "Authorization: Bearer definitely-not-a-key" \
  -H "content-type: application/json" \
  -d '{"model":"grok-4.7","max_tokens":8,"messages":[{"role":"user","content":"hi"}]}'
```

And the open question from §2 — whether a **Grok subscription login token** works for inference —
is answered by re-running the first command with that token in place of `$XAI_API_KEY`. If it
returns 401, tier 1 is dead weight in practice and users will always land on tier 2/3.

### 7.2 OpenAI key, direct, Responses API

This is the shape `OpenAIResponsesTranslator` emits (minus tools).

```bash
export OPENAI_API_KEY="sk-..."

curl -N -sS https://api.openai.com/v1/responses \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  -H "content-type: application/json" \
  -d '{
        "model": "gpt-6.1-sol",
        "stream": true,
        "store": false,
        "include": ["reasoning.encrypted_content"],
        "max_output_tokens": 128,
        "input": [
          {"role": "user",
           "content": [{"type": "input_text", "text": "Reply with the single word: ok"}]}
        ]
      }'
```

Pass criteria:

- A `response.created` event, then `response.output_text.delta` events, then `response.completed`.
- `store: false` **together with** `include: ["reasoning.encrypted_content"]` is accepted — this
  pairing is what makes stateless reasoning continuation work, and it is the single most likely
  thing to break on a model that does not support encrypted reasoning.
- No error about `max_output_tokens`, and none about sampling parameters (we send none for
  `gpt-5*`).

If a specific SKU rejects `include`, note *which* — capability gating lives in
`OpenAIResponsesCapabilities` and would need a matching branch.

### 7.3 End to end, in the app

1. **Settings ▸ Control** — add the provider API key (OpenAI key for GPT, xAI key for Grok).
2. **Settings ▸ Agents ▸ Claude Code harness** — turn on the toggle for that provider.
3. **New session**, and pick a routed SKU from the model menu (e.g. `gpt-6.1-sol` or `grok-4.7`).
   If the SKU does not appear in a Claude-Code session's menu, the `ModelCatalog` gating did not
   see the toggle — check step 2 took effect.
4. **Send a turn that requires a tool call**, so you exercise the tool loop and not just text:

   > Read `README.md` and tell me the first heading in it.

   Expect: streamed text, a visible file-read tool call that goes through the normal approval
   flow, and a coherent answer. That single turn covers `message_start` framing, tool-use blocks
   with round-tripped call IDs, tool-result submission, and a clean `message_stop`.
5. **Then a background-model check.** Anything that triggers background/haiku work (e.g. a
   conversation long enough to summarize) confirms `ANTHROPIC_DEFAULT_HAIKU_MODEL` resolved to a
   real upstream model instead of a 404 on `claude-haiku-4-5`.
6. **Confirm the negative cases fail cleanly**, not silently: ask the session to use web search.
   It should error visibly.

#### When it fails

| Symptom | Look at |
|---|---|
| `authentication_error` in the transcript naming Settings ▸ Control | No credential resolved. Add the key in **Settings ▸ Control**, or export `OPENAI_API_KEY` / `XAI_API_KEY` and restart the app so the process environment carries it. |
| `authentication_error` from the provider (not our envelope) | The key resolved but was rejected upstream. Validate it with §7.1/§7.2. |
| Session runs on the *old* backend (Codex/Grok Build) | The toggle was flipped after the session was created. Sessions bind their backend at creation — start a new one. |
| Turn hangs, then dies around 300 s | Keepalive/stream problem. Claude Code aborts a silent stream after 300 s; check the upstream is actually streaming (`stream: true` in §7.1/§7.2). |
| `404` / "model not found" mid-session | An alias resolved to a Claude model id. Check the `ANTHROPIC_DEFAULT_*` mapping in §4. |
| Proxy never starts | `ClaudeCodeBackend` logs `Claude translation proxy failed to start: …` — see below. Nucleic then leaves the session unrouted rather than failing hard. |

Logs use Apple unified logging with subsystem **`com.nucleic`**; translation-proxy startup
failures are logged under category **`claudeauth`** (`ClaudeOAuth.swift`). Stream them with:

```bash
log stream --predicate 'subsystem == "com.nucleic"' --level debug
```

Per-session diagnostics are also in the in-app **Log tab** / Diagnostics panel — see
[OBSERVABILITY_AND_TESTING](OBSERVABILITY_AND_TESTING.md) §A. Note that per policy prompts and
transcripts are logged `.private`, so bodies are redacted; structural metadata (event types,
status transitions, `(sessionID, seq)`) is public.

---

## 8. Verification status

| Area | Verified how |
|---|---|
| `HarnessRouting` toggle → backend resolution | Unit tests (`HarnessRoutingTests`, 6) |
| Request/response translation, SSE lifecycle, errors, effort, token estimation | Unit tests (`TranslationEngineTests`, 20) |
| Dynamic container dispatch, credential fallback, re-attach carriage, streaming and JSON responses | Integration tests against a **local fake upstream** (`TranslationProxyIntegrationTests`, 11) |
| Compilation on Linux and macOS | `swift build --target NucleicCore` (Linux), `swift build` (macOS) |
| Neighboring suites (`ClaudeTokenProxy*`, `FakeClaudeContract`, `ProviderAvailability`, `SessionController*`, `MCPApprovalServer`, `ModelCatalog` consumers) | Unfiltered pass, no regressions |
| **Real `api.openai.com` request** | ❌ **never made** |
| **Real `api.x.ai` request** | ❌ **never made** |
| **Grok subscription token accepted for inference** | ❌ **unknown** — see §7.1 |
| **A full in-app turn on a routed model** | ❌ **never run** — see §7.3 |

Everything above the line is green. Everything below it is why §7 exists.
