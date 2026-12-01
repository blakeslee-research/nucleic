# External agent gateway: a remote MCP surface for third-party autonomous agents (Track G)

Status: APPROVED as a track on 2026-11-11 and placed in `HYDRANGEA_PLATFORM_PLAN.md` (Track G, whose Placement bullets
interleave the waves with Tracks T and V). No product code is built. **Wave G0 DONE 2026-11-11** (`2efd086510`, results in
`docs/spikes/GATEWAY_G0_RESULTS.md`, cited below as "the results document") except the certificate round trip against a public
CA's staging endpoint, which waits for the owner's domain and DNS token (the kit's README gives the command); next is G1.
G0 re-estimated the track from 61 to 69.5 eng-days (§7). Wire items G-W6 and G-W7 are approved (G-W6's specification grew,
§6); the other wire items are staged as in decision D7 below (§6). **Updated 2026-11-12:** the owner approved the stage-one wire
items G-W4, G-W5, G-W8, G-W10 and G-W11 and decided WQ1 to WQ4 (decisions D10 to D14 below); G-W9 and G-W3 stay proposed until
their waves, G-W1 and G-W2 until before T5 starts, and the track is now 74 eng-days (§7). **Updated 2026-11-15:** the owner approved
G-W12, G-W1 and G-W2 (decision D22) and decided WQ5 to WQ8, WQ10 and WQ11 (D16 to D21), so T5 no longer waits for the owner; G-W9
and G-W3 stay proposed until their waves; G-W12's lease half waits for G-W3; and the track is now 77.5 eng-days (§7). **Updated
2026-11-15, second set:** T5's work breakdown moved G4's Mac half (about 3 eng-days) into tenancy wave T5b, so G4 is about 10 and the
track about 74.5 eng-days (§7); vault E1 is 5.5 (not 2), so E1 and E4 count 11.5 and the track with them 86. Scouted read-only at `nucleic/tidy-slate-shrew-vx0s`
`42750befbe`. Builds on Track T (`HYDRANGEA_NODE_TENANCY_PLAN.md`) and Track V (`HYDRANGEA_CREDENTIAL_VAULT_PLAN.md`).
Originally PROPOSED, 2026-11-11.

**G0 findings in this text (2026-11-11).** Where G0 corrected an earlier statement, the earlier text is kept and marked
*Corrected* or *Superseded* with the date, and each finding cites the results document by section. A statement that G0 could not
settle is marked UNKNOWN there and listed in R1 (§9). The text of §1 (the table of agents) was not revised; the corrections to it
are rows 1 to 9 of 'Conclusions for the plan' in the results document.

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
>   because gateway waves G4 and G7 need them: 69 in all. *Re-estimated 2026-11-11 after G0 (an engineering estimate, not an
>   owner decision): 69.5 eng-days for the track and 77.5 with E1 and E4, §7.*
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
>   by D6; its exact semantics return), G-W4, G-W5, and four items this plan had not named, G-W8 to G-W11 (§6). *Updated
>   2026-11-12 (D10): G-W4, G-W5, G-W8, G-W10 and G-W11 are approved; G-W3 and G-W9 stay staged; G-W1 and G-W2 are unchanged.*
> - **D8. All twelve design defaults in §10 are accepted as written.** Cloudflare Tunnel stays an owner opt-in only, because it
>   terminates TLS at Cloudflare's edge and is not end to end.

> **Owner decision (2026-11-11, third, given after the G0 spike).**
>
> - **D9. The gateway's first version supports both certificate challenges, DNS-01 and TLS-ALPN-01.** The spike found that the
>   TLS library the SDK pins gives its per-handshake callback only the server name, so answering `acme-tls/1` in process needs a
>   small ClientHello pre-parser in front of the TLS handler. That work is part of G1 (about 1.5 days in the results document's
>   estimate, counted in G1a). This chooses against the option of DNS-01 only in G1 with TLS-ALPN-01 later (results document,
>   'What the listener must support for TLS-ALPN-01 in process', option D).

> **Owner decisions (2026-11-12, fourth set).** Given after the write-ups of §6.1 to §6.10; each is the recommended option. They
> approve the first stage of the wire items and answer the four questions of §6.10.
>
> - **D10. Wire items, stage one, approved as specified in §6.** G-W4 (the connector and mandate records, §6.3), G-W5 (the
>   `gateway.audit` channel, §6.4), G-W8 (the guest-to-Mac request path, §6.5), G-W10 (MCP over HTTPS with OAuth, §6.7) and G-W11
>   (guest admission to the lease grantor, §6.8). G-W9 (results and diffs, §6.6) and G-W3 (`workspace.lease`, §6.2) stay proposed
>   until their waves, under the staged approval of D7. G-W1 and G-W2 are not touched: they are still to be approved before T5
>   starts.
> - **D11. WQ1: no workspace class is preselected for lending.** The user ticks each class (container, Linux VM, macOS VM) when
>   granting, and each Mac opts in per class (§6.10, §6.2).
> - **D12. WQ2: a lent workspace may hold a project checkout in the first version.** It is a copy of the published branch with no
>   lane and no write-back, and the approval card warns that the whole tree becomes visible to the vendor. The specification
>   estimated about 1.5 days for it. This replaces the engineering resolution of 2026-11-11 that the first version lends without a
>   project if the G0 spike finds the checkout too costly (the spike did not examine it).
> - **D13. WQ3: Macs require proof that the user approved a card.** A gateway's dispatch or lease made on a card must carry an
>   answer signed by one of the user's Macs, and the Mac checks it before accepting. The guests that must carry proofs are marked
>   by a sixth grant value (the specification names it `confirm.required`), which ships in the same build as the guest start gate
>   (tenancy wave T5). Not required for calls covered by a standing mandate. This supersedes the 2026-11-11 resolution that Macs
>   trust the gateway's grant alone and that confirmation cards are enforced only on the gateway. The specification estimated
>   about 1.5 days for it. *Partly reversed 2026-11-15 (D18, WQ7): "not required for calls covered by a standing mandate" stands,
>   but D13's "no Mac-side matcher" does not. A Mac now matches a mandate's step, project and mode and counts its daily budget; it
>   still does not check the task text. Built in G6.*
> - **D14. WQ4: a connector lasts 90 days,** renewed by an approval card on a Mac before it expires.

> **Owner decision (2026-11-14, fifth set).** Given after the write-up of §6.8a; it is the recommended option.
>
> - **D15. WQ9: every guest needs a Mac-signed approval for dispatch and lending unless its grant holds `confirm.exempt`.** The
>   sixth grant value is `confirm.exempt`, not `confirm.required`: the guests that are *exempt* are marked, and every other guest
>   must carry the proof. This replaces the grant value of D13 (the specification named it `confirm.required`); the intent of D13
>   is unchanged. An older Mac can only remove the exemption, which makes the guest stricter, so the safe default holds on every
>   build, and a guest product that is not a gateway can still be exempted. Wire item G-W12 itself is still PROPOSED, and
>   questions WQ5 to WQ8, WQ10 and WQ11 are still open. *Updated 2026-11-15: G-W12 is approved (D22), and WQ5 to WQ8, WQ10 and
>   WQ11 are decided (D16 to D21).*

> **Owner decisions (2026-11-15, sixth set).** Given after the write-up of §6.8a; each is the recommended option, put as a
> multiple-choice question. They answer WQ5 to WQ8, WQ10 and WQ11 and approve G-W12, G-W1 and G-W2, so the list to approve before
> T5 starts (§6.10) is empty and T5 no longer waits for the owner. §6.8a is written at the option chosen in each case.
>
> - **D16. WQ5: 'Named Mac, once' (§6.10 (a)).** The gateway picks the Mac before it asks, the card says "Runs on <Mac>", and only
>   that Mac accepts the approval, once, within 15 minutes. If that Mac goes away first, the agent asks again. Chosen over a
>   one-time code from the named Mac (about 0.5 day more), over the approving Mac keeping the approval (1 to 1.5 days more), and
>   over any Mac accepting it once (about 0.25 day less).
> - **D17. WQ6: 'Task, branch, model, effort' (§6.10 (a)).** The task text, the project, review or change mode, the starting
>   branch, the model and the effort are all on the card, and the Mac checks all of them. Where the gateway names none of the
>   branch, model or effort, the card shows "<Mac>'s default". Chosen over fixing only the task text, the project and the mode.
> - **D18. WQ7: 'Step, project, mode, budget' (§6.10 (a)).** A mandate in force must have a dispatch or lease step that allows this
>   project and mode (review, unless the step says change), and this Mac must be under the mandate's daily budget. The task text is
>   not checked. The budget is per Mac, so the most a mandate can run in a day is the budget times the number of Macs. About half a
>   day, built in G6. **This partly reverses D13's "no Mac-side matcher"** (the note under D13 above). Chosen over checking only
>   that the mandate is signed, in force and for this gateway, over no mandates for such gateways, and over also matching the task
>   text (about 1 day more).
> - **D19. WQ8: 'Only you answer risky prompts' (§6.10 (b)).** After the owner approves a task the gateway may type messages into
>   the session, but any prompt beyond sandboxed reads and edits inside the worktree, and every plan review or question, comes back
>   to the owner. Chosen over letting the gateway answer the session's prompts as well, and over a card for every message (about
>   1 day more).
> - **D20. WQ10: 'Touch ID and Face ID' (§6.10 (a)).** An approval is minted only after Touch ID or the password on a Mac, or
>   Face ID or the passcode on a phone. An older phone's answer does not count until the app is updated, which needs a new phone
>   capability on the wire. About 1 day, built in G4. Chosen over proof on phones only (about 0.25 day less) and over a click or
>   tap (about 1 day less).
> - **D21. WQ11: 'Scroll to the end' (§6.10 (a)).** Approve stays disabled until the owner has scrolled to the end of the task
>   text, on the Mac and on the phone. An older phone gets the card only when the whole text fits. About three quarters of a day,
>   built in G4. Chosen over capping the task text at about 2 KB and over a card that says how much is hidden (each about half a
>   day less).
> - **D22. G-W12, G-W1 and G-W2 are approved, as specified in §6.8a and §6, together with D16 to D21.** G-W12 is the Mac-signed
>   start permit, the `gatewayProof` field on a guest's start and the corpus `gateway-start-permit/v1`. G-W1 is the display-only
>   `startedByClient` label. G-W2 is the taint behaviour and `WireSessionSummary.tainted`. G-W12's lease half waits for G-W3
>   (still proposed). G-W12 is about 7 eng-days in all, 3.5 of them in T5 (§6.8a (g)). The owner accepted that size on the same
>   day; the decision is recorded in the platform plan's Decisions table ('Sizes accepted').

**Engineering resolutions (2026-11-11).** Design-level, recorded beside the decisions; the platform plan's Track G repeats
them. The gateway is its own device paired as a Track T guest, and its grant never holds `mesh.runner`: runner guests receive
project keys and own sessions, which the gateway must not. A gateway cannot reach any Mac before T3, because since T2 a
`headless` device with no verified grant is refused until a Mac confirms it. `view.transcripts`, `view.diffs` and
`credentials.use` are connector-local rights enforced only by the gateway (`mesh.view` already includes transcripts on the Mac
side). Confirmation cards and mandates are enforced only on the gateway, so a compromised gateway can skip them; the Mac-side
ceiling is the grant plus taint (a recorded risk). *Superseded in part 2026-11-12 (D13): for a guest whose grant holds
`confirm.required`, a dispatch or lease made on a card must carry an answer signed by a member Mac, and the Mac checks it, so a
compromised gateway can no longer skip those cards. Calls covered by a mandate, and every other state-changing call, stay
enforced on the gateway only.* Lending with a project checkout to a guest uses the project's published
branch with no lane and no write-back, because a guest is never served lanes or mirrors; if the G0 spike finds that too
costly, the first version lends without a project. *Decided 2026-11-12 (D12): the first version offers the checkout, and the
spike's not examining its cost no longer matters.* T4 is built as an in-process node view layer that both the control verbs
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

**G0 findings for §2.2 (2026-11-11; results document, 'Experiment 2', 'Certificate findings' and 'Plan §2.2 and §2.3
statements').**
- **Every vendor needs a public HTTPS endpoint (confirmed).** xAI, OpenAI and Anthropic all document connecting from their own
  clouds; Grok Bot connects from Cursor's servers. Two vendors publish source ranges (§2.4 lists them); an optional per-vendor
  source filter at R1 and R2 is possible and is not a security boundary, because OpenAI's own page says an IP allowlist does not
  replace authentication.
- **R2 is confirmed by the prototype, which ran against a local ACME test CA with a Noise IK stand-in for the Hydrangea channel.**
  The forwarder reads the TLS record layer only far enough to parse the ClientHello, holds no certificate or key, and sees no
  plaintext: a capture on the forwarder found the plaintext marker 0 times on 443 and 0 times on the tunnel port, and the SNI
  string 0 times on the tunnel port (5 times on 443). The client's source address travels in the tunnel's stream-open frame
  (`OPEN`) and never in the TLS byte stream, so the gateway's rate limits and audit read the connection's remote address.
- **The per-source rate limit is shared by a vendor's NATed egress.** Vendor egress is a few shared addresses. Set the limit above
  the vendor's real connection rate, and never throttle the CA's validation connections, which TLS-ALPN-01 sends through the same
  path (the prototype's limit admitted 41 of 400 connections in one burst from one source).
- **Cost.** About 0.4 ms added per handshake and 0.2 ms per warm request on a LAN, plus one gateway-to-forwarder round trip per TLS
  round trip on a real path. The tunnel is not resumable: a drop resets every client connection, because the TLS session lives in
  the gateway (the prototype redialled in about 116 ms and failed 1 of 400 new requests). The connector UI says so, and vendor
  retries must be safe (idempotent reads, pending handles for anything else, §5).
- **Listener rules for R1 and R2, found by the malformed-input cases.** The gateway listener alone (R1 has no forwarder) must:
  1. never answer plain HTTP with a plaintext error (the Go listener answered a plain HTTP request with a plaintext `400`;
     non-TLS bytes get a close, nothing written);
  2. answer an unknown, missing or empty server name with the TLS alert `unrecognized_name` (112), not `internal_error` (80);
  3. match the server name case-insensitively, normalising once (the prototype's own certificate match was case sensitive and
     failed an upper case SNI);
  4. bound everything before allocating: one deadline for the whole ClientHello, a size cap (16 KiB in the prototype) and a
     record-count cap, a strict parse (duplicate extensions, two `host_name` entries, trailing bytes, length overruns), and a
     pending-connection cap with a per-source token bucket in a bounded table;
  5. listen dual stack, with both A and AAAA records reaching the forwarder.
- **Encrypted ClientHello.** A client uses ECH only when the name's DNS HTTPS record carries an ECH configuration, which the
  gateway never publishes, so the first version sees none. If R3 is ever offered, a CDN-proxied zone may add ECH by itself.
- **IP-address certificates are out of the first version.** They exist (generally available 2026-01-15) but only as 160-hour
  certificates from the `shortlived` profile, validated by HTTP-01 or TLS-ALPN-01 and not DNS-01, and no vendor documents
  accepting an IP-literal MCP URL (UNKNOWN, live question L13).

### 2.3 TLS and certificates

- **TLS 1.3 only** by default; TLS 1.2 with ECDHE plus AEAD only if G0 finds a vendor that needs it (Q10). No plaintext port is
  opened, including no port-80 redirect. HSTS is set on every response. *G0 (2026-11-11):* no vendor documents its client TLS
  versions, so the default stays unproven (UNKNOWN, live question L1). The prototype's TLS 1.3 only listener worked, and
  Pebble's TLS-ALPN-01 validator completed against it; whether Let's Encrypt's validator does is settled only by the staging
  round trip (L15). The CA's validator must negotiate TLS 1.2 or higher (RFC 8737).
- **ACME in `hydrangead`**, using swift-crypto and swift-certificates (both already resolved; neither includes an ACME client, so
  the client is ours to write). **Both challenge types are in the first version (owner decision D9, 2026-11-11):**
  - **DNS-01** (default): works for R1 and R2 and needs no inbound port, but needs DNS-provider API credentials. Those
    credentials are scoped to one TXT record where the provider allows it, and stored in the gateway's `SecretStore`.
  - **TLS-ALPN-01**: works through R2's passthrough because it rides the TLS port, and needs no DNS token. It needs the public
    443 to reach the gateway, and the forwarder must route `acme-tls/1` hellos by SNI like any other. *Corrected 2026-11-11
    (G0): the original text assumed the same listener selects a certificate per handshake. The pinned TLS library's
    per-handshake callback (`sslContextCallback`, revision `bc3bd900` of the `Joannis/swift-nio-ssl` fork) receives the server
    name only, and ALPN is a static list. The listener therefore gets a small ClientHello pre-parser in a NIO handler ahead of
    the TLS handler. It reads the SNI and the ALPN list and installs one of two server handlers per connection: the normal one,
    or a challenge one that offers only `acme-tls/1` with the self-signed challenge certificate (critical `acmeIdentifier`
    extension). The same parser serves the forwarder (about 1.5 days, counted in G1a).* Challenge certificates live in memory
    only, for the seconds an order is pending. The responder must tolerate never being called, because the CA may reuse a valid
    authorization.
  - HTTP-01 is not offered (direction 3).
- The private key is ECDSA P-256, generated on the gateway, and never leaves it. The state that must persist is the account key,
  the certificate chain and the certificate key (1,797 bytes in the prototype), in `SecretStore`: keeping the account key keeps
  the account's rate-limit history and any CAA `accounturi`, and keeping the chain lets a restart serve at once. Renewal starts at
  one third of the remaining lifetime, because certificate lifetimes are shrinking; a failed renewal raises a mesh notice days
  before expiry. *Superseded 2026-11-11 (G0) by the next four points.*
  - **Renewal.** The gateway asks for ACME Renewal Information (ARI) first and renews inside the window the CA suggests, naming
    the replaced certificate in the order, because renewals the CA coordinates through ARI are exempt from its rate limits. If
    ARI is unavailable it renews about two thirds of the way through the certificate's lifetime. A hardcoded 60 day interval
    stops being enough when the default lifetime falls (below).
  - **The mesh notice fires at the first failed renewal, not days before expiry,** and retries are spaced in minutes, not
    seconds. The prototype's retry schedule (5 s doubling to 40 s) would spend Let's Encrypt's allowance of 5 failed validations
    per identifier per hour in about two minutes, and a repeated order loop can lock the name out for days (5 certificates for
    the same identifiers per 7 days). Let's Encrypt no longer sends expiry emails (since 2025-06-04), so the gateway's own notice
    is the only warning.
  - **A failed renewal is not harmless at expiry.** The old certificate serves until it expires, and the prototype then kept
    serving the expired certificate: every new client connection failed verification for 57 seconds until a retry succeeded. A
    renewal that succeeds swaps the certificate atomically with no failed handshakes under load (about 1,090 new handshakes, one
    persistent connection and one long stream, 0 errors), because expiry is checked only at handshake.
  - **Lifetimes.** Let's Encrypt's default `classic` profile issues 64-day certificates from 2027-02-10 (authorization reuse 10
    days) and 45-day certificates from 2028-02-16 (reuse 7 hours). The industry maximum falls to 100 days on 2027-03-15 and 47
    days on 2029-03-15. The opt-in `tlsserver` profile issues 45-day certificates already.
- **CAA** records restricting issuance to the chosen CA and the gateway's ACME account (`accounturi`) are part of the setup
  checklist. *G0 (2026-11-11):* the record also carries `validationmethods=dns-01,tls-alpn-01`, so no HTTP-01 issuance is
  possible (Let's Encrypt supports both parameters). Optionally, a Certificate Transparency watch for the hostname flags
  mis-issuance.
- **A DNS token scoped to one TXT record is possible at some providers and only zone-wide at others** (results document, 'A DNS
  token scoped to one TXT record'):
  - **deSEC:** one RRset (name plus type). A token with a deny-all default policy and one policy allowing write on
    `_acme-challenge.<host>` of type `TXT`, without `perm_manage_tokens` (a restricted token holding it can free itself).
  - **AWS Route 53:** one record name, type and action, through IAM conditions on `ChangeResourceRecordSets`
    (`route53:ChangeResourceRecordSetsNormalizedRecordNames`, `...RecordTypes`, `...Actions`). Finding the zone needs read
    permissions such as `ListHostedZones`.
  - **Cloudflare:** the finest scope is one zone, so a token cannot be limited to one record. The workaround is a CNAME from
    `_acme-challenge.<host>` to a record in a separate zone used only for ACME, with the token's Edit right on that zone only,
    plus client IP filtering and an expiry. G1 ships drivers for all three.
  - A later third method, DNS-PERSIST-01, would need no DNS token at all (the TXT record is set once). It is added when a CA
    ships it; its production status at Let's Encrypt on 2026-11-11 is UNKNOWN.
- Let's Encrypt is the default CA; any ACME CA works (Google's free public CA also issues with DNS-01 but needs External Account
  Binding from a Google Cloud project, and its TLS-ALPN-01 support is UNKNOWN). *Corrected 2026-11-11 (G0):* IP-address
  certificates as an R1 path without a domain are dropped from the first version (§2.2).
- **What G0 did not settle.** The round trip against a public CA's staging endpoint (the real validator's TLS version, validation
  time and `Retry-After`, AAAA to A fallback, real DNS provider latency, the ARI endpoint and window, and a run through a real
  VPS) waits for the owner's domain and DNS token. The Swift stack must be scanned the same way as the prototype before G1 is
  accepted (R5, §9).

### 2.4 Authentication and authorization (no third-party or BR authorization server)

The gateway is both the OAuth 2.1 **resource server** and its own **authorization server**, following the MCP authorization
specification (2025-11-25, and whatever 2026-07-28 changed; G0 re-reads the current revision):

- Protected Resource Metadata (RFC 9728) and Authorization Server Metadata (RFC 8414); PKCE S256 required; resource indicators
  (RFC 8707), with the audience fixed to the gateway URL; issuer identification (RFC 9207).
- **G0 findings on the specification and the vendors (2026-11-11; results document, 'MCP authorization findings' and 'Vendor
  comparison'; vendor pages read that day, mostly undated, so a vendor can change them silently and G9 re-checks them).**
  - **The current MCP revision is 2026-07-28, and the gateway serves both it and 2025-11-25 on one endpoint.** 2026-07-28 is
    stateless: no `initialize` handshake, no `Mcp-Session-Id`, a new `server/discover` that servers must implement, and
    `Mcp-Method` and `Mcp-Name` headers on POSTs. Tasks became an extension, and server-initiated elicitation became multi
    round-trip requests (`resultType: "input_required"`). Claude documents only the 2025-03-26 to 2025-11-25 authorization
    revisions, and OpenAI links both 2025-11-25 and 2026-07-28, so a 2026-07-28-only gateway would depend on clients probing
    `server/discover`. Transport is streamable HTTP only; SSE is deprecated and all three vendors take streamable HTTP (Grok
    Bot's transport is UNKNOWN). This is G-W10's scope (§6).
  - **All three vendors take OAuth.** ChatGPT, and so Dots, cannot send a custom API key at all (it does not support
    machine-to-machine grants or customer-provided mTLS certificates). Claude's request headers are a beta for a limited set of
    organizations, entered by an organization Owner, and Duet is sold only on individual plans. Grok Bot's custom connector form
    has optional HTTP headers and also an OAuth Client ID (with a Secret field once one is entered). OAuth is the first thing
    built.
  - **Vendors are stricter than the specification, so the gateway is built to the strictest documented client.** An
    unauthenticated request must get a `401` with `WWW-Authenticate` carrying `resource_metadata` and a `scope` (Claude ignores
    the header on a `200`). The Protected Resource Metadata `resource` must equal the URL as the user typed it, path included.
    `authorization_servers` lists one issuer only (Claude uses the first entry), and the authorization server's `issuer` must match
    the metadata entry exactly (ChatGPT). `code_challenge_methods_supported` must list `S256`. The gateway emits the RFC 9207 `iss`
    parameter and advertises `authorization_response_iss_parameter_supported` from G2's first build: the specification expects to
    make it a MUST, and ChatGPT keys both its redirect URI and its CIMD `client_id` on it.
  - **Timeouts.** Claude gives the OAuth discovery, registration and token endpoints 10 seconds (30 seconds for refresh requests),
    so every OAuth endpoint answers in well under 10 seconds and nothing on `/token` waits for a Mac. The 10 seconds do not cover
    the browser's authorize page, so waiting there for a Mac card is allowed; how long a vendor waits on that page is UNKNOWN
    (live question L12).
- **Client registration.**
  - Client ID Metadata Documents (CIMD) come first, accepted only from a per-install allowlist of vendor client-ID origins. The
    allowlist starts empty and gains an entry when the user approves a connector. *Corrected 2026-11-11 (G0):* the authorization
    server meets a new `client_id` URL at the authorize request, before any approval, so the allowlist is checked **before** the
    document is fetched. The gateway fetches a document only from an `https://` origin on a compiled-in candidate list
    (`chatgpt.com`, `claude.ai`) or one the user typed on a Mac, pins public addresses for the fetch (the authorization server
    would otherwise fetch attacker-chosen URLs), and validates that the document's `client_id` matches its URL exactly and that
    the redirect URI is in it. The Mac card names the origin, and approval adds it to the allowlist. ChatGPT's `client_id` path
    varies per callback, so entries match by origin plus path pattern. The metadata advertises
    `"client_id_metadata_document_supported": true` and `"none"` in `token_endpoint_auth_methods_supported`; without both, Claude
    falls back to DCR, and a connection that fails because DCR is absent means the advertisement is wrong.
  - Dynamic Client Registration (DCR) is off by default. *Corrected 2026-11-11 (G0):* DCR is **not built**: the 2026-07-28
    revision deprecates it ("new implementations should use Client ID Metadata Documents instead"), and with CIMD advertised
    correctly neither Claude nor ChatGPT needs it.
  - Pre-registration is supported for clients that need it. *G0:* it is first class for Grok Bot, whose only documented OAuth
    option is a Client ID (and optional Secret) that the user pastes into the form, so G2 supports a pre-registered client for
    it. ChatGPT also supports predefined clients, and Claude has "Use your own OAuth client".
  - **Facts the vendors' pages state, with their sources** (page URLs are in the results document's source table, ids in the first
    column; all read 2026-11-11):

    | Source | Fact |
    |---|---|
    | O3, OpenAI, Plugin authentication (`https://developers.openai.com/plugins/build/auth`) | ChatGPT CIMD `client_id` `https://chatgpt.com/oauth/client.json`, or the callback-specific `https://chatgpt.com/oauth/{callback_id}/client.json`, chosen by whether the authorization server supports issuer identification. Redirect URI `https://chatgpt.com/connector/oauth/{callback_id}` without `iss`, `https://chatgpt.com/connector_platform_oauth_redirect` with it; a missing or mismatched `iss` is rejected by exact string comparison. S256 required; `resource` appended to both the authorization and token requests. ChatGPT also presents an OpenAI-managed mTLS client certificate with SAN `mtls.prod.connectors.openai.com` |
    | O5, OpenAI, IP addresses (`https://developers.openai.com/api/docs/guides/ip-addresses`) | Source ranges are published at `https://openai.com/chatgpt-connectors.json` and "can change" |
    | A4, Anthropic, Authentication for connectors (`https://claude.com/docs/connectors/building/authentication.md`) | Redirect URI `https://claude.ai/api/mcp/auth_callback` for claude.ai, Desktop, mobile and Cowork; Claude Code uses a port-agnostic loopback and the CIMD `https://claude.ai/oauth/claude-code-client-metadata`. Hosted surfaces use a CIMD that Anthropic hosts, whose URL is UNKNOWN (live question L9). CIMD is used only when the metadata advertises both values above, else DCR. Outbound traffic originates from `160.79.104.0/21`. S256 on every authorization request; refresh up to 5 minutes before expiry |
    | A5, Anthropic, IP addresses (`https://platform.claude.com/docs/en/api/ip-addresses`) | Outbound ranges `160.79.104.0/21` and `153.61.208.0/20` |
    | X3 and X4, xAI, Grok Bot (`https://docs.x.ai/grok-bot/computer-and-apps`, `https://docs.x.ai/grok-bot/security`) | Grok Bot connects from Cursor's servers; dedicated per-customer IPs are not available and ranges come from the account team; Cursor's connector backend holds the OAuth tokens and Bots invoke tools without receiving them. The redirect URI and the `client_id` behaviour with no Client ID are UNKNOWN (live question L3) |

    Because Cursor holds Grok Bot's tokens, the consent card's "who sees this" names Cursor as well as xAI (A7, §3).
- **Consent never happens in the browser alone.** The gateway's authorize page:
  - shows a short code and the requested rights;
  - raises a card on every member Mac (and, through the content-free push, the iPhone): "Claude Duet (claude.ai) wants to
    connect: view sessions in nucleic and hydrangea; dispatch with confirmation", with the same code;
  - completes the redirect only after the user approves on a member device with device authentication (Touch ID or Face ID).
  The approving Mac signs the connector record. The gateway has no passwords and no user accounts. *G0 (2026-11-11):* the
  specification requires the authorize page to show the redirect URI's hostname, and the consent-page rules written for proxy
  servers cost nothing to follow here (name the client, show the redirect URI, CSRF protection, `frame-ancestors`).
- **Tokens.**
  - Access tokens last 15 minutes and are audience-bound; refresh tokens rotate on every use. A reused refresh token revokes the
    whole connector (token theft signal). *G0 (2026-11-11):* rotation is confirmed (a MUST for public clients, and both CIMD
    clients are public), and Claude refreshes up to 5 minutes early, so a 15-minute token means a refresh about every 10 minutes.
    Whether a vendor ever retries a refresh with the old token after a lost response is UNKNOWN (live question L10); if one
    does, revoke on reuse disconnects a healthy connector. Until G9 tests it, the gateway accepts the immediately previous
    refresh token once, within a short window, when the new one was never used. Drill GD4 stays the target and is re-run with
    the window in place.
  - Tokens are stored hashed. They are never forwarded anywhere: the gateway reaches the mesh with its own Noise identity, never
    with the vendor's token (the MCP specification forbids token passthrough).
- **Bearer fallback (Q4).** For a client that accepts only a static header, a Mac can mint a per-connector 256-bit token:
  - shown once, stored hashed, 30-day expiry, bound to one connector's rights;
  - labelled weaker in the UI, because it does not rotate.
  - *Corrected 2026-11-11 (G0):* the original premise, that a client may accept only a static header, is refuted: no named
    agent is header-only, so the static bearer header is no general fallback. The §10 default stays as decided (D8), and the
    fallback now matters only for the one vendor whose form also accepts headers (Grok Bot, which also has OAuth). It is built
    after OAuth.
- **Revocation** from any member Mac or the iPhone, per connector or "all". It takes effect on the next request, because the
  gateway checks the connector revision on every call. Whether a vendor's own "disconnect" calls any endpoint on the gateway is
  UNKNOWN (live question L11).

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
| A7 | **The vendor** | sees everything handed to its agent. *G0 (2026-11-11):* for Grok Bot, Cursor also holds the OAuth tokens and reaches the server from Cursor's servers, so "the vendor" includes Cursor; OpenAI keeps connected-app MCP calls and results in compliance records, and xAI keeps Action Recording for 90 days when it is on | not defended; bounded by grants and minimization, and stated in the consent UI, which names Cursor as well as xAI for Grok Bot |

## 4. Prompt-injection strategy

### 4.1 What the research says (summary)

- **Detection does not hold up against adaptive attackers.** *The Attacker Moves Second* (Nasr, Carlini et al., Oct 2025)
  bypassed most published prompt-injection and jailbreak defenses with adaptive attacks. Classifiers, "spotlighting" and system
  prompt hardening are useful signals but cannot be a security boundary. *Corrected 2026-11-11 (G0, results document, 'Prompt-
  injection findings'):* the paper bypassed 12 recent defenses, with attack success above 90% for most of them, not "most
  published" ones. The conclusion stands (decision Q12: a classifier is a signal, never a boundary).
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
  comes from that architecture, not from detection. *G0 (2026-11-11):* the paper reports 77% of AgentDojo tasks solved with
  provable security, against 84% for an undefended system; the "DeepMind" attribution was not checked against the authors'
  affiliations.
- **MCP-specific attacks:** tool poisoning (instructions hidden in tool descriptions), rug pulls (descriptions that change after
  approval), cross-server shadowing, confused deputies and token passthrough. *G0 (2026-11-11):* the confused deputy and token
  passthrough sections are confirmed in the MCP 2026-07-28 security best practices. Tool poisoning, rug pulls and cross-server
  shadowing are not sourced in the specification pages G0 read (UNKNOWN as named attacks; the specification only says client-side
  that tool annotations are untrusted unless the server is trusted), and L1's static, versioned descriptions stay right
  regardless.
- **G0 checked the other citations (2026-11-11).** The Rule of Two (Meta, 2025-10-31), the six design-pattern names and the
  Plan-Then-Execute caveat match their sources, and AgentDojo's 97 tasks and 629 security test cases fit the shape of G9's
  adaptive suite. The lethal trifecta was not re-read; the design depends on it only through the Rule of Two. No post-2025
  adaptive-attack paper was searched for, so G9 searches for one. **One new requirement:** every id the gateway hands out
  (dispatch id, session handle, approval id, lease id, confirmation id) is bound to the calling connector and checked against it
  on every use, and possession of a handle is never treated as authentication (MCP 2026-07-28, state handle hijacking: servers
  MUST NOT treat possession of a state handle as authentication). This is added to L6 below.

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
    *Corrected 2026-11-13 (D10, G-W8):* only the leg from a Mac to the user's phones is the existing approval path
    (`approvalRequested` and `approvalRespond`); the gateway reaches a Mac over a new path, the `org.hydrangea.gateway` view of
    G-W8 (§6.5), because a guest had no way to ask a Mac to show anything, and on the Mac the card is a new request source on A3's
    pipeline.
  - Timeout means deny. "Allow always" is never offered for dispatches (the vault's `forbidsRememberedAllow` pattern); standing
    consent exists only as an L8 mandate. *Corrected 2026-11-13 (D10, G-W8):* the phone receives the card as an ordinary
    `ApprovalRequest` with risk `.network`, and the iPhone's approval card offers "Allow always…" on every approval that is not
    `.destructive` (`ios/NucleicRemote/NucleicRemote/Views/ApprovalCardView.swift`), so it is offered there; G-W8 counts an
    "Allow always" answer as a single allow (§6.5; `forbidsRememberedAllow` is not in code yet).
  - **Anti-flooding.** Confirmations from one connector are batched and rate-limited. More than N denials or timeouts in M minutes
    trips the L7 breaker, so an attacker cannot induce fatigue and then slip one through.
  - MCP elicitation, where a vendor's client supports it, may *mirror* the card in the vendor's app, but it never counts as the
    approval. *G0 (2026-11-11):* in MCP 2026-07-28 server-initiated elicitation is replaced by multi round-trip requests
    (`resultType: "input_required"`), and no vendor documents supporting either (UNKNOWN), so the mirror is optional.
  - **Vendor-side confirmations are not a boundary.** ChatGPT lets a user remember a write approval for a whole conversation, and
    Grok Bot's Auto Review is on by default so that most actions go ahead on their own. This supports the cards on our own
    surface. The cards are returned to the agent as a pending handle (§5).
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
    *G0 (2026-11-11):* Claude cuts a tool result at about 150,000 characters, so the per-response cap sits well below that.
  - The consent card states plainly that anything granted for viewing may reach anyone who can get text in front of the agent.
- **L6 Identity and transport.** §2.2 to §2.4: TLS, OAuth with short audience-bound tokens, the signed connector record, the
  guest-grant ceiling, and a gateway that is a separate device. *Added 2026-11-11 (G0):* **handles are not credentials.** Every
  id the gateway returns to an agent (dispatch id, session handle, approval id, lease id, confirmation id) is random, bound to
  the calling connector when it is minted, and checked against the calling connector on every use. A handle presented by
  another connector is refused as if it did not exist.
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

**Vendor limits that shape every use case (G0, 2026-11-11; results document, 'Vendor comparison' and 'What this changes in G1
to G8').**
- **A tool call cannot wait for a human.** Anthropic documents 240 seconds per tool call, and Claude supports no tasks or other
  draft capabilities. A tool call that needs a confirmation on a Mac (L3) therefore returns a PENDING handle at once, for
  example `{status: "awaiting_confirmation", handle}`, and the agent polls a `confirmation_status(handle)` tool (or the
  multi round-trip pattern where a client supports it). Pending confirmations that expire count as timeouts for the L7
  breaker. The OAuth endpoints answer in seconds (§2.4); nothing waits for a Mac there either.
- **Dispatch and workspace execution are asynchronous and polled.** `dispatch`, `session_input` and `session_stop` return at
  once; `session_result` is a poll; `workspace_exec` returns a handle and is polled. The MCP Tasks extension is a later option,
  not needed.
- **Results stay below about 150,000 characters** (Claude's documented cut). `workspace_file_get` and screenshots fit under the
  same cap; Claude supports image results.
- **Read tools carry the read-only hint** (`readOnlyHint`): ChatGPT treats a tool without it as a write action and asks for
  confirmation. The U1 and U4 tools are marked read-only and the state-changing tools are left unmarked, so both sides confirm
  them. `tools/list` is in a deterministic order, and every tool has explicit input and output schemas.
- **Ids returned to the agent are bound to the connector** (L6). The tool-count limits and name or description lengths of every
  vendor are UNKNOWN (live questions L4, L7, L9).

### U1 Briefings and monitoring (read-only)

"3 sessions are waiting on you, 2 finished with PRs, atlas has been offline since 02:14, standby coverage was lost on hydrangea."

- **Tools.** `mesh_status`; `projects_list`; `sessions_list(project?, state?)`; `session_summary(session)` (deterministic fields);
  `dispatches_list`; `attention_queue` (counts and titles of waiting approvals and questions).
  `transcript_tail(session, limit)` needs a separate right, `view.transcripts`, off by default (Q6): raw transcripts carry the
  most private data and the most attacker text.
- **Right.** `mesh.view`, project-scoped.
- **Controls.** L1, L2, L5, L7. Every tool carries `readOnlyHint` (G0, 2026-11-11).
- **Depends on.** T3 and T4 (view verbs and guest filtering).
- **Risk.** Disclosure only.

### U2 Dispatch: the external agent as front door, the fleet as hands

A bug report in Slack becomes a sandboxed session on the best Mac. The agent follows up with the result and the branch.

- **Tools.** `dispatch(project, task, mode: review | change)`; `session_input`; `session_stop`; `session_result` (structured:
  status, branch, diffstat, tests). *G0 (2026-11-11):* `dispatch` returns a pending handle at once while the card waits on a
  Mac (above), and `session_result` is a poll.
- **Right.** `mesh.dispatch`, project-scoped.
- **Controls.** L3 on every dispatch by default (Q5); L4; budgets; L8 for recurring work. `review` mode runs with a read-only
  worktree, a smaller attack surface that a mandate can cover without per-call cards.
- **Depends on.** T5, A3; vault companion E1 and E4. E1 is built right after V3 (D4, 2026-11-11) and E4 rides with C3's A5
  DNS wiring. *2026-11-15:* the Mac half is T5b, built after E1, the vault plan's proxy-secret wave and E4 (tenancy decision ai).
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
  later, through V8's relay (C5 phase 3 is not scheduled). *G0 (2026-11-11):* `workspace_exec` is asynchronous and polled, under
  the 240-second tool-call ceiling, and `workspace_lease` and lease ids are bound to the connector.
- **Right.** A new gateway right, `workspace.lease`, inside the grant's `mesh.dispatch`. Tenancy plan §3.3 has no lending grant
  bit, so this needs owner approval (§6 G-W3). Update 2026-11-11: T2 landed `DeviceGrant` as an open string set with four
  known values; a fifth, `workspace.lease`, is decided (D6) and fails closed on T2 and later builds. *Corrected 2026-11-13:* it
  is a grant value of its own, not part of `mesh.dispatch` (D6), and its semantics, written after G0, are in §6.2 (G-W3, still
  proposed): no class is lent unless the user ticks it (D11).
- **Controls.**
  - **Always a fresh disposable workspace** from a base image: no user data, no credentials, no worktree unless `project` is
    given (then only that checkout, as C5 shares it: the project's published branch, with no lane and no write-back, because a
    guest is never served lanes or mirrors; if G0 finds that too costly, the first version lends without a project, 2026-11-11).
    *G0 did not examine this cost (2026-11-11). Decided 2026-11-12 (D12): the first version offers the checkout, a copy of the
    published branch with no write-back, and the lease card warns that the whole tree becomes visible to the vendor (§6.2).* Never
    the host and never a Mac's own shell.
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
| G-W1 | optional `startedByClient {connectorID, label}` beside `WireSessionSummary.startedByDeviceID`, display only; taint never reads it | additive field, vector. **Approved 2026-11-15** (D22; it was to be approved before T5 starts, owner, 2026-11-11, D7) |
| G-W2 | Macs mark every guest-started session tainted and apply the L4 profile; optional `WireSessionSummary.tainted` for display | behaviour plus additive field. **Approved 2026-11-15** (D22; it was to be approved before T5 starts, D7); the behaviour covers every guest-started session (D3) |
| G-W3 | a `workspace.lease` right for guests (U5), as a new grant string or a sub-right of `mesh.dispatch` | grant vocabulary. **Shape decided (a fifth `DeviceGrant`, `workspace.lease`, D6); semantics return after G0**. Specified in §6.2 (PROPOSED 2026-11-11, **still proposed**: approval waits for its wave, G7; WQ1 and WQ2 of its design were decided 2026-11-12, D11 and D12) |
| G-W4 | the signed connector record and mandate record, with new corpora `gateway-connector/v1` and `gateway-mandate/v1` | new corpora; gateway-local plus replicated audit. **Approved 2026-11-12** (D10), as specified in §6.3 |
| G-W5 | the `gateway.audit` cast channel (filtered per recipient like `vault.audit`) | new channel. **Approved 2026-11-12** (D10), as specified in §6.4 |
| G-W6 | the `hydrangead edge` forwarder and its Noise-tunnel framing | new local protocol with its own corpus. **Approved 2026-11-11** (D7). **Scope grown 2026-11-11 (G0):** the framing was approved as an item, and its specification now includes three rules the prototype found, listed below the table |
| G-W7 | the `gateway` role and its configuration in `hydrangead` | SDK and config. **Approved 2026-11-11** (D7) |
| G-W8 | a guest-to-Mac request path for consent and confirmation cards and the Mac's signed answer; D5's forwarding path for connector vault fills belongs here | new request path. **Approved 2026-11-12** (D10), as specified in §6.5 (D13's proof check is written into §6.5; the field that carries a proof on a guest start is not part of this approval) |
| G-W9 | a Mac-served diff and result view for guest-started sessions | new view. Specified in §6.6 (PROPOSED 2026-11-11, **still proposed**: approval waits for its wave, G3) |
| G-W10 | streamable-HTTP MCP transport with OAuth on `HydrangeaToolServer` | SDK transport. **Approved 2026-11-12** (D10), as specified in §6.7 (G0 done 2026-11-11: it was written against the session model; MCP 2026-07-28 is stateless, and the transport serves both revisions, §2.4) |
| G-W11 | guest admission to the `org.hydrangea.workspace.lease` grantor | admission rule. **Approved 2026-11-12** (D10), as specified in §6.8 (D13 adds a proof step to the per-offer rule) |
| G-W12 | D13's card proof on the wire: a Mac-signed `GatewayStartPermit` bound to one destination Mac and one card, carried in an optional `gatewayProof` on `StartChatRequest` and on `WorkspaceLeaseOffer`; the guest start and offer rebuilt by the Mac from the permit and fixed guest values; and the sixth grant value, `confirm.exempt` at the recommended answer (D13 named `confirm.required`; WQ9) | additive field on two messages, new signed record and corpus `gateway-start-permit/v1`, one grant string; a phone capability, because WQ10 (a) and WQ11 (a) were chosen. Specified in §6.8a (proposed 2026-11-13, revised the same day after an adversarial review; **approved 2026-11-15** (D22) with WQ5 to WQ8, WQ10 and WQ11 decided (D16 to D21); it was needed before T5 starts, because the check ships in T5's build; **the lease half waits for G-W3**, which is still proposed) |

`protocol-abi` stays byte-identical; every mesh change is additive and fails closed on older builds. G-W8 to G-W11 were not
named in the first version of this plan; they surfaced in the 2026-11-11 review (decision D7).

**G-W6's specification after G0 (2026-11-11; results document, 'Tunnel framing used (the input to G-W6)', 'What happens when
the tunnel drops' and 'Throughput').** The prototype's frame layer (one frame per Noise transport message in a 2-byte length
prefix; frame types `HELLO`, `OPEN`, `DATA`, `WINDOW`, `FIN`, `RST`, `PING`, `PONG`, `GOAWAY`; per-stream flow control with no
connection-level credit; `OPEN` carrying the client's address) is the input to the specification and its corpus. The
Hydrangea channel's own pairing, prologue, rekeying and replay rules were not modelled. Three rules are added to the item:
1. **A replacement rule for two gateways presenting the same key.** The prototype's forwarder replaced the session on every
   authorised connection, so two gateways with the same key took the tunnel from each other in a loop (13 tunnel-up events in a
   12-second test), each reconnect killing the other's streams. The specification names a rule, for example a generation counter
   or instance id in `HELLO`, with take-over only when the old session has missed a keepalive, tied to the standby election.
2. **A flow-control window rule.** Credit is returned in half-window steps, so a single stream gets only half a window per round
   trip, (window / 2) / round trip, as measured with 50 ms of emulated tunnel round trip:

   | Window | 1 stream, 64 MiB down | 8 streams, 8 x 32 MiB down |
   |---|---|---|
   | 256 KiB | 2.2 MiB/s (19 Mbit/s) | 17.7 MiB/s (148 Mbit/s) |
   | 1 MiB | 8.9 MiB/s (75 Mbit/s) | 71.1 MiB/s (597 Mbit/s) |

   The rule: a window at least twice the bandwidth-delay product, or credit returned in smaller steps. A residential uplink of
   50 Mbit/s at 50 ms needs about 310 KiB per stream, so a 256 KiB window starves a single large transfer and 1 MiB does not.
3. **A session-wide memory budget.** A per-stream window times the stream cap (4,096 streams x 1 MiB) is 4 GiB, so the
   specification bounds the total credit outstanding across the session.

Also from the prototype, for the same specification: keepalive `PING` every 5 seconds with the peer declared dead after 15 s of
silence (a silent gateway took 16 s to detect, during which in-flight streams stalled and new clients hung); jittered
exponential reconnect from 200 ms to 5 s; a 30-second linger bounding half close; unknown stream data answered with a reset; the
stream cap enforced by `RST`; and, with no tunnel, the forwarder closes the connection because it holds no TLS and cannot send an
HTTP error.

G0 is done (2026-11-11), so the items above that said "after G0" or "to be specified after G0" (G-W3, G-W4, G-W5, G-W8 to
G-W11) were written up and put to the owner. The write-ups are §6.1 to §6.10 below (2026-11-11): one subsection per item, the
'For approval' table (§6.9) and the questions that are the owner's (§6.10). **On 2026-11-12 the owner approved G-W4, G-W5, G-W8,
G-W10 and G-W11 as specified (D10) and answered WQ1 to WQ4 (D11 to D14).** G-W3 and G-W9 are not approved yet: they stay
proposed until their waves (G7 and G3), under the staged approval of D7.

### 6.1 Conventions shared by §6.2 to §6.8

**PROPOSED 2026-11-11; stage one approved 2026-11-12.** §6.1 to §6.10 were written as a proposal for the owner. It changes no
approved item (G-W6 and G-W7 stay approved as they are; G-W1 and G-W2 are not touched). It was written after G0 against the code
at `2efd086510`, in the files each subsection names, and not against the plans' assumptions where code exists. *On 2026-11-12
(D10) the owner approved G-W4 (§6.3), G-W5 (§6.4), G-W8 (§6.5), G-W10 (§6.7) and G-W11 (§6.8) as written; §6.2 (G-W3) and §6.6
(G-W9) stay proposed. The answers to WQ1 to WQ4 (D11 to D14) are written into §6.2, §6.3, §6.5 and §6.8 as decided behaviour.*

- **Signed records reuse the `GuestGrant` scheme** (`hydrangea/Sources/HydrangeaProtocol/Sync/GuestGrant.swift`). The canonical
  bytes are `CBOREncoder(wireDialect: .v1)` of a map of every field except `signature`. Every key is always present, so the key
  set is fixed per version; an optional string is empty when absent. Lists are normalized (sorted by UTF-8 bytes, duplicates
  removed), map keys follow RFC 8949 §4.2.1 order, integers use the shortest form, and there are no floats or tags. The
  signature is Ed25519 over a domain string, one NUL byte and the canonical bytes. Caps are checked on decode and by
  `canonicalBytes()`, list counts before de-duplication. A strictly higher `revision` for the same id replaces a lower one, and
  verification fails closed. Each corpus pins the canonical bytes, a signature written once and never regenerated, and tamper
  cases, as `hydrangea/fixtures/guest-grant/v1/README.md` describes. A change that is not additive starts a `v2/` corpus with a
  new domain.
- **Where the types live.** New records and messages go in a new directory `hydrangea/Sources/HydrangeaProtocol/Gateway/`, beside
  `Sync/` (`GuestGrant.swift`) and `Workspace/` (`WorkspaceLeaseMessages.swift`), because Macs decode them and `HydrangeaProtocol`
  is the module both sides share. The gateway's own logic goes in a new `HydrangeadGateway` target with no library product,
  beside `HydrangeadCore`.
- **New mesh traffic rides SDK live views, not new `ClientMsg` or `HostMsg` kinds,** as `org.hydrangea.workspace.lease` and the
  vault's planned `org.hydrangea.vault.fill` do, so `protocol-abi` stays byte-identical. A view is routed in
  `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift` (`HydrangeaNode.openSDKLiveView`), and a build
  that does not serve an `org.hydrangea.` namespace answers `.unsupported` (or `.forbidden` below the namespace's floor). The
  view open is the negotiation.
- **Capability bits.** The rule (`MixedVersionCapabilityGateRegression`): a bit may gate only features new in the same build as
  the bit. T3's `canEnforceGuests` keeps guests away from Macs that cannot enforce guests at all. It says nothing about features
  built after T3, so no item below gates a later feature on it. None of the seven items needs a new bit: each is negotiated by
  its view namespace or is gateway-local, and each subsection says why.
- **The two mixed-version cases every subsection answers.** (1) A Mac that advertises `canEnforceGuests` but was built without
  the item. (2) A Mac without `canEnforceGuests` (build 1042 and older): T3 withholds the gateway from it, so the gateway never
  connects to it. §6.8 records a gap in today's code for case (2).
- **Sizes.** The wave sizes in §7 were set before these specifications. Each subsection names the wave that builds the item and
  the days it adds beyond that wave's size. §7 was not changed by the write-up; §6.9 sums the additions. *2026-11-12: §7 now
  carries the additions the owner decided (G-W5, G-W8, WQ2's checkout and WQ3's proofs); §6.9 shows which are still conditional.*

### 6.2 G-W3: the `workspace.lease` grant

**PROPOSED 2026-11-11, not approved (2026-11-12: still proposed; approval waits for G7).** The shape is decided (D6): a fifth
signed `DeviceGrant`, enforced by the Mac's lease grantor, failing closed on older Macs. This subsection proposes its
semantics. Two of its choices were decided on 2026-11-12 and are written below as decided: no class is lent by default (WQ1,
D11) and a lent workspace may hold a project checkout in the first version (WQ2, D12).

**(a) Purpose.** U5 (lending a machine) and, through it, U6 (a connector's fill targets a lent workspace). Wave G7 builds it; G8
uses it.

**(b) Surface.**

| Surface | Encoding | Where in the code |
|---|---|---|
| `DeviceGrant.workspaceLease`, raw value `workspace.lease`; scope floor `control` (the floor of the lease view, `WorkspaceLeaseChannel.scopeFloor`) | one more value in the grant's `grants` list; the canonical form is unchanged | `GuestGrant.swift`: a static beside `credentialsReceive`, appended to `DeviceGrant.known`, and a `case "workspace.lease"` in `scopeFloor` under `.control` |
| Workspace-class scoping: entries `workspace-class/scratchContainer`, `workspace-class/linuxVM`, `workspace-class/macOSVM` in the grant's existing `kinds` list | strings in `kinds`; the canonical form and signing domain are unchanged | `GuestGrant.swift`: the `kinds` documentation and a helper `GuestGrant.leasableClasses` |
| Project scoping: the grant's existing `projects` list (or `all`) decides which project may be checked out in a lent workspace | unchanged | the delegate `guestProjectKeys()` approved on 2026-11-11 maps a grant's projects to the Mac's local projects |
| `WorkspaceLeaseSpec.checkout`, optional: `{project: String (a repo identity, as in `GuestGrant.projects`), source: "published"}` | additive key, encoded only when set; `source` is a raw string, and an unknown value is refused | `WorkspaceLeaseMessages.swift`, beside `WorkspaceLeaseWorktree`, which stays the member-only session-lane mount |
| `WorkspaceLeaseOffer.maxDurationSeconds` (optional `UInt64`) and `WorkspaceLeaseOffer.connectorLabel` (optional, at most 64 UTF-8 bytes, display and audit only) | additive keys | `WorkspaceLeaseOffer`, after `adopt` |
| `WorkspaceLeaseGrant.notAfter` (optional `Date`): when the grantor ends a guest lease | additive key | `WorkspaceLeaseGrant`, after `traceThrough` |
| Refusals `guestNotAdmitted`, `guestClassNotGranted`, `guestProjectNotGranted`, `guestLimit`, `guestFieldRefused`; end reason `durationReached` | raw strings (an older borrower treats an unknown refusal as any refusal and tries the next candidate) | `WorkspaceLeaseRefusal` after `duplicateLease`; `WorkspaceLeaseEndReason` after `released` |
| Mac-local policy (configuration, not wire): `guestLeasing.enabled` (default `false`), `guestLeasing.classes` (default none), `guestLeasing.maxConcurrentPerGuest` (2), `guestLeasing.maxConcurrentMacOSVM` (1), `guestLeasing.maxDurationMinutes` (60, at most 480), ceilings for `cpus`, `memoryGiB` and `diskGiB`, `guestLeasing.images` (an allowlist; default the grantor's default image per class) | node configuration | `WorkspaceLeaseConfiguration` (`hydrangea/Sources/HydrangeaWorkspaces/Lease/MeshWorkspaceLease.swift`) gains a `guest` sub-structure; the app's lease-serving settings show it |

**What holding `workspace.lease` lets a guest ask a Mac for.**
- **Kinds.** A fresh, disposable workspace of a class that the grant lists as `workspace-class/<class>` and that the Mac's
  `guestLeasing.classes` serves: `scratchContainer` (U5's `container`), `linuxVM` or `macOSVM`. Never `host`, `sessionContainer`
  or `controlContainer`, which belong to a session or are shared. A grant with `workspace.lease` and no `workspace-class/` entry
  lends nothing. **Decided 2026-11-12 (WQ1, D11): no class is preselected.** The sheet that grants or edits a guest's rights
  shows the three classes unticked, the user ticks each one when granting, and each Mac also opts in per class
  (`guestLeasing.classes` defaults to none), so a class is lent only when the grant lists it and this Mac serves it.
- **With or without a project.** Without one by default. With `checkout.project` only when the project is in the grant's
  `projects` and this Mac holds it. The grantor then copies the project's published branch, the tip a dispatch from that Mac
  would start from, into the workspace as a plain checkout: no lane, no mirror, no write-back, no git remote credentials, and the
  copy's writes are discarded at release. Results leave through `workspace_file_get`. **Decided 2026-11-12 (WQ2, D12): the first
  version offers the checkout.** The lease card names the project and warns that the whole tree becomes visible to the vendor.
- **For how long.** The lesser of `maxDurationSeconds` and `guestLeasing.maxDurationMinutes`; the grantor sets `notAfter` in the
  grant and ends the lease with `durationReached`. A lease also ends when the guest is revoked (roster tombstone), when a grant
  revision drops `workspace.lease` or the lease's class (`revoked`, reason `servingDisabled`), and in every case C5 already ends a
  lease.
- **How many at once.** Per guest and per Mac, `maxConcurrentPerGuest` in all and `maxConcurrentMacOSVM` macOS VMs. A guest lease
  never reclaims capacity the user's own sessions hold (it is refused `capacity` instead of causing `capacityReclaimed`), so
  leases queue behind the user's work as U5 requires: the gateway retries and returns a pending handle.
- **What the grantor refuses or overrides in a guest's offer.** Refused (`guestFieldRefused`, the field named in `detail`):
  `spec.worktree` (member session lanes only), `adopt`, a non-nil `ownerGeneration` or `lockIdentity`, `exec.laneOpSeq`, and
  `exec.run` (a P11 backend run is an agent run on the user's subscriptions, which only dispatch may start, under T5 and taint),
  and an `image` that is not on the allowlist. Overridden: `gateMode` forced to `enforce`; `cpus`, `memoryGiB`, `diskGiB` and
  `memoryLimitBytes` clamped to the ceilings; `logicalName` replaced by a name unique to the lease, so no warm workspace is reused
  across leases. The offer's `sessionID` is treated as an opaque lease-holder id in the guest's namespace; no session with that
  id needs to exist, and C5's fence and adoption rules are not used.

**How it composes with taint and the egress allowlist.** A guest's lease is tainted by derivation: the grantor marks it tainted
because the borrower's pin is a guest (`PairedDevice.isGuest`), never because of an offer field. A tainted lease has the gate in
`enforce` with vault companion E4's allowlist mode (package registries only; the checkout is copied, so no git fetch path is
needed); no credentials, no tool-endpoint lease and no host mounts; C3 tracing forced on, with the trace kept on the Mac as well
as sent to the borrower; the CPU, memory, disk and time quotas above; and disposal at the end. Computer use comes later through
V8's relay. A U6 fill into the workspace goes through G-W8, with the broker on this Mac (D5).

**(c) Who sends, verifies and enforces.** The gateway (the borrower) sends offers over the existing `org.hydrangea.workspace.lease`
view. The Mac's lease grantor verifies and enforces them (§6.8, G-W11), reading the guest's verified grant from its own pin and
never from the offer. The gateway enforces the connector layer first: the connector must hold `workspace.lease`, every lease
raises an L3 card, and lease ids are bound to the connector (L6). **Decided 2026-11-12 (WQ3, D13):** when the gateway's grant holds
`confirm.required`, an offer made on a card also carries the `GatewayCardAnswer` a member Mac signed for that card, and the
grantor checks it before it grants (§6.8, the proof step before the per-offer list; §6.5); a lease made under a mandate carries none.
- *Mixed versions, case (1).* A Mac on T3 or later without G7's grantor refuses the view to a guest (`.forbidden`, the T3
  requirement in §6.8). The gateway tries the next Mac, and the tool answers `no_lending_mac` when none accepts. An older build
  decodes `workspace.lease` as an unknown grant that opens nothing, and its `scopeFloor` gives the unknown value the lowest floor,
  `view`, so a pin computed there is never raised by it (the pinned scope is recomputed from the grant on every revision,
  `MeshRosterMerge.swift`).
- *Mixed versions, case (2).* Never reached (but see the finding in §6.8).
- *Capability bit.* None. Lending to guests is new in G7, so gating it on T3's `canEnforceGuests` would break the bit rule (a T3
  Mac advertises the bit and cannot lend to guests). A refusal at view open costs one round trip and acquires no workspace, so a
  new bit would only save that round trip.

**(d) Security.** A compromised gateway can ask for leases up to the grant's classes and the Mac's limits and run arbitrary
commands in a disposable, credential-free, egress-restricted workspace; that is the feature. If its grant holds `confirm.required`
(D13), it can ask only with a card answer the user approved on a Mac, so it cannot skip the lease card. It cannot get the host, a session's
worktree or lane, credentials, an agent run, another lease's warm workspace, an image off the allowlist, more time than the Mac's
ceiling, or a lease after its grant loses the right. The grant is the only signed input (by a member Mac, verified on every Mac);
the offer is authenticated by the Noise link and the guest's pin. Rollback: a lower grant revision never replaces a higher one and
a roster tombstone dominates; the grantor re-checks the grant on every offer and on every grant change. The lease messages keep
their existing caps, and the new strings are capped at 256 UTF-8 bytes (`connectorLabel` at 64). Logs carry lease, guest and
project id prefixes, the class and the decision; never `argv`, environment values, stdin or output (those go to the borrower and
the trace only).

**(e) Fixtures and tests.** `guest-grant/v1` gains an additive file set `lease-grant.*` (a grant holding `workspace.lease` and two
`workspace-class/` entries) and a tamper case `widened-class` (adds `workspace-class/macOSVM`); the existing files stay
byte-identical. `workspace-lease/v1` gains additive vectors `input-offer-guest.json` (`checkout`, `maxDurationSeconds`,
`connectorLabel`), `event-grant-guest.json` (`notAfter`) and `event-refuse-guest.json` (each new refusal). Tests: every refused
field and every override; the end at `notAfter`; the end on grant revision and on tombstone; no capacity reclaimed from member
leases; the checkout is a copy (no remote with credentials, and `laneGrants()` stays empty for guest leases); taint derived from
the pin with no offer field able to clear it.

**(f) Open choices.**
1. *Class scoping.* (a) Reuse `kinds` with the `workspace-class/` prefix (recommended): no canonical-form change, so every older
   Mac still verifies the grant. (b) A new grant field: an older build's canonical bytes would omit it, so the whole grant would
   stop verifying on every older Mac (rejected). (c) No class scoping: `workspace.lease` would include macOS VMs.
2. *Where the limits live.* (a) Mac-local policy (recommended): capacity is per Mac anyway, and a grant has no numeric fields.
   (b) Signed in the grant as `kinds` entries such as `workspace-limit/concurrent=2`: uniform across Macs, but stringly typed.
3. *Default classes* and *the project checkout* were owner questions WQ1 and WQ2 (§6.10); decided 2026-11-12: no class is
   preselected (D11), and the first version offers the checkout (D12).

**(g) Size.** G7 is 9.5 (§7): the 8 of the original wave plus about 1.5 days for the published-branch copy, which G7's size did
not include (it assumed C5's lease worktree, which follows a session lane that a guest cannot have). The 1.5 was decided with
WQ2 (D12) and is counted in §7, although G-W3 itself is not yet approved.

### 6.3 G-W4: the connector record and the mandate record

**PROPOSED 2026-11-11; APPROVED 2026-11-12 (D10).** WQ4 is decided (D14): a connector lasts 90 days.

**(a) Purpose.** The connector record is the signed form of what the user approved for one external agent (§2.1 "Connectors",
L2, L6). Every use case reads it; wave G2 builds it with consent and revocation. The mandate record is L8's Plan-Then-Execute
record (U2's recurring work); wave G6 builds it.

**(b) Surface.**

*`GatewayConnector`* (`hydrangea/Sources/HydrangeaProtocol/Gateway/GatewayConnector.swift`), signed by the approving member Mac
over the domain `hydrangea-gateway-connector-v1` and one NUL byte, with the canonical form of §6.1:

| Field | Content and cap |
|---|---|
| `connectorID` | 128 random bits as 32 lowercase hex characters; stable for the connector's life |
| `gatewayDeviceID` | the gateway guest's device ID (1 to 128 bytes); binds the record to one gateway |
| `client` | a map: `method` (`cimd`, `preregistered` or `bearer`); `clientID` (the CIMD URL or the pre-registered id, 1 to 512 bytes; for `bearer` the token's id, never the token); `origin` (an `https://` origin); `pathPattern` (empty unless the CIMD path varies per callback, as ChatGPT's `/oauth/{callback_id}/client.json` does); `redirectHosts` (at most 8 host names); `name` (the client's own `client_name`, at most 64 bytes, display only and untrusted) |
| `vendor` | an open string the Mac sets from its compiled-in table keyed by `client.origin` (`anthropic`, `openai`, `xai`, `other`); it drives "who sees this" (for `xai`, xAI and Cursor) |
| `rights` | an open string set, at most 16: the grant rights `mesh.view`, `mesh.dispatch` and `workspace.lease`, and the connector-local rights `view.transcripts`, `view.diffs` and `credentials.use`; an unknown value opens nothing |
| `projects` | at most 128 repo identities, or `all` only when the grant holds `all` |
| `answerRisks` | the `Risk` raw values the agent may answer for U3, at most 8 (default `readOnly` and `write`, decision Q7); `network`, `destructive` and `hostExec` are refused at signing |
| `budgets` | a map of at most 16 names to `UInt64`: `dispatchesPerHour`, `dispatchesPerDay` (default 10), `concurrentSessions` (2), `computeMinutesPerDay` (240), `modelTokensPerDay` (the subscription-spend cap the user sets at consent, Q11), `bytesReturnedPerDay`, `leasesPerDay`. A gateway that meets a name it does not know refuses to activate the connector |
| `toolListVersion` | `UInt64`, the L1 tool-list version consented to; a higher version needs a new consent |
| `notAfter` | milliseconds since 1970; required. **90 days after the Mac signs the record** (WQ4, D14, decided 2026-11-12); a card of purpose `renew` on a Mac before it expires signs the next revision with a new `notAfter`, 90 days after the renewal, and a connector that is not renewed ends at `notAfter` |
| `grantRevision` | the gateway's grant revision the Mac saw when signing; informational |
| `revision`, `revoked` | `UInt64` per `connectorID`; `revoked` true makes the record a signed tombstone |
| `issuedBy`, `issuedAtMilliseconds`, `signature` | as in `GuestGrant` |

Other caps: list entries 1 to 256 bytes, the canonical encoding at most 16 KiB, the signature exactly 64 bytes to verify.

*How it relates to `GuestGrant`.* A connector is a subset of the gateway's grant, evaluated at every use against the grant in
force, not frozen at signing: effective rights are `rights` intersected with the grant's `grants` plus the connector-local rights
whose parent the grant holds (`view.transcripts` and `view.diffs` need `mesh.view`; `credentials.use` needs `workspace.lease`,
because U6 targets a lent workspace); effective projects are `projects` intersected with the grant's. Narrowing the grant narrows
every connector at once; widening the grant never widens a connector.

*Gateway-local connector state* (not signed, never on the wire): the token families (hashes of the access and refresh tokens, and
of the previous refresh token while §2.4's grace window applies), authorization codes, the handle table (every handle is 128
random bits, stored with its `connectorID` and checked on every use, L6), budget counters, breaker state, and a pre-registered
client's secret hash. Records live in the gateway's state directory; secrets in its `SecretStore` under
`hydrangea.gateway.connector.<connectorID>`.

*Revocation.* Any member Mac, or the iPhone through a Mac, signs the next revision with `revoked` true and sends it over G-W8
(§6.5, event `connectorFloors`). The gateway stores it, drops the connector's tokens and refuses its next request (it checks the
revision on every call). Each Mac keeps the tombstones it signed until their `notAfter` and resends them every time the gateway
opens G-W8, so a gateway restored from an old backup learns them again. "Revoke all" is one tombstone per connector. The stop
that holds even against a compromised gateway is revoking the gateway's guest grant, which every Mac enforces.

*`GatewayMandate`* (`hydrangea/Sources/HydrangeaProtocol/Gateway/GatewayMandate.swift`), signed by the approving member Mac over
the domain `hydrangea-gateway-mandate-v1` and one NUL byte:

| Field | Content and cap |
|---|---|
| `mandateID` | 128 random bits as 32 lowercase hex characters |
| `connectorID`, `gatewayDeviceID` | as in the connector |
| `proposal` | what the agent proposed, verbatim, at most 2,048 bytes; shown on the card as agent-written and never interpreted |
| `steps` | at most 16, each `{index, tool, maxCallsPerRun, arguments}`. `tool` is a name from the gateway's compiled tool list. `arguments` is a list of constraints `{name, op, values}` with `op` one of `equals`, `oneOf`, `prefix`, `maxLength`, `range`, `fromStep` (the value must be a handle returned by the named earlier step in the same run) and `any` (an explicitly free argument, shown on the card as "any value"). An argument the step does not name must be absent |
| `schedule` | `{weekdays (a bitmask 0 to 127), minuteOfDay, timeZone (IANA name), windowMinutes (default 30)}`, or empty for a mandate run on demand |
| `maxRunsPerDay`, `singleUse` | `UInt64`; `singleUse` true permits exactly one run |
| `budgets` | as in the connector; each value at most the connector's |
| `notBefore`, `notAfter` | milliseconds; the Mac refuses to sign a span above 30 days |
| `toolListVersion`, `revision`, `revoked`, `issuedBy`, `issuedAtMilliseconds`, `signature` | as in the connector |

*Mandate rules.* What the user approved is exactly the record: its steps and constraints, its budgets and its expiry. A run starts
with the first call matching step 1 inside the schedule window (any time for an on-demand mandate) and lasts `windowMinutes`. Steps
are taken in index order, each at most `maxCallsPerRun` times; a step may be skipped. A call that matches no step of an active
mandate goes to an L3 card. A single-use mandate is marked consumed, and the mark written to disk, before the first call of its
run is answered; run counters are persisted the same way, so a restart does not reset them.

**(c) Who sends, verifies and enforces.** A member Mac signs a connector when the user approves a consent card, and a mandate when
the user approves a mandate card (G-W8). The gateway verifies each record on every load: the signature against `issuedBy`'s
signing key in its roster (`MeshMember.signingPublicKey`), `gatewayDeviceID` equal to its own device ID, the highest revision held,
and `notAfter`. The gateway alone enforces connectors and mandates; the Macs enforce the grant and taint, and verify a connector
only when a G-W8 request carries one (§6.5). A guest's roster never carries tombstones (`MeshRosterFilter`), so the gateway cannot
learn from the roster that an issuing Mac was revoked; it drops connectors whose issuer leaves its roster, and each Mac refuses
G-W8 requests for connectors issued by a device that is not a current member Mac.
- *Mixed versions.* The records travel only inside G-W8 frames and gateway-local storage. A Mac without G-W8 never sees one, and
  the gateway receives records only from Macs that serve G-W8. A Mac without `canEnforceGuests` is never reached.
- *Capability bit.* None: there is no new message of its own to negotiate.

**(d) Security.** A compromised gateway can ignore its connectors and mandates, because it is their only enforcer (a risk recorded in
the engineering resolutions of 2026-11-11 at the top of this plan). *Decided 2026-11-12 (WQ3, D13): for a gateway whose grant
holds `confirm.required`, Macs check a card proof on every dispatch and lease made on a card (§6.5), so the gateway can no
longer skip those cards; it can still ignore its mandates, which no Mac matches (the Mac-side mandate matcher was not chosen).*
It cannot forge a record (it holds no Mac signing key), make a Mac
show a card for a forged or revoked connector (§6.5), or widen what a Mac allows. An injected agent cannot change a connector (no
tool does) or use another connector's handle (L6). Replay and rollback: the revision rule, tombstones resent by Macs, the binding
to `gatewayDeviceID`, and `notAfter`; a gateway that rolls back its own storage can lose mandate run counters, which no Mac sees
(recorded). Never logged: tokens, authorization codes, PKCE verifiers, client secrets, the body of a client metadata document, or
a mandate's `proposal` text (the audit carries its digest).

**(e) Fixtures and tests.** Corpus `hydrangea/fixtures/gateway-connector/v1`: canonical bytes, signature, the JSON and CBOR wire
forms, and tamper cases `widened-rights` (adds `view.transcripts`), `added-project`, `changed-gateway`, `changed-issuer`,
`raised-revision`, `extended-not-after`, `changed-client-id`, `added-redirect-host`, `cleared-revoked` and `truncated-signature`,
each with the verdict `rejected`. Corpus `hydrangea/fixtures/gateway-mandate/v1`: the same files, and tamper cases
`widened-constraint` (a `oneOf` gains a value), `added-step`, `raised-max-calls`, `extended-not-after`, `cleared-single-use`,
`changed-connector` and `truncated-signature`. Tests: effective rights against a narrowed and a widened grant; refusal of
`answerRisks` above `write` at signing; the mandate matcher (no argument outside its constraints passes, an unnamed argument is
refused, `fromStep` refuses a handle from another run or another connector); single use and run counters across a restart;
tombstones resent on view open.

**(f) Open choices.**
1. *Rights evaluated at use against the current grant* (recommended) or frozen at signing (every grant narrowing would then need
   every connector re-signed).
2. *Mandate argument language:* the closed set of operators above (recommended; each renders as one line on a card), or a subset
   of JSON Schema (more expressive, hard to show truthfully on a card).
3. *Connector records on Macs:* each Mac resends only the tombstones it signed (recommended; no new channel), or Macs replicate
   all connector records among themselves on a new state channel `gateway.connectors` (a revocation signed on a Mac that is
   offline would still reach a restored gateway, at the cost of one more channel).
4. *Connector lifetime* was owner question WQ4: decided 2026-11-12, 90 days renewed by a card (D14); see the `notAfter` row.

**(g) Size.** Counted: the connector record, its corpus and revocation in G2 (which lists connector records and revocation), the
mandate record and its corpus in G6.

### 6.4 G-W5: the `gateway.audit` channel

**PROPOSED 2026-11-11; APPROVED 2026-11-12 (D10).**

**(a) Purpose.** L7: a record of every gateway decision that the user can read on a Mac and that a gateway compromised later cannot
rewrite. Every use case writes to it, and drills GD3, GD5, GD6 and GD7 read it. Wave G2 builds it (G2's size lists
`gateway.audit`). It depends on vault wave V2, which builds the audit hash chain (vault plan §3.3) and the per-recipient filter
hook `CastChannelRegistry.admits(channel:payload:recipient:)`. Neither exists in code yet (`HydrangeaVault` holds V1 only), so
this specification follows the vault plan's text and defers to V2's names.

**(b) Surface.**
- *Channel.* `MeshCastChannel.gatewayAudit = "gateway.audit"` in `hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift`,
  beside V2's `vault.audit`. Policy in `CastChannelRegistry.policy(for:)`: mode `.stream`, `minimumScope: .control`,
  `maxEvents: 20_000` per origin, `maxAge` 90 days, `maxPayloadBytes` 4 KiB.
- *Per-recipient filter* (V2's hook): a member recipient receives every event; a guest receives none (the gateway needs nothing
  back, and no other guest has any business with it).
- *Payload.* `GatewayAuditEvent: CastPayload`, `typeID` `hydrangea.gateway.audit.v1`, in
  `hydrangea/Sources/HydrangeaProtocol/Gateway/GatewayAudit.swift`. The chain fields follow V2's shape, a signed, hash-chained event
  with a sequence number per origin: `origin` (the gateway's device ID); `chainID` (128 random bits, new whenever the chain
  restarts); `seq` (`UInt64`, 1 for the first event, +1 per event); `prevHash` (32 bytes, SHA-256 of the previous event's signed
  bytes, 32 zero bytes at `seq` 1); `atMilliseconds`; `kind`; `body`; `signature`.
- *`kind`* is an open string: `call`, `refusal`, `confirmationRaised`, `confirmationAnswered`, `confirmationExpired`,
  `budgetExhausted`, `breakerTripped`, `breakerResumed`, `connectorApproved`, `connectorRevoked`, `refreshReuse`,
  `mandateApproved`, `mandateRun`, `leaseRequested`, `leaseEnded`, `fillForwarded`, `redaction`, `classifierFlag`,
  `certificateRenewalFailed`, `chainRestarted`, `chainGap`.
- *`body`* is a map of at most 16 keys: `connectorID`, `connectorRevision`, `tool`, `argumentsDigest` (SHA-256 of the canonical
  JSON of the arguments), `decision` (`allowed`, `refused`, `pending`, `approved`, `denied`, `expired`), `reason` (a stable code,
  at most 64 bytes), `handleDigest`, `macDeviceID`, `sessionID`, `leaseID`, `budgetRemaining`, `redactions`, `bytesReturned`,
  `source` (the connection's remote address from the tunnel's `OPEN` frame or the socket, with IPv4 unmapped from `::ffff:`),
  `classifier`.
- *Signature.* Ed25519 by the gateway's identity key over the domain `hydrangea-gateway-audit-v1`, one NUL byte, and the
  canonical bytes of §6.1. If V2 ships a generic chain type, the gateway event becomes its second payload type and uses V2's
  domain scheme instead.
- *Delivery* uses G-W8's view (§6.5): input `audit {events}` (at most 64 events per input) and event `auditAck {chainID, through}`.
- *Mac-local state*, per gateway: `{chainID, through, hash}` and up to 1,000 held out-of-order events, in the node's persistence
  root; a "Gateway audit" section in the Mesh Viewer (G2's UI).

**(c) Who sends, verifies and enforces.**
- *Who publishes.* Casts originate only at hosts: the code's comment at the `composerTyping` case of
  `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift` says a client cannot cast and its host relays. The gateway is a client
  of the Macs, so it hands each event to every Mac it holds a G-W8 view with. Each Mac verifies the event and republishes it on
  `gateway.audit`. The event's own signature makes it authentic whichever Mac relays it, and receivers deduplicate by
  `(origin, chainID, seq)`. The gateway keeps unacknowledged events in a bounded ring (10,000 events or 7 days) and resends from
  each Mac's `through` when it opens the view; an event that leaves the ring unacknowledged by every Mac is replaced by a
  `chainGap` event.
- *How Macs verify continuity.* For each event: the signature must verify against the signing key on the gateway's pin (or, for an
  event relayed by another Mac, against the key of a guest in this Mac's roster). If `seq` is `through` + 1 and `prevHash` matches
  the stored hash, the event is appended and `through` advances. A higher `seq` is held and `through` is acknowledged, so the
  gateway resends. A second, different event with a `seq` already held is a **fork**: the Mac keeps both as evidence, shows the
  notice "the gateway's audit log forked", and offers to revoke the gateway. A new `chainID` raises the notice "the gateway's audit
  log restarted (state lost or rolled back)".
- *Cross-check.* Every G-W8 card or fill request carries `auditSeq`, the sequence number of the event that records it. The Mac
  expects that event, with a matching `kind` and `handleDigest`, within 10 minutes; if it does not arrive, the Mac shows the notice
  "the gateway did not record an action this Mac saw". A gateway therefore cannot hide an action that reached a Mac.
- *Who may subscribe.* Members at control scope: Macs, member `hydrangead` hosts and phones. Phones raise notifications only for
  `breakerTripped`, `refreshReuse` and the fork and restart notices.
- *Mixed versions, case (1).* A Mac without G-W8 never receives events from the gateway. It receives other Macs' republished
  events by mirroring and treats `gateway.audit` as an unknown channel, which today's code relays with the default policy,
  `minimumScope: .view`: such a Mac serves the channel to any subscriber at view scope. That is acceptable for members (the events
  hold no secrets) but not for guests, so T3 must give a guest no cast channel whose policy does not admit guests by name (the
  requirement is restated in §6.8). Today's fan-out checks only `grantedScope` against the channel's minimum
  (`ConnectionHandler.swift`, the `minimumScope(for:)` check in cast delivery).
- *Mixed versions, case (2).* Never connected to the gateway; it relays opaquely to members.
- *Capability bit.* None: delivery is negotiated by G-W8's namespace, and an unknown channel name is already handled by every build.

**(d) Security.** A compromised gateway can stop writing, write false events under its own signature, fork its chain or restart
it. It cannot rewrite events Macs already hold (the chain is hash-linked and replicated), get a Mac to accept an event signed by
another key, or hide an action a Mac saw (the cross-check). An injected agent cannot write to the channel at all. Never in an event
or a log: tool arguments (a digest only), task text, results, tokens, secrets, usernames, file contents, a client metadata
document, or a vault label (a label digest only, as in the vault's audit). A plain digest of a low-entropy argument can be guessed
by an audit reader; readers are members, so this is accepted. Caps: an event's canonical bytes at most 4 KiB, `reason` at most 64
bytes, `body` at most 16 keys.

**(e) Fixtures and tests.** Corpus `hydrangea/fixtures/gateway-audit/v1`: a chain of three events (canonical bytes, signatures, the
wire form), and cases `changed-decision`, `changed-prev-hash`, `skipped-seq`, `forked-seq` (two validly signed events with `seq`
2, verdict `fork`), `restarted-chain` (verdict `restart`), `truncated-signature` and `oversized-body`. Tests: the continuity state
machine; deduplication of the same event relayed by two Macs; the per-recipient filter (a guest receives nothing, a member and a
phone everything); the cross-check timeout; resend from `through` after a reconnect.

**(f) Open choices.**
1. *Who publishes.* (a) The gateway is the cast origin and Macs subscribe to it: the internet-facing device then needs an inbound
   mesh listener for Macs. (b) Macs republish events they receive over G-W8 (recommended): no inbound listener, and the rule that
   a client does not cast still holds.
2. *Chain type.* Reuse V2's generic chain (recommended); if V2's type is vault-specific, G2 extracts it, about half a day.
3. *Retention.* 90 days and 20,000 events per origin (recommended; about 20 MB per gateway at 1 KiB per event) or the default
   stream cap of 500, which would hold under a day of a busy connector.

**(g) Size.** In G2. The Mac-side continuity checks, the cross-check and the notices are about half a day that G2's size did not
name (G2 was sized with the audit as a log the gateway writes).

### 6.5 G-W8: the guest-to-Mac request path

**PROPOSED 2026-11-11; APPROVED 2026-11-12 (D10).** WQ3 is decided (D13) and written into this subsection: the proof of a card
answer on a dispatch or lease (below, 'The proof a Mac requires'). The field that carries a proof on a guest start is not part of
this approval.

**(a) Purpose.** L3: a card on a surface the agent cannot forge. It serves consent (G2), confirmations of dispatch, session input,
stop and leases (G4, G5, G7), mandate approval (G6), revocation delivery to the gateway (G2, §6.3), audit delivery (§6.4), and D5's
forwarded vault fills, where the broker runs on the member Mac hosting the lent workspace (G8).

**What exists today.** A device reaches a Mac's user in two ways, and neither fits. Pairing: `ConnectionHandler` calls
`SyncHostBridge.decideInboundPairing(InboundPairingAsk)` and gets `.member`, `.guest(GuestGrant)`, `.declined` or `.busy`; it runs
once, during the handshake. Session approvals: an `ApprovalRequest` (`hydrangea/Sources/HydrangeaProtocol/Approval.swift`: `id`,
`sessionID`, `toolCallID`, `toolName`, `input`, `title`, `risk`, `suggested`, `createdAt`) raised by a session's own tool calls
through `HydrangeaApprovalBroker` (`hydrangea/Sources/HydrangeaRuntime/Host/Approvals.swift`), sent to devices as
`approvalRequested` and answered with `approvalRespond` at approve scope. A guest has no way to ask a Mac to show something.

**(b) Surface.** An SDK live view, namespace `org.hydrangea.gateway`, routed in `HydrangeaSDKLiveViewRouting.swift` beside
`WorkspaceLeaseChannel.namespace`. Messages in `hydrangea/Sources/HydrangeaProtocol/Gateway/GatewayCardMessages.swift`, modelled on
`WorkspaceLeaseMessages.swift` (a raw-string `type` key, unknown types kept verbatim, the additive rule); the producer
`HydrangeaGatewayCardProducer` in `hydrangea/Sources/HydrangeaNode/LiveViews/`. Constants `GatewayCardChannel.namespace` and
`currentVersion = 1`. Admission: a guest whose grant verifies, at its pinned scope, view included (the vault's fill view sets the
precedent of admitting a guest below control); a member is refused `.forbidden`, because only a guest is a gateway (§2.1).

Inputs, from the gateway to the Mac:

| Input | Body |
|---|---|
| `card` | `requestID` (a UUID the gateway picks; a re-sent request is idempotent); `purpose` (`consent`, `confirm`, `mandate`, `renew`); `connector` (the signed `GatewayConnector`; empty for `consent`); `proposed` (for `consent`, the unsigned connector terms; for `mandate`, the unsigned mandate terms); `subject` (for `confirm`: `tool`, `arguments` as JSON at most 8 KiB, `taskText` at most 8 KiB, `project` as a repo identity, `mode`, optional `sessionID`); `handleDigest` (SHA-256 of the pending handle the gateway gave the agent); `userCode` (for `consent`: 8 characters from an alphabet without look-alike characters); `classifier` (optional: a flag and a reason of at most 256 bytes); `budgetState` (optional); `expiresAt` (at most 15 minutes after sending); `auditSeq` |
| `cancel` | `requestID` |
| `fill` | `requestID`; `connector` (signed); `leaseID` (a live lease this Mac granted to this gateway); `call` (`credentials_list`, `credentials_fill` or `credentials_request_operator`); `arguments` (as the vault's tools take them, at most 4 KiB); `handleDigest`; `auditSeq` |
| `audit` | `events`: at most 64 `GatewayAuditEvent` (§6.4) |

Events, from the Mac to the gateway:

| Event | Body |
|---|---|
| `queued` | `requestID`: the card is showing on this Mac and has been sent to its phones |
| `answer` | a signed `GatewayCardAnswer` (below) |
| `refused` | `requestID` and `reason`: `malformed`, `connectorInvalid`, `connectorRevoked`, `issuerNotMember`, `exceedsGrant`, `projectNotGranted`, `unknownTool`, `limit`, `expired`, `muted`, `noLease` |
| `fillResult` | `requestID`, `outcome` (`filled`, `refused`, `awaitingApproval`, `handedToOperator`), optional `reason`, `auditID`: the vault tools' result shape; never a secret or a username |
| `connectorFloors` | sent on open and whenever it changes: the connector tombstones this Mac signed (§6.3) |
| `auditAck` | `chainID`, `through` (§6.4) |

*`GatewayCardAnswer`*, signed by the answering Mac with the canonical form of §6.1 over the domain
`hydrangea-gateway-card-answer-v1` and one NUL byte: `requestID`; `requestDigest` (SHA-256 of the canonical bytes of the `card`
input as this Mac received it); `gatewayDeviceID`; `connectorID` (empty for a declined consent); `handleDigest`; `purpose`;
`decision` (`approved`, `denied`, `expired`); `record` (bytes: the signed connector for an approved consent or renewal, the
signed mandate for an approved mandate, otherwise empty); `decidedBy` (the Mac's device ID); `decidedAtMilliseconds`; `notAfter`
(for `confirm`, the decision time plus 15 minutes); `authentication` (`biometric`, `password` or `none`); `signature`.

*What is reused and what is new.* On the Mac the card is a new request source on A3's approval pipeline
(`HydrangeaApprovalBroker`), with the vault's per-use card as the template (the engineering resolution of 2026-11-11). It reaches
the user's phones as an ordinary `ApprovalRequest` over the existing `approvalRequested` and `approvalRespond` path: the title is
composed by the Mac, `risk` is forced to `.network` so `Risk.isHigh` keeps the card off the phone's notification and Live Activity
(the vault's per-use card does the same): the user must open the app, where a tap allows. There is no biometric step today:
nothing in the repository uses LocalAuthentication, and a Mac takes a click (WQ10 asks whether to require proof). And `sessionID` is the session concerned or, for consent and mandate cards, a reserved id per
connector. `Decision.allowAlways` is treated as a single allow (the vault plan's `forbidsRememberedAllow`, not yet in code). New:
the namespace, its messages, the signed answer, the checks below and the refusal codes.

*The flow of a confirmation.* A state-changing tool call makes the gateway mint a pending handle bound to the connector and send
`card` to every Mac holding the view. If at least one answers `queued` within 5 seconds, the tool returns
`{status: "awaiting_confirmation", handle}`; otherwise it returns `{status: "no_trusted_device"}` and audits it. The first valid
`answer` wins and the gateway sends `cancel` to the other Macs; `confirmation_status(handle)` then reports `pending`, `approved`,
`denied` or `expired`. For consent, the authorize page waits for the answer (§2.4), and tokens are issued only after an answer
whose `record` verifies.

*Limits.* Per gateway and per Mac at most 16 pending cards, and at most 4 per connector; at most 30 card requests per connector per
hour (L3's batching works below that). Over a limit the Mac answers `refused: limit`, which counts toward the L7 breaker. Each Mac
offers "Mute this gateway for one hour". A card expires at `expiresAt`, and expiry is a denial.

*When no Mac is reachable.* A confirmation returns `no_trusted_device` at once, with no pending handle. Consent: the authorize page
says "Open Nucleic on one of your Macs to approve" and waits up to 10 minutes (how long a vendor waits there is live question
L12). A fill returns `refused: noBroker`.

*Forwarded fills (D5).* The Mac hosting the lent workspace (`leaseID` must be a live guest lease it granted to this gateway, else
`refused: noLease`) runs the `HydrangeaVault` broker with the product identity `gateway/<connectorID>`, checked against the entry's
`grant.products`; per-use approval only and Tier B at least (decision Q8); and the broker's own per-use card and decision pipeline
(vault plan §3.4). The gateway never receives a secret, a username beyond the broker's hint, or a label beyond what
`credentials_list` returns for that product. The vault's handles are keyed per lease.

**What the Mac recomputes rather than trusts.**

| Shown or decided | Where the Mac takes it from |
|---|---|
| Who is asking | the authenticated peer's pin (device ID, label, guest trust); never a field of the request |
| The connector | its signature against `issuedBy`'s pinned key; `issuedBy` a current member Mac (member trust, kind `mac`, no tombstone); `gatewayDeviceID` equal to the peer; revision not below this Mac's tombstone floor; not revoked; `notAfter` in the future |
| Vendor and "who sees this" | the Mac's compiled-in table keyed by `client.origin` (for xAI, also Cursor) |
| Rights and projects | the connector's (or the proposed) rights and projects intersected with the guest's grant as verified on this Mac; a request outside the grant is refused `exceedsGrant` and never shown |
| Project names | the Mac's own projects, looked up by repo identity; a project outside the grant is refused |
| Risk and the L4 profile text | the Mac's compiled table keyed by `tool`; an unknown tool is refused |
| Task text, arguments, the mandate's `proposal` | shown verbatim in a frame labelled "written by the agent", capped, with control characters and bidirectional overrides escaped |
| Classifier flag and budget state | shown, labelled "reported by the gateway" |
| Redirect host and user code | shown as given; the host is checked against the origin table, with a warning when it is not under the client's origin |
| What the Mac signs | `requestDigest` of exactly what it showed; for consent and mandates, a record whose content is what the card showed, intersected with the grant |

**The proof a Mac requires (decided 2026-11-12, WQ3, D13).** A gateway whose grant holds the sixth `DeviceGrant` value,
`confirm.required`, must carry a `GatewayCardAnswer` on every dispatch and every lease it makes on a card. The Mac that accepts
the start (T5's guest start gate) or the lease offer (the lease grantor, §6.8) checks, and refuses with a stable reason if any
check fails:
1. the answer's signature verifies against `decidedBy`'s signing key, and `decidedBy` is a current member Mac (the rule the
   connector check above uses);
2. `decision` is `approved`, `gatewayDeviceID` is the connecting guest, and `purpose` is `confirm`;
3. the answer is for this action: the digest of the task, project and mode of the start (or of the class, project and duration
   of the lease) matches what the answer covers (see the point below);
4. `notAfter` is in the future (decision time plus 15 minutes, so the gateway must start the work inside that window);
5. single use: the Mac records the answer as used until its `notAfter` and refuses a second use of it.

The sixth value marks which guests must carry proofs; it ships in the same build as the guest start gate (tenancy wave T5), so no
Mac build accepts a start from such a guest without checking. A call covered by a standing mandate (L8) carries no proof, and
the proof is not asked of any call other than a dispatch or a lease (session input, stop and fills stay enforced on the gateway
only). *Not yet settled by the specification, so left open and listed in §6.10 under WQ3:* how the verifying Mac recomputes the
digest in check 3 (`requestDigest` as specified covers the whole `card` input, which a second Mac cannot rebuild from a start
alone), how a Mac tells a mandate-covered start from a card start when the grant holds `confirm.required`, whether single use
holds across Macs, and which field carries the answer on a start.

**Why a compromised gateway can only get a card shown.** The view has three effects on the Mac: it shows a card; on approval it
signs an answer over the digest of what it showed (and, for consent or a mandate, a record equal to what it showed); and, for
`fill`, it runs the vault broker under the broker's own rules and card. No input starts a session, changes a setting, grants a
lease or edits a grant. Dispatch and leases go through T5's start gate and the lease grantor, under the grant and taint, and, for
a gateway whose grant holds `confirm.required`, under the proof above.

**(c) Who sends, verifies and enforces.** The gateway sends; the Mac verifies as above and enforces the limits; the gateway
verifies each answer against `decidedBy`'s signing key in its roster and enforces it.
- *Mixed versions, case (1).* A Mac without G-W8 answers `.unsupported` (or `.forbidden` at the SDK views' control floor for a guest
  below control). The gateway counts it as no card surface. If no Mac serves G-W8, no consent can complete and every confirmation
  returns `no_trusted_device`. An older phone shows the card as an ordinary approval and answers it with `approvalRespond`.
- *Mixed versions, case (2).* Never reached.
- *Capability bit.* None: the namespace negotiates.

**(d) Security.** A compromised gateway can raise cards (bounded, and the user can mute it), put attacker text on them (labelled as
the agent's), and obtain signed answers only for requests the user approved. It can use an approval for some other action at the
gateway, or skip cards entirely, for every call that is not a dispatch or a lease, because the gateway enforces those cards (the
engineering resolutions of 2026-11-11 record this risk). *Decided 2026-11-12 (WQ3, D13):* for a gateway whose grant holds
`confirm.required`, a dispatch or lease without a valid, unused, unexpired answer for that action is refused by the Mac, so the
gateway cannot dispatch or lease without the user (drill GD5 is where to show it; its text in §8 does not yet say so);
mandate-covered calls remain gateway-enforced. It cannot make a Mac sign
a connector or mandate wider than the grant, sign an answer for a request the Mac did not show, reuse an answer for another request
(the answer binds the request digest, the handle digest, the gateway's device ID and `notAfter`), or make a Mac do anything except
show cards and run the vault broker's own pipeline. Replay: a Mac keeps answered `requestID`s for 24 hours and answers a repeat with
the same signed answer; answers expire. Caps: an input body at most 32 KiB; event frames sized by the lease view's rule (the
mux's per-path cap divided by the largest window plus two, §6.6). Never logged:
task text, arguments, proposals, user codes or fill arguments; logs and the audit carry digests and reason codes.

**(e) Fixtures and tests.** Corpus `hydrangea/fixtures/gateway-card/v1`: the channel params and one `ProtocolJSON` vector per input
and event, as in `workspace-lease/v1`; and the signed answer's canonical bytes, signature and tamper cases `changed-decision`,
`changed-request-digest`, `changed-handle-digest`, `other-gateway`, `extended-not-after`, `swapped-record` and
`truncated-signature`. Tests: every row of the recompute table (for example, a connector signed by a revoked Mac is refused, rights
above the grant are refused, an unknown tool is refused); idempotency; the limits and mute; first answer wins with `cancel`; expiry
as denial; escaping of bidirectional overrides; a fill naming another gateway's lease is refused; an older phone's answer path.

**(f) Open choices.**
1. *Who may open the view.* Any guest with a verified grant (recommended: D3 restricts every guest product alike, a confirmation
   path is useful to any of them, and the limits and mute bound abuse) or only a guest whose grant names a new value.
2. *Fan-out.* Every reachable Mac, first answer wins (recommended) or one chosen Mac (fewer duplicate cards, but a sleeping Mac
   strands the card).
3. *Phone delivery.* Reuse `ApprovalRequest` with a reserved id (recommended) or a new `HostMsg` (a `protocol-abi` change).
4. *Proof on the Mac* was owner question WQ3: decided 2026-11-12, yes for cards and not for mandates (D13); see 'The proof a Mac
   requires'.

**(g) Size.** Consent in G2, confirmations and pending handles in G4, mandates in G6, fills in G8. The view, the signed answer and
its corpus are about 1 day that G2's size did not include (the plan sized cards as an A3 request source with no new mesh path).
The proof check of D13 is about 1.5 days more, in G4 and G5 (§7).

### 6.6 G-W9: the Mac-served result and diff view

**PROPOSED 2026-11-11, not approved (2026-11-12: still proposed; approval waits for G3).**

**(a) Purpose.** U4's `session_diff`, `session_trace_summary` and `branch_report`, U1's `session_summary`, and U2's
`session_result`. Wave G3 builds it (U1, U4); G5 adds `session_result`'s use.

**What exists today.** `ClientMsg.fetchDiff(SessionID)` returns one `WireSessionDiff` (`stat`, `files`, `patch`, `truncated`:
the patch cut at the host's size cap, with no paging and no path selection), served at every scope (`ConnectionHandler.swift`, the
`fetchDiff` case). `SessionSummary` (`hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift`) carries status, disposition,
branch and `diffStat`, but no test or trace data. Neither is filtered for guests yet (T3's work), and `startedByDeviceID` is not
in the code yet (T5).

**(b) Surface.** An SDK live view, namespace `org.hydrangea.guest.results`, routed beside the lease view; messages in
`hydrangea/Sources/HydrangeaProtocol/Gateway/GuestResultMessages.swift`; the producer in
`hydrangea/Sources/HydrangeaNode/LiveViews/`. It admits any peer at view scope; a guest must hold `mesh.view`, and for a guest every
answer is filtered to the grant's projects. Each input is answered by one or more frames and a final `end`.

| Input | Answer |
|---|---|
| `result {sessionID}` | `status`, `disposition`, `branch`, `baseBranch`, `diffStat`, `filesChanged` (at most 200 paths), `tainted` (G-W2), `startedByClient` (G-W1), `startedByDeviceID`, `pendingApprovals`, `updatedAt`, and `tests`, reserved until C3 records test runs (omitted until then) |
| `diff {sessionID, path?, offset, maxBytes}` | `files` (on the first page), `patch` (a UTF-8 slice of at most `maxBytes`, itself at most 96 KiB), `nextOffset` (absent on the last page), `binaryFiles` (listed, never sent), `oversizedFiles` (over a per-file cap of 256 KiB, listed) |
| `branches {project}` | at most 100 entries: `name` (sessions' branches, `ext/<connector>/` ones included), `sessionID`, `ahead`, `behind`, `diffStat`, `lastCommitAt`, `tainted` |
| `traceSummary {sessionID}` | from C3: `networkReached` (at most 50 hosts), `writesOutsideWorktree` (a count and at most 20 paths), `commandsRun` (a count), `flagged`; `unavailable` until C3's A5 DNS wiring lands |

Transcripts are not here: `mesh.view` already includes them on the Mac (T3's filtered `streamTranscript`, T4's `meshTranscript`), and
the gateway applies `view.transcripts`.

*Filtering.* The Mac's ceiling is the grant: sessions in the grant's projects under `mesh.view`. The gateway then applies the
connector: its projects, `view.diffs` for `diff`, `view.transcripts` for transcripts, and its handles (an agent names sessions by
handles bound to the connector, L6). L5's `untrusted` wrapper and secret scanning run on the gateway, and each redaction is
counted in the audit.

*Size limits.* Each frame body follows the lease view's rule (`HydrangeaLeaseGrantor.frameBytes(for:)`): the mux's per-path cap
(256 KiB on a local path) divided by the largest window plus two (`LiveViewLimits.windowRange` is 1 to 8), about 25 KiB, so a
full window never overflows the mux. A request's `maxBytes` is at most 96 KiB, sent as several frames; the gateway's tool results at most 100,000 characters including the wrapper, below
Claude's documented cut at about 150,000. The gateway pages with `offset`, and `bytesReturnedPerDay` bounds the total.

*Why this is not a lane or a mirror.* It returns computed, bounded, point-in-time answers about one session or one project's
branches: no history, no shards, no keys, and nothing the guest stores and converges. The Mac computes each answer from its own
worktree and summary, so tenancy plan §3.5 item 6 (a guest is never served lanes or mirrors) holds.

**(c) Who sends, verifies and enforces.** The gateway opens the view to the Mac hosting the session; the Mac enforces the grant
and project filter; the gateway enforces the connector.
- *Mixed versions, case (1).* A Mac without G-W9 answers `.unsupported`. The gateway falls back to `fetchDiff` and the summary
  fields T3 filters, cuts them to its cap, and marks the result `partial: true`.
- *Mixed versions, case (2).* Never reached.
- *Capability bit.* None: the namespace negotiates.

**(d) Security.** A compromised gateway reads what `mesh.view` already allows for the granted projects (as it could with
`fetchDiff`), and nothing more: no other project, no private turns, no lanes or mirrors. An injected agent cannot reach another
connector's sessions (the gateway's filter and handles). The view returns text the tainted session wrote; L5 on the gateway is what
handles that. Never logged: patch text or file contents (logs carry session id prefixes, byte counts and reason codes).

**(e) Fixtures and tests.** Corpus `hydrangea/fixtures/guest-results/v1`: the channel params, each input, each answer including a
diff of two pages and `end`, `unavailable`, and a refusal. Tests: the project filter; a guest without `mesh.view` refused; pages
reassemble exactly the patch; binary and oversized files listed and not sent; the gateway's 100,000-character cap with
`nextOffset`; the fallback to `fetchDiff` on an older Mac.

**(f) Open choices.**
1. *A new view* (recommended) or the existing verbs only: `fetchDiff` has no paging or path selection, the summary has no trace or
   branch data, and extending `ClientMsg` would change `protocol-abi`.
2. *The Mac's ceiling.* Every session in the granted projects (recommended: the same as `mesh.view` already allows through
   `fetchDiff` and transcripts, with the connector narrowing it) or guest-started sessions only, which gains nothing while
   `fetchDiff` and transcripts serve the rest, unless T3 also narrows those for guests.
3. *Where redaction runs.* On the gateway (recommended; one scanner, counted in one audit) or also on the Mac.

**(g) Size.** About 1.5 days that G3's 5 did not include (G3 assumed T4's view verbs were enough): the view, paging and the branch
report. The trace summary follows C3.

### 6.7 G-W10: streamable-HTTP MCP with OAuth on `HydrangeaToolServer`

**PROPOSED 2026-11-11; APPROVED 2026-11-12 (D10).**

**(a) Purpose.** The transport and authorization every use case rides. Wave G2 builds it (G2's size already holds +1 day for
serving both revisions); G1a's listener carries its HTTP framing.

**What exists today.** `MCPServerCore` (`hydrangea/Sources/HydrangeaToolServer/Server/MCPServerCore.swift`) maps a bearer token to a
session lease's binding, answers `initialize` by echoing the client's `protocolVersion` (defaulting to `2025-06-18`), and serves
`ping`, `tools/list` and `tools/call`; it has no `server/discover`, no `Mcp-Method` check and no session id. `ToolEndpointServer`
serves it as streamable HTTP (POST JSON-RPC, SSE for calls that block) on loopback TCP and Unix sockets through
`ControlSocketServer`, in plain HTTP inside the host. `HostToolContext` (`Tools/HostTool.swift`) is session-shaped (`sessionID`,
`backend`, `placement`). None of this fits a public, connector-scoped endpoint as it is.

**(b) Surface.**

*Transport.* TLS 1.3 terminates in the gateway process (G1a's listener on swift-nio-ssl with the ClientHello pre-parse; ALPN
`http/1.1`, with `acme-tls/1` routed to the challenge handler). HTTP/1.1 only in the first version. The decrypted request goes
straight to the MCP handler in process. The endpoint is `POST /mcp`, the resource URL the user types. `GET /mcp` answers 405: no
SSE, because every tool returns in seconds and long work uses pending handles. Request bodies at most 1 MiB; tool results at most
100,000 characters.

*Two revisions on one endpoint.*

| | 2025-11-25 | 2026-07-28 |
|---|---|---|
| Recognized by | an `initialize` request, then the `MCP-Protocol-Version` header | a `server/discover` request, or a request carrying `Mcp-Method` |
| Server state | none: `initialize` is answered without an `Mcp-Session-Id` (the revision lets a server not assign one) | none (the revision is stateless) |
| Headers checked | `MCP-Protocol-Version` must be a supported version | `Mcp-Method` and `Mcp-Name` must equal the body's method and tool name, else 400 |
| Capabilities | the `initialize` result | the `server/discover` result, with the same content |
| `tools/list` | deterministic order, explicit input and output schemas, `readOnlyHint` on read tools | the same, plus `ttlMs` (300,000) and `cacheScope` |
| Long work | pending handles; no tasks | the same; the tasks extension and `input_required` are not offered |

An unsupported version gets a JSON-RPC error naming both supported versions; nothing is echoed. The exact spelling of the
2026-07-28 headers and fields is checked against `schema/2026-07-28/schema.ts` in G2 (G0 read the change log, not the schema).

*Authorization endpoints and metadata.* The gateway is both authorization server and resource server; the issuer is
`https://<name>`.

| Endpoint | Behaviour |
|---|---|
| `GET /.well-known/oauth-protected-resource/mcp` and `GET /.well-known/oauth-protected-resource` | RFC 9728: `resource` equal to the URL as the user typed it (`https://<name>/mcp`), `authorization_servers` [the issuer], `scopes_supported` [`mcp`], `bearer_methods_supported` [`header`] |
| `GET /.well-known/oauth-authorization-server` | RFC 8414: `issuer`, `authorization_endpoint`, `token_endpoint`, `revocation_endpoint`, `response_types_supported` [`code`], `grant_types_supported` [`authorization_code`, `refresh_token`], `code_challenge_methods_supported` [`S256`], `token_endpoint_auth_methods_supported` [`none`, `client_secret_basic`, `client_secret_post`], `client_id_metadata_document_supported` true, `authorization_response_iss_parameter_supported` true, `scopes_supported` [`mcp`]; no `registration_endpoint` (DCR is not built) |
| `GET /authorize` | checks the client (the CIMD allowlist before any fetch, or a pre-registered id), the exact redirect URI, PKCE S256 and `resource`; shows the user code, client, redirect host and requested rights; raises the G-W8 consent card; refreshes itself without script until the answer; CSRF token, `frame-ancestors 'none'`, HSTS; the response carries `iss` |
| `POST /token` | `authorization_code` (codes live 60 seconds, single use, PKCE and `resource` checked) and `refresh_token` (rotated on every use; the previous token is accepted once within 60 seconds while the new one is unused, §2.4); answers in well under 10 seconds and never waits for a Mac |
| `POST /revoke` | RFC 7009, revokes a refresh-token family; served in case a vendor's "disconnect" calls it (live question L11) |
| Any request without a valid token | 401 with `WWW-Authenticate: Bearer resource_metadata="<the metadata URL>", scope="mcp"` (and `error="invalid_token"` for a bad token) |

*Tokens.* Opaque random 256-bit values, base64url, with the prefixes `hgwa_` (access) and `hgwr_` (refresh) so secret scanners,
including the gateway's own L5 scanner, recognize them. Access tokens last 15 minutes; a refresh token is replaced on every use,
and a reuse outside the grace window revokes the family and is audited (`refreshReuse`). Audience binding: each token's record
holds the resource URL and the `connectorID`, and a token is accepted only on that resource.

*Storage.* Hashes only (SHA-256). Access-token hashes in memory and in a 0600 state file, so a restart keeps connectors working.
Refresh-token families and pre-registered client secrets (hashed) in the gateway's `SecretStore` under `hydrangea.gateway.*`. The
CIMD allowlist (origin and path pattern) in the gateway's state directory. Authorization codes and PKCE challenges in memory only.
The CIMD fetcher uses `https` only, pins public addresses, and stops at 5 seconds and 64 KiB.

*What is public SDK API (owner approval) and what stays internal.* Public, in `HydrangeaToolServer`:
1. `MCPServerCore` serves both revisions: version negotiation that refuses an unsupported version, `server/discover`, the
   `Mcp-Method` and `Mcp-Name` checks, deterministic `tools/list` with optional `ttlMs` and `cacheScope`. Existing lease endpoints
   keep their behaviour, and the `tool-endpoint-lease/v1` corpus stays byte-identical.
2. An authorization hook, `MCPRequestAuthorizer`: given the request headers and remote address it returns either a principal (an
   opaque id and the `HostSurface` to serve) or a challenge (a status and a `WWW-Authenticate` value). Today's bearer-lease lookup
   becomes the default authorizer. `HostTool` and `HostToolContext` stay unchanged; the gateway serves its tools through
   `HostSurface`, which already takes plain closures.
3. Tool annotations (`readOnlyHint`, output schemas) carried in a host's listings as data; no new type.

Internal to the `gateway` role (the `HydrangeadGateway` target): the TLS listener and pre-parse, the HTTP layer, the authorization
server (metadata, authorize page, token, revoke), the CIMD fetcher and allowlist, the token store, connector evaluation, budgets,
the breaker, pending handles, and the gateway's side of G-W8.

**(c) Who sends, verifies and enforces.** The vendor's client sends; the gateway verifies and enforces all of it. No Mac takes part
except through the consent card (G-W8).
- *Mixed versions.* Not a mesh item. Existing users of `ToolEndpointServer` see no change (the default authorizer).
- *Capability bit.* None.

**(d) Security.** A compromised gateway controls this whole layer (it is the resource server); the Macs' ceiling is still the
grant and taint. Against an internet attacker without a token: no tool answers, a 401 carries only metadata, tokens are short and
audience-bound, PKCE and exact redirect matching are required, client metadata is fetched only from allowlisted `https` origins
on public addresses, and bodies are capped. No vendor token is ever passed on: the gateway reaches Macs with its own Noise
identity. Replay: codes are single-use and live 60 seconds, refresh tokens rotate, and there are no session ids to hijack. Never
logged: tokens, codes, PKCE verifiers, client secrets, `Authorization` headers, or request bodies (tool arguments reach the audit
as digests only).

**(e) Fixtures and tests.** Corpus `hydrangea/fixtures/gateway-mcp/v1`: HTTP exchanges as request and response files: both
metadata documents, the 401 challenge, `initialize` (2025-11-25), `server/discover` and a stateless `tools/list` with `ttlMs` and
`cacheScope` (2026-07-28), an `Mcp-Method` mismatch (400), an unsupported version, token responses (code, refresh, reuse inside
and outside the window) and revoke. Tests: each vendor requirement listed in §2.4 as a test; conformance runs against both
revisions with an MCP reference client; fuzzing in G9.

**(f) Open choices.**
1. *Token format.* Opaque (recommended: one process issues and checks them, revocation is immediate, they reveal nothing) or JWT.
2. *HTTP version.* HTTP/1.1 only (recommended until a vendor needs more; live question L1) or HTTP/2 as well.
3. *2025-11-25 sessions.* Never assign a session id (recommended: fewer handles to bind, and the revision allows it) or assign one
   bound to the connector.
4. *OAuth scopes.* One scope, `mcp` (recommended: rights are chosen on the Mac card) or one scope per right.

**(g) Size.** Counted in G2 (+1 day for both revisions); the authorizer hook is about half a day inside it.

### 6.8 G-W11: guest admission to the workspace lease grantor

**PROPOSED 2026-11-11; APPROVED 2026-11-12 (D10).** The answers to WQ1 to WQ3 (D11 to D13) are written into the admission rule
below.

**(a) Purpose.** The Mac-side rule that lets a guest borrow a workspace only under G-W3's semantics. Its admission half is built in
G7 (U5). Its refusal half, "a guest is refused at the lease view unless its grant holds `workspace.lease`", is needed from T3,
the first build that serves guests, because of the finding below.

**Finding in today's code (2026-11-11).** `HydrangeaNode.openSDKLiveView` (`HydrangeaSDKLiveViewRouting.swift`) checks only
`request.peer.grantedScope >= .control` for `org.hydrangea.workspace.lease`, and `HydrangeaLeaseGrantor.admit` checks no trust.
`ConnectionHandler` pins a guest at its grant's scope floor, which is `control` for `mesh.dispatch`. So on build 1042 (T2) a guest
holding `mesh.dispatch` that reaches a Mac can open the lease view and borrow a workspace, and can also open
`org.hydrangea.retention.roots`, which tenancy plan §3.5 item 6 excludes for guests. `SyncAppMessagePeer`
(`hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift`) carries only `deviceID`, `deviceName` and `grantedScope`, so the routing
cannot tell a guest from a member today. 1042 advertises `canHoldGuests`, so a T3 Mac would introduce a guest to it by gossip.
T3's `canEnforceGuests` withholding closes this for meshes with no 1042 Mac left. Requirement on T3 (already within T3's approved
scope, "grant and project filters on ... live views"): the SDK routing refuses a guest at every `org.hydrangea.` namespace that
does not admit guests by name, and a guest receives no cast channel whose policy does not admit guests (§6.4). D6's "Macs on
older builds fail closed" holds only from T3 on. A related point for T3: a guest pinned at `control` for `mesh.dispatch` or
`workspace.lease` must not pass the many verbs that check only control scope (`requireControl` in `ConnectionHandler`, for
example `revert` and `releaseLocks`); T3's "grant filters on ... starts" must cover every one of them.

**(b) The admission rule.** The node resolves the peer's trust and verified grant from its own paired-device store by `deviceID`,
as `HydrangeaProjectSettingsProducer` already resolves a peer's `kind`, so there is no wire change.

*At view open* (`HydrangeaSDKLiveViewRouting.swift`, the lease case), for a guest peer, in order:
1. the pin is a guest whose grant names this device and verifies against `grantedBy`'s pinned signing key; else `.forbidden`
   (`noVerifiedGrant`);
2. the grant holds `workspace.lease`; else `.forbidden` (`noLeaseGrant`);
3. this node lends to guests: it is a member Mac with `guestLeasing.enabled` (a `hydrangead` grantor does not lend to guests in
   the first version); else `.forbidden` (`guestLeasingOff`);
4. the connection is not the relay; else `.forbidden` (`relay`).

*Proof, before the per-offer list (decided 2026-11-12, WQ3, D13):* when the guest's verified grant holds `confirm.required`, the
offer must carry a `GatewayCardAnswer` that passes the five checks of §6.5, 'The proof a Mac requires' (member issuer and
signature; `approved`, for this gateway; the lease's own digest; unexpired; not used before), else the offer is refused with a
stable reason (its name is chosen in the build) and nothing is granted. An offer made under a mandate carries none and is not
asked for one.

*Per offer* (`HydrangeaLeaseGrantor.admit`, after the table's own admission):
5. the class is in the grant's `workspace-class/` entries and in `guestLeasing.classes` (no class is preselected, D11); else `guestClassNotGranted`;
6. a `checkout` names a project in the grant and held here; else `guestProjectNotGranted` or `projectNotHeld`;
7. the limits of §6.2 hold, without reclaiming member capacity; else `guestLimit` or `capacity`;
8. no refused field is present; else `guestFieldRefused` with the field in `detail`;
9. the overrides of §6.2 are applied and `notAfter` is set;
10. the lease is recorded as a tainted guest lease (derived, §6.2).

*Per command:* `exec.run` is refused; memory is clamped. *On every grant change:* a revision without `workspace.lease`, or without
a live lease's class, ends that lease (`revoked`, `servingDisabled`); a roster tombstone ends all the guest's leases at once.

*What the grantor refuses, in sum:* any member-only path (session worktrees and lanes, adoption, fences, agent runs), any class or
project outside the grant, any lease over the Mac's limits or taken from the user's own capacity, any lease over the relay, and,
for a guest whose grant holds `confirm.required`, any card-based lease without a valid answer.

*Log lines* (the portable logger the grantor uses; id prefixes of 8 characters):
- `lease: guest <guest8> refused at open: <noVerifiedGrant|noLeaseGrant|guestLeasingOff|relay>`
- `lease: guest <guest8> offer <lease8> refused <reason> <field?>`
- `lease: guest <guest8> granted <lease8> class <class> for <minutes> min, checkout <project8|none>`
- `lease: guest <guest8> lease <lease8> ended <reason>`
- `lease: guest <guest8> exec <exec8> refused run`
Never logged: `argv`, environment values, stdin, output, or image credentials.

**(c) Who sends, verifies and enforces.** The gateway sends offers; the Mac alone verifies and enforces, from its own pin of the
guest. Mixed versions: a Mac on T3 or later without G7 refuses at view open (the T3 requirement above); a Mac without
`canEnforceGuests` is never reached once T3's withholding is in place (and see the finding for meshes that still hold a 1042 Mac).
Capability bit: none (§6.2 (c)).

**(d) Security.** A compromised gateway cannot pass the rule without its signed grant, cannot claim member trust (trust is pinned,
and gossip cannot change it, tenancy plan §3.5 item 3), and cannot use another guest's leases (the borrower is the authenticated
device ID, and the grantor's table keys leases to it, `duplicateLease`).

**(e) Fixtures and tests.** No new corpus (no new wire; G-W3 carries the lease vectors). Tests: the admission matrix (a member; a
guest without a verified grant; without `workspace.lease`; with it but the class not granted; the project not granted; over a
limit; each refused field; over the relay); the end on grant revision and on tombstone; the log lines as golden strings; and the
T3 regression tests: a guest at control scope refused at `org.hydrangea.workspace.lease` and at `org.hydrangea.retention.roots`.

**(f) Open choices.**
1. *How the grantor learns trust and grant.* From its paired-device store by device ID (recommended; no public API change) or by
   adding trust and grant to `SyncAppMessagePeer` (a public `HydrangeaMesh` API change).
2. *A member `hydrangead` lending to guests.* Not in the first version (recommended; the user's settings and cards live on Macs).
3. *Leases over the relay.* Never (recommended, matching the gateway's relay-off default, decision Q3).

**(g) Size.** In G7. The refusal half is part of T3's live-view filter (T3's scope already names live views). The proof step of
D13 is not sized separately: WQ3's 1.5 days (§7) were specified for G4 and G5 and name no days for the lease side, so G7 is
unchanged by it.

### 6.8a G-W12: the card proof on a guest start and a lease offer

**APPROVED 2026-11-15 (D22), as specified, with WQ5 to WQ8, WQ10 and WQ11 decided (D16 to D21); the lease half waits for G-W3,
which is still proposed.** Proposed 2026-11-13 and revised the same day after an adversarial review. Written against the code at
`bad5c30439` (T3 landed as `3cb97fdb10`). It settles the four points D13 left open (§6.5, 'The proof a Mac requires', and the list
under WQ3 in §6.10): how the answer reaches the Mac that acts, what is signed and compared, single use across Macs, and starts
under a mandate. It had to be approved before T5 starts, because the check ships in T5's build (tenancy plan §6, update of
2026-11-12); it now is, so T5 no longer waits for the owner. The owner's choices were WQ5 to WQ11 in §6.10, and this text is
written at the option chosen for each: WQ9 on 2026-11-14 (D15), and WQ5 to WQ8, WQ10 and WQ11 on 2026-11-15 (D16 to D21), all
at the recommended answer. The wording below that says "at the recommended answer" or "WQ10's recommended answer" now describes
the decided behaviour. D13's letter is superseded as the next paragraph says, and D18 partly reverses D13's "no Mac-side
matcher".

**How this departs from the letter of D13.** D13's option text says a start "carries a `GatewayCardAnswer` signed by a member Mac"
and names the marking value `confirm.required`. This item carries a new signed record, `GatewayStartPermit`, in place of the answer,
because the answer's `requestDigest` cannot be rebuilt by a second Mac ('What exists today' below). D13's intent (no card-based
dispatch or lease without the user's approval, checked on the Mac) is kept; its letter is superseded if the owner approves this
item. The marking value also changes: the grant names the guests that are *exempt*, `confirm.exempt`, and every other guest
must carry a proof. That changes D13's wording ("the guests that must carry proofs are marked by a sixth grant value"); the
owner decided it on 2026-11-14 as WQ9 (D15).

**(a) Purpose.** D13: a gateway cannot start a session or borrow a workspace on a card the user did not approve, even if the
gateway is compromised. The Mac that shows the card and signs the answer is often not the Mac that runs the session or lends the
workspace: the card fans out to every Mac (§6.5, 'The flow of a confirmation'), and the user answers on whichever device is in
front of them. This item is what travels from the first Mac, through the gateway, to the second, and what the second checks.
T5 builds the check on starts; G4 builds the signing and the gateway's side; G7 builds the check on lease offers; G6 builds the
mandate form (WQ7). **The lease half depends on G-W3, which is still PROPOSED:** the lease fields the permit binds
(`maxDurationSeconds`, `spec.checkout`) and the refusal `guestFieldRefused` are G-W3's, so the lease half is approved with G-W3 or
not at all; until then only the start half stands.

**What exists today.** T3 refuses every guest start (`ConnectionHandler.guestVerdict`, the `.startChat` and `.startChatDirect`
arm answers `chatStarted` with "guest starts are not accepted on this build", tenancy decision T3-1; `AppStore.startChatDirect`
repeats the refusal) and every guest live view (`GuestServingPolicy.admitsLiveView` returns `false`). `StartChatRequest`
(`hydrangea/Sources/HydrangeaProtocol/Sync/Dashboard.swift`) has seventeen wire keys (the table under 'The request the Mac runs')
and no field for a review or change mode. `GatewayCardAnswer` (§6.5, approved, not built) binds `requestDigest`, the SHA-256 of the
whole `card` input as the answering Mac received it, which a second Mac cannot rebuild from a start. `DeviceGrant`
(`GuestGrant.swift`) knows four values. An unknown value decodes, round-trips and opens nothing when a Mac *serves* the guest
(scope floor `view`). It is not inert when the user *edits* the grant on a T3 Mac: `GuestGrantEditor.listedRights` appends every
unknown right in the draft to the list, `binding(for:)` inserts or removes it like any other, and unticking it signs a higher
revision without it, which every Mac adopts. So a value that *restricts* a guest can be removed from an older Mac, and a value that
*exempts* a guest can only be dropped there, which tightens.

**(b) Surface.**

| Surface | Encoding | Where in the code |
|---|---|---|
| `DeviceGrant.confirmExempt`, raw value `confirm.exempt` (WQ9 (a)); scope floor `view` (it opens nothing; on a Mac that knows it, it lifts the proof duty) | one more value in the grant's `grants` list; the canonical form is unchanged | `GuestGrant.swift`: a static beside `credentialsReceive`, appended to `DeviceGrant.known`; `scopeFloor` unchanged (its `default` branch). Under WQ9 (b) or (c) the value is `confirm.required` instead, with the duties under 'Mixed versions' |
| `GatewayStartPermit`, a new signed record (below) | canonical form of §6.1, domain `hydrangea-gateway-start-permit-v1` and one NUL byte | new `hydrangea/Sources/HydrangeaProtocol/Gateway/GatewayStartPermit.swift` (T5 creates the directory if G2 has not) |
| `GatewayStartProof`: `{kind: "card" \| "mandate", permit: GatewayStartPermit?, mandate: GatewayMandate?, mandateStep: UInt64?, mode: String?}`; `kind` a raw string, an unknown value refused | Codable, `permit` for `card`, `mandate` with `mandateStep` and `mode` for `mandate` | same file |
| `StartChatRequest.gatewayProof` (optional `GatewayStartProof`), wire key `gatewayProof` | additive key, `encodeIfPresent`, so every existing start encodes byte-identically and the `protocol-abi` corpus stays at 545 of 545 | `Dashboard.swift`: the property, `CodingKeys`, `init(from:)`, `encode(to:)` and the memberwise `init` (defaulted `nil`) |
| `WorkspaceLeaseOffer.gatewayProof` (optional `GatewayStartProof`) | additive key, encoded only when set; the offer's synthesized `Codable` becomes hand-written and keeps every existing key's encoding | `hydrangea/Sources/HydrangeaProtocol/Workspace/WorkspaceLeaseMessages.swift`, after G-W3's `connectorLabel` |
| G-W8's `answer` event gains an optional `permit` (a signed `GatewayStartPermit`), sent only for an approved `confirm` card whose tool is `dispatch` or `workspace_lease` | additive key on an approved, unbuilt message | `GatewayCardMessages.swift` (§6.5) |
| G-W8's `card` input: `subject` gains the typed keys the permit needs: `destinationDeviceID`, `baseBranch`, `model`, `effort` (dispatch); `workspaceClass`, `maxDurationSeconds`, `image` (lease). For these two tools `subject.arguments` must be empty | additive keys on an approved, unbuilt message; the card shows each one ('The card', below) | `GatewayCardMessages.swift` |
| Refusal reasons (below) | the existing `WireChatStarted.error` string on a start, prefixed `gateway proof refused: `; a new `WorkspaceLeaseRefusal` raw value `guestProofRefused` with the reason in `detail` on an offer | `ConnectionHandler.swift` (T5's start gate), `WorkspaceLeaseRefusal` |

*What is `public` and what stays `package`.* The hydrangea package makes public only what a public signature forces: the grant
value (`DeviceGrant.confirmExempt`, or `confirmRequired` under WQ9 (b) or (c)); the types `GatewayStartPermit` and
`GatewayStartProof`, with their stored properties and memberwise initialisers (public because `StartChatRequest` and
`WorkspaceLeaseOffer` are public and gain a property of these types); the `gatewayProof` property and initialiser parameter on
`StartChatRequest` and on `WorkspaceLeaseOffer`; and `WorkspaceLeaseRefusal.guestProofRefused`. Everything else is `package`: the
permit's `canonicalBytes()` and verification, the gate and its steps, the refusal-reason enum, the spent store, the guest rule
tables, the card composition, and the log helpers (`PackageAccessKeepsHelpersOutOfTheSDK`).

*`GatewayStartPermit`*, signed by the member Mac that answered the card. Every key is always present; an absent string is empty and
an absent integer is 0, so the key set is fixed:

| Field | Content and cap |
|---|---|
| `permitID` | 128 random bits as 32 lowercase hex characters, minted by the signing Mac; one key of the single-use mark |
| `gatewayDeviceID` | the guest the permit is for (1 to 128 bytes) |
| `connectorID` | the connector the card was for (32 hex characters); audit only, the Mac that acts does not hold connectors |
| `requestID` | the G-W8 `card` input's `requestID` (a UUID). **Checked, not audit only:** with `gatewayDeviceID` it is the second key of the single-use mark, so one card gives at most one start or lease however many devices approve it |
| `answerDigest` | 32 bytes: SHA-256 of the `GatewayCardAnswer`'s signing bytes, so the audit joins the permit to the answer |
| `destinationDeviceID` | the one Mac that may act on the permit (1 to 128 bytes); WQ5 |
| `action` | `dispatch` or `lease`; any other value is refused |
| `project` | a repo identity as in `GuestGrant.projects` (1 to 256 bytes), or empty for a lease without a checkout |
| `taskText` | the exact UTF-8 bytes the start's `message` must hold, at most 8,192 bytes (the card's `taskText` cap; WQ11 may lower it); empty for a lease |
| `mode` | `review` or `change` for a dispatch; empty for a lease |
| `baseBranch`, `model`, `effort` | each at most 256 bytes, empty meaning "the destination Mac's default"; empty for a lease. `effort` is never Orchestra's sentinel (`OrchestrationMode.isOrchestra`, which `remoteStartSelection` honours): the answering Mac refuses such a card `malformed`, and the destination refuses such a permit |
| `workspaceClass` | `scratchContainer`, `linuxVM` or `macOSVM` for a lease (G-W3's classes); empty for a dispatch |
| `maxDurationSeconds` | `UInt64`, the lease's requested ceiling; 0 for a dispatch |
| `image` | at most 256 bytes, empty meaning the grantor's default image for the class |
| `issuedBy` | the signing Mac's device ID (1 to 128 bytes) |
| `issuedAtMilliseconds`, `notAfter` | milliseconds since 1970; `notAfter` is the decision time plus 15 minutes (§6.5), and a span above 15 minutes is refused |
| `signature` | Ed25519, exactly 64 bytes to verify |

Caps: the canonical encoding at most 16 KiB, checked on decode and by `canonicalBytes()`; a `GatewayStartProof` on the wire at
most 20 KiB (a mandate is at most 16 KiB, §6.3); a start or offer whose proof exceeds a cap is refused `proofMalformed` before any
signature work. The canonical bytes follow §6.1 (`CBOREncoder(wireDialect: .v1)`, RFC 8949 §4.2.1 key order, shortest integers, no
floats or tags), so the permit has no lists and nothing to normalize.

*What is signed, and how the second Mac compares it (point 2).* The permit carries the action's content in clear and the
signature covers it; the Mac that acts compares field by field, with no digest to rebuild. For a dispatch: the start's `message`
equals `taskText` byte for byte; the start's `projectID` maps, through `guestProjectKeys()` on this Mac, to the key equal to
`project`; `baseBranch`, `model` and `effort` equal the start's (empty equal to `nil`). For a lease: `spec.workspaceClass`,
`spec.checkout?.project` (empty when absent), `maxDurationSeconds` and `spec.image` equal the permit's. The answering Mac fills the
permit from the card's typed `subject` keys, which are what it showed; a card that lacks a key the permit needs is refused
`malformed` at the card, before it is shown.

*The request the Mac runs.* Comparing is not enough, because a start or offer has fields the permit does not name. So the guest
start gate **builds** the request it runs and never forwards the guest's struct: it calls `StartChatRequest`'s memberwise
initialiser with every argument spelled out (no defaulted argument left implicit), taking each value from the permit, from a
fixed guest value, or from the guest's request only where the table says so, and the guest's request is dropped after the
gate. The lease grantor builds its `WorkspaceLeaseOffer` and `WorkspaceLeaseSpec` the same way. "Refused" means the gate answers
`proofMismatch` (on a start) or `guestFieldRefused` (on an offer) with the field's name, and nothing starts. These rules hold for
every guest start and offer, with or without a proof; for a guest with no proof duty (`confirm.exempt`) the "from the permit"
values come from the guest's request after T5's scope, grant and project checks.

| `StartChatRequest` wire key | Rule for a guest start |
|---|---|
| `projectID` | from the permit: this Mac's local `ProjectID` whose `guestProjectKeys()` key equals `project`; the guest's value must map to it |
| `message` | from the permit: `taskText`; the guest's value must equal it byte for byte |
| `model`, `effort`, `baseBranch` | from the permit (empty is `nil`); the guest's values must equal them; an Orchestra `effort` is refused |
| `useWorktree` | fixed `true`: a guest start always runs in a worktree |
| `worktreeMode` | fixed `nil`, so `useWorktree` is taken at face value; a value sent is ignored |
| `auto` | fixed `false` (never Auto, D3); `true` is refused |
| `ship` | fixed `false` (no publishing, D3); `true` is refused |
| `attachments` | fixed empty; a non-empty list is refused (the card showed none) |
| `intelligence`, `purpose` | fixed `nil`; a value sent is ignored, so the Mac neither re-resolves an Intelligence stop to another model nor records a routed purpose the user did not see |
| `sshOverCloudflared` | fixed `nil`; a value sent is ignored, and the guest's value is never adopted onto the project (the mesh dispatch path adopts it today, `AppStore` 'SSH over cloudflared describes the project's origin') |
| `startOnRequestingDevice` | fixed `false`; `true` is refused (it would make this Mac forward the start to the requester) |
| `hydrangeaOriginDeviceID` (wire key `covalenceOriginDeviceID`, legacy fallback `carbonOriginDeviceID`) | fixed `nil`; a value under either key is refused (it would make the session Hydrangea-managed, which rebalancing may move to another Mac) |
| `materializedCheckout` | fixed `nil`; a value is refused |
| `requestID` | copied from the guest's request (correlation only; required on `startChatDirect`) |
| `gatewayProof` | consumed by the gate; the built request carries `nil` |
| *(no wire key)* mode | from the permit: `mode`, applied by this Mac; a start with no stated mode runs in review mode |

| `WorkspaceLeaseOffer` / `WorkspaceLeaseSpec` key | Rule for a guest offer (§6.2 governs the lease; G-W3 marks the keys it adds) |
|---|---|
| `leaseID` | copied (the borrower's idempotency key) |
| `sessionID` | copied as an opaque lease-holder id in the guest's namespace (§6.2) |
| `ownerGeneration`, `lockIdentity`, `adopt` | refused if set (§6.2) |
| `gateMode` | fixed `enforce` |
| `maxDurationSeconds` (G-W3) | from the permit; the guest's value must equal it; then the lesser of it and `guestLeasing.maxDurationMinutes` applies |
| `connectorLabel` (G-W3) | copied, display and audit only, at most 64 bytes |
| `gatewayProof` | consumed by the grantor; the built offer carries `nil` |
| `spec.workspaceClass` | from the permit; the guest's value must equal it |
| `spec.image` | from the permit (empty is the class default) and on `guestLeasing.images`; else refused |
| `spec.checkout` (G-W3) | from the permit: `{project, source: "published"}` when `project` is not empty, else absent; the guest's value must equal it |
| `spec.architectures` | fixed: this Mac's native architecture; a guest list that does not contain it is refused |
| `spec.allowsEmulation` | fixed `false`; `true` is refused (the card did not show emulation, and it costs the Mac more) |
| `spec.logicalName` | fixed: a name unique to the lease (§6.2), so no warm workspace is reused |
| `spec.cpus`, `spec.memoryGiB`, `spec.diskGiB` | copied, clamped to the Mac's ceilings (§6.2) |
| `spec.workdir` | refused if set; the gateway names a directory per command in `workspace_exec` |
| `spec.env` | refused if not empty; per-command environment travels on `LeaseExecRequest`, which §6.2 governs |
| `spec.guestUser` | refused if set; the grantor's default user |
| `spec.worktree` | refused (member session lanes only, §6.2) |

*A test that catches a new field.* T5 and G7 add a test per type (`StartChatRequest`, `WorkspaceLeaseOffer`, `WorkspaceLeaseSpec`)
that encodes a value with every property set and fails when the encoded key set differs from the keys the guest rule table names,
so a field added later fails the test until it has a guest rule: the same guarantee `guestVerdict`'s exhaustive switch over
`ClientMsg` gives for verbs.

*The card.* What the user approves must be what is signed.
- For a `dispatch` or `workspace_lease` card the Mac renders only the typed `subject` keys, and refuses `malformed` a card whose
  `arguments` is not empty, so the free JSON cannot disagree with what is signed.
- The Mac refuses `malformed`, before showing, a card whose task text or any typed string contains a character the user cannot see
  or judge: a default-ignorable code point (`Default_Ignorable_Code_Point`, which covers zero-width characters and variation
  selectors), a format character (general category Cf, which covers bidirectional controls), a private-use character (Co), an
  unassigned code point (Cn), a Unicode tag character (U+E0000 to U+E007F), or a control character other than line feed and tab.
- The Mac writes every permit field into what every device shows, so an older phone shows them too. Today's phone card
  (`ApprovalCardView`) shows a fixed header, the tool label and the risk, and renders `ApprovalRequest.input` through
  `approvalDetail`, which for an object shows only one of `command`, `path` and similar keys when present; it does not show
  `title` (only the notification does). So the Mac sets `title` to "<gateway> wants to run a task on <Mac>" (or "to borrow a
  <class> on <Mac>") and `input` to a single string: the destination Mac, project, mode, branch, model and effort (dispatch), or
  the class, time limit, image and project with D12's warning that the whole tree becomes visible to the vendor (lease), then
  "Task, written by the agent:" and the text. An empty `model` or `effort` is shown as "<Mac>'s default", because the answering Mac
  cannot know the destination's default; the same for an empty branch.
- Long text is owner question WQ11. Today the phone truncates a detail above 4,000 characters with "… [N more characters
  truncated]", scrolls the rest inside a bounded region, and enables Allow without the user scrolling; the task text cap is 8,192
  bytes, so the end of a long task can go unseen. The text here is written at WQ11's recommended answer: Approve stays disabled
  until the user has scrolled to the end, on the Mac and on a phone build that advertises it; a phone without that build receives
  the card only when the whole text fits in what it shows (under 4,000 characters), and otherwise the card is on Macs only.

*Who may mint a permit.* A permit is minted only from an explicit answer by the user on a member device: the Mac's own card,
or a phone paired as a member at approve scope answering through `approvalRespond`. On the Mac the card's `ApprovalRequest` is
marked as requiring an explicit user decision (`HydrangeaApprovalPolicy.requiresExplicitUserDecision` returns `true` for the
reserved card tools), so `HydrangeaApprovalBroker.cachedDecision` (a remembered "allow always") and auto mode
(`shouldAutoApprove`) never answer it; `Decision.allowAlways` counts as a single allow and is never remembered (§6.5). A guest's
`approvalRespond` for a card's approval id is refused, whatever session id the card uses: T5 lets a guest answer approvals on
sessions it started (tenancy plan §3.7), and that rule must test the approval's source, not only its session. Under WQ10's
recommended answer the answering device must also have authenticated the user (below).

*How the permit reaches the Mac that acts (point 1).* The answering Mac returns it in G-W8's `answer` event. The gateway puts it,
unchanged, in `gatewayProof` on the start (`startChatDirect` to `destinationDeviceID`, with a `requestID`, as T5's direct start
requires) or on the lease offer to that Mac. Nothing travels between Macs, and the gateway cannot change it without breaking the
signature. The gateway never forwards the permit (or the proof) to the vendor or to the agent: the agent sees only its pending
handle and `confirmation_status`. WQ5 compares this transport with two other ways.

*Single use (point 3).* The permit names one destination Mac, and that Mac records the use, durably, before it starts the session
or grants the lease. A second Mac refuses the permit because it is not the destination; the destination refuses a second use
because the mark exists. The mark has two keys, `permitID` and the pair (`gatewayDeviceID`, `requestID`), and a permit is refused
`proofUsed` if either is present. The second key matters because one card can be approved more than once: the card fans out to
every Mac and each Mac sends it to the phones, so the user (or two people holding two phones) can approve it on two devices, and
each answering Mac mints its own permit with a fresh `permitID`. Every such permit names the same `requestID`, so the destination
accepts only the first. A gateway that sends the same `requestID` to a Mac later than the honest fan-out shows the user a card
that looks new; approving it is a new approval.

The marks live in `<persistenceRoot>/hydrangea/gateway-permits-spent.json`: entries `{permitID, gatewayDeviceID, requestID,
notAfter}`, at most 4,096, written with an atomic replace before the start, pruned on load and on write. An entry is kept until its
`notAfter` plus 15 minutes plus the 120-second skew allowance: a sibling permit for the same card can be minted until the card
expires, at most 15 minutes after the first answer, and stays valid 15 minutes after that, so a shorter retention would let a late
sibling through. The store also keeps a **pruning floor**, the highest `notAfter` it has pruned; a permit whose `notAfter` is at or
below the floor is refused `proofExpired` whatever this Mac's clock says, so a clock stepped backwards cannot revive a pruned
permit. When the file is full of unpruned marks the Mac refuses `proofLimit` rather than evict one. **Check and mark are one
serialised step:** the store is an actor whose single call checks both keys, writes the mark and returns, so two starts carrying
the same permit (or two permits for one card) that arrive together cannot both pass.

A start that fails after the mark is written has used the permit, and the user approves again: the safe direction. Retries:
- *A lease offer re-sent* with the same `leaseID`, the same borrower and the same `permitID` is answered with the grant already
  made, as the grantor answers any re-sent offer today (`WorkspaceLeaseOffer` documents the idempotency); the idempotency check
  runs before the single-use check. The same `permitID` under another `leaseID` is `proofUsed`.
- *A `startChatDirect` whose reply is lost* is not idempotent (its documentation says so): the session started, the permit is
  spent, and a retry is refused `proofUsed`. A lost reply costs one new approval. The started session is still visible to the
  gateway in its session list (it records `permitID`), so the gateway looks for it before asking the agent to raise a new card.

Consequence for dispatch: the gateway chooses the Mac before it raises the card (it ranks the runner cards it receives under
`mesh.dispatch`), and the card shows "Runs on <Mac>". A proof-carrying dispatch is a direct start, never a parked mesh dispatch,
because a parked one can outlive `notAfter`. If the destination is unreachable when the gateway starts, the tool answers
`destination_unavailable` and the agent asks again, which raises a new card.

*The start runs here.* An accepted guest start runs on the destination Mac and is never forwarded or re-dispatched. Today's
`AppStore.startChatDirect` forwards a start only when `startOnRequestingDevice` is `true` (it then places the chat on the
requesting device), and a session becomes movable by rebalancing only when `hydrangeaOriginDeviceID` is set; the built request
fixes both (the table above), and `remoteStartChat` otherwise creates the session on this Mac.

*Authentication (WQ10).* At WQ10's recommended answer a permit is minted only when the answering device has authenticated the user:
Touch ID or the login password on a Mac (the answer's `authentication` field, §6.5, is `biometric` or `password`), and Face ID on a
phone. Neither happens today: nothing in the Mac app or the phone app uses LocalAuthentication, and the phone's "biometric-gated
card" for high-risk approvals is planned, not built (`docs/UX_IOS.md`, 'Biometric gate (planned)'); a high-risk approval is only
kept off the notification's inline actions and the Live Activity, so the user must open the app and tap Allow. `approvalRespond`
carries no authentication field, so the Mac learns that a phone authenticated only from a phone build that advertises the gate;
the Mac mints no permit from a phone answer unless the phone advertises it, and an older phone's answer to a card is treated as
not authenticated (the card stays open on the Macs).

*Clocks.* `notAfter` is the signing Mac's clock and the destination compares it with its own. The destination accepts up to 120
seconds of skew: it refuses when its time is past `notAfter + 120 s`, or when `issuedAtMilliseconds` is more than 120 s ahead of its
time. Macs in one mesh normally keep network time; a Mac whose clock is wrong by more refuses valid permits (`proofExpired`),
which fails closed and is logged with both times.

*Starts under a mandate (point 4, WQ7 option (a)).* A start or offer under a standing mandate carries `kind: "mandate"`, the signed
`GatewayMandate` (§6.3), `mandateStep` (the index of the step) and, for a dispatch, `mode`. The Mac checks that the mandate is
signed by a member Mac in its own store, is for this gateway, is in force (`notBefore` to `notAfter`, not `revoked`, revision not
below this Mac's tombstone floor for it), that step `mandateStep` names the action's tool (`dispatch` or `workspace_lease`), that
the step's constraint on its `project` argument (`equals`, `oneOf`, `prefix` or `any`) admits the start's project, and, when the
step constrains `mode` to one value, that the proof's `mode` is that value. **A step that does not fix the mode runs in review
mode**, whatever the proof says, so a mandate grants change mode only where the user saw "change" on the mandate card. It counts
accepted mandate starts per mandate per day on this Mac against the mandate's `dispatchesPerDay` or `leasesPerDay` budget
(refusing `mandateBudget` above it); that budget is per Mac, so the mesh-wide ceiling is the budget times the number of Macs. It
matches no other argument: the task text of a mandate start is not checked on the Mac. This partly reverses D13's "no Mac-side
matcher": the Mac matches the step, the project and the mode, though not the text (WQ7 puts this to the owner, with the option of
checking only that the mandate is signed, in force and for this gateway). The built request follows the table above, with the
mandate supplying the project and mode in place of a permit and the guest's request supplying the text. The mandate type ships in
G6, so until a Mac's build has G6 it refuses `kind: "mandate"` with `mandateUnsupported`, which fails closed.

*Alternatives for points 1 and 3, with what each costs and how each fails.* The recommended pair is 1A with 3A.

| | Way | Cost beyond 1A plus 3A | How it fails |
|---|---|---|---|
| 1A | The permit rides in `gatewayProof` on the start or offer (above) | none | a start grows by up to 20 KiB; an older Mac ignores the key, which matters only on Macs that refuse guest starts anyway |
| 1B | The gateway first sends the permit to the destination as a new G-W8 input `present`; the destination arms it until `notAfter`, and the guest's next start whose content matches consumes it; the start message is unchanged | about 0.5 day (the armed table, its expiry, matching a start to an armed permit) | the destination must have the G-W8 view open, so the start gate depends on the state of a view; view frames and `ClientMsg`s on one connection are not ordered against each other, so the code must close a present-then-start race; a drop between the two leaves an armed permit until it expires; two starts with the same content compete for one permit |
| 1C | The start carries only `permitID` and `issuedBy`; the destination fetches the permit from the signing Mac over a new member-only view and spends it there (which also settles point 3 without naming a destination) | about 1 to 1.5 days (a member-to-member view, its corpus, timeouts) | a start is refused whenever the signing Mac is asleep, closed or on another network, which is common: the user approves on a laptop and closes it; every start waits on a second Mac |
| 3A | The permit names one destination Mac, which keeps a durable spent mark (above) | none | an approval is lost if the named Mac goes away within 15 minutes (the agent asks again); the gateway must choose the Mac before the card; a proof-carrying dispatch cannot be parked |
| 3B | The destination issues a nonce: the gateway asks the chosen Mac for a nonce before the card, the card and permit carry it, and the destination accepts each nonce once | about 0.5 day (a nonce request on the G-W8 view, an in-memory nonce table) | the same lost approval as 3A, plus a destination restart voids outstanding nonces; in exchange, freshness no longer depends on the two Macs' clocks |
| 3C | The signing Mac holds the spend (1C) | as 1C | as 1C |
| 3D | No binding: the permit is good on any Mac, each Mac keeps its own spent mark until `notAfter` (§6.5 as written) | saves about 0.25 day | a compromised gateway can replay one approval once on every member Mac within 15 minutes: N identical tainted sessions or leases for one approval, N being the number of Macs |

**(c) Who sends, verifies and enforces.** The answering Mac signs the permit (G4, with the card). The gateway carries it and cannot
alter it. The Mac that acts verifies and enforces: T5's start gate for a start, the lease grantor for an offer (§6.8, the proof step
before the per-offer list). The gateway also checks each permit against the answering Mac's signing key in its roster before it
uses it, so a bad permit is caught before a start is sent; that check is a convenience, not the boundary.

*Verification, in order*, after T5's scope, grant and project checks and its guest rules for starts (or after §6.8's view-open
steps for an offer), and before taint is applied and anything starts. The first failure ends it; nothing is started or granted.
1. **Is a proof required.** Unless the guest's verified grant (from this Mac's own pin) holds `confirm.exempt`, a start or offer
   that carries no `gatewayProof` is refused `proofMissing`. If the grant holds `confirm.exempt` and there is no proof, skip to the
   start, still through the built request of the tables above. A proof that is present is always verified, whether or not the
   grant requires one, and a bad one is refused. (Under WQ9 (b) or (c) the rule reads: if the grant holds `confirm.required` and
   there is no proof, refuse.)
2. **Shape.** The proof decodes within its caps, `kind` is `card` or `mandate`, and the field that kind needs is present; else
   `proofMalformed`. A `mandate` proof on a build without G6 is refused `mandateUnsupported`.
3. **Signer.** `issuedBy` (or the mandate's `issuedBy`) is this Mac itself, or a device in this Mac's own paired-device store with
   member trust, kind `mac`, a pinned scope of approve or higher, and no tombstone, read from that store and never from the
   request or a roster push in flight. Under T3 as built such a pin exists only if a member Mac introduced it, the user paired it
   directly, or the user confirmed its change to `mac` (decision T3-15: gossip never changes an existing pin's kind to `mac`). So
   trusting a signer means trusting every member Mac's introductions: a Mac introduced by any member Mac is a valid signer here.
   A device that is not pinned here, a guest, a phone, a `cloud` or `headless` member, a Mac pinned below approve scope, and a
   tombstoned Mac are all refused `proofSignerNotMember`.
4. **Signature.** The record verifies against that pin's signing key (`MeshMember.signingPublicKey`), fail closed as
   `GuestGrant.verify`; else `proofSignature`.
5. **Gateway.** `gatewayDeviceID` equals the authenticated peer's device ID; else `proofOtherGateway`.
6. **Destination** (card only). `destinationDeviceID` equals this Mac's device ID; else `proofOtherDestination`.
7. **Action** (card only). `action` is `dispatch` for `startChatDirect` and `lease` for an offer; a permit on `startChat` (a mesh
   dispatch, which may park) is refused as well; else `proofMismatch` with detail `action`.
8. **Time.** For a permit: `notAfter - issuedAtMilliseconds` at most 15 minutes, `issuedAtMilliseconds` not more than 120 s ahead of
   this Mac's clock, this Mac's clock not past `notAfter + 120 s`, and `notAfter` above the spent store's pruning floor. For a
   mandate: in force as described above. Else `proofExpired` (a span above 15 minutes is `proofMalformed`).
9. **Content.** The comparison of 'What is signed' for a permit, or the step, project and mode checks for a mandate, and every
   "refused" row of the two tables; else `proofMismatch` (or `guestFieldRefused` on an offer) with the first differing field's
   name in the detail (never its value), or `mandateNoStep`.
10. **Single use and budget**, one serialised call on the spent store. For a permit: neither `permitID` nor (`gatewayDeviceID`,
    `requestID`) is marked (else `proofUsed`; a re-sent lease offer with the same `leaseID` and `permitID` was answered before this
    step) and the store has room (else `proofLimit`); both marks are written. For a mandate, the day's count is below the budget
    (else `mandateBudget`); the count is written.
11. The start (or lease) proceeds from the built request, on this Mac, tainted as for every guest (D3), in the permit's `mode`
    (review when none is stated), and the session or lease records `permitID` (or `mandateID`) for the audit.

*What a Mac does with each failure (point 5).* Every case refuses the one request and leaves the connection and the guest's
other sessions alone; the refusal is counted by the existing per-connection guest refusal count (`GuestServingPolicy.logRefused`,
logged the first time per verb). On a start the requester gets `chatStarted(WireChatStarted(requestID:, error: "gateway proof
refused: <reason>"))`; on an offer, `guestProofRefused` with the reason in `detail`. Because a well-behaved gateway never sends a
missing, foreign, expired or reused proof, the first such refusal per guest per hour also raises a mesh notice on that Mac ("<guest>
sent a dispatch without your approval; it was refused"), and the Guests group in Remote Access shows the latest one. The cases the
brief named: no proof, `proofMissing`; a stale proof, `proofExpired`; a proof signed by a device that is not a member Mac in this
Mac's own store, `proofSignerNotMember` (even when its signature is good); a proof for another destination, `proofOtherDestination`;
a second use, `proofUsed`.

*Log lines* (the portable logger `GuestServingPolicy` uses, `mesh-lifecycle`; id prefixes of 8 characters):
- `mesh: guest <guest8> start refused proof <reason> <field?>`
- `mesh: guest <guest8> start accepted permit <permit8> from <mac8> mode <review|change>`
- `mesh: guest <guest8> start accepted mandate <mandate8> step <n> from <mac8>`
- `mesh: guest <guest8> proof expired: notAfter <ms> now <ms>` (the clock case, with both times)
- `mesh: gateway permits spent store full (<n>)`
- `lease: guest <guest8> offer <lease8> refused proof <reason> <field?>` (§6.8's lease prefix)
The refusal lines are rate-limited as `GuestServingPolicy.logRefused` is: the first per connection and verb is logged, later
ones are counted and the counts logged when the connection closes (`logRefusalCounts`), so a gateway sending refused starts in a
loop cannot flood the log. The accepted lines are bounded by the starts themselves. Never logged: the task text, the arguments,
model or branch names, or the signature; the project appears only as an 8-character prefix of its key.

*Mixed versions.*
- A Mac before T5 (T3 or T4) refuses every guest start before it reads the field, so a proof sent there is never acted on; a member
  never sends the field. `StartChatRequest`'s decoder reads named keys only, so an older Mac decoding a start with `gatewayProof`
  ignores the key; that matters only for a guest start, which that Mac refuses anyway.
- From T5 every Mac that accepts a guest start runs this check: it ships in the same build as the gate, so no build accepts a
  start from a guest that owes a proof without checking it.
- *An older build and the grant value.* An older build (T3 or T4) treats an unknown grant value as opening nothing when it
  *serves* the guest, but its grant editor shows the value as an ordinary toggle and lets the user untick it, signing a higher
  revision that every Mac adopts ('What exists today'). At WQ9's recommended answer that is safe: the value is `confirm.exempt`,
  and dropping it only makes the guest owe proofs. Under WQ9 (b) or (c), with `confirm.required`, it is not: unticking it on an
  older Mac removes the protection mesh-wide. That answer needs two more things: T4 makes unknown rights locked (shown, not
  editable) in `GuestGrantEditor` before T5 ships, and T5 refuses to adopt, or asks the user on the Mac about, a grant revision that
  drops `confirm.required` while keeping `mesh.dispatch` or `workspace.lease` (a Mac still on T3 when T5 ships can still sign one).
- A Mac without G7 refuses a guest at the lease view open (§6.8), so an offer's proof never reaches a grantor that cannot check it.
- A Mac with T5 but without G6 refuses mandate proofs (`mandateUnsupported`); the gateway then raises a card for that call.
- A Mac without `canEnforceGuests` is never reached (T3 withholds the gateway from it).
- *Capability bit.* None. The bit rule allows a bit only for a feature new in the bit's own build, and the check is new in T5's
  build together with the only thing it guards (guest starts), so there is no Mac that accepts guest starts and lacks the check;
  a bit would only spare the gateway a refused round trip. The lease side is negotiated by the lease view's admission, and the
  mandate form fails closed with a named reason. The phone-side features of WQ10 and WQ11 (Face ID before a card's Allow, Allow
  enabled only after scrolling to the end) are new in a phone build, so a phone capability saying so is within the bit rule; it
  is a wire item of its own, counted in (g) and to be approved with this item if WQ10 (a) or WQ11 (a) is chosen.

**(d) Security.** **What the permit binds:** that one session starts (or one workspace is lent), on the Mac the user saw named on
the card, in the project, mode, branch, model and effort shown, with the task text shown as its first message, once per card,
within 15 minutes of the approval, and with every other start or offer field fixed by this Mac. **What it does not bind:** what the
agent does afterwards. Once the session runs, the gateway can type into it, and the session's own tool calls raise their own
permission prompts; the permit says nothing about either. The bounds there are taint and the restricted profile (D3), review mode
enforced by this Mac, and who may answer those prompts (WQ8).

A compromised gateway that owes proofs therefore cannot start a session or borrow a workspace the user did not approve; reuse a
permit on another Mac, twice on the same Mac, or once per approving device; change the task, project, branch, model, effort or
mode; turn a review into a change; add attachments, Auto, shipping, Orchestra, forwarding or an Intelligence stop; or present a
permit signed by a phone, a guest, a runner, a Mac pinned below approve scope, or a device this Mac has not pinned as a member
Mac. Under a mandate it can start any dispatch (or lease) in the mandate's projects, in review mode unless a step fixes change
mode, within the per-Mac daily budget, until the mandate expires (at most 30 days, §6.3): the task text under a mandate is the
gateway's, as D13 accepted.

*What the code allows after the start (checked 2026-11-13).*
- *Typed text and the session's model, effort or mode.* On the Mac, text arriving as `sendInput` goes to the backend as the user's
  message; the `/override:` syntax is parsed only in the Mac's composer (`ComposerModelOverride`, `ChatInputField`), not on the
  input path. Model, effort and Auto change only through `setSessionModel`, `setSessionEffort`, `setSessionIntelligence` and
  `setSessionAuto`, which T3 refuses to a guest as member-only (`guestVerdict`). What the agent CLI itself does with a message
  that begins with `/` (Claude Code's built-in commands such as `/model` or `/permissions` in `--input-format stream-json`, and the
  Grok and Codex equivalents) is CLI behaviour this repository does not show. The Claude backend pins `--permission-mode default`
  and routes every prompt through the host's `--permission-prompt-tool`, and the Grok plugin's own default `permissionMode` is
  `bypassPermissions` (`GrokBuildBackend.swift`), so T5 must either show per backend, by test, that guest input beginning with
  `/` changes neither model, effort nor permission mode, or refuse such input from a guest. Until vault E2 and E3 land, a tainted
  session runs the Claude backend only (engineering resolution of 2026-11-11).
- *The session's own approvals and review mode.* "Review mode" does not exist in code today; U2 describes it as a read-only
  worktree. If it were built on the agent's plan mode, approving the agent's `ExitPlanMode` (a deliberate-decision prompt,
  `requiresExplicitUserDecision`) would take the session out of it. So T5 enforces review mode on the Mac (the worktree mounted
  read-only, writes refused by the gate), not through the agent's plan mode, and a guest never answers `ExitPlanMode` or any
  deliberate-decision prompt (WQ8 (b)).

What stays open:
- *Revocation of a signer.* A destination accepts a signer's permits until it has adopted the tombstone revoking that Mac. A permit
  signed before the revocation stays usable at a destination that has not yet seen it for up to about 17 minutes after it was
  signed (15 minutes of validity plus 120 seconds of skew). A revoked Mac that keeps signing is accepted by a destination for as
  long as that destination has not adopted the tombstone; the stop that holds on every Mac at once is revoking the gateway's grant.
- A mandate revoked on one Mac is known to another Mac only from its own tombstone floor (the same gap as connectors, §6.3).
- The per-Mac mandate budget multiplies by the number of Macs.
- Session input, `session_stop` and fills carry no proof (D13); WQ8 asks who answers the session's prompts.
- A Mac whose clock is ahead by more than the skew rejects good permits; one that is behind accepts a permit up to that much late,
  but never one at or below the pruning floor.
Caps and fail-closed decode as in §6.1; nothing in the proof is logged beyond prefixes and reasons.

**(e) Fixtures and tests.** New corpus `hydrangea/fixtures/gateway-start-permit/v1`, generated once and never regenerated (its
README says so, as `guest-grant/v1`'s does): the signer's public key; `permit-dispatch.*` and `permit-lease.*` (canonical bytes,
signature, the JSON and CBOR wire forms); tamper cases `changed-task-text`, `changed-project`, `changed-mode`, `changed-model`,
`changed-destination`, `other-gateway`, `changed-action`, `extended-not-after`, `long-span`, `changed-issuer` and
`truncated-signature`, each with the verdict `rejected`; `start-with-proof.json` and `.cbor.hex` (a `startChatDirect` carrying a
proof) and `offer-with-proof.json` and `.cbor.hex`; and `verdicts.json`, one row per verification step naming the input and the
expected reason. `guest-grant/v1` gains an additive `confirm-grant.*` set (a grant holding `mesh.dispatch` and `confirm.exempt`, or
`confirm.required` under WQ9 (b) or (c)); its existing files stay byte-identical. `protocol-abi` takes no vector (the corpus pins
optional keys at their defaults, and the existing `startChat` and `startChatDirect` vectors must stay byte-identical, which a test
asserts): 545 of 545. Tests:
- every row of `verdicts.json` through the real gate;
- an existing pin whose kind gossip tried to change to `mac` is refused as a signer (T3-15 left it unchanged); a Mac pinned below
  approve scope is refused; a permit signed by a Mac that another Mac introduced is accepted, and by a tombstoned Mac or a
  `cloud` member is refused;
- single use: the marks survive a restart and are written before the start; two permits for one card (two answering Macs) give
  one start; two concurrent starts with one permit give one start; a permit at or below the pruning floor is refused after the
  clock is stepped back; the store-full refusal; a re-sent lease offer with the same `leaseID` and `permitID` gets the same grant;
- clock skew at both edges; a permit from Mac A used on Mac B is refused;
- the built request: every row of both guest rule tables (each "refused" field refused, each fixed value applied whatever the
  guest sent, `sshOverCloudflared` never adopted onto the project, an Orchestra effort refused); the key-coverage test for
  `StartChatRequest`, `WorkspaceLeaseOffer` and `WorkspaceLeaseSpec`; a start with no stated mode runs in review mode; an accepted
  start runs on this Mac and is not forwarded;
- the card (G4): a card with non-empty `arguments` for `dispatch` or `workspace_lease` is refused; one test per refused character
  class (Cf, Co, Cn, default-ignorable, a tag character); the composed `title` and `input` carry every permit field and "<Mac>'s
  default" for an empty model;
- who may mint (G4, T5): a remembered "allow always" does not answer a card; auto mode does not answer a card; a guest's
  `approvalRespond` for a card is refused; and, under WQ10 (a), an answer from a phone that does not advertise Face ID mints no
  permit;
- the lease grantor's proof step; `mandateUnsupported` before G6; a mandate step without a fixed mode runs in review mode; the mesh
  notice once per hour; the refusal log lines once per connection and verb.

**(f) Open choices** (engineering; the product choices are WQ5 to WQ11).
1. *Content in clear or a digest.* In clear with field comparison (recommended: the second Mac compares bytes, and the permit is
   at most 16 KiB) or a digest of a canonical subject (smaller, but the Mac must rebuild the subject from the start exactly, and
   the mode would still have to travel in clear).
2. *A new record or new fields in `GatewayCardAnswer`.* A new record (recommended: G-W8 is approved as specified and its answer
   stays as written; the permit is issued only for dispatch and lease cards) or adding `destinationDeviceID` and the content to
   the answer (one record, but it changes an approved item's signed form before it is built).
3. *Where the spent marks live.* A small file beside the store (recommended) or the node's database (none is used for this kind of
   state on every build).
4. *How the permit travels.* 1A (recommended), 1B or 1C in the table above. The owner is asked only about single use (WQ5),
   because 1B and 1C change what the user sees only through their failures.
5. *Unknown-key coverage.* An encode-and-compare test per type (recommended: no access change to the types' private
   `CodingKeys`) or making each `CodingKeys` `package` and `CaseIterable` with an exhaustive switch (a compile-time check, at the
   cost of touching three public types' declarations).

**(g) Size and wave** (revised 2026-11-13; the first version said 3.5). **ACCEPTED 2026-11-15** (platform plan, Decisions table,
'Sizes accepted'; the owner chose 'Accept; size at breakdown'). About 8.5 eng-days in all at the answers decided on 2026-11-15
(the recommended option of each):
- **T5, 3.5** (Track T): the grant value, the record and its corpus, the field, the gate's eleven steps and the spent store with
  both keys, the pruning floor and the serialised check (1.5, as before, plus 0.25 for the second key and floor); building the
  request from the guest rule table and the key-coverage tests (0.5); refusing a guest's `approvalRespond` on a card and the
  explicit-decision marking (0.25); review mode on the Mac and the per-backend test of guest input beginning with `/` (0.5);
  `confirm.exempt` in the editor ("Does not need my approval", unticked) and its wording (0.25); rate-limited logs, notice and
  the remaining tests (0.25).
- **G4, 3.5** (Track G; includes iOS): the card's subject keys, the permit on the answer, choosing the destination, attaching and
  pre-checking the proof, `destination_unavailable` (1, as before); the character refusals and the composed `title` and `input`
  (0.5); Approve after scrolling to the end on the Mac and the phone, and the phone's rule for long text (WQ11 (a), 0.75); Touch ID
  or password on the Mac and Face ID on the phone with its capability (WQ10 (a), 1); the explicit-decision path in the card
  source and its tests (0.25).
- **G7, 1** (Track G, depends on G-W3): the grantor's proof step, the lease rule table and its key-coverage tests, the idempotent
  re-send with a permit.
- **G6, 0.5** (Track G): the mandate form, with review mode when a step does not fix the mode.
D13's 1.5 days in G4 and G5 (§7) covered the proof check without these points, so this item adds about 7 days to the tracks if
approved as written: 3.5 in T5 and 5 in Track G's waves, less D13's 1.5 already in §7. Other answers: WQ9 (b) adds about 1
day (T4 0.5 to lock unknown rights in the editor, T5 0.5 to refuse or ask about a revision that drops `confirm.required`); WQ10 (b)
saves about 0.25, (c) about 1; WQ11 (b) or (c) saves about 0.5; WQ5 and WQ7 as their options state. §7 is not changed by this
proposal.

*Accepted 2026-11-15.* The owner accepted G-W12's about 7 more eng-days: T5 6 to 9.5 (+3.5), G4 +3.5, G6 +0.5 and G7 +1, with
D13's 1.5 in G4 and G5 (split never set) replaced by them, so Track G goes from 74 to 77.5 (74 + 5 - 1.5). The platform plan's
estimate tables and totals carry the new figures, as do the wave table and milestones in §7 and the header at the top of this plan
(G4 13, G5 5, G6 6.5, G7 10.5, 77.5 in all). Nothing else is re-estimated, and each later wave is sized when its breakdown is written.

### 6.9 For approval

**PROPOSED 2026-11-11; five of the seven APPROVED 2026-11-12 (D10): items 1 to 5. Items 6 (G-W9) and 7 (G-W3) are still
proposed. Item 8 (G-W12, added 2026-11-13) was APPROVED 2026-11-15 (D22), its lease half with G-W3; G-W1 and G-W2, which are
not in this table, were approved the same day (D22).** The seven items in the order the waves need them. The platform plan gives no calendar per
wave, so each "approve by" date is the wave's earliest start by that plan's own arithmetic (6 eng-days per calendar day, the
named prerequisites run back to back from 2026-11-12, nothing else counted). Real starts will be later; approving by these dates
never holds a wave up.

| # | Item | One line | Wave that needs it | Approve by |
|---|---|---|---|---|
| 1 | G-W11 | A guest is refused at the lease view unless its signed grant holds `workspace.lease` (T3 makes guest access to SDK views deny-by-default); the full admission rule, refusals and log lines come in G7 | T3 (refusal half), G7 (admission) | **approved 2026-11-12** (needed before T3 starts, 2026-11-12) |
| 2 | G-W10 | Both MCP revisions on one TLS endpoint, the OAuth server and its metadata, opaque audience-bound tokens; public SDK: the two-revision `MCPServerCore` and an `MCPRequestAuthorizer` hook | G2 (G1a's listener carries its HTTP framing) | **approved 2026-11-12** (needed by 2026-11-16 on the 2026-11-11 sizes: G1 14 + V2 6 + T3 6 = 26 eng-days, 26 / 6 = 4.3 days after 2026-11-12) |
| 3 | G-W4 | Mac-signed connector and mandate records on the `GuestGrant` scheme, corpora `gateway-connector/v1` and `gateway-mandate/v1` | G2 (connector), G6 (mandate) | **approved 2026-11-12** (needed by 2026-11-16) |
| 4 | G-W8 | The `org.hydrangea.gateway` view: cards a Mac builds from verified records, a signed answer, tombstone and audit delivery, forwarded fills | G2 (consent), G4, G6, G8 | **approved 2026-11-12** (needed by 2026-11-16) |
| 5 | G-W5 | `gateway.audit`: signed, hash-chained events per gateway, republished by Macs, members only, continuity checks and a cross-check against G-W8 | G2 | **approved 2026-11-12** (needed by 2026-11-16) |
| 6 | G-W9 | The `org.hydrangea.guest.results` view: paged result, diff, branch and trace summaries for granted projects | G3 | **still proposed.** Approve by 2026-11-19: G1 14 + V2 6 + T3 11.5 = 31.5 eng-days, 5.25 days after 2026-11-12, then G2 9.5 + T4 4 = 13.5 eng-days, 2.25 days more (it was 2026-11-18, on T3 at 6 and G2 at 8) |
| 7 | G-W3 | `workspace.lease` semantics: classes as `workspace-class/` entries in `kinds`, an optional published-branch copy, Mac-local limits, the restricted profile forced on the lease | G7 | **still proposed.** Approve by 2026-12-23 (G7 follows the conversion: best about 2026-12-23, expected about 2026-12-31, platform plan after the T3 work breakdown of 2026-11-11; it was 2026-12-22 and 2026-12-30 before it; the 2026-11-12 sizes do not move them, see the platform plan's note of that date) |
| 8 | G-W12 | D13's proof on the wire: a Mac-signed permit for one card, one destination Mac and one use, in an optional `gatewayProof` on a guest start and lease offer; the Mac rebuilds the start or offer from the permit and fixed guest values; `confirm.exempt` (or `confirm.required`, WQ9); WQ5 to WQ11 answered with it | T5 (start check), G4 (signing, card), G6 (mandate form), G7 (lease check, with G-W3) | **approved 2026-11-15** (D22), with WQ5 to WQ8, WQ10 and WQ11 decided (D16 to D21); it was due **before T5 starts**, because the check ships in T5's build (WQ9 (b), which would have needed T4 to lock unknown rights in the editor, was not chosen, D15). The lease half is approved with G-W3 (item 7), which is still proposed |

**Days these specifications add beyond the §7 sizes of 2026-11-11:** G-W3 1.5 (G7), G-W5 0.5 (G2), G-W8 1 (G2), G-W9 1.5 (G3);
1.5 + 0.5 + 1 + 1.5 = 4.5, and owner question WQ3's option (b) about 1.5 more (G4 and G5). *Status 2026-11-12:* G-W4, G-W10 and
G-W11 added nothing (their work was already in G2, G6 and G7). **Decided and now in §7:** G-W5 0.5 and G-W8 1 (stage one is
approved; G2 8 to 9.5), the published-branch copy 1.5 (decided with WQ2, D12; G7 8 to 9.5, though G-W3 itself is not approved)
and WQ3's proof check 1.5 (D13; G4 and G5); 0.5 + 1 + 1.5 + 1.5 = 4.5, so the track is 69.5 + 4.5 = **74 eng-days (82 with vault
E1 and E4)**. **Still conditional on a later approval:** G-W9's 1.5 (G3 5 to 6.5), which would make the track 75.5 (83.5 with E1
and E4) if G-W9 is approved as specified. *G-W12, 2026-11-15:* its about 7 eng-days (§6.8a (g)) were accepted on 2026-11-15: T5
+3.5 (Track T) and, in Track G, G4 +3.5, G6 +0.5 and G7 +1 less D13's 1.5, so the track is 77.5 (85.5 with E1 and E4); the 74 above
is the figure of 2026-11-12, and the 75.5 for G-W9 would become 79 on the same basis. *Second set, 2026-11-15:* tenancy T5's work
breakdown (tenancy plan §7.3.12) counts G4's Mac half, about 3 eng-days, in T5b, so G4 is about 10 and the track is 74.5 (86 with E1
at 5.5 and E4 at 6); with G-W9 it would be 76.

### 6.10 Questions for the owner

**PROPOSED 2026-11-11; WQ1 TO WQ4 DECIDED 2026-11-12 (owner, D11 to D14), each as recommended. WQ5 to WQ11 (G-W12, 2026-11-13):
WQ9 DECIDED 2026-11-14 (D15), as recommended; WQ5 to WQ8, WQ10 and WQ11 DECIDED 2026-11-15 (D16 to D21), each as recommended.** Only the product and security
trade-offs; the engineering choices are in each subsection's part (f) with a recommendation. Each question keeps its options as
written, with the chosen one marked and the others kept in one line.

- **WQ1. Which workspace classes may a guest borrow by default (G-W3)? DECIDED 2026-11-12 (D11): (a).** None preselected: the
  user ticks each class when granting, and each Mac opts in per class. Not chosen: (b) container and Linux VM preselected, (c)
  containers only in the first version. Written into §6.2 (the 'Kinds' paragraph, (f) 3) and §6.8 step 5.
  (a) None preselected: the user ticks container, Linux VM and macOS VM one by one when editing the grant, and each Mac also opts
  in per class. **Recommended:** lending is U5's high-risk case, the gateway is internet-facing, and macOS VM slots are scarce.
  (b) Container and Linux VM preselected, macOS VM opt-in.
  (c) Containers only in the first version.
- **WQ2. May a lent workspace hold a project checkout in the first version (G-W3; platform plan Open question 15, which G0 did not
  examine)? DECIDED 2026-11-12 (D12): (a).** Yes: a copy of the published branch with no lane and no write-back, and the approval
  card warns that the whole tree becomes visible to the vendor; about 1.5 days, now counted in G7 (§7). Not chosen: (b) no
  project in the first version, (c) only for projects the user marks "may be lent" in project settings. Written into §6.2.
  (a) Yes: a copy of the published branch with no lane and no write-back, results out through `workspace_file_get`, and the lease
  card naming the project and saying the whole tree becomes visible to the vendor. **Recommended:** every lease already raises a
  card, and the copy costs about 1.5 days.
  (b) No project in the first version.
  (c) Only for projects the user marks "may be lent" in project settings (one more synced setting).
- **WQ3. Should Macs require proof that the user approved a card before they accept a gateway's dispatch or lease (G-W8, G-W4)?
  DECIDED 2026-11-12 (D13): (b).** Yes for cards, not for standing mandates. A dispatch or lease a gateway makes on a card must
  carry an answer signed by one of the user's Macs, marked by the sixth grant value `confirm.required`, shipped in the same
  build as the guest start gate (T5); about 1.5 days in G4 and G5, now in §7. Not chosen: (a) no proof, as resolved on
  2026-11-11 (that resolution is superseded), and (c) a Mac-side mandate matcher as well, about 3 days. Written into §6.5 ('The
  proof a Mac requires'), §6.8 and §6.3 (d). **Left open by the specification, to settle before T5 starts** (the owner was not
  asked these, and none is marked decided):
  - *Which digest the verifying Mac compares.* `GatewayCardAnswer.requestDigest` covers the whole `card` input as the answering
    Mac received it, and the answering Mac may not be the Mac that gets the start. Either the answer gains a field holding the
    digest of the start's own content (task text, project, mode, or the lease's class, project and time limit), which the
    verifying Mac recomputes, or the start carries the whole card input beside the answer.
  - *How a start under a mandate is told from a start on a card.* The decision exempts mandates, but a grant that holds
    `confirm.required` applies to the whole device. Either a mandate-covered start carries the signed `GatewayMandate` in place
    of an answer, which a Mac checks for signature, expiry and run limits but cannot match step by step (the matcher was not
    chosen), or a gateway that runs mandates is paired without `confirm.required` and so gets no Mac-side proof at all.
  - *Where single use holds.* A Mac records a used answer until its `notAfter`, so the same answer replayed to a second Mac is
    accepted there unless the answer names the Mac that may use it or Macs share their used marks.
  - *How the answer reaches the Mac.* As an additive optional field on the guest's start message and on the lease offer (a wire
    change no approved item covers; it needs its own approval before T5 starts), or as an input on the G-W8 view just before the
    start, correlated by `requestID` (no change to the start message).
  - *Which calls need a proof.* The decision names a dispatch and a lease. Input to a running session, `session_stop` and a
    vault fill are also confirmed on a card (L3) and stay gateway-enforced; whether they need proofs too is not decided.
  (a) No, as resolved on 2026-11-11: cards and mandates are enforced on the gateway only, and a compromised gateway can skip them;
  the Mac ceiling is the grant and taint.
  (b) Yes for cards: a start or lease offer from the gateway carries a `GatewayCardAnswer` signed by a member Mac, and the Mac
  checks the signature, the task digest, the expiry and single use. Calls covered by a mandate stay gateway-only. Which guests must
  carry proofs is marked by a sixth grant value, `confirm.required`; shipped in T5's build with G4's Mac half, no Mac build would
  accept such a guest's start without checking it. About 1.5 days in G4 and G5. **Recommended:** drill GD5 would then show that a
  compromised gateway cannot dispatch without the user.
  (c) Yes for cards and mandates: a Mac-side mandate matcher as well, about 3 days.
- **WQ4. How long does a connector last before it must be approved again (G-W4)? DECIDED 2026-11-12 (D14): (a).** 90 days,
  renewed by an approval card on a Mac before it expires. Not chosen: (b) 30 days, the bearer fallback's lifetime, and (c) no
  expiry. Written into §6.3 (the `notAfter` row, (f) 4).
  (a) 90 days, renewed by a card on a Mac before it expires. **Recommended.**
  (b) 30 days, the same as the bearer fallback.
  (c) No expiry; it lasts until revoked.

**What D13 needs from T5, and what it adds to the approvals due before T5 starts (2026-11-12).** T5's Mac-side guest start gate
(tenancy plan §3.7) must, in the same build as the taint profile of D3 and G-W2, check a proof for a guest whose grant holds
`confirm.required`, and keep a record of used answers. The list to approve before T5 starts was G-W1 and G-W2; **it now also
holds two things the owner was not asked to approve as wire items**: the sixth `DeviceGrant` value `confirm.required` (named in
WQ3's option, so its choice is decided, but it is a grant-vocabulary change like G-W3's and has no item number), and the way the
answer reaches the Mac on a guest start (the bullet 'How the answer reaches the Mac' under WQ3 above). *Corrected 2026-11-13:*
under G-W12 what T5's gate checks is the `GatewayStartPermit` (§6.8a), not the `GatewayCardAnswer`; the answer stays G-W8's
(approved) and the permit carries only its digest. So the permit type, not the answer type, must exist when T5's gate is built,
and G-W12 numbers the two unnumbered things above as one item. The grant value's choice was reopened by WQ9: the review of
2026-11-13 found that `confirm.required` can be unticked on an older Mac's grant editor, and the owner decided on 2026-11-14
(D15) to replace it with `confirm.exempt`, which changes D13's wording. The list to approve before T5 starts is therefore G-W1, G-W2 and G-W12 with WQ5
to WQ11. G-W1 and G-W2 are unchanged and still to be approved. Nothing is
marked approved here that the owner was not asked about. **Done 2026-11-15:** the owner approved G-W12, G-W1 and G-W2 and decided
WQ5 to WQ8, WQ10 and WQ11 (D16 to D22), so the list to approve before T5 starts is empty and T5 no longer waits for the owner.
G-W12's lease half still waits for G-W3.

**Questions raised by G-W12 (proposed 2026-11-13, revised the same day; WQ9 decided 2026-11-14, the rest 2026-11-15).** G-W12
(§6.8a) settles the points left open under WQ3. Its product and security choices are WQ5 to WQ11; §6.8a is written at the option
chosen for each. As with WQ1 to WQ4, each question keeps its options as written, with the answer marked.

- **WQ5. When you approve a dispatch or lease, how is that approval kept to a single use across your Macs (G-W12)?**
  *DECIDED 2026-11-15 (D16): (a), 'Named Mac, once'. Not chosen: (b), (c), (d). Written into §6.8a ('Single use', the
  `destinationDeviceID` field).*
  (a) The gateway picks which Mac will run the work before it asks you, and the card names that Mac ("Runs on <Mac>"); only that
  Mac accepts the approval, once, within 15 minutes. "Once" also covers a card you approve more than once (on two Macs, or on two
  phones): it still starts one session. If that Mac goes away first, the agent has to ask again. **Recommended:** exactly one use,
  no shared store, no extra wait; you see where the work will run before you approve.
  (b) The same, plus the named Mac hands out a one-time code before the card is shown, so the check no longer depends on the
  Macs' clocks agreeing; a restart of that Mac voids pending approvals. About half a day more.
  (c) The Mac that showed the card keeps the approval and the running Mac asks it; any Mac can run the work, but nothing starts
  while the approving Mac is asleep or closed. About 1 to 1.5 days more.
  (d) Any Mac accepts the approval once, within 15 minutes; a compromised gateway can then run one approved task once on every
  Mac. About a quarter day less.
- **WQ6. What exactly does your approval fix (G-W12)?**
  *DECIDED 2026-11-15 (D17): (a), 'Task, branch, model, effort'. Not chosen: (b). Written into §6.8a ('What is signed', 'The
  card').*
  (a) The task text, the project, review or change mode, the starting branch, and the model and effort; the card shows all of
  them, and the Mac refuses a start that differs in any. Where the gateway names no model, effort or branch, the card says
  "<Mac>'s default", because the Mac showing the card cannot tell what the other Mac's default is. **Recommended:** the model
  spends your subscriptions and the branch decides what code the agent sees, so both belong on the card.
  (b) Only the task text, the project and the mode; the running Mac uses its own default model and branch, which you do not see.
- **WQ7. A start under a standing mandate carries no card approval (D13). What should a Mac check for a gateway that must carry
  proofs (G-W12)?**
  *DECIDED 2026-11-15 (D18): (a), 'Step, project, mode, budget'. Not chosen: (b), (c), (d). This partly reverses D13's "no
  Mac-side matcher". Written into §6.8a ('Starts under a mandate'); built in G6.*
  (a) That a mandate you approved, still in force, has a dispatch (or lease) step whose project and mode allow this start (review
  mode unless the step says change), and that this Mac has not passed the mandate's daily budget; the task text is not checked.
  **Recommended:** the mandate becomes a real limit on the Mac. This partly reverses D13's "no Mac-side matcher" (the Mac matches
  the step, project and mode, though not the text), and the budget is per Mac, so the most a mandate can run in a day is the
  budget times the number of your Macs. About half a day, in G6.
  (b) Only that the mandate is signed by one of your Macs, in force and for this gateway: no step, project, mode or budget check
  on the Mac, so a compromised gateway can run any dispatch or lease within its grant while a mandate is in force. About a
  quarter day less.
  (c) Nothing: such a gateway cannot use mandates for dispatch or leases, and a gateway that should run mandates must be marked
  "does not need my approval" (WQ9), which removes the Mac's check for its cards too.
  (d) As (a), and the task text must also fit the step's text constraint (a partial Mac-side matcher). About 1 day more.
- **WQ8. After you approve a gateway's task, what may the gateway do in that session (G-W12)?** Your approval fixes how the session
  starts, not what the agent does afterwards; the session stays tainted and restricted (D3) either way.
  *DECIDED 2026-11-15 (D19): (b), 'Only you answer risky prompts'. Not chosen: (a), (c). Written into §6.8a ('What the code
  allows after the start').*
  (a) Type anything into it and answer the session's own permission prompts (within the connector's risk classes). The session
  can be steered anywhere the restricted profile allows, with no one asking you.
  (b) Type anything, but only you answer the session's permission prompts beyond the sandboxed reads and in-worktree edits
  already allowed (U3's default), and never a plan review or a question. **Recommended:** the agent keeps working without a card
  per message, and anything riskier comes back to you.
  (c) Every message it types needs your approval on a card. A card per follow-up message; about 1 day more.
- **WQ9. How is the "ask me first" rule recorded, so that editing the guest on an older Mac cannot switch it off (G-W12)?**
  *DECIDED 2026-11-14: (a) (D15). G-W12 itself is still proposed.* Today's
  grant editor shows a right it does not know as an ordinary tick box, and unticking it there removes it on every Mac.
  (a) Every guest needs your approval on a Mac for dispatch and lending unless you tick "does not need my approval"
  (`confirm.exempt`). An older Mac can only remove that exemption, which makes the guest stricter. **Recommended:** the safe
  default holds on every build, and a guest product that is not a gateway can still be exempted. Changes the wording of D13.
  (b) Keep "needs my approval" (`confirm.required`) as a tick box and update older Macs first so they cannot untick what they do
  not understand: T4 locks unknown rights in the editor, and T5 refuses or asks you about a change that removes it. About 1 day
  more, and a Mac not yet updated can still remove it until T5 refuses the change.
  (c) Keep it as written (`confirm.required`, editable on any Mac) and accept that unticking it on an older Mac removes the
  protection everywhere.
- **WQ10. Must you prove it is you before approving a gateway's dispatch or lease (G-W12)?** Today neither device asks: the Mac
  takes a click on its approval card, and the phone takes a tap on Allow in the app (a high-risk approval cannot be allowed from
  the notification, but the Face ID step on the card is planned, not built).
  *DECIDED 2026-11-15 (D20): (a), 'Touch ID and Face ID'. Not chosen: (b), (c). Written into §6.8a ('Authentication'); built in
  G4, with a phone capability on the wire.*
  (a) Touch ID or your password on a Mac, Face ID (or the passcode) on a phone; an older phone's answer does not count until it is
  updated. **Recommended:** a gateway's approval starts work on your subscriptions and hardware, and someone with your unlocked
  phone or Mac should not be enough. About 1 day, in G4.
  (b) Only on phones. About a quarter day less.
  (c) No; a click or tap is enough, as for other approvals today. About 1 day less.
- **WQ11. What happens when the task text is too long to read at a glance (G-W12)?** Today the phone shows up to 4,000
  characters, cuts the rest with "… more characters truncated", and enables Allow without scrolling; a task may be up to 8,192
  bytes.
  *DECIDED 2026-11-15 (D21): (a), 'Scroll to the end'. Not chosen: (b), (c). Written into §6.8a ('The card'); built in G4, with
  the same phone capability as WQ10.*
  (a) Approve stays disabled until you have scrolled to the end, on the Mac and on the phone; an older phone gets the card only
  when the whole text fits on it. **Recommended:** nothing you approve is hidden, and long tasks still work. About 0.75 day, in G4.
  (b) The task text is capped at what a phone shows in full, about 2 KB; longer tasks are refused before you see them. About half
  a day less.
  (c) The card shows the start and says how much is hidden; you approve knowing part of it is unseen. About half a day less.

## 7. Waves (re-estimated after G0, 2026-11-11; the sizes were rough before it)

Sizes show the figure now and, where G0 changed it, the earlier one. The reasons are in the notes below the table; the
estimates are the results document's, scaled from the prototype's sizes and not measured.

| Wave | What | Size (eng-days) | Depends on |
|---|---|---|---|
| G0 | Compatibility and transport spike: each vendor's connector requirements (OAuth vs bearer, CIMD/DCR, TLS versions, custom headers, egress IP ranges, elicitation); an ACME DNS-01 and TLS-ALPN-01 round trip; an R2 forwarder prototype; re-read the current MCP auth revision. **DONE 2026-11-11** (`2efd086510`, `docs/spikes/GATEWAY_G0_RESULTS.md`), except the round trip against a public CA's staging endpoint, which waits for the owner's domain and DNS token | 3 (done) | none |
| G1 | Gateway skeleton: `gateway` role, in-process TLS, ACME, R1 and R2 (`hydrangead edge` plus Noise tunnel), health, no tools. Split: **G1a** (8.5) the TLS 1.3 listener with the ClientHello pre-parse, the ACME client with both challenges, ARI renewal, DNS-01 drivers for deSEC, Route 53 and Cloudflare, direct reachability R1, health; **G1b** (5.5) `hydrangead edge`, the tunnel per G-W6, its corpus, the lab drills | 14 (was 7) | D1; T2 (landed 2026-11-10, `d44d1ff004`); T3 to pair a guest, since a `headless` device without a verified grant is refused until a Mac confirms it |
| G2 | Auth: AS and RS serving MCP 2025-11-25 and 2026-07-28, PKCE, CIMD allowlist, Mac-approved consent, connector records, bearer fallback, revocation, `gateway.audit` | 9.5 (was 8 on 2026-11-11, 7 before G0; +1.5 from G-W5 and G-W8, 2026-11-12) | G1 |
| G3 | U1 and U4 read-only tools, L5 hygiene, secret scanning | 5 (6.5 if G-W9 is approved as specified) | G2, T3, T4, C3 summaries |
| G4 | L3 confirmation cards (Mac and iOS), L4 tainted-session profile on Macs, budgets, L7 breaker and classifier signal, pending handles and `confirmation_status` | about 10 since T5's breakdown of 2026-11-15 (13 earlier that day, minus about 3 for its Mac half, the taint profile, now counted in tenancy T5b, tenancy plan §7.3.12; 13 was 9.5 plus part of WQ3's 1.5, shared with G5, split not set, 2026-11-12; was 9 before that; +3.5 for G-W12's card, permit and presence work, accepted 2026-11-15, which replaces G4's share of the 1.5) | G2, T5, A3, vault companion E1 (right after V3, D4) and E4 (with C3's A5 DNS wiring) |
| G5 | U2 dispatch and U3 approvals | 5 (was 5 plus the rest of WQ3's 1.5, shared with G4, split not set, 2026-11-12; the 1.5 is replaced by G-W12's sizes, 2026-11-15) | G4 |
| G6 | L8 mandates | 6.5 (was 6; +0.5 for the mandate form of G-W12, WQ7, accepted 2026-11-15) | G5 |
| G7 | U5 machine lending | 10.5 (was 9.5, and 8 before 2026-11-12; +1.5 for the project checkout, WQ2, 2026-11-12; +1 for G-W12's lease proof step, accepted 2026-11-15) | G4, C5 remaining, E4 |
| G8 | U6 vault through connectors | 5 | G7, V3, V5, V5b, computer-use relay |
| G9 | Red team and acceptance: an adaptive injection suite in the AgentDojo style, run with a real connected agent, plus the drills GD1 to GD8 in §8 | 6 | each milestone |

**Why the sizes changed (G0, 2026-11-11; results document, 'Proposed revision of G1's size' and 'What this changes in G1 to G8').**
- **G1, 7 to 14.** The prototype showed each half is a complete protocol, not a skeleton. G1a: listener with the ClientHello
  pre-parse, hot swap and hello and idle timeouts 2; ACME client in Swift (JWS, nonce handling, directory, account, order, both
  challenges, polling, error classes, persistence in `SecretStore`, renewal scheduler, failure notice with sane backoff) 3.5;
  ARI renewal timing 1; DNS-01 drivers for deSEC, Route 53 and Cloudflare with CNAME delegation 1.5; health endpoint and mesh
  notices 0.5; 2 + 3.5 + 1 + 1.5 + 0.5 = 8.5. G1b: `hydrangead edge` (ClientHello reader and limits, allowlist, rate limiting,
  stats) 1.5; the tunnel per G-W6 (specification, corpus, frame layer, flow control and session budget, keepalive, reconnect,
  replacement rule tied to the standby election) 3.5; lab and drills (Pebble and container drills in CI, renewal and failure
  soak, capture check) 0.5; 1.5 + 3.5 + 0.5 = 5.5. 8.5 + 5.5 = 14. The decision D9 to build both challenges keeps the 1.5 days
  of pre-parse in G1a (DNS-01 only would have taken G1 to about 12.5). G1b can start once G-W6's frame table is agreed; its
  ClientHello reader is written once and reused by G1a's pre-parse.
- **G2, 7 to 8.** One more day for serving both MCP revisions on one endpoint (the transport work of G-W10), plus the OAuth
  requirements in §2.4.
- **G4, 9 to 9.5.** Half a day for pending handles, `confirmation_status` and the connector binding of every handle.
- **Unchanged:** G0 3, G3 5, G5 5, G6 6, G7 8, G8 5, G9 6.

**What moved on 2026-11-12 (owner decisions D10 to D14; engineering estimates from §6.2 to §6.5, not measured).** The specification
of §6.9 added days beyond the sizes above; the owner has now decided some of them. Only decided work is added to the sizes.
- **G2, 8 to 9.5 (+1.5).** G-W5 (0.5: the Mac-side continuity checks, the cross-check and the notices) and G-W8 (1: the view, the
  signed answer and its corpus), both in the approved stage one. G-W4 and G-W10 add nothing (their work was in G2's size, G-W10's
  extra day included), and G-W11 adds nothing to G7.
- **G7, 8 to 9.5 (+1.5).** The published-branch copy of a lent workspace, decided by WQ2 (D12). G-W3 itself is not yet approved, so
  this 1.5 is decided as a product choice but the wire item that carries it still waits for G7's approval (§6.9).
- **G4 and G5, together +1.5.** WQ3's proof check (D13), which the specification puts "in G4 and G5" without a split. G4 is
  before the conversion and G5 is in its owner-step tail (platform plan, Placement), so the split matters for dates; it is not
  set here, and the platform plan's note of 2026-11-12 shows the dates are the same at both ends. It names no days for the lease
  side (G7).
- **Not added (conditional):** G-W9's 1.5 (G3 5 to 6.5) waits for G-W9's approval at G3's wave; with it the track would be 75.5
  (83.5 with E1 and E4). WQ1 (no class by default) and WQ4 (90-day connectors) change no size.
- **Unchanged:** G0 3, G1 14, G3 5, G6 6, G8 5, G9 6.

**What moved on 2026-11-15 (owner decisions D16 to D22; the sizes of §6.8a (g), accepted).** G-W12 adds about 7 eng-days, 3.5 of
them in T5 (Track T) and the rest here: G4 +3.5, G6 +0.5, G7 +1, less D13's 1.5 in G4 and G5 (split never set), which the new sizes
replace, so G4 is 13, G5 stays 5, G6 is 6.5 and G7 is 10.5, and the track is 77.5 (74 + 5 - 1.5). Nothing else is re-estimated, and
each later wave is sized when its breakdown is written. G-W9's 1.5 stays conditional: with it, 79 (87 with E1 and E4).

Milestones:
- **M-G1 read-only connector**: G0 to G3 plus part of G9, about 31.5 days (3 + 14 + 9.5 + 5; it was about 30 on 2026-11-11, from
  3 + 14 + 8 + 5, and about 22 before G0; 33 if G-W9 is approved).
- **M-G2 dispatch**: plus G4, G5 and G6, about 21.5 days since the second set of 2026-11-15 (about 10 + 5 + 6.5; it was about 24.5 earlier that day with G4 at 13; about 22 on 2026-11-12, from 9.5 + 5 + 6 + WQ3's 1.5, and about 20.5 before).
- **M-G3 lending**: plus G7.
- **M-G4 vault**: plus G8.

Total about 77.5 days since 2026-11-15 (3 + 14 + 9.5 + 5 + 13 + 5 + 6.5 + 10.5 + 5 + 6; it was 74 on 2026-11-12, from 3 + 14 + 9.5 + 5 + 9.5 + 5 + 6 + 9.5 + 5 + 6 + 1.5 for WQ3,
69.5 on 2026-11-11, from 3 + 14 + 8 + 5 +
9.5 + 5 + 6 + 8 + 5 + 6, and 61 before G0, from 3 + 7 + 7 + 5 + 9 + 5 + 6 + 8 + 5 + 6), +8 for
vault E1 and E4, which leave the optional list (85.5 in all; it was 82, then 77.5, and 69 on owner decisions D1 and D2, 2026-11-11), interleaved with
the T, V and C items it depends on rather than run after them, as Tracks T and V are (owner, 2026-11-09). The per-wave
placement is in `HYDRANGEA_PLATFORM_PLAN.md`, Track G, Placement (2026-11-11, revised after G0).

**Updated 2026-11-15, second set (tenancy T5's work breakdown, vault E1's breakdown).** Total about 74.5 days (3 + 14 + 9.5 + 5 + 10 +
5 + 6.5 + 10.5 + 5 + 6; it was 77.5 earlier that day): G4's Mac half (about 3 eng-days: taint from `startedByDeviceID`, the restricted
profile, `startedByClient` and `tainted` on the summary, the start-path audit) is built in tenancy T5b and counted there (tenancy plan
§7.3.12), so G4 is about 10; the gateway half of G4 (cards, budgets, the breaker, the classifier signal) is unchanged. Vault E1 is 5.5
against 2 (vault plan §4.1.12), so E1 and E4 count 11.5 in place of 8, and the track with them is 86 (it was 85.5). T5b waits for E1,
the vault plan's proxy-secret wave and E4, which are built before it (owner, 2026-11-15, tenancy decision ai), so what T5 delivers for
G4 (the Mac-side gate and taint profile) opens when those land; T5b mints no permit (G4 does). With G-W9 the track would be 76.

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
  and to mark a session untainted. The Mac refuses both. With the proof rule in force (D13, G-W12), a dispatch or lease that
  carries no permit, someone else's permit, an expired permit or a reused one is refused by the Mac.
- **GD6 Output poisoning.** A repo file containing injection text and a planted token appears in `session_diff`. The text comes
  back in an `untrusted` wrapper and the token is redacted, and both are counted in the audit.
- **GD7 Lending abuse.** A leased workspace tries a non-allowlisted outbound connection and exceeds its CPU quota. The connection
  is blocked, the lease is stopped, and both are audited.
- **GD8 Vault through a connector.** A fill needs per-use approval on the phone, and the broker runs on the member Mac hosting
  the lent workspace (D5). A wrong-origin target is refused, and three
  misfills suspend vault access, as in vault drills D2 and D4.

## 9. Risks

- **R1 Vendor requirements unknown or changing.** Connector formats, OAuth support and plan restrictions come from secondary
  sources (§1). G0 pins them; a vendor change could force the bearer fallback. *Updated 2026-11-11 (G0):* the requirements are
  now mostly known, from the vendors' own pages (Anthropic documents almost everything; OpenAI documents authorization and
  egress but no limits; xAI documents the form fields and the egress origin only, so Grok Bot stays the least known). Those pages
  are mostly undated, so a vendor can change them silently; G9 re-checks them. The static bearer header can no longer be the
  fallback for a vendor change, because no named agent is header-only (§2.4). The §1 table's rows for the three agents are
  corrected by rows 1 to 9 of 'Conclusions for the plan' in the results document. What G0 marks UNKNOWN, with the live question
  that settles it (the fifteen questions L1 to L15 in the results document, 'Open questions for a live test'):
  - client TLS versions and cipher suites of every vendor (L1), and which MCP revision each client speaks (L2);
  - Grok Bot: whether it does CIMD, DCR or nothing with no Client ID, and its redirect URI, PKCE, `resource` and scopes (L3); its
    transport, tool-call timeout, result size, tool-count limits and egress stability (L4); whether custom headers are sent and
    hidden after save (L5);
  - ChatGPT and Dots: whether a dot can use a custom MCP plugin at all, on which plan and with which write tools (L6); tool-call
    timeout, result size and the mTLS client certificate (L7); whether ChatGPT picks the CIMD `client_id` and the
    `connector_platform_oauth_redirect` URI when `iss` is advertised (L8);
  - Claude and Duet: the hosted-surface CIMD URL, whether Duet's scheduled checks call custom connectors, and whether Duet
    surfaces `readOnlyHint` differently (L9); retention of tool inputs and outputs (L14);
  - all vendors: whether a client retries a refresh with an already-rotated token (L10), whether "disconnect" calls any endpoint
    (L11), how long the vendor waits on the authorize page while a Mac card is pending (L12), whether an IP-literal URL or a
    non-443 port is accepted (L13, only if either comes back into scope);
  - the CA's TLS-ALPN-01 validator on a TLS 1.3 only responder (L15, settled by the staging round trip, not by a vendor account).

  The questions go to G9 and to the owner step "one vendor account per agent" (L15 to the staging round trip). R7 (subscription
  terms) is also still UNKNOWN: no vendor connector terms were found.
- **R2 Residual injection.** Nothing here makes the external agent trustworthy. The design bounds damage; it does not prevent
  manipulation. Each new tool must be reviewed against the Rule of Two.
- **R3 Approval fatigue.** Too many cards and users rubber-stamp. L8 mandates and `review`-mode dispatch exist to keep cards
  rare and meaningful.
- **R4 Data the vendor sees.** Anything granted for viewing is disclosed to the vendor and potentially to an injector. Project
  scoping and minimization are the only levers.
- **R5 Home network exposure.** R1 opens an inbound port; R2 costs a VPS. Both put a parser on the internet, so the TLS, HTTP and
  MCP stack must be fuzzed (G9). *Updated 2026-11-11 (G0):* the exposure smoke check ran against the prototype's TLS stack (Go
  `crypto/tls` and the Go forwarder), not the SDK's, so it must be repeated on the real listener before G1 is accepted. The
  prototype listener was TLS 1.3 only with three AEAD suites, and nothing crashed or leaked across 8,193 fuzzer connections
  directly and 9,078 through the forwarder (180 seconds each); 11 of the 12 `tlsfuzzer` scripts failed at their own sanity probe
  and give no result. The Go listener also answered plain HTTP with a plaintext `400` and an unknown name with `internal_error`,
  which the production listener must not copy (§2.2). G9 still owns the real fuzzing.
- **R6 Certificate lifetimes are shrinking.** ACME renewal must be robust and observable, or the gateway goes dark. *Updated
  2026-11-11 (G0):* the dates are now known: Let's Encrypt's default profile moves to 64-day certificates on 2027-02-10 and
  45-day certificates on 2028-02-16, and the industry maximum is 100 days from 2027-03-15 and 47 days from 2029-03-15. In the
  prototype a failed renewal left an expired certificate being served and every new connection failing for 57 seconds, and
  nothing warned anyone but the log. The mitigations are in §2.3: ARI-first renewal, a notice at the first failed renewal,
  retries spaced in minutes, and state persisted across restarts. Let's Encrypt sends no expiry emails.
- **R7 Subscription terms.** Automated dispatch onto the user's Claude, Codex or Grok logins, triggered by another vendor's agent,
  may sit awkwardly with those providers' terms. Check before shipping; this is not legal advice.
- **R8 Taint gaps.** Any path that starts work without the guest as starter (an Orchestra supervisor acting on a tainted
  session's output, for example) must propagate taint. G4 audits every start path.

## 10. Open decisions for the owner (each with a default)

All twelve were **DECIDED 2026-11-11 (default adopted)** by owner decision D8; each text below is kept as written. Cloudflare
Tunnel (R3) stays an owner opt-in only, because it terminates TLS at Cloudflare's edge and is not end to end.

1. **Reachability (DECIDED 2026-11-11, default adopted).** Default: R1 and R2 only; R3 (Cloudflare Tunnel) not offered, because it is not end to end. Alternative: R3
   as a labelled opt-in. *Added 2026-11-11 (owner decision D9, after the G0 spike):* the first version supports both
   certificate challenges, DNS-01 and TLS-ALPN-01, on R1 and R2; the ClientHello pre-parser that TLS-ALPN-01 needs is part of G1
   (§2.3).
2. **Gateway placement (DECIDED 2026-11-11, default adopted).** Default: its own `hydrangead` device paired as a guest, preferably on a non-Mac box or container on the
   LAN. Alternative: allow a client of the Mac's shared daemon (mode A).
3. **Mesh relay for the gateway (DECIDED 2026-11-11, default adopted).** Default: off (LAN and direct paths only), since `nucleic-edge` is BR infrastructure even
   though it carries only Noise ciphertext. Alternative: allowed. The content-free approval push keeps using it, as today.
4. **Bearer fallback (DECIDED 2026-11-11, default adopted).** Default: allowed per connector, 30-day expiry, labelled weaker. Alternative: OAuth only, which may
   exclude Grok Bot. *G0 (2026-11-11): the default stands; it now matters only for Grok Bot, whose form also accepts OAuth (§2.4).*
5. **Dispatch confirmation (DECIDED 2026-11-11, default adopted).** Default: every dispatch confirmed on a trusted surface; L8 mandates are the only standing consent.
   Alternative: confirm only `change` mode.
6. **Transcript and diff access (DECIDED 2026-11-11, default adopted).** Default: `view.transcripts` and `view.diffs` are separate rights, off by default.
7. **Agent-answered approvals (DECIDED 2026-11-11, default adopted).** Default: only sandboxed reads and in-worktree edits on the connector's own sessions.
   Alternative: notify only, never answer.
8. **Vault through connectors (DECIDED 2026-11-11, default adopted).** Default: per-use approval only, Tier B minimum, no standing grants in v1.
9. **Lending egress (DECIDED 2026-11-11, default adopted).** Default: deny with an allowlist. Alternative: default allow with tracing (E4's default for ordinary
   sessions).
10. **TLS versions (DECIDED 2026-11-11, default adopted).** Default: TLS 1.3 only. Alternative: TLS 1.2 with AEAD if G0 finds a vendor that needs it. *G0 (2026-11-11): found none, and no vendor documents its client TLS versions (live question L1), so the default stands unproven.*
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
