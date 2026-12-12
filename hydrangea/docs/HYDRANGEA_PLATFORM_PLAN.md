# Hydrangea platform plan

Status: APPROVED by the owner 2026-10-08. This is the living tracker for growing the Hydrangea SDK
into the full platform. Update each item's status in place as work lands; do not append a journal.

## Goal

Grow Hydrangea from today's sync-and-durability SDK into the full platform the explainer video
(`video/hydrangea-explainer/`) describes:

- agents that move mid-turn and survive a host dying, with millisecond handoff;
- a headless daemon that runs agents with no Nucleic process;
- containers and VMs as SDK subsystems, placed across hosts;
- every action traced from shell to kernel on every host type.

Autoscaling and regional-outage handling come last, except two cheap pieces pulled forward because
they ride on changes already being made (Track E).

## Decisions (owner, 2026-10-08)

| Topic | Decision | Supersedes |
|---|---|---|
| SDK scope | Container/VM engines, workspace leases and shell-to-kernel tracing move **into the SDK** | [SDK_DESIGN §1](HYDRANGEA_SDK_DESIGN.md#1-vision--goals) non-goal "agent backends, container and sandbox management … stay in Nucleic" |
| Agents on servers | An **agent-runtime port in the SDK**; backends ship as plugins, so `hydrangead` runs agents alone | 2026-08-14 "hydrangead + companion Nucleic executor over reverse RPC" ([SDK_DESIGN §5.10](HYDRANGEA_SDK_DESIGN.md#510-hydrangead-daemon)) |
| Turn state | **Adapters + spike**: CLI backends give step boundaries through hooks/item events, and native resume continues mid-turn. A native loop is only a fallback for a backend whose mid-turn resume fails (F4) | — |
| Live moves | **Step-boundary handoff first**, then a bespoke process/VM checkpoint built on hydrangeaOS (C6) | AGENT_EVACUATION E3's "interrupt + continuation prompt" |
| Takeover | Warm standby. About **2–5 s detection with millisecond promotion** in general; **sub-second end to end on low-latency links** (same LAN / wired) | AGENT_RESUSCITATION's 45 s `T_dead` as the only mode |
| Standby coverage | **Every live session, whenever** an always-on or AC peer can hold the project; per-project opt-out | — |
| Redo after takeover | Re-run the interrupted step automatically, **unless the trace shows it reached the network or wrote outside the worktree**; then ask | — |
| Phones | **Capped, opt-in shard cache** (~2 GiB, recent sessions), **not counted** toward R=2, last-resort restore source | HYDRANGEA_SHARDING / `HydrangeaPlacement` "never phones" |
| Kernel gaps | **Close them**: KVM microVMs on Linux (with fallbacks), a Hyper-V utility VM on Windows, Endpoint Security in macOS VM guests | — |
| Repo | **Phase 8 cutover first**, then `os/`, `shell/` and `third_party/containerization` move **under `hydrangea/`** | — |
| Cutover pacing | **Prepare the cutover and hold the flip until fleet evidence** (2026-10-08); F3 runs after the F2 flip merges | — |
| Priority | **Continuity first**, then tracing, then the daemon, then leases; scale and outage last | — |
| Bundle IDs (owner, 2026-10-21) | Hydrangea platform bundle identifiers use the **`xyz.blakeslee.hydrangea.*`** prefix, not `org.hydrangea.*`. Wire namespaces such as `org.hydrangea.workspace.lease` are not bundle IDs and stay. The macOS VM guest agent becomes `xyz.blakeslee.hydrangea.vmagent`, and its Endpoint Security extension `xyz.blakeslee.hydrangea.vmagent.<segment>` (suggested `.es`). The rename lands with C1's D4+M3 move, because every base image is rebuilt and TCC grants are re-keyed then; the UAMDM base build follows the rename ([C1 plan §2.3.3](HYDRANGEA_WORKSPACES_C1_PLAN.md)) | — |
| Session worktrees on every Mac (owner, 2026-11-01) | Every Mac holding a project keeps a **live copy of every live session worktree at its real path**; B6's standby stays the one promotable copy. See [Track B, B9](#track-b-continuity-first-priority-built-on-a) | The "checked out on demand" clause of the 2026-10-03 LiveProjectConvergence decision |
| Same on every device (owner, 2026-11-01) | The same-across-all set is `~/.gitconfig`, per-project `.git/config`, Nucleic per-project settings, the Managed Git bundle, the `~/.claude` seed files, MCP and agent configs, and app preferences. See [Track S](#track-s-shared-state-same-on-every-device-owner-decision-2026-11-01) | — |
| Node tenancy is staged (owner, 2026-11-08) | Both stages. **Stage 1:** external programs attach to a local `hydrangead` over its control socket, or run their own node or embed one as separate devices. **Stage 2:** the Nucleic app becomes a client of the machine's single `hydrangead`. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | The "later option" clause of D2 and the timing of open question 3 |
| Third-party headless agent products (owner, 2026-11-08) | A third-party headless agent product may hold all four rights as pairing-time grants: view sessions and data, dispatch work to Macs, act as a runner, and receive user credentials. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | — |
| Credential vault and fill broker (owner, 2026-11-08) | Hydrangea owns the credential vault and the fill-broker contract, and no Nucleic install is required. Nucleic ships one executor (the VM guest accessibility agent) and the Mac UI; agent products ship their own executor and UI against the same contract. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | — |
| Fill consent (owner, 2026-11-08) | Fill consent is a per-entry standing grant bound to a site or app, with an executor-verified secure field. Per-use approval remains a stricter per-entry option. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | — |
| `hydrangead` default kind (owner, 2026-11-08) | `hydrangead`'s default `PeerKind` becomes `headless`. Existing runner boxes keep `cloud` only by setting `node.kind = cloud` explicitly, a one-line config change on each of the owner's runner boxes, which exact-`.cloud` project-key delivery depends on. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08). *Superseded 2026-11-10 by the second-round row 'Track T wave T2: sticky kind for existing `hydrangead` installs': an existing install keeps `cloud` without that config change.* | `hydrangead`'s `cloud` default |
| No host keystrokes for secrets (owner, 2026-11-08) | Secrets are never typed through host-side synthetic keystrokes. A fill is set only through the guest accessibility agent after it attests the field, with the host blocking other input meanwhile; if an app exposes no accessible secure field, the fallback is operator handoff. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | "host keystrokes" in the vault plan's decision 1 |
| Tier B base image (owner, 2026-11-08) | Tier B is a separate hardened macOS base image: a non-admin `agent` user and a lockdown profile (no exec tool for the session, DevTools and scripting disabled). Sessions that hold standing-grant fills boot from it; today's base is unchanged. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | — |
| Track T SDK changes approved (owner, 2026-11-10) | The Track T wire and SDK changes are approved: items 1 to 10 and 12 of the design doc §6 (`PeerKind` `headless`; optional `trust` and `grant` on `PairedDevice` and roster entries; the signed `GuestGrant` record and `guest-grant/v1` corpus; `Hello.requestedGrants` and `Welcome.grant`; `canHoldGuests`; `WireSessionSummary.startedByDeviceID`; `RunnerPresence.isolation`; the dispatch delegate split; the new `hydrangead-control/v1` verbs, `hello.clientVersion`, `welcome.client` and error codes; the JSON-lines socket with its CDDL schema; the app UI item). Item 11, `hydrangead-control/v2` for Stage 2, is **not yet approved** and returns when Stage 2 is designed in detail; the `HydrangeaLockClient` seam waits with it. T1 starts in the next wave. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | — |
| Track V SDK changes and companion item (owner, 2026-11-10) | All ten §8 SDK changes of the vault plan are approved. Items 7 (executor contract) and 9 (guest agent protocol versions) are built only after the V0 spike has measured the executor paths, and return to the owner if V0 changes their shape. Companion E1 to E4 (no plaintext credentials in the container): **GO** after V3, all four, E1 first, each riding with the related work the plan names. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08). *Superseded 2026-11-10 by the second-round row 'Vault SDK items 7 and 9 approved as revised, Q16 to Q25 decided, core 52 eng-days': items 7 and 9 no longer return to the owner.* | The "recommended, pending owner" status of the companion item |
| In-guest typing allowed (owner, 2026-11-10) | Clarifies the "No host keystrokes for secrets" row: only host-side synthetic keystrokes are banned. When a field cannot be set through accessibility, the guest agent may type into the attested process with `CGEventPostToPid`, after focusing the field, under the workspace input lock, re-checking focus afterwards. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | Nothing; a clarification of decision f |
| V0 spike runs once from an Orchestra session (owner, 2026-11-10) | The owner lifted the no-VM rule one time: the supervisor runs the V0 measurement spike from the Orchestra session with the VM tools, accepting the crash risk, after the 1040 wave (once 1040 is deployed and its soak fixes are committed, so nothing is in flight) | The no-VM rule for Orchestra sessions, for this one run |
| Refresh-token rotation (owner, 2026-11-10) | The owner's own member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed, so unattended meshes keep working. Guests stay access-only, with the granting Mac re-sealing before expiry (Track T design §11 decision 4). Open question 8 | The "refreshing stays with the Mac" alternative, for member hosts |
| Session mirrors default (owner, 2026-11-10) | `nucleic.convergence.sessionMirrors` defaults ON only after the two-Mac mirror drill passes. The owner runs the drill on 1040, and the default flips in the following build if it passes. The other ten open B9 defaults are accepted as written | B9 open decision 3, "ON from the W1+W2 canary" |
| Open-decision defaults accepted (owner, 2026-11-10) | All defaults accepted as written: Track T (15 of 15), Track V (14 open ones; Q14 was decided by decision g), B9 (1, 2, 4, 5, 6, 7, 8, 9, 11, 12; Q3 changed by the row above, Q10 resolved 2026-11-01) and Track S (13 of 13) | — |
| Containment switches staged (owner, 2026-11-10) | Archive mutations turn on after a clean 1040 soak; root-lane destructive apply turns on after the two-Mac drill passes | The 2026-10-28 decision to keep both off for one more canary |
| Automatic failover stays opt-in (owner, 2026-11-10) | Failover stays opt-in per project; revisit after the two-Mac mirror drill and a failover drill have both passed (open question 1) | — |
| Stray knowledge stores: move aside first (owner, 2026-11-10) | A command moves only the directories the list-only tool reports into a dated holding folder, and the owner deletes that folder once nothing is missed (open question 7). The command is planned for the wave after 1040 | "Decide on deletion" with nothing moved |
| 1035 supervisor decisions confirmed (owner, 2026-11-10) | Transfer adoption requires an empty `git status` after the mixed reset; tombstone adoption is narrowed to moved-away or superseded rows through `localRowIsTombstoned`; the role switch keeps stop-then-reattach with the drop-and-reopen fallback (the 2026-11-08 Canary 1035 entry) | "To be confirmed by the owner" in that entry |
| S3 gate restore (owner, 2026-11-10) | The S3 `canShareState` gate is restored in the wave after 1040 (marked due since 1034) | The "build after next" restore timing |
| Licensing (owner, 2026-11-10) | Proprietary, closed-source. In the owner's words: "Only make available code that must be due to upstream license, logically break those out into separate codebases/repos so we do not expose proprietary code." An audit of upstream licence obligations across the app and the hydrangea packages, then the break-out of any such code into separate repositories, is planned as F6 (open question 4) | The open licensing question that gated child-repo visibility |
| Atlas diagnostics sign in as `services` (owner, 2026-11-10) | Captures and hang-report pulls sign in to atlas as user `services`, because the app there runs as `services`, instead of `blakeslee` | Host-login captures, which could not read atlas's hang reports |
| Track T wave T2: sticky kind for existing `hydrangead` installs (owner, 2026-11-10, second round) | An install that already has an identity and no `node.kind` in its config keeps `cloud` and logs a warning to set it explicitly; fresh installs default to `headless`. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | Relaxes the "`hydrangead` default kind" row above (2026-11-08): `cloud` no longer comes only from setting `node.kind` explicitly |
| Track T wave T2: two SDK additions (owner, 2026-11-10, second round) | Both approved: (1) `canHoldGuests` also on the dialing side's `Hello` (`WireClientCapabilities.canHoldGuests`), because a host otherwise never learns that a peer which dialed it can hold guest entries; (2) additive, defaulted Swift API for pairing as a guest and editing grants: `joinMesh(with:requestedGrants:requireGuestHolder:)`, `updateGuestGrant(deviceID:terms:)`, `receivedGrants()`, extra pairing request and response fields, `SyncHostBridge.decideInboundPairing` with a default implementation. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | Adds to the "Track T SDK changes approved" row above, whose text did not cover them |
| Gap defaults accepted for T2 and V1 (owner, 2026-11-10, second round) | **T2:** a `headless` device with no verified grant is pinned as a guest at view scope and its connection is refused until a Mac confirms it; `hydrangead pair` refuses a host without `canHoldGuests` only when grants are requested; a received grant is kept in `received-grants.json` under the node's persistence root, never on the wire; `hydrangead` never issues grants (as an accepting host it approves an inbound `headless` device as a member or declines). **V1:** an entry's secret is one JSON key (`password`, `token` or `value`); UUIDs are lowercase; unknown top-level fields are preserved; hosts are stored as ASCII (punycode) labels; a binding `path` matches as a segment prefix; a hard expiry (`limits.notAfter`) refuses with `grantHardExpired` and offers no per-use approval; V1 includes a minimal `VaultEntryStore` with no production caller; vault Keychain items are this-device-only; Managed Git shows "unknown" when the Keychain presence check fails (vault plan §10 Q26 to Q34) | — |
| Vault SDK items 7 and 9 approved as revised, Q16 to Q25 decided, core 52 eng-days (owner, 2026-11-10, second round) | Vault plan §8 items 7 (executor contract) and 9 (guest agent protocol), returned after the V0 measurements, are approved as revised. Questions Q16 to Q25 are decided at their recommended defaults. The core estimate becomes 52 eng-days (V5 7, V5b 5, V6 4). See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | The "Track V SDK changes and companion item" row above, for items 7 and 9 ("return to the owner if V0 changes their shape"), and the approved 49 eng-day core |
| Atlas `services` account made an admin (owner, 2026-11-10) | The `services` account on atlas is an admin. That answers both parts of open question 11: the account can read the unified log, and `/Applications` (`root:admin`, group-writable) is writable for it, so Sparkle should no longer need an authorization prompt there. To be confirmed at the next update: no new hang report on atlas | The open request for admin-group log access and a different Canary install location |
| External agent gateway: owner direction (owner, 2026-11-11) | A user's own `hydrangead` serves a narrow, internet-reachable remote MCP endpoint (the gateway) so that external autonomous agents such as Grok Bot, OpenAI Dots and Claude Duet can reach the user's mesh. Direction: a thin proxy with TLS end to end; no BR-owned or BR-managed infrastructure on the request path; no unencrypted connection at any link; harden against prompt injection; all six use cases (U1 to U6) are wanted. See [Track G](#track-g-external-agent-gateway) and `hydrangea/docs/HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md` | None |
| Tailscale phased out (owner, 2026-11-11) | Tailscale support is being phased out. No new feature is designed on Tailscale Funnel or the Tailnet transport. The existing transport is unchanged until a removal item is planned | Any plan text that offers Tailscale Funnel or the Tailnet transport as an option for new work |
| Track G approved and placed (owner, 2026-11-11, decisions D1 and D2) | **D1:** Track G is approved as a track, and its waves are interleaved with existing items and counted in the totals: 61 eng-days (rough, re-estimated after G0), plus vault companion items E1 (2) and E4 (6), which leave the optional list because gateway waves G4 and G7 need them: 69 in all. **D2:** gateway milestones come early. G0 to G4 with vault E1 and E4 land before the conversion; G5, G6 and the milestone drill parts of G9 run in the conversion's owner-step tail; G7, G8 and the rest of G9 follow the conversion. See [Track G](#track-g-external-agent-gateway) | The 2026-11-11 status of the gateway plan ("proposed, needs owner approval"); the optional status of vault E1 and E4 in the 2026-11-10 companion row |
| Every guest-started session is tainted (owner, 2026-11-11, decision D3) | Every session started by a guest device runs under the restricted tainted profile on the Mac, for any guest product and not only the gateway: sandboxed container required, no host or VM tools, never Auto, egress allowlist, work only on `ext/<connector>/` branches, no publishing. The Mac half ships in the same build as Track T T5's Mac-side guest start gate, so no Mac build ever accepts an unrestricted guest start | The T5 guest start behaviour approved with Track T (tenancy plan §3.7: the gate checked only scope, grant and project); the scope, grant and project checks stay and the taint profile is added to them |
| Vault companion E1 timing (owner, 2026-11-11, decision D4) | E1 (no plaintext agent logins in the container, through the token proxy) is built right after V3, not after V8, and its per-container proxy secret is built in the next wave. That secret is also the per-container admission key left open by the token proxy fix `3af79a31d4` (section 3e residual of '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1') | "E1 after V8" in the Track V Placement and in the vault plan (the 2026-11-10 companion row already said E1 first after V3) |
| Connector vault fills and the lending grant (owner, 2026-11-11, decisions D5 and D6) | **D5:** for a vault fill requested through a connector, the broker runs on the member Mac hosting the lent workspace. The gateway forwards the request over a new guest-to-Mac path and never holds a vault entry, and its grant never includes `credentials.receive` for vault entries. **D6:** lending is expressed as a new, fifth signed `DeviceGrant`, `workspace.lease`. The Mac's lease grantor enforces it, and Macs on older builds fail closed | D6 extends the four grants of 'Third-party headless agent products' (2026-11-08); D5 adds a rule to the vault broker placement in vault plan §3.4 |
| Gateway SDK and wire approvals are staged (owner, 2026-11-11, decision D7) | **Approved now:** G-W6 (the framing for the user-owned `hydrangead edge` forwarder) and G-W7 (the `gateway` role and its configuration), which the skeleton wave G1 needs. **To be approved before T5 starts:** G-W1 (`WireSessionSummary.startedByClient`) and G-W2 (the taint behaviour and `WireSessionSummary.tainted`). **To come back to the owner when written up after the G0 spike:** G-W3 (the `workspace.lease` grant: its shape is decided by D6, its exact semantics return with the write-up), G-W4 (the `gateway-connector/v1` and `gateway-mandate/v1` corpora), G-W5 (the `gateway.audit` channel), and four items the gateway plan had not named: G-W8 (a guest-to-Mac request path for consent and confirmation cards and the Mac's signed answer; D5's forwarding path belongs here), G-W9 (a Mac-served diff and result view for guest-started sessions), G-W10 (streamable-HTTP MCP transport with OAuth on `HydrangeaToolServer`), G-W11 (guest admission to the `org.hydrangea.workspace.lease` grantor) | The gateway plan's single approval request for all of §6 |
| Gateway design defaults accepted (owner, 2026-11-11, decision D8) | All twelve open design defaults of the gateway plan's section 10 are accepted as written. Cloudflare Tunnel stays an owner opt-in only, because it terminates TLS at Cloudflare's edge and is not end to end | None |
| Gateway first version supports both certificate challenges (owner, 2026-11-11, decision D9, given after the G0 spike) | The gateway's first version supports both DNS-01 and TLS-ALPN-01. The G0 spike found that the TLS library the SDK pins gives its per-handshake callback only the server name, so answering `acme-tls/1` in process needs a small ClientHello pre-parser in front of the TLS handler; that work is part of G1. G1's re-estimate (7 to 14 eng-days) includes it. See [Track G](#track-g-external-agent-gateway) | The option in the G0 results of DNS-01 only in G1 with TLS-ALPN-01 later (about 1.5 eng-days less); the gateway plan's reading of TLS-ALPN-01 as a listener feature with per-handshake certificate selection |
| Gateway uses both certificate challenges (owner, 2026-11-11, second decision set) | The gateway's first version supports both DNS-01 and TLS-ALPN-01. This is the same decision as D9 in the row above, which was recorded when the G0 spike result arrived; it is listed here only so the second set is complete. Nothing changes | None |
| Track T wave T3: two SDK additions (owner, 2026-11-11, second decision set; tenancy plan decisions s and t) | Both approved. (1) `canEnforceGuests`, a capability bit on both capability structs (`WireCapabilities` on `Welcome`, `WireClientCapabilities` on `Hello`), encoded only when true. A node withholds every guest roster entry from a peer that does not advertise it, so a Mac on build 1042 (which holds guests but does not enforce them) never learns a guest. It gates guest admission only, which is new in T3. (2) `guestProjectKeys()`, a delegate method on `SyncHostBridge` with a default that returns no keys, mapping the host's local projects to the project keys a `GuestGrant` names, for the pairing sheet's project picker and the per-project filters at the serving Mac. Both follow `OwnerCapabilityGating`. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) and tenancy plan section 7.1 | Adds to 'Track T SDK changes approved' (2026-11-10) and 'Track T wave T2: two SDK additions' (2026-11-10), whose text did not cover them |
| Model proxy: a lease key per session, legacy mode first (owner, 2026-11-11, second decision set) | Each model-proxy lease gets its own key (`hpl1_` plus 32 random bytes), sent by the agent in the header `X-Hydrangea-Proxy-Lease` and stripped before the request goes upstream. The first release changes nothing that works today: `legacyAllowsAbsent` (the default) admits a request with an absent or unknown key as before and logs `[legacy-admit]` at most once a minute; `required` mode refuses both with 403 and is the setting `nucleic.claude.tokenProxy.requireLeaseKey` (default off, read when a listener is created). Built in `0458a5a521`. It is the per-session half of the per-container proxy secret that vault item E1 builds on. See '2026-11-11 Canary 1042 soak, 1043 slices, T3 and V2 work breakdowns, Track G G0', Fix 6 | None; it is the proxy secret that 'Vault companion E1 timing' (D4) placed in the next wave, and answers the per-container admission key left open by the token proxy fix `3af79a31d4` |
| Vault deletions and the recently-deleted copy (owner, 2026-11-11, second decision set; vault plan V2-D6, decision n) | A deletion of a vault entry (a `CredentialTombstone` of kind `vault-entry/<uuid>`) is honoured only from a device that may author entries, which is a member Mac or a member `hydrangead`. Each Mac keeps a local recently-deleted copy of a deleted entry for 30 days. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) and the vault plan section 6.1.3 | None |
| Track T wave T3 guest rules (owner, 2026-11-11, third decision set; tenancy plan decisions u to y) | Five rules, each as recommended, confirming the supervisor decisions T3-7 to T3-11. **u:** a device that declares `iphone` goes through the pairing sheet on the Mac with Member preselected, and the iOS app's wait for the Mac's answer rises from 10 seconds to about two minutes (a new part T-F, no wire change). **v:** a Mac refuses to join a host that declares a kind other than `mac` or `cloud`. **w:** when a device has two trusts, guest wins (a device that any Mac paired as a guest is a guest everywhere). **x:** only a member Mac introduces members; a device first learned from any other sender is held as a grantless guest until a Mac confirms it. **y:** leaving the mesh also tombstones guest pins and closes their connections, which revokes those guests mesh-wide. Two narrower points beside u and x, and T3-12 (the Mac does not drop a joiner's connection as dead while the pairing sheet waits), stay supervisor decisions the owner may overturn. T3 becomes about 11.5 eng-days. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) and tenancy plan sections 7.1.8 and 7.1.9 | Supervisor decisions T3-7 to T3-11 (now owner decisions), and T3-5 in part: `leaveMesh` no longer leaves guest pins alone. Phones no longer keep trust on first use |
| Track V wave V2 rules (owner, 2026-11-11, third decision set; vault plan decisions o to s, V2-D7 to V2-D11, section 10 Q35 to Q39) | **o (V2-D7):** versions authored by a device that is later unpaired stay in force on every device that applied them; new versions, withdrawals and deletions from it are refused, and "Revoke all standing grants" (V7) is the remedy for a lost device. **p (V2-D8):** no new entry or widening applies automatically in V2; each is held on every receiver until confirmed there, and `autoAccept` is honoured for no author, a member Mac included. **q (V2-D9):** adding a device to an entry's `delivery`, or turning a device's `autoAccept` on, is a widening; removing one or turning it off is a narrowing. **r (V2-D10):** a Mac keeps the 30-day recently-deleted copy also when an entry is withdrawn from it and when an applied version drops the old secret. **s (V2-D11):** `HydrangeaVaultHostDelegate` and `HydrangeaNodeConfiguration.Delegates.vault` are approved public SDK surface (vault plan section 8 item 11). Note that the tenancy plan uses the letters o to r for the gateway decisions of the first set; the two lists are separate | The auto-apply path of vault plan section 3.3 for a member Mac author (not built in V2), and the Track V paragraph below that says a signed `autoAccept` applies a widening when a member Mac authored it, which no longer holds in V2 |
| Gateway wire items, stage one approved (owner, 2026-11-12, gateway plan decision D10) | G-W4 (the connector and mandate records), G-W5 (the `gateway.audit` channel), G-W8 (the guest-to-Mac request path), G-W10 (MCP over HTTPS with OAuth) and G-W11 (guest admission to the lease grantor) are approved as specified in the gateway plan's section 6. G-W9 (results and diffs) and G-W3 (`workspace.lease`) stay proposed until their waves (G3 and G7), under the staged approval of 2026-11-11; G-W1 and G-W2 are still to be approved before T5 starts. Wording: gateway plan D10, sections 6.3 to 6.5, 6.7 and 6.8. See [Track G](#track-g-external-agent-gateway) | The "proposed" status of those five items in the gateway plan's section 6 and in the 2026-11-11 staging row (D7), which listed them as returning to the owner |
| Gateway lending: no class by default, project checkout allowed (owner, 2026-11-12, gateway plan decisions D11 and D12; WQ1 and WQ2) | **D11:** no workspace class is preselected for lending; the user ticks each class when granting and each Mac opts in per class. **D12:** a lent workspace may hold a project checkout in the first version: a copy of the published branch with no write-back, and the approval card warns that the whole tree becomes visible to the vendor (about 1.5 eng-days, now counted in G7). Wording: gateway plan section 6.10 and 6.2 | The engineering resolution of 2026-11-11 that the first version lends without a project if the G0 spike finds the checkout too costly; Open question 15 below |
| Macs require proof of a card approval (owner, 2026-11-12, gateway plan decision D13; WQ3) | A dispatch or lease that a gateway makes on a card must carry an answer signed by one of the user's Macs, and the Mac checks it. Guests that must carry proofs are marked by a sixth grant value (the specification names it `confirm.required`; decision D15 of 2026-11-14 replaced it with `confirm.exempt`, see the row on Mac-signed approval unless exempt), shipped in the same build as the guest start gate (T5). Not required for standing mandates. About 1.5 eng-days, in G4 and G5. Wording: gateway plan sections 6.5 and 6.10. The write-up and approval of the field that carries the answer on a guest start is due before T5 starts (the owner was not asked it) | The 2026-11-11 resolution that Macs trust the gateway's grant alone and that confirmation cards are enforced only on the gateway (the engineering resolutions of Track G and the gateway plan) |
| Gateway connector lifetime (owner, 2026-11-12, gateway plan decision D14; WQ4) | A connector lasts 90 days and is renewed by an approval card on a Mac before it expires. Wording: gateway plan sections 6.3 and 6.10 | None (the bearer fallback stays at 30 days) |
| Local renderer pairing flag (owner, 2026-11-12, tenancy plan decision z; Q6) | One more public addition to Hydrangea's SDK: a flag on `SyncHost.beginPairing` that marks a pairing code as the local renderer's, so a first pairing made with that exact code is pinned as a member without asking the user, never with a guest grant. It restores the Windows host daemon (`nucleic-hostd`) pairing its own renderer on a fresh install or reset, which T3 otherwise declines at once. Approved 2026-11-12 and built 2026-11-13 (`e06db41aee`); it is T3's third public change after `canEnforceGuests` and `guestProjectKeys()`. Wording: tenancy plan decision z and section 6 item 14. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | The "leave hostd pairing broken until a later wave" option of tenancy plan section 7.1.8 Q6 |
| Vault rotation by a device that is not a Mac is held (owner, 2026-11-13, vault plan decision t, V2-D12; V2-Q6) | A rotation (a new secret, username or TOTP seed for an existing entry) authored by a daemon or any other member that is not a Mac is held on every receiver until a Mac confirms it; a rotation authored on a Mac applies at once. This closes the way a compromised `hydrangead` could move agents into an account it controls. Built in vault wave V3 (`e93cccff0c`, 2026-11-14), with tests, as the hold with rules A and E; V3 is not wired, and the rotation hold is live on a node whose vault is on. Wording: vault plan decision t, section 6.1 V2-Q6 and the V3 wave row. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | Every member author's rotation applies at once, as V2 builds it |
| Send calls report their result (owner, 2026-11-13, tenancy plan decision aa; section 6 item 15) | A public change to Hydrangea's SDK: `SyncClient.send` and `PeerClient`'s `sendCommand` and `respondRemoteApproval` return a result that tells sent, no session and refused apart (a message whose content nests too deeply for the encoder is refused), with existing callers still compiling; both apps then show the true reason and keep an approval card on screen when a send is refused. Approved 2026-11-13, not yet built; it lands in the next wave with its own tests. Wording: tenancy plan decision aa and section 6 item 15. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | Leaving the send calls silent: the Mac shows its generic unreachable error and the iOS app only logs |
| Track T wave T4 answers (owner, 2026-11-14; tenancy plan decisions ab to ae; section 7.2.4 Q1, Q2, Q3 and Q5; section 6 items 16 and 17) | Four answers, each as recommended. **ab (Q1):** guest access to shared preferences and project settings is deferred to T7; T4 ships four of the six control commands approved as section 6 item 9 (`meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`), parts V-C and V-E are not built, and `guestShareableFields()` is not approved now. **ac (Q2):** a new optional wire field `WireProject.repoKey`, set only in the project list sent to a guest from the keys the Mac already filters that guest with; members and phones receive what they receive today. **ad (Q3):** a `meshDiff` command on `hydrangead`'s local control socket, and the public control message bodies of the mesh view commands as listed in section 7.2.3. **ae (Q5):** `mesh.view` is removed from `defaultApprovedRights`, so a program approved without named rights does not get it; the daemon's operator and legacy clients keep it. Q4 (rights-only separation of local programs) was not put to the owner and stays as decision 2 of T1. Wording: tenancy plan decisions ab to ae. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | Tenancy plan section 7.2.4's options (B) and (C) for Q1, Q2, Q3 and Q5 |
| Track V wave V3 answers (owner, 2026-11-14; vault plan decisions u to w; V3-Q2 to V3-Q4) | Three answers, each as recommended. **u (V3-Q2):** the daemon's operator may confirm a held new entry or widening for the daemon's own copy; a rotation held under decision t waits for a Mac. **v (V3-Q3):** a fill's audit event names the executor in clear and the site as a digest salted with the entry id, both inside the event's existing `fields`. **w (V3-Q4):** `credentials_list` shows an entry's label to the agent, cut to 64 characters and stripped of control and markup characters. V3-Q1 was withdrawn before it was asked (the supervisor's tenancy rule T3-21). Built in V3 (`e93cccff0c`, 2026-11-14); V3 is not wired. Wording: vault plan decisions u to w and section 6.2.10. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | The vault plan's options (b) and (c) for V3-Q2 to V3-Q4 |
| Gateway: Mac-signed approval unless exempt (owner, 2026-11-14, gateway plan decision D15; WQ9) | Every guest needs a Mac-signed approval for dispatch and lending unless its grant holds `confirm.exempt`. This replaces the grant value `confirm.required` of decision D13 (the row above on proof of a card approval); the intent of D13 is unchanged. An older Mac can only remove the exemption, which makes the guest stricter. Wire item G-W12 itself is still proposed, and WQ5 to WQ8, WQ10 and WQ11 are still open. Wording: gateway plan decision D15 and section 6.10. See [Track G](#track-g-external-agent-gateway) | The grant value `confirm.required` named in D13 and in the row above |
| Auto-approve never promotes to a Mac (supervisor, 2026-11-14, tenancy plan rule T3-21; vault plan K0) | Not an owner decision; the owner may overturn it. Under T3-15, auto-approve never answers a promotion to kind `mac`, it declines, and `hydrangead` refuses to start with kind `mac` together with auto-approve. First pairings with a live code stay automatic, so runner provisioning keeps working. Found by the vault V3 planning pass and its critic: on a node with `inboundPairingPolicy` auto-approve, an already-paired device could reconnect declaring `mac` and be promoted with nobody asked. Landed before T4 and V3 in `04ff42231a` (2026-11-14). Wording: tenancy plan rule T3-21 | The vault plan's owner question V3-Q1 (withdrawn) |
| Typing into a chat on another Mac reports a failed send (owner, 2026-11-14, tenancy plan decision af; section 6 item 18) | `PeerClient.sendRemoteInput` and its lease wrapper return the same `SyncClient.SendResult` as the three calls of decision aa, so the Mac app can say why a message typed into a chat on another Mac was not sent and keep the text. No new type and no wire change. Built in `2c59c3525c` (2026-11-14). Wording: tenancy plan decision af | The 2026-11-14 tracker entry's open question whether this fourth call should also report a failed send |
| Vault V3: suspensions are scoped and expire (owner, 2026-11-14; see the vault plan, section 10) | A breaker suspension counts by key: the session key counts `workspaceNotAllowed` and every other misfill; the entry and device keys ignore `workspaceNotAllowed`. An entry or device suspension lifts by itself after 30 minutes, with an audit record `breakerResumed` reason `expired`; a session's suspension does not lift. Built in `e93cccff0c`. Wording: see the vault plan, section 10 | The plan's breaker that stays tripped until resumed |
| Vault V3: the login list shows only usable entries (owner, 2026-11-14; see the vault plan, section 10) | `credentials_list` leaves out an entry this product or this device may not use (the plan listed it with `fillable: false`). Without an origin filter it shows label and kind and no sites; sites appear only for the origin the agent names, and then that origin alone. Built in `e93cccff0c`. Wording: see the vault plan, section 10 | The plan's list with `origins` and `fillable: false` |
| Vault V3: a second attestation after a slow approval (owner, 2026-11-14; see the vault plan, section 10) | When an approval took longer than 10 s, the page is attested again before the secret is released; a changed page or field refuses the fill and does not count as a misfill. Built in `e93cccff0c`. Wording: see the vault plan, section 10 | A fill released against the attestation taken before the approval |
| Vault V3: a daemon's delete-and-recreate is accepted (owner, 2026-11-14; see the vault plan, section 10) | A daemon that deletes an entry and creates a new one shortly after is not blocked. V7 is to show 'new entry from X shortly after X deleted Y' so the owner sees the pattern. Nothing is built for it in V3. Wording: see the vault plan, section 10 | None |
| Gateway: G-W12 questions WQ5 to WQ8, WQ10 and WQ11 answered (owner, 2026-11-15, gateway plan decisions D16 to D21) | Six answers, each as recommended. **D16 (WQ5), 'Named Mac, once':** the gateway picks the Mac before it asks, the card says "Runs on <Mac>", and only that Mac accepts the approval, once, within 15 minutes; if that Mac goes away first, the agent asks again. **D17 (WQ6), 'Task, branch, model, effort':** task text, project, review or change mode, starting branch, model and effort are on the card and checked by the Mac; where the gateway names none, the card shows "<Mac>'s default". **D18 (WQ7), 'Step, project, mode, budget':** a mandate in force must have a dispatch or lease step allowing this project and mode (review unless the step says change), and this Mac must be under the mandate's daily budget; the task text is not checked; the budget is per Mac; about half a day, built in G6. **D19 (WQ8), 'Only you answer risky prompts':** the gateway may type messages, but any prompt beyond sandboxed reads and in-worktree edits, and every plan review or question, comes back to the owner. **D20 (WQ10), 'Touch ID and Face ID':** Touch ID or the password on a Mac, Face ID or the passcode on a phone; an older phone's answer does not count until the app is updated (a new phone capability on the wire); about 1 day, built in G4. **D21 (WQ11), 'Scroll to the end':** Approve stays disabled until the owner has scrolled to the end, on the Mac and the phone; an older phone gets the card only when the whole text fits; about three quarters of a day, built in G4. Wording: gateway plan decisions D16 to D21 and section 6.10 | D18 partly reverses decision D13's "no Mac-side matcher" (the row on proof of a card approval above); the sentence of the row 'Gateway: Mac-signed approval unless exempt' saying that WQ5 to WQ8, WQ10 and WQ11 are still open |
| Gateway: G-W12, G-W1 and G-W2 approved (owner, 2026-11-15, gateway plan decision D22) | G-W12 (the Mac-signed start permit, the `gatewayProof` field on a guest's start, the corpus `gateway-start-permit/v1`), G-W1 (the display-only `startedByClient` label) and G-W2 (the taint behaviour and `WireSessionSummary.tainted`) are approved with the answers above. G-W12's lease half waits for G-W3, which is still proposed. G-W12 is about 7 eng-days in all, 3.5 of them in T5. T5 no longer waits for the owner. Wording: gateway plan decision D22, sections 6 and 6.8a | The 'to be approved before T5 starts' status of G-W1 and G-W2 (the row 'Gateway SDK and wire approvals are staged', D7); the 'still proposed' status of G-W12 |
| Track T: control error codes and `repoKey` for a guest granted all projects (owner, 2026-11-15, tenancy plan decisions ag and ah; rules T3-26 and T3-24; section 7.2.10 items 15 and 12) | **ag (T3-26), 'Add both codes':** two additive public values of `ControlErrorCode` in `hydrangead-control/v1`, `hostNotConnected` and `timedOut`, with fixtures; T5's new commands use them from the start; approved, not built, built in T5 (tenancy plan section 6 item 19). **ah (T3-24), 'Keep as built':** `WireProject.repoKey` is also set for a guest granted all projects. Wording: tenancy plan decisions ag and ah. See [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) | The supervisor rules T3-26 ('no new control error codes without the owner') and T3-24 ('to be put to the owner'), which were open |
| V3's public declarations (owner, 2026-11-15, vault plan decision ab, V3-D23; V3-Q9) | `VaultFillRequest.additionalData(nonce:attestationDigest:entryID:version:fields:submit:)`, `VaultFillPayload: CustomReflectable` and the fake executor's `CustomStringConvertible`, `CustomDebugStringConvertible` and `CustomReflectable` conformances are approved as public; `VaultFakeExecutor.executorClass` became `package` access, in commit `5945a33ca` (2026-11-15, verified on macOS). The associated data that binds `fields` and `submit` (V3-D14) is confirmed. The three dependency changes to existing targets in `Package.swift` were not put to the owner as a question and stay recorded as changes the owner has been told of. Wording: vault plan section 10 item 47 and section 8. See [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) | The 'awaiting the owner' status of those four declarations in the vault plan section 8 |
| Sizes accepted: T4, V3 and G-W12 (owner, 2026-11-15) | 'Accept; size at breakdown'. **T4** at about 9.75 eng-days against 4 (+5.75); **V3** at 16 against 6 (+10), which takes the vault core from 52 to about 63 (the vault plan's section 6.2.8 adds 0.5 each to V5 and V6, 7 to 7.5 and 4 to 4.5); **G-W12** at about 7 more (+7: T5 +3.5, and in Track G G4 +3.5, G6 +0.5, G7 +1, less D13's 1.5 already counted, so Track G +3.5). Each later wave is sized when its breakdown is written. The estimate tables of the Track T, V and G rows and the Order and milestones totals carry the new figures (note of 2026-11-15); the dates are not recomputed. Wording: tenancy plan 7.2.9, vault plan 6.2.8, gateway plan 6.8a (g) | The 'a size the owner has not yet approved' status of the T4 and V3 sizes (Track T and Track V rows, the 2026-11-14 entries) and the 'if approved' status of G-W12's 7 |
| Vault companion item E1: public declarations and questions E1-Q1, E1-Q2, E1-Q4 (owner, 2026-11-15, vault plan decision ac; section 8 item 1, section 10 items 52 to 56) | Four answers, each as recommended. **E1's two public declarations, 'Approve both':** `ClaudeTokenProxy.UpstreamPathPolicy` and `guardedUpstream(_:policy:log:)` in the Claude plugin are approved as public, because the app is a separate package. **E1-Q1, 'With the proxy-secret wave':** the model proxy for `hydrangead` (Part D, about 2.5 eng-days) is built with the wave that decision j of 2026-11-11 places right after E1; until then the daemon's containers keep the plaintext access token; it lands before any guest-started session can run on a daemon. **E1-Q2, 'Remove in E1':** a per-session Claude container no longer receives the user's OpenAI, xAI and other providers' keys; a script in such a session that calls another provider with the user's key stops working until the user supplies a key. **E1-Q4, 'Later, with E3':** E1 leaves the MCP server entries in the seeded `.claude.json`; recorded as an open exposure. Not asked, the default recorded: E1-Q3, Anthropic API keys later, with E2. E1-Q5 (the size) is not a question any more (next row). Wording: vault plan decision ac, sections 4.1.13, 8 and 10 | The 'PROPOSED' status of E1's two public declarations (vault plan section 8) and the 'OPEN' status of E1-Q1 to E1-Q4 |
| Order of the next waves and tenancy T5's questions TQ1, TQ2, TQ4, TQ5 (owner, 2026-11-15, tenancy plan decisions ai, aj and ak; rule T3-35; section 7.3.11) | **ai, 'E1, T5a, V4, then T5b':** T5 is split into T5a (steering from `hydrangead`, hydrangea package only) and T5b (guest starts on the Mac) (TQ1, yes). The proxy-secret wave and the egress policy E4 are built before T5b, so that T5b can open when it lands instead of shipping closed. This settles TQ2 in this sense: guest starts stay refused until E1, the proxy-secret wave, E4 and forced tracing exist, and those are scheduled ahead of T5b; where exactly the proxy-secret wave and E4 fall between V4 and T5b is the supervisor's to place. **aj (TQ4), 'Remove, with migration':** `mesh.dispatch` is no longer among the rights a local program gets when it is approved without named rights; a one-time migration (stored version 3) takes it from programs approved that way earlier, as T4 did for `mesh.view` (rule T3-23), and such programs must be approved again with the right. **ak (TQ5), 'Approve as listed':** the twelve public control bodies of T5a's eight commands are approved. Wording: tenancy plan decisions ai to ak, section 7.3.11 | The 'to be put to the owner' status of TQ1, TQ2, TQ4 and TQ5 and the order of rule T3-35 'if the owner keeps TQ2's default' |
| Sizes accepted at breakdown: E1, V4 and T5 (owner, 2026-11-15, second set) | The standing decision 'Accept; size at breakdown' applies to the three breakdowns written the same day: **E1** at 5.5 eng-days against 2 (+3.5; vault plan section 4.1.12; E1 to E4 17 to 20.5); **V4** at 15 against 3 (+12; vault plan section 6.3.8; the vault core 63 to 75); **T5** at 23.25 against 9.5 (+13.75), as T5a 6.5 and T5b 16.75 (tenancy plan section 7.3.12), with about 1.5 more in T7 for the daemon's source delegate and parking (10 to 11.5), and gateway G4 about 3 less because its Mac half moves into T5b (13 to about 10). V4b (lease renewal, 4 to 5) stays proposed until V4-Q1 is answered and is not in the accepted totals. The estimate tables of the Track T, V and G rows and the Order and milestones totals carry the new figures (note of 2026-11-15, second set); the dates are not recomputed and the completion estimate has not been re-sampled. Wording: vault plan 4.1.12 and 6.3.8, tenancy plan 7.3.12 | The 'size not yet accepted' status of E1's 5.5 (E1-Q5), V4's 15 (V4-Q4) and T5's 23.25 (T5a 6.5, T5b 16.75) |
| Session-directory hardening goes before T5a, V4 and T5b (owner, 2026-11-15, third set; storage hardening plan section 5, items 1, 3 and 4) | Four answers, each as recommended. **'All of H1 now':** all of the session-directory hardening H1 is built before tenancy T5a, vault V4 and tenancy T5b. **'H2: yes, break it down after H1':** H2, which stops the shared control container from mounting the whole sessions root, is broken down after H1 (the breakdown is section 3 of the plan). **'Keep adopting, safely read':** the app keeps adopting a refreshed Codex or Grok login from a session home, read without following links; whether a login written by a container should be trusted at all stays vault E2's question. **'App now, package twin later':** the helper type that holds a session home open and acts only through single-component calls lives in the app first and gets its twin in the `hydrangea` package in H1b. See [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16) and `hydrangea/docs/HYDRANGEA_SESSION_STORAGE_HARDENING_PLAN.md` | The 2026-11-15 order 'E1, T5a, V4, then T5b' (tenancy decision ai), in that the hardening now goes ahead of T5a; nothing else of it changes |
| Order of the hardening slices: stopgaps first (owner, 2026-11-15, fourth set; storage hardening plan section 5, item 2) | 'Stopgaps, then H2, then rest': H1-0 (the stopgaps), then H2, then the rest of H1, then H1b. Recorded as given; the owner's answer of 2026-11-16 in the row 'Host git hardening before H2' changes where H3 falls, and the sixth set of answers of 2026-11-16 settles that order | The third set's open question of how the slices of H1 are ordered; superseded in part by the 2026-11-16 rows below |
| H2's first landing bumps the data-root format; the mount guard protects the Mac's own login folders; a one-time scan renames aside linked chat folders (owner, 2026-11-16, fifth set; storage hardening plan questions H2-Q1, H2-Q5 and H2-Q7, section 5 items 5 to 7) | Three answers, each as recommended. **H2-Q1, 'Bump in landing 1':** the data-root format goes to 2 in H2's first landing, so that a build older than the guard that opens that Mac's data root afterwards opens it read-only; still exposed, and stated: a build already running at that moment until it quits, builds older than the guard, and state planted earlier. **H2-Q5, 'Also the login folders':** the mount guard also refuses a sandboxed project whose folder contains this Mac's own `~/.claude`, `~/.codex`, `~/.grok` or `~/.ssh`. **H2-Q7, 'Scan for linked folders':** a one-time scan at the first H2 launch renames aside any chat folder that is a link or not a folder, without following it, before session rows are read; hooks planted into per-session homes stay, as documented. The size effect (+1.5 in landing 1: the scan 1.0, the bump 0.25, review 0.25) is in the Track H table. Wording: storage plan sections 3.3.7, 3.3.13 and 3.3.14 | The plan's conditional wording on the mount guard; the 'no format bump' and 'no cleanup of planted state' options of H2-Q1 and H2-Q7 |
| Host git hardening before H2: **settled later on 2026-11-16, in the sixth set of answers (next row), with the true sizes in front of the owner** (owner, 2026-11-16, fifth set; host git hardening plan section 8, question 0) | The owner chose, at the recommended option, 'First landing before H2': host git hardening's first landing (H3 landing 1) goes before H2, so the order of work is H1-0, H3 landing 1, H2 (landing 1 and 2), then H3 landing 2 together with the rest of H1, then H1b. **The sizes the owner decided on were wrong.** The supervisor's question described that landing as 'a few days' and all of H3 as '17 to 18 engineer-days'. The plan as written after two critics has landing 1 at 23.0 engineer-days (28.75 with the app-owned git directory for the turn-end reads) and all of H3 at 38.75. The decision was recorded as made and nothing of H3 was dispatched; the order was put to the owner again with the true sizes as question 0 of the plan's section 8.2 (four options, from landing 1 with the app-owned directory before H2, 28.75, to H2 first, with what stays exposed under each; the plan recommends option 1), and **the owner answered it later the same day** (next row). See [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16) and `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md` | The order of 2026-11-15 (fourth set: stopgaps, H2, rest), which this answer reordered and the correction re-opens |
| Host git hardening: the order and the plan's eight questions (owner, 2026-11-16, sixth set; host git hardening plan section 8.2, questions 0 and a to g) | The owner answered all eight, each at the recommended option, with the true sizes in front of them. **Order, option R:** H3 landing 1, including the app-owned git directory for the turn-end reads (option R), is built before H2. The order of work is H1-0 (committed), H3 landing 1 with option R, H2, then H3 landing 2 with the rest of H1, then the approval sheet H3-1, then T5a, V4, the proxy-secret wave with E4, and T5b. **(a) Hooks and repository programs on an explicit ship, push or commit:** never in H3; a per-project approval sheet (H3-1, about 2.5 engineer-days) after landing 2. **(f) The checked copy of the index:** built in landing 1. **(e) Repository-local ssh command, credential helpers and signing:** kept for projects that were never sandboxed and are not Control projects (half a day more in landing 1). **(c) Edits inside a submodule's working tree** no longer count as changes. **(d)** A repository whose location or settings changed during a git call is quarantined until the app restarts. **(g) Strict mode for a git newer than the list:** for hook-firing calls only. **Six smaller effects accepted:** folder remotes are refused except 'Convert to control'; repositories using git-crypt, nbstripout or their own merge driver cannot ship from the app after landing 2 until H3-1; hook-firing calls are refused on git 2.54.x; there is no app git for sandboxed sessions of a project whose folder is a linked worktree or a submodule checkout; the nvrsion pre-land hook is labelled now and moved into the container later; plain http remotes stay allowed. Sizes: H3 landing 1 is 23.0 + 5.75 + 0.5 = 29.25, H3-1 is 2.5, H3 is 41.75. See [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16) and `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md` | The 'OPEN' status of question 0 and of the plan's questions a to g, and the 'H2 first' alternative of the order |
| Host git landing 1 with the app-owned profile; the app's own stash refused with a submodule; the H2 format bump confirmed on corrected facts; the build Mac's local snapshots (owner, 2026-11-16, seventh set; host git hardening plan section 8.3, questions h and i; storage hardening plan section 5, item 5, and H2-D49) | Four answers, each at the recommended option. **(a) Question h, 'App-owned profile':** landing 1 of host git hardening is built with the app-owned profile for every program-capable git call. The real admin directory stays the git directory; the common directory is a folder under the app's data root with a config the app writes from a closed list of carried data keys, linked into the real repository for objects and refs; the repository's own config, hooks and attribute files are never read for those calls, on any git version. Sizes: **landing 1 47.0 engineer-days** (39.25 writing, 3.0 freeze and integration, 4.75 review; it was 29.25 in this document), **landing 2 1.0** (it was 10.0, because the racy closed-list config check is not built), **H3 48.0 in the plan's figure** (landing 1 + landing 2); with the approval sheet H3-1 (2.5, unchanged) the Track H table's figure is **50.5** (it was 41.75). **His sixth-set answers on refusing hook-firing calls on git 2.54.x and on strict mode for hook-firing calls are superseded by this, in the less disruptive direction: nothing is refused by version.** **(b) Question i, 'Refuse it':** the app refuses its own stash (autoship's `stash`) in a repository whose index holds a submodule; it closes the last program run that needs no user action. **(c) The H2 format bump, 'Keep it in landing 1':** it stays in H2's first landing, confirmed with corrected facts (the bump itself was chosen in the fifth set, H2-Q1): when he chose it on 2026-11-16 he had been told that an older build would start no turn and no container on a newer root. That was not the whole truth. A build that exists today still starts turns on a newer root through about fifteen automatic or indirect paths (an interrupted Orchestra run recovered at launch, the Monitor and Obsidian event sinks, messages from other devices, the lock-wait recovery, the context switch, the step handoff, standby prewarm and others), each in a shared container that mounts the whole sessions root; only builds cut from `48790c6b7` on (H2-G0) go fully read-only. The alternatives, bumping at the stable release or not at all, stop none of those paths and give up the ones the bump does stop. **(d) The build Mac's disk, 'Delete the seven':** the seven Time Machine local snapshots on the build Mac may be deleted to free disk (the earlier decision of this kind, 'Delete all four' of 2026-11-15, is answer 12 in the tracker entry '2026-11-15: the owner's twelve answers', not in this table; deleting snapshots stays the owner's decision each time). **Done on 2026-11-16:** six of the seven named snapshots existed and were deleted with `tmutil deletelocalsnapshots` (the one of 2026-11-14 no longer existed); a newer local snapshot (2026-11-15-232901) and the three `com.apple.os.update` snapshots were left untouched; free space on the data volume went from 52 GiB to 90 GiB. See [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16), `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md` and `hydrangea/docs/HYDRANGEA_SESSION_STORAGE_HARDENING_PLAN.md` | In the sixth set: the sizes of H3 landing 1 (29.25) and landing 2 (10.0) and of H3 (41.75), and the answers to (g) and to the smaller effect 'hook-firing calls are refused on git 2.54.x'; the fifth set's H2-Q1 stands, on the corrected description |
| Host git: removing a chat's worktree, and landing 1 as revised after the second fact-finding step (owner, 2026-11-16, eighth set; host git hardening plan section 8.4) | Two answers, each at the recommended option. **(a) 'App checks, then force':** before the app removes a chat's worktree it checks the worktree itself and then removes it with `--force`, so git starts no second git inside a submodule. Edits that exist only inside a submodule of a chat worktree are removed with it (the app's own check ignores edits inside a submodule; the automatic reclaim already forced such removals); this confirms the supervisor's decision H3-D90. **(b) 'Proceed as revised':** host git landing 1 is built as the plan now stands, at **53.10 engineer-days** (44.85 writing, 3.25 freeze and integration, 5.0 review; it was 47.0 in the seventh set); landing 2 stays 1.0, **H3 is 54.10 in the plan's figure and 56.6 with the approval sheet H3-1** (2.5; it was 50.5). **The question showed him a correction first:** he had been told earlier that the commit form of the submodule chain (chain 23) was closed at no cost ('the app never runs commit when nothing is staged'). It was not. The app's per-edit commit for nvrsion names its paths; the check covered only a commit without paths; with nothing to commit git started a second git inside a submodule, which runs that submodule's own filter at an agent edit with no user action. The fix, `--allow-empty` on every app commit after a check that found something to commit, costs about a quarter of an engineer-day and loses nothing for users (a race lost against the agent makes an empty commit, never a program run); the refusal of the app's own stash in a repository with a submodule (seventh set, answer b) stays. Wording: host git hardening plan section 8.4 and the supervisor's decisions H3-D86 to D101 | The 'open for the owner, not yet asked' status of section 8.4's two questions; the size paragraph's figures (52.75 and 53.75), which the plan corrects; the 47.0 of landing 1 and the 50.5 of the Track H row for H3 in the seventh set; the earlier statement to the owner that the commit form of the submodule chain was closed at no cost |
| The build Mac's disk, 'Delete the eleven' (owner, 2026-11-18; the third decision of this kind, after 'Delete all four' of 2026-11-15, answer 12 of the tracker entry '2026-11-15: the owner's twelve answers', and 'Delete the seven', seventh set (d), of 2026-11-16) | One answer: the eleven Time Machine local snapshots on the build Mac, named `com.apple.TimeMachine.2026-11-16-192828` to `com.apple.TimeMachine.2026-11-17-190622`, may be deleted to free disk; the system update snapshots (`com.apple.os.update`) are left untouched; deleting snapshots stays the owner's decision each time. They held the space of files deleted since 16 November, and free space on the data volume had fallen from 62 to 46 GiB, the floor for lane mirrors, during the presence fix's final verification. **Done on 2026-11-18:** free space on the data volume went from 46 GiB to 84 GiB. See the entry '2026-11-18: the presence fix committed, the host git plan made dispatchable, an incident and the disk' | None |

## Starting point (verified 2026-10-08)

- **Built:**
  - durability: shards, snapshots, restore, R=2 rendezvous placement
  - mesh and transports
  - transfers between turns (2PC)
  - dispatch and rebalancing, VM-aware since `3036d6d47`
  - the per-session owner-generation fence
  - manual Resuscitate (AGENT_RESUSCITATION item 2, merged `9733785e7`; ship tail open)
  - kernel gate G0–G2 (LSM and `vminitd` RPCs; `vminit -nucleic6` built but not published)
  - LiveProjectConvergence phase 1
- **Not built:**
  - automatic detection, election and failover
  - evacuation (E0–E7)
  - mid-turn moves (`TransferClassifier.sourceReject` → `.notQuiescent`)
  - `hydrangead`
  - workspace leases ([HYDRANGEA_RUNNER §4.1](HYDRANGEA_RUNNER.md) phases 2–3)
  - G3 host wiring
  - any trace model
  - region awareness
  - the SDK repo cutover (Phase 8)
- **Constraint:** until the cutover, new SDK targets built on `HydrangeaProtocol` can't
  interoperate with app code built on `NucleicProtocol`. The two are duplicate type universes, so
  the runtime port and engine moves wait for Phase 8.

Status legend: **todo**, **in progress**, **done**, **blocked (reason)**.

---

## Track F: Foundations (blocks everything else)

| Item | Size | Status |
|---|---|---|
| F1 Plan and decision records | S | done (2026-10-08) |
| F2 SDK Phase 8 cutover | L | done (2026-10-10) |
| F3 Repo consolidation | M | done (2026-10-10) |
| F4 Validation spikes | M | in progress |
| F5 Drill harness | M | done (2026-10-09) |
| F6 Licence audit and source break-out | S (audit); break-out sized by its findings | planned (owner decision 2026-11-10); wave after 1040 |

**F1 Plan and decision records.** This document, plus supersession notes for the decisions above in
`HYDRANGEA_SDK_DESIGN.md` (§1, §5.10 and §11), both copies of `HYDRANGEA_SHARDING.md` (phone
placement), `docs/AGENT_EVACUATION.md` (E3 handoff mode), `docs/AGENT_RESUSCITATION.md` (standby
and detection tiers) and both copies of `HYDRANGEA_RUNNER.md` (§4.1).

**F2 SDK Phase 8: repo and wire cutover** ([SDK_DESIGN §7.4](HYDRANGEA_SDK_DESIGN.md#74-ordering-relative-to-the-repo-flip), §8.3). Elapsed time is set by fleet measurement.
- Cutover gate (§7.4 step 2):
  - measure per-channel fleet decode of both wire dialects;
  - verify all eight §6 data sources;
  - pass the envelope-v1 gate and the upgrade→downgrade→upgrade gates, including host-key
    fingerprint preservation;
  - settle the §7.2 requestID/start-verb pair;
  - finalize fixture corpus v2.
- Cutover (§7.4 step 3, §8.3):
  - flip imports and delete the monorepo copies of Sync/Transfer/Mirror/Cast/Node/Hydrangea,
    `NucleicProtocol` and `NucleicTailnet`;
  - the app path-depends on `hydrangea/`;
  - turn on v2 emit and the dual-writes behind kill switches;
  - retire the convergence gate and `scripts/check-hydrangea-mirror.sh` for moved pairs.
- Validation: full Linux suite in a scratch container, macOS app build in a macOS VM, ABI
  fixtures, an upgrade/downgrade drill on two Macs.

*Status 2026-10-10 (done).* The owner confirmed the fleet gate from the Mesh Viewer on the canary
channel (decode gate pass 2/2 including the iPhone, crypto floor pass 1/1, retained restore roots
pass 1/1, unknown channel 0), and the four `HydrangeaCutoverSwitch` defaults (v2 emit, Keychain
and git-ref dual-writes, scratch index name) are now on. The two-Mac upgrade/downgrade/upgrade
drill (runbook §8.4) remains an owner validation on the first build carrying the flip.

*Earlier status 2026-10-09 (in progress; owner: prepare the cutover, hold the flip until fleet evidence).*
Gate engineering is done; the flip itself is not.
- Convergence checkers green: 380 PASS / 0 DRIFT, mirror 133 pairs in sync, with the SDK a superset
  of the monorepo twins. `JSONValueDecoder` ported to `HydrangeaProtocol`; `CredentialLineage`
  stays app-side (documented exclusion); the app-only `MeshDispatchCloudflaredAdoptionTests` moved
  to its own file.
- Eight-source persistence gates, envelope-v1 gate and upgrade→downgrade→upgrade with host-key
  fingerprint preservation are tested on files, real GRDB, UserDefaults and Keychain (SDK tests pass
  on Linux; Darwin GRDB/Keychain legs pass).
- Gap **fixed 2026-10-09** (was tracked by a `withKnownIssue` test): a lost or corrupt import marker
  plus a downgraded build deleting a parked dispatch left `MeshDispatchImporter`'s first-import path
  unable to verify. It failed closed with no data loss, but contradicted SDK_DESIGN §6.2 ("next
  verified import repairs"). The first-import path now reconciles legacy-authoritatively and the
  test asserts for real.
- Fixture corpus v2 frozen (264 files per tree, both corpora byte-identical, count pinned); the
  requestID/start-verb pair is verified settled.
- Fleet gate readout with Copy summary added to the Mesh Viewer, so the owner can confirm the fleet
  decode gate. File-level runbook: [HYDRANGEA_CUTOVER_RUNBOOK](HYDRANGEA_CUTOVER_RUNBOOK.md).
- Remaining: the owner confirms the fleet gate from the app; the switch flip; Windows validation
  (`./windows/build.ps1 -Target all -Test` on a Windows host).

**F3 Repo consolidation.** `git mv` with history: `os/` → `hydrangea/os/`, `shell/` →
`hydrangea/shell/`, `third_party/containerization/` → `hydrangea/third_party/containerization/`.
Update `tools/subtree-sync/projections.toml`, the `.gitea/workflows/{hydrangeaos,hydrashell,kernel-image}.yml`
paths and the monorepo `Package.swift` dependency paths. User actions: child-repo/projection
changes and secrets. Can run during F2's measurement wait.

*Status 2026-10-10:* done. `os/`, `shell/`, `third_party/containerization/` and (shell-only
dependency) `third_party/brush/` moved under `hydrangea/` with `git mv`; paths updated in
`Package.swift`, the Makefile, scripts, the `.gitea`/`.github` workflows and docs. Published image
names and GHCR coordinates are unchanged; `kernel-image.yml` referenced no moved path. The four
re-prefixed projections (`hydrangeaos`, `hydrashell`, `containerization`, `nucleic-brush`) are set
`enabled = false` per the subtree-sync "Prefix migration" runbook. Owner actions:
1. Per child, rehearse in a private mirror: `git subtree split --prefix=<new prefix> --onto=<P> --rejoin`
   (P = `refs/nucleic-sync/published/<child>/<branch>`, dev and main). Require P to be an ancestor of
   the split and the split tree to match the old child tree, install the cache ref with one
   non-force push, run `tools/subtree-sync/reconcile.sh --child <child> --dry-run` twice with stable
   SHAs, then flip `enabled = true`.
2. The `hydrangea` child gains `os/`, `shell/` and `third_party/{containerization,brush}` on its next
   sync, with history starting at the move commit. Decide whether its CI (`swift test`) should also
   run the os/shell checks; no new secrets are needed.
3. Child-repo CI and docs that name the old monorepo paths (e.g. `shell/`, `os/VERSION`) need no
   change: child trees are prefix-relative. Only monorepo-side consumers moved.
4. Secrets unchanged: `GHCR_USER`/`GHCR_TOKEN`, `BR_PACKAGES_*`, the per-child bot keys and
   `NUCLEIC_SUBTREE_SYNC_BOT_*` keep their names. Local checkouts: delete any stale untracked
   `shell/target`, `shell/dist` or `third_party/containerization/{.build,bin}` left at the old paths.

**F4 Validation spikes** (AGENT_EVACUATION E0, extended). Runs in parallel with F2.
- Live two-Mac transfer (MESH_TRANSFER Phase 5) and a bulk hand-off of 5+ sessions.
- **Mid-turn resume:** for Claude (`claude --resume`) and Codex (thread resume), whether a session
  paused right after a tool result (a step boundary) continues the same turn on another host
  without a user prompt. This decides each backend's adapter path in A4/A5.
- Backend resume and spawn latency, which bounds what "ms handoff" means for first output.
- LAN/wired RTT and jitter distributions, to set the sub-second detection thresholds (B4).
- The deadlines AGENT_EVACUATION marks UNVERIFIED, payload sizes and link rates.

*Status 2026-10-09 (in progress).* Results in [docs/spikes](../../docs/spikes/README.md); scripts in
`scripts/spikes/`.
- **Claude: mid-turn resume works** ([F4_CLAUDE_RESUME](../../docs/spikes/F4_CLAUDE_RESUME.md)),
  through a `PreToolUse` hook returning `permissionDecision: "defer"`. `PostToolUse` does not work
  (its tool_result is not yet flushed to the JSONL) and `Stop` fires only at turn end.
  `claude -p --resume <id>` with no new prompt continues the same turn. Resume to first output is
  about 1.1 s median (indicative, proxied). Adapter path for A4/A5; no native loop.
- **Codex: use the app-server protocol, not `codex exec`**
  ([F4_CODEX_RESUME](../../docs/spikes/F4_CODEX_RESUME.md)); `exec` refuses to resume without a
  prompt. The durable step boundary is the `function_call_output` record landing in the rollout,
  not the `item/completed` event. `thread/resume` then `turn/start` with empty input continues the
  same turn. Mechanics verified against a mock model; the real-model run is pending credentials.
  Resume to next tool call is about 0.34 s plus model TTFT. Adapter path for A4/A5.
- **For B2/B6:** "ms handoff" cannot mean first model output; CLI spawn+resume is about 1 s for
  Claude.
- **Two-Mac measurements** (live transfer, bulk hand-off, LAN RTT/jitter, UNVERIFIED deadlines):
  procedure and scripts written ([F4_TWO_MAC_PROCEDURE](../../docs/spikes/F4_TWO_MAC_PROCEDURE.md),
  `scripts/spikes/lan-rtt.sh`, `lan-rtt-analyze.py`); the owner runs them.
- The bulk hand-off UI (`HandoffSheet`) is unwired in the app today; MESH_TRANSFER still describes it.

**F5 Drill harness.** EmergencyDrills (AGENT_EVACUATION R19) on `HydrangeaNodeClock` virtual time.
Scenarios: sudden-death, asleep-in-bag, observer-partition, battery-lies, and two new ones: a
**LAN-blip false positive** and a **sub-second path takeover**. A continuity item is done only when
its drills pass.

*Status 2026-10-09 (done).*
- Scenario model and codec in `HydrangeaProtocol/Drills`; node runner on virtual time with
  crash/relaunch/freeze/thaw/partition/heal/blackout/sigterm faults; a `drills` seam on
  `HydrangeaNode.Configuration` (nil by default; `HydrangeaNode` does not consult the controller yet).
- Six scenarios: sudden-death, asleep-in-bag, observer-partition, battery-lies,
  lan-blip-false-positive, sub-second-path-takeover. Safety expectations pass today; liveness
  expectations are pending on declared capabilities (`automaticFailover`, `subSecondDetection`,
  `hostConditions`, `evacuation`) for B1/B4 to satisfy.
- One-clock violations found, not yet fixed: `HydrangeaRelayPresenceProbe`'s default timeout uses
  `Task.sleep`; `HydrangeaSessionResuscitator` is built without `now` in `AppStore`;
  `HydrangeaTransportManager` stamps `PeerAddresses.updatedAt` with `Date()`.

Also possible before F2 lands: kernel gate G3 in the app (C2; it moves into the SDK after the
cutover), and finishing Resuscitate item 2's ship tail.

*Ship tail, 2026-10-09:* the per-project opt-out (`Project.resuscitationOptOut`, GRDB v56,
settings-sheet toggle; per-host) and the "Resuscitated from" wording landed. The real-Mac resume
test and the sudden-death drill on a real drill mesh remain.

**F6 Licence audit and source break-out** (owner decision 2026-11-10, open question 4). The owner's words: "Proprietary,
closed-source. Only make available code that must be due to upstream license, logically break those out into separate
codebases/repos so we do not expose proprietary code." Two steps, following F3's consolidation and the child-repo
projections:
1. Audit the upstream licence obligations across the app and the `hydrangea/` packages: vendored code
   (`third_party/`), forks, and dependencies whose licences require making source available. The output is a table of each
   component, its licence, the obligation and where it lives.
2. Break any such code out into separate repositories, so that no proprietary code is exposed, and keep the proprietary
   packages and child repos closed. No child repo is made visible before the audit is done.
Status: planned (2026-11-10); the audit is scheduled for the wave after 1040 and carried in the Hardening follow-ups.

---

## Track A: Agent runtime in the SDK (needs F2; staffed first, alongside B)

| Item | Size | Status |
|---|---|---|
| A1 `HydrangeaRuntime` port | M | done 2026-10-09 |
| A2 Backends become plugins | XL | DONE 2026-10-20, pending the Darwin CI leg (P12). Close-out in 1203fce92 (P8's remainder: the token proxy and translation engine moved into `HydrangeaPluginClaude` as its `AgentModelProxy`, with host spellings injected and a Linux streaming leg that found and fixed two corelibs-only proxy defects; `PlatformToolEventPort` removed; P12's doc paths updated; D1 slice 4b committed in 1e31334f2). History: P0–P7, P8's credential half and the D5-independent P9 prerequisites done; P6's container launch through `host.workspaces` landed 2026-10-16; P9 prerequisites wave 2 (placement, post-mortem, recovery and spawn observation through the port; every exec attributed to the lease owner) landed 2026-10-16; P9a's `HydrangeaPluginCodex` target (decoders, decision mapping, step boundary, gate-ownership core) and the app's backend registry (`notInstalled`, no stub) landed 2026-10-16, with the Codex backends still app-side; P9b's `HydrangeaPluginGrok` and P9c's `HydrangeaPluginACP` (one plugin for the five ACP ids; decoders, mapping, handshake/command-line rendering, Grok config writers) landed 2026-10-16, registered at both factory switches, with the Grok and ACP backends still app-side; P9d's `HydrangeaPluginClaude` (stream decoder, permission-reply mapping, step boundary with the host's defer wording as data, command-line pieces) and P9e's SDK `AgentPluginRegistry` (every id resolved with no fallback, an optional `BackendFactory` surfacing a missing plugin as an unavailable session, the plugin re-exports dropped) landed 2026-10-17; P10's provider sign-in split (a kit `AgentLoginFlow` on each manifest, the three OAuth flows and credential-file codecs in their plugins, storage/browser/loopback/brokers app-side) and the `GRDBMetadataStore` unknown-id fix (kept, surfaced as not installed, never retargeted) landed 2026-10-18; P11a's process host, MCP approval core and defaulted host-factory seam built 2026-10-18 (committed in 92eab9d5e0); P11b built 2026-10-19, uncommitted, Linux green: the five backends moved into their plugins, each built from the kit's `AgentBackendHost` plus plugin host data, with app-side adapters only, per-lessee container token-proxy attribution, and `loadUnavailableBackendSessions` on `SessionMetadataStore`) |
| A3 Approvals and session control in the SDK | M | todo |
| A4 Step boundaries | M | landed 2026-10-09 (adapters behind default-off flags) |
| A5 Resume from a step | M (XL with fallback) | landed (behind flags; B2 turns on after a real-CLI e2e) |
| A6 Host hook forwarding across the mesh (Top Shelf parity) | M | planned (2026-10-30; needs `AgentHookPassthrough`, on dev 2026-10-29) |

**A1 `HydrangeaRuntime` port.** Move the `AgentBackend` protocol (`Sources/NucleicCore/Backend.swift`),
`RunSpec`, `ResumeSpec`, `BackendCapabilities` and the `AgentEvent` vocabulary into a new SDK
target. Add a `HydrangeaRuntimeHost` port for what backends need from their host: approvals,
credentials, workspace exec, the MCP approval endpoint and process supervision.

*Status 2026-10-09 (in progress).* Design and implementation record:
[HYDRANGEA_RUNTIME_PORT.md](HYDRANGEA_RUNTIME_PORT.md). The `AgentEvent` vocabulary was already in
`HydrangeaProtocol` and stays there. The `HydrangeaRuntime` target now holds `AgentBackend`,
`BackendCapabilities`, `ApprovalPolicy`, `BackendError`, the process vocabulary, `ContainerSpec`,
`RunSpec`/`ResumeSpec` (Nucleic-only fields ride a typed `RunExtensions` bag behind app-side
accessors, so call sites are unchanged), and the host port: approvals plus policy, credentials,
workspace exec, tool endpoint, process supervision, and a sixth edit-gate concern for lock
arbitration. There is no step sink: per the owner's A4 decision, step markers are `AgentEvent`
kinds. `SandboxMode` moved to `HydrangeaProtocol` for the A4 checkpoint. `FakeRuntimeHost` and a
shared `RuntimePortContract` are in TestSupport.

*Done 2026-10-09 (uncommitted).* Step 6 closed the item: every concern has a Nucleic adapter
(credentials over the Claude broker and host Codex login, workspace exec over `ProcessHost` and the
container control plane, the tool endpoint over `ApprovalServerRegistry`/`MCPApprovalServer`, process
supervision over `ProcessStallMonitor`, the edit gate as a `ConflictCoordinator` conformance) and
`NucleicRuntimeHost` composes them; `AppStore` builds one at init, which covers the app and
`nucleicd`. No behavior change: backends keep their direct calls until A2, and the shared contract runs
against every adapter and the composed host as well as `FakeRuntimeHost`. A2 must pass the backend
factory's shared `ApprovalServerRegistry` into the host (it has its own until then) and move the
platform tools behind the lease. Outcomes and deviations:
[HYDRANGEA_RUNTIME_PORT.md §7.4](HYDRANGEA_RUNTIME_PORT.md#74-step-6-the-nucleic-adapters-and-the-composed-host).

**A2 Backends become plugins.** The largest refactor in the plan. Move Claude, Codex, Grok and ACP
into `hydrangea/Plugins/*` targets. Move or put behind ports their dependencies: `MCPApprovalServer`,
`CommandInterceptor`, process hosting and login-shell PATH handling, `RiskClassifier` and
`ShellLexer` for approval cards, and provider login and credential flows (the credential mesh is
already SDK-side). Nucleic links the same plugins.

*2026-10-13 (P3 landed, uncommitted).* Plan:
[HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress). The platform tools
(`host_exec`, `copy_artifact`, the macOS and Linux VM tools, `linux_container`, `nucleic_monitor`) moved
out of `ClaudeCodeBackend` into `NucleicPlatformTools` (`Sources/NucleicCore/Runtime/`), one actor per
session, which the Claude backend, the nested Codex/Grok/ACP runtimes and `NucleicToolEndpoint.lease` all
register through; the lease now advertises them in `tools`. The registered tool list is pinned per grant
combination by `RegisteredToolListGoldenTests`, captured before the move and unchanged after it. The lease
types gained `NativeToolRole`, `serverName`, `tokenEnvVar` and the `emit`/`cancelRun` callbacks (additive,
SDK-typed). Not yet leased by any backend (P5), and the product tools are still registered by the backends
(P4).

*2026-10-13 (P4 landed, uncommitted).* The product tools (Orchestra, mesh messaging, the knowledge graph,
Obsidian with its watch teardown, PR review, `nucleic_ask_user`, `nucleic_review_plan`, the user's bridged
MCP servers) moved out of `ClaudeCodeBackend.registerNucleicTools` into `NucleicProductTools`, and the
git/gh/command/shell report routes and publish gates that Claude, Codex (both) and ACP each registered
privately moved into `NucleicReportRoutes`; both live in `Sources/NucleicCore/Runtime/`. The lease
registers and advertises all of them (with `replacesNative` roles for the worker, ask-user and plan tools),
and `RegisteredToolListGoldenTests` still passes byte-for-byte with the lease now expected to serve the
full pinned list. Backends delegate until P5 stops nesting.

*2026-10-14 (P5, Claude leg, uncommitted).* The Claude backend no longer registers tools on a server and
token of its own: each run leases its endpoint from the host (`NucleicToolEndpoint.lease`) and consumes
the lease's token, `mcpConfigJSON`, `hookEnv` and tool list. The lease gained `servers`/`skipped`
(additive `AdvertisedServer`, `SkippedServer`), `unattended`, `blockedNatives` (so an Orchestra supervisor
whose spawner is missing still has its native sub-agent tool blocked) and an optional `risk` per tool, all
defaulted. The real host now receives the `macVMManager`, and a hung host command is auto-killed from the
run's `unattended` value rather than `isUnattendedOrchestraRun`. The nested Codex, Grok and ACP runtimes
still register through `registerNucleicTools`; they switch with the kit's `MCPClientConfig`
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-14 (P5, nested legs, uncommitted).* Codex exec, Codex app-server, Grok build and ACP no longer nest
a `ClaudeCodeBackend`: each leases from the host's tool endpoint and renders the lease into its client's MCP
configuration with the plugin kit's `MCPClientConfig` (Codex `-c` overrides, Grok's project-file tables, ACP's
`mcpServers`), contributing only its native gates. `registerNucleicTools`, `configurePlatformToolRuntime`
and the helper's lazy tools are deleted, `NativeSubagentPolicy.applies` is replaced by the lease's
`nativeRolesToBlock`, and all four backends now forward Stop, stall Kill and `stopArmedMonitors` to the
endpoint. The lease gained `WorkspaceServerLaunch` (a workspace server's own command, `cwd` and literal env,
defaulted nil). `ContainerSpec.claudeHome*` became `agentHome*`. The registered tool list is unchanged
byte-for-byte for every leasing backend. Still open: the workspace/supervision port wiring (the plan's P6).

*2026-10-14 (P5 follow-ups, uncommitted).* Every backend, Claude included, now resolves its tool endpoint
through the one `NucleicToolEndpoint.resolved(...)`/`leaseForRun(...)` path and holds it only as the SDK
port. `HydrangeaToolEndpointPort` gained, additive and defaulted, an opaque `leasedServer` handle
(`ToolEndpointServerHandle`), `noteHostShellSocket(lease:path:)` and the session-keyed controls (Stop,
stall Kill, monitor queries and stop, `endSession`), so no backend names `NucleicToolEndpoint` as a type.
Grok build's private bridged-tool gate is deleted; every backend uses the host's. The plan's P6 launch
wiring (backends launching through `host.workspaces`) waits for C1's workspace model, and P7 (the policy
split) is independent but not yet scheduled
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-14 (P7, the policy split, uncommitted).* `ShellLexer`, `ShellCommandSummary` and
`GitCommandSummary` moved verbatim into `HydrangeaRuntime/Policy`. The SDK gained `GenericRiskClassifier`
(the shared tools and the `Bash` command classifier) and `ToolRiskTable` (a host's tool risks as data). The
app's `RiskClassifier` keeps its API as a thin composition: the Obsidian rows and their approval text stay
app-side. `NucleicApprovalPolicyAdapter` composes the two behind `host.approvalPolicy`. The backends'
`classify` sites ask the host's policy, and their path lookups use the SDK classifier. A golden of the
pre-move verdicts (risk, title, detail and paths over 1,178 tool calls, Obsidian included) is unchanged
after the move. Purity stays at 178/8 with no hits in the moved code
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-15 (P7 follow-ups and P8, uncommitted).* `HydrangeaApprovalPolicy` gained defaulted `title` and
`detail` (they depend on a call's input, so they sit beside `risk`, not on `AdvertisedTool`); all four
backend title sites and Codex app-server's `reviewApprovalFields` now go through the host's policy, and the
host fills `AdvertisedTool.risk` from its tool table. `HeuristicTitle.clip` forwards to a public SDK copy.
P8, credential half: `HydrangeaCredentialPort` gained a defaulted `secret(_:)`; `NucleicCredentialPort` is
authoritative for the Claude env merge (`SessionController.preparedContainerSpec` now asks it, including the
translated-session placeholder key), serves the stored OpenAI/xAI keys and the Grok access token, and the
translating proxy reads its provider credentials through the port. The proxy itself, its per-container
registry and the relayed-socket binding stay put: they wait for C1's `relayedSockets` wiring and the Claude
plugin target (P9d). Registered tool list, Codex/Grok goldens and verdicts unchanged
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-16 (P9 prerequisites, uncommitted).* `SessionController.preparedContainerSpec` now asks the
credential port for every backend's container env: the Codex and Grok API-key modes, Control's Anthropic key
(shared containers) and the forwarded ambient keys moved into `NucleicCredentialPort`, and
`AgentEnvironmentGoldenTests` pins the env byte-identical to the old code for Claude, Codex and Grok, in a
container (shared and per-session) and on the host. The container-side token proxy reads its translated
lanes through the leasing backend's host credentials. `ClaudeTokenProxy` logs through a new SDK
`HydrangeaLogSink` (`HydrangeaRuntime/Host/Logging.swift`), and `Claude/Translation` and the proxy no
longer name an app type, so P9d can move them as they are. Darwin verification was not run (VMs disabled)
and is deferred to CI ([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-16 (P6, uncommitted).* All five backends now launch their containerized runs through the host's
workspace port: `prepare` with the run's tool lease, `attachRun`, `launch`, and at teardown `detachRun`
then `release`. No backend calls `ContainerControlPlane.bringUp` or the attached-run registration any
more, and the `controlPlaneServer` cast is gone. The port gained, additive and defaulted, a
loss-reporting `attachRun(_:onLoss:)`, a run-activity note and `detachRun`. The attachment now owns the
turn-activity publisher and the restart callback, which the backends used to hold. Session attribution
keeps the app-shaped rule (bound only when the instrumentation env names the session). A golden over the
five backends and both placements pins the engine exec equal to the pre-P6 call. The one deliberate
change: Codex, Grok and ACP container sessions now note their relayed control socket for host shells, as
Claude's did. Host runs and `host.supervision` are untouched (P11). Darwin verification was not run (VMs
disabled) and is deferred to CI ([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-16 (P9 prerequisites wave 2, uncommitted).* Owner decision: every container session exec is now
attributed to the workspace lease owner and so bound to the kernel gate, including projects that are not
lock-controlled (this reverses P6's env-key rule; interceptor-on sessions bind as before). The workspace
port gained, additive and defaulted, `servesContainers`, an observed `launch(_:in:as:observing:)` carrying a
run's spawn-phase observer, `probeControlPlane` and `requestRecovery` (control plane, network), answered by
workspace identity. The five backends now decide containerization from the port and reach Claude's kill
post-mortem, spawn diagnostics and control-plane recovery, and Codex app-server's network recovery, through
it; none calls the container manager. Claude's spawn attempt observes the exec through the port instead of
the app's phase hooks. `RunWorkspaces.resolved` and `WorkspaceRunActivity` are host-neutral helpers in the
plugin kit, with app aliases. P9a can now move the Codex decoders and decision mapping; the Codex backends
still wait on the hostless fallbacks, A3's approval ownership and host-supplied text. Goldens unchanged;
Darwin verification was not run (VMs disabled) and is deferred to CI
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-16 (P9a, uncommitted).* The first agent plugin target, `HydrangeaPluginCodex`, exists. It holds
the Codex decoders, decision mapping and A4 step boundary, plus the brand-free half of the gate-ownership
overrides, all moved by `git mv` with their tests (de-branded, every expected value kept). The app keeps
its `nucleic` spellings as thin adapters. `StepResumeError` moved into the plugin kit. The two Codex
backends stay app-side until the hostless fallbacks, A3's approval ownership and host-supplied text land.
Owner decision: a missing plugin answers `notInstalled(backendID)`, with no stub type. The app's new
backend registry resolves Codex through the plugin's manifest. Until P9e lets the store's backend factory
surface an unavailable session, both factory switches log a miss and build the backend as before. Purity
is clean under `hydrangea/Plugins`, and no wire changed. Darwin verification was not run (VMs disabled)
and is deferred to CI ([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-16 (P9b and P9c, uncommitted).* Two more plugin targets exist. `HydrangeaPluginACP` is the one
ACP plugin the owner chose; it serves all five ACP ids, and its `GrokACP*` files are renamed `ACP*`. It
holds the `session/update` decoder, the permission mapping, the handshake and prompt rendering, and the
native tool-name table. `HydrangeaPluginGrok` holds the `grok -p` stream decoder and command line. It also
holds the per-turn hook and project MCP config writers, which now take the host's names and markers as
data. Grok depends on ACP because its stream decoder reuses ACP tool-call decoding. `ToolSearchOutput`
moved into the plugin kit. Both backends, the ACP agent profiles, and Grok's login and credential files
stay app-side, behind thin adapters that keep the `nucleic` spellings. The registry resolves `.grok` and
the five ACP ids at both factory switches, with the same-constructor fallback. Goldens, purity (zero hits
under `hydrangea/Plugins`) and corpora are unchanged. Darwin verification was not run (VMs disabled) and is
deferred to CI ([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-17 (P9d and P9e, committed in 315a2077b).* The fourth plugin target, `HydrangeaPluginClaude`, holds the pure
Claude pieces, moved by `git mv` with their tests:
- the `stream-json` decoder;
- the permission-reply mapping, now over the SDK reply;
- the A4 step boundary (the `PreToolUse` http hook, its `defer` protocol, the A5 resume plan), with the
  host's defer wording passed in as data;
- new command-line pieces cut from the backend.

The Claude backend stays app-side behind thin adapters, as do the token proxy and translation layer
(Nucleic-spelled env names) and the login files. The app's backend registry now conforms to a new SDK
`AgentPluginRegistry` in the plugin kit. Both factory switches became one registry resolution covering all
nine ids, with Claude added and no fallback. The store's backend factory may now answer nil. A session no
linked plugin serves is then refused at creation, or kept and surfaced as unavailable with "<id> is not
installed on this host"; it never lands on another backend. The app links every plugin, so behaviour
changes only for a host missing one. The per-backend plugin re-exports are gone, and the files that name
plugin types import them. Goldens are unchanged, purity has zero hits under `hydrangea/Plugins`, and the
corpora are byte-identical. Darwin verification was not run (VMs disabled) and is deferred to CI
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-18 (P10, committed in 789e4a663).* Provider sign-in is split. The plugin kit gains `AgentLoginFlow`: PKCE
material, the consent URL, the token-endpoint requests and their decoders, and a credential-file codec. It
also gains a host-transport driver that tells a rejected refresh token apart from a transient failure.
Each plugin manifest now vends its flow. `ClaudeOAuth`, `CodexOAuth` and `GrokOAuth` moved into their
plugins by `git mv`, with their tests, and every expected value is unchanged. Each plugin also gained a
credential-file codec over the SDK's freshness formats. The app keeps the Keychain or secret storage, the
browser, the loopback listener, remote capture, the locked `auth.json` mirrors, the brokers and their
wording. The store no longer rewrites an unknown stored backend id to Claude. Such a row is skipped by the
loaders, kept byte for byte, surfaced at restore with "<id> is not installed on this host", and deleted
with its project. The translation lanes' override keys and the proxy's queue label became host data.
Linux: the SDK build and the plugin, login and registry tests pass, and `NucleicCore` type-checks.
Purity, convergence and the corpora are unchanged. Darwin was not run (VMs disabled) and is deferred to CI
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-18 (P11a, committed in 92eab9d5e0).* The portable process host moved by `git mv` into
`HydrangeaRuntime/Host/AgentProcessHost.swift`; the app keeps login-shell environment policy in a small
adapter. WorkspacesDarwin forwards its W5 framing and timeout copies to the SDK originals. The existing
`HydrangeaToolServer` now owns the app's MCP framing and approval round-trip through `MCPServerCore`;
`approve` remains its only built-in tool, with every product tool host-registered. Product listing and
dispatch bodies are byte-identical. `BackendHostFactory` supplies process launch plus the runtime host's
credential, execution and tool-endpoint ports; all five backend constructors accept it optionally.
Lease bytes and golden values are unchanged. Purity remains 180 / 8, with zero brand hits in moved code;
convergence is 549 PASS / 0 DRIFT. The full Linux SDK build passed and the new tests compiled; test
execution and final SDK/root incremental verification are deferred to the integrated wave verifier
after shared container-host pressure prevented further process starts. Darwin is deferred to CI
(no VM used). P11b moves the backend implementations and resolves their remaining app defaults and host
spellings ([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-19 (P11b, uncommitted).* The five backend implementations moved by `git mv` into their plugins:
`ClaudeCodeBackend` into `HydrangeaPluginClaude`, the two Codex backends into `HydrangeaPluginCodex`,
`GrokBuildBackend` into `HydrangeaPluginGrok`, and `ACPBackend` with the ACP agent profiles into
`HydrangeaPluginACP`. Each is built from the plugin kit's `AgentBackendHost` plus its plugin's host data.
The host carries the runtime host's ports (or an embedder's own), the host-run launcher, the backend's
approval broker, A3's adoption seam, a log sink and an `AgentHostPolicy` that holds the host's guards,
wording and run scope as data. The token proxy became a kit port, `AgentModelProxy`, whose implementation
stays app-side. The app keeps thin adapters: a typealias per backend, the legacy initializers, the
Nucleic statics and host data, and `NucleicBackendServices`, which resolves what each backend used to
resolve for itself. Both factory switches pass the runtime host as the `BackendHostFactory`. The shared
container token proxy now attributes each serve to every leasing session, closing C3 A6's first-lessee
limitation, and `SessionMetadataStore` carries `loadUnavailableBackendSessions`. Goldens are unchanged,
purity stays at 180 / 8 with zero hits under `hydrangea/Plugins`, convergence is 549 PASS / 0 DRIFT, and
the corpora are byte-identical. Linux: the SDK builds and its plugin, runtime, tool-server and registry
tests pass (480, 33 of them new), the root `NucleicCore` builds, and the Darwin-only app tests type-check
against it (the remaining errors are Linux-platform ones). Darwin is deferred to CI (no VM used).
Remaining for A2: P12, the Darwin leg, the token-proxy code move (landed 2026-10-20, below) and D1 slice 4b
([HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress)).

*2026-10-20 (A2 DONE, `1203fce92`, pending the Darwin CI leg).* The token proxy and the translation
engine moved by `git mv` into `HydrangeaPluginClaude`. The former app actor is the plugin's
`ClaudeModelProxy`, built from a `ClaudeModelProxyHost`. The app injects its spellings: the
`NUCLEIC_TRANSLATION_*` keys through a target resolver, the upload pump's queue label, its auth log, its
credential port, the A6 credential-served observer, and the registry's shared container listener behind a
leasing port. A NIO loopback fake gives the live-transport tests a Linux leg, and that leg found two
corelibs-only defects, both fixed under `FoundationNetworking`; Darwin is unchanged:
- suspending a data task makes libcurl re-deliver stream bytes, so the bridge no longer suspends there;
- a blocking upload stream stalls the work queue that every `URLSession` in the process shares, so the
  body is collected within the existing caps instead.

The unused `PlatformToolEventPort` is gone, the plugin comments say "the host", and `docs/ADAPTERS.md`
gives the moved paths. Goldens are untouched. Purity is 180 / 8 with zero plugin hits, convergence is
549 / 0, and the corpora are byte-identical. On Linux (whole tree), 527 SDK tests pass, `NucleicCore`
builds, and the app tests type-check with only the known Linux-platform errors. The
Darwin CI commands are in
[HYDRANGEA_PLUGINS_A2_PLAN.md §5.4](HYDRANGEA_PLUGINS_A2_PLAN.md#54-progress) (P12).

**A3 Approvals and session control in the SDK.** Move the approval pipeline and
interrupt/skip/monitor controls behind the port, so a headless host runs complete sessions.

**A4 Step boundaries.** Adapters emit `stepStarted` / `stepCompleted` (Claude: PreToolUse/PostToolUse
through the existing hook/approval path; Codex: item started/completed events). Add
`pauseAtNextStep()` to the port. Define the `AgentStepCheckpoint` DTO, Codable and fixture-pinned:
session, turn, step index, backend session ID and native-transcript position, pending tool call,
pending approvals, worktree pin.

*Status 2026-10-09 (landed, uncommitted).* Record:
[HYDRANGEA_RUNTIME_PORT.md §4.5](HYDRANGEA_RUNTIME_PORT.md#45-what-landed-2026-10-09). `stepStarted`
/ `stepCompleted` are new `AgentEvent` kinds, gated by the additive Hello capability
`canReceiveStepEvents`: `ConnectionHandler` downconverts them to `raw` at the same seq for a client
that did not advertise it, so older decoders never see the tags and mirror fetches stay
seq-contiguous. `AgentStepCheckpoint` (v1) is in `HydrangeaProtocol` with its own corpus,
`hydrangea/fixtures/runtime-checkpoint/v1/`; `protocol-abi` bytes did not change. `AgentBackend`
gained `supportsStepBoundaries`, `pauseAtNextStep()` and `resume(at:spec:)` (A5's), defaulting to
unsupported. Claude's boundary is a PreToolUse http hook answering `defer`; Codex app-server's is
the `function_call_output` record in the tailed rollout. Both adapters sit behind
`Configuration.stepBoundaries`, **default off**: B2 turns them on after a real-CLI Darwin
end-to-end, since both mechanisms are CLI-version coupled (Claude 2.1.293, codex-cli 0.161.0).
Nothing calls `pauseAtNextStep()` yet, and the host's handling of a run that ends paused (no
`runFinished`) is B2's.

**A5 Resume from a step.** `resume(at: AgentStepCheckpoint)`. If F4 shows a backend can't resume
mid-turn natively, that backend gets a Hydrangea-native loop. This is the main schedule risk.

*2026-10-13: landed, no native loop.* F4 showed both backends resume natively, so
`ClaudeCodeBackend.resume(at:spec:)` runs `claude -p --resume <id>` with no prompt, the same
permission flags and hook, and the re-fired `PreToolUse` for the deferred `tool_use` id (answering
`updatedInput` only when the worktree path moved), and `CodexAppServerBackend.resume(at:spec:)`
issues `thread/resume` then `turn/start {input: []}` on the shipped rollout. Both stay behind the
default-off `stepBoundaries` flags; refusals are the typed `StepResumeError`. Details, field
mapping and what is unverified (`ask`+`updatedInput`, a real model on an empty continuation, the
destination sqlite `rollout_path`) are in
[HYDRANGEA_RUNTIME_PORT.md §4.6](HYDRANGEA_RUNTIME_PORT.md#46-a5-resumeatspec-2026-10-13). B2 turns
the flags on after a real-CLI Darwin end-to-end.

**A6 Host hook forwarding across the mesh (Top Shelf parity).** *Planned 2026-10-30.* Depends on
`AgentHookPassthrough` (on dev 2026-10-29), which relays a sandboxed session's hook events only to the
Mac hosting its container. Forward them to the session's watcher Mac (`hydrangeaOriginDeviceID`, the Mac
it was dispatched from), which runs its own user hooks under its existing runner and stand-in, so Top
Shelf on that Mac shows the session wherever it runs. Transport: an `org.hydrangea.agent.hook` live view
the watcher opens on each peer advertising `canServeAgentHooks`, with its own corpus and no new
protocol-abi kind (the C5 precedent); observational, dropped with a count when the watcher is
  unreachable, never touching the serving permit or persistence gates. About 6 days. Open decisions: run
  on the owner only (recommended) or on both Macs; include Codex events in the first slice; watcher = the
  origin Mac only or every Mac of the account with the toggle on; whether the capability joins the fleet
  gate summary. Design: `hydrangea/docs/HYDRANGEA_HOOK_FORWARDING_A6_PLAN.md`.

---

## Track B: Continuity (first priority; built on A)

| Item | Size | Status |
|---|---|---|
| B1 Evacuation E1–E2 | M | in progress (SDK, sensing, sweep and the app's sheet/delegate landed; provenance column, menu-bar and multi-select entry points, nucleicd, hardware exit test open) |
| B2 Live moves v1: step-boundary handoff | L | landed (behind the step-boundary flags; real-CLI e2e pending) |
| B3 Evacuation E4 | M | landed in the SDK behind `auto` (off by default); inbound refusal by a departing host and the app's "Automatic evacuation" toggle landed 2026-10-13; open: host feeds (shutdown, logout), the Darwin bridge adapter in the app, the cooperative handover verb, hardware and drill-mesh runs |
| B4 Failover control plane and detection tiers | L | in progress (both tiers pass their drills 2026-10-13; sub-second tier wired live 2026-10-13; open: F4 thresholds, native-resume gate) |
| B5 Live state streaming | L | waves 1–5 landed 2026-10-14 to 2026-10-16 and on dev (`56bee4aec` … `2ee8c36fe`; incident lane hardening added by the 2026-10-27 trunk commit `2f5f9f98d1`, on dev as `771cea555f`); L1, app root lanes, rolling checkpoints and the parked-edit node API done; Standby Mac picker built (B6 §8.1, Darwin not run); one shared watcher per root (B5 §12, 2026-10-21, committed in 3760c9850 as `HydrangeaTreeWatchRegistry`: the Darwin burst cost 0.35 s over baseline against 1.38 s and 0.84 s before); iOS, doc todo |
| B6 Warm standby | L | in progress (election, confirmation, lane source, drills and operator surfaces built; 2026-10-18 pre-spawn contract/policy and both adapters built; 2026-10-20 slice 2: final-path staging with adoption, native staging, continuous Codex rollout, in-place promotion, so prewarm runs for real; Claude off pending real-CLI inertness; failover opt-in; 2026-10-20 settle window (10 s) ends warm-process churn; open: real-CLI two-Mac acceptance, containerized Codex, workspace image; Darwin deferred) |
| B7 Redo policy | M | landed 2026-10-16 (`a4fe47f4a`), on dev since 2026-10-16 (pure decision, re-run via A5 / ask via Interrupted steps, redo and `processCrash` drills; Darwin not run; now built: trace tail on the lane (C3 with B5), rolling checkpoints (B5 wave 5), chat card (B6 §8.2)) |
| B8 Phone copy cache | M | blocked (D3 Phase 12) |
| B9 Session worktree mirrors on every holder | L | W0, W1 landed (W1 2026-11-03, 9a26a29fc, dark by default); W2 partly landed 2026-11-04 (47fedd206); W3 largely landed 2026-11-05 (5618f38a5), switch default off; rest of W2 and rest of W3 planned, W4 T1-T6 landed in code 2026-11-08 (bd712de21d..6b5c1c54e; acceptance = owner-run two-Mac drill pending; the switch defaults on in the build after that drill passes, owner 2026-11-10) (2026-11-01; ~21 eng-days; HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md) |
| B10 Drills for B2–B9 | M | todo (continuous) |

**B1 Evacuation E1–E2** ([AGENT_EVACUATION](../../docs/AGENT_EVACUATION.md)), now SDK-only code.
A `HydrangeaHostCondition` source per platform (macOS IOPS/clamshell/power notifications; Linux
UPower/logind; Windows power broadcasts); the R8 presence fields plus the pulled-forward
`failureDomain` field (E-a); manual "Evacuate this Mac" for quiescent sessions, with the bulk
hand-off rebuilt on it.

*Status 2026-10-09 (in progress).* Implementation plan:
[HYDRANGEA_EVACUATION_B1_PLAN](HYDRANGEA_EVACUATION_B1_PLAN.md). The pure-SDK half has landed:
the `HydrangeaHostCondition` model, its hysteresis and the `HydrangeaHostConditionSource`
protocol (`HydrangeaProtocol/Evacuation`); the R8 presence fields plus `hostStrain` (owner-approved
2026-10-09) and `failureDomain`, absent from the wire when default; the `departing`, low-battery
and strain gates shared by dispatch, rebalance and refuge choice; R6 refuge ranking and the pure
evacuation planner with R13 reasons (`HydrangeaNode/Evacuation`); the node's condition
subscription and presence overlay; the drill overlay over the real source; and the
`manualEvacuation` drill capability (`evacuation` now means B3's automatic triggers). Still open:
the `HydrangeaHostSensing` target (Linux, Darwin, Windows), the evacuation sweep and ledger (N2),
the `TransferOffer` evacuation context (N3), the two node settings, the remaining drill scenarios
(D1), and the app (A1–A3).

*2026-10-13:* The node's explicit evacuation runs (N2). `HydrangeaNode.evacuate` moves quiescent
sessions through the existing 2PC, one move at a time per refuge and in parallel across refuges,
falling through to the next ranked refuge on a refusal or a vanished refuge; it records every row
in a durable ledger under the durability store root, supports `cancelEvacuation`, and reports
progress on `evacuationEvents` and as the additive `Event.evacuation` case. The transfer engine now
copies the request's evacuation context onto the offer and has B2's source-side step-checkpoint
hook; both reach the destination's activation, after a relaunch too (N3). The drill runner declares
`manualEvacuation` and runs `.evacuate` on the real node over a fake 2PC: `explicit-evacuate` and
`refuge-vanishes` pass, and the cut-at pair's safety now holds with the move actually cut (D1, in
part). The lock-authority handover and the departure notice are named, empty hooks for B3. Still
open: the other six cut-at scenarios, the settings' snapshot route, and the app (A1–A3).

*2026-10-13 (app):* The app side of manual evacuation is in: `AppStore` is the evacuation delegate
(`AppStore+Evacuation.swift`), the bulk hand-off (`transferableSessions`, `moveSessionsToPeer`) runs
on `node.evacuationPlan` / `node.evacuate`, `EvacuationSheet` replaces the deleted `HandoffSheet`
(plan preview with per-row refuge, stranded reasons, live outcomes, Cancel, summary) behind
**Evacuate this Mac…** in Settings ▸ Hydrangea ▸ Peers and the Window menu, and the `.evacuation`
event arm writes the mesh log and network activity. B1 stays *in progress*, not done: the
`evacuation_reason` provenance column, the menu-bar extra's item, "Send to another Mac…" for a
multi-selection (`RootView`), the `MESH_TRANSFER.md` line, the fake-mesh UI test, nucleicd (A3),
the Windows broker emitter and the hardware exit test are open. Same day, for B4: the app
implements the automatic-failover activation port on GRDB (one-transaction compare-and-set on the
session owner fence) and the per-project "Automatic failover" toggle (default off) that installs
the monitor; see [AGENT_RESUSCITATION](../../docs/AGENT_RESUSCITATION.md).

**B2 Live moves v1: step-boundary handoff.** The source pauses at the next step. The 2PC carries
the checkpoint (an additive `TransferOffer` context) plus the uncommitted worktree. The destination
calls `resume(at:)`, so the same turn continues with no re-prompt. Pending approvals travel with
the session instead of being re-asked. `.notQuiescent` is lifted for backends with the step
capability. Used by manual moves, evacuation (replacing E3's interrupt+prompt) and, later,
rebalance. Drill: a move during a long tool-using turn, with output that matches the same turn
left in place.

*2026-10-13 (landed, behind the step-boundary flags; real-CLI e2e pending):* The port is
`HydrangeaStepHandoffDelegate` (`HydrangeaNode/HydrangeaNodeTransferStepHandoff.swift`), an
optional `Delegates.stepHandoff`. When it is unset, the node looks for the port on the transfer
payload delegate, which is where the app implements it (`AppStore+Transfer.swift`). Its methods
are `pauseForHandoff`, `continueAfterHandoff` and `stepHandoffPayloadDestination`.

A move goes through these steps in order:
1. **Lease.** The engine takes the source lease with `TransferSourceLeaseRequest.stepHandoff`
   set. `TransferClassifier` lifts `.notQuiescent` only when `stepHandoffRequested` and the
   host-reported `supportsStepBoundaries` are both true. A plain move of a mid-turn session still
   rejects, and without a pause hook the lease is never asked to lift.
2. **Pause.** Inside the N2 hook, with the lease held, the session's controller runs
   `pauseAtNextStep`. It waits for the run to close and commits the worktree the pause left. It
   stamps the turn index, the pending approvals and `HEAD` into the checkpoint, and keeps those
   approvals from being denied as orphans.
3. **Offer and payload.** The checkpoint rides on `TransferOffer.stepCheckpoint`. Claude's native
   transcript travels in its existing item. Codex adds a `codex-step-rollout` opaque item: the
   rollout cut to `byteLength`, placed at `<CODEX_HOME>/<relativePath>` by the destination host
   and never by the app's payload policy.
4. **Activation and resume.** After a live commit activates the arrival, the node's payload
   wrapper hands the host a `.arrived` continuation. The controller then runs
   `resume(at:spec:)`, shows carried approvals under their own IDs and folds the continued run's
   matching request into them. An answer given early is held and forwarded once.

Failure handling:
- A checkpoint the backend refuses (`StepResumeError`, or step boundaries off on the
  destination) leaves the session waiting for the user, and a chat note and an activity-feed
  entry explain why.
- A move that fails before the tombstone continues the turn on the source (`.restored`).
- A recovered "Activate anyway" arrival is never continued (`.heldForUser`;
  `TransferDestinationActivation.origin`).

Evacuation asks for step handoffs by default (`TransferRequest.stepHandoff` defaults to true with
an evacuation context). The app's evacuation candidates must still report the two eligibility
facts before the planner stops stranding mid-turn sessions.

Drill: `mid-turn-move` runs on the node with the fake backend. It moves an eight-step turn at
step 3 and passes. The refuge's transcript equals the unmoved turn's, each tool call runs exactly
once, there is one owner throughout, and only the refuge's backend runs after the handoff. Open:
the real-CLI Darwin end-to-end that turns the `stepBoundaries` flags on, rebalance's use of the
handoff, and the evacuation delegate's two facts.

**B3 Evacuation E4.** Automatic triggers (lid closed on battery, low battery, shutdown), the sleep
bridge, runner SIGTERM, the departure notice and the lock-authority handover. Default policy
follows the spec (`auto=off`) until dogfooded.

*2026-10-13 (landed in the SDK).* `HydrangeaEvacuationTriggers` is R4's table as a pure function
over the host condition (Imminent: announced shutdown, restart, logout or termination, lid closed
on battery in either order, battery at 10 % or 10 minutes, UPS; Soon: battery at 20 %, thermal
critical; Advisory: AC lost, thermal serious, Low Power Mode, costly network, low disk), with the
spec's hysteresis (a battery row re-arms five points above its threshold, on AC, or when the lid
opens). The node feeds it every condition; with `Configuration.evacuation.auto` on, a row that
fires at Soon or Imminent runs the sweep at that urgency, publishes the departure notice
(`departing` on presence at once, held while the trigger stands) and, for a closed lid or an
announced sleep, holds the R10 bridge: a power assertion for at most `bridgeSeconds`, ended by
thermal `serious`, critical battery or the budget (the port is the host's; macOS has
`DarwinPowerAssertion`, drills take a simulated lease; `pmset` is never called). No move starts in
the last three seconds of an OS deadline. `HydrangeaNode.evacuateForTermination` is the runner's
SIGTERM path (`nucleicd` calls it through `AppStore`). The lock-authority handover needed no new
verb: the departing authority refuses new grants and publishes its final head, and the one
deterministic successor (lowest eligible host ID) drops the departed host from its §17.3 roster
and claims `authorityChanged(gen+1)` at once; the cooperative verb that would name the refuge that
received the sessions is a follow-up under SHARDING §17.5. Drills: `battery-drain`,
`lid-then-unplug`, `os-shutdown` and `runner-sigterm` pass on the node runner, and
`battery-lies` now starts its evacuation at Soon and promotes only what it left behind. Not done:
mid-turn winding down (B2/R7), the R9 budget, `unplug-then-lid`, `bag-overheats`,
`authority-leaves` and `office-outage` as scenario files, and the drill mesh.

*2026-10-13 (wave 7).* (1) A host whose own presence card says `departing` (or that is about to
publish it) refuses every inbound offer with the additive reject reason `departing` (R8).
`HydrangeaTransferEngine.receiveOffer(_:from:localHostDeparting:)` answers before taking any claim
or lease; `HydrangeaNode.receiveTransferOffer` supplies the flag from its local card. The reason
rides the existing `TransferReject.reason` string, so no fixture bytes changed (the full ABI
corpus tests pass unchanged) and an older source reads it as an unknown raw reason; the sweep
treats it as a destination refusal and tries the next refuge. (2) The app's "Automatic
evacuation" toggle (Project Settings, beside Automatic failover) is one switch per Mac, because
`HydrangeaEvacuationPolicy` is the node's, not a project's. It persists in `UserDefaults`
(`nucleic.evacuation.auto`, default off), flows into `Configuration.evacuation` at node
construction (`AppStore.hydrangeaEvacuationPolicy()`), and applies to a running node through
`setAutomaticEvacuation`. Thresholds still have no UI. (3) Verified on Darwin (macOS VM, same
day, after the first pass): the root `swift build --build-tests`, `NUCLEIC_CHANNEL=dev swift build
--product nucleic-local` and `swift build --product nucleicd` all complete; the iOS simulator
build succeeds; `EvacuationPolicySettingTests` needed two test-only compile fixes (`@MainActor`
on the suite, `directPathEnabled:` on `TransportSelection`) and then passes with
`StepBoundaryFlagTests`, `RegisteredToolListGoldenTests` and the Orchestra suites. `nucleicd`
builds on Darwin only: on Linux the scratch container has no `sqlite3.h` (GRDB) and no disk for
`libsqlite3-dev`.

**B4 Failover control plane** ([AGENT_RESUSCITATION](../../docs/AGENT_RESUSCITATION.md) §10).

*2026-10-12:* General tier landed in `HydrangeaNode`: relay-gated 3 s standby debounce / 45 s
fallback, deterministic jittered election, and automatic reconstruction under an atomic owner
CAS activation port. The real monitor replaces the drill's general-tier reference. Automatic
failover remains opt-in per project; B6 revisits the default. App adoption must implement the new
activation port (done 2026-10-13, above). The native-resume ship gate remains open.

*2026-10-13:* Low-latency tier landed in the same monitor. It reuses the wire's `.ping`/`.pong`
at 100 ms on LAN connections (no new frame); a path qualifies after a sustained 60 s window with
p99 RTT ≤ 5 ms, jitter ≤ 1 ms and both ends `powerSource == ac`; three silent slots (300 ms) on a
qualified path elect and reconstruct at once. `lan-blip-false-positive` and
`sub-second-path-takeover` pass with the real monitor (promotion 300 ms after the crash on virtual
time). **Thresholds are proposed defaults pending the F4 LAN measurements**
(`Configuration.subSecondDetection`). Not done: the native-resume ship gate is open (the app
activation port landed 2026-10-13, above).

*2026-10-13 (wave 7, wired live).* `HydrangeaPeerRuntimeFactory.live` calls
`PeerClient.setPathHeartbeat` (`HydrangeaClientRuntime.swift`) with a `PathHeartbeatConfig` over
the transport manager's hub at `subSecondDetection.heartbeatMilliseconds`; the call site is
`startCommittedClient` (`HydrangeaClientLifecycle.swift`). `PeerClient` probes LAN connections only.
`installResuscitationMonitor` now defaults `pathSamples` to `HydrangeaNodePathSampleSource`, which
resolves the committed server's hub on each drain and builds a `HydrangeaMeshPathSampleSource`
over it and the presence cards' `powerSource`. `HydrangeaLivePathWiringTests` feeds fake pong
timing into the node's hub and shows a 61 s clean window arrives as a qualified path (and a peer on
battery does not). Darwin verification: the `hydrangea/` package builds with tests and the
`LivePathWiring|SubSecond|Resuscitat|Transfer|Departing|HostSensing` filter passes (the four live
path tests included); the Linux per-target suites (all twelve targets) pass.
Finish item 2's ship tail; build item 3 (detection and election in `HydrangeaNode` on the injected
clock) and item 4 (automatic failover). Then the detection tiers:
- *General:* about 2–5 s, combining relay presence with loss of the direct path, under the
  per-session owner-generation fence.
- *Low-latency:* sub-second heartbeats (e.g. every 100 ms with a few misses tolerated) on direct
  LAN or wired paths. A path qualifies only after sustained measured RTT and jitter under
  thresholds set from F4, with both ends on AC.

A false positive is handled by the fence: the returning original self-tombstones and discards its
post-claim output (AGENT_RESUSCITATION decision 7).

A dying gasp (a departing host's last presence signal) is surveyed, not built: [AGENT_RESUSCITATION §13](../../docs/AGENT_RESUSCITATION.md).

**B5 Live state streaming.** Move LiveProjectConvergence into the SDK and finish its phases 2–5.
Phase 5's per-chat worktree lanes are the standby's live copy, and leases (C5) use them too.
Stream transcript mirrors and step checkpoints to the standby continuously instead of on the 90 s
reconcile tick.

*2026-10-14 (wave 1 landed, uncommitted;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §7](HYDRANGEA_CONVERGENCE_B5_PLAN.md#wave-1)).* Live project
convergence now runs in the node.
- The follower moved into a new `HydrangeaConvergence` target. The node's `Delegates.convergence`
  replaces the app's 2 s loop.
- Root and session-worktree edits trigger a capture: FSEvents on a Mac, inotify on Linux, 150 ms
  quiet, 1 s at most, one capture per 2 s.
- The node's "Standby Mac" publishes `RunnerPresence.standbyCoverage`.
  `HydrangeaStandbyEvidence` turns covering peers into B4 election members. A covered session fails
  over after the 3 s standby debounce, not the 45 s fallback.
- With the owner's approval, the lane wire landed as a reviewed exception to the v2 freeze:
  `laneFollow`, `laneAck`, `laneFrame`, `canFollowLanes` and `SessionSummary.standbyDeviceID`. Both
  corpora went from 264 to 270 files. The wire is dormant: no host sets `canFollowLanes`.
- Until lanes exist, coverage means a complete mirror and checkpoints. The lane stream itself
  (C2, C3, M1, N1, N2) is waves 2–3.

*2026-10-14 (wave 2 landed, uncommitted;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §7](HYDRANGEA_CONVERGENCE_B5_PLAN.md#wave-2)).* The phase-3 op
stream and lane serving are live in the node.
- `HydrangeaConvergence` gained the sealed per-file op stream: a capturer with a shadow and D24
  chunking (an 8 MiB file edited at one offset re-sends at most 2 chunks), a 4,096-op / 64 MiB ring,
  a publisher that sends each follower only the chunks it lacks, and a follower replica with an LRU
  chunk cache. Short gaps resume from the cursor; long ones, a new epoch or drift at a fence reset
  from an in-band listing that rewrites only differing paths. No shard-store stream kind was added.
- M1: the node serves `laneFollow` only to the session's designated standby or a C5 lease holder,
  over a direct path with control scope. Frames go out on each watcher batch (or 2 s scan), a step
  fence at every `noteStepCheckpoint`/`noteSessionSettled`, and a keepalive after 5 s idle. The
  standby follows every peer session its ledger offers. The node's Welcome now advertises
  `canFollowLanes` whenever the host supplies a convergence delegate; no vector changed.
- Wave 2 lanes are plain directories under `<durabilityStoreRoot>/convergence/lanes/`; making them
  git worktrees, transcript and native-file streaming, and promotion from a lane are wave 3.
- Drill `standby-has-live-lane` passes on virtual time: safety on the node runner, and on the lane
  fake mesh every step outside a partition is live within 1 s, each heal resumes within 3 s (the
  first by cursor, the second by reset), and the 8 MiB rewrite sends at most 2 chunks.

*2026-10-14 (wave 3 landed, uncommitted;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §7](HYDRANGEA_CONVERGENCE_B5_PLAN.md#wave-3)).* A standby's lane
is now a promotable copy of the session.
- A followed session lane becomes a real git worktree of the standby's own checkout once its base is
  there: attached with `--no-checkout` (git never writes a lane file), HEAD detached and following
  the lane's base. An undo journal holds every path's pre-image since the last accepted checkpoint.
- The standby stream carries the transcript (into the mirror, which the 90 s coordinator now skips
  for streamed sessions) and the native resume file's bytes. A fence is accepted only once its ops,
  native bytes and transcript seq are all held. Lanes seal under the newest key generation, and a
  follower opens each frame under the generation it names.
- Coverage now means the lane finished a reset. The owner stamps `SessionSummary.standbyDeviceID`
  (its Standby Mac, nil otherwise, so summaries without one are byte-identical).
- Promotion: `node.promoteSessionLane` freezes the lane, rolls it back to the checkpoint when the
  backend resumes from one, moves it to the session's worktree path, and attaches the branch (a
  diverged tip parked as phase 1 parks one); an abort puts everything back. The app's resuscitation
  tries it before the shard restore.
- A materialized checkout can follow its root source's root lane, backing up local versions it
  replaces; it is behind a delegate opt-in that the app leaves off. Phase 4's implicit locks (L1)
  are not built.
- Owner decision: a 2 s cut on a qualifying sub-second path is a failover. The drill keeps the wired
  path out, B4's miss tolerance is unchanged, and B6 adds a second-path confirmation before
  promotion. `standby-has-live-lane` is judged by the new `standbyLive` and `standbyCoverage` terms.

*2026-10-14 (wave 4's B6-facing slice landed, uncommitted;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §7](HYDRANGEA_CONVERGENCE_B5_PLAN.md#wave-4-the-app-macos-vm)).*
What B6 promotes from is now in place.
- Lanes live beside the worktrees, at `<worktreeBase>/.lanes/<session>`, so promotion is a rename.
  No app sweeper deletes unknown worktree directories; `WorktreeManager.reconcile` skips `.lanes/`.
- Transcripts reach the standby within a 50 ms window of an append: a synchronous tap on the
  server's event fan-out, which costs a set lookup for any session no standby streams.
- A head another writer pushes follows its project at once; the 2 s poll is the floor. The eager
  head offer needed no code: a local head is already broadcast at once to every connected client.
- The app streams Claude's native JSONL. A Codex checkpoint's rollout length now gates its fence
  and cuts the placed copy.
- Drills: `promotion-from-lane`, `-claude` and `-subsecond`, with `promotedFromLane`,
  `withinMilliseconds` and the workload `standby`. The designated standby is promoted (34 s after
  the crash, the relay's 30 s ping linger plus the 3 s standby debounce; 0.3 s on the wired path),
  and adopts its lane rolled back to step 4 (Codex) or at its tip (Claude).
- Still open after wave 4: L1, root lanes in the app, rolling checkpoints from the controller, the
  picker UI, iOS/smoke, and the phase-6 document.

*2026-10-16 (wave 5, uncommitted;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §7](HYDRANGEA_CONVERGENCE_B5_PLAN.md)).* L1, root lanes and
rolling checkpoints are in. Phase 1's applied marker moves with the root lane (a pin older than the
lane's state is skipped, not replayed), so the app follows root lanes (kill switch
`nucleic.convergence.rootLanes`). Implicit device-user path locks gate what a root lane streams,
over the existing lock vocabulary and `laneAck` (no new wire kind), behind
`nucleic.convergence.implicitLocks`, off. Step fences follow `stepCompleted` in the transcript the
owner already streams, so no controller hook. Still open: the Standby Mac picker, iOS/smoke, the
phase-6 document and the parked-edit status surface. Darwin: not run (VMs disabled); CI runs the
app suites.

*2026-10-16 (parked-edit node API, uncommitted;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §10](HYDRANGEA_CONVERGENCE_B5_PLAN.md)).* The node now owns the
truth the parked-edit panel needed: `HydrangeaNode.parkedEdits()`, `retryParkedEdits(namespace:)`
and `discardParkedEdit(namespace:path:)`, and an aside copy is removed once its lock is granted.
Discard re-seats the file to the lane's version, or changes nothing when that version cannot be
rebuilt. The app's provider reads the node, so Retry and Discard are on (Discard asks first). No
new wire kind; both corpora are unchanged. The Lock-files switch stays off by default. Darwin: not
run (VMs disabled); CI runs the app suites.

*2026-10-21 (one watcher per root, committed in `3760c9850`;
[HYDRANGEA_CONVERGENCE_B5_PLAN.md §12](HYDRANGEA_CONVERGENCE_B5_PLAN.md)).* This fixes Canary 0.10.1
(1019)'s 53 FSEvents threads. Every project root, worktree and lane watch now goes through one
`HydrangeaTreeWatchRegistry`:
- One stream per distinct root, with nested roots served by prefix and adopted by a broader root.
- One delivery queue, and one inotify reader thread on Linux.
- `.git` and nested watches filtered before buffering; coalesced per subscriber, with the stat
  after the 50 ms window.
- A bounded buffer: an overflow is one `.rescan` burst.
- One `git check-ignore --stdin -z` per root at a time.
- FSEvents without `NoDefer` or `UseCFTypes`, with the root's `.git` excluded in the kernel and
  `IgnoreSelf` off.

The app logs a `TREEWATCH` line with watcher, subscriber, buffered-path and burst counts. Consumers
see the same `HydrangeaTreeChange` semantics. No wire change: convergence 549/0, purity 180/8.

Results:
- Linux: 292 tests green in the convergence, host-sensing and node convergence/lane/standby/drill
  filters; `NucleicCore` builds.
- Darwin: the SDK and 34 focused tests are green, including a real-FSEvents test (1 stream for 21
  subscribers, a 10,000-file burst, longest queue call 7.6 ms, 0 `.git` events).
- Not run: the root `TreeWatchDiagnosticsTests`, blocked by an unrelated NucleicApp compile error
  (`HydrangeaLeaseDiagnostics` in `HydrangeaLeasesSection.swift`), and a Darwin re-measure after
  the last hot-path change.

**B6 Warm standby.** A standby is chosen per session by the scorer: an always-on or AC host that
holds the project, preferring a different failure domain and lower RTT. It holds the worktree lane,
transcript, latest checkpoint and a prepared workspace image, and keeps a pre-spawned backend
process where the adapter allows it. Promotion: compare-and-set claim of generation+1, then
`resume(at:)`. "Milliseconds" is measured and reported as the handoff time; time to first output
is bounded by the backend resume latency measured in F4.

*2026-10-15 (election, confirmation and lane promotion landed, uncommitted;
[HYDRANGEA_WARM_STANDBY_B6_PLAN.md](HYDRANGEA_WARM_STANDBY_B6_PLAN.md)).*
- **Election.** Every live session gets a standby whenever an always-on or AC peer can hold its
  project (per-project opt-out through the resuscitation opt-out). The owner's
  `HydrangeaStandbyElector` runs on each 2 s convergence pass. A peer qualifies on a live direct
  path, on steady power, holding the project and its lane key, and neither strained nor departing.
  The order is: the Standby Mac pin, then the incumbent, then another failure domain, lower RTT,
  always on, lower load, device ID. A standby that has published no coverage after 120 s is set
  aside for 10 min. The owner stamps the result on the summary, and the standby follows because
  the summary names it.
- **Second-path confirmation.** On a qualified path the winner asks the relay every 250 ms for
  1 s, and a relay absence promotes at once. Otherwise the silence must outlast the 3 s standby
  debounce. A 2 s wired cut no longer fails over (`wired-cut-needs-confirmation`). A crash whose
  relay socket lingers (the drill's power-loss model) now promotes about 3.3 s after the crash,
  not 0.3 s (`sub-second-path-takeover`, `promotion-from-lane-subsecond`). A process crash that
  closes its relay socket stays sub-second.
- **Promotion.** The resuscitator's `.lane` code source adopts the lane in place. It places the
  native file from the lane's verified copy, commits on activation and puts the lane back on
  failure. Claude keeps its tip until the F4 follow-up passes.
- **Drill.** `warm-standby-takeover` passes: the election picks refuge-2 (closer) over refuge-1,
  refuge-2 is promoted 3.3 s after the crash, the lane is adopted at step 4 through the
  resuscitator (0 ms on the node clock, about 27 ms wall), and safety holds.
- Automatic failover stays opt-in (`resuscitationPolicy.automaticProjectIDs`).
- **Open:** pre-spawned backend and prepared workspace image, the Standby Mac picker UI, a
  `processCrash` drill fault, B7's redo policy, and the real-hardware run.

*2026-10-16 (operator surfaces built, uncommitted;
[HYDRANGEA_WARM_STANDBY_B6_PLAN.md §8](HYDRANGEA_WARM_STANDBY_B6_PLAN.md)).*
- **Standby Mac picker.** Settings ▸ Hydrangea ▸ Devices ▸ Standby Mac: Automatic by default, the
  existing `standbyDeviceID` pin as the override, a list of the Macs that could stand by with the
  election's hard filters as sentences ("Not eligible now: is on battery"), who stands by for how
  many chats, and the projects left out of resuscitation. Pure `StandbyPickerModel`, tested.
- **`designatedBackup`.** The app's `automaticFailoverObservations` now passes the elected
  standby to the monitor (the evidence's covering answer, else the standby on the owner's last
  summary), closing the gap B6 recorded. B7's ask also has a chat card (§8.2).
- Darwin: not run (VMs disabled); the models and their tests pass on Linux.

*2026-10-18 (pre-spawn contract slice built, committed in 92eab9d5e0;
[HYDRANGEA_WARM_STANDBY_B6_PLAN.md §9](HYDRANGEA_WARM_STANDBY_B6_PLAN.md)).*
Both adapters implement the SDK warm-process contract. Codex holds after `thread/resume` and
before `turn/start`; Claude holds stream-json stdin/EOF and defaults off pending real-CLI
inertness. The elected-only policy owns one process per session, expires idle processes after a
configurable budget, invalidates changed material and refreshes credentials before claimed
promotion. App reuse follows the existing ownership CAS and second-path confirmation; B7 still
controls input. Production spawning is prerequisite-gated: the prepared-lane query reports
unstaged native material. Slice 2 stages at the final path under the standby lease, depending on
C5 P8 baseline adoption and continuous Codex rollout delivery. Cold goldens and drill/ABI/trace
corpora are untouched. Linux validation is in §9.5; Darwin and real two-Mac acceptance are open.

*2026-10-20 (slice 2 built, uncommitted; [HYDRANGEA_WARM_STANDBY_B6_PLAN.md §10](HYDRANGEA_WARM_STANDBY_B6_PLAN.md)).*
An elected standby stages the lane at the session's final path (`<worktree base>/<slug>`, the
host's new `standbyStaging`), adopting against the lane's last applied state so a differing local
file is parked, and stages the native file where the backend resumes it. The owner's lane now
streams host-run Codex rollouts continuously, and step fences wait for their bytes.
`preparedLaneMaterial` reports staged material with revision and workspace generation, so the
slice-1 policy prewarms for real (Codex by default; Claude behind its setting). Promotion adopts in
place with no rename; demotion sets the lane down; an arriving transfer makes it yield. On by
default (owner decision 2026-10-20, kill switch `nucleic.resuscitation.stageAtFinalPath`);
failover stays opt-in. No wire change; convergence 549/0, purity 180/8. Darwin and real two-Mac
acceptance are open.

*2026-10-20 (settle window built, uncommitted; B6 plan §10.9).* The prewarm policy now keeps a warm
process while its prepared material (lane cursor, native revision, workspace generation) changes,
and replaces it only after the new identity has held still for `settleInterval` (default 10 s),
while the host is still the elected standby. Promotion still needs an exact identity match, so a
stale one cold-launches. Teardown on demotion, opt-out, loss and idle expiry is unchanged. Linux
`swift test --filter Prewarm` green (14 tests); Darwin not run.

**B7 Redo policy.** Classify the interrupted step from its trace slice (C3): network access or
writes outside the worktree mean ask; anything else is re-run. Before C3 lands, any step whose tool
can reach the network is treated as "ask".

*2026-10-16 (built, uncommitted; [HYDRANGEA_WARM_STANDBY_B6_PLAN.md §7](HYDRANGEA_WARM_STANDBY_B6_PLAN.md)).*
- **Decision.** `HydrangeaRedoPolicy` (pure, `HydrangeaNode/Resuscitation/`) reads the steps after
  the lane's accepted checkpoint through `node.trace` (N5) and C3's `HydrangeaTraceRedoPolicy`.
  Re-run, or ask with `networkReach`, `outsideWorktreeWrite` (git-dir writes too, by default),
  `credentialRead` or `traceUnavailable`. No trace, no data for the step, or unknown evidence for
  a step that can act asks. `Configuration.redoPolicy`, encoded only when not default.
- **Path.** `HydrangeaLaneRestore.checkpoint` (additive) carries the cut; the resuscitator decides
  after activation and hands the result to `HydrangeaResuscitationRedoDelegate`. Re-run is A5's
  `resumeAfterHandoff`; ask is `pendingResuscitationRedos` under Settings ▸ Remote ▸ Interrupted
  steps, a chat note and the blocked cue.
- **Drills.** `takeover-redo-clean` re-runs, `takeover-redo-asks` asks (network reach), both on
  the lane fake mesh with a fake trace source. `processCrash` (additive fault and capability):
  `process-crash-takeover` promotes in 0.3 s against `sub-second-path-takeover`'s 3.3 s.
- No wire kinds or ABI change: convergence 549/0. Linux: filtered 297/297, HydrangeaNodeTests
  697/697. Darwin not run (VMs disabled), left to CI.
- **Open:** the trace tail on the lane (real standbys hold only sealed segments, so interrupted
  tool steps ask), B5's rolling checkpoints in the app (until then a takeover has nothing to
  re-run from), a chat card for the question, C3 open point 5.

**B8 Phone copy cache.** New capability `canCacheHydrangea`; a phone-profile cache that is opt-in
and capped at about 2 GiB, by recency. Not counted toward R; the restore planner uses it as a
last-resort source. Needs SDK Phase 12 (iOS consuming the SDK) and an iOS `xcodebuild`.

**B9 Session worktree mirrors on every holder.** *Planned 2026-11-01. W0 landed 2026-11-02 (748c70cbb); W1 landed 2026-11-03 (9a26a29fc), dark by default; W2 partly landed 2026-11-04 (47fedd206); W3 largely landed 2026-11-05 (5618f38a5), switch default off; the rest of W2 and the rest of W3 planned; W4 T1-T6 landed in code 2026-11-08 (`bd712de21d` to `6b5c1c54e`), acceptance (the owner-run two-Mac drill) pending. Owner, 2026-11-10: the mirrors switch defaults on only after that drill passes; the owner runs it on 1040, and the default flips in the following build if it passes.*

```
B9 Session worktree mirrors | L | W0, W1 landed (W1 2026-11-03, 9a26a29fc, dark by default); W2 partly landed 2026-11-04 (47fedd206); W3 largely landed 2026-11-05 (5618f38a5), switch default off; the rest of W2 and the rest of W3 planned; W4 T1-T6 landed in code 2026-11-08 (bd712de21d..6b5c1c54e), acceptance (owner-run two-Mac drill) pending, after which the switch defaults on in the following build (owner, 2026-11-10); planned 2026-11-01, ~21 eng-days (HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md).
Owner decision 2026-11-01: every Mac holding a project keeps a live copy of every live session worktree at <project>/.nucleic/worktrees/<slug>.
How: a `mirror` follow role on B5 session lanes; owners serve it to paired direct Macs holding the project and key; followers enumerate from the resuscitation ledger.
Roles: the owner writes; the B6 standby stays the one promotable copy; mirrors are never promoted or counted as coverage.
A mirror is a locked, detached, registered worktree at the final path; tree ops only (no transcript, native file or checkpoints); local edits backed up, then overwritten.
Wire: raw role value `mirror` plus the additive `canServeLaneMirrors` bit; no new kind or live view; protocol-abi 541/541 byte-identical.
Budgets (proposed): <=32 mirror lanes per Mac, <=4 per session and <=64 per owner, a 32/128 MiB admission ceiling under the standby's, seeded first resets, drift sweep, mass-omission rule.
Flags: nucleic.convergence.sessionMirrors (default off until the two-Mac drill passes, then ON in the following build; owner 2026-11-10); resuscitation opt-out reused; root-lane destructive pause unchanged.
Waves: W0 miss visibility 1 d (landed 2026-11-02, 748c70cbb), W1 core 7 d (landed 2026-11-03, 9a26a29fc; dark by default), W2 cost and safety 5.5 d (partly landed 2026-11-04, 47fedd206: seeded first reset, cross-lane chunk references, disk and strain pause; the default-on prerequisites for mirrors are met), W3 app and surfaces 4 d (largely landed 2026-11-05, 5618f38a5: the switch `nucleic.convergence.sessionMirrors`, default off, final-path placement with locks, one removal path, sweeper awareness, a Mesh Viewer Mirrors section), W4 adoption and Darwin acceptance 3.5 d.
W2 remaining: drift sweep with the stat record, mirror mass-omission rule, owner-side empty-listing guard, the `LaneFileSystem` seam with the fault-injection suite, footprint fields.
W3 enable: `defaults write xyz.blakeslee.nucleic.desktop.canary nucleic.convergence.sessionMirrors -bool true` or the Settings toggle (Hydrangea, "Mirror other Macs' live session worktrees"); followers start on their next connection.
W3 remaining: sidebar "Mirrored here" row, tombstone `worktreePath` clearing, a Network activity flow kind, the owner serving settled sessions once; then W4.
W4 status (2026-11-08): T1-T6 landed in code (state dir unification, `laneRoleSwitch` wire plus `canSwitchLaneRoles`, transfer adoption, tombstone adoption, former-owner backup hold and review, `scripts/drills/mirror-drill.sh`); the sidebar row, tombstone `worktreePath` clearing, Network activity kind and settled-session serving above landed with them. Acceptance = the owner-run two-Mac drill, pending. See the 2026-11-08 entry in Hardening and incidents.
Open: 12 owner decisions with defaults. The tracker's former B9 ("Drills for B2–B8") row was renumbered B10 on 2026-11-01.
```

The owner reported on 2026-10-31 that a file modified in atlas's ivy session was not reflected on octopus.
Scouts found that session worktree content streams live only to the one elected standby (the
`HydrangeaNodeLanes` serving rule; B5's "standby's live copy"), so every other Mac holding the project
has nothing to show. B9 supersedes the "checked out on demand" clause of the 2026-10-03
LiveProjectConvergence decision. B6's standby stays the one promotable copy; mirrors are never promoted
and never count as coverage. W0 (standby and mirror miss visibility) is the recommended first slice:
a session with no standby produces no log line today (`HydrangeaNodeConvergence.swift:591-597` logs
only changes, election misses are diagnostic only, and `HydrangeaNodeLanes.open()` fails silently for
a missing lane key at `:2596-2599`), so W0 also explains the ivy case. Design:
`hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md`.

**B10 Drills** for B2–B9, continuous.

---

## Track C: Workspaces and tracing (second priority; C2 can start now)

| Item | Size | Status |
|---|---|---|
| C1 Workspace engines into the SDK | XL | in progress (plan APPROVED 2026-10-14; W1 model and W2 word gate landed; W4 and D1 container seams landed; W5/D2 shed and reshape steps built 2026-10-15, uncommitted, SDK leg green, Darwin unverified (VM cap); the manager and engine now name no app type, so the W5/D2 moves are renames; real-container e2e an owner step; D3 VM seams and M1 in progress; 2026-10-16: D5 built in two halves (the WorkspaceHost, then the exec adapter in the new HydrangeaWorkspaceRuntime target), uncommitted, Linux green, Darwin not run (VMs disabled); W3 and D4 in the same wave, L3 and M2 alongside, see their rows; D6's gate, VM-readout and `.vm` half built 2026-10-16, uncommitted, Linux green, Darwin not run, the other `AppStore` sites remain; K2 (rung 2: crun host-kernel engine + host gate transport) built 2026-10-16, uncommitted, Linux green incl. a real crun lifecycle, no QEMU boot; L2 (rung 1: the vendored `LinuxContainer` over a cloud-hypervisor `VirtualMachineManager`) built 2026-10-16, uncommitted, Linux green against a fake cloud-hypervisor plus real virtiofsd, the real cloud-hypervisor run only to its no-KVM exit, a KVM boot an owner step; 2026-10-17: the W5 move built, committed in 7dc79d26f (manager → `HydrangeaWorkspaces`, engine → new `HydrangeaWorkspacesDarwin`), Darwin root build and container suites green (only the known failure), Linux green; 2026-10-18: D6's lifecycle half (reconcile/teardown/relocation/reclaim/prefetch/environment profile/inventory/`.pin` through `WorkspaceHost`) and X1's `WorkspaceControlPlane` and single gate transport built, committed in 2e582ec21 (lifecycle half, control plane, gate transport) and 92eab9d5e0 (Control/VM half, X1 retirements), Linux green, Darwin SDK green, root Darwin test run owed (a sibling's test file blocks the bundle); D6 Control buttons/readouts and VM operations now route through the host; X1 uses the portable manager on Linux and retires two zero-caller declarations; validation recorded in the dated note and C1 plan; 2026-10-19: D6's remaining integrations built, uncommitted (`.vm` through the host from `NucleicRuntimeHost`, M3 routing entry, the A5 gate-records seam, `hydrangead`'s host lifecycle over its rung-2 engine) and X1's Darwin framing/timeout forwarders deleted; Linux green, Darwin root run owed (P11b's in-flight plugin move); 2026-10-20: D4 host-data groundwork built, uncommitted (`VMEngineSettings` and `VMGuestBranding` SDK ports, the app's values, the generic engine files' settings reads through the engine configuration); the D4 and M3 moves re-planned as one slice that needs an iterative Darwin loop (C1 plan §2.3.3); 2026-10-20: E1 built, uncommitted (the engine observation sink and ingest port, the exec/stop hooks in the Darwin, host-kernel, microVM and macOS VM engines, the app's install; Linux green, Darwin not run; the gate-derived app taps stay), see the dated note; 2026-10-23 to 2026-10-25: the D4+M3 move done, committed in b083c061a, 0193ea591, 6c538403c, cc7dda657, 158530712, 71c795c8a, 7dd31b447 and 67a4ee704 (C1 plan §2.3.3, as built): the Virtualization engine is `VZWorkspaceEngine` in `HydrangeaWorkspacesDarwin` (`VM/` and `MacOSBase/`, the base pipeline with it), every product value is host-supplied through its configuration, and the app keeps aliases; the guest agent is `HydrangeaVMAgent` (`xyz.blakeslee.hydrangea.vmagent`) under provisioning recipe 21, older clones are re-cut, and the ES extension ID `xyz.blakeslee.hydrangea.vmagent.es` is reserved for C4; the `NucleicMDM` shim is retired; purity is 180 / 8 with 0 workspace-root hits, convergence 549/0; Darwin native filter F passed 561 tests, all four products build; steps 2a–5 were first reported from a stale default-build-system test bundle and re-validated natively (559 tests); left: the process-handle twins and the manager's VM half, E1's Darwin acceptance and tap retirement, A5's ingest, W2b, K1, N1–N3, and the owner steps (a UAMDM base build under recipe 21, with the SystemExtensions pre-approval payload still deferred to C4, and a `mac_vm_computer` clone screenshot on a physical Mac)) |
| C2 Kernel gate G3 | M | in progress |
| C3 Trace model | L | in progress (T1–T3, N1–N6, A1, A2 landed 2026-10-14, N2–N4 committed; A4 viewer built 2026-10-14, awaiting acceptance on a seeded session; G1 vminitd patch #22 built 2026-10-15, unpublished; trace tail on the lane (B5 × C3) and the remote shell view on the tail built 2026-10-16; A6 session-scoped broker reads built 2026-10-19 (committed in 92eab9d5e0; Darwin tests left to CI); A3 gate roots/credential rules built and tested 2026-10-20 (real-container acceptance and the engine's agent-pid call open); A5's pre-publish half built 2026-10-21, committed in 6322bef16 (the gate coordinator subscribes to guest records and keeps a per-container binding table; Linux green, Darwin not run; capture stays off until the `-nucleic7` publish); open: A5 DNS wiring (waits on the `-nucleic7` publish, then the real-container acceptance); recording stays off by default, now gated on the viewer's acceptance) |
| C4 Coverage of every host type | L | in progress (macOS guest ES host side built 2026-10-24, committed in 821070a8c; C3 plan §6: the pinned `es-events` wire and corpus `fixtures/vm-guest-es/v1`, the runtime capability check with named `es:*` gates, the mapper and pump, and the app wiring behind `#if os(macOS)`; a macOS VM now records a truthful `shellOnly` environment with gate `es:absent` on shipping builds; Linux green, Darwin two consecutive full `make test` runs pass; deferred to D4+M3 (Brief F): the real source through the moved agent client, `kernelReports` when ES is active, the profile coverage, the extension target and the UAMDM payload; the other host types are unchanged). macOS VM guests: the ES client's extension ID is `xyz.blakeslee.hydrangea.vmagent.es` (suggested segment; bundle-ID decision 2026-10-21, see the decisions table). The entitlement request names it, because the submitted `xyz.blakeslee.nucleic.desktop.*` wildcard does not cover it; no host-app ES client is planned. ES gating (owner, 2026-10-21): the grant gates only the macOS guest's ES facets, the slice is built behind a runtime capability check with a fake ES feed, and only the real-guest acceptance waits for the grant, which is not blocking |
| C5 Cross-host workspace leases | L, then XL | in progress (plan [HYDRANGEA_LEASES_C5_PLAN.md](HYDRANGEA_LEASES_C5_PLAN.md), carriage and phase-2 scope decided 2026-10-16; P1 wire vocabulary, P2 lease model and P3 grantor service with the node client built 2026-10-16, uncommitted, Linux green, Darwin not run; P4 borrower wiring (relay presence probe, summary re-stamp, `.lease` lane role, ack batching, reconnect and restart on the wire) built 2026-10-17, committed in 05992e114, Linux green, Darwin not run; P5 lanes both ways (the grantor follows the session lane and serves the write-back lane, the exit held for the owner's applied cursor, the host's presence probe source) built 2026-10-18, committed in d58292093, Linux green, Darwin not run; P6 runtime bridges, checkout mounts, completion notes and P7 placement built 2026-10-18, committed in 92eab9d5e0, Linux SDK build and 336 tests green, root type-check deferred to the integrated verifier; P8 first half (adopt-as-baseline `LaneReplica` option, write-back conflict parking with lease provenance on B5 §10's surface, prepared checkout acquired before the first command) built 2026-10-19, uncommitted, Linux green, Darwin not run; P9 (the causal stamp closing the cross-connection reorder race, fenced-lease adoption, the completion note for parked write-back, four lease drills) and P10's borrower composition (node placement over the peers, the platform tools' leased-exec router, parked-edit provenance rows) built 2026-10-20, uncommitted, Linux green, Darwin not run; a guest write replaced by a forward op before the owner follows the write-back lane is kept and parked (plan §8.17, 2026-10-20, uncommitted, Linux green); trace rings (the grantor's bounded ring with an explicit loss marker, the owner's fenced ingest, the undelivered trace returned to B7's redo on adoption; plan §8.18, 2026-10-20, uncommitted, Linux green); the byte-stream port (`ProcessHandle` stdout/stderr as raw chunks and a byte-exact stdin writer with the line API kept as an adapter, the grantor's and borrower's pumps byte-exact, stdin lost to a dropped connection sent again from the grantor's reported position; plan §8.19, 2026-10-20, uncommitted, Linux green); P11 run-lease core and endpoint/approval/event tunnel built 2026-10-21, committed in dbbcff7b4 (plan §8.21, Linux build and focused tests green); the app's lease items (per-class Lend and Borrow settings, off by default, the grantor's spec resolver and `Delegates.workspaceLeases`, `mac_vm_exec`/`linux_vm_exec` through the leased router, the grantor's gate tap feeding the lease trace ring, the Mesh Viewer's lease rows, and corpus vectors for the three late additive keys; plan §8.20, 2026-10-21, committed in dbbcff7b4, Linux green, Darwin not run); the 2026-10-24 wave, committed on dev (plan §8.22): the borrower's per-project setting in 3ec554ae6 (owner decision 2026-10-23: keep both checks, so the resuscitation opt-out still implies no borrowing), `servedLeases()` on the grantor in 6da523d63, launcher-observed shell-only trace evidence for leased VM guests plus the lease tap's coverage fix in 72be88006, and run-capable host provisioning in 5e1912b94 (a `hydrangead` `leases` stanza; owner decision 2026-10-23: daemon opt-in only, the app grantor never serves runs, no app UI), which closes the §8.16/§8.20 open items; Darwin: two consecutive full `make test` runs pass; remaining: the VM Monitor rows and spill note, per-peer `canServeWorkspaceLeases`, and the guest-agent feed and kernel facets for VM leases, which wait for D4+M3) |
| C6 Research: bespoke process checkpoints | research | todo |

**C1 Workspace engines into the SDK.**
- `HydrangeaWorkspaces`: the portable model (classes, profile, spec, exec, lease, policy), kept
  Foundation-only under the [§10.9 purity gate](HYDRANGEA_SDK_DESIGN.md#109-hydrangea-purity-gate).
- `HydrangeaWorkspacesDarwin`: `ContainerEngine`/`SandboxEngine`/`ContainerManager` on the vendored
  Containerization, and `MacVMEngine` on Virtualization.
- `HydrangeaWorkspacesWindows`: the wslc engine, plus the new Hyper-V utility VM.
- `HydrangeaWorkspacesLinux`: new KVM microVMs (cloud-hypervisor or Firecracker) booting the
  hydrangeaOS kernel and `vminitd`.
- Untangle all of them from `AppStore`.

*2026-10-14 (plan APPROVED; W1 and W2 landed, uncommitted).* Plan:
[HYDRANGEA_WORKSPACES_C1_PLAN.md](HYDRANGEA_WORKSPACES_C1_PLAN.md).

The owner decided all eight §9 items:
- Linux microVMs use cloud-hypervisor.
- The gate kernel publishes as `hydrangeaos-kernel`, with `nucleic-kernel` kept as an alias until
  the pins bump.
- The C# broker owns HCS (`hcs.*`/`vm.*`/`gate.*`, `vminitd` gRPC over hvsocket).
- The `nucleic` brand stem covers the new SDK workspace roots.
- `linuxVM` is exec-only on Linux hosts.
- `hydrangead` may start after D5 + L3, shell-only until L2.

Two decisions widen C1:
- The macOS base-image (MDM) pipeline moves into the SDK. It is built from host-supplied
  `MacOSBaseImageBranding` and a `MacOSBaseImageHostPort`, and a golden corpus keeps Nucleic's
  generated inputs byte-identical (slices M1–M3).
- The hydrangeaOS host-OS gate writer rule ships in C1: a boot-sealed `hydrangeaos_gate.writer=`
  cgroup plus `CAP_MAC_ADMIN` (slices K1–K2). K1 is kernel-only and can start now; K2 follows W3.

What landed:
- **W1.** The new `HydrangeaWorkspaces` target (Foundation + HydrangeaProtocol) holds the model:
  - workspace classes, the host profile and `WorkspaceSpec`/`VMSpec`;
  - `WorkspaceExec` with typed session attribution;
  - Codable local leases with the owner fence;
  - `WorkspacePolicy`, including gate policy;
  - `WorkspaceNaming`/`WorkspaceArtifacts`/`WorkspaceGuestContract`;
  - the `ContainerWorkspaceEngine`/`VMWorkspaceEngine` protocols that generalize `SandboxEngine`.

  `ContainerSpec`, `ProcessHandle`, `StdinMode` and the four exec-port values moved down verbatim.
  `HydrangeaRuntime` depends on the new target and re-exports it, so no importer changed. 28 new
  tests; the runtime and plugin-kit suites pass unchanged.
- **W2.** The purity tool applies the brand stem to every `hydrangea/{Sources,Tests}/HydrangeaWorkspace*`
  directory (still 178 hits, 0 new).

Found: the deployed initfs tag `vminit:…-nucleicN` also trips the stem, so SDK pins wait for a neutral
initfs tag (owner, §7.1).

*2026-10-14 (W4 and D1 built, uncommitted).* The container seams are in place in the app, with no
file moved and no intended behaviour change:
- **W4.** `ContainerManager` takes a `WorkspaceNaming`, a policy provider, a `WorkspaceHostDelegate`
  and a `WorkspaceProvisioner`. Every product value moved to `ContainerManager+Product.swift`, and
  `ContainerServiceSettings.workspacePolicy()` builds the policy. A NucleicCore golden pins every
  container and VM name byte for byte, for every build channel.
- **D1.** `ContainerEngine(configuration:)` reads no product state and conforms to
  `ContainerWorkspaceEngine`. `NucleicWorkspaceProvisioner` holds the seed, the git/gh shims and
  cloudflared; the seed recipe string is unchanged, so no clone is reseeded. Exec attribution and
  phase reports are typed fields; the env conventions are mapped at the app's `SandboxEngine`
  boundary.

The SDK leg is green (HydrangeaWorkspacesTests 32, with HydrangeaRuntimeTests 131; purity unchanged
at 178/8; convergence 549/0). On Darwin the root `--build-tests` build and `nucleic-local` are green,
and the container suites ran 193 tests: the 7 golden tests pass, and the one failure is the known
pre-existing `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec`. The real-container e2e
(`container-spike`) got through the kernel, initfs and image pulls and the rootfs clone, then
stopped at VM boot: the macOS VM has no nested virtualization. That leg is still an owner step.

*2026-10-15 (W5 and D2 shed steps built, uncommitted).* Still no file moved and no behaviour change
intended. What W4 and D1 left app-typed is now SDK-typed, so both moves are renames:
- **W5.** `ContainerManager` drives only `ContainerWorkspaceEngine`. It names no app type: the
  emergency lane, the kernel-gate attach and the spawn-timeout evidence arrive through three new SDK
  ports (`ContainerEmergencyLane`, `ContainerGateAttachment`, `ContainerSpawnTimeoutSource`). The
  recovery vocabulary and `withCancellingTimeout` moved into `HydrangeaWorkspaces` unchanged. The
  app's `SandboxEngine`s (wslc, the test fakes) are adapted, so no construction site changed.
- **D2.** `ContainerSpec` carries `relayedSockets`, `extensions` and `role`, and every app builder
  compiles unchanged through a legacy initializer. The kernel-pull error hints are host-supplied, so
  the engine files hold no brand-stem token outside comments. Typealiases collapsed D1's readout
  overloads, and the stale doc links point at the provisioner.

The SDK leg is green, run against HEAD plus these slices because siblings had test targets mid-edit:
HydrangeaWorkspacesTests 38, and 141 with HydrangeaRuntimeTests. Purity is unchanged at 178/8 with
zero workspace hits, and convergence is 549/0 with the corpora byte-identical. A Linux build of the
app's `NucleicCore` type-checks every changed cross-platform file. It needed temporary stubs for two
HEAD Linux breaks that predate these slices: `MacVMEngine+QuietNotifications` and `MCPHTTPTransport`.
**Darwin is unverified:** the macOS VM sat at the host's VM cap for 45 minutes. The root
`--build-tests`, `nucleic-local` and the container suites (whose bar is W4/D1's 193 tests) still
have to run, and the real-container e2e is still an owner step. Windows is unverified (owner).

*2026-10-16 (wave: D5 host half built, uncommitted, with L3 and M2 alongside; each slice's results
are in its row of the C1 plan).* **D5.** `WorkspaceHost` (SDK protocol) with the app's `NucleicWorkspaceHost`: one live
policy provider (`MacVMSettings.workspacePolicy()`, container fields unchanged), one delegate both
managers share (the VM eviction ranking folded into `WorkspaceHostDelegate`; `AppStore` binds it on
the delegate instead of `setEvictionPolicy`), the provisioner and gate. The app and headless build
both managers through it; the `SandboxEngine` adapter is left only for wslc and the test fakes.
Builders pass `role:` explicitly and the legacy spec init is deprecated. The four `ContainerSpec`
guest-path statics are gone, every reader on `WorkspaceGuestContract.nucleic`. Both HEAD Linux
breaks are fixed, so `NucleicCore` builds on Linux again. The exec adapter (`WorkspaceExecAdapter`)
is still to do. Linux: SDK 156 tests green, `NucleicCore` green; Darwin not run (VMs disabled), so
CI's root `--build-tests`, `nucleic-local` and the container/VM suites are owed. **L3** and **M2**:
see their rows.

*2026-10-16 (second wave: D5's exec half, W3 and D4, uncommitted; each slice's results are in its
row of the C1 plan).* **D5 (exec half).** The new `HydrangeaWorkspaceRuntime` target holds
`WorkspaceExecAdapter`, the SDK's workspace-exec port over a host's exec providers:
- `prepare` takes a local `WorkspaceLease`, and the prepared workspace and the run attachment
  carry its id. The lease is shaped for C5 to wrap.
- `launch` attributes every exec to the lease's owner, so no env key is read to find the session.
- The tool-endpoint bind sits behind `WorkspaceEndpointBinder`, so D1 swaps only the binder.

`WorkspacePlacement` gains `.vm`, served by `VMEngineExecProvider` over any `VMWorkspaceEngine`.
It is exec-only: no tool endpoint until L2/D6 bring a guest-reachable listener. The app's
`NucleicWorkspaceExec` keeps its signatures and runs on the adapter, with the container manager as
its provider; the backends are untouched, since moving them onto the port is A2 P6. Linux: SDK 180
tests in 29 suites green, `NucleicCore` green; Darwin not run (VMs disabled). **W3** and **D4**: see
their rows.

*2026-10-16 (D6's gate, VM-readout and `.vm` half built, uncommitted; details in its row of the C1
plan).* No behaviour change intended:
- **Gate coordinator.** Each `NucleicWorkspaceHost` owns one (a stored property, also the SDK's new
  defaulted `WorkspaceHost.kernelGateCoordinator`), so the process-wide static is gone. A started
  container attaches to the coordinator its engine binds execs through, and `AppStore` finds it
  through the container manager. The lock-event wiring is the host's `gateLockEventHandler`.
- **Transport and attachment.** The Containerization gate transport sits in `ContainerEngine.swift`.
  The attachment is the SDK's `HydrangeaGateEngineAttachment`.
- **VM readouts.** `GuestOS`, `MacVMResourceSample` and `MacVMEntry` are now typealiases of the SDK
  readouts (`VMEntry` gained the registry flags). `MacVMEngine` conforms to `VMWorkspaceEngine`
  directly, and D4's wrapper is gone.
- **`.vm` placement.** It can be served through the VM manager (`MacVMWorkspaceExecProvider`, which
  applies admission and the idle timer), but no caller passes a manager yet.
- **Configuration.** The VZ queue prefix and the base provisioner arrive through
  `MacVMEngine.Configuration`.

The rest of D6 is still to do: the remaining `AppStore` sites, `.pin` leases and the environment
profile. Linux: SDK 221 tests in 36 suites green, `NucleicCore` green; Darwin not run (VMs
disabled).

*2026-10-16 (K2 built, uncommitted; details in its row and §4.3.1 of the C1 plan).* Rung 2 of
the no-KVM ladder now has an engine. `HydrangeaWorkspacesLinux/HostKernel/` holds:
- `HostKernelContainerEngine`, a `ContainerWorkspaceEngine` over `crun`. It writes OCI bundles that
  mount the worktree at its identical host path, gives each exec its own cgroup, runs the typed
  `WorkspaceExec` through `crun exec`, and reads usage from cgroup v2 files.
- `HostKernelGate` with `HostKernelGateTransport`. They drive the host kernel's own securityfs
  nodes and merge every container's plan, because all containers share one kernel.
- `HostKernelGateProbe` and `LinuxHostProbe(view:hostKernel:)`, which fill the ladder's slots. The
  daemon's configured writer is compared with the kernel's trimmed value.

The kernel ABI, the corpora and the gate core are unchanged. Linux: 48 tests in 9 suites green,
including a real `crun` create, start, exec, stop, restart and remove in a scratch container
against a fake securityfs. A QEMU boot of the K1 kernel as a host was not run (no kernel cache,
static SDK or QEMU in the box, so it would exceed the hour budget). `hydrangead` does not use the
engine yet (D1 slice 6).

*2026-10-16 (L2 built, uncommitted; details in its row and §4.2 of the C1 plan).* Rung 1 of the
Linux ladder now has an engine. It also covers L1's planned cloud-hypervisor VMM, which it needs.
`HydrangeaWorkspacesLinux/MicroVM/` holds:
- `CloudHypervisorVirtualMachineManager` and `CloudHypervisorInstance`, which conform to the
  vendored `VirtualMachineManager` and `VirtualMachineInstance`. They drive cloud-hypervisor's REST
  API, hybrid vsock, and one `virtiofsd` per VM serving every share at the guest path Containerization
  expects.
- `MicroVMContainerEngine`, which runs the vendored `LinuxContainer`, `LinuxProcess`, `Vminitd`
  client, socket relays and gate RPCs unchanged over that manager.
- `MicroVMArtifactCache`, which caches the kernel, initfs, rootfs and OCI layout by reference. K2's
  new `HostKernelRegistryRootfs` pulls through the same cache.
- `MicroVMBridgeNetwork` (TAP devices on a bridge, with nftables masquerade) and `MicroVMRung`, which
  fills the ladder's microVM slot.

The SDK now depends on the vendored Containerization on Linux. It needed one additive vendored patch
(#23, a public `VsockListener` that code outside the package can feed). A Linux build now needs
libarchive-dev, libbz2-dev, liblzma-dev, zlib1g-dev and libssl-dev.

Linux: 81 tests in 16 suites green three times (33 new) on a HEAD snapshot plus L2, and the
whole-package `--build-tests` is green. The live tree's build was broken by a sibling's in-flight
edit. The tests run every path against a fake cloud-hypervisor that speaks its API subset and serves
a gRPC vminitd stand-in. Real virtiofsd starts with its namespace binds and takes a hotplug bind.
Real cloud-hypervisor v54.0 is run only to `--version` and to its no-KVM exit ("no supported
hypervisor", before the API socket exists). Booting a guest, TAP and nftables, and a session turn
with gate events need a host with `/dev/kvm` (an owner step).

*2026-10-17 (the W5 move built, committed in 7dc79d26f; details in the W5 row and §2.1 of the C1 plan).* The
container manager and the Apple-containerization engine now live in the SDK, moved by `git mv`:
- `ContainerWorkspaceManager` in `HydrangeaWorkspaces` (portable, because Windows runs the real
  manager over the wslc engine); its health lines go through a new `WorkspaceLog` port.
- `ContainerizationWorkspaceEngine` (+ rootfs, the guest process handle, the memory balloon,
  `OCIBlobArtifact`, the gate transport) in the new macOS-only target `HydrangeaWorkspacesDarwin`.
  The kernel artifact's credential is now host-supplied (`Configuration.artifactCredentials`).

The app keeps `ContainerManager`/`ContainerEngine` as typealiases plus its product files, so no
call site changed. Darwin (owner's Mac): root build green, 266 container/gate/naming/host/golden
tests with only the known `sandboxBuildGuidanceSaysSwiftUnavailableWithoutHostExec` failure, and
the SDK's Darwin suites 109/109. Linux: 397 SDK tests green. Purity 180 / 8 is unchanged. The
other `AppStore` sites of D6 remain.

*2026-10-18 (D6 lifecycle and Control/VM halves, X1 cleanup; details in the D6/X1 rows
and §2.1/§2.4 of the C1 plan).*
- **Lifecycle and Control on the host.** Defaulted `WorkspaceHost` requirements cover lifecycle,
  inventory, pins, Control buttons/readouts and VM operations, each with its family scope.
  `NucleicWorkspaceHost` forwards the old manager calls, and reclamation measures host-provided
  storage roots. The app's existing VM presentation types are associated host values until that
  manager moves; no duplicate readout model was introduced.
- **Linux uses the portable manager.** `LinuxSupport.swift` no longer mirrors container policy or
  naming. The runner's disabled local service is an explicit unavailable engine; a host may inject
  an SDK engine. Portable targets still have no Containerization dependency.
- **X1 cleanup.** Retired zero-caller `MaterializedContainerEntry` and deprecated
  `MacVMManager.setEvictionPolicy` (including its stub mirror); aliases and the legacy spec init
  with callers remain. `ContainerControlPlane` is the SDK's `WorkspaceControlPlane` with an app
  alias. Both guest engines use one SDK `HydrangeaGateGuestTransport` over their own dialers;
  RPCs, wire bytes and the golden expectations are unchanged.

Validation for the Control/VM half is recorded in the C1 plan. Purity remains 180 / 8;
convergence 549/0 and protocol-ABI fixtures 541/541 byte-identical. All three allowed Darwin
host calls ran: build 1 hit B6's spawn Sendable error and a concurrent source edit (the D6
forwarding error it also found was corrected); build 2 hit P11a's in-flight `HydrangeaToolServer`
import/dependency change and an edit during compilation; build 3 hit B6's
`AppStore+ProjectConvergence.swift:154` private `controllers` access and C5's
`NucleicPlatformTools.swift:2713` `stderr` redeclaration, plus another concurrent source edit.
Both requested root test
filter groups remain unrun because no fresh root bundle linked. Logs are under
`.build/c1d6b-darwin-{build,build-fix,final-build}.log`. The earlier lifecycle half's Darwin SDK
run was green (382 tests). Linux live-tree validation encountered C5's in-flight test and shared
filesystem ENFILE; the supervisor authorized container-local HEAD-plus-slice validation. The SDK
build passes, its filter passes 482 Swift Testing tests in 123 suites plus 36 XCTest tests, and the
root `NucleicCore` build and updated host-test type-check pass on an isolated HEAD-plus-slice
snapshot. Stale vendored modules from the SDK test scratch were removed before the root build;
no portable dependency or source guard changed. The shared scratch and temporary containers are
removed after validation. Integrated live-tree gates remain with the wave verifier.

*2026-10-19 (D6's remaining integrations and the rest of X1, uncommitted; details in the D6 items
(9)–(12), M3 and X1 rows and the dated note of the C1 plan).* No behaviour change.
- **`.vm` through the host (A2 P6).** `NucleicRuntimeHost` passes its VM manager; the exec
  adapter's `.vm` provider comes from the new `WorkspaceHost.vmExecProvider()`. No product path
  builds a `.vm` placement yet, and the tool endpoint still refuses one.
- **M3 routing entry.** `WorkspaceHost` supplies the macOS base branding, host port and
  provisioner, and `HydrangeaWorkspacesMDM` gained host-taking `MDMServerController` entry points.
  The pipeline move, base build and UAMDM remain (after D4; owner-gated).
- **C3 A5 seam.** SDK gate stream records, a defaulted `records(onRecords:)` on the transport, the
  Darwin dialer over `LinuxContainer.gateRecords`, and `WorkspaceHost.gateTransport(_:name:)` /
  `gateRecords`. Nothing subscribes yet; the ingest and the `-nucleic7` publish are A5's.
- **`hydrangead` lifecycle.** `HydrangeadWorkspaceHost` drives reconcile, teardown, relocation,
  reclaim, prefetch, inventory and pins over the rung-2 engine the daemon adopts; a shell-only
  daemon keeps the defaults.
- **X1.** The Darwin `LineSplitter`/`ActivityClock`/`withTimeout` forwarders are deleted (scoped
  imports of `HydrangeaRuntime`). Every remaining alias and the legacy spec init have callers; the
  `NucleicMDM` shim (callers in five MacVM files, `mdm-spike`, a golden test) and the
  Darwin/microVM process-handle twins (platform-exclusive targets) wait for M3 and D4.

Linux: SDK build green; `Workspace|Container|Gate|Seam|MDM|Hydrangead` 474 + 46 XCTest pass except
one source-inspection test that needs the `.git` marker the container copy omitted; root
`NucleicCore` build and the host-test type-check green. Darwin: the SDK workspace, Darwin and MDM
targets compiled; the root build stopped in P11b's in-flight `HydrangeaPluginClaude/ClaudeCodeBackend.swift`,
so the root filters remain owed. Purity 180 / 8, convergence 549/0, protocol-ABI 541/541.

*2026-10-20 (D4 host-data groundwork, uncommitted; details in the D4 row, §2.3.3 and the dated note
of the C1 plan).* No behaviour change and no file moved.

- **Why no move.** The VM engine and the macOS base pipeline call into each other, so they move
  together. That is 31 files and about 15.5k macOS-only lines, which needs an iterative Darwin
  loop; §2.3.3 of the C1 plan briefs it.
- **New SDK ports.** `VMEngineSettings` (hardware, prebuilt bases, restore images, Linux artifact
  sources, base-build switches, setting-key names) and `VMGuestBranding` (agent app and bundle id,
  log path, sudoers file, guest paths, share tags, file stem, marker prefix, log subsystem).
- **The app's side.** The app answers both from `MacVMSettings` and today's literals. The generic
  engine files' settings reads go through the engine configuration.

Linux: SDK subset 171 Swift Testing + 36 XCTest green; the full SDK and root `NucleicCore` builds
stopped only in siblings' in-flight files (`HydrangeaNode`, the A2 Claude move). Darwin: root
`--build-tests` green. The C1 filter ran 556 tests; the only failures were the known sandbox-guidance
test and four `SessionControllerTests`, none of them VM-related. The MacVM, macOS-base, container
and gate goldens passed. Purity 180 / 8, convergence 549/0, protocol-ABI 541/541.

*2026-10-20 (E1 built, uncommitted; details in the E1 row of the C1 plan and the E1 note in the C3
plan).* The engines now report to the trace. Darwin is not run.

- **SDK.** `HydrangeaWorkspaces/Trace/` holds the engines' observation vocabulary and mapper, the
  engine-side observer, the ingest port `WorkspaceTraceIngestPort`, and `WorkspaceTraceSink`: a
  bounded queue that sheds into a `deliverySink` loss, and reads `disabled` while the trace is off.
  `HydrangeaNodeTrace` conforms to the port.
- **Engines.** The Darwin, host-kernel and microVM container engines and the app's macOS VM engine
  report an attributed exec once it runs, and a container stop. A gated container's exec is held
  back, since the kernel reports it, so nothing is recorded twice.
- **App.** One sink per node, installed at node creation next to the shell and agent feeds; the
  trace stays default off.
- **No tap removed.** The gate coordinator's stream (kernel records, environment changes, shed
  loss) still reaches the trace through the app: the engines do not see it. The one exec tap in
  the app, `feedHydrangeaTrace(agentExec:)`, has no caller. Retiring the stream taps needs the
  coordinator to own a sink; that is left for C3's A1 acceptance on Darwin.

Linux: `swift build --build-tests` green; `Trace|Observation|Engine|ProtocolABIFixture|Workspace|Gate`
669 tests, the only failure the known source-inspection test that needs the repo's `Sources/`; the
root `NucleicCore` target builds (the macOS-only VM files are reviewed by eye). Trace fixtures and
protocol-abi byte-identical, convergence 549/0, purity 180 / 8.

**C2 Kernel gate G3** ([HYDRANGEAOS_KERNEL_GATE](../../docs/HYDRANGEAOS_KERNEL_GATE.md)). Host
subscription to `GateEvents`; lock projection from `HydrangeaLockManager.setLockEventHandler` into
gate rules; fix `ensureKernel` caching (it doesn't key on `ProjectSandbox.kernelImage`). User
actions: publish `nucleic-kernel` and `vminit -nucleic6` to GHCR, bump the pins, a week of
observe-mode dogfooding, then enforcement on by default. Lands in the app if it comes before the
cutover, then moves into C1/C3.

*Status 2026-10-09 (in progress).* App wiring landed:
- `ensureKernel` cache keyed on `ProjectSandbox.kernelImage`, with provenance.
- Lock→`GateRule` projection: one subject per lock identity, so Orchestra workers share their
  supervisor's subject; scratch containers are observed and lock-enforced on worktree/git mounts.
- Policy pushed on container start, before each exec, and on lock changes.
- Host subscription to `GateEvents` with bounded delivery; guests without the gate are marked
  "gate: unavailable".
- Mode switch `nucleic.container.kernelGateMode` (off/observe/enforce, default observe).
- Kernel events appear in the shell viewer as a "Kernel events" kind with denied/would-deny styling
  (no migration).
- Remaining user actions unchanged: publish `nucleic-kernel` and `vminit -nucleic6` to GHCR, bump
  the pins, a real-host e2e check, the dogfood week in observe mode, then enforce by default.

**C3 Trace model.** `HydrangeaTrace` events: agent step, shell command (`hydrashell-observe`),
process exec, file write, network connect, credential read. Each is attributed to a session and a
step (A4's step marks correlated with gate cgroup subjects). Stored durably as a sealed, replicated
shard stream, so the recorded session covers what the agent did. Query API for the viewers; the
`nash_event` GRDB table moves into the node's store. The guest's DNS answers are captured
(`vminitd`/resolver hook), so a connect reads as a hostname, not an IP.

*2026-10-14 (T1–T3, N1 landed, uncommitted).* Plan: [HYDRANGEA_TRACE_C3_PLAN.md](HYDRANGEA_TRACE_C3_PLAN.md).
The event model is in `HydrangeaProtocol/Trace/`, pinned by its own corpus
(`hydrangea/fixtures/trace/v1/`, 33 files; `protocol-abi` unchanged). The pure `HydrangeaTrace`
target holds step matching, scopes, coalescing and compaction, step summaries with tri-state
evidence and the recommended B7 mapping, the shell decoder, the resolver join and the legacy-row
converter. `HydrangeaNode/Trace/` holds the per-session producer: a journal, seals at step
boundaries, the owner-generation fence, takeover with an `ownerChange` gap, and compaction at the
64 MiB cap, all in a second shard-store root, `hydrangea-trace/`. The `trace` stream kind and
`traceSegment` payload kind are added. `ConnectionHandler` drops trace heads from replies and pushes
to every peer without `canServeHydrangeaTrace`, which is encoded only when true. No build advertises
the capability yet: it is flipped with N3's replication routing. Open: N2's node wiring and query
surface, N3–N6, the app taps (A1–A6), and G1.

*2026-10-14 (N2, N3 and the legacy import landed, uncommitted).* The node owns the trace:
`HydrangeaNode.trace` is the ordered, bounded ingest queue, the correlator (A4 step marks, else
tool-call boundaries) and the producer, opened per owned session under its fence generation.
`traceReplication` is a second sync coordinator over `hydrangea-trace/`. Every replication seam
splits peer heads by stream, so trace heads never reach the main root's `heads.json`. Placement
is the project's R=2 replica set, both roots count against the one disk cap, and eviction and GC
cover both. Peer clients now advertise `canServeHydrangeaTrace`. The `nash_event` import runs
under its own marker (`hydrangea/trace/import-markers.json`, outside the eight-source gate) with a
row-id watermark, `traceLaunchIDs`, per-session count checks, and dual-write. The app feeds gate
batches and shell batches. The trace is off by default (`hydrangeaTraceEnabled`). Open: the query
surface (N5), moves carrying the trace head (N6), the agent-event tap and the gate fields (A1),
dual-read in the viewer (A2), A3–A6, and G1.

*2026-10-14 (N5, N6, A1, A2 and the accounting gap landed, uncommitted).* The query surface is on
`HydrangeaNode.trace`: `query` (every filter, by session, time window and step, stable cursor
paging), `steps`, `stepSlice`, `stepSummary` (the B7 evidence, judged against what this host can
vouch for), `coverage`, `overview` and a `liveEvents` stream, all `Sendable` value types for the
viewer; a replica reads the segments it was sent and answers `keyMissing` without the project
key. A move carries the trace head: the source seals inside its lease (bounded, never holding the
commit) and the destination's first manifest names it as the parent. `HydrangeaService`'s own cap
admission, budget and storage snapshot now count the `hydrangea-trace/` root. The app taps the
session controllers' tool-call, step and run events (with the host's own turn index, so turn
numbers survive restarts and moves), the gate events carry their subject, cgroup, VM generation
and ring-drop counter, and the Hydrashell Viewer reads the trace first and `nash_event` for
sessions not imported yet. **Owner decision 2026-10-14:** `Configuration.traceEnabled` stays off by
default until the query surface and the trace viewer land; replication of other hosts' chains runs
regardless; the `hydrangeaTraceEnabled` default turns recording on for dogfood. The SDK side is
green on Linux and the `NucleicCore` side (A1, A2) builds and passes its tests on macOS. Open: A3 (gate projection for evidence), A4 (the viewer), A5, A6, and
G1.

*2026-10-14 (A4, the trace viewer, built, uncommitted).* The Hydrashell Viewer panel has an
Events | Trace switch (Events by default, hidden on the VM Monitor's pinned copies; the saved
`nashViewer` panel kind and layouts are untouched). Trace reads `node.trace` through a read-only
`AppStore.traceViewerSource` and draws, per turn, a spine of steps with their tool, flags and
per-kind counts, the events under each step with kind, verdict, environment and attribution badges,
the bands before the first step, between steps and outside any turn, gaps as gaps, and
completeness and per-environment coverage at the top. It takes the live stream first, then the
newest history, and merges them by cursor. While the `nash_event` import is incomplete it adds the
Shell Viewer's own rows; with the trace off it says so and names the `hydrangeaTraceEnabled`
default. The presentation model is pure (`NucleicCore/Trace/TraceViewerModel.swift`, 26 tests); the
root build, `nucleic-local` and the model and wiring tests pass on macOS. Open: acceptance on a
seeded session with real steps (the VM had no agent login), A3, A5, A6, G1.

*2026-10-15 (G1, vminitd patch #22, built, uncommitted, not published).* The guest now has a DNS
shim and a binding report, both additive on the `GateEvents` stream and off unless the host asks.
`ConfigureDns` with `capture` starts a stub resolver on `127.0.0.53` (UDP and TCP, forwarding to the
host's nameservers) that records each answer before returning it; session containers share
vminitd's network namespace, so no `setns` was needed. A resolver record carries `afterSeq`, the
highest kernel seq already delivered, which makes the connect-to-answer join exact by stream order.
vminitd also emits a binding record (`execID`, `cgroupID`, `subjectID`) when it registers a cgroup,
before the exec's first event. The node decodes both: a connect names its host
(`exactAnswer`/`ambiguous`/`stale`), an answer no connect used within 30 s becomes a
`nameResolution` in the sessions that had an open step, and events from a bound cgroup carry
`subject.execID` (additive). Linux-only validation: vminitd builds for aarch64-musl, 17 gate and 32
resolver/binding checks pass under QEMU, and the Trace suites pass. Open: the owner's `-nucleic7`
publish (needs a brand-neutral tag), then A5 (set `capture`, read the records) and A6.

*2026-10-16 (the trace tail on the lane and the remote shell view on the tail, uncommitted).* The
owner streams its open trace tail to a session's standby on the existing `laneFrame`
(`LaneFrame.traceTail`, sealed under the lane key; the tail DTO gained additive `afterSeq` and
`partial`; no new wire kinds, both corpora and the trace corpus byte-identical), as bounded deltas
(256 events / 256 KiB, one frame per pump after files and transcript) on the 50 ms tap and 1 s tick.
The standby's trace joins it to the sealed segments it holds, so its N5 reads report
`liveThrough(ownerClock)` for a followed session, and replicated segments replace the tail. B7's
redo decision on a standby therefore reads the interrupted step by its evidence instead of
`unknown(openTail)`; the drill `takeover-redo-clean-tail` re-runs without asking.
`ShellViewProducer` reads `node.trace` (live stream plus newest history) while the trace is on and
this host produces the session, and the ring, byte-identically, otherwise. Darwin is left to CI.
Open: as before, A3's real-container acceptance, A5, A6, the `-nucleic7` publish.

*2026-10-19 (C3 A6, committed in 92eab9d5e0):* a credential a broker hands to one named session now reaches the
trace as the existing `brokerCredentialRead` (wire unchanged, corpora identical): the Claude token
proxy serving a session-bound request and the session-scoped GitHub helper under `host_exec`, label
and consumer only. Shared CLI/cache auth reads stay untraced (owner decision 2026-10-18). Detail:
HYDRANGEA_TRACE_C3_PLAN.md A6. Darwin tests left to CI. Open: A5 and the real-container acceptance.

*2026-10-20 (C3 A3 close-out, uncommitted):* no source change was needed: the gate projection already
supplies the normalized writable roots and the report-only credential rules, and the node already
marks the agent pid's records `agentRuntime`. What was missing was proof, now added and passing on
Linux (120 tests): normalization, dedup and cap tests, first-exec attribution, and a test that no
credential value reaches a trace event. Gate golden and trace fixtures untouched. Open: the engine's
`feedHydrangeaTrace(agentExec:)` call (E1) and the real-container acceptance (owner steps in
HYDRANGEA_TRACE_C3_PLAN.md A3).

*2026-10-21 (C3 A5 pre-publish half, committed in 6322bef16):* the gate coordinator now subscribes to the
guest's gate records (`transport.records(onRecords:)`; a transport without resolver or binding records
takes the events-only default, so existing transports and tests are unchanged). `.events` records are
delivered as before. `.resolver` and `.binding` records go to a per-container `HydrangeaGateBindingTable`
(`Gate/HydrangeaGateBindingTable.swift`, readable via `bindingTable(container:)`); records from a replaced
VM generation are dropped. The table maps address to resolver answers, cgroup to exec and subject, and pid
to the named connects of its current process. A connect is named only when its answer came earlier in the
stream, under the TTL rules of the C3 plan. `HydrangeaGateEvent.resolution` is set on such a connect and is
nil otherwise; the node's resolver join stays the authority for the chain's hostname. DNS capture stays off,
so the table is empty in practice until the `-nucleic7` publish. Linux: `Gate|Record|Binding` (173 tests)
and all of `HydrangeaNodeTests` (868) pass; Darwin not run. Open: capture on the container's DNS, the
app's feed turning the records into `.resolver`/`.binding` observations, and the real-container acceptance,
all after the publish (as-built detail: HYDRANGEA_TRACE_C3_PLAN.md A5).

**C4 Coverage of every host type.**
- **Linux:** KVM microVMs. Without KVM, offer to install hydrangeaOS as the host OS; otherwise run
  shell-only observation, shown as a lower coverage level in the UI and trace.
- **Windows:** the Hyper-V utility VM on the hydrangeaOS kernel; the user's own WSL is untouched.
- **macOS VM guests:** an Endpoint Security client (system extension) plus `hydrashell-darwin`,
  feeding C3. User actions: apply for Apple's ES entitlement; sign and notarize the extension.
  - **Owner-gated, not blocking (decided 2026-10-21): the ES entitlement request.** It names the extension
    ID `xyz.blakeslee.hydrangea.vmagent.es` (suggested segment). The submitted `xyz.blakeslee.nucleic.desktop.*`
    wildcard does not cover it. Filing the request is an owner step. It unlocks only the macOS guest's
    kernel-level facets (`processExec`, `fileWrites` from the ES extension) and the real-guest acceptance;
    nothing else in C4 or the platform waits on it.
- **Remaining bypasses:** route `nucleic-runner` host runs and wslc execs through the gated engines.

*2026-10-21 (owner direction, ES gating).* The Endpoint Security entitlement gates only the macOS VM
guest's kernel-level coverage facet: `processExec` and `fileWrites` from the ES system extension
`xyz.blakeslee.hydrangea.vmagent.<segment>`. Until that extension can be installed, macOS guests keep
shell coverage (`hydrashell-darwin`), and the coverage table reports the ES facets as absent. B7 already
treats that as `traceUnavailable` and asks. Canary and later releases ship with that truthful gap, and
nothing else in C4 or the platform waits on Apple. C4's macOS slice is restructured so the extension
target, its vsock relay to the guest agent and the host-side ingest are built and tested behind a
runtime capability check (extension present and entitled: facets on; otherwise off), with a fake ES
event feed for tests. Only the real-guest acceptance and the UAMDM base image's SystemExtensions
pre-approval payload (team `L7UDTQ6F5W`, the extension's bundle ID) wait for the grant. Approval is
often development-only first, so the development-approved stage serves the guest acceptance while
Developer ID distribution is re-applied for. Coverage detail: [HYDRANGEA_TRACE_C3_PLAN.md §6](HYDRANGEA_TRACE_C3_PLAN.md#6-coverage-levels-for-c4).

**C5 Cross-host workspace leases** ([HYDRANGEA_RUNNER §4.1](HYDRANGEA_RUNNER.md)). Phase 2: the
`envOpen`/`envExec`/`envRelease` commands with a capability flag, fenced idle-reaped
`EnvironmentLease`s, the broker hook, and Linux `guestPath`; worktree visibility from B5's lanes.
Phase 3: the live mount and remote screen control. Each lease carries the owning session's gate
policy, and its trace events flow back to that session.

*2026-10-16 (P1 and P2 built, uncommitted; plan
[HYDRANGEA_LEASES_C5_PLAN.md](HYDRANGEA_LEASES_C5_PLAN.md)).* The owner decided the carriage and the
scope: lease traffic rides the existing live-view mechanism under `org.hydrangea.workspace.lease`
with its own corpus and no new protocol-abi kinds, and phase 2 is exec (command) leases only. The
`envOpen`/`envExec`/`envRelease` commands above are therefore superseded by namespace payloads.
- **P1, the wire.** Additive-optional fields, each encoded only when set:
  `WireCapabilities.canServeWorkspaceLeases`, `EnvironmentClassCapacity.leasable`,
  `SessionSummary.leaseGrantorIDs` (the summary's field-count pin moved 40 → 41 on purpose), and a
  capability-gated `LaneSubject.lease(leaseID:)`. The channel payloads (offer, exec, stdin, signal,
  release, ack; grant, refuse, output, exit, heartbeat, trace, revoke) are pinned by a new
  `fixtures/workspace-lease/v1` corpus of 14 vectors. protocol-abi is byte-identical (541/541, 270
  per tree).
- **P2, the model.** `MeshWorkspaceLease` wraps the grantor's local lease; pure grantor and borrower
  state machines on an injected clock carry the fence, adoption, orphan and epoch rules with the
  decision-13 timers as configuration; an 8 MiB per-command output ring with a pump that sends on
  credit and re-sends from the acknowledged offset; a loopback fake transport with the mux's rules.
- **Found:** a live-view producer never sees the mux's credit acks, so the borrower acknowledges
  output positions (and proves liveness) with its own `ack` input; and a provider mints its own lease
  id, so the grantor keeps the provider's hold and re-identifies it under the borrower's lease id.
- Gates: HydrangeaProtocolTests 571, HydrangeaWorkspacesTests 133, node lane suites green;
  convergence 549/0; no new purity hits. Darwin not run.

*2026-10-16 (P3 built, uncommitted; plan §8.5).* The node serves and borrows leases over the
live-view channel, with no new wire kind and the corpora byte-identical.
- **P3, the grantor service and the node client.** `HydrangeaNode` depends on
  `HydrangeaWorkspaces`. The node routes every `org.hydrangea.*` view before the host's live-view
  delegate, with control scope as the floor (`HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift`).
  `Configuration.leaseServing` (per class, default empty) plus `Delegates.workspaceLeases` turn on
  `canServeWorkspaceLeases`, and `canServeLiveViews` with it. One grantor table per node on the node
  clock, one output pump per borrower that survives a re-opened view, and a borrower client
  (`WorkspaceLeaseClient`) that opens the view, drives the borrower table and feeds
  `leaseGrantorIDs`.
- **Found:** P2's 256 KiB output frame overflows the real mux's per-view append cap (256 KiB local,
  64 KiB relayed) once a credit window of frames queues between flush ticks, and a frame at the cap
  re-overflows on every resync, which is a livelock. Frames are now sized to the path (26 KiB local,
  6.5 KiB relayed). `ProcessHandle` is line-oriented in both directions, so byte-exact output and
  stdin wait for P6's port.
- Gates: the node lease suites 15 (round trip, forced resync, fence revoke, refusals, routing,
  heartbeat, orphan, reap, silent grantor, capability, configuration); HydrangeaWorkspacesTests 134; HydrangeaNodeTests 741 of
  742 (the one failure reads the root app tree, which the hydrangea-only copy lacks); convergence
  549/0; purity 180 hits, 8 unclassified, unchanged. Validated on a HEAD copy because a sibling's
  in-flight `HydrangeaMesh` file did not build. Darwin not run.

*2026-10-17 (P4 built, committed in 05992e114; plan §8.7).* The borrower is wired to the rest of the node, with
no new wire kind and the corpora byte-identical.
- **Probe.** A grantor silent for 15 s is asked of the relay through B4's presence probe (the
  resuscitation monitor's `relayPresence(of:)`); only `hostAbsent` loses its leases early. Present,
  or a relay that cannot be asked, leaves the lease suspected, asked again every 15 s, until
  `grantorSuspectGrace` (120 s) gives it up.
- **Summary stamp.** `SessionSummary.leaseGrantorIDs` is published from the node's stamps; a lease
  granted, released or lost republishes the row through `standbyAssignmentsChanged`.
- **Lane role.** An owner serves `.lease` follows to its stamped grantors (and the host's own lease
  holders).
- **Wire.** Tests on the fake mesh cover reconnect with `resume` and a grantor restart (new epoch),
  with output continuity and the write-back fence. Output acks are batched (one per 50 ms or 64 KiB;
  500 KB in 22 frames took 5 to 6 acks).
- Gates: HydrangeaWorkspacesTests, HydrangeaNodeTests and HydrangeaProtocolTests 1478 green on Linux;
  convergence 549/0; purity 180 hits, 8 unclassified, unchanged; `NucleicCore` type-checks on Linux.
  Darwin not run.

*2026-10-18 (P5 built, committed in d58292093; plan §8.9).* A leased workspace now carries its files over lanes
both ways, with no new wire kind (`laneFollow`, `laneAck`, `laneFrame` and the lease live view only)
and the corpora byte-identical.
- **Forward.** The grantor follows the owner's session lane as `.lease` into a checkout (a standby
  grantor shares its one standby follow), reports how far it has applied, and a command held at the
  exec barrier runs the moment the checkout reaches the owner's cursor.
- **Back.** The grantor serves `LaneSubject.lease(leaseID)` over that checkout to the lease's
  borrower only; a finished command's exit names the lane position after its last write, and the
  owner holds the exit until its worktree has applied through it (the borrower's `writeBackApplied`
  is fed from the owner's applied cursor). Apply echoes are suppressed both ways.
- **Presence probe source.** `Delegates.leasePresenceProbe`, which the app wires to
  `confirmOwnerGone`, answers for a node without a resuscitation monitor, so a borrower without
  automatic failover learns a silent grantor is gone from the relay instead of at the 120 s grace.
- **Open:** the owner still overwrites a local edit that raced the first write-back reset (it is
  backed up first, not parked); parking is the B5 §10 surface and goes with P8.
- Gates: the node, workspaces, protocol and convergence suites 1548 green on Linux (the P5 wire
  suite 9, stable over three runs, and shown to fail with the owner's feed disabled); convergence
  549/0; purity 180 hits, 8 unclassified, unchanged; `NucleicCore` type-checks on Linux from a HEAD
  snapshot with these hunks. Darwin not run.

*2026-10-18 (C5 P6/P7 built, committed in 92eab9d5e0; plan §8.11–§8.12).* Runtime bridges send the flushed
`laneOpSeq`, mount the grantor's lane checkout at the owner's guest path, and carry a structured
write-back-pending completion note into the tool result after the 30 s fence wait. Placement
requires lease serving, lane follow, policy, direct path and capacity, then ranks warm, native,
RTT, always-on, load and device ID with a pinned table. Worktree guests acquire at first exec
after the lane reset; P8 must replace the logical reservation before physical guest generation
and adoption are authoritative. Linux SDK build and 336 tests are green; the app files parse,
and the root type-check is assigned to the integrated wave verifier. Darwin CI remains owed.
Corpora unchanged; convergence 549/0 and purity 180 / 8.

*2026-10-19 (C5 P8 first half built, uncommitted; plan §8.13–§8.14).* `LaneReplicaOptions.parkRoot`
(off by default) adopts a reset and every op three ways against a caller-set baseline: the lane's
changes are written, the tree's own stay, and a path both changed is parked (the lane's version set
aside, the cursor moving on). The owner's write-back lane uses it against the owner's published
state, which joins the baseline as the grantor acks it, so a guest write concurrent with an owner
edit parks with its lease, grantor and op seq, listed and discarded through
`HydrangeaNode.parkedEdits`/`discardParkedEdit`; `lease-backups/` is retired. The grantor captures
the write-back lane before applying forward ops and holds them (5 s at most) while a re-attaching
owner lacks it. A grantor already holding the checkout acquires the guest at the grant; otherwise
`WorkspaceLeaseServing.prepare` acquires it when the lane reports the checkout, before the first
command; `preparedLaneMaterial` reads in one step with epoch, owner and generation for B6 slice 2.
No wire change; corpora unchanged; convergence 549/0; purity 180 / 8 outside a sibling's in-flight
plugin file. Linux: 247 convergence/workspaces/runtime and 119 lease/lane/parked/convergence node
tests green, mutation-checked. Open: fenced-lease adoption, trace rings, a residual cross-connection
reorder race, the app's provenance display, Darwin CI.

*2026-10-20 (C5 P9 and P10's borrower side built, uncommitted; plan §8.15–§8.16).* The grantor stamps
each forward apply with where its write-back lane stood before it (`LeaseHeartbeat.writeBackCausal`,
one additive optional key, `workspace-lease/v1` gains `event-heartbeat-causal.json`, the other 14
vectors and `protocol-abi` byte-identical), and the owner moves an edit into the write-back baseline
only when the stamp covering it says the guest's earlier writes are in, so a guest write concurrent
with an owner edit parks whichever connection's frame arrives first (reproduced, then closed). A
fenced lease's guest and checkout stay warm for the new owner, whose offer adopts them: the checkout
resets in place from the promoted lane. A restarted owner releases its previous process's lease.
A command's note names the paths its write-back parked. Four lease drills replay on the lease fake
mesh (grantor power loss mid-command, relay-only with write-back pending, owner restart with a held
exit, partition during parking). The app routes a session's `linux_container exec` to a leased
workspace through the node's placement and shows a write-back conflict's lease, grantor and op in
Parked Edits. Linux: the hydrangea package's 2925 tests pass but one that reads the root app tree;
convergence 549/0, purity 180 / 8. Open: P11 run leases, trace rings, the byte-stream port, the
app's Settings and grantor resolver, a guest write replaced before the owner ever follows the
write-back lane, Darwin CI and the root `NucleicCore` type-check.

*2026-10-20 (C5's lost-write gap closed, uncommitted; plan §8.17).* A guest write that a forward op
replaces before the owner has ever followed the write-back lane is no longer lost. The grantor serves
the write-back lane from the moment the checkout is ready, so guest writes are ops in its log; for a
lane no owner has taken, the paths the guest changed are withheld from capture across the forward
frame and, where it replaced one, the guest's entry stays in the lane's shadow (bytes in the op log)
until the owner's first reset is acked. The owner leaves an edit the grantor's causal stamp does not
vouch for out of its first-attach baseline, so that reset parks the guest's version with the usual
lease provenance (now with the owner generation, an optional key in the parked record). No wire kind
or field, corpora unchanged (`workspace-lease/v1`, `protocol-abi` 541/541), no engine change;
convergence 549/0, purity 180 / 8. Linux: eight new mesh tests, mutation-checked, and the P4/P5/P8/P9
suites and lease drills unchanged. Open: as above, minus this item.

*2026-10-20 (C5 trace rings built, uncommitted; plan §8.18).* The grantor keeps each live lease's
undelivered trace events in a bounded ring (256 events / 256 KiB, the tail's bounds); a ring that
overflows drops its oldest and leads with one explicit loss marker (a `gap`) counting them, so a loss
is never silent. The events ride the lease channel as `trace` frames only while the view has credit,
are sent again after a reconnect, a resync or a heartbeat without an ack, and are discarded when the
owner acknowledges ingesting them. The owner records them in its own trace for the session under its
fence generation (a batch below it is refused, a disabled trace discards them), placing each by when
it happened, not by when it arrived. A fenced lease keeps its ring; the lease that adopts the guest
inherits it, renumbered, and the grant names where it ends, so the new owner waits for it
(`awaitAdoptedLeaseTrace`) and B7's redo then reads the interrupted step by the grantor's evidence: a
connect asks `networkReach`, clean events re-run, a lost or absent trace asks `traceUnavailable`.
This is not B5's standby lane tail (`LaneFrame.traceTail` is unchanged). Two additive optional keys
(`LeaseChannelAck.trace`, `WorkspaceLeaseGrant.traceThrough`), no new wire kind, `workspace-lease/v1`
and `protocol-abi` (541/541) byte-identical; convergence 549/0, purity 180 / 8. Linux: 26 new tests
(the ring, the wire keys, the lease fake mesh against a real `HydrangeaNodeTrace` and B7's real
evaluator), mutation-checked; 430 lease, trace, redo and drill tests pass. Open: the app feeding
`HydrangeaNode.noteLeaseTrace` from the grantor's gate coordinator, Darwin CI.

*2026-10-20 (C5 byte-stream port built, uncommitted; plan §8.19).* A leased command's output and
stdin now cross the lease as the bytes the command wrote and the tool wrote. `ProcessHandle` gained
four additive requirements, each defaulted so no existing conformer changes: `hasByteStreams`,
`stdoutBytes`/`stderrBytes` and `writeBytes(_:)`. The line API is an adapter over them for a
byte-native handle (the Darwin container, the Linux micro-VM and host-kernel handles and the
borrower's remote process), and the byte port is the lines with a newline each for a line-only one
(the app's VM exec channel and the Windows handle). The grantor's output pump and stdin delivery and
the borrower's reassembly no longer split, add or join at a newline, so an embedded NUL, a CRLF and a
missing final newline arrive as written, in chunks of any size (a 9 MiB write through the 8 MiB ring);
the borrower cuts stdin into 256 KiB inputs, under the live view's 1 MiB input limit. No wire kind and
no field the existing bytes change for; one additive optional key, `LeaseHeartbeat.stdin`, carries the
grantor's applied stdin offset per running command, so stdin lost with a dropped connection (which
left a gap the grantor refused for the rest of the command) is sent again from the exact byte; the
borrower keeps unacknowledged stdin, bounded at 16 MiB. `workspace-lease/v1` and `protocol-abi`
(541/541) are byte-identical; convergence 549/0, purity 180 / 8. Linux: 40 new tests across the
SDK, the node's lease fake mesh, the Linux handles over real pipes and the runtime seam,
mutation-checked; 653 lease, process, engine, drill and fixture tests pass. Open: Darwin CI (the container
handle and its engine call sites are untested here), a byte-native `MacVMExecChannel` and
`WslcProcessHandle`.

*2026-10-21 (C5 P11 run leases built, committed in dbbcff7b4; plan §8.21).* A `.run` hold can now start the
session backend on the grantor through `WorkspaceLeaseServer` and an `AgentBackendHost` factory.
The sole optional wire key is `LeaseExecRequest.run`; length-prefixed `LeaseStreamControl` frames
inside the existing byte streams inherit replay, deduplication, backpressure, epoch loss and the
write-back fence. The grantor's tool listener leases from the owner's endpoint: registered tools,
knowledge, approvals and the authoritative transcript remain on the owner. Terminal agent events
wait for write-back. Grantor restart remains `lost(grantorRestarted)` and B7 reads the trace ring;
transport does not rerun. The daemon factory and the app's explicit borrower entry are additive;
automatic backend selection/UI and run-capable guest provisioning remain host composition. The
new `input-run` and `input-run-resume` vectors were deliberately generated with
`HYDRANGEA_UPDATE_WORKSPACE_LEASE_FIXTURES=1`; old vectors and protocol-abi are unchanged. Full Linux
package build and 32 focused tests pass. The broad 549-test run had four issues in three existing
tests; all three passed their targeted rerun (§8.21). Convergence 549/0, purity 180/8, ABI 541/541.
Darwin and NucleicCore type-check
remain unrun under this Linux-only task's constraints.

*2026-10-21 (C5's app items built, committed in dbbcff7b4; plan §8.20).* Per workspace class (a scratch
container, a Linux VM, a macOS VM) the app has two switches, **off by default**: *Lend* (this Mac
serves the class) and *Borrow* (its chats may use another device's); the earlier borrow kill switch
stays the master. The SDK owns their meaning (`WorkspaceLeaseServePolicy`, `WorkspaceLeaseBorrowPolicy`,
`WorkspaceLeaseOfferBuilder`, `PolicyWorkspaceLeaseSpecResolver`); lending applies at the next launch
and turning a class off refuses the next offer at once. The grantor's `Delegates.workspaceLeases` is a
`WorkspaceLeaseServer` over the Mac's container and VM providers; `mac_vm_exec` and `linux_vm_exec`
run on a lender's guest through the same leased router as `linux_container exec` when this Mac was
turned away for the VM cap, cannot run VMs, or is under memory pressure (never a long-running
command). The grantor's gate tap hands a leased container's events, with the guest's `environment`
and coverage first, to `HydrangeaNode.noteLeaseTrace` under the lease owner's session, so B7 reads the
guest's evidence end to end; a leased VM has no gate there yet and reads as unobserved. The Mesh Viewer
lists held and lent leases with grantor, borrower, class, kind, state and the parked-edit count (a
lent lease without a session checkout is not yet listed). `workspace-lease/v1` gained
`input-ack-trace`, `event-heartbeat-stdin` and `event-grant-trace-through` for the keys §8.18–§8.19
added without a vector; every earlier vector and `protocol-abi` (541/541) are byte-identical,
convergence 549/0, purity 180 / 8. Linux: 20 new SDK and mesh tests pass; the app code is parse-checked
and its settings and viewer model type-check against the SDK; Darwin and the root NucleicCore
type-check are unrun.

**C6 Research: bespoke process checkpoints.** A design doc (`HYDRANGEA_CHECKPOINT.md`), then a
prototype. Since every workspace already runs in its own VM, checkpointing works at the VM level:
microVM snapshot and live migration (cloud-hypervisor), VZ saved state (configuration-exact;
same-architecture Macs), `vminitd`-assisted cgroup freeze with guest-side quiesce, and the
filesystem carried by convergence lanes. Goal: running tools and builds move along with a B2 step
handoff.

---

## Track D: Daemon and platform (third priority)

| Item | Size | Status |
|---|---|---|
| D1 `hydrangead` | L | in progress (plan [HYDRANGEA_HYDRANGEAD_D1_PLAN.md](HYDRANGEA_HYDRANGEAD_D1_PLAN.md); slice 1 committed fb553c68a: the SDK tool server `HydrangeaToolServer` with its lease golden, and a shell-only `hydrangead` with `--check`; slice 2 built 2026-10-16, uncommitted, Linux green: control protocol v1 (`HydrangeadControl`, CBOR envelope, corpus `fixtures/hydrangead-control/v1`), `SO_PEERCRED` auth, node control scope, `hydrangead control`; Darwin not run; slice 3 built 2026-10-16, uncommitted, Linux green: K2's host-kernel rung in the daemon (rung-2 `--check`, a container exec provider and gate coordinator, `workspaces.*` config, the unavailable-session cap, a `posix_spawn` launcher), real crun e2e; slice 7 built 2026-10-17, committed in d1095f98f, Linux green: packaging, i.e. the node's persistence rooted at `stateDirectory`, a systemd unit plus a rung-2 drop-in, a launchd plist (not run on Darwin), `hydrangead pair --open/--code`, and `hydrangead_<version>_<arch>.deb` installed and checked; slice 4a built 2026-10-18, committed in fdb386d96, Linux green: the registry on the SDK's `AgentPluginRegistry` linking the four plugin manifests (no backend constructor until A2 P11), `--check` plugin report, rooted LAN-port persistence; slice 4b built 2026-10-20, committed in 1e31334f2, Linux green: plugins run, i.e. the daemon's `BackendHostFactory`, the four plugins linked with per-session constructors, the session controller's installed arm streaming `AgentEvent`s over the additive control verb `sessionEvents`, approvals on the existing verbs, a real-binary e2e on a fake CLI; slice 5 built 2026-10-20, uncommitted, Linux green: a stored provider key into every run through the credential port, sessions persisted under the rooted node store and resumable after a restart (in process, over the socket and with the real binary), the node's session summaries, rung-2 container placement for sessions (a real-crun session exec); Darwin not run; the full per-session transcript on disk (retained until the session is removed) built later 2026-10-20, uncommitted, Linux green; slice 5b built 2026-10-21, committed in dc5f970e1, Linux green: provider login and OAuth refresh (the OAuth kinds stored as the providers' own credential files and served by the credential port, refreshed through the plugins' login flows before a run and on a timer, a rejected token reported as needs-login, `hydrangead login <provider>` with a paste flow, CLI only so the control corpus is unchanged); per-session Codex and Grok homes in rung-2 session containers built 2026-10-24, committed in fa71a9e63 (owner decision 2026-10-23: per-session homes, not one shared home); the node's credential delegate on the store and opt-in workspace lending built 2026-10-24, committed in 5e1912b94 (D1 plan §5; owner decision 2026-10-23: daemon opt-in only, the app never serves runs; enabled with `"leases": { "serve": ["sessionContainer"], "servesRuns": true }`); open: the refresh-token rotation question (Open questions 8), and the D2 package items (apt publish, amd64, real systemd, launchd run; the 65,536 open-file limit is declared in the unit and the plist in 1d4159613)) |
| D2 Retire `nucleicd` | M | todo |
| D3 SDK Phases 10, 12 and 13 | M each | todo |

**D1 `hydrangead`.** An executable linking the node, runtime plugins, workspaces and trace. A local
control endpoint over a Unix socket with its own version and fixtures, authenticated by peer
credentials (see [SDK_DESIGN §4](HYDRANGEA_SDK_DESIGN.md#4-daemon-readiness)). systemd and launchd
units; headless pairing by code; a `.deb` in the hydrangeaOS apt repo.

*2026-10-16 (slice 1 built, uncommitted; plan
[HYDRANGEA_HYDRANGEAD_D1_PLAN.md](HYDRANGEA_HYDRANGEAD_D1_PLAN.md), PROPOSED and IN PROGRESS the same
day).* Two pieces, per the owner decisions that the SDK owns the generic MCP server core with
approvals as its only built-in tool, and that `hydrangead` starts shell-only after D5 + L3:
- **`HydrangeaToolServer`** (new SDK target). `ToolEndpointServer` implements
  `HydrangeaToolEndpointPort`: streamable-HTTP MCP on loopback TCP and Unix sockets, every listener
  token-multiplexed; a lease binds a fresh bearer to a session and its callbacks, and release revokes
  it on every listener. `/mcp`, `/pre-tool-use` and `/shell-event` routes; SSE for blocking calls.
  Hosts fill a `HostToolRegistry`; `approve` is the only SDK tool. The approval round-trip is an
  in-memory broker, a permission-prompt bridge over any broker, and a gate in front of
  approval-gated host tools (fail-closed without a broker). `ToolServerEndpointBinder` is D5's
  binder over the server. The lease's shape is pinned by a new corpus,
  `hydrangea/fixtures/tool-endpoint-lease/v1/` (3 vectors: the lease plus every plugin-kit client
  rendering), and a transcription test equates it with the app endpoint's lease. No
  `ToolEndpoint.swift` change was needed.
- **`hydrangead`** (new `HydrangeadCore` library and executable). Its own `WorkspaceHost` (naming and
  policy from a JSON config, a delegate over its session table, no gate), `LinuxHostProbe(engines:
  .none)` folded into the host profile, a `WorkspaceExecAdapter` with only the host launcher and the
  SDK binder, a `HydrangeaRuntimeHost`, a plugin registry keyed by `BackendID` where all nine backends
  report "not installed on this host", a headless node, `hydrangead --check`, and a v0 control socket
  (lease, list and answer approvals).

Linux (scratch container, `--scratch-path hydrangea/.build/d1`): the whole package builds with
tests. HydrangeaToolServerTests and HydrangeadCoreTests pass 32 tests in 8 suites. The real
end-to-end also passes: the built binary's `--check` prints the ladder (no KVM, securityfs not
mounted, rung 3 chosen) and the profile (host offer only, shell-only coverage). The daemon then
starts with its sockets at mode 0600 in a 0700 directory, and a fake plugin client works over both
Unix sockets: it leases through control, runs MCP initialize and tools/list, blocks on `approve`,
sees the card on the control socket, answers it with an edited input, and gets
`{"behavior":"allow",...}` back. Release then 401s the token, and SIGTERM exits 0 and unlinks both
sockets. Purity is unchanged at 178/8, with zero hits in the new directories. Convergence is 549/0,
with protocol-abi 541/541 byte-identical. Darwin was not run. Found: `AgentBackend.id` is static, so
A2's `UnavailableBackend` stub cannot stand for nine ids (the registry throws instead). Next:
slice 2, control v1 (CBOR envelope, corpus, peer-credential auth); slices 3–6 follow A2 P9–P11 and
L2/K2.

*2026-10-16 (slice 2 built, uncommitted; D1 plan §3.5–§3.6).* The control endpoint is now v1:

- **Protocol.** A new SDK target, `HydrangeadControl`, depends on `HydrangeaProtocol` alone. A
  frame is a length-prefixed CBOR map `{"t", "id", "body"}`. A `hello`/`welcome` handshake carries
  the version and `verbs`. There are 19 request and 20 reply tags, and SDK wire types are reused for
  the bodies. Errors are typed, including `notInstalled(backend)`. Its own corpus is
  `hydrangea/fixtures/hydrangead-control/v1`, 39 vectors as CBOR and JSON; regenerate it only under
  `HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1`.
- **Auth.** The kernel reports each peer (`SO_PEERCRED`/`SO_PEERGROUPS`; Darwin `LOCAL_PEERCRED`).
  The daemon admits its own uid, and members of `control.allowedGroups`, primary or supplementary.
  Anyone else gets `unauthorized` and a close. File modes agree: 0600/0700, or 0660/0710 to the
  first allowed group.
- **Node control scope.** Pairing confirmations wait for the control socket, and approvals resolve
  on the brokers. A peer's input and starts go through a session controller. Per the owner decision
  it answers `notInstalled(backend)` for every backend, and also for input to a started or leased
  session.
- **v0.** It is kept for one release behind `control.legacyV0`, off by default.
- **CLI.** `hydrangead control <verb>` is a v1 client.

Linux (`--scratch-path hydrangea/.build/d1s2`):

- The whole package builds with tests. HydrangeadControlTests, HydrangeadCoreTests and
  HydrangeaToolServerTests pass 52 tests in 12 suites.
- The real end-to-end passes 45 of 45 checks. The client is a Python v1 client with its own CBOR
  codec. Along with a fake plugin on the tool socket, it covers:
  - the handshake and status;
  - a lease, with an approval round trip carrying an edited input;
  - `notInstalled` for input and for all nine backends' starts;
  - stop, then `unknownSession`.

  A real second uid (65534) is refused, first by the filesystem and then by peer credentials, and
  is admitted through a supplementary allowed group.
- Purity reads 180 hits with 8 UNCLASSIFIED, unchanged. The two new hits are the SDK control
  delegate's `setSessionAutoShip` and `setSessionShipBranch` method names, baselined MIGRATE as
  rename debt.
- Convergence is 549/0, and protocol-abi is byte-identical.

Found:

- A Linux node has no inbound listener (the LAN listener needs `Network`), so a Linux daemon cannot
  open or join a pairing yet. A node item, needed before slice 7 and D2.
- Durability's project key store fails to construct on Linux.

Darwin was not run. Next is slice 3, which waits on A2 P9.

*2026-10-16 (Linux node, uncommitted; D1 plan §4 findings 8 and 10).* A Linux node now serves and dials the mesh over NIO TCP (`NIOLANListener`/`NIOLANChannel`, same wire; no Bonjour off Darwin, so discovery is published addresses plus rendezvous), and its durability constructs (a self-contained receiver custody releases its own latch; flagged for owner review); a real two-node loopback pairing that syncs a session summary passes on Linux; Darwin not run.

*2026-10-16 (slice 3 built, uncommitted; D1 plan §3.7–§3.8).* `hydrangead` now carries K2's
host-kernel rung. The slice numbering moved: this is slice 3, "plugins run" (the "slice 3" in the
note above) is slice 4, and L2's microVM engine needs no slice of its own.

- **The rung.** The daemon builds K2's `HostKernelRung` from `workspaces.cgroupParent` and
  `workspaces.writerCgroup`, and `--check` reports rung 2 only when the kernel, the writer, the
  daemon's cgroup and `crun` line up. Otherwise the daemon is shell-only and says exactly why.
  Rung 2 also needs uid 0; an ordinary-user daemon stays shell-only.
- **The container provider.** A new `HydrangeadContainerExecProvider` serves `.container`
  placements over the engine. It binds the control socket before the container starts, so every
  relayed socket file exists first, and it restarts an idle container whose socket became a new
  file. A daemon-owned `HydrangeaGateCoordinator` is the engine's exec gate and its gate attachment.
- **Also.** `sessions.maxUnavailable` (default 32) caps unavailable sessions. The host launcher now
  spawns with `posix_spawn` and `waitpid`, so a child that leaves a daemon behind cannot hang it.
  The control listener no longer loses a refusal to a reset. `ControlStatus.rungBlocker` is the one
  additive protocol field (one corpus vector changed; the other 77 are byte-identical).

Linux (scratch container, `crun` 1.21, `--scratch-path hydrangea/.build/d1s3`, from a HEAD snapshot
because siblings' edits broke the live build):

- HydrangeadControlTests, HydrangeadCoreTests and HydrangeaToolServerTests pass 71 tests in 18
  suites, three runs in a row. The whole package builds with tests.
- In a root container with real `crun`, a daemon on a fake securityfs took rung 2, answered a v1
  lease, and ran an exec as uid 1000 in a busybox container, in its own `exec-…` cgroup, with the
  control socket bind-mounted. Stopping the daemon removed the container. The real binary's
  `--check` reports rung 2 blocked with the kernel-side reason here (no gate kernel) and chosen
  against a fake host tree. As uid 65534 the daemon runs shell-only.
- Purity 180/8, unchanged. Convergence 549/0, protocol-abi byte-identical.

Not run: a hydrangeaOS host kernel with the writer parameter (K2's QEMU item), and Darwin.

*2026-10-17 (slice 7 built, committed in d1095f98f; D1 plan §3.9–§3.10).* `hydrangead` is packaged and a
non-root daemon can pair.

- **Persistence root.** `HydrangeaNode.Configuration.persistenceRoot` (additive, nil by default and
  not encoded) roots the node's documents, secrets and legacy defaults below one directory;
  `hydrangead` passes its node store. Two daemons under one user and one `HOME` no longer collide,
  and a daemon under an account with no home (uid 65534) no longer fails its paired-devices gate.
  The app's `.live` path is unchanged.
- **Packaging.** A systemd unit (dedicated `hydrangead` user), an opt-in rung-2 drop-in (uid 0,
  `Delegate=yes`, the writer cgroup documented), a launchd plist (parsed, not run on Darwin) and
  `packaging/deb/build.sh`, which built a 27 MB arm64 `hydrangead_0.4.0_arm64.deb`. Installed with
  `dpkg -i` in a scratch container, `hydrangead --check` and a v1 `status` run from the unit's own
  `ExecStart` as the service account. systemd itself did not run.
- **Pairing.** `hydrangead pair --open` prints the code and waits for the device (y/N at a
  terminal), `hydrangead pair --code <code>` joins. Two real daemons as a non-root user paired.
- **A bug the non-root e2e found** (`HydrangeaMesh/NIOLANTransport.swift`): TCP_NODELAY was set at
  `SOL_SOCKET`, where its value 1 is `SO_DEBUG`. A root process set that silently; any other uid got
  `EACCES`, so a non-root node could neither dial nor accept over NIO LAN. Fixed (two tokens).
- Purity 180/8, convergence 549/0, corpora byte-identical. Darwin not run.

*2026-10-18 (slice 4a built, committed in fdb386d96; D1 plan §3.11).* `hydrangead` links the four agent plugin
targets and reports their availability; backends still do not run (A2 P11).

- **Registry.** `HydrangeadPluginRegistry` now conforms to the SDK's `AgentPluginRegistry` (A2 P9e).
  It links the Claude, Codex, Grok and ACP manifests as *pending* (no constructor yet), so every id
  answers the SDK's `<id> is not installed on this host`. `--check` lists each linked plugin with
  the ids it serves, then each id's availability; the control session-start path returns that text
  with the requested id. No verb or fixture changed.
- **A finding closed:** the NIO/LAN listener's remembered port (`nucleic.sync.lanPort`) is written
  below the rooted node's directory when `persistenceRoot` is set (a defaulted
  `HydrangeaLANPortStore`); the app's path still uses the user defaults.
- Purity 180/8, convergence 549/0. Darwin not run.

*2026-10-20 (slice 4b built, uncommitted; D1 plan §3.12–§3.13).* `hydrangead` runs the agent plugins:
a session started over the control socket (or by a paired peer) runs on a real plugin backend, and a
client follows its events.

- **Host.** `HydrangeadBackendHostFactory` is a `BackendHostFactory` over the daemon's runtime host
  (per-session approval brokers, the SDK tool server as endpoint and approval server, a credential
  port over the rooted secrets, the workspace adapter). `HydrangeadPluginRegistry` links Claude,
  Codex, Grok and ACP as `LinkedAgentPlugin`s whose constructors are built per session, from the
  plugins' plain host data plus `plugins.*` in the configuration file. Host runs launch through the
  daemon's `posix_spawn` launcher.
- **Sessions.** `HydrangeadSessionController`'s installed arm starts a backend, runs a turn per
  process (start, then resume on the native id; follow-ups queue while a turn runs), interrupts,
  and stops. Every `AgentEvent` is filed under a daemon cursor and read with the new control verb
  `sessionEvents` (a read from a cursor that can wait), `hydrangead control events|follow`.
  Approvals a backend raises are on the existing `approvals` / `approvalResolve` verbs.
- **Protocol.** `sessionEvents` is an additive v1 tag: 4 new corpus vectors and one changed
  (`reply/welcome`, whose verb list is derived); the other 76 and `protocol-abi` are byte-identical.
- **Validation.** Linux: 102 tests in 24 suites (including real plugin backends over shell and
  Python fake CLIs, a Claude approval round trip, a purity test of `HydrangeadCore`), and a real
  `hydrangead` binary driven by `hydrangead control` against a fake `codex`. Purity 180/8,
  convergence 549/0. Darwin not run. Left: the rung-2 container placement, node-side session
  observation, and a stored provider key into a cold run (slice 5).

*2026-10-20 (slice 5 built, uncommitted; D1 plan §3.14–§3.15).* The three items 4b left, and a stored
provider key into every run; the software half of D2's runner switch is now in the daemon.

- **Credentials.** The daemon wraps the two ports a backend launches through (the host launcher and
  the workspace port) so each merges the kit's `agentEnvironment(for:placement:)` into the process
  spec: a `credential.<kind>` file under the rooted secrets reaches a first turn, a resumed one, a
  host run and a container exec. No plugin changed. Provider login and OAuth refresh (A2 P10) are
  not done.
- **Sessions survive a restart.** The session table and the latest `sessions.eventBacklog` events of
  each are on disk under `<stateDirectory>/node/hydrangea/sessions/`; `stopAll()` (daemon stop) ends
  the agents without finishing the sessions; the next start brings them back under the new open
  state `resumable`, and the next input resumes the provider's session. Tested in process, over the
  real control socket and with the real binary (SIGTERM, restart, `control input`).
- **Observation.** `HydrangeadNodeObservation` lists the daemon's sessions as `SessionSummary` (no new
  field; the pin is untouched), with a snapshot and a transcript batch from the same ring.
- **Rung 2.** On the host-kernel rung a session's `RunSpec`/`ResumeSpec` carries its container
  (`HydrangeadSessionPlacement`); the plugins exec in it through the container provider with the
  session as lease owner. A real-crun e2e ran one session turn in its container with the stored key
  and removed the container at stop.
- **Validation.** Linux (a scratch container, root with crun, busybox and cgroup2): 116 tests in 25
  suites, three clean runs. Purity 180/8, convergence 549/0; `hydrangead-control/v1` and
  `protocol-abi` byte-identical (no body gained a field). Darwin not run. Left for D2: apt publish and
  `amd64`, the unit under a real systemd, the launchd plist on a Mac, the runner client's move to
  the v1 verbs, a durable transcript, login and refresh.

*2026-10-20 (D1 durable transcript, uncommitted; D1 plan §3.16).* The store now keeps each session's
complete `<id>.events.jsonl` (no trim) until the session is removed, with a sparse (cursor, offset)
index so `sessionEvents` and the node's `transcriptBatch` serve any cursor from disk when it falls
before the in-memory ring (still `sessions.eventBacklog`). Supervisor default pending the owner's
call on decision 6 below: retain until removal. A torn last record is dropped on load with a log
line; cursors stay monotonic across restarts; `missed` appears only for a cursor before what disk
holds. No wire body changed (`hydrangead-control/v1` byte-identical). Linux green, Darwin not run.

*2026-10-21 (D1 slice 5b built, committed in dc5f970e1; D1 plan §3.17).* Provider login and OAuth refresh (A2
P10) on the daemon, the credential half of D2. The OAuth kinds are stored in the rooted secrets as
each provider's own credential file (0600, plus a status file) and served by the credential port:
Claude's access token in `CLAUDE_CODE_OAUTH_TOKEN` (host or container), a daemon-kept
`CODEX_HOME`/`GROK_HOME` for a host run. Each login is refreshed through its plugin's
`AgentLoginFlow.refresh` before a run and on a timer; a rejected refresh token marks the kind needs-login
(`--check` and `control status` say so, the port stops serving it). `hydrangead login <provider>`
signs in with no browser on the host: it prints the consent address and takes the pasted code or
redirect address. CLI only: no control verb was added, so `hydrangead-control/v1` is byte-identical.
Linux green (34 new tests, a real-binary login/refresh/rejection run against a fake token server),
purity 180/8, convergence 549/0, protocol-abi 541/541; Darwin not run. Left for D2: Codex and Grok
logins inside rung 2 session containers (the daemon's home mounted per backend), the node's
credential delegate on this store, one real provider sign-in.

*2026-10-22 (Canary-readiness wave, committed on dev; dev HEAD 139513437).* The Canary cut is no longer
blocked by the test gate.
- **225afcb38d:** `make release-canary` crashed swift-frontend (6.4 2026-07-14 snapshot, `-O` IRGen "Cannot
  dereference a null Type!") on `RunLeasePeer.call`. Restructured; release builds verified for
  HydrangeaRuntime and the whole SDK. Gotcha `ReleaseIRGenContinuationTaskCrash`.
- **The full Darwin root test run** (4,029 tests, 159 issues): 123 of 130 failing tests were collateral from
  one EMFILE cascade. The test process reached about 4,870 descriptors against a 4,864 soft limit: 308
  knowledge stores opened under the owner's real `~/Library/Application Support/Nucleic/projects`, 3
  transcript handles per never-stopped session (the third added by the settled-snapshot fix fc7bd1eb6a), and
  two CredentialMeshTests purge stores retrying all run. No code under test regressed; all 22 cascade suites
  had 0 issues when not starved.
- **961402fc07:** seven test-side fixes (ContextSwitch expectations move to Sonnet 5.5 xhigh per fea2f6de3b;
  vertical-slice `fallbackCloneURL` expects nil; a purpose-prompts fixture row relabelled `quickFix`; the
  PurposeMLClassifier gate skips without its gitignored data; the retention test waits for
  `disposition == .completed`; `beginSessionStorageCompression` logs a failed compress instead of `try?`).
- **1dbc440882:** HydrangeaProtocol `FileDescriptorLimit` raises the soft `RLIMIT_NOFILE` at Nucleic app and
  `hydrangead` startup (launchd gives GUI apps 256, systemd 1024; nothing raised it before).
- **34c34aba7:** `GitRunner` throws `GitError.spawnFailed` when a stdio pipe cannot be created instead of
  letting git inherit stdout and return empty output (`NvrsionTrunk.blobSha` returned "" 734 times in the
  cascade); `blobSha` now returns nil when git could not run.
- **139513437:** `run-tests.sh` raises `ulimit -n 65536`; the `KnowledgeStoreManager` process root lets tests use a
  temp root; `AppStore.stopForTesting()`; CredentialMeshTests `PurgeStoreReaper`; `KnowledgeStoreIsolationTests`;
  `make list-stray-knowledge-stores` (list-only; owner-gated, see Open questions 7).
- **Result:** full Darwin `make test` 428 s (was 1,265 s), zero errno 24; 15 remaining failures, all
  load-sensitive flakes that pass in isolation (recorded in the knowledge graph). The
  HydrangeaMaterializationMacVerticalSliceTests local-only timeout passed 3/3 in isolation.
- **Follow-ups:** `LimitNOFILE=65536` in `hydrangead.service`; `SoftResourceLimits`/`NumberOfFiles` in the
  launchd plist; open the settled and render-index appenders per write so an idle session holds 1
  descriptor instead of 3; `obsidianSyncService` still uses `NucleicPaths.projectDataDirectory` directly (not
  yet on the temp root); 132 `AppStore(...)` test call sites still hold their sessions until exit.

*2026-10-24 (follow-ups, D1/D2, C4/C5 and perf wave, committed on dev; dev HEAD 5e1912b94).* The
2026-10-22 follow-ups are done, the release gate passes, and the C4, C5 and D1 items below landed.
- **Release gate:** two consecutive full Darwin `make test` runs with zero failures (3,457 Swift
  Testing plus XCTest tests; the only known issue is the intentional `withKnownIssue` in
  `nodeOverrideGateBoundsTheWaitAndNamesTheHolder`).
- **File descriptors.** 1d4159613: `LimitNOFILE=65536` in `hydrangead.service` (the rung-2 drop-in
  inherits it) and `SoftResourceLimits`/`HardResourceLimits` `NumberOfFiles` 65536 in the launchd plist
  (documentation per its README); the value equals `FileDescriptorLimit.defaultDesiredLimit`.
  9f70668dd: `TranscriptRenderIndex` opens the render-index and settled-history sidecars per write
  (`AppendOnlyFile`, `O_APPEND`, no `O_CREAT`) and releases at `sync()` and `close()`, so an idle chat,
  even one waiting on an approval, holds only `transcript.jsonl`; one deliberate difference: `sync()`
  after an external invalidate throws `ENOENT` and disables the sidecar. 3fa0fd6a6:
  `obsidianSyncService(for:)` puts its state beside `knowledge.sqlite` under whichever root the graph
  uses, and `KnowledgeStoreManager.projectDirectory(for:)` is a pure seam. 492a779d9:
  `AppStoreTestScope` (a task-local scope, bound by `IsolatedContainerSettingsTrait`) stops every
  `AppStore` built under isolated settings when its test ends (30 s timeout per stop); no errno 24.
- **Flakes and lanes.** bebb853b2: the fifteen load-sensitive tests wait on conditions instead of
  wall-clock windows (`firesEventually`, `waitUntilBetweenTurns`, `disposition == .completed`, the
  `GitRunnerTimeoutTests` holder at 5 s), and `AppStoreHydrangeaFixture` binds the Hydrangea node
  override only to an explicit probe or a held gate. df6733f79: `removeAsideCopies` stops at the
  resolved root, so `/var` vs `/private/var` no longer deletes the namespace root on macOS (B5 plan
  §13).
- **C5.** 3ec554ae6 (per-project borrow, owner: keep both checks), 6da523d63 (`servedLeases()`) and
  72be88006 (VM-guest launcher evidence and the lease-tap coverage fix) close the §8.16/§8.20 open
  items; the guest-agent feed and the kernel facets for leased VMs wait for D4+M3 (C5 plan §8.22).
- **C4.** 821070a8c: the macOS-guest Endpoint Security host side behind a runtime capability check,
  with the pinned `es-events` wire and corpus, the pump, and `shellOnly` with gate `es:absent` on
  shipping builds; Brief F is deferred to D4+M3 (C3 plan §6).
- **D1/D2.** fa71a9e63 (per-session Codex and Grok homes in rung-2 containers; residual: a login made
  after a container exists reaches it only after stop and recreate) and 5e1912b94 (the node's
  credential delegate over the store, daemon opt-in lending with a run-capable resolver); owner
  decisions 2026-10-23 as in the D1 row. D2 residuals: `approve` scope suffices for provisioning, and
  the auth statuses claim a provider installed without checking its CLI (D1 plan §5).
- **Perf.** 0be5f01d8 `LaneCapturer` (Canary 1020 runaway): linear scope matching, scope before
  `stat`, chunked pathspecs with an unscoped fallback, a capture concurrency cap of 3 (B5 plan §13);
  a 5,000-path scope on a 20,800-file tree walks in 0.19 s (was 11.2 s). 58c8da50c
  `NucleicProjectionFoldMemo` (Canary 1021 main-saturation): a per-host fold memo and decoded-facet
  cache owned by `NucleicProjectionEngine`, so a change burst re-folds only the hosts that changed
  (6-host, 2,496-session mesh with one host changed: 32 ms, was 133 ms in debug); coalescing is
  untouched. c4266c257: the `cmd=` field of the `CMDTRACE` line goes through
  `CommandLabelRedaction.redact`, closing the path-prefix hole found by the 1021 soak check.

**D2 Retire `nucleicd`.** Migrate existing `nucleicd` stores in place (the frozen `carbon/` rules
apply). The runner image switches to `hydrangead`. The Nucleic app keeps its in-process node
until [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) Stage 2 (owner decision 2026-11-08),
which makes the app a client of the machine's single `hydrangead` after D2 and T1-T3. T7 (the runner
wave of Track T) is shared with D2.

**D3 SDK Phases 10, 12 and 13.** `cloud/nucleic-edge` moves into `hydrangea/` (the relay is needed
now; the runner control plane can wait for Track E). iOS consumes the SDK (unblocks B8). Windows
`HydrangeaProtocolC` moves into the package.

---

## Track E: Scale and outage (deprioritized)

Pulled forward, each cheap only because it rides on a change already in flight:

- **E-a:** a `failureDomain` presence field (user-set or auto, e.g. site/region) ships with B1's R8
  presence change. One wire round instead of two.
- **E-b:** failure-domain-aware replica placement (spread R across domains when possible) ships
  with B8's `HydrangeaPlacement` change. B6 already prefers a standby in another domain, so a
  one-region outage is largely handled by B4 + B6.

Later:

- **E1:** stop every pinned always-on runner from holding every project (cap pinned replicas,
  rendezvous among them).
- **E2:** presence and roster scaling (gossip instead of all-pairs), relay room limits, load tests
  at 100 and 1,000 nodes.
- **E3:** runner pool autoscaling without the 1–16 `maxRunners` clamp; a multi-region control
  plane.
- **E4:** whole-region outage drills.

---

## Track S: Shared state ("same on every device"; owner decision 2026-11-01)

Goal: a Mac's configuration is the same on every Mac of the account. The owner reported on 2026-10-31
that git configs and other "same across all devices" files do not sync. Scouts established that nothing
syncs `~/.gitconfig`, `.git/config`, the `~/.claude` seed files, MCP configs or app preferences;
`SyncedSettings` carries one boolean and a Mac's `PeerClient` drops `HostMsg.settings`, so even that
never syncs Mac to Mac; and the Managed Git bundle syncs only when the auth mode is not none. Track S
replicates the owner's set across Macs: `~/.gitconfig`, per-project `.git/config`, Nucleic per-project
settings, the Managed Git bundle, the `~/.claude` seed files, MCP and agent configs, and app preferences.
Credentials, SSH keys and structural secret locations are never replicated; executable entries are held
for confirmation on the receiving Mac.

Owner decision (2026-11-01): "the same-across-all set is ~/.gitconfig, per-project .git/config, Nucleic
per-project settings, the Managed Git bundle, the ~/.claude seed files, MCP and agent configs, and app
preferences."

| Item | Size | Status |
|---|---|---|
| S1 Shared home files (~/.claude seed, ~/.codex, MCP files; ~/.gitconfig as keys) | L (17 d) | planned (2026-11-01) |
| S2 App preferences (per-key versioned map between Macs; 3-key phone projection via SyncedSettings) | M (7.5 d) | landed 2026-11-05 (`132b1787e`); open: phone projection of three display keys, Settings attribution captions, migration adopters beyond the launch reconcile |
| S3 Nucleic per-project settings (keyed by repo identity; dormant until registered) | S (4 d) | landed 2026-11-04 (`ffed45aee`); open: held-entry UI, leave-mesh reset call, `canShareState` bit; the S3 consumer gate is restored in the wave after 1040 (owner, 2026-11-10); S3 gate restored 2026-11-10 (`2a9da7c77`) |
| S4 Per-repo .git/config (portable allowlist; whole-batch git config writes with backup) | M (5 d) | planned (2026-11-01) |
| S5 Managed Git bundle verification (diagnostic, viewer row, inactive-adopts fix) | S (2.5 d) | landed 2026-11-03 (4a80d1757); follow-ups open: presence-only Keychain query, unpair prune |

Transport: `org.hydrangea.shared.files` + `org.hydrangea.shared.values` live views behind `canShareState`,
own corpora, protocol-abi unchanged. Design: `hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md`.
Needs (all on dev): credential mesh, B5 lane parts, SDK live views; A6 independent.
Total 36 eng-days; 13 owner decisions with defaults (§13 of the design).

**Acceptance (MS)** (a Track S line, not a row of the video-beat milestone table): an edit to a shared
config, preference or project setting on one Mac reaches the other Mac and new sessions on both within
10 s on LAN, except within 45 s for `.git/config`. Status todo; independent of M0–M6.

**Owner decisions (S §13): all 13 defaults ACCEPTED as written on 2026-11-10.**
1. Direction: the managed copy, with source and apply per file group; first captures reviewed.
2. Apply defaults: off for the first canary, then on for the `~/.claude` groups; `~/.gitconfig` stays off.
3. Seeding Mac: octopus.
4. Caps: 1 MiB per file and 32 MiB per set; the `skills` group is the likely overflow.
5. A Mac missing a plugin payload: hold the plugin config and offer an Install action.
6. `hostExecEnabled`: per Mac, as a security setting; `hostExecAutoApprove` syncs, but a widening change is held on each receiving Mac.
7. "Branch flow": `autoShipBranch` plus the nvrsion settings.
8. Resuscitation opt-out: per host; syncing it would make "not rescuable" apply to the whole account.
9. S4 on runners: Macs only.
10. MCP secret values: a sealed `mcp-secret-bundle` kind, Macs only (alternative: sync refs only).
11. S5 fix: an inactive Mac adopts an active bundle, with a local "Keep Managed Git off" override.
12. The `repoConfig` kill switch: off for one canary.
13. Host-git injection (`GIT_CONFIG_GLOBAL`): off on every Mac; offered per Mac, for atlas's `services`.

---

## Track T: Node tenancy (owner decisions 2026-11-08)

Goal: more than one program can share a machine's Hydrangea node, and third-party headless agent
products can join the mesh as first-class but constrained devices. Today the Nucleic app owns its
in-process node and `hydrangead` serves one control client. Track T makes `hydrangead` the shared
local daemon (Stage 1) and then makes the app one of its clients (Stage 2).

Owner decisions (2026-11-08):
- **Staged, both.** Stage 1: external programs attach to a local `hydrangead` over its control socket,
  or run their own node or embed one as separate devices. Stage 2: the Nucleic app becomes a client of
  the machine's single `hydrangead`. This pulls forward the post-D2 option and supersedes D2's "later
  option" and the timing of open question 3.
- **Four rights.** A third-party headless agent product may hold all four rights as pairing-time
  grants: view sessions and data (`mesh.view`), dispatch work to Macs (`mesh.dispatch`), act as a
  runner (`mesh.runner`), and receive user credentials (`credentials.receive`).
- **Default kind `headless`** (second round). `hydrangead` defaults to `PeerKind` `headless`; the owner's
  runner boxes keep `cloud` by setting `node.kind = cloud` explicitly before they run a T2 build, since
  exact-`.cloud` project-key delivery depends on it. Correction 2026-11-10: since owner decision l of 2026-11-10, an existing
  `hydrangead` install that has an identity and no `node.kind` keeps `cloud` (sticky kind) and logs a warning, fresh installs
  default to `headless`, and machines running `nucleicd` are unaffected.

| Item | Size | Status |
|---|---|---|
| Stage 1 (T0-T9): same-Mac groundwork, multi-client control socket, grants and guest trust, Mac enforcement and UI, view API, dispatch, credentials, runner (T7, shared with D2), non-Swift clients, acceptance | about 82 eng-days (**updated 2026-11-15, second set:** it was 66.75 until the owner accepted T5 at its breakdown, 23.25 as T5a 6.5 and T5b 16.75 against 9.5, +13.75, and T7 at 11.5 against 10, +1.5: 66.75 + 13.75 + 1.5 = 82; 66.75 was 57.5 until earlier the same day, when the owner accepted T4 at about 9.75 against 4, +5.75, and G-W12's 3.5 in T5, so T5 was 9.5 against 6: 57.5 + 5.75 + 3.5 = 66.75; 57.5 was 52 until 2026-11-11: T3 was re-estimated from 6 to about 11.5 after its work breakdown, and 52 - 6 + 11.5 = 57.5) | planned (2026-11-08); wave T0: landed in code 2026-11-09 (`76d28513e`), owner step pending (agent install and `--check` on a Mac); SDK changes approved 2026-11-10 (design §6 items 1 to 10 and 12), T1 starts in the next wave; wave T1 landed in code 2026-11-10 (`82f1dedb4`); wave T2 (grants and guest trust, the first mesh wire changes) landed in code 2026-11-10 (`d44d1ff004`; see '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1'). Correction 2026-11-10 (owner decision l, second round): runner boxes no longer need `node.kind=cloud` set first. An existing `hydrangead` install that has an identity and no `node.kind` keeps `cloud` (sticky kind, `<stateDirectory>/node-kind`) and logs a warning; fresh installs default to `headless`; boxes running `nucleicd` are unaffected; wave T3 (guests: Mac enforcement and UI) planned 2026-11-11 in the tenancy plan's section 7.1 in six parts (T-A Mesh, T-B Node, T-C `AppStore.swift` with one writer, T-D the rest of `NucleicCore`, T-E UI, T-F iOS), and landed in code 2026-11-13 on the branch (`3cb97fdb10`; the review rules T3-13 to T3-20 and the owner's decisions of 2026-11-12 in `5b6d2f30a6`; the third T3 SDK addition, the local-renderer flag on `SyncHost.beginPairing`, owner decision z, built in `e06db41aee`; see '2026-11-12 and 2026-11-13: tenancy wave T3, vault wave V2, transport hardening, and follow-ups in verification'), in no build yet, with the owner drill pending (needs `hydrangead install --user` on octopus); size about 11.5 eng-days (T-A 3.75, T-B 2, T-C 1.75, T-D 1, T-E 1.75, T-F 0.75, build and fixes 0.5); the two T3 SDK additions (`canEnforceGuests`, `guestProjectKeys()`) approved in the second decision set and rules u to y in the third (see the Decisions table); T3 also closes the deny-by-default gap for guests at the SDK live views (see '2026-11-11 Canary 1042 soak, 1043 slices, T3 and V2 work breakdowns, Track G G0'); open after T3: the items listed in the 2026-11-12 and 2026-11-13 entry, among them the unnumbered wire change for how a Mac-signed approval answer reaches the Mac (owner decision D13), needed before T5; wave T4 (a read-only view of the mesh for local programs on `hydrangead`, parts V-A, V-B and V-D of the tenancy plan's section 7.2) landed in code 2026-11-14 on the branch (`5883d03b19`; see '2026-11-14, later: tenancy wave T4, the input-result change and a test fix'), in no build yet, at about 9.75 eng-days against 4, a size the owner accepted on 2026-11-15; vault wave V3 landed in code 2026-11-14 (`e93cccff0c`) and is not wired; T5 no longer waits for the owner: on 2026-11-15 the owner decided WQ5 to WQ8, WQ10 and WQ11 and approved G-W12, G-W1 and G-W2 (gateway plan D16 to D22; G-W12's lease half waits for G-W3), approved the two additive control error codes of rule T3-26 (tenancy decision ag, built in T5), kept `repoKey` for a guest granted all projects as built (decision ah), and accepted G-W12's 3.5 eng-days in T5 (see the Decisions table). T5's work breakdown was written the same day (tenancy plan section 7.3, `77d1775ed`, revised after a critic pass): T5 is split into T5a, steering from `hydrangead` (about 6.5 eng-days), and T5b, guest starts on the Mac (about 16.75), 23.25 in all, accepted at breakdown. The owner then answered TQ1 (yes), TQ2 (settled by the order), TQ4 and TQ5 (tenancy decisions ai to ak; Decisions table): the order is E1, T5a, V4, then T5b, with the proxy-secret wave and E4 built before T5b so that it opens when it lands; `mesh.dispatch` leaves the default rights with a migration; the twelve control bodies are approved. Still open, asked when T5b's wave comes up: TQ3, TQ6, TQ9, TQ10. Nothing of T5 is built |
| Stage 2 (T10-T15): control v2 and delegate bridge, node host switch, lock table in the daemon, mirror store, durability, custody and lanes, identity and lifecycle, acceptance and soak | 44 eng-days | planned (2026-11-08); starts after D2 and T1-T3; control v2 (design §6 item 11) and the `HydrangeaLockClient` seam are not yet approved and return when Stage 2 is designed in detail |

Design: `hydrangea/docs/HYDRANGEA_NODE_TENANCY_PLAN.md` (§12 holds the tracker summary).
Stage 1: `hydrangead` is the shared local daemon (multi-client control socket with view, dispatch,
runner and credential verbs, JSON lines). External programs are `headless` guest devices with signed
grants; guests never introduce, are never auto-pinned at control, see a filtered roster, and reach only
`canHoldGuests` Macs. Pairing trust is independent of the declared kind: the pairing sheet asks member
or guest for every new device, and guest status overrides kind at every recipient site (session
ownership, credential and project-key delivery, transfer, dispatch, lanes, vault executor admission).
Guests are paired only by Macs on the T2 build or later; a pre-T2 Mac paired directly to a guest still
pins it at the requested scope (a recorded risk). Stage 2: the app is the primary client of one per-user `hydrangead` (bundled,
Team-ID signed) serving delegates over control v2, with the in-process node kept as a fallback behind
`nucleic.hydrangea.nodeHost`. Wire changes need owner approval (`PeerKind` `headless`, trust and
`GuestGrant` on roster entries, `requestedGrants` and `grant` in Hello and Welcome, `canHoldGuests`,
`startedByDeviceID`, `RunnerPresence` isolation, the dispatch delegate split, control v1 tags,
`json.sock`, control v2): approved 2026-11-10 except control v2. Total about 101.5 eng-days (it was 96, Stage 1 52 plus Stage 2 44; on
2026-11-11 the T3 work breakdown raised T3 from 6 to about 11.5, so Stage 1 is 57.5 and 57.5 + 44 = 101.5; the Order and milestones totals
and the tenancy plan's own wave table still carry 96); all 15 owner decisions accepted with their defaults on 2026-11-10. **Updated
2026-11-15:** about 110.75 eng-days (T4 4 to about 9.75 and T5 6 to 9.5 on the owner's acceptance, so Stage 1 is 66.75 and 66.75 + 44 =
110.75); the tenancy plan's §12 summary carries it, and its §7 wave table still carries 4, 6, 57.5 and 101.5. **Updated again
2026-11-15 (second set):** about 126 eng-days (T5 9.5 to 23.25 as T5a 6.5 and T5b 16.75, +13.75, and T7 10 to 11.5, +1.5, so Stage 1
is 82 and 82 + 44 = 126); the tenancy plan's §7 wave table and §12 summary carry the same figures.

**Dependencies.** Stage 2 starts after D2 and T1-T3. T7 is cross-listed under D2, which retires
`nucleicd` in favour of `hydrangead` as a runner. Track V's V4 depends on Track T's `headless` kind and
`credentials.receive` grant for headless delivery. Track G (2026-11-11): gateway G1 needs T3 to pair the
gateway as a guest, gateway G3 wraps T4's view layer, and gateway G4's Mac half (the tainted-session profile
for every guest-started session, owner decision D3) ships in T5's build. See [Track G](#track-g-external-agent-gateway).

**Placement (2026-11-09).** The waves are interleaved with existing items, not run after them (owner,
2026-11-09). Each rides with the item it shares work or a prerequisite with:
- T0 (3): now, beside the B9 W4 two-Mac drill and the 1036 soak; small and independent. Its first Darwin
  launchd run is D2's launchd item, counted once (0.5).
- T1 (5): with D1's open items, beside moving the runner control plane to the v1 verbs.
- T2 (7): after T1 and before D2's runner image switch, so the runner boxes get `node.kind = cloud` when D2
  rebuilds them, before any T2 build reaches them. Correction 2026-11-10: since owner decision l of 2026-11-10, an existing
  `hydrangead` install that has an identity and no `node.kind` keeps `cloud` (sticky kind) and logs a warning, fresh installs
  default to `headless`, and machines running `nucleicd` are unaffected.
- T3 (6, about 11.5 since the 2026-11-11 work breakdown): after T2, landing before D2 closes because Stage 2 reuses T1-T3; its S1, S2 and S3 guest rules
  follow those items' app waves. +G0 beside it (2026-11-11); the gateway pairs as a guest from here.
- T4 (4; about 9.75 as built, accepted 2026-11-15): with the Track S S2 and S3 follow-ups, since `meshValues` and `meshProjectSettings` serve S2's
  values map and S3's project settings. +G3 (2026-11-11): gateway G3 wraps its view layer, so T4 is built as
  an in-process node view layer that both the control verbs and G3 call.
- T5 (6; 9.5 with G-W12's 3.5, accepted 2026-11-15; 23.25 since its breakdown, accepted the same day, as T5a 6.5 and T5b 16.75): with D2, because its delegate split is T7's prerequisite. + gateway G4's Mac half (owner decision
  2026-11-11, D3): the Mac-side guest start gate also applies the tainted-session profile, so no Mac build
  accepts an unrestricted guest start; G-W1 and G-W2 are approved before T5 starts. **Order (owner, 2026-11-15, tenancy decision ai):**
  vault E1, T5a, V4, then T5b. T5a (steering from `hydrangead`; no Mac change) follows E1 and precedes V4; T5b (guest starts on the Mac,
  with G4's Mac half) follows V4 and the vault plan's proxy-secret wave and E4, which are built before it so that it opens when it
  lands instead of shipping closed; where exactly those two fall between V4 and T5b is the supervisor's to place.
- T6 (5): with S1's `mcp-secret-bundle` kind (Macs only, so the guest recipient filter excludes it) and
  Open question 8, which sets its rotation default; its vault part follows Track V's V2.
- T7 (10; 11.5 since 2026-11-15, +1.5 for the daemon's dispatch source delegate and parking, which T5 no longer builds, tenancy rule T3-29): is D2's runner switch, counted once (2.5 of D2's baseline 5).
- T8 (3): any time after T1, beside T2 and T3. +G1 (2026-11-11): both are `hydrangead`'s outward client surfaces.
- T9 (3): with D2's acceptance (M4); drills A to D share its Linux two-node setup and Darwin `make test`.
- Stage 2 (T10-T15, 44): starts after D2 and T1-T3 and overlaps the conversion. T10-T14 run in the
  conversion's owner-step tail with `nucleic.hydrangea.nodeHost` left at `inProcess`, so the M1 and M2
  drills still measure the in-process node; T15's canary soak with `daemon` on both Macs follows the
  conversion, because the node host flip is judged against the converted build.

**Acceptance.** The drills of the design doc §8. Stage 1: drill A (two processes on one Mac), B
(third-party device), C (old-build floor), D (two products on one daemon), run in T9. Stage 2: drill E
(the app as a client, including `kill -9` of the daemon mid-turn and the flip back to in-process) and
drill F (fold budget on the 6-host, 2,496-session fixture), run in T15 with one canary soak.

---

## Track V: Credential vault and fill broker (owner decisions 2026-11-08)

Goal: a user's logins live in a Hydrangea-owned vault that agents can use without ever reading them.
Hydrangea owns the vault and the fill-broker contract; `hydrangead` serves it, so no Nucleic install is
required. Agents hold session handles and call `credentials_list`, `credentials_fill` and
`credentials_request_operator`; there is no read verb, and fills happen only through host-trusted
executors into verified secure fields, never by code in the agent container.

Owner decisions (2026-11-08):
- **Ownership.** Hydrangea owns the credential vault and the fill-broker contract, with no Nucleic
  install required. Nucleic ships one executor (the VM guest accessibility agent) and the Mac UI; agent
  products ship their own executor and UI against the same contract.
- **Consent.** Fill consent is a per-entry standing grant bound to a site or app, with an
  executor-verified secure field. Per-use approval remains a stricter per-entry option.
- **No host keystrokes** (second round). Secrets are never typed through host-side synthetic
  keystrokes; a fill is set only through the guest accessibility agent after it attests the field, with
  the host blocking other input meanwhile, and an app with no accessible secure field falls back to
  operator handoff. Owner clarification (2026-11-10): the ban covers host-side synthetic keystrokes only, and in-guest typing into the attested process (`CGEventPostToPid`, under the input lock, focus re-checked) is allowed when a field cannot be set through accessibility.
- **Tier B base** (second round). Tier B is a separate hardened macOS base image (non-admin `agent`
  user, lockdown profile: no exec tool for the session, DevTools and scripting disabled); sessions that
  hold standing-grant fills boot from it, and today's base is unchanged.

| Item | Size | Status |
|---|---|---|
| Core (V0-V8 with V5b): spike 2, store and model 5, replication 6, broker and tools 6, `hydrangead` 3, macOS guest executor 7, Tier B base image 5, Linux AT-SPI executor 4, Nucleic Mac UI, wiring and Nucleic-side vault tools 8, acceptance with the cross-host computer-use relay 6 | 75 eng-days (**updated 2026-11-15, second set:** 63 until the owner accepted V4 at 15 against 3, +12, at its breakdown, vault plan section 6.3.8: 63 + 12 = 75, and 2 + 5 + 6 + 16 + 15 + 7.5 + 5 + 4.5 + 8 + 6 = 75; V4b, lease renewal at 4 to 5, stays proposed and is not added, 79 to 80 with it; 63 was 52 until earlier the same day, when the owner accepted V3 at 16 against 6, +10, and V5 and V6 at 0.5 more each, as the vault plan's section 6.2.8 states; in this list V4 is 15, V3 is 16, V5 7.5 and V6 4.5) | planned (2026-11-08); wave V0 DONE 2026-11-10 (run from the Orchestra session under the owner's one-time exception to the no-VM rule; results in `docs/spikes/VAULT_V0_RESULTS.md`); SDK changes (design §8) approved 2026-11-10, including items 7 (executor contract) and 9 (guest agent protocol versions), which V0 changed in shape and which the owner approved as revised on 2026-11-10 (second round). Nothing in V3, V5 or V6 is blocked on the owner any more. The core estimate is 52 eng-days, approved 2026-11-10 (second round; it was 49, and V5 6 to 7, V5b 4 to 5 and V6 3 to 4 account for the 3). The ten questions V0 raised, design §10 Q16 to Q25, are decided at their recommended defaults; wave V1 (entry model and local store) landed in code 2026-11-10 (`a02a4ab0a1`; see '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1'); wave V2 (replication) planned 2026-11-11 in the vault plan's section 6.1 in five parts W1 to W5 (protocol and wire, the `HydrangeaVault` record and classifier, audit, replicator and node wiring, Nucleic wiring), and landed in code 2026-11-13 on the branch (`e06db41aee`; review fixes recorded in the vault plan by `c99d3f38eb`; see '2026-11-12 and 2026-11-13: tenancy wave T3, vault wave V2, transport hardening, and follow-ups in verification'), in no build yet. V2 has no production author and no interface, so it replicates nothing on the owner's Macs until V3 and V4 build on its seams; the owner's question V2-Q6 (rotations authored by a device that is not a Mac) was answered on 2026-11-13 (vault plan decision t, V2-D12): such a rotation is held until a Mac confirms it, which V3 builds; the code applies it at once until then. It was planned with the owner's V2-D6 (second decision set) and V2-D7 to V2-D11 (third; see the Decisions table). V2's 6-day figure predates the breakdown and has not been re-estimated, so the 52-day core stands until it is. Under V2-D8 no new entry or widening applies automatically in V2 and `autoAccept` is honoured for no author, so the design paragraph below, which says a signed `autoAccept` applies a widening when a member Mac authored it, describes the later state; wave V3 (the fill broker, executors, a hold on rotations by a device that is not a Mac, and the reduction of vault tool results; vault plan section 6.2) landed in code 2026-11-14 on the branch (`e93cccff0c`; see '2026-11-14, later still: vault wave V3 and a soak test fix'), built but not wired (nobody can fill anything: no production code builds the broker or registers an executor), in no build yet, sized at 16 eng-days against 6 in the earlier estimate, a size the owner accepted on 2026-11-15 (the core is now 63); on the same day the owner approved V3's public declarations beyond the approved list, except that `VaultFakeExecutor.executorClass` becomes `package` access in a follow-up commit (vault plan decision ab); V4's work breakdown was written the same day (vault plan section 6.3, `1c9034fd6`, revised after a critic pass): the broker built on the daemon with the tools dark in production until V8, 15 eng-days against 3, accepted at breakdown; lease renewal moved out to V4b (proposed). V4 follows E1 and tenancy T5a (order of 2026-11-15: E1, T5a, V4, then T5b). Open for the owner, asked when V4's parts are dispatched: V4-Q1 (lease renewal to V4b), V4-Q2 (who may use the vault commands), V4-Q3 (what 'cancel the run' does on a fill card). Nothing of V4 is built. Status 2026-11-15: companion E1 built (`d74ce3247`, on the branch, in no build, the owner's drills pending); next the slice H1; V4's breakdown written |
| V9 Browser executor (optional) | 6 eng-days | planned (2026-11-08); not in the core total |
| Companion E1-E4 (no plaintext credentials in containers, egress policy) | 20.5 eng-days (**updated 2026-11-15, second set:** 17 until E1 was sized at its breakdown, 5.5 against 2, +3.5, accepted by the owner: 5.5 + 4 + 5 + 6 = 20.5; E1 and E4 count 11.5 in the platform total, 8 before; Part D's 2.5, the daemon's model proxy, is built with the proxy-secret wave and not counted here) | approved 2026-11-10: GO after V3, all four, E1 first, each riding with the related work in Placement; not in the core total. Update 2026-11-11 (owner decisions D1 and D4): E1 (2) and E4 (6) now count in the platform total with [Track G](#track-g-external-agent-gateway), because gateway waves G4 and G7 need them, and leave the optional list; E2 (4) and E3 (5) stay optional. E1 is built right after V3 with its per-container proxy secret in the next wave |

Design: `hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` (§11 holds the tracker summary). Entries
are one `CredentialKind` per entry (`vault-entry/<uuid>`) on the secret store, sealed per consenting
device; widening changes are held until confirmed, and a signed `autoAccept` applies one only when a
member Mac authored it (a `hydrangead`-authored widening waits for a Mac); a grant lease lasts 7 days,
renewed by the heartbeat of any other member device (a Mac or a member `hydrangead`), with an
optional hard expiry and a per-entry kill switch; the audit is replicated and signed (`vault.audit`)
and filtered per recipient, so a guest sees only its own fills; the `org.hydrangea.vault.fill` view
admits a `credentials.receive` holder without control scope. Nucleic's sessions get the three vault
tools through `MCPApprovalServer` and `NucleicToolEndpoint` (V7), `hydrangead`'s through the SDK
tool endpoint. Wire: a new kinds family, the
`canHoldVaultEntries` and `canHostVaultExecutors` bits, two cast channels, one SDK live view and
`EnumerableSecretStore` (which closes the S5 presence gap); `protocol-abi` stays byte-identical. 14
open owner decisions with defaults in the design doc (Q14 decided by the Tier B decision), including
external password-manager import.

**Dependencies.** V4 depends on `hydrangead` D1 and on Track T's `headless` kind and
`credentials.receive` grant for headless delivery. Cross-host computer use is not built yet, so V8
builds a minimal relay of computer-use actions for drill D1 (3 eng-days, counted in the core) unless
C5 carries computer-use frames first. V5, V5b, V7 and the drills need the macOS VM and Darwin
`make test`. Track G (2026-11-11): gateway G2 reuses V2's audit chain for `gateway.audit`, and gateway G8 uses
V3, V5, V5b and V8's computer-use relay, which is built as a reusable piece that G7 and G8 consume. See
[Track G](#track-g-external-agent-gateway).

**Placement (2026-11-09).** The waves are interleaved with existing items, not run after them (owner,
2026-11-09). Each rides with the item it shares work or a prerequisite with:
- V0 (2): ran 2026-11-10, after the Canary 1040 wave, by the supervisor from the Orchestra session under a one-time exception to the no-VM rule (owner, 2026-11-10); a measurement spike on the current bases. Results in `docs/spikes/VAULT_V0_RESULTS.md`.
- V1 (5): with the Track S S5 follow-up, since `EnumerableSecretStore` is the presence-only Keychain query
  and retires S5's 60 s presence cache.
- V2 (6): after V1 and T2, with S1's sealed `mcp-secret-bundle` kind, reusing S2's held-entry machinery.
- V3 (6; 16 as built, accepted 2026-11-15): with A3 (approvals and session control in the SDK), which carries the per-use approval path the
  broker uses.
- V4 (3; 15 since its breakdown of 2026-11-15, accepted the same day): with D2, after T2's `headless` kind and grants; its control verbs and corpus additions join T1's
  control tags. Order of 2026-11-15: after vault E1 and tenancy T5a, before T5b.
- V5 (6; 7 since V0, 7.5 by the vault plan's section 6.2.8, accepted 2026-11-15): with C5's remaining VM lease items (the guest-agent feed and kernel facets), which also change
  `HydrangeaVMAgent`, so there is one agent protocol bump and one clone re-cut.
- V5b (4): with the UAMDM base build under provisioning recipe 21 (a C1 owner step), so one base-build
  round produces both bases; it needs V0's profile results.
- V6 (3; 4 since V0, 4.5 by the vault plan's section 6.2.8, accepted 2026-11-15): right after V5, whose executor contract and conformance suite it reuses. No tracker item touches
  the Linux desktop guest agent; C1's Linux microVM rungs boot headless hydrangeaOS guests.
- V7 (8): with the next app-surface slice (the rest of B9 W3 and S3's held-entry UI), which shares the
  Mesh Viewer, Settings and held-arrival surfaces.
- V8 (6): with D2's acceptance and C5's VM lease acceptance (M4, M5), since drill D1 is a Linux
  `hydrangead` driving a macOS VM on the Mac; the relay (3) stays counted unless C5 carries computer-use
  frames first.
- Optional, outside the core: vault E2 with Open question 8 (host-side refresh under
  `CredentialRefreshLease`), vault E3 with the S5 follow-up (the same Managed Git credential code as V1),
  vault E4 with C3's A5 DNS wiring (its tracing default); vault E1 and V9 after V8. *Superseded 2026-11-11
  (owner decisions D1 and D4) for E1 and E4:* vault E1 (2) is built right after V3, with its per-container
  proxy secret (also the per-container admission key left open by the token proxy fix `3af79a31d4`) in the next
  wave, and vault E4 (6) rides with C3's A5 DNS wiring as before; both now count in the platform total with
  Track G, because gateway G4 and G7 need them. The optional remainder is V9 after V8, E2 and E3. *Update 2026-11-15:* vault E1
  counts 5.5 (its breakdown, accepted at breakdown), so E1 and E4 count 11.5; the proxy-secret wave carries the inbound
  authentication that left E1, and, by the owner's answer to E1-Q1, the daemon's model proxy (Part D, about 2.5); it and E4 are
  built before tenancy T5b. The proxy-secret wave has no size of its own in any total yet: it is sized at its breakdown.
- G2 (Track G) reuses V2's audit chain; G8 uses V3, V5, V5b and V8's relay (see [Track G](#track-g-external-agent-gateway)).

**Acceptance.** The drills of the design doc §5, run in V8: D1 headless fill, D2 plain-field misfill,
D3 show password, D4 wrong origin, D5 revocation and audit, D6 widening held, D7 Tier C.

---

## Track G: External agent gateway

Goal: a user connects an external autonomous agent, such as Grok Bot, OpenAI Dots or Claude Duet, to their
mesh with exactly the rights they choose. The worst a prompt-injected agent can do is bounded by grants,
budgets, sandboxing and confirmations on a surface the agent cannot forge. A `hydrangead` in a new `gateway`
role serves the narrow remote MCP endpoint; the Macs enforce its signed guest grant whatever the gateway
claims.

Owner direction (2026-11-11):
- **Thin proxy, TLS end to end.** No BR-owned or BR-managed infrastructure on the request path, and no
  unencrypted connection at any link.
- **Harden against prompt injection.** The research is summarised and planned in the gateway plan §4.
- **All six use cases wanted:** briefings (U1), dispatch (U2), relayed approvals (U3), review and audit (U4),
  machine lending (U5) and logins without seeing them (U6).
- **No Tailscale.** Support is being phased out: no new feature is designed on Tailscale Funnel or the
  Tailnet transport, and the existing transport is unchanged until a removal item is planned.

| Item | Size | Status |
|---|---|---|
| G0 spike 3 (done), G1 skeleton and reachability 14 (G1a 8.5, G1b 5.5), G2 authorization server and consent 9.5, G3 read-only tools 5, G4 confirmation, taint profile and budgets 9.5, G5 dispatch and approvals 5 (G4 and G5 share 1.5 more for the card proof), G6 mandates 6, G7 machine lending 9.5, G8 vault through connectors 5, G9 red team 6 | 74 eng-days, updated 2026-11-12 (it was 69.5 after G0 and 61 before: 3 + 14 + 9.5 + 5 + 9.5 + 5 + 6 + 9.5 + 5 + 6 + 1.5 = 74; the 4.5 added are G-W5 0.5 and G-W8 1 in G2, the project checkout 1.5 in G7, and the card proof 1.5 in G4 and G5, all decided 2026-11-12). Still conditional: G-W9's 1.5 (G3 5 to 6.5) if it is approved as specified, which would make 75.5. **Updated 2026-11-15: 77.5 eng-days** (74 + 3.5, the owner having accepted G-W12's about 7 more: G4 +3.5, G6 +0.5 and G7 +1, less D13's 1.5 shared by G4 and G5, and 3.5 more in T5, which Track T carries). In the wave list above that makes G4 13 (9.5 + 3.5; the 1.5 shared with G5 is replaced by the new work, split never set), G5 5, G6 6.5 and G7 10.5, and 3 + 14 + 9.5 + 5 + 13 + 5 + 6.5 + 10.5 + 5 + 6 = 77.5; with G-W9 it would be 79. **Updated again 2026-11-15, second set: about 74.5 eng-days** (77.5 - 3: G4's Mac half, about 3 eng-days of the taint profile, moves into tenancy T5b, whose breakdown counts it; G4 13 to about 10, and 3 + 14 + 9.5 + 5 + 10 + 5 + 6.5 + 10.5 + 5 + 6 = 74.5; with G-W9 it would be 76) | approved 2026-11-11 (owner decisions D1 to D8; D9 added after the spike); G0 done 2026-11-11 (`2efd086510`, `docs/spikes/GATEWAY_G0_RESULTS.md`) except the round trip against a public CA's staging endpoint, which waits for the owner's domain and DNS token; G-W6 (its specification grew) and G-W7 approved, the other wire items staged (see the Decisions table); both certificate challenges confirmed again in the second decision set of 2026-11-11 (same as D9); the seven remaining wire items (G-W3, G-W4, G-W5, G-W8 to G-W11) were specified in the gateway plan's section 6 on 2026-11-11 (`b0ed9c06aa`) with four questions for the owner (WQ1 to WQ4, section 6.10). **2026-11-12 (owner decisions D10 to D14):** G-W4, G-W5, G-W8, G-W10 and G-W11 approved as specified; G-W9 and G-W3 stay proposed until their waves (G3 and G7); G-W1 and G-W2 still to be approved before T5 starts; WQ1 to WQ4 decided (no class lent by default, a project checkout allowed in a lent workspace, Macs require proof of a card approval, connectors last 90 days), see the Decisions table. The sizes in this row now carry the decided additions (G-W5 0.5 and G-W8 1 in G2, the checkout 1.5 in G7, the card proof 1.5 in G4 and G5), making the track 74 eng-days (82 with vault E1 and E4); G-W9's 1.5 stays out until it is approved. **2026-11-15 (owner decisions D16 to D22):** G-W12 (the Mac-signed start permit), G-W1 and G-W2 approved, with WQ5 to WQ8, WQ10 and WQ11 decided (single use on a named Mac, task, branch, model and effort fixed by the approval, mandates matched on step, project, mode and daily budget, only the owner answers risky prompts, Touch ID or Face ID, scroll to the end); G-W12's lease half waits for G-W3; the track is 77.5 eng-days (85.5 with vault E1 and E4); G-W3 and G-W9 stay proposed until their waves; no product code built; next is G1 beside T8, after T3 for pairing |

Design: `hydrangea/docs/HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`. The gateway is a `hydrangead` in a new
`gateway` role, running as its own device and paired as a Track T guest, whose signed grant is the ceiling the
Macs enforce. TLS 1.3 terminates inside the gateway process with an ACME certificate obtained by DNS-01 or
TLS-ALPN-01. Reachability is either a direct inbound 443 or a user-owned VPS running the `hydrangead edge`
SNI passthrough, reached over an outbound Noise tunnel; Cloudflare Tunnel is an owner opt-in only, because it
terminates TLS at Cloudflare's edge. The gateway is its own OAuth 2.1 authorization server and resource server
under the MCP authorization specification, and consent completes only after approval on a member Mac or the
iPhone, which signs a connector record. The BR relay is off for the gateway and no Tailnet is used.

Milestones (re-estimated 2026-11-11 after G0):
- **M-G1 read-only connector** = G0 to G3, about 31.5 days (3 + 14 + 9.5 + 5; it was about 30 on 2026-11-11 and about 22 before G0; 33 if G-W9 is approved).
- **M-G2 dispatch** = plus G4, G5 and G6, about 21.5 days since the second set of 2026-11-15 (about 10 + 5 + 6.5; it was about 24.5 earlier that day with G4 at 13; about 22 on 2026-11-12, 9.5 + 5 + 6 + 1.5 for the card proof, about 20.5 on 2026-11-11 and about 20 before G0).
- **M-G3 lending** = plus G7.
- **M-G4 vault** = plus G8.

**Dependencies.** G1 needs T3 to pair the gateway as a guest (since T2, a `headless` device with no verified
grant is refused until a Mac confirms it). G3 wraps T4's view layer. G4's Mac half ships in T5's build. A3
carries the approval pipeline that G4's cards join. C3's A5 DNS wiring gives the trace summary part of G3 and
carries vault E4. Vault companion items E1 and E4 are counted with this track, because G4 and G7 need them (11.5 eng-days since
2026-11-15: E1 5.5, E4 6; the added total with this track is 74.5 + 11.5 = 86). G4's Mac half is built in tenancy T5b, which waits for
E1, the proxy-secret wave and E4 (owner, 2026-11-15, tenancy decision ai).
V2's audit chain is reused by `gateway.audit`. G7 needs C5's remaining VM lease items (D4+M3). G8 needs V3,
V5, V5b and V8's computer-use relay.

**Engineering resolutions (2026-11-11).** Design-level, not owner decisions:
- The gateway is its own device paired as a Track T guest, and its grant never holds `mesh.runner`: runner
  guests receive project keys and own sessions, which the gateway must not. Its grant never holds
  `credentials.receive` for vault entries either (decision D5).
- A gateway cannot reach any Mac before T3, because since T2 a `headless` device with no verified grant is
  refused until a Mac confirms it.
- `view.transcripts`, `view.diffs` and `credentials.use` are connector-local rights, enforced only by the
  gateway (`mesh.view` already includes transcripts on the Mac side).
- Confirmation cards and mandates are enforced only on the gateway, so a compromised gateway can skip them.
  The Mac-side ceiling is the grant plus the taint profile (see Risks).
- Lending with a project checkout to a guest uses the project's published branch, with no lane and no
  write-back, because a guest is never served lanes or mirrors. If the G0 spike finds that too costly, the
  first version lends without a project.
- The taint profile promises that agent logins never sit in plaintext in the container, but vault E1 covers
  Claude only. Until E2 and E3 land, a tainted session runs the Claude backend only and receives no GitHub
  token. C3 recording, off by default today, is forced on for tainted sessions (C3 work).
- T4 is built as an in-process node view layer that both the control verbs and gateway G3 call. The gateway's
  remote MCP is not an HTTP adapter of control v1.
- The consent and confirmation cards are a new request source on A3's approval pipeline, with the vault's
  per-use card as the template.
- `gateway.audit` reuses V2's audit hash chain and per-recipient filtering.
- V8's computer-use relay is built as a reusable piece that G7 and G8 consume.
- Revocation and approval from the iPhone are not in Track T: T3's UI is Mac-only, and iOS consumes the SDK
  after D3 Phase 12. The sizes of G2 and G4 must therefore include iOS.
- Id collisions: write gateway waves as "gateway G3" wherever the kernel-gate ids G0 to G3 could be meant. The
  gateway plan's drills are renamed GD1 to GD8, because platform D1 and D2 and the vault drills D1 to D7 use
  the old ids. The gateway plan's reachability options R1 to R3 and its risk ids R1 to R8 are separate lists.

**Placement (2026-11-11).** The waves are interleaved with existing items, not run after them (owner,
2026-11-11). Each rides with the item it shares work or a prerequisite with:
- G0 (3): **done 2026-11-11** (`2efd086510`, `docs/spikes/GATEWAY_G0_RESULTS.md`): a research and Linux prototype spike
  with no VM. What remains is the round trip against a public CA's staging endpoint, which waits for the owner's
  domain and DNS token (the kit's README gives the command).
- G1 (14, was 7; split into G1a 8.5 and G1b 5.5): with T8 (after T1, beside T2 and T3), since both are `hydrangead`'s
  outward client surfaces. G1a is the TLS 1.3 listener with the ClientHello pre-parse (owner decision D9: both
  certificate challenges in the first version), the ACME client with both challenges, ARI renewal, the DNS-01
  drivers, direct reachability and health. G1b is `hydrangead edge`, the tunnel per G-W6 with its corpus, and the
  lab drills; it can start once G-W6's frame table is agreed. The skeleton is portable; pairing the gateway as a
  guest needs T3. G1's acceptance needs the owner's domain and DNS token, and a scan of the Swift listener.
- G2 (9.5, was 8 on 2026-11-11 and 7 before G0; +1.5 on 2026-11-12 for G-W5 and G-W8): after G1, V2 and T3; it serves both MCP revisions (2025-11-25 and 2026-07-28) on one endpoint. `gateway.audit` reuses V2's audit chain; the consent card and connector rows
  join T3's guest pairing sheet, Peers row and Mesh Viewer guest section.
- G3 (5): with T4, whose view layer it wraps. Its trace summary part follows C3's A5 DNS wiring (with vault
  E4). M-G1 closes here.
- G4 (about 10 since T5's breakdown of 2026-11-15, its Mac half, about 3 eng-days, having moved into tenancy T5b; 13 earlier that day, G-W12's 3.5 replacing its share of the 1.5 below; 9.5 before that, was 9; adds pending confirmation handles bound to the connector; and, from 2026-11-12, part of the 1.5 it shares with G5 for the card proof a Mac checks, split not set), in two halves. The Mac half (taint from `startedByDeviceID` and guest trust, the restricted
  profile, `startedByClient` and `tainted` on `WireSessionSummary`, the start-path audit) ships in the same
  build as T5's Mac-side guest start gate, inside D2. The gateway half (cards, budgets, breaker, classifier)
  follows G2 and A3 [+V3], after vault E1 and E4.
- G5 (5; it carried the rest of a 1.5 shared with G4 for the card proof on 2026-11-12, which the 2026-11-15 sizes replace, so it is 5 again): after G4, in the conversion's owner-step tail; it adds gateway tools over T5's verbs.
- G6 (6.5 since 2026-11-15, +0.5 for the mandate form of G-W12; 6 before): in the conversion's owner-step tail beside T10 to T14; gateway-only. M-G2 closes here.
- G7 (10.5 since 2026-11-15, +1 for G-W12's lease proof step; 9.5, was 8; +1.5 on 2026-11-12 for the project checkout of a lent workspace): after the conversion, once C5's remaining VM lease items (D4+M3) and E4's allowlist mode are on dev.
- G8 (5): after G7 and V8, using V8's computer-use relay; its drill mirrors the vault's.
- G9 (6): the M-G1 and M-G2 drill parts (4) in the owner-step tail; the full adaptive suite with a real
  connected agent (2) after G8.

**Acceptance.** The drills of the gateway plan §8, GD1 to GD8 (end-to-end TLS, injected dispatch,
confirmation flood, stolen token, gateway compromise, output poisoning, lending abuse, vault through a
connector), run in G9 at each milestone.

**Owner steps.**
- Approve G-W1 and G-W2 before T5 starts: **done 2026-11-15** (decision D22). G-W1, G-W2 and G-W12 (the write-up of how the
  answer reaches the Mac on a guest start, with the sixth grant value) are approved, with WQ5 to WQ8, WQ10 and WQ11 decided (D16
  to D21). Nothing in this list waits for the owner before T5 starts.
- A domain, and a DNS-provider token scoped to one TXT record where the provider allows it (deSEC and Route 53 do;
  Cloudflare scopes a token to a whole zone, so there it is a CNAME to a separate ACME-only zone). Revised
  2026-11-11: the spike ran without them, so they are now needed only for the staging round trip against a public CA
  and for G1's acceptance, and TLS-ALPN-01 needs no DNS token at all.
- Optionally a VPS for the `hydrangead edge` forwarder.
- One vendor account per agent, for G9 and the fifteen live-test questions of the G0 results (see Open
  question 16).
- Wire items, updated 2026-11-12: stage one is approved (G-W4, G-W5, G-W8, G-W10, G-W11) and WQ1 to WQ4 are answered (decisions
  D10 to D14), so nothing of the original staged list is waiting except the later approvals. What remains for the owner: the
  domain and the DNS token (above) for the staging round trip and G1's acceptance; the approval of G-W9 when G3's wave is due
  (about 2026-11-19 by the gateway plan's section 6.9) and of G-W3 when G7's is (about 2026-12-23); and G-W1 and G-W2, with the
  items above, before T5 starts. G-W6's specification grew after G0 (it was approved as an item before the prototype).
  *Updated 2026-11-15:* G-W1, G-W2 and G-W12 were approved (D22), so the last item is done. What remains for the owner: the domain
  and the DNS token, which G1's acceptance needs and G1's start does not; G-W9 when G3's wave is due; G-W3 when G7's is (it also
  approves G-W12's lease half).

---

## Track H: Session-directory and host git hardening (owner decisions 2026-11-15 and 2026-11-16)

Goal: close the ways an agent in a container can make the host act outside what the user approved. An agent can plant a link, swap a
directory, create a FIFO or pre-create a name in the directories the app reads, writes and removes on its behalf (session directories,
agent homes, archives, logins), and it can write the git metadata of the repositories in which the app runs host `git`, so that programs
named by repository config run on the Mac as the user, some at every turn end. Track H is not part of the video-beat milestones; it
rides ahead of tenancy T5a, vault V4 and tenancy T5b by the owner's decision of 2026-11-15 (see the Decisions table). Plans:
`hydrangea/docs/HYDRANGEA_SESSION_STORAGE_HARDENING_PLAN.md` (H1-0, H2, the rest of H1 and H1b; R1, the relocation fix, is noted there in section 3.2.3 as outside H2) and
`hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md` (H3). The entry '2026-11-16: hardening slices H1-0 and R1 built, host git finding,
H2 breakdown' in Hardening and incidents is the account of what was found and done; the entry '2026-11-18: the presence fix committed, the host git plan made
dispatchable, an incident and the disk' carries what followed up to the freeze; the entry '2026-11-24: host git landing 1 merged into `dev` as it
stands, what was verified and what is open' carries the landing as merged and the list of what is not closed.

| Item | Size | Status |
|---|---|---|
| H1-0 Stopgaps (no transcript or side file opened through a link; the archiver works in a private directory beside the sessions root; Codex and Grok login pushes and read-backs checked without following links) | not sized in advance | built 2026-11-16 (`0dbe9eb6d`, `d8425c3b9`), on `dev` since the merge of 2026-11-24; closes the named-file cases and leaves the swapped-directory and swap-in-a-window cases to H2 and the rest of H1 |
| R1 Chats open again after Chat Storage was moved (session rows rebased onto the current root, with a journal) | about 2 (the plan's design figure) | built 2026-11-16 (`005d82678`), on `dev` since the merge of 2026-11-24; a settings action for a drive removed for good is a follow-up |
| H3 landing 1 Host git hardening: one rule for how host git is started in both runners, every program-capable git call run in a profile the app owns (the repository's own config, hooks and attribute files are never read for it, on any git version), pins, pointer and link rules, scratch mounts only from recorded roots, staging through a checked copy of the index | **54.20** (45.45 writing, 3.75 freeze and integration, 5.0 review; it was **53.10** = 44.85 + 3.25 + 5.0 when the owner accepted it on 2026-11-16, and 47.0 = 39.25 + 3.0 + 4.75 when the owner answered question h, and 29.25 = 23.0 + 5.75 option R + 0.5 repository-local ssh command, credential helpers and signing kept for projects never sandboxed and not Control projects, before the first fact-finding step; the second step, 'step 0b', added 6.10, and about 1.0 of that growth would be needed under every option of question h; **the growth of 1.10 from 53.10 to 54.20 comes from making the plan dispatchable (commit `8361d07e5`, 2026-11-18): the freeze of declarations lands as compiling code, +0.5, and three small additions to parts, +0.6 (R6 +0.25 for producing the fixture of git's config keys, R7 +0.25 for the one write by path that had no owner, K0 +0.1 for its index file by descriptor); it is reported to the owner, who approved 53.10 on 2026-11-16 and set no threshold**; **2026-11-24: the spend of rounds 6a to 6h and of the package's rounds 7 to 9 is not recomputed and not in the totals, and round 6i has no figure in them: the 6i plan estimates 66 writer-hours, about 5 to 5.5 working days, from its own breakdown**) | **BUILT AND MERGED INTO `dev` ON 2026-11-24, NOT CLOSED (owner's instruction of that day).** The branch is folded into `dev` as one single-parent squash, as it stands after app round 6h and package round 9; the merge is not a clean bill: the entry of 2026-11-24 lists what is open on `dev`, including six critical findings (for each the entry says whether it is older than this landing), and the supervisor's recommendation is that **no build for other people is cut from `dev` before round 6i has landed**. **Next: round 6i** (plan `.orchestra-notes/h3-6i-plan.md`, durable path in the entry; nine writers, about 5 to 5.5 working days), then the package's round 10. Plan `c02d1dbdb`, revised 2026-11-16 after its second fact-finding step on git 2.39.5, 2.47.3 and 2.56.1; the owner's seventh set answered question h, option a, and question i, and his **eighth set accepted this size**, 'Proceed as revised', and chose 'App checks, then force' for removing a chat's worktree (Decisions table); built before H2 (owner, 2026-11-16, sixth set). Made dispatchable on 2026-11-18 (`8361d07e5`), the freeze committed as compiling stubs (`15cb31b1a`), then built in rounds 6a to 6h (app) and 7 to 9 (package). **Verified:** the app through round 6g with its proof table (60 of 60 rows bite); round 6h compiled with package round 9 and its suites run, its proof table NOT run (163 rows prepared, two run and both bite, the other 161 moved into round 6i's integration); the whole package on the Mac at round 9; the whole app suite on round 6h passes in one process (6,301 tests in 628 suites, one known older failure), and package round 9 is sound on Linux with glibc; **the static musl build of the Linux daemon is broken on `dev` already and by one new app file of this landing (see the entry)** **[2026-11-26: rounds 6i to 6l, the 6l correction and package round 10 are written, reviewed, built and verified, frozen as `refs/nucleic-recovery/h3-final-source` (`6abe5ca6e3`), and committed on the session branch as `23408b4440` (code) and `41be963ada` (documents), then landed on LOCAL `dev` by the app's squash `206e5cfa77` on 2026-11-26 (corrected 2026-11-29; the app landed the branch again on 2026-11-29 as `9f9694b63f`; not pushed; both landings dropped two step-boundary fixtures because the landing step deletes branch-added files whose names it rejects, `.log` among them: the fixtures are renamed `hooks.log.txt` on the branch as `cb25857490` and are on `dev` since the third landing (`226710f7ef`, 2026-11-30); the empty index of 2026-11-26 was a separate defect, fixed in source by the index round committed on the branch as `87a4f8b747` (live only after the owner rebuilds and relaunches the app)): 377 of the 381 proof rows bite; the whole app suite 6,598 tests in 684 suites with one environmental failure (E33); the whole package 6,992 in 705 suites; the static musl build of `nucleicd` links for two architectures, debug and release (kept manual, by the owner). The owner decided on 2026-11-27: two commits on the session branch, and landing 1b as design B in steps with the 2.5-day facts step first (not started); on 2026-11-29 he decided the rest (listed in the entry of 2026-11-26), and the next step is the small index round before 1b (next turn); open for him: the design of the landing step that silently deletes committed files with excluded names.]** |
| H3 option R The app-owned git directory for the turn-end reads (part of landing 1) | 5.75 (inside landing 1's 54.20, 53.10 when decided; the profile design now covers every program-capable call, and option R's parts stay in landing 1) | decided (owner, 2026-11-16, sixth set; host git plan question 8.2.b, recommended option): built in landing 1 (merged into `dev` 2026-11-24 with it; open findings: see landing 1's row) |
| H3 landing 1b Closing the race that landing 1's checks cannot close: git, run by the app or the package, still writes through a link an agent swaps in while the call runs (reflogs, lock files, `FETCH_HEAD`, message files, the work tree itself) | **Design B in steps (owner, 2026-11-27; facts step done 2026-12-02): about 34.5 as first planned, now about 38 to 38.5** = the plan's 34.5 + 3.0 days added to the Mac step (the case-sensitive-volume check C2 0.5, the pin's extra refusals C3 0.25, the pre-compiled profile helper 1, the prune guard and `locked` markers 1.25) + 0.5 to 1 on the Linux step (no Landlock in the build kernel, C6). The Mac part with the pin before H2 is about 26 (23 + 3.0; its 2.5-day facts step is spent, so about 23.5 remain; the re-registration writer and the folded follow-ups are not priced separately), Linux and the smaller items after H2 about 11 to 11.5 (10.5 + 0.5 to 1); if the owner's drill (F7) fails for a setup: +2 for a signing fallback, or +0.25 for another named literal, or NO-GO for that setup. Not in the totals. *Superseded 2026-12-02 (kept for the record):* the owner's choice of 2026-11-18, a shadow admin directory, about **11.5** (the design drill's figure: app 7 + package 4.5); the design study of 2026-11-20 recommends operating-system confinement of every host git process plus a pin of the remote address, about **34.5** (about 17.5 for 'the race closed on the Mac, app and package'; the pin 5.5 on its own); not in the totals | **Order rewritten 2026-12-08 (owner: OD-9 approved, "Sandbox in shared module, now"; host git plan H3-D273 to H3-D277):** the sandbox step's confinement core is built once, in the new shared module `HydrangeaHostSafety`, beside Phase 0 of Track O. Rounds, in order: **U0** (the module, the SPI group, the surface check, `SpawnSignalMask`; 2.0), **U1** (descriptor-safe file opens; 2.5; beside SB1, before H2), **SB1** (confinement core and helper, in the module; 8.0, it was 7.0), **SB2** (classes, call sites, race harness, the owner's acceptance test; 6.0), **SB4** (admin folders; 4.5), **SB3** (the package on Darwin through the host policy, the switch on by default; 5.5), **SB5** (polish; about 3.0); sandbox total about 27 (it was 26); then **U2 to U8** (unification about 36 in all, U0 and U1 included) beside and after H2. The three environment keys of the earlier plan are never created; the existing `HYDRANGEA_HOSTGIT_PROFILE_ROOT` ends in U4; the helper `nucleic-git-sandbox` stays an app target. Design B stands; a 2-day study of the stronger form follows H2. OPT-0.10 waits for SB1; OPT-1.4 and the Snapshotter part of OPT-1.3 wait for SB3. **Round U0 is committed (2026-12-10, `ab768dcd2`; the row OPT-2.6 in Track O and decisions H3-D285 to H3-D292 of the host git plan); nothing else of it was started on that day; the next round was U1.** **Round U1 is committed (2026-12-11, `cefcb26f7`; the row OPT-2.6 in Track O and decisions H3-D293 to H3-D301 of the host git plan); the next round is SB1.** (OPT-0.10 was committed on 2026-12-11, `dfcf288fb`, before SB1; the manifests were sequenced with round U1 instead.) *Superseded 2026-12-08 (kept for the record):* the order of 2026-12-05 (the sandbox step SB1, SB2, SB4, SB3, SB5 about 26 eng-days, with the confinement core in the app's `Sources/NucleicCore/Git/` and the package following through three new environment keys; plan `h3-1b-step2-plan.md`); the round contents of that plan survive except their file homes, the plain-value inputs of the core and the package's hand-over (H3-D273). **Design B in steps; the facts step is DONE (2026-12-01 to 2026-12-04): final verdict GO WITH CHANGES, about +0.75 day (the drill was run on 2026-12-04, H3-D270): F7 (the owner's own credential and signing setups under the profile) is YES for ssh through 1Password's agent, signing through `op-ssh-sign` and a key file, and the keychain helper's read; his normal ssh (C1) and an https call to his own host were not measured (named residuals; on the strict reading of the rule they are UNCLEAR). W1 and W2 may start.** Every measured critical fact is YES (`sandbox-exec` from the Canary 1045 app; git under the profile, the app already spawns the resolved git; planted links refused; network and signing classes; spawn cost +9.4 to +9.9 ms against a 10 ms budget). In order: (1) **the origin pin (W3) starts now**, with two additions from the facts (it also refuses `-c remote.<url>.*` and `GIT_CONFIG_*`-carried `remote.*` keys, and pins LFS through `-c lfs.url` and `-c lfs.pushurl`); (2) after the drill, the Mac part before H2: W1 confinement, W2 classes and call sites, W4 the package on Darwin, W7 the race harness, plus the case-sensitive-volume refusal (C2), the pre-compiled profile helper, the image pruning guard with `locked` markers on each live chat's admin folder, automatic re-registration, and the folded follow-ups (items 113 to 153 that name a taker, with 154 to 165); (3) Linux (W5, Landlock needs another kernel) and the smaller items after H2. Owner decisions of 2026-12-02: H3-D250 to H3-D257 in the host git plan; the design changes C1 to C6 are H3-D258. **Update 2026-12-02 (later the same day): W3, the origin pin, is DONE** (decisions H3-D259 to H3-D269 in the host git plan; code commit c0a9a5aad4; it took one calendar day, 2026-12-02, against the 5.5 days the study allots to the pin: two writers in parallel, four adversarial review passes (the fourth a light one), two fix rounds and a small third one, and engineer-days were not counted; whole app suite 6,732 tests with 0 failures at the first verified snapshot and 6,747 with one environmental failure at the second, Linux compile of `NucleicCore` ok at both; nobody ran the user interface). **Next:** W1, W2, W4 and W7, the pre-compiled profile helper, the prune guard with the `locked` markers and the re-registration writer, all after the owner's drill (fact F7; **run on 2026-12-04, see above: W1 and W2 may start**); first the owner's eight hand-check steps for the pin's sheet and card after the next build, and the release note for runner operators. Correction 2026-12-03: checked again: the nine parts on the comparison's line 40 sum to 34.5; the note of a mismatch was a misreading. *Superseded 2026-12-02 (kept for the record):* **decision open again; not started.** On 2026-11-18 the owner chose 'right after landing 1' for the shadow directory, before H2 (the Decisions table has no row for that answer). The design study (`.orchestra-notes/h3-1b-design-draft.md`, 952 lines, a draft for the owner and the critics) finds that the shadow leaves three things open (the work tree's own writes and reads by path below the top folder, the app's own data files that git can be made to write through a link, and parent-folder redirects) and recommends confinement instead; its Mac facts (`.orchestra-notes/h3-1b-facts-mac.md`, sandbox half only) say the go/no-go facts hold and the profile text as written has one bug (`link()` is not re-allowed inside the allowed folder). The audit of 2026-11-20 adds that confining git does not cover the app's OWN file operations in agent-writable folders; part K of round 6i starts to close those. The owner decides between the two before 1b is planned; the study's questions for the owner are its section 9 |
| H2 landing 1 The shared control container stops mounting the whole sessions root: signed marker, one-way migration of control homes to `<root>/.control-homes/<id>/`, the mount guard, removal, the data-root format bump and the one-time scan | 20.75 (it was 20.0; 14.25 writing and freeze before the fact-finding step) | planned (breakdown 2026-11-15, two critics, the owner's answers 2026-11-16 applied; corrected by its fact-finding step, plan `72c43604a`, supervisor decisions H2-D48 to D55); not started (2026-11-24: the order stands as the owner set it on 2026-11-16 unless the decision on landing 1b, next row, changes it; the round-6i plan hands this landing two items it does not close: the shared control container still mounts the whole sessions folder, which every Control chat can write (owner question: narrow it here, by per-session containers for Control chats or a folder holding only the homes), and the storage sweep's recursive delete by path, which needs a removal helper that opens its folders link-free) |
| H2 landing 2 Archiver, exclusions, orphan report, a settings action | 7.0 (4.25 writing) | planned; not started (unchanged on 2026-11-24) |
| H2-G0 On a read-only data root no turn, backend or container starts (one check where every turn and container start passes; tests that pin the list of entry points); outside H2's two landings | 1.0 | built 2026-11-16 (`48790c6b7`), on `dev` since the merge of 2026-11-24; every build cut from it on honours a newer data-root format completely; builds that already exist cannot be changed |
| H3 landing 2 The Hydrangea data-source gate for quarantined repositories (part N); the closed-list config check of repository config, check-then-run, is not built | 1.0 (it was 10.0) | planned (plan `898e235e8`); not started (unchanged on 2026-11-24); the owner's order puts it after H2, together with the rest of H1 |
| H3-1 The per-project approval sheet for hooks and repository programs on an explicit ship, push or commit (also lets projects using git-crypt, nbstripout or their own merge driver ship from the app again) | 2.5 (about) | decided (owner, 2026-11-16, sixth set; host git plan question 8.2.a); not started (2026-11-24: still after landing 2 and before T5a); until it is built, landing 1 as merged never runs a repository's hook or program on an explicit ship, push or commit, so a project that needs git-crypt, nbstripout or its own merge driver cannot ship from the app |
| The rest of H1 Every host operation under a session home made descriptor-relative (E1's seeding and scrub, the SSH and Git files, the hook passthrough, the Codex and Grok login push and read-back, locate and undo of native transcripts, the archiver's walk and prune of a home, removal of a session directory) | not broken down; the earlier estimate was 15 to 18 | design notes exist as working notes and are to be revised into the storage plan's section 4.1 before it is built; built together with H3 landing 2 |
| P1 The stale presence card after a link drop, fixed on both sides (the hydrangea node's and the app's receipt of a catch-up batch; see the entries of 2026-11-16 and 2026-11-18 and watch item 24) | about 2 (a diagnosis figure, tests included, not a breakdown; it was not changed when the work grew: the change took four fix rounds, each with its own review) | **committed 2026-11-18**, on `dev` since the merge of 2026-11-24: `18e89e855` (the node's side) and `e3a1888e4` (the app's side). It contains a second fix, no presence publication after a node's `stop()` (the real cause of the load-sensitive test; see the entries). Found by the headless-runner materialization test, a product defect rather than hardening; counted here because it rides on the same branch and ahead of the hardening builds. What is not closed is listed in the entry of 2026-11-18 |
| P2 Overlapping `stop()` calls of the node are serialised (a follow-up of P1's last review; older than P1: a second `stop()` can return while the first is still stopping, so the contract that no write of the node lands after `stop()` returns holds only for the first caller) | about 0.5 (a first figure, not a breakdown) | **committed** (`597911d89`, 'overlapping stop() calls of the node wait for each other'); on `dev` since the merge of 2026-11-24 |
| H1b The hydrangea side: the Claude plugin's MCP and step-hook files with approval-server bearer tokens, the plugins' reads of native transcripts, the Codex tail, the standby lane's read, the importer's and resuscitator's writes, and the package twin of the helper type | not broken down | to be revised into the storage plan's section 4.2 before it is built |
| **H2 total** | **27.75** (28.75 with H2-G0) | 20.75 + 7.0 = 27.75 (it was 27.0); H2-G0's 1.0 is its own row and sits outside both landings |
| **H3 total** | **57.7** (the plan's own figure for H3, **55.20**, is landing 1 + landing 2 and leaves out H3-1) | 54.20 + 1.0 + 2.5 = 57.70 (landing 1 54.20 = 45.45 + 3.75 + 5.0; landing 2 1.0; H3-1 2.5 as before); it was 56.60 = 53.10 + 1.0 + 2.5, then 50.5 = 47.0 + 1.0 + 2.5 and, before that, 41.75 = 29.25 + 10.0 + 2.5 |

**Order of work, as decided.** E1 is built. H1-0 and R1 are built (2026-11-16). All of H1 goes before tenancy T5a, vault
V4 and tenancy T5b (owner, 2026-11-15); the proxy-secret wave and E4 still come before T5b. H2's landing 1 carries the format bump and
the one-time scan (2026-11-16). H1b is last in the storage plan's own order and is read here as covered by 'all of H1'; the owner's
answers do not name it separately. **Settled later on 2026-11-16 (sixth set of answers, with the true sizes in front of the owner; the
first question of the day had carried a wrong size):** the order of work is H1-0 (committed), H3 landing 1 with option R (29.25 then; 47.0 after the plan was rebuilt around the app-owned profile, seventh set),
H2, then H3 landing 2 with the rest of H1, then the approval sheet H3-1 (2.5), then T5a, V4, the proxy-secret wave with E4, and T5b.
All eight questions of the host git plan's section 8.2 are answered, each at the recommended option (Decisions table, sixth set). **The seventh set
(later on 2026-11-16, after the plan was rebuilt around the app-owned profile) answered questions h and i, also at the recommended option, and
changed the sizes only; the order above is unchanged** (Decisions table, seventh set). **As of 2026-11-24 landing 1 is built through round 6h and merged into `dev`, not closed: round 6i is next** (entry of 2026-11-24), then the package's round 10 and the decision on landing 1b (the owner chose on 2026-11-18 to put the shadow directory between landing 1 and H2; the study of 2026-11-20 argues for another design at about three times the size, so that choice is open again); the order after that is the one above. **As of 2026-11-26 the rounds after 6h and the package's round 10 are built and verified; the owner had them committed on the session branch (code as `23408b4440`, then the documents) and the app squashed them into local `dev` as `206e5cfa77` on 2026-11-26 (not pushed); the owner chose landing 1b as design B in steps, the 2.5-day facts step first, not started, and on 2026-11-29 a small index round before it (entry of 2026-11-26); the order after that is unchanged.** H2-G0 is built
and sits ahead of H2 in the build order. The storage plan has no open owner question left.
Correction 2026-12-02: decided: design B in steps; facts step done; the origin pin (W3) done.

**Sized so far** (eng-days, excluding M6; the arithmetic is in the note 'Revised 2026-11-16' under Order and milestones): R1 2 + H2 27.75
+ H2-G0 1.0 + H3 56.6 + P1 2 = **89.35** (R1 2 + H2 27.75 = 29.75; + H2-G0 1.0 = 30.75; + H3 56.6 = 87.35; + P1 2 = 89.35). **Recomputed later on 2026-11-16, after the host git plan's
second fact-finding step and the owner's eighth set:** it was 83.25 (R1 2 + H2 27.75 + H2-G0 1.0 + H3 50.5 + P1 2); the change is H3 +6.10 (landing 1 53.10 against 47.0; landing 2 and H3-1 as before) = +6.10,
and 83.25 + 6.10 = 89.35. Before that it was 70.75 (R1 2 + H2 27.0 + H3 41.75; H3 +8.75, H2 +0.75, H2-G0 +1.0 and P1 +2.0 = +12.5 to reach 83.25). The order of work is unchanged.
**Recomputed on 2026-11-18, on the same basis** (landing 1 54.20 and so H3 57.7 with H3-1; P2, about 0.5, is added): R1 2 + H2 27.75 + H2-G0 1.0 + H3 57.7 + P1 2 + P2 0.5
= **90.95** (2 + 27.75 = 29.75; + 1.0 = 30.75; + 57.7 = 88.45; + 2 = 90.45; + 0.5 = 90.95). It was 89.35; the change is +1.60, of which H3 +1.10 (landing 1 54.20 against 53.10) and P2 +0.5.
The platform total is 445 + 90.95 = **535.95 excluding M6** (565.95 with M6; it was 534.35 and 564.35); see the note 'Revised 2026-11-16' under Order and milestones. The order of work is unchanged.
Not counted: H1-0 (built, not sized in advance), the rest of H1 (not broken down; earlier estimate 15 to 18), H1b (not broken down), and the growth that P1 has had since its diagnosis
figure of about 2 (four fix rounds and the stop fix; P1 stays at the diagnosis figure, not a breakdown).

---

## Track O: architecture optimisation (handoff of 2026-12-07; intake of 2026-12-08)

Source: [HYDRANGEA_ARCHITECTURE_OPTIMIZATION_HANDOFF.md](HYDRANGEA_ARCHITECTURE_OPTIMIZATION_HANDOFF.md) (audited 2026-12-07 at `5b4b32144`; its end holds the section "Intake of 2026-12-08"). Intake: the planning notes `opt-intake-plan.md` and `opt-2.6-plan.md` (durable folder `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/`), written 2026-12-08 at `387602c2c` (= `dev`, release 0.10.32, build 1053). **Every one of the 31 packages was OPEN on 2026-12-08**: nothing landed since the audit, and the 265,723-line removal of that day (`39997877e2`, 14,257 tests down to 3,319) was a test diet, not the F6 break-out. Owner, 2026-12-08: "You are the long-running orchestrator in question" (this session integrates and executes the handoff following its section 1); "macOS VMs are now acceptable, update rules" (Darwin builds and tests may run in a macOS VM, freed when idle, or through the host shell on the build Mac). Autonomous packages are dispatched at once, in waves; owner-gated ones follow their decisions. The tracker's old order for Track H is changed by one decision of the same day (OD-9 and the order "Sandbox in shared module, now"): see the rules below and the row 'H3 landing 1b' in Track H.

| Item | Size (eng-days) | Status |
|---|---|---|
| OPT-0.1a Darwin `noDelay`, multipath delayed ACK, `UDPSocket` readiness | 2.5 | **COMMITTED 2026-12-09, `ad25fa67d`** (branch, not yet on `dev`; 7 files; wire bytes unchanged, no public declaration). TCP no-delay on the LAN listener and dialer; a delayed ACK on the multipath direct leg (at 32 frames, at 256 KiB, or 200 ms after the first unacknowledged frame); `UDPSocket.receive` woken by readiness instead of 50 ms sleeps (Windows keeps polling). Measured: the first ACK of a single frame now comes after 202 ms (before it never came and the leg failed back after 15 s); UDP wake p50 0.13 ms (before 44 ms), idle CPU 20 to 40 times lower. **The exit criterion "LAN bulk p99 under 2 ms" is NOT met:** 7 to 11 ms before and after, because the ping waits behind up to 2 MiB queued on the same stream, and loopback cannot show Nagle, so `noDelay` has no measured effect here (it matches the NIO paths, which already set it). Verified: Linux Protocol 265 and Mesh 138 tests pass; macOS Protocol 259, Mesh 134 and the ABI fixture suites pass; one single-edit proof row per behaviour bites. Not run: musl and Windows builds; no real two-Mac link. Flakes seen, not from the change: `MultipathChannelTests.inFlightLossIsRepairedByResyncRetransmit` (2 of 30 on the Mac with and without it), `SpawnSignalMask` "ends on SIGTERM" (Linux container) |
| OPT-0.1b framing and encoding CPU (`FrameAccumulator`, heads re-encode, `kindName`) | 2 | **COMMITTED 2026-12-10, `4a1d916ee`** (branch, not yet on `dev`; 5 files: `WireFraming`, `SecureChannel`, `ConnectionHandler` and two new test files; wire bytes unchanged, no public declaration, frame kind or ABI fixture changed). `FrameAccumulator.push` keeps a read offset instead of cutting the consumed prefix after every frame (1 MiB of 64-byte frames: about 0.94 s before, 0.010 s after, on Linux); `SecureSession` gains one package `seal(plaintext:kind:maxFrameSize:)`, so the size check and the nonce step live in one place; a connect push is measured once and sealed from the same bytes, and a paged heads reply measures each head once (bytes encoded for a 4,500-head reply fell by about a quarter). `kindName` and `verbName` no longer use `Mirror`; the brief's `tag(of:wireDialect:)` would have renamed 11 labels on v1 connections and was not used. **Not as briefed:** "one encode per message" is met only for clients without byte strings; a client that negotiated byte strings gets 2 encodes (down from up to 3), because the connect cap is still charged at the size encoded with no options. Item 2, the heads receiver measuring wire bytes, was NOT done (`PeerClient` is unchanged; it would change the `overBound` verdict at the margin; owner question below). Verified: Linux Protocol 265 and Mesh 160 (`--no-parallel`) pass; macOS Protocol 259 and Mesh 157 (`--no-parallel`) pass, and the landing check of the merged head is green; reverting each change fails its test (the old-versus-new equality tests are guards). The static musl build of `1e0d84f47` contains it. Not run: Windows, the package's own benchmark |
| OPT-0.1c relay WebSocket bounds, client teardown on decrypt failure, roster group-commit inside `FilePairedDeviceStore` | 2 | **COMMITTED 2026-12-09, `0fde5b4bc`** (branch, not yet on `dev`; 7 files; no public, wire or ABI change; roster file format unchanged). Linux relay: one reassembled WebSocket message is capped at the frame limit plus 64 bytes (close code 1009) and liveness counts inbound frames per ping interval; `SyncClient` ends its message loop at the first authentication failure; `FilePairedDeviceStore` group-commits by ticket; `MeshRosterMerge` defers pinned-member refreshes and flushes them together; after review the file store's `upsert` no longer brings back a device revoked later than the incoming pairing. Verified: Linux Protocol 265 and Mesh 138 pass, macOS 259 and 134 pass, ABI fixture suites untouched and green, seven proof rows bite. The relay tests run on Linux only. Not run: musl and Windows builds; no real relay |
| OPT-0.1d clients send compact bytes to hosts that announce it | 1.5 | **COMMITTED 2026-12-11, `7287dab9c`** (branch, not yet on `dev`; 5 files: `WireMessages.swift`, `ConnectionHandler.swift`, `SyncClient.swift` and two new test files). Gate OD-2: **taken 2026-12-08, "Add the capability flag"**; the intake's correction stands (the whole of 0.1.2 is OD-2, not half). The host's welcome carries one new optional key, `canReceiveByteStrings` (omitted when false; `public package(set) var` on `WireCapabilities`, with no new initializer parameter); a client that sees it seals its pushes with compact byte strings instead of integer arrays; before the welcome it sends only the hello, which is always integer arrays. One 2 MiB `TransferChunk`: 3,998,379 plaintext bytes before and 2,097,339 after; encode 319.8 ms before and 0.31 ms after (Linux, debug build). Review 1 found no code defect; its one must-fix (the surface baseline in the same commit) was done, and a fix round removed a second public addition (an initializer parameter) and closed a defect in existing code (see 'Defects in existing code that wave C found and fixed'). Wire bytes for clients that were not told stay as they were; no capability name, protocol version or ABI fixture changed. Verified: Linux `ClientByteStringCapabilityTests` 11 and `ClientByteStringRoundTripTests` 3, Protocol 275 and Mesh 164 (`--no-parallel`); macOS Protocol 270 and Mesh 160 (`--no-parallel`), with the same two suites; four single-edit reverts fail their tests. Not run: Windows; a real host and client over a link; the static musl build is covered under 'State on 2026-12-11' |
| OPT-0.2 the step tracer counts only environments active in the step | 1 | **COMMITTED 2026-12-10, `8e030953b`**, with its follow-on OPT-0.2b (branch, not yet on `dev`; 8 files). Gate X-8: **taken 2026-12-08, "Only what the step used"**. A step now counts an environment that produced an event in it (at its declared coverage intersected with the event's), the environment each tool call of the step ran in, and the session's live containers (the newest declared one, plus an older one whose newest declaration is not the stop mark); a stopped container that was replaced no longer taints later steps. Every tool call of a new trace is stamped with its target (the follow-on OPT-0.2b, after the owner's answers of 2026-12-10 in the table below). The one public addition and the new values are in 'Public and wire changes of wave B'. Verified: Linux `HydrangeaTraceTests` 75 and the `Trace|Redo|Drill` filter 145 pass; macOS 75, 145 and `HydrangeaLeaseTraceRingTests` 3 pass; the app builds and `TraceToolTarget|TraceIngestWiring` (22 tests) pass on the merged head; each fix round added a test that fails before its fix. **No visible effect in production yet** (see the known limits: the feed that would write the agent marker has no caller, agent shell events are filed under another identity, step boundaries are off by default). Not run: Windows; the app's whole suite |
| OPT-0.3 kernel gate
| OPT-0.3 kernel gate: no recursion, no allocation on read opens without read rules, ring 2048 to 16384 | 1.5 | **COMMITTED 2026-12-09, `729e61694`** (branch, not yet on `dev`; 3 files: gate, gate test, the gate's README). Item 1: the event read loops instead of recursing. Item 2: a read-only open of a registered process returns at once when no read rule exists (a counter set under the gate's lock with the table swap; write opens are unchanged). Item 4: the ring holds 16384 records (5 MiB) and is allocated with `kvcalloc`, because `kcalloc` tops out at 4 MiB and the gate would have switched itself off at boot. **Item 2's "no allocation" is shown by inspection and behaviour tests only:** the shipped kernel config has no slab statistics, tracing or fault injection, so no test counts allocations. Item 3 (the UDP label) is the separate package OPT-0.3.3 in wave B. Verified: kernel 6.18.15 built in a container and run under QEMU TCG on aarch64 only: default boot 54 passed 0 failed, writer boot 7/0, `vminitd-gate` 17/0; four single-edit reverts bite; the revert of the early return fails no test. Not run: `run-resolver-qemu.sh`, KVM, x86, real hardware, a live kernel. Reaches users only with the next kernel image the owner publishes |
| OPT-0.3.3 UDP labelled as UDP (kernel label, five Swift parsers, public `Family` enum) | 1 | **COMMITTED 2026-12-11, `064fd0eee`** (branch, not yet on `dev`; 11 files, one of them one line of the app's `AppStore+HydrangeaNode.swift`, `connectTarget`, which writes a `udp6` target with brackets). Gate X-2: **taken 2026-12-08, "Add udp4/udp6"** (held in wave B because it shares `HydrangeaNodeTrace.swift` and the trace types with OPT-0.2 and needs a kernel build). The kernel gate labels a connect on a datagram socket whose protocol is UDP or UDP-Lite `udp4` or `udp6` (a ping socket and a raw socket keep the TCP label); the parsers in `HydrangeaTraceScopes`, `LeaseGuestTrace` and `HydrangeaGateBindingTable` and the resolver join read the new labels; `HydrangeaTraceNetworkConnect.Family` gains `udp4` and `udp6` (the one public addition; an old reader keeps them as unknown values, byte for byte, and a test pins that). The gate never denies a connect and its rules match file paths only, so the label change is not a change of enforcement; network reach is still decided by scope, not by family. `WorkspaceObservedConnect.Family` got no UDP cases (no engine reports connects). Review 1 and a fix round: the family follows the socket's protocol, and a connect with a too-short address now writes the fixed text `af=?` (see 'Defects in existing code that wave C found and fixed'). Verified: the kernel built into 6.18.15 and run under QEMU (TCG, aarch64) 77 passed and 0 failed (65 existing and 12 new), writer boot 7 and 0, the new cases fail on the unmodified kernel; Linux Trace and Protocol pass, Workspaces and Node with the known failures only; macOS Trace 86, Node 309 and Workspaces 75 pass, with `HydrangeaTraceUDPConnectTests` 11, `UDPConnectParsingTests` 8 and `HydrangeaNodeTraceUDPResolverTests` 7, and the app builds with the changed line. Reaches users only with the next kernel image the owner publishes, and only once readers are updated (see the known limits). Not run: a live kernel, KVM, x86, real hardware |
| OPT-0.4 one pooled upstream `URLSession` per Claude token proxy | 1.5 | **COMMITTED 2026-12-10, `c5bf48ff8`** (branch, not yet on `dev`; 2 files: `ClaudeTokenProxy.swift`, new `ClaudeTokenProxyConnectionReuseTests.swift`). Autonomous (SECURITY and PERFORMANCE). The Linux container proxy (`ApprovalServerRegistry`, split out as OPT-0.4b) is X-3, not here. Each proxy owns one long-lived upstream session (ephemeral, no cookie store, URL cache or credential store; redirects never followed; 256 connections per host; callbacks routed by task identity; closed by `stop()` and `deinit`). Twenty sequential requests through a real proxy listener on Linux opened 20 upstream connections before and 1 after. **A defect in existing code was fixed on macOS:** an upstream 401 with a Basic, Digest, NTLM or Negotiate challenge made the system re-send the request, and a streamed POST waited until its timeout; the challenge is now cancelled and the 401 relayed once. Verified: Linux `HydrangeaPluginClaudeTests` 64 and the new suite 10 of 10 (five runs); macOS 65 and 11 of 11 (five runs); on the merged head the package's `HydrangeaPluginClaudeTests` pass (66 tests) and the app's proxy registry, lease-key and translation filter passes (10 tests). **Not measured:** the TLS handshake saving (a 30 ms emulated setup went from about 35 ms to 2 to 5 ms; that is an emulation, not TLS). Not run: a real HTTPS upstream, many concurrent SSE streams on one session, Windows. The commit is not in the static musl build of `1e0d84f47` |
| OPT-0.4b Linux container token proxy | 2 to 3 | OPEN. Product decision X-3, **not asked yet**; scheduled with the vault plan's Linux row ES4, not in Phase 0 |
| OPT-0.5 containers live across turns, Linux plugins attach for loss, SSE keep-alive (investigate first), NIO threads | 3 | **COMMITTED 2026-12-10, `46e588bc0`** (branch, not yet on `dev`; 13 files, one of them the app's `MCPApprovalServerTests`; no public declaration changed). Autonomous (SECURITY for 0.5.1). The control socket of a session outlives a turn (package `retainSocket` and `releaseRetainedSocket`; the provider retains it after the bind, so the container keeps one bind-mounted socket file instead of being stopped and recreated each turn; a replaced file fails the bind closed); a container is declared lost only after three consecutive not-running reads, or at once when it was replaced; the attachment code of the five backends now compiles on Linux, so Linux runs attach to the container and report its loss; SSE tool calls use chunked framing and keep the connection alive in both servers (the daemon's tool server and the app's `MCPApprovalServer`; item 4 turned out to be doable: Claude Code reuses the connection); the event loop group is capped at `min(cores, 4)` with a floor of 2. A **defect in existing code** was fixed (see 'Defects in existing code that wave B found'). Verified: Linux ToolServer 20, PluginKit 24, PluginClaude 55, Codex 11, Grok 6, ACP 5; macOS ToolServer 20, PluginKit 24, Codex 11, Grok 6, ACP 5, HydrangeadCore 62, `ListenerLifetimeTests` (12) and `ContainerLossPollTests` (4); the app's `MCPApprovalServerTests` (11) pass on the merged head, which also carries the change that `dev` made to `MCPApprovalServer.swift`; reverting each fix fails its test. **Not tested:** Codex and Grok connection reuse with keep-alive SSE. Included in the static musl build of `1e0d84f47`. Not run: Windows |
| OPT-0.6 resumed Codex, ACP and Grok turns keep the five Nucleic tools | 0.5 | **COMMITTED 2026-12-09, `1956d91d3`** (branch, not yet on `dev`; 4 files). The four `runSpec(resuming:)` helpers (Codex app server, Codex exec, ACP, Grok) now carry the knowledge, Obsidian, Obsidian events and pull-request review fields (and the monitor event sink for Codex and ACP). Four new tests in `RunSpecCompatTests` fail with the fix reverted. Verified on macOS: `RunSpecCompatTests` 5, the `RunSpec` and `Resume` filter 11, the step-boundary and neighbour suites 29; the app's whole suite was not run |
| OPT-0.7 lease stdin, ring, admission, remote routing, start races, frame size | 4 | **COMMITTED 2026-12-10, `6a45836af`** (branch, not yet on `dev`; 14 files; no public declaration changed). Autonomous (DATA LOSS class); the append cap only. The window of 32 is X-4: **taken 2026-12-08, "Internal sizes only"** (the window stays 8); C5's next round does not run beside it. Done: stdin of a leased command is re-sent only where it was lost (after a failed send or a reopen: every retained chunk once, in order; on the live channel: a probe and one go-back, no timed copy) and a real loss beyond the 16 MiB retention fails visibly as `stdinLost`; `LeaseExecRing` acknowledges in place and the output pump no longer copies the ring (400 appends and 400 acknowledgements with 8 MiB buffered: 0.10 s before, 0.0008 s after); lifecycle calls of a remote lease reach the remote provider (tombstones: 256 entries, 10 minutes); the start races of `ensureRunning` and the channel open; lease frames sized to the lease channel (104,857 bytes on the LAN, was 26,214; 26,214 relayed, was 6,553). **Item 3, the capacity reservation, has no production effect yet:** the protocol `WorkspaceCapacityReserving` is `package` and no provider adopts it (the app's providers are in another package). **The stdout throughput measurement was replaced** by isolated measurements of the ring and the pump. Two defects in existing code were fixed (see below). Verified: Linux lease, adapter, admission, ring and frame suites 85 tests, five runs in a row; a property table of 432 combinations over an in-order, rate-limited link model (360 complete with every byte once, 42 fail with `stdinLost` after a real loss, 30 are listed expected failures at 5 KiB/s; 46.7 s Linux, 42.6 s macOS); macOS lease filter 70 tests; on the merged head `LeaseStdinResendTests` 38 tests in 4 suites and the package suites `HydrangeaNodeTests` 302, `HydrangeaTraceTests` 75 pass; the app's `WorkspaceExecAdapterTests` (2) pass. Not in the static musl build. Not run: Windows, a real two-Mac link. **Item 3 now has one adopter (2026-12-11, `8a47ff493`, "OPT-0.7 follow-up: the macOS VM provider adopts WorkspaceCapacityReserving"; branch, not yet on `dev`; 4 files).** The owner's answer was "VM provider only, via SPI": `WorkspaceCapacityReserving` is now `@_spi(HostSafety) public` in `HydrangeaWorkspaceRuntime` (four approved rows, Group F of `SPI-APPROVED.txt`), `MacVMWorkspaceExecProvider` adopts it through an extension and an internal seam (`MacVMGuestSlots`) over the guest-slot count, containers stay unlimited, and `NucleicWorkspaceHost.swift` is untouched. The reservation is checked against the provider's guest slots (`MacVMManager.admission().hasSlot(for:)`). Verified: Linux 13 tests; macOS the new `MacVMCapacityReservationTests` (12) and the neighbouring suites (27 tests in 5 suites on the merged head), `WorkspaceLeaseAdmissionTests` 6; the surface check passes with the four rows. No proof rows: the new tests use declarations that do not exist on the base. Review 3: commit as is; its small items are in the follow-ups and the limits are in the known limits of wave C |
| OPT-0.8 `hydrangead` control: cancellable `sessionEvents`, bounded refusals, off-pool writes, launcher, tree kill | 2.5 | **COMMITTED 2026-12-09, `526f9b5b6`** (branch, not yet on `dev`; 8 files; no public declaration changed). The `sessionEvents` wait honours cancellation and the endpoint lists it under `cancelsOnClose`; refusals go through one lingering thread with a cap of 64; the control client writes on its own serial queue; the launcher scans its output from a head index (linear) and resolves a command name against the child's `PATH` on Darwin (a missing name is a typed spawn error); `terminate(tree:)` signals descendants only for a bare host child that has not exited, and only after its process start time is re-read and matches. Two reviews; the first found a HIGH (a raw `kill` of a possibly reused pid) that fix round 2 removed. Verified: Linux `HydrangeadCoreTests` 53 of 54 (the one failure, "supervision escalates to SIGKILL when SIGTERM is ignored", also fails on the unmodified tree in the container, where `/bin/sh` is hydrashell), `HydrangeadControlTests` 11; macOS 52 and 11; the tree and FIFO tests ran ten times on each platform. One full-suite hang on Linux in 1 of 8 runs was not explained. Nothing calls `terminate(tree:)` yet. Not run: musl and Windows builds. Follow-ups below |
| OPT-0.9 checkpoint path, length and digest checks (Claude; shared validator in PluginKit) | 1.5 | **COMMITTED 2026-12-09, `d65ad2c87`** (branch, not yet on `dev`; 6 files). A shared validator `CheckpointPath` in PluginKit (length, control characters, absolute and `..` paths, component count, allowed first folder) and a safe reader `CheckpointFile` (parent resolved inside the session home, no link followed, regular file, size checked before the read, 1 GiB bound, one read for the hash and the scan); Claude and Codex resume use them, `hasDeferMarker` parses JSON, and an unsafe or mismatched file fails as `rolloutMismatch` (Claude) or `rolloutMissing` (Codex) with a neutral text. No new public case (see the follow-ups). Verified after fix round 2: Linux PluginKit 24, Claude 54, Codex 11; macOS the same counts; the app's step-boundary filter (29 tests) ran on the earlier snapshot, not on the final files. Not run: musl and Windows builds; the lane code that also reads checkpoint paths was not reviewed |
| OPT-0.10 one projection target, NIO conditions | 1 | **COMMITTED 2026-12-11, `dfcf288fb`** (branch, not yet on `dev`; 7 files, +31 and -1,237 lines). Autonomous. It ran before H3 SB1, which rule (1) below did not allow: the manifests were sequenced with round U1 instead (U1 added its five dependency lines after this commit). The root package's second projection target `NucleicRemoteProjection` (a copy of the package's `HydrangeaRemoteProjection`) and its three duplicate test files are removed (the three files were identical to those in `hydrangea/Tests/HydrangeaRemoteProjectionTests` apart from the import line; those 49 tests still run); `NucleicProtocolC` and its test target now depend on the package's target; the convergence check lost three mappings (585 to 582 checks). The six NIO dependency lines of `HydrangeaPluginKit` (NIOCore, NIOPosix, NIOHTTP1), `HydrangeaPluginClaudeTests` (NIOCore, NIOPosix) and `HydrangeaToolServer` (NIOCore) carry the platform condition macOS, Linux and Windows like the other targets; `_CryptoExtras` stays unconditional (it is imported on every platform and CryptoKit has no RSA). No new test and no proof row: nothing in behaviour changed. Verified: Linux package build and tests; Linux root `swift build --build-tests` (`NucleicProtocolCTests` 4 of 4); macOS package; macOS app build with the projection tests (6 and 19); iOS `xcodebuild` BUILD SUCCEEDED; a static musl `nucleicd` (4,360 s, one job). Review 2: clean; LOW findings only (stale comments and documents that name the removed target; two code comments are corrected in the documentation commit of wave C, the rest are in the follow-ups). The logs of the three host runs were not saved. Not run: Windows |
| OPT-0.11 local portability check (static Linux build, iPhone compile, purity scans, report-only dependency-version comparison) | 2 | **COMMITTED 2026-12-11, `058ead44d`** (branch, not yet on `dev`; 6 files; its test cases are in `ad654466d`). Gate X-5: **taken 2026-12-08, "Local portability check"**: a local make target and scripts, no pushed workflow. `make check-portability` (script `scripts/check-portability.sh`, mode 755; `ARGS="--only a,b"` or `--skip`) runs six steps: `musl` (a static Linux build of the daemon; it downloads the Static Linux SDK only with `--install-sdk` or `PORTABILITY_INSTALL_SDK=1`, and is otherwise reported as skipped), `ios` (an unsigned generic iOS compile), `purity`, `surface`, `convergence` and `parity` (the new report-only comparison of the two `Package.resolved` files, `scripts/check-resolved-parity.py`: 14 version differences and 3 root-only pins, 17 in all; aligning them stays a separate later step). A run in which no step ran exits 1. The brand gate of `tools/hydrangea-purity` now covers `HydrangeaMesh` and the vault targets: 70 new baseline rows (68 mesh, 2 vault), of which 38 are marked to migrate and 32 stay permanent (see the known limits); the scan reads 162 permanent, 2 dual-emit, 84 to migrate and 8 unclassified hits (`--mode fail` stays red on the 84 and the 8, as before), and the check allows exactly those eight unclassified hits by name. Review 4 found three HIGH and four MEDIUM findings (a purity step that passed on an unparseable summary, a run that exits 0 when every step is skipped, ten mesh rows misclassified as permanent, quote injection through the scratch path, the unprompted SDK download, a script that was not executable and others); all ten were fixed in a second round. Verified: in a scratch Linux container with the image's real bash, `--skip musl,ios` passed its four steps (before and after the commits); `ios` passed on the Mac with the final script, in 94 s, BUILD SUCCEEDED (and so under macOS's bash 3.2); `test_check.py` 48 tests pass. **Not run: the `musl` step with the final script** (an earlier version's real build died at step 880 of 882 when the container's agent stopped answering, probably for lack of memory; the last green static build is OPT-0.10's) |
| OPT-0.12 F6 break-out | 2.5 plus owner steps | **NOT started** (2026-12-11). Gate OD-1: **taken 2026-12-08, "Break out now"**. Wave C. Kernel add-on and build scripts to a public `hydrangeaos-kernel` repository, suffix data to a public Swift package, licence file fixed, the four disabled child projections marked private. **Waits for the owner to create the two public repositories**; it is the only package of Phase 0 that is not committed. The brand gate's new rows that must stay permanent (see the known limits of wave C) are input to it |
| Surface check gaps and the shared tool files (host-git round U1's prerequisite, and the files that the wave's five packages share) | not sized | **COMMITTED 2026-12-11, `6568e3d6a`** (the gaps; 4 files: `check.py`, `test_check.py` and `README.md` in `tools/hydrangea-purity`, and the key column of `SPI-APPROVED.txt`) **and `ad654466d`** (`SPI-APPROVED.txt`, `surface-baseline.json`, `test_check.py`; branch, not yet on `dev`). The surface check now covers enum cases and protocol requirements of SPI types, extensions of SPI types in every target, validates the `<Target>:` prefix of a key and lexes regular-expression literals (fail closed); `test_check.py` 44 cases at the first commit, 48 at the second. The second commit adds the baseline's three keys of the wave (`var WireCapabilities.canReceiveByteStrings`, `case HydrangeaTraceNetworkConnect.Family.udp4` and `.udp6`; nothing else differs), Group F (the capacity protocol's four rows) and row B14w, and extends the pin of own-SPI keys to 37. Several approved rows may now hold one key (carried by `058ead44d`). Verified before and after the commits: `check.py --surface` PASS (files 678, declarations 19,092, SPI 37, approved rows 84, 0 failures), purity tests 48 OK, convergence 582 PASS. The symbol-graph path's member test was only unit-tested on a hand-built graph |
| OPT-1.1 zero-copy CBOR, single-copy Noise, priority mesh | about 12 | OPEN. Autonomous. After L3 (shares files with 0.1a, 0.1b, 0.1c); wire stays byte-identical |
| OPT-1.2 SQLite metadata and full history clean-up | about 18 | OPEN. Gate OD-10: **taken 2026-12-08, "Approve both"** (SQLite index with a verified one-time import; full clean-up once every device runs a new enough build; legacy files kept for channels that can still downgrade). DATA LOSS class. After L3. Runs before 1.3 where both touch `HydrangeaShardStore` I/O |
| OPT-1.3 durability service off the main thread | about 9 | OPEN. Gate X-7 (facade or conversion): **taken 2026-12-08, "Keep now, convert with the redesign"** (key handling and heads sorting off the main thread behind the unchanged interface now; the full conversion inside OPT-2.4). `FetchManifestChain` is OD-3 (taken). The Snapshotter part after H3 SB3 |
| OPT-1.4 `GitRunner` threads and spawns | about 11 | OPEN. Autonomous apart from the libgit2 licence question. **After H3 SB3**; item 1 (thread-free spawn) lands once on the shared spawn core (round U6); item 4's native reader is the app's `HostGitReadRepository`, with or after U8 |
| OPT-1.5 implicit lock storms, handover fence | about 4.5 | OPEN. Gate OD-3: **taken 2026-12-08, "Add both, behind a capability"** (the try-once batched lock request and the handover fence). After L3 |
| OPT-1.6 kernel RCU, trace pipeline, shell, VM I/O | about 13 | OPEN. After L3; the record and protocol parts wait for X-6 (guest and kernel ABI), **not asked yet** |
| OPT-2.1 module graph | not sized | OPEN. Mostly owner-gated (OD-6, OD-7); item 5 (Lanes) Autonomous. Phase 2. Must not move `HydrangeaCore/Support/{GitRunner, HostGit*}` while U rounds run |
| OPT-2.2 principal and policy | not sized | OPEN. OD-5, OD-7, OD-11 (not asked). Phase 2 |
| OPT-2.3 public vault | not sized | OPEN. OD-5, OD-6 (not asked). Phase 2; before V4 if approved |
| OPT-2.4 `HydrangeaNodeClient` facade | not sized | OPEN. OD-7 (not asked). Phase 2; before Stage 2 if approved |
| OPT-2.5 PluginKit engine | not sized | OPEN. OD-8 (not asked). Phase 2 |
| OPT-2.6 Track H unification (one safety module) | about 36 for the unification rounds U0 to U8 (range 30 to 45), plus about 27 for the sandbox step | OPEN. Gate OD-9: **approved 2026-12-08, "Approve, plan it first", then "Approve as proposed"**. Built in the shared module `HydrangeaHostSafety`; order in the row 'H3 landing 1b' (U0, U1, SB1, SB2, SB4, SB3, SB5, then U2 to U8 beside and after H2). Details: host git plan H3-D273 to H3-D277. **Round U0 COMMITTED 2026-12-10, `ab768dcd2`** (branch, not yet on `dev`; 20 files, two of them renames): the new library product and module `HydrangeaHostSafety` (no dependencies) holds `SpawnSignalMask`, behind the SPI group `HostSafety` (the three declarations of group A that the owner approved; `withEmptyMaskAttributes` stays `package`); the app's copy and the package's copy in `HydrangeaProtocol` are deleted, so there is one copy instead of two (the two were identical line by line); `SPI-APPROVED.txt`, a README, and the surface check `check.py --surface` with a baseline and tests. Verified: Linux hydrangea build, `HydrangeaHostSafetyTests` 1 test (4 cases), Protocol 264, the root `NucleicCore` built on Linux with the app copy deleted; macOS Protocol 259, Core 279 (`--no-parallel`), HydrangeadCore 62, the app builds and `GitRunnerTimeoutTests` (2) pass; `--surface` PASS, `test_check.py` 30 tests, purity 186 hits with 46 MIGRATE and 8 UNCLASSIFIED (unchanged), convergence 585 pass and 0 drift, on the merged head. `HydrangeaHostSafetyTests` has 0 tests on Darwin (the module is empty there). Not run: Windows and iOS builds; the static musl build of `1e0d84f47` includes the module. **Round U1 COMMITTED 2026-12-11, `cefcb26f7`** (branch, not yet on `dev`; 51 files; decisions H3-D293 to H3-D301 and limits 205 to 211 of the host git plan). The descriptor-safe file open exists once, as `DescriptorFileOpen` in `HydrangeaHostSafety`: group B's seventeen declarations and the members the owner approved ("Approve the recommended set (Recommended)": `Failure`'s `code`, `init(code:)` and `description` and its conformances, `Identity.init(_:)`, and the conformances of `Access`, `MapStrategy` and `FileInfo`; rows B3a and B6a to B6e), plus row B14w, the Windows spelling of `writeNewFile`, added on the supervisor's ruling. The app's `SessionFileOpen` and the package's `TranscriptFileOpen` are typealiases of it (the package's handle-based API is a `package` extension inside the module); no call site was rewritten (one import line in each of 8 package files, 20 app source files and 10 app test files; six calls pass `mode: 0o666`; five manifest lines). A golden capture of the old code (410 rows on Linux, 438 on Darwin) is reproduced by the new code on both. **One visible difference, accepted by the owner ("Accept the new text (Recommended)"):** the default error text and `NSError` domain of the app's file-open failure now name the module (U1-D10). **One defect in existing code was fixed:** a read with a limit of `Int.max` crashed the app. Verified: Linux package build and tests (`HydrangeaCoreTests --no-parallel` 286, known failures only) and `NucleicCore`; macOS `HydrangeaCoreTests --no-parallel` 286, the app build, the app's file-open suites (38 tests in 17 suites) and the iOS compile of the head; the surface check and eight single-edit proof rows. Not run: the round's own static musl build, Windows (the Windows branch has not been compiled by anyone in this work), the app's whole suite. **Next: round SB1 (the confinement core), in the plan's order;** what it must take from U1 is in H3-D300 |
| OPT-2.7 G1 without a TLS pre-parser | not sized | OPEN. OD-4 (not asked). With G1 |
| OPT-3.1 to OPT-3.6 | not sized | OPEN. After Stage 2. OD-11 (3.1, 3.2), OD-12 (3.4, 3.5); 3.3 (on-disk format of the chunk store, delta transfer) and 3.6 (guest ABI, X-6) are NOT Autonomous, contrary to the handoff |

**Waves and landing points.** Wave A (0.1a, 0.1c, 0.3, 0.6, 0.8, 0.9; 10.5 days) starts first and is otherwise ready; wave B (0.1b, 0.2, 0.4, 0.5, 0.7, 0.3.3; 12.5 days) starts after L1; wave C (0.10 then 0.11; in parallel 0.1d and 0.12; 7 days) starts after L2. Phase 0 is 30 days: 25 Autonomous and 5 whose gate (OD-1, OD-2, X-2) is now taken. A landing point is a supervisor turn that ends as completed with no background watch armed; each runs the whole Linux package suite against a pre-wave baseline, the Darwin package suite (macOS VM), the app's whole suite on a quiet Mac, and `make check-convergence`.

| Landing point | After | Adds to the usual set | What it leaves behind |
|---|---|---|---|
| L1 | wave A | the owner's two-Mac drills (B4, B6, B9) wait for it: Nagle stalls and the 15-second multipath failback would show as drill failures | faster LAN, fewer failbacks, checkpoint path checks, `hydrangead` control hardening, kernel source fixed (unpublished) |
| L2 | wave B | a static musl `nucleicd` build | container reuse across turns, pooled proxy connections, lease fixes, the tracer fix |
| L3 = Phase 0 done | wave C | the local portability check green (static Linux, iPhone compile, purity, convergence) | one projection target, compact client bytes, the licence break-out; Phase 1 baselines are taken on this tree |

**Rules that tie Track O to the other tracks.** (1) OPT-0.10 waits for H3 SB1's commit (root `Package.swift`). (2) OPT-1.4 and the Snapshotter part of OPT-1.3 wait for H3 SB3 (same `GitRunner`, `HostGitHardening`, `HostGitProfile`, `HydrangeaSnapshotter`, `ProjectConvergenceFollower`). (3) One owner at a time for these files across ALL tracks: `hydrangea/Package.swift`, root `Package.swift`, `Package.resolved`, `Sources/NucleicCore/AppStore.swift` (one writer per round; no Phase 0 package writes it, so it binds SB3, SB4 and the U rounds), `hydrangea/Sources/HydrangeaCore/Support/{GitRunner,HostGitHardening,HostGitProfile}.swift`, `Sources/NucleicCore/Git/GitRunner.swift`, `Sources/NucleicCore/Git/HostGit*.swift`, `hydrangea/Sources/HydrangeaCore/HydrangeaSnapshotter.swift`, `hydrangea/Sources/HydrangeaConvergence/ProjectConvergenceFollower.swift`, `hydrangea/Sources/HydrangeadCore/Workspaces/HydrangeadHostLauncher.swift`, everything under `hydrangea/Sources/HydrangeaHostSafety/`, and the lease files (OPT-0.7 against C5's next round). (4) SB1's facts run (F0-1) needs the Mac alone; Phase 0's Darwin package runs go to macOS VMs (four across all agents; the Mac keeps its two heavy slots for app runs, iPhone compiles and benchmarks). (5) The portability check runs at every landing point. (6) Every fix adds its own before/after test (X-1); no behaviour changes without it.

**The gate classes as corrected by the intake** (the handoff calls these Autonomous; they are not): OPT-0.1.2 all of it (OD-2: `BridgeData` is public and its fixtures are frozen); OPT-0.2 (a safety rule for B7: ruling X-8); OPT-0.3.3 (X-2: a securityfs record format and a public wire enum); OPT-0.4b (X-3: product decision); OPT-0.7.6's window of 32 (X-4); OPT-0.11's pushed workflow (outward) and the `Package.resolved` parity (14 pins differ today); OPT-1.3 item 1 (X-7: `HydrangeaService` is a public `@MainActor` class); OPT-1.4's libgit2 (licence: GPL-2.0 with exception); OPT-1.5's handover fence (a wire field: OD-3); OPT-1.6's new kernel events and incremental `BindExecSubject` (X-6: kernel and guest ABI); OPT-2.1 (mostly gated); OPT-3.3 and OPT-3.6. Two classes the handoff's rule implies and the intake names: the on-disk format of a shipped store, and a guest-image or kernel ABI.

**The owner's decisions of 2026-12-08** (each with its consequence):

| Decision | The owner's choice | Consequence |
|---|---|---|
| The handoff | "You are the long-running orchestrator in question." | This session integrates and executes the handoff following its section 1 |
| Build rules | "macOS VMs are now acceptable, update rules." | The job's earlier rule of no VM tools is lifted: Darwin builds and tests run in a macOS VM (freed with suspend or kill the moment it is idle) or through the host shell on the build Mac |
| OD-9 | "Approve, plan it first", then, with the plan in hand, "Approve as proposed" | A new leaf target `HydrangeaHostSafety` in the hydrangea package, seen by the app through ONE SPI group (nothing added to the plain public surface), an approved-list file and a build check; 37 exact declarations and 36 type names approved; each round's member list goes to the owner before that round is written (host git plan H3-D274) |
| Host-git order | "Sandbox in shared module, now" | The sandbox's confinement core is built once, in the shared module, beside Phase 0: rounds U0, U1, SB1, SB2, SB4, SB3, SB5, then U2 to U8 beside and after H2; the three environment keys of the earlier sandbox plan are never created; `HYDRANGEA_HOSTGIT_PROFILE_ROOT` ends in round U4 (H3-D273) |
| Design A | "B stands; study later" | The handoff's "host-owned `.git` admin metadata outside agent-writable mounts" is not adopted now; a 2-day study of the stronger form follows H2 (H3-D276) |
| X-1 removed tests | "New small tests only" | Each fix adds its own before/after test; the tests removed on 2026-12-08 (`39997877e2`) may be read for ideas and are not restored |
| OD-2 | "Add the capability flag" | Hosts announce that they read compact bytes; senders that see it switch (OPT-0.1d) |
| X-8 trace rule | "Only what the step used" | Environments that produced events in the step, the step's own tool target and the chat's main container count; accepted risk (a background process started earlier on the host) is named in the re-run card (OPT-0.2) |
| X-2 | "Add udp4/udp6" | Additive trace format and kernel label; the fixed kernel reaches users with the next kernel image the owner publishes (OPT-0.3.3) |
| OD-1 | "Break out now" | OPT-0.12 as described above; the owner creates the two public repositories |
| X-5 | "Local portability check" | OPT-0.11 as a local make target and scripts; no pushed workflow |
| OD-3 | "Add both, behind a capability" | OPT-1.5 and the batched history walk of OPT-1.3 (try-once batched lock request, handover fence) |
| OD-10 | "Approve both" | OPT-1.2 as described above |
| X-7 | Decided 2026-12-08 (round 4, after the exploration; on the morning of the same day the owner had asked for a deeper explanation and the row read "not decided"): "Keep now, convert with the redesign" | Question: how to get `HydrangeaService` (a public `@MainActor` class; OPT-1.3 item 1) off the main thread: keep its public interface, convert it and the node's public `@MainActor` layer now, or a third way. Consequence: the key handling (the Keychain read on the main thread when a project's key is missing) and the heads sorting move off the main thread behind the unchanged interface now (about 1 to 1.5 days plus 0.5 for measurement; no public change; the producer pass gains one pause, so its chat is reserved before it); the full conversion happens inside OPT-2.4 (OD-7). The exploration is `opt-x7-explore.md` in the notes folder |
| X-4 | Decided 2026-12-08 (round 4): "Internal sizes only" | Question: lease output on a leased remote workspace streams in 25.6 KB pieces on the LAN (6.4 KB over the relay), about 4 MB/s at best; raise only the internal sizes, or also allow a window of 32 as a public setting. Consequence: OPT-0.7 raises the lease buffer and the piece size (about 4 times faster); the window stays 8 and the public `LiveViewLimits.windowRange` is unchanged. The intake's text called the second option "the window of 32" |
| Host-git sandbox step, 2026-12-05 to 2026-12-09 | B-4 "Compile once, apply per call"; scratch layout "A small pool of areas"; hard links "Stated limit" (and, on 2026-12-05, B-1 "One hidden default", B-2 "Message + banner row", B-3 "Project is unavailable") | The questions and what each fixes are in the host git plan, H3-D278 to H3-D281. The scratch layout is the supervisor's suggestion that the owner took; the design step of the sandbox round must confirm it before it is built |
| Strict link rule (OPT-0.9, ruling 4 of wave A), decided 2026-12-10 | "Keep it strict" | Question: a session home whose first folder (`projects`, `sessions`) is a link leaving the home is refused; keep that, or allow the first folder to be a link. Consequence: the rule stands. A user's own host-run `~/.claude` or `~/.codex` whose `projects` or `sessions` folder is a link to a place outside it will not resume a step |
| LAN p99 criterion of OPT-0.1a, decided 2026-12-10 | "Measure on the real LAN" | Question: accept the 7 to 11 ms that loopback shows, or define a measurement that can show the effect. Consequence: no engineering now; the criterion cannot be checked on loopback and is measured again between the two Macs during the owner's drills B6 and B9 |
| OPT-0.2, the tracer's target, decided 2026-12-10 | "Add the target, then land" | Question: the node builds every agent event with a placeholder environment, so the rule "the step's own tool target" could not fire in production (a step could read "nothing unobserved" when it used a VM); add the target, land as it is, or hold. Consequence: one source-compatible public addition, the agent trace observation gains an optional environment the tool call ran in, and the app reports it (OPT-0.2b); the exact declaration was told to the owner before it landed |
| OPT-0.2, old traces, decided 2026-12-10 | "Mark new traces, keep old rule for old" | Question: a trace written before this change cannot say where a tool call ran; read it by the new rule (and lose its old "unknown"), or keep the old rule for it. Consequence: new producers stamp every tool call explicitly (including "own environment"); a tool call with no stamp marks an old trace and is read by the old rule (every attached environment counts); one more value convention in the existing environment field |
| Disk, decided 2026-12-10 | "Pause heavy builds"; later "Resume, one at a time" | Question (about 03:00 UTC, with 27 to 33 GiB free): how to go on while the disk is short. "Pause heavy builds": workers finish writing and Linux tests only; every macOS and app build waits. About 07:55 UTC, with 92 GiB free and no VM clones left: "Resume, one at a time": one verification worker, the hydrangea package first and then the app, never both at once, stop under 40 GiB free. Consequence: the working rules of 2026-12-10 below |
| Build rate, decided 2026-12-11 | "Two, with a 60 GiB floor (Recommended)" | Question: go on with one heavy job at a time on the Mac (the rule since 2026-12-10, while the disk was short) or run two. Consequence: two heavy jobs at once; the first slot needs 40 GiB free, the second 60 GiB, checked on the host (H3-D301) |
| Lease stdin flow control, decided 2026-12-11 | "Design first, then ask me (Recommended)"; with the design in hand: "Stage 1 now; ask again for 2 (Recommended)"; when: "After wave C lands (Recommended)" | Question: back-pressure for a leased command's stdin changes the writer's contract, so how to go on. Consequence: the design is written (`lease-stdin-flow-design.md`, its model completes 648 of 648 transfers where today's rules fail 118). **Stage 1 only is approved**: the grantor's bounded queue and writer off its actor, the borrower honouring the refusal frame (`inputRejected`), and two review items of wave B (R8-2, R8-4; R8-6 where it fits); nothing public, one package protocol, and one visible change (a failed pipe write closes stdin). It is dispatched after wave C lands, with the trace identity package. Stage 2 (four wire names) and stage 3 (one public requirement) come back to the owner with stage 1's measurements; their names are in the follow-ups |
| Trace identity package, decided 2026-12-11 | "Schedule it after wave C (Recommended)" | Question: when to build the package that wires the agent marker, makes it expire per turn and files agent shell events under the container's identity (the prerequisite for OPT-0.2 to have a visible effect). Consequence: dispatched after wave C lands |
| Capacity reservation, decided 2026-12-11 | "VM provider only, via SPI (Recommended)" | Question: publish `WorkspaceCapacityReserving` as a public or SPI declaration so the app's providers can adopt it, or leave it unadopted. Consequence: `@_spi(HostSafety) public` with four approved rows (Group F), adopted by the macOS VM provider only; containers stay unlimited (`8a47ff493`; H3-D299) |
| Host-git round U1, the members, decided 2026-12-11 | "Approve the recommended set (Recommended)" | Question: the members and conformances that `DescriptorFileOpen` needs beyond group B (H3-D274: each round's member list goes to the owner first). Consequence: rows B3a and B6a to B6e of `SPI-APPROVED.txt` (H3-D294) |
| Host-git round U1, the error text, decided 2026-12-11 | "Accept the new text (Recommended)" | Question: the app's file-open failure changed its default error text and `NSError` domain with the module; the old text could not be restored on macOS without a new SPI declaration. Consequence: the new text stands, pinned by a test, and the extension that tried to restore it is removed (difference U1-D10; H3-D296) |

**Still to be asked:** before Phase 2 or 3: X-3, X-6, OD-5, OD-4, OD-6, OD-7, OD-8, OD-11, OD-12; and the host-git track's later questions (its section 5.2: Q4 the package's behaviour when hosted by the app, Q5 H2's start, Q7 the state-file bounds, Q8 where OPT-1.4 item 1 lands). X-4 and X-7 were answered on 2026-12-08 (round 4, table above); the list of everything that waits for the owner is under 'Waiting for the owner' below.

**State on 2026-12-08.** The build Mac has 21 GiB of free disk and a read-only size survey is running: **no Phase 0 build starts before space is found** (the standing rule: under 40 GiB, stop and ask); wave A is otherwise ready. Release 1053 is confirmed from the log on octopus to contain the notices fix, and the launch banners are gone as far as the log can show. Phase 0 is about 30 days of Orchestra time (8 to 10 working days, longer by about a third if the Mac is contended); Phase 1 about 67.5 (intake estimates). Not yet in the remaining-total arithmetic of 'Order and milestones'.

**State on 2026-12-09: wave A is written, reviewed three times and committed on the session branch; it is not on `dev` yet.** All six packages are in the table above with their commit ids (`1956d91d3`, `0fde5b4bc`, `ad25fa67d`, `729e61694`, `d65ad2c87`, `526f9b5b6`). Against landing point L1: the usual set is only partly run. Done: the Linux and macOS per-target package suites (counts in the rows), `check-convergence` (585 pass, 0 drift) and the app's `make test-compile` plus the filtered app suites named in the rows. Not done: the app's whole suite on a quiet Mac, a Linux whole-suite run that is green (the unmodified branch head already fails it, see 'Failures that were there before wave A'), the static musl build, any Windows build, and a joint run of the final OPT-0.9 and OPT-0.8 files with the other four (the joint run used the snapshot versions of those two; each of them ran on its own after fix round 2). The owner's two-Mac drills (B4, B6, B9) wait for L1. The kernel fix reaches users only with a new kernel image the owner publishes. The orchestrator's turn that ends with the branch landing is the landing point; wave B starts after it. **Landed: wave A is on `dev` since 2026-12-08, Pacific time (21:34), as the merge commit `4d224696ec`.**

**State on 2026-12-10: wave B is written, reviewed eight times and committed on the session branch; the landing check L2 is GREEN; it is not on `dev` yet.** Five of the six packages of the wave and host-git round U0 are in the table above with their commit ids: OPT-0.1b `4a1d916ee`, OPT-0.5 `46e588bc0`, round U0 `ab768dcd2` (then the merge of `dev`, `1e0d84f47`), OPT-0.4 `c5bf48ff8`, OPT-0.2 with OPT-0.2b `8e030953b`, OPT-0.7 `6a45836af` (the branch head before this documentation commit). OPT-0.3.3 was not started and moves to the next wave. The package was written in seven fix rounds after eight adversarial reviews; each review's verdict and each fix round's result are in the notes folder (`opt-wave-b-review-1.md` to `-8.md`, `opt-wave-b-fix1.md` to `-7.md`). **The landing check** (a macOS run of the head `6a45836af`, nothing changed or merged; report `opt-wave-b-landing-check.md`): `dev` is at `31588328a`, an ancestor of the head, unmoved since the merge `1e0d84f47`. The `hydrangea` package builds on macOS (132.6 s) and every test target passes with the counts of the earlier verification, except where the fix rounds added tests: `HydrangeaTraceTests` 75 (was 67), `HydrangeaNodeTests` 302 (was 281), `HydrangeaPluginClaudeTests` 66 (was 62, and failing before OPT-0.4's last fix; now `ClaudeTokenProxyConnectionReuseTests` runs 11 tests, all passing). `LeaseStdinResendTests` passes with 38 tests in 4 suites (the 432-combination table took 42.7 s). **One failure that did not reproduce:** in the first `HydrangeaMeshTests` run only, `lockAcquireQueueGrantReleaseRoundTrip` failed at `HydrangeaWireLoopbackTests.swift:187`; it then passed alone 3 of 3, in two full-target reruns and 40 of 40 in a repeat loop. It looks like a load-sensitive race in the test; the test file and `HydrangeaLockManager` are unchanged by the branch, but the branch changed `ConnectionHandler.swift` and `LiveViewMux.swift`, which the loopback test passes through; it was not bisected because it does not reproduce, and it is not in the known-failures list. The app builds on macOS (261.7 s) with no error, `MCPApprovalServer.swift` (OPT-0.5 together with the change that `dev` made to it) compiles with its test file, and the six requested filters pass with the counts of the earlier verification: `MCPApprovalServerTests` 11, `TraceToolTarget|TraceIngestWiring` 22, `GitRunnerTimeoutTests` 2, `WorkspaceExecAdapterTests` 2, the proxy registry, lease-key and translation filter 10, `RunSpecCompatTests` 5; seven other files that use `MCPApprovalServer` beyond a constant pass one by one (`ObsidianMCPTests`, `NucleicRuntimeHostContractTests`, `LeasedClaudeRunTests`, `ClaudeMCPLaunchTests`, `KnowledgeExposureTests`, `MCPBridgeProxyTests`, `ClaudeStepBoundaryTests`). In the container: `check.py --surface` PASS, `test_check.py` 30 tests OK, the purity scan unchanged at 186 hits, 46 MIGRATE and 8 UNCLASSIFIED, convergence 585 pass and 0 drift. **Against the landing point L2 the usual set is only partly run.** Not run: the app's whole suite, any Linux build of the head, iOS, Windows. The static musl `nucleicd` was built once, from `1e0d84f47` (release, x86_64, 466 MB; the first attempt hung the 4 GiB container at step 880 of 882, the second ran with one job and took 2,180 s): that build predates OPT-0.4, OPT-0.2 and OPT-0.7, so the head `6a45836af` has no musl build. A static build was not run as a test. The orchestrator's turn that ends with the branch landing is the landing point.

**State on 2026-12-11: wave C is written, reviewed six times and committed on the session branch; Phase 0 is done except OPT-0.12; the branch is not on `dev` yet.** Landing L2 was confirmed at the start of the day (the merge `c8e49a54ef` of wave B is on `dev`, which stands at `78e87999d`, an ancestor of the branch head). The commits, in order: the surface-check gaps `6568e3d6a`, OPT-0.10 `dfcf288fb`, OPT-0.1d `7287dab9c`, OPT-0.3.3 `064fd0eee`, the capacity protocol's adoption (under OPT-0.7, item 3) `8a47ff493`, OPT-0.11 `058ead44d`, host-git round U1 (OPT-2.6) `cefcb26f7` and the shared tool files `ad654466d`; each is in the table above. **OPT-0.12 is NOT started:** it waits for the two public repositories that the owner is to create. Six adversarial reviews (`opt-wave-c-review-1.md` to `-6.md` in the notes folder; the sixth, of the integration diff, read CLEAN), two fix rounds and a close round came before the commits; their reports are `opt-wave-c-fix1.md`, `-fix2.md` and `opt-wave-c-close1.md`. **The joint verification** (macOS, on a copy byte-equal to the reviewed tree; report `opt-wave-c-verify.md`): the hydrangea package builds in 180 s and all 30 test targets pass (Protocol 270, Mesh 160 and Core 286 with `--no-parallel`, Trace 86, Node 309, Workspaces 75, the plugin, vault and convergence targets with their earlier counts); the golden capture of round U1 is identical (438 Darwin rows); the app builds in 452 s and the filtered app suites pass (17, 27, 2, 22, 11, 2, 25 and 38 tests); the iOS compile passes (94 s, BUILD SUCCEEDED). **One failure that did not reproduce:** in the first `HydrangeaNodeTests` run the drill scenario `battery-drain` of `HydrangeaDrillScenarioLibraryTests` took 13.9 s against its 10 s bound at a load average of 20 to 216; it passed 3 of 3 alone and in a second run of the whole target (309 tests), so it is recorded as a load-sensitive timing failure and joins the known failures. Light checks after the commits: `check.py --surface` PASS, `test_check.py` 48 tests, the purity scan 162 permanent, 2 dual-emit, 84 to migrate and 8 unclassified, convergence 582 PASS. **Landing point L3 asks for the portability check green; what ran where:** the four light steps (purity, surface, convergence, parity) passed in a scratch Linux container, before and after the commits; `ios` passed on the Mac with the final script (94 s); the `musl` step was **not run with the final script** (the last green static build is OPT-0.10's, made before the later packages were written); a separate static musl build of the final head was in progress when this section was written, and its result is not recorded here. **Not run for the wave:** whole Linux suites at the head (each package ran its own), Windows builds (the Windows branch of round U1 has not been compiled by anyone), the app's whole suite. Where a report and the supervisor's log disagree on a number, this section follows the log (the later entry): the golden capture is 410 and 438 rows (the round's report says 412 and 440 before two device rows were removed), the new brand-gate rows split 32 permanent and 38 to migrate (the package's first report says 42 and 28), and the final script's iOS step did run (the second fix round's report says it did not).

**Rulings of the orchestrator during wave A** (rulings of the supervisor, not decisions of the owner).
1. OPT-0.9, the prefix rule: a saved session file at least as long as the stated length passes, and only the first `byteLength` bytes are hashed (transcripts grow after a checkpoint; the brief's "a different size is a mismatch" was wrong).
2. OPT-0.9, no new public case: an invalid or altered Claude transcript reuses `StepResumeError.rolloutMismatch(path:)` with a neutral text; a properly named case is a follow-up that needs the owner.
3. OPT-0.1c: the sync client keeps ending at its first authentication failure (review 1 found a wrong comment in `SyncClient`; only the comment was corrected).
4. OPT-0.9, the strict link rule: a session home whose first folder (`projects`, `sessions`) is a link to a place outside the home is refused. Allowing the first component to be a link would let a writer of the home defeat the check. Nucleic's own homes never have that shape (the seeding code in `SessionController` builds them from `claudeHomeSeedEntries` and `codexSeedExclusions`). A user's own host-run `~/.claude` or `~/.codex` could, so this is also on the owner's list below.
5. Which review findings were fixed in the two fix rounds and which became follow-ups (list below) was the orchestrator's choice.

**Rulings of the orchestrator during wave B** (rulings of the supervisor, not decisions of the owner, except where marked).
1. OPT-0.1b: the heads receiver (item 2) was left undone, because the wire size is not the re-encoded size and using it changes the bound's measure; the connect cap stays charged at the old size, so a byte-string client's push is encoded twice. Both are questions for the owner (below). `SecureChannel.swift` got one package `seal(plaintext:kind:maxFrameSize:)` method.
2. OPT-0.5: HTTP/1.0 is not handled by the SSE keep-alive (the servers do not see the request's version; exposing it needs a public change); the unknown-token 401 now carries the server's own refusal body and `Connection: close` (accepted on condition that it is reported as client-visible); review findings A1 (false loss), A2 (unauthenticated clients holding handler slots), A3 (the keep-alive crash), A5 (thread floor) and the missing app test were fixed, A4 and A6 were not.
3. OPT-0.2: the target must reach rule (ii) (the owner's answer of 2026-12-10); an unresolved target always adds an environment that is never covered; the backends' built-in tools are an allow-list and everything else is unresolved; app tools with outside effects and host-run built-ins count as the host; the agent-marker rule was implemented although no declaration carries the marker in production (every "own" step of a new trace then reads unknown, which is the safe direction); the third wire value `untied` (the owner was told, and the review's finding R3-2 needed it).
4. OPT-0.4: no retry of a POST on a pooled connection that the server drops as the request arrives (re-sending a POST that may have reached the server could duplicate a billable request): a known limit that **the owner may overrule**; client-certificate challenges keep the system's default handling (a never-a-certificate policy is a question for the owner).
5. OPT-0.7: the stdin loss rule was replaced twice after review (a frozen-cursor rule killed healthy transfers on slow links; then a probe and go-back rule on the live channel, which holds because delivery is in order across the multipath and relay paths: one Noise session, frames decrypted in seal order, the grantor applies inputs in arrival order). The regression that this rule states (below) was accepted as a known limit, because the cure is back-pressure and that changes a public contract.
6. Host-git round U0: no golden capture, because the two copies were identical line by line (golden captures start at round U1); the package's own files need the SPI import too; see decisions H3-D285 to H3-D292.
7. Commit order and what was held: OPT-0.1b, OPT-0.5 and U0 were committed after the joint verification; OPT-0.4, OPT-0.2 and OPT-0.7 were held for fix rounds 5 to 7 and reviews 6 to 8 and committed after a clean review. The branch merged `dev` once (`1e0d84f47`); `dev` had changed `MCPApprovalServer.swift`, and the merged state was compiled by the landing check.

**Rulings of the orchestrator during wave C** (rulings of the supervisor, not decisions of the owner, except where marked).
1. OPT-0.1d: `WireCapabilities` lives in `WireMessages.swift` (the brief named `PeerTypes.swift`); the flag is stamped on the welcome copy in `ConnectionHandler.helloWelcome()`; the public initializer parameter that the first version added was dropped (review 1, F2), so the surface grows by one key, not two.
2. OPT-0.1d: an integer-array message above the frame cap is refused before sealing (review 1's finding on existing code), because the new flag does not help clients that are not told, and no caller retries a refusal.
3. OPT-0.3.3: the gate labels by the socket's protocol (UDP and UDP-Lite), not its type, so a ping socket keeps the TCP label (review 1, P2-1); a short address writes the fixed text `af=?`; one line of the app (`connectTarget`) was granted; `WorkspaceObservedConnect.Family` gets no UDP cases, because that would be a second public addition.
4. OPT-0.3.3: unconnected `sendto` and `sendmsg` are not observed (the gate hooks `connect` only); this is left for the owner with the trace identity package (known limits).
5. OPT-0.10 was reviewed and committed alone and early, so that round U1 could add its five manifest lines to a clean manifest.
6. The capacity package: "commit as is". The first reading of its review ("a Mac full of reclaimable chats now refuses a lease it used to grant and evict for") was **overstated by the supervisor and is LOW**: the borrower's placement already drops any grantor that publishes no free slot, and the grantor publishes the same eviction-blind count, so such a Mac was never offered these leases before either. Eviction-aware leasing is an optional feature (follow-ups).
7. OPT-0.11: the first-time install of the Static Linux SDK (about 300 MB) is behind an explicit opt-in; without it the step is skipped. All ten findings of review 4 were fixed in a second round.
8. Round U1: no default arguments; the union does not trap on `Int.max`; the package's API is a `package` extension in the module; the Windows branch keeps `mode: Int` (row B14w); the default error text is the owner's decision (H3-D295 to H3-D297 of the host git plan).
9. Two packages (OPT-0.1d and OPT-0.3.3) were finished without a macOS run, by the supervisor's ruling, and ran on macOS at the joint verification.
10. Commit order: nothing was committed until the sixth review read CLEAN and the joint run was green; the commits were made one package at a time, each checked byte for byte against the reviewed ref, with its own paths only.

**Working rules that changed** (the earlier VM rule is H3-D277 in the host git plan; the amendment is H3-D284 there).
- 2026-12-08, the owner: "macOS VMs are now acceptable, update rules."
- The same day the VM clones (about 50 GiB each, growing) took the data volume from 140 GiB free to about 15 GiB. The orchestrator's rule for every later brief: no macOS VM unless the brief names a specific need; Darwin builds and tests run through the host shell on a temporary copy, Linux builds in a scratch container; a worker that starts a VM kills it (not suspends it) the moment it is done. The handoff's "Darwin in a macOS VM" rule therefore does not hold on this Mac's disk.
- The owner approved thinning Time Machine's local snapshots at wave boundaries (`tmutil thinlocalsnapshots`): space freed by deleting clones or build copies returns only when the hourly local snapshots are thinned (41 GiB became 117 GiB on 2026-12-09).
- Heavy-slot protocol: two slots (folders under the scratch area, created with `mkdir`, an owner file touched every 10 minutes, removed when the job ends; a slot untouched for 45 minutes is reported); one heavy job per slot; take both slots or neither; release between jobs. A third slot was allowed for a time by the orchestrator and retired.
- Writers build from `git archive HEAD` plus their own files in their own staging copy, never in the live worktree, and snapshot through a private index with only their own files.
- One breach, recorded honestly: during fix round 2 one Linux build of about six minutes ran without holding a slot (the slot command was refused by the tool and the build ran anyway).
- Rules for verification runs (from the diagnosis of the failures that were there before wave A, 2026-12-10): on Linux the tests' temporary directory (`TMPDIR`) is on the container's own disk with no git repository above it (for example `/tmp/<name>`), never inside the repository, its `.git`, a worktree or the scratch area, and never on the container's shared volume; the build output may stay on the shared volume. There is no CI job that runs the `hydrangea` package's tests (the Gitea and GitHub workflows build images, hydrashell, agents and the site); they are run by hand, so a run's setup is part of its result.
- 2026-12-10, during wave B (the owner's answers are in the decisions table): **one heavy job at a time** on the Mac while the disk is short (the heavy-slot protocol above, with a single slot), with a floor of 40 GiB free, checked on the host (`df` through the host shell, not in the container); a worker that finds less stops. Before the owner lifted the pause (about 03:00 to 07:55 UTC) no macOS or app build ran; workers finished writing and Linux tests and reported what they had not run.
- The shortage came from other sessions' macOS VM clones (three clones of 49 to 69 GiB each, 184 GiB, under the VM instances folder; none belonged to this job), not from this job's builds. Time Machine local snapshots hold deleted clones and build copies until they are thinned (`tmutil thinlocalsnapshots`; 27 GiB became 80 GiB and 33 GiB became 56 GiB by thinning four and one snapshot). A Linux container build also writes about 20 GiB of output, so it counts against the floor too.
- The lesson of the lease package, as a rule for later briefs: **protocol code is tested against a transport model with an in-order queue per channel, a rate on a test clock and controllable loss, never against instant delivery.** Three fix rounds of OPT-0.7 passed their tests and were wrong, because the tests' link delivered re-sends instantly; the model (`StdinFIFOLink`, with a property table over rates, writers, sizes and faults and an independent true-loss witness) is what found the remaining defects.
- Every snapshot a reviewer reads is a ref of a commit, never the working tree, and a package's commit is verified byte for byte against the ref that was reviewed (an integrity re-hash before each commit).
- 2026-12-11, the owner: "Two, with a 60 GiB floor (Recommended)": two heavy jobs at once, the first slot at 40 GiB free or more, the second at 60 GiB or more, checked on the host (this replaces the one-job rule of 2026-12-10; H3-D301 in the host git plan).
- 2026-12-11: the workers' sessions lost their API authentication for about half an hour (about 11:05 to 11:40 UTC). Three workers were bound again with their scopes. The reports that were on disk made the work recoverable, and one of them had not been written for 40 minutes: **a worker writes its report file after every step.**
- The scope ledger refuses overlapping file claims, and a grant on a reply that names a file another worker holds is not applied at all while the reply still says ok and lists no scope: the supervisor checks the returned scope; the update call names the conflict.
- In a scratch Linux container the image's `bash` is `hydrashell`; scripts that need `wait` run with the real bash (`/usr/bin/bash.real`).

**Follow-ups of wave A** (each with its finding id; none blocks L1; the sources are the package, review and fix reports in the notes folder).
- A properly named public `StepResumeError` case for a checkpoint that does not match (owner-gated; the existing `rolloutMismatch` case's doc comment still says Codex).
- 9-3: the integrity check is skipped silently when a checkpoint has no length, a digest has no length, or the path is refused or absent; for a hostile peer it catches only accidental truncation. The orchestrator decides whether a digest without a length should be refused.
- P2-5: a hard link inside the home to a file outside it, and an intermediate folder swapped between the check and the open, are not closed (the residual of the checkpoint reader).
- The lane code that also reads checkpoint paths (`LaneReplica`, `HydrangeaNodeLanes`) was not reviewed.
- `CodexStepBoundary.prefixSHA256` and `ClaudeStepBoundary.filePosition` read the host's own session file without a bound.
- `CodexStepBoundaryTests.shippedRollout` leaves `codex-home-*` folders behind.
- 1c-4: the inbound relay stream is unbounded (`bufferingPolicy: .unbounded`): the new cap bounds one message, not the number of queued messages (existed before).
- 1c-5: a concurrent `lastSeen` bump of the same pinned device during a push drops the held roster refresh (a label, capability or kind change), while `apply` still reports a change.
- `InMemoryPairedDeviceStore.upsert` still has the revoked-device hole that the file store no longer has.
- P2-8: a re-pairing on a host whose clock is behind a gossiped revocation is a silent no-op while the joiner is still welcomed.
- P2-9: the roster batching test's bound is loose.
- 1a-2: between the closed check and the read in `UDPSocket.receive` the descriptor number can be reused (existed before).
- 1a-3: the timing of `UDPSocketReadinessTests` is tight under load.
- `UDPSocket` on Windows still polls in 50 ms slices (the OPT-0.1a report states it; no taker). The review's other `UDPSocket` item, 1a-1 (the read source stayed armed after it fired), was fixed in the first fix round, and 1a-2 above is the remaining one.
- P1-9, second part: relative `PATH` entries are resolved against the daemon's directory by the launcher.
- P1-7 and P1-10: two OPT-0.8 tests pass before the change as well (`terminateReturnsAtTheExit`, `sendAfterCloseFails`; rename them as guards) and one test socket lives in `/tmp` outside the test's folder.
- OPT-0.8 left stale comments in `receive`, `connectionClosed` and the `HydrangeadConnectionRequests` doc (outside its scope).
- 3-1, 3-2: kernel test robustness (`readers_nesting_excess` counts stack lines of two compiler-split symbols and can pass vacuously or fail falsely; `events-stolen-wakeups-no-record-lost` compares a boot-wide drop counter that is trivially zero when the readers took every record). The tests' fixed paths (`/creds/token`, `SHARE`, `/cg/s1`) exist in the guest only.
- 3-3: `hydrangea/os/kernel/test/run-qemu.sh` counts a boot that panics midway as passed (any PASS and no FAIL) and is not executable.
- Review 3 of the last diff (all LOW): L1 the reaper gap in `HostChildProcess.sendSignal` (it checks the exit status under the lock but calls `kill` and `waitpid` outside it, so for microseconds a reaped pid still counts as live; the doc comment claims more; a fix is `waitid` with no-wait plus one lock, or `pidfd_send_signal`); L2 a `/proc/<pid>/stat` whose command name is not valid UTF-8 is skipped, so that descendant survives tree termination; L3 the tree path applies only to a bare `HostChildProcess`, wrappers get the root only (nothing calls `terminate(tree:)` yet); L4 the `/proc` table is read on the actor; L5 on macOS a process table that grows by more than 32 entries between sizing and reading makes `sysctl` fail and only the root is signalled, without a log line; L6 test looseness (`treeTerminationOfAnExitedChildSignalsNothing` passes with or without the tree path, the `100 + ambient` thread bound loosens when other suites add threads, restoring `RLIMIT_NOFILE` could push a parallel suite over its limit); L7 the new code spells the start-time field `kp_proc.p_starttime` where the repo's other uses spell it `p_un.__p_starttime` (both typecheck with Apple Swift 6.4.2). Requiring a child's start time to be no earlier than its parent's would also close the pid reuse during the table read.
- The handoff's wrong test path for the kernel gate (`hydrangea/os/tests/`; it is `hydrangea/os/kernel/test/`) is already in the handoff's intake list (correction 4).
- Stale elsewhere: `HYDRANGEA_TRACE_C3_PLAN.md` said the gate's ring holds 2048 records; it now says 16384 (this pass).
- Unexplained: `HostGitRunnerRoundEightTests.aReadWithoutTheProfileThatPrintsTooMuchIsRefused` times out in the Linux container (the 60-second bound is reached instead of `readOutputTooLarge`), on every temporary directory tried; a suspect, not verified, is process reaping in the container.
- The same test hazard as the transcript helper (a blocking wait in an async test, next to work queued on the global dispatch queue), found 2026-12-10 and not fixed. Same shape: `hydrangea/Tests/HydrangeaConvergenceTests/LaneNativeTailNoFollowTests.swift` (lines 90 to 95; the open runs on `DispatchQueue.global().async`, the test waits on a semaphore for 10 s) and `Tests/NucleicCoreTests/PartKRoundSixJTests.swift` (line 93; the init waits on a semaphore and sleeps 0.3 s). Dedicated thread but the wait still holds a cooperative-pool thread: `Tests/NucleicCoreTests/TranscriptSideFileNoFollowTests.swift` (line 189) and `Tests/NucleicCoreTests/AgentLoginFileLinkTests.swift` (line 212). Waits of up to 60 s for a child process to exit, holding a pool thread: in `hydrangea/Tests/HydrangeaCoreTests/` `SnapshotIndexRoundTests.swift` (lines 303 and 460) and `HostGitRunnerRoundTenTests.swift` (line 147); in `Tests/NucleicCoreTests/` `GitOperationRecoveryTests`, `HostGitCallSitesRoundSixHTests`, `HostGitCallSitesRoundSixITests`, `HostGitCallSitesRoundSixJTests`, `HostGitCallSitesRoundSixHWiringTests`, `GitRecoveryRoundSixHTests`, `HostGitPackageParityRoundTenTests`, `ShipLandingRuleTests` and `GitTestSupport`. Fifteen files in all. After the helper fix, two of three whole `HydrangeaCoreTests` runs on a Mac at load 27 to 38 still showed one or two issues (`hungCommandIsKilledAtTheDeadline` taking 15 to 20 s against a 10 s bound; `aWriteThatFloodsRunsToItsEndAndThrowsAfter`), probably the same pool pressure from the waits listed here; not diagnosed.

**Failures that were there before wave A** (found by the joint verification on the unmodified branch head `7ec76088eb`; names as measured; diagnosed 2026-12-10: none of them is a product defect).
- The diagnosis, in short. macOS `HydrangeaCoreTests` (the transcript no-follow suite and the GitRunner bounded-execution suite): a test helper starved the thread pool. `TranscriptOpenNoFollowTests.bounded` ran each open on the global dispatch queue and blocked a cooperative-pool thread on a semaphore; with about 40 such tests at once the pool filled with waiters, the queued opens started 5 to 30 s late, the helper reported `hung`, and the GitRunner suite's 0.3-second deadline (a `Task.sleep` in the same pool) fired late. The product refused every hostile entry when it ran. Fixed in the change that carries this note: the open now runs on its own thread. Measured on a Mac at load 27 to 38: the whole target had 46 issues with the helper reverted (42 in the transcript suite, 4 in the GitRunner suite) and 0 issues in the transcript suite in all three runs with the fix (the target was fully clean in one of the three; the other two showed one or two issues elsewhere, see the follow-ups). Linux lane tests: the verification run's temporary directory sat inside a git repository, which the lane code refuses to list by design. The directory-identity cluster: on the container's shared volume `chmod` on a directory changes its inode number, and the key custody code, which tracks the directory by inode, fails closed, correctly. One test is still unexplained: `HostGitRunnerRoundEightTests.aReadWithoutTheProfileThatPrintsTooMuchIsRefused` times out in the Linux container (follow-ups). The two items that follow are the findings as first written.
- macOS, `HydrangeaCoreTests`: six tests in two suites no wave A package touches. The suite "Transcript opens — no symbolic link, no blocking" (`TranscriptOpenNoFollowTests`): `everyOpenRefusesAHostileEntryAndLeavesItAlone` (24 of 32 cases), `readContentsRefusesALinkADanglingLinkAFifoAndADirectory` (3 of 4), `aLinkSwappedInAtTheStageNameIsNeitherReadNorWrittenThrough`, `aDestinationSwappedForALinkBeforeTheBackupYieldsNoHardLinkToItsTarget`. The suite "GitRunner — bounded execution": `hungCommandIsKilledAtTheDeadline`, `timedOutGroupKillsReparentedDescendantsWithoutTouchingUnrelatedProcess`. They fail the same way on the unmodified tree, stable over three runs; the cause is not known (a macOS difference, or the run environment: `env -i`, a temporary folder under `/private/tmp`, load).
- Linux container whole-suite run in one `swift test` process: 177 issues on the unmodified head (1477 tests, 123 failing tests or suites), 175 on the modified tree. Two lane tests fail every time, also alone, on both trees: `aListingOnlyResetMisdirectedToAnOlderFollowerIsRefusedAndDeletesNothing` and `aResetOmissionIsParkedAndTheLocalFileSurvives`. The clusters named in the verification report: `.initTargetReplaced` and `.directoryIdentityChanged` in the lane, replica and accounting tests (directory identity checks that probably fail on the virtiofs volume), `PeerClient` tests where `connected` stays empty, the MicroVM `serverIsStopped` tests, `ControlSocketServerTests` (empty HTTP replies), 19 drill scenarios, `HostGitHardeningTests.bundleFetchAllowedOtherTransportsBlocked`, `SyncHostLivenessTests`, and the known `HydrangeadDaemonTests` SIGKILL test. Per-target runs are clean apart from the known ones.

**Defects in existing code that wave B found and fixed** (they matter beyond the packages; each is in the commit message of the package that fixed it).
- A keep-alive chunk written after a streamed response's end crashes the whole process: NIO treats a body part after the end as a fatal error (`HTTPServerProtocolErrorHandler.write`; it traps in a release build). It is reachable on `dev` before this wave through a rare race, in both SSE servers (the daemon's tool server and the app's approval server); it was never observed and its frequency is not known. Fixed in `ControlSocketServer` by OPT-0.5 (the check and the write are one step on the event loop, and the response is marked finished before the end is queued). The owner was told.
- An end-of-input marker that arrived across a gap closed a leased command's stdin early (the grantor's end-of-input check in `deliverToProcess` was always true), so the bytes before it were lost and the command saw truncated input and could exit successfully, for example after a dropped connection or a `busy` refusal. Fixed by OPT-0.7: stdin closes only when every byte before the marker is in, and a duplicate marker after the close is ignored.
- An offset chosen by the peer could overflow the grantor's end computation and trap: a borrower with control scope could crash the grantor's node. Fixed by OPT-0.7: such an input is dropped like a gap.
- On macOS an upstream authentication challenge (a 401 with Basic, Digest, NTLM or Negotiate) made the system re-send a proxied request, and a streamed POST waited for a new body stream until its 330-second timeout. Fixed by OPT-0.4: the challenge is cancelled and relayed once (with an empty body; see the limits).
- On Linux the container-loss poll, which could not run there before the attachment code was compiled for Linux, treated one failed `crun state` as a lost container and would have killed every running turn of the session; it also spawned `crun` every second per turn on a pool thread. Fixed by OPT-0.5: three consecutive not-running reads, or a replaced container at once.
- The lease output pump copied its whole buffer on every append and every acknowledgement (copy out, then mutate, so the storage was shared): 0.10 s against 0.0007 s with 8 MiB buffered. Fixed by OPT-0.7. The handoff's claim that `Data.removeFirst` is a full copy on Linux is wrong for a uniquely held buffer (1.8 to 4 ms for 8 MiB either way); Darwin's Foundation was not measured.

**Defects in existing code that wave C found and fixed** (each is in the commit message of the package that fixed it).
- A message whose integer-array encoding was larger than the frame cap was sealed anyway, and the receiver dropped the connection. It was reachable: the app's attachment budget is 12 MiB and the old form passes the 16 MiB frame at about 8.4 MiB. It is now refused before sealing, with the nonce untouched and the connection kept; the sender sees the peer-send failure message. Fixed by OPT-0.1d (`7287dab9c`).
- The kernel gate's connect hook read the address family without checking the address length, so a connect with a too-short address reported two bytes of uninitialised kernel stack in the record. It now writes the fixed text `af=?`. Fixed by OPT-0.3.3 (`064fd0eee`); it reaches users with the next kernel image.
- A read in the app's file-open code with a limit of `Int.max` crashed the app (the package's copy handled it). The one implementation does not trap. Fixed by round U1 (`cefcb26f7`); no caller passed `Int.max`.

**Public and wire changes of wave B** (all of them; each is also in its commit).
- `HydrangeaTraceObservation.agent` gained a trailing defaulted value `environment: HydrangeaTraceEnvironmentRef? = nil`. Constructions compile unchanged; omitted means "not said" and is treated as unresolved. A module outside the repository that pattern-matches the case with three bindings would stop compiling (none in the repository).
- Three new values in the existing environment field of trace events: the open kinds `unresolved`, `own` and `untied` (the same text as the id). Old readers keep them byte for byte and read them as unknown; a round-trip test pins that. No wire field, capability name, protocol version or ABI fixture changed.
- The existing wire field `agentPid` of an environment declaration now has a safety meaning for the summary: "this container runs the session's agent" (the marker; see the limits).
- A new library product `HydrangeaHostSafety` in the package manifest, with three SPI declarations (group A, `SpawnSignalMask` and its two functions) behind `@_spi(HostSafety)`; `package enum SpawnSignalMask` is removed from `HydrangeaProtocol`. It is not SDK surface (see the SDK design).
- Client-visible HTTP changes on the tool server: the 401 for an unknown or finished token now has the server's `permission_error` body ("no valid proxy lease key for this container on tool-server") and `Connection: close`, where it was `{"error":"invalid bearer token"}` with keep-alive (status codes unchanged: 401 for POST, 405 otherwise); SSE responses keep the connection alive unless the client asks to close. On the app's `MCPApprovalServer` the SSE head is byte-identical and the keep-alive follows the same rule.
- Lease append frames are larger: 104,857 bytes on the LAN (was 26,214) and 26,214 relayed (was 6,553). The caps are checked on the sending side only, so an older peer accepts them. Other live views keep their caps and the window stays 8.

**Public, SPI and wire changes of wave C** (all of them; each is also in its commit).
- `public package(set) var canReceiveByteStrings: Bool` on `WireCapabilities` (OPT-0.1d): one new optional key in the host's welcome, omitted when false. One new surface key, `var WireCapabilities.canReceiveByteStrings`.
- `case udp4, udp6` on `HydrangeaTraceNetworkConnect.Family` (OPT-0.3.3): new label spellings from the kernel gate in the existing family field. An old reader keeps them as unknown values, byte for byte (a test pins it).
- `WorkspaceCapacityReserving` is `@_spi(HostSafety) public` in `HydrangeaWorkspaceRuntime` (the owner's "VM provider only, via SPI"): the protocol and its three requirements, four approved rows (Group F). Nothing else of that module is SPI.
- In `HydrangeaHostSafety`: `DescriptorFileOpen` with group B's seventeen declarations and the members the owner approved on 2026-12-11 (rows B3a and B6a to B6e), plus the Windows twin row B14w that the supervisor added; the app's `SessionFileOpen` and the package's `TranscriptFileOpen` became typealiases of it.
- The root package's target `NucleicRemoteProjection` and its three duplicate test files are removed (OPT-0.10); the package's `HydrangeaRemoteProjection` is the one projection target.
- No capability name, protocol version or ABI fixture changed. One visible text change: the default error text and `NSError` domain of the app's file-open failure (known limits).

**Known limits after wave B** (one list; sources: the commit messages and the reviews' follow-up lines).
- *The tracer.* No production declaration carries the agent marker (the feed `feedHydrangeaTrace(agentExec:container:pid:)` has no caller), so every "own" step of a new trace reads unknown. That marker never expires within a trace; it must be made to expire per turn before the feed is wired (R3-3). Agent shell events are filed under (container, "agent") while the container declares itself under its logical name, so any step with a captured shell command reads unknown. A Linux VM declares its coverage under a macOS-VM identity, so a Linux VM step reads unknown. A VM used only through computer-use never declares an environment. Step boundaries are off by default, so none of this is visible yet. A host-run session that also uses a `linux_container` scratch box looks containerized. ACP's `execute` kind maps to `Bash`, which is on the "own" list (P2-D, R3-9).
- *Container lifetime.* A background process started in one turn lives into the next turn of the same session (the container is no longer stopped between turns; it can read the next turn's token from the agent's process environment; same session). A container without an idle timeout that is stopped directly through the engine keeps its listener until the session ends or the daemon stops. A socket file deleted and recreated within one filesystem timestamp tick can come back with the same inode and ctime (Linux). HTTP/1.0 clients that send no `Connection` header are treated as 1.1. Connections that never send a request still count against the 128 service connections of a kept listener until the 15-second header-idle reap (F1-3). The release debounce can give up the next turn's kept listener, which costs one container recreation (R3-4).
- *Leases.* There is no back-pressure on stdin: writes only queue. A writer that gets 16 MiB ahead of a refused or lost chunk before the repair lands is failed with a visible error (`stdinLost`), where the old timed re-send sometimes repaired it: on a fast link a writer above about 1.1 to 1.4 MiB/s sustained after a `busy` refusal; on a slow link the repair also waits behind everything queued before it (R8-1). A link slower than about 9 KiB/s (the commit says 8.5, the last review corrected it to 8.8 to 9) with the writer more than 16 MiB ahead is failed. A lost chunk is not detected on the live channel while heartbeats arrive more than 15 s apart. The grantor applies one borrower's inputs one at a time, and a lease offer waiting for `serving.acquire` stalls every command on that channel (R8-6); on one engine (HostKernel) it writes to a command's stdin with a blocking call inside its actor. After a lost stream SIGTERM is sent once, with no escalation, and what the command already did stays (P4-3). The borrower ignores the grantor's `inputRejected` frame. The capacity reservation has no adopter.
- *The token proxy.* On macOS a challenged 401 reaches the client without its body. A 407 from a system-configured forward proxy is still handled by the system (the proxy saw the request twice in a probe; unchanged from before). A request on a pooled connection that the server drops as the request arrives fails with a 502 and is not retried; this is new with pooling and was decided by the orchestrator (the owner may overrule). One probe row showed a Digest challenge on a streamed POST reaching the upstream twice despite the cancel (inside the system's URL loading; cause not found). Client-certificate challenges get the system's default handling (it may present a keychain identity). A slow client on HTTP/2 may stall other streams on the shared connection (not measured).
- *Encoding.* The worst-case memory of the frame accumulator is about twice the unconsumed bytes (B1). A byte-string client's connect push is still encoded twice.
- *The surface check.* It freezes names and labels, not signatures. `hydrangea/Plugins` is outside `--surface`. Enum cases and protocol requirements of SPI types are not checked. An extension in another target can add a public member to an SPI type and only the baseline notices it (and regenerating the baseline hides it). Two lexer gaps: a regular-expression literal with an odd number of quotes on one line hides a declaration on that line (R3-5), and a legal string interpolation that holds an escaped quote is refused as a false positive (R3-8). The approval key's target prefix is not validated (R3-7).

**Known limits after wave C** (one list; sources: the commit messages, the reviews' follow-up lines and the joint verification).
- *Network observation.* The gate observes `connect` only: an unconnected `sendto` or `sendmsg` is not observed at all, while a container with the gate active declares network coverage, so a step whose only network effect is such a send reads as "no network reach observed" and a redo could rerun it. A kernel or OS image built from the UDP change must be published only after the readers are updated: an older reader loses the scope and the name of UDP connects. Raw and sequenced-packet sockets keep the TCP label. The fixed kernel reaches users only with the next kernel image the owner publishes.
- *Capacity.* Eviction and queueing are not counted as room (which matches what borrowers already filter on); a booting guest is counted twice for a moment (an over-count that errs toward refusing); reservations are not seen by the app's own VM tools, which call the manager directly; the free-slot count that a grantor advertises ignores reservations, so a borrower can make a request that is then refused.
- *Round U1.* The default error text and `NSError` domain of the app's file-open failure changed with its module (difference U1-D10, accepted by the owner), and the rule for later rounds is that a moved Swift error type changes its domain and default text, so a user-visible error type gets a real message in its own module. Members of an extension of an SPI type declared in another module are themselves SPI of the extending module: package extensions live in the type's own module, and a test that uses such a member needs the SPI import of the app module.
- *Windows.* Two builds that no CI runs (`windows/build.ps1` and the parked workflow) compile the shared module's file-open code. Its Windows branch was carried over from the old files and has not been compiled by anyone in this work.
- *The portability check.* The `musl` step downloads nothing without the opt-in; its purity step allows eight known unclassified hits by name (seven `autoshipShipped` in `HydrangeaProtocol/AgentEvent.swift` and one `autoship` in `HydrangeaDrillScenario.swift`); `--mode fail` of the purity scan stays red on 84 rows to migrate and those eight.
- *The brand gate and the licence break-out (OPT-0.12, decision OD-1).* The gate now covers the mesh and vault targets: 84 rows are marked to migrate in all, and 32 of the 70 new rows stay permanent because the product's name is part of something that a peer, the operating system or stored data depends on. Four kinds, with file and line, are a note for the break-out: the Bonjour service type `_nucleic._tcp` (`LANTransport.swift:12`); the two vault executor class identifiers `nucleic.macos-guest-ax` and `nucleic.linux-guest-atspi` (`VaultExecutorRegistry.swift:48` and `:49`); the ActivityKit attributes type `NucleicSessionAttributes` (`PushRelayClient.swift:304`); the keychain access group, which holds the team and the bundle identifier (`KeychainOwnedAccess.swift:38`, hardcoded in `HydrangeaMesh`). The other 28 permanent rows are stored or documented names (keychain accounts, defaults keys, environment variables, on-disk folders) in the baseline.
- *The surface check.* Several approved rows may hold one key (B14 and B14w do); the symbol-graph path's member test was only unit-tested on a hand-built graph; the check still freezes names and labels, not signatures, and `hydrangea/Plugins` is outside `--surface`.
- *Test failures that are not from the wave.* The drill scenario `battery-drain` exceeded its 10 s bound once under load (3 of 3 alone); the `HydrangeaLaneMirror*` tests fail on Linux in the container on unmodified code (undiagnosed); one host-git test times out in the container; `lockAcquireQueueGrantReleaseRoundTrip` failed once in wave B and did not fail at the joint run.

**Follow-up packages after wave B** (to be scheduled; none is started).
- *Trace identity of the session container:* wire the agent-marker feed for every containerized backend (Claude, Codex twice, Grok, ACP), make the marker expire per turn, file agent shell events under the container's declared identity, fix the Linux VM's identity and the declaration of a VM used only through computer-use. A prerequisite for the tracer change to have any visible effect and for turning step boundaries on.
- *Lease stdin flow control:* back-pressure in the writer, the grantor acknowledging by bytes, handling the grantor's `inputRejected` frame, and taking the pipe write off the grantor's actor (F5, R8-6). **Needs the owner's decision**, because the writer's contract changes (`writeBytes` on the public process handle).
- *The capacity reservation's adoption by the app's providers:* it needs a public or SPI declaration of the protocol (the exact text, three requirements, is in `opt-wave-b-fix4.md` under "Declaration for the owner"; the later fix rounds did not change it); the container provider has no admission limit today, so adopting it there is a policy question, and the Mac VM provider needs a guest-count query on its manager.
- *The surface-check gaps* (P3-A to P3-E, R3-5 to R3-8 above), before host-git round U1 adds declarations.
- *Test hygiene:* 15 test files block a Swift concurrency thread with a semaphore or a wait (list in 'Follow-ups of wave A'); two GitRunner timing tests still miss deadlines under load. Six `HydrangeaLaneMirror*` tests fail on Linux in the container on the unmodified code (undiagnosed; not on the known list). The one host-git test that times out in the Linux container (listed under wave A) is still undiagnosed.
- *OPT-0.3.3* (UDP labels), next wave.
- *Small review items left open* (finding ids from the review reports): F1-2 (the refusal text names the proxy's lease key), F1-3, F1-5 (an app test's server stop is fire-and-forget), R3-4, R3-9 and P2-D, P3-B, P3-E, P3-F (plan text: D4 against D3, and 35 against 36), P4-3, P4-5 (`release` waits on an in-flight deferred acquire with no bound), P1-1's probe loop (50 to 100 runs of the Digest streamed-POST case), P1-2, R8-2 (a proof and a stale chunk at one heartbeat skip the go-back; practically unreachable), R8-3 (consecutive 1-byte chunks are repaired about 10 s per byte), R8-4 (a go-back of many small lines can overflow the 64-input queue; coalesce into 256 KiB inputs), R8-5 (the first input after an implicit reopen is recorded on the old channel), R8-6, R8-7, B1, B5 (internal helpers), the `ToolEndpointServer.lease` insert after a concurrent `stop()` (pre-existing), and P2-7 to P2-10 (the tracer's none-means-stopped-and-observes-nothing reading, leased-VM calls attributed to the local VM, comments, the lease grantor's agent events).
- *Two questions for the owner from OPT-0.1b:* may the heads receiver measure wire bytes instead of re-encoding (item 2); may the connect cap be charged at the sealed size (one encode for byte-string clients).

**Follow-up packages after wave C** (to be scheduled; none is started; the first two are the owner's decisions of 2026-12-11 and are dispatched when wave C lands).
- *Trace identity of the session container:* as under 'Follow-up packages after wave B' (decided: "Schedule it after wave C (Recommended)").
- *Lease stdin flow control, stage 1* (decided: "Stage 1 now; ask again for 2 (Recommended)", "After wave C lands (Recommended)"; the design is `lease-stdin-flow-design.md` with its model `lease-stdin-flow-sim.py.txt` in the notes folder; about 5 to 7 days). Stages 2 to 4 need the owner after stage 1's measurements. Stage 2 (7 to 9 days) adds four wire names: `WorkspaceLeaseChannelParams.stdinCredit`, `LeaseHeartbeat.stdinWindow`, `LeaseStdinPosition.limit` and `WorkspaceLeaseEvent.stdinAck(LeaseStdinAck{positions})`. Stage 3 (3 to 5 days) adds one public requirement, `func writeStdin(_ data: Data) async throws` on `ProcessHandle`, with a default implementation. Stage 4 (2 days) removes the legacy rules once every peer is upgraded. The design's unsure points: consumption-based credit on the MicroVM and Containerized engines, whether a same-name async overload is a source break, and which app call sites receive a leased handle; side notes: the comment at `ConversationCompaction.swift:390` is wrong (the task is still detached on the pool) and a refused stdin signal is lost silently.
- *The gate's send hook, or dropping `.network` from the claimed coverage* (`HydrangeaTraceCoverage.swift:54-55`; a `sendto` with `MSG_FASTOPEN` probably bypasses the connect hook too): to be decided with the trace identity package.
- *Eviction-aware leasing* (optional feature): both the advertised free-slot count and the reservation check must change (`MacVMManager.delegate.rankEvictableVMs`; never evict at reserve time); no public addition is needed.
- *The capacity review's small items:* P2-C (`reserveCapacity` accepts a base-image variant that its acquire rejects; apply `guest(of:)`), P3-A (the advertised card ignores reservations), P6-A (a test pin is kept by shadowing `let manager = slots`).
- *The UDP review's items:* labels for raw and sequenced-packet sockets (they read TCP), and a connect to an IPv4-mapped address never joins the A answer.
- *Round U1's review items:* two comments in `Sources/NucleicCore/AppStore.swift` near lines 9743 and 9768 still quote the old error text; the review's test gaps (F6; the close round added three union tests).
- *OPT-0.10's stale mentions of the removed target* (the two code comments in `hydrangea/Package.swift` and `tools/hydrangea-convergence/check.py` are corrected in the documentation commit of wave C; the rest remain): the twinned source comments `ToolPresentation.swift:6`, `TranscriptDisplayRows.swift:19` and `TranscriptProjection.swift:765`, each in `hydrangea/Sources/HydrangeaRemoteProjection` and in `ios/NucleicRemote/NucleicRemote/Views/Transcript` (change both copies together so that convergence stays green); `ios/NucleicRemote/NucleicRemote/Views/TranscriptRow.swift:538`; `Tests/NucleicCoreTests/IncrementalTranscriptProjectionTests.swift:7`; `scripts/lib/run-tests.sh:39`; `hydrangea/README.md:32,164`; `tools/hydrangea-convergence/README.md:26-31`; `docs/TRANSCRIPT_INCREMENTAL_PROJECTION.md:7-9`; `docs/WINDOWS_PORT.md:555,1069,2530`; `docs/parity-audit/raw/06-wire-and-sdk-extension-points.md:276,284,360,384`; `hydrangea/docs/HYDRANGEA_CUTOVER_RUNBOOK.md:178,228-231,402,484,854,1150,1154,1356,1896`; `hydrangea/docs/HYDRANGEA_NODE_TENANCY_PLAN.md:1920`; `hydrangea/docs/HYDRANGEA_SDK_DESIGN.md:1360,1366,1369,1378,2391,2815,3845`; and an unused dependency of `NucleicProtocolCTests`. `hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md` still lists the connect families without `udp4` and `udp6`.
- *Test hygiene:* the 15 test files that block a Swift concurrency thread (list in 'Follow-ups of wave A') could not be started during wave C, because round U1 held the same test files; it can start now.
- *Undiagnosed test failures:* the `HydrangeaLaneMirror*` group on Linux, the one host-git test that times out in the Linux container, `lockAcquireQueueGrantReleaseRoundTrip` (failed once in wave B, passed at the joint run) and the drill scenario `battery-drain` (over its 10 s bound under load, 3 of 3 alone).
- *A Windows build of `NucleicCore` by hand* before the next Windows release (it now goes through the shared file-open module).
- *OPT-0.12*, when the owner has created the two public repositories (see the known limits for the names that must stay).
- *Host-git round SB1* (the confinement core) is next in the plan's order; what it takes from round U1 is H3-D300 of the host git plan.

**Notes for the host-git rounds U0 to U3** (notes, not decisions of the owner; the decisions are in the host git plan, H3-D273 to H3-D284).
- `HydrangeaPathBytes` (a 332-line `package enum` in `HydrangeaProtocol`, 66 references) will have to move into `HydrangeaHostSafety` at round U3, and `HydrangeaProtocol` will then import the module; this changes the dependency statement the owner approved ("`HydrangeaProtocol` does not depend on it"). To be told to the owner at U3.
- The owner approved "36 type names" but the plan's grouped list names 35: to be brought to the owner with round U2's member list; no name is invented.
- Round U0 is dispatched only after wave A is on `dev`, and its member list goes to the owner first. (Done: wave A landed on 2026-12-08; round U0 was committed on 2026-12-10, `ab768dcd2`, with the three group A declarations that the owner had approved; decisions H3-D285 to H3-D292.)

**Waiting for the owner** (Track O and its neighbours; items that the rows above already name are listed once here).
- A properly named public `StepResumeError` case (follow-up of wave A).
- The two-Mac drills B4, B6 and B9, which now also carry the LAN p99 measurement of OPT-0.1a between octopus and atlas (the owner's answer of 2026-12-10, "Measure on the real LAN"; nothing to decide).
- The decisions still to be asked before Phase 2 and 3: X-3, X-6, OD-5, OD-4, OD-6, OD-7, OD-8, OD-11, OD-12.
- Lease stdin flow control, stages 2 and 3: after stage 1's measurements, four wire names (`WorkspaceLeaseChannelParams.stdinCredit`, `LeaseHeartbeat.stdinWindow`, `LeaseStdinPosition.limit`, `WorkspaceLeaseEvent.stdinAck`) and one public requirement (`func writeStdin(_ data: Data) async throws` on `ProcessHandle`, with a default) need the owner's approval (the owner decided on 2026-12-11: "Stage 1 now; ask again for 2").
- The no-retry decision on the pooled token proxy connection (a POST on a reused connection that the server drops fails with a 502): keep it, or allow a retry knowing a request that reached the server could be billed twice. The orchestrator decided; the owner may overrule.
- The two questions from OPT-0.1b: may the heads receiver measure wire bytes (item 2), and may the connect cap be charged at the sealed size.
- Whether HTTP/1.0 clients matter for the SSE keep-alive of the two tool servers (they are treated as 1.1 today; handling them needs the request's version exposed, a public change).
- A never-a-certificate policy for the token proxy (client-certificate challenges get the system's default handling today; `.rejectProtectionSpace` would refuse them).
- When to schedule the other follow-ups of waves B and C (the trace identity package and stage 1 of lease stdin flow control are scheduled: after wave C lands).
- The two public repositories for OD-1 (OPT-0.12 waits for them).
- The next kernel image publish (the fixed gate reaches users only with it).
- The gate's send hook, or dropping the network coverage claim: unconnected UDP is invisible to the gate while a gate-active container declares network coverage (to be put to the owner with the trace identity package).
- A Windows build of `NucleicCore` by hand before the next Windows release (it now goes through the shared file-open module, whose Windows branch no one has compiled).
- For the licence break-out (OPT-0.12, decision OD-1): the product's name stays in the Bonjour service type, two vault executor class identifiers, the ActivityKit attributes type, the keychain access group and 28 stored or documented names (known limits of wave C).
- The release note for runner operators (the origin pin; limits 168 and 190 of the host git plan).
- The three dead chats still to archive (`sleek-slate-lemur-scgl`, `brisk-slate-viper-xkhp`, `zesty-opal-badger-hryj`).
- The hand checks of the pin's sheet and card and of the notices strip after the next build (the owner's eight steps, in the H3 rows above).
- Round U1's member list (descriptor-safe file opens), then each later round's, and the 36-versus-35 count with round U2's.

---

## Hardening and incidents (2026-10-21 to 2026-11-26)

Fixes that cut across the tracks, driven by canary soaks and two incident write-ups
([INCIDENT_2026-10-23_CANARY_JETSAM.md](../../docs/INCIDENT_2026-10-23_CANARY_JETSAM.md),
[INCIDENT_2026-10-25_CANARY_FILE_TABLE.md](../../docs/INCIDENT_2026-10-25_CANARY_FILE_TABLE.md)). No
item's track status changes here; the per-item notes above carry those. Commits are on `dev`
unless a paragraph says otherwise (`2f5f9f98d1` is the exception: see the jetsam incident waves).

**The 1019 CPU-runaway wave (2026-10-21, `cd3ff7f21` … `34ba68836`).** Canary 0.10.1 (1019) ran away
in the background with 53 fsevents threads. Seven commits: command-label redaction at the three public
CMDTRACE sites (`GITHUB_TOKEN` fragments had reached the unified log), transcript settled snapshots for
running chats and mid-turn checkpoints, the `CPURunawayReporter`, test repos under the system tmp dir,
`HydrangeaTreeWatchRegistry` (one FSEvents stream per distinct root), an app import fix and the VM lease
key including the guest OS. It proved the shared watcher: the Darwin burst cost 0.35 s over baseline
against 1.38 s and 0.84 s before.

**The 1021 hotfix wave (2026-10-23, `a403117eb` … `e2a11155b`).** Five commits against main-thread
saturation and mesh back-pressure: rail routing computed once per pass, the retention stream-ledger
manifest index, the archived-summaries cache with a main-thread saturation reporter, a listing that no
longer sheds its backlog early plus 8 MiB / 4 MiB back-pressure on lane frames and transcript fetches,
and a viewer that keeps a dropped host's rows through the 15 s reconnect grace. It proved out on Darwin:
the app builds, the new suites pass, and the full `make test` showed no new failure and no errno 24.

**The 2026-10-24 wave (`5e1912b94`, 15 commits after the 1021 hotfix wave).** File-descriptor follow-ups,
flake fixes (condition waits in place of sleeps, node-override isolation), the lanes L1 macOS fixes, the
`LaneCapturer` linear scope with its capture gate (the 1020 runaway on unnamed threads), the
projection fold memo (the 1021 main-saturation fold), and the C5, C4, D1, D2 and C3 slices recorded in
their rows: per-project borrow and `servedLeases()`, the C4 ES SDK slice, per-session Codex and Grok
homes, the credential delegate, and `hydrangead` opt-in lending. It proved that two consecutive full
Darwin `make test` runs pass with zero failures.

**The jetsam incident waves (2026-10-25 to 2026-10-28).** Wave 1 (`d060751ca`, with its four
neighbours) added lane op-log payload accounting, the session-storage inventory script, queue and
footprint diagnostics, the non-destructive lane follower policy, and the archive-mutations setting with
staged reads and a data-root format-version downgrade guard. Waves 2 and 3 (integrity, lanes, memory,
proxy, shard and git recovery slices) and the 2026-10-25 file-table crash fixes 1–3 landed together
while the commit gate was down: Nucleic's trunk flow committed the verified tree as one commit,
`2f5f9f98d1` (123 files; the trunk commit, not itself in dev's history), landed on `dev` on 2026-10-27
as `771cea555f`, whose tree is identical, so there are no per-concern commits for them; the incident docs hold the per-concern account. `0a952b2de2` is the file-table incident doc. It
proved out with the Linux whole-package build and 4,274 SDK tests serial, Darwin `make test` 4,240
(only load-sensitive suites fail under full load) and 21 file-table tests. The containment switches
(archive mutations, root-lane destructive apply) stay off for one more canary by owner decision
2026-10-28. Staged by owner decision 2026-11-10: archive mutations turn on after a clean 1040 soak, and
root-lane destructive apply turns on after the two-Mac drill passes.

**The UI main-thread waves (2026-10-28 and 2026-10-29).** Wave 1 (`3c3aae0e62`, `5fbfa22bc9`,
`b24281a13`): the projection fold actor with incremental ordering and a sidebar presentation snapshot,
a Control-path cache and `storeSnapshot` off main, and incremental transcript post-passes. The 1023
soak follow-ups (`360d313dd7`, `4d3a90c13f`) made post-passes proportional to the tail, seeded the intact
prefix of an outrun sidecar, and moved the presence card's lane key slots into the shard store actor.
The ui2 wave (`ac5acca128`, `a17bdbd64`, `024b5e552`, `7dbbcccc8`) committed cold-pass prefixes, scoped
sidebar and detail-view observation, and removed a 15 s wall-clock wait from two tests. The 1024
`NucleicUIUpdateCounters` evidence (root +18 and rowBuild +482 per 10 s at 13 folds) is what aimed
ui2; the 1025 soak confirmed the aim: root re-evaluations near 3 per 10 s and full post-pass reuse (below). Darwin full `make test` ran
4,369 with only load-sensitive suites failing under load. These commits are in
`dev` (dev tip `f46ccaa6b`, 2026-10-30).

**The atlas incident waves (2026-10-29 and 2026-10-30).** Wave 1 (`671fe0520`, `7b1eb372b`,
`14f17a596`, `4b619d0fd`): mesh listener supervision with backoff rebinds, a 120 s no-progress close
for dead peers, sidebar rows that say when a peer is unreachable and why, and a lock-authority wait with
keep-waiting or cancel after 60 s that fails closed. Wave 2 (`abeb2b52b6`, `0b7548ab38`, `a380728218`):
the node recovers from a live persistence-gate failure instead of going dark (serving permit,
bounded-backoff re-verification, a 30 s watchdog, persisted teardown reasons), the Claude credential
broker latches `invalid_grant` per refresh-token generation and surfaces needs-login, and the app
shows and recovers from a mesh that is wanted but off. It proved out with five adversarial review
rounds and two full Darwin `make test` runs failing only the known load-sensitive suites, each passing
alone. The root cause on atlas is still unconfirmed: the atlas-side trigger and the red-bubble text
were never captured.

**The 1025 soak wave (2026-10-30, `c281717a97`, `faed309886`).** The heads frame cap (paged for
capable peers, empty for older ones), redial damping and head-advance coalescing, and a launch-cost
change that rebuilds settled sidecars valid, single-flight and off main with the sidebar derive on
lightweight keys. 1025 read healthy on the atlas fixes: no teardowns, full post-pass reuse and root
re-evaluations near 3 per 10 s (from about 18). `make dev` and `make test` are blocked on octopus
until the Metal toolchain component is installed, so Darwin evidence is the touched suites plus the
full SDK serial run.

**A6's plan (`91933f341b`).** The design for host hook forwarding across the mesh, so Top Shelf on
the owner's Mac shows a session wherever it runs. It is a plan only; A6 stays planned (see its row and
`HYDRANGEA_HOOK_FORWARDING_A6_PLAN.md`).

**2026-10-31 cross-device sync report.** The owner found that a file modified in atlas's ivy session was
not reflected on octopus, and that git configs and other "same across all devices" files do not sync.
Scouts established that session worktree content streams live only to the one elected standby (the
`HydrangeaNodeLanes` serving rule), that nothing syncs `~/.gitconfig`, `.git/config`, the `~/.claude`
seed files, MCP configs or app preferences (`SyncedSettings` carries one boolean and a Mac's `PeerClient`
drops `HostMsg.settings`), and that the Managed Git bundle syncs only when the auth mode is not none. A
separate diagnosis found that a session with no standby produces no log line at all
(`HydrangeaNodeConvergence.swift:591-597` logs only changes, election misses are diagnostic only, and
`HydrangeaNodeLanes.open()` fails silently for a missing lane key at `:2596-2599`). The owner decided on
2026-11-01 that every Mac holding a project keeps a live copy of every live session worktree at its real
path, and fixed the same-across-all set. The work is planned: **B9** (session worktree mirrors, whose W0
adds the missing standby and mirror miss visibility) and **Track S** (shared state). Neither changes an
existing item's status.

**2026-11-02 Canary 1027 soak, 1028 wave (`46bbf8fb5`, `bad8d7386`, `748c70cbb`).** What 1027 showed:
the heads frames are gone after the 1026 wave. The nucleic project's durability GC (246,725 manifests)
ended `skippedBusy` every ~30 s after 14-20 s of warming, because the app's lock-fold diagnostic takes the
project activity lease (43% of wall time) and a `skippedBusy` never recorded an attempt. After every
reconnect 155 lane frames over 1 MiB arrived in 64 s, ~0.75-1.2 GB per reconnect: ~25 lanes each replayed a
listing plus the same ~11 MB chunk bundle, and the bulk-gate release woke every paused lane at once. Data
went out as CBOR integer arrays at 1.906x. Atlas logged 17,922 fence-refusal lines in 8 h. Hang samples
ran out after 3 per process. A Claude usage hold stayed stuck 30 min after a credential change. RSS above
the footprint was reusable pages, not a defect. What landed:

- `46bbf8fb5`: bulk Data rides the mesh as CBOR byte strings (major type 2) for peers that advertise
  `canReceiveByteStrings`; the decoder accepts both forms, off is byte-identical (protocol-abi 541/541).
- `bad8d7386`: the GC warm phase ignores activity leases, `skippedBusy` backs off 1, 2, 4, 8, 15 min, the GC
  is one detached node-wide-serialized task off the producer turn; one fence-refusal ledger logs once per
  change; hang samples are budgeted three per rolling hour; a Claude 401 hold lifts on a credential change.
- `748c70cbb`: at most three concurrent first resets per peer with session lanes ahead of root lanes, the
  bulk gate wakes one stream per release, and a session with no standby logs and shows why (B9 W0).

Deferred from this wave:

- Client-to-host byte strings (a host bit in `WireCapabilities`, `SyncClient.send`, `TransferChunk.data`,
  `LiveViewInput.blob`). S.
- Cross-lane in-flight chunk dedupe per peer and the seeded first reset (fold into B9 W2). M.
- `sessionList` deltas behind a capability. M.
- Dial strategy: do not count a session replaced by a better path as a failed dial, try the last working
  path first, back off while the peer is absent. S-M.
- Transcript tail sealing during long turns. M.
- The stuck release seq 837 on octopus. M, investigate.
- A tree-watch delivery check during the 1028 soak.
- CBOR decoder hardening against out-of-range integers and huge lengths (`UInt8(exactly:)`, bounded counts). S.
- A fence verdict cache keyed by local head version, once `HydrangeaNodeDiagnostics` exposes it. S.
- A `.cancelled` GC reason distinct from `skippedBusy`. S.
- The standby "no controller" reason from the app predicate. S.

What to watch in the 1028 soak:

- The nucleic GC lines end in `completed` or back off to at least 60 s apart.
- Fewer than ~30 large lane frames per reconnect, with listings ~1.5 MB.
- Atlas footprint rises by less than ~300 MB during a reconnect.
- Launch footprint peaks name a task.
- Fence refusal lines appear once per change.

**2026-11-03 Canary 1028 soak, 1029 slices (`a5384a6dd`, `211d1b094`).** What 1028 showed against its four
watch items:

- The nucleic GC pass completed in one run instead of looping (251k manifests, 85 MB graph), but with an
  821 MB transient footprint delta from materializing the manifest listing.
- 23 large lane frames per reconnect instead of 155, with 1.49 MB listings and 2.80 MB chunk bundles; byte
  strings are in effect.
- Fence refusals appear once per head.
- Footprint peaks named `lane-apply` on atlas, but octopus's launch climb from 627 MB to 1.66 GB in the 20 s
  after hydration was unattributed.

The new finding: every Orchestra worker session on the supervisor's worktree was elected its own standby
lane and followed as a full copy of the same tree. Atlas held 137 `.lanes` entries under one project;
octopus kept 140 outboxes at ~2.8 GB steady footprint; each spawn cost a 1.49 MB listing and each edit N
captures. The launch climb is diagnosed: the durability install that runs before `node.start` applies the
cached policy, and `measureUsage` visited every store file in one actor job with no autorelease pool;
`warmVerifiedOwnerIndex` then decodes a manifest per head. What landed:

- `a5384a6dd`: the usage walk drains an autorelease pool per directory, builds the key set once and
  classifies by top-level directory (identical totals); it logs `usage walk: project=<8> files=<n> bytes=<n>
  elapsedMs=<n> peakFootprintDeltaBytes=<n>`, and `usage-walk`, `warm-owner-index` and `durability-install`
  now name footprint peaks.
- `211d1b094`: session lanes are one per (project, worktreePath) via `HydrangeaSessionLaneGroups`; sharers
  alias the owner's standby, and an ending owner hands the publisher to the next over the same capturer and
  op log with no reset. The follower re-keys its lane in place, lanes are bounded at 64 per owner, and
  resuscitation serializes per worktree path and joins an occupied worktree on the same branch instead of
  discarding it. No wire change; protocol-abi 541/541.

Follow-ups:

- GC listing materialization: stream the manifest listing instead of 246k URLs. M.
- Owner-side capacity miss in the elector for the 64-lane bound. S.
- Sharers' failover debounce 45 s vs 3 s (`designatedBackup`, `HydrangeaStandbyEvidence`). S.
- Carry `workerParentSessionID` through the transfer manifest. S.
- `LaneWorktree.move` prune window. S.
- An autorelease pool inside `HydrangeaShardStore.manifest` for the owner-index warm. S.
- `sessionWorktree` O(1). S.
- Route node lane/standby lines to the unified log. S.
- Mesh Viewer lane counts and laneless chats as rows. S.
- Chunk bytes dropped on publisher retire (`LaneOpLog` API). S.

What to watch in the 1029 soak:

- Atlas `.lanes` count per project equals the number of distinct live worktrees.
- Octopus outboxes are in the tens.
- Launch peaks name `durability-install`, `usage-walk` or `warm-owner-index`, and the climb is well under
  1.66 GB.
- Archiving a supervisor hands its lane to a worker with no reset.
- The usage walk line reports `elapsedMs` and the file count.

**2026-11-03 Canary 1029 soak, 1030 slices (`adc1c43a9`, `4a80d1757`, `9a26a29fc`).** What 1029 showed against its
watch list:

- Atlas `.lanes` under nucleic holds 2 entries / 197 MB instead of 137.
- Octopus outboxes are 0 at launch.
- Launch peaks name `durability-install` and `usage-walk`.
- The usage walk line reports 509k files in 29 s on octopus with a 415 MB footprint delta. That delta was
  concurrent launch work: the store is fanned out into 256 subdirectories, so the walk itself is small.
- No crashes.

What landed:

- `adc1c43a9`: the usage walk streams each directory through an enumerator, drains its pool every 2,048
  entries, samples the footprint every 65,536 entries, rethrows the first enumeration error and logs `dirs=`.
- `4a80d1757` (S5): an inactive Mac adopts the mesh's usable active Managed Git bundle unless kept off, and
  the Mesh Viewer shows the bundle's state per peer.
- `9a26a29fc` (B9 W1): the mirror follow role served per worktree group, switched off by default.

Review findings fixed before landing:

- W1: a hollow native op zero-filled a re-elected standby; a refusal deleted mirror trees; mirrors leaked
  after a relaunch; idle lanes spawned git every tick.
- S5: the opt-out was not discoverable (now in Settings, Git); bundles are accepted only from Mac senders; the
  usability check applies in every branch.

Follow-ups:

- S5 presence-only Keychain query (needs a `SecretStore` API). S.
- Unpair prune hook for the bundle state. S.
- Per-sender keep-off decline memo. S.
- B9 W2 prerequisites for default-on are unchanged: the seeded first reset and cross-lane chunk dedupe.

Standing test-environment rule: set `GIT_CEILING_DIRECTORIES` to `TMPDIR`. The lane test failures with `TMPDIR`
on the worktree were git discovering the enclosing repo.

What to watch in the 1030 soak:

- The usage walk delta on octopus falls toward atlas's.
- The Mesh Viewer Managed Git section shows managed on octopus with a fingerprint, and atlas's bundle state.
- No mirror lines appear while the switch is off.
- Lane counts stay at distinct worktrees.

Deferred from the earlier waves:

- The memory brief (`.build/scout/soak-memory.md`): `streamTranscript` holds the whole decoded
  history for a fetch and the durability GC decodes every manifest.
- The per-project heads digest.
- An app-side check for a server that reports running but has no live LAN leaf.
- A keychain-source live-failure recovery test.
- Tier 2 sidebar derive in the fold actor.
- M5 phase 2 (incremental shard records, immutable checkpoints, manifest).
- D16 durable effect receipts.
- Inbound-buffer bounds.

**2026-11-04 Canary 1030 soak, 1031 slices (`aef2247c8`, `47fedd206`, `ffed45aee`).** What 1030 showed against its
watch list:

- No crashes; outboxes are 3.
- The Managed Git line shows atlas active with a 2026-09-28 revision and seals delivered.
- No mirror lines appeared (the switch is off).
- The usage walk is still 26 s with a 613 MB footprint delta.

The probe (`tools/diagnostics/usage-walk-probe.swift`): every listing strategy over the real store, including
readdir plus fstatat, costs 20-30 s on octopus's volume with under 13 MB of footprint. The walk's cost is time,
not memory; the climb was unregistered transcript work in the same window.

What landed:

- `aef2247c8`: the usage account is persisted per project and restored at install without a walk; the strict
  re-measure runs 20 s later at utility priority; the settled seed, settled backfill, render index rebuild and
  sidebar index register as named tasks so launch peaks attribute the climb.
- `47fedd206` (B9 W2, partly): a seeded first reset (`seed=tree`, filled from the follower's git object store),
  cross-lane chunk references (`refs=`), and a disk and strain pause for new mirrors. 30-lane cold start: 54,139 KiB
  to 17,937 KiB; 30 listing-only resets on reconnect. The default-on prerequisites are met for mirrors.
- `ffed45aee` (S3): per-project settings follow the owner between Macs through the project settings live view,
  per field newest clock wins, authority-widening changes held until confirmed on the receiving Mac.

Review findings fixed before landing:

- W2: digest-only paths were left missing after a listing-only reset; lease lanes drained outside a frame;
  references undid standby-before-mirrors; the disk floor.
- Usage account: the restore was not single-use; the handler did not run on every exit from the restored state;
  failures did not keep the restored account.
- S3: forks sharing a root commit applied each other's settings; authority-widening fields were not held; clock
  bounds.

Follow-ups:

- The app's termination path should call `flushUsageAccounts` (the `willTerminate` observer in `AppBootstrap.swift`). S.
- Leave-mesh should call `resetSharedProjectSettings`. S.
- The `canShareState` capability bit. S.
- The UI for held entries. M.
- `JSONValue.intValue` traps on non-finite numbers (recorded as a gotcha).
- The atlas ssh agent needs an unlock before the next soak capture.
- B9 W2 remainder: drift sweep, mass-omission rule, empty-listing guard, `LaneFileSystem` seam and fault
  injection, footprint fields.

Process note: a worker booted a macOS VM against the standing rule; every prompt now states the rule.

What to watch in the 1031 soak:

- On the second launch a `usage account: ... restored` line, and no usage walk before node start.
- Install-to-mesh-start under 10 s.
- The deferred `usage walk` then `verified` lines about 20 s later.
- Launch peaks naming settled-seed, render-index or sidebar-index.
- `seed=tree` lines after an owner relaunch, and `refs=` in the per-peer summary.
- A `shared-state:` line when a project setting is edited on one Mac and applied on the other.
- The Managed Git section on both Macs.

**2026-11-05 Canary 1031 soak, 1032 slices (`5618f38a5`, `132b1787e`, `a45c71dc9`).** What 1031 showed on its first
launch:

- Every project logged `not restored reason=missing` and was walked, as expected on a first launch; account files
  were written for all nine projects.
- The nucleic walk took 37 s and the install 66 s.
- The 600 MB climb during the walk window is not the transcript seeds either (they start after it) and is
  consistent with store callers queued behind the blocked actor. The restored path will show on the second launch.
- atlas was unreachable because the ssh agent was locked.

What landed:

- `5618f38a5` (B9 W3): the mirror switch (default off), final-path placement with locks, one removal path, sweeper
  awareness, settled mirroring and a Mesh Viewer Mirrors section.
- `132b1787e` (S2): app preferences follow the owner between Macs (32 shared keys), authority-widening values held
  for confirmation, a Shared state section in the Mesh Viewer, and the `canShareState` capability bit.
- `a45c71dc9`: quitting flushes the usage accounts through a bounded `terminateLater` path.

Review findings fixed before landing:

- W3: the sweeper guards failed open before the lane service started; removals deleted unbacked local edits;
  set-down mirrors were unbounded; removal retries cost too much.
- S2: `defaultAutoShip` and branch deletion were unheld; leave-mesh did not reset S2; applied values did not reach
  live state; held S2 entries were invisible.
- Follow-ups: the run-loop spin flush was replaced by `terminateLater`; the S3 consumer is ungated for mixed
  1031/1032 pairs.

Follow-ups:

- Phone projection of three display keys (S2). M.
- Settings attribution captions (S2). S.
- Migration adopters beyond the launch reconcile (S2). S.
- Restore the S3 gate in the build after next. S.
- S5 presence-only Keychain query. S.
- `removeStagedTree` registry check and `rekeyFollowed` pre-move drift check: the W3 review noted the same bug
  outside its region. S.
- B9 W3 remainder: sidebar "Mirrored here", tombstone `worktreePath` clearing, Network activity flow kind, owner
  serving settled sessions once.

What to watch in the 1032 soak:

- On launch a `usage account: ... restored` line per project, and no `usage walk` before `Hydrangea durability started`.
- Install-to-mesh under 10 s.
- The deferred `usage walk` then `verified` lines.
- `usage flush: done in <n> ms` on quit.
- `shared-state: preference <key> <- ...` when a preference is changed on one Mac.
- A held entry in the Mesh Viewer's Shared state section when autoship is turned on on one Mac.
- No mirror lines while the switch is off, and the Mirrors section showing 'off'.

**2026-11-06 Canary 1032 soak, 1033 slices (uncommitted on the branch).** What 1032 showed against its watch list
(both Macs ran it on 2026-11-05; host launches PID 80781 at 21:06:00.8 and 88187 at 21:14:45.6, atlas PID 1390 at
21:06:37):

- `usage account: ... restored` per project on both launches (host 9 projects, atlas 5), and no `usage walk` before
  the deferred one: pass. There is no `Hydrangea durability started` line in com.nucleic; the `durability-install`
  footprint tag at +6.0/+8.0 s was the proxy.
- Install-to-mesh under 10 s: fail as an upper bound. Install is cheap (+6-8 s, accounts restored by +6.4 s,
  warm-owner-index under 1 s) but `node-start` appears at +29 s on the host (+1 s on atlas). The gap falls after
  install ends and before `node.start()` and is unexplained by the logs. Suspects: `database` actor contention with
  `runDeferredStartupMaintenanceOnce` started at the same instant, the node actor being busy, the 20 s usage-verify
  timer; `finishProjectKeyLifecycleTransactionAndRecompute` also sits in that path.
- Deferred walk about 20 s after launch: pass on timing, fail on duration. The nucleic walk (39E59D6F, ~540k files)
  took 87.8/84.7 s against 37 s in 1031 and 28.5 s for a periodic walk at 15:34; every project was about 3x slower
  with nothing else active. Best-supported cause, not proven: the deferred pass ran as `Task(priority: .utility)`
  while the periodic and first-launch walks ran synchronously at the caller's priority (the log cannot separate QoS
  from machine load).
- `usage flush: done in 298 ms` on quit: pass (host; atlas not observable, still running).
- `shared-state: preference` lines and held entries: not observable (no preference was changed; held entries are
  UI, owner). No mirror lines: pass.

Other observations:

- Host 88187 reached 1,145 fds and 193 threads at +60 s (139 a minute later; 1031 sat near 480). The walk is not
  the source (one enumerator at a time, fds=79 mid-walk). Unattributed.
- atlas logged `not restored reason=missing` for four projects right after each GC pass: a misread. The lines come
  from the trace root's separate `HydrangeaShardStore` (`HydrangeaTraceStore`) making its first usage query of a
  project it holds no directory for (`HydrangeaReplicationProducer` -> `accountedUsage` -> `restoreUsageAccount` ->
  `decline("missing")`). The main store's account survives GC (`forgetUsage` is reached only from eviction and
  `sweepStaleTemps`; GC deltas mark the account dirty for the debounced flush) and no re-walk followed.
- After the host quit, atlas dialed it 70 times over 271 s. `attempts` counts endpoints; each cycle was 16 stale LAN
  addresses at 4 s timeouts plus the relay (~62 s), and the inter-cycle delay stayed 1.5 s because the linear
  damping's failure count was zeroed each cycle (the only resetters are `networkPathChanged` and
  `refreshAfterWake`). That is about 4 cycles; worst-case reconnect was one cycle.
- Footprint peaks: host 2,474 MB phys at the 88187 peak line; atlas 1,660 MB during the 39E59D6F GC (98 s,
  `peakFootprintDeltaBytes` 1.09 GB). shed, forcedGrowth, pending-reconcile and pressure_critical all 0; no crash,
  EXC_ or jetsam lines.
- `peer: device disconnected: water animal (iPhone)` 94 (host) / 151 (atlas) times; the sessionList frame to the
  iPhone is repeatedly ~2.7 MB. Main-thread hangs of 1.5 s (host 18:57) and 12.7 s (atlas 21:06:22, during the
  1031 -> 1032 handover).

What landed (uncommitted on the branch today):

- A: `accountedUsage` short-circuits the restore when the store has no directory for the project;
  `restoreUsageAccount` records "no project directory" without logging. Two usage-walk tests: a GC pass keeps a
  restored account at the post-GC figures, and a store holding nothing of the project reports nothing.
- B: the scheduled verification pass waits for a launch-quiet window (`HydrangeaActiveTasks.isLaunchWindowQuiet`
  over durability-install, node-start, durability-pass, durability-gc, `gc project=`, transcript-fetch, lane-seed,
  lane-git-seed, lane-capture, settled-backfill, render-index, sidebar-index), capped at
  `defaultUsageVerificationQuietCap` 120 s. It runs at `.medium` and pauses between directories when a heavy task
  starts; the periodic walk, `measureUsage` and a direct `verifyRestoredUsage` are never gated. `UsageWalk` creates
  each enumerator in its own autorelease pool so a directory's descriptor closes when it finishes (the synchronous
  launch walk could otherwise hold ~515 per project) and exposes `usageWalkOpenHandlePeak`.
  `FileDescriptorLimit.descriptorBreakdown()` (Darwin `proc_pidinfo` PROC_PIDLISTFDS, Linux `/proc/self/fd`; 64
  sampled vnode paths cut to two components) adds ` | fdBreakdown fdKinds=[vnode= socket= pipe= kqueue= other=]
  vnodeSampled= vnodeTop=[...]` to the footprint minute line only at or above 600 descriptors.
- C: `PeerClient` redial delay doubles from 1.5 s to a 30 s ceiling with ±20% jitter and is reset only by a session
  that lived 30 s or more (a wake always resets; a path change within 30 s of a reset is ignored). After the first
  failed cycle a cycle dials at most 6 endpoints (3 after four failed cycles): the last-welcomed endpoint first,
  then tailnet/relay/DNS-SD, and one rotating LAN slot so every stale address still gets a turn. Simulated: a down
  peer is dialed 47 times in 271 s instead of 70; worst reconnect 51.9 s after the host returns at 4 s per dead LAN
  dial, 27.8 s relay-only; the 8 s production connect deadline could push the worst case past 60 s.
  `AppStore.startSyncServer` logs `startSyncServer phases: prepare= install= quarantine= recompute= nodeStart=
  presence= settle= sinceLaunch=` (mesh-lifecycle) and `install done in <n> ms` (durability). The startup
  quarantine pass defers its presence publish to one publish after `node.start()`. `AppBootstrap` starts
  `resumeRemoteAccess` beside the provider-probe trio and `runDeferredStartupMaintenanceOnce` after
  `store.syncRunning` or 30 s. `LaunchClock` logs `Hydrangea durability started in <n> ms since launch`
  (durability) and `mesh started in <n> ms since launch` (mesh) once per process.
- Tests: `PeerRedialScheduleTests`, `AppStoreStartOrderTests` (3), `LaunchClockTests` (6), `FileDescriptorLimitTests`
  additions, and `PeerClientTests.theDampedDelayDoublesAndIsCapped` (renamed, expects 1.5/3/6/12/24).
- D (new finding): a 5 s `sample` of Canary 1032 after 17 h idle on the mesh showed ~0.9 cores busy forever, below
  the 4-core CPU-runaway threshold so never reported. `HydrangeaRestore.chain` under the 2 s convergence follower
  (`followablePins` -> `foreignProjectPin` -> `validatedHistoryClosure`) and under the 10 s durability producer
  (`classifyProjectLane` probe + `validatedProjectPin` twice per turn) re-walked immutable manifest chains (272,919
  manifests for the nucleic project) with no memo, each manifest read also taking the key-custody directory lock.
  `HydrangeaLockLedger.fold` re-walked the lock chain every 3 s. Lanes `serveTick`, `captureProjectContent` and
  `observeRootState` spawned ~15 git processes a second (77 in 5 s), and the first producer pass spawned ~60 at once
  (the 193-thread / 1,145-fd burst). Landed:
  - `HydrangeaValidatedClosureMemo` (service-owned): closures LRU 256 keyed by project/writer/ownerGeneration/
    historyHead/keyGeneration, plus a chain table of 131,072 entries / 16 chains keyed by head manifest ID that
    `chain()` splices. Every hit still reads the head manifests fresh and compares positions. Invalidated by the
    store's per-project removal generation (GC, quarantine, eviction, `forgetUsage`), key purge/reconcile/
    activation, a GC pass that ran, and any mismatch. Counters `closureMemoHits`/`Misses`/`chainStepsSaved`/... on
    the footprint line and an hourly `HYDRANGEA closure memo:` notice, first at the first hit.
  - `HydrangeaLockLedger` fold cached by head manifest ID with an incremental tail fold.
  - `GitRunner.GitSpawnGate`: `maxConcurrentSpawns` 6, FIFO, cancellation-aware. Explicit timeouts over 120 s or
    <= 0 take no slot; the 600 s default does; queue wait is excluded from the timeout.
  - `CPUSustainedIdleNoticePolicy`: > 0.5 cores for 600 s with the mesh idle, reported once per run as
    `CPU sustained: <n> cores for 600s with idle mesh ... top threads=[...]`, category cpu-runaway, no capture. Fed
    by `ProcessFootprintReporter.meshIsIdle`.
  - Tests: `HydrangeaValidatedClosureMemoTests` (15), `HydrangeaLockLedgerFoldCacheTests`, `GitSpawnGateTests`,
    `CPUSustainedIdleNoticeTests`.
- Also: `HydrangeaShardStoreTests.usageAccountFollowsEveryMutationWithoutRewalking` failed at HEAD (before this
  slice) on Linux and Darwin. After a GC pass removed files inside a fan-out directory, the persisted
  `usage-account.json` stayed stale until the debounced flush, and the shallow fingerprint (top-level mtimes/entry
  counts) could not tell, so a fresh store restored 470 B instead of 39 B. `collectGarbage` now persists the
  account synchronously when a pass removed anything (`persistUsageAfterRemoval`). Residual risk (see follow-ups):
  puts and head writes inside the debounce window are equally invisible to the fingerprint.

Verification:

- Linux: the whole hydrangea package builds; the 1033 filters pass (157 + 235 tests), HydrangeaCoreTests 925 with
  the 16 known Linux-as-root issues, HydrangeaMesh 433. Purity 180/8, convergence 549/0, abi 541/541.
- Darwin (owner's Mac, host_exec, `--build-system native`): the root package's full suite passes serially, 4,531
  tests in 421 suites (1 known issue), 848 s. The touched root suites (CPUSustainedIdleNotice,
  CPURunawayReporter, ProcessFootprint*, AppStoreStartOrder, LaunchClock, AppStoreHydrangeaNodeLifecycle,
  MainThreadSaturationReporter) pass; `make dev` builds. The SDK core/node/mesh serial run passes 2,479 tests in 226
  suites except `usageAccountFollowsEveryMutationWithoutRewalking` (fixed under D, after which the shard suites
  pass 202 tests). Two Darwin-only compile fixes were needed in new tests: a FileManager enumerator iterated in an
  async context, and a main-actor `snapshot()` read inside a nonisolated closure.
- Parallel in-shell runs on this Mac stalled (120 s node-override-slot waits, trivial suites taking 200 s+)
  because the host sat at load 5-6.5 with Preview.app at 90% CPU and the Canary app at 86-98% (the finding under D);
  serial runs were used instead.

Follow-ups:

- Find what holds `node-start` back to +29 s on the host if `startSyncServer phases:` still shows it. S.
- Attribute the 1,145-fd spike on the host via `fdBreakdown` if it recurs. S.
- Size the 2.7 MB sessionList frame to the iPhone and the iPhone disconnect churn. M.
- Restore the S3 gate in the build after next (1034), per the 2026-11-05 entry, unchanged. S.
- Close the residual usage-account staleness: puts and head writes inside the flush debounce window are equally
  invisible to the shallow fingerprint, so a crash there restores a slightly stale account until the ~20 s
  verification. Needs a mutation stamp or fan-out mtimes in the fingerprint. S.
- Preview.app on the owner's Mac has sat at 90% CPU for 8 days (not ours, but it skews soak timings). Owner.

What to watch in the 1033 soak:

- `Hydrangea durability started in <n> ms since launch` and `mesh started in <n> ms since launch` present once each
  on both Macs, mesh under 10,000 ms.
- `startSyncServer phases:` shows which phase carried the ~20 s (target: `nodeStart` within 10 s of launch), and
  `install done in <n> ms`.
- `usage account: ... restored` per project on every launch, `verified` lines after the deferred walk, and no
  `not restored` or `usage walk:` line after a `gc pass ... outcome=completed`.
- The nucleic walk under 40 s on the host, its `usage walk` line landing after durability-pass/transcript-fetch
  leave `active=`, and 8F6E64AE/3E0B091D back near 0.1-0.2 s.
- Fds under ~600 at launch. If a minute line goes to 600 or more, read its `fdBreakdown`: pipes plus threads is
  subprocess fan-out, sockets are mesh/control sockets, vnodes with a prefix are file handles.
- `usage flush: done in <n> ms` on both Macs.
- After the host relaunches, atlas's `dial failed via` gaps of ~3/6/12/24/30 s, not a flat 1.5 s, and
  `peer ... reconnected after <n> attempts` within 60 s.
- A `shared-state: preference <key> <- ...` line on the receiving Mac within a minute of changing one on the other
  (the owner must change one), and a held entry after autoship is turned on (UI).
- No mirror lines while the switch is off.
- The 2.7 MB sessionList frame to the iPhone and the iPhone disconnect churn, as items to size next.
- With the app idle on the mesh (conns=1), `ps -o %cpu` under ~10% over 30 minutes.
- A fresh 5 s `sample` with near-zero `HydrangeaRestore.chain` / `HydrangeaShardStore.manifest` /
  `HydrangeaLockLedger.fold` frames and at most 6 `hydrangea.gitrunner.waitpid` threads.
- The footprint line's `closureMemoHits` climbing (about one per foreign writer per 2 s plus two per producer
  turn), `closureMemoMisses` moving only on head advances or GC passes, `closureMemoMismatches` 0, and
  `closureMemoChains` > 0 (0 with recurring misses means the nucleic closure exceeds the chain budget).
- `CPU sustained:` absent (a fire names the burn in `top threads=[...]`).
- The launch footprint line's fds well under 600 and threads far below 193.

**2026-11-07 Canary 1033 soak, 1034 slices (uncommitted on the branch).** What 1033 showed against its watch list
(both Macs on 1033, 0.10.15, from 2026-11-06 20:50 (host PID 84689) and 20:51 (atlas PID 52443); window about 2 h
15 m; the host was loaded by other apps, load 8.7 with 1Password at 168% CPU, mediaanalysisd 118% and Preview 72%):

- Milestones once per Mac: host `Hydrangea durability started in 9226 ms` and `mesh started in 10223 ms`; atlas
  2394 / 3335 ms. Fail on the host by 223 ms, pass on atlas. 6.6 s of the host's mesh start went to hydrating 17
  chats before `startSyncServer` began.
- `startSyncServer phases`: host `nodeStart=20163` ms, atlas 1703. Fail on the host: `node.start()` returned about
  18 s after the server was running. The time sat after `publishRunningIfServing`, in `refreshPairedDevices`,
  `nodeServerDidCommit` (a main-actor fold), `startCommittedClient`'s main-actor hops (`nodeServerDidCommit`, the
  runner-presence seed through `AppStore.nodeRunnerPresenceSnapshot`) and `synchronizeSettingsConsumer`, while the
  main actor was saturated by launch hydration (the first 2.69 MB sessionList to atlas went out 11 s after its
  session opened; footprint 803 -> 1,616 MB under `active=[node-start, durability-pass]`).
- `install done` 645 ms host / 206 ms atlas: pass.
- Usage: accounts restored per project (9 host / 5 atlas), `verified` after every walk, and no `not restored` or
  `usage walk` after any completed GC pass: pass. The host's nucleic walk took 61,377 ms with a 540 MB delta (87.8 s
  in 1032): fail against 40 s, because the 1033 quiet gate paused it for every 10 s `durability-pass`. Small
  projects 150-162 ms: pass.
- Fds and threads: host 177 / 26 at launch, max 199 / 33; atlas 85 / 11, max 85 / 15; no `fdBreakdown` line: pass.
- `usage flush: done` 277 ms host / 6 ms atlas (from the 1032 processes quitting): pass.
- Redial ladder: not observable. atlas was still on 1032 when the host relaunched (`reconnected after 3 attempts,
  8 s`); the host's 1033 reconnected to the upgraded atlas after 1 attempt, 0 s.
- Shared-state preference line: absent (no preference was changed). No mirror lines: pass.
- Idle CPU: fail. Lifetime averages 60.8% host / 38.1% atlas. A 5 s sample at 2 h 16 m (2,100 ticks, 1,599 busy,
  about 0.76 core) put the main thread at 988 ticks (about 0.47 core) in `NSDisplayCycleFlush` ->
  `NSHostingView.layout` -> `runAnimationGroup` with every ui-counter at +0, which is a `repeatForever` animation
  never completing. Then `HydrangeaNodeLanes.serveTick` 72 (`sessionWorktree` / `hydrangeaLaneFacts` on the main
  actor), convergence `followPass` 32, thread-creation churn 115, CBOR/JSON about 85, hang-watchdog 84.
  `HydrangeaRestore.chain` / `ShardStore.manifest` / `LockLedger.fold` were 0 / 3 / 0 and there were zero gitrunner
  waitpid threads: the 1032 Hydrangea burn (about 0.9 core) is gone and Hydrangea is about 0.07 core. No `CPU
  sustained:` line (the tier needs 10 idle minutes above 0.5 core and the main-thread burn alone is under it).
- Closure memo at the latest lines: host hits 13,075, misses 1,598, stepsSaved 1,672,049, splices 1,250,
  invalidations 30, mismatches 0, chains 16, entries 1,046; atlas hits 10,888, misses 27, splices 10, chains 7,
  entries 1,014. Hits climb about 1.5/s and atlas misses move only with GC rounds. Host misses climbed about 12 a
  minute: the 16-chain cap held sixteen 1-entry chains that evicted the roughly 1,000-entry nucleic chain.
- Health: pass. shed 0; no crash, EXC, jetsam, pressure, forcedGrowth or pending-reconcile; errors only three `peer
  disconnected` and one `cast publish failed on runner.presence: CancellationError()`; no iPhone lines; 2.69 MB
  sessionList frames went to atlas over awdl0.

Other observations:

- From 21:04 to 22:52 the host re-sent `large frame: laneFrame 1511703 bytes` to atlas every about 21 s (about 4
  MB/min while idle). The session lane CAAF084B>291d146d held `outboxPeakBytes` 11,188,131 (four 2.8 MB reset parts)
  for 90 min with `connBacklogBytes` about 5.6 MB, `paused=1`, `outboxesParked=1`. A reset part takes 20-40 s over
  AWDL, longer than the 15 s stall allowance, and `receive()` zeroed `stallStrikes` on every frame, even an
  incomplete reset's parts, so the 1033 back-off 15 -> 30 -> 60 -> 120 s never grew. The follower re-attached every
  15 s and the owner superseded the outbox and began another reset, forever.
- atlas's 39E59D6F GC returned `skippedBusy busy=activityLease` 11 times in 2 h, each attempt costing 8-69 s and a
  340-507 MB delta before deciding.
- Footprint: host phys 1,343 MB at launch, 2,828 MB peak (RSS max 4,109 MB at 21:09); atlas 390 MB at launch, 1,292
  MB peak during a GC attempt; the host's 39E59D6F GC took 150 s with a 711 MB delta at 21:01, then 70-93 s hourly.

What landed (uncommitted on the branch today, four slices):

- A, idle animation: `AttentionPulseFill` (RootView), `OrchestraEffortLabel` (OrchestraStyle) and
  `IntelligenceRoutePlaceholderStripe` (IntelligenceSlider) drop `repeatForever` for `TimelineView(.animation(paused:))` driven by a shared `AmbientMotionGate` (mounted,
  `controlActiveState != .inactive`, and the hosting window's `occlusionState` visible via an NSView reader) at 20-30
  fps while visible, holding the midpoint when paused. No animation group exists for an idle window.
- B, slow resets: `HydrangeaNodeLanes.receive` zeroes `stallStrikes` only when the replica is not mid-reset and the
  receipt does not re-attach (`lastFrameAt` still updates on every frame), so the back-off reaches 120 s and a slow
  reset completes. Reattach reasons are stall, rejected-reset, reset-required and replay. `LanePublisher.Follower`
  gains `resetsBegun`. The footprint line gains ` laneResets=[session:<id>>peer sent=N | session:<id><peer
  rejected=N reattach=N last=<reason>]` (top 5, omitted when empty).
- C, node start: `HydrangeaNodeStartLaps` logs `nodeStart laps: monitor= convergence= lanes= workspaceLeases=
  reconcile.prereqs= reconcile.generation= reconcile.followUpSpawn= client.rendezvous= ... client.commitHook=
  settingsConsumer= clientBeforeFold= total=` once per start (mesh-lifecycle) and `nodeStart follow-up generation
  <g>: pairedDevices= serverDidCommit=`. `refreshPairedDevices` and `nodeServerDidCommit` now run as one detached
  follow-up (it rechecks the committed server, is chained per generation and is drained by `tearDownCommittedServer`
  before `nodeGenerationWillStop`). The runner-presence seed read starts at the top of `startCommittedClient` off the
  main actor (`nodeRunnerPresenceSnapshot` is a nonisolated static over the captured cast store) and is applied
  before `runtime.start()`. `start()` keeps its semantics (it waits for the fold); the new
  `startDetachingServerCommitFollowUp()` is what `startSyncServer` calls, and it then awaits the follow-up as a
  `followUp=` lap. If the client commits before the fold lands, the follow-up publishes presence once and the laps
  line shows `clientBeforeFold=1`.
- D, GC and walk: `collectGarbage` checks the activity lease at entry, before any listing or decode, and logs
  `skippedBusy busy=activityLease leaseHolder=<file>:<line> leaseAgeMs=<n> manifests=0 decoded=0`
  (`withProjectActivity` records holder and age; the post-warm check stays). The closure memo's chain table is
  budgeted by entries only (131,072; chains under 8 entries are not stored; eviction takes the chain with the fewest
  entries per LRU slot first). `launchWindowPrefixes` drops `durability-pass` (`durability-gc`, `gc project=`,
  `transcript-fetch`, lane seeds, `settled-backfill` and the render/sidebar index still pause the walk).
  `serveTick`'s `sessionWorktree` lookup is served from `HydrangeaSessionWorktreeCache`, keyed by the host
  delegate's new `sessionWorktreeGeneration` (`AppStore.hydrangeaWorktreeFactsGeneration`, bumped from
  projects/summaries/controllers) with a 30 s max age.
- Tests: `HydrangeaNodeLanesTests` +2 (a slowly arriving reset is not restarted every 15 s; keepalives of a
  caught-up lane still lift the back-off), `HydrangeaNodeQueueDiagnosticsTests` +1, `HydrangeaNodeStartLapsTests`
  (new), `HydrangeaNodeServerRecoveryTests` (source pin rewritten; `refusedReconcilePublishesReason` filters the laps
  line), `AppStoreStartOrderTests` (followUp phase), `AppStoreHydrangeaNodeLifecycleTests` +3,
  `HydrangeaShardStoreGCLeaseEntryTests` (new), `HydrangeaShardStoreGCTests` (two cases now open the lease
  mid-warm), `HydrangeaValidatedClosureMemoChainBudgetTests` (new), `HydrangeaValidatedClosureMemoTests` (fixtures),
  `HydrangeaShardStoreUsageWalkTests` +2, `HydrangeaServeTickWorktreeCacheTests` (new).

Verification:

- Linux: the whole package builds; the 14-suite filter passes 207 tests; HydrangeaCoreTests 937 with the 14 known
  `HydrangeaKeyCustodyTests` Linux-as-root issues (`usageAccountFollowsEveryMutationWithoutRewalking` now passes);
  Node/Mesh 1,578 with the 106 known Linux-as-root lane/lease issues; purity 180/8, convergence 549/0, abi 541/541.
- Darwin (owner's Mac, host_exec, `--build-system native`): the root package builds its tests; the touched suites
  pass (142 tests: AppStoreStartOrder, AppStoreHydrangeaNodeLifecycle, AppStoreMeshStopVisibility,
  HydrangeaProvisionRedrain, LaunchClock, CredentialMesh); `make dev` builds the app (the SwiftUI changes compile);
  the SDK core/node/mesh serial run passes 2,494 tests in 229 suites (1,515 s).

Follow-ups:

- The stall test still cannot see transport backlog (a follower only knows its own). M.
- The `serveTick` cache refreshes on every summaries mutation while chats stream. S.
- `usageVerificationQuietGate`'s doc comment still mentions the durability pass. S.
- The main-actor saturation at launch (17 chats hydrating) remains the reason mesh start sits at about 10 s. M.
- The GC-under-lease policy (never under a lease) is the owner's call now that skips are free. Owner.
- Preview.app and 1Password on the host skew soak timings. Owner.

What to watch in the 1034 soak:

- With the app idle on the mesh (conns=1), `ps -o %cpu` under ~10%, and a fresh 5 s `sample` with main-thread
  `NSDisplayCycleFlush` near zero (a few percent with an attention row visible in a key window is expected).
- No repeating `large frame: laneFrame` lines while idle, and `laneResets=` absent from the footprint line (or its
  `last=` naming the reason).
- `nodeStart laps:` naming the phase that carries any remaining time, `clientBeforeFold=`, the `nodeStart
  follow-up` durations, and `startSyncServer phases:` with `followUp=`; `nodeStart` under 5 s on the host and
  `mesh started` under 10,000 ms.
- `gc pass ... skippedBusy busy=activityLease leaseHolder= leaseAgeMs=` with `manifests=0 decoded=0` and `elapsedMs`
  near 0 on atlas, and whether 39E59D6F ever completes.
- `closureMemoChains` well below 16 with `closureMemoEntries` steady above about 1,000, and host misses flat while
  idle.
- The nucleic walk under 40 s on the host with a delta well under 540 MB.
- A 1033 -> 1034 install showing `usage flush: done` on both Macs and atlas's redial gaps of about 3/6/12/24/30 s.
- Unchanged: a `shared-state: preference` line (the owner must change one), and the iPhone sessionList size.

**2026-11-07 Canary 1034 soak, 1035 slices (`126b42a090`, `2eb63730d4`, `007a4a28b4`).** What 1034 showed against its
watch list (both Macs on 1034, 0.10.16, dev `59341acbb1`, from 2026-11-07 02:41 (host PID 92957) and 02:44 (atlas PID
21885)). Two captures: at about 5 min of uptime (the launch window) and at about 4 h 36 m (07:17). The second ran with
the owner's Orchestra workers going through the app and the host at load 9 (a `git index-pack` at 100% that turned out
to be the app's own compaction child, Preview at 95%), so there is no clean idle figure:

- Milestones once per Mac: host `Hydrangea durability started in 33108 ms` and `mesh started in 33956 ms` (1033: 9,226
  / 10,223); atlas 2,402 / 3,254. Fail on the host, pass on atlas. `install done` 1,329 ms host / 141 ms atlas; the
  first `startSyncServer` phase began at 5,869 / 1,967 ms since launch.
- `startSyncServer phases` host: `prepare=78 install=1329 quarantine=291 recompute=1777 nodeStart=29708 followUp=14
  presence=73 settle=99 sinceLaunch=39242`; atlas `nodeStart=1546`. Fail on the host, and the new `nodeStart laps:`
  line named the phase: host `reconcile.prereqs=23760` ms, `reconcile.generation=847`, `client.presenceSeed=3115`,
  `client.replication=563`, `client.durabilityDiagnostics=654`; atlas `reconcile.prereqs=74`, total 1,546. The
  detached fold is no longer the cost (`nodeStart follow-up generation 1: pairedDevices=18 ms serverDidCommit=37 ms`).
  The prerequisites are one sum, so the log cannot say which await takes the 23.7 s. The only line in that window,
  `LOCKTRACE fence refused layer=chain-not-held project=39E59D6F seq=837` at 36.6 s, is logged by the node's real
  fence (`recheckFences` through `AppStore.hydrangeaLockContextBatch`, and the fence's `strictWriterHeads` over the
  547k-file project); in 1033 it logged after start. Best-supported, not proven.
- Usage: pass on correctness, fail on the walk target. 9/5 accounts restored, every walk verified, no `not restored`
  or `usage walk` after a completed GC pass, and no walk behind `durability-pass`. The host's nucleic walk took 41,802
  ms with `peakFootprintDeltaBytes=0` (1033: 61,377 ms / 540 MB; target 40 s); atlas's 21,545 ms.
- Fds and threads: host 108 -> 198 / 16 -> 18 at launch, atlas 85 / 13: pass.
- `usage flush: done` 97 ms host / 5 ms atlas from the 1033 processes: pass. atlas's 1033 process had a 12.5 s
  main-thread hang just before quitting (`hang-reports/hang-2026-11-07T10-44-26Z.txt` on atlas).
- Redial ladder: not observable. atlas was on 1033 when the host relaunched (`reconnected after 8 attempts, 28 s`, 159
  ms after the host's mesh started), and the second window has no dial lines at all (conns=1 throughout).
- Idle CPU: inconclusive. About 1.26 cores busy with the app not idle. Main-thread `NSDisplayCycleFlush` was 760 of
  2,025 ticks (1033 idle: 988 of 2,100), mostly session row builds, and cannot be separated from `AmbientMotionGate`
  ticks. Steady-state Hydrangea was about 100 ticks (about 0.05 core): `serveTick` 17 (`sessionWorktree` 0),
  `followPass` 16, `LockLedger.fold` 5, `manifest` 4, `Restore.chain` 0, and `captureProjectContent`, the usage walk
  and GC 0. No `CPU sustained:` line on either Mac (the mesh was idle at nearly every check; the tier needs an
  unbroken 10 min above 0.5 core across 5 s ticks and the bursty work dips).
- Lane loop: fail, improved. 16 `large frame: laneFrame 1513965 bytes` lines, one every about 12 min from 04:21 to
  07:09, each `(36 more since the last line)`: about 37 frames over 1 MiB per 12 min, at least 3 MiB/min (1033: about
  4 MB/min, a line every 21 s). Host `laneResets=[session:CAAF084B>291d146d sent=2]`, `outboxesParked=0` all window
  (1033: 1 for 90 min), backlog non-zero only at 04:21 and 07:10. On atlas all five followed lanes (sessions 20BA640D,
  0DF65D06; roots 39E59D6F, 3E0B091D, B2A98674) re-attach together with `last=stall` every about 12 min (reattach 8
  -> 22). The endless 15 s restart is fixed and resets finish, but a connection-level stall every 12 min remains and
  the session lane pays a full 11 MB reset instead of a cursor resume. Candidates: `idleGrace` 30 s at
  `HydrangeaNodeLanes.swift:218` against the 15-120 s allowances at :3354, and keepalives at :1744.
- Closure memo: pass on shape. Chains 3 / entries 1,028 (host), 3 / 1,005 (atlas), stable all window, mismatches 0.
  Host hits 9,263 -> 26,850 and misses 689 -> 2,087 (about 7.8/min through a stretch with no file changes, source
  unidentified; 1033 about 12/min). atlas misses 27 -> 51, moving only at the hourly GC round.
- GC: pass on cost. The host completed passes hourly (124CF90B about 0.8 s; 5AE5DAAD 18-21 s, 180 decoded, delta up to
  153 MB; B2A98674 4-5 s; 39E59D6F 74.8 s and 86.4 s with 33 / 136 MB deltas against 70-150 s / 711 MB in 1033). Host
  skips: one post-warm skip at 05:12 (holder `HydrangeaSnapshotter.swift:214` `snapshotWorktree`, lease age 194 ms,
  `manifests=278967 elapsedMs=29800`: the post-warm check still costs 30 s) and three entry skips at 07:13-07:16
  (holder `HydrangeaSnapshotter.swift:1313` `compactSessionHistory`, ages 10-24 s, 0 ms). On atlas 3E0B091D, 68AC9D2F
  and B2A98674 complete hourly, but 39E59D6F skipped 12 of 12 times every about 15 min, each `manifests=0 decoded=0
  elapsedMs=0` with zero delta (the entry skip costs nothing). The holder is always
  `HydrangeaSyncCoordinator.swift:876` (`runChainSync` wrapping `withProjectActivity`), lease ages 4.6 s to 104.9 s:
  back-to-back chain syncs of 1-2 min each, and every probe lands inside one. That project has never been collected on
  atlas (1033 included).
- Health: pass. shed 0; no crash, EXC, jetsam, pressure, forcedGrowth, pending-reconcile, hang, peer disconnect or
  error line. Benign: hourly `grok usage unauthorized`, 1,275 `LOCKTRACE reconcile still-held session=CAAF084B` bursts
  every 3.1 s, and malloc relief lines all `reclaimedBytes=0` (27 host / 9 atlas).

Other observations:

- Launch sample at 5 min: `captureProjectContent` about 1,712 of 2,130 ticks, about 1,150 of them coding the
  retention ledger (19 MB) and heads. The ledger was decoded three times and encoded once per capture: `publishOne`'s
  own strict snapshot, then `persistProjectWriterEpochFloor` and the snapshotter through `strictWriterHeads`. The 28
  `gitrunner` waitpid threads were short-lived children with zero `GitSpawnGate` frames; the cost is 2-3 NSThreads per
  child.
- The compaction sweep is the new Hydrangea burn at 07:17: `sweepCompactableSessionHistories` -> `stageChainObjects`
  (SHA-256 111, read 114) 335 ticks, plus about 1 core in a `git index-pack --fix-thin --stdin` child
  (`HydrangeaSnapshotter.swift:1605`). The sweep declined 658 distinct sessions in 3 h (599 below the minimum, 58 for
  insufficient savings after staging and index-packing, for example `freed=2707809 added=2707811`, 1 with no tip), a
  backlog still running 4.5 h after launch. The host's phys swung 1.7 to 3.9 GB every minute under `durability-pass`
  from 06:59, and the high water rose to 4.09 GB footprint / 4.58 GB RSS.
- Footprint: host 1,515-3,870 MB phys (peak at 07:13 under `durability-pass`), fds 445-453 flat (the rise from 198
  happened between 02:46 and 04:17, outside both captures; no line reached 600), threads 16-29; atlas 417-543 MB, fds
  82-87. The host's other apps (Preview, the Metadata daemon) skew timings.

What landed (committed on the branch today, three slices):

- A, node start prerequisites: every await is lapped (`reconcile.persistenceGate`, `.failureHandler`,
  `.transferEngine`, `.identity`; `durability.install`, `.runtimeHooks`, `.lockAuthority`, `.diagnostics`), with
  `reconcile.prereqs` kept as the sum (`lapSum`, `prerequisiteKeys`). `activateLockAuthority` is split into
  `installLockAuthority` (critical path) and `pumpLockFences`, run as an epoch-guarded follow-up. `.running` is
  published from carried-over storage figures (`HydrangeaDurabilityStorageSource.carryOver`) with
  `HydrangeaDurabilityDiagnostics.storageSnapshotStale` (defaulted, `decodeIfPresent`, encoded only when true) and a
  measured-diagnostics follow-up; `stopDurabilityProducer` cancels both. `HydrangeaNodeStartLaps.record(_:milliseconds:)`
  is the new entry point. Tests: `HydrangeaNodeStartPrereqLapsTests` (new), `NodeTestDurabilityRuntime` gates,
  LockAuthority A6 polls. The 23.7 s is not proven to be the fence; the laps now name the await.
- B, ledger decodes per capture: `HydrangeaShardStore.commitMetadataTransaction` seeds the strict-heads memo
  (`seedStrictMemo`: fingerprints statted after the last rename, exact written sizes, pre-read fingerprints for files
  not written; skipped on any failure including `publishedDurabilityUncertain`, with a pending eviction, or with a
  ledger that needs migration). `accounted()` drops the memo only for `memoDependsOn` paths (`heads.json`,
  `retention-roots.json`, `heads.evicting.json`, `manifests/` including quarantine). `ledgerDecodeCount` is new.
  Mutation authority is unchanged: a publish still takes one fresh snapshot (one ledger decode and one encode), and
  the epoch-floor persist and the snapshotter read become hits. `ensureRetentionLedger` still decodes the ledger once
  per capture (follow-up). Tests: `HydrangeaShardMetadataMemoSeedingTests` (new, 8) and
  `strictHeadLoadIsMemoisedUntilAFileOrManifestItDependsOnChanges`.
- C, runner presence seed: `CastPersisting.castStateSnapshot(channel:)` (with a default), implemented in
  `GRDBMetadataStore` as one query over `cast_event WHERE channel = ?`, and migration `v57-cast-channel-index`
  (`CREATE INDEX IF NOT EXISTS idx_cast_channel ON cast_event(channel, origin_host_id, cast_seq)`; `DataRootFormatVersion`
  stays 1, the change being additive). `nodeRunnerPresenceSnapshot` makes the single channel call instead of
  `castTips()`, which scanned all of `cast_event` including stream payload rows (`mode` is in no index). The seed Task
  times its read and the laps line gains `client.presenceSeedRead`. Tests: `CastStoreTests` +1 and
  `AppStoreHydrangeaNodeLifecycleTests` (presence seed extended).

Verification:

- Linux: the whole package builds; the 19-suite 1035 filter passes 393 tests; HydrangeaCoreTests 945 with the 14 known
  key-custody Linux-as-root issues; Node/Mesh 1,582 with the 106 known lane/lease issues; purity 180/8, convergence
  549/0, abi 541/541.
- Darwin (owner's Mac, host_exec, `--build-system native`): the root package builds (migration v57 included);
  `CastStoreTests`, `AppStoreHydrangeaNodeLifecycleTests`, `AppStoreStartOrderTests`, `LaunchClockTests`,
  `AppStoreMeshStopVisibilityTests` and `HydrangeaProvisionRedrainTests` pass (68 tests); `make dev` builds; the SDK
  node, lock-authority, shard, service and lanes suites pass (556 tests in 36 suites, 718 s).

Decisions for the owner:

- GC under an activity lease on atlas: chain syncs of 1-2 min each run back to back on 39E59D6F, so GC never runs
  there. Options: let GC proceed between syncs by having the sync coordinator yield the lease at a safe point; let
  orphan-only GC run under a sync lease; or accept no GC on followers.
- The Metal toolchain is now installed on the host, which unblocks the B9 W4 Darwin acceptance (in-place role switches
  and transfer adoption) that the 2026-11-05 entry parked. Is the next slice W4 or the remaining soak items?

Follow-ups:

- The compaction sweep: estimate savings before `stageChainObjects` / `index-pack`, and persist declined sessions
  across launches (`AppStore.swift` about 18629-18744, `HydrangeaSnapshotter.swift:1605`). M.
- The 12-minute connection-level stall of all followed lanes and the session lane's full reset instead of a cursor
  resume (`HydrangeaNodeLanes.swift:218`, :3354, :1744). M.
- `HydrangeaProjectionStore.bump` builds and sorts the whole projection twice per upsert
  (`HydrangeaProjectionStore.swift:356-370`). S.
- The post-warm GC lease check still costs 30 s: move it before the listing. S.
- Host memo misses of about 7.8/min with no file changes: instrument the miss reason. S.
- Malloc relief never reclaims: drop or rethink it. S.
- The client's `.running` publish still measures the store (`client.durabilityDiagnostics` 654 ms); use `.carryOver`. S.
- `ensureRetentionLedger`'s per-capture ledger decode. S.
- 2-3 NSThreads per git child: use one process-exit source. M.
- Host fds of about 450 (needs `lsof`) and an idle main-thread sample with the window occluded on a quiet Mac. Owner.
- The host's other apps (Preview, the Metadata daemon) skew timings. Owner.

What to watch in the 1035 soak:

- `nodeStart laps:` with `reconcile.prereqs` small and each prerequisite lap readable, and `mesh started` under 10,000
  ms on the host.
- `LOCKTRACE fence refused` landing after `mesh started`.
- `nodeStart follow-up` and the measured-diagnostics follow-up present, with `storageSnapshotStale` clearing.
- `client.presenceSeed` near 0 with `client.presenceSeedRead` in single-digit ms.
- A 5 s sample during a capture with `persistProjectWriterEpochFloor` and the snapshotter's `strictWriterHeads` near
  zero ledger decode (`publishOne`'s one decode and encode remain).
- The nucleic walk under 40 s.
- `closureMemoChains` / `closureMemoEntries` steady and the host misses explained.
- `laneResets=` and the 12-minute stall cadence (reattach counts on atlas, `last=stall`).
- `gc pass` on atlas 39E59D6F (entry skips at 0 ms, holder and age), and whether any pass completes under the chosen
  policy.
- The compaction sweep's declines per hour and the phys swing under `durability-pass`.
- `usage flush: done` on both Macs at the 1034 -> 1035 install, and atlas's redial gaps of about 3/6/12/24/30 s if the
  host relaunches while atlas is up.
- Unchanged: a `shared-state: preference` line (the owner must change one), the iPhone sessionList size, and fds.

**2026-11-08 Canary 1035 soak, 1036 slices, B9 W4 wave 1 (`bd712de21d`, `515fdf8aab`, `5beddead9`, `ec95b8133`,
`6b5c1c54e`, `d06747f598`).** What 1035 showed against its watch list (both Macs on 1035, captured 2026-11-07), then
what the 1036 wave did about it. The commits are on `nucleic/tidy-coral-lynx-jkxd`; dev gets them through the owner's
squash flow:

- Mesh: pass. `mesh started` 9,122 ms on the host (target 10,000) and 3,581 ms on atlas.
- Node start: host `nodeStart` 18,557 ms, of which `client.presenceSeed` 15,700 ms (`presenceSeedRead` 16,315 ms).
  `idx_cast_channel` did not fix it: the read inherited the `HydrangeaNode` actor and queued behind launch work (fixed
  by 1036 E). `reconcile.prereqs` 948 ms (1034: 23,760).
- Usage walk: fail, 44.2 s against the 40 s target. Still open.
- Fds: open. 204 real descriptors, 82 tree-watch ancestor DIRs, 34 transcript handles.
- Snapshotter: `strictWriterHeads` memo misses on 371 ticks and `ensureRetentionLedger` on 239 (1036 D/F).
- Lane loop: the 12-minute `laneFrame` bursts persisted. Root cause found by 1036 G (below).
- GC: entry skips cost 0 ms, but atlas never ran GC while the host held the sync lease (1036 A). Separately, atlas
  collected project 39E59D6F seven times while the host was down (host reboot; cold start 55 s).
- From the 1034 second capture: the compaction sweep at about 1.2 cores (1036 B), and malloc pressure relief that
  always released zero (1036 D).

Owner decisions this wave:

- GC under a sync lease: yield between syncs (not a lease-aware concurrent pass).
- Next slice: the 1036 soak fixes and the B9 W4 role switches together. The Metal toolchain is installed, so the W4
  Darwin acceptance is unblocked.
- W4: a cursor-kept switch is announced with a new wire vector plus a protocol-ABI fixture; the mirror and standby state
  directories are unified now; a returning former owner's backups are exempt from pruning until acknowledged; the
  election tie-break is in scope; the two-Mac drill is an ssh script, default on, not gated on the rest of W2.

Supervisor decisions (made while implementing, to be confirmed by the owner; all three CONFIRMED by the owner 2026-11-10):

- T3 requires `git status --porcelain` empty after `reset --mixed`, otherwise it backs out and yields. That keeps an
  adopted arrival identical to a fresh checkout.
- T4 was narrowed from "any session that left the ledger" to the B9 plan's rule through a new host query,
  `localRowIsTombstoned` (moved away or owned by another device), so archived sessions' mirrors are still set down and
  removed.
- `followTick` keeps its stop-before-switch, with the requirement that the re-attach is a cursor resume (`attach=resume`,
  no reset frame), asserted by test in both directions. When the owner lacks `canSwitchLaneRoles` the follower falls
  back to drop-and-reopen with reason `peer lacks canSwitchLaneRoles`.

Mechanism found (G): the 12-minute cycle was the standby elector. `coverageGraceSeconds` 120 s set a peer aside while
its first reset was still in flight, `setAsideSeconds` 600 s re-elected it, and the cycle repeated. The elector now
extends grace while a reset frame arrived within `resetProgressWindow` 60 s (`resetExtensionCap` 30 min), and the
post-progress set-aside lasts one pass. Notices: `standby: grace extended for <peer> on session <id>: reset in flight,
last frame <n> s ago, <t> s of 1800 s granted` and `standby: set aside <peer> for session <id> after <d> s without
coverage (reset progress: none|stale...|cap...), held out <h> s`.

What landed (six commits):

- `bd712de21d` GC window under the sync lease, compaction judgement ledger, memo miss counters (1036 A/B/D/F). Lines:
  `gc window: project=<8-char> yielded <n> ms, pass outcome=<...> [leaseHolder=...]`; `compaction sweep: judged=
  compacted= declined= (estimated=) skipped= freedBytes=`; `closureMemoMissBy=[...]` and `strictHeadsMemoMissBy=[...]`
  on the footprint line; `zoneReleasedBytes=` only on non-zero or the first zero; `durability storage measured in <n> ms
  (stale cleared)`. The ledger is `<store root>/compaction-judgements.json`, 8,192 entries: the exact rule (distinct
  shard bytes < minimum saving) and the statistical rule (at least 8 samples, chain x (2 x bestRatio + 0.02) < minimum,
  every 8th a probe), a 7-day lapse for lane-dependent reasons. Pacing: an `isLaunchWindowQuiet` gate, batch 16, one
  staged pass per sweep, a 2.5 GiB footprint ceiling. GC window: `defaultGCWindowMaxWait` 5 min,
  `defaultGCWindowCooldown` 15 min, `windowRequests` served first in `runGarbageCollectionIfDue`. Malloc relief
  back-off: `consecutiveZeroLimit` 3, `backoffInterval` 3600 s.
- `515fdf8aab` presence seed off the dial path, timed cast snapshot (1036 E). A detached read applied after
  `runtime.start()` with newer-wins: live-touched hosts are never overwritten, and the seed never removes, which is a
  behaviour change (a stale card for an unpaired host can linger). The first publish waits at most
  `presenceSeedPublishBound` 2 s, then republishes once. Laps keys `client.presenceSeedRead` (SQL inside the read) and
  `client.presenceSeedWait` (scheduling); `presenceSeed=pending` after `presenceSeedLapsFallback` 5 s.
- `5beddead9` stall ceiling, standby grace for in-flight resets, W4 role switches and adoption (1036 C/G, W4 T1-T4).
  - C: header-only lane frames bypass `waitForOutboundCapacity`; `stallThreshold(strikes:otherLaneBulkAge:)` with
    `stallCeiling` 120 s; counters `ended= refused= end=<cause> attach=<resume|reset:<reason>>`.
  - T1: layout `<convergence>/sessions/<name>/state/` (`lane.json`, `apply-intent.json`, `undo/`, `native/`,
    `role.json`, `mirror.json|staging.json`, `tree/`) and `<name>/backups/` plus `hold.json`; kept slots
    `sessions/<name>.kept-<ms>/state`; `HydrangeaLaneSessionDirectories`; `migrateSessionDirectories()` at start,
    rename-based and idempotent; `LaneReplica.survey` / `reseed(origin:keepingCursor:)`.
  - T2: `ClientMsg.laneRoleSwitch` (payload `LaneRoleSwitch {sessionID, previousRole, role, cursor?, deviceID,
    ownerGeneration?}`), `WireCapabilities.canSwitchLaneRoles` (advertised when lanes and mirrors are served),
    `LanePublisher.switchRole` in place, the native tail restarted for mirror to standby. Lines: `lane switch:
    session=<id> <from>-><to> in place, cursor kept, drifted=<n>`; `lane switch: session=<id> <from>-><to> reopened:
    <reason>` (reasons: `drifted=<n> (<paths>)`, `peer lacks canSwitchLaneRoles`, `no cursor to keep`, `its mirror goes
    to <path>`, `reseed not clean`); owner side `lanes: <peer> switched session <id> <a>-><b> in place at cursor
    <e>/<s>[; the native tail starts over for it]` and `lanes: session <id>'s backups are held (former-owner-returned):
    this Mac ran it before; kept until acknowledged`. Tie-break: among equal peers the one already mirroring wins, then
    the lower device id (`HydrangeaStandbyElectionInputs.mirroring`, `servedMirrorHolders`). Node API
    `formerOwnerBackups` / `acknowledgeFormerOwnerBackups` / `discardFormerOwnerBackups` / `noteFormerOwnerReturned`.
    Protocol-ABI 545 per tree (272 files, both corpora byte-identical).
  - T3: `adoptExistingLaneState(for:role:origin:)` returning adopted, keptAside or none, and `adoptForTransfer`. Git
    steps: bundle verify, fetch, rev-parse, `worktree add --no-checkout --detach` at a scratch path with the `.git` link
    moved in, `reset -q --mixed --no-refresh <tip>`, `symbolic-ref HEAD`, then `status --porcelain` must be empty.
    Lines: `lane transfer: session=<id> adopted existing <role> state, cursor kept`; `... existing <role> state not
    clean (parked=<n> stale=<n>), kept aside, recloning`; `... adoption failed (<step>: <error>), yielding`; `...
    adopted the <role> tree in place at <path> on <branch>`.
  - T4: a tombstone is mirrors on, ledger loaded, session not offered, and host `localRowIsTombstoned`; then
    `reseed(origin: .disk)`, a `tombstone-adopted.json` mark, and host `mirrorAdoptedTree` clears `worktreePath` to nil
    so the archived-worktree sweep skips the tree. Lines: `lane tombstone: session=<id> adopted <n> entries from disk,
    parked=<p>` and the kept-aside and could-not-list variants.
  - Build-pass fix: a set-down staged lane's state moved to a kept slot by `claimSessionState` is moved back when the
    standby is elected again (a T1 regression).
- `ec95b8133` app side (1036 B/E, W4 T5 and wiring): sidebar "Mirrored here · read-only" row with Reveal
  (`HydrangeaMirroredHereIndex`, 5 s poll); Network activity `.worktreeMirror` kind; the owner serves settled sessions
  once (`mirrorWorktree`; follower one-shot follows, at most 2 at once, giving up after 120 s); Mesh Viewer owner-backup
  review (`HydrangeaOwnerBackupSource`: `ownerBackups` / `acknowledgeOwnerBackup` / `discardOwnerBackup`; the adapter
  `HydrangeaNodeOwnerBackupSource` hides holds with no backup yet); `FormerOwnerReturnTracker` calls
  `noteFormerOwnerReturned` for followed mirrors whose local row moved away; `AppStore` gets internal accessors instead
  of loosened private state.
- `6b5c1c54e` the two-Mac mirror drill (W4 T6): `scripts/drills/mirror-drill.sh --owner <host> --mirror <host> --session
  <id> --tree /abs [--report out.md] [--assume-done] [--with-offline] [--with-archive] [--require-exempt-marker]`,
  `mirror_drill_report.py`, 17 parser tests.
- `d06747f598` `ClaudeTokenProxy`: never hand CFNetwork a clean EOF while aborting an upload. A pre-existing Darwin race
  found by the 1036 verification: `BoundPairUploadPump` closed the write end before the cancel landed, so the fake
  upstream saw a complete truncated 256 KiB upload. Now an aborted flag, no clean close while aborted, and a 3 s
  backstop close.

Verification:

- Linux, in a scratch container with TMPDIR on container-local disk: HydrangeaCoreTests 988, HydrangeaProtocolTests 700,
  HydrangeaMeshTests 432, HydrangeaConvergenceTests 220, HydrangeaNodeTests 1203, all green. check-convergence 553 PASS
  / 0 DRIFT (was 549; 4 new twin pairs); purity 180 hits / 8 UNCLASSIFIED; protocol-abi 545/545.
- Finding: the long-standing "Linux-as-root baselines" (14 `HydrangeaKeyCustodyTests`, about 106 Node, 77 Convergence)
  are a TMPDIR-on-virtiofs artifact. Every one passes with TMPDIR on the container's own disk, so the baselines no
  longer apply.
- Darwin (octopus, serial): root package 4559 tests / 425 suites green
  (`TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace` failed once under load and
  passes alone); hydrangea package 4921 tests / 528 suites green after the token-proxy fix; `HydrangeaPluginClaudeTests`
  129/129 six times in a row.

Process note: `Sources/NucleicCore/AppStore.swift` lost two concurrent worker edits during the wave (E's
`nodeRunnerPresenceSnapshotTimed` and T5's `hydrangeaOwnerBackupSource` extension), most likely to a whole-file write by
a sibling. Both were restored on the Darwin pass. Rule going forward: `AppStore.swift` gets one writer per wave.

B9 W4 status: T1 to T6 landed in code (this wave). Acceptance, the owner-run two-Mac drill, is still pending.

What to watch in the 1036 soak (both Macs on 1036):

- `nodeStart laps:` with `client.presenceSeed` near 0 and the `presenceSeedRead` / `presenceSeedWait` split, and no
  `presenceSeed=pending`.
- `gc window:` lines on atlas and a non-zero `gc pass` count while the host holds the lease.
- `compaction sweep:` CPU well under 1.2 cores, with `estimated=` growing while `judged=` shrinks.
- No 12-minute `laneFrame` cycle: `standby: grace extended` instead of set-asides during first resets, `laneResets`
  steady, `ended= refused=` small.
- `lane switch:` in place with `drifted=0` on both Macs, and no `reopened:` except `peer lacks canSwitchLaneRoles`
  against an older build.
- `closureMemoMissBy` / `strictHeadsMemoMissBy`: the dominant reason.
- `zoneReleasedBytes=` silent after three zeros.
- Still open: the usage walk over 40 s, and fds at 204 with 82 tree-watch ancestors.
- Unchanged: `shared-state: preference` still needs the owner to change a shared preference.
- The two-Mac drill (owner-run) is the W4 acceptance: adoption rate, `adoption failed (status...)` back-outs, `lane
  tombstone:` only for moved or superseded rows, and held backups visible in the Mesh Viewer.

Follow-ups (carry forward):

- Adopted trees stay locked read-only with no removal surface yet.
- A loaded `SessionController` could re-save a cleared `worktreePath`.
- T2's automatic hold trigger is in-process (`ranHere`), with the app's moved-away-row trigger as the durable path.
- In-place transfer adoption is tested for the mirror role only (the staged standby path is untested).
- `mirrorReport()` `treePath` still comes from the follow or record rather than the resolver.
- 2-3 NSThreads per git child (`GitRunner` single exit source).
- Tree-watch ancestor fds (about 72-82).
- Purpose ML model loading on first keystroke (preload when idle).
- GC pass times under load.
- `routineDeclineLog` and `stagedSession` dead code.
- Orphaned standby kept slots.
- S3 gate restore (due); S4 repo config.
- The redial ladder is still unobserved.
- Agent image rebuild for the inode cap.
- `TraceVMEndpointSecurityWiringTests` load flake.

**2026-11-09 Canary 1036 launch soak, 1037 slices (`d2f5c36ac`, `727766e79`, `dc5298c3a`, `fb890eda9`, `9831192db`,
`621ceb06e`).** What 1036 showed in its launch phase (both Macs on 1036, captured about five minutes after launch,
2026-11-08 17:04 local; a steady-state host capture at 3 h 57 m, with atlas unreachable then because the host's ssh
agent refused to sign), then what the two 1037 waves did about it (the first three commits answer the launch findings,
the last three the steady-state findings). The commits are on `nucleic/tidy-coral-lynx-jkxd`; dev gets them through
the owner's squash flow:

- Node start: pass on the laps. `nodeStart` 2,591 ms on the host (1035: 18,557) and 1,538 ms on atlas;
  `client.presenceSeed` 0 ms on both (1035: 15,700); mesh started 9,532 ms host / 3,202 ms atlas; durability started
  8,534 / 2,305 ms. Fail on two lines: the host printed `presenceSeed=pending` at the 5 s fallback (the seed had not
  landed about 7 s after spawn; atlas read 0 ms, wait 1 ms), and `startSyncServer phases: presence=2079 ms` was the 2 s
  publish bound expiring inside `startSyncServer` (fixed by 1037 B).
- Compaction sweep: pass for CPU, with zero compaction frames in the host sample (1035: about 1.2 cores). Host lines
  were `judged=16 compacted=0 declined=1 skipped=15`, then `declined=0 skipped=16`, then `declined=16 skipped=0` (16
  declines with no estimate and no real pass, consistent with ledger or size-floor hits); atlas `judged=6 declined=5
  skipped=1`. `estimated=` is still 0 (needs at least 8 samples across launches). Bookkeeping gap: plain skipped
  judgements were never re-offered until relaunch (31 of 48 host candidates) and the tally had no timing (1037 A).
- GC window and `gc pass`: not yet at T+5 min. The atlas 1035 baseline the window must fix: 59 `gc pass:
  project=39E59D6F outcome=skippedBusy busy=activityLease leaseHolder=HydrangeaSyncCoordinator.swift:876` from 02:16 to
  16:50, none completed, `leaseAgeMs` up to 11,469,242.
- Lanes: atlas re-attached every followed lane twice with `last=stall` between 17:06:57 and 17:07:48 while the host's
  connection was paused (`queuedBytes=28045486 connBacklogBytes=5670254 outboxesParked=2`) behind two 11.2 MB settled
  one-shot session lanes (owner serves once, at most 2 at once). The re-attaches came back as `attach=resume`, cursor
  kept. Session CAAF084B took a stale-cursor reset that atlas applied and then stopped as `stop-sent:unwanted` (11 MB
  wasted). 1035 baseline: about 14.8 stall re-attaches per hour per lane on atlas (1037 D). The 12-minute cycle is not
  yet judged at T+5 min (the bursts were catch-up only).
- Observability gap: the standby grace, lane switch, transfer, tombstone and backups-held lines went through
  `convergenceDidLog` = `print(line)` and never reached the unified log; `durability storage measured` reached only the
  in-memory diagnostics ring; the host footprint line was truncated by the unified log after `laneResets`
  (`strictHeadsMemoMissBy`, `footprintSplit`, `highWater`, `fdBreakdown` lost) (1037 A).
- Footprint: the log showed host threads 15-21 and fds 173-200, atlas 11-12 threads and 82-85 fds. Host `lsof` showed
  397 real descriptors (1035: 204), with 213 `transcript.jsonl` open for write across 211 sessions, opened in one batch
  of 162 after 17:08:12. Cause: the Workers panel hydrated one `SessionController` per worker row through
  `workerLockEvents`, the only `ensureController(prioritizing: false)` caller (pre-existing since 10-29, exposed by a
  supervisor lineage of about 160 workers; fixed by 1037 C). Open: the 82 tree-watch ancestor DIR fds are unchanged.
- Memo misses: pass. `closureMemoMissBy` host `[keyMiss=20,shardsUnverified=36]` (`shardsUnverified` dominant), atlas
  `[keyMiss=8,shardsUnverified=4]`; `strictHeadsMemoMissBy` host `[key=9,noEntry=15]`, atlas `[key=5,noEntry=13]`;
  `zoneReleasedBytes` only the first zero logged.
- Usage walk 39E59D6F: fail on the host at 68,721 ms (1035: 44.2 s) because it started at T+27 s inside the first
  durability pass (`launchWindowPrefixes` excluded `durability-pass` by the 1033 decision); atlas 26,209 ms (1037 A).
- CPU: host 148% at T+5 min. `runDurabilityProducerPass` 0.63 core, of which `HydrangeaShardStore.publishOne` 0.53
  (`commitMetadataTransaction` encode and fsync 531 samples, `openMetadataTransaction` heads and ledger decode 450);
  main thread CA/SwiftUI 0.45; projection fold 0.18; transcript serving to a peer 0.15; 35 `gitrunner.waitpid` threads
  (about 7 git spawns/s). Atlas 54% on 14 threads (usage walk 26 s, lane catch-up of about 94 frames of 1.5-2.8 MB,
  TREEWATCH 22,853 events, a 26 s converge-marker fence wait). `publishOne` is the 1037 E target.
- Errors: the host logged one `peer disconnected: atlas` at the atlas upgrade. Atlas 1035 logged `Main thread
  unresponsive for 1.2s` and `recovered after 13.5s hang` at 17:04:32-45 while connected to the 1036 host just before
  its own upgrade (report `hang-2026-11-09T01-04-32Z.txt` on atlas, not yet pulled). No relaunches. Pre-existing on
  atlas: `LOCKTRACE fence refused layer=chain-not-held project=3E0B091D` x29 per hour since 06:26.

What the 4 h steady state showed (host only; host `octopus`, Canary 1036, pid 87752, capture at 3 h 57 m, atlas
unreachable because the host's ssh agent refused to sign for the atlas key):

- Healthy: footprint flat at about 1.75 GB (RSS 0.95-3.6 GB with compression), fds plateaued at 388-438 (222
  transcript writers; the 1037 C fix is not in this build), threads 15-27, no relaunch. CPU 0.21 core at the capture
  (main thread 0.16 core in CA display and SwiftUI; producer pass and `publishOne` 0 against 0.63 core at launch).
  Closure memo 93% hit rate (misses per hour: `shardsUnverified` about 325, `keyMiss` about 82, `epochBumped` 11). One
  `activity_lease` exhausted at 17:26:45 (CAAF084B, `modelStreamOpen`) and resumed 48 s later. No usage walks after
  launch.
- Fail, the 12-minute cycle persisted: large `laneFrame` bursts to atlas every 12 min 02 s from launch (17:07:27 to
  20:57:24, drifting about 2 s per cycle), 31-41 frames over 1 MiB each, the first always 1,522,321 bytes. Session
  CAAF084B>291d146d re-attached each cycle as `attach=reset:first-attach` (sometimes a second `reset:stale-cursor`) and
  ended about 2 min later with `end=stop-by-follower`; its `ended=` count rose one per cycle (3 to 20). Estimated 50-100
  MB resent per cycle over awdl0. Mechanism, from code (1037 F): the owner's elector set atlas aside at
  `coverageGraceSeconds` 120 s and re-elected it `setAsideSeconds` 600 s later (720 s plus 2 s pass quantisation). The
  1036 G extension never fired because `servedResetProgress()` counted a reset as in flight only while `isResetting`
  (`pendingReset != nil`), which `LanePublisher` clears as soon as the last listing part is produced inside the attach,
  so the chunk fill carrying the bulk counted as silence. The follower saw `wanted == nil`, sent `stop-sent:unwanted`,
  and discard deleted its state and tree, hence first-attach again. The 1037 D hold covered mirrors only.
- Fail, main-thread hangs: 16 `Main thread recovered after 1.2-3.6s hang` lines at 20:01:10-20:04:48 and 4 more at
  20:26-20:28, with TREEWATCH events 130,134 to 269,596 (busy 0.77 to 9.29 s, maxCall 2982.7 ms) and 272,197 to
  353,830 over the same windows. Cause: a Linux build worker wrote scratch output into `hydrangea/.build` inside this
  watched worktree (`LANELIST ... could not open directory 'hydrangea/.build/w5/...'` at 19:58). The hang samples
  (`hang-2026-11-09T04-01-{10,13,20}Z.txt`) show the main thread in CoreAnimation gradient rendering (`ripc_DrawShading`,
  vImage) and SwiftUI `NSHostingView.layout` (`OrchestraHalo` `TimelineView`), with three cooperative threads saturated
  in `HydrangeaNodeLanes.flushDue` to `LaneCapturer.list` enumerate and the `hydrangea.gitrunner.spawn` queue in
  `posix_spawn`. `noteChanges` put every `.build` path into pending, so each served lane re-captured every second, and
  a 5-6k-path scope exceeded `maxPathspecChunks` (8) and fell back to a full unscoped `git ls-files`.
- GC costly: 49 `gc pass` lines, one round per hour. 39E59D6F at 17:15:02 `skippedBusy busy=activityLease
  leaseHolder=HydrangeaSnapshotter.swift:219 leaseAgeMs=541`, but only after decoding 284,800 manifests
  (`elapsedMs=164354`, `peakFootprintDeltaBytes=1,093,911,008`); later passes 96 s / 407 MB / freed 105 KB, 103 s / 604
  MB / 467 KB, 102 s / 897 MB / 103 KB, 37 s / 800 MB / 0. 5AE5DAAD 16-55 s, 250-390 MB, 22-85 KB. Total 681 s of GC in
  4 h. E4EF3E1D and F73E7191 always `skippedKeyMissing`. No `gc window:` on the host (expected on atlas).
- Compaction churn: 163 sweeps (36-50 per hour), every one `compacted=0 freedBytes=0`. `judged=16 declined=14-16`
  until 19:17, then every sweep `judged=16 skipped=16` from 19:19 (the ledger stopped growing at 19:19:39). Ledger
  analysis of 1,383 judgements: 1,291 `belowMinimum` (chains 60 B to 4.28 MB, none near the 8 MiB floor), 76 estimated
  and 15 real passes on 0.63-1.5 GB chains that each netted at most 0 bytes (for example `freed=2707809
  added=2707811`) because the base history shards are shared across sessions; the 1,045 skipped were candidates with no
  owned history head once the judgeable pool ran out. Verdict: nothing is compactable, the estimator is right, and the
  sweep had to stop churning (1037 H/I).
- Noise: `LOCKTRACE reconcile still-held session=CAAF084B` 2,023 lines (every 7 s); `managed-git: peer=...` 353 lines
  (once a minute, `lastSeal` changing each seal).
- Follow-ups seen: durability-pass footprint spikes to 3.2-3.6 GB at 18:21 and 19:01 (pass durations not logged);
  lanes and convergence timers doing `AppStore` work on the main thread (`serveTick` to `sessionWorktree` and
  `hydrangeaSessionLanes`, `refreshStandby` to `standbySessions`, 31 samples) and
  `SessionController.locateNativeTranscript` stat calls each tick (40 samples).

What landed (six commits, two waves):

- `d2f5c36ac` hydrangea storage (1037 A/E). Publication paths take the snapshot from the strict-heads memo when both
  fingerprints match and the memo holds the ledger; the writer-lane link check still runs, and GC, retirement, eviction
  and reconcile keep strict reads. `heads.json` is encoded incrementally from cached per-entry bytes, byte-identical.
  Counters `headsCommits`, `headsCoalesced`, `memoSnapshots`, `headsEntriesEncoded`, `headsEntriesReused`; the
  footprint summary ends with `headsCommits=N headsCoalesced=M snapshotMemoHits=K`. Three tests moved from the
  always-fresh-read contract to 0 decodes. Launch window: `durability-pass` holds `isLaunchWindowQuiet` only for the
  first 300 s after the registry is created (clock injected), the usage quiet cap goes 120 to 300 s, and each scheduled
  pass logs `usage walk: deferred <n> s for <tasks>` once. `durability storage measured in <n> ms (stale cleared)` is
  also logged (category gc). Cross-session commit coalescing is deliberately not built: the announce follows each
  advance, and deferring would need non-durable reads and holding the activity lease against GC.
- `727766e79` hydrangea lanes (1037 D). The owner defers a new first or stale-cursor reset while the peer's connection
  backlog exceeds `resetBacklogThreshold` 2 MiB (tree-only resets exempt) and resumes held resets one at a time per
  peer (30 s bound). Settled one-shots wait for the launch window and go one at a time while the owner delivers bulk;
  a mirror mid-reset when its group settles becomes the group's one-shot. A follower takes no stall strike while a
  sibling lane from the same owner delivered bulk, and `ownerBulkAt` is re-stamped after a bulk apply. An unwanted
  mirror with a reset in flight is kept up to 300 s while in the ledger, and every unwanted stop logs its reason.
  Lines: `lanes: deferred reset for <peer16>: connection backlog <n> B`, `lanes: resumed reset for <peer16> after
  backlog hold`, `lanes: deferred one-shot for <owner16>: launch window busy`, `lanes: deferred one-shot for
  <owner16>: owner delivering bulk, one at a time`, `lanes: stop <lane> unwanted: <reason>`, `lanes: keep <lane> for
  its reset in flight, though unwanted: <reason>`. Two bugs found by the Linux pass: an owner `end` landing during
  `attach()`'s await was overwritten by `attached = sent` (`mirrorEndedSinceAttach`), and the connection's control
  admission charged a lane frame's own outbox reservation twice, so a slow follower was closed as a slow consumer with
  `backlog 0 bytes` (`OutboundByteBudget` hand-off).
- `dc5298c3a` node and app (1037 B/C/A). The presence seed read and wait are recorded before the node-actor hop, and
  the hop is `client.presenceSeedHop`; a late line `presence seed landed: read= wait= hop= after=`; `startSyncServer`
  publishes with `publishPresenceNow(waitingForSeed: false)`; the cast store logs `presence seed read slow: sql=
  rows=` past 1 s. `workerLockEvents` never hydrates (a live controller, or a one-shot off-main `TranscriptReader`
  read); `ensureController` has a hydration budget of 4 background per minute with `controllers: hydrated <n> for
  <reason>` and `controllers: refused background hydration for <reason>: 4 a minute already hydrated`.
  `convergenceDidLog` now goes to `Logger(com.nucleic, convergence)` at notice. Footprint line: `laneResets` last,
  capped at 4 plus `+N more`, and a second line `process footprint lanes:` past 900 chars. Compaction sweep: skipped
  re-offered after 30 min, `elapsedMs=` in the tally, and `compaction sweep: deferred (<tasks>)` while the launch
  window is busy or a usage walk runs.
- `fb890eda9` hydrangea lanes (1037 F/G). `servedResetProgress` counts a reset in flight while `isResetting` or
  `resetOpSeq` is set, and counts outbox `sentBytes` growth as progress; `servedResetFacts` feeds the notices. The
  unwanted mid-reset hold now covers standby lanes (300 s, the ledger must name the owner), skipping lanes the owner
  already ended (`standbyEndedSinceAttach`) and lanes the per-peer bound left out. Lines: `standby: reset to <dev> for
  session <id> seen going out, last frame N s ago, N s into its grace`, the set-aside line carries `lane reset:` facts,
  and `lanes: stop <lane> unwanted: <reason> (kept N s for its reset in flight)`. `LaneCapturer` skips `.git`,
  `.build`, `node_modules`, `.swiftpm` and `DerivedData` and filters them from the scope; `noteChanges` drops them;
  `HydrangeaTreeWatchRegistry` drops such events before buffering and uses a 0.25 s flush window during a storm, with
  `treewatch: storm <n> events in <s> s, coalesced to <m> roots` (`stormThreshold` 2000, `stormQuiet` 2 s).
  `HydrangeaLaneMirrorTests.aParkedMirrorNeverDefersTheStandbysNativeFile` now settles before reading (a pre-existing
  race at HEAD).
- `9831192db` hydrangea storage (1037 H/I). The GC warm loop re-checks the lease (`gcWarmLeaseGrace` 2 s) and aborts
  with `skippedBusy abortedBusy=true abortedAt=warm` (`entry` or `postWarm` on other skips), keeping the decoded
  manifests for the retry. `HydrangeaGCProjectSchedule`: three low-yield passes (under 1 MiB freed; a peak over 512 MiB
  counts double) double the interval from 1 h to a 24 h cap; `reset:freed` (1 MiB or more) or `reset:growth` (over 10%
  manifests) returns it to hourly; `skippedKeyMissing` goes to 6 h with one notice (`reset:key`). Line `gc schedule:
  project=<8> interval=<n> min reason=<...>`; `HydrangeaGCProjectReport` gains optional `manifestCount` and
  `peakFootprintDeltaBytes`. `HydrangeaCompactionSweepPolicy` doubles the sweep interval from 1 to 60 min while nothing
  compacts and nothing new is learned, and resets on a compaction, new verdicts or a newly archived chat;
  `HydrangeaCompactionSweepReason` rides on every verdict, with `compaction sweep reasons: <reason>=<count> ...` per
  pass. It probes every 32nd statistical decline once a bucket has 16 zero-net samples. Lines `compaction sweep:
  backoff <n> min (nothing compacted in <k> sweeps)` and `compaction sweep: backoff reset to 1 min (<why>)`;
  HYDRANGEA_SHARDING.md section 6 updated.
- `621ceb06e` app (1037 I/J). Sweep policy wiring in `sweepCompactableSessionHistories`; `LOCKTRACE reconcile
  still-held` logs the first verdict and then at most once per 300 s per session, with `LOCKTRACE reconcile released
  session=<id> after <n> s`; the managed-git line is deduplicated on its state key without `lastSeal`.

Verification:

- Linux, in a scratch container with TMPDIR on a 24 GB ext4 loop image: touched suites 568/568, Protocol 703/703,
  Convergence 222/222, Mesh 432/432, Core 999/1001 (two `GitRunnerTimeoutTests` wall-clock bounds, pass alone). Node:
  the slow-follower soak passes 3/3 in full runs; 14-20 remaining per-run issues all pass alone and are wall-clock
  bounds or scheduling races under a 5-core, 3 GiB container (drill wall-clock, `NodeLanesL1` poll, lease P4/P9/P11,
  `LeaseByteStream`, staged-lane attach, refresh-after-max-age, `NodeServer` interactive open). check-convergence
  553/0; purity 180/8; protocol-abi 545/545.
- Finding: the scratch container's root disk (0.8 GB free) is below the mirror's 10 GiB floor and fails about 70
  mirror tests; TMPDIR on the ext4 loop image fixes it.
- Darwin (octopus, serial): root package 4565 tests green apart from the known
  `TraceVMEndpointSecurityWiringTests` load flake (passes alone, the second run in a row); hydrangea package 4949 tests
  / 531 suites green.
- Second wave, Linux (container, TMPDIR on a 24 GB ext4 loop image): touched Core 261/261, Convergence 41/41, Node
  232/232 across 15 suites; full Core 1015 (1 `GitRunnerTimeoutTests` wall-clock), Convergence 233, Node 1232 (14
  issues, all pass alone 3/3 and also fail at a clean HEAD in a full-module run: GitRunner, PeerDiscovery and drill
  wall-clock bounds, lease P4/P9/P11, NodeMirror interactive open, `NodeLanesStaging`, `ServeTickWorktreeCache`,
  `NodeLanesL1` poll deadlines), Mesh 432 (1 PeerDiscovery bound), Mirror 31, Protocol 703; check-convergence 553/0;
  purity 180/8; protocol-abi 545/545. Linux found and fixed one real bug in the new standby hold (it kept lanes the
  owner had ended or the per-peer bound had left out).
- Second wave, Darwin (octopus, serial): root 4565 green apart from the `TraceVMEndpointSecurityWiringTests` load flake
  (third run in a row, passes alone); hydrangea 4993 tests / 536 suites green.
- Not yet verified live: none of the second wave has run on a Mac; the watch list below is the check.

What to watch in the 1037 soak (both waves; both Macs on 1037):

- `startSyncServer phases: presence=` in the tens of ms, and no `presenceSeed=pending`; if the seed is slow, a
  `presence seed landed:` line whose read, wait and hop say which.
- `lanes: deferred reset` and `resumed reset` lines during launch catch-up, with atlas reattach counts near zero per
  hour (1035: about 14.8 per lane per hour), and no `stop-sent:unwanted` after an applied reset.
- `usage walk: deferred` at launch and the walk itself under 40 s.
- `compaction sweep:` with `elapsedMs` and skipped judgements re-offered after 30 min.
- `headsCommits= headsCoalesced= snapshotMemoHits=` on the footprint line, with `snapshotMemoHits` close to
  `headsCommits`, and `publishOne` well under 0.5 core in a T+5 min sample.
- `lsof` `transcript.jsonl` near 34 even with a large Workers panel open.
- The convergence lines now in the unified log (`standby:`, `lane switch:`, `lane transfer:`, `lane tombstone:`), and
  the footprint line no longer truncated.
- `gc window:` lines on atlas, and the atlas hang report `hang-2026-11-09T01-04-32Z.txt` still to pull.

Second wave, added for the steady-state findings:

- Owner: `standby: reset to <atlas> for session CAAF084B seen going out` within seconds of the attach and `standby:
  grace extended ... reset in flight` near 120 s, and no `standby: set aside <atlas>` (or one carrying `lane reset:`
  facts). CAAF084B `ended=` flat, one first-attach and then resumes, no 12 min 02 s cadence, no repeating 1,522,321
  byte frame.
- Atlas: no `lanes: stop session CAAF084B... unwanted` (a `lanes: keep ... for its reset in flight` instead if a pass
  names nobody); watch `stop-sent:switching` if atlas has mirrors on.
- `compaction sweep reasons:` naming the former skips (expect `noOwnedHead` or `notAdmitted`), then `backoff
  2/4/8/16/32/60 min` and about 8 sweep lines in 4 h instead of 163.
- `gc pass ... abortedAt=warm` stays cheap when a lease opens mid-pass; `gc schedule: ... interval=120 min
  reason=low-yield` for 39E59D6F and 5AE5DAAD, one `interval=360 min reason=key-missing` each for E4EF3E1D and
  F73E7191; GC time in 4 h well under 681 s.
- `LOCKTRACE reconcile still-held` about 12 per hour per held session, with a `released` line; managed-git silent at
  steady state.
- `treewatch: storm` at most once per build in a watched worktree, with no `Main thread recovered` lines.

Follow-ups (carry forward):

- Tree-watch ancestor DIR fds (82).
- 2-3 NSThreads per git child, and about 7 git spawns/s during the producer pass.
- Main-thread CA/SwiftUI at 0.45 core at launch.
- Purpose ML preload.
- `routineDeclineLog` and `stagedSession` dead code.
- Orphaned standby kept slots.
- S3 gate restore; S4 repo config.
- The redial ladder is still unobserved.
- `shared-state: preference` needs an owner preference change.
- The two-Mac drill (owner-run).
- A `lane busy` hint would need a `LaneFrame` wire field (design option recorded, not built).
- `TraceVMEndpointSecurityWiringTests` load flake.
- Atlas `LOCKTRACE` chain-not-held x29/h for 3E0B091D.
- `OrchestraHalo` `TimelineView` gradient rendering cost on the main thread in an active window (check the 1034
  `AmbientMotionGate`).
- The occasional `reset:stale-cursor sent=2` on CAAF084B (the live chat ring could not replay the cursor).
- Durability-pass footprint spikes (3.2-3.6 GB at 18:21 and 19:01) and unlogged pass durations.
- Lanes and convergence timers doing `AppStore` work on the main thread (`serveTick` to `sessionWorktree` and
  `hydrangeaSessionLanes`, `refreshStandby` to `standbySessions`), and `SessionController.locateNativeTranscript` stat
  calls each tick.
- A shard-set fingerprint in the compaction ledger, so one decline stands for every session sharing identical shards.
- GC decode cost itself is unchanged: the schedule is the mitigation, it is in memory and resets to hourly on relaunch.
- The Linux full-module load failures list (see Verification).
- The atlas ssh agent (1Password) must be unlocked on the host for the next two-Mac capture.

**2026-11-09 Canary 1037 launch soak, 1038 slices (`77a852a90`, `60e64492e`, `3135df9d1`, `61d373cd8`).** What 1037 showed in its
launch phase (both Macs on 1037: host pid 35331 launched 01:30:31 local, atlas pid 60032 launched 01:31:18; 3.5 minutes
of 1037 lines; atlas reachable again), what its 4 h steady state showed on the host, then what the 1038 slices did
about it. The commits are on
`nucleic/tidy-coral-lynx-jkxd`; dev gets them through the owner's squash flow:

- Pass, launch and lanes: `startSyncServer phases: presence=164 ms` (1036: 2,079); `nodeStart` 2,487 ms host / 1,538 ms
  atlas; mesh started 9,274 / 3,380 ms. The backlog hold worked: `lanes: deferred reset for 291d...: connection backlog
  3186891 B` then 8,538,881 B, six `resumed reset ... after backlog hold` lines, and `resets ... in 61s: resets=9
  lanes=6 ... deferred=4`. Atlas footprint lines carried no `laneResets` (0 stall re-attaches in 2.5 min; the 1036 tail
  had `reattach=28-38`). No `Main thread recovered` on 1037, no relaunches, `LOCKTRACE` still-held 0 and managed-git 1
  line per Mac.
- Pass, durability and CPU: `usage walk: deferred 9 s for durability-pass`; `compaction sweep: ... elapsedMs=24` and
  `compaction sweep: deferred (durability-pass)` / `(usage-walk project=39E59D6F)`; atlas `compaction sweep: backoff 2
  min (nothing compacted in 1 sweeps)`; `headsCommits=8 headsCoalesced=0 snapshotMemoHits=9`. `publishOne` 0.26 core at
  T+3:46 (1036: 0.53); `lsof` `transcript.jsonl` 17 (1036: 213); 84 host / 621 atlas convergence lines now in the
  unified log, among them `standby: reset to 291d... for session CAAF084B... seen going out, last frame 0 s ago, 40 s
  into its grace`.
- Fail, presence seed: the host printed `presenceSeed=pending` and then `presence seed landed: read=0 ms wait=17514 ms
  hop=0 ms after=17515 ms`. SQL took 0 ms and the hop 0 ms, so the 17.5 s was the detached task never starting while
  the launch durability pass saturated the cooperative pool (footprint `active=[durability-pass]` 01:30:50-01:31:00).
  Atlas read 0, wait 0, hop 0.
- Fail, standby flap in a new shape (2 minutes instead of 12): the reset was acked by about 01:32:30 (36 frames,
  59,326,455 B), then `01:33:36.056 standby: set aside 291d... for session CAAF084B... after 121 s without coverage
  (reset progress: stale, last frame 66 s ago; ...), held out 0 s; lane reset: none ...`, and on atlas `01:33:36.482
  lanes: stop session CAAF084B... unwanted: this host no longer stands by for it`. Atlas was re-elected 2 s later,
  attached first-attach again with the same 1.52 MB first frame, then `reset:stale-cursor ... seed=tree` and atlas
  `reset from the tree it holds; no listing travelled`. Root cause (1038 K): `HydrangeaStandbyCoverage.normalized` caps
  a presence card at 256 coverage entries sorted by session id. Atlas followed 7 lanes and 323 sessions (288 sharing
  the supervisor chat's lane), and 255 sharer ids plus four lane owners sort below CAAF084B, so its coverage was always
  cut from the card, and the owner's elector (which checks only lane owners) could never see it. The `worked ? 0 :
  setAsideSeconds` hold then produced a one-pass nil standby, which made the follower stop as unwanted and discard its
  cursor.
- Fail, host usage walk: still 61,426 ms for 39E59D6F (572,730 files, `peakFootprintDeltaBytes` 605,209,200), deferred
  only 9 s because the pass ended briefly; atlas 27,379 ms.
- Fail, compaction reasons: `compaction sweep reasons: other=15 ledgerHit=1`. `judgeDurabilityCompaction`'s `??
  .skipped` swallowed fence, claim and runtime refusals, and `elapsedMs=24` for 16 judgements means instant refusals, so
  the 1036 `skipped=16` were these and not `noOwnedHead`.
- Fail, footprint line: 1 of 3 host lines was truncated at `connBacklo<...>` because `highWaterBy=` named two tasks
  (the others were 998 and 1000 chars), and the `laneResets` cap by weight hid the live lane behind sticky launch
  refusals.
- Atlas noise: 604 of 694 atlas lines were `lanes: session X shares CAAF084B's lane for tidy-coral-lynx-jkxd` (288 per
  standby flip), and 4 `treewatch: storm` lines in 106 s came from atlas's own lane applies (`13365 events in 18.6 s
  -> 783 roots`).
- CPU, host at T+3:46: 0.73 core. `captureProjectContent` 0.30 (`publishOne` 0.26, of which `persistRetentionLedger` 279
  samples re-encoding `retention-roots.json` on every worktree head commit and `persistHeads` 158 samples with 145
  cold-cache per-entry encodes); main thread 0.25 (SwiftUI/CA); serving atlas 0.09; 47 `gitrunner.waitpid` threads
  (about 9.4 git spawns/s).
- Relaunch side effects: the atlas update dropped staged lanes (`removed session .../staged lane from an earlier run`),
  which forced first-attach resets; a 2,765,769 B `sessionList` frame is sent on each connect; the redial ladder was
  seen once (`dial failed via lan ... timed out [attempt 1]` then `reconnected after 1 attempts`). Atlas 1036 hung 14.4
  s on its way out (`hang-2026-11-09T09-31-02Z.txt`), not yet pulled with `hang-2026-11-09T01-04-32Z.txt`.

What the 4 h steady state showed (host only; host pid 35331, 3 h 57 m, 7,690 lines; atlas unreachable again because the
host's ssh agent refused to sign):

- Fail, standby cap bug quantified: 115 `standby: set aside 291d... for session CAAF084B` lines spaced 122-124 s apart
  for the whole window, 116 `reset to ... seen going out`, and 276 `now stands by on 291d...` / 267 `on no host`
  pairs. About 4.76k laneFrames of 1.5-2.8 MB (119 logged, 4,644 suppressed), an average of 58.2 MB sent per attempt,
  about 6.7 GB in 4 h (about 1.7 GB/h, 0.47 MB/s over awdl0). CAAF084B `ended=` rose one per 2 minutes (10 at 01:54 to
  114 at 05:14). `queuedBytes` median 5.3 MB, peak 20 MB; outbox peak 11.7 MB; `connBacklog` 9.9 MB; paused peaked at
  1, shed 0; 0 `grace extended`. The fix is the committed 1038 K (`77a852a90`), not in this build. The other lanes
  (0DF65D06, 20BA640D, 2A4FA751) stayed `refused=2 end=refused:notDesignated:standby attach=resume`;
  `peer disconnected: atlas` at 01:31:17 (the atlas upgrade) was the only disconnect.
- Pass on schedule, warn on cost, GC: 30 completed, 2 skippedBusy (`abortedAt=warm`, one after 85 s of warm decode with
  `leaseHolder=HydrangeaSnapshotter.swift:692 leaseAgeMs=2010`), 2 skippedKeyMissing; 519 s of GC in total (1036: 681
  s). `gc schedule: ... interval=120 min reason=low-yield` for 39E59D6F after its third completed pass (02:45) and for
  5AE5DAAD (03:40), small projects at 03:38; `interval=360 min reason=key-missing` once each for E4EF3E1D and
  F73E7191. 39E59D6F passes took 90 / 93 / 99 s with 530-647 MB peak, freeing 36 KB / 103 KB / 1 KB, and the 04:45
  pass rebuilt `refs=389k graphBytes=92MB` with `decoded=1` to free 1 KB. Fixed by 1038 Q below.
- Warn, compaction: 131 sweeps (1036: 163), all compacted=0, elapsed total 41 s (max 5.85 s). Reasons were
  `ledgerHit=16` early, then `noOwnedHead=16` from 03:37 with `noCustodyKey=6` blips and `other=15` once at launch.
  Deferred lines: 16 transcript-fetch, 7 durability-gc, 1 each durability-pass, usage-walk and lane-capture. Backoff
  was 2 min only at 04:07, then 4 at 04:09, 8 at 04:13, 16 at 04:21, 32 at 04:37 and 60 at 05:10, because every first
  look at an already-judged chat counted as new work. Fixed by 1038 P below.
- Pass, footprint: fds 153-242 (median 198; 1036: 388-438), lsof 270 lines with 25 `transcript.jsonl` (1036: 222),
  threads 13-40, footprint flat at about 1.5 GB hourly means (max 2.24 GB), RSS 1.05-3.47 GB swinging above footprint
  with no trend. 197 of 237 `process footprint:` lines were truncated inside the highWater section at the 1,100-char
  cap (fixed by the 1038 M three-line split). `headsCommits` went 2 to 1202 with `snapshotMemoHits` equal on every
  line and `headsCoalesced=0` throughout (coalescing never fires in production: informational). Closure memo hit rate
  88% at the end with misses `keyMiss=606 epochBumped=33 shardsUnverified=2606`; `strictHeadsMemoMissBy`
  `[dropped:manifestRemoved=4,key=9,noEntry=16]` static; one malloc relief line (zero); usage walks only at launch.
- Noise: `LOCKTRACE` still-held 37 (about 9/h, all CAAF084B), released 0; managed-git 1 real line; `lanes: ... shares`
  0. `treewatch: storm` 6 lines (02:32:51 5,070 events; 02:35:04 81,089 in 119.7 s; 02:36:10; 02:38:14; 02:53:57;
  04:55:39 79,902 in 176.3 s) coincide with the supervisor's own Darwin builds in this watched worktree (swift build at
  02:33, the hydrangea build completing 04:55) and with two hang bursts: 12 `Main thread recovered after 1.2-2.9s
  hang` at 02:33:49-02:37:26 and 9 at 04:53:13-04:54:53 (6 samples `hang-2026-11-09T10-33-*Z.txt` on the host, not
  analysed). The main-thread cause under a saturating compiler is CPU contention rather than lane code (the 1037
  build already excludes `.build` from captures). `control socket connection accepted` about 14/min (agent CLIs),
  `ui-counters` 6/min by design.
- Errors: one `activity_lease exhausted` (01:49:11, CAAF084B, resumed 29 s later), one fd `pressure_relieve open=62284
  max=245760 percent=25 vm_process_fds=52440`, 3 policy SIGKILLs of agent shells, no F lines, no relaunch.
- CPU at capture: 0.26 core (1036: 0.21). Main thread 0.17 (SwiftUI AttributeGraph about 190 samples, CoreGraphics
  shading 26, `virtualizedTranscript` 12, `foldHydrangeaNode` 10); `serveHydrangeaManifestFetch` 76 (shard serving to
  atlas, 1036: 35); `reconcileMeshDuringDarkWake` 21; `serveTick` 21; `reconcileLocks` 11; `StatusFeedFetcher`
  parse and regex about 50. `publishOne`, `persistRetentionLedger` and git spawns were absent (0 `gitrunner.waitpid`),
  so L/M/N/O held.

What landed (four commits):

- `77a852a90` hydrangea standby (1038 K). `HydrangeaStandbyRegistry.next` ranks coverage entries before the 256 cap
  (elected lane owners, then pinned own-lane sessions, then sharers, id order within each), and logs `standby: coverage
  card capped at 256, dropped <n> sharers` once per change. The elector waits `coverageSettleSeconds` 120 after an
  acked reset (`resetAcked` input, fed by `servedResetAcks`) and logs `standby: awaiting coverage from <peer> for
  session <id>: its reset was acked N s ago ...`. The set-aside hold is `setAsideSeconds` for every peer (`worked ? 0`
  removed). `keepingWithoutAlternative` keeps a worked peer named when nobody else could stand by (`standby: keeping
  <peer> ... (no alternative)`, at most every 600 s, counters `keepsWithoutAlternative` and `keptWithoutCoverage`). The
  follower holds a complete replica for 300 s even when unwanted (`lanes: keep session <id> for its complete replica,
  though unwanted: <reason>`), but not a session that now shares another lane or that the owner ended. Coverage lines:
  `standby: covering session <id> gen=<n>` and `standby: not covering session <id>: <reason>`.
- `60e64492e` hydrangea (1038 L/M/N/O). The presence seed is kicked synchronously on the store's reader queue
  (`runnerPresenceSnapshotOnReaderQueue`, GRDB `asyncRead`, one-shot `AsyncStream` hand-off) so it no longer waits for
  the cooperative pool; laps keys `client.presenceSeedSchedule` and `client.presenceSeedAcquire` were added, and the
  late line is `presence seed landed: schedule= acquire= read= wait= hop= after=`. The retention-ledger encode is
  incremental and byte-identical, with a `ledgerWrites` counter. `HydrangeaQueueDiagnostics` keeps 12 `laneResets`
  activity-first. Usage walk pacing: a large project does not start before launch age 600 s, waits for a quiet window
  and no lane apply, and is capped at 1800 s; it walks in 5,000-entry chunks at utility QoS and pauses during a
  durability pass or lane apply (120 s cap); the line carries `deferredMs= pausedMs= chunks=`. Compaction refusals are
  tagged `fenceHeld`, `claimHeld` and `notAdmitted`. `lanes: <n> sessions share <owner>'s lane for <worktree> (<ids>,
  +N more)` logs once per lane. `LaneReplica` announces its reset writes and `HydrangeaTreeWatchRegistry.expectSelfWrites`
  drops them for 120 s. Linux found one real bug in the new hold (a standby lane whose session now shares another lane
  was kept); the guard was added.
- `3135df9d1` app and drill (1038 L/M). `ProcessFootprintReporter` always emits `process footprint:` (core), `process
  footprint detail:` (memo, heads, ledger, `fdBreakdown`, `footprintSplit`) and `process footprint lanes:` when a lane
  reset exists, each under 900 chars by folding list fields; `laneResets` are ordered by recency and launch refusals
  drop after 10 min. `AppStore.nodeRunnerPresenceSnapshotOnReaderQueue` wires the reader-queue read. The mirror drill
  parses the lanes line and greps all three.
- `61d373cd8` hydrangea and app (1038 P/Q). The GC entry fingerprint (mode and floors, project key digest, `heads.json`
  and `retention-roots.json` identity, `manifests/` and `objects/` fan-out directory identities, earliest
  coming-of-age time) gives `outcome=skippedUnchanged elapsedMs=0 abortedAt=entry` when nothing changed since the last
  clean completed or report-only pass (no mark within a 2 s settle window, nothing freed). The skip is neutral to the
  schedule (`gcUnchangedSkips`), leaves the lease untouched and does not invalidate the closure memo. Compaction new
  work is now new-information verdicts (a first look counts only when its verdict is new), deletions, and retirements
  not seen by the previous sweep, with lines `compaction sweep: backoff reset to 1 min (new work: newInfo=
  firstLooksNew= deletions= retirements=)`, `compaction sweep: holding 1 min (...)` at most every 10 min, and `backoff
  reset to 1 min (new candidate: archived <old> -> <new>)`. GC test fixtures opt out of the skip. Darwin's Swift 6
  region isolation rejected a mutable capture in `agedCandidate` that Linux accepted; it is now pure and loops instead
  of `compactMap`. Tests: `HydrangeaGCUnchangedSkipTests` (11), `HydrangeaGCScheduleTests` (+3),
  `HydrangeaCompactionSweepPolicyTests` (+4).

Verification:

- Linux (`swift:6.3-noble` container, 16 GB ext4 loop image under the shared `.git` mount, because scratch containers
  have an 8 GB root disk): touched Node suites 266/266 after the fix, Core and Convergence touched 230/230; full Core
  1027 (1 GitRunner wall-clock), Convergence 236, Continuity 33, Mirror 31, Mesh 432 (1 `SyncHostBudgetSoak`, passes
  alone 3/3, not previously on the load list), Node 1244 (20 issues, all pass alone: drill wall-clock x13, `LeaseP4`,
  `NodeLanesStaging`, `NodeLanesL1` x2, `ServeTickWorktreeCache` 8/9 alone, `LeaseP5` x2 new to the list), Protocol 703;
  check-convergence 553/0; purity 180/8; protocol-abi 545/545.
- Darwin (octopus, serial): root 4566 green apart from the `TraceVMEndpointSecurityWiringTests` load flake (fourth run
  in a row); hydrangea 5020 tests / 538 suites green. The hydrangea Darwin build took 7,404 s this time (82-560 s on
  the previous four runs) while the 1037 Canary was running on the same Mac; the cause was not investigated.
- P/Q, Linux (same image): targeted 347/347, Core 1043/1043 final, Convergence 236/236, Node 1247 with 17 load-list
  issues (all pass alone 3/3), check-convergence 553/0, purity 180/8, protocol-abi 545/545. One new load-list item,
  `aSuccessfulStreamDoesNotWaitForAnOrphanedGrandchild` (GitRunner). Darwin: hydrangea 5039 tests / 539 suites green
  after the isolation fix (an earlier run against stale binaries is void); root 4566 green, including the trace-ingest
  test this time.
- Not yet verified live: none of the 1038 slices has run on a Mac; the watch list below is the check.

What to watch in the 1038 soak (both Macs on 1038):

- Atlas: `standby: coverage card capped at 256, dropped <n> sharers` once (expect about 67), and `standby: covering
  session CAAF084B... gen=<n>` within seconds of the ack. No `lanes: stop session CAAF084B... unwanted: this host no
  longer stands by for it`.
- Host: `standby: awaiting coverage` at most once, no `standby: set aside` and no `standby: keeping`, `resets begun 1`,
  CAAF084B `ended=` flat, no repeating 1,522,321 byte frame, and no 2-minute or 12-minute cadence.
- `presence seed landed:` absent, or with `schedule` and `acquire` near 0 while `active=[durability-pass]`.
- Host usage walk for 39E59D6F after T+10 min with `deferredMs` of at least about 600,000, elapsed minus paused under
  40 s, and peak well under 605 MB.
- `compaction sweep reasons:` without `other` dominating (`fenceHeld`, `claimHeld` and `notAdmitted` should name the
  1036 skips), host backoff 2/4/8/16/32/60 min and about 8 sweeps in 4 h.
- `gc pass ... abortedAt=` and `gc schedule:` lines (not yet seen on 1037 at 3.5 min).
- Three footprint lines each under 900 chars with the live lane first on the lanes line, and `ledgerWrites=` growing
  only with worktree or retention advances.
- At most one `lanes: <n> sessions share` line per lane per flip, and no `treewatch: storm` on atlas during resets.
- `publishOne` under 0.2 core at T+5 min with `persistRetentionLedger` small.
- Open 1037 items: `LOCKTRACE` episodes (37 still-held lines, all CAAF084B, on the 4 h soak), managed-git silence, git
  spawns/s. Pull the two atlas hang reports.
- GC (1038 Q): `gc pass ... outcome=skippedUnchanged elapsedMs=0` for 39E59D6F after its first full pass unless
  something changed, total GC seconds well under 519 in 4 h, and peak footprint deltas near 0 on skipped passes.
- Compaction (1038 P): backoff beginning within the first few sweeps after the launch catch-up, `compaction sweep:
  holding 1 min (...)` lines naming the term when it does not, and `other` absent from the reasons line.
- Standby cap (1038 K): zero `standby: set aside 291d...` lines on the host, and `coverage card capped at 256, dropped
  <n>` once on atlas.
- Three footprint lines untruncated (1037: 197 of 237 host lines cut inside the highWater section).
- `headsCoalesced` may stay 0 (informational).
- Hang bursts only during builds in a watched worktree, with `treewatch: storm` naming them.

Follow-ups (carry forward, in addition to the 1037 list above):

- The 2,765,769 B `sessionList` frame sent on each connect.
- Staged lanes dropped on upgrade, forcing first-attach resets.
- The `reset:stale-cursor sent=2` on a live chat whose ring cannot replay the cursor.
- 47 `gitrunner.waitpid` threads (about 9.4 git spawns/s) during the producer pass.
- The 2-hour hydrangea Darwin build on a Mac running Canary.
- The presence publication 2 s debounce timer that restarts on every caller (5 callers).
- `SyncHostBudgetSoak` and `LeaseP5` added to the Linux full-module load list.
- The `readdir`/`fstatat` usage walk rewrite if the peak stays high.
- Persisting the last walk duration in the usage account.
- RSS swings 1-3.5 GB above the flat 1.5 GB footprint with no trend; shard reads via `Data(contentsOf:)` in manifest
  serving are the likely mmap source.
- `serveHydrangeaManifestFetch` share doubled (76 samples, 1036: 35): what fetches manifests continuously from the host
  is not known.
- `StatusFeedFetcher` regex and parse cost at idle (about 50 samples).
- The 6 host hang samples from the build bursts (`hang-2026-11-09T10-33-*Z.txt`) are not analysed.
- The atlas ssh agent (host 1Password agent) refuses to sign intermittently, which blocks two-Mac captures.
- `headsCoalesced` is informational only: it stayed 0 while `headsCommits` went 2 to 1202, because there is no
  cross-session coalescing by design.

**2026-11-09 Canary 1039 soak, 1040 slices, Track T T0 (`334c021ff`, `165e27b1d`, `c159b0e91`, `329882d98`, `76d28513e`).**
What 1039 showed in its first 76 minutes on both Macs (host pid 25269 launched 15:38:22 local, atlas pid 86128 launched
15:38:50; build 1038 was never installed, so 1039 is the first build with the whole 1038 wave (correction 2026-11-10: 'never installed' holds for the host, octopus, at most; atlas ran build 1038 from about 15:02 to 15:38 PST, so 1039 is still the first build both Macs ran with the whole 1038 wave); an earlier launch of the same
build ran 15:02-15:38 on both Macs with the same standby pattern; correction 2026-11-10: the atlas hang report
`hang-2026-11-09T23-38-44Z.txt` names `0.10.20 (1038)` for the 15:02:37 launch, so atlas did run build 1038 from about 15:02 to
15:38, and 1038 and 1039 share marketing version 0.10.20), what its 3.5 h steady state showed on the host, then what
the 1040 slices and Track T's first wave did about it. The commits are on `nucleic/tidy-coral-lynx-jkxd`; dev gets them
through the owner's squash flow:

- Pass, lanes and traffic: the chat lane flap is gone. CAAF084B attached once (`15:39:31.311 ...
  outcome=reset:first-attach`), `ended=0`, large laneFrames only between 15:38:56 and 15:40:57 (76 frames), none for the next
  75 minutes, 0 `on no host`, and atlas logged 0 `unwanted` stops. Atlas logged `standby: coverage card capped at 256,
  dropped 9 sharers` once and `standby: covering session CAAF084B... gen=1` at 15:40:50. Queued bytes were back to 0 after
  the first four minutes. Atlas logged `lanes: 288 sessions share CAAF084B...` and `28 sessions share 0DF65D06...` once
  each.
- Pass, launch and durability: `startSyncServer phases: presence=45 ms` host / 10 ms atlas (1037: 164 ms); `nodeStart` 2,711
  / 1,571 ms; mesh started 9,714 / 3,047 ms. The usage walk was deferred (`deferred 527 s for large-project-window`, started
  at T+10:07) and its footprint peak was 1.2 MB instead of 605 MB. The host's compaction backoff began from the first sweep
  (6 sweeps in 76 min, 2/4/8/16/32/60 min) with reasons `ledgerHit=16` and no `other`; atlas reached 60 min by 16:42 with
  `ledgerHit=5 fenceHeld=1`. GC of small projects ended `skippedUnchanged` in 0-50 ms (8 on the host, 3 on atlas). The three
  footprint line shapes peaked at 665 / 557 / 489 characters, none truncated. `publishOne`, `persistRetentionLedger` and git
  spawns were absent from the T+76 min CPU sample (0.19 core in total). No hangs, no relaunch, no `CPU sustained` on the 1039
  pids in that window.
- Fail, coverage still not seen by the host: 36 `standby: set aside 291d... for session CAAF084B` lines in 76 minutes, one
  every 120-127 s, each `...; coverage never published within 120 s of the reset ack), held out 600 s`, overridden by 8
  `standby: keeping 291d... despite its set-aside (no alternative); named 4448 s without coverage, 35 set-asides
  overridden`. Cause (1040 A): `HydrangeaNodeLanes.laneCoverage` ended with `HydrangeaStandbyCoverage.normalized`, which
  sorts by session id and cuts at 256 before `HydrangeaStandbyRegistry.next` ranks lane owners ahead of sharers. Atlas held
  324 entries once the chat lane's 288 sharers were covered, the id-sorted cut dropped the top 68 including the chat's lane
  owner (id prefix `0xCA`), and the registry's `dropped 9 sharers` counted only what it had carried over. The 1038 registry
  tests fed the registry directly and never exercised the cut.
- Fail, presence seed: `15:38:49.524 presence seed landed: schedule=0 ms acquire=17375 ms read=0 ms wait=17375 ms hop=1 ms
  after=17376 ms` (1037: 17,514 ms; both land at launch + 27 s). The 1038 hand-off removed the schedule wait, and `acquire`
  shows where the time went. Cause (1040 C): GRDB's async `DatabasePool.read` acquires and releases its reader across hops
  onto the Swift cooperative pool, so while the launch durability pass saturates that pool every in-flight read keeps its
  reader after its SQL finished, and five of them exhaust the reader pool. The launch reads include `loadAllSessions` about
  ten times, `allActiveTransfers`, `castTips` and `resuscitationCandidates`, all decoding inside the read closure.
- Fail, atlas GC never completes for 39E59D6F: 38 `skippedBusy abortedBusy=true ... leaseHolder=
  HydrangeaProjectMaterialization.swift:1108 leaseAgeMs=2000 ... abortedAt=warm` (8-17 s each, peaks to 537 MB), four `gc
  window: project=39E59D6F yielded 300028 ms, pass outcome=timedOut`, 417 s of GC in 76 minutes and nothing collected. The
  standby's converge-follow takes the activity lease about every 2.5 minutes, and each attempt re-listed 275,190 paths and
  re-stat'ed every cached manifest before decoding anything new. The host had three warm aborts (51.5 s at 530 MB, 28 s, 31 s)
  and then one completed pass of 108 s at 634 MB.
- Fail, usage walk slower: host 94,377 ms elapsed with 23,000 ms paused (71.4 s active; 1037: 61.4 s), atlas 45,394 ms (39.4
  s active; 1037: 27.4 s), `chunks=515` (one per fan-out directory). The pacing made the walk gentler on the system and
  longer on the clock.
- Fail, relaunch: atlas removed all eight standby lane states at its first pass (`removed session <id>'s staged lane from an
  earlier run` four times and `... lane from an earlier run` four times), forcing about 75 MB of first-attach resets. Its
  previous process hung 5.2 s on exit (`hang-2026-11-09T23-38-44Z.txt`; 2026-11-10: this is a Sparkle authorization wait during the
update, not an exit hang, see '2026-11-10 atlas capture with a dedicated key (Canary 1040)'). Two atlas tree-watch storms followed during the
  resets (`8829 events in 24.6 s`, `15750 events in 48.1 s`), and the 2,785,323 byte `sessionList` frame was sent twice.
- Other: the host CPU sample's top item was `AppStore.refreshSystemsSnapshots` at 106 of 486 samples (a store snapshot over
  389k refs; pane visibility during the capture is unknown). Atlas logged `LOCKTRACE fence refused layer=chain-not-held
  project=3E0B091D` 29 times at 15:39 and 29 times at 16:39. The atlas hang reports cannot be read from the host login
  because the app on atlas runs as user `services` (`Permission denied` for `/Users/services/Library/Application
  Support/Nucleic/hang-reports`). Since 2026-11-10 captures sign in as `services@atlas`, and the three reports were pulled that day. Correction 2026-11-10: the ten atlas hang reports (builds 1030 to 1039) are Sparkle authorization waits on the main queue at update install, not exit hangs (see '2026-11-10 atlas capture with a dedicated key (Canary 1040)').

What the 3.5 h steady state showed (host only; host pid 25269 from 15:38:22 to the capture at 19:08:48, 3 h 31 m, 7,007
lines of which 3,061 are `CMDTRACE` echoes of this supervisor's own shell commands; the atlas capture failed again because
the host's ssh agent refused to sign, `sign_and_send_pubkey: signing failed for ED25519`; correction 2026-11-10: the agent did not refuse, each sign request waited 60 s and then failed, see '2026-11-10 atlas capture with a dedicated key (Canary 1040)'):

- Fail, standby cause still live but its cost gone: 102 `standby: set aside 291d... for session CAAF084B` lines from 15:43:20
  to 19:08:04, spaced 113-156 s (median 120.9 s, 10th to 90th percentile 120.1-121.8 s, one gap of 155.9 s), about one per 2
  minutes as expected. All 102 carry `coverage never published within 120 s of the reset ack`, `held out 600 s` and `resets
  begun 2`, and the count of resets begun never moved, so the 1038 hold and keep rules stop the set-aside from becoming a
  stand-by flip. 21 `standby: keeping 291d... despite its set-aside (no alternative)` lines followed about every 10 minutes
  (15:43:20, then 15:53:21 to 19:03:42; the first at 242 s without coverage, the last `named 12264 s without coverage, 99
  set-asides overridden`). Nothing on the host names the card the peer sent, which is what 1040 A adds.
- Pass, traffic: the 1037 flap cost (1.7 GB/h) did not return. Large frames after 15:41 were one laneFrame of 1,741,919 bytes at
  16:56:26, 32 seconds after session 8CDD0BDB first stood by on the host (16:55:54), so most likely that new session's first
  attach (the log line names no lane); a second new session (57418EA9, 17:10:03) produced none. Over the whole window the
  `large frame` lines are 2 `sessionList` (2,785,323 bytes, at connect) and 4 `laneFrame` (two of them with 44 and 29 more
  suppressed at 15:39-15:41). CAAF084B `ended=0` and `sent=2 refused=2 end=refused:notDesignated:standby attach=resume` at the
  last `process footprint lanes:` line. Queued bytes peaked at 2.3 MB and the connection backlog at 1.2 MB (1037: 20 MB and
  9.9 MB). 0 `unwanted`. 10 `on no host` lines, none for CAAF084B: they are sessions that were archived (17:10:09, 17:32:59
  to 17:34:15, 18:12:19 to 18:12:38), matching the three `compaction sweep: backoff reset` lines below. 8 `attach ...
  first-attach` lines, all 15:39:23-15:40:59, and 0 `lanes: <n> sessions share` lines after launch.
- Warn, GC: 46 `gc pass` lines: 13 `completed`, 25 `skippedUnchanged` (0-80 ms for the small projects, 89 ms with a 1.6 MB
  delta for 39E59D6F at 16:55:20), 6 `skippedBusy`, 2 `skippedKeyMissing`. Total elapsed 559.8 s (1037: 519 s for 4 h). For
  39E59D6F, in order:
  - 15:47:16 `skippedBusy` `abortedAt=warm` (`HydrangeaSnapshotter.swift:692`, `leaseAgeMs=2000`), decoded 135,419, 51,539 ms,
    peak delta 529,858,896.
  - 15:49:28 `skippedBusy` warm, decoded 24,263, 28,053 ms, peak 45,514,776.
  - 15:51:33 `skippedBusy` warm, decoded 17,324, 31,399 ms, peak 28,229,656.
  - 15:56:55 `completed`, manifests 291,441, decoded 114,435, `refs=389681 graphBytes=99015660`, 108,389 ms, peak 633,766,272.
  - 16:55:20 `skippedUnchanged`, decoded 0, 89 ms, `abortedAt=entry`, peak 1,589,248.
  - 17:57:27 `skippedBusy` `abortedAt=postWarm` (`leaseAgeMs=1264`), decoded 739, 121,940 ms, peak 311,377,968, then a second
    `skippedBusy` `abortedAt=entry` 83 ms later (manifests=0).
  - 18:01:16 `completed manifests=292182 decoded=2 ... bytesFreed=0 peakFootprintDeltaBytes=917766144 elapsedMs=100107`. It
    is not `skippedUnchanged` because the project keeps changing (manifests 291,441 to 292,182), and the completing tail
    still lists everything at a peak of about 0.9 GB. No further 39E59D6F pass by 19:08 (interval 120 min).
  Other projects: 5AE5DAAD completed at 15:49:52 (23.8 s, freed 50,524 B), 16:49:58 (20.9 s, peak 478 MB, decoded 310, freed
  92,875 B) and 17:50:12 (24.9 s, peak 474 MB, decoded 288, freed 81,730 B), with one `skippedBusy` `abortedAt=postWarm` at
  15:47:48 (31.9 s); B2A98674 12.1 s once; the rest sub-3 s. `gc schedule:` lines: `interval=360 min reason=key-missing` for
  E4EF3E1D and F73E7191 (15:48:38 and 15:48:49), `interval=120 min reason=low-yield` for 5AE5DAAD (17:50:12) and 39E59D6F
  (18:01:16). No `gc window` or `could not get` lines (this build has neither the join nor the hourly notice).
- Warn, compaction: 25 sweeps in 3.5 h (`judged=16 compacted=0` each; elapsed 229-986 ms except 8,449 ms at 17:49:56) and 4
  `deferred` lines, against 131 on 1037 over 4 h. The backoff progression was 2/4/8/16/32/60 min from the first sweep (15:39:53
  to 16:45:14), then three resets: 17:10:23 `backoff reset to 1 min (new candidate: archived 2238 -> 2239)`, 17:33:38 `(new
  candidate: archived 2239 -> 2244)` and 18:12:19 `(new candidate: archived 2245 -> 2246)`. Each was followed at once by
  `holding 1 min (newInfo=1 firstLooksNew=1 deletions=0 retirements=0 untouched=0)` (`newInfo=5 firstLooksNew=5` the second
  time) and a fresh 2/4/8/16 climb (32 in the first and third episode, the third ending with `backoff 32 min` at 18:44:48,
  so the 19:16 sweep was still pending at capture). Reasons across all sweeps: `ledgerHit=360`, `noOwnedHead=20`,
  `noCustodyKey=10`, never `other`, `fenceHeld`, `claimHeld` or `notAdmitted`. Each archived session restarts the climb, which
  is the intended trigger.
- Pass, footprint lines: 210 lines of each of the three shapes, longest 665 / 561 / 489 characters (after the logger prefix),
  none truncated. Last `headsCommits=1290 headsCoalesced=0 snapshotMemoHits=1291 ledgerWrites=947`.
- Pass on counts, warn on peaks: fds 156-249 (median 206), threads 12-42. Footprint 1.22-3.30 GB with hourly means 1.56, 1.46,
  1.85, 1.87 and 1.75 GB; RSS 0.94-3.29 GB (1.48 GB at the capture). Footprint stepped up with the GC passes (2.3-2.7 GB from
  17:50 to 18:00 around the 5AE5DAAD and 39E59D6F passes, 3.30 GB at 18:01-18:03 after the completing 39E59D6F pass, 2.98 GB
  at 18:04-18:06) and fell to 1.75 GB at 18:07. 7 of 210 samples were above 2.5 GB.
- Warn, hangs: 14 `Main thread recovered after 1.3-3.0s hang` lines (18:07:25, 18:07:42, 18:07:48, 18:08:13, 18:08:19,
  18:08:20, then 18:09:00 to 18:09:25 eight more) and 3 samples (`hang-2026-11-10T02-07-{25,41,48}Z.txt`, not analysed). All 14
  fall in the first Darwin build window (about 18:06-18:12). `treewatch: storm` has 7 lines: 18:06:25 (5,471 events in 5.6 s),
  18:06:45, 18:08:42 (81,825 in 114.2 s, 17 roots), 18:09:47, 18:12:00 (7,866 in 99.8 s), 18:28:36 and 18:32:16 (86,662 in
  204.5 s). The five before 18:13 coincide with the first window; the storms at 18:28 and 18:32 (the 18:28-19:04 build) and
  the 18:13-18:28 and 19:05-19:07 builds produced no hang lines. No hang before 18:07 and none after 18:09:25.
- Errors (24 E-level lines apart from `CMDTRACE`): the 15:38:57 `peer disconnected: atlas` at the atlas relaunch, one
  `activity_lease exhausted` (17:09:12, CAAF084B, `resumed` 17:10:01), two `file_table pressure_relieve` (17:10:32 at 22%,
  17:11:40 at 16%), and the 20 hang lines above. One `CPU sustained: 1.1 cores for 604s with idle mesh` at 17:20:09 with
  `(unnamed)x10` at 1.07 cores (the window began at 17:10, the cause was not found). No F lines, no relaunch.
- `LOCKTRACE reconcile still-held` 21 lines from 17:16:08 to 19:05:07, all CAAF084B, held sets of one to about 20 files that
  always include `.build/soak-1039/h.tmp` (a capture scratch file listed as never written); `released` 0. Besides these: 1
  `completion release-landed`, 1 `completion skip(turn-in-flight)`, 2 `project-fence writer`, 10 `observed-git` at 19:08.
- Usage walk: no `usage walk` line after the launch set (15:38:59 to 15:50:14, the 39E59D6F walk 94.4 s as above).
- Capture stats (3 h 31 m): CPU 51-68%, RSS 1.48 GB, `lsof` 281 lines with 29 `transcript.jsonl` (1037: 25), 0
  `gitrunner.waitpid` threads, load 3.84.

What landed (five commits):

- `334c021ff` tests. `ModelSuccessionTests` passes `Session`'s required dates: a compile error on dev from the Fable 5.2
  succession change that blocked the root test build.
- `165e27b1d` hydrangea lanes (1040 A/D). `laneCoverage` returns `HydrangeaStandbyRegistry.uncapped`, so the ranking decides
  what the cap drops and the notice reports the true count (expect `dropped 68 sharers` on atlas's shape). Set-aside and keep
  lines carry `peer card: <n> coverage entries, session <present|absent>[, entry owner=<8> gen=<g> vs expected owner=<8>
  gen=<g>], card age <s> s`, or `peer card: none`; one set-aside line and count per keep episode; `sent <B> B in <n> payload
  frames (<m> frames in all)`. The follower retains standby lane state with a cursor across a relaunch until the owner names
  it again (resume by cursor), or 10 minutes after the owner is seen (30 if it never is), or the session leaves the ledger:
  `lanes: retained session <id>'s <staged lane|lane> from an earlier run, awaiting its owner`, `lanes: resumed session <id>
  from the state an earlier run left (cursor <e>/<s>)`, and removal lines with a reason. Self-write announcements now cover
  applied ops, the `.lane-<uuid>` temp files and both root spellings (not lease lanes).
- `c159b0e91` hydrangea storage (1040 B/E). The GC warm phase is never aborted by a lease; it lists and decodes one
  `manifests` fan-out directory per batch and records settled directory stamps (`HydrangeaGCWarmState`), so a retry costs
  about 256 directory stats. At the tail door the pass waits for the lease to clear (90 s under the producer; chain syncs
  yield to a waiting pass) and runs the unchanged tail in the same actor turn as the last lease check; `skippedBusy
  abortedAt=tail` keeps the cache; the GC window joins a pass in flight. `gc pass` gains `warmMs= tailWaitMs= resumed=
  decodedThisPass=`, and `gc: project=<8> could not get <n> s without activity in <k> attempts (holder <file:line>)` is
  logged at most hourly. `abortedAt=postWarm` no longer exists. The usage walk lists with `opendir`/`readdir` and `fstatat`
  on the open descriptor (`d_type` for directories), with identical totals.
- `329882d98` app (1040 C). The store's reads go through `InstrumentedWriter.read` on GRDB `asyncRead` (reader acquired, run
  and released on dispatch queues; the result is delivered by continuation). A dedicated read-only `LaunchReader`
  connection serves the presence seed. `db read waited <n> ms for a reader (label=<label>, inFlight=<labels>)` (category
  `db`) logs past 1 s.
- `76d28513e` Track T T0. `HydrangeaStoreRootLock` (`<root>/hydrangea/owner.lock` plus `owner.json`; a second process fails
  closed naming the holder, and a foreign host id is refused) is taken by `HydrangeaPersistenceRuntime.live(root:)`,
  `HydrangeadDaemon.start()` and the app's `hydrangeaNodeForStart` (never under tests). A refusal leaves the mesh off with
  `Hydrangea store in use by <program> (pid <n>) since <time>; the mesh is off until it exits`, logs `mesh: store root held
  by <program> pid=<n>; node not started`, and retries every 30 s. `HydrangeaHostGitCap` (slot lock files under
  `~/.hydrangea/run/git-slots`, limit 6, opt-in; `GitSpawnGate` takes its own slot, then a host slot; the app opts in at
  launch). Agent-mode `hydrangead` (`hydrangead install --user [--print] [--no-load]` and `uninstall --user`, a per-user
  LaunchAgent plist, state in `~/Library/Application Support/Hydrangea/hydrangead`, runtime in `~/.hydrangea/run`, and a
  `--check` coexistence block). `node.lanPort` and `node.serviceName`, a strict bind on Darwin (43770 by default in agent
  mode) and the Bonjour instance `<host> (hydrangead)`. No wire change.

Verification:

- Linux (`swift:6.3-noble` container, 16 GB ext4 loop image under the shared `.git` mount): the build is clean with no source
  fixes. Every module ran in its own process: Core 1075 (4 `GitRunnerTimeout` wall-clock), Convergence 239, Continuity 33,
  Mirror 31, Mesh 432, Node 1258 (13 issues, all on the documented load list, each passing alone 3 of 3), Protocol 703,
  HydrangeadCore 168, HydrangeadControl 10, plus HostSensing 48, the plugin modules, ProjectionStore 47, RemoteProjection
  49, Runtime 132, ToolServer 23, Trace 68, Transfer 91 and the Workspaces modules. `check-convergence` 553/0; purity
  180/8 (no delta from the new T0 files); protocol-abi 545/545.
- Darwin (octopus, serial): hydrangea 5107 tests / 545 suites green. Root 4572 tests green apart from the
  `TraceVMEndpointSecurityWiringTests` load flake (passes alone), after two fixes the run found: the dev test compile error
  above, and a GRDB connection label `nucleic.launch-reader` that the shared-preferences registry test read as an
  unclassified preference key, renamed `com.nucleic.metadata.launch-reader`.
- One worker run was cut short by an API failure and resumed on its own work.
- Not yet verified live: none of the 1040 slices or T0 has run on a Mac; the watch list below is the check.

What to watch in the 1040 soak (both Macs on 1040):

- Atlas: `standby: coverage card capped at 256, dropped <n> sharers` with n near 68 and never a lane owner. Host: no
  `standby: set aside 291d...` and no `standby: keeping` after atlas covers; if one appears it must carry `peer card:` facts.
- After relaunching either Mac: `lanes: retained ...` then `lanes: resumed ... (cursor e/s)`, no `reset:first-attach` for lanes
  that were complete, and reset bytes near zero. No `treewatch: storm` on the follower during applies.
- `presence seed landed` absent, or with `acquire` near 0. Any `db read waited` lines name the launch reads; if `inFlight`
  repeats `loadAllSessions`, decoding has to move out of the read closures.
- Atlas 39E59D6F: `gc pass ... outcome=completed` at least once (expect `tailWaitMs>0`), then `skippedUnchanged` or
  `resumed=true decodedThisPass` near 0, no `yielded 300028 ms ... timedOut`, and GC seconds well under 417 per 76 minutes.
  Host: a changed 39E59D6F still peaks near 0.9 GB in the completing tail until streaming `synchronise` lands, so check the
  pass count and `tailWaitMs`, not the peak.
- Host usage walk active time (`elapsedMs` minus `pausedMs`) well under 40 s for 39E59D6F with identical files and bytes.
- `hydrangead --check` coexistence block, if the owner installs the agent.
- Still open from the 1039 steady state: compaction backoff restarting at each archived session (expected, check it stays
  cheap), `CPU sustained` (one at 17:20, cause unknown), the `LOCKTRACE still-held` rows naming a capture scratch file, hang
  bursts only during builds in a watched worktree with `treewatch: storm` naming them, and the footprint stepping to 3.3 GB
  after a completing 39E59D6F pass.

Follow-ups (carry forward, in addition to the 1038 list above):

- The completing GC pass's tail still lists every manifest and object in one step (0.6-0.9 GB peak, about 100 s on the host's
  active project each time it has changed): streaming `synchronise` per fan-out is the next GC step.
- Decoding inside read closures on the launch path (`loadAllSessions` and friends).
- `HydrangeaProjectMaterialization` writes are not announced to the tree watcher.
- `AppStore.refreshSystemsSnapshots` cost (106 of 486 host CPU samples).
- The atlas exit hang (5.2 s). Its hang reports and every atlas capture are pulled as user `services`, not from the host login
  (owner, 2026-11-10). Correction 2026-11-10: it is not an exit hang. The ten atlas hang reports (builds 1030 to 1039) are Sparkle `AuthorizationCopyRights` waits on the main queue at update install, because `/Applications` on atlas is not writable by the `services` account (see '2026-11-10 atlas capture with a dedicated key (Canary 1040)').
- The 2.79 MB `sessionList` frame per connect.
- Atlas `chain-not-held` bursts hourly for 3E0B091D.
- T0 owner step: run `hydrangead install --user` on a Mac beside Nucleic and capture `--check`. App-side T0 gaps: a refused app
  still builds a node object that `startTailnetNode` and `stopTailnetNode` can touch, and `AppStore.init` reads the dispatch
  store before the claim.
- Track V wave V0 is a measurement spike that needs a macOS VM and a Linux desktop VM. The owner lifted the no-VM rule once
  (2026-11-10): the supervisor runs it from the Orchestra session after the 1040 wave, once 1040 is deployed and its soak
  fixes are committed so nothing is in flight, accepting the crash risk.
- The host's ssh agent intermittently refuses to sign for atlas, which made both steady-state captures host-only. Correction 2026-11-10: the agent does not refuse. The 1Password agent cannot prompt for the app's background helper shells, so each sign request waits exactly 60 s and fails with `communication with agent failed`, with 1Password unlocked and the owner present; captures now use a dedicated key with the agent bypassed (see '2026-11-10 atlas capture with a dedicated key (Canary 1040)').
- S3 `canShareState` gate restore: decided for the wave after 1040 (due since 1034, owner 2026-11-10).
- The stray knowledge-store move-aside command (open question 7), planned for the wave after 1040.
- F6, the audit of upstream licence obligations across the app and the hydrangea packages, then the break-out of any code that
  must be public into separate repositories (open question 4, owner 2026-11-10).
- The two-Mac drill (owner-run, in the 1038 list above) now also gates the mirrors default (`nucleic.convergence.sessionMirrors`
  on in the following build) and root-lane destructive apply; archive mutations wait on a clean 1040 soak (owner 2026-11-10).

**2026-11-10 owner decisions.** Recorded in the Decisions table, in Tracks T, V and S and in B9. What changes for the next wave
(the one after 1040) and the owner's list:

- Track T: T1 starts. The SDK changes are approved except `hydrangead-control/v2` and the `HydrangeaLockClient` seam (Stage 2,
  back for approval at its detailed design), and all 15 open defaults are accepted.
- S3 gate restore: the `canShareState` gate on the project-settings consumer returns in the wave after 1040.
- Stray knowledge stores (open question 7): a command moves only the directories the list-only tool reports into a dated
  holding folder; the owner deletes the folder once nothing is missed. The command is planned for the wave after 1040.
- Containment switches: archive mutations turn on after a clean 1040 soak; root-lane destructive apply turns on after the
  two-Mac drill passes.
- Track V: the V0 spike runs after the 1040 wave from the Orchestra session under the one-time no-VM exception. The SDK
  changes and all open defaults are approved, and the companion E1 to E4 is GO after V3 (E1 first). In-guest typing with
  `CGEventPostToPid` is allowed under decision f's clarification.
- Refresh-token rotation (open question 8): member `hydrangead` hosts and runner boxes may take the refresh lease and send
  rotations back sealed; guests stay access-only. Track T's T6 and vault E2 follow.
- B9: the mirrors switch defaults on only after the two-Mac mirror drill passes on 1040, in the following build; the other open
  defaults are accepted. Track S's 13 defaults are accepted.
- Failover stays opt-in per project (open question 1), revisited after the mirror drill and a failover drill have both passed.
- The three supervisor decisions in the 2026-11-08 Canary 1035 entry are confirmed.
- Diagnostics: atlas captures and hang-report pulls sign in as `services`.
- Licensing: proprietary, closed-source; F6 plans the audit and break-out.
- Owner actions, in sync: run the two-Mac drill on 1040 (it gates the mirrors default and root-lane destructive apply); watch the
  1040 soak (a clean soak turns archive mutations on); delete the stray-store holding folder once nothing is missed; the T0
  agent install and `--check`.

**2026-11-10 Canary 1040 soak, 1041 slices, Track T T1 (`bf40d5fa5`, `64240b981`, `82f1dedb4`, `2a9da7c77`, `8b840bb09`).**
What 1040 showed on the host at launch and over its 4 h 34 m steady state (host pid 29393 launched 2026-11-09 20:35:11 local,
captured at 2026-11-10 01:08:53), then what the 1041 slices, Track T's
second wave and the S3 and stray-store items did about it. Atlas was unreachable for every capture of this wave: the host's
ssh agent refused to sign for both logins (`sign_and_send_pubkey: signing failed ... communication with agent failed`), so
every atlas item is not observable. Correction 2026-11-10: the agent did not refuse. Each sign request waited 60 s and failed with `communication with agent failed`, because the 1Password agent cannot prompt for the app's background helper shells (see '2026-11-10 atlas capture with a dedicated key (Canary 1040)'). The atlas hang reports were pulled once as `services` on 2026-11-10 and lost with the
scratch folder before anyone read them. The commits are on `nucleic/tidy-coral-lynx-jkxd`; dev gets them through the
owner's squash flow:

- Pass, standby at launch: no `standby: set aside` and no `standby: keeping` in the first 12 minutes (the 1039 process logged
  one about every 2 minutes until it exited: 83 set-asides and 17 keeps from 17:47 to 20:34). `client.presenceSeedAcquire=1
  ms` and no `presence seed landed` line (1039: 17,375 ms); `presence=28 ms`. `lanes: deferred reset for 291d...:
  connection backlog 6487961 B`, then `resumed reset ... after backlog hold`. Compaction began its backoff at the first sweep
  (`fenceHeld=16`, then `ledgerHit=16`; 2, 4 and 8 min). The three footprint line shapes peaked at 751 / 547 / 489
  characters, none truncated. No storm, no `CPU sustained` and no LOCKTRACE in 12 minutes, one 1.0 s hang during the GC warm
  phase. The 39E59D6F usage walk deferred (`large files=576393 deferred 544 s for large-project-window`); the small-project
  walk took 6,236 ms with 5,000 paused.
- Fail, launch regression: `startSyncServer phases: prepare=84 ms install=1043 ms quarantine=1743 ms recompute=382 ms
  nodeStart=19624 ms ... sinceLaunch=29026 ms` (1039: `nodeStart` 2,734 ms, `sinceLaunch` 10,723 ms), `reconcile.transferEngine=17565
  ms`, durability started 26,927 ms and the mesh 27,879 ms after launch. 7,821 `db read waited` lines between 20:35:21 and
  20:35:42 (7,812 `loadSessions(projectID:)`, 4 `allActiveTransfers()`, 3 `hydrangeaNamespaceBindings()`; median 3.9 s, max 18.2
  s), and `20:35:38.662 db read waited 17565 ms for a reader (label=allActiveTransfers(), inFlight=loadSessions(projectID:)
  x5)` equals the transfer-engine lap. Cause (1041 A): the first archive sweep (`sweepArchivedWorktrees`) started one task per
  archived chat (about 2,200) to retire anchor refs, and each called `retentionInventory`, which read every project's
  sessions. GRDB's async read runs on a dispatch queue actor over the same serial wait queue `asyncRead` uses, so both read
  paths are first in, first out with no priority, and the outcome depends on arrival order: on 1039 node start entered the
  queue just before the flood and the presence seed took the 17 s; on 1040 node start began about one second later (install
  1,043 ms, quarantine 1,743 ms) and landed behind it. The host git cap was ruled out (only the app holds the six slot files,
  and the sample has no cap frames).
- Fail, first GC pass after the relaunch: `gc pass: project=39E59D6F outcome=completed manifests=292342 decoded=292342 ...
  bytesFreed=1968145 peakFootprintDeltaBytes=2515682792 elapsedMs=154584 warmMs=92182` (1039's first pass: 108 s, 634 MB);
  process high water 3.41 GB. Footprint by phase: 0.93 GB before, 2.08 GB at the end of the warm phase, 3.41 GB at the end of
  the tail. The tail (+1.33 GB) was one 62 s actor turn that listed every manifest and shard as URLs, re-stat'ed them and
  checked each reachable shard through NSURL resource values with no autorelease scope. The warm phase (+1.15 GB) now
  overlaps publication because a lease no longer stops it; before 1040 a cold decode always ended at the warm phase and the
  tail ran in a later pass (1041 B/C/D).
- New at launch, publication CPU: the publication path took 30% of non-wait CPU (760 of 1,170 samples on the busy thread in
  `publishOne` -> `commitMetadataTransaction` -> `persistRetentionLedger` / `encodedHeads` -> `JSONEncoder` over
  `HydrangeaRetainedRootRecord` arrays). Each checkpoint appends one root to a ledger page, so the 1038 page-level cache
  missed on every commit and re-encoded tens of thousands of records, about 1 to 2 s of CPU per commit (1041 D).
- New and open, two lost cursors after a reconnect: after a network reconnect at 20:36:54 (`peer disconnected: atlas`;
  the 2,800,899 byte `sessionList` was resent over awdl0 5.2 s later; no sign atlas relaunched) two standby session lanes came
  back as `reset:first-attach` (0DF65D06, 12,255 B; CAAF084B, 1,876,982 B after a 48 s backlog hold, 20:37:11 to 20:37:59)
  while five siblings took 1,024 B tree-seeded resets (`reason=stale-cursor ... seed=tree`; the lane attach lines show
  `reset:stale-cursor` for them, 20BA640D twice). The two byte counts equal the project-root reset sizes. The `lanes: resets
  for` windows total 3,925,077 B (2,028,672 at 20:36:47, 19,423 at 20:37:57, 1,876,982 at 20:39:00) and undercount the
  traffic: 63 laneFrames over 1 MiB, outboxes to 11.2 MB, queued peak 16.2 MB, connection paused about 2 minutes. Atlas's
  side is needed to say why those two cursors were lost. Correction 2026-11-10 (atlas capture): atlas did relaunch. Its process
  (pid 17357) was launched 20:36:54.925, the second the host logged `peer disconnected: atlas`, so the reconnect was atlas's own
  update relaunch from 1039 to 1040, not a network event. 0DF65D06 is explained (the first 1040 launch staged it at its final path,
  and a new replica has no cursor); CAAF084B is still open, with two candidates and the lines that decide them. See '2026-11-10
  atlas capture with a dedicated key (Canary 1040)'.

What the 4.5 h steady state showed (host only; the log is the host's unified log from 2026-11-09 20:08:55 to 2026-11-10
01:08:53, 21,607 lines; pid 29393 has 15,222 of them, of which 2,522 are `CMDTRACE` echoes of this supervisor's own shell
commands, leaving 12,700). Capture stats at 4 h 34 m: CPU 13-30%, RSS 2.09 GB, `lsof` 290 lines with 28 `transcript.jsonl`
(1039: 281 and 29), load 4.12 (1039: 3.84):

- Pass, standby: 0 `standby: set aside` and 0 `standby: keeping` lines from pid 29393 in 4 h 34 m. The only matches in its
  lines are three `CMDTRACE` echoes of this supervisor's greps for those strings (20:51:23 and 20:51:29); the same file holds
  16 real lines from the 1039 process between 20:10:34 and 20:34:46, about 2 minutes apart. So there is no set-aside line to
  quote and no `peer card:` fact: the case the 1040 A diagnostics were added for did not occur. `awaiting coverage` 0, `seen
  going out` 7 (20:36:56 to 20:38:00, all `last frame 0 s ago`, 6 to 10 s into the grace period except CAAF084B at 58 s, the
  backlog hold above). `now stands by on` 42 lines: 25 on 291d146d and 17 `on no host`. Of the 17, 7 are at 20:36:56.423, the
  moment of the reconnect (`has no standby: 291d...=noDirectPath` notices; all 7 back on 291d146d at 20:37:02.526, 6.1 s later
  and 1.4 s after `reconnected after 1 attempts` at 20:37:01), and 10 follow `lanes: session <id> not served: archived`
  (20:59:32 to 20:59:49 four, 21:14 two, 21:18 one, 21:34 two, 21:52 one). The 25 on the other Mac are the 7 sessions at
  20:36:46, the same 7 again at 20:37:02, 7 new sessions at 20:50:51 to 20:50:55, and 4 more at 21:14, 21:34 and 21:41. CAAF084B has
  stood by on 291d146d from 20:37:02 to the capture with no further change (1039: 36 set-asides in 76 minutes). Whether atlas
  now publishes the ranked card (`coverage card capped at 256, dropped <n> sharers`) is not observable.
- Pass, traffic: no `unwanted`. 12 `large frame` lines in all, 6 after 20:39: `transcriptChunk` 2,005,094 B at 20:51:25
  (10 s after `compaction sweep: deferred (transcript-fetch session=59B8901D)`), `laneFrame` 1,225,752 B at 21:11:24 and
  1,230,063 B at 21:12:27 (10 and 5 more suppressed, 17 in all; the line names no lane, and `settled_checkpoint kind=mid_turn`
  lines for a running session surround them), two `sessionList` 2,816,048 B at 21:13:46 and 21:13:57 (two connections 11 s
  apart, new ports), and `transcriptChunk` 1,541,802 B at 21:26:29 with no trigger line. `lanes: resets for` has no window
  after 20:39:00. The last `process footprint lanes:` line (21:24:14) shows `ended=0` for every lane and `attach=resume`, with
  `refused=1` or `2` and `end=refused:notDesignated:standby` still on lanes that have long since attached (the stale label,
  on all 49 lane lines from 20:36:14 to 21:24:14; none after).
- Pass, lane resume after the first reconnect: 75 attach lines, 64 `resume`, 9 `reset:stale-cursor`, 2 `reset:first-attach`, and every
  one after 20:38:37 is `resume` (zero reset bytes): the sessionList resends and lane re-attach bursts at 21:13:47 and
  21:13:57 (10 lanes each, 7 sessions and 3 roots), 22:08 (4), 22:28 (10), 00:15 (1), 00:18 (10) and 00:33:47 to 00:34:26 (15).
  None has a `peer disconnected` line (the only E-level one is 20:36:54), so what dropped the peer connection is not visible
  from the host; the last burst starts 29 s after the first hang of the build burst below. Added 2026-11-10: atlas's process has not
  changed since 20:36:54, so these bursts are not atlas relaunches.
- Warn, GC: 50 `gc pass` lines: 15 `completed`, 33 `skippedUnchanged`, 2 `skippedKeyMissing`, 0 `skippedBusy`, 0 `timedOut`; total
  elapsed 459.3 s (completed 457.9 s, skippedUnchanged 1.4 s in all; 1039: 559.8 s in 3.5 h with 6 `skippedBusy`). All 50 show
  `tailWaitMs=0` (the lease never made a pass wait). No `gc:` could-not-get line and no `gc window` line. For 39E59D6F, 321.3 s of
  the total:
  - 20:46:11 `completed`, manifests 292,342, decoded 292,342, `refs=390581 graphBytes=100208510`, 154,584 ms, warmMs 92,182 (tail
    62.4 s), peak delta 2,515,682,792 B, `bytesFreed=1968145`.
  - 21:45:16 `completed`, manifests 292,981, decoded 645, 92,411 ms, warmMs 24,608 (tail 67.8 s), peak 1,358,430,232 B.
  - 22:45:08 `completed`, manifests 293,010, decoded 29, 74,114 ms, warmMs 2,726 (tail 71.4 s), peak 1,320,173,616 B.
  - 00:44:06 `skippedUnchanged`, 162 ms, `abortedAt=entry`, peak 0.
  The tail is what is left: 62 to 71 s and 1.3 GB per pass even when 29 manifests changed, which is what 1041 B/C/D targets. Other
  projects: 5AE5DAAD completed at 20:46:59 (45.1 s, decoded 103,793, peak 123 MB), 21:47:01 (25.2 s, decoded 270, peak 37 MB), 22:47:05
  (21.9 s, decoded 300, peak 3.2 MB) and 00:47:21 (28.2 s, decoded 630, peak 421 MB); B2A98674 12.4 s once; 124CF90B 2.2 s; the rest
  under 1.2 s. `gc schedule:` lines: `interval=360 min reason=key-missing` for E4EF3E1D (20:47:50) and F73E7191 (20:48:02), `interval=120
  min reason=low-yield` for 39E59D6F (22:45:08) and 5AE5DAAD (22:47:05).
- Pass, usage walk: the `deferred 544 s for large-project-window` line is logged when the wait ends
  (`waitForLargeProjectWindow`), so the 39E59D6F walk started at 20:46:14 (T+11:03), not at about 20:55. It logged `files=576392
  dirs=515 bytes=35812834828 elapsedMs=160212 peakFootprintDeltaBytes=0 deferredMs=544000 pausedMs=104000 chunks=515` at 20:48:54:
  56.2 s active (1039: 71.4 s; 1037: 61.4 s), peak delta 0 (1039: 1.2 MB; 1037: 605 MB). The restored account verified at 576,390 files and
  35,812,821,829 B against 576,392 and 35,812,834,828 B measured. The other walks: 124CF90B 6,236 ms (3,000 deferred, 5,000 paused)
  and 177C048D 17 ms at 20:35:47; after the large one 3E0B091D 192 ms, 5AE5DAAD 19,921 ms (3,000 paused, peak 3.2 MB), 8346F71E 3 ms, 8F6E64AE 167
  ms, B2A98674 2,778 ms and E036CBA8 50 ms (20:48:54 to 20:49:17). No walk line after 20:49:17.
- Pass, reads: 0 `db read waited` lines after 20:35:42; all 7,821 are the launch burst above.
- Pass, compaction: 29 sweeps (1039: 25 in 3.5 h; 1037: 131 in 4 h), `compacted=0` each, elapsed 0 to 1,109 ms, 4 `deferred` lines (usage walk
  20:35:43, durability pass 20:38:45, transcript fetch of 59B8901D at 20:51:15 and 22:08:28). Backoff: 2 / 4 / 8 / 16 min from the first sweep
  (20:36:44 to 20:52:16), then five `backoff reset to 1 min (new candidate: archived 2253 -> 2257)` at 21:00:18, `2257 -> 2258` at 21:14:23,
  `2259 -> 2260` at 21:18:24, `2260 -> 2262` at 21:34:30 and `2262 -> 2263` at 21:53:23, the first, second, fourth and fifth followed at once by `holding 1 min (newInfo=4,
  1, 2, 1)`; the climb after the last reached 2 / 4 / 8 / 16 / 32 / 60 min (22:25 and 22:58), and sweeps at 23:58 and 00:59 stayed at 60 min.
  Reasons over the 29 sweeps: `ledgerHit=369`, `noCustodyKey=36`, `noOwnedHead=33`, `fenceHeld=16`, `belowMinimum=10`; never `other`. New: from
  the 22:09 sweep the skips grow (`noCustodyKey=7` at 22:09, `noOwnedHead=4` at 22:25), and the 22:58, 23:58 and 00:59 sweeps judge the same 16 and skip
  15 (`noCustodyKey=9 noOwnedHead=6 ledgerHit=1`, elapsed 21 to 36 ms). Cost is lower, but nothing in this log says why the key and head checks stopped passing.
- Pass, footprint lines: 273 `process footprint:` and 273 `detail:` lines and 49 `lanes:` lines; longest 751 / 561 / 489 characters, none truncated. The
  sampled footprint ranged 0.83 GB (20:40) to 3.12 GB (21:47), RSS 1.04 to 3.21 GB (2.00 GB at the last sample), fds 101 to 273 (median 210, last
  206), threads 10 to 27 (median 18, last 16). Hourly mean footprint 1.52 (from 20:36), 1.83, 1.70, 1.69, 1.74 and 1.58 GB (to 01:08): no trend. 7 of
  273 samples are above 2.5 GB, all in the minutes of the second and third 39E59D6F passes (21:45 to 21:47, 21:49, 22:45 to 22:47), and 17 are above 2
  GB. The high-water field names `durability-gc, gc project=39E59D6F, durability-pass` on 264 lines at 3,410,858,472 B with `queuedBytes=16230147
  outboxBytes=11188131 connBacklogBytes=5920222`, and does not reset. Last `headsCommits=1360 headsCoalesced=0 snapshotMemoHits=1361 ledgerWrites=1037` (1039:
  1290 / 0 / 1291 / 947 after 3.5 h; 3 / 0 / 3 / 2 at the first sample).
- Warn, hangs and storms: 10 `Main thread recovered` lines. One at 20:44:45 (1.0 s, inside the first 39E59D6F warm phase, which ran
  from about 20:43:37 to 20:45:09; sample `hang-2026-11-10T04-44-45Z.txt`), and nine at 00:33:18 to 00:34:20 (1.1, 1.7, 1.8, 2.7, 1.0, 1.4, 1.4, 6.0 and
  2.2 s; samples `...T08-33-18Z`, `T08-33-21Z` and `T08-34-01Z`, the last `signatures: reconcile-locks`; none analysed). `treewatch: storm` has 9
  lines, matched to the Darwin builds and test runs in this worktree by time: 21:35-21:41: five (21:35:36 5,385 events in 9.5 s; 21:35:58 9,839 in 6.6
  s; 21:38:13 77,097 in 131.8 s, 17 roots; 21:38:36 3,762 in 21.1 s; 21:40:22 2,819 in 17.7 s) and no hang; 21:46-21:52: one at 21:52:28 (7,858 in 136.6
  s) and no hang; 22:11-22:25: none; 22:26-00:36, the 7,840 s hydrangea package build: one at 22:29:01 (2,305 in 23.1 s) near its start, then nothing for
  two hours, then the nine hangs at 00:33:18 to 00:34:20 and the storms at 00:35:45 (78,458 events in 171.7 s, 1 root, so it began about 00:32:54) and
  00:36:27 (2,339 in 35.3 s), the end of the build; 00:36-01:07: none, and no hang after 00:34:20. RSS fell from 1.74 GB (00:33:14) to 1.10 GB
  (00:35:14) across the burst. The 1039 pattern repeats once: hangs only inside a build window in a watched worktree, with a storm naming it.
- Errors: 26 E-level lines, 0 F. 18 are the hang family above (4 `unresponsive`, 4 `sample written`, 10 `recovered`). The other 8: `peer disconnected:
  atlas` (20:36:54), `activity_lease exhausted` for CAAF084B at 20:50:07 (`resumed` 20:50:49) and F3DF3B18 at 21:09:18 (`resumed` 21:09:19), two `Claude token proxy
  upstream failed: CancellationError()` (20:50:55 and 20:50:56) and three `file_table pressure_relieve` (20:51:24 at 25%, 20:53:35 at 22%, 20:54:37 at 25%).
  `CPU sustained` 0 (1039: 1), `git host cap` 0, `mesh: store root` 0, `controllers:` 0. `LOCKTRACE` 55: 45 `reconcile still-held` for CAAF084B from 20:52:14 to
  01:04:23 (38 of the held sets include `.build/scratch-1040/check.swift`, a capture scratch file; 0 `released` lines) and 10 `observed-git op=commit` at 01:08:26 to
  01:08:33.
- New at steady state, small: `Git recovery needs the user: gop-476d9ccb-... [stashRetained]` at 20:35:43 (changes set aside before merging
  `nucleic/tidy-coral-lynx-jkxd` into dev are kept in stash `c64f83179668...`; restoring would conflict in `NewChatComposer.swift`, `SessionDetailView.swift` and
  `MCPBridgedToolApproval.swift`), an unresolved app-level git recovery waiting on the owner; `GATETRACE ... vminit lacks the gate RPCs; running ungated` for three
  container VMs (20:44:08, 21:26:53, 21:34:34); one `relay socket receive ended: errno=57` (23:06:14); `grok usage unauthorized; holding 1800s` at launch.

What landed (five commits):

- `bf40d5fa5` app (1041 A). The archive sweep feeds one serial drain at utility priority, and each retire runs under a task-local snapshot of
  sessions by project, so the catch-up issues no database reads. A reserved read lane of two dedicated read-only connections: reads marked
  launch-critical (`allActiveTransfers`, `hydrangeaNamespaceBindings`, `projectKeyMaterialCleanupPending`, `pendingProjectKeyCredentialTombstone`) always use
  it, and an unmarked read from a user-initiated task uses it when the pool is full of, or queued behind, lower-priority reads. Session reads copy
  columns inside the read and decode outside; one shared timer in the read monitor. The notice is aggregated: `db read waited <n> ms for a reader (label=...,
  inFlight=...) lane=<pool|reserved>` for the first per label and lane in each 10 s, then `db read waited: label=<l> lane=<lane> count=<n> max=<ms> window=10s`.
  `git host cap: waited <n> ms (slots <held>/<limit>)` for waits of 100 ms or more, and the app bounds its host-cap wait to 2 s.
- `64240b981` hydrangea storage (1041 B/C/D). The GC tail walks one fan-out directory at a time, names an unchanged fan-out from the graph (settled
  directory stamp, node count and files all match), marks with `lstat` on paths and streams the shard scan, all in the same actor turn as the last lease
  check. `gc pass` gains `peakPhase=<warm|tail|entry> graphNodes=<n> cacheSeeded=<n>`. A persisted graph cache per project at `<store
  root>/.gc-graph-cache/<project>.gc-graph-cache-v1.bin` (header bound to the project and a keyed digest of the project key and the store root identity; SHA-256
  trailer; about 120 bytes per manifest; loaded at the first pass, saved after a completed pass at most every 10 minutes; every listed manifest is still stat'ed
  and re-decoded when its stamp differs; the directory shortcut is never persisted; kill switch `HYDRANGEA_GC_GRAPH_CACHE=0`); lines `gc graph cache:
  project=<8> loaded|saved <n> nodes in <ms> ms (<bytes> B)` and `ignored (<reason>)`. Publication encodes arrays incrementally (common prefix and suffix
  reused by position), recognises unchanged pages by storage identity, keeps ordered pages' storage (`canonicalLedger`), caches 64 projects with LRU eviction and
  uses a table-driven blob ID. Bytes on disk are identical. Counters `ledgerPagesEncoded= ledgerPagesReused= ledgerRecordsEncoded=` join the footprint detail line.
- `82f1dedb4` Track T T1, the multi-client control socket. Client records in `clients.json` (uid, name, version, pid, executable), a bootstrap operator, pending
  clients limited to their own sessions (`clientNotApproved`), the verbs `clients`, `clientApprove` and `clientRevoke`, `hello.clientVersion`, `welcome.client`,
  `busy`, an optional `scope` on sessions, approvals and sessionEvents, per-client ownership of sessions, leases and approvals, approval routing to the owner and the
  operators, concurrent long-polls with per-client bounds, `hydrangead clients [list|approve|revoke]` and an optional Darwin Team-ID pin. Six new control vector
  pairs and a regenerated welcome; every other vector is byte-identical; no mesh wire change. A pre-existing `ControlClient` race is fixed (a refusal written before
  the hello could be dropped).
- `2a9da7c77` Track S S3. The `canShareState` gate is restored for project-settings sync in both directions (`project settings: peer <8> does not
  advertise canShareState; not syncing`).
- `8b840bb09` scripts. `make move-stray-knowledge-stores`: a dry run by default, `CONFIRM=1` moves, `FORCE=1` skips the running-app check; same-volume renames into
  `<data root>/stray-knowledge-stores-<stamp>/` with `MANIFEST.tsv` and a restore note; nothing is deleted. A MicroVM listener test is fixed.

Verification:

- Linux (`swift:6.3-noble` container, 16 GB ext4 loop image under the shared `.git` mount): the build is clean with no source compile fixes. Per-module runs: Core
  1101 (4 `GitRunnerTimeout` wall-clock), Convergence 239, Continuity 33, Mirror 31, Mesh 432, Node 1260 (16 issues, all on the documented load list, each
  passing alone 3 of 3), Protocol 703, HydrangeadCore 178, HydrangeadControl 13, and the other modules green. `check-convergence` 553/0; purity 180/8 (no delta);
  protocol-abi 545/545; the control corpus without drift; the Python script tests 49.
- Darwin (octopus, serial): three compile errors in the new read path were found and fixed (GRDB `Row` is not `Sendable` across the read boundary; a captured
  variable). Root 4577 tests green apart from two load-sensitive tests that pass alone (`TraceVMEndpointSecurityWiringTests` again, and
  `OrchestraRestartRecoveryTests.secondRelaunchBriefsNobody`, which passed 3 of 3 alone); hydrangea 5148 tests in 547 suites green. The hydrangea Darwin build took 7,840 s
  (the second such two-hour build; the root package built in 412 s the same evening); the cause was not investigated.
- Not yet verified live: none of the five commits has run on a Mac. The watch list below is the check.

What to watch in the 1041 soak (both Macs on 1041):

- Launch: `nodeStart` about 2.7 s, `reconcile.transferEngine` under about 50 ms, `quarantine` back to tens of ms, `sinceLaunch` about 10 s; `db read waited` zero or a
  handful and never for `allActiveTransfers` or `hydrangeaNamespaceBindings`.
- First GC pass after the relaunch: `gc graph cache: project=39E59D6F ignored (missing)` on the very first 1041 launch (no cache yet) and a `saved` line after the pass. From the
  second 1041 launch on: `loaded <n> nodes`, `cacheSeeded` close to `graphNodes`, `decodedThisPass` small and `warmMs` in seconds. Every completing pass `peakPhase=warm` with a
  peak far below 1.3 GB and the tail (elapsed minus warm) about 10 s or less (1040: 62 to 71 s).
- `ledgerRecordsEncoded` growing by about one per checkpoint, and `publishOne`'s share of launch CPU in single digits (1040: 30%).
- The 39E59D6F usage walk's active time (1040: 56.2 s; 1039: 71.4 s).
- Owner-side standby: still no set-asides (1040: none in 4 h 34 m).
- Atlas (each item below needs atlas's log, so it needs admin-group log access on atlas; open question 11): `coverage card capped at 256, dropped <n> sharers` with n near 68,
  `lanes: retained` and `lanes: resumed session` after a relaunch, 39E59D6F GC completing with `tailWaitMs>0`, and no storm during applies. `project settings: peer ... does not advertise
  canShareState` must NOT appear between two 1041 Macs.
- Atlas first-attach (updated 2026-11-10): 0DF65D06 is explained (staged at its final path by the first 1040 launch). On the next atlas relaunch with the host up, look for `lanes:
  resumed session` for 0DF65D06 and CAAF084B or a `stale-cursor` reset, and never `first-attach`. A `lanes: removed session CAAF084B... lane from an earlier run` line without a
  `lanes: retained` line proves the first-pass sweep in `collectEarlierLanes` (candidate b); needs atlas's log.
- Atlas hang reports (answered 2026-11-10): the ten reports are Sparkle authorization waits on the main thread, not exit hangs; no 1041 check. A new atlas hang report with a
  different stack would be new.
- Atlas git children (new 2026-11-10): the `index-pack` drip is not changed by 1041. Check the proposed `convergence: apply project=... reason=...` line once it exists, and live
  streaming git children in the footprint line; neither is in 1041.
- Plus whatever the steady-state check shows: the compaction reasons (`noCustodyKey` and `noOwnedHead` replacing `ledgerHit` from 22:09), the peer's lane re-attach bursts
  without a `peer disconnected` line, and the hang burst at the end of a long build.

Follow-ups (carry forward, in addition to the 1040 list above):

- The two first-attach resets after the 20:36:54 reconnect (updated 2026-11-10: it was atlas's own relaunch, not a reconnect without one). 0DF65D06 is explained and expected.
  CAAF084B stays open: either a large reset interrupted by the 1039 stop left `apply-intent.json` or a dropped cursor, or the first 1040 pass swept the lane in
  `collectEarlierLanes` before the ledger and candidates loaded. Atlas's log from 20:35 to 20:38 decides it (needs admin-group log access on atlas), or the lines in the 1041 watch list on the
  next relaunch.
- Reset window totals undercount lane traffic (3.9 MB logged against 63 laneFrames over 1 MiB and a 16.2 MB queued peak).
- The stale `end=refused:notDesignated:standby` label on the lanes footprint line after a lane attaches.
- Each catch-up retire still builds the whole retention inventory on the main actor (hydrangea's `retireDurabilitySession` should take the project from its caller).
- The GC graph cache has no shutdown flush (deliberate: nothing is added to quit while the atlas exit hang is unexplained) and no node-level setting for its kill switch beyond the
  environment variable. Correction 2026-11-10: the atlas hang is now explained and is unrelated to the quit path (a Sparkle authorization wait, see '2026-11-10 atlas capture with a dedicated key (Canary 1040)'), so the reason for leaving the flush out no longer holds. Wiring a bounded flush of the GC graph cache at quit is open again as an engineering item for the next wave; it is a proposal, not a decision.
- The publication fold's `Set` building and record hashing remain (about 100 samples per commit); cold start still encodes each project's arrays once.
- The two-hour hydrangea Darwin builds (7,840 s for this one).
- The atlas hang reports must be pulled again once the ssh agent answers; every atlas item above stays not observable until then. Correction 2026-11-10: the reports were read that day with the dedicated key (see '2026-11-10 atlas capture with a dedicated key (Canary 1040)'); the remaining atlas items are still not observable, now because the `services` account cannot read atlas's unified log (admin-group access is with the owner, open question 11).
- `OrchestraRestartRecoveryTests.secondRelaunchBriefsNobody` joins the Darwin load-sensitive list.
- Closed by this wave: T1 (the multi-client control socket), the S3 `canShareState` gate and the stray knowledge-store move-aside command. Still open for the owner: run `make
  move-stray-knowledge-stores` (dry run first), the two-Mac drill, and the T0 agent install and `--check`. The 1040 soak was not clean at launch, so whether 1041 is the soak that
  turns archive mutations on is the owner's call.
- Track V wave V0 ran on 2026-11-10, from this session, once the 1040 wave was committed; see the next entry, '2026-11-10 Track V V0 measurement spike'.

**2026-11-10 Track V V0 measurement spike (`docs/spikes/VAULT_V0_RESULTS.md`).** The owner lifted the no-VM rule once and the
supervisor ran wave V0 from the Orchestra session: the Linux desktop VM first, then the macOS VM, one at a time, each booted once
and killed afterwards, with the probe kit under `docs/spikes/vault-v0/` and a critic pass over every conclusion against the tables,
the scripts and the guest agents' source. The orchestrator did not crash. The exception is spent and the no-VM rule stands again.
Nothing is built or committed; the results document, the kit and the plan edits are uncommitted on the branch. Measured on Safari
and macOS 27.0, Chrome for Testing 156 and Firefox 159 on macOS, and Firefox ESR 140 and Chromium 149 on Linux (GNOME, Wayland,
arm64); other versions and browsers are not measured.

- macOS:
  - A real password input is `AXTextField` with subrole `AXSecureTextField` in all three browsers, in a cross-origin iframe too; the
    CSS look-alike has no subrole, and in Firefox its value reads as bullets, so the subrole is the load-bearing check.
  - `AXURL` on every `AXWebArea` gives the origin for the top document and the iframe.
  - AX set works in Chrome and Firefox (trusted `input`, the React-style page took it) and not in Safari (no `input` event, the
    controlled input reverts), so the fill mode is chosen per browser up front. `CGEventPostToPid` typing works in all three but
    delivers to background apps, and Safari's "Save Password?" sheet took the keys three times while the field reported
    `AXFocused=true`, so the gate compares the app's `AXFocusedUIElement`.
  - Firefox replaces the field on every show-password flip. Chrome keys sit in the per-product domain
    (`com.google.ChromeForTesting` for Chrome for Testing, not its bundle ID). Forced managed preferences closed the measured
    DevTools, Apple Events JavaScript and debug-port paths and a non-admin user could not undo them; `defaults write` into Managed
    Preferences created no file, so the keys ship as a configuration profile.
  - The page's own show-password control stays open at Tier B (`ax_press` then `ax_dump`, or a screenshot), as does the TCC Automation
    prompt, which was clicked through computer use.
- Linux:
  - A real password input is `password text` in both browsers; origin is `DocURL` in Firefox and `URI` in Chromium; the look-alike
    is `entry` but its Text reads as bullets.
  - `SetTextContents` is dead: Firefox returns success and changes nothing, Chromium has no `EditableText` on inputs. xdotool cannot
    reach Wayland-native browsers. The only working fill is uinput typing after an AT-SPI focus, which follows compositor focus, so it
    needs the input lock and a frame `active` plus element `focused` check before and after. A same-user AT-SPI keystroke listener
    saw the typed keys.
  - Chromium's DevTools and debug-port keys worked. Firefox ESR 140's `DisableDeveloperTools` left the WebDriver BiDi port open and
    it read the filled value (Firefox 159 on macOS closes it; version versus platform is not isolated). Today's Linux base is
    Tier C: `agent` has `NOPASSWD:ALL` and group `input`.

What changed in the vault plan (`HYDRANGEA_CREDENTIAL_VAULT_PLAN.md`): V0 is marked done; §3.5 to §3.7 state the measured checks,
keys and executor paths; §8 items 7 and 9 are returned to the owner with a proposed revised shape beside the approved text; §6 gains
proposed estimates V5 6 to 7, V5b 4 to 5 and V6 3 to 4 (core 49 to 52, an estimate, pending the owner); §10 gains Q16 to Q25,
undecided. V1 and V2 do not touch the returned items; V3's executor contract parts, V5 and V6 wait for them.

Two guest-agent defects found, scheduled for the next wave as ordinary fixes (vault plan §9, "Found during V0"):

- The macOS agent's `ax_dump` reads `NSWorkspace.frontmostApplication` on a connection thread while the main thread never runs its
  run loop (`Ops+AX.swift:37-41`, `main.swift:54`), so it dumped Safari while Firefox was frontmost and then a dead Safari pid.
- The Linux agent's `ax_set_value` returns `{"ok":true}` with no effect on Firefox (`main.rs:542-564`: no `GetInterfaces` check, the
  returned boolean discarded, no read-back).

Now with the owner: §8 items 7 and 9 as returned; the proposed estimates; and the ten new questions (vault plan §10 Q16 to Q25):
macOS fill mode per browser (Q16), Linux uinput typing at Tier C (Q17), excluding Firefox ESR from Linux Tier B (Q18), a separate user
for the Linux key and typing helper (Q19), redaction and the reveal toggle (Q20), the browsers' password managers off (Q21), fills
only to code-identified browsers (Q22), a per-keystroke focus check (Q23), watch duration (Q24), and a PPPC Automation pre-deny (Q25).
Not measured and carried into V5b, V5 and V6: Google Chrome itself, the red-team pass, a configuration profile and PPPC, real React
and Vue, and a Linux browser popup taking the keys.

**2026-11-10 atlas capture with a dedicated key (Canary 1040).** The first atlas capture since 1038, taken at about 13:20 PST
(both Macs keep PST). It answers some of the questions the 1040 soak entry left open and corrects two statements in it and one in
the 1039 entry. Nothing is built or committed from it; the engineering items are for the next wave.

Access. The host's 1Password ssh agent cannot prompt for a background shell: sign requests from the app's helper shell waited
exactly 60 s and failed with `communication with agent failed`, which is why every capture since 1038 was host-only. This capture
used an ssh key the owner generated for this session, with the agent bypassed, signing in as `services@atlas` (the app on atlas
runs as `services`).

What `services` can and cannot read:

- Works: the process probe, process facts, `sample`, `lsof` and the hang reports.
- Does not work: the unified log. `/usr/bin/log show` fails with `Could not open local log store: Operation not permitted`,
  because `/var/db/diagnostics` is `root:admin` 0750 and `services` is not in `admin`. No atlas log line exists for the 1040 run.
- What would open it: a login in the `admin` group on atlas, or an admin running `sudo log collect --last 24h --output
  <dir>/atlas.logarchive` and making the archive readable to `services`. This is with the owner.
- So not observable here: standby set-asides and the coverage cap lines, `lanes: retained` and `lanes: resumed`, GC pass and
  schedule lines, launch laps and `db read waited`, footprint lines, and compaction reasons.

Process facts at 13:20. Atlas runs Canary 0.10.21 (1040), pid 17357, launched 2026-11-09 20:36:54.925 (the bundle was installed at
20:36:53). It is not on 1041. RSS 944,704 KB, footprint 827 MB (peak 1.9 GB), 16 threads at the probe, 156 open files, lifetime
CPU 17.3%, load average 4.30. A hang report header (`hang-2026-11-09T23-38-44Z.txt`) names `0.10.20 (1038)` for the launch at
15:02:37 on 2026-11-09, so atlas ran build 1038 from about 15:02 to 15:38 that day (1038 and 1039 share marketing version 0.10.20).

Relaunch correction. Atlas's launch time is the same second the host logged `peer disconnected: atlas` (20:36:54). The 20:36:54
reconnect was atlas's own update relaunch from 1039 to 1040, not a network event, so the 1040 soak entry's 'no sign atlas
relaunched' was wrong. The atlas process has not changed since, so the later re-attach bursts on the host (21:13 onward) are not
atlas relaunches; what caused them is still not known.

The two `reset:first-attach` lanes. How the protocol decides: the owner answers `first-attach` only when the follower's attach
request carries no cursor (`LanePublisher.attach`). A follower persists `epoch`, `appliedOpSeq` and `entries` in `lane.json`
(`LaneReplica.persist()`) and reads them back in `LaneReplica.init`. The cursor is nil when there is no `lane.json`, its subject
differs, `apply-intent.json` is found (a reset stopped half-way), a destructive replica had a pending reconcile, or `dropCursor()`
ran. On-disk evidence on atlas, from names, sizes and dates only:

- The five sibling lanes that got `stale-cursor` have state from the 1039 run, with `lane.json` rewritten between 20:37:10 and
  20:37:59.
- Lane 0DF65D06 is explained, and it is the expected one-time result of the first 1040 launch. It is new at 20:37:07 to 20:37:08
  as a staged lane under `sessions/0DF65D06-.../state`, and its unstaged `lanes/0DF65D06` directory is gone. With 1040's ranked
  coverage atlas became the elected standby for it, `stagedReplica` staged it at its final path and removed the unstaged lane from
  the earlier run. A new replica has no `lane.json`, so `first-attach` was the only possible answer. Not a defect.
- Lane CAAF084B is not explained. `lanes/CAAF084B` holds a 1.5 MB `lane.json` that is rewritten continuously, but its `native`
  directory was created at 20:38:18 while its siblings' date from 1039.

For CAAF084B, kept separate:

- Proven: it got `first-attach`, so its attach request had no cursor; the lane state on atlas was recreated around 20:38 and not
  carried over like its siblings'; the 20:36:54 event was atlas's own relaunch.
- Likely: one of two causes below. Both are consistent with the disk evidence.
- Unknown: which one. Only atlas's log between 20:35 and 20:38 decides it.
  - (a) The 1039 process was stopped by the update while a large reset, held behind the 6.5 MB connection backlog that followed the
    host's own relaunch at 20:35:11, was in flight. That leaves `apply-intent.json` or a dropped cursor.
  - (b) The first pass of 1040 swept the lane in `collectEarlierLanes` because `retainsEarlierLane` returned false before the
    ledger and the candidate set had loaded. In that case the fix is to defer the sweep of an unfollowed lane that has a cursor
    until `standbyCandidateSessions` is loaded and the owner has had one pass to name it.
- What to look for on the next atlas relaunch with the host up: `lanes: resumed session` for both lanes or a `stale-cursor` reset,
  never `first-attach`. A `lanes: removed session CAAF084B... lane from an earlier run` line without a `lanes: retained` line would
  prove (b).

The atlas hang reports are Sparkle authorization waits, not exit hangs. Atlas has ten hang reports, one per Sparkle update for
builds 1030 to 1039, all with the same main-thread stack: `NSApplicationMain` -> main-queue block -> Sparkle ->
`AuthorizationCopyRights` -> `xpc_connection_send_message_with_reply_sync`. Sparkle 2.10.0 (`SUInstallerLauncher.m`) asks for
authorization on the main queue when the bundle or its parent folder is not writable by the user
(`SPUSystemNeedsAuthorizationAccessForBundlePath`). On atlas `/Applications` is `root:admin` 775 and `services` is not an admin, so
every update waits on authd for the `authenticate-admin` right; how it gets approved on atlas was not determined. The estimate is 2
to 10 s per update and 6 to 15 s before the next launch. The app has not begun quitting at that point. Nothing in the 1040 or 1041
waves touches it, and the decision to add nothing to the quit path is unrelated to this wait. The smallest fix is operational and
with the owner: run atlas's Canary from a folder `services` can write, for example `~/Applications`, so Sparkle uses the user domain
with no authorization call. Optional code change for a later wave: in `AppUpdater.installSidebarUpdate` and
`installUpdateFromSettings` (`Sources/NucleicApp/AppUpdater.swift`), check that the bundle and its parent are writable before
replying `.install`, and show that the update needs an administrator instead of blocking the main thread.

The git burst. Observed: a 5 s `sample` of atlas at about 13:20 held 109 `hydrangea.gitrunner.waitpid` threads (thread count 16 to
424). 83 of them were in `GitRunner.runStreamingInput` under `HydrangeaRestore.applyProjectHistoryWithActivity` <-
`HydrangeaService.applyFollowedPinObjects` <- `HydrangeaNodeDurabilityPort.applyFollowedPinObjects` <-
`HydrangeaNode.makeConvergenceEnvironment`, spawning `git index-pack --fix-thin --stdin` per history segment. Otherwise the app was
near idle (main thread about 22% of one core in SwiftUI AttributeGraph). A follow-up investigation read the code and sampled atlas
and the host again. Paths are under `hydrangea/Sources`.

- Proven, trigger and call path. `HydrangeaNodeConvergence` runs `tick()` every 2 s (`followInterval`,
  `HydrangeaNode/Convergence/HydrangeaNodeConvergence.swift:96`), and `tick` calls `followPass` (:192), which walks every local
  project serially through `followOnce` (:221) into `converge` (:237). A pushed project-level history or root head also runs
  `followHeadAdvance` (:210) on one serial head task, and `convergeBeforeIntegration` (:301) loops on `converge` before each
  integration (its only caller is `Sources/NucleicCore/AppStore+ProjectConvergence.swift:783`). `converge` runs per namespace and
  per foreign-writer pin, keyed `project|namespace|writer` (:245), and skips only when `applied[key]` equals `history.manifestID +
  "/" + rootCheckout.manifestID` (:249-250). `applied` is in memory (:106) and is written only when `follow()` returned `complete`
  (:257-259). `follow()` takes the project's integration writer lease (:317-325), and `followHoldingLease` (:332) calls
  `applyFollowedPinObjects` through `HydrangeaNode+Convergence.swift:133`, `HydrangeaNodeDurabilityPort`,
  `HydrangeaDurabilityRuntime.swift:850` and `HydrangeaProjectMaterialization.swift:1088`. That builds a `HydrangeaRestore` with no
  `chainMemo`, so every chain walk re-reads every manifest. Every node runs the loop, but `followablePins` returns only writers
  other than `ownerDeviceID()` (`HydrangeaService.swift:2100-2101`), so the Mac holding foreign writers' lanes does the work, which
  is atlas.
- Proven, processes per follow. `applyProjectHistoryWithActivity` (`HydrangeaRestore.swift:455-481`) walks the chain to its
  parentless start (`chain`, :924), calls `missingShards` for every manifest, then `apply` for every segment of every capture group
  (:468-476). `apply` (:966-985) spawns `git index-pack --fix-thin --stdin` through `runStreamingInput` (:971) unless the manifest
  has no shards. `applyRootCheckoutObjectsWithActivity` (:505) then calls `apply` for every manifest in the root-lane chain (:532).
  Then `verifyPromisedTips` (:480) runs one `cat-file -e` per distinct tip and one `rev-list --objects --missing=print`, and
  `verifyPinnedCheckoutObjects` runs `cat-file`. One follow therefore spawns H + R `index-pack` children one at a time (H history
  segments with shards, R root-chain packs) plus about B + 1 verification children (B distinct branch tips). Nothing remembers an
  applied segment or manifest per repository and there is no `cat-file` pre-check. The result is idempotent, but each segment
  still costs a spawn, a shard fetch and decrypt, and a pack hash. The reusable probe `pinRemainsApplied`
  (`HydrangeaRestore.swift:601`) is used only by the materialization path.
- Proven, the host git cap does not cover it. `runStreamingInput` (`Support/GitRunner.swift:400`) never takes a spawn slot
  (documented at :139; there is no `acquire` in the body), so neither `HydrangeaHostGitCap` nor the 6-slot in-process gate
  (`maxConcurrentSpawns`, :140) applies to `index-pack`, although the cap is installed (`BackgroundService.swift:263-267`, limit 6,
  `maxWait: 2`). Where it does apply the cap is soft: `HydrangeaHostGitCap.acquire` returns nil after `maxWait`
  (`HydrangeaHostGitCap.swift`, about lines 100-115) and the caller proceeds on the in-process gate alone. 1040 already had the cap
  installed, so `maxWait` plays no part in this path.
- Proven, the thread arithmetic. A streaming child costs 4 threads (waitpid, two drains, `stream-stdin`) and a `run` child costs
  3; 83 x 4 + 26 x 3 + 16 is about 426 against the sample's 424. So the sample did hold about 83 live streaming children, and
  nothing in the process limits them.
- Measured on atlas (1040, pid 17357), 13:37 to 13:52. Loop 1 13:37:01-13:40:02 at 2 s (90 samples): threads 11-18, 0 or 1 live
  git children (about 45% of samples had 1), `index-pack` only. Loop 2 13:40:15-13:50:17 at 5 s (119 samples): threads 11-20, 0
  children in 64 samples and 1 in 55, never 2. A 0.2 s probe at 13:52:19-13:52:23 saw 12 consecutive `index-pack` children in about
  4 s. No burst in 13 minutes: the maximum was 1 child and 20 threads, and each child lived 1 s or less. Every sampled child ran in
  `/Users/services/.nucleic/control/nucleic` with `index-pack --fix-thin --stdin` and no `GIT_OBJECT_DIRECTORY`, so it is the
  restore apply and not the compaction staging. No `cat-file` or `rev-list` child appeared in any sample. The 5 s loop saw 55
  distinct pids (at least 5.5 per minute); at about 45% duty and about 3 per second while active, the estimate is on the order of
  80 per minute, which is an estimate and not a count. The repository's object store holds 624 packs (735 MB) and the newest
  `.pack` is dated 13:02, so re-applying creates content-addressed duplicates and adds no files. App CPU moved 19.2 to 30.1% over
  loop 1 and 62.0 to 71.9% over loop 2, RSS about 1 GB, load average 4.4 to 5.1.
- Measured on the host (1040, pid 29393), 13:40:37-13:42:38 at 2 s: 0 git children in 60 of 61 samples (one `git add` for 2 s),
  threads 16-21, app CPU 84.5 then 61.0%. In the last 2 h of its log, excluding `CMDTRACE`, 1762 lines, 51 in the `convergence`
  category (lane attach, standby and archived notes only), and 0 matches each for `converge-follow`, `writer waiting`, `objects not
  applied`, `follow failed` and `git host cap`. The 1040 build emits no line for a pinned-history apply. The host's log does show
  atlas re-attaching as standby for about 8 sessions at 13:17:50, 13:18:37 and 13:19:18 with `outcome=resume`, in the minutes
  before the sample.
- Does 1041 change it: no. The only 1041 change on this path is the `git host cap: waited ...` notice sink, which stays silent for
  ungated calls, so 1041 behaves like 1040 here.
- Likely, the steady drip is a defect. On atlas, a pin whose identity keeps changing, or whose follow keeps returning incomplete,
  is retried every 2 s with a full re-apply. The strongest code evidence is the comment at :350 ('a deferred root is retried every
  pass') together with `applied[key]` being set only on `complete`. The pattern of about 12 consecutive children per 4 to 5 s fits.
  The cost is roughly 80 `index-pack` processes per minute on atlas, each decrypting and streaming a shard, against zero on the
  host. The identity memo does skip an unchanged complete pin, so 'every follow re-applies every segment' holds only when the pin
  changed or the follow came back incomplete; there is no per-segment memo.
- Not established. The 83-way burst was not reproduced and the code gives no path to 83 concurrent `applyFollowedPinObjects`:
  within a follow the children are sequential, follows are serialised per project by the writer lease, and the loop and head task
  are serial. Swift async frames are not on thread stacks, so the sample's attribution to `applyFollowedPinObjects` cannot be
  confirmed from code. A candidate is the per-session callers, which share no project-level limit and each walk the history through
  the same ungated `index-pack`: `restoreWorktree` (`HydrangeaReplicationProducer.swift:1211`, `HydrangeaDurabilityRuntime.swift:905`),
  resuscitation (`HydrangeaSessionResuscitator.swift:545`) and `redirtyExistingWorktree` (`AppStore.swift:7360`). Atlas re-attached
  about 8 standby sessions in the minutes before the sample, which fits, but this is a hypothesis; a thread-name dump taken during
  a burst would separate it from the follow path. It is also not known whether the apply never reaches the verify step or throws
  first and is retried (no `cat-file` or `rev-list` child was seen); atlas's `objects not applied: ...` note would settle it.
  The queued callers can also re-apply an identical pin one after another, because the identity check at :250 runs before the
  lease and is not repeated after it.

Proposed patch, an item for the next wave, not implemented. Do not put `index-pack` under the 6-slot gate: `GitRunner.swift:139`
documents why, and the host cap is soft after `maxWait`.

1. `HydrangeaNodeConvergence.swift`: keep objects separately from completeness. Add `appliedObjects[key] = (identity,
   HydrangeaPinnedCheckoutObjects)`, set when `applyFollowedPinObjects` succeeds and not only when the follow is complete. In
   `followHoldingLease`, when the stored identity matches, skip the apply and run one probe first, through a new environment
   closure `pinObjectsPresent(pin, objects, path)` that wraps `pinRemainsApplied` or one `git cat-file --batch-check` over the
   three objects and the tips. Re-read `applied[key]` after the lease is taken so queued callers do not re-apply the same pin.
   This alone should end the retry-every-2-s drip.
2. `HydrangeaRestore.swift`: in `applyProjectHistoryWithActivity`, start with `pinRemainsApplied` and return without spawning packs
   if it passes. Keep a per-repository memo of applied manifest ids, keyed by the repository's resolved path, so a root chain that
   only grew re-applies just its new suffix. Give `applyFollowedPinObjects` the `chainMemo` it lacks.
3. Invalidation: drop the memo when the repository path or its resolved path changes or `.git` is recreated, when the pin's
   `keyGeneration` or `ownerGeneration` changes, when `store.contentRemovalGeneration` moves, on app restart (the memo is in
   memory), and when the probe fails (a tip missing after a gc or prune), in which case the full apply runs.
4. Failure mode: `verifyPromisedTips` and `verifyPinnedCheckoutObjects` stay unconditional, so a wrong memo can only cost a retry.
   On `promisedTipMissing` or `connectivityCheckFailed`, clear the memo and run the full apply once. Correctness rests on git's own
   connectivity check and not on the memo.
5. Optional hard limit: a separate small streaming gate (about 2, in-process, first in first out, no fallback) around
   `runStreamingInput` when `args.first == "index-pack"` in `GitRunner.swift`, so any future fan-out is bounded without touching
   the 6-slot gate.
6. Tests: `Tests/HydrangeaNodeTests/Convergence/HydrangeaNodeLanesWave4Tests.swift` and
   `Tests/NucleicCoreTests/AppStoreProjectConvergenceDelegateTests.swift` for `followPass` (every node test fakes
   `applyFollowedPinObjects` as `{ _, _ in nil }`, so none can see a repeat apply; add a counting fake with a deferred pin across
   several ticks and assert one apply); `Tests/HydrangeaCoreTests/HydrangeaSnapshotRestoreTests.swift` for the memo, the skip path
   and invalidate-then-full-apply; `Tests/HydrangeaCoreTests/HydrangeaServiceTests.swift` for `followablePins`;
   `Tests/HydrangeaConvergenceTests/ProjectConvergenceFollowerTests.swift` for deferred roots; and
   `Tests/HydrangeaCoreTests/GitSpawnGateTests.swift` for the optional gate.

Update 2026-11-10: the steady drip is established as a defect and fixed, and the cause is proven (a dirty root checkout with a live
root lane never counted the follow as complete); see '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1', 3d. The
83-way burst remains not established, and the `index-pack` gate (item 5) is still open.

Log line for the next soak, from `followHoldingLease`, throttled to one per 10 s per project like `GitHostCapWaitNotices`:
`convergence: apply project=<name> writer=<id8> history=<manifest8> root=<manifest8> segments=<n> packs=<spawned> skipped=<k>
reason=<applied|memo|probe-failed|deferred-retry> ms=<elapsed> pass=<n> (+<m> more in 10s, packs=<p>, maxPacks=<q>)`. Add live
streaming git children and total git children to the footprint line, so a burst shows directly without sampling.

Open after this capture:

- Owner: log access on atlas for this session's key (open question 11a); moving atlas's Canary to a user-writable folder (11b).
- Engineering, next wave: the pinned-apply memo and probe above (items 1 to 4, with tests), and optionally the streaming gate
  (item 5); the CAAF084B cause, decided from atlas's log on the next relaunch and, if (b), the deferred sweep in
  `collectEarlierLanes`; the optional `AppUpdater` writability check; the per-session `index-pack` callers if a thread dump shows
  them as the 83-way source; and what caused the host's later lane re-attach bursts, which were not atlas relaunches.
- Engineering, next wave: a bounded flush of the GC graph cache at quit (open again: the atlas hang is explained and unrelated to the quit path; a proposal, not a decision).

**2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1 (`a02a4ab0a1`, `d44d1ff004`, `77e5e0a050`, `b25cb6d603`, `3af79a31d4`, `22aebbdc26`, `f57ccf8aea`).**
What Canary 0.10.22 (1041) showed on both Macs, the defects the soak and the hang reports exposed and the fixes for them, and the
two planned slices built in the same wave, Track T T2 and Track V V1. The commits are on `nucleic/tidy-coral-lynx-jkxd`: vault V1,
Track T T2, storage, convergence, token proxy, lanes and app, in that order; each section below names its commit.

How it was captured. Both Macs moved to Canary 0.10.22 (1041) on 2026-11-10 (both keep PST): octopus pid 66041 at 15:03:39; atlas
pid 5026 at 15:02:37, after a machine reboot at about 14:51 and a 90-second login-item launch of build 1040 (pid 2406, 15:01:09 to
15:02:37) that the updater replaced. Atlas was captured as `services` with the dedicated key; the owner made that account an admin the
same day, so its unified log is readable. The first capture ran 15:06 to 15:17 (14 minutes in; its files were lost when the
supervising session restarted). The second ran 16:23 to 16:30 (80 minutes in, no relaunch on either Mac). Atlas's log store reaches
back only to about 05:36 on 2026-11-10, so no Nucleic line survives for the 2026-11-09 20:30 to 20:45 window.

The 1041 watch list, one item at a time. Verdicts are PASS, FAIL or NOT YET OBSERVABLE.

- Launch on octopus, PASS: `startSyncServer phases: prepare=81 ms install=796 ms quarantine=53 ms recompute=496 ms nodeStart=2145 ms
  ... sinceLaunch=9861 ms` (1040: `quarantine` 1,743 ms, `sinceLaunch` 29,026 ms); `reconcile.transferEngine=11 ms`. Atlas:
  `nodeStart=1839 ms` and `reconcile.transferEngine=0 ms`, but `install=30004 ms` and `sinceLaunch=33765 ms` are a FAIL (cause in
  3b).
- `db read waited`: 0 lines on both Macs. `git host cap: waited`: 0 lines. The retire catch-up drain logs nothing, so the absence of
  read floods could not be told apart from the drain not running; a log line is added this wave (3f).
- Publication, PASS: on octopus `ledgerWrites` went 3 to 34 with `ledgerRecordsEncoded` 106,595 to 106,626 between 15:04:41 and
  15:16:41 (one record, one page encoded and one reused per write), and was 106,801 at 16:22. Publication frames were about 0% of busy
  samples 3.5 to 5 minutes after launch (1040: about 30% of a core).
- GC and the graph cache, PASS with one reworded item. Every project logged `gc graph cache: ... ignored (missing)` then `saved`
  (octopus 39E59D6F: 293,545 nodes, 30,250,046 B in 56 ms; atlas: 277,152 nodes, 28,558,816 B), about 103 B per node on disk against
  about 336 B per node in memory. First passes peaked at 204 MB (octopus) and 202 MB (atlas) for 39E59D6F, against 2,515,682,792 B
  on 1040. Second-round passes an hour later were `skippedUnchanged` (3 to 70 ms) or cheap, except 39E59D6F, which decoded 1,992
  manifests yet took 64.3 s on octopus (24.5 s warm, 39.8 s tail) and 52.3 s on atlas (30 s tail). The tail is 30 to 40 s, not about
  10 s. Most completed passes report `peakPhase=tail` with a small peak, so the watch item is restated as 'peak below 300 MB'. No
  `abortedAt=tail`. Atlas 39E59D6F did not complete with `tailWaitMs>0`: it met the activity lease at entry instead (`skippedBusy
  busy=activityLease`, twice) and completed within 2.5 minutes. `loaded` and `cacheSeeded` are NOT YET OBSERVABLE (no second 1041
  launch).
- Memory, no growth trend in 80 minutes. Octopus reached 1.65 GB at launch before any GC ran (`hydration chats=17`, then
  `durability-pass`), sat at 1.4 to 1.7 GB from 15:30 to 16:12, and its run high was 2.26 GB during a `durability-pass` at 16:20 with no
  GC running. The graphs the GC keeps between passes total about 151 MB. 0.3 to 0.7 GB of the footprint is compressed memory. Open
  descriptors rose to a peak of 353 at 15:34 and settled at 254 to 286. Atlas is level at 690 to 780 MB; its 1040 run was flat at
  0.63 to 0.77 GB for the hours observed.
- Usage walk on octopus 39E59D6F: 48.3 s active (1040: 56.2 s), PASS.
- Compaction, explained. `noCustodyKey` means the project key lookup threw (`custodyKeyEnsured`); it is the same projects the GC
  reports as `skippedKeyMissing` (E265F9C4, E4EF3E1D, F73E7191). `noOwnedHead` means this Mac holds no history head for that archived
  session under its own device id and the current owner generation. Both appear when a newly archived session of such a kind enters
  the 16-candidate window (each burst follows a `backoff reset to 1 min (new candidate: archived N -> M)` line) and are gone on the
  next sweep. Harmless. The 1040 shift after 22:09 on 2026-11-09 is consistent with the window then being made of such sessions
  (inference).
- Standby coverage. Atlas: 0 `standby: set aside` on 1041 and in 12.5 hours of 1040, and `coverage card capped at 256, dropped <n>
  sharers` with n from 67 to 72, PASS. Octopus FAIL: two set-asides at 15:06:13 for sessions 0DF65D06 and CAAF084B (`after 120 s
  without coverage ... held out 600 s`), cause in 3a.
- `project settings: peer ... does not advertise canShareState`: 0 lines on both, PASS. Track T T1's control socket: NOT OBSERVABLE
  (no `hydrangead` runs on octopus).
- Relaunch behaviour. The 1040 process (pid 2406) retained and resumed all seven standby lanes by cursor (`lanes: retained session
  ...`, `resumed session ... (cursor ...)`; octopus: `resets=10 first-attach=0 stale-cursor=10`). The 1041 process then lost all
  seven (3a). The question the previous entry left open, why CAAF084B took `first-attach` on 2026-11-09, stays undecided because no
  Nucleic line survives for that window. Candidate (b), the sweep, is now less likely, because the same 1040 code retained and
  resumed that lane on a cold relaunch.
- Hang reports: none on 1041. Eleven earlier reports were analysed (3c).

Defects found and fixed in this wave (each section names its commit). Paths are under `hydrangea/Sources` unless they start with
`Sources/Nucleic`.

3a. Standby lanes lost at a relaunch (`22aebbdc26`).

- Evidence. On atlas the 1041 process opened all seven lanes with cursors at 15:03:13 (`standby: covering session ... gen=1`), then
  at 15:03:14.149 logged `lanes: session lanes for d16b...: 0 lanes, 0 sessions` and `stop session <id> unwanted: the session left the
  ledger (archived, removed or tombstoned)` for all seven. Octopus's 2.8 MB `sessionList` arrived at 15:03:19.8. Every lane then
  attached with no cursor: seven `outcome=reset:first-attach`, 3.09 MB of reset bases plus 15.9 MB of missing chunks, and 85
  `reset:first-attach` lines by 16:23.
- Cause. `HydrangeaResuscitationLedger.reconcile` removed every candidate of a peer that was `connected` but whose session list had not
  arrived (`PeerClient.PeerPresence.sessions` is empty until `.sessionList` is applied), and `followTick` then discarded the lanes.
- Fix. `PeerPresence.sessionListReceived`, `HydrangeaResuscitationPeerView.listed`, and reconcile only `where peer.connected &&
  peer.listed`. A node backstop holds the lanes for 30 s when an owner that offered at least two candidates offers none in one pass
  while this host holds at least two cursor-bearing standby lanes for it: `lanes: holding <n> standby lane(s) of <owner8>: all
  candidates vanished in one pass`.
- Second defect in the same event. The relaunched owner refused standby attaches as `notDesignated` at 15:03:50, before its first
  election (it named atlas at 15:04:12). The follower held each refusal for `laneRefusalHold` (600 s) and planned a shared group under
  a sharer the owner never names, so 0DF65D06 and CAAF084B had no standby until about 15:16:45 (the two set-asides). Fix: the owner
  defers a standby attach while nobody is named, its election has not run for that session and the service started less than 60 s ago
  (`... role=standby held: no standby named yet ...`), ending in a normal serve or the normal refusal. The follower does not hold a
  `notDesignated` that arrives within 30 s of the owner's connection coming up, clears a refusal once a summary names this host, and
  never plans a group under an unnamed sharer.
- Also. The footprint line's stale `end=refused:notDesignated:standby` is cleared when an attach is served. `lanes: resets for ...`
  gains `missingBytes=<n>` and the open window is flushed at stop; the summary had undercounted (one window logged 6,617,382 B against
  6,308,041 B of resets plus 2,259,423 B of missing chunks it did not count).

3b. Atlas launch stalled 30 s in the durability install (`77e5e0a050`).

- Cause. `HydrangeaShardStore.restoreUsageAccount` deleted `usage-account.json` on restore, and a restored-but-unverified account is
  never written back. The 90-second process therefore consumed the files, and the next launch ran strict usage walks inside install
  (`usage walk: project=39E59D6F files=545930 ... elapsedMs=27830 ... chunks=0`). The six-hourly reconcile ran the same strict walk in
  one actor turn.
- Fix. A restore keeps the file and removes it before the first mutation of that project (unlink and directory fsync before the
  mutation can reach disk). Production stores run in a deferred measurement mode (`usage: measurement deferred (no inline strict walk)
  root=<dir>`) in which an unmeasured project is unknown, never zero: budget accepts nothing new for it, admission defers, eviction
  is refused, and the chunked paced walk measures it. An absent store root counts as zero.
- This reverses the earlier single-use-restore decision (`aef2247c8`) on purpose. Residual, as the author listed it: the trace
  store's auxiliary `strictUsage()` still returns nil while unmeasured, so the combined total undercounts for that period, and
  `Policy.mainUsageBytes` returns `UInt64.max` as an unknown sentinel because its signature is public (an SDK question for the owner).

3c. Main-thread hangs. Eleven reports from 2026-11-09 and 2026-11-10 fall into four causes.

- (A) Machine saturation during long builds, seven reports on octopus. The app's own share was lane capture reading every extended
  attribute of every entry through `FileManager.attributesOfItem` in `LaneCapturer.walkListing` (919 `getxattr` samples in one
  report). Fixed by classifying with one `lstat`; the background flush's capture task now runs at `.utility` (`22aebbdc26`).
- (B) A synchronous CacheDelete round trip on the main actor, two reports on octopus: 784 of 784 main-thread samples under
  `HydrangeaService.reevaluateBudget()` -> `defaultVolumeFreeBytes(at:)` -> `CacheDeleteCopyAvailableSpaceForVolume`, at least 1.8 s on
  a quiet machine, every 10 s tick. Fixed by `HydrangeaVolumeFreeCache` (value at most 60 s old, refreshed off the main actor), which
  logs `budget: volume free query took <ms> ms (off the main actor)` when a refresh exceeds 1 s (`77e5e0a050`).
- (C) The Sparkle authorization wait on atlas, one more report at the 1039 to 1040 update. Addressed by the owner's admin grant and by
  a guard in `AppUpdater` that does not start an unattended install when the app folder is not writable: `update: install needs an
  administrator (app folder not writable); not installing automatically` (`f57ccf8aea`).
- (D) A Keychain read on the main actor, one report on atlas (1.5 s): `AppStore.localRunnerPresence()` ->
  `HydrangeaKeyCustody.lookupKey` -> escrow recovery for a slot whose key this host lacks, on every presence publish. Fixed by a 60 s
  negative cache for recovery misses in `HydrangeaKeyCustody`. The cache is consulted only on the presence path
  (`AppStore.localRunnerPresence()`, through an explicit tolerant lookup); every other lookup still attempts recovery, delivery paths
  clear the cache, and a key write invalidates it. The first version cached every lookup and made a freshly delivered key invisible
  to a headless runner for up to 60 s; the Darwin test `headlessRunnerReloadsVaultAfterRestartAndMaterializes` caught it
  (`22aebbdc26`).
- The reporter (`Sources/NucleicApp/MainThreadHangReporter.swift`) now samples at `.userInitiated`, records the delay to the
  sampler's start and the load averages, labels a report by the signature with the largest share of main-thread samples (at least
  5%), and knows `cachedelete-on-main-thread`, `sparkle-authorization-on-main` and `machine-saturated`. A report had been tagged
  `reconcile-locks` for 1 sample in 212 (`f57ccf8aea`).

3d. The follower re-applied a pinned project history every 2 s (`b25cb6d603`).

- Proven. With a dirty root checkout (`deferredDirtyRoot`) and a live root lane (so no root replay), `followHoldingLease` in
  `HydrangeaNodeConvergence.swift` never counted the follow as complete, `applied[key]` was never set, and every pass re-ran
  `applyFollowedPinObjects`: one `git index-pack` per history segment, 16 to 25 s per pass holding the integration writer lease,
  about 80 spawns a minute on atlas under 1040, with `converge-marker` writers waiting behind `holder=converge-follow`.
- Fix. Objects applied are remembered separately from completeness. A pending pin retries only its refs (every 30 s, at once when
  the lane state changes or a head arrives). A failed follow backs off from 2 s to 60 s. The check is repeated after the writer lease
  is taken.
- Lines: `convergence: apply project=<name> writer=<id8> history=<m8> root=<m8> laneLive=<bool> outcome=<complete|refsPending|failed>
  ms=<n>`, `convergence: apply skipped ... reason=<refsPending|backoff> skipped=<n> nextRetryIn=<n>s`, and `deferredDirtyRoot
  laneLive=<bool>`.
- Not established: the one-off burst of about 83 simultaneous streaming git children at 13:20 under 1040. Most likely it was
  per-session materialization. An `index-pack` gate is left for the next wave.

3e. A local limit reported as an API rate limit (`3af79a31d4`).

- The model token proxy admitted 8 concurrent requests per inbound bearer (`ClaudeTokenProxy.LimitPolicy.phase1`), and every
  containerized agent sends the same bearer, so the cap was 8 in-flight model requests for the whole app. The ninth got an empty `429`
  with `Retry-After: 1`, which the agent CLI reports as `Anthropic API rate_limit (429)` and retries ten times. Log: `control socket
  request refused with 429: 9 connections open, service limit 128, token limit 8`, 37 to 48 a minute during fan-outs. More than
  fifteen worker agents lost turns in this wave.
- Fix. 64 per token on the model proxy only (service 128 and global 256 unchanged, `.approval` unchanged), a JSON body and a log line
  that name the local limit and the listener (`... refused with 429 by model-proxy (token-connection-limit, limit 64) ...`), and a
  transcript message that gains ` (local token-proxy limit)` when a local refusal was recorded in the last 60 s.
- Residual. Nothing separates one runaway container from the others on that listener (the right key is the per-container relayed
  socket); other listeners still log the default label.

3f. Smaller.

- The status feed parser (`Sources/NucleicCore/StatusFeed.swift`) compiled its regular expressions on every parse and re-parsed
  unchanged bodies every 30 s (6 to 8% of busy samples on atlas). They are built once and unchanged bodies are skipped (`f57ccf8aea`).
- `retire catch-up: drained <n> chats (skipped <k> unarchived) in <ms> ms` is logged at the end of the archive catch-up drain (`22aebbdc26`).

Planned slices built in this wave: Track T T2 and Track V V1. Both are verified on Linux and Darwin (see Verification).

- Track T T2 (grants and guest trust, the first mesh wire changes; `d44d1ff004`), following owner decisions l, m and n of
  2026-11-10 in `HYDRANGEA_NODE_TENANCY_PLAN.md`. Built:
  - Protocol (`HydrangeaProtocol/Sync`): `PeerKind.headless`; `DeviceTrust` (`member`, `guest`; an absent value reads as `member`);
    `DeviceGrant` (`mesh.view`, `mesh.dispatch`, `mesh.runner`, `credentials.receive`); the signed `GuestGrant` record in
    `GuestGrant.swift` (canonical CBOR, signing domain `hydrangea-guest-grant-v1`, limits of 16 grants, 128 projects and 64 kinds, 256
    bytes an entry); optional `trust` and `grant` on `PairedDevice` and roster entries; `Hello.requestedGrants`; `Welcome.grant`;
    `canHoldGuests` on both capability structs (`WireClientCapabilities.canHoldGuests` is the dialing side's, owner decision m), advertised
    by every T2 node.
  - Corpus: `fixtures/guest-grant/v1`, 17 generated files (the grant as JSON, CBOR, canonical CBOR, signature and signer key, and
    six tamper cases each with a `.verdict` file) beside a README, checked by `GuestGrantFixtureTests`. No existing wire vector
    changed: protocol-abi 545/545 and the control corpus are byte-identical.
  - Mesh: the seven roster rules in `MeshRosterMerge` and the new `MeshRosterFilter`, with the log lines in the 1042 watch list below
    (`mesh: roster from <8> ignored: sender is a guest`, `mesh: roster to <8> withheld ... guest member(s)`, `mesh: dropped guest`,
    `mesh: pinned ... as grantless guest`, `mesh: rejected forged member`); approval required for an inbound headless pairing.
  - Node: `HydrangeaNode.joinMesh(with:requestedGrants:requireGuestHolder:)` (refuses with `PeerPairError.hostCannotHoldGuests` only
    when asked to require a guest holder), `updateGuestGrant`, and `HydrangeaReceivedGrantStore`
    (`Sources/HydrangeaNode/Persistence/HydrangeaReceivedGrantStore.swift`), a received grant kept in `received-grants.json` under the
    node's persistence root.
  - `hydrangead`: the sticky node kind, recorded in `<stateDirectory>/node-kind`, with the startup line `hydrangead: node kind <kind>
    (<default|configured|kept from existing identity>)`; `hydrangead pair --code <code> [--request <grants>]`.
  - Does not include: T3's enforcement on the Mac (the serving-side checks that make a guest's grant limit what it is served) and the
    pairing sheet that offers member or guest. `PeerClient.reconcile` still dials a guest that declares mac (T3).
- Track V V1 (vault entry model and local store; `a02a4ab0a1`), following the vault plan §3.2 and §8 item 10 (fixtures) as approved. Built:
  - `EnumerableSecretStore` (list and presence) in `HydrangeaMesh/Support/SecretStore.swift` on every store: the Keychain store, the file
    store (over the new `LinuxSecretStore.listAccounts` and `presence`), the startup-gated and dual-write wrappers, and
    `HydrangeaRootedFileSecretStore`.
  - The new `HydrangeaVault` module: the entry model (`VaultEntry`, `VaultBinding`), the canonical codec (`VaultEntryCodec`, with
    `decodeMetadata`), `VaultEntryStore`, `VaultGrantEvaluator`, and origin matching with a public suffix list reader.
  - The public suffix list snapshot is kept in its own target, `HydrangeaPublicSuffixData`, with its MPL-2.0 licence and a README, so it
    can be published separately under the owner's licensing rule; `scripts/generate-psl-snapshot.py` regenerates it.
  - Corpus: `fixtures/vault-entry/v1`, seven vectors (`web-login`, `app-login-macos`, `app-login-linux`, `totp`, `unknown-kind`,
    `unknown-field`, `minimal`) and a README, checked by `VaultEntryFixtureTests`.
  - Vault Keychain items are this-device-only (service `hydrangea.vault` only), and the Managed Git presence cache is retired.
    Nothing crosses the mesh.
  - Does not include: V2's credential kind and replication.

Verification. Linux, in a scratch container with `-j 2` and output off the worktree: `swift build --build-tests` succeeds. Every test
module passes except tests on the documented load-sensitive list, each of which passed alone three times (Protocol 723, Vault 99,
hydrangead Control 19, hydrangead Core 192, Mesh 461, Core 1120 with 7 `GitRunnerTimeout` issues, Convergence 243, PluginClaude 133,
Node 1296 with 14 issues on the list, WorkspacesLinux 91). `SyncHostBudgetSoak` fails about one run in four alone on this tree and two
in eight on the pre-wave tree, so it predates the wave. One GC test (`theStreamedTailSweepsExactlyWhatTheListingTailSwept`) failed once
under load and passed alone. Unresolved and not reproduced: one stalled `silentConnectionIsReaped` run, one Node run that sat idle
with every thread parked (a continuation that never resumed is suspected), and one crash inside FoundationNetworking's
`URLSessionTask.cancel()`. Gates: `make check-convergence` 553 pass, 0 drift; protocol-abi 545/545; purity 180 hits, 8 unclassified
(the baseline). Compile fixes made by the build step: `HydrangeaVolumeFreeCache` lock use in an async context;
`HydrangeaNode.receivedGrantStore` as a computed property; `HydrangeadConfiguration` (the kind is encoded only when explicit, the
identity account taken from `HostIdentityStore.account`, and the warning text); two new tests corrected (a shared bearer between
concurrency tests; grant order is sorted).

Darwin (octopus, host toolchain). The root package builds in 420 s with no compile fixes: every Darwin-only change compiled as
written. Root tests: 4,595 of 4,595 pass in 430 suites on the full re-run (1 known issue, 11 skipped) and XCTest 136 of 136. The first
run had two failures: `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`, which is on the
load-sensitive list and passes alone, and
`HydrangeaMaterializationMacVerticalSliceTests/headlessRunnerReloadsVaultAfterRestartAndMaterializes`, a real regression in the first
version of this wave's key-custody change (3c, cause D): the recovery-miss cache applied to every lookup, so a headless runner did not
see a key its vault had just received. It was corrected before commit: the cache is read only through
`keyForPresence(for:generation:onFailure:)`, and landing a delivered key calls `forgetRecoveryMisses(for:)` before presence is
published. The hydrangea package builds on the Mac in 126 s and its tests pass: 5,373 tests in 570 suites with one load-sensitive
failure (`HydrangeaLeaseP4MeshTests/grantorRestart`, passes alone three times) and XCTest 43 of 43. The new Keychain integration tests
pass on the Mac. Two new warnings are left: the deprecated `kSecUseAuthenticationUIFail` in `KeychainOwnedAccess.swift` (the file
already used that form) and an unnecessary `nonisolated(unsafe)` on the status feed's regex statics. Linux re-check after the last
hydrangea changes: HydrangeaCoreTests 1,120, HydrangeaConvergenceTests 243 and HydrangeaNodeTests 1,296 ran with only documented
load-sensitive failures (2 and 9), each passing alone; all eight `HydrangeaNodeConvergenceFollowCostTests` and the four recovery-miss
tests pass; `make check-convergence` 553 pass, 0 drift; purity 180 hits, 8 unclassified.

Open after this wave.

- Owner: whether a VM run may be used to verify fixes for the two guest agent defects found during V0; `hydrangead install --user` on
  octopus if Track T's daemon is to be soaked; the two-Mac mirror drill; `make move-stray-knowledge-stores`.
- Engineering, next wave:
  - An `index-pack` gate and an applied-objects probe in the core apply path; a content-removal signal for the follow memo.
  - A `tailFanouts` breakdown for the 39E59D6F GC tail, and `gcRetainedGraphBytes` and publication cache sizes on the footprint detail
    line. The quit flush of the GC graph cache is low value (a completed pass already saves unless one was saved in the last 600 s) and
    stays unwired.
  - The projection fold is the largest CPU cost on both Macs (40 to 45% of busy samples on octopus four minutes after launch, 127 to
    165 folds a minute at 52 to 57 ms). Any change is bound by the owner's 2026-10-08 constraint on fold cadence.
  - `NewChatComposer.selectedSummary` recomputes `sidebarProjects` on the main thread; the launch peak has no task attribution.
  - The trace store's auxiliary usage and the `mainUsageBytes` sentinel (3b); a per-container admission key for the model proxy and
    labels for the other listeners (3e); `PeerClient.reconcile` still dials a guest that declares mac (T3); the Linux test container's
    unreaped children.

The 1042 watch list, as exact lines to look for or to find absent:

- [ ] No `outcome=reset:first-attach` after a relaunch of either Mac. Judge by the owner's `outcome=` and the follower's `standby:
  covering` lines; a lane opened directly logs no `resumed` line.
- [ ] No `stop session ... the session left the ledger` just after a welcome.
- [ ] `lanes: holding <n> standby lane(s)` should not appear. If it does, the backstop fired and the cause is not fully removed.
- [ ] After an owner relaunch, `role=standby held: no standby named yet` followed by a served attach, and no `standby: set aside` on
  octopus.
- [ ] `end=` cleared after a served attach; `missingBytes=` on `lanes: resets for`.
- [ ] `usage: measurement deferred (no inline strict walk)` on both Macs at launch; no `usage walk:` line with `chunks=0` for a large
  project; `usage account: ... restored` again after a restore-only launch; a small `install` lap on a quick relaunch.
- [ ] No hang report tagged `cachedelete-on-main-thread` or `keychain-on-main-thread`; hang report headers carry load averages.
- [ ] At most one `convergence: apply ... outcome=` per pin identity change, and no `index-pack` drip on atlas while its root lane is
  live with a dirty root.
- [ ] No `[reject-429] ... by model-proxy` during an ordinary fan-out.
- [ ] `retire catch-up: drained ...` after launch.
- [ ] On the second 1042 launch: `gc graph cache: ... loaded`, `cacheSeeded` close to `graphNodes`, peak below 300 MB.
- [ ] Track T T2: zero occurrences of `mesh: roster from <8> ignored: sender is a guest`, `mesh: roster to <8> withheld ... guest
  member(s)`, `mesh: dropped guest`, `mesh: pinned ... as grantless guest` and `mesh: rejected forged member`; each Mac's
  paired-device row for the other shows `canHoldGuests`; no change in roster send rate.
- [ ] No new hang report on atlas at the 1042 update (Sparkle).

**2026-11-11 Canary 1042 soak, 1043 slices, T3 and V2 work breakdowns, Track G G0 (`43ef94adf7`, `e6c23cea2c`, `fdc8aa82ab`, `0458a5a521`, `d83bfbbe0f`, `d535cbb048`, `2efd086510`, `b0ed9c06aa`, `ac23fdfeca`, `8772a5cd94`).**
What Canary 0.10.23 (1042) showed on both Macs, the regression it contained and the fixes written for it, three hang reports analysed,
and the planning work done the same day for Track T T3, Track V V2 and Track G. The commits are on `nucleic/tidy-coral-lynx-jkxd`, oldest
first: the standby hotfix, the gateway G0 results and plan fold (`2efd086510`, `b0ed9c06aa`), the stall-watchdog probe, storage and custody,
the token proxy lease key, the lock owner index, diagnostics, the plans commit `ac23fdfeca`, and Fix 9 (`8772a5cd94`, verified on the
Mac). No product code for Tracks T3, V2 or G was written today; those are plans.

What is in the 1042 binary, and what 1043 will contain. The owner's merges of this branch into `dev` are single-parent squash commits (a
check with git: none of this branch's commit hashes, `a02a4ab0a1` through `f57ccf8aea` and today's, is an ancestor of `dev` or of
`canary`), although the content is there. The 1042 release commit `ca38f4b211` (`release(canary): v0.10.23 (build 1042)`) has exactly the
app and package sources of the squash `1b32ce0b36`, which carries the content of `a02a4ab0a1` through `f57ccf8aea`. Two consequences:
- Whether a commit is in a build must be answered by content (diff the build's release commit against the squash, or read the file), not
  by ancestry. `git merge-base --is-ancestor` answers no for every commit of this branch, including ones that shipped.
- The local `dev` tip `8cd7b69aa5` does not contain today's hotfix (it has the 1041 and 1042 content of the branch and not
  `43ef94adf7`). A 1043 cut from `dev` before this branch is squashed in again would ship the standby regression again.

The 1042 watch list, one item at a time (both Macs). Verdicts are PASS, FAIL or NOT JUDGED. Capture times are not recorded in this entry.

- Launch, PASS. On atlas the install step that took 30,004 ms on 1041 took 169 ms. Octopus reached its launch milestone 9,742 ms after
  launch (1041: `sinceLaunch=9861 ms`).
- Standby lanes and the ledger (the first four items of the 1042 list), FAIL, and the cause was a regression in 1042 itself (Fix 1). The
  standby ledger was frozen on both Macs: no standby coverage, the same seven set-asides logged about every 12 minutes, and it never
  healed. None of the relaunch behaviour (`resumed`, `first-attach`) could be judged. Until a build with `43ef94adf7` is installed, 1042
  has no standby coverage and a frozen Resuscitate list.
- Usage accounting, PASS for the launch half and a finding for the rest. Both stores ran in deferred measurement mode and every account was
  restored from its file at launch. The finding: the restored files did not survive a normal session (Fix 3).
- GC graph cache, PASS. It was loaded on the second launch. For project 39E59D6F the pass seeded 296,523 nodes from the cache, decoded 36
  manifests, peaked at 296 MB including the seed, and took 71 s; its tail phase took 30 to 46 s. The tail is now instrumented (Fix 5). The
  296 MB was the cache seed itself (Fix 5 explains why the figure is restated).
- Follower applying pinned history once, PASS. Three pin identities were each applied once and atlas ran no git child processes for it.
- Token proxy, PASS. No local 429 refusals after the per-token cap went from 8 to 64 in 1042.
- Track T T2 mesh lines, PASS as expected: none of the five lines appeared, because no guest was paired.
- Hang reports, none at capture time. Three were written later on octopus, at 09:12:56Z, 09:13:01Z and 09:13:04Z (analysis below).
- NOT JUDGED in this evaluation, carried to the 1043 list (item 9): `retire catch-up: drained ...`, the `end=` clearing and `missingBytes=`
  fields of the lane lines, no new hang report on atlas at the 1042 update (Sparkle), and no hang report tagged `cachedelete-on-main-thread`
  or `keychain-on-main-thread` with load averages in its header.

Analysis of the three hang reports (build 1042, octopus). The hang reporter (`Sources/NucleicApp/MainThreadHangReporter.swift`) starts the
macOS `sample` tool when it detects that the main thread has not answered. Each hang lasted about 1.0 s and the main thread recovered 5 to
37 ms after detection; because the sample starts at detection, the reports show the main thread just after each hang, not during it. They
are three distinct hangs, not one sampled three times. What the three windows show:
- The main thread was about 96% busy in all three. 40 to 64% was SwiftUI and AppKit display-cycle work (`NSHostingView` layout and
  constraint updates, view-graph update) with almost no app code under it: the 20 frames per second `IntelligenceEnergyFill` timeline took
  2 to 7% and the sidebar list about 4%.
- In one report, 36% was projection publish on the main actor, of which 18% was deallocating the previous projection in the `projection`
  setter and 14% was deriving the sidebar presentation. Fix 9 addresses the deallocation.
- In the same report, 7% was under `scheduleManagedCredentialSync -> retryUnresolvedProjectKeySecurityWork -> publishPresenceNow ->
  presenceCard -> localRunnerPresence -> HydrangeaKeyCustody`, mostly key-file reads under the directory lock, with 5 samples in a Keychain
  read. That is the presence path, not the durability tick; it is left open (open items below).
- In another report, 2.5% was under `refreshMeshLockFold -> sidebarProjects`, which Fix 9 addresses.
- `hydrangeaLockContextBatch`, garbage collection and usage accounting did not appear in any of the three.
- The machine was under heavy memory pressure at the time (94 to 180 MB free, about 12.6 GB compressed, load average 8 to 10 on 12 cores)
  while this Orchestra session ran builds and several workers, so the SwiftUI share is partly the machine, and the app's own share is the
  items above.

Keychain evidence. On atlas, 24 hours of unified log showed only `SecItemCopyMatching` calls for Keychain items: the main thread made 17,321
reads since launch, in bursts of exactly ten every 4 to 10 s, about 2 ms per burst, from a caller not yet identified. There were no Keychain
writes on either Mac. On 1041, three hang reports had shown the durability tick reaching escrow recovery on the main thread
(`custodyKeyEnsured -> ensureKey -> HydrangeaKeyEscrow.recover -> SecItemCopyMatching`). Octopus has minted no project key since 2026-09-29,
so those recoveries were throwing rather than missing cleanly, which is what Fix 4 now remembers for 60 s. An observability gap: the
custody's failure lines are written with `print`, which does not reach the unified log, so a soak capture cannot see them.

Fixes in this wave. Paths are under `hydrangea/Sources` unless they start with `Sources/Nucleic`.

Fix 1. The standby ledger was frozen on 1042 (`43ef94adf7`).
- Cause. `22aebbdc26` (the 1042 fix for standby lanes lost at a relaunch) gated `HydrangeaResuscitationLedger.reconcile` on a peer's session
  list having been received, so that a freshly connected peer's empty list could not wipe the ledger. The flag is set correctly on
  `PeerClient.PeerPresence`, but `MeshPeer`, the node's projection of a presence, had no such field, and the app rebuilds its presences from
  `MeshPeer` values. Every peer therefore reached the ledger as "list not received", and reconcile skipped every peer: the ledger never
  added, updated or removed anything. The follower never learned that the owner had named it standby and opened no lane; the owner set it
  aside after 120 s and again after each 600 s hold-out.
- Fix. `MeshPeer` carries `sessionListReceived` (encoded only when true, so every existing encoding is byte-identical) and the app's
  presence rebuilt from a `MeshPeer` keeps it. The ledger's gate now covers removals only: every connected peer's summaries are added and
  updated whether or not its list has arrived, and an unreceived list still removes nothing, so a dropped flag can no longer freeze
  additions. New line, once per connection: `ledger: <peer8> connected, session list not received; removals deferred`.
- The lesson, as the commit states it. The earlier tests built a presence by hand and called the ledger directly, around the node snapshot,
  so they bypassed the fold that dropped the field. The new tests go through the production path (`foldHydrangeaPeerSnapshot` with
  `MeshPeer` values), pin the encoding, and check with `Mirror` that every presence field survives the `MeshPeer` projection, so the next
  added field cannot be dropped silently.

Fix 2. The stall watchdog cancelled healthy turns on 1042 (`e6c23cea2c`).
- Evidence. The cross-session stall watchdog cancelled healthy turns in this Orchestra session several times, with the message "Several
  sessions in this shared container stopped receiving expected activity" (marked safe to retry). Three sessions in one container that were
  only waiting on long model responses (no stream activity for 90 s, onsets within 10 s of each other) were taken for a stalled container and
  stopped together, repeatedly through the day.
- Fix. `ContainerWorkspaceManager` now probes the container before it delivers that outcome. A responsive probe cancels nothing and logs
  `generation_health event=cross_session_silence_probed_healthy container=<name> generation=<n> affected_sessions=<n> action=none`. The runs
  involved keep a 20-minute bound each, after which their silence is surfaced anyway. A probe that fails, times out, or gives no verdict
  within 20 s surfaces the stall as before, with the same message (`activity_correlation decision=probe_verdict_deadline ...
  action=surface_errors`). A later surfacing of remembered runs logs `activity_correlation decision=probed_healthy_runs_surfaced ...`.
- Until a build with this fix is installed, keeping to about four long-thinking workers in one container reduces the misfire.

Fix 3. Usage accounts now survive a normal run (`fdc8aa82ab`).
- Cause. In 1042 a restored account was trusted for the launch, but its file was removed at the first change and not written back until a full
  verification walk landed, so one ordinary session meant a full walk at the next launch, and one large project held at the head of the
  verification queue blocked every small one behind it.
- Fix. A restored account that deltas kept current is written at clean quit as generation 1. A changed account already at generation 1 is not
  written, and a file at generation 2 or more is declined, so at most two launches pass without a walk. The file is still removed before the
  first change, and the quit flush re-arms that for every file it writes, so a crash never leaves a stale file. The verification queue runs
  small projects first, then unknown size, then large; a size hint orders the queue but never holds a project that has no figure. The byte
  budget skips an unmeasured project only when its holding ledger shows it cannot count against the cap (one predicate serves both the cap and
  the exemption). An unmeasured trace root makes usage unknown instead of counting as zero, and a trace root that does not exist yet is a
  known zero. The trace store starts in deferred measurement mode, and the producer's trace GC gate asks whether the trace root holds the
  project instead of reading a usage figure (empty while unmeasured). This also closes the 1041 residual that the trace store's auxiliary
  usage undercounted the combined total.
- New lines: `usage account: project=<8> restored file removed before first mutation`; `usage walk: project=<8> large files=<n> held for
  <reason>` (when a hold starts) and `... deferred <n> s for <reason>` (when it ends); `budget: usage unknown (<detail>), advertising nothing`
  and `budget: usage known again bytes=<n> after <ms> ms`; `usage flush: wrote <n> verified, <k> unverified (generation g), skipped <j>`.
- Verification caught two regressions of this change before commit: trace GC was skipped for unmeasured projects, and a fresh node with no
  trace directory advertised nothing and was never chosen as a replica. Both are fixed with tests. The test
  `gcFullModePolicyChangesNothingUnderReportOnlyOrOrphanOnly` compared a sampled memory footprint and failed on the Mac at the previous commit
  too; it now ignores that one field.

Fix 4. The durability tick stops re-asking the Keychain (`fdc8aa82ab`).
- The periodic callers of `custodyKeyEnsured` now tolerate a recent miss or failure for 60 s: the lookup throws `keyUnavailable` without
  asking again and without minting. Escrow write retries from the tick are paced the same way. One-off lookups (turn-boundary capture,
  dispatch, Clean Up, lock events, capture without a session) always ask, and every key arrival clears the remembered state. Review found
  that a first version did not cover the Mac case: on a Mac a clean miss mints at once, so what repeats is a recovery that throws, and the
  committed version tolerates that for 60 s.
- New line, printed and not logged: `custody: project=<8> key unavailable; recovery retried at most every 60 s`, once when the periodic gate
  first finds a key unavailable, re-armed by the key arriving.
- Not covered: the presence path (`localRunnerPresence`) and the unattributed ten-read bursts (open items).

Fix 5. GC accounting and cheaper stats (`fdc8aa82ab`).
- The age check and the fan-out fingerprint use one `lstat` instead of an attribute read that also fetched extended attributes. The `gc pass:`
  line gains `seedDeltaBytes`, `graphBytesAtPeak` and a tail breakdown (`tailMs`, `tailFanouts=<listed>/<named from the graph>`,
  `tailStatMs`, `tailListMs`, `tailSweepMs`, `tailMarkMs`, `tailDecodeMs`) before `abortedAt`. When a pass seeds its graph from the persisted
  cache the footprint baseline restarts after the seed, so `peakFootprintDeltaBytes` is the pass's own growth; the seed is reported alone as
  `seedDeltaBytes`. On 1042 the 296 MB reported for 39E59D6F was the seed.

Fix 6. A lease key per session on the model proxy, legacy mode first (`0458a5a521`).
- Why. Agents in a shared container all presented the same bearer token to the app's local model proxy, so the proxy could not tell sessions
  apart: its admission cap was shared by the whole app, any process in the container could use the listener, and credential use was
  attributed to every consumer. The owner approved a per-session key on 2026-11-11, with a first release in which nothing that works today
  stops working. It is also the per-container proxy secret that vault item E1 builds on (decision D4).
- Built. `ControlSocketServer` takes an optional admission resolver (the approval socket passes none and behaves as before); a new rejection
  reason `unauthenticated` answers 403 and does not mark the local-limit flag. `ClaudeProxyLeaseKeys` issues, counts and revokes keys (`hpl1_`
  plus 32 random bytes) and compares by hash without an early exit. `ClaudeTokenProxy` reads the header `X-Hydrangea-Proxy-Lease`, counts a
  keyed request under its lease rather than the bearer, and strips the header and any key-shaped bearer before the request goes upstream, on
  the genuine and the translated lanes. The agent side (`ClaudeModelProxy`) asks for a keyed lease, keeps its key across a listener repair,
  and sends it through `ANTHROPIC_CUSTOM_HEADERS`, merged with any existing value. The app issues a key when a lease is recorded, revokes it
  on release and revokes all keys when a listener is torn down for good. Lease keys are redacted from command labels and from the shell
  feed's command rows and previews, which were not redacted before.
- Two modes. `legacyAllowsAbsent` (the default) admits a request whose key is absent or unknown exactly as before and logs `[legacy-admit]
  <label> admitted a request, lease key <absent|unknown> (+N more)` at most once a minute, only on a proxy that has issued a key. `required`
  refuses both with 403. The mode is the setting `nucleic.claude.tokenProxy.requireLeaseKey` (default off), read when a listener is created.
- A review found that legacy mode admitted a request carrying a stale key; that was closed before the build.
- Not done, and to settle before the setting is turned on (open items): a user's Claude `settings.json` can set `ANTHROPIC_CUSTOM_HEADERS` in
  its env block and drop the lease header; a flipped setting reaches a running listener only when it is next created; and a process in the same
  container under the same user can still read another session's key from its environment, so required mode stops accidental mixing, not a
  hostile neighbour.

Fix 7. Orchestra lock owners resolved from one index (`d83bfbbe0f`). `hydrangeaLockContextBatch()` runs on the main actor and resolved each
controller's Orchestra lock owner by searching every session summary, so its cost grew with controllers times summaries. The 1042 evaluation
flagged it as main-actor work that grows with the number of workers holding locks. It now builds one summary-by-id index per batch and both
resolvers read from it; the owner each controller resolves to is unchanged. It did not appear in any of the three hang reports.

Fix 8. Diagnostics (`d535cbb048`). The hang reporter could start a second `sample` while the first was still running, so hangs a few seconds
apart produced overlapping reports; it now skips a new sample while one is in flight (and logs `hang: sampler already running; not starting
another`, category `hang`), and a skipped detection does not spend a slot of the hourly report budget. The follower's `convergence: apply
skipped` line ends with `retries=<n>`, the number of refs-only retries since the previous line, which were invisible in the 1042 logs.

Fix 9. Main-thread slices from the hang reports (`8772a5cd94`, verified on macOS: the three new suites, including `ProjectionRetireTests`
and `ProjectClonerControlBaseTests`, and the full root suite pass; files `Sources/NucleicCore/AppStore+Projection.swift` and
`Sources/NucleicCore/Git/ProjectCloner.swift`). It answers the hang reports' main-thread samples:
- Freeing the retired projection off the main actor. In the fold's publish, `projection = result.projection` dropped the last reference to the
  old projection tree and freed it on the main thread (18% of one report's samples). The old value is now parked in a box
  (`ProjectionRetireBox`) before the assignment and cleared on one low-priority serial queue (`ProjectionRetirer`), so the free happens there
  whichever side drops its box reference last. Fold cadence, what is published and observer notification are unchanged. The rebind's staged
  publication assigns the projection in a second place (near `AppStore+Projection.swift:351`), which is not changed and still frees on the
  main actor; that is left for a follow-up (open items).
- A cheaper project filter in `refreshMeshLockFold`. It folded `sidebarProjects` (building and sorting a summary for every project) only to
  take the Nucleic-controlled ones. The new `meshLockFoldProjectIDs()` yields the same set of ids (local controlled projects plus connected
  peers' controlled dashboard projects with no local counterpart) without the summaries; the set and the fold's result are unchanged, and a test compares it with the old computation on a fixture with local, peer, controlled,
  uncontrolled, duplicated and synthesized projects.
- A cached home-directory lookup in `ProjectCloner.controlBase`. `Project.isNucleicControlled` called it once per summary and each call
  looked up the home directory; it is now computed once per distinct `HOME` value (`ControlBaseCache`), so a caller that redirects `HOME` still
  gets the redirected base.

Planning work done the same day (documents only; nothing built).
- Track G, wave G0 (`2efd086510`, `b0ed9c06aa`; results in `docs/spikes/GATEWAY_G0_RESULTS.md`): see the Track G section for the sizes. After the
  spike the gateway plan's section 6 specifies seven wire items for owner approval (G-W3, G-W4, G-W5, G-W8, G-W9, G-W10, G-W11), each marked
  proposed, with four questions for the owner (WQ1 to WQ4, section 6.10). The specification work found that a guest pinned at control scope
  could open SDK live views on today's build, because the view routing checks scope only. No guest can be paired before T3 ships its pairing
  sheet, and T3 closes this with a deny-by-default rule for guests.
- Track T, wave T3 (`ac23fdfeca`; tenancy plan section 7.1): an enforcement inventory of every place a paired device can act or receive (all
  79 inbound message cases, 16 broadcasts, live views, cast channels, connection-time pushes and candidate lists), frozen interfaces, and six
  parts with disjoint file scopes (T-A Mesh, T-B Node, T-C `AppStore.swift` with one writer, T-D the rest of `NucleicCore`, T-E UI, T-F iOS).
  Size: about 11.5 eng-days against 6 (T-A 3.75, T-B 2, T-C 1.75, T-D 1, T-E 1.75, T-F 0.75, build and fixes 0.5).
- Track V, wave V2 (`ac23fdfeca`; vault plan section 6.1): one decision table for an arriving record, frozen interfaces, the two corpora, and
  five parts W1 to W5 ordered against T3. Its 6-day figure predates the breakdown and has not been re-estimated.
- Owner decisions of 2026-11-11 (second and third sets) are in the Decisions table; the tenancy and vault plans hold their full wording.

Reviews. Every fix was reviewed adversarially before the build, and the plans by a critic before any implementer started. What that changed:
- Token proxy: a case where legacy mode admitted a stale key was closed.
- Custody: the first version did not cover the Mac case, where the repeating failure is a recovery that throws (Fix 4).
- Stall watchdog probe: six gaps, three of which could have left a real stall unsurfaced: a probe that ignored cancellation held the incident
  in `probing` for the whole generation; a cluster that formed while a probe was in flight was dropped; runs remembered as probed healthy lost
  their bound when a later incident resolved. A failed probe on a later incident now also surfaces remembered runs that are still silent, a run
  stopped by its long bound no longer re-correlates with later runs, and an incident ends when its last remembered run leaves.
- T3 plan: three exposures the first inventory missed (the deferred-snapshot flush, node-owned credential and dispatch paths that bypass the
  app's backstops, and `listPeers` answering a build that cannot enforce guests), and it kept the public SDK changes to the two approved.
- V2 plan: eleven defects corrected before any code was written, among them a crash on a sender-chosen date, a way for a compromised daemon to
  have its own widenings applied automatically by changing its pinned kind, and `delivery` changes treated as neutral.

Verification. macOS (octopus): both packages build; root 4,619 Swift Testing tests and 136 XCTest on the final tree before Fix 9, and 4,633 and 136 with
Fix 9's three new suites (`8772a5cd94`), hydrangea 5,459 Swift Testing tests and 43
XCTest, on the final tree. Linux: the hydrangea package builds and all 27 test modules pass (5,556 Swift Testing tests plus 36 XCTest);
`make check-convergence` 553 PASS and 0 DRIFT; purity 180 hits with 8 unclassified, which is the baseline; protocol ABI 545 of 545 files
byte-identical. The Linux pass needed no edits. Intermittent failures seen, all in code the fixes do not touch and all passing when run alone:
- `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace` (known, on the load-sensitive list).
- `HydrangeaLeaseVMGuestTraceTests`, "A guest the tap does not host contributes nothing": it received a leftover event from the previous test in
  the same session.
- `HydrangeaHostGitCapTests.aSlotHeldByAnotherProcessCountsAndFreesWhenItDies`: hung once in `Process.waitUntilExit` after the child had gone.
- On Linux, only the documented load-sensitive suites.
The test log is block-buffered, so the last line printed before a stall is not where the run was.

Open after this wave. Each item says what would close it.
- The SwiftUI view-graph load in the hang reports (40 to 64% of main-thread samples with almost no app code under it). Closes with a
  symbolicated or Instruments trace that names the views.
- The sidebar derive inside projection publish (14% in one report). Closes when the derive is measured on its own and moved or made
  incremental; nothing in this wave changes it.
- The staged publication's second assignment of `projection` (near `AppStore+Projection.swift:351`) still frees on the main actor. Closes by
  applying Fix 9's box to that assignment (Fix 9 is committed and verified on macOS; the follow-up is not started).
- `NewChatComposer.selectedSummary` still recomputes `sidebarProjects` on the main thread. Closes when it reads a cached or filtered value.
- Key-file reads on the presence path (`localRunnerPresence -> HydrangeaKeyCustody`, under the directory lock, with a Keychain read). Closes
  when presence is published from a cached card or the read moves off the main actor.
- The unattributed Keychain read bursts on atlas (ten reads every 4 to 10 s from the main thread, 17,321 since launch). Closes when a caller is
  named, for example by a hang report or a spindump taken during a burst.
- The hang reporter samples after recovery, so it shows the main thread after the hang. Closes when the sampler is started before the stall
  ends (a continuous low-rate sample) or the report records the main thread's stack at detection.
- Custody diagnostics do not reach the unified log (`print`). Closes when the custody lines use the unified logger.
- `HydrangeaNodeTraceReplication.usageBytes()` answers 0 for an unmeasured root. It is public and has no production caller. Closes when it
  answers unknown or the symbol is removed.
- An empty trace slot in `HydrangeaDurabilityRuntime` answers unknown for ever. Production always fills it. Closes when the empty case is
  either an error or documented as test-only.
- The sweep's `deleteSessionStreams` still asks the escrow on every pass for a key-missing project. Closes when it takes the same 60 s
  tolerance as the tick.
- Preconditions for turning on `nucleic.claude.tokenProxy.requireLeaseKey`: a user's `settings.json` env can override
  `ANTHROPIC_CUSTOM_HEADERS`; the mode is read at listener creation; a neighbour process under the same user can read a key from the
  environment. Closes when each is answered (a guard or a documented limit), then a soak with the setting on.
- The two intermittent tests above (`HydrangeaLeaseVMGuestTraceTests` leftover event; `HydrangeaHostGitCapTests` hang in `waitUntilExit`).
  Closes when each fails or passes on a repeated run in a scratch container with a captured cause.
- The vault plan still describes the earlier design in places: its section 8 item 3, the section 11 summary and the "Conflicts" paragraph of
  3.3 (the owner's V2 decisions change auto-apply and where a conflict loser is kept). Closes with a consistency edit to the vault plan.
- Whether "a Mac must confirm" a held widening on a `hydrangead` means the daemon's own `vault confirm` or only a Mac. To settle before V4.
- The iOS limitation that the Mac does not withdraw a pairing request the phone abandoned. Closes with the T-F follow-up or an owner decision to
  accept it.
- The seed's resident cost. 39E59D6F's cache seed added about 296 MB of footprint on a 1042 relaunch, against about 100 MB estimated from
  336 B per node. Closes with the first 1043 `seedDeltaBytes` against `graphBytesAtPeak` (watch item 5).
- From earlier entries, anything still open that today did not touch stays as written there (the 1041 entry's engineering list: the
  `index-pack` gate and applied-objects probe, the content-removal signal for the follow memo, the projection fold's CPU share under the
  2026-10-08 fold-cadence constraint, the `Policy.mainUsageBytes` sentinel, labels for the other token-proxy listeners, `PeerClient.reconcile`
  dialing a guest that declares mac, and the Linux test container's unreaped children).

Owner-side steps.
- Squash this branch into `dev` before cutting 1043 (see the 1042 binary note: otherwise 1043 ships the standby regression).
- The suggested `ssh` stanza for atlas.
- A domain and a DNS-provider token for the gateway's staging round trip and G1 acceptance.
- A go-ahead or not for a VM run to verify the two guest agent fixes from vault V0.
- `hydrangead install --user` on octopus, if Track T's daemon is to be soaked.
- The two-Mac mirror drill.
- `make move-stray-knowledge-stores`.
- Acknowledging the `[stashRetained]` git-recovery item on octopus.
- The `Policy.mainUsageBytes` SDK question (the `UInt64.max` unknown sentinel on a public signature).
- The gateway questions WQ1 to WQ4 (gateway plan section 6.10) and approval or rejection of the seven wire items (section 6.9), the first of
  which, G-W11, is wanted before T3 starts.

The 1043 watch list, as exact lines to look for or to find absent. Items 1 to 8 are new; item 9 carries the unjudged items of the 1042 list.

- [ ] 1. Standby coverage returns on both Macs. Look for `standby: covering session <id> gen=<n>` on each Mac for the sessions the other
  Mac's owner names. Pass: those lines appear within about 2 minutes of both Macs being connected, `standby: set aside <device> for session
  <id> after <n> s without coverage ...` does not repeat (zero after the first 10 minutes of both Macs being up; a set-aside while the other
  Mac was down or just relaunching is not a failure), and the Resuscitate list changes when a session is created or archived. Right after
  the 1043 install, `outcome=reset:first-attach` on `lanes: resets for ...` happens once per standby lane (1042 had none open), and not
  again after a second relaunch. A `ledger: <peer8> connected, session list not received; removals deferred` line is logged once per
  connection and is explained by a peer that has not yet sent its session list (a Mac that just connected, or a peer kind that sends none);
  a Mac that stays unlisted for more than a minute, or the line repeating for one connection, is a failure.
- [ ] 2. Stall watchdog. Pass: no healthy turn is cancelled, including with more than four long-thinking workers in one container (no
  "Several sessions in this shared container stopped receiving expected activity" message on a turn that was only waiting on the model), and
  `generation_health event=cross_session_silence_probed_healthy ... action=none` appears where 1042 would have cancelled. Examine any
  `activity_correlation decision=probe_verdict_deadline` (the probe gave no verdict in 20 s) or `decision=probed_healthy_runs_surfaced`
  (a remembered run reached its 20-minute bound): each is acceptable only if the container really was stalled or the run really was silent
  for 20 minutes.
- [ ] 3. Usage accounts. At a clean quit (not a kill) the termination log carries `usage flush: wrote <n> verified, <k> unverified
  (generation 1), skipped <j>`. The next launch logs `usage: measurement deferred (no inline
  strict walk) root=<dir>`, restores every account without a strict walk (no `usage walk: project=<8> files=<n> ... chunks=0` in install, a
  small `install` lap), and logs `usage account: project=<8> restored file removed before first mutation` once per project that changed in
  the session and for no other. `usage walk: project=<8> large files=<n> held for <reason>` appears only for a project that has a restored
  figure, never for an unmeasured one. Record how long `budget: usage unknown (<detail>), advertising nothing` lasts after launch (note the
  detail, including `trace root usage unavailable`) until `budget: usage known again bytes=<n> after <ms> ms`. Pass: after a launch where
  every account restored there is no unknown line or a short one; for a project with no file it ends when its walk finishes, and in any case
  no later than 35 minutes after launch (the large-walk cap is 1,800 s from launch, plus the walk, 48 s for 39E59D6F on 1041).
- [ ] 4. Custody. Pass: no hang report shows a tick-driven Keychain read on the main thread (no `custodyKeyEnsured`, `ensureKey` or
  `HydrangeaKeyEscrow.recover` frames under the durability tick, and no report tagged `keychain-on-main-thread` from the tick). The line
  `custody: project=<8> key unavailable; recovery retried at most every 60 s` is printed, not logged, so it cannot be seen in the unified log
  or in a soak capture: it appears only on the app's standard output, which is visible only if the Canary binary is started from a terminal.
  Until custody uses the unified logger (open items), the hang-report frames are the observable, and `SecItemCopyMatching` main-thread read
  counts per hour on atlas, compared with 17,321 since launch on 1042, are the secondary one.
- [ ] 5. GC. The `gc pass:` line carries `seedDeltaBytes=`, `graphBytesAtPeak=` and the tail fields. For project 39E59D6F, `tailStatMs` should
  explain the 30 to 46 s tail: the author expects about three stat calls per manifest, so `tailStatMs` should be the largest of the five parts
  and at least half of `tailMs` (this threshold is the entry author's; if `tailListMs`, `tailMarkMs` or the unaccounted remainder of `tailMs`
  dominates, the explanation is wrong and the next wave looks there). `peakFootprintDeltaBytes` now excludes the seed, so the 300 MB bound
  restated in the 1041 and 1042 entries now bounds the pass's own growth; pass is below 300 MB, and on a second launch expect a much smaller
  figure than 1042's 296 MB because that was the seed. Record `seedDeltaBytes` and `graphBytesAtPeak`: if the seed adds far more footprint than
  the graph weighs at peak, the load allocates more than the graph keeps (open items).
- [ ] 6. Token proxy. Pass: `[legacy-admit] <label> admitted a request, lease key absent|unknown (+N more)` at most once a minute and only on
  the container model proxy (not on the host-run or translation proxies); no 403 from the proxy (no `[reject-403] ...` line); no
  `(local token-proxy limit)` suffix on retry messages after an unauthenticated refusal; sessions started on 1043 carry the header, so no
  `absent` line comes from a session started after the install (an `absent` line from a session started before it is expected until that
  session ends).
- [ ] 7. Hang reports. Pass: no two reports from overlapping samples (a second detection while one `sample` runs logs `hang: sampler already
  running; not starting another` and writes no file); now that Fix 9 ships with the other fixes, the projection deallocation slice is gone from main-thread samples (the
  `projection` setter's release no longer appears under the fold's publish); and the follower's line `convergence: apply skipped ...
  nextRetryIn=<n>s retries=<n>` appears with `retries` counting the refs-only retries (not zero while a pin is retrying).
- [ ] 8. Launch and memory figures as in the previous entry, for comparison: `startSyncServer phases: ... install=<ms> ... sinceLaunch=<ms>`
  (octopus 1042: 9,742 ms; atlas install 169 ms), `reconcile.transferEngine=<ms>`, octopus footprint at launch, run high and open descriptors
  (1041: 1.65 GB, 2.26 GB, 254 to 353), atlas footprint (1041: 690 to 780 MB).
- [ ] 9. Carried from the 1042 list, not judged: `retire catch-up: drained <n> chats (skipped <k> unarchived) in <ms> ms` after launch; `end=`
  cleared after a served attach and `missingBytes=` on `lanes: resets for`; no new hang report on atlas at the 1043 update (Sparkle); and,
  from the 1042 list, no hang report tagged `cachedelete-on-main-thread` or `keychain-on-main-thread`, with load averages in report headers.

**2026-11-12 and 2026-11-13: tenancy wave T3, vault wave V2, transport hardening, and three follow-ups (`3cb97fdb10`, `5b6d2f30a6`, `2d22d543a7`, `e06db41aee`, `c99d3f38eb`, `9f48816a91`, `bad5c30439`, `419f08b399`).**
No Canary build was cut or installed on these two days. Both Macs still run build 1042 (Canary 0.10.23), so there is no soak to
evaluate. This entry records what landed, how it was checked, what was decided, what stays open, and what to watch when the next build
is installed. The five commits are on `nucleic/tidy-coral-lynx-jkxd`, oldest first: T3 (`3cb97fdb10`), the plans commit with the T3
review rules and the owner's decisions of 2026-11-12 (`5b6d2f30a6`), transport hardening (`2d22d543a7`), V2 with the local-renderer
pairing flag (`e06db41aee`), and the plans commit that records V2's review fixes (`c99d3f38eb`). Three follow-up commits came after them and are described below: deep tool content on sync (`9f48816a91`), the lease P6 and sync liveness test fixes (`bad5c30439`) and the two process-exit test fixes (`419f08b399`). None of the eight is in `dev` or in any build,
and the previous entry's rule applies again: whether a commit is in a build is answered by content, because the owner's merges of this
branch are squash commits. The 1043 watch list of the 2026-11-11 entry stands for the next build and is not repeated here; the watch
items at the end of this entry add to it (they are numbered 10 to 18; items 17 and 18 were added on 2026-11-14).

Terms used below. A *member* is a device the user trusts fully: their own Macs and phones, and their own `hydrangead` runners. A *guest*
is a device the user pairs with limited, signed rights (a *grant*), for example a third-party headless agent product. The *pairing sheet*
is the window on a Mac that asks the user, for a device that is trying to pair, whether it is a Member or a Guest. A *hold* is a device that
is pinned with no rights because something other than a member Mac introduced it. A *tombstone* is the record that a paired device was
revoked. A *pin* is a Mac's stored record of a paired device.

What T3 does (`3cb97fdb10`; the specification is the tenancy plan's section 7.1). Until T3 every paired device was in effect a full
member. Now a guest gets nothing it was not explicitly granted, wherever a paired device can act or receive, whatever kind it declares.
- Mesh. One switch over all 79 inbound message cases decides what a guest may send, before any scope check, and another decides every
  broadcast. Neither has a default, so a new message case does not compile until it has a guest rule. Session lists, dashboards,
  transcript reverts and deferred snapshots sent to a guest are cut to the projects its grant names. Live views and cast channels are
  refused or filtered, and SDK live views refuse a guest in every namespace. A guest's connection is closed when its pin is revoked or its
  grant is revised. A Mac never dials a guest, and guests are left out of standby, mirror, dispatch, evacuation, lease and replication
  candidates. A Mac withholds guests from the rosters and peer lists it sends to a build that cannot enforce them.
- Pairing. Every first pairing of any device, whatever kind it declares (an iPhone and unknown kinds included), asks the user and waits.
  The host does not drop the connection as dead while the answer is pending, caps the wait at 135 seconds, and does not pin a joiner that
  left meanwhile. Phones may answer only for a joiner that declares `mac` and asks for no rights. A Mac refuses to join a host that declares
  a kind other than `mac` or `cloud`. Any change of a pin's kind to `mac` asks again.
- Rosters. A device that any Mac paired as a guest is a guest everywhere. Only a member Mac introduces members. A revocation outlives a
  re-pairing, so a Mac that was offline cannot bring revoked rights back. Gossip never makes a pin a Mac.
- App. The conversion from the node's paired device had dropped `trust` and `grant`; it now carries them. The pairing sheet replaces the
  old alert and is shown app-wide, with the main window opened for it when none exists. Remote Access gains a Guests group (Edit, Confirm,
  Revoke) and the Mesh Viewer a guests section. Every entry point that attributes a message to a sender refuses a guest and an unknown
  sender. No project key or provider login is sealed to a guest. Leaving the mesh also revokes this Mac's guests.
- iOS. After the encrypted handshake the phone waits up to 130 seconds for the Mac's answer, shows its own key fingerprint, and a
  reconnect no longer tears down a pairing in flight.
- Wire and SDK. One capability bit, `canEnforceGuests`, on `Welcome` and `Hello`, encoded only when true, and the bridge requirement
  `guestProjectKeys()`; both were approved on 2026-11-11 (decisions s and t). Protocol ABI is unchanged (545 of 545).

The review rules (`5b6d2f30a6`). The two adversarial reviews of T3 added eight rules, recorded as supervisor decisions T3-13 to T3-20
that the owner may overturn, each with its reason, in the tenancy plan's decision record: a hold ends when a member Mac vouches for the
device or it is paired directly (T3-13); a revocation outlives a re-pairing (T3-14); becoming a Mac always asks (T3-15); the pairing wait is
capped and a joiner that left is not pinned (T3-16); reauthorization closes guests and not tombstoned members (T3-17); broadcasts to a guest
are decided per connection (T3-18); the app's sender rule (T3-19); the sheet's rules (T3-20). The same commit brings section 7.1's
inventory, interfaces, compatibility, acceptance and log lines in line with the code and records the owner's decisions of 2026-11-12.

What V2 does (`e06db41aee`, `c99d3f38eb`; the specification is the vault plan's section 6.1). A vault entry (a login, token or TOTP seed;
credential kind `vault-entry/<uuid>`) now travels between the user's devices as a sealed record signed by its author, over the existing
credential transport, handled by a replicator inside the node; it never reaches the app's or the daemon's ordinary credential handling.
Each device classifies an arriving record against one decision table and applies it, holds it for the user's confirmation on that device,
refuses it, or keeps it as a conflict. The rules are the owner's: no new entry and no change that widens who or what may use a secret is
applied automatically, for any author (adding a device to an entry's recipients is a widening); an arrival is judged against the policy in
force, including a narrowing that arrived as a racing sibling; versions from an author that is later unpaired stay in force, while its new
versions, withdrawals and deletions are refused; a deletion is honoured only from a device that may author; a Mac keeps a copy of the
displaced record for 30 days on every deletion, withdrawal and rotation; a confirmation names the version it confirms. A device that does
not advertise the new capability is sent nothing vault, and neither is a guest. Every outcome is an event on a signed hash chain,
published on the new cast channel `vault.audit` to members that hold the capability. **V2 has no author and no interface:** nothing in
the app, the daemon or the control socket creates, shows or confirms an entry. Authoring is exercised only by tests, and V3 and V4 build on
the seams left for them. So on the owner's Macs the vault replicates nothing yet. The public SDK surface is the capability bit
`canHoldVaultEntries` (encoded only when true), the kind helpers on `CredentialKind`, the channel, the audit event types, one observation
field, and the node delegate `HydrangeaVaultHostDelegate` with `Delegates.vault`, as the owner approved on 2026-11-11 (V2-D11). Two corpora
pin the bytes: additions to `fixtures/vault-entry/v1` and the new `fixtures/vault-audit/v1`.

The local-renderer pairing flag (`e06db41aee`; tenancy decision z of 2026-11-12, the third approved public change of T3). T3's rule that
every first pairing asks the user left the Windows host daemon (`nucleic-hostd`) unable to pair its own renderer on a fresh install or a
reset, because the daemon arms a pairing code on `SyncHost` and opens no node pairing window, and T3 declines such a request at once.
`SyncHost.beginPairing` now takes `localRenderer:`. A first pairing made with a code minted that way, arriving over loopback from a device
that does not declare a session-owning or headless kind, is pinned as a member without asking and never with a grant. The loopback check
accepts plain and SwiftNIO-tagged address forms, the latter being what the daemon's listener reports. A review found that the flag did not
work for its only caller before this was corrected. The tenancy plan marks decision z and its SDK item built. The branch has no Windows
build, so the flag is tested on Linux and macOS only (open items).

Transport hardening (`2d22d543a7`). A pre-existing remote crash, now closed. Before this commit hostile CBOR could crash a node, and the
decoder code was last changed on 2026-11-02, so build 1042 and every earlier build carry it. What was found: a length above `Int.max`
trapped; a count chosen by the sender reserved memory before any byte was read (five bytes could ask for about 48 GB); nesting recursed
without bound; the decoder trapped converting a huge or infinite float to an integer and narrowing an integer above 255 to a byte (so one
bad element crashed any `Data` field). One entry point, the handshake preamble, is decoded before pairing, so any device that could open a
connection could do it, not only a paired one. It predates this week's work; T3 made it matter more because a guest is a third-party
program served by the same decoders. What changed: every length and count is checked against the bytes that remain, reservations are a
capped hint, nesting is limited to 64 on decode and on encode (measured, not guessed: decoding free-form content costs about 4 KiB of stack
per level in a debug build, so the earlier figure of 256 could overflow a 512 KiB thread; the package's own deepest structure is 7
levels), and numeric conversions are exact or throw. Decode errors describe a value's shape instead of printing it. A punch token of the
wrong length used to reach a precondition in `PunchWire.encode` through a direct-upgrade offer that any connected device may send; the two
datagram encoders can no longer trap, the upgraders decline a malformed offer, and a peer's candidate list is capped at 32. `e06db41aee`
adds the preamble cap: a preamble above 4,096 bytes is refused before it is decoded (the real one is 75 to 108 bytes). No well-formed input
decodes differently apart from nesting deeper than 64, which is now refused; the fixture corpora are unchanged.

How the two waves were made. The method is what the owner is trusting, so it is stated once for both.
- T3. A planner wrote a work breakdown with frozen interfaces between six parts (mesh, node, the app's `AppStore.swift` with one writer, the
  rest of `NucleicCore`, the user interface, iOS). A critic revised the plan before any code was written (it found three exposures the first
  inventory missed). The six parts were written in parallel by separate workers who only syntax-checked their own files. One worker
  integrated and built everything on the Mac, and the six parts compiled together without a single mismatch at the seams. Two reviewers
  attacked the result while it built, their findings were fixed, and the result was verified again on the Mac and on Linux.
- V2. The same method with five parts (protocol and wire, the entry record and classifier, audit, replicator and node wiring, the app's
  wiring). The critic corrected eleven defects in the acceptance rules before any code was written.
- What the reviews found, because the reviews are where the defects were found and not the tests. T3: the guest gate held but the rules
  around it did not. A runner could leave the user's own Macs held for good, a revoked grant could be replayed, a runner could turn itself
  into a Mac, the pairing sheet had no presenter outside the QR sheet, and leaving the mesh with a guest present lost the leave gossip. V2:
  the commit message names six defects in the rules that protect against a compromised member daemon (among them a way to destroy a secret
  on every Mac without a kept copy, and a way to undo a Mac's narrowing), that the renderer flag did not work for its only caller, and five
  declarations made public without approval; the vault plan's review note lists twelve rule changes. Every one of these is fixed with a
  test.

Regressions the verification passes caught before commit. Each is a case where the change would have broken the user's own devices.
- T3: this Mac's own in-process command was refused as coming from an unknown sender after the app's sender rule was tightened.
- T3: adding a phone from another phone's "Add a device" screen could no longer complete, because the pairing sheet was presented only
  while the QR sheet was open. It is now answered on the Mac that made the code (and the sheet is presented app-wide).
- T3: the Windows host daemon could not pair its own renderer. The cause was the pairing window guard described above, not the sheet's
  presenter. It was found by the reviews, left out of T3 because the fix is a public SDK change that needed the owner, approved on
  2026-11-12 and built in V2's commit.
- T3: leaving the mesh with a guest present dropped the members' links before the leave was gossiped.
- The iOS app did not build at all from this branch before `3cb97fdb10`, for two reasons older than T3: libproc was used under a condition
  that is true on iOS (`FileDescriptorLimit.swift`, since `b86f2ba859`) and two switches lacked a case (`RemoteStore.swift`, since
  `5beddead9b`). Nothing in the regular Mac or Linux verification builds the iOS scheme, so nobody had seen it. It is now built as the
  last step of each Mac verification pass. The iOS app has no test target; its proof is the Xcode build and the owner drill.

Verification at the passes before the follow-ups. macOS: hydrangea 5,848 Swift Testing tests and 43 XCTest, app 4,738
and 136, and the iOS scheme builds. Linux: 27 modules, 5,959 Swift Testing tests and 36 XCTest, including twelve end-to-end guest tests on
two and three real nodes and six end-to-end vault tests on two real nodes that run only on Linux. `make check-convergence` 553 PASS and
0 DRIFT. Protocol ABI 545 of 545 files byte-identical. Purity 186 hits with 8 unclassified, which is the baseline since T3 added six
classified references for existing wire names the guest gate must spell out. The totals are those of V2's commit message; T3's own commit
message reports 5,543 and 43 on macOS and 5,648 and 36 on Linux at its time. No Canary build was installed, so these are the only checks.
With the three follow-ups (`9f48816a91`, `bad5c30439`, `419f08b399`), verified on 2026-11-13. macOS: hydrangea 5,869 Swift Testing tests and
43 XCTest; the app (root package) 4,738 and 136, with the one known issue `nodeOverrideGateBoundsTheWaitAndNamesTheHolder`; the iOS scheme
builds. Linux: 27 modules, 5,980 and 36. `make check-convergence` 553 PASS and 0 DRIFT, protocol ABI 545 of 545, purity 186 hits with 8
unclassified, all unchanged.

Decisions of 2026-11-12. The owner decided tenancy decision z (the local-renderer flag) and the gateway decisions D10 to D14 (wire items
G-W4, G-W5, G-W8, G-W10 and G-W11 approved; no workspace class lent by default; a lent workspace may hold a copy of the published branch;
a gateway's dispatch or lease made on a card must carry an answer signed by one of the user's Macs; connectors last 90 days). They are in
the Decisions table above and in the gateway plan; this entry only points to them. The supervisor decisions T3-13 to T3-20 and V2's review
rules (`c99d3f38eb`) are not owner decisions and may be overturned. One question was added for the owner: V2-Q6, whether a rotation
authored by a device that is not a Mac should be held until a Mac confirms it (a rotation can change the username and the TOTP seed and so
move an agent into another account). Decided 2026-11-13, with the recommended option: such a rotation is held until a Mac confirms it
(vault plan decision t, V2-D12). It is not built: the code still applies it at once, and vault wave V3 builds the hold with tests, after
settling how a Mac author is told from another member (vault plan, section 6, V3 row). Also decided 2026-11-13: the send calls
(`SyncClient.send`, `PeerClient.sendCommand`, `PeerClient.respondRemoteApproval`) report their result, so both apps show the true reason
when a send is refused (tenancy plan decision aa, section 6 item 15); approved, being built now, with its own
tests.

Incidents in the working process.
- A verification worker armed a background watch on a long Linux build and was never woken. The session was restarted in the meantime,
  and the worker sat for about 32 hours until the owner noticed. Workers are now told to poll instead of waiting to be woken. The
  underlying stall was real: on Linux about two full runs in five of the node test module never finished.
- That stall is explained. Lease test P6 (`pendingPerHeldExitAndAbsentOnDirect`, the `.lan` case) steps a virtual clock and then awaits a
  completion with no bound. Under load, a heartbeat that lands a few milliseconds late makes the borrower re-arm its timer after the
  test's last clock step, so the clock stops one step short and the await is never resumed. It is a defect in the test's clock handling,
  not in the lease code: with a real clock a late-registered timer only fires late. The test now nudges the clock until the timer fires,
  within a bound, and every wait in it has a deadline (`bad5c30439`). Ten of ten full Linux runs of the node test module finished
  afterwards, where about four of ten had hung. Lease tests P4, P5 and `silentGrantorIsLost` have the same shape and are not changed.
- A Mac build run with the host's injected git variables set failed to fetch a pinned dependency. A re-run then re-resolved and rewrote
  `hydrangea/Package.resolved` with twelve newer dependency versions. It was noticed before the commit and the file was restored; the
  full verification passes had run with the committed pins. Every Mac command now unsets those variables, and the file is checked before
  each commit.
- Two Mac tests hang intermittently in `Process.waitUntilExit()` after their child process has exited
  (`HydrangeaStoreRootLockTests.aRootHeldByAChildProcessFailsClosedAndFreesWhenTheChildDies` and
  `HydrangeaHostGitCapTests.aSlotHeldByAnotherProcessCountsAndFreesWhenItDies`, the second of which hung once in the previous entry's
  verification too). Both are fixed in `419f08b399`: `waitUntilExit()` spins the calling thread's run loop and, on a cooperative-pool
  thread, can miss the termination notice, so the tests now poll for the exit with a 30 s bound and kill the child and fail when it
  passes. On Linux the same tests also showed that Foundation's `Process` gives the child the signal mask of the spawning thread, and a
  test's pool thread blocks SIGTERM, which `terminate()` sends; the Python and Perl child programs now clear their mask before taking
  the lock. Eleven other test files call `waitUntilExit()` and have not been changed.
- The build Mac's disk is nearly full. Octopus is 98 to 99 percent full. During the Mac pass the lane-mirror tests failed when free
  space fell under the lane mirror floor of 46.3 GiB (`HydrangeaNodeLanes.volumeStrain`), and the app itself refuses new lane mirrors
  under that floor, so this is not only a test matter. Deleting the session's 16 GB Linux scratch image under `.git/nucleic-scratch/` in
  the main checkout took free space from 46.0 GiB to about 57 GiB. Linux passes now create a sparse scratch image for the pass (24 GB
  nominal, so the volume under `TMPDIR` has more than 10 GiB free for the lane-mirror tests) and delete it at the end.

Follow-ups, committed on 2026-11-13.
- Deeply nested tool content on sync (`9f48816a91`). The new nesting limit of 64 protects a node, but a frame nested deeper cannot be
  encoded, and the senders dropped the whole message without a log line (the known consequence `2d22d543a7` names). One deep tool
  result made a live events batch go with its neighbours, a snapshot never arrive, a transcript fetch fail at the same event on every
  retry, and `hydrangead` drop its `sessionEvents` reply. Now display content is bounded before it is sent: each subtree deeper than 48
  levels is carried as a string of its JSON text, at most 16 KiB per subtree and 64 KiB per value. Content a receiver acts on is never
  altered. An approval whose input is too deep is not offered remotely and is answered on the host; a resolution keeps its id and
  decision kind and drops a too-deep updated input. `PeerClient.sendCommand` answers false for a refused send, where it answered true
  for a silent drop. Every refused send, withheld approval, bounded message and undecodable frame leaves one log line per distinct kind,
  subject and reason on a connection, without content (the line shapes are in watch item 15). No public signature changed. The files
  are `ConnectionHandler.swift`, `PeerClient.swift`, `JSONValue.swift`, `SyncClient.swift` and `ControlCodec.swift`, with a new
  `DisplayContentBounding.swift` and three new test files.
- The lease P6 test fix and bounded waits with a longer liveness deadline (1.5 s) in `SyncHostLivenessTests` (`bad5c30439`).
- The two process-exit test fixes (`419f08b399`), described above.

What the owner will notice in the next build, in one place.
- Every new device, a phone included, now meets a pairing sheet on the Mac (Member or Guest). Adding a phone from another phone's "Add a
  device" screen is answered on the Mac that made the code and is no longer hands-free. With background mode off and every window closed
  there is no observer, and the request waits until the node's 120 second deadline declines it.
- The iOS app must be rebuilt and installed to get the longer wait for the Mac's answer. An older iOS app gives up 10 seconds after
  joining the relay room without a welcome, so a sheet left longer fails it; scanning again works (with a fresh code if the Mac pinned the
  device, since the pin consumes the code).
- A device approved as a Mac on one Mac is asked about again on each other Mac when it first connects there as a Mac, since gossip never
  makes a pin a Mac.
- A Mac that is not yet known to this Mac is not offered as a transfer destination until its roster arrives.
- Leaving the mesh also revokes this Mac's guests, on the Macs connected at that moment. The Leave message says so; a Mac that is not
  connected does not hear of it.
- The vault replicates nothing yet (see above): there is nothing to see.

Mixed versions. T3 and V2 each add a capability bit that is sent only when true. A Mac on build 1042 has neither bit, so it does not
enforce guests, and a new Mac withholds guests from it in rosters and peer lists; a new Mac sends it no vault record, tombstone or
`vault.audit` cast. A phone advertises neither bit. Both of the owner's Macs should move to the new build together before any guest is
paired, because a guest paired directly with a 1042 Mac would be pinned there as a member (a recorded residual, tenancy plan section 7.1.6).

Open after this wave. Each item says what would close it. The previous entry's open items that this work did not touch stay as written
there and are not repeated.
- V2-Q6 (rotations authored by a device that is not a Mac): decided 2026-11-13, held until a Mac confirms (vault plan decision t). Not
  built; the code applies such a rotation at once. Closes when V3 builds the hold with tests, after it settles how a Mac author is told
  from another member (a pinned kind that T3-10 and T3-15 protect, which are supervisor decisions, and a daemon receiver's own pins).
- How a Mac-signed approval answer reaches the Mac on a gateway start or lease (owner decision D13 needs it). It is a wire change nobody
  has approved or numbered, and it is needed before tenancy wave T5. Closes with a written wire item and the owner's approval.
- Whether the two apps should show the true reason when a send is refused: decided 2026-11-13, yes (tenancy plan decision aa, section 6
  item 15). `SyncClient.send`, `PeerClient.sendCommand` and `PeerClient.respondRemoteApproval` will return a result (sent, no session,
  refused) with existing callers still compiling, and both apps will show the reason and keep an approval card on screen when a send is
  refused. Being built now; until it lands the Mac shows its generic unreachable error and the iOS app only logs. Closes when it is built
  with its own tests.
- Concurrent grant edits on two Macs can produce the same revision with different terms, and each Mac keeps its own (a T2 design limit
  that T3's stale-sheet check makes rarer). Closes with a revision rule that breaks the tie.
- A pre-revocation grant can be replayed if every Mac that saw the revocation loses its store, and tombstones are never pruned (one per
  device ever revoked). Closes with a revision floor in the store or on the wire, and a pruning rule.
- Lease tests P4, P5 and `silentGrantorIsLost` can hang the way P6 did. Closes with the same clock handling, or a bound on each await.
- Eleven other test files call `waitUntilExit()`. Closes when each is made bounded, or shown not to hang.
- `GitRunnerTimeoutTests` fails in every full `HydrangeaCoreTests` run on Linux and passes when run alone. Closes with a cause found and
  fixed, or its addition to the documented load-sensitive list.
- `HydrangeaMeshBudgetSoakTests.aSlowFollowerParksIsResetExplicitly…` failed once under load. Closes with a bound that holds under load,
  or a run that shows it was a one-off.
- The build Mac's disk. Octopus is 98 to 99 percent full, under the lane mirror floor of 46.3 GiB at times (see the incident above).
  Closes when the owner frees disk space on octopus. Closed 2026-11-14: the owner freed it (the cause was Time Machine local
  snapshots; see the 2026-11-14 entry).
- `SyncHostLivenessTests` and several lease and lane suites are load-sensitive on the two-core Linux container. Closes with bounded waits
  and a run on a larger container, or with their addition to the documented load-sensitive list.
- The iOS app has no test target. Closes with a test target, or the owner's acceptance of the build and the drill as its proof.
- The Windows host daemon's renderer code is single use and is not re-armed if a later pairing replaces it, and the renderer flag has not
  run on Windows. Closes with a re-arm and a run on a Windows host.
- The Guests group's line for a held device still says a member needs Revoke and a fresh pairing, which T3-13 makes untrue. Closes with the
  text change in the app.
- The node's guest-credential revocation backstop test cannot observe a landed tombstone with the test runtime (tenancy plan, section
  7.1.9). Closes with a runtime that lets the test see it.

Owner-side steps. Everything above is on the branch only.
- Squash this branch into `dev` before cutting the next build. It also carries the previous entry's fixes, so the previous entry's first
  step is the same step. Nothing after Canary 1042 is on `dev`, which receives this branch as single-parent squashes made by the owner,
  so the follow-up fixes above ship only after the owner squashes the branch again.
- Free disk space on octopus (see the incident above). Done 2026-11-14 (the 2026-11-14 entry has the cause: Time Machine local
  snapshots).
- Rebuild and install the iOS app with the new build, to get the longer wait for the Mac's answer.
- Move both Macs to the new build together, before any guest is paired.
- Run `hydrangead install --user` on octopus, then run the T3 owner drill (tenancy plan, section 7.1.7): pair an agent-mode `hydrangead`
  as a guest with `mesh.view` and one project, see what it can and cannot do, and revoke it.
- V2-Q6 is answered (2026-11-13); nothing remains for the owner on it until V3 reports how it tells a Mac author from another member.
- The steps still outstanding from the previous entry's list, as written there.

Watch list additions for the next build. These are items 10 to 16 and add to the 1043 list above, which is not repeated. Both Macs, from
launch. `<8>` is the first eight characters of a device ID. The mesh lines go to the `mesh-lifecycle` log category, the node lines to the
node's diagnostics log, and the app lines to `meshDiag` (tenancy plan, section 7.1.2).

- [ ] 10. No guest is paired, so no guest line should appear on either Mac. Search both Macs' logs for any of: `mesh: guest <8> served r`,
  `mesh: guest <8> refused`, `mesh: guest <8> connection closed`, `mesh: not dialing guest <8>`, `mesh: roster to <8> withheld`,
  `mesh: peer list to <8> withheld`, `credentials: no seal to guest <8>`, `credentials: dropped`, `dispatch: guest <8> excluded`,
  `standby: guest <8> excluded`, `mesh: member <8> is now guest`, `mesh: leaving the mesh tombstoned`. Pass: none appears. Any one is
  examined: name the device in it and check who answered the pairing sheet for it, because it means some device is a guest that the owner
  did not knowingly pair as one.
- [ ] 11. Pairing. This is judged only if a new device is added during the soak; if none is, mark it NOT JUDGED (a PASS would be wrong).
  A new device, a phone included, produces the pairing sheet on the Mac, and answering produces exactly one line
  `pairing: <8> answered as <member|guest> (declared <kind>...)` (or `pairing: <8> answered: declined` for a decline). Pass: no pairing is
  declined by the clock while a sheet is on screen, meaning no `pairing: <8> not answered within <n> s: declined` line at 120 or 135
  seconds with the sheet still showing; no `closed before welcome` error for a joiner that is waiting for an answer; no
  `pairing: phone answer for <8> ignored` line and no `pairing: refused to join <8>: host declares <kind>` line (each needs a case the owner
  does not create in a soak). A new iOS app waiting on the sheet shows "Waiting for <Mac> to confirm this iPhone" for as long as the sheet
  is open, up to 130 seconds.
- [ ] 12. Existing devices after the upgrade. Before installing, record the device list of the standby picker, the sidebar, Managed Git and
  shared settings on each Mac. Pass: after the upgrade both Macs and the phones reconnect as members with no pairing sheet and no
  promotion ask; none of these lines appears: `mesh: pinned <8> (<kind>) as grantless guest: introduced by` (a device was held),
  `mesh: kept <8>'s kind, capabilities and label: <8> is not a member mac` and `mesh: kept <8>'s kind <kind>: gossip from <8> never makes
  a pin a mac` (a pin was kept from changing), `mesh: unknown sender <8> refused` and `credentials: no seal to unknown requester <8>` (the
  app refused a sender it has no pin for), `mesh: held <8> (<kind>) is now a member` (a hold ended, so there was one); and the four lists
  show the same devices as before. A `mesh: unknown sender` line naming this Mac's own device ID is the regression found in T3's
  verification coming back, and is a failure.
- [ ] 13. Leave and revoke are not exercised by a soak, and no soak result stands in for them. The owner drill (tenancy plan, section
  7.1.7) covers them: a guest `hydrangead` is paired with `mesh.view` and one project and shown to see that project's sessions only; its
  grant is edited to add `mesh.dispatch` (the row says "not yet in use on this build", the daemon reconnects at revision 2, a start is
  refused); it is revoked on atlas and within 5 seconds both Macs log `mesh: guest <8> connection closed: revoked` and the daemon's
  reconnects fail; a `hydrangead` code pasted on atlas is refused with `pairing: refused to join <8>: host declares headless`; a phone is
  paired with Wi-Fi off, left on the sheet for about 90 seconds, then answered Member; and a declined phone shows the decline text with no
  second sheet on the Mac. Guest conversion, gossip holds and leaving the mesh are covered by the Linux tests and are not drilled.
- [ ] 14. Vault. There is no line that says the capability is advertised, so the observables are these. The `nodeStart laps:` line on each
  Mac has a `vault=<n> ms` lap, and its value is small (the sealing-key read is bounded at 3 seconds). Pass: none of `vault: off reason
  noStore`, `vault: off reason noSealingKey` or `vault: off reason sealingKeyPending` appears; if `sealingKeyPending` appears it must be
  followed on the same Mac by `vault: on after sealingKeyPending`, and a `vault` lap near 3,000 ms is recorded as the stalled read it is.
  No `vault: refused`, `vault: held`, `vault: dropped` or `vault audit:` line appears, since nothing authors an entry. A `vault:` line
  naming an entry is a failure to examine.
- [ ] 15. Hardening. None of these appears in normal use. The preamble refusal: the error text `handshake preamble too large` (the
  connection's error to the dialer). The direct-offer refusal: a decline with the text `malformed direct offer`. The follow-up lines
  (`9f48816a91`): `<peer> sent a frame this host could not decode: <reason>; answered malformed`, `<peer> did not send <kind><subject>: <reason>;
  the message was dropped`, `sync client did not send <kind><subject>: <reason>; the message was dropped`, `sync client skipped a host frame
  it could not decode: <reason>`, `<peer> did not offer an approval (<kind>)...`, `<peer> sent <kind><subject> with content nested deeper
  than 48 levels shown as text`, and `<peer> sent the resolution of approval <id> (<kind>) without its updated input: nested deeper than 48
  levels`. Pass: none of them appears between the two Macs and the owner's phones. One that does is examined for a real deeply nested tool
  result, which is the one expected cause of the bounding lines. The direct upgrade between the two Macs must still succeed as often as
  before. No direct-upgrade log line was found in the code to count, so the observable is the connection path the app shows for the link
  between the two Macs (direct or relay): record it before the upgrade and compare it after, over a day with both Macs up.
- [ ] 16. Baseline for the tombstone change. Tombstones are now kept across a re-pairing, so the paired-device store can only grow. Record
  the byte size and entry count of `paired-devices.json` in each Mac's data root before the upgrade and after the first week. Pass: the
  size changes only when a device is paired or revoked; growth with no pairing or revocation is examined.
- [ ] 17. Auto-approve and promotion (`04ff42231a`, added 2026-11-14). On a node that approves pairings by itself (`nucleicd`, or
  `hydrangead` when configured so), the diagnostics line `pairing: promotion of <first 8 characters of the device id> declined: pinned as
  <kind>, reconnects declaring another kind; auto-approve does not promote a device to a Mac; a person must approve it on a Mac, or the
  device must be re-paired` is logged once per declined promotion. Pass: it does not appear on a runner that reconnects with the kind it
  was paired with. One that does is examined: it names a paired device that now declares another kind, which is either a runner that was
  re-provisioned (re-pair it with a code) or the case the rule exists for. The send-result refusals (`a912dc4b4a`) are covered by the
  `sync client did not send` and `<peer> did not send` lines of item 15; a message to a Mac with no live session now shows its reason in
  the app instead of vanishing, so a user report of that is read against those lines.
- [ ] 18. Mesh view for local programs (tenancy wave T4, `5883d03b19`, added 2026-11-14). It matters only on a `hydrangead` that a
  local program reads through `hydrangead control mesh ...`; on a soak where none does, mark it NOT JUDGED. Lines, with `<8>` the first
  eight characters of an ID and `<tag>` meaning `<8> on <8>` (a session on a host): the daemon's lines go to its standard error, the
  `view:` lines to the node's diagnostics log, and the three `mesh:` lines to `mesh-lifecycle` on a Mac.
  (a) Migration, once per migrated client at the first start after the upgrade: `hydrangead: clients: client <name> (<id>) was approved
  with the former default rights: mesh.view dropped (grant it by name with `hydrangead clients approve <client> --rights ...`)`. Pass:
  it names only programs approved without named rights before the upgrade; a program the owner uses must be granted the right by name,
  and a later `refused <verb>` line (below) is the sign that one was not.
  (b) Usage and refusal, once per connection and verb: `hydrangead: control: client <name> (<id>) uses <verb>` and `hydrangead: control:
  client <name> (<id>) refused <verb>: needs mesh.view`. Pass: no `refused` line for a program the owner granted the right to.
  (c) The view layer: `view: following <tag> (readers <n>, holders <h>)` and `view: stopped following <tag>: <idle|disconnected|refused|
  reverted|stopped> after <duration>, <n> events served` should match in count; `view: <8> disconnected: <n> session(s) and <m>
  follow(s) dropped` follows a host's disconnect; `view: <8> session list not yet received on this connection: serving no sessions for
  it` and `view: <8> dashboard not yet received on this connection: serving no projects for it` appear once per connection. Examine:
  `view: busy: ...` (a cap was reached), `view: closing <tag> to make room: no holder counts on it`, `view: transcript hole for <tag>:
  <n> event(s) never sent; buffer restarted at <seq>`, `view: transcript gap for <tag>: <n> missed (host holds no older events)`,
  `view: transcript for <tag>: host's snapshot not received in time`, `view: <tag> still closing after <duration>`, and `view: diff for
  <tag> unavailable: <refused|not connected|timed out>`.
  (d) Guests, only if a guest is paired (not in a soak; item 10 expects none): `mesh: project keys re-read for <g> guest
  connection(s): <before> to <after> key(s); <n> visible session(s) dropped` (V9, one per pass and only when the keys changed),
  `mesh: guest <8> view held until its project keys are re-read: the project set changed` (V14, once per stale period) and `mesh: guest
  <8> sent a filtered session list: <n> session(s) left its view` (V13, after a drop). Pass: every V14 is followed by the guest's list
  and dashboard being sent again; a guest held at nothing for longer than the 30 s key interval is examined, since the host's key task
  may not be running.
- [ ] 19. Vault V3 (`e93cccff0c`, added 2026-11-14). Nothing in the product builds the broker or registers an executor, so no fill, no
  approval card and no executor line can occur; any `vault: fill requested`, `vault: filled`, `vault: refused`, `vault: approval`,
  `vault: breaker` or `vault: executor` line is a failure to examine. Lines that can occur on a node with the vault on, `<8>` being the first
  eight characters of an ID (the node lines go to the node's diagnostics log, the two `ConnectionHandler` lines to the mesh log):
  (a) Rotation hold. Only a rotation, or a new entry, authored by a daemon or another member that is not a Mac produces it: `vault: held
  entry <8> v<n> from <8> author <8> ... for rotation` (or `for widening,rotation`). A soak authors no entry, so none should appear; one
  that does names a device that wrote an entry, which is examined. `vault: not confirmed entry <8> reason needsMac|useAuthoring|guest|
  heldChanged` and `vault: not committed entry <8> reason heldContent` need a person or a program to act on a held entry, so they are
  examined the same way.
  (b) `vault: evicted entry <8> copies <n> reason heldCopyCap`: a held-derived recently-deleted copy was dropped because an entry already
  had 2. It needs held records to be displaced, so it should not appear; one that does means a device that is not a Mac keeps rotating an
  entry. `vault: eviction failed entry <8> reason heldCopyCap` is a store error and is examined at once.
  (c) Fill view, served on every node whose vault is on. `vault fill view: opened by <8>` and `vault fill view: closed <8> reason
  idle|ended|error` appear only if a peer opens a view, which no program does yet; none is expected. `vault fill view: refused <8> reason
  forbidden|unsupported|tooManyViews` and `vault fill view: declined <8> <op> executor ... reason
  malformed|unsupported|unknownExecutor|executorRefused|notYours` mean a peer sent a fill message: a guest, or a device that does not
  advertise `canHoldVaultEntries`, is `forbidden`, and `unknownExecutor` is expected from any peer that asks, because the executor list is
  empty. Name the device and check what it runs. `vault fill view: <8> suppressed <n> lines` means a peer flooded the view.
  (d) Start lap. The `nodeStartLaps:` line has a `vaultFill=<n> ms` lap next to `vault`, and its value is small. A value near the 3,000 ms
  bound of the sealing-key read is the stalled read of item 14 again.
  (e) The two `ConnectionHandler` lines, once per message that needed it: `<peer> sent <kind><subject> with <n> private tool result(s)
  reduced to their outcome` and `<peer> sent <kind><subject> with <n> private tool call input(s) reduced to the tool name`. The first
  appears when a tool result starts with `{"private":true,` (the marker is in-band, so page text or command output that begins with it
  counts); the second when a tool named `credentials_*` is called. No tool of that name is served yet, so either line is examined for what
  ran.
- [ ] 20. Claude container login (companion item E1, `d74ce3247`, added 2026-11-15). Only on a Mac, and only for a Claude session that runs in a
  container. `<tag>` is the session's short ID and `<label>` the listener's label; the lines go to the `claudeAuth` log category. None
  records a token, a key or a path.
  (a) Ordinary. `[path-refused] <label> <METHOD> <path> observed (+<n> more)`: a request to an Anthropic path other than `POST /v1/messages`
  and `HEAD /api/hello` was forwarded because the path rule is in log-only mode (`nucleic.claude.tokenProxy.pathPolicy` set to `observe`,
  the log-only day of drill E1-O2). Each distinct method and path is logged once, then at most one line a minute with a count, so the
  day's lines are the list of paths to consider for the allowlist; none is a fault. Also ordinary, once per session home and not on
  later turns: `Claude session home <tag>: settings.json removed <key names>` (or `settings.local.json`, or `.claude.json`) when the
  user's own settings carry a credential, endpoint, proxy or helper key; a key that switches the endpoint also shows the user a note in
  the session. The same line on every turn of one home means something in the container writes the key back: examine. Chosen by the
  owner: `Claude container login: token proxy is off by setting; containers receive the access token` (once per run).
  (b) A turn was refused or a request was answered locally; each is examined, and none of them means a leak. `Claude container login:
  turn not started reason noRelay` (the container was created without the relay socket) and `reason notListening` (the proxy was not
  serving): the turn failed instead of running on the token. `Claude container login: this host has no container credential proxy;
  containers receive the access token` should not appear on a Mac with the app. `[path-refused] <label> <METHOD> <path> enforced (+<n>
  more)`: a request was answered 403 under the enforced rule; if the CLI needs that path, a turn fails or loses a feature and the path is
  a candidate for the allowlist, and if it does not, something in the container asked for it. `[token-wait] <label> answered 503 locally:
  token provider did not answer within 30 s (+<n> more)`: the CLI retries it; expected only while a sign-in has been open for longer
  than 30 s, and otherwise the broker or the Keychain read stalled. `Claude session home <tag>: home changed during turn setup (<step>);
  turn not started`, with `<step>` one of `seeding`, `config seed`, `hook passthrough`, `login file`, `settings`, `settings re-seed`,
  `config`, `ssh config`, `git credentials`, `agent login`, `agent seeding`: the home's directory was replaced between two steps of the
  setup, which a container can do in a shared control container; one such line is examined, and it is read as group (c) when it
  repeats for one session.
  (c) Examine at once: something in a container planted a link or a special file, or a request tried to aim the proxy at another host.
  `Claude session home <tag>: session directory is not a directory of this user; turn not started`; `Claude session home <tag>: home is
  not a directory of this user; turn not started`; `Claude session home <tag>: replaced a link at claude-home` (the turn ran with a fresh
  home); `Claude session home <tag>: removed a login file without reading it` (this build writes no login file into a home, so a
  container wrote one); `Claude session home <tag>: <file> replaced by a link or special file after the re-seed; removed`; `SSH config:
  removed a link or special entry at .ssh` and `... at .ssh/config`; `SSH config: left unchanged (too large or not readable as a regular
  file)` (over 1 MiB, or not a regular file); `Managed Git provisioning: removed a link or special entry at <name>`; and `[target-refused]
  <label> <METHOD> request target is not origin-form (+<n> more)` (a request whose target was a full URL or a `CONNECT` host). Name the
  session, find what ran in its container and look at that session's home. These lines are the only trace of an attempt. The open items
  of the entry '2026-11-15, third entry: E1 built' (a link at `.codex` or `.grok`, a swap of `.ssh`) write no line at all.
  (d) Pass: nothing from (c); from (b) only what a sign-in or a log-only day explains; a Claude subscription turn in a container
  completes, and a `printenv` in that session returns a fixed stand-in where the access token was.
- [ ] 21. Session-directory stopgaps (H1-0, `0dbe9eb6d` and `d8425c3b9`, added 2026-11-16). Both Macs, from the first launch of a build that contains
  them. `<8>` is the first eight characters of a chat's ID. No line holds a token, a login value or file contents. These lines are the only trace of an
  attempt: the cases H1-0 leaves open (a swap at an intermediate directory, a swap of `.codex` or `.grok` between check and effect, a hard link) write no line.
  (a) Planted link, FIFO or directory: **examine at once**, because each means something that can write the chat's directory or home (an agent in the shared
  control container, or the chat's own agent in its home) created a link, a FIFO, a directory or an oversized file where the host expected a regular file. Name the
  chat and look at what ran in it. In the unified log, subsystem `com.nucleic`: `side_file_refused file=<name> session=<8> op=<operation> errno=<n>` (category
  `transcript-settled`, error level, once per file and operation per process: the render index, a cursor source, the seam check, hydrate or preview refused to open
  a side file; the chat still works, without that acceleration; the entry is left as it is). The login files of a Codex or Grok home, notice level, `<dir>` being
  `.codex` or `.grok`: `Agent home <tag>: replaced a link or special entry at <dir>` (the host removed a planted link and went on with a fresh directory) and
  `Agent home <tag>: could not replace a link or special entry at <dir>`; `Agent home <tag>: <dir> is not a directory; login step skipped`; `Agent home <tag>:
  auth.json under <dir> is not a file or a link; left in place`; and on the read-back of a refreshed login, `Agent home <tag>: <dir> is not a directory; nothing
  adopted` and `Agent home <tag>: auth.json under <dir> is not a regular file; nothing adopted`. An archive that is not what the archiver wrote: `Session
  storage: refused the archive of <8>: <reason>` (once per chat and reason per process; the reason names what was wrong, for example that the archive is not a
  regular file, that a member lies beneath a symbolic-link member, that a member has an absolute name or lies outside the session's directory, or that the
  archive changed while it was read; no member name or path is in the line). The same refusal shows the user 'This chat's archive could not be opened, so its
  history cannot be shown', and the archive is kept. `Session storage: there is no usable private work directory beside Chat Storage (a link is at its work
  directory's name)` or `(something other than a directory is at its work directory's name)` or `(its work directory is not owned by this user)`: something
  replaced the private work directory's name beside the sessions root, which no container mounts unless Chat Storage was relocated inside a mounted tree.
  (b) Examine, not necessarily hostile. `Session storage: the archiver's private work directory is unusable (<reason>); archive operations that need it are
  refused` (once per process; the reasons are `an operation directory cannot be created`, `it cannot be created`, `it is not a directory`, `the sessions root
  has no usable name` and `the sessions root cannot be inspected (errno <n>)`). `Session storage: there is no usable private work directory beside Chat Storage
  (<reason>), so archived chats cannot be opened or archived there; moving Chat Storage into a folder on that volume fixes it`: expected only when Chat Storage
  sits at the top of a volume or its parent folder cannot be written, which the owner knows; on any other Mac it is a fault. `Session storage: the archiver's work
  directory is on a volume without file locks; operations run unlocked there and its start-up sweep removes nothing`: expected only on a network volume.
  `Session storage: kept a staged extraction of <8> in the private work directory: its archive is gone, so it may be the only copy`: an interrupted restore left a
  staged unpack that may hold the only copy of a chat; look in `<parent of Chat Storage>/.<Chat Storage folder name>.nucleic-work` before anything is cleaned.
  `Session storage: <name> appeared during a staged restore; keeping the directory and leaving the archive in place` and `Session storage: extracting <id> failed
  (<error>); the archive is kept`: a restore met an existing directory or failed; the archive is untouched. In the package's log, subsystem `com.nucleic`,
  category `transcript`: `Native transcript snapshot skipped: size <n> bytes exceeds the limit (session <id>)` (notice, once per session): a native transcript over 8
  GiB is not snapshotted; a transcript that large is not expected, so it is examined for a sparse file made by something in the container (as group (a)).
  (c) Pass: none of (a) on either Mac; none of (b) except what the owner's own storage layout explains; snapshots of ordinary chats continue (no `Native transcript
  snapshot skipped` line for a chat of ordinary size, and the process footprint does not climb during a snapshot pass).
- [ ] 22. Relocation repair (R1, `005d82678`, added 2026-11-16). Both Macs, at each launch. The lines go to the unified log, subsystem `com.nucleic`, category
  `session-storage` (notice level); the integrity scan's own line is in the same unified log. An ordinary launch, with no row outside the registered sessions root,
  logs nothing from the repair and does no file check. None of these lines means a planted link or FIFO; the one place a link matters is the journal file's
  name, which is in the data root, not under a container's mounts.
  (a) A Mac whose Chat Storage was never moved: no `Session storage path repair` line at all. A Mac whose Chat Storage was moved on a canary or dev build: one line at
  the first launch of this build, `Session storage path repair: <n> of <m> planned chats rebased onto the registered root (<k> native transcript paths)`, with
  `n` equal to `m` and the chats that existed at the move opening again with their history; no line at later launches. A trailing `; left alone: <count> <reason>`
  names rows the repair did not touch, by reason: `storedVolumeAbsent` (the stored root is on a volume that is not mounted: expected if the drive is unplugged,
  and a fault to fix if the drive is gone for good, see the follow-up on repointing), `storedStorageExists` (the chat has files at its old place and its row was
  not rebased: examine which copy is the real one before anything is deleted), `caseVariantOfCurrentRoot`, `unrecognisedLayout` and `noStorage` (the row has no
  files anywhere). `; the registered root is absent` means Chat Storage's folder is missing, for instance an unmounted drive.
  (b) Examine: `Session storage path repair: skipped, the file checks for <n> chats outside the registered root did not finish within the deadline; nothing written,
  the next launch tries again` (a stalled volume; a repeat on every launch means a mount that hangs); `Session storage path repair: skipped (<failure>)` and
  `Session storage path repair: skipped, <n> planned rebases not written (<failure>)` (the journal or the database write failed; the failure text names only an error
  type; nothing was rebased, or rows may have reverted while journal lines were written, so read the journal before trusting it). The integrity scan line
  `Session storage integrity scan: <n> chats checked, <q> quarantined (<f> new), <r> under a missing root, ...` has `r` above zero only while a sessions root is
  missing; the scan no longer re-creates the folder, so 'Move Back' stays possible.
  (c) The journal `session-path-repair.jsonl` in the data root: absent on a Mac that never moved storage; otherwise one line per rebased chat, written before the row
  changed, holding only IDs, paths and a date. It stays small. A new set of lines at every launch means a row keeps reverting (a failed write, or something
  rewriting the stored path), and is examined.
  (d) Pass: no line on a Mac that never moved storage; on one that did, the single line above and then silence; no chat that vanishes when clicked.
- [ ] 23. What to check on the two Macs after the build that contains H1-0 and R1 is installed (added 2026-11-16; it is not a log search). (1) An archived chat
  restores: open one that exists only as a packed archive (`<id>.tar.gz` in Chat Storage; archive mutations pack chats only once they are on, so on a Mac where they are
  off pick any chat the Mac packed earlier, or skip this check and say so); its history shows, and no `Session storage: refused the archive` line appears for an
  archive the app wrote itself. (2) No `.nucleic-work` directories pile up: beside Chat Storage there is exactly one `.<folder name>.nucleic-work` directory, and its
  contents are empty or a few short-lived operation directories that a later launch's sweep removes; a second such directory, or a count that grows from day to day,
  means operations are not being cleaned up. (3) The repair's journal file stays absent or small (item 22 (c)). (4) Launch time is unchanged from the previous build:
  with no row outside the root the repair costs one table scan on a background thread, a few milliseconds for about 2,200 rows, and no file check; compare the time to
  a usable sidebar and the `nodeStart laps:` line with the previous build's. (5) A Codex or Grok chat in a container still starts, and a login the agent refreshed is
  still adopted after the turn (the read-back now refuses a link or special file, which an honest home does not hold). (6) A chat's snapshots still ship and the
  footprint stays flat during a snapshot pass.
- [ ] 24. The stale presence card after a link drop (the finding of the entry of 2026-11-16, fix P1; added 2026-11-16, for the next soak). Both Macs, any build before P1
  is installed. No line holds a token, a login value or file contents. **What the defect looks like in the logs** (a chat sent to the other Mac stays waiting although that
  Mac is connected; the user sees it as a parked chat or as the other Mac missing from the composer's choice of where to materialise): on the dispatching Mac, the node's
  diagnostics line `dispatch: materializer tier missed (no host); <id>: presenceNotReady` (`<id>` is the first characters of the chat's ID); in the app's mesh log, a
  catch-up line for `runner.presence` (`casts ⇐ <host> (catch-up)` with `runner.presence×1`) shortly after `peer connected: <host>`, followed by a `presence: <host> …`
  line; and on the other Mac, no further presence cast (`cast → runner.presence #<n>`) after its last good one. The catch-up line alone is ordinary on every reconnect;
  it is the three together, for one chat, that identify the defect. Examine the first time it is seen, and note whether it healed by itself at the next link drop or only
  when the other Mac's card changed or its app was relaunched. **What to check once a build with P1 is installed on both Macs:** drop the link for a few seconds (switch
  one Mac's network off and on) and send a chat that has to be materialised on the other Mac; it lands there, with nothing changed on the other Mac in between, and the
  `presenceNotReady` line does not appear for it. Repeat it a few times, since the defect needs the newer card to arrive before the older batch. Still not covered by P1 and
  not a failure of it: a parked chat that waits because a host's readiness flipped with no presence change (follow-up in the entry of 2026-11-16). **Added later on 2026-11-16:** the headless-runner materialization test that led to this item turned out to have a different cause, a
  publication by a stopped node (the bullet 'The load-sensitive test, corrected' in the entry of 2026-11-16), so the lines above are what to look for on real machines, and after a build with the
  fix is installed the check stays the same: a chat sent across a brief link drop lands. (c) Pass: no
  `presenceNotReady` line for a Mac that is connected and ready; a chat sent across a brief link drop lands.
  **Updated 2026-11-18: the fix is committed** (`18e89e855`, the node; `e3a1888e4`, the app), on this branch only. **It ships only after the owner squashes this branch into `dev`** (`dev`
  receives single-parent squashes made by the owner), and a build cut from `dev` after that contains it; the running Canary builds do not. The check once such a build is installed on both
  Macs is unchanged, as above: drop the link for a few seconds and send a chat that has to be materialised on the other Mac; it lands, and no `presenceNotReady` line appears for it.
  What the fix does not close is listed in the entry of 2026-11-18.

**2026-11-14: planning for T4, V3 and G-W12, and the owner's nine answers, and five commits of fixes (plans `12ac7a43d1`, `71f23d46c6`, `270997076d`; code `a912dc4b4a`, `34357750a0`, `3f78d11e49`, `04ff42231a`, `c7a755383a`).**
No build was cut. The five code commits are on `nucleic/tidy-coral-lynx-jkxd`, on top of `7a04c07c85`. The T4 work breakdown (tenancy plan section 7.2), the V3 work breakdown (vault plan section 6.2) and the
proposed wire item G-W12, the Mac-signed start permit (gateway plan section 6.8a), are written, and each was revised after a critic pass.
- **Owner answers.** Tenancy T4: Q1 (guest shared preferences and project settings wait for T7), Q2 (`WireProject.repoKey` for guests),
  Q3 (`meshDiff` and the control bodies) and Q5 (`mesh.view` leaves `defaultApprovedRights`); Q4 was not asked and stays as approved.
  Vault V3: Q2 (the daemon's operator confirms its own copy, not a rotation), Q3 (a fill's audit event names the executor and a salted
  site digest) and Q4 (`credentials_list` shows a cut, cleaned label). Gateway: WQ9 (every guest needs a Mac-signed approval unless it
  holds `confirm.exempt`, replacing `confirm.required`). A ninth answer came later the same day: tenancy decision af, below. See the
  Decisions table.
- **Three defects found by this planning and by the follow-ups' verification, fixed before T4 and V3** (all three are in commits on the
  branch, none in `dev` or a build). (1) `3f78d11e49`: on Linux every child started with SIGHUP, SIGINT and SIGTERM blocked (inherited
  from libdispatch and Swift concurrency threads), so a graceful stop only took effect at SIGKILL and two lease paths without a SIGKILL
  step did nothing; a hung git command is now killed 0.3 s after its deadline instead of 3.3 s. Not changed: those two lease paths and the
  root package's login-shell and pre-land hook timeouts still have no SIGKILL step, so a child that ignores SIGTERM keeps running.
  (2) `c7a755383a`: `hydrangead` never drained the node's event stream, which grew without bound; the daemon now reads and discards it
  and counts what it drained. (3) `04ff42231a`: auto-approve promoted a reconnecting device to a Mac with nobody asked (tenancy rule
  T3-21, vault K0); an auto-approving node now declines a promotion of a pinned device, and `hydrangead` refuses node kind `mac` with
  auto-approve. First pairings with a live code stay automatic.
- **Send results, owner decision aa (`a912dc4b4a`).** `SyncClient.send`, `PeerClient.sendCommand`, `PeerClient.respondRemoteApproval`
  and the lease wrappers return `SyncClient.SendResult` (sent, no session or refused), and both apps tell the user why a send did not go
  out. An adversarial review found two iPhone faults and nine smaller points; all are fixed in the commit. The iPhone app has no test
  target, so its logic is compiled but not tested. Tenancy plan section 6 item 15 is built.
- **NucleicCore did not build on Linux (`34357750a0`).** The root package's NucleicCore, which `nucleicd` is built from, had been broken
  by three missing or unguarded imports, the oldest since 2026-11-03. Nothing builds the root package on Linux routinely, so nobody saw
  it. NucleicCore and the `nucleicd` product build on Linux again. Import blocks only; nothing changes on macOS. No routine build was
  added.
- **Verification of the five commits.** macOS: hydrangea 5,891 Swift Testing and 43 XCTest; the app 4,755 and 136 with the one known
  issue `nodeOverrideGateBoundsTheWaitAndNamesTheHolder`; the iOS scheme builds with its widget extension. Linux: 27 modules, 6,016 and 36;
  NucleicCore and the `nucleicd` product build. Convergence 553 PASS and 0 DRIFT, with ABI fixtures 545 of 545. Purity 186 hits with 8
  unclassified, unchanged. Three full Linux `HydrangeaNodeTests` runs finished, so lease P6 did not hang.
- **Disk on octopus (corrects the disk items of the 2026-11-12 and 2026-11-13 entry).** On 2026-11-14 octopus was down to about 20 GiB
  free. The cause was not live data: five Time Machine local snapshots of 2026-11-13 held every file deleted since they were taken (a day
  of deleted Linux scratch images and build output). Deleting 34 GiB the owner approved (a 25 GB macOS restore image and an old
  worktree's build output) freed nothing until the owner approved deleting the five snapshots; `tmutil deletelocalsnapshots` then released
  about 108 GiB (23 GiB free to 131 GiB). The earlier failures of lane-mirror tests on the Mac were this (free space under the 46.3 GiB
  floor), not the working directory of the test run. The owner step 'free disk space on octopus' is done. What remains is a habit: when
  space is short, check `tmutil listlocalsnapshots /` first, and deleting snapshots is the owner's decision each time.
- **Open: a mesh soak test.** `HydrangeaMeshBudgetSoakTests.aSlowFollowerParksIsResetExplicitly…` failed in one of three full Linux
  `HydrangeaNodeTests` runs and in 2 of 16 runs alone on the new tree, against 0 of 16 on the tree before. It was already listed as
  load-sensitive. It is being investigated; no cause is recorded here.
- **Decision af (owner, a ninth answer, 2026-11-14).** `PeerClient.sendRemoteInput` and its lease wrapper return the same
  `SyncClient.SendResult`, so the Mac app can say why a message typed into a chat on another Mac was not sent and keep the text. No new
  type, no wire change. Tenancy plan decision af and section 6 item 18. Built later the same day in `2c59c3525c` (see the next entry).
- **Sizes awaiting the owner's approval.** The breakdowns size V3 at 16 eng-days against 6 in the estimate and T4 at about 9.75 against
  4; G-W12 would add about 7 if approved. The plans' estimate tables and totals are not changed.
- **Open for the owner.** WQ5 to WQ8, WQ10 and WQ11 (before T5); and the new sizes. The question whether typing into a chat on another
  Mac should also report a failed send is answered (decision af).
- **Next.** The input-result change (item 18) and T4 parts V-A, V-B and V-D have landed (next entry); then V3. Watch item 17 above covers
  the declined-promotion line.
- **Shipping.** Nothing after Canary 1042 is on `dev`. `dev` receives this branch as single-parent squashes made by the owner, so all of
  this ships only after the owner squashes the branch again.

**2026-11-14, later: tenancy wave T4, the input-result change and a test fix (`2c59c3525c`, `a1fb68b9a1`, `5883d03b19`).**
No build was cut. Three commits on `nucleic/tidy-coral-lynx-jkxd`, on top of `b8aaac7ae9`.
- **Commits.** `2c59c3525c` (decision af, tenancy plan section 6 item 18): `PeerClient.sendRemoteInput` and
  `HydrangeaNodeClientLease.sendRemoteInput` return `SyncClient.SendResult`; the Mac app puts unsent text back only into the chat it
  came from and otherwise saves it to the prompt stash; an older race that could send a message to whichever chat was open is closed in
  the same function. `a1fb68b9a1`: the transcript mirror tests wait for the fetch with a bound (`TranscriptMirrorTests.backfillsGapFromOwner`
  failed about one run in three, alone). `5883d03b19` (68 files): tenancy wave T4, a read-only view of the mesh for local programs on
  `hydrangead`: five control commands (`meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`, `meshDiff`) behind the `mesh.view`
  right, `hydrangead control mesh ...`, a node view layer (`HydrangeaNodeView`, package access) that the external gateway will call later,
  `WireProject.repoKey` (item 16) and the `meshDiff` and control bodies (item 17), both built. `protocol-abi` stays at 545 of 545.
- **Verification of the three.** macOS: hydrangea 6,011 Swift Testing and 43 XCTest; the app 4,762 and 136 with the one known issue
  `nodeOverrideGateBoundsTheWaitAndNamesTheHolder`; the iOS scheme builds with its widget extension. Linux: 27 modules, 6,145 and 36,
  including nine end-to-end tests on real nodes that compile only on Linux (`LinuxNodeViewEndToEndTests`,
  `LinuxNodeViewThreeNodeTests`, `LinuxDaemonMeshViewEndToEndTests`); each wave suite five of five on both platforms. Convergence 553
  PASS and 0 DRIFT, ABI fixtures 545 of 545. Purity 186 hits with 8 unclassified, unchanged.
- **Five faults two adversarial reviews found in T4, fixed in `5883d03b19`.** (1) A guest's dashboard was not re-sent after a project key
  change. (2) Programs approved before T4 kept the view right. (3) A kept subscription had a silent gap in its transcript. (4) A large
  diff's file list exceeded the control frame and killed the client's connection. (5) A failed diff request waited out its 15 s timeout.
  About twenty smaller points were fixed with them.
- **Supervisor decisions during the wave** (tenancy plan rules T3-22 to T3-26; none is an owner decision, and the owner may overturn them).
  T3-22: a guest's view fails closed while its project keys are stale, until a read that started after a project-set change has been
  applied; this goes beyond the plan, which would have left a window in which a guest saw a session whose project had just left its set.
  T3-23: programs approved before T4 without named rights lose `mesh.view` by a one-time migration (registry file version 2); legacy and
  bootstrap clients keep it. T3-24: `repoKey` is also set for a guest granted all projects, and for a project with no root commit it
  is derived from the remote. T3-25: when a local program disconnects only its mesh reads are cancelled; `sessionEvents` (T1) still
  ignores cancellation. T3-26: no new control error codes; an unsupported host and a timeout both answer `failed`, told apart by the message.
- **Load-sensitive tests** seen failing in full runs and passing alone (not in this wave's code). macOS:
  `HydrangeaNodeLanesWave4Tests.aLaneIsPlacedWhereTheHostSaysAndAnOldDefaultLaneIsRebuiltThere`, `HydrangeaLeaseVMGuestTraceTests`
  ('A guest the tap does not host contributes nothing'), and, newly seen in the root package,
  `HydrangeaMaterializationMacVerticalSliceTests.headlessRunnerReloadsVaultAfterRestartAndMaterializes`. Linux:
  `SyncHostBudgetSoakTests.reservingLaneProducersHoldASlowLink…`,
  `HydrangeaServeTickWorktreeCacheTests.anEntryIsRefreshedAfterItsMaxAgeWhateverTheGenerationSays` (about one run in three, even alone),
  `HydrangeaLeaseP4MeshTests` (two tests) and `HydrangeaMeshBudgetSoakTests.aSlowFollowerParksIsResetExplicitly…`.
- **Open: the mesh soak test.** `HydrangeaMeshBudgetSoakTests.aSlowFollowerParksIsResetExplicitly…` failed in two of three full Linux
  `HydrangeaNodeTests` runs on the tree of these commits and passed alone three of three. Its investigation is still running; no
  cause is recorded here.
- **Open for the owner.** WQ5 to WQ8, WQ10 and WQ11 (the six G-W12 questions, before T5). `repoKey` for a guest granted all projects
  (T3-24). Two additive control error codes, one for an unsupported host and one for a timeout (T3-26). A public requirement on the
  host delegates for a guest's project keys: a node built from the public host delegates serves a project-scoped guest nothing today
  (`HydrangeaHostDelegateBridge` has no `guestProjectKeys`), so the project-scoped cases are tested at the mesh level and not end to end.
  The sizes: T4 came to about 9.75 eng-days against 4, V3 is sized at 16 against 6, and G-W12 at about 7 if approved; the estimate
  tables are not changed. Smaller open points, with what closes each, are in the tenancy plan's section 7.2.10 (items 12 to 18).
- **Next.** Vault wave V3, being written now.
- **Shipping.** Nothing after Canary 1042 is on `dev`. `dev` receives this branch as single-parent squashes made by the owner, so all of
  this ships only after the owner squashes the branch again.

**2026-11-14, later still: vault wave V3 and a soak test fix (`ebdadbcccb`, `e93cccff0c`).**
No build was cut. Two commits on `nucleic/tidy-coral-lynx-jkxd`. The owner merged `dev` into the branch at `c07d324686` (2026-11-14, 15:04
Pacific; one file of the app, `Sources/NucleicCore/OAuthLoopback.swift`); `ebdadbcccb` is below that merge in history and `e93cccff0c` sits
on top of it.
- **Commits.** `ebdadbcccb`: `HydrangeaMeshBudgetSoakTests.aSlowFollowerParksIsResetExplicitly` failed about one run in four on a two-core
  Linux container. The investigation found no regression and no product defect: 31 of 144 traced runs failed before the Linux signal-mask
  change (`3f78d11e49`) and 40 of 144 after, and of 219,000 git children traced none was killed at a deadline or a cancel. The cause is
  in the test: its converge loop counted 400 iterations of eight 5 ms sleeps, which bounds how fast the machine is, not how long the
  follower takes. It now runs against a 120 s wall-clock deadline and reports how long it waited. The healthy follower's fetch bounds go
  from 5 s and 10 s to 30 s; under load that fetch sometimes took 6 to 25 s on both trees, and why is not known. Test-only. Not changed: a
  second test in the same file still uses the same fixed-count pattern (200 iterations), and several polls later in the test have bounds
  of 10 s and 20 s. This closes the 'Open: a mesh soak test' items of the two earlier 2026-11-14 entries. `e93cccff0c` (119 files): vault
  wave V3, below.
- **What V3 is.** An agent can ask for a saved login to be filled into a page without holding it: it sees handles and outcomes, and the
  secret travels sealed to the executor that shows the page. The pieces are the fill broker (table B of the vault plan's section 6.2: vault
  switch and breaker, the entry and its grant, the workspace and an admitted executor, a page attestation no older than 2 s, origin and
  field checks, limits, an approval card for per-use entries), the executor contract with a registry, a transport over a live view served by
  the executor's host and a conformance library with a fake executor, the hold on a rotation or new entry written by a device that is not a
  member Mac (table P3, with rules A and E), the reduction of vault tool results and call inputs on the display path, the fill messages, the
  capability `canHostVaultExecutors`, 11 new audit kinds and the corpus `vault-fill/v1` (35 files; `vault-audit/v1` gains 12 and
  `vault-entry/v1` gains 3). `protocol-abi` is untouched (545 of 545). The 119 files are 36 source, 30 test, 52 fixture and one file of the
  app (`Sources/NucleicCore/AppStore+SharedPreferences.swift`, which classifies two executor class names as local).
- **V3 is not wired.** No production code builds the broker, registers an executor or exposes the tools, no target links
  `HydrangeaVaultTools`, and the only executor is the fake one, admitted only through a test seam. After this commit nobody can fill
  anything. Live on a node whose vault is on: the rotation hold with rules A and E and the confirm refusals; the held-copy cap; the
  capability `canHostVaultExecutors`, with live views forced on; the fill view served, answering an empty executor list; the reduction of
  results and call inputs of any tool named `credentials_*` on the sync wire and in `hydrangead`'s control replies; and the `vaultFill`
  start lap. Nothing reads the `hydrangea.vault.enabled` setting yet (the broker's switch is `setEnabled`).
- **Verification.** On the committed tree, macOS: hydrangea 6,410 Swift Testing and 43 XCTest; the vault suites five times
  (`HydrangeaVaultTests` 510, `HydrangeaVaultToolsTests` 33, `HydrangeaVaultExecutorConformanceTests` 25, the node fill suite 21, the node
  trust suite 6); the app's package builds and `SharedPreferencesRegistryTests` passes 19 of 19. On the tree before the last small round,
  macOS: the app's full suite 4,762 and 136 with the one known issue `nodeOverrideGateBoundsTheWaitAndNamesTheHolder`, and the iOS scheme
  builds. The app's full suite and the iOS build were not repeated on the committed tree. Linux (committed tree): 29 modules, 6,558 and 36;
  `LinuxVaultFillEndToEndTests` 11, `LinuxVaultRotationHoldEndToEndTests` 3 and `LinuxVaultReplicationEndToEndTests` 6, five times each
  (they compile only on Linux); `HydrangeaNodeTests` 1,447. Convergence 553 PASS and 0 DRIFT, ABI fixtures 545 of 545. Purity 186 hits with
  8 unclassified, unchanged.
- **Seven faults three review rounds found in V3, fixed before `e93cccff0c`.** Two adversarial reviews of the wave found four. (1) A
  sent secret could end with no audit event of its own: junk-handle calls used up the session's refusal slots, and a fill whose receipt
  then went wrong was counted into a suppressed total that nothing wrote. (2) Any signed app was accepted as the browser. (3) A held
  rotation that was displaced was discarded with no copy. (4) A stale hold reason lent old content: the rule that keeps held content out of
  fills read the reason recorded when the record was held, which could be out of date. A re-review of those fixes found two that the fixes
  had introduced. (5) The kept copies of held records could be filled by a daemon, so a Mac's own old password was not kept. (6) A second
  attestation after a slow approval skipped the full last check. A review of the corrections found one more. (7) A path under an allowed
  Apple root that links to the writable volume (`/System/Library/CoreServices/CoreTypes.bundle/Contents/Library`) was accepted; it is now
  one of 8 excluded subtrees. Smaller points were fixed with them.
- **Found on the build Mac on 2026-11-14.** `/System/Volumes/Preboot/Cryptexes` and its `Incoming` directory are mode 0777 on macOS 27.2
  (26B5101f). That is why the allowlist's cryptex roots are narrowed to `App/` and `OS/`. `/Applications/Safari.app` is refused (a link to
  the writable volume).
- **Where the code differs from the plan's frozen text of section 6.2** (the vault plan is updated separately): the associated data also
  binds `fields` and `submit`; the broker takes extra parameters; `buildVaultBroker(approvals:operatorHandoff:) async throws` and
  `vaultBroker()` replace `vaultBroker(approvals:operatorHandoff:)`; `confirmHeldRotation` is new; the list leaves out entries this product
  may not use and shows no sites unless one is asked for; a 'cancel run' answer on the card denies the fill and does not cancel the run (the
  plan says it does); a vault tool's call input is reduced to `{}`; entry and device suspensions lift after 30 minutes.
  `ConnectionHandler.swift` gained two log lines although the part lists named it as untouchable.
- **Owner decisions of 2026-11-14 on V3** (four, in addition to decisions u to w; see the Decisions table): suspensions are scoped and
  expire after 30 minutes; the login list shows only usable entries and no sites unless one is asked for; a second attestation when an
  approval took longer than 10 s; a daemon's delete-and-recreate is accepted, to be shown in V7. Lettering and wording: see the vault plan,
  section 10.
- **Open, not fixed in V3** (the commit message has the full list): the audit kinds `executorAdmitted` and `executorRevoked` are declared
  and never written (admission has no caller until V5); the private marker is in-band, so a tool whose own output starts with it is
  reduced too, and closing that needs the call ids at the place results are recorded (V4, V7); on ACP backends the decoder drops the tool
  name, so a vault call's input would not be reduced there (V4); the conformance case `fill-element-changed` reports passed with a
  `skipped:` detail for a real executor, until V5; a suspension's 30 minutes do not run while a Mac sleeps; the registry logs an
  executor's class as the local executor gives it; `@unchecked Sendable` in five places; what path a real executor reports for Safari is
  for V5 to confirm.
- **Load-sensitive tests** seen failing in full runs and passing alone. macOS, the app's package, full run only:
  `HydrangeaMaterializationMacVerticalSliceTests.headlessRunnerReloadsVaultAfterRestartAndMaterializes` (known) and
  `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace` (new; passed alone three of three). Linux,
  `HydrangeaCoreTests`, on a container with about 1.7 GB usable: the 'volume free cache' test (known) and
  `HydrangeaSnapshotRestoreTests.aSuccessfulStreamDoesNotWaitForAnOrphanedGrandchild` (new; failed one of three alone; it polls about 1 s
  for a spawned child). No cause is known for either new one.
- **Operations notes.** Free disk on the build Mac was 46 to 49 GiB during these passes, against the 46.3 GiB the lane-mirror tests need,
  so a lane-mirror failure there is read against free space first. Each Linux pass takes about 4 GiB while it runs. A message sent to a
  Linux worker that had already finished woke it, and it rebuilt its 4 GiB scratch image, which sat unused until it was found and deleted;
  it probably caused the next Linux build's out-of-memory kill at two jobs.
- **Open for the owner.** Four public declarations in V3 beyond the approved list: `VaultFillRequest.additionalData(...)` also binds
  `fields:` and `submit:`; `VaultFillPayload` is `CustomReflectable` (a redacted mirror); `VaultFakeExecutor.executorClass` (made `package` in `5945a33ca`); and the fake's
  `CustomStringConvertible`, `CustomDebugStringConvertible` and `CustomReflectable` conformances. Chrome is not on the browser allowlist.
  The product-named executor classes (`nucleic.macos-guest-ax`, `nucleic.linux-guest-atspi`) are literals inside the package. The sizes: V3
  is sized at 16 eng-days against 6 in the estimate, T4 at about 9.75 against 4, and G-W12 at about 7 if approved; the estimate tables are
  not changed. Still standing from the earlier entries: WQ5 to WQ8, WQ10 and WQ11 (the six G-W12 questions, before T5); `repoKey` for a guest
  granted all projects (T3-24); two additive control error codes (T3-26); the public requirement on the host delegates for a guest's project
  keys; and the owner steps of the 2026-11-12 and 2026-11-13 entry (new build on both Macs together, iOS rebuild, `hydrangead install
  --user` on octopus and the T3 owner drill).
- **Next.** V4 (the vault's control verbs in `hydrangead`, with D2); companion E1 follows V3 under decision D4 of 2026-11-11.
- **Watch item 19** is added to the list above (the log lines a soak can see from V3).
- **Shipping.** Nothing after Canary 1042 is on `dev`. `dev` receives this branch as single-parent squashes made by the owner, so all of
  this ships only after the owner squashes the branch again.

**2026-11-15: the owner's twelve answers (documents only).**
Recorded in the four plans; no code and no build in this entry. Each answer is the recommended option, and each is recorded once in
full in the plan that owns it, with a pointer in the Decisions table.
- **The answers.**
  1. WQ5, single use: 'Named Mac, once' (gateway plan D16).
  2. WQ6, what the approval fixes: 'Task, branch, model, effort' (D17).
  3. WQ7, mandates: 'Step, project, mode, budget', about half a day in G6; it partly reverses D13's 'no Mac-side matcher' (D18).
  4. WQ8, after approval: 'Only you answer risky prompts' (D19).
  5. WQ10, proof of presence: 'Touch ID and Face ID', about 1 day in G4, with a new phone capability on the wire (D20).
  6. WQ11, long task text: 'Scroll to the end', about three quarters of a day in G4 (D21).
  7. The wire items for T5's build: 'Approve all three': G-W12, G-W1 and G-W2 are approved; G-W12's lease half waits for G-W3 (D22).
  8. Tenancy rule T3-26: 'Add both codes', `hostNotConnected` and `timedOut` in `hydrangead-control/v1`, approved and built in T5
     (tenancy decision ag, section 6 item 19).
  9. Tenancy rule T3-24: 'Keep as built', `repoKey` also for a guest granted all projects (tenancy decision ah).
  10. V3's public declarations: '1, 2, 4; make 3 package' (vault decision ab, section 10 item 47): `executorClass` became `package` in
      commit `5945a33ca` (2026-11-15), verified on macOS. The three manifest changes were not put as a question and stay
      recorded as changes the owner has been told of.
  11. Sizes: 'Accept; size at breakdown': T4 about 9.75 eng-days against 4, V3 16 against 6 (the vault core 52 to about 63), G-W12
      about 7 more. See the note of 2026-11-15 under 'Order and milestones'.
  12. The build Mac's disk: 'Delete all four': the four Time Machine local snapshots of 13 and 14 November may be deleted. A worker
      is doing it now; this entry is the only place it is recorded, and whether it finished is not recorded here.
- **What the answers unblock.** Answers 1 to 9 unblock T5's work breakdown, which is being drafted: T5 no longer waits for the owner
  (tenancy plan section 6, gateway plan sections 6.8a and 6.10). Answer 10 settles V3's public surface, so V4's breakdown, which is
  being drafted, starts from a settled surface, and the follow-up to V3 (`VaultFakeExecutor.executorClass` to
  `package`) is commit `5945a33ca` (2026-11-15), verified on macOS. Answer 11 closes the 'Sizes awaiting the owner's approval' items of the two 2026-11-14 entries. Answer 12
  gives the room the lane-mirror tests need on the build Mac (about 46.3 GiB free) once the snapshots are gone.
- **Not asked, with the default recorded.** Chrome joins the browser allowlist when its team ID has been read from a real install (V5).
  The conformance result keeps reporting a skipped case as passed with a `skipped:` detail until V5. The two product-named executor
  classes (`nucleic.macos-guest-ax`, `nucleic.linux-guest-atspi`) are decided in V5. A public `guestProjectKeys` requirement on the
  host delegates is raised when a delegate-built node must serve project-scoped guests (tenancy plan section 7.2.10 item 13).
  `Policy.mainUsageBytes` keeps its documented sentinel. The gateway's domain and DNS token are an owner step that G1's acceptance
  needs and G1's start does not.
- **Still open for the owner.** G-W3 (at G7's wave, which also approves G-W12's lease half) and G-W9 (at G3's wave). `.cancelRun` on a
  per-use fill card denies the fill and does not cancel the run (vault plan section 6.2.11 item 27). Every node with the vault on
  advertises `canServeLiveViews` (item 34). The supervisor decisions of the V3 wave (V3-D8 to V3-D22, with V3-D14 now confirmed) and
  of T4 (T3-22, T3-23, T3-25), which the owner may overturn. The owner steps of the 2026-11-12 and 2026-11-13 entry (a new build on both
  Macs together, an iOS rebuild, `hydrangead install --user` on octopus and the T3 owner drill), and the domain and DNS token. The
  completion estimate has not been re-sampled.
- **Next.** T5's breakdown and V4's breakdown are being drafted. The follow-up commit to V3 is done: `5945a33ca` (2026-11-15) made `VaultFakeExecutor.executorClass` `package` access, verified on macOS (the package builds with its tests, 595 vault tests pass, the app's package builds, convergence 553 PASS). The four Time Machine local snapshots are deleted on the build Mac too (free space went from 51 GiB to 115 GiB). *(Added later the same day: the breakdowns of T5 and V4 are written, and E1's; see the next entry.)*

**2026-11-15, second set: the owner's seven answers; three breakdowns written; E1 is being built (documents only).**
Recorded in the four plans; no code and no build in this entry. Each answer is the recommended option, and each is recorded once in
full in the plan that owns it, with a pointer in the Decisions table (the three new rows after 'Sizes accepted: T4, V3 and G-W12').
- **The answers.**
  1. E1's two public declarations, `ClaudeTokenProxy.UpstreamPathPolicy` and `guardedUpstream(_:policy:log:)`: 'Approve both'
     (vault plan decision ac, section 8 item 1). They are public because the app is a separate package.
  2. E1-Q1, the daemon's half: 'With the proxy-secret wave'. The model proxy for `hydrangead` (Part D, about 2.5 eng-days) is built
     with the wave that decision j of 2026-11-11 places right after E1; until then the daemon's containers keep the plaintext access
     token; it lands before any guest-started session can run on a daemon (decision ac).
  3. E1-Q2, other providers' keys: 'Remove in E1'. A per-session Claude container no longer receives the user's OpenAI, xAI and other
     providers' keys; a script in such a session that calls another provider with the user's key stops working until the user supplies
     a key (decision ac).
  4. E1-Q4, MCP servers' secrets in the seeded `.claude.json`: 'Later, with E3'. E1 leaves the MCP server entries; recorded as an open
     exposure (decision ac).
  5. The order of the next waves: 'E1, T5a, V4, then T5b'. T5 is split into T5a and T5b (TQ1, yes). The proxy-secret wave and E4 are
     built before T5b, so that T5b can open when it lands instead of shipping closed. TQ2 is settled in this sense: guest starts stay
     refused until E1, the proxy-secret wave, E4 and forced tracing exist, and those are scheduled ahead of T5b (tenancy decision ai).
     Where exactly the proxy-secret wave and E4 fall between V4 and T5b is the supervisor's to place.
  6. TQ4: 'Remove, with migration'. `mesh.dispatch` is no longer among the rights a local program gets when it is approved without
     named rights; a one-time migration (stored version 3) takes it from programs approved that way earlier, as T4 did for `mesh.view`
     (rule T3-23); such programs must be approved again with the right (tenancy decision aj).
  7. TQ5: 'Approve as listed'. The twelve public control bodies of T5a's eight commands are approved (tenancy decision ak).
- **Not asked, the default recorded.** E1-Q3, Anthropic API keys (Control's key in a shared control container, the daemon's
  `anthropic-api-key`): later, with E2's key-injecting proxy. E1-Q5, E1's size, is not a question any more: by the owner's standing
  decision of 2026-11-15, 'Accept; size at breakdown', a wave's size is the one its breakdown gives, so E1 is 5.5 eng-days (the plan
  had 2); the same decision accepts V4 at 15 (V4-Q4 is no longer a question) and T5 at 23.25.
- **Written today, each after a critic pass that changed its shape.**
  - V4's breakdown (vault plan section 6.3, `1c9034fd6`): the critic judged a draft of 15 days in six parts 'revise and reshape'; lease
    renewal moved out to wave V4b; the vault tools are dark in production until an executor is reachable (a session's own container is
    never a fillable workspace, mesh-started sessions get none); only the daemon's own user holding `operator` may use the vault commands
    or answer a fill card; two of its ten must-change items would have broken owner decisions.
  - T5's breakdown (tenancy plan section 7.3, `77d1775ed`): 14 must-change items taken in; a daemon's dispatch became a ranked direct
    start, so parking and the daemon's source delegate moved to T7; a local program steers only the mesh sessions it started; a tainted
    session derives its taint inside `createSession` and starts with project and local setting sources off. The breakdown is written
    as two waves, T5a and T5b.
  - E1's breakdown (vault plan section 4.1, `f437ec71c`): six must-change items taken in, among them a spawn rule that fell through to
    the real token when no proxy socket was relayed, and an upstream URL that a `CONNECT` target could point at another host.
- **Experiment P0 (vault plan 4.1.3, done 2026-11-15).** Claude Code 2.1.325 in a container with only loopback, a fake model endpoint as
  `ANTHROPIC_BASE_URL` and invented stand-ins: it completes plain, resumed and tool-calling turns with any stand-in in
  `CLAUDE_CODE_OAUTH_TOKEN`, asking the base URL only for `POST /v1/messages?beta=true` and `HEAD /api/hello`.
  It also calls the hard-coded `api.anthropic.com` about four times per turn, sending the OAuth variable's value as `Bearer` on three
  calls and the proxy's lease header on one; with `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` only `POST /v1/messages` is left.
- **The live exposure E1 closes (vault plan section 4.1, in its own words).** 'Every Claude container turn writes the user's full
  Claude login, refresh token included, as `.credentials.json` into the session's home, a directory mounted read-write into the
  container, and removes it only after the broker has finished (a refresh can keep it there for seconds); anything still running in
  that container, or any other session of a shared control container, can copy it. The app also reads a "newer" login file back from
  that home into its Keychain item, after every turn and before each export, and the credential mesh seals that item to every device:
  a hostile container can plant its own account's login with a far-future expiry and replace the user's login on every device of the
  mesh. The real access token sits in the agent's environment, readable by every process in the container. And the seeded copies of the
  user's `~/.claude/settings.json`, `settings.local.json` and `~/.claude.json` can carry Anthropic keys, a key helper or another
  endpoint.' What remains after E1: Codex and Grok login files until E2, the GitHub token and SSH keys until E3, the daemon's containers
  until Part D, Linux `nucleicd` and Windows hosts, the MCP servers' secrets, and the subscription itself, usable through the proxy from
  inside the container while the session's lease lives.
- **E1 is being built now.** Two parts, A (the plugin) and B (the app), written edit-only; then one integration build on macOS and on
  Linux, then two adversarial reviews and a re-check; one commit. Nothing of it is on `dev`.
- **The order of the next waves.** E1, then T5a, then V4, then T5b; the proxy-secret wave (with Part D) and E4 are built before T5b, their
  place between V4 and T5b being the supervisor's. V4b stays proposed until V4-Q1 is answered.
- **Sizes (the standing decision; eng-days, excluding M6; arithmetic in the note 'Revised 2026-11-15, second set').** E1 2 to 5.5 (E1 to E4
  17 to 20.5); V4 3 to 15 (the vault core 63 to 75); T5 9.5 to 23.25 as T5a 6.5 and T5b 16.75, T7 10 to 11.5 (Track T 110.75 to 126); G4
  13 to about 10 (Track G 77.5 to 74.5); remaining total 417.25 to 445. V4b (4 to 5) is not added. The completion estimate has not been
  re-sampled and no date is recomputed.
- **Still open for the owner, asked when their waves come up.** Tenancy TQ3 (the bridge's public surface), TQ6 (interrupting a revoked
  guest's sessions), TQ9 (per-guest limits), TQ10 (the text of T5's own refusals), all of T5b. Vault V4-Q1 (lease renewal to V4b), V4-Q2
  (who may use the vault commands), V4-Q3 (what 'cancel the run' does on a fill card). MCP servers' secrets stay an open exposure until E3.
  The proxy-secret wave has no size of its own in any total yet. The open items of the entry above stand.

**2026-11-15, third entry: E1 built, a Claude container holds no login (`d74ce3247`).**
No build was cut. One commit on `nucleic/tidy-coral-lynx-jkxd`, 36 files, 9,523 insertions and 355 deletions. Nothing after Canary 1042 is on
`dev`; it receives this branch as single-parent squashes made by the owner, so all of this ships only after the owner squashes the branch
again. The owner's drills of vault plan 4.1.9 have not been run, and the commit says the owner runs them on a Mac before relying on E1,
one day in log-only mode among them.
- **What E1 is.** A Claude subscription session in a container no longer holds the user's login. The container's token variable holds a
  fixed stand-in and the CLI starts with nonessential traffic off (measured on Claude Code 2.1.325: the CLI then makes one request,
  `POST /v1/messages`, to the local proxy). The proxy puts the bearer in per request, forwards only `POST /v1/messages`, answers
  `HEAD /api/hello` itself and refuses any other path with a local 403 (a setting makes that rule log-only); a turn is refused, never run
  on the token, when the proxy is not relayed or not listening. The app writes no login file into a session home and reads none back,
  strips a closed list of credential, endpoint, proxy and helper keys from the seeded settings and `.claude.json`, and checks that a
  session home is a real directory of this user, again before each host-side step of the turn setup. Public and approved (decision ac):
  `ClaudeTokenProxy.UpstreamPathPolicy` and `guardedUpstream(_:policy:log:)`. Plan: vault plan section 4.1; owner decisions j and ac.
- **What was true in the builds the owner runs today, which E1 closes.** Every turn wrote the full login, refresh token included, into the
  session's home, which is mounted read-write into the container; the app read a newer login file back from that home into the Keychain, so
  a hostile container could replace the user's login on every device of the mesh; the access token was in the container's environment.
- **Fixed here, existing defects found on the way** (each reachable by an agent in a container with no action by the user): the monitor
  tool's process inherited the container spec's environment, so `printenv` returned the access token; the app wrote the seeded
  `.claude.json` through a planted link, overwriting a host file of the container's choice; the SSH-config step read `.ssh/config`
  through a planted link and wrote the text into the home, so any host file the user can read was copied into the container's home (a
  link at `.ssh` or `config` is now removed, never followed); the GitHub provisioning writes and the hook step followed a link planted at
  a file's own name; in a shared container one session could replace another's home with a link to a host directory.
- **NOT fixed here, waiting for the slice H1** (all older than E1, none made worse by it). Needs no race: a link planted at `.codex` or
  `.grok` makes the host delete, or overwrite, its own Codex or Grok login; a FIFO at `.codex/auth.json` or `.grok/auth.json` blocks the
  turn setup. Needs a race: a swap of `.ssh` between the SSH-config step's check and its removal or write can delete the user's own
  `~/.ssh/config`, or place a config written by the container there, and commands in it then run on the Mac; the same at `.codex` for the
  Codex hook file (integrity only) and at `.nucleic-gh`. The template seeding and the Codex and Grok home seeding copy under one check, and
  the read-back of a Codex or Grok login follows links (its adoption is E2's question). The race is easy for the hook file and the
  SSH-config removal, and a microsecond one for the SSH-config write.
- **Not in E1** (commit message): the daemon's containers, and containers on Linux and Windows hosts, still receive the access token (the
  daemon's proxy comes with the proxy-secret wave); the Codex, Grok and GitHub files in a home (E2, E3); the MCP servers' secrets in the
  seeded `.claude.json` (E3). Also open: requests for another provider on the same listener wait on the Claude token fetch, and six
  comments in other files still name a deleted function.
- **Five review rounds, and what each found** (two on the build, one on each of three fix rounds). Review 1, a hostile container: (1) the
  monitor tool and the MCP start-up probe handed the token to the container; (2) a swapped home in a shared container; (3) the hook step
  ran after the scrub. Review 2, availability: (4) the 30 s token deadline in front of the broker's gate would have failed every session
  during a sign-in, which is why the broker now answers a valid stored token without queueing behind it. The review of those fixes:
  (5) the remaining window on the home, and (6) the broker's late removal of a login file, which followed a swapped home and needed no
  race. Found by the re-check itself, introduced by the fixes: (7) a refused home became a host run on prewarm and on a step handoff.
  The review of round 2: (8) the SSH-config step copied any host file into the home with no race, and (9) the config seed's window.
  The review of round 3: three older defects one level deeper (the list under 'NOT fixed here'), left for the next slice by decision.
- **Decisions.** The supervisor committed E1 at round 3 and follows it with a slice, H1, that makes every host-side step under a session
  home descriptor-relative; its design is being written. The supervisor reversed the plan's decision E1-D17: when the proxy serves a
  container the real token is not staged in the container's spec at all (the plan staged it, so that prewarm's comparison of the port's
  environment stayed unchanged). The owner's decisions on E1 are in the entry before this one.
- **Verification** (commit message). macOS, on the committed tree: the app's full suite, 4,883 Swift Testing and 136 XCTest with the one
  known issue; the affected suites three more times (783 tests); the iOS scheme builds; the plugin's 245 tests five times. On the tree
  before the last round, which changed no file of the `hydrangea` package: the package's full suite, 6,499 and 43, with one
  load-sensitive test that passes alone. Linux: the app's core target compiles on the committed tree; on the tree before the last round,
  the plugin's 245 tests five times and its three nearest targets; on the tree after the first fix round, all 29 modules, 6,646 and 36.
  The app's test target does not exist on Linux. Convergence 553 PASS and 0 DRIFT, ABI fixtures 545 of 545; purity 186 hits with 8
  unclassified, unchanged.
- **Load-sensitive tests** seen failing in these passes and passing alone, none in changed code. macOS:
  `SyncHostBudgetSoakTests.reservingLaneProducersHoldASlowLinkUnderItsLimitWithoutAShed` (failed 2 of 9 alone on a loaded Mac),
  `HydrangeaServiceAccountingTests` 'volume free cache', `HydrangeaServiceTests.anElapsedBudgetRefusalRetriesWithoutARefChange`,
  `OrchestraRestartRecoveryTests.secondRelaunchBriefsNobody`,
  `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`,
  `CredentialMeshTests.wholeKindTombstoneIntentSurvivesCrashBeforeDrain`, and
  `HydrangeaMaterializationMacVerticalSliceTests.headlessRunnerReloadsVaultAfterRestartAndMaterializes` (failed three of three alone at a
  load average near 43, and passed five of five when the Mac was quieter; the owner's own applications loaded the build Mac during these
  passes). Linux: `ConnectionHandlerCapacityWaiterTests.eachLaterSampleWakesTheNextOnlyWhileTheBacklogAllows` (new on the list).
- **Operations notes.** Free disk on the build Mac was 92 to 108 GiB in these passes. Each Linux pass took a 6 to 7 GiB scratch image,
  deleted at its end. A status listing once showed `Package.resolved` as modified with an empty diff: a stale status, not a change.
- **Open for the owner.** The drills of plan 4.1.9. Still standing from the earlier entries: tenancy TQ3, TQ6, TQ9 and TQ10 (all of T5b,
  asked when its wave comes up); vault V4-Q1, V4-Q2 and V4-Q3 (asked when V4's parts are dispatched). MCP servers' secrets stay an open
  exposure until E3, and the daemon's containers until the proxy-secret wave.
- **Next.** The slice H1, then tenancy T5a, then vault V4 (the order of 2026-11-15); the proxy-secret wave and E4 before T5b.
- **Watch item 20** is added to the list above (the log lines a soak can see from E1 on a Mac).

**2026-11-16: hardening slices H1-0 and R1 built, host git finding, H2 breakdown (`ea2b3de6e`, `4e0537fae`, `6f3773ca3`, `0dbe9eb6d`, `d8425c3b9`, `005d82678`).**
No build was cut. Six commits on `nucleic/tidy-coral-lynx-jkxd`, on top of `4223df6e4`: three of code (`0dbe9eb6d`, `d8425c3b9`, `005d82678`, 45
file changes, 11,444 insertions and 309 deletions, built and tested together and committed in that order) and three of plans (the storage hardening plan,
`ea2b3de6e` and `4e0537fae`, and the host git hardening plan, `6f3773ca3`). Nothing of it is on `dev`. The owner's answers of 2026-11-15 (third and
fourth sets) and 2026-11-16 (fifth set) are in the Decisions table, and the items are in [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16).
- **H1-0 as built, the stopgaps** (`0dbe9eb6d`, hydrangea half; `d8425c3b9`, app half). What was true in the builds the owner runs today: an agent
  in the shared control container can write the directory of every chat, and any agent can write its own home, which holds its native
  transcript. With no race needed, a link planted at a transcript's name made the host append to, read, truncate, copy or ship a file of the
  user's, and a FIFO there hung the host; a link at a transcript side file made the host read a file of the user's into the interface or append
  to it; a crafted archive, or a planted staging name, let the archiver's `tar` write outside the session; and a link at `.codex` or `.grok` made
  the host delete or overwrite the user's own Codex or Grok login. What is closed: every open of a transcript or side file is no-follow and
  non-blocking and accepts only a regular file (`TranscriptFileOpen` in the package, `SessionFileOpen` in the app); the writer, reader, tail repair,
  restore path (`DurableFileReplace`), transfer importer, session copy, resuscitator, lane tail and the lanes' native cut and staging read, rewrite
  or copy through those helpers; the snapshotter opens a native transcript once and reads only the part not yet shipped, in 2 MiB windows, and skips
  a file over 8 GiB with one log line per session; the archiver works in a private directory beside the resolved sessions root, never inside it,
  holds a lock on each operation's directory, judges an archive's listing before extraction and no longer restores flags, ACLs or extended
  attributes; and the Codex and Grok login directory, file, lock file and temporary names are checked without following before the host removes,
  writes or reads back a login. Where no such directory can exist (Chat Storage at the top of a volume, or a parent that cannot be written) archive
  operations are refused with an explanation, and a chat that exists only as an archive keeps its row and shows it. No new public declaration.
- **What H1-0 does not close** (recorded in the commit messages and in the storage plan's section 2; each is for H2 or the rest of H1). A link or a swap
  at an intermediate directory; hard links within a container's mounts; on the restore path, the rename publishes whatever entry holds the stage's
  name, and a swap of the destination between its `lstat` and the open yields no backup; a swap of `.codex` or `.grok` between the check and the
  effect (one attempt per turn); adopting a login a container wrote (accepted until vault E2); seeding permissions and copies under one check;
  recursive removals by path on the importer's and the resuscitator's cleanup paths; whole-file reads of up to 8 GiB in the header rewrite and in
  lane staging; no caps on archive size, member count or run time, and the archive listing's judge can be bypassed (`tar`'s own refusals are what
  confine extraction); a mapped transcript or side file on a local volume still kills the process if a container cuts it short (ends for canonical
  transcripts with H2); the Windows branches are not compiled by any suite; the staged write in the lanes has no test. A relocated root inside a
  mounted tree exposes the work directory until H2's mount guard. A supervisor decision the owner may overturn: no archive operation at all on a root
  at the top of a volume, rather than a work directory a container could tamper with.
- **Reviews, and the faults that fix rounds introduced** (commit messages: three review rounds on the hydrangea half, four on the app half, two on R1).
  Three faults were put in by fix rounds and taken out by the next round: a fallback work directory inside the sessions root, which a container can list
  and write, so the sweep could be redirected and the archiver's own steps inside an operation directory go by path; a sweep by one app process that
  removed another process's live operations (two release channels share one root); and a 1 GiB read limit on the snapshotter's native transcript, which
  would have stopped a large chat's snapshots for good without a word, replaced by no limit at all, so that a sparse file made the host read holes
  without end (now the 8 GiB skip above). **The working rule drawn from it: every fix round gets its own review before commit.** The fix round is code
  nobody has read yet, and these three were found only because a later round read it.
- **Verification of H1-0 and R1** (commit messages). macOS, hydrangea package on the tree at the third commit: the full run, 29 targets, 6,581 Swift
  Testing tests and 43 XCTest tests; one load-sensitive failure (`reservingLaneProducersHoldASlowLinkUnderItsLimitWithoutAShed`) that passes alone;
  the new suites three more times; purity 186 hits with 8 unclassified, unchanged; convergence 553 PASS and 0 DRIFT; ABI fixtures 545 of 545, fixtures
  untouched. macOS, the app on the tree two commits on, on a quiet machine: 4,988 Swift Testing tests and 136 XCTest tests with the one known issue, and
  one load-sensitive test (`aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`) that passes alone; the new suites three more times; the iOS scheme
  builds. Linux, the package: a cold build and an incremental one; all 29 targets, 6,729 Swift Testing tests and 36 XCTest tests; the core, transfer and
  resuscitation suites three times; convergence 553 PASS and 0 DRIFT. Linux, the app: the core target compiles on the tree two commits on, including
  the branches written for Linux that no macOS build compiles; the app's test target does not exist on Linux. R1's own suite is 26 tests, among them a
  move with the real relocator after which a chat's events load again, and a test that fails if the call in `loadSessions` is removed.
- **R1, chats open again after Chat Storage was moved** (`005d82678`). Found on 2026-11-16 while designing H2; in canary and dev, not in `main`. **The bug:**
  moving Chat Storage (Settings, Disk Space) renames or copies the whole sessions root and never touched the database, where every session row stores an
  absolute transcript path. Rows load and save that value as it is, so after a move every chat that existed before it pointed at a file that was gone:
  it vanished from the sidebar when clicked, a message sent to it was dropped, and the integrity scan quarantined it under the old root, re-creating that
  folder, which then made 'Move Back' fail. Nothing was deleted. A restore onto another user name had the same effect. **Who is affected:** anyone who has
  moved Chat Storage on a canary or dev build, for the chats that existed at the move; chats made after it are fine. **The fix:** at the start of
  `loadSessions`, before rows are read, one query returns only rows whose stored path lies outside the current root, and with none nothing else happens
  (no file check, no log line); a row is rebased onto `<current root>/<its id>/<same file>` only when neither the stored file nor its archive exists and
  the session exists at the current root, the native-transcript path being rebased by root prefix for a home inside the session directory and for one
  under `.control-homes`; tombstones, placeholders, other layouts and rows with no storage anywhere are left alone; a stored root on a volume that is
  merely not mounted is left alone; every rebase is written to `session-path-repair.jsonl` in the data root before the row changes, and if that cannot
  be written nothing is rebased; the update is a compare-and-set in one transaction; the file checks run off the main actor against a 2 second deadline,
  and on timeout launch goes on and the next launch tries again; and the integrity scan no longer re-creates a sessions root that is missing. **Its
  limits:** someone who moved storage off a drive and then got rid of the drive keeps rows that are refused at every launch (a storage-settings action to
  repoint them is a follow-up); a mount point that stays behind as an empty directory is not recognised as absent; a file check that never returns pins
  one thread per call; and a failed database write leaves journal lines for rebases that did not happen.- **The host git finding** (plan `6f3773ca3`; found on 2026-11-15 during the H2 design, confirmed by an independent verification). **What an agent in a container
  can do today with no permission from the user,** in the builds the owner runs: containers can write a repository's git metadata, and the app runs host `git`
  in those repositories with no protection, so programs that the repository's config, hooks or attributes name run on the Mac as the user. Some run with
  no user action: at every turn end (the status and diff-statistics reads in the session worktree), on every agent edit in an nvrsion project (the per-edit
  commit), on the snapshot cadence of an enrolled project, while file locks are reconciled, and at every autoship. Separately, the `linux_container` tool,
  which agents call with no approval, mounts read-write, as root, whatever directory an agent-written git pointer names, and the scratch container's worktree
  mount can be swapped for a link before the container is created. Both cross the container boundary without any permission, both exist in the builds the owner
  runs today, and both apply to sessions that another member device starts on this Mac. The daemon does not run host git on session folders today. For a
  sandboxed project that is not a Control project the same planted settings also fire in the user's own git tools outside the app, which this plan does not
  close. **Nothing of it is fixed yet.** **Where the plan is:** H3, written after an analysis, a verification, a design draft and two critics, in two landings and
  an option: landing 1 was 23.0 engineer-days (28.75 with the app-owned git directory for the turn-end reads), landing 2 is 10.0, all of H3 was 38.75; with the owner's answers of the same day landing 1 is 29.25 (23.0 + 5.75 + 0.5), the approval sheet H3-1 adds 2.5, and all of H3 is 41.75. Landing 1
  starts host git by one rule in both runners (two copies kept identical by a parity test, no new public declaration), pins the keys that name a program, takes
  the work tree and git directory explicitly, has a rule for git pointers and for links below agent-writable roots, allows only listed transports, turns hooks
  off, takes scratch mounts only from the parent container's recorded roots, and stages the app's own commits through a checked copy of the index; it closes
  the mount finding and the chains whose program is named by a fixed key or file, with no check-then-run window. Landing 2 adds a closed-list check of
  repository config, which is check-then-run and says so. What the critics changed includes: git 2.54 and later run hooks named in repository config, which a
  hooks-path pin does not stop; refs follow the admin directory's `commondir` file, so a pointer swapped after the check still redirects ref writes; a link at the
  work tree points host git at another repository; a crafted index entry makes staging copy a file from outside the work tree into objects that autoship then
  pushes; a submodule's own config runs a program from a child git during a full diff; the merge tool runs merge drivers; and the first design would have broken
  token-mode Managed Git, new Control projects and 'Convert to control'. **The order is settled:** the owner chose 'first landing before H2' on 2026-11-16 on
  sizes the supervisor gave wrongly (the Decisions table, 'Host git hardening before H2'); the plan put it back as question 0 with four options, and later the same day the owner
  answered it and the other seven questions at the recommended options with the true sizes in front of them (sixth set of answers): H3 landing 1 with option R before H2.
- **H2's breakdown and what two critics changed** (plan `ea2b3de6e`, answers applied in `4e0537fae`). H2 stops the shared control container from mounting the whole
  sessions root: control sessions' homes move to `<root>/.control-homes/<id>/` and the container mounts only that. Not built. Two critics changed it: (1) which
  home is real is decided by a marker in the session's own directory and is signed with a key kept outside every mount, because in today's builds any agent in the
  shared container can create `.control-homes/<id>` and the marker itself before the update; a marker that fails the check counts as absent, and no trust is placed
  in which directories exist; (2) a foreign home found in the shared area is set aside inside that area, through one descriptor, never moved into a session's own
  directory, and the move goes one way only; (3) two release channels can run at once on one Mac against the same data, each with its own shared container, and an
  older build running at the same time still mounts the whole root, so only a data-root format bump stops that, which the owner then decided (H2-Q1); (4) a spec-drift
  tripwire in the hydrangea package was cut (its premise was wrong), so H2 edits no file under `hydrangea/Sources`; (5) the frozen interfaces were checked against the
  tree and a Windows branch is specified with its weaker guarantees stated. The owner's three answers of 2026-11-16 (the bump, the login folders in the mount guard,
  the one-time scan) took landing 1 from 18.5 to 20.0 engineer-days and H2 from 25.5 to 27.0 (the first draft said 15.5). The plan has no open question left;
  H2-D39 to H2-D42 are supervisor decisions the owner may overturn (one trust domain in the shared container for now; after a downgrade the shared home wins and the
  older copy is kept; a chat in another root on the same volume works and one on another volume is refused with a notice; one shared area for all backend families).
  After H2 an agent in the shared container can still read and write every control session's home, so H2 does not make that container safe by itself.
- **An incident of the working process.** On 2026-11-16 a service authentication error ended a long supervising turn. The worktree's `.build` folder was wiped at the
  turn boundary, and with it thirteen working notes (three drafts or designs, four critics' reports, three exposure or fact-finding notes and three reviews). They were rebuilt exactly, 13 of 13,
  by replaying the Write and Edit calls recorded in the workers' own transcripts; line and byte counts matched where a count had been reported. Working notes now live
  outside `.build` and are mirrored. Four workers that were running had to be replaced.- **Load-sensitive tests** seen failing only under load in these runs, each passing alone. macOS: `HydrangeaServiceTests.anElapsedBudgetRefusalRetriesWithoutARefChange`,
  `SyncHostBudgetSoakTests.reservingLaneProducersHoldASlowLinkUnderItsLimitWithoutAShed`, `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`,
  and the headless-runner materialization test 'a headless cloud runner reloads its sealed key after restart and materializes exactly'
  (`HydrangeaMaterializationMacVerticalSliceTests.headlessRunnerReloadsVaultAfterRestartAndMaterializes`, on the list of the entry before this one), which fails about three times in four
  under CPU contention and passes on a quiet machine. Its mechanism, from a working note: the node's dispatch ranks hosts once from one snapshot of facts, and finding no
  host it parks the chat; a parked chat is retried only on a peer or presence change, and in the test no such event comes, so a first attempt that ran before a fact became
  true never recovers (about 53 s per failing run against 4 s). **[Corrected later on 2026-11-16: the fact had been true, on the old runner's card, and a stale card made it false
  about a second before the send; see 'The load-sensitive test, corrected' in the bullets at the end of this entry.]** None of H1-0, the app half or R1 is on the path between the runner's rejoin and the failing dispatch;
  no baseline was run, so 'pre-existing' is the reading the evidence leans to and is not shown. Linux: the known list plus
  `theStreamedTailSweepsExactlyWhatTheListingTailSwept`, which touches none of the changed files.
- **The build Mac's disk.** Free space was about 55 to 64 GiB during the day, against the lane-mirror floor of about 46 GiB (`HydrangeaNodeLanes.volumeStrain`), with deleted
  files pinned by local snapshots. It is above the floor, but a baseline build in a scratch copy for the materialization diagnosis (about 9 GiB) was not run for that reason.
- **Open follow-ups found on the way** (each closes with the change named):
  - A storage-settings action that repoints chats on a drive that was removed for good (from R1's review): it would run the same planner without the volume test and
    write the same journal.
  - A parked dispatch is not retried when a host's readiness flips (the materialization test's mechanism above). The test fix proposed: after the restart peer is applied,
    require its result and wait until the dispatch outlook names the runner before starting the dispatch; the product side would drain parked dispatches when a projection's
    readiness flips. Not applied.
  - The dashboard's stale-cache repair still saves an activity cache with zero messages at the current sequence for a chat whose restore was refused, so the entry
    looks fresh after the root is fixed (final review of the app half). The smallest fix is a guard on the restore's refusal before the save.
  - Tests that leave directories in the temporary folder (`hydrangea-materialization-runner-restart-*`).
  - The daemon mounts whatever folder a remote client names and checks only that it exists (from the host git verification; the daemon runs no host git on session
    folders today, and T7 must bring the plan's rules with it).
  - nvrsion's pre-land hook runs on the host in a tree the agent can write (host git plan, owner question 8.2.e asks only for labelling).
  - From the final reviews, deferrable: the importer's and resuscitator's cleanup removals by path and their redundant recursive removal before a copy; whole-file reads in
    the header rewrite and lane staging; no test for the lanes' staged write; the snapshotter's windowed read does not report to the streaming instrumentation.
  - Added later on 2026-11-16 (H2-G0, the presence finding and the storage plan's fact-finding step):
    - The read-only gate's test pins the scratch container tools' call sites one by one; the pin is to be loosened to the whole file when host git hardening edits
      that file (`48790c6b7`, review suggestion).
    - The writes that happen without a turn on a read-only root are not gated: the trunk commit at launch, container and VM cleanup, transfer arrival and
      resuscitation, the mirror store, standby lane staging. None of them mounts the sessions root in a container. Two rare places show the refusal in its debug form.
    - A catch-up reset batch that is split over two frames, whose second half is dropped. Older than P1 and not fixed by it.
    - The sparse-file cost in the snapshotter under its 8 GiB guard: a sparse native transcript below the guard still has its holes read, so the guard bounds that
      cost and does not remove it.
  - Added later on 2026-11-16 (the presence fix's three rounds and the host git plan's second fact-finding step):
    - A dispatch drain and a rebalance sweep can still run after a node's `stop()`; the stop fix covers presence publication only.
    - A member leaving the mesh and a superseded identity do not reach the node's forget of an origin (the app removes their casts without calling the node).
    - A store epoch on casts, for an origin whose cast store was re-created while a mirror still serves the old rows; a wire change (see 'The re-created cast store case' below).
    - A batch buffered in a cancelled link's loop can land after a revoke's last forget (the peer client cancels a dropped link's loop without waiting for it).
    - The store's tombstone for a key removed by the origin's own reset sits at the removed row's own sequence, so a mirror's row between that sequence and the tip can bring a typing draft back.
    - The merge is reached through a cast to the concrete store type, because the store protocol is a public declaration of the hydrangea package (a public change needs the owner).
    - The launch seed can overwrite a newer card in the app's presence view; older than this change, not made worse by it.
    - The host git drills O27 to O31 (five checks that need Apple's git), added by step 0b; they are not run (this document's earlier drills for Apple's git stand as well).
- **Two fact-finding steps, and what each overturned** (plans `898e235e8` and `72c43604a`). Each plan was checked against real tools before any part of it was written.
  **Host git** (step 0, run with seven git versions built from source, read-only): it contradicted the plan in six places, two of them security claims.
  (1) On git 2.55 and later a repository key defeats the per-event hook switch the plan relied on, and git has no other off switch: from 2.54 on, a hook
  named in repository config runs for any call that fires its event, whatever the app pins. (2) The turn-end diffs rewrite the index even without optional
  locks, and every index write fires an event, so a 'read' could run a program. Smaller: materialisation and safe-move run git before the project is recorded and
  would have been refused; the runner is also used with programs that are not git; the index check could not report a split index; on an unsupported git the SDK's
  calls would have stopped. **The plan was rebuilt around one design:** every app git call that can run a program runs in a profile the app owns (the real admin
  directory stays the git directory; the common directory is a folder under the app's data root with a config written from a closed list of carried data keys,
  linked into the real repository for objects and refs; the repository's own config, hooks and attribute files are never read for those calls, on any git
  version; if the profile cannot be built the call is refused, with no fallback). Nothing is refused by version any more, and the racy config check of landing 2 is
  not built. Two critics worked on real gits (one was cut off by a service error after writing a complete report, and a second built on it): commits, merges, stashes
  and checkouts through the layout are byte-identical to plain git across nineteen kinds of repository, given preconditions the plan now states; sixteen
  things to change, all applied (among them: the profile's HEAD must be a link, or git loses its guard against checking out another worktree's branch; links among the
  git directory's children are refused, and host worktree prune and repair are replaced by app code that works through descriptors, because those two holes exist
  in today's app; the app-written config is escaped and read back before use, since a newline in a carried value could inject a program key; an excludes file outside
  the repository is copied or staging is refused, because dropping it would commit and push an ignored file). A checker then verified that each item landed.
  **Sizes: landing 1 47.0 engineer-days (it was 29.5 in the plan and 29.25 here), landing 2 1.0 (it was 10.0), H3 48.0 in the plan's figure (39.5 before step 0), 50.5 with
  H3-1.** Of the growth, 1.75 days are fixes every option needs. Not established, left as drills for a Mac: the version of Apple's git on the macOS the app
  requires, and nine checks that need Apple's git. Supervisor decisions H3-D54 to D85; the two questions h and i went to the owner and are answered (Decisions table,
  seventh set). **H2** (read-only, before any part was written): it contradicted the plan in six places. (1) The read-only guard does not stop every turn: a build that
  knows only format 1 on a root at format 2 refuses new messages and new chats, but about fifteen automatic or indirect entry points never check the verdict, and each
  starts a turn in a shared container that mounts the whole sessions root; the owner had been told, when he chose the bump, that such a build 'starts no turn and no
  container' (the correction and the supervisor's judgement that the choice stands, H2-D49, are in the storage plan's section 5 and in the Decisions table). (2) The
  container image's agent versions are not pinned: the agents are installed at their latest version and two can be upgraded in place, so a version cannot be read from
  the image definition. Codex's recovery from a stale recorded path is established for 0.167.0 from its source; Claude needs none; Grok and the ACP agents could not
  be checked and stay as drills. (3) The mount guard sees session containers only: session VMs are added to what it checks, scratch containers depend on the host git
  slice's part that takes their mounts from the parent's recorded roots, and leased workspaces, the daemon and VM provisioning are stated as out of H2. Also changed:
  paths are compared after resolving the longest existing prefix; five existing tests that rely on a file at claude-home refusing a control turn and twelve sites
  missing from the inventory of code that builds a session path are assigned to parts. Landing 1 is 20.75 engineer-days (it was 20.0), landing 2 7.0, and H2-G0 1.0
  outside both; supervisor decisions H2-D48 to D55. The storage plan's preamble still gives the old figure and is corrected with its next pass. **The working rule
  both steps confirm: a fact-finding step with real tools before any part is written.** Each step overturned something the plan had stated as fact, including two
  security claims, before any code existed to be wrong.
- **H2-G0 as built** (`48790c6b7`; storage plan sections 3.3.13, 3.3.15 and 3.5.0; built on its own, ahead of H2). A build that finds its data root stamped by a newer
  build opens it read-only; until now that only refused new messages and new chats at a few entry points of the store, and about fifteen automatic or indirect callers
  reached existing chats without the check (an interrupted Orchestra run recovered at launch, the Monitor and Obsidian event sinks, messages from other devices, the
  lock-wait recovery, the context switch, the step handoff, standby prewarm). The check now sits where every turn and container start passes: first in the controller's
  prepared container spec, first in turn preparation (before the parent branch is merged into the worktree), in `sendInput` before the queue and both of its branches, and
  at the top of the store's standby preparation. **One review round found a path the first version missed, before commit: the standby prewarm,** whose transcript lies in a
  temporary folder outside the registered root, where the controller's lookup answers 'writable'; the standby preparation needed its own line, and the test that had claimed
  to cover it passed only because its rig differed from production. A refused turn ends through the existing refusal path with the read-only text; a refused step handoff
  is returned to its caller; after a refusal the Codex and Grok login read-back does not run. On a writable root nothing changes (a lock and a lookup). **What it does not
  do:** builds that already exist cannot be changed (Canary 1042 and earlier still start turns on a newer root through those paths), and the writes that happen without a
  turn on a read-only root are not gated (follow-up above). Ten tests in a new suite, among them every kind of entry on a read-only and on a writable root, the standby
  prewarm and the event sinks through a real store, and source pins that fail when a new ungated backend call or container start is added. Two reviews (the change and its
  fix). macOS: the new suite four times; the app's full suite, 4,998 Swift Testing tests and 136 XCTest tests, with the one known issue and one known load-sensitive test
  that passes alone. **Not compiled on Linux** (the disk, below); the change uses Foundation only, and the next Linux pass compiles it. Every build cut from this commit on
  honours a newer data-root format completely, so the format bump in H2's first landing now makes later builds go fully read-only.
- **The presence defect: a chat sent to the other Mac stays waiting although that Mac is connected** (a finding of its own; found by a test, diagnosed by reading the code,
  not reproduced by running it outside the test). **What a user sees:** after a brief link drop between two Macs, a chat sent 'to the mesh' sits as waiting (parked), or the
  composer stops offering the other Mac as the place to materialise it, although that Mac is up and connected; it comes right when something changes the other Mac's card
  (starting or finishing a chat there, toggling mesh dispatch in its Settings), on another link drop, or when the other Mac's app is relaunched. **The mechanism, in three
  sentences.** A catch-up batch marked as a reset replaces what the node holds for that Mac and accepts whatever the batch carries, with no comparison to the card it replaces
  (the app does the same to its stored row). Live casts are switched on at the sending Mac before it reads the snapshot for the batch, so a newer card can reach the
  other Mac first and then be overwritten by the older card in the batch. The publisher suppresses a card equal to the one it last published, so the sending Mac never sends
  the newer card again and the stale one stays; a forced publication returns at the same check. (A second sequence, two overlapping publications on the sending Mac whose
  durable writes land in the other order, fits as well; which one ran cannot be told from code.) **How it was found:** the headless-runner materialization test ('a headless
  cloud runner reloads its sealed key after restart and materializes exactly') failed about three times in four under CPU contention; the mechanism written up earlier in
  this entry (a parked chat is retried only on a peer or presence change) is the second half of it, and the stale card is the first. **[Corrected later on 2026-11-16: the test's failure had a different cause, a second defect; the reset handling described here is a real defect, found by reading, but it is not the one the test hit. See 'The load-sensitive test, corrected' in the bullets at the end of this entry.]** `ab2b70756` made the test wait until the
  projection lists the runner, the runner is ready and the dispatch outlook reports a materializer, and require that result; on a quiet machine 10 of 10 runs pass, and it is
  not meant to pass under contention while the defect is there, but to fail faster and say why. **The fix, P1** (about 2 engineer-days, no wire change, no new public
  declaration): a host's card or tombstone is replaced only by a cast for that host with a higher sequence; a reset never lowers a cursor and never removes a host whose held
  sequence is above the batch's tip; publication is single-flight, so the order of what was published equals the order of the durable sequence; and the app's reset keeps held
  rows above the batch's tip. **It is written on both sides, is in review and is not committed.** **[Committed on 2026-11-18, after a fourth round; see the entry of 2026-11-18.]** The same reset path can regress the other state channel (`composer.typing`;
  harmless). Still open after P1: a parked dispatch is not retried when a host's readiness flips (follow-up above); its smallest fix is in the diagnosis note.
- **Service authentication errors, three more times.** During the day a service authentication error cut off workers three more times (after the one in the incident
  above). One of them, a critic of the host git plan, had written a complete report before it died; it was found in its notes file, and a second critic built on it, so
  that work was not redone.
- **The disk on the build Mac.** About 52 GiB free during these runs, against the floor of about 46 GiB (`HydrangeaNodeLanes.volumeStrain`). That is why the read-only
  gate was committed without a Linux compile (a scratch image does not fit above the floor) and why the presence fix's node tests waited for the owner's decision on the
  seven local snapshots (Decisions table, seventh set, (d)). **Done later on 2026-11-16:** six of the seven snapshots existed and were deleted with `tmutil deletelocalsnapshots` (the one of 2026-11-14 no longer existed); a newer local snapshot (2026-11-15-232901) and the three `com.apple.os.update` snapshots were left untouched; free space on the data volume went from 52 GiB to 90 GiB.
- **Decided by the owner (2026-11-16, sixth set).** The order of H3 against H2 (host git plan question 0) and the rest of that plan's section 8.2 (a, b, c, d, e1 to e7, f, g),
  each at the recommended option: H3 landing 1 with option R before H2; hooks and repository programs on an explicit ship, push or commit never in H3, a per-project
  approval sheet H3-1 (2.5) after landing 2; the checked index copy in landing 1; repository-local ssh command, credential helpers and signing kept for projects never sandboxed
  and not Control projects (0.5 more in landing 1); submodule working-tree edits no longer count as changes; quarantine until restart; strict mode for hook-firing calls only;
  and the six smaller effects accepted (the Decisions table). **Open for the owner.** The drills of the
  vault plan 4.1.9 for E1 and the drills of the storage plan for H2, not yet run. Still standing from the earlier entries: tenancy TQ3, TQ6, TQ9 and TQ10 (all of T5b); vault
  V4-Q1, V4-Q2 and V4-Q3; MCP servers' secrets stay an open exposure until E3, and the daemon's containers until the proxy-secret wave.
- **Owner steps once a build contains these commits.** The checks are in watch item 23 below.
- **Shipping.** Nothing committed on this branch since Canary 1042 is on `dev` until the owner squashes the branch again; `dev` receives it as single-parent squashes
  made by the owner. The running Canary builds contain none of E1, H1-0 or R1, so every exposure above is live in them.
- **Next.** H3 landing 1 (29.25 engineer-days, with option R), then H2, then H3 landing 2 with the rest of H1, then H3-1; the rest of H1 and H1b are not broken down. Tenancy T5a
  and vault V4 follow the hardening (the order of 2026-11-15, as extended on 2026-11-16).
- **Watch items 21 to 23** are added to the list above (the log lines a soak can see from H1-0 and R1, which of them mean that something in a container planted a link or a
  FIFO, and what to check on the two Macs).
- **Updated later on 2026-11-16.** The sizes in the bullets above are superseded by the plan's rebuilt figures: H3 landing 1 is 47.0 engineer-days (not 29.25) and landing 2 is 1.0
  (not 10.0), H2's landing 1 is 20.75, and H2-G0 (1.0) is built; the Track H table and the note 'Revised 2026-11-16' carry the new totals (Track H 83.25, the platform 528.25
  excluding M6). **Next:** H3 landing 1 (47.0, the app-owned profile), then H2, then H3 landing 2 with the rest of H1, then H3-1; P1 is committed when its review is done. **[Committed on 2026-11-18, after a fourth round; see the entry of 2026-11-18.]** The owner's
  four answers of the seventh set (the profile, the stash refusal, the format bump confirmed, the seven snapshots) are in the Decisions table. **Watch item 24** is added
  to the list above (the log lines that identify the presence defect, and what to check once a build with P1 is installed).
- **The owner's eighth set and the host git plan's second fact-finding step (later on 2026-11-16; plan `c02d1dbdb`, answers `276fb0896`).** The owner answered the two questions
  of the host git plan's section 8.4, each at the recommended option: the app checks a chat's worktree itself and then removes it with `--force` ('App checks, then force'; edits that
  exist only inside a submodule of a chat worktree are removed with it), and landing 1 is built at 53.10 engineer-days ('Proceed as revised'; H3 54.10 in the plan's figure, 56.6 with the
  approval sheet). The question showed him a correction first, recorded with the row in the Decisions table: the commit form of the submodule chain had been reported to him as closed at
  no cost, and it was not. **Step 0b** (the second fact-finding step, run with real gits: 2.39.5 and 2.56.1 built from source, and 2.47.3; nothing of H3 built) confirmed most
  of the plan and overturned four things that would have been expensive to find after the freeze of declarations. (1) **One profile per repository mixed the settings of its worktrees:**
  a merge in a sparse linked worktree wrote files outside its cone. The profile is now one per git directory (the main checkout and each linked worktree), carrying that worktree's own
  keys through the same closed list, built on first use, refreshed by stamps, removed with its admin directory or by a sweep. (2) **A config key with no value reads true; written with an
  empty value it reads false:** the declared value becomes optional and the writer emits a bare name. (3) **The app's per-edit commit with nothing to commit still started a submodule's
  filter:** nvrsion's commit names its paths, the check covered only a commit without paths, and git started a second git in the submodule, which runs that submodule's own filter at an
  agent edit with no user action. Closed by `--allow-empty` on every app commit after a check that found something to commit (a race lost against the agent makes an empty commit,
  never a program run); about a quarter of a day, no loss for users. (4) **The key lists:** 507 documented keys were in neither list and several never-carried patterns matched nothing;
  the matcher is now defined exactly, the never-carried list is completed, and twelve keys whose absence would change what is committed or merged are decided one by one. A checker then
  corrected nine things in the revision (among them a replay rule that asked git config to write what it cannot write, a commit-form test that would have refused every app commit, and a false
  claim about `transfer.credentialsInUrl`), and four open points it found were decided by the supervisor as recommended (H3-D98 to D101). **Landing 1 went from 47.0 to 53.10** (44.85
  writing, 3.25 freeze and integration, 5.0 review); landing 2 stays 1.0; no new part and no new wave; `AppStore.swift` keeps one writer, last. **Five more checks need Apple's git and
  are added as drills O27 to O31** (not run). **The working rule it confirms for the third time: a fact-finding step with real tools before any declaration is frozen** (the first host
  git step, the H2 step and this one each overturned something the plan had stated as fact). Next is the freeze of declarations, dispatched from the commit that contains the presence
  fix, because the freeze re-reads every edit region at that commit.
- **The load-sensitive test, corrected** (the headless-runner materialization test; this corrects the entry's earlier text, marked in place above). The earlier text says that a test
  failing only under CPU contention exposed the presence defect and that the stale card was the first half of its mechanism. Tracing the data on a private copy of the tree showed that the
  test fails for a different reason, **a second defect.** In the fixture the headless runner is restarted over the same storage. After the old node's `stop()` returned, the old app's
  durability fold asked it to publish; the stopped node scheduled the publication and two seconds later wrote a card saying it cannot materialize, with a higher sequence than the
  restarted node's good card. The restarted node never republishes a card that equals the one it last published. Under load the other machine's link returns late (about ten seconds,
  against about 50 ms on a quiet machine), correctly takes the origin's newest card, which is the stale one, and the dispatch parks (`presenceNotReady`); without load the link returns
  before that card exists and the dispatch goes out. Said plainly: **the first diagnosis, made by reading, found a real defect in the reset handling, but not the one the test hit**; the
  test's readiness checks had passed on the old runner's card, which hid the difference. The lesson recorded is to trace the data before fixing. `stop()` promises that no write of the
  node's lands after it returns, and moving the storage location relies on that promise; the fix makes presence publication keep it. No product path with two node instances over one
  store was found (the search was not exhaustive); the shipping app builds one node per store, and a daemon restart is a new process.
- **The presence fix's course (a method note; still P1, still not committed).** **[Committed on 2026-11-18, after a fourth round; see the entry of 2026-11-18.]** The first version protected cards applied live since the latest cursor hand-out; its review found a
  three-machine sequence it missed. The first fix round built a window per link. That round's review wrote an exhaustive model of the rule (two links, 10.6 billion interleavings,
  counting those that end on a wrong card at the node): the committed code ends on a wrong card in 3.2 billion of them, the first version in 576 million, the windowed rule in 11 million,
  and the rule 'the highest sequence seen by any route wins, and a reset never lowers it' in none. The supervisor reversed his earlier rule (not 'the higher sequence') on that evidence.
  The second round built it, together with the stop fix: in the node a record per host; in the app the stored rows are the record and a reset is a per-key merge; the node's events are the
  only writer of peer cards in the app's presence view. It compiled without a change and passed the whole hydrangea package (6,607 Swift Testing tests and 43 XCTest tests), the app's
  targeted suites, and the load test 10 of 10 under CPU burn. Its review found no must-fix and five smaller items, among them that a mirror's catch-up could remove a key it had merely never
  received, now limited to the origin's own complete reset. **The third round, which applies those five, is in final verification; nothing of it is committed.** **[Committed on 2026-11-18, after a fourth round; see the entry of 2026-11-18.]**
- **The re-created cast store case.** The model also showed that no sequence-based rule converges when an origin's cast store was re-created (its sequences start again) and a mirror still
  serves the old rows: the rule keeps the old, higher sequence. It needs a store epoch on casts, which is a wire change and therefore the owner's; listed as a follow-up above.

**2026-11-18: the presence fix committed, the host git plan made dispatchable, an incident and the disk (`18e89e855`, `e3a1888e4`, `8361d07e5`).**
No build was cut. Three commits on `nucleic/tidy-coral-lynx-jkxd`: the presence fix, P1, in two commits (`18e89e855`, the hydrangea node's side; `e3a1888e4`, the app's side) and
the host git plan made dispatchable (`8361d07e5`, a document). Nothing of it is on `dev`. Two merges of `dev` into the branch on 2026-11-17 (another session's landing: the model catalogue and
routing) are not described here. The items are in [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16); the entry of 2026-11-16 carries the diagnosis
and the first three rounds, and its sentences that say P1 is not committed are marked in place.
- **The presence fix, as committed.** It closes two defects. **Defect 1, a catch-up lowered a card.** A catch-up batch marked as a reset removed every card the node held from that origin, set
  the origin's cursor to zero and folded whatever the batch carried, so a newer card seen just before (live, or over another link) was replaced by the older snapshot. The publisher suppresses an
  unchanged card, so nothing corrected it, and dispatches to that peer stayed parked (`presenceNotReady`). The node now records, per host, the highest-sequence presence cast it has seen by any
  route (live, before the cursor check, or as a row of any catch-up batch). On a reset that record wins when it is at or above the batch's row, or above the batch's tip when the batch has no row
  for the host; otherwise the row applies. The cursor is the maximum of its old value, the tip and the origin's highest record, and falls only when the origin is forgotten. A host the batch lacks
  is removed only when the reset comes from the origin itself in one complete batch (a mirror can simply never have received it), and the record then becomes a tombstone at the tip, so that only a
  later cast brings the host back. The seed skips hosts that are held or recorded. An origin is forgotten (cards, cursor, records) when its device is revoked and at an identity reset, never for the
  machine's own id. The app's half: the store replaced every row of an origin's state channel on a reset, deleting rows newer than the batch, and the in-memory presence view was overwritten from the
  cast path with no sequence check, so the composer's dispatch outlook (which reads the view) and the real placement (which reads the node's copy) could disagree. Now the stored rows are the record: a
  reset is a merge per key in one write transaction (`GRDBMetadataStore.mergeStateCastReset`), a row kept only when it is above the stored one, a stored key the batch lacks removed only by the
  origin's own complete reset and then marked as a tombstone in place; the cast path no longer writes peer cards into the view (the node's change events are its only writer for peer cards; the
  launch seed and the machine's own card still do); the typing view moves only by rows the store kept. A reviewer modelled the rule exhaustively: with two links and a mirror the code before the change
  ends on a wrong card in 3.2 of 10.6 billion interleavings, and on one link in about a third; the rule in none where sequences only grow. **Defect 2, a stopped node still published.** After
  `stop()` returned, a publish request from the app scheduled a delayed publication on the stopped node, which wrote a card two seconds later, although `stop()` documents that no write lands after it
  returns and moving the storage location relies on it. This, not defect 1, is what made the headless-runner materialization test fail nine times in ten under CPU load (the old instance's late card
  outranked the restarted one's). Now `stop()` sets a flag once its own departure-clearing card is out; while it is set nothing is scheduled and a publication checks it on entry and again before
  the write; a request dropped while stopped is republished at the next `start()`; `stop()` waits up to two seconds for a publication already in flight and logs one line if the bound runs out;
  publications are single-flight, so the last-published card always matches the highest sequence written. Also: a drain of parked dispatches requested while a drain runs is no longer dropped. The
  app's headless-runner test now proves the restarted runner's card (a sequence above the tip captured before the restart, ready, the expected key generation, the view equal to it); before, it passed
  on the old runner's card. Nothing is added to the package's public surface; no wire or storage format changes. **Size:** the diagnosis figure of about 2 engineer-days stands in the totals; it was a
  diagnosis figure and not a breakdown, and the change took four fix rounds, each with its own review.
  **Verified on the branch before the two merges:** hydrangea on macOS, the whole package (6,617 Swift Testing tests and 43 XCTest tests; one load-sensitive lane test failed in the full run and passed
  alone three times); the formerly failing test ten of ten under load, on the state before the last small round; hydrangea on Linux, 6,764 tests (one timing-sensitive test of an untouched suite
  failed once); the convergence, purity and fixture gates unchanged. The app on macOS, the full suite (5,031 Swift Testing tests in 466 suites and 136 XCTest tests; the one known issue; one test
  known to fail under load, which passes alone); the iOS app builds; NucleicCore compiles on Linux, which is also the first Linux compile of the read-only gate committed in `48790c6b7`. New tests: a
  suite of 36 in the node and a suite of 29 for the app's merge, each paired with the node test of the same meaning, and one that drives a real node and checks the view.
  **Not closed** (follow-ups, below): overlapping `stop()` calls are not serialised (now P2); a write still in flight after the two-second bound; a dispatch drain and a rebalance sweep can still run
  after `stop()`; an origin whose cast store was re-created under the same identity converges under no rule based on sequences and needs a store epoch on casts (a wire change, the owner's); a member
  leaving the mesh and a superseded identity do not reach the forget; a batch buffered in a cancelled link's loop can land after a revoke's last forget; the app store's tombstone sits at the removed row's
  own sequence, not at the batch's tip, so a mirror's row between the two can bring a typing draft back; the launch seed can overwrite a newer card in the view (older than this change).
- **The third and fourth fix rounds.** The second round's review (see the entry of 2026-11-16) found a mirror's catch-up removing a key it had merely never received, now limited to the origin's
  own complete reset, on both sides; a late write after `stop()`, now the bounded wait; that the forget at a device's revoke ran before the link was closed, so a batch already in flight put the card and
  cursor back (it now forgets again at the end and requests a drain only while running); a keyed read for the typing view in place of the origin's whole snapshot; and a test that could not tell two
  republications apart. The third round applied those. **The third round's review** (it modelled the rule again and found no must-fix; the rule itself was right) found a second concurrent
  `stop()` skipping the wait, comments that claimed more than the code did (that no card lands after `stop()` returns, which is false once the bound runs out; a pointer to the wrong function; a record
  said to hold only real casts), test comments that named review notes which are not in the repository, and an unbounded wait in the revoke test. The fourth round applied those. **The fourth round's
  review** found that a second `stop()` that enters while the first is still in its awaits, before the flag is set, can return before the first has finished stopping: **overlapping `stop()` calls are
  not serialised at all.** That is older than this change (`stop()`'s documented contract that no write lands after it returns holds only for the first caller; the callers that can overlap are a
  storage relocation and a Remote Access restart, and the daemons on two signals), and it is not presence's alone (the vault, lanes, leases and teardown are awaited the same way). It was not fixed in
  the commit; it is taken as **P2** (Track H table), and the commit message lists it.
- **The host git plan made dispatchable** (`8361d07e5`; plan `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`; nothing of H3 is built). Before dispatch a worker read the plan against the tree as
  a writer would, part by part. Every file, function and region the plan names exists and no region belongs to two parts, but it found: **a declaration that contradicted a decision** (the profile's folder
  was declared a pure function, but its name must be taken from a directory listing by identity; the path arithmetic stays pure and a separate resolver reads the listing, and the clean-up after
  `worktree remove --force` takes the name before the removal); **decided work without signatures** (the launch recovery, with a repository lock; the launch sweep and its caller; the SDK's two functions
  for lock files); **a fixture without owner or consistent counts** (git's documented config keys now have one owner, part R6, one path and a stated way of producing it, from git's own listing of the newest
  supported git built in a container; step 0b's counts did not add up and are withdrawn); **two parts of one wave needing each other's declarations**; and **one write by path inside an agent-writable
  directory with no owner** (the exclude file written when a worktree is created, now part R7). **Decisions taken** (supervisor decisions **H3-D102 to D117**, each one the owner may overturn): the freeze
  lands as code, one worker re-reading every edit region at the commit the landing is dispatched from and writing every new declaration (54 types, 4 extensions and 2 functions, in 19 files) as compiling
  stubs on both sides, committed on their own before wave 1, so that no wave needs another's declarations; the launch sweep clears only the app's own profile folders and never the SDK's folders, so unused
  SDK folders stay on disk (open point 10.28); after a crash the launch fix-up does not repeat the copy of a worktree's own config keys (data only); the Mac drills on valueless keys and on the pathspec
  commit are the owner's and no longer gate the freeze, since their outcome changes function bodies and not declarations; stale text from before 'nothing is refused by version' is corrected in four
  parts' test lists. **A checker then found a deadlock in the plan's replay probe** (it ran inside the repository while holding the repository lock that its own location read would wait for; it now runs in
  an empty working directory) **and a rule that would have run suites against unwritten stubs** (five parts ran their suites at once although those suites call other parts' unwritten stubs, where one trap
  ends the test process), and a test that compared the two sides' key lists across a package boundary it cannot see through. **Size:** landing 1 is 54.20 engineer-days (45.45 writing, 3.75 freeze and
  integration, 5.0 review), 1.10 above the 53.10 the owner approved on 2026-11-16; the freeze lands as compiling code (+0.5) and three small additions to parts (+0.6); H3 is 55.20 in the plan's figure and
  57.7 with H3-1; the owner set no threshold and the growth is reported to him; about twenty working days counting the freeze. The plan's header still gives the decision range as D102 to D116; the freeze's
  first step corrects such hints. **Next is the freeze,** dispatched from the commit that contains the presence fix, `e3a1888e4` or later.
- **Incident: eight processes burned CPU on the build Mac for about 29 hours.** A verification worker on the build Mac was cut off after the owner declined its command for a load test. The command had
  already started: the test runs finished, but eight CPU-burning processes it had started ran on, for about 29 hours, until the owner pointed at the worker; it was resumed and killed them. **Cause:** the
  clean-up step depended on the worker surviving to run it. The supervisor could not notice it himself, because a stopped worker produces no event. **Rules adopted:** every background process a worker
  starts on the Mac carries its own hard time limit in the command that starts it; and no artificial CPU load on the owner's Mac without asking him.
- **The disk on the build Mac again.** Free space fell from 62 to 46 GiB during the presence fix's final verification, while the Linux pass was starting; the floor for lane mirrors is about 46 GiB
  (`HydrangeaNodeLanes.volumeStrain`). Eleven Time Machine local snapshots of 16 and 17 November held the space of files deleted since; the owner approved their deletion on 2026-11-18 ('Delete the
  eleven', Decisions table) and free space went from 46 to 84 GiB. **Rules adopted:** measure free space before dispatching a Linux pass or a long Mac run; an iOS build of a temporary copy leaves about
  1.4 GB of Xcode build data per copy path, to be kept inside the worker's own folder and deleted with it.
- **`dev` merged into this branch twice on 2026-11-17** (another session's landing; eight files of model catalogue and routing, none of the presence fix's). The fix's full suites ran before those
  merges; after them both packages build and its suites pass. **The next full run is with the host git freeze.**
- **Tests seen failing under load or timing and passing alone, to keep an eye on:** `aLaneMovedToASessionPlacesNoNativeFileUntilACheckpointSinceCoversIt` (hydrangea, macOS, once in a full
  run); `theDefaultPathReadsTheCacheAndNeverCallsTheReaderInlineOrTwiceWithinTheAge` (hydrangea core, on Linux; it failed once in the run and once in three runs alone, so it is a real flake and not
  load); `aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace` (the app; known).
- **Follow-ups**, one line each:
  - P2: overlapping `stop()` calls are serialised (Track H table; about 0.5; being written).
  - The flake in `theDefaultPathReadsTheCacheAndNeverCallsTheReaderInlineOrTwiceWithinTheAge` on Linux: find its cause (a real flake, not load).
  - A write still in flight after `stop()`'s two-second bound; a dispatch drain and a rebalance sweep that can run after `stop()`.
  - A store epoch on casts, for an origin whose cast store was re-created while a mirror still serves the old rows (a wire change; the owner's).
  - A member leaving the mesh and a superseded identity do not reach the node's forget; a batch buffered in a cancelled link's loop can land after a revoke's last forget.
  - The app store's tombstone at the removed row's own sequence, not the batch's tip (a typing draft can come back); the launch seed that can overwrite a newer card in the view.
  - The merge is reached through a cast to the concrete store type, because the store protocol is a public declaration of the hydrangea package; if the cast ever failed the old replacement would run,
    with an assertion in debug builds and an error in the log.
- **Shipping.** The fix ships only after the owner squashes this branch into `dev` (watch item 24); the running Canary builds do not contain it. (2026-11-24: the branch is squashed into `dev`; see the next entry.)

**2026-11-24: host git landing 1 merged into `dev` as it stands, what was verified and what is open (recovery refs `h3-int-6b-built` `edc19655a0`, `h3-inflight-23` `030830107a`, `h3-inflight-24` `73cfefe9dc`, `h3-sdk-r9-verified`).**
No build was cut. On the owner's instruction of this day ('finish any active work, merge it into dev, update the tracker, hand the next round to another session') the branch
`nucleic/tidy-coral-lynx-jkxd` is folded into `dev` as one single-parent squash, the project's convention; the squash commit's id is not written here. `dev` had not moved since 2026-11-17
(`b1094a9e6b`) and is an ancestor of the branch. Everything on the branch goes with the squash: the hardening slices H1-0, R1 and H2-G0, the presence fix P1 and P2 (`597911d89`), the host git plan, the freeze
(`15cb31b1a`) and landing 1 as built. `Package.resolved` differs from the branch head only by build drift (a dropped Sparkle pin, a URL suffix) and is not part of the merge. **Round 6i is not started.** The items
are in [Track H](#track-h-session-directory-and-host-git-hardening-owner-decisions-2026-11-15-and-2026-11-16). The totals are not recomputed (see landing 1's size cell).
- **What the merge contains.** H3 landing 1 as it stands after app round 6h and package round 9. Round 6h as written is 60 files, +11,274 / -1,008 against the state integration 6b verified; the package's hand-over
  list names 86 package files that differed from the branch head (59 modified, 27 new). **In the app:** every program-capable git call runs in a profile the app owns, checked on every call (the repository's own
  config, hooks and attribute files are never read for it, on any git version); the trust snapshot of agent-writable roots, with its index; the location resolver that decides, from a held look at the repository's
  folders, whether a call may run and in which spelling of its path; checked copies of the index for staging; folders opened link-free from `/` and kept as descriptors; clone and init staged outside the roots and
  moved in by one exclusive rename; integrations, merges and rebases that name commit ids, not branch names, after their check; a limit on what the runner keeps of a call's output; the recovery list of interrupted git
  operations with its actions (Acknowledge, End Rebase, and the move and repair texts); and the rule that no text advises a git or shell command for a folder an agent can write (the decisions of rounds 6a to 6h are H3-D124 to H3-D172). **In the package:** the same rules for the
  lane and follower code, with the Linux case rule and the musl branches written; the static musl build of the daemon is not proven and is broken (below).
- **How it was verified, and what was not.**
  - **The app through round 6g, with its proof table (integration 6b, `h3-int-6b.md`; the last state verified with one).** Round 6g's 59 files compiled with 1 compile fix (a test). **Proofs: 60 rows, all 60 bite** (57 in
    their group, 3 only alone). Landing suites 137 of 137 (1,353 tests), on the frozen round-6 package and again on package round 7. The single-process full suite did not complete (two starts stopped as too slow for the 3-hour
    limit, the third killed by the 900-second stall rule at 2,291 tests), so the whole suite ran in 15 groups, each its own process: **6,162 Swift Testing tests in 598 suites and 136 XCTest tests, every test once**; 9 failures,
    each classified (E33, known and not from this landing; 6 autoship tests that fail inside the long `AppStoreTests` process and pass alone, a performance finding grown since 4b; 2 stale pins from rounds 6d and 6f). Facts 6b-M1 to M14
    with Apple git 2.54.0; two product corrections.
  - **The app, round 6h on package round 9 (integration 6c, `h3-int-6c.md`; verified).** **State verified:** the app as in the working tree (1,140 files under `Sources/`, `Tests/` and `scripts/`, equal to the staging copy) with the head's `Package.resolved`,
    and package round 9 at aggregate `a4738abe82f374c55cc2dcf56f69c1b0d51a5ca22982914660dcb4dcd630558e`. Compiled together: **no compile fix was needed** (final build 161 s after a cold one of 505 s). The twelve new test files and the neighbouring suites found nine
    test problems (T1 to T9: stale pins and a test hook that wrote into a 0500 folder) and one product defect, and one approved log line was added (the listing's failure). The defect (P-a): the store's answer to
    'is this folder inside an agent-writable root' was wrong for every folder below `/private/var`, `/private/tmp` and `/private/etc`, which would have kept 'Open in Terminal' from asking; fixed with the supervisor's approval, one
    test added. **What the integration itself changed: 11 files**: the one approved product fix (P-a: the check asks in both path spellings), the one approved log line, and ten test fixes (T1 to T10) with every expectation kept.
    - **The WHOLE app suite in ONE process: 6,301 Swift Testing tests in 628 suites, one failure, the known older one (E33, `ClaudeStepBoundaryTests.stepResumeIsRefusedWhenOffAndFailsTypedWhenOn`), and XCTest 136 tests with 0 failures.** Against
      integration 6b (6,162 tests in 598 suites, run in 15 groups because its single-process runs never finished): 139 more tests and 30 more suites; this time the single-process run finished (3,204 seconds, no stall).
    - **The landing-suite list: 148 of 149 runs pass (1,492 tests).** The one failure is a resolver test whose own fixture file vanished (`HostGitRoundSixEResolverTests.worktreeVerbsRefuseALinkBelowWorktrees`); no assertion of the product failed, and it passes in the whole suite. The twelve new test files, three runs each: 36 of 36.
    - **Performance: the per-call cost no longer grows with the number of open chats.** `AppStoreTests` in one long process: 146 of 146 in 201 seconds (integration 6b: six failures, 1,444 seconds). One hardened `status`: about 23 ms with 1 trust owner and with 200 (697 folds per call in both; before: 21.5 ms against 349 ms).
    - **Proofs: the two rows that were run both bite.** `wb-settle`: an `integrate` whose rebase throws after git stopped IS aborted by the outer `catch` (the reviewers' disagreement is settled in favour of the writer); `i8-pa`. **The other 161 prepared proof rows of round 6h were NOT run**
      (the owner's instruction of 2026-11-24 to finish and merge) and move into the next round's integration.
    - **The squash-rollback test is not an open failure:** `GitJournalSquashMessageRoundSixHWiringTests.theSquashRollbackRemovesOnlyAnEntry` failed because of the test's own stand-in shell pattern (it could never match adjacent words); fixed as a test fix (T10), every expectation kept; it passes 3 of 3.
    - **One intermittent test, not caused by round 6h:** `AppStoreProjectMaterializationTests.aTransientReceiverRefusalIsReAttemptedByTheNodeAndLands` (the Hydrangea node's re-delivery; no host git on its path) failed in 2 of 7 runs and passes in the whole suite; whether it also fails without round 6h was not measured.
    - **Not run:** MF-Z7 (the runner's log of the owners walk), MF-Z8 (needs the shared Control container) and the LFS clone form (6b-M8).
    - Facts with Apple git 2.54.0 include MF-X1 (the carried patch is written through an untracked link: critical finding 1 below) and M5 (git prints `/private/tmp/…` and never the `/System/Volumes/Data` spelling, which the app's two path functions each can differ from).
  - **Package round 9 on the Mac (integration 7, `h3-sdk-int-7.md`; verified).** Compiled at the first build, 0 errors; one class-P fix in `LaneReplica.swift` (+9 / -3, a held digest-only path keeps round 8's
    reason); proofs: 12 rounds, 26 named one-edit reverts, all fail as required; facts (a) to (f) confirmed with Apple git 2.54.0, including two real disk images without `RENAME_EXCL` and a full disk. **The whole package: 6,939 Swift
    Testing tests in 698 suites, 2 issues (S1 and F7, both environmental and known), XCTest 43 tests with 0 failures.** Gates unchanged: convergence 553 PASS and 0 DRIFT, ABI 545 of 545, purity 186 hits with 8 unclassified and 0 stale,
    fixture digest `bf006cc5…c491`. **Final aggregate of the package's `Sources`, `Tests` and `Plugins`: `a4738abe82f374c55cc2dcf56f69c1b0d51a5ca22982914660dcb4dcd630558e`**, equal in the worktree and the staging folder. After
    the restart the Mac's build copy lost files to the system's `/tmp` clean-up and the closing hygiene steps (re-sync, rebuild, three runs of S1) were not run, by the supervisor's decision.
  - **Package round 9 on Linux (pass 5, `h3-sdk-linux-5.md`; verified).** **Round 9 at the same aggregate is sound on Linux with glibc.** Cold build 0 errors (629 seconds), no fix of any class. **45 of 45 filters pass on git 2.47.3; 19 of 19 host-git filters on 2.39.5 and on 2.56.1** (still the newest release tag);
    the Linux-only items (the redirected counting copy and the size checks) hold on all three versions. Per target: **7,080 Swift Testing tests in 727 suites plus 36 XCTest with 0 failures** (pass 4: 7,059 in 725; the difference is the round). **21 issues in 13 tests, every one a wall-clock bound under load; every suite
    passes alone, three times.** Gates unchanged (convergence 553 PASS and 0 DRIFT, ABI 545 of 545, purity 186 hits with 8 unclassified and 0 stale, fixture digest `bf006cc5…c491`).
  - **The Linux daemon (a finding of pass 5).** The Linux daemon `nucleicd` is meant to ship as a static musl build (`scripts/build-nucleicd-linux.sh`). **That build is ALREADY broken on `dev`, independent of this landing:** breakers came into `dev` on 2026-09-18 (`HydrangeaCore/Support/SecretFile.swift`, `Glibc.write`),
    on 2026-10-14 and 2026-10-21 (`HydrangeaHostSensing/Linux/LinuxInotifyTreeChangeSource.swift`, `import Glibc` and `Glibc.close`) and on 2026-11-08 (`HydrangeaNode/Convergence/HydrangeaLaneSessionDirectories.swift`, `Glibc.rename`); the pass met two more in `dev` (`ControlSocketTelemetry.swift`, `SOCK_STREAM.rawValue`; the root package's `GrokAuthFile.swift`).
    **This branch adds more:** one package file (`HydrangeaProtocol/Support/SpawnSignalMask.swift`, and the root package's copy of it) and **one NEW APP FILE OF THIS LANDING, `Sources/NucleicCore/Git/HostGitPlumbingCommit.swift`, which does not compile on ANY Linux, glibc included** (a missing import; one line). The app side of this landing was never built on Linux before this pass.
    With all fixes applied in a scratch copy the daemon compiles and links for aarch64 and x86_64 musl (debug builds; not run on x86_64). The diffs are in `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/h3-sdk-linux-5-musl/`. **Fixing them is the first item of round 6i and of the package's round 10.**
    Whether the GitHub workflow that builds the daemon still runs after the move to Gitea CI is for the owner to confirm.
- **What is known to be open on `dev` after this merge.** Not a clean bill. Four reviews of round 6h (X runner, descriptors and the carried patch; Y hardening, resolver and profile; Z call sites, merges, moves and persistence; T the texts, the
  recovery list and the interface) and two audits (the trust spelling; the app's own file operations) found what follows; the round-6i plan places about 110 findings in all (`.orchestra-notes/h3-6i-plan.md`, section 1). The reviews' own counts:
  critical 4, high 6, medium 16, low 24 (X 1 / 0 / 3 / 4, Y 0 / 0 / 1 / 5, Z 1 / 1 / 2 / 6, T 2 / 5 / 10 / 9); the spelling audit adds 2 critical or conditionally critical, 2 high, 2 medium and 1 low; the audit of the app's own file operations
  8 critical or high entries at 7 sites and 7 medium. **Critical (six findings):**
  1. **The carried changes are written through an untracked link (X6h-1).** `git apply --3way` (also `--index`, also the app's form on standard input with a copied index) creates and replaces files through an untracked symbolic link in the work
     tree; confirmed with Apple git 2.54.0 on 2026-11-20. An agent chooses the bytes, so `~/.zshenv` or a LaunchAgent can be written. **Older exposure** (`applyCarriedPatch` with `apply --3way` is on `dev`); round 6h reworked the call and its
     reports claimed the opposite.
  2. **A convert into Nucleic Control copies by path into a folder the shared Control container can write (Z6h-1).** A running Control agent can swap the reserved folder for a link to a user folder; confirmed in part (the metadata step follows a link, 2026-11-20).
     **Older exposure, and a gap in the protection this landing adds:** before this landing the app honoured every repository's own git settings and copied by path everywhere, so the copy by path is on `dev`; the round-6h guard against moving a project into an agent-writable folder makes an exception for the control base, which leaves this case open. Round 6i removes the exception.
  3. **`copy_artifact` creates a file anywhere through a swapped worktree (audit S2).** The tool follows links in the worktree path itself and trusts the result; reproduced in a stand-in folder on the first try; it cannot overwrite but can create a new file.
     Critical in an Auto chat whose project has host execution off, high elsewhere. **Older exposure** (`ArtifactCopier` is on `dev`).
  4. **The in-app Terminal panel (T6h-1) and Build/Run (T6h-2) run in an agent-writable folder with no warning.** The panel starts the user's login shell in a chat's worktree as soon as it appears (paired devices can open and type into it); Build runs
     agent-defined `make`, `npm`, `swift`, `cargo` or `go` on the Mac with one click, with the managed Git key in the environment. **Both older exposures** (the files are on `dev`); found outside the diff.
  5. **A wrong 'exempt' decision through macOS's two names of one folder (spelling audit F1).** `/Users/u/A` and `/System/Volumes/Data/Users/u/A` are one folder; `realpath` keeps the long name (measured); a non-sandboxed project nested in a
     sandboxed one under the other name is made exempt, so its git runs unprotected. Conditional on that nesting. **A gap in the protection this landing adds, not a new exposure:** the exemption rule compares path strings and misses the second name; on `dev` no project is protected, and every repository's own git settings are honoured.
  **None of the critical findings is a regression against `dev` before the merge:** findings 1, 3 and 4 are older exposures; findings 2 and 5 are each a gap in the protection this landing adds (2 also rests on an older copy by path).
  **New with this landing, and a reader must know it:** (a) the Linux compile error above (`HostGitPlumbingCommit.swift` breaks every Linux build of the app's core, `nucleicd` included); (b) the texts and the End Rebase action that review T found wrong, by the 6i plan's ids: T6h-3 (the sentence 'nothing on your Mac is at stake'
  printed after agent commands is false), T6h-4 (End Rebase acts on any checkout of the repository, on a journal record the agent can write), T6h-5 (the Trash texts after a move), T6h-6 (End Rebase reports the wrong state in three cases) and T6h-7 (error banners print raw Swift dumps).
  **High:** the sentence 'nothing on your Mac is at stake' printed after agent commands is false (T6h-3); End Rebase acts on any checkout of the repository, on a journal record the agent can write (T6h-4), and reports the wrong state in three cases (T6h-6);
  the Trash texts after a move send the user to trash the folder that holds the chats' work (T6h-5); error banners print raw Swift dumps with git's output (T6h-7); the integrate rebase lands a chat tip read by name after its check (Z6h-2); the move guard's
  and staging checks' spelling gaps (spelling audit S2, S16) and the control base registered by its lexical name when it did not yet exist (R1, high in effect); and from the audit of file operations: `copy_artifact` registered for every run although the Settings text says
  host execution off removes it (S2b), the login written back to the host (S3), the parked-edit Discard writing by path (S4; low today, high when implicit locks are switched on), the storage sweep's recursive delete (S7). **Medium and low:** as counted above;
  the plan's findings table gives each its id, its evidence and its fix. **Not closed even by round 6i**: section 9 of the plan lists every stated limit; the largest is that git, run by the app, can still write through a link an agent swaps in while the call runs
  (landing 1b), and that the shared Control container still mounts the whole sessions folder. **The supervisor's recommendation: no build for other people is cut from `dev` before round 6i has landed.**
- **What comes next, in order.** (1) **Round 6i** (`/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/h3-6i-plan.md`, 1,582 lines; part K, the app's own file operations, is `h3-6i-partk-plan.md` there): nine writers (K-W0 and 6i-W0 first, then K-W1, K-W2, K-W3,
  6i-W1 to W4), decisions H3-D173 to D187, about 66 writer-hours, **about 5 to 5.5 working days** with its integration and review; its first item is the Linux compile fixes above (with the package's round 10); its integration must also run round 6h's other 161 rows, the round's own rows (about 80) and the facts MF-6i-1 to 8 and MF-K1 to K6, and the whole
  app suite. (2) **The package's round 10:** the list in the plan's section 10 (the forwarded branch name scan, the order of `update-index --force-remove`, the bundle-source classification, the parked-edit Discard, writes cut at the capture limit, the removal walk, no-location
  calls without the advice and trace2 variables, the firmlink name) plus the musl diffs that Linux pass 5 writes down. (3) **The decision on landing 1b:** the owner chose on 2026-11-18 to do it right after landing 1 as a shadow admin directory of about 11.5 days; the design
  study of 2026-11-20 argues for operating-system confinement of every host git process plus an origin pin, about 34.5 days, and the audit of 2026-11-20 adds that confinement of git does not cover the app's OWN file operations, which part K starts to close. (4) **Then the order the
  owner set:** H2, landing 2 with the rest of H1, the approval sheet, T5a, V4, the proxy-secret wave with E4, T5b. **Also pending and not started:** the as-built pass of the host git plan document (rounds 6a to 6h are not in it; its status block says where they live); the parity tests of
  app and package (part F); the app-side Linux pass.
  Correction 2026-12-02: decided: design B in steps; facts step done; the origin pin (W3) done.
- **Decisions waiting for the owner** (each planned at the default in force; none blocks writing):
  - Part K's three answers: `copy_artifact` keeps its card in Auto when host execution is off, also in a worker's chat; a vault inside an agent folder is served only through the Obsidian bridge; one spelling function everywhere. Default: yes to all three.
  - The Terminal panel asks before its first shell in an agent's folder, once per chat per launch (D174); Build/Run asks first inside an agent folder. Default: yes.
  - The agent route (the git command to give an agent) is withheld for a project whose chats run on the Mac (D175). Default: withheld.
  - A write that floods its output runs to its time limit instead of being killed part-done (D178). Default: yes.
  - The shared Control container's sessions-folder mount: narrow it in the storage landing. Default: unchanged until then, recorded for H2; recommended to narrow it next after 1b.
  - Paired devices: refuse remote Build and remote terminals for chats in agent folders (about 0.5 day together) as a small round. Default: unchanged, stated.
  - Landing 1b: the shadow (11.5) or confinement plus the pin (34.5), all before H2 or only the Mac part and the pin; the study's section 9 has its five questions. Default: the owner's choice of 2026-11-18 stands until he decides again.
  - Correction 2026-12-02: decided: design B in steps; facts step done; the origin pin (W3) done.
  - The login written back to the host stays with H1 (pin the account id); the storage sweep stays with H2; implicit locks stay off until S4's fix lands. Default: as stated.
  - Questions of rounds 6f and 6h kept at their defaults: no terminal advice for sandboxed projects; the swap-while-git-runs race (AU-1) accepted as a stated limit until 1b; 'Open in Terminal' asks for sandboxed chats; the identity on signed commits (M45); a URL change on a multi-URL remote removes its other URLs;
    a clone across disks inside a sandboxed folder is refused; pushes in sandboxed projects ignore the repository's own push address; commits are refused while the user's settings cannot be read; nested sandboxed projects unchanged. The SDK's public delegate change for the importer is not
    made without his approval.
- **Incidents and housekeeping since the entry of 2026-11-18.**
  - The app restarted in the middle of the work on 2026-11-20 at about 16:24 UTC and stopped every running worker; the worktree's git-ignored `.orchestra-notes/` folder was removed in the same minute (cause unknown) and two running reports were lost (integration 6c's and
    package integration 7's), rebuilt from the run's logs on the Mac; the copy under `.git/nucleic-scratch/notes` survived and was restored. On 2026-11-24 the running workers were cut twice (about 00:07 UTC when the owner interrupted the supervisor's turn, and about 00:51 UTC by another
    restart of the app); notes, reports and the mirror were intact both times and both workers were resumed.
  - **The build Mac itself rebooted** on 2026-11-24 at about 00:54 UTC (16:54 PST on 2026-11-23 by the Mac's clock; uptime 5 minutes when looked at, load average 339 right after boot): this, not only the app's restart at about 00:51 UTC, is what stopped the app and the workers that time. `/private/tmp` was emptied: integration 6c lost its Mac copy, its build and the logs written since the backup of the day before, and rebuilt both; the results had been recorded in its report before the reboot.
  - During the Linux pass a probe started the daemon binary (`nucleicd`) for about a second inside the scratch container (it was run with `--help`, which it does not have); the state it created there (a local store and a container-generated sealing secret) was deleted unread, and no process was left.
  - macOS's daily clean-up of `/tmp` thinned the build copies on the Mac during the pause (integration 6c's build p3 failed on a missing `Sparkle` module for that reason, not a compile error; the package copy was damaged); both were re-synced from staging and rebuilt cold.
  - One slow day on the build Mac (2026-11-19 to 20): an anti-malware system extension at about 100 percent CPU and Time Machine; the same suites ran 3.08 times slower.
  - **Thirty Time Machine local snapshots deleted under the owner's standing rule for this landing** (each `com.apple.TimeMachine.<date>.local`; to stay above 60 GiB free). The fourteen in the supervisor's log: `2026-11-17-194812`, `2026-11-17-233839`, `2026-11-18-054006`, `2026-11-18-104212`, `2026-11-18-120533`, `2026-11-18-144355`, `2026-11-18-190832`, `2026-11-18-192938`, `2026-11-19-010625`,
    `2026-11-19-020522`, `2026-11-19-063542`, `2026-11-19-113622`, `2026-11-19-160601`, `2026-11-19-203719`. The sixteen in integration 6c's report: `2026-11-20-010619`; `2026-11-22-143642`, `2026-11-22-160548`, `2026-11-22-173513`, `2026-11-22-190555`; and, on 2026-11-24 after the build Mac's reboot (free space 40 GiB), `2026-11-22-203533`, `2026-11-22-223500`, `2026-11-23-003708`, `2026-11-23-023720`,
    `2026-11-23-043545`, `2026-11-23-063539`, `2026-11-23-083724`, `2026-11-23-103528`, `2026-11-23-123604`, `2026-11-23-143628`, `2026-11-23-162735` (free space 106 GiB after the last two). 14 + 16 = 30. The system's own `os.update-*` snapshots were left alone.
  - 918 leftover `nucleic-tests-*` folders in the real control base, from older test runs, untouched (a guard count taken before and after every batch; not created by this work).
- **Where things are.** The working notes: `.orchestra-notes/` in the worktree (git-ignored, lost once) and, durably, `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/` (same names; the plan of round 6i, the reports of integrations 6b, 6c and 7, the four reviews,
  both audits, the study of landing 1b). Recovery refs: `refs/nucleic-recovery/h3-int-6b-built` (`edc19655a0`, the app through round 6g), `h3-inflight-23` (`030830107a`, round 6h as written), `h3-inflight-24` (`73cfefe9dc`, the tree on 2026-11-23), `h3-sdk-r9-verified` (the same commit; its `hydrangea/`
  is the verified aggregate). Staging folders under `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/`: `h3-int-src` (the app), `h3-int-sdk-src-r9` (package round 9), `h3-int-sdk-src-r8`, `h3-int-sdk-src-r6-verified`, `h3-int-sdk-src` (round 7), the hand-over list
  `h3-sdk-int7-handover.sha256`, `h4-tools` (the integration helpers), `h8-backup` (logs and proof diffs of integration 6c) and the Linux pass's scratch image `h3-sdk-linux-5.img`.

**2026-11-26: host git landing 1, the final record: app rounds 6i to 6l, the 6l correction and package round 10 are written, reviewed, built and verified, and committed on the session branch (code `23408b4440`, documents `41be963ada`; frozen as `refs/nucleic-recovery/h3-final-source` `6abe5ca6e3`; built as `h3-int-final-built` `ee0e062bea`); landed on LOCAL `dev` by the app itself, three times (the squash `206e5cfa77` on 2026-11-26, `9f9694b63f` on 2026-11-29 and the merge `226710f7ef` on 2026-11-30, which carries the renamed fixtures; corrected 2026-11-30); the index round, committed on the session branch as `87a4f8b747` on 2026-11-30, reaches `dev` with the next landing and is NOT live until the owner rebuilds and relaunches the app; not pushed.**
The detail is in `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md` (section 9 holds H3-D124 to H3-D243 and, at its end, the block "FINAL PASS OF LANDING 1 (2026-11-26): FIGURES FILLED"; section 10, items 29 to 112, holds the stated limits; the index round of 2026-11-30 is in section 9 after the "Landing incident" paragraph: H3-D244 to H3-D246, the text M99, the verification and the stated limits as items 113 to 144); this entry only records state and what waits for the owner. It follows the entry of 2026-11-24 above.
- **Status, updated 2026-11-30 (after release 1044; read this first, the bullets below keep their text).** The index round is on `dev` whole: the app's landing `dc48375892` (2026-11-30 05:42 PST) carried 16 code files and two documents. Release 0.10.24 (1044) was built and installed by the owner on octopus and atlas on 2026-11-30; its first run raised two alerts, explained in the block "2026-11-30, after release 1044" below. The sweeper round (the fix of the second alert) is committed on the session branch (code `239f5b8ff`, then the documents) and is not live until the owner builds and installs again.
- **Status, updated 2026-12-02 (read this first; it corrects the bullets below that say "build and install again" is waiting and that landing 1b's facts step is not started; their text is kept).** Release 0.10.25 (1045) is installed on both Macs. On octopus the once-a-minute alert is verified gone (the log: 19 sweeper skip lines at the first sweep, none after; one `clean` refusal at the first sweep and two `rev-parse` refusals before the 14 empty orphan folders were removed, none after in the minutes observed); the owner clicked "Acknowledge" on the recovery row of the 2026-11-08 record. The 14 empty orphan folders are removed (9.77 GiB); `nimble-umber-marten-1ozm` remains. Landing 1b's facts step is DONE (verdict in the landing 1b row above: GO WITH CHANGES if the owner's drill, fact F7, is YES; F7 is pending). The origin pin (W3) starts now. The plan document's section 9 holds H3-D249 to H3-D258 and the step's record, with the limits as items 154 to 165, and corrections to items 29, 113, 145 and 151, to H3-D160 and to H3-D248.
- **Status.** **Updated 2026-11-30 (the index round; it corrects the sentences below that say the fixtures reach `dev` with the next landing and that the empty index "is still to come").** `dev` holds landing 1 and the renamed fixtures: the app's third landing is the merge `226710f7ef`; both `hooks.log.txt` fixtures are on `dev`, nothing was deleted. The index round is written, verified and committed on the session branch as `87a4f8b747` (code, 16 files; the documents are the next commit) and reaches `dev` with the next landing; nothing is pushed. It holds: the snapshot step no longer runs `git write-tree` on a work tree's real index (it validates the index bytes itself, runs `write-tree` on a private copy, and records an empty or missing index beside a non-empty HEAD and work tree as "index unavailable"; the root lane refuses; the two restores and the follower's replay no longer re-create an empty index from such a snapshot); the landing keeps a file with an excluded name when a visible `.gitignore` re-include rule names it or the trunk tracked that path before, and never a key or credential name (now in any spelling the disk treats as the same name); the user's note says when a committed file was taken out; and `ClaudeStepBoundaryTests` reads four tracked fixtures (it had failed on every machine). Verified at the committed tree (`refs/nucleic-recovery/h3-idx-final`, `84b06eb541`): the whole app suite 6,641 tests in 685 suites, no failure; the whole package 7,015 tests in 707 suites, the two known environmental issues; the index suites and proof rows also on Linux. **The running app is an older build: neither fix is live until the owner rebuilds and relaunches it.** The plan document, section 9, "Index round (2026-11-30)", has the decisions, the text, the verification and the limits. Rounds 6i, 6j, 6k and 6l, the 6l correction of the app, and package round 10 are written, reviewed, built and verified, on the session branch `nucleic/humble-river-wren-of38`. Frozen as `refs/nucleic-recovery/h3-final-source` (`6abe5ca6e3`: 121 files against `HEAD` `ca57f05cb6`, +25,542 / −1,088; only `Sources`, `Tests`, `hydrangea/Sources`, `hydrangea/Tests`, `hydrangea/Plugins`; the package part is the aggregate `95c8c080…179d`; no `Package.resolved`); the whole-suite and five-times runs were done on the same tree, recorded as `refs/nucleic-recovery/h3-int-final-built`. **Committed on the session branch (17:47 on 2026-11-26 by the Mac's clock, 2026-11-27 in UTC), in two commits chosen by the owner: the code as `23408b4440` (exactly the five paths of `h3-final-source`, checked by content: the commit's tree for them equals the ref's), then the documents (`41be963ada`: this plan and the host git plan). CORRECTED 2026-11-29: the landing IS on LOCAL `dev`. At 17:53 on 2026-11-26 the app itself squashed the branch into `dev` as `206e5cfa77` ("Merge nucleic/humble-river-wren-of38 into dev", after its own automatic pre-land commit `f5c6dbf37f`), and another session landed on top as `78bd22c48f`; no second squash is needed. Local `dev` is ahead of `origin/dev` and has NOT been pushed.** The earlier text of this entry ("NOT on `dev`", "`dev` advances only when the owner squashes the branch or asks", "last moved to `ca57f05cb6`") is superseded. **Both landings dropped the same two test fixtures** (the two `claude-midturn-resume/*/hooks.log` files of `ClaudeStepBoundaryTests`); the second landing, on 2026-11-29, is the squash `9f9694b63f` (after the automatic commit `9a61473a7d`). **The real cause (reproduced, 2026-11-30):** the app lands a session's branch on local `dev` by itself each time a turn completes, and its commit step removes from the branch every file the branch adds, relative to `dev`, whose name its exclusion rules reject; `.log` is on that list, so a file an agent had committed under such a name is deleted by design. The first explanation (an empty real index, once, on 2026-11-26) holds for the first landing only. The `.gitignore` exception added on 2026-11-28 could not help and is removed again. **Repair:** the two fixtures are renamed `hooks.log.txt`, content unchanged, and the one package test file reads the new names (commit `cb25857490` on the session branch; verified on the build Mac: the package builds, `HydrangeaPluginClaudeTests` 245 of 245, `ClaudeStepBoundaryTests` 15 of 15 three times, and it fails without the renamed files); they reached `dev` with the third landing (`226710f7ef`, 2026-11-30). The empty index is a separate defect; its round is the index round (above), committed on the branch. The plan document's "Landing incident of 2026-11-26 and 2026-11-29" has the account. The earlier statement of this tracker that the static musl build "is broken on `dev` and by one new app file of this landing" is closed for this landing's code: the musl diffs are applied (the first hunk, `HostGitPlumbingCommit.swift`'s import, lands with the commit) and the build links (below).
- **The figures.**
  - **Proof table (417 rows: 381 to run, 27 standing, 3 dropped, 1 restated, 1 drill, 4 pins), run on the frozen source in two halves on two Mac copies: 377 of the 381 rows bite** (half A 194 of 197, half B 183 of 184). The four that do not: `k-mcp` and `k-mcp-actor` (a read of a named pipe returns at once on macOS), `j-remotes-label` (a redundant second defence, proven by `i-giterror`), `w5-main` (a filter redundant on macOS). Three stored revert definitions were wrong and were corrected (`i-hook` sat in an inactive `#if`, `j-wbjournal-spell`, `j-copydir-spell`), and `k-mcp-link` was masked by another row's revert in its build group and bites alone: a row that does not bite is re-run alone before it is believed. All 15 parity rows bite on the reverted side only.
  - **The whole app suite, one process: 6,598 tests in 684 suites; one failure, environmental and deterministic (`ClaudeStepBoundaryTests.stepResumeIsRefusedWhenOffAndFailsTypedWhenOn`, a git-ignored fixture log that is in no checkout: the same E33 as before); one known issue; XCTest 136 with 0 failures.** Last whole-suite run (round 6h, 2026-11-24): 6,301 in 628 suites, the same failure. The 31 new test files (56 suites, 293 tests), five runs each: all green.
  - **The package** (ref `h3-sdk-r10-verified` `8f03c0bd5d`): 6,992 tests in 705 suites with its two known environmental issues (S1, F7), XCTest 43 with 0 failures; 68 of 69 reverts bite on the Mac (the other is a declared pin) and 20 of 20 on Linux; gates unchanged (convergence 553/0/545, purity 186 with 8 unclassified, fixture digest `bf006cc5…c491`). **Linux with glibc:** `nucleicd` builds; the package's suites ran on three gits (2.39.5, 2.47.3, 2.56.1). **Static musl:** `nucleicd` links statically for aarch64 and x86_64, debug and release (release needs about 4 GiB of memory and 8 GiB of swap), with a probe whose revert bites; built by hand in a container (the commands are in the plan document and in the final Linux worker's report).
- **What was NOT run.** The owner's drills, by hand (the list is in the preparation report `h3-final-prep.md`, step 5): D-T1 with `k-term` (the Terminal panel asks before a first shell), D-BR (the Build dialog), D-ER (End Rebase), D-CARRY (a misrouted chat with a large carried diff), D-CONV (convert a read-only and a locked project), D-COPY (`copy_artifact` of a 2 to 5 GB file and of a Finder-locked file), D-EDIT (a named pipe in the file explorer), D-HOOK (a pre-land hook that sleeps), the 6i drills D-T2, D-SP1, D-MF8 and D-DS, and part K's D1 to D5. Nothing on Windows. No test suite on musl (the Static Linux SDK has no test framework). The proof rows ran on one git per platform (Apple 2.54.0 on the Mac; 2.47.3 for the Linux rows). `nucleicd` was never executed in a proof, on any architecture.
- **Time Machine snapshots deleted, added.** Under the owner's standing rule (delete the build Mac's `com.apple.TimeMachine.*.local` snapshots, oldest first, never the system's `os.update-*` ones, whenever free space is under 60 GiB) this session deleted **twelve more**: `2026-11-24-165119`, `2026-11-24-205357`, `2026-11-25-015748`, `2026-11-25-055928`, `2026-11-25-090013`, `2026-11-25-120250`, `2026-11-25-150353`, `2026-11-25-190439`, `2026-11-26-000705`, `2026-11-26-010240`, `2026-11-26-015723`, `2026-11-26-051549`. **With the thirty of the entry above, 42 in all for this landing.** Why space fell (39 GiB at the lowest, from about 66): a 40 GiB sparse scratch image of the package round 10 Linux worker, on the shared folder, about 25 GiB really used and growing; found by the supervisor and deleted when the worker ended (58 GiB free afterwards); the final Linux worker's own image (28 GiB apparent, 16 GiB at its peak) was capped and deleted at its end. Also found and ended: a stray `git branch -f` process of an earlier fact run (9 h 40 min old, ended with TERM, no KILL). During the final proof pass another session's test run (`scripts/lib/run-tests.sh`, its own `swift test`) was on the Mac; it was not touched, and no proof result depends on it. 918 leftover `nucleic-tests-*` folders in the control base are older and untouched; the 14 in the Mac's temporary folder dated inside the whole-suite run were not attributable and were not removed. **Added 2026-11-30 (the index round, same rule, same order, never an `os.update-*` one): nine more** — `2026-11-27-094416` (before the round), then, by the round's package and app verification workers, `2026-11-29-012339`, `2026-11-29-042448`, `2026-11-29-072521`, `2026-11-29-102524`, `2026-11-29-122546`, `2026-11-29-142722`, `2026-11-29-162911` and `2026-11-29-182948`, **51 in all for this landing and the index round** (42 above, plus these nine). Why: the free space on the Data volume fell under 60 GiB during the round (to 37 GiB at the lowest, from 65) after the Linux lane's 15.4 GiB scratch image was deleted but its blocks were still held by local snapshots, and during the whole-suite and proof runs; each worker deleted oldest first and only until the free space was back above 60 GiB (52 to 63 GiB for the package worker, 56 to 65 GiB for the app worker). Left on the Mac at the end of the round: `2026-11-29-223339`, `2026-11-30-023455` and the three `os.update-*`.
- **Time Machine snapshots deleted, added 2026-11-30 (after release 1044; same rule, same order, never an `os.update-*` one): six more** — `com.apple.TimeMachine.2026-11-29-223339.local`, `com.apple.TimeMachine.2026-11-30-023455.local`, `com.apple.TimeMachine.2026-11-30-073743.local`, `com.apple.TimeMachine.2026-11-30-123911.local`, `com.apple.TimeMachine.2026-11-30-154011.local` and `com.apple.TimeMachine.2026-11-30-174041.local`, **57 in all for this landing, the index round and the sweeper round** (51 above, plus these six). The free space was checked before each delete: 30 GiB before the first, 57 GiB after the fifth, so the sixth went too and overshot the 60 GiB line; 90 GiB after the sixth. The three `os.update-*` snapshots were not touched.
- **Time Machine snapshots deleted, added 2026-12-01 to 2026-12-02 (the origin pin round; same rule: oldest first, whenever free space was under 60 GiB, never an `os.update-*` one): fourteen more** — `com.apple.TimeMachine.2026-11-30-184223.local`, `com.apple.TimeMachine.2026-11-30-224430.local`, `com.apple.TimeMachine.2026-12-01-024520.local`, `com.apple.TimeMachine.2026-12-01-054831.local`, `com.apple.TimeMachine.2026-12-01-084958.local`, `com.apple.TimeMachine.2026-12-01-115105.local`, `com.apple.TimeMachine.2026-12-01-144325.local`, `com.apple.TimeMachine.2026-12-01-175241.local`, `com.apple.TimeMachine.2026-12-02-045427.local`, `com.apple.TimeMachine.2026-12-02-060057.local`, `com.apple.TimeMachine.2026-12-02-072044.local`, `com.apple.TimeMachine.2026-12-02-085621.local`, `com.apple.TimeMachine.2026-12-02-114937.local` and `com.apple.TimeMachine.2026-12-02-124815.local` (the workers' reports say which worker deleted which; at each delete the free space was 52 to 59 GiB and 62 to 69 GiB after), **71 in all for this landing and its rounds** (57 above plus these fourteen). The `os.update-*` snapshots were not touched, and no snapshot was deleted without the free space under the line being read first.
- **Time Machine snapshots deleted, added 2026-12-03 (the whole-suite run on the committed pin and the lease trace race; same rule, same order, never an `os.update-*` one): three more** — `com.apple.TimeMachine.2026-12-02-154557.local`, `com.apple.TimeMachine.2026-12-02-174815.local` and `com.apple.TimeMachine.2026-12-02-202114.local`, **74 in all for this landing and its rounds** (71 above plus these three). After the third no `com.apple.TimeMachine.*.local` snapshot was left, so one app build on 2026-12-03 ran at 56 GiB free with nothing left to delete. The `os.update-*` snapshots were not touched.
- **Time Machine snapshots deleted, added 2026-12-05 (the launch banner's fix; same rule, same order, never an `os.update-*` one): eleven more** — `com.apple.TimeMachine.2026-12-03-185010.local`, `com.apple.TimeMachine.2026-12-03-215112.local`, `com.apple.TimeMachine.2026-12-03-235149.local`, `com.apple.TimeMachine.2026-12-04-015345.local`, `com.apple.TimeMachine.2026-12-04-035517.local`, `com.apple.TimeMachine.2026-12-04-055523.local`, `com.apple.TimeMachine.2026-12-04-075530.local`, `com.apple.TimeMachine.2026-12-04-105928.local`, `com.apple.TimeMachine.2026-12-04-140034.local`, `com.apple.TimeMachine.2026-12-04-170408.local` and `com.apple.TimeMachine.2026-12-04-175957.local` (the last before the release build of the fix, 55 to 61 GiB), **85 in all for this landing and its rounds** (74 above plus these eleven). Most builds of 2026-12-05 ran at 56 to 60 GiB free because no snapshot was left to delete. The `os.update-*` snapshots were not touched.
- **Time Machine snapshots deleted, added 2026-12-05 (the launch notices round; same rule, same order, never an `os.update-*` one): four more** — `com.apple.TimeMachine.2026-12-04-185044.local`, `com.apple.TimeMachine.2026-12-04-224244.local`, `com.apple.TimeMachine.2026-12-05-000238.local` and `com.apple.TimeMachine.2026-12-05-010134.local`, **89 in all for this landing and its rounds** (85 above plus these four; none was left for the review's release builds). To make room, this job's stale Mac build copies under `/private/tmp` were deleted too: `nucleic-h3pin-a` (9.5G), `nucleic-h3pin-a-proof` (9.5G), `nucleic-h3pin-b` (3.0G), `nucleic-h3int-sdk` (3.1G) and `nucleic-h3int-6e` (1.1G), and later the debug products of `nucleic-h3pin-f` (8.2G). The Mac's free space fell to 30 GiB on 2026-12-05 for reasons beyond this job.
- **Decided by the owner on 2026-11-27** (through the supervisor).
  1. **The commit: two commits on the session branch.** First the code exactly as tested (the five paths of `h3-final-source`: `Sources`, `Tests`, `hydrangea/Sources`, `hydrangea/Tests`, `hydrangea/Plugins`), then the documentation. The root `Package.resolved` is not in either (the owner's answer of 2026-11-25, "restore the pin", is met: `dev` has the pin back through another session's merge). `dev` is not touched and nothing is pushed. The app's flag `nucleic.convergence.implicitLocks` is not turned on by this landing.
  2. **Landing 1b is design B in steps** (the comparison is `h3-1b-comparison.md` in the notes): operating-system confinement of git plus an origin pin (34.5 days), in this order: the 2.5-day facts step first, as a go/no-go gate; then the Mac part with the origin pin (about 23 days) before H2; Linux and the smaller items after H2. **Design A, the shadow admin directory (11.5 days), is not built** (it leaves the work tree, refs, objects, most of the state-file class and the push address open and would be thrown away if B follows). Nothing of 1b is started. The one fact that would change it: credential or signing setups that cannot run under the profile, or a release app that cannot start `sandbox-exec`.
  3. **The follow-ups of landing 1 are folded into landing 1b's rounds:** the Linux-only pre-land hook difference with its measured remedy (item 82: on Linux a hook that exits at once but leaves a background program is reported as exited only when that program ends, so `land` is rejected as "timed out" where macOS lands it; the remedy, a helper thread on `waitpid` or polling `waitid` with `WNOWAIT`, reported at 0.00 to 0.01 s instead of 4.00 s); package round 11's list (item 111: RR2-1, RR2-5, RR2-4, RR3-4, RR3-6, RR3-7, a write-failure seam, the 256 MiB pins, RA-3, RA-6, RA-7, whether to drain `clone`); and the app polish items (the round 6k audit's L8-6, L8-7, L8-12, L8-13, L8-15, L8-16, W6-3, plus RM-5; RL-3, RK1-2, RK1-5, RK2-7 and RK3-5 to RK3-8 have no taker named: item 74 and item 80).
- **Decided by the owner on 2026-11-29** (through the supervisor; answers to the open items above and to the findings of the day).
  1. **The eight behaviour notes of package round 10's closure audit (item 107) are accepted as built:** a damaged marker no longer heals itself and the Discard answer for a path the lane lacks stay as stated limits; nothing to build.
  2. **The link rule H3-D227 is kept as built** (its honest loss, item 75, stands).
  3. **The spelling is "canceled" everywhere:** landing 1b changes the shared phrase and its three uses (with three test expectations).
  4. **The squash into `dev` needs no second step:** the app had done it on 2026-11-26 (`206e5cfa77`); nothing is pushed.
  5. **The index defect is fixed in a SMALL ROUND BEFORE landing 1b:** the snapshot step stops writing the real index, and an empty staged tree beside a full work tree is treated as "index unavailable"; then tests and a review, and the owner rebuilds the app before landing 1b's Orchestra runs.
  6. **A `.gitignore` exception protects the two fixtures** (`!hydrangea/Tests/HydrangeaPluginClaudeTests/Fixtures/**/hooks.log`, after the `*.log` rule). **Corrected 2026-11-30:** it was added on the owner's word and removed again because it could not help: the landing step deletes branch-added files by name (`.log` among them), whatever the ignore rules say, and the second landing dropped the fixtures with the exception in place. The fixtures are renamed `hooks.log.txt` instead (commit `cb25857490`).
  7. **The tree `dev` will have is verified on the build Mac before 1b:** the build, the host-git suites of rounds 6i to 6l, the parity suite, and the step-boundary tests.
  8. **The owner presses Integrate himself,** when the supervisor tells him the branch is ready. **Superseded 2026-11-30:** nobody presses it; the app lands the branch by itself each time a turn completes (see "Still waiting for the owner").
  Earlier (2026-11-27), still standing: landing 1b is design B in steps with the facts step first; the follow-ups of landing 1 are folded into 1b.
- **Decided by the owner on 2026-11-30** (through the supervisor; answers on the landing check and the plan of the index round).
  1. **The landing rule is "opt-in + keep trunk files":** a file whose name the landing step rejects is still kept out, except that a file kept out only for its name lands when a `.gitignore` re-include rule (a line starting with `!`) that is itself part of the tree names it, or when `dev` tracked that exact path before; a key or credential name is never relaxed, so a committed `.env` or key file still never ships by accident.
  2. **It is built with the index round, not later** (an app-side writer in the same round).
  3. **The app's own step-boundary test is repaired in the same round:** `ClaudeStepBoundaryTests` reads four tracked fixtures under `Tests/NucleicCoreTests/Fixtures/claude-midturn-resume/h-predefer2/`.
  4. **The index fix's scope is "as planned":** the snapshot step reads the real index and runs `write-tree` on a validated copy; an empty or missing index beside a non-empty HEAD and work tree is "index unavailable" and the root lane refuses; options 3, 4 and 5 of the plan and the follower's own `write-tree` are left for later (items 121 and 122 of the host git plan's section 9 record).
  Built and verified as decided (see the Status above and the plan document's section 9, "Index round (2026-11-30)"); two things go beyond the plain words of the answers and are for the owner to know: key and credential names in capitals or folded spellings are now kept out (before they shipped), and a `.gitignore` re-include rule at repository level opts every file it matches in.
- **2026-11-30, after release 1044 (the incident; reports `h3-incident-2.md`, `h3-interrupted-op.md`, `h3-orphan-inventory.md`, `h3-sweep-fix.md`, `h3-sweep-fix-2.md`, `h3-sweep-review.md`, `h3-sweep-review-2.md` and `h3-sweep-close.md` in the notes folder; plan document: section 9, H3-D247, H3-D248 and items 145 to 153).**
  - **Alert 1, "interrupted git operation":** a record of 2026-11-08, not a new event. The landing of `nucleic/tidy-coral-lynx-jkxd` kept the main checkout's set-aside work in the stash `c64f8317` because restoring it conflicted with `c8cd83160c` in three files; release 1044's recovery list showed it for the first time. The owner chose "Pin it, recover the doc": the branch `rescue/gop-476d9ccb` points at `c64f8317`, and `docs/STORAGE_REMEDIATION.md` was recovered byte-identical in `5a8433e737`. The row's "Acknowledge" (it changes nothing in git) is the owner's.
  - **Alert 2, "Nucleic stopped running git in this repository":** the inactive-worktree sweeper ran `git clean` once a minute in chat folders whose `.git` pointer names an admin folder that no longer exists, and the hardening refuses those (`pointer-mismatch`, text M3). The fix is H3-D247: the sweeper skips such a folder without git and without a notice. While fixing it the writer found an older bug, closed by H3-D248: a chat folder with no `.git` under `<repo>/.nucleic/worktrees/` was cleaned through the project's own repository and lost `bin/`, `build/`, `dist/` and a nested repository; `cleanBuildArtifacts` now cleans only a folder that is a work tree of its own. Both are committed on the session branch as `239f5b8ff` (four files; two adversarial reviews; 230 tests in 18 suites on macOS; NucleicCore compiles on Linux); no hardening rule, reason or text changed.
  - **The inventory (read-only):** 15 of the 18 chat folders under `.nucleic/worktrees/` are orphans (no admin folder). Only `nimble-umber-marten-1ozm` holds work that is not on `dev` or on a branch (116 files; equal to the app's snapshot ref, now pinned by the branch `rescue/nimble-umber-marten-1ozm`); 14 folders (9.77 GiB) hold nothing of their own. Removing them is the owner's act; what removed the admin folders is not established (item 151).
- **Decided by the owner on 2026-11-30, after release 1044** (through the supervisor): "Worker reads it" (a one-time read of the host-git log category through `host_exec`), "Pin it, recover the doc", "Sweeper skips them, now", "Read-only inventory", "Fix now, stronger form".
- **2026-12-01 to 2026-12-02 (reports `h3-orphan-removal.md`, `h3-alert-followup.md`, `h3-1b-facts-plan.md`, `h3-1b-fx-mac.md`, `h3-1b-fx-linux.md` and `h3-1b-fx-result.md` in the notes folder; plan document: section 9, H3-D249 to H3-D258 and "Landing 1b facts step", items 154 to 165).**
  - **The log check (octopus, release 1045, read-only):** the alert cause of 1044 is gone: no `clean` refusal repeated in 22 minutes of the running app; the sweeper's 19 skip lines were all in the first sweep. Caveats: one `clean` refusal at the very first sweep (source not determined) and `rev-parse` refusals every ten minutes or so before the folders were removed (caller not identified).
  - **The removal of 14 orphan chat folders** (9.77 GiB; each checked again immediately before its removal: no modified, missing or untracked file apart from build output; `Package.resolved` of one saved and verified equal); every branch of the removed chats still exists at its old tip; `nimble-umber-marten-1ozm` stays, pinned by `rescue/nimble-umber-marten-1ozm`.
  - **The follow-up on the banner:** any refused git call in a chat folder (any verb, any caller) posts the repository banner once per folder per ten minutes; with one orphan left, no refusal showed in the three minutes after the removal. Three minutes are not proof, and other projects' orphans on this Mac are not covered.
  - **The facts step ran** (three workers and an adversarial check; no product code): F1 to F6 YES, F7 pending, F8 to F20 answered; design changes C1 to C6; five measured losses; the admin-folder facts F15 to F18; F20 settled (the base's `clean` emptied a gitless chat folder completely). Three corrections of the check to the first reports are in the plan document.
- **Decided by the owner on 2026-12-01** (through the supervisor): "Worker checks the log"; "Worker removes the 14 empty"; "App-side, in landing 1b" (protection against lost admin folders, now specified by O5 and O6 below); "Start the facts step"; for its preparation "Worker + my short drill", credential setups ssh with the macOS agent or a key file, ssh through 1Password's agent and the macOS keychain helper, signing with 1Password's `op-ssh-sign` or an ssh key file, no Git Credential Manager and no gpg, all four Mac extras allowed, the drill on octopus only, and "Yes, scratch repos only".
- **Decided by the owner on 2026-12-02** (through the supervisor; with the facts result; each is a decision of the plan document, H3-D250 to H3-D257).
  1. **O1 "I'll run the drill; start the pin":** the origin pin (W3) starts now; the sandbox work (W1, W2) waits for the drill's result.
  2. **O2 "Accept reading + self-test":** the Release channel's sandbox start is accepted from the packaging script plus W1's start-up self-test.
  3. **O3 "Refuse git writes, say why":** when the sandbox cannot be used for a project (the tool fails to start, or the project is on a case-sensitive volume) the app refuses host git writes for that project with the plan's existing text for this case; reads keep working.
  4. **O4 "Accept all five":** five measured losses inside the sandbox: a credential helper that stores to a file outside the project cannot save; an object in an alternate outside the project is copied locally with a noisy line; a push to a local path outside the project is refused; no upstream is written into the repository for chat branches; `branch -D` prints a harmless config-lock line.
  5. **O5 "Image config + locked":** `gc.worktreePruneExpire=never`, `maintenance.auto=false` and `gc.auto=0` in the agent image's git config (written by the seed script next to `safe.directory`), and a `locked` marker on each live chat's admin folder, which the app removes before its own cleanup (about 1.25 days).
  6. **O6 "Re-register automatically":** when every condition of F18's checklist holds, the app takes a snapshot ref and re-registers the chat; otherwise it reports plainly in that chat, not as a repository-wide alert.
  7. **O7 "Decide at the Linux step":** Landlock (the build container's kernel has none).
  8. **O8 "Build the helper now":** the pre-compiled profile helper is part of the Mac step from the start (about 1 day more), because the measured spawn cost (+9.4 to +9.9 ms) leaves 0.1 to 0.6 ms on the 10 ms budget.
- **Still waiting for the owner, updated 2026-12-02** (added to the list below; item 5 below, "build and install again", is done).
  1. **The owner's drill (fact F7): DONE on 2026-12-04** (run through the host shell on his order; see the entry of 2026-12-04 below; W1 and W2 may start). What remains unmeasured, optional: one run of the corrected script in his own Terminal, about 5 minutes, `bash /Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/h3-1b-owner-drill-2.sh` (his normal ssh with the approvals pressed in time; an https call to a repository whose password is in his keychain). W1/W2's own acceptance test covers the same ground otherwise.
  2. **The same check on atlas** (the 1045 log and the count of orphan folders; nothing was measured there).
  3. **What to do with `nimble-umber-marten-1ozm`** (the one remaining orphan; its work is pinned by `rescue/nimble-umber-marten-1ozm`).
  4. **The wording for a missing admin folder** (item 150), which replaces text M3's `git worktree repair` advice.
  The older entries stay: the push of `dev`, the drills by hand, the CI home of the static build.
- **2026-12-02: the origin pin (landing 1b, W3; reports `h3-1b-w3-plan.md`, `h3-pin-w3a.md`, `h3-pin-w3b.md`, `h3-pin-review-sec.md`, `h3-pin-review-flow.md`, `h3-pin-w3f.md`, `h3-pin-review-2.md`, `h3-pin-w3f2.md`, `h3-pin-review-3.md`, `h3-pin-w3v1.md`, `h3-pin-w3v2.md`, `h3-pin-doc.md`; the decisions, texts and limits are in the host git plan: H3-D259 to H3-D269, texts M100 to M116, the subsection "Origin pin round (2026-12-02)" with limit items 166 to 188).** *What it is:* Nucleic's own pushes, fetches, pull-request pushes and Git LFS transfers for a project inside an agent-writable root go only to one address the user confirmed; the repository's own settings never decide where they go (an agent can write them, and four plain-git controls showed each redirect). The profile carries no repository `remote.*`, `branch.<b>.remote|merge|pushremote`, `remote.pushdefault`, `lfs.url`, `lfs.pushurl` or `extensions.partialclone` value for such a project; the runner refuses a caller's `remote.*`, a by-name network call, `push -u` and `remote update`; the pin is a row of a new table (migration `v58-project-remote-pin`), never in the repository, never synced. 52 files, +7,413 and -168 at the second verified snapshot (53 files, +7,684 and -172 at the final tree); nothing under `hydrangea/` changed and no public declaration of the package changed. *Built and checked:* two writers, four adversarial review passes (the first with two reviewers, the fourth a light one on the third fix; they found, among others, an LFS push server stored unseen, a partial-clone address an agent could name, and an adoption path that could turn an agent-written `origin` into a pin), two fix rounds, a third small one (`h3-pin-fixed3`); whole app suite 6,732 tests in 698 suites with 0 failures at `h3-pin-fixed`, 6,747 tests in 700 suites with one environmental failure (`aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`, passes alone, unrelated code) at `h3-pin-fixed2`; Linux compile of `NucleicCore` ok at both; the third fix, on the final tree: the pin suites 96 tests in 14 suites passed, the seven existing groups passed (725, 520, 755, 388, 588, 314 and 305 tests), the trace suite that flaked once passed three times alone, six proof rows fail as required, and the runner product `nucleicd` built on Linux from it; **the whole app suite and the Linux compile of `NucleicCore` did NOT run on the final tree** (they ran on the snapshot before the last five-file fix), which is item 189. **No worker ran the user interface** (no GUI in the build container). *Decided by the owner, 2026-12-02 (through the supervisor):* the pin's four design questions, "Ask once with a sheet" (a project with no pin is asked once: a sheet for a manual action, a banner for an automatic one), "Never store the secret" (no password in the pin; token-shaped user names dropped), "Card edits only the pin" (the Remotes card of a governed project shows and changes the pin, not the repository's remotes), "Sender's own pin" (a project cloned from a peer gets the sender's own confirmed address; a sender with none gives an error); and, after the third review, "Tighten + document" (a headless runner's adoption of a sent address is also skipped when another seed or project has a folder name in the same family; the remaining single-project case is a stated limit, item 180). Also accepted: no upstream written into the repository for chat branches, a push to a local path outside the project refused, the base branch of a chat made without tracking, a governed partial clone without a pin unable to fetch missing objects until an address is confirmed, Publish to GitHub not offered once a pin exists, and an unpinned project's pushes held back on a runner with only a log line. *Still waiting for the owner:* (1) **the credential drill (fact F7), NOT run yet:** `bash /Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/h3-1b-owner-drill.sh` on octopus, 20 to 30 minutes; W1 and W2 wait for it. (2) **The eight hand-check steps for the pin's sheet and card, after the next build** (nobody has seen them on screen): (a) Settings, Remotes of an unpinned sandboxed project, "Confirm Address…": the sheet must appear on top of Settings and stay (if it flashes and vanishes, the Settings sheet's `onDisappear` dropped the request), the field holding the repository's `origin` address that the line "The project's git settings name: **host** …" describes, then "Use This Address" closes it, the card shows the pin row and Publish to GitHub is gone; (b) the same, but close Settings within a second of the click and reopen it: no sheet may pop up by itself; (c) a pinned project whose card shows "Git LFS: …": Change… shows "Keep the Git LFS server stored for this project (…)" ticked, Return keeps it and the card still shows the line; (d) the same project with `.lfsconfig` naming the same server: Change… shows the file's checkbox ticked and no keep control; unticking it and pressing Return removes the "Git LFS: …" row; (e) a pinned project without an LFS address whose `.lfsconfig` names a folder (`lfs.url = /tmp/x`): the card shows M115 ("…names a Git LFS server that Nucleic can't use…") and not "Choose Change…", and Change… shows no checkbox; (f) an unpinned autoship project: let a turn end (the amber strip), then Publish to GitHub from Settings: the strip row disappears and the chat branch is pushed to the new repository without another turn; (g) type `https://github.com%2eevil.invalid/o/r.git` into the sheet: Return is refused with M114 ("Write the host plainly…"); (h) with a runner: restart `nucleicd` with an unpinned project from before the update: its log shows `hostgit.pin.adopt-skipped project=<hash> why=…` or `hostgit.pin.adopted-sent` and no second clone of that project. (3) **The release note for runner operators:** "A runner (`nucleicd`) that holds two projects from different repositories with the same name (for example `widgets` and `widgets-2`) from before this update gives neither of them a pin, logs `hostgit.pin.adopt-skipped project=<hash> why=same-name-family` for each, and holds back their pushes. To make them pushable again, remove those projects from the runner and seed or clone each repository afresh (a fresh clone is pinned to its address at clone time); there is no way to confirm a runner project's address from a Mac or phone in this release." An older runner project that stays without a pin for any other skip reason is made pushable the same way. Write each repository once in the seed list (item 190); items 180 and 190. (4) The owner's choices in items 167, 168, 169, 173 and 179. The older entries stay.
- **2026-12-03: the whole suite on the committed pin, and the lease trace race (reports `h3-trace-flake.md`, `h3-trace-fix.md` and `h3-trace-close.md` in the notes folder; host git plan items 186 and 189, corrected).**
  - **The whole app suite on the committed pin** (`9bc519a45`): 6,753 tests in 700 suites and 136 XCTest tests; one failure, `aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`, the race below. The whole suite has not been repeated after its fix.
  - **The race:** `LeaseGuestTraceTap.deliver` (package `hydrangea`) read a guest's environment, called the lease feed, and after an accepted call marked the lease as announced; an environment ingested while that call was in flight was marked as sent and never delivered (in the test, a leased VM's `es:absent` environment; in production a changed environment of a leased VM could be dropped). It is older than the pin and unrelated to it: it failed 4 of 6 runs of the neighbouring suites with no pin suite loaded, and a loop of the scenario lost the environment 39 times in 3,000 with or without the pin suites in front.
  - **Decided by the owner** (through the supervisor): "Fix now in this chat".
  - **The fix, commit `405a81dda`:** the lease is announced only when the environment that went out is still the current one; no declaration of the package changed. Two tests added (a deterministic regression test and a control). Results: the package's `HydrangeaWorkspacesTests`, 322 tests in 48 suites, green on macOS and on Linux; `LeaseGuestTraceTests` 14 of 14, with the old line restored the regression test fails with 3 issues; the app's trace suite passes; the neighbourhood run 6 of 6 (4 of 6 failed before); the loop 0 lost in 10,000 iterations (39 of 3,000 before). An adversarial review found it right and complete.
  - **Left open (minor, judged unreachable):** the announce is not conditioned on the lease still being hosted under that name, so if a lease adopts the guest during the feed call a stale id of the old lease can enter the announced set; it matters only if that old lease were hosted again, which does not happen.
- **2026-12-04: the owner's credential drill (fact F7) was run, and the facts step's verdict is final: GO WITH CHANGES** (reports `h3-1b-drill-result.md`, `h3-1b-fx-result.md` in the notes folder; host git plan: decision H3-D270, the F7 line of the facts table, the note under limits item 165).
  - **The order:** "Run the drill yourself, you have host cli access if needed", then "Yes, I'm at octopus: start" (he approved the 1Password prompts at the Mac) and "Same repo over https". A one-time lifting, for this run, of his rule that fact runs never use his real credentials; the script made read-only `git ls-remote` calls and signed commits in a scratch repository only; no secret is in any log. It was run through the host shell with the answers on standard input, so a key file's passphrase and an unknown host key could not be asked (he has no key file; his host was already known).
  - **Result:** ssh through 1Password's agent (his config, the `cloudflared` proxy) works under the sandbox profile (plain 0, sandboxed 0, 37 and 37 lines); signing through `op-ssh-sign` works (0 and 0, both signed); signing with a key file works (throwaway key); the keychain helper's read works for github.com. **Not measured:** his normal ssh (plain and sandboxed both failed the same way: the proxy worked and the 1Password agent did not sign, a prompt not approved in time, not provable) and an https call to his own host (no password saved there). No difference between a plain and a sandboxed call anywhere; no write outside the project and no extra read was needed; no extra days (no signing fallback, no second `known_hosts`; first contact was not exercised).
  - **Found on the way:** the drill script quoted the 1Password socket path wrongly (it holds a space), so a corrected copy was made (`h3-1b-owner-drill-2.sh`, the reviewed script untouched); the host shell carries the app's own `GIT_SSH_COMMAND` and `GIT_CONFIG_*`, which is why the first two runs of his normal ssh tested the app's pinned command; and `log show` returns no Sandbox line for a `sandbox-exec` profile denial on macOS 27.2, so no denial could be listed and W1 must read `Operation not permitted` from stderr.
  - **Consequence:** W1 and W2 may start; the +0.75 day of the design changes C1 to C6 stands. The two named residuals close with W1/W2's own acceptance test or one run of the corrected script in his own Terminal.
- **2026-12-05: the landing of 2026-12-04, the launch banner's cause and fix, and the sandbox step's plan** (reports `h3-launch-alert.md`, `h3-sweep-hotfix.md`, `h3-sweep-hotfix-close.md` and `h3-1b-step2-plan.md` in the notes folder; host git plan: decision H3-D271 and the note of 2026-12-05 under limits item 163).
  - **The landing of 2026-12-04:** `7fd460161f` on `dev` carries the origin pin, the lease trace fix and their documents; release 0.10.26 (1046) is the first release with the pin. It had not landed for two days because the supervisor's turns ended with a background watch armed, which the app shows as "Monitoring…" and does not land. A small defect was noted on the way: Stop on such a chat does not land it either.
  - **The launch banner:** the owner's report "I am still seeing the git errors on Nucleic launch" was the banner "Nucleic stopped running git in this repository" (M3), raised once at each launch (releases 1045 and 1046) by the artifact sweeper's first pass, which ran `git clean` in chat folders inside the Control folder before the app had published its project list to the host-git trust; a healthy folder was then refused as `pointer-mismatch`. The origin pin and the remaining orphan chat folder were ruled out. **The fix, commit `0b4ac5671e`:** the sweeper returns until the list is published and logs once that it deferred; the hardening's rules, reasons and texts are unchanged. Proof row P1 reproduces the launch refusal with the guard removed; the sweeper suite, the worktree, resolver and origin-pin suites, debug builds on macOS and Linux, and a release build of `NucleicCore` on macOS are green. It is live after the next release.
  - **The pin on octopus:** the owner confirmed this project's address in the pin's sheet on 2026-12-04 (the log's `pin.saved … source=confirmed`); atlas has no pin for it until he does the same there.
  - **The sandbox step's plan** (`h3-1b-step2-plan.md`): five rounds in the order SB1, SB2, SB4, SB3, SB5 (SB1 the confinement core and the helper; SB2 classes, call sites and the race harness, with the owner's acceptance test; SB4 admin folders, which also takes the rule that a background caller's refusal does not raise the repository-wide banner; SB3 the package on Darwin and the switch on by default; SB5 polish). The owner's three answers of 2026-12-05: one hidden app-wide switch; a message plus a banner row; the project is unavailable when the helper fails. **Round SB1 has NOT started.**
- **2026-12-05 (later): release 1047, the two remaining launch notices and their fix** (reports `h3-launch-alert-2.md`, `h3-notices-round.md` and `h3-notices-close.md` in the notes folder; host git plan: decision H3-D272 and the second note of 2026-12-05 under limits item 163).
  - **Release 1047 (0.10.27)** was cut on `dev` (the main checkout was left on `dev` by the landing of 2026-12-04, and the release scripts do not check the branch); `canary` is still at 1046. To put it right, from the main checkout with a clean tree, the owner runs `git switch canary && git merge dev` (then pushes as usual).
  - **The sweeper hot fix works in 1047**, confirmed from the log: the sweeper deferred itself at launch, its first real pass a minute later ran without any `clean` refusal, and no refusal came back after the ten-minute window.
  - **The two remaining notices:** the "stopped running git" banner about 9 s after launch came from the launch-time lock rebuild running `git diff` in chats whose folder is gone (three removed on 2026-12-01 and one orphan), and the hooks notice about a minute after launch came from the first profile build of this repository, which sets `core.hooksPath`. **The fix, commit `75887d94d4`:** a refusal raised by a background caller (seven entry points) is logged and listed, not shown as a bubble; the lock rebuild skips dead chat folders without running git; the last 20 git notices can be read again (an amber "N git notices" strip and a list); the hooks notice is told once per repository and hooks setting. No hardening rule, reason or text changed. Reviewed (no HIGH finding; one MEDIUM follow-up: always show the quarantine notice M5 as a bubble), and release builds of `NucleicCore` and `NucleicApp` passed on macOS.
  - **Nucleic restarted during the round** (about 09:27 UTC): nothing was running at the cut, nothing was lost and nothing landed half-done; the round was checked against its snapshot and finished.
  - **For the owner:** archive the four dead chats (`sleek-slate-lemur-scgl`, `brisk-slate-viper-xkhp`, `zesty-opal-badger-hryj`, `nimble-umber-marten-1ozm`). Hand checks with the new build: (1) launch: no red "stopped running git" bubble; (2) about a minute in, no hooks bubble (on the first launch only, an amber "1 git notice" strip may appear); (3) "Show" lists it as "background check", and "Done" closes the list and removes the strip; (4) relaunch: no hooks notice again; (5) after a red bubble of your own action, the list holds it as "your action". Note: the app's own commits do not run the repository's pre-commit hook (the hardening never runs hooks); your own git still does.
- **2026-12-08: the architecture handoff scheduled as Track O; OD-9 and the order of the host git track; the sandbox step built in the shared module; the release check; the disk** (plans `opt-intake-plan.md` and `opt-2.6-plan.md` in the notes folder; host git plan: decisions H3-D273 to H3-D277; the tracker section 'Track O').
  - **The handoff** (`HYDRANGEA_ARCHITECTURE_OPTIMIZATION_HANDOFF.md`) was read against `dev` at `387602c2c`: all 31 packages are OPEN, and the 265,723-line removal of the day was a test diet (14,257 tests down to 3,319), not the F6 break-out. The owner: "You are the long-running orchestrator in question", and "macOS VMs are now acceptable, update rules" (the earlier no-VM rule of this job is lifted). The other decisions of the day are in the Track O section.
  - **OD-9 and the order.** "Approve, plan it first", then "Approve as proposed": a new leaf target `HydrangeaHostSafety` in the hydrangea package, one SPI group `@_spi(HostSafety)`, an approved-list file and a build check; 37 declarations and 36 type names approved, each round's members shown to the owner first (H3-D274). The order: "Sandbox in shared module, now" (H3-D273): the confinement core of the sandbox step is built once, directly in the shared module, beside Phase 0, in the rounds U0, U1, SB1, SB2, SB4, SB3, SB5, then U2 to U8 beside and after H2. The three environment keys of the earlier sandbox plan (`h3-1b-step2-plan.md`) are never created; `HYDRANGEA_HOSTGIT_PROFILE_ROOT` ends in round U4. Design B stands; a 2-day study of the stronger form follows H2 (H3-D276). **Round U0 and SB1's facts run have NOT started.**
  - **The release check.** Release 1053 is confirmed from the log on octopus to contain the notices fix (`75887d94d4`, H3-D272); the launch banners are gone as far as the log can show.
  - **The disk.** The build Mac has 21 GiB of free disk; a read-only size survey is running; no Phase 0 build starts before space is found.
- **Still waiting for the owner.** *How landing works:* the app lands the session's branch on local `dev` by itself each time a turn completes, after an automatic commit that takes everything in the worktree, so nothing unverified is left in the worktree at the end of a turn and `dev` is checked at the start of the next one. It has done so three times (`206e5cfa77`, `9f9694b63f`, `226710f7ef`); the two fixtures are on `dev` since the third, and no Integrate press is needed. The index round, committed on the branch as `87a4f8b747`, reaches `dev` with the next landing (**updated 2026-11-30**: the two open design items of 2026-11-29, the landing step and the app's own step-boundary test, are decided and built, see the decided list above; they are no longer waiting).
  1. **REBUILD AND RELAUNCH THE APP (first: nothing of the index round is live before that).** The running app is an older build: it still runs `git write-tree` on every work tree's real index and still applies the old landing rule (it removes a committed file with an excluded name, and ships a credential name in capitals). Until then, a file meant to land must not have an excluded name (for example `.log`).
  2. **The push of `dev`** (local `dev` is ahead of `origin/dev`; nothing is pushed).
  3. **The owner's drills by hand** (the list is under "What was NOT run" above): none has been run.
  4. **The CI home of the static build:** manual for now, by the owner's answer of 2026-11-26; the CI port is a later task, and the GitHub workflow that built it no longer runs.
  5. **Build and install again (added 2026-11-30, after release 1044):** the owner rebuilds and installs once more for the second alert to stop; until then it returns at each launch and each minute on both Macs (octopus and atlas).
  6. **"Acknowledge" on the recovery row** of the 2026-11-08 record (the stash is pinned by `rescue/gop-476d9ccb` and the document is recovered).
  7. **What to do with the 15 orphan folders** (removal is the owner's act; only `nimble-umber-marten-1ozm` holds unique work, pinned by `rescue/nimble-umber-marten-1ozm`).
  8. **Whether to apply one of the options against losing admin folders** (item 151 of the host git plan; none applied; the cause is not established).
  9. **The same check on atlas** (the command is in `h3-incident-2.md`): how many chat folders there lack an admin folder.
  The entries already waiting (the push of `dev`, the drills, the CI home) stay.
- **Next (updated 2026-11-30):** the owner rebuilds and relaunches the app (the index round is done and committed; nothing of it is live before the rebuild), then landing 1b's facts step (2.5 days, a go/no-go gate; design B, in steps), **not started**, with the follow-ups folded in: this round's deferred items join the list (items 113 to 144 of the host git plan's section 9 that name a taker: among them the follower's own `write-tree`, the plan's options 3, 4 and 5, the missing diagnostic when a capture throws, and the review's low findings IR1-3, IR1-6, IR2-3, IR2-7, IR3-5, IR3-7, IR4-2 to IR4-6 and the redundant condition N-09). After it, if it is a go, the Mac part with the origin pin (about 23 days) before H2; then the order the owner set: H2, landing 2 with the rest of H1, the approval sheet, T5a, V4, the proxy-secret wave with E4, T5b; Linux and the smaller items of 1b come after H2.
  Correction 2026-12-02: stale. The facts step is DONE (2026-12-02), the index round and the release 0.10.25 (1045) are done, and the origin pin (W3) is DONE (see "2026-12-02: the origin pin (landing 1b, W3)" above); the next step is the owner's credential drill (fact F7, not run yet), then W1, W2, W4, W7 and the rest of the Mac part before H2. "Not started" no longer holds.
- **Where things are.** Refs: `refs/nucleic-recovery/h3-final-source` (`6abe5ca6e3`), `h3-int-final-built` (`ee0e062bea`), `h3-sdk-r10-verified` (`8f03c0bd5d`). Reports: `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/` (`h3-final-prep.md`, `h3-final-proof-A.md`, `h3-final-proof-B.md`, `h3-final-suite.md`, `h3-final-freeze.md`, `h3-final-linux.md`, `h3-sdk-int-r10-mac2.md`, `h3-sdk-r10-closure-audit.md`, `h3-1b-comparison.md`, `h3-final-record.md`).

---

## Order and milestones

```
F1 ─┬─ F2 (cutover) ──┬─ A1→A2→A3 [+V3 → vault E1], A4→A5 ──┬─ B2 ── B6/B7 ── B10
    ├─ F3, F4, F5     │   B1 ── B3                          │   B4 ──┘
    └─ C2 (in app)    │   B5 ───────────────────────────────┘
                      │   B9 W4 drill, 1036 soak [+T0, V0];  rest of B9 W3 [+V7]
                      ├─ C1 → C3 [A5 DNS wiring +vault E4, gateway G3's trace part] → C4 → C5 [+V5 → V6];  recipe 21 base build [+V5b];  C6 research in parallel
                      └─ D1 open items [+O: Phase 0 waves A-C now (L1 before the owner's two-Mac drills); Phase 1 after L3 with OPT-1.4 after H3 SB3; Phase 2 items before V4 (OD-5/OD-6), G1 (OD-4) and Stage 2 (OD-7); host git: U0, U1, SB1, SB2, SB4, SB3, SB5 in the shared module beside Phase 0, then U2 to U8 beside and after H2 (2026-12-08)] [+T1 → T2 → T3 [+G0];  T8 after T1 [+G1]] → D2 [+vault E1 → hardening H (the H line below) → T5a → V4 → (proxy-secret wave, E4: placed by the supervisor) → T5b with gateway G4's Mac half, G4, T7 (= D2 runner); order of 2026-11-15]
                            → D2 acceptance with C5's VM lease (M4, M5) [+T9, V8];  D3 when needed (Phase 12 → B8)
                            D2 + T1-T3 → T10 … T14 in the conversion's owner-step tail [+G5, G6, G9 parts] → T15 after the conversion [+G7, G8, G9]
                                    E-a with B1, E-b with B8;  E1–E4 last
S:  S5 presence follow-up [+V1] → S1 mcp-secret-bundle [+V2 after T2, T6 → G2 after T3];  S2/S3 follow-ups [+T4 → G3];  S3 held UI [+V7]
G:  G0 → G1 → G2 → G3 (M-G1) → G4 → G5 → G6 (M-G2);  G7 (M-G3);  G8 (M-G4);  G9 at each milestone
H:  H1-0 (built) → R1 (built) → H3 landing 1 with option R (before H2; owner, 2026-11-16, sixth set; MERGED INTO `dev` 2026-11-24, not closed; round 6i to 6l + package round 10 built and verified 2026-11-26, committed on the session branch as `23408b4440` and `41be963ada`, landed on LOCAL `dev` by the app itself, as `206e5cfa77` on 2026-11-26, `9f9694b63f` on 2026-11-29 and `226710f7ef` on 2026-11-30, not pushed; the two step-boundary fixtures are on `dev` since the third) → small index round (owner, 2026-11-29: before 1b; BUILT, verified and committed on the session branch as `87a4f8b747` on 2026-11-30 with the landing rule and the test repair; reaches `dev` with the next landing; the owner must rebuild and relaunch the app for it to take effect) → landing 1b (design B in steps, owner 2026-11-27: facts step first, then the Mac part with the origin pin, not started) → H2 landing 1 → H2 landing 2 → H3 landing 2 + rest of H1 → H1b → H3-1 → T5a
[+X]: Track T, V or G wave X rides with that item (T 126 + V 75 + G 74.5 + vault E1 and E4 11.5, with 3 counted once with D2: on 2026-11-15, second set, the owner accepted T5 at 23.25 against 9.5 with T7 at 11.5 against 10, V4 at 15 against 3 and E1 at 5.5 against 2, and G4 shrank by about 3, so T was 110.75, V 63, G 77.5 and E1 and E4 8 until then; earlier on 2026-11-15 the owner accepted T4 at about 9.75 against 4, V3 at 16 against 6 and G-W12's about 7 more, so T was 101.5, V 52 and G 74 until then; dates not recomputed; T was 96 before the T3 breakdown and G was 61 before the G0 spike, both on 2026-11-11, G was 69.5 after the spike and became 74 on the owner's decisions of 2026-11-12, and V was 49 before 2026-11-10; see each track's Placement). G-W9's 1.5 (gateway plan section 6.9) would add to G if it is approved as specified; not in the total.
Optional, not in the total: vault E2 with Open question 8, vault E3 with the S5 follow-up;  V9 (6) after V8.
```

| Milestone | Proves (video beat) | Status |
|---|---|---|
| M0 | Cutover done, repo consolidated, spikes answered | todo |
| M1 | Mid-turn step-boundary move between two Macs (send) | todo |
| M2 | Lid close → evacuation; host death → automatic takeover with a warm standby, sub-second on LAN (hook, heal) | todo |
| M3 | Every action traced shell → kernel on macOS, Linux and Windows hosts (layers, closing) | todo |
| M4 | `hydrangead` on a rented Linux VM runs agents with no Nucleic process (boundary) | todo |
| M5 | A laptop agent's macOS VM leased from the desktop (sandbox) | todo |
| M6 | Scale and region outage (scale, outage) | todo |

*2026-10-30, M0:* its conditions are met except F4's owner-run two-Mac measurements (F2 and F3 are
done). *2026-10-30, M1:* B2 is code-complete behind its flags, pending a real-CLI two-Mac end-to-end.

**Completion estimate (2026-10-30 baseline, revised 2026-11-01).** The 2026-10-30 estimate put the remaining
engineering at about 104 eng-days excluding M6 (89 for items plus 15 for post-acceptance fix-ups; sizes
S=2, M=5, L=10, XL=20 scaled by open sub-items, A6 at its own 6 d), plus about 30 for M6. It assumed 6
eng-days per calendar day with a 30% incident allowance, which put engineering for every milestone done
by about 2026-11-15; owner steps set the dates, with the conversion (excluding M6) expected 2026-11-25
(best 2026-11-18). B9 (21 eng-days) and Track S (36) add 57, so the remaining total is 104 + 21 + 36 =
**161 eng-days excluding M6** (191 with M6). At the same 6 eng-days per day, engineering is done
about 2026-11-26 (161 / 6 = 26.8 days, against 104 / 6 = 17.3 days for 2026-11-15), and the expected
conversion moves by the added 57 / 6 = 9.5 days: **2026-11-25 + 9.5 days = about 2026-12-05** (best
2026-11-18 + 9.5 days = about 2026-11-27). The estimate is measured from the 2026-10-30 baseline, and it
has not been re-sampled against the throughput since. B9 and S add no owner-side hardware steps beyond the
existing list, except the Metal toolchain on octopus (already a critical-path owner step), which B9 W4
needs for Darwin acceptance.

*Revised 2026-11-09 (Tracks T and V interleaved; replaces the 2026-11-08 before-or-after variants).* The
owner asked on 2026-11-09 that Tracks T and V be inserted where they align with existing work instead of
waiting for everything else. Each wave now rides with an existing item (the diagram above, and the
Placement paragraphs of Tracks T and V), so there is one estimate. Track T (96 eng-days) and Track V's core
(52; 49 until the owner approved the V0-driven 52 on 2026-11-10, see the dated note below) add 148, less 3 counted once with D2: T7 (10) closes the dispatch runner gap of D2's runner switch,
which the baseline holds as half of D2's M (2.5 of 5), and T0's first Darwin launchd run is D2's launchd
item (0.5). D2 keeps the other 2 for the store migration, the apt publish and `amd64`, the real systemd run
and the removal of `control.legacyV0`. No other wave overlaps a sized item: V1 also closes Track S S5's
presence-only follow-up, which the baseline never sized, and V8's computer-use relay (3) stays counted
because C5's computer-use phase is not scheduled before V8. The remaining total is 161 + 148 - 3 =
**306 eng-days excluding M6** (336 with M6).
- Before the conversion: Stage 1 (52) and Track V's core (52) ride items on the way to M4 and M5, adding
  52 + 52 - 3 = 101 eng-days. Engineering before the conversion is 161 + 101 = 262 eng-days, done about
  2026-12-13 (262 / 6 = 43.7 days from 2026-10-30), and the conversion moves by 101 / 6 = 16.8 days:
  **2026-12-05 + 16.8 days = about 2026-12-22** (best 2026-11-27 + 16.8 days = about 2026-12-14).
- Stage 2 (44) overlaps the conversion's tail: it starts once D2 and T1-T3 are on dev, and T10-T14 (39)
  run in the nine owner-step days between 2026-12-13 and 2026-12-22 (39 / 6 = 6.5 days), with
  `nucleic.hydrangea.nodeHost` left at `inProcess` so the conversion's drills run on the in-process node.
  T15 (5) follows the conversion, since its canary soak with `daemon` on both Macs is judged against the
  converted build.
- **Completion (excluding M6): about 2026-12-23** (2026-12-22 + 5 / 6 = 0.8 days) plus T15's one canary
  soak. Best case: with the owner steps done by about 2026-12-14 there is no tail to fill, and Stage 2
  follows engineering from 2026-12-13 to about 2026-12-21 (44 / 6 = 7.3 days). Appending both tracks
  before the conversion would have put it at about 2026-12-30.

*Note, 2026-11-10 (second round):* the owner approved the vault core at 52 eng-days (V5 7, V5b 5, V6 4; it was 49). The sums
above are redone with 52: the added total 96 + 52 = 148 (was 145), the remaining total 306 (was 303; 336 with M6, was 333), the
before-conversion add 52 + 52 - 3 = 101 (was 98), engineering before the conversion 262 (was 259), and every date moves by about
half a day (3 / 6): the conversion about 2026-12-22 (was 2026-12-21), completion about 2026-12-23 (was 2026-12-22). Not re-sampled
against throughput.
Track V's optional V9 (6) and vault E1-E4 (17) would add 23, or 3.8 days, if taken; M6's 30 follow as
before. Not re-sampled against throughput. *(2026-11-11: vault E1 and E4 now count in the total; see the next note.)*

*Revised 2026-11-11 (Track G approved and interleaved).* The owner approved Track G on 2026-11-11 (decisions D1 and D2) and
placed its waves with existing items (the diagram above, and Track G's Placement). The sums are redone with the document's
own method (6 eng-days per calendar day, the dates above as the base, the conversion moving by the added pre-conversion
eng-days divided by 6) and with the figures this document holds after the 2026-11-10 revision, all of which were checked
before use: remaining total 306 (336 with M6), engineering before the conversion 262, conversion about 2026-12-22 (best
about 2026-12-14), completion about 2026-12-23, and an owner-step tail of 9 days (about 54 eng-days), of which T10 to T14
use 39. Not re-sampled against throughput, and the gateway's 61 is rough until G0.
- Added: Track G 61 + vault E1 2 + vault E4 6 = **69 eng-days**, so the remaining total is 306 + 69 =
  **375 eng-days excluding M6** (336 + 69 = 405 with M6). Nothing overlaps an existing sized item.
- Before the conversion: G0 3 + G1 7 + G2 7 + G3 5 + G4 9 = 31, plus E1 2 and E4 6 = 39 eng-days. Engineering before the
  conversion is 262 + 39 = **301 eng-days**, done about 2026-12-19 (301 / 6 = 50.2 days from 2026-10-30). The conversion
  moves by 39 / 6 = 6.5 days: **2026-12-22 + 6.5 days = about 2026-12-29** (best 2026-12-14 + 6.5 days = about 2026-12-21).
- The owner-step tail (9 days, about 54 eng-days) carries T10 to T14 (39), G5 5, G6 6 and the M-G1 and M-G2 drill parts of
  G9 (4): 39 + 5 + 6 + 4 = 54.
- After the conversion: T15 5 + G7 8 + G8 5 + the rest of G9 2 = 20 eng-days, or 3.3 days (20 / 6). **Completion
  (excluding M6): 2026-12-29 + 3.3 days = about 2027-01-01** (it was about 2026-12-23), plus T15's one canary soak. The
  best case is bound by engineering rather than owner steps: the 74 eng-days left after 2026-12-19 (T10 to T15 44, G5 5,
  G6 6, G7 8, G8 5, G9 6) take 12.3 days, which is also about 2027-01-01.
- For comparison, appending Track G and the two vault items after everything would leave the conversion at about
  2026-12-22 and put completion at 2026-12-22 + (5 + 69) / 6 = 12.3 days, about 2027-01-03.
- Check of the split: G0 to G4 31 + G5 5 + G6 6 + G7 8 + G8 5 + G9 (4 + 2) = 61.
- The optional remainder is V9 6 + vault E2 4 + vault E3 5 = 15 eng-days (2.5 days if taken), outside the total; M6's
  30 follow as before.

*Revised 2026-11-11 (after the G0 spike).* Wave G0 ran on 2026-11-11 and re-estimated Track G from 61 to 69.5 eng-days
(`docs/spikes/GATEWAY_G0_RESULTS.md`; G1 7 to 14, G2 7 to 8, G4 9 to 9.5; the others unchanged). The sums are redone with the
same method as the note above (6 eng-days per calendar day, the dates above as the base, the conversion moving by the
added pre-conversion eng-days divided by 6, dates rounded to the nearest day), starting from that note's figures: remaining
total 375 (405 with M6), engineering before the conversion 301, done about 2026-12-19, conversion about 2026-12-29 (best
about 2026-12-21), completion about 2027-01-01, an owner-step tail of 9 days (about 54 eng-days). Not re-sampled against
throughput, and the G0 estimates are scaled from the prototype's sizes, not measured.
- Added: Track G 69.5 + vault E1 2 + vault E4 6 = **77.5 eng-days** (it was 69), so the remaining total is 306 + 77.5 =
  **383.5 eng-days excluding M6** (336 + 77.5 = 413.5 with M6; it was 375 and 405).
- Before the conversion: G0 3 + G1 14 + G2 8 + G3 5 + G4 9.5 = 39.5, plus E1 2 and E4 6 = **47.5 eng-days** (it was 39).
  Engineering before the conversion is 262 + 47.5 = **309.5 eng-days** (it was 301), done about 2026-12-21 (309.5 / 6 = 51.6
  days from 2026-10-30; it was 50.2 days, 2026-12-19). The conversion moves by 47.5 / 6 = 7.9 days: **2026-12-22 + 7.9 days =
  about 2026-12-30** (best 2026-12-14 + 7.9 days = about 2026-12-22).
- The owner-step tail is unchanged (9 days, about 54 eng-days): T10 to T14 (39), G5 5, G6 6 and the M-G1 and M-G2 drill parts of
  G9 (4): 39 + 5 + 6 + 4 = 54.
- After the conversion: T15 5 + G7 8 + G8 5 + the rest of G9 2 = 20 eng-days, or 3.3 days (20 / 6), unchanged. **Completion
  (excluding M6): 2026-12-30 + 3.3 days = about 2027-01-02** (it was about 2027-01-01), plus T15's one canary soak. The best case
  is bound by engineering: the 74 eng-days left after 2026-12-21 (T10 to T15 44, G5 5, G6 6, G7 8, G8 5, G9 6) take 12.3 days,
  which is also about 2027-01-02 (309.5 + 74 = 383.5 eng-days, 383.5 / 6 = 63.9 days from 2026-10-30).
- Old and new dates side by side (excluding M6):

  | | Before G0 (note above) | After G0 |
  |---|---|---|
  | Track G | 61 | 69.5 |
  | Added with vault E1 and E4 | 69 | 77.5 |
  | Remaining total | 375 | 383.5 |
  | Before the conversion, eng-days | 39 | 47.5 |
  | Engineering before the conversion | 301, done about 2026-12-19 | 309.5, done about 2026-12-21 |
  | Conversion (best) | about 2026-12-29 (2026-12-21) | about 2026-12-30 (2026-12-22) |
  | Completion | about 2027-01-01 | about 2027-01-02 |

- For comparison, appending Track G and the two vault items after everything would leave the conversion at about
  2026-12-22 and put completion at 2026-12-22 + (5 + 77.5) / 6 = 13.8 days, about 2027-01-05 (it was about 2027-01-03).
- Check of the split: G0 to G4 39.5 + G5 5 + G6 6 + G7 8 + G8 5 + G9 (4 + 2) = 69.5.

*Revised 2026-11-11 (after the T3 work breakdown).* The T3 breakdown (tenancy plan section 7.1.4) raised T3 from 6 to about 11.5, so Track T is
about 101.5 eng-days (it was 96) and Stage 1 is about 57.5 (it was 52); Stage 2 stays 44 and Track G stays 69.5. The sums are redone with the
same method as the notes above (6 eng-days per calendar day, the dates above as the base, the conversion moving by the added pre-conversion
eng-days divided by 6, dates rounded to the nearest day) and no new assumption. Not re-sampled against throughput.
- Added: T 101.5 + V 52 = 153.5, less 3 counted once with D2 = 150.5 (it was 145). With Track G and vault E1 and E4 (77.5) the remaining total is
  161 + 150.5 + 77.5 = **389 eng-days excluding M6** (419 with M6; it was 383.5 and 413.5).
- Before the conversion: Stage 1 57.5 + V core 52 - 3 = 106.5 (it was 101); with G0 to G4 39.5 and E1 and E4 8 that is 154 (it was 148.5).
  Engineering before the conversion is 161 + 154 = **315 eng-days** (it was 309.5), done about 2026-12-22 (315 / 6 = 52.5 days from 2026-10-30).
  The conversion moves by 154 / 6 = 25.7 days from the 161-day base 2026-12-05 (best 2026-11-27): **about 2026-12-31** (it was 2026-12-30),
  best about 2026-12-23 (it was 2026-12-22).
- The owner-step tail is unchanged (9 days, about 54 eng-days: T10 to T14 39, G5 5, G6 6, M-G1 and M-G2 drill parts of G9 4), and still fits
  between engineering done (about 2026-12-22) and the conversion (about 2026-12-31).
- After the conversion: T15 5 + G7 8 + G8 5 + the rest of G9 2 = 20 eng-days, or 3.3 days, unchanged. **Completion (excluding M6): 2026-12-31 +
  3.3 days = about 2027-01-03** (it was about 2027-01-02), plus T15's one canary soak. The best case, bound by engineering, is 389 / 6 = 64.8
  days from 2026-10-30, also about 2027-01-03.
- If the seven proposed gateway wire items are approved as specified, Track G becomes 74 and the totals above grow by 4.5 eng-days (G2 8 to 9.5,
  G3 5 to 6.5, G7 8 to 9.5; of the 4.5, G2 and G3 carry 3 before the conversion and G7 1.5 after it). The dates are not recomputed for that
  case: it is a proposal, not approved.
- Old and new (excluding M6): Track T 96 to 101.5; Stage 1 52 to 57.5; remaining total 383.5 to 389; engineering before the conversion 309.5 to
  315, done about 2026-12-21 to 2026-12-22; conversion about 2026-12-30 to 2026-12-31 (best 2026-12-22 to 2026-12-23); completion about
  2027-01-02 to 2027-01-03.

*Revised 2026-11-12 (after the owner's gateway decisions).* The owner approved the stage-one gateway wire items and answered WQ1
to WQ4 (gateway plan decisions D10 to D14). The decided additions are now in the gateway plan's section 7, so Track G is **74
eng-days** (it was 69.5): G2 +1.5 (G-W5 0.5, G-W8 1), G7 +1.5 (the project checkout of a lent workspace, WQ2), and +1.5 for the
card proof (WQ3), which the specification puts in G4 and G5 without a split. G-W9's 1.5 (G3) is not decided and is not counted. The
sums are redone with the same method as the notes above (6 eng-days per calendar day, the dates above as the base, the conversion
moving by the added pre-conversion eng-days divided by 6, dates rounded to the nearest day), starting from the figures of the T3
note. This note replaces that note's last-but-one bullet about the seven proposed items. Not re-sampled against throughput, and the
gateway estimates are engineering estimates, not measured.
- Added: Track G 74 + vault E1 2 + vault E4 6 = **82 eng-days** (it was 77.5), so the remaining total is 161 + 150.5 + 82 = **393.5
  eng-days excluding M6** (423.5 with M6; it was 389 and 419).
- One figure rests on something the plan does not state: how WQ3's 1.5 splits between G4 (before the conversion) and G5 (in the
  owner-step tail). No split is assumed here. Calling x the days that fall in G4 (0 to 1.5), both ends are computed:
  - Before the conversion: G0 3 + G1 14 + G2 9.5 + G3 5 + G4 9.5 = 41, plus E1 2 and E4 6, plus x = 49 + x eng-days (it was 47.5);
    with Stage 1 57.5 and V's core 52 less 3, that is 106.5 + 49 + x = 155.5 + x (it was 154). Engineering before the conversion is
    161 + 155.5 + x = **316.5 + x** (it was 315), done 52.75 to 53 days after 2026-10-30: **about 2026-12-22** at both ends (unchanged).
  - The conversion moves by (155.5 + x) / 6 = 25.9 to 26.2 days from the 161-day base 2026-12-05 (best 2026-11-27): **about
    2026-12-31** at both ends (2026-12-30.9 to 2026-12-31.2; unchanged), best **about 2026-12-23** at both ends (unchanged).
  - The owner-step tail: T10 to T14 39 + G5 (5 + 1.5 - x) + G6 6 + the M-G1 and M-G2 drill parts of G9 4 = 55.5 - x, so 54 to 55.5
    eng-days (9 to 9.25 days; it was 54 and 9). At x = 0 the tail is about 0.1 day longer than the gap between engineering done and
    the conversion, which is inside the rounding of those dates; it is not treated as a change.
- After the conversion: T15 5 + G7 9.5 + G8 5 + the rest of G9 2 = 21.5 eng-days (it was 20), or 3.6 days (21.5 / 6; it was 3.3).
  **Completion (excluding M6): 2026-12-31 + 3.6 days = about 2027-01-04** (it was about 2027-01-03), plus T15's one canary soak. It does
  not depend on the split. The best case, bound by engineering, is 393.5 / 6 = 65.6 days from 2026-10-30, also about 2027-01-04.
- If G-W9 is approved as specified, G3 grows by 1.5 before the conversion: the remaining total is 395 (425 with M6) and the dates
  above round to the same days (conversion 2026-12-31, best 2026-12-23, completion 2027-01-04). That case is conditional and not
  in the figures above.
- Check of the split: G0 to G4 41 + G5 5 + G6 6 + G7 9.5 + G8 5 + G9 (4 + 2) = 72.5, plus WQ3's 1.5 = 74.
- Old and new (excluding M6): Track G 69.5 to 74; added with vault E1 and E4 77.5 to 82; remaining total 389 to 393.5; engineering
  before the conversion 315 to 316.5-318, done about 2026-12-22 (unchanged); conversion about 2026-12-31 (unchanged), best about
  2026-12-23 (unchanged); completion about 2027-01-03 to 2027-01-04.

*Revised 2026-11-15 (the owner accepted three sizes).* The owner accepted T4 at about 9.75 eng-days against 4, V3 at 16 against 6
(the vault core 52 to 63) and G-W12 at about 7 more (T5 +3.5, Track G +3.5), 'Accept; size at breakdown' (Decisions table, 'Sizes
accepted'). Only the sizes and the totals they change are updated here; nothing else is re-estimated, and each later wave is sized
when its breakdown is written. **The dates and the completion estimate are not recomputed; the estimate has not been re-sampled
against throughput since the 2026-10-30 baseline.**
- Old and new (eng-days, excluding M6): Track T 101.5 to 110.75 (T4 4 to 9.75, T5 6 to 9.5; Stage 1 57.5 to 66.75, Stage 2 44 as
  before); Track V's core 52 to 63 (V3 6 to 16, V5 7 to 7.5, V6 4 to 4.5); Track G 74 to 77.5 (G4 9.5 plus a share of 1.5 to 13, G5 5,
  G6 6 to 6.5, G7 9.5 to 10.5); added with vault E1 and E4 82 to 85.5; M-G2 about 22 to about 24.5.
- Remaining total: 161 + (110.75 + 63 - 3) + 85.5 = 161 + 170.75 + 85.5 = **417.25 excluding M6** (447.25 with M6; it was 393.5 and
  423.5; the 3 is still counted once with D2). With G-W9's 1.5 it would be 418.75 (448.75 with M6). The Order and milestones
  diagram above carries the new track figures.
- Not recomputed, and still the figures of the 2026-11-12 note: engineering before the conversion (316.5 plus the days of G4 that
  fall in it), the conversion and completion dates (about 2026-12-31 and 2027-01-04), the owner-step tail (54 to 55.5 eng-days) and
  the days after the conversion (21.5). With T4 and V3 landed and the added days in T5, G4, G6, G7 and V5 and V6, they would move;
  how much is for the next re-sampling.

*Revised 2026-11-15, second set (three breakdowns accepted at their sizes).* The owner's standing decision 'Accept; size at
breakdown' applies to the breakdowns of V4 (vault plan section 6.3.8), T5 (tenancy plan section 7.3.12) and E1 (vault plan section
4.1.12), all written the same day (Decisions table, 'Sizes accepted at breakdown'). Only the sizes and the totals they change are
updated; nothing else is re-estimated. **The dates and the completion estimate are not recomputed; the estimate has not been
re-sampled against throughput since the 2026-10-30 baseline.**
- Old and new (eng-days, excluding M6): Track T 110.75 to 126 (T5 9.5 to 23.25 as T5a 6.5 and T5b 16.75, +13.75; T7 10 to 11.5, +1.5;
  Stage 1 66.75 to 82, 66.75 + 13.75 + 1.5 = 82, and 3 + 5 + 7 + 11.5 + 9.75 + 23.25 + 5 + 11.5 + 3 + 3 = 82; Stage 2 44 as before;
  82 + 44 = 126). Track V's core 63 to 75 (V4 3 to 15, +12; 2 + 5 + 6 + 16 + 15 + 7.5 + 5 + 4.5 + 8 + 6 = 75). Track G 77.5 to 74.5
  (G4 13 to about 10, -3; 3 + 14 + 9.5 + 5 + 10 + 5 + 6.5 + 10.5 + 5 + 6 = 74.5). Vault E1 and E4 8 to 11.5 (E1 2 to 5.5, +3.5; E1 to
  E4 17 to 20.5). Added with vault E1 and E4 85.5 to 86 (74.5 + 11.5). M-G2 about 24.5 to about 21.5 (10 + 5 + 6.5).
- Remaining total: 161 + (126 + 75 - 3) + 86 = 161 + 198 + 86 = **445 excluding M6** (475 with M6; it was 417.25 and 447.25; the
  change is +15.25 in T, +12 in V, -3 in G and +3.5 in E1, 27.75 in all; the 3 is still counted once with D2). With G-W9's 1.5 it
  would be 446.5 (476.5 with M6). V4b (lease renewal, 4 to 5) is proposed and not added: with it the total would be 449 to 450.
  The proxy-secret wave, which carries the proxy's inbound authentication and, by the answer to E1-Q1, the daemon's model proxy (Part D,
  about 2.5), has no size in any total; it is sized at its breakdown. The Order and milestones diagram above carries the new track
  figures.
- Not recomputed, and still the figures of the 2026-11-12 note: engineering before the conversion (316.5 plus the days of G4 that
  fall in it), the conversion and completion dates (about 2026-12-31 and 2027-01-04), the owner-step tail (54 to 55.5 eng-days) and
  the days after the conversion (21.5). With T5a, V4, E1 and T5b ahead of the conversion and G4 shrunk by about 3, they would move;
  how much is for the next re-sampling.

*Revised 2026-11-16 (the hardening slices, Track H).* The session-directory and host git hardening work is new since the last totals: no
earlier total held any of it. The owner placed all of H1 ahead of tenancy T5a, vault V4 and tenancy T5b (Decisions table, 2026-11-15, third
set), so these days fall before the conversion. Only the sizes the plans give are added; nothing else is re-estimated. **The dates and the
completion estimate are not recomputed, and the estimate has not been re-sampled against throughput since the 2026-10-30 baseline.**
- Added (eng-days, excluding M6), **as recomputed later on 2026-11-16 after the two fact-finding steps and the owner's seventh set:** R1 2 (the plan's design figure; built) +
  H2 27.75 (landing 1 20.75 + landing 2 7.0) + H2-G0 1.0 (built) + H3 50.5 (landing 1 47.0 = 39.25 + 3.0 + 4.75, landing 2 1.0, H3-1 2.5; 47.0 + 1.0 + 2.5 = 50.5) + P1 2
  (about; written, in review) = 2 + 27.75 + 1.0 + 50.5 + 2 = **83.25**. H3 is counted here with H3-1; the host git plan's own figure for H3, 48.0, is landing 1 + landing 2
  and leaves H3-1 out. (Earlier the same day the figures were H3 38.75 and 67.75, then, with the owner's sixth-set answers, which added 0.5 and 2.5 = 3.0, H3 41.75 = 29.25 + 10.0 + 2.5
  and R1 2 + H2 27.0 + H3 41.75 = 70.75. The change from 70.75 to 83.25 is +12.5: H3 +8.75 (landing 1 +17.75, landing 2 -9.0), H2 +0.75, H2-G0 +1.0, P1 +2.0.)
- Remaining total: 445 + 83.25 = **528.25 excluding M6** (558.25 with M6; it was 445 and 475, then 515.75 and 545.75). With G-W9's 1.5 the first figure would be 529.75
  (559.75 with M6). V4b's 4 to 5 is still not added.
- **Not counted.** H1-0 (built; it was not sized in advance, so its days are not in any total). The rest of H1 (not broken down; the earlier
  estimate was 15 to 18, which would make the total 543.25 to 546.25 excluding M6; H3 landing 2 (now 1.0) is built together with it and no overlap
  between the two is assumed, because none is sized). H1b (not broken down; no figure). The proxy-secret wave (still no size of its own). P1 is counted at its diagnosis
  figure, not at a breakdown. Growth in review: the two plans say it themselves (H2's cites E1 at about twice its estimate), and H3's landing 1 has already grown from
  29.25 to 47.0 in its fact-finding step, so 47.0 is the figure after that step and not a floor either; its Apple-git drills are not run.
- The order inside the 83.25 is decided and **unchanged** (owner, 2026-11-16, sixth set; host git plan section 8.2): H1-0 (built), H3 landing 1 goes before H2,
  H3 landing 2 after H2 with the rest of H1, H3-1 after that, then T5a, V4, the proxy-secret wave with E4, and T5b. H2-G0 is built and goes ahead of H2; P1 is committed on its own
  when its review is done. The sizes above are the ones the owner's seventh set answered with (Decisions table). The Order and
  milestones diagram carries the H line.
- Not recomputed, and still the figures of the 2026-11-12 note: engineering before the conversion, the conversion and completion dates
  (about 2026-12-31 and 2027-01-04), the owner-step tail and the days after the conversion. At the document's 6 engineer-days per calendar day
  the 83.25 added days are about 13.9 calendar days (83.25 / 6 = 13.875; it was 11.8 for 70.75); because the hardening sits ahead of the conversion, the conversion and
  completion would move by about that much if applied. That is arithmetic, not a new date.
- Old and new (excluding M6): remaining total 445 to 528.25 (515.75 earlier on 2026-11-16); Track H sized 0 to 83.25 (70.75 earlier on 2026-11-16). **Superseded by the update below.**
- **Updated later on 2026-11-16 (the host git plan's second fact-finding step and the owner's eighth set; the figures above and in the bullets before this one are the earlier ones).**
  H3 landing 1 is 53.10 (44.85 writing, 3.25 freeze and integration, 5.0 review; it was 47.0), landing 2 stays 1.0 and H3-1 2.5, so H3 is 53.10 + 1.0 + 2.5 = **56.6** (the plan's own
  figure, 54.10, leaves H3-1 out; it was 50.5). H2 is unchanged (27.75, with H2-G0's 1.0 built outside it); R1 stays 2; P1 stays at about 2, a diagnosis figure, although it has had three fix
  rounds and now also holds the stop fix. Track H: 2 + 27.75 + 1.0 + 56.6 + 2 = 2 + 27.75 = 29.75; 29.75 + 1.0 = 30.75; 30.75 + 56.6 = 87.35; 87.35 + 2 = **89.35** (it was 83.25; the change is
  landing 1 +6.10, and 83.25 + 6.10 = 89.35). Remaining total: 445 + 89.35 = **534.35 excluding M6** (564.35 with M6; it was 528.25 and 558.25); with G-W9's 1.5 the first figure would be
  535.85 (565.85 with M6); V4b's 4 to 5 is still not added. Not counted, as before: H1-0 (built, not sized in advance), the rest of H1 (not broken down; with the earlier estimate of 15 to 18 the
  total would be 549.35 to 552.35 excluding M6), H1b (not broken down), the proxy-secret wave (no size of its own), and P1's growth beyond its diagnosis figure. 47.0 was not a floor and 53.10
  is not either: the five drills O27 to O31 and the earlier drills for Apple's git are not run. **The order of work is unchanged:** H3 landing 1 is next, after the presence fix (P1) is
  committed, because the freeze of declarations is dispatched from that commit and re-reads every edit region at it; then H2, then H3 landing 2 with the rest of H1, then H3-1, then T5a, V4, the
  proxy-secret wave with E4, and T5b. The dates are not recomputed; at 6 engineer-days per calendar day the 89.35 added days are about 14.9 calendar days (89.35 / 6 = 14.89; it was 13.9 for
  83.25), arithmetic and not a new date. Old and new (excluding M6): remaining total 445 to 534.35 (528.25 and 515.75 earlier on 2026-11-16); Track H sized 0 to 89.35 (83.25 and 70.75 earlier on
  2026-11-16).
- **Updated 2026-11-18 (the host git plan made dispatchable, commit `8361d07e5`, and the presence fix committed; the figures above are the earlier ones).** H3 landing 1 is 54.20 (45.45 writing,
  3.75 freeze and integration, 5.0 review; it was 53.10, which the owner approved on 2026-11-16 and for which he set no threshold; the growth of 1.10 is reported to him: the freeze lands as
  compiling code, +0.5, and three small additions to parts, +0.6), landing 2 stays 1.0, and the approval sheet H3-1 2.5, so H3 is 54.20 + 1.0 + 2.5 = **57.7** (the plan's own figure, 55.20, leaves H3-1 out;
  it was 56.6). The presence fix P1 is committed (`18e89e855`, `e3a1888e4`) and stays at its diagnosis figure of about 2, although it took four fix rounds; the new row P2 (overlapping `stop()`
  calls serialised, a follow-up of P1's last review) is about 0.5. H2 (27.75, with H2-G0's 1.0 built outside it) and R1 (2) are unchanged. Track H: 2 + 27.75 + 1.0 + 57.7 + 2 + 0.5 =
  2 + 27.75 = 29.75; 29.75 + 1.0 = 30.75; 30.75 + 57.7 = 88.45; 88.45 + 2 = 90.45; 90.45 + 0.5 = **90.95** (it was 89.35; the change is H3 +1.10 and P2 +0.5, 89.35 + 1.60 = 90.95). Remaining total:
  445 + 90.95 = **535.95 excluding M6** (565.95 with M6; it was 534.35 and 564.35); with G-W9's 1.5 the first figure would be 537.45 (567.45 with M6); V4b's 4 to 5 is still not added. Not counted, as
  before: H1-0 (built, not sized in advance), the rest of H1 (not broken down; with the earlier estimate of 15 to 18 the total would be 550.95 to 553.95 excluding M6), H1b (not broken down), the proxy-secret
  wave (no size of its own), and P1's growth beyond its diagnosis figure; 54.20 is not a floor either (the drills O27 to O31 are not run). **The order of work is unchanged:** H3 landing 1 is next,
  starting with the freeze of declarations from `e3a1888e4` or later (the presence fix is committed, so nothing now waits for it), then H2, then H3 landing 2 with the rest of H1, then H3-1, then T5a, V4, the
  proxy-secret wave with E4, and T5b. P2 is a small separate change and gates nothing in that order. The dates are not recomputed; at 6 engineer-days per calendar day the 90.95 added days are about 15.2
  calendar days (90.95 / 6 = 15.16; it was 14.9 for 89.35), arithmetic and not a new date. Old and new (excluding M6): remaining total 445 to 535.95 (534.35 and 528.25 earlier); Track H sized 0 to 90.95
  (89.35 and 83.25 earlier).
- **Updated 2026-11-24 (host git landing 1 merged into `dev`; the figures above are the earlier ones and are not recomputed).** H3 landing 1 was folded into `dev` on 2026-11-24 as one single-parent squash, as it stands after app round 6h and package round 9 (the entry of this day): it is built and merged, **not closed**;
  six critical findings are open on `dev` (none a regression against `dev` before the merge), and the supervisor recommends that no build for other people is cut from `dev` before round 6i has landed. **The order of work is changed only at its front:** next is round 6i (nine writers, about 5 to 5.5 working days by its own plan, with the Linux compile fixes
  as its first item), then the package's round 10, then the owner's decision on landing 1b (the shadow directory chosen on 2026-11-18, about 11.5, or confinement with a pin, about 34.5; pending, not in any total) **[2026-11-26: round 6i and the rounds after it, and package round 10, are built and verified; 2026-11-27: committed on the session branch (code `23408b4440`, then the documents), and the owner chose landing 1b as design B in steps, the facts step first, not started (entry of 2026-11-26)]**; after that the order above stands: H2 landing 1, H2 landing 2, H3 landing 2 with the rest of H1, H3-1, then T5a, V4, the proxy-secret wave with E4, and T5b.
  **The totals, the dates and the calendar estimate are not recomputed**: the 90.95 and 535.95 above are the figures of 2026-11-18; they hold no figure for the spend of rounds 6a to 6h and 7 to 9 beyond landing 1's 54.20, none for round 6i (about 66 writer-hours in its own plan), none for the package's round 10 and none for landing 1b.
  Correction 2026-12-02: stale. The owner decided on 2026-11-27 (design B in steps), the facts step is DONE and the origin pin (W3) is DONE; "the owner's decision on landing 1b" is no longer pending (the 34.5 and the 11.5 above are the two options as they stood on 2026-11-24, and the figure now in force is the landing 1b row's 38 to 38.5 with the Mac part and the pin before H2). Not in any total, as before.

## Validation (applies to every item)

- Linux builds and tests run in a scratch container, with `--scratch-path hydrangea/.build/<dir>`
  on the worktree mount (the container's root disk is too small).
- Darwin targets and app builds run in a macOS VM.
- Wire changes follow the HYDRANGEA_RUNNER §11.4 additive recipe with ABI fixtures.
- Continuity items close only on passing drills.
- Each milestone ends with a re-audit of the explainer against the code, fixing whichever side is
  wrong.

## Risks

- **F2's cutover gate was set by fleet measurement**, not engineering effort. *Historical:* A, C1,
  C3 and D1 waited on it until the flip. The Mesh Viewer fleet gate passed and the v2 and
  dual-write switches went on 2026-10-10, so that wait is over.
- **A2 is XL.** The Claude backend is deeply tied to app machinery.
- **Mid-turn resume (F4) may fail for a backend.** That backend then needs a native loop, the
  biggest possible schedule hit.
- **"Milliseconds" is only the handoff.** First output after takeover is bounded by backend
  resume; pre-spawned backends may not be possible for every CLI.
- **Sub-second detection risks false positives.** Repeated takeovers that the fence rolls back cost
  lost post-claim output. Thresholds have to come from F4 data.
- **Redoing a step can duplicate side effects** until C3's attribution is reliable.
- **Apple may deny the ES entitlement.** Fallback: shell-only observation in macOS VMs, labelled as
  such.
- **Many cloud VMs lack KVM.** Fallback: install hydrangeaOS as the host OS, or shell-only.
- **Standby for every session costs** disk and bandwidth on always-on hosts.
- **iOS background limits** make the phone cache an unreliable source; it is only a last resort.
- **The SDK becomes Apple-heavy** with the engines in it. The purity gate keeps the portable
  targets clean.
- **Licensing ([SDK_DESIGN §8.1](HYDRANGEA_SDK_DESIGN.md)) is decided (2026-11-10): proprietary,
  closed-source,** with only the code that upstream licences require made available, in separate
  repositories. The risk is an unaudited upstream obligation or proprietary code exposed by a child
  repo; F6's audit and break-out come before any child repo is made visible, which matters more now
  that the OS and shell live there.
- **The external agent gateway puts TLS, HTTP and MCP parsing on the internet (2026-11-11).** G9 fuzzes that
  stack. A compromised gateway is bounded on the Macs by its guest grant and the taint profile, while
  confirmation cards and mandates are enforced on the gateway only, so a compromised gateway can skip them.
  See [Track G](#track-g-external-agent-gateway).

## Open questions

1. **Automatic failover default (DECIDED 2026-11-10):** it stays opt-in per project; revisit after the two-Mac mirror drill
   and a failover drill have both passed. The question was: should failover turn **on for standby-covered sessions**? It
   stays opt-in per project (`resuscitationPolicy.automaticProjectIDs`) under AGENT_RESUSCITATION
   decision 5 (2026-10-05). This plan once proposed the change; the owner kept opt-in. The 2026-10-20
   "on by default" decision covers final-path staging (`nucleic.resuscitation.stageAtFinalPath`),
   not failover.
2. **Sub-second eligibility thresholds.** Proposal: p99 RTT ≤ 5 ms over 60 s on a direct LAN/wired
   path, both ends on AC. Final numbers come from F4.
3. **The app's node — DECIDED 2026-11-08:** the app attaches to a local `hydrangead` as a client in
   [Track T](#track-t-node-tenancy-owner-decisions-2026-11-08) Stage 2, which starts after D2 and
   T1-T3. Until then the app keeps its in-process node, behind the `nucleic.hydrangea.nodeHost`
   switch as the fallback afterwards.
4. **Licensing (DECIDED 2026-11-10):** proprietary, closed-source. The owner: "Proprietary, closed-source. Only make available
   code that must be due to upstream license, logically break those out into separate codebases/repos so we do not expose
   proprietary code." It was needed before the consolidated child repo is made visible to anyone; [F6](#track-f-foundations-blocks-everything-else)
   audits upstream licence obligations and breaks out whatever must be public first.
5. **C5 P11 run leases — DECIDED 2026-10-21:** Build them after D1 (the agent CLI in a remote
   workspace, with its endpoint tunnel and credentials proxy).
6. **D1 transcript retention — DECIDED 2026-10-21:** Keep the full history until the session is
   removed; the 82c7e1101 default stands.
7. **Stray knowledge stores — DECIDED 2026-11-10 (was OWNER-GATED 2026-10-22):** run `make list-stray-knowledge-stores`
   (list-only; it found 18,187 stray UUID directories under the real
   `~/Library/Application Support/Nucleic/projects`) and decide on deletion. Nothing deletes them. Decision: move aside first. A
   command moves only the directories the list-only tool reports into a dated holding folder, and the owner deletes that folder
   once nothing is missed. The command is planned for the wave after 1040. The move-aside command exists (`8b840bb09`,
   `make move-stray-knowledge-stores`); the owner runs it.
8. **Refresh-token rotation — DECIDED 2026-11-10 (was OWNER-GATED 2026-10-24):** once `hydrangead` refreshes a login it was
   given, the provider rotates the refresh token and the Mac's copy loses it. Should the daemon send
   rotations back (the credential delegate's seals are nil today) or should refreshing stay with the
   Mac? See the D1 plan §5. Track T's default (2026-11-08) is that guests get access-only copies and
   the Mac refreshes, so no rotation travels back from a guest. Decision: the owner's own member `hydrangead` hosts and runner boxes may take the
   refresh lease and send rotations back sealed, so unattended meshes keep working; guests stay access-only, with the granting
   Mac re-sealing before expiry (Track T design §11 decision 4). Vault E2 rides with this.
9. **`HydrangeadDaemonTests.hostLaunch` — pre-existing macOS failure (2026-10-24):** a shell in a
   `/var/folders` cwd prints `/private/var` while the test's `realWorkdir` keeps `/var`. The test is
   wrong, not the daemon; it fails independently of the 2026-10-24 wave and is not fixed yet.
10. **Track V after the V0 spike (ANSWERED 2026-11-10, second round; was OWNER-GATED 2026-11-10):** vault design §8 items 7 (executor contract) and 9 (guest agent
    protocol versions) were returned to the owner because V0 changed their shape; both are approved as revised. The design's §10 carried ten new undecided
    questions, Q16 to Q25, each with a recommended default (fill mode per browser, Linux typing and its tier, Firefox ESR on Linux,
    the Linux agent's user, redaction and the reveal toggle, browser password managers, code-identity restriction, the per-keystroke
    focus check, watch duration, PPPC Automation pre-deny); all ten are decided at those defaults. The core estimate is 52 eng-days (approved; it was 49). See
    [Track V](#track-v-credential-vault-and-fill-broker-owner-decisions-2026-11-08) and the entry in Hardening and incidents.
11. **Atlas access for diagnostics (ANSWERED 2026-11-10 by the admin grant; confirmation still to observe; was OWNER-GATED 2026-11-10):** the owner made the
    `services` account on atlas an admin on 2026-11-10. Part (a) is answered because that account can now read the unified log, and part (b)
    because `/Applications` (`root:admin`, group-writable) is writable for it, so Sparkle no longer needs an authorization prompt there. To
    confirm at the next update: no new hang report on atlas, and a `log show` that works for `services`. The original two items follow, as
    asked: two owner items from the 2026-11-10 atlas capture. (a) Log access:
    `services` is not in `admin`, so `/usr/bin/log show` fails on atlas (`Could not open local log store: Operation not
    permitted`) and no atlas log line exists for the 1040 run. Either put the capture login in the `admin` group on atlas or have an
    admin run `sudo log collect --last 24h --output <dir>/atlas.logarchive` and make it readable to `services`. (b) Install
    location: atlas's Canary sits in `/Applications` (`root:admin` 775) and `services` is not an admin, so every Sparkle update makes
    the main thread wait on an authorization call (the ten hang reports). Run atlas's Canary from a folder `services` can write, for
    example `~/Applications`. See '2026-11-10 atlas capture with a dedicated key (Canary 1040)' in Hardening and incidents.
12. **Gateway wire items G-W1 and G-W2 (OPEN, 2026-11-11; approve before T5 starts):** `WireSessionSummary.startedByClient`
    (G-W1) and the taint behaviour with `WireSessionSummary.tainted` (G-W2). Owner decision D3 fixes the behaviour (every
    guest-started session is tainted); the owner approves the wire items before T5 starts, because the Mac half ships in T5's
    build. See [Track G](#track-g-external-agent-gateway).
13. **Gateway wire items after the G0 spike (OPEN, 2026-11-11):** write-up and approval of G-W3 (the `workspace.lease` grant:
    its shape is decided by D6, its exact semantics return), G-W4 (the `gateway-connector/v1` and `gateway-mandate/v1`
    corpora), G-W5 (the `gateway.audit` channel), G-W8 (guest-to-Mac request path for cards and the Mac's signed answer), G-W9
    (Mac-served diff and result view for guest-started sessions), G-W10 (streamable-HTTP MCP transport with OAuth on
    `HydrangeaToolServer`) and G-W11 (guest admission to the `org.hydrangea.workspace.lease` grantor). *G0 is done
    (2026-11-11): the write-ups are now due, and G-W6's specification, already approved as an item, grew (see Track G).*
14. **G0 owner steps (PARTLY ANSWERED, 2026-11-11):** a domain, and a DNS-provider token scoped to one TXT record, before G0's
    ACME round trip. The spike ran without them, against a local ACME test CA, so they are no longer a precondition of G0
    itself. They are still needed for the round trip against a public CA's staging endpoint (the kit's README gives the
    command) and for G1's acceptance. TLS-ALPN-01 needs no DNS token. A VPS for the `hydrangead edge` forwarder is optional.
15. **Does the first lending version include a project checkout? (OPEN, 2026-11-11; decided by G0's finding):** the design lends
    a project's published branch with no lane and no write-back. If the G0 spike finds that too costly, the first version
    lends without a project. *The G0 results did not examine this cost (2026-11-11); it is still open.*
16. **Facts only a live vendor account can settle (OPEN, 2026-11-11; the owner step "one vendor account per agent", for G9):**
    G0 read the vendors' own pages and ran no vendor account, so fifteen questions remain, listed as L1 to L15 in
    `docs/spikes/GATEWAY_G0_RESULTS.md`, 'Open questions for a live test': client TLS versions and the MCP revision each client
    speaks; how Grok Bot registers an OAuth client with no Client ID, and its transport, timeouts and limits; whether a dot can
    use a custom MCP plugin and on which plan; ChatGPT's choice of CIMD `client_id` and redirect URI when `iss` is advertised;
    Duet's hosted-surface CIMD URL and whether its scheduled checks call custom connectors; whether any vendor retries a refresh
    with a rotated token, calls an endpoint on disconnect, or abandons a slow authorize page; whether an IP-literal URL is
    accepted; Anthropic's retention of connector data; and (L15, settled by the staging round trip rather than an account)
    whether the CA's TLS-ALPN-01 validator negotiates TLS 1.3.
