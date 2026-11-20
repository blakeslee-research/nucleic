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
| Stage 1 (T0-T9): same-Mac groundwork, multi-client control socket, grants and guest trust, Mac enforcement and UI, view API, dispatch, credentials, runner (T7, shared with D2), non-Swift clients, acceptance | 52 eng-days | planned (2026-11-08); wave T0: landed in code 2026-11-09 (`76d28513e`), owner step pending (agent install and `--check` on a Mac); SDK changes approved 2026-11-10 (design §6 items 1 to 10 and 12), T1 starts in the next wave; wave T1 landed in code 2026-11-10 (`82f1dedb4`); wave T2 (grants and guest trust, the first mesh wire changes) landed in code 2026-11-10 (`d44d1ff004`; see '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1'). Correction 2026-11-10 (owner decision l, second round): runner boxes no longer need `node.kind=cloud` set first. An existing `hydrangead` install that has an identity and no `node.kind` keeps `cloud` (sticky kind, `<stateDirectory>/node-kind`) and logs a warning; fresh installs default to `headless`; boxes running `nucleicd` are unaffected; next is T3 |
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
`json.sock`, control v2): approved 2026-11-10 except control v2. Total 96 eng-days; all 15 owner decisions accepted with their defaults on 2026-11-10.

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
- T3 (6): after T2, landing before D2 closes because Stage 2 reuses T1-T3; its S1, S2 and S3 guest rules
  follow those items' app waves. +G0 beside it (2026-11-11); the gateway pairs as a guest from here.
- T4 (4): with the Track S S2 and S3 follow-ups, since `meshValues` and `meshProjectSettings` serve S2's
  values map and S3's project settings. +G3 (2026-11-11): gateway G3 wraps its view layer, so T4 is built as
  an in-process node view layer that both the control verbs and G3 call.
- T5 (6): with D2, because its delegate split is T7's prerequisite. + gateway G4's Mac half (owner decision
  2026-11-11, D3): the Mac-side guest start gate also applies the tainted-session profile, so no Mac build
  accepts an unrestricted guest start; G-W1 and G-W2 are approved before T5 starts.
- T6 (5): with S1's `mcp-secret-bundle` kind (Macs only, so the guest recipient filter excludes it) and
  Open question 8, which sets its rotation default; its vault part follows Track V's V2.
- T7 (10): is D2's runner switch, counted once (2.5 of D2's baseline 5).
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
| Core (V0-V8 with V5b): spike 2, store and model 5, replication 6, broker and tools 6, `hydrangead` 3, macOS guest executor 7, Tier B base image 5, Linux AT-SPI executor 4, Nucleic Mac UI, wiring and Nucleic-side vault tools 8, acceptance with the cross-host computer-use relay 6 | 52 eng-days | planned (2026-11-08); wave V0 DONE 2026-11-10 (run from the Orchestra session under the owner's one-time exception to the no-VM rule; results in `docs/spikes/VAULT_V0_RESULTS.md`); SDK changes (design §8) approved 2026-11-10, including items 7 (executor contract) and 9 (guest agent protocol versions), which V0 changed in shape and which the owner approved as revised on 2026-11-10 (second round). Nothing in V3, V5 or V6 is blocked on the owner any more. The core estimate is 52 eng-days, approved 2026-11-10 (second round; it was 49, and V5 6 to 7, V5b 4 to 5 and V6 3 to 4 account for the 3). The ten questions V0 raised, design §10 Q16 to Q25, are decided at their recommended defaults; wave V1 (entry model and local store) landed in code 2026-11-10 (`a02a4ab0a1`; see '2026-11-10 Canary 1041 soak, 1042 slices, Track T T2, Track V V1'), next is V2 |
| V9 Browser executor (optional) | 6 eng-days | planned (2026-11-08); not in the core total |
| Companion E1-E4 (no plaintext credentials in containers, egress policy) | 17 eng-days | approved 2026-11-10: GO after V3, all four, E1 first, each riding with the related work in Placement; not in the core total. Update 2026-11-11 (owner decisions D1 and D4): E1 (2) and E4 (6) now count in the platform total with [Track G](#track-g-external-agent-gateway), because gateway waves G4 and G7 need them, and leave the optional list; E2 (4) and E3 (5) stay optional. E1 is built right after V3 with its per-container proxy secret in the next wave |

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
- V3 (6): with A3 (approvals and session control in the SDK), which carries the per-use approval path the
  broker uses.
- V4 (3): with D2, after T2's `headless` kind and grants; its control verbs and corpus additions join T1's
  control tags.
- V5 (6): with C5's remaining VM lease items (the guest-agent feed and kernel facets), which also change
  `HydrangeaVMAgent`, so there is one agent protocol bump and one clone re-cut.
- V5b (4): with the UAMDM base build under provisioning recipe 21 (a C1 owner step), so one base-build
  round produces both bases; it needs V0's profile results.
- V6 (3): right after V5, whose executor contract and conformance suite it reuses. No tracker item touches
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
  Track G, because gateway G4 and G7 need them. The optional remainder is V9 after V8, E2 and E3.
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
| G0 spike 3, G1 skeleton and reachability 7, G2 authorization server and consent 7, G3 read-only tools 5, G4 confirmation, taint profile and budgets 9, G5 dispatch and approvals 5, G6 mandates 6, G7 machine lending 8, G8 vault through connectors 5, G9 red team 6 | 61 eng-days, rough, re-estimated after G0 | approved 2026-11-11 (owner decisions D1 to D8); G-W6 and G-W7 approved, the other wire items staged (see the Decisions table); nothing built; next is G0 |

Design: `hydrangea/docs/HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`. The gateway is a `hydrangead` in a new
`gateway` role, running as its own device and paired as a Track T guest, whose signed grant is the ceiling the
Macs enforce. TLS 1.3 terminates inside the gateway process with an ACME certificate obtained by DNS-01 or
TLS-ALPN-01. Reachability is either a direct inbound 443 or a user-owned VPS running the `hydrangead edge`
SNI passthrough, reached over an outbound Noise tunnel; Cloudflare Tunnel is an owner opt-in only, because it
terminates TLS at Cloudflare's edge. The gateway is its own OAuth 2.1 authorization server and resource server
under the MCP authorization specification, and consent completes only after approval on a member Mac or the
iPhone, which signs a connector record. The BR relay is off for the gateway and no Tailnet is used.

Milestones:
- **M-G1 read-only connector** = G0 to G3, about 22 days.
- **M-G2 dispatch** = plus G4, G5 and G6, about 20 days.
- **M-G3 lending** = plus G7.
- **M-G4 vault** = plus G8.

**Dependencies.** G1 needs T3 to pair the gateway as a guest (since T2, a `headless` device with no verified
grant is refused until a Mac confirms it). G3 wraps T4's view layer. G4's Mac half ships in T5's build. A3
carries the approval pipeline that G4's cards join. C3's A5 DNS wiring gives the trace summary part of G3 and
carries vault E4. Vault companion items E1 and E4 are counted with this track, because G4 and G7 need them.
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
- G0 (3): now, beside T3. A research and Linux prototype spike with no VM. Owner step: the domain and the DNS
  token.
- G1 (7): with T8 (after T1, beside T2 and T3), since both are `hydrangead`'s outward client surfaces. The
  skeleton is portable; pairing the gateway as a guest needs T3.
- G2 (7): after G1, V2 and T3. `gateway.audit` reuses V2's audit chain; the consent card and connector rows
  join T3's guest pairing sheet, Peers row and Mesh Viewer guest section.
- G3 (5): with T4, whose view layer it wraps. Its trace summary part follows C3's A5 DNS wiring (with vault
  E4). M-G1 closes here.
- G4 (9), in two halves. The Mac half (taint from `startedByDeviceID` and guest trust, the restricted
  profile, `startedByClient` and `tainted` on `WireSessionSummary`, the start-path audit) ships in the same
  build as T5's Mac-side guest start gate, inside D2. The gateway half (cards, budgets, breaker, classifier)
  follows G2 and A3 [+V3], after vault E1 and E4.
- G5 (5): after G4, in the conversion's owner-step tail; it adds gateway tools over T5's verbs.
- G6 (6): in the conversion's owner-step tail beside T10 to T14; gateway-only. M-G2 closes here.
- G7 (8): after the conversion, once C5's remaining VM lease items (D4+M3) and E4's allowlist mode are on dev.
- G8 (5): after G7 and V8, using V8's computer-use relay; its drill mirrors the vault's.
- G9 (6): the M-G1 and M-G2 drill parts (4) in the owner-step tail; the full adaptive suite with a real
  connected agent (2) after G8.

**Acceptance.** The drills of the gateway plan §8, GD1 to GD8 (end-to-end TLS, injected dispatch,
confirmation flood, stolen token, gateway compromise, output poisoning, lending abuse, vault through a
connector), run in G9 at each milestone.

**Owner steps.**
- Approve G-W1 and G-W2 before T5 starts.
- A domain and a DNS-provider token scoped to one TXT record, before G0's ACME round trip.
- Optionally a VPS for the `hydrangead edge` forwarder.
- One vendor account per agent, for G9.
- The remaining wire items (G-W3, G-W4, G-W5, G-W8 to G-W11) after G0.

---

## Hardening and incidents (2026-10-21 to 2026-11-10)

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

---

## Order and milestones

```
F1 ─┬─ F2 (cutover) ──┬─ A1→A2→A3 [+V3 → vault E1], A4→A5 ──┬─ B2 ── B6/B7 ── B10
    ├─ F3, F4, F5     │   B1 ── B3                          │   B4 ──┘
    └─ C2 (in app)    │   B5 ───────────────────────────────┘
                      │   B9 W4 drill, 1036 soak [+T0, V0];  rest of B9 W3 [+V7]
                      ├─ C1 → C3 [A5 DNS wiring +vault E4, gateway G3's trace part] → C4 → C5 [+V5 → V6];  recipe 21 base build [+V5b];  C6 research in parallel
                      └─ D1 open items [+T1 → T2 → T3 [+G0];  T8 after T1 [+G1]] → D2 [+T5 with gateway G4's Mac half, G4, T7 (= D2 runner), V4]
                            → D2 acceptance with C5's VM lease (M4, M5) [+T9, V8];  D3 when needed (Phase 12 → B8)
                            D2 + T1-T3 → T10 … T14 in the conversion's owner-step tail [+G5, G6, G9 parts] → T15 after the conversion [+G7, G8, G9]
                                    E-a with B1, E-b with B8;  E1–E4 last
S:  S5 presence follow-up [+V1] → S1 mcp-secret-bundle [+V2 after T2, T6 → G2 after T3];  S2/S3 follow-ups [+T4 → G3];  S3 held UI [+V7]
G:  G0 → G1 → G2 → G3 (M-G1) → G4 → G5 → G6 (M-G2);  G7 (M-G3);  G8 (M-G4);  G9 at each milestone
[+X]: Track T, V or G wave X rides with that item (T 96 + V 52 + G 61 + vault E1 and E4 8, with 3 counted once with D2; V was 49 before 2026-11-10; see each track's Placement).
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
    `HydrangeaToolServer`) and G-W11 (guest admission to the `org.hydrangea.workspace.lease` grantor).
14. **G0 owner steps (OPEN, 2026-11-11):** a domain, and a DNS-provider token scoped to one TXT record, before G0's ACME round
    trip. A VPS for the `hydrangead edge` forwarder is optional.
15. **Does the first lending version include a project checkout? (OPEN, 2026-11-11; decided by G0's finding):** the design lends
    a project's published branch with no lane and no write-back. If the G0 spike finds that too costly, the first version
    lends without a project.
