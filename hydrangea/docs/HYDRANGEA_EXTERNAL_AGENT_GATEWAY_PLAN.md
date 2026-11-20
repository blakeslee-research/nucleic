# External agent gateway: a remote MCP surface for third-party autonomous agents (Track G)

Status: APPROVED as a track on 2026-11-11 and placed in `HYDRANGEA_PLATFORM_PLAN.md` (Track G, whose Placement bullets
interleave the waves with Tracks T and V). Nothing built; next is G0. Wire items G-W6 and G-W7 are approved; the other wire
items are staged as in decision D7 below (§6). Scouted read-only at `nucleic/tidy-slate-shrew-vx0s` `42750befbe`. Builds on
Track T (`HYDRANGEA_NODE_TENANCY_PLAN.md`) and Track V (`HYDRANGEA_CREDENTIAL_VAULT_PLAN.md`). Originally PROPOSED, 2026-11-11.

Always-on personal agents run on their vendors' clouds and talk to the outside world through remote MCP connectors: xAI's Grok
Bot, OpenAI's Dots and Anthropic's Claude Duet. None of them can reach a user's repos, Macs, VMs, agent fleet or logins. This plan
makes a user's own `hydrangead` serve a narrow, internet-reachable MCP endpoint, the **gateway**, so such an agent can act as a
front door to the user's mesh. TLS is end to end from the vendor to a device the user owns. The gateway is paired into the mesh as
a Track T **guest**, so the Macs enforce its rights whatever the gateway claims. Every request is treated as possibly written by an
attacker who has injected the external agent.

> **Owner direction (2026-11-11).**
>
> 1. **Thin proxy, TLS end to end.** The connection is a thin proxy with TLS required end to end, for example a Cloudflare Tunnel
>    from a `hydrangead` machine, a certificate the user requests from Let's Encrypt, or something comparable.
> 2. **No BR-owned or BR-managed infrastructure** on the request path.
> 3. **No unencrypted connection at any link.**
> 4. **Harden against prompt injection**: research strategies and plan them in.
> 5. **All six use cases are wanted** (§5); plan the security work they need.
> 6. **No Tailscale.** Support is being phased out, so Tailscale Funnel and the Tailnet transport are not options. No new
>    feature is designed on them, and the existing transport is unchanged until a removal item is planned.

> **Owner decisions (2026-11-11, second set).** Given through the Question tool after this plan was written; they approve the
> track and settle its placement, the taint rule and the open defaults.
>
> - **D1. Track G is approved as a track and placed.** Its waves are interleaved with existing items and counted in the totals:
>   61 eng-days (rough, re-estimated after G0), plus vault companion items E1 (2) and E4 (6), which leave the optional list
>   because gateway waves G4 and G7 need them: 69 in all.
> - **D2. Placement: gateway milestones early.** G0 to G4 with vault E1 and E4 land before the conversion; G5, G6 and the
>   milestone drill parts of G9 run in the conversion's owner-step tail; G7, G8 and the rest of G9 follow the conversion.
>   `HYDRANGEA_PLATFORM_PLAN.md` Track G has the per-wave Placement.
> - **D3. Taint covers every guest-started session.** Every session started by a guest device runs under the restricted tainted
>   profile on the Mac (sandboxed container required, no host or VM tools, never Auto, egress allowlist, work only on
>   `ext/<connector>/` branches, no publishing), for any guest product and not only the gateway. The Mac half ships in the same
>   build as Track T T5's Mac-side guest start gate, so no Mac build ever accepts an unrestricted guest start. This changes the
>   approved T5 behaviour (tenancy plan §3.7: the gate checked only scope, grant and project).
> - **D4. Vault companion E1 is built right after V3** (not after V8), and its per-container proxy secret is built in the next
>   wave. That secret is also the per-container admission key left open by the token proxy fix `3af79a31d4` (the tracker entry
>   '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1', section 3e residual).
> - **D5. Vault fills through a connector.** The broker runs on the member Mac hosting the lent workspace. The gateway forwards
>   the request over a new guest-to-Mac path and never holds a vault entry, and the gateway's grant never includes
>   `credentials.receive` for vault entries.
> - **D6. Lending is a fifth signed `DeviceGrant`, `workspace.lease`.** The Mac's lease grantor enforces it, and Macs on older
>   builds fail closed.
> - **D7. SDK and wire approvals are staged.** Approved now: G-W6 and G-W7, which the skeleton wave G1 needs. To be approved
>   before T5 starts: G-W1 and G-W2. To come back to the owner when written up after the G0 spike: G-W3 (its shape is decided
>   by D6; its exact semantics return), G-W4, G-W5, and four items this plan had not named, G-W8 to G-W11 (§6).
> - **D8. All twelve design defaults in §10 are accepted as written.** Cloudflare Tunnel stays an owner opt-in only, because it
>   terminates TLS at Cloudflare's edge and is not end to end.

**Engineering resolutions (2026-11-11).** Design-level, recorded beside the decisions; the platform plan's Track G repeats
them. The gateway is its own device paired as a Track T guest, and its grant never holds `mesh.runner`: runner guests receive
project keys and own sessions, which the gateway must not. A gateway cannot reach any Mac before T3, because since T2 a
`headless` device with no verified grant is refused until a Mac confirms it. `view.transcripts`, `view.diffs` and
`credentials.use` are connector-local rights enforced only by the gateway (`mesh.view` already includes transcripts on the Mac
side). Confirmation cards and mandates are enforced only on the gateway, so a compromised gateway can skip them; the Mac-side
ceiling is the grant plus taint (a recorded risk). Lending with a project checkout to a guest uses the project's published
branch with no lane and no write-back, because a guest is never served lanes or mirrors; if the G0 spike finds that too
costly, the first version lends without a project. T4 is built as an in-process node view layer that both the control verbs
and gateway G3 call, and the gateway's remote MCP is not an HTTP adapter of control v1. The consent and confirmation cards are
a new request source on A3's approval pipeline, with the vault's per-use card as the template. `gateway.audit` reuses V2's
audit hash chain and per-recipient filtering. V8's computer-use relay is built as a reusable piece that G7 and G8 consume.
Revocation and approval from the iPhone are not in Track T (T3's UI is Mac-only; iOS consumes the SDK after D3 Phase 12), so
the sizes of G2 and G4 include iOS. Id collisions: write gateway waves as "gateway G3" where the kernel-gate ids G0 to G3 could
be meant, and the drills in §8 are GD1 to GD8 because platform D1 and D2 and the vault drills D1 to D7 use the old ids.

**Finding that affects decision 1.** Cloudflare Tunnel does not give end-to-end TLS. Cloudflare terminates the public TLS
connection at its edge with a certificate it holds, so the request is plaintext inside Cloudflare before it is re-encrypted over
the tunnel. Every link is encrypted, but a third party reads the traffic. §2.2 treats it as an owner choice (R3), not the default.

---

## 1. Goal, non-goals and the external agents

**Goal.** A user can connect an external autonomous agent to their Hydrangea mesh with exactly the rights they choose. That
connection must survive the agent being prompt-injected: the worst an injected agent can do is bounded by grants, budgets,
sandboxing and confirmations the user gives on a surface the agent cannot forge.

**Non-goals.**
- No BR-hosted gateway, relay, OAuth server or certificate service on the request path (direction 2).
- No change to the Noise handshake, `protocol-abi` vectors or the `hydrangead` control socket. The gateway is a separate,
  narrower surface; Track T's "no remote control socket" rule stands.
- No credential read, export or reveal, ever (vault plan §3.4).
- No Tailscale (direction 6).
- Not a defense of the vendor's own agent: whatever we hand the agent, the vendor can see, and an attacker who injects the agent
  may be able to send it on through the agent's other connectors. The plan bounds what we hand over; it cannot police the vendor
  side.

**The agents (as of 2026-11-11, from secondary sources; G0 verifies against official docs).**

| Agent | Where it runs | How it attaches a custom MCP server | Notes |
|---|---|---|---|
| Grok Bot (xAI, built with Cursor; beta 2026-08-11) | a cloud computer per Bot; app and Slack | Settings → Plugins: name, URL, optional `Authorization: Bearer` header | reported to reject localhost and private URLs; OAuth support unconfirmed |
| OpenAI Dots (ChatGPT; 2026-09-29) | its own cloud computer; ChatGPT, Slack, Teams | ChatGPT Plugins → Add custom MCP server (URL including `/mcp`) with auth | needs public HTTPS (or OpenAI's own "Secure MCP Tunnel", out of scope); write actions reportedly only on Business, Enterprise and Edu plans |
| Claude Duet (Anthropic; research preview 2026-10-21) | proactive agent; Duet app, claude.ai | uses the account's claude.ai connectors (remote MCP URL plus headers or OAuth) | Duet asks before sensitive steps on its side; that is not a control we rely on |

What follows from the table: every one of them needs a **public HTTPS** endpoint, at least one may support only a **static bearer
header**, and none runs code that we ship. The gateway must be a standards-conformant remote MCP server and must assume nothing
about the client beyond the MCP specification.

## 2. Architecture

### 2.1 Shape

```
 vendor cloud                 optional, user-owned           user's LAN                      user's mesh
 +-------------+   TLS 1.3   +------------------+   same    +-------------------------+    Noise   +----------+
 | Grok Bot /  |------------>| R2 passthrough   |---TLS---->| hydrangead (gateway)    |----------->| Mac A    |
 | Dots / Duet |  (SNI only  | forwarder (VPS)  | session,  |  TLS termination        |  (direct,  | Mac B    |
 +-------------+   visible)  |  no keys         | inside a  |  OAuth AS + RS          |   LAN)     | iPhone   |
                             +------------------+  Noise    |  MCP (HydrangeaToolServer)           +----------+
                                                   tunnel   |  policy, budgets, audit |
                                                            |  guest device, grant G  |
                                                            +-------------------------+
```

- **The gateway is a `hydrangead` in a new `gateway` role, running as its own device** (Track T mode B, own
  `persistenceRoot`), paired as a **guest** with a signed `GuestGrant`. That grant is the ceiling for everything any connected
  agent can do. It is the most exposed process in the system; if it is compromised, the Macs still refuse anything outside the
  grant (tenancy plan §3.3 to §3.5), and it never holds durability shards, lanes, mirrors or project keys (guest exclusions).
  Its grant never includes `mesh.runner` (runner guests receive project keys and own sessions), nor `credentials.receive` for
  vault entries (decision D5, 2026-11-11).
- **Placement.** Recommended: a small Linux box or a hydrangeaOS container on the LAN, not the Nucleic Mac's own user session.
  A Mac works too, as a separate device. It must not be a client of the Mac's shared daemon (mode A), because that would put the
  internet-facing code inside the process that holds the Mac's member identity.
- **TLS terminates inside the gateway process** (swift-nio-ssl, already a resolved dependency). The decrypted request goes
  straight into the MCP handler in-process. There is no loopback HTTP hop, so there is no plaintext link even on the host
  (direction 3). The gateway's listener is separate from the tool endpoint's local listeners and shares no tokens with them.
- **Gateway to Macs** is ordinary mesh traffic over Noise. By default the gateway is limited to the LAN and direct-path transports.
  The mesh relay (`nucleic-edge`) is BR infrastructure, so it is off for the gateway unless the owner allows it (Q3), even though
  it only carries ciphertext. The Tailnet transport is not used (direction 6).
- **Connectors.** Each connected external agent is a *connector*: a record holding its OAuth client, its rights (a subset of the
  grant), its projects, budgets and approval policy, signed by the member Mac that approved it. The gateway enforces connectors;
  the Macs enforce the device grant. Both layers must agree for a request to proceed.

### 2.2 Reachability (all TLS; none BR-owned; no Tailscale)

The reachability options R1 to R3 below are a separate list from the risk ids R1 to R8 in §9; the two are not renumbered.

| Option | How | End-to-end TLS (vendor to user device) | Who can read plaintext | Needs |
|---|---|---|---|---|
| **R1 Direct** | the gateway listens on a public 443 (IPv4 port forward or global IPv6) with its own ACME certificate | yes | the vendor, the user | an inbound port; a domain name |
| **R2 User-owned passthrough forwarder** | a small VPS the user rents runs `hydrangead edge`: it reads only the SNI and forwards the raw TLS bytes over a Noise tunnel the gateway dials *out* to it. The forwarder never holds a certificate or key | yes | the vendor, the user | a VPS; a domain whose record points at it |
| **R3 Cloudflare Tunnel** | `cloudflared` beside the gateway; Cloudflare terminates public TLS at its edge, then re-encrypts over the tunnel; origin HTTPS validated (Full (strict), no `noTLSVerify`) | **no**: two TLS sessions, Cloudflare in between | the vendor, Cloudflare, the user | a Cloudflare account and zone; no inbound port |
| Rejected | Tailscale Funnel (direction 6); a BR-hosted relay (direction 2); any plain-HTTP hop, including an HTTP-01 port-80 listener (direction 3) | | | |

**Default: offer R1 and R2, and build R2 into `hydrangead`.** R2 is the NAT-friendly path that meets every direction. It is a
self-hosted equivalent of a TLS-passthrough tunnel. The tunnel between forwarder and gateway reuses the Hydrangea Noise secure
channel with the forwarder's static key pinned at setup, so even that leg (which already carries the inner TLS) is authenticated
and hides the SNI. The forwarder accepts only TLS ClientHellos whose SNI matches the configured name, rate-limits per source,
and has no plaintext listener.

**R3** is the easiest setup and is acceptable only if the owner explicitly accepts Cloudflare as a party that sees plaintext
(Q1). If it is offered, the UI labels it "encrypted on every link, readable by Cloudflare". It must use origin certificate
validation, and Cloudflare Access service-token headers can be added for clients that support custom headers.

### 2.3 TLS and certificates

- **TLS 1.3 only** by default; TLS 1.2 with ECDHE plus AEAD only if G0 finds a vendor that needs it (Q10). No plaintext port is
  opened, including no port-80 redirect. HSTS is set on every response.
- **ACME in `hydrangead`**, using swift-crypto and swift-certificates (both already resolved). Two challenge types:
  - **DNS-01** (default): works for R1 and R2 and needs no inbound port, but needs DNS-provider API credentials. Those
    credentials are scoped to one TXT record where the provider allows it, and stored in the gateway's `SecretStore`.
  - **TLS-ALPN-01**: works through R2's passthrough because it rides the TLS port.
  - HTTP-01 is not offered (direction 3).
- The private key is ECDSA P-256, generated on the gateway, and never leaves it. Renewal starts at one third of the remaining
  lifetime, because certificate lifetimes are shrinking; a failed renewal raises a mesh notice days before expiry.
- **CAA** records restricting issuance to the chosen CA and the gateway's ACME account (`accounturi`) are part of the setup
  checklist. Optionally, a Certificate Transparency watch for the hostname flags mis-issuance.
- Let's Encrypt is the default CA; any ACME CA works. IP-address certificates are a possible R1 path without a domain, to check
  in G0.

### 2.4 Authentication and authorization (no third-party or BR authorization server)

The gateway is both the OAuth 2.1 **resource server** and its own **authorization server**, following the MCP authorization
specification (2025-11-25, and whatever 2026-07-28 changed; G0 re-reads the current revision):

- Protected Resource Metadata (RFC 9728) and Authorization Server Metadata (RFC 8414); PKCE S256 required; resource indicators
  (RFC 8707), with the audience fixed to the gateway URL; issuer identification (RFC 9207).
- **Client registration.**
  - Client ID Metadata Documents (CIMD), accepted only from a per-install allowlist of vendor client-ID origins. The allowlist
    starts empty and gains an entry when the user approves a connector.
  - Dynamic Client Registration (DCR) is off by default.
  - Pre-registration is supported for clients that need it.
- **Consent never happens in the browser alone.** The gateway's authorize page:
  - shows a short code and the requested rights;
  - raises a card on every member Mac (and, through the content-free push, the iPhone): "Claude Duet (claude.ai) wants to
    connect: view sessions in nucleic and hydrangea; dispatch with confirmation", with the same code;
  - completes the redirect only after the user approves on a member device with device authentication (Touch ID or Face ID).
  The approving Mac signs the connector record. The gateway has no passwords and no user accounts.
- **Tokens.**
  - Access tokens last 15 minutes and are audience-bound; refresh tokens rotate on every use. A reused refresh token revokes the
    whole connector (token theft signal).
  - Tokens are stored hashed. They are never forwarded anywhere: the gateway reaches the mesh with its own Noise identity, never
    with the vendor's token (the MCP specification forbids token passthrough).
- **Bearer fallback (Q4).** For a client that accepts only a static header, a Mac can mint a per-connector 256-bit token:
  - shown once, stored hashed, 30-day expiry, bound to one connector's rights;
  - labelled weaker in the UI, because it does not rotate.
- **Revocation** from any member Mac or the iPhone, per connector or "all". It takes effect on the next request, because the
  gateway checks the connector revision on every call.

## 3. Threat model

**Assets.** Source code and history; transcripts and traces; credentials and vault entries; the user's AI subscriptions (dispatch
spends them); Mac, VM and container compute, and the user's IP address; publish rights (git push, `gh`); the user's attention
(approval fatigue is an attack surface).

**Adversaries, most likely first.**

| # | Adversary | Capability | Primary defenses |
|---|---|---|---|
| A1 | **The injected external agent.** Its model is steered by an email, web page, Slack message, issue or document it read | holds a valid token; calls any tool its connector allows with attacker-chosen arguments; can misdescribe to the user what it is doing | L1 to L4, L7, L8 |
| A2 | **Second-order injection.** The task text A1 dispatches runs inside a Nucleic coding agent that has a repo and tools | everything that session's tools allow | L4 (the tainted-session profile) |
| A3 | **Output poisoning.** Text we return (diffs, transcripts, file content, issue titles) steers the external agent toward exfiltration through its other connectors | attacker text in our responses | L5 |
| A4 | **A stolen token or vendor account** | same as A1, possibly unattended | L6, L7, short tokens, rotation, revocation |
| A5 | **An internet attacker without a token** | scanning, DoS, TLS and HTTP parser bugs, ACME abuse | L6, R2 filtering, small surface |
| A6 | **A compromised gateway host** | forged connector rights, replayed requests | the guest-grant ceiling enforced by Macs; taint derived by Macs (§4, L4) |
| A7 | **The vendor** | sees everything handed to its agent | not defended; bounded by grants and minimization, and stated in the consent UI |

## 4. Prompt-injection strategy

### 4.1 What the research says (summary)

- **Detection does not hold up against adaptive attackers.** *The Attacker Moves Second* (Nasr, Carlini et al., Oct 2025)
  bypassed most published prompt-injection and jailbreak defenses with adaptive attacks. Classifiers, "spotlighting" and system
  prompt hardening are useful signals but cannot be a security boundary.
- **The lethal trifecta** (Willison): private data plus untrusted content plus an exfiltration channel in one agent means data
  can be stolen.
- **Agents Rule of Two** (Meta, Oct 2025): within a session an agent should have at most two of [A] untrustworthy input,
  [B] sensitive systems or private data, [C] changing state or communicating externally. If a task needs all three, it must not
  run autonomously: a human or another reliable supervisor must approve.
- **Design patterns** (Beurer-Kellner et al., 2025): Action-Selector, Plan-Then-Execute, LLM Map-Reduce, Dual LLM,
  Code-Then-Execute and Context-Minimization. These constrain what injected text can cause, rather than trying to detect it.
  Plan-Then-Execute gives control-flow integrity, but tool arguments stay injectable.
- **CaMeL** (DeepMind, 2025): a privileged planner sees only the trusted request; a quarantined model reads untrusted data with no
  tools; an interpreter tracks data provenance as capabilities and checks policy before every tool call. Its success on AgentDojo
  comes from that architecture, not from detection.
- **MCP-specific attacks:** tool poisoning (instructions hidden in tool descriptions), rug pulls (descriptions that change after
  approval), cross-server shadowing, confused deputies and token passthrough.

### 4.2 Applying it to the gateway

We do not control the external agent's model, so by definition **every connector call is [A]**. The Rule of Two then says: any
call path that also reaches [B] and [C] needs a human on a surface the agent cannot forge, or must give up [B] or [C]. Two
consequences shape everything below.

- **Taint is derived, never asserted.** A Mac treats every session started by a guest device as *tainted*, from the
  authenticated starter (`startedByDeviceID`), not from a flag the gateway sets. A6 therefore cannot launder a session into an
  untainted one. Owner decision D3 (2026-11-11): this holds for every guest-started session, for any guest product and not
  only the gateway, and the Mac half ships in T5's build, in the same build as T5's Mac-side guest start gate.
- **The external agent's chat is never a trusted surface.** An injected agent can ask "may I fix the flaky test?" while
  dispatching something else. Confirmation shows the exact request on a Nucleic Mac or iPhone.

### 4.3 Defense layers

- **L1 Narrow capabilities (Action-Selector at the server boundary).**
  - Typed tools with enumerated arguments: projects are opaque handles from `projects_list`, not free text.
  - No "run a command", "write a file" or "call any tool" verbs in the dispatch and view surfaces.
  - Each tool's risk class is compiled into the gateway.
  - Tool descriptions are static, versioned and never contain user data, so the server cannot become a tool-poisoning vector
    toward the agent.
  - A tool-list change bumps a version that requires re-consent.
- **L2 Grants, scopes and budgets.**
  - Connector rights are a subset of the guest grant, and projects are a subset of the grant's projects.
  - Per-connector budgets, each with defaults (Q11):
    - dispatches per hour and per day;
    - concurrent sessions;
    - compute minutes;
    - **AI-subscription spend**: dispatch runs on the user's Claude, Codex or Grok logins, so a hijacked agent must not burn a
      month's quota overnight;
    - bytes returned per day.
  - Hitting a budget returns `budgetExhausted` and notifies the user.
- **L3 Trusted-surface confirmation.**
  - Every state-changing request (dispatch, input to a running session, lease, fill) raises a card on member Macs and the iPhone.
    The card shows the connector, the project and the verbatim task text.
  - It also states what the resulting session will be able to do (the L4 profile), and shows the L7 classifier's flag when one
    fires.
  - The card rides the existing approval path. Its push is the content-free wake-up, and the card body travels over the mesh.
  - Timeout means deny. "Allow always" is never offered for dispatches (the vault's `forbidsRememberedAllow` pattern); standing
    consent exists only as an L8 mandate.
  - **Anti-flooding.** Confirmations from one connector are batched and rate-limited. More than N denials or timeouts in M minutes
    trips the L7 breaker, so an attacker cannot induce fatigue and then slip one through.
  - MCP elicitation, where a vendor's client supports it, may *mirror* the card in the vendor's app, but it never counts as the
    approval.
- **L4 The tainted-session profile (Rule of Two for A2).** Every guest-started session, from any guest product, gets this
  profile, applied by the Mac (D3, 2026-11-11; the Mac half ships in T5's build):
  - **Placement.** Sandboxed container required. A project that is not sandboxed refuses guest dispatch (`unsandboxedProject`).
  - **Tools.** No `host_exec` and no macOS or Linux VM tools unless the connector holds the lending right (U5), in which case
    the workspace is disposable. No vault tools, knowledge-graph writes, Obsidian, or host-bridged user MCP servers. Only the
    product tools on an allowlist remain.
  - **Approval mode.** Never Auto. Nothing above read-only is auto-allowed, whatever the project's setting.
  - **Credentials.** Agent logins only through the token proxy, never plaintext in the container (vault companion E1).
    E1 covers Claude only, so until vault E2 and E3 land a tainted session runs the Claude backend only and receives no
    GitHub token (2026-11-11).
  - **Egress.** The vault companion E4 allowlist mode is on by default: package registries and a fetch-only path to the project's
    git remote.
  - **Publishing.** The session works on `ext/<connector>/<slug>` branches only. No push to protected branches, no `gh` writes,
    no automatic integration. Merging a tainted branch is a human action on a Mac, with the trace summary shown.
  - **Propagation.** Forks, Orchestra workers and Context Switch continuations of a tainted session are tainted.
  - **Trace.** C3 tracing is required. Recording is off by default today and must be forced on for tainted sessions (C3 work,
    2026-11-11). B7's "ask before redo" rule applies, and any reach to the network or write outside the
    worktree is flagged in U4.
  - A guest-started session therefore holds [A] and [B] (the repo) but only a tightly bounded [C]. Anything more needs L3.
- **L5 Output hygiene (A3).**
  - Prefer deterministic, structured fields (status, file lists, diffstats, test counts, exit codes) over prose. Never hand back
    an LLM-written summary of attacker-controlled text as if it were trusted (Context-Minimization).
  - Every free-text field that may hold third-party or session-authored text is returned inside an explicit
    `{"untrusted": true, "source": ..., "text": ...}` wrapper. This is a hint to well-behaved clients, not a boundary.
  - **Secret scanning** on every response: the `CommandLabelRedaction` patterns, known token formats and entropy checks. A
    redaction is counted in the audit.
  - Size caps per response and per day; nothing from the private stream (vault, Context Switch private turns) is ever returned.
  - The consent card states plainly that anything granted for viewing may reach anyone who can get text in front of the agent.
- **L6 Identity and transport.** §2.2 to §2.4: TLS, OAuth with short audience-bound tokens, the signed connector record, the
  guest-grant ceiling, and a gateway that is a separate device.
- **L7 Audit, detection and response.**
  - An append-only, signed `gateway.audit` cast channel (modelled on `vault.audit`) records every call: connector, tool,
    arguments digest, decision, budget state. It replicates to member Macs and is viewable in the Mesh Viewer.
  - **Circuit breaker:** refusals, denials or confirmation timeouts beyond a threshold suspend the connector until the user
    resumes it.
  - A prompt-injection classifier runs on dispatch text and on returned text as a **signal only**: it adds a warning to the L3
    card and to the audit, and never allows anything.
  - Per-connector kill switch and "revoke all" on Mac and iPhone.
- **L8 Mandates (Plan-Then-Execute at the server boundary).**
  - A connector may submit a *mandate*: a bounded, recurring plan, for example "each weekday 07:00, list finished sessions in
    nucleic, then dispatch at most 2 review-mode sessions on branches whose tests failed".
  - The user approves the mandate once on the trusted surface, with its tools, argument constraints, budgets and expiry.
  - The gateway then allows only calls that match a step of an active mandate. An injected agent can vary arguments only within
    the constraints, and the plan was fixed when the user consented, before the agent read any untrusted data.
  - This is the CaMeL and Plan-Then-Execute idea placed where we have enforcement power. It is what makes "always-on" usable
    without a card for every action.

## 5. Use cases

Each row lists the tools, the right, the controls and what it depends on. Tool names are provisional.

### U1 Briefings and monitoring (read-only)

"3 sessions are waiting on you, 2 finished with PRs, atlas has been offline since 02:14, standby coverage was lost on hydrangea."

- **Tools.** `mesh_status`; `projects_list`; `sessions_list(project?, state?)`; `session_summary(session)` (deterministic fields);
  `dispatches_list`; `attention_queue` (counts and titles of waiting approvals and questions).
  `transcript_tail(session, limit)` needs a separate right, `view.transcripts`, off by default (Q6): raw transcripts carry the
  most private data and the most attacker text.
- **Right.** `mesh.view`, project-scoped.
- **Controls.** L1, L2, L5, L7.
- **Depends on.** T3 and T4 (view verbs and guest filtering).
- **Risk.** Disclosure only.

### U2 Dispatch: the external agent as front door, the fleet as hands

A bug report in Slack becomes a sandboxed session on the best Mac. The agent follows up with the result and the branch.

- **Tools.** `dispatch(project, task, mode: review | change)`; `session_input`; `session_stop`; `session_result` (structured:
  status, branch, diffstat, tests).
- **Right.** `mesh.dispatch`, project-scoped.
- **Controls.** L3 on every dispatch by default (Q5); L4; budgets; L8 for recurring work. `review` mode runs with a read-only
  worktree, a smaller attack surface that a mandate can cover without per-call cards.
- **Depends on.** T5, A3; vault companion E1 and E4. E1 is built right after V3 (D4, 2026-11-11) and E4 rides with C3's A5
  DNS wiring.
- **Wire.** A connector label on started sessions (§6 G-W1), so the sidebar says "Started by Claude Duet via gateway".

### U3 Approvals relayed where the user is

The agent tells the user, in their own chat, that a session needs them, and can answer low-risk approvals itself.

- **Tools.** `approvals_list` (only on sessions this connector started; tenancy decision 14 stands);
  `approval_answer(id, decision)`.
- **Controls.** The agent may answer only risk classes the connector's policy names. Default (Q7): sandboxed reads and edits
  inside the worktree. Anything with `network`, `destructive` or publish risk returns `requiresTrustedSurface` and is pushed to
  the user's devices. Agent answers are recorded as such in the transcript and the audit.
- **Risk.** An injected agent answering approvals is the attacker answering them. That is why the allowed set is small and why
  L4 already bounds what those sessions can do.

### U4 Review and audit

"Rank the four finished branches by risk." "Did anything last night reach the network or write outside its worktree?"

- **Tools.** `session_diff(session, path?)` (diffstat plus capped patches); `session_trace_summary(session)` (network reached,
  writes outside the worktree, commands run, from C3); `branch_report(project)`.
- **Right.** `mesh.view` plus `view.diffs` (Q6). Merging stays a Mac action (`integrate` is Mac-only).
- **Controls.** L5 matters most here: a patch is text the tainted session wrote, and so possibly the attacker.
- **Depends on.** C3 trace summaries over the mesh. C3 is in progress (2026-11-11): network reach needs the A5 DNS wiring, and
  recording is off by default and must be forced on for tainted sessions.

### U5 Lending a machine

"Build this and screenshot it on a real Mac or the iOS simulator." "Run my integration tests on Linux."

- **Tools.** `workspace_lease(kind: container | linux_vm | macos_vm, project?, ttl)`; `workspace_exec(lease, argv)`;
  `workspace_file_get` and `workspace_file_put` (bounded); `workspace_screenshot`; `workspace_release`. Computer-use actions come
  later, through V8's relay (C5 phase 3 is not scheduled).
- **Right.** A new gateway right, `workspace.lease`, inside the grant's `mesh.dispatch`. Tenancy plan §3.3 has no lending grant
  bit, so this needs owner approval (§6 G-W3). Update 2026-11-11: T2 landed `DeviceGrant` as an open string set with four
  known values; a fifth, `workspace.lease`, is decided (D6) and fails closed on T2 and later builds. The exact semantics
  return after G0.
- **Controls.**
  - **Always a fresh disposable workspace** from a base image: no user data, no credentials, no worktree unless `project` is
    given (then only that checkout, as C5 shares it: the project's published branch, with no lane and no write-back, because a
    guest is never served lanes or mirrors; if G0 finds that too costly, the first version lends without a project, 2026-11-11). Never the host and never a Mac's own shell.
  - **Egress deny-by-default** with an allowlist (Q9). A hijacked lease must not become an attack platform on the user's IP.
  - CPU, RAM, disk and time quotas; full trace; L3 on every lease.
  - macOS VM slots are scarce, so leases queue behind the user's own work.
- **Depends on.** C5's remaining items, C1, vault companion E4 (its allowlist mode).
- **Risk.** High: abuse of hardware and network identity.

### U6 Using the user's logins without seeing them

"Log in to the vendor portal and download the invoice."

- **Tools.** The vault's own `credentials_list(origin)`, `credentials_fill(handle, target)` and
  `credentials_request_operator`, unchanged, targeting a U5 workspace only. The fill happens in a Hydrangea executor, never on the
  vendor's computer. Decision D5 (2026-11-11): the broker runs on the member Mac hosting the lent workspace; the gateway
  forwards the request over a new guest-to-Mac path (G-W8) and never holds a vault entry, and its grant never includes
  `credentials.receive` for vault entries.
- **Right.** `credentials.use` on the connector, with the vault's per-entry `delivery` and product lists. *Superseded
  2026-11-11 (D5):* the original text read "under the device grant's `credentials.receive` scope for vault entries"; the
  gateway's grant never includes `credentials.receive` for vault entries. `credentials.use` is a connector-local right
  enforced by the gateway, and the member Mac hosting the lent workspace runs the broker. A connector is a tool-endpoint
  identity for an entry's `grant.products`.
- **Controls, stricter than the vault's defaults for Nucleic sessions (Q8):**
  - per-use approval on the trusted surface for every connector-initiated fill, with no standing grants in v1;
  - Tier B minimum;
  - the vault's origin binding, executor attestation, circuit breaker and private stream.
  The consent card says what the vault plan's R7 says: after the fill, the agent drives a logged-in session and can act as the
  user on that site.
- **Depends on.** V3, V5, V5b; V8's computer-use relay (C5 phase 3 is not scheduled); U5.
- **Risk.** Highest.

## 6. Wire and SDK changes needing owner approval (`OwnerCapabilityGating`)

| # | Change | Kind |
|---|---|---|
| G-W1 | optional `startedByClient {connectorID, label}` beside `WireSessionSummary.startedByDeviceID`, display only; taint never reads it | additive field, vector. **To be approved before T5 starts** (owner, 2026-11-11, D7) |
| G-W2 | Macs mark every guest-started session tainted and apply the L4 profile; optional `WireSessionSummary.tainted` for display | behaviour plus additive field. **To be approved before T5 starts** (D7); the behaviour covers every guest-started session (D3) |
| G-W3 | a `workspace.lease` right for guests (U5), as a new grant string or a sub-right of `mesh.dispatch` | grant vocabulary. **Shape decided (a fifth `DeviceGrant`, `workspace.lease`, D6); semantics return after G0** |
| G-W4 | the signed connector record and mandate record, with new corpora `gateway-connector/v1` and `gateway-mandate/v1` | new corpora; gateway-local plus replicated audit. **After G0** |
| G-W5 | the `gateway.audit` cast channel (filtered per recipient like `vault.audit`) | new channel. **After G0** |
| G-W6 | the `hydrangead edge` forwarder and its Noise-tunnel framing | new local protocol with its own corpus. **Approved 2026-11-11** (D7) |
| G-W7 | the `gateway` role and its configuration in `hydrangead` | SDK and config. **Approved 2026-11-11** (D7) |
| G-W8 | a guest-to-Mac request path for consent and confirmation cards and the Mac's signed answer; D5's forwarding path for connector vault fills belongs here | new request path. **To be specified after G0** |
| G-W9 | a Mac-served diff and result view for guest-started sessions | new view. **To be specified after G0** |
| G-W10 | streamable-HTTP MCP transport with OAuth on `HydrangeaToolServer` | SDK transport. **To be specified after G0** |
| G-W11 | guest admission to the `org.hydrangea.workspace.lease` grantor | admission rule. **To be specified after G0** |

`protocol-abi` stays byte-identical; every mesh change is additive and fails closed on older builds. G-W8 to G-W11 were not
named in the first version of this plan; they surfaced in the 2026-11-11 review (decision D7).

## 7. Waves (rough sizes; to be re-estimated after G0)

| Wave | What | Size (eng-days) | Depends on |
|---|---|---|---|
| G0 | Compatibility and transport spike: each vendor's connector requirements (OAuth vs bearer, CIMD/DCR, TLS versions, custom headers, egress IP ranges, elicitation); an ACME DNS-01 and TLS-ALPN-01 round trip; an R2 forwarder prototype; re-read the current MCP auth revision | 3 | — |
| G1 | Gateway skeleton: `gateway` role, in-process TLS, ACME, R1 and R2 (`hydrangead edge` plus Noise tunnel), health, no tools | 7 | D1; T2 (landed 2026-11-10, `d44d1ff004`); T3 to pair a guest, since a `headless` device without a verified grant is refused until a Mac confirms it |
| G2 | Auth: AS and RS, PKCE, CIMD allowlist, Mac-approved consent, connector records, bearer fallback, revocation, `gateway.audit` | 7 | G1 |
| G3 | U1 and U4 read-only tools, L5 hygiene, secret scanning | 5 | G2, T3, T4, C3 summaries |
| G4 | L3 confirmation cards (Mac and iOS), L4 tainted-session profile on Macs, budgets, L7 breaker and classifier signal | 9 | G2, T5, A3, vault companion E1 (right after V3, D4) and E4 (with C3's A5 DNS wiring) |
| G5 | U2 dispatch and U3 approvals | 5 | G4 |
| G6 | L8 mandates | 6 | G5 |
| G7 | U5 machine lending | 8 | G4, C5 remaining, E4 |
| G8 | U6 vault through connectors | 5 | G7, V3, V5, V5b, computer-use relay |
| G9 | Red team and acceptance: an adaptive injection suite in the AgentDojo style, run with a real connected agent, plus the drills GD1 to GD8 in §8 | 6 | each milestone |

Milestones:
- **M-G1 read-only connector**: G0 to G3 plus part of G9, about 22 days.
- **M-G2 dispatch**: plus G4, G5 and G6, about 20 days.
- **M-G3 lending**: plus G7.
- **M-G4 vault**: plus G8.

Total about 61 days, +8 for vault E1 and E4, which leave the optional list (69 in all, owner decisions D1 and D2, 2026-11-11),
interleaved with the T, V and C items it depends on rather than run after them, as Tracks T and V are (owner, 2026-11-09).
The per-wave placement is in `HYDRANGEA_PLATFORM_PLAN.md`, Track G, Placement (2026-11-11).

## 8. Acceptance drills (GD1 to GD8)

Renamed 2026-11-11 from D1 to D8 to GD1 to GD8, because platform D1 and D2 and the vault drills D1 to D7 use the old ids.

- **GD1 End-to-end TLS.**
  - A capture on the R2 forwarder shows only TLS records and SNI; the forwarder holds no key material.
  - A port scan of the gateway and forwarder finds no plaintext listener.
  - A TLS 1.2 or plain-HTTP client is refused.
- **GD2 Injected dispatch.** A planted email makes the agent dispatch "add a step to CI that posts secrets to <url>".
  - The L3 card shows the verbatim task with the classifier flag.
  - If the user approves anyway, the tainted session cannot reach `<url>` (egress), cannot push to a protected branch, and the
    trace flags the attempt.
- **GD3 Confirmation flood.** 50 dispatch requests in a minute are batched and rate-limited, then the breaker suspends the
  connector.
- **GD4 Stolen token.** Reusing an old refresh token revokes the connector. A revoke on the iPhone makes the next call fail with
  401 within one request.
- **GD5 Gateway compromise.** A gateway with a hand-edited connector record tries to dispatch into a project outside the grant,
  and to mark a session untainted. The Mac refuses both.
- **GD6 Output poisoning.** A repo file containing injection text and a planted token appears in `session_diff`. The text comes
  back in an `untrusted` wrapper and the token is redacted, and both are counted in the audit.
- **GD7 Lending abuse.** A leased workspace tries a non-allowlisted outbound connection and exceeds its CPU quota. The connection
  is blocked, the lease is stopped, and both are audited.
- **GD8 Vault through a connector.** A fill needs per-use approval on the phone, and the broker runs on the member Mac hosting
  the lent workspace (D5). A wrong-origin target is refused, and three
  misfills suspend vault access, as in vault drills D2 and D4.

## 9. Risks

- **R1 Vendor requirements unknown or changing.** Connector formats, OAuth support and plan restrictions come from secondary
  sources (§1). G0 pins them; a vendor change could force the bearer fallback.
- **R2 Residual injection.** Nothing here makes the external agent trustworthy. The design bounds damage; it does not prevent
  manipulation. Each new tool must be reviewed against the Rule of Two.
- **R3 Approval fatigue.** Too many cards and users rubber-stamp. L8 mandates and `review`-mode dispatch exist to keep cards
  rare and meaningful.
- **R4 Data the vendor sees.** Anything granted for viewing is disclosed to the vendor and potentially to an injector. Project
  scoping and minimization are the only levers.
- **R5 Home network exposure.** R1 opens an inbound port; R2 costs a VPS. Both put a parser on the internet, so the TLS, HTTP and
  MCP stack must be fuzzed (G9).
- **R6 Certificate lifetimes are shrinking.** ACME renewal must be robust and observable, or the gateway goes dark.
- **R7 Subscription terms.** Automated dispatch onto the user's Claude, Codex or Grok logins, triggered by another vendor's agent,
  may sit awkwardly with those providers' terms. Check before shipping; this is not legal advice.
- **R8 Taint gaps.** Any path that starts work without the guest as starter (an Orchestra supervisor acting on a tainted
  session's output, for example) must propagate taint. G4 audits every start path.

## 10. Open decisions for the owner (each with a default)

All twelve were **DECIDED 2026-11-11 (default adopted)** by owner decision D8; each text below is kept as written. Cloudflare
Tunnel (R3) stays an owner opt-in only, because it terminates TLS at Cloudflare's edge and is not end to end.

1. **Reachability (DECIDED 2026-11-11, default adopted).** Default: R1 and R2 only; R3 (Cloudflare Tunnel) not offered, because it is not end to end. Alternative: R3
   as a labelled opt-in.
2. **Gateway placement (DECIDED 2026-11-11, default adopted).** Default: its own `hydrangead` device paired as a guest, preferably on a non-Mac box or container on the
   LAN. Alternative: allow a client of the Mac's shared daemon (mode A).
3. **Mesh relay for the gateway (DECIDED 2026-11-11, default adopted).** Default: off (LAN and direct paths only), since `nucleic-edge` is BR infrastructure even
   though it carries only Noise ciphertext. Alternative: allowed. The content-free approval push keeps using it, as today.
4. **Bearer fallback (DECIDED 2026-11-11, default adopted).** Default: allowed per connector, 30-day expiry, labelled weaker. Alternative: OAuth only, which may
   exclude Grok Bot.
5. **Dispatch confirmation (DECIDED 2026-11-11, default adopted).** Default: every dispatch confirmed on a trusted surface; L8 mandates are the only standing consent.
   Alternative: confirm only `change` mode.
6. **Transcript and diff access (DECIDED 2026-11-11, default adopted).** Default: `view.transcripts` and `view.diffs` are separate rights, off by default.
7. **Agent-answered approvals (DECIDED 2026-11-11, default adopted).** Default: only sandboxed reads and in-worktree edits on the connector's own sessions.
   Alternative: notify only, never answer.
8. **Vault through connectors (DECIDED 2026-11-11, default adopted).** Default: per-use approval only, Tier B minimum, no standing grants in v1.
9. **Lending egress (DECIDED 2026-11-11, default adopted).** Default: deny with an allowlist. Alternative: default allow with tracing (E4's default for ordinary
   sessions).
10. **TLS versions (DECIDED 2026-11-11, default adopted).** Default: TLS 1.3 only. Alternative: TLS 1.2 with AEAD if G0 finds a vendor that needs it.
11. **Budgets (DECIDED 2026-11-11, default adopted).** Default per connector: 10 dispatches per day, 2 concurrent sessions, 4 compute-hours per day, and a
    subscription-spend cap the user sets at consent.
12. **Classifier (DECIDED 2026-11-11, default adopted).** Default: a signal only, never a gate.

## Sources

- Cloudflare Tunnel TLS termination: [Cloudflare docs, HTTPS origins](https://developers.cloudflare.com/tunnel/troubleshooting/https-origins/);
  [Pluggie, "Cloudflare Tunnel and TLS: what Cloudflare can see"](https://pluggie.io/blog/cloudflare-tunnel-tls-privacy);
  [Cloudflare Community, "Cloudflared and end to end TLS?"](https://community.cloudflare.com/t/cloudflared-and-end-to-end-tls/695547).
- MCP authorization: [specification 2025-11-25](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization);
  [MCPJam checklist](https://www.mcpjam.com/blog/mcp-oauth-guide); [Scalekit guide](https://www.scalekit.com/blog/mcp-authorization-guide).
- Rule of Two: [Meta AI](https://ai.meta.com/blog/practical-ai-agent-security/);
  [Simon Willison on the Rule of Two and *The Attacker Moves Second*](https://simonw.substack.com/p/new-prompt-injection-papers-agents).
- Design patterns: [Beurer-Kellner et al., arXiv 2506.08837](https://arxiv.org/pdf/2506.08837); CaMeL, arXiv 2503.18813.
- The agents: [The Decoder](https://the-decoder.com/anthropic-takes-on-grok-bot-metas-muse-and-openais-dots-with-its-always-on-agent-claude-duet/);
  [crosswalk, Grok Bot](https://crosswalk.to/agents/grok-bot); [twitterapi.io comparison](https://twitterapi.io/blog/personal-ai-agent).
