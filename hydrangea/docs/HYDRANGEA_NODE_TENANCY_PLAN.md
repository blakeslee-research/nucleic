# Node tenancy: many programs on one Hydrangea node, or on many

Status: PLANNED, 2026-11-08. Scouted read-only at `nucleic/tidy-coral-lynx-jkxd` `276df7bdee`; nothing built. The credential
vault this plan carries a scope for is planned separately in `HYDRANGEA_CREDENTIAL_VAULT_PLAN.md`.

Programs other than the Nucleic app (a headless agent product, a script, a CI bot) get the same mesh and the same Nucleic data,
on the Mac that runs Nucleic or on a machine attached to another install. Stage 1 makes `hydrangead` the shared local daemon:
its control socket becomes multi-client, it grows a view, dispatch and runner surface, and every such program appears in the
user's mesh as a separate `headless` device under today's identity model, held as a non-transitive **guest** with four grants
the user picks at pairing (view, dispatch, runner, receive credentials). Stage 2 pulls forward the post-D2 option: the app itself
becomes a client of the machine's one `hydrangead`, so the app and every headless product share one identity, one store and one
lock table, with the in-process node kept as the fallback. Sixteen waves, ~82 eng-days for Stage 1 (66.75 before the owner accepted T5's size at its breakdown, 23.25 against 9.5, and T7's 1.5 more, on 2026-11-15; 57.5 before the owner accepted T4's size and G-W12's 3.5 in T5 the same day; 52 before the T3 work breakdown of 2026-11-11) and ~44 for Stage 2, fifteen
owner decisions with defaults.

> **Owner goal (2026-11-08).** "Multiple discrete programs on the same machine can use the same Hydrangea node daemon, or use
> separate daemons, so that something like a headless agent product running on the same machine as Nucleic, or on a machine
> attached to another Nucleic install, can access Nucleic data and the same mesh for dispatching and so on."

> **Owner decisions (2026-11-08).**
>
> 1. **Staged, both.** Stage 1: external programs attach to a local `hydrangead` over its control socket (or run their own
>    `hydrangead`, or embed a node) and appear as separate mesh devices under today's identity model. Stage 2: pull forward the
>    post-D2 option in which the Nucleic app itself becomes a client of the machine's single `hydrangead`, so the app and
>    headless products share one identity, store and lock table. This supersedes the proposal in platform plan open question 3
>    (`HYDRANGEA_PLATFORM_PLAN.md:3074-3076`: "attaching to a local `hydrangead` waits until after D2") and the "later option"
>    sentence of D2 (`:1969-1971`) as to timing; Stage 2 still builds on what D2 finishes (§5.6).
> 2. **All four rights, each a scope the user grants at pairing.** A third-party headless agent product may hold: **view**
>    sessions and data (sessions, transcripts, presence, shared state, project settings); **dispatch** work to Macs (start and
>    steer sessions, mesh-ranked placement); act as a **runner** (publish a runner presence card, hold projects and worktrees,
>    receive sealed project keys and Git bundles on consent); **receive credentials** (sealed OAuth logins, API keys and the new
>    credential vault entries) to act on the user's behalf off the Mac.
> 3. **The vault is separate.** The credential vault is planned in `HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` (Hydrangea-owned, no
>    Nucleic required). This plan carries only the "receive credentials" scope and the device kind that can hold it.

> **Owner decisions (2026-11-08, second round).**
>
> e. **`hydrangead`'s default `PeerKind` becomes `headless`.** Existing runner boxes keep `cloud` only by setting
>    `node.kind = cloud` explicitly. Migration: a one-line config change on each of the owner's runner boxes, made before they
>    run a T2 build; exact-`.cloud` project-key delivery depends on it (§3.4). **Relaxed 2026-11-10 by decision l:** an install that
>    already has an identity and no `node.kind` keeps `cloud`; the explicit setting is still the way to choose a kind.
> f. **Secrets are never typed through host-side synthetic keystrokes.** A fill is set only through the guest accessibility agent
>    after it attests the field, with the host blocking other input meanwhile; an app with no accessible secure field falls back to
>    operator handoff. Recorded here for completeness; the vault plan carries it.
> g. **Tier B is a separate hardened macOS base image** (non-admin `agent` user, lockdown profile: no exec tool for the session,
>    DevTools and scripting disabled). Sessions that hold standing-grant fills boot from it; today's base is unchanged. Vault plan
>    work.

> **Owner decisions (2026-11-10, third round).**
>
> h. **The §6 wire and SDK changes are approved, except item 11.** Items 1 to 10 and 12 are approved: `PeerKind` `headless`;
>    optional `trust` and `grant` on `PairedDevice` and roster entries; the signed `GuestGrant` record and the `guest-grant/v1`
>    corpus; `Hello.requestedGrants` and `Welcome.grant`; `canHoldGuests`; `WireSessionSummary.startedByDeviceID`;
>    `RunnerPresence.isolation`; the dispatch delegate split; the new `hydrangead-control/v1` verbs with `hello.clientVersion`,
>    `welcome.client` and the error codes; the JSON-lines socket with its CDDL schema; and the app UI item. Item 11,
>    `hydrangead-control/v2` for Stage 2, is not approved yet: it comes back to the owner when Stage 2 is designed in detail. The
>    `HydrangeaLockClient` seam in item 8 is Stage 2 work and waits with it. T1 starts in the next wave.
> i. **All 15 §11 open decisions are accepted with their defaults as written.**
> j. **In-guest typing is allowed (clarifies decision f).** Decision f bans host-side synthetic keystrokes only. When a field
>    cannot be set through accessibility, the guest agent may type into the attested process with `CGEventPostToPid`, after
>    focusing the field, under the workspace input lock, re-checking focus afterwards. The vault plan carries the detail (§3.7).
> k. **Refresh-token rotation (platform open question 8).** The owner's own member `hydrangead` hosts and runner boxes may take
>    the refresh lease and send rotations back sealed, so unattended meshes keep working. Guests stay access-only, with the
>    granting Mac re-sealing before expiry (§11 decision 4).

> **Owner decisions (2026-11-10, second round, afternoon; wave T2).** All three were answered with the recommended option.
>
> l. **Sticky kind for existing `hydrangead` installs.** An install that already has an identity and no `node.kind` in its config
>    keeps `cloud` and logs a warning to set it explicitly; fresh installs default to `headless`. This relaxes decision e, which
>    made `cloud` come only from setting `node.kind` explicitly. Decision e's text above is kept as the earlier decision.
> m. **Two SDK additions outside the text approved earlier that day (§6 items 5 and 13), both APPROVED.** (1) `canHoldGuests` is
>    also on the dialing side's `Hello` (`WireClientCapabilities.canHoldGuests`), because a host otherwise never learns that a
>    peer which dialed it can hold guest entries. (2) Additive, defaulted Swift API for pairing as a guest and editing grants:
>    `joinMesh(with:requestedGrants:requireGuestHolder:)`, `updateGuestGrant(deviceID:terms:)`, `receivedGrants()`, extra pairing
>    request and response fields, and `SyncHostBridge.decideInboundPairing` with a default implementation.
> n. **Gap defaults for T2, ACCEPTED.** A `headless` device with no verified grant is pinned as a guest at view scope and its
>    connection is refused until a Mac confirms it. `hydrangead pair` refuses a host without `canHoldGuests` only when grants are
>    requested. A received grant is kept in a local file, `received-grants.json` under the node's persistence root, and never goes
>    on the wire. `hydrangead` never issues grants: as an accepting host it approves an inbound `headless` device as a member or
>    declines. (The vault V1 defaults accepted in the same round are in `HYDRANGEA_CREDENTIAL_VAULT_PLAN.md` §10.)

> **Owner decisions (2026-11-11; the external agent gateway, Track G).** Given with the approval of Track G
> (`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`); the ones that touch this plan are recorded here. D4, D5 and D8 are in the vault and
> gateway plans.
>
> o. **Placement (D2).** Gateway waves ride with Track T items: G0 beside T3, G1 with T8, G3 with T4, and G4's Mac half in T5's
>    build (§7). The gateway is a separate device paired as a guest over the mesh; it adds no remote control socket (§1).
> p. **Every guest-started session is tainted (D3).** For any guest product and not only the gateway, a session started by a guest
>    device runs on the Mac under the restricted tainted profile: sandboxed container required, no host or VM tools, never Auto,
>    egress allowlist, work only on `ext/<connector>/` branches, no publishing. The Mac half ships in the same build as T5's
>    Mac-side guest start gate, so no Mac build accepts an unrestricted guest start. This changes the approved T5 behaviour (§3.7:
>    the gate checked only scope, grant and project) and adds to those checks.
> q. **A fifth grant, `workspace.lease` (D6).** Machine lending is expressed as a new signed `DeviceGrant`. The Mac's lease grantor
>    enforces it, and Macs on older builds fail closed (§3.3).
> r. **The gateway's wire items are staged (D7).** G-W6 and G-W7 are approved; G-W1 and G-W2 are to be approved before T5 starts;
>    the rest return after the G0 spike (§6 note).

> **Owner decisions (2026-11-11; wave T3).** Two SDK additions for T3, both APPROVED. Under `OwnerCapabilityGating` and its rule
> (`MixedVersionCapabilityGateRegression`), a capability bit may gate only features that are new in the same build as the bit.
>
> s. **`canEnforceGuests`, a capability bit on both capability structs** (`WireCapabilities` on `Welcome`,
>    `WireClientCapabilities` on `Hello`), encoded only when true, absent read as false. A node withholds every guest roster entry
>    from a peer that does not advertise it, so a Mac on build 1042 (T2, which holds guests but does not enforce them) never
>    learns a guest and never serves one as a member. It gates guest admission only, which is new in T3; it gates nothing that
>    exists on 1042 and nothing built after T3 (§7.1.5).
> t. **`guestProjectKeys()`, a delegate method on `SyncHostBridge`** with a default that returns no keys. It maps the host's local
>    projects to the project keys a `GuestGrant` names, feeding both the pairing sheet's project picker and the per-project
>    filters at the serving Mac (§7.1.2).

> **Owner decisions (2026-11-11, third set; wave T3).** The owner answered the five rules folded earlier that day as supervisor
> decisions T3-7 to T3-11; each is now an owner decision. Decision 2 of this set adopted all four restrictive guest rules at
> once; it is recorded below as v to y, one letter per rule, so each supervisor row can point at its own.
>
> u. **Phones get the pairing sheet, and the iOS app waits longer (confirms T3-7).** A device that declares `iphone` goes
>    through the pairing sheet on the Mac with Member preselected, and the iOS app's wait for the Mac's answer is raised from
>    10 seconds to about two minutes so the user has time to answer (part T-F, §7.1.4). Chosen over leaving the iOS app unchanged
>    and over keeping phones as they are today (trust on first use, no sheet).
> v. **A Mac refuses to join a host that declares a kind other than `mac` or `cloud` (confirms T3-8).**
> w. **Guest wins when a device has two trusts (confirms T3-9).**
> x. **Only a member Mac introduces members (confirms T3-10).** A device introduced by any other sender is held as a grantless
>    guest until a Mac confirms it.
> y. **Leaving the mesh also tombstones guest pins and closes their connections (confirms T3-11)**, which revokes those guests
>    mesh-wide.
>
> Kept as supervisor decisions beside these rows, because the owner's wording covers them only implicitly (the planner's
> additions; the owner may overturn either):
> - With u: phones still approve only a joiner that declares `mac` and requests no grants (T3-2 unchanged); an `iphone` joiner
>   is answered on a Mac. Reason: `WireMacPairRequest` carries no kind, so a phone would show an iPhone joiner as a Mac.
> - With x: a sender that is not a member Mac cannot change the kind or capabilities of an existing pin (it may still refresh
>   the label, addresses and a missing signing key). Reason: otherwise such a sender could gossip a phone pin into a `mac`.
>   *Extended 2026-11-12 (T3-13, T3-15):* it cannot change the label either, and no sender, a member Mac included, makes an
>   existing pin a `mac` by gossip; a device held under x also becomes a member when a member Mac vouches for it.
> - With u: the accepting host does not reap a joiner as dead while it waits for the user's answer (T3-12 below).

> **Owner decision (2026-11-12; the local renderer pairing flag, resolving §7.1.8 Q6).** Answered with the recommended option.
>
> z. **A third public addition to Hydrangea's SDK for T3: a flag on `SyncHost.beginPairing` that marks a pairing code as the local
>    renderer's, APPROVED (2026-11-12), built (2026-11-13, `e06db41aee`: `SyncHost.beginPairing(..., localRenderer: Bool = false)`, honoured by `ConnectionHandler` for a loopback peer, called with `true` by `AppStore.beginLocalRendererPairing`).** A first pairing made with that exact code is pinned as a member without
>    asking the user, and never with a guest grant. It restores the Windows host daemon (`nucleic-hostd`) pairing its own local
>    renderer on a fresh install or after a reset, which T3 otherwise declines at once (§7.1.8 Q6). It lands in the wave after T3,
>    not in T3. It follows `canEnforceGuests` (decision s) and `guestProjectKeys()` (decision t). Chosen over leaving hostd pairing
>    broken until a later wave.

> **Owner decision (2026-11-13; send calls report their result).** Answered with the recommended option.
>
> aa. **A fourth public change to Hydrangea's SDK: `SyncClient.send` and `PeerClient`'s `sendCommand` and `respondRemoteApproval`
>    return a result that tells sent, no session and refused apart, APPROVED (2026-11-13), built in `a912dc4b4a` (§6 item 15).** A message
>    whose content nests too deeply for the encoder (a hardening limit added the week of 2026-11-09) is refused today with no word to
>    the caller, so the Mac shows its generic "isn't reachable" error and the iOS app only logs. Existing callers keep compiling, and
>    both apps show the true reason and keep an approval card on screen when a send is refused. It landed with its own tests.
>    Chosen over leaving the send calls silent.

> **Owner decisions (2026-11-14; wave T4).** The owner answered four of the five questions of §7.2.4, each at the recommended
> option. The fifth, Q4, was not put to the owner (see the note after ae).
>
> ab. **Guest access to shared preferences and project settings is deferred to T7 (§7.2 Q1, answer A).** T4 ships four of the six
>    control commands approved as §6 item 9: `meshPeers`, `meshSessions`, `meshTranscript` and `meshPresence`. The two for shared
>    values and project settings (`meshValues`, `meshProjectSettings`) come with T7, which is where runner guests need project
>    settings. Parts V-C and V-E of the T4 breakdown are not built in T4, and the public delegate method
>    `guestShareableFields()` on `HydrangeaConvergenceHostDelegate` is not approved now; it returns to the owner with T7. Chosen
>    over serving a guest more in T4 than a member daemon is served.
> ac. **A repo identity on a guest's project list: APPROVED (§7.2 Q2, answer A).** A new optional wire field
>    `WireProject.repoKey`, encoded only when set, set only in the project list sent to a guest, from the keys the Mac already
>    filters that guest with (`guestProjectKeys()`, decision t). Members and phones receive what they receive today. Listed as
>    §6 item 16. Chosen over sending repo identities to every peer, and over connectors naming projects by Mac and local project.
> ad. **A diff command on `hydrangead`'s local control socket, and the control bodies of the mesh view commands: APPROVED (§7.2
>    Q3, answer A).** A `meshDiff` command beside the four commands of decision ab, under the same `mesh.view` right, with one
>    reply cut at `maxBytes` (at most 1 MiB) and `truncated` set; and the public control message bodies of the mesh view commands
>    as listed in §7.2.3. Listed as §6 item 17. Chosen over leaving local programs without diffs until G-W9's paged view.
> ae. **`mesh.view` leaves `defaultApprovedRights` (§7.2 Q5, answer A).** A local program the daemon's operator approves without
>    naming rights no longer gets `mesh.view`; it must be granted by name. The daemon's operator and legacy clients (a script of
>    the daemon's own user connecting under a legacy name) keep it, so no existing script changes. One line in
>    `HydrangeadClientRegistry.swift`. Chosen over also taking the right from the operator and legacy clients.
> af. **Typing into a chat on another Mac reports a failed send: APPROVED (2026-11-14, a ninth answer; the fourth call that
>    decision aa did not cover).** `PeerClient.sendRemoteInput` and its lease wrapper `HydrangeaNodeClientLease.sendRemoteInput`
>    return the same `SyncClient.SendResult` as the three calls of decision aa, so the Mac app can say why a message typed into a
>    chat on another Mac was not sent and keep the text. No new type and no wire change. Listed as §6 item 18. BUILT in
>    `2c59c3525c` (2026-11-14): the Mac app puts unsent text back only into the chat it came from, and otherwise saves it to the
>    prompt stash. Chosen over leaving this one call silent while the other three report.
>
> *Q4 of §7.2.4 (what a local program with `mesh.view` sees on a shared daemon) was not put to the owner. It stays as decision 2
> of T1 approved it: rights only, no per-program project list. Recorded as unchanged, not as a new decision.*

> **Owner decisions (2026-11-15; the two points T4's build left for the owner).** The owner answered both with the recommended
> option, put as a multiple-choice question. They close items 12 and 15 of §7.2.10 and the two rows of the supervisor list that
> said "to be put to the owner" (T3-24, T3-26). The same day the owner also approved the gateway plan's G-W12, G-W1 and G-W2 and
> accepted T4's size; those are recorded in the gateway plan (D16 to D22) and the platform plan (Decisions table), and §6 and
> §7.2.9 below point to them.
>
> ag. **Two additive control error codes, `hostNotConnected` and `timedOut`, in `hydrangead-control/v1`: APPROVED (rule T3-26,
>    'Add both codes'); approved, not built, and built in T5.** Two new public values of `ControlErrorCode`, `hostNotConnected`
>    and `timedOut`, in `hydrangead-control/v1`, each with fixtures. Today the two cases of rule T3-26 (a host that does not
>    serve the command, and a read that waited out its deadline) both answer `failed`, told apart only by the message. T5's new
>    commands use the new codes from the start. Which of T4's five commands move to them, and what each code replaces
>    (stated by T5's breakdown, rule T3-28: `hostNotConnected` when the named host is not connected to this daemon, a case T4's
>    mesh commands answer `nodeUnavailable` today and which moves to `hostNotConnected`, free to change because T4 is in no build
>    that has shipped; `nodeUnavailable` keeps its meaning, the daemon's own node not being available; `timedOut` when a request to
>    a connected host timed out; a connected host that does not serve the request stays `failed` with its message, and no third
>    code is added. The question put to the owner described the first case as answered by `failed`, although T4 answers
>    `nodeUnavailable`), is for T5's breakdown to state. Listed as §6 item 19. Chosen over keeping `failed` with a message to tell
>    the cases apart.
> ah. **`repoKey` for a guest granted all projects: keep as built (rule T3-24, 'Keep as built').** `WireProject.repoKey` is set
>    for a guest whose grant names projects and also for a guest granted all projects, and for a project with no root commit the
>    key is derived from the project's remote, so such a guest learns the remote; it already sees every project and transcript.
>    No change to the code. Chosen over setting the key only for a guest whose grant names projects.

> **Owner decisions (2026-11-15, second set; T5's work breakdown, §7.3).** The owner answered with the recommended option every
> time, each put as a multiple-choice question, and decided the order of the next waves. The sizes follow the owner's standing
> decision of the same day, 'Accept; size at breakdown'. Questions TQ3, TQ6, TQ9 and TQ10 are NOT answered: they are asked when
> T5b's wave comes up (§7.3.11).
>
> ai. **The order of the next waves, and T5 split into T5a and T5b: 'E1, T5a, V4, then T5b' (rule T3-35; TQ1 answered yes; TQ2
>    answered by the order).** T5 is two waves: T5a, steering from `hydrangead` (hydrangea package only), and T5b, guest starts on
>    the Mac. The vault plan's proxy-secret wave and the egress policy E4 are built before T5b, so T5b can open when it lands
>    instead of shipping closed. This settles TQ2 in this sense: guest starts stay refused until E1, the proxy-secret wave, E4 and
>    forced tracing exist (TQ2's default (a)), and those are scheduled ahead of T5b. Where exactly the proxy-secret wave and E4 fall
>    between V4 and T5b is the supervisor's to place. Chosen over one wave of about 22.25 days (TQ1 (b)).
> aj. **`mesh.dispatch` leaves `defaultApprovedRights`, with a one-time migration (rule T3-23's pattern; stored version 3; TQ4
>    (a), 'Remove, with migration').** A local program the daemon's operator approves without naming rights no longer gets
>    `mesh.dispatch`; a one-time migration of the daemon's client registry takes it from programs approved that way earlier, as T4
>    did for `mesh.view`; such programs must be approved again with the right. Legacy and bootstrap clients keep it. Built in T5a
>    (part A-2). Configuration of the daemon's client registry, not wire or SDK surface. Chosen over keeping the right in the
>    default set.
> ak. **The twelve public control bodies of T5a's eight commands: APPROVED as listed in §7.3.3 (TQ5 (a), 'Approve as listed').**
>    The public bodies in `ControlMeshSteering.swift`, the open string `ControlMeshDecision` included, under the eight tags that
>    item 9 of §6 approved. Two departures from §3.7's sketch stand: `meshStartChat` has no `backend` (the model decides), and
>    `meshApprovals` is per session. Built in T5a (part A-1). Chosen over changing a body.

> **Supervisor decisions for T3 (2026-11-11), made under the accepted defaults (decision i); these are not owner decisions, except where a row says the owner
> confirmed it (T3-7 to T3-11, by decisions u to y).**
>
> T3-1. T3 refuses every guest start, input and approval; the guest start gate and the session taint ship together in T5
>       (decision p). T3 refuses S1, S2 and S3, every live view, lanes, durability and credentials to guests. Macs never dial
>       guests. A message whose sender is a guest is dropped wherever the sender is not entitled to send it.
> T3-2. Phones may not approve a joiner that declares anything but `mac` or that requests grants; phones keep approving joiners
>       that declare `mac` with no requested grants.
> T3-3. A pairing sheet replaces the pairing alert: Member or Guest for every kind, the rights, and a project picker fed by
>       `guestProjectKeys()`. The Peers settings gain a Guests group with Edit, Revoke and Confirm; the Mesh Viewer gains a guests
>       section.
> T3-4. Rights a guest holds that T3 does not act on yet are shown, marked "not yet in use on this build", not hidden.
> T3-5. `leaveMesh` is unchanged. *Superseded in part by T3-11 (2026-11-11):* guest pins are tombstoned on `leaveMesh`;
>       everything else about `leaveMesh` is unchanged.
> T3-6. Added by the T3 breakdown (§7.1): a joiner that declares a kind other than `mac`, `cloud`, `headless` or `iphone` goes
>       through the same sheet (today it is pinned by trust on first use at control scope); a revised grant closes the guest's
>       live connections so it learns the new grant from the next `Welcome`; a guest sees a project's sessions only on the Mac
>       that owns them, never through another Mac's mirror. Confirmed 2026-11-11 with T3-7 to T3-11: an unknown kind is covered
>       by "every new device". Supervisor decision under accepted defaults, 2026-11-11; the owner may overturn.
> T3-7. (§7.1.8 Q1.) A joiner that declares `iphone` meets the pairing sheet like every other kind, with Member preselected when it
>       requests no grants; a node whose inbound policy auto-approves (a runner) approves it as today. Phones still approve only a
>       joiner that declares `mac` and requests no grants (T3-2 unchanged), because `WireMacPairRequest` carries no kind and a phone
>       would show an iPhone joiner as a Mac. Reason: trust is chosen by the user for every new device (§4). Confirmed by the owner,
>       2026-11-11 (decision u, which adds the longer iOS wait, part T-F); the phone-approval narrowing stays a supervisor decision,
>       stated beside u.
> T3-8. (Q2.) A Mac that joins another host by pasting its code refuses, before pinning it, a host whose `Welcome` declares a kind
>       other than `mac` or `cloud`, with "Pair this device from its own side (`hydrangead pair --code`)"; joining a `mac` or `cloud`
>       host is unchanged. Reason: pasting a code chooses to join a Mac or a runner, and any other kind must meet the sheet like
>       every new device. Confirmed by the owner, 2026-11-11 (decision v).
> T3-9. (Q3.) Guest wins. A member pin that receives by gossip a guest entry for the same device, whose grant verifies against a
>       pinned member Mac, becomes that guest at the grant's floor and its connections close; gossip never makes a guest a member,
>       and making a guest a member takes a revoke and a fresh pairing. Reason: guest status overrides everything else. Confirmed
>       by the owner, 2026-11-11 (decision w). *Narrowed in part by T3-13 (2026-11-12):* the sentence that gossip never makes a
>       guest a member stands for a guest the user made (one that holds a grant); a hold, which is a grantless guest pinned
>       because something other than a member Mac introduced the device, becomes a member when a member Mac vouches for it.
> T3-10. (Q4.) Only a member Mac introduces members. A device first learned from a roster whose sender is not pinned as a member of
>       kind `mac` is pinned as a grantless guest at view scope and refused until a Mac confirms it (Confirm makes it a guest at r1;
>       a member takes a fresh pairing); such a sender also cannot change the kind or capabilities of an existing pin.
>       Reason: a node that cannot issue grants cannot choose trust for the user. Confirmed by the owner, 2026-11-11 (decision x);
>       the clause on kind and capabilities stays a supervisor decision, stated beside x. *Extended by T3-13 and T3-15
>       (2026-11-12):* a held device is not refused until Confirm only; it becomes a member when a member Mac vouches for it or
>       when it pairs with this host's code (T3-13), and the clause on kind and capabilities now covers the label and forbids
>       gossip making any pin a `mac` (T3-15).
> T3-11. (Q5.) `leaveMesh`, in the app and in the node, also tombstones every guest pin and closes its connections. Reason: the
>       grant was given by the mesh this Mac is leaving. Confirmed by the owner, 2026-11-11 (decision y).
> T3-12. (Added with decision u, 2026-11-11.) While `ConnectionHandler.helloWelcome` waits for the answer to a pairing ask
>       (`decideInboundPairing`, or `approveMacPairing` for a kind promotion), the accepting host's inbound liveness watchdog does not
>       reap the connection; the node's 120 s deadline on the ask bounds that wait, and the watchdog restarts from the answer.
>       Reason: the joiner sends nothing between its `Hello` and the `Welcome` (`SyncClient` starts its keepalive only after the
>       `Welcome`), so today the host closes a joiner still waiting on the sheet 60 to 80 s after its hello, and decision u's
>       two-minute wait would never be reached. Lands in T-A. Supervisor decision under accepted defaults, 2026-11-11; the owner
>       may overturn. *Refined by T3-16 (2026-11-12):* the wait is also capped at 135 s, and a joiner that left meanwhile is not
>       pinned.
>
> *T3-13 to T3-20 were added on 2026-11-12, after two adversarial reviews of the T3 implementation found defects and three
> workers fixed them. Each is a supervisor decision made while fixing, not an owner decision, and the owner may overturn any of
> them. Where a row narrows or extends an owner decision (u to y), it says so beside it.*
>
> T3-13. A hold ends when a member Mac vouches. A hold is a guest pin with no grant, placed because something other than a member
>       Mac introduced the device (decision x, T3-10); it was never a guest decision by the user. In `MeshRosterMerge.apply`, when
>       a member Mac (a pin that is not a guest, of kind `mac`) sends a held device as a member, on the same terms on which that
>       Mac's introduction of an unknown device is accepted (a `headless` entry needs a sender that advertised `canHoldGuests`),
>       the pin becomes a member at control, taking the kind, capabilities, label and `pairedAt` that Mac sends and keeping the
>       key it holds. A hold also ends when the held device pairs directly with this host's code
>       (`ConnectionHandler.helloWelcome`): the user is asked, Member or Guest, as for a new device, and the static key must match
>       the held one. A non-Mac sender, the held device itself (a guest's roster is ignored whole), and a runner that reconnected
>       declaring `mac` cannot end a hold. A pin that carries a grant is never changed by a member entry. Reason: without this, a
>       Mac that joined through a runner's code, or a Mac first heard of from a runner, stayed a refused guest for good, and the
>       user's own Macs were cut off from each other. **Extends decision x** (a hold is no longer permanent, and no longer waits
>       only for Confirm), and **makes one exception to the sentence under T3-9** (decision w) that gossip never makes a guest a
>       member: a hold is not a guest by the user's decision, so the exception does not touch a guest the user made. Lands in T-A.
>       Supervisor decision, 2026-11-12; the owner may overturn.
> T3-14. A revocation outlives a re-pairing. Re-pairing a device no longer clears its tombstone in the paired-device stores
>       (`InMemoryPairedDeviceStore.upsert`, `FilePairedDeviceStore.upsert`): the tombstone and the newer pin coexist, the newer
>       pin wins, and the tombstone keeps being gossiped. For a guest entry, the time compared with a tombstone is the earlier of
>       its unsigned `pairedAt` and its grant's signed `grantedAtMilliseconds`, so a grant signed before a known revocation is
>       dropped wherever it is offered; a pin made from gossip is never dated after its grant's signed time (a hold is never dated
>       after now). Reason: a Mac that was offline for a revoke and a re-pair still held the old grant, and on reconnecting its
>       gossip restored the revoked, wider rights on every other Mac, or demoted a device re-paired as a member. No wire or file
>       format change; build 1042 drops a kept tombstone at its next upsert. Still open: if every Mac that saw a revocation loses
>       its store, the replay is possible again (closing it needs a revision floor in the store or on the wire); member entries
>       still rest on an unsigned `pairedAt`, accepted because only a member Mac introduces members; tombstones are never pruned
>       (one per device ever revoked). No owner decision is changed (decision w, guest wins, and the rule that tombstones dominate
>       both stand). Lands in T-A. Supervisor decision, 2026-11-12; the owner may overturn.
> T3-15. Becoming a Mac always asks. Any change of a pin's kind to `mac` on reconnect asks the user through the existing
>       promotion ask (`ConnectionHandler.helloWelcome`, `approveMacPairing`), `cloud` to `mac` included, which was silent because
>       both kinds own sessions. Gossip never changes an existing pin's kind to `mac`, whoever sends it (one exception, T3-13:
>       ending a hold takes the kind the vouching member Mac sends, as its introduction of an unknown device would). Only a member Mac may
>       change an existing pin's label, kind or capabilities. Reason: `mac` now carries the power to introduce members and to sign
>       grants, so a compromised runner could give itself that power by reconnecting with another kind. Cost: a device approved as
>       a Mac on one Mac is asked about again on each other Mac when it connects. **Extends the clause kept beside decision x**
>       (a sender that is not a member Mac cannot change the kind or capabilities of an existing pin): it now covers the label
>       too, and a member Mac cannot make a pin a `mac` by gossip either. Lands in T-A. Supervisor decision, 2026-11-12; the
>       owner may overturn.
> T3-16. The pairing wait is bounded, and a joiner that left is not pinned. **Refines T3-12** (and leaves decision u's two-minute
>       wait as it is): `ConnectionHandler` caps its wait for the pairing answer at 135 s, just above the node's 120 s, and reads
>       the cap as a decline; after the answer it checks that the joiner is still connected before pinning it or consuming the
>       code. Reason: T3-12 left the wait bounded only by the bridge, so an embedder whose bridge never answered held the
>       connection open for ever, and a joiner that gave up while the user decided was still pinned. Lands in T-A. Supervisor
>       decision, 2026-11-12; the owner may overturn.
> T3-17. Reauthorization closes guests, not tombstoned members. `SyncHost.reauthorizeGuests()` closes a connection welcomed as a
>       guest whose pin is gone, revised or no longer a guest; a connection welcomed as a member whose pin became a guest; and a
>       connection whose pin's static key changed. A connection welcomed as a member whose pin was only tombstoned stays open until
>       the peer disconnects, as before T3, so that the roster carrying the tombstone still reaches it. Reason: the leave gossip
>       was otherwise lost whenever a guest existed. Keeps decision y workable and changes none of it. Lands in T-A. Supervisor
>       decision, 2026-11-12; the owner may overturn.
> T3-18. Broadcasts to a guest are decided per connection. `ConnectionHandler.guestBroadcast` keeps per-connection sets of
>       sessions visible and hidden to the guest, rebuilt from every filtered list sent to it, and caches the project keys; a
>       session of unknown visibility is looked up once, off the fan-out path, and is not sent until known. Reason: a guest
>       holding `mesh.view` otherwise made every status broadcast to members wait on a scan of the session list. §7.1.2's
>       definition of "visible" changes accordingly. Lands in T-A. Supervisor decision, 2026-11-12; the owner may overturn.
> T3-19. The app's sender rule. Every sender-attributed entry point in the app refuses a guest and an unknown sender, resolving
>       the pin from the authoritative paired-device store while the server runs (`AppStore.senderPinStanding`), and logs an
>       unknown sender as unknown. The credential receive paths refuse guests by the same store. `landCredentialUpdate` refuses a
>       guest sender; `sealCredentials` seals nothing unless the requester resolves to a member pin. `leaveMesh` revokes guests
>       first, then members, then gossips. `MacPairRequest`'s default kind preselects Guest; the legacy
>       `answerPendingMacPairing(true)` answers Member only for a request that preselects Member; a pairing request left
>       submitting is closed after 150 s. `transferDestinations(for:)` offers a remote peer only when this Mac pins it as a member,
>       which is a deliberate change for members: a Mac not yet pinned here is not offered for a moment. Reason: the app's
>       projection trails the node's store by one fold, so a guest just paired, or a member just made a guest by gossip, read as a
>       member at the app's backstops. Leaves decision u's preselection (Member for `mac` or `iphone` with no requested rights)
>       and decision y's leave unchanged. Lands in T-C and T-D. Supervisor decision, 2026-11-12; the owner may overturn.
> T3-20. The sheet. The pairing sheet is presented app-wide (from `RootView`, and the main window is opened from the menu-bar
>       extra's label when none exists), not only from the pairing QR sheet. Member is never the default key. Only rights this
>       build acts on start ticked; rights the device asked for that this build does not know are counted, never shown or signed.
>       A stale Edit or Confirm sheet refuses to save when the grant's revision changed on another Mac. The Leave message says
>       guests are revoked on this Mac and on the Macs connected at that moment. Reason: a phone's "Add a device" opens a pairing
>       window with no QR sheet, so a request from it never reached the user; and a ticked right is signed into the grant, so one
>       this build ignores would start working in a later build without the user looking again. **Narrows nothing in decision u**
>       (which asks for a preselection, and the preselection is unchanged); **narrows the wording of decision y** to what the mesh
>       can do (a Mac that is not connected at that moment does not hear of it, and the user pairs the guest again from a Mac that
>       stays). Lands in T-E.
>       Supervisor decision, 2026-11-12; the owner may overturn.
>
> *Added 2026-11-14, after the vault V3 planning pass and its critic found a defect in the code of T3-15:*
>
> T3-21. Auto-approve never answers a promotion to `mac`. **Completes T3-15.** On a node whose `inboundPairingPolicy` is
>       `autoApprove`, the promotion path (`helloWelcome`, `approveMacPairing`, `requestInboundMacApproval`) declines a change of a
>       pin's kind to `mac` without asking; a person can still re-pair the device. And `hydrangead` refuses to start with kind `mac`
>       together with auto-approve. First pairings that present a live pairing code stay automatic, so runner provisioning keeps
>       working. Reason: `nucleicd` sets auto-approve, and `hydrangead` can be configured with it, and on such a node
>       `requestInboundPairing` answers `.member` before it looks at the pairing window, so an already-paired device could
>       reconnect declaring `mac` and be promoted with nobody asked. That breaks T3-15 ("becoming a Mac always asks") and lets the
>       device introduce members and sign grants. LANDED in `04ff42231a` (2026-11-14), before T4 and V3
>       (the vault plan calls it K0, §6.2.3). Changes no owner decision. Supervisor decision, 2026-11-14; the owner may overturn.
>
> *Added 2026-11-14, during T4's wave (landed in `5883d03b19`); each is a supervisor decision and the owner may overturn it:*
>
> T3-22. A guest's view fails closed while its project keys are stale. After a known change of a host's project set, a guest
>       whose grant names projects receives nothing that depends on its key set until a read of the keys that STARTED after the
>       change has been applied; then it gets a filtered session list and a dashboard. Reason: §7.2 moved the key read off the
>       broadcast path, which alone would leave a window in which a guest still saw a session whose project had just left its
>       set. Goes beyond §7.2. Built in `ConnectionHandler` (`guestKeysStale`) and `SyncHost` (a read generation); log line V14.
> T3-23. Programs approved before T4 without named rights lose `mesh.view` by a one-time migration of the daemon's client
>       registry (file version 2). It drops the right from a record whose rights equal the former default set and whose decider is
>       neither `legacy` nor `bootstrap`; legacy and bootstrap clients keep it. Reason: it applies owner decision ae to existing
>       approvals; before T4 no command checked the right, so nobody had been granted it knowingly. A record approved by name
>       with exactly the former default set cannot be told apart and loses it too; the daemon logs each one.
> T3-24. `repoKey` is also set for a guest that is granted all projects. For a project with no root commit the key is derived
>       from its remote, so such a guest learns the remote; it already sees every project and transcript. **Decided by the owner,
>       2026-11-15 (decision ah): keep as built.** It was put to the owner because decision ac names a guest's filtered list.
> T3-25. When a local program disconnects, only its mesh reads are cancelled; every other control request runs to completion as
>       before. `sessionEvents` (T1) still ignores cancellation: open.
> T3-26. No new control error codes without the owner: an unsupported host and a timeout both answer `failed`, told apart by the
>       message. **Decided by the owner, 2026-11-15 (decision ag): add both codes**, `hostNotConnected` and `timedOut`, approved
>       and not built; T5 builds them, and the rule above describes T4 as built.
>
> *Added 2026-11-15, with T5's work breakdown (§7.3), after a critic checked its draft against the code at `23ee276d8`; each is a
> supervisor decision and the owner may overturn it:*
>
> T3-27. All fourteen must-change items of the critic's report (M1 to M14) are taken as it proposed, with the choices of T3-28 to
>       T3-34; §7.3.14 says where each is answered.
> T3-28. The control error codes of decision ag mean what their names say: `hostNotConnected` when the named host is not connected
>       to this daemon (T4's mesh commands answer `nodeUnavailable` for that today and move to `hostNotConnected`; T4 is in no build
>       that has shipped); `nodeUnavailable` keeps its meaning, the daemon's own node not being available; `timedOut` when a request
>       to a connected host timed out; a connected host that does not serve the request stays `failed` with its message, and no
>       third code is added (the draft's question TQ7 is closed, not asked). Reason: the owner approved the two codes on a question
>       that named a disconnected host and a timeout.
> T3-29. For every daemon, member or guest, `meshDispatch` is a ranked direct start; T5 has no parking, no dispatch store and no
>       source delegate on the daemon. The delegate split of §6 item 8 is built in T5 as API only, because T7 needs it; the
>       daemon's source delegate and parking move to T7, when the daemon has projects. **Departs from §7's wording of T5** ("daemon
>       dispatch store, `meshDispatch` and `meshDispatches`"). Reason: a parked row on a daemon never drains (its migration port
>       returns no contexts) and nothing on a daemon can supply the project descriptor a parked dispatch needs.
> T3-30. The part that owns the launch profile (B-4b) has `hydrangea/Plugins/HydrangeaPluginClaude` in scope for the setting-sources
>       option (M3). The app sets it through the existing `RunSpec.extraArgs` and its own `runSpec(forResume:)`, so no new public
>       declaration of the plugin is needed and none is proposed.
> T3-31. Should-change items S-a to S-m are taken: no admission tickets; B-4 split into B-4a (the only writer of `AppStore.swift`)
>       and B-4b; existing control reply bodies reused where a reply means what the local verb's means; per-guest limits of 4
>       running tainted sessions and 30 starts per hour, refusal `guestStartLimit`, put to the owner as TQ9 with these as the
>       default; the remaining items as listed in §7.3.14. A local program steers (input, interrupt, stop, listing and answering
>       approvals) only the mesh sessions it started, unless it holds `sessions.all` or `operator`, as §3.2 says for the daemon's own
>       sessions (M2). On the Mac, a guest steers a session it started by `mesh.dispatch` and its own started-by check, not by
>       `mesh.view`; reading a transcript needs `mesh.view` (S-g). T5's log lines are the J series, which collides with no ID in the
>       plans.
> T3-32. Control corpus fixtures follow the corpus README: `reply/welcome` is regenerated when tags are added, as T1 and T4 did; every
>       other existing vector stays byte-identical; there is no `reply/welcome-t5`. The vault's V4 breakdown follows the same rule.
> T3-33. Forced trace follows the approved text (gateway L4, D3, G-W2): a closed readiness reason `traceUnavailable` refuses a guest
>       start unless node-wide trace recording is on. Not an owner question: it is one more condition under which guest starts stay
>       refused, and T5b ships closed until E1, E4 and trace are in place if the owner keeps TQ2's default.
> T3-34. `GatewayStartProof` ships without its `mandate` field until G6 adds it as an additive key (the type `GatewayMandate` does not
>       exist); a `mandate` proof is refused `mandateUnsupported`. The owner is told; it is not a question (the draft's TQ8).
> T3-35. Order with other waves: vault companion item E1 first (owner decision j, 2026-11-11), then T5a, then vault wave V4, then T5b
>       (after E4 too if the owner keeps TQ2's default). T5 is written against the tree as it is; §7.3.6 names each file shared with
>       other waves and what is re-read before T5b's parts are dispatched. **Decided by the owner, 2026-11-15 (decision ai):** the
>       order is 'E1, T5a, V4, then T5b', and the vault plan's proxy-secret wave and the egress policy E4 are built before T5b, so
>       that T5b can open when it lands; their exact place between V4 and T5b is the supervisor's to place.
> T3-36. T5 is sized per part with integration and three review rounds counted: T5a about 6.5 eng-days, T5b about 16.75 (§7.3.12).
>       Gateway G4 shrinks by about 3 days because its Mac half is in T5b. §7's totals and the tracker change when the owner accepts
>       the size, as T4's did. **Accepted 2026-11-15** by the owner's standing decision 'Accept; size at breakdown': T5 is 23.25
>       (9.5 until then), the daemon's source delegate and parking add about 1.5 to T7, and §7's totals and §12 carry the figures.

**History.** SDK plan decision 2026-08-12 (KG `HydrangeaSDKPlan` obs 358): "Nucleic is to become a GUI client of the Hydrangea
system". 2026-08-14 (obs 690): `hydrangead` as a reverse-RPC companion executor, superseded on 2026-10-08 by plugins in the SDK
(D1 plan inputs). D2 kept the app's in-process node (`PLAN:1969-1971`). This plan makes the 2026-08-12 direction concrete and
dates it.

---

## 1. Goal, non-goals and tenants

**Goal.** Any program on any machine the user controls, or that the user explicitly admits, reaches the user's mesh through a
Hydrangea node with exactly the rights the user granted, and nothing more. On a Mac that runs Nucleic, the program and the app
coexist without wedging each other's store, locks, ports or git. Stage 2 makes that Mac one device, not two.

**Tenants and attach modes.** A *tenant* is a program that uses Hydrangea on a machine. It attaches one of three ways:

| Mode | How | Mesh identity | Stage |
|---|---|---|---|
| A. Client of a shared daemon | connects to the local `hydrangead` control socket | the daemon's device; clients are told apart locally (§3.2) | 1 (and the app itself in 2) |
| B. Own daemon | runs its own `hydrangead` with its own `persistenceRoot` | its own device | 1 |
| C. Embedded node | links `HydrangeaNode` with `HydrangeaPersistenceRuntime.live(root:)` | its own device | 1 |

All three meet the mesh as a `headless` device (§3.4). Rights attach to the *device*; a daemon in mode A divides its device's
rights among its local clients by its own client policy (§3.2), so two products on one daemon are one guest to the Macs.

**Non-goals.** iPhones are unchanged. No multi-user Mac (two macOS accounts sharing one daemon) beyond what `control.allowedGroups`
already allows. No remote control socket: the control endpoint stays local; a remote program pairs over the mesh. No delegated or
sub-identity keys (one device, one static key, as today). No change to the Noise handshake, the relay, or `protocol-abi` vectors
that exist today (every wire change is additive, §6). The vault's own storage, UI and sync are the vault plan's. Stage 2 does not
move product state (projects, transcripts, Orchestra, nvrsion) into the SDK; it moves the node's process boundary.
Added 2026-11-11: the external agent gateway (`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`, Track G) is a separate device paired as a
guest over the mesh; it adds no remote control socket.

## 2. Current behaviour (verified at 276df7bdee)

**File key.** App: `Sources/NucleicCore/`; daemon: `hydrangea/Sources/{hydrangead,HydrangeadCore,HydrangeadControl}/`; mesh:
`hydrangea/Sources/HydrangeaMesh/`; node: `hydrangea/Sources/HydrangeaNode/`; wire: `hydrangea/Sources/HydrangeaProtocol/Sync/`.
D1 = `HYDRANGEA_HYDRANGEAD_D1_PLAN.md`; PLAN = `HYDRANGEA_PLATFORM_PLAN.md`; SDK = `HYDRANGEA_SDK_DESIGN.md`; S = `HYDRANGEA_SHARED_STATE_S_PLAN.md`;
PAIRING = `docs/MAC_TO_MAC_PAIRING_DESIGN.md`; SHARDING = `HYDRANGEA_SHARDING.md`.

**The app's node is in-process and has no local door.**
- `AppStore.hydrangeaNodeForStart` builds `HydrangeaNode` with profile `.full`; the app is every delegate
  (`AppStore+HydrangeaNode.swift:333-468`). The node borrows the app's one `lockManager` and `mirrorStore`; the comment at
  `:425-430` makes a second lock table a compile error ("`lockEngine` is deliberately undefaulted upstream").
- The app exposes no local IPC into its node. Its control sockets (`<dataRoot>/run/<container>.sock`, `ControlSocketServer`,
  HTTP/1.1 over NIO, a bearer token per lease, a flock claim per path, `peer_pid` as telemetry only, KG `ControlSocketUnixClaim`)
  serve agent containers, leased by `NucleicToolEndpoint`.

**`hydrangead` is a real daemon with a single-tenant control socket.**
- It composes a workspace host, the SDK `ToolEndpointServer` on `tools.sock`, `WorkspaceExecAdapter`, the four agent plugins,
  `HydrangeadSessionController` and its own headless node (profile `.headless`, `alwaysOnHint` true, `dispatch` nil, a fail-closed
  empty durability source, and presence kind `cloud` by default, `HydrangeadConfiguration.swift:133`) (KG `Hydrangead` obs 4157; D1 §3.2-§3.17). Version 0.4.0; a `.deb` and systemd unit; a launchd plist at
  `hydrangea/packaging/launchd/xyz.blakeslee.hydrangea.hydrangead.plist`, a system LaunchDaemon as `_hydrangead`, "Not exercised
  on macOS in slice 7".
- Control v1 at `runtimeDirectory/control.sock`: a 4-byte length, then one deterministic CBOR map `{t, id, body}`; `hello`
  (whose `client` is "a free-form client name for the daemon's log", `ControlMessages.swift:37-49`) and `welcome`; 20 request tags
  incl. `sessionEvents` (long-poll); corpus `hydrangea/fixtures/hydrangead-control/v1` (each vector as `.cbor.hex` and `.json`).
  Auth is kernel peer credentials (`SO_PEERCRED`, `LOCAL_PEERCRED`): own euid or `control.allowedGroups`; socket 0600 or 0660; no
  token (D1 §3.5); `welcome.peer` already echoes uid, gid, pid and the grant (`sameUser` or `group`). Every connected caller sees and may act on every session, lease and approval.
- Gaps that matter here: `HydrangeadNodeControl` throws `unsupported` for `releaseLocks`, `createProject` and `integrate`
  (`HydrangeadNodeControl.swift:99`, `:114-115`, `:128-129`); there are no projects or worktrees; `publishPresenceNow` returns early
  without a dispatch delegate (`HydrangeaNodePresence.swift:21-24`), so no runner card; an inbound `startChat` with a `requestID`
  answers "This host can't accept mesh dispatches." (`HydrangeaNodeDispatch.swift:467`, `HydrangeaServerBridgeAdapter.swift:552`,
  `SyncHostBridge.swift:692`); `startChatDirect` (the phone path) works. `HydrangeadContainerExecProvider` exists only on rung 2
  (hydrangeaOS kernel gate, uid 0, crun; KG obs 4229), so a Darwin `hydrangead` places every session on the host. Run leases (C5
  P11) host a borrower's run on rung 2 only. `nucleicd`, the full-AppStore headless host, is what D2 retires.
- The node already folds what a view needs: `HydrangeaNode.Event.peersChanged(HydrangeaPeerSnapshot)` carries one `MeshPeer` per
  peer with `kind`, `grantedScope`, `sessions: [WireSessionSummary]`, `dashboard` and `appFacets`
  (`HydrangeaNodeClient.swift:9-33`, `:212-214`), plus `runnerPresenceChanged`; the facade has `openRemoteSession`, `openLiveView`,
  `sendRemoteInput`, `sendCommand` and `startDirectChat`. `hydrangead` consumes none of these today (its only `for await` drains
  gate events, `HydrangeadDaemon.swift:284`).

**Identity and trust.**
- One device is one Curve25519 static key plus one Ed25519 signing key (`SecureChannel.swift:13-41`); `hostID` = SHA-256 of the
  static key; pairing pins it (Noise IK, XXpsk0). The app keeps its identity in the data-protection Keychain (access group
  `L7UDTQ6F5W.xyz.blakeslee.nucleic`, `KeychainOwnedAccess.swift:39`) with a 0600 mirror; `hydrangead` and embedded nodes keep
  0600 files under their own root (`HydrangeaPersistenceRuntime.live(root:)`; KG obs 4256). Two identities over one store wedge
  every lock, because the lock ledger is single-writer and stamped with the writing host ID (SHARDING §17.2, §17.3).
- `PeerKind` is an **open** `RawRepresentable` string with `mac`, `iphone`, `cloud`; an unknown kind decodes to its raw value;
  `canOwnSessions` is `mac || cloud` (`PeerTypes.swift:6-26`). It is self-declared in `Hello.deviceKind`.
- `DeviceScope` is a **closed** `String` enum `view < approve < control` (`WireMessages.swift:28-41`): a new case throws on decode
  in every older build. It is granted at pairing and gates every verb; session transfer needs control plus `canOwnSessions`.
- **Roster trust is transitive.** `MeshRosterMerge.apply` auto-pins any unknown member a trusted peer introduces **at control
  scope** ("matching a directly-paired Mac"), lets gossip update an existing pin's `kind` and capabilities, and checks
  `hostID == sha256(staticKey)` only for kinds that `canOwnSessions` (`MeshRosterMerge.swift:17-27`, `:49-53`, `:62-65`, `:84-93`).
  Every host pushes its whole roster (members and tombstones) to every client that advertises `canSyncRoster`
  (`ConnectionHandler.swift:660-665`, `SyncHost.swift:1064-1089`). Pairing into any member joins the whole group.
- `WireCapabilities` is a closed struct of ~44 Bools (`WireMessages.swift:173`). Under `OwnerCapabilityGating` (KG obs 3190), product
  verbs advertise in the Nucleic facet `com.nucleic.commands`, and SDK bits change only with owner approval. `BackendID` is a closed
  wire enum (`.acp` is the third-party escape hatch). `CredentialKind` is an open `RawRepresentable` string
  (`RunnerMessages.swift:341-364`).

**Data, and what is single-process.**
- `NucleicPaths.dataRoot` (`~/Library/Application Support/Nucleic`): `nucleic.sqlite` (GRDB `DatabasePool`: sessions, resuscitation
  activation, cast, legacy dispatch, `nash_event`), the Hydrangea store (`carbon/` or `hydrangea/store`: encrypted shards,
  `heads.json`, retention, dispatch `queue.json`, the lock ledger, key custody), per-project `knowledge.sqlite`.
- In-process actors with no cross-process lock: `HydrangeaShardStore`, the GC window, the sync lease, the compaction ledger. Key
  custody uses flock plus a per-process coordinator (KG `HydrangeaKeyCustody` obs 2603). `GitSpawnGate` (max 6) is process-wide
  (`HydrangeaCore/Support/GitRunner.swift:1553`). Lanes assume one owner per worktree path.

**What a paired peer gets, by scope and kind.** View: the session list, `sessionUpdated`, `streamTranscript`, dashboards. Runner
presence cards ride the cast. Lanes need `canFollowLanes` and Mac kind (B9 §3.3). S3 project settings come from Mac senders only;
S1/S2 views answer `.forbidden` unless the opener is `.mac` or `.cloud` (S §3). Retention roots, workspace leases, durability shards
(placement members, `canServeHydrangea`). Credentials seal only to recipients with `kind.canOwnSessions`, then by an exact-kind switch
(`AppStore.managedCredentialKinds`, `AppStore.swift:25560-25570`): Macs get the Git bundle and `macSyncedKinds`
(`CredentialLineage.swift:21-23`), `.cloud` runners the Git bundle and, when offered, the project-key bundle, and any other kind
nothing; runners pull provider logins with their own `credentialNeeded` (KG `ManagedGitDeviceConvergence` obs 1751); Git bundles and Track S records come from Mac senders;
`hydrangead` refuses `hydrangeaProjectKeyBundle` (KG `HydrangeadCredentialDelegate` obs 4721) and takes per-dispatch keys only
through the consent path (KG `PerDispatchProjectKeyDelivery`).

**Dispatch.** `HydrangeaNode.dispatch(chat:)` ranks `RunnerPresence` cards (`MeshDispatchScorer`), parks in `FileMeshDispatchStore`
and sends `startChat` with a `requestID`. It needs a whole `HydrangeaDispatchDelegate` (`runDispatchedChat`, `materializeProject`,
`placementFacts`, `recaptureForDispatch`, `presenceCard`, `dispatchStore`, `rebalanceCandidates`, `didRebalanceSession`; only
`canMaterializeProjectsNow` and `sealProjectKeys` have defaults, `HydrangeaDispatchDelegate.swift:63-139`). Inbound needs control
scope. There is no pull or claim model.

**Same-machine collisions.** The app's LAN port lives in UserDefaults `nucleic.sync.lanPort` behind a channel-scoped stable port
(PAIRING §3); `hydrangead` keeps `<root>/hydrangea/legacy/lan-port` (KG obs 4358); a second process on a taken port gets an
ephemeral one. Bonjour is Darwin-only (SDK §11). Control-socket paths are flock-claimed. The Keychain group needs Team-ID signing,
so a third-party binary cannot read the app's identity or escrowed keys. The app is not App-Sandboxed, so any same-user process
reads its files. The `hydrangea` package (incl. `hydrangead`) builds on Linux; `NucleicCore` (projects, worktrees,
`SessionController` transcript writers) does not.

## 3. Design: Stage 1 (separate devices; `hydrangead` as the shared local daemon)

### 3.1 Shape

```
  same machine                                   the user's mesh
  +------------------------------+
  | product A -+                 |   Noise IK    +-----------+
  | product B -+- control.sock - hydrangead -----+ octopus   |  (member Mac, Nucleic)
  | script   --+  (+ json.sock)  |  (guest,      | atlas     |  (member Mac, Nucleic)
  |                              |   headless)   | iPhone    |
  | Nucleic.app (own node) ------+---------------+           |
  +------------------------------+               +-----------+
```

The app's node and `hydrangead` are two devices that pair like any other two (loopback works: the app's listener binds every
interface). A product that embeds a node (mode C) is a third device. Nothing in Stage 1 lets two processes open one store.

### 3.2 Multi-client control socket

- **Client identity.** Kernel peer credentials stay the authentication (uid, gids, pid). `hello.client` becomes the *declared
  client name*: a reverse-DNS string (`com.example.agent`), validated `[A-Za-z0-9.-]{1,128}`; a non-conforming legacy string maps to
  `legacy.<sanitized>` and keeps today's behaviour. New optional `hello.clientVersion`. On Darwin the listener also reads the
  peer's audit token (`LOCAL_PEERTOKEN`) and, when a client entry pins a Team ID, checks the peer's code signature against it
  (`SecCodeCopyGuestWithAttributes`, then a designated-requirement check); on Linux `/proc/<pid>/exe` is logged as telemetry only
  (racy, not an authenticator). The `welcome` gains an optional `client` record: the resolved name and the client's rights
  (the grant, `sameUser` or `group`, is already in `welcome.peer`).
- **Client registry and admission.** `<stateDirectory>/clients.json` (0600) lists approved clients: name, allowed uids or groups,
  optional Team ID, and a rights subset of the device's grants (`sessions.own`, `sessions.all`, `mesh.view`, `mesh.dispatch`,
  `runner.admin`, `credentials.status`, `credentials.read`, `pairing.admin`, `operator`). An unknown name from an admitted peer is
  recorded as *pending* and may use only today's v1 verbs, restricted to its own sessions and leases; the mesh verbs answer a new
  error code `clientNotApproved`. The operator approves with `hydrangead clients approve <name> [--rights ...]` (or an
  `operator`-right client calls `clientApprove`). Caps: 64 clients, 8 connections per client, 16 open long-polls per connection,
  256 in all; past a cap, `error busy`. Default config keeps today's single-tenant behaviour for a same-uid caller that sends no
  conforming name, so existing scripts and the runner control plane keep working.
- **Ownership.** Each session and lease records the client that opened it. `sessionInput`, `sessionStop` and `leaseRelease` are
  allowed to the owning client, to a client with `sessions.all`, or to `operator`. `sessions` and `approvals` list the caller's own
  unless it holds `sessions.all`. A client's disconnect releases nothing (sessions survive, as they survive a daemon restart, D1
  finding 29); its leases are released after a 60 s grace unless it reconnects under the same name and uid.
- **Approval routing.** An approval belongs to its session; it is offered to the owning client first and to every `sessions.all`
  client. Resolution keeps PAIRING's invariants: the request ID is the identity and the first decision wins; a later answer gets
  `approvalResolved {outcome: alreadyResolved}`. Approvals for sessions a mesh peer started on this daemon go to `sessions.all`
  clients and to the peer, as today.
- **`sessionEvents` fan-out.** Already cursor-based per reader (D1 §3.12), so N clients read one session independently; the change
  is the per-connection and global long-poll caps and fair wake-up (one wake per append per waiter, no busy re-poll).
- **Pairing verbs** (`pairingOpen`, `pairingRespond`, `pairedDeviceRevoke`) require `pairing.admin`: a product must not admit
  devices to the daemon it shares with another product.

### 3.3 Grants: why grant bits and not more scopes

Extending `DeviceScope` fails twice: it is a closed enum, so a new raw value throws in every older build's `PairedDevice`, `Hello`
(`scopeClaim`) and `Welcome` (`grantedScope`) decode (roster `MeshMember`s carry no scope); and its total order cannot say "receive credentials but not dispatch". So `DeviceScope` stays the coarse floor
every verb already checks, and a guest carries an additional set of **grants**, an open `RawRepresentable` string set like
`PeerKind`:

| Right (decision 2) | Grant | Scope floor on the serving Mac | What it opens |
|---|---|---|---|
| View | `mesh.view` | `view` | session lists, transcripts, dashboards, presence, the guest-safe shared values, read-only project settings, for the granted projects |
| Dispatch | `mesh.dispatch` | `control` | `startChatDirect`, `startChat` with a `requestID`, input, interrupt, stop, approvals on sessions it started |
| Runner | `mesh.runner` | `control` | being ranked as a runner, receiving sealed project keys per dispatch on consent and Git bundles for those projects, owning dispatched sessions |
| Receive credentials | `credentials.receive` | `approve` | sealed credentials of the kinds listed in the grant (§3.9) |

A grant also carries `projects` (a list of repo identities, the S3 key, or `all`) and, for `credentials.receive`, `kinds`. A
member's pin has no grants and behaves exactly as today. A guest's scope floor is the highest floor its grants need.

*Update 2026-11-11 (owner decision D6):* a fifth grant, `workspace.lease`, is decided for machine lending and is specified with the
gateway plan's G-W3. T2 landed `DeviceGrant` as an open string set, so the new value decodes on T2 and later builds and fails
closed there until a Mac's lease grantor honours it, and Macs on older builds fail closed. The exact semantics return after the
G0 spike. *Corrected 2026-11-13: G0 is done (2026-11-11); the semantics are written up as G-W3 (gateway plan §6.2), still
proposed until its wave, G7; the owner decided two of its questions on 2026-11-12 (D11, D12). A sixth value was decided the
same day (D13, §6 note); corrected 2026-11-14 (D15, WQ9): the value is `confirm.exempt`, held by a guest that needs no Mac-signed
approval for dispatch and lending, and replaces the `confirm.required` first named.*

**Trust decides, not kind.** `Hello.deviceKind` is self-declared, so a third-party program can claim `cloud` or `mac`. A guest's
rights are its grants and nothing its declared kind would otherwise imply; §3.4 lists the recipient sites where guest status
overrides kind.

**The grant record.** `GuestGrant {deviceID, grants, projects, kinds, revision, grantedBy, grantedAtMilliseconds, signature}` (the
time field as built in T2; this line said `grantedAt` until 2026-11-13): canonical CBOR,
signed with the granting Mac's Ed25519 signing key. Any member Mac verifies it against `grantedBy`'s pinned signing key, so a guest
cannot forge or widen its own grant through gossip, and every Mac enforces the same grant without a shared database. A higher
`revision` from any member Mac replaces a lower one; a revocation is a tombstone, which dominates as today. Edits happen on any
member Mac (decision 6). *Corrected 2026-11-13 (T3-14, built in T3): a tombstone dominates every entry paired or granted before it,
but a re-pairing made after it wins; the stores keep the tombstone beside the newer pin and keep gossiping it, and a guest entry's
time is the earlier of its `pairedAt` and its grant's signed `grantedAtMilliseconds`.*

### 3.4 The `headless` device kind

- **New raw value `PeerKind.headless`** for every non-app node that is not the owner's Hydrangea Cloud runner (which stays
  `.cloud`). Today `hydrangead`'s `node.kind` defaults to `cloud` (§2); from T2 the default is `headless` (owner decision e), and the
  owner's runner boxes keep `cloud` only by setting `node.kind = cloud` explicitly, a one-line config change each, which exact-`.cloud`
  project-key delivery depends on. It is an open
  string, so an old build decodes it, labels it "Headless" through `displayName`'s default branch and
  treats it as not owning sessions: fail-closed (no transfer, no Git bundle, no credential).
  *Correction 2026-11-10 (decision l, second round): 'from T2 the default is `headless`' holds for fresh installs only. An install
  that already has an identity and no `node.kind` keeps `cloud` and logs a warning (sticky kind, recorded in
  `<stateDirectory>/node-kind`), so the owner's runner boxes need no config change; boxes running `nucleicd` are unaffected.*
- **Trust is a separate axis:** `trust: member | guest` on `PairedDevice` and `MeshMember` (absent means member). The owner's own
  headless box may be paired as a member at control scope, exactly as a `hydrangead` is today; a third-party product is paired as a
  guest. The pairing sheet asks member or guest for **every** new device, whatever kind it declares, and defaults to guest for
  anything that is not a Mac the user recognises (§4).
- **Guest overrides kind at every recipient site.** For a guest, a declared `mac` or `cloud` counts for nothing: `mayOwnSessions`
  (below); `managedCredentialKinds` and the exact-`.cloud` project-key and Git bundle delivery (`HydrangeaCredentialDelegate`), which
  check trust before kind and give a guest only what its grant names (§3.9); session transfer (a guest is never a transfer target;
  it owns only sessions dispatched to it under `mesh.runner`); dispatch acceptance (a guest's card is ranked only with `mesh.runner`);
  lane and mirror serving (never, whatever the kind); and the vault's automatic admission of executor classes (only on member Macs,
  vault plan §3.4). A device declaring `cloud` and paired as a guest with no grants receives no bundle, no keys and no transfer.
- **Owning sessions.** New builds compute `PairedDevice.mayOwnSessions`: for a member, true for `kind.canOwnSessions` or a `headless`
  kind; for a guest, true only when it holds `mesh.runner`, whatever its kind. Every site that tests `kind.canOwnSessions` for a
  *recipient* (transfer, Git bundles, credential recipients, durability placement) moves to it. `PeerKind.canOwnSessions` itself is
  unchanged, so old builds stay fail-closed.
- **Forged identity check.** The roster's `hostID == sha256(staticKey)` check is extended to `headless` (its device ID is a key
  hash), closing the hole that unknown kinds skip it today (`MeshRosterMerge.swift:49-53`).

### 3.5 Trust boundary: guest roster entries

Today one guest paired at any Mac would be auto-pinned at control scope on every Mac, and its own pairings (another Nucleic install,
another product) would union into the user's mesh. Guest entries block that:

1. **A guest never introduces.** `MeshRosterMerge.apply` ignores every member and tombstone in a push whose sender is a guest. A
   guest's own pins stay local to it, so pairing the guest with install B never joins B to the user's mesh, nor the user's mesh to B.
2. **A guest is never auto-pinned at control.** A guest member introduced by a member Mac is pinned with `trust: guest`, its
   verified `GuestGrant`, and the scope floor the grant implies. A member without a valid grant signature is dropped and logged.
3. **Kind and trust are pinned.** Gossip may update a guest's label and addresses, never its `kind`, `trust` or grant (only a
   newer signed grant changes the grant).
4. **A guest sees a filtered roster.** It receives members of kind `mac` (and `cloud` when it holds `mesh.runner`) with their keys
   and addresses, so it can dial them; never phones, other guests, tombstones or relay tokens of other members. Its relay
   membership comes from the Macs it dials, as today.
5. **No group admission from a guest.** A guest's pairing window admits devices to the guest only; members never learn them.
6. **Excluded paths.** A guest is never served lanes or mirrors (Mac only, B9 §3.3), S1 files or S2 values beyond the guest-safe
   set, retention roots, or durability shards; it is never a durability placement member (decision 15) and never a standby.
7. **Old builds.** A member Mac whose welcome lacks the new `canHoldGuests` bit never receives a guest in a roster push: each host
   filters its push per recipient. A guest is therefore served only by Macs that understand guests; an old Mac never auto-pins it
   through gossip. Guests are paired only by Macs on or above the T2 build: the pairing sheet that offers guest exists only there,
   and `hydrangead pair` refuses a Mac whose `Welcome` lacks `canHoldGuests`. A pre-T2 Mac paired *directly* to a guest (a program
   that skips that refusal, and a user who accepts the old alert) still pins it at the requested scope; new builds pin a `headless`
   member introduced by a sender without `canHoldGuests` as a guest with no grants until it is confirmed on a T2 Mac (§10).
   *Correction 2026-11-10 (decision n, second round): `hydrangead pair` refuses a host whose `Welcome` lacks `canHoldGuests` only
   when grants are requested (`--request`); a pairing that asks for none proceeds.*
8. **Cast channels and live views are filtered per recipient.** `vault.audit` admits a guest holding `credentials.receive` and sends
   it only the audit events for fills it requested or executed; members receive all. The vault's `org.hydrangea.vault.fill` live view
   admits a holder of `credentials.receive` without control scope (vault plan §3.3, §3.4).

Blocked, in sum: transitive trust, roster disclosure, self-escalation of kind or grant, and every Mac-only data path. Not blocked
(by design, decision 2): what the user granted, which for `credentials.receive` is plaintext secrets off the Mac.

### 3.6 View

The serving side already exists: a Mac serves sessions, transcripts and dashboards at `view`. The work is (a) the Mac filtering
by grant and project for guests, and (b) `hydrangead` exposing what its node already folds.

- **On the Mac** (`ConnectionHandler`, `SyncHostBridge`, live-view routing): for a guest with `mesh.view`, the session list,
  `sessionUpdated`, `streamTranscript`, dashboards and `openRemoteSession` are filtered to the grant's projects; a session whose
  project has no repo identity is hidden from a project-scoped guest. Presence cards are shown whole (decision 3 covers hiding
  them). S2: the producer answers a guest only for keys classified `guestShareable` (theme and display keys, none that run code);
  S3: read-only records for granted projects with executable keys (`setupScript`, hooks) stripped. Without `mesh.view` a guest gets
  none of these.
- **On `hydrangead`**, new control verbs (`mesh.view` right) over the node's fold: `meshPeers` (devices with kind, trust,
  connected, transport), `meshSessions` (per host, `WireSessionSummary` as is, with a cursor and long-poll for changes),
  `meshTranscript {host, session, after}` (long-poll over `openRemoteSession`), `meshPresence` (runner cards), `meshValues` (guest-safe
  S2) and `meshProjectSettings` (S3, read-only). Bodies reuse wire types, as v1 does (D1 §3.5 "Bodies").

### 3.7 Dispatch

- **Direct.** `meshStartChat {host, project, prompt, backend?, model?}` calls `startDirectChat` on the named Mac and returns the
  created `SessionID` or the Mac's failure text (the phone path, KG `StartChatDirectVerb`); `meshSessionInput`, `meshInterrupt` and
  `meshSessionStop` steer it; `meshApprovals` and `meshApprovalResolve` answer its approvals.
- **Mesh-ranked.** `meshDispatch {project, prompt, constraints}` runs `HydrangeaNode.dispatch(chat:)` on the daemon. The delegate is
  split (Swift SDK API, owner approval): `HydrangeaDispatchSourceDelegate` (`placementFacts`, `dispatchStore`,
  `recaptureForDispatch`) for a node that only sends work, and `HydrangeaDispatchRunnerDelegate` (`runDispatchedChat`,
  `materializeProject`, `presenceCard`, `rebalanceCandidates`, `didRebalanceSession`) for a node that also takes it;
  `HydrangeaDispatchDelegate` becomes their composition, so the app's conformance is unchanged. On a source-only daemon,
  `placementFacts` reports "holds nothing" so the scorer ranks the Macs' cards, `recaptureForDispatch` returns nil (dispatch from the
  project's published branch), and `dispatchStore` is a `FileMeshDispatchStore` in the daemon root. `meshDispatches` lists the
  parked queue and outcomes (`HydrangeaNode.Event.dispatchOutcome`).
- **Mac-side gate.** An inbound start from a guest needs control scope, `mesh.dispatch` and the project in the grant; a guest may
  answer approvals and send input only for sessions it started. The Mac records the authenticated starter in a new optional
  `WireSessionSummary.startedByDeviceID`, so the sidebar shows "Started by <product>".
- **Taint (owner decision D3, 2026-11-11).** Every guest-started session is tainted and runs under the restricted profile (sandboxed
  container required, no host or VM tools, never Auto, egress allowlist, work only on `ext/<connector>/` branches, no publishing),
  for any guest product. The Mac half ships in T5's build, with the gate above, so no Mac build accepts an unrestricted guest
  start. This adds to the scope, grant and project checks approved earlier; it does not replace them. Wire items G-W1
  (`startedByClient`) and G-W2 (the taint behaviour and `WireSessionSummary.tainted`) are to be approved before T5 starts.

### 3.8 Runner

- **Card.** With a runner delegate the daemon publishes a `RunnerPresence` card. A Darwin daemon places sessions on the host (no
  rung 2), so the card gains an optional `isolation: host | container | vm` (§6 item 7), and the scorer can be told to prefer
  isolated runners.
- **Projects and worktrees in `hydrangead`.** A portable `HydrangeadProjects` on `HydrangeaCore` (`GitRunner`, `LaneWorktree`,
  `TransferRepository`): a project is a repo identity plus a clone under `<stateDirectory>/projects/<id8>/`, worktrees under its
  `.nucleic/worktrees/`. Clones come from a Git bundle the dispatching Mac sends (Mac senders only, recipients now
  `mayOwnSessions`) or from the remote with a received `gitCredentialBundle` or `githubToken`. `createProject` and `releaseLocks`
  stop throwing; `integrate` stays unsupported (no merge queue off the Mac). The daemon never adopts an existing checkout, so it
  never shares a worktree path with the app (§3.11).
- **Keys.** Per-dispatch project-key delivery extends to guest runners: the consent grant (`nucleic.hydrangea.projectKeySharing`,
  KG obs 3127) gains guest devices; a guest key is foreign custody (never escrowed, never re-delivered, KG obs 3142); the daemon
  still refuses `hydrangeaProjectKeyBundle`. Consent is prompted per guest per project, as for Macs, with "Trust all projects"
  meaning automatic per-dispatch delivery.
- **Relation to D1, D2 and run leases.** `runDispatchedChat` hands the chat to `HydrangeadSessionController` (which already runs the
  plugins, persists sessions and serves them through `HydrangeadNodeObservation`). The inbound "can't accept mesh dispatches" gap is
  the same one D2 must close to switch the runner image without losing ranked placement, so this wave is shared with D2 and counted
  once. Run leases stay as they are: they host a borrower's run in the borrower's workspace (rung 2), independent of this.

### 3.9 Receive credentials

- **Who.** A device with `credentials.receive`. In new builds the credential recipient filter becomes "`mayOwnSessions`, or the
  verified grant lists this kind", evaluated per kind.
- **Which kinds.** Grantable: `claude-oauth`, `codex-auth`, `grok-auth`, `anthropic-api-key`, `openai-api-key`, `xai-api-key`,
  `github-token`, `git-credential-bundle`, and vault entries, which replicate one kind per entry as `vault-entry/<uuid>` (vault plan
  §3.3). Never grantable: `hydrangea-project-key-bundle` (keys travel per dispatch, §3.8), `grok-config` (no secret) and S's
  `mcp-secret-bundle` unless the vault plan absorbs it.
- **Consent per device**, modelled on `PerDispatchProjectKeyDelivery`: the kinds are chosen in the pairing sheet and are part of the
  signed grant, so every Mac that holds a credential seals it only if the grant names it. For vault entries the grant names the
  pattern `vault-entry/*`, and the vault's own rules still decide each entry: a guest receives `vault-entry/<uuid>` only when it is
  also in that entry's `delivery` list and advertises `canHoldVaultEntries` (vault plan §3.3; `hydrangead` hosts are never in
  `delivery` by default). The grant is the device-level ceiling and the vault's `delivery` the per-entry choice. The prompt shows
  what leaves the Mac in plain words ("product X will be able to use your Claude subscription anywhere").
- **Rotation (platform open question 8).** A guest that refreshes a rotating login rotates the refresh token and logs the user's
  Macs out. Default (decision 4): guests get **access-only** copies of the rotating kinds (the refresh token stripped by each
  plugin's codec), never refresh, and the Mac that granted them re-seals a fresh access token before expiry while the guest is
  connected. API keys and vault entries go as is.
- **Track S rules.** Guest senders are refused: a credential (vault entries included), S3 record or Git bundle from a guest is
  dropped. Member senders keep today's rules (Macs, plus a member runner mirroring its own rotation) and the vault plan's (a member
  `hydrangead` may author vault entries, vault plan §3.2). Recipients widen
  only by grant, as above.
- **Local clients.** A product attached in mode A usually wants the daemon to run agents with the credential, which needs nothing
  new. A product with its own runtime may ask `credentialRead {kind}` for the material; that needs the client right
  `credentials.read` (default off, decision 5), is logged every time, and is never available to a pending client.
- **Revocation** deletes the grant; the guest is told to purge, and Macs stop sealing, but plaintext already delivered cannot be
  recalled. The sheet says so.

### 3.10 Non-Swift clients

Control v1 is CBOR with a Swift client. Recommendation: publish the contract, add a JSON-lines socket, ship two thin clients.

- **Schema.** A CDDL file for every v1 body (`hydrangea/fixtures/hydrangead-control/v1/control.cddl`), checked against the corpus
  in `ControlFixtureTests`. The corpus already holds each vector as `.json` (`ProtocolJSON`), which becomes the normative JSON form.
- **JSON lines.** A sibling `json.sock` beside `control.sock` with the same peer-credential auth, the same handler and the same
  verbs: one JSON object per line in the `.json` fixture form, newline framing and the same 4 MiB cap. Any language reads it with
  its standard library.
- **Reference clients** in Python and TypeScript under `hydrangea/clients/`, generated against the CDDL, each with the `hello`,
  `meshSessions`, `meshTranscript` and `meshStartChat` examples.
- **Rejected for now:** an HTTP adapter (v0 was HTTP and was replaced on purpose; long-poll and ordering are simpler on frames; an
  out-of-tree proxy can add it) and gRPC (a new toolchain for little gain). TCP is never offered: remote programs pair over the
  mesh. Note 2026-11-11: the external agent gateway's remote MCP is not an HTTP adapter of control v1. It is its own surface on a
  separate guest device, and gateway G3 calls the same in-process node view layer that T4 builds for the control verbs.

### 3.11 Same-Mac coexistence (Stage 1)

- **Store roots.** `hydrangead` on a Mac roots at `~/Library/Application Support/Hydrangea/hydrangead` (agent mode) or
  `/var/db/hydrangead` (daemon mode), never under `NucleicPaths.dataRoot`. A new **store-root claim**, an exclusive flock on
  `<root>/hydrangea/owner.lock` holding the host ID and pid, is taken by every node (the app's and the daemon's) before it opens a
  store; a second opener fails with the holder's identity instead of wedging the lock ledger (SHARDING §17.2). `hydrangead` also
  refuses a root that contains a `host-id` other than its own.
- **Ports.** `hydrangead` binds a strict, configured port outside the app's channel-scoped set (`TransportSelection.lanListener`),
  so neither falls back to an ephemeral port that peers cannot reach after a relaunch.
- **Bonjour.** A Darwin `hydrangead` advertises `_nucleic._tcp` under the instance name `<host> (hydrangead)`; peers match by key
  fingerprint, so two services on one host are fine.
- **Git.** `GitSpawnGate` gains a config knob; `hydrangead` defaults to 3 when it finds the app installed on the same Mac, so the
  machine stays near today's 6 concurrent git processes. (Stage 2 makes it moot.)
- **Sockets.** The app's `<dataRoot>/run/*.sock` and the daemon's runtime directory never overlap. Darwin's `sun_path` is 104 bytes,
  so the agent-mode runtime directory is `~/.hydrangea/run` (short), with `--check` failing loudly if a configured path is too long.
- **Keychain.** The daemon keeps 0600 files; it cannot read the app's group and does not try.
- **Projects.** The daemon never registers a project at a path the app holds (§3.8), so lanes keep one owner per worktree path.

### 3.12 launchd on macOS

- **Agent mode (default on a Mac with a user, decision 7).** `hydrangead install --user` writes
  `~/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist` for the `gui/<uid>` domain (`RunAtLoad`, `KeepAlive` on crash,
  `ThrottleInterval` 3, `ProcessType` `Background`, the descriptor limits of the shipped plist) and loads it with `launchctl
  bootstrap`. It runs as the user, so same-uid products connect without groups.
- **Daemon mode** (a dedicated headless Mac, or products under other uids): the shipped LaunchDaemon as `_hydrangead` with
  `control.allowedGroups`. It must finally be run on Darwin (D2's open item).
- `hydrangead uninstall [--user]`, `--check` reporting the mode, and a `launchctl print` line in the README. Stage 2 replaces
  agent mode on Nucleic Macs with an app-registered `SMAppService` agent (§5.4).

### 3.13 Embedded nodes (mode C)

A product that links `HydrangeaNode` gets the same rules for free: it declares `headless`, pairs as a guest with grants, and must
take the store-root claim. It is documented as supported, with the caveat that each embedded node is one more device and one more
set of mesh connections, so mode A is preferred on a machine with several products.

## 4. Pairing a guest

1. The product (or `hydrangead pair --code <code> --request mesh.view,mesh.dispatch`; corrected 2026-11-10: the flag is `--code`, the plan said `--join`) sends `Hello` with `deviceKind:
   "headless"` and the new optional `requestedGrants`.
2. The accepting Mac shows a pairing sheet (`PairingQRSheet`'s alert grows into a sheet): the fingerprint, the declared kind shown
   as a claim, and a **member or guest** choice asked for every new device regardless of declared kind, defaulting to guest for
   anything that is not a Mac the user recognises. For a guest it also shows the requested rights as checkboxes (the user may grant
   fewer), a project picker, and the credential kinds and vault entries. Decisions follow PAIRING's request-ID rules; a declined
   right is simply unchecked. Only T2 or later builds offer guest; `hydrangead pair` refuses a Mac without `canHoldGuests` (§3.5,
   item 7).
   *Correction 2026-11-10 (decision n, second round): the refusal applies only when grants are requested.*
3. The Mac pins the guest with `trust: guest`, signs the `GuestGrant`, and returns it in `Welcome` (new optional field) so the guest
   knows its rights. It gossips the guest only to `canHoldGuests` members (§3.5, item 7). From then on guest status overrides the
   declared kind at every recipient site (§3.4).
4. The Peers row shows the guest's rights with Edit and Revoke; any member Mac can edit (a new revision) or revoke (a tombstone).

## 5. Design: Stage 2 (one node per machine; the app becomes a client)

### 5.1 Shape

The Mac runs one `hydrangead`, registered by the app as a per-user `SMAppService` agent and shipped inside the app bundle. It owns
the identity, the Hydrangea store, the lock table and ledger, key custody, the mesh and the dispatch queue. The app connects as the
**primary client** and serves the node's product delegates back over the socket (the *delegate bridge*); headless products connect
as ordinary clients. When the app is not running, the daemon keeps the mesh, presence and durability up with fail-closed product
delegates, and products can still view and dispatch to other Macs.

### 5.2 What the control API must grow (control v2)

| Area | Today (in-process) | Stage 2 |
|---|---|---|
| Delegates | the app is every delegate | **delegate bridge**: the primary client claims the product role and answers daemon-to-client calls (`HydrangeaDispatchRunnerDelegate`, convergence host delegate, `sharedState`, observation, credentials, `hostControl`); calls carry deadlines and fail closed when the app is gone. This needs requests in both directions, so it is control **v2** |
| Projects, worktrees | `NucleicCore` (Darwin-only) | stay in the app; the daemon asks through the bridge (`placementFacts`, `materializeProject`, capturable sessions) |
| Transcripts, `SessionController` writers | app writes; node borrows `mirrorStore` | the daemon constructs `TranscriptMirrorStore`; the app appends through a batched `transcriptAppend` stream (one frame per flush, not per event) |
| Lock table, lock ledger | the app's one `HydrangeaLockManager`, ~35 call sites | the daemon owns both; the app talks to an async `HydrangeaLockClient` with `acquire`, `release`, `reservedBySession` and `lockContexts`; the ledger is stamped with the one machine identity; on reconnect the app re-asserts held locks under the authority generation (SHARDING §17.3) |
| Key custody | flock plus a per-process coordinator | one process (the daemon); the app asks for sealing through the node, as it mostly does today |
| Dispatch | app delegate | bridge; when the app is absent the daemon advertises no runner card for the app's projects |
| Durability source | app | the daemon reads the store it owns; project enrollment questions go through the bridge |
| Approvals | node to app | node to the primary client first, then to clients by §3.2 rules |
| Evacuation | node events to the app | same events over the bridge; an absent app means its sessions are already gone, and standby or resuscitation elsewhere proceeds as today |
| Convergence lanes | node in the app process | node in the daemon (same uid, so it reads and writes the app's worktrees); the host delegate comes over the bridge |
| Tool endpoint for agent containers | `NucleicToolEndpoint` in the app | unchanged in 2a; after the app adopts the SDK tool server (D1 §6, last bullet) it may move to the daemon in 2b |
| Projection | `NucleicProjectionEngine` folds `MeshPeer` snapshots in-process | the daemon streams `meshSnapshot` once, then per-host `meshDelta {hostID, generation, peer}`; the fold and its per-host memo stay in the app (§5.5) |

### 5.3 Identity migration

The app's identity is a data-protection Keychain item in `L7UDTQ6F5W.xyz.blakeslee.nucleic`. Options:

- **(a) Recommended: the daemon is a Team-ID-signed helper inside the app bundle** (a nested helper bundle with the
  `keychain-access-groups` entitlement and, if macOS requires it for that entitlement, an embedded provisioning profile), so it
  reads the same item. The host ID does not change and nobody re-pairs. Feasibility is the first task of the identity wave.
- (b) Fallback: the app exports the identity once into the daemon's 0700/0600 files and deletes nothing until the daemon has
  run a week; this loses Keychain protection on that Mac.
- (c) Rejected: a new identity for the daemon (every device re-pairs, every lock ledger stamp changes).

Third-party products never see the identity in any option; they use the daemon's socket.

### 5.4 Lifecycle

- **Registration and ownership.** The app registers the agent with `SMAppService.agent(plistName:)` on first launch with
  `nucleic.hydrangea.nodeHost = daemon`. Data root split: the daemon owns `<dataRoot>/carbon` (or `hydrangea/store`), paired devices,
  the LAN port and the dispatch queue, in place (same uid, same path, same identity, so no copy); the app owns `nucleic.sqlite`,
  knowledge stores and projects. The store-root claim (§3.11) arbitrates.
- **Upgrades.** The daemon binary ships in the app bundle, so an app update brings a new daemon. On launch the app compares the
  daemon's version to its bundled one; on a mismatch it asks the daemon to drain (stop accepting mesh work, flush, release the
  claim) and restarts it (`launchctl kickstart -k`). Control v2 negotiates; a primary client never attaches across builds.
- **Crashes.** Daemon crash: launchd restarts it within the 3 s throttle; the app shows "Reconnecting to Hydrangea", holds new tool
  writes at the lock gate (bounded, then fails them the way a lock timeout does), and re-asserts its locks on reconnect. App crash:
  the daemon keeps the mesh up and marks the app's sessions unavailable in presence; products keep working.

### 5.5 Projection fold over IPC

The fold memo made a change burst re-fold only the changed hosts (6-host, 2,496-session mesh with one host changed: 32 ms in
debug, PLAN Hardening, `58c8da50c`). Over IPC the added cost is encoding and moving the changed host's `MeshPeer`. Budget: with
per-host deltas, p99 change-to-fold latency within 5 ms of in-process on that fixture and no main-thread decode (decode on a
background actor, hand the fold a decoded value). A snapshot is sent only at attach and after a sequence gap. Measured in the
acceptance wave; if the budget fails, the fold moves into the daemon and the app receives the folded projection.

### 5.6 What D2 must finish first

Stage 2 starts when these are on dev: D2's store migration step under the frozen `carbon/` rules (the in-place open in §5.4 rests
on the same layout argument, D1 §6); the launchd plist run on Darwin; the runner control plane on the v1 verbs and
`control.legacyV0` removed; the runner switch to `hydrangead`, including the dispatch runner gap (shared with T7). Also needed and
not D2: the app adopting the SDK tool server (for 2b only), and Stage 1's T1-T3 (multi-client socket, grants, enforcement), which
Stage 2 reuses.

### 5.7 Migration and fallback

- `nucleic.hydrangea.nodeHost = inProcess | daemon`, default `inProcess`. Stage 2a moves the node's process boundary only;
  Stage 2b (optional) moves the tool endpoint.
- In `daemon` mode the app attaches; if the daemon is missing, of another build, fails its health check, or the identity
  entitlement check fails, the app falls back to its in-process node, but only after the daemon has released the store claim (or
  never took it). The in-process node stays a maintained, tested path for at least two canaries after default-on.
- Rollback is flipping the flag: the store, identity and paths are the same in both modes.

## 6. Wire and ABI changes needing owner approval (`OwnerCapabilityGating`)

Every item is additive: absent means today's behaviour, and every existing `protocol-abi` vector stays byte-identical.

**Approval status (owner, 2026-11-10).** Items 1 to 10 and 12 are APPROVED. Item 11 (`hydrangead-control/v2`, Stage 2) is NOT yet
approved and comes back to the owner when Stage 2 is designed in detail; the `HydrangeaLockClient` seam in item 8 is Stage 2 work
and waits with it. T1 starts in the next wave.

**Gateway wire items (owner decision D7, 2026-11-11).** The external agent gateway adds wire and SDK items G-W1 to G-W11
(`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md` §6); they are not numbered in the table below. Approved now: G-W6 (framing for the
`hydrangead edge` forwarder) and G-W7 (the `gateway` role and its configuration). To be approved before T5 starts: G-W1
(`WireSessionSummary.startedByClient`) and G-W2 (the taint behaviour and `WireSessionSummary.tainted`). To come back to the owner
when written up after the G0 spike: G-W3 (the `workspace.lease` grant; its shape is decided by D6, its semantics return), G-W4
(the `gateway-connector/v1` and `gateway-mandate/v1` corpora), G-W5 (the `gateway.audit` channel), G-W8 (a guest-to-Mac request
path for cards and the Mac's signed answer), G-W9 (a Mac-served diff and result view for guest-started sessions), G-W10
(streamable-HTTP MCP transport with OAuth on `HydrangeaToolServer`) and G-W11 (guest admission to the
`org.hydrangea.workspace.lease` grantor).

*Update 2026-11-12 (owner, gateway plan §6.9 and §6.10):* G-W4, G-W5, G-W8, G-W10 and G-W11 are now APPROVED as specified in
the gateway plan's §6.3, §6.4, §6.5, §6.7 and §6.8. G-W3 and G-W9 stay proposed until their waves (G7 and G3); G-W1 and G-W2
remain to be approved before T5 starts. The owner also decided that a gateway must carry an answer signed by a member Mac on
every dispatch or lease it makes on a card, and that a Mac checks it (gateway plan WQ3). *Corrected 2026-11-14 (gateway plan
decision D15, WQ9):* the rule is now that every guest needs that answer unless its grant holds the sixth value,
`confirm.exempt`; this replaces the value `confirm.required` of D13, and the intent of D13 is unchanged. The field that carries
the answer on a guest start and on a lease offer was not decided, and no item above covers it: it is to be written up and
approved before T5 starts, because the check ships in T5's build (G-W12, still proposed). An older build reads the sixth value as an unknown grant that opens nothing, and no build accepts a guest start
before T5 ships the check (T3 refuses every guest start, T3-1).

*Update 2026-11-15 (owner; gateway plan D16 to D22): T5 no longer waits for the owner.* G-W12 (the Mac-signed start permit, the
`gatewayProof` field on a guest's start, the corpus `gateway-start-permit/v1`), G-W1 (the display-only `startedByClient` label) and
G-W2 (the taint behaviour and `WireSessionSummary.tainted`) are APPROVED, with the answers to WQ5 to WQ8, WQ10 and WQ11 that the
gateway plan's §6.8a is written at. G-W12's lease half waits for G-W3, which is still proposed, so T5 builds the start half only.
G-W12 is about 7 eng-days in all, 3.5 of them in T5 (gateway plan §6.8a (g)); the owner accepted that size the same day, and the
platform plan carries it. The two additive control error codes of rule T3-26, which T5's new commands use, are approved too
(decision ag, item 19 below). T5's work breakdown can be written.

*Update 2026-11-15, second set (owner, decisions ai to ak; T5's work breakdown, §7.3):* the twelve public control bodies of T5a's
eight commands (`ControlMeshSteering.swift`, §7.3.3 and §7.3.8) are APPROVED as listed (decision ak, TQ5), under the eight tags that
item 9 approved. `mesh.dispatch` leaving `defaultApprovedRights` (decision aj, TQ4, stored version 3) is configuration of the
daemon's client registry, not wire or SDK surface. NOT yet asked, and so not approved: the three defaulted `SyncHostBridge`
requirements and five public types (TQ3) and the text of T5's own refusals in `WireChatStarted.error` (TQ10); both are asked
when T5b's wave comes up.

| # | Surface | Change | Fixtures |
|---|---|---|---|
| 1 | `PeerKind` | raw value `headless`; `hydrangead`'s default `node.kind` becomes `headless` (decision e; configuration, not wire) | round-trip vector |
| 2 | `PairedDevice`, `MeshMember` (roster wire) | optional `trust` (`member`, `guest`) and `grant` (`GuestGrant`) | round-trip tests for a guest member (the corpus pins optional keys at their defaults and takes new vectors only for new discriminators, `protocol-abi/README.md`); existing vectors unchanged |
| 3 | `GuestGrant` | new signed record; `DeviceGrant` open string set `mesh.view`, `mesh.dispatch`, `mesh.runner`, `credentials.receive`; `projects`, `kinds`, `revision` | new corpus `hydrangea/fixtures/guest-grant/v1` (canonical bytes, signature, tamper cases) |
| 4 | `Hello`, `Welcome` | optional `requestedGrants` in `Hello`; optional `grant` in `Welcome` | vectors for both |
| 5 | `WireCapabilities` | `canHoldGuests` (encoded only when true); since 2026-11-10 (decision m) the bit is on both capability structs: `WireCapabilities` (the `Welcome` side) and `WireClientCapabilities` (the dialing side's `Hello`) | capability test |
| 6 | `WireSessionSummary` | optional `startedByDeviceID`. *2026-11-15:* built in T5b (part B-1), set for guest starts only (§7.3, T5-3) | vector |
| 7 | `RunnerPresence` | optional `isolation` (`host`, `container`, `vm`) | vector |
| 8 | Swift SDK API | `HydrangeaDispatchDelegate` split into source and runner protocols; `.headless` profile may carry either; `HydrangeaLockClient` seam (Stage 2). *2026-11-15:* T5a builds the split as API only (part A-3, `Delegates.dispatchSource`, no production conformer); the daemon's source delegate, its dispatch store and parking move to T7 (rule T3-29, §7.3) | none (API) |
| 9 | `hydrangead-control/v1` | `hello.clientVersion`, `welcome.client`, error codes `clientNotApproved` and `busy`; new tags `clients`, `clientApprove`, `clientRevoke`, `meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`, `meshValues`, `meshProjectSettings`, `meshStartChat`, `meshSessionInput`, `meshInterrupt`, `meshSessionStop`, `meshApprovals`, `meshApprovalResolve`, `meshDispatch`, `meshDispatches`, `projects`, `projectAdd`, `projectRemove`, `runnerStatus`, `credentialStatus`, `credentialRead`; `pairingJoin` gains optional `requestedGrants`. *2026-11-15:* T5a builds the eight dispatch tags (§7.3); `meshDispatch` is a ranked direct start and `meshDispatches` lists the daemon's ring of those starts, with no parked queue until T7 (rule T3-29); `meshSessionInput`, `meshInterrupt`, `meshSessionStop` and `meshApprovalResolve` reply with the existing `inputAccepted`, `done`, `sessionStopped` and `approvalResolved`. *2026-11-15 (decision ak):* the twelve public control bodies of the eight tags are APPROVED as listed in §7.3.3 | a request and a reply vector per new tag (each `.cbor.hex` and `.json`); `reply/welcome` regenerates (D1 §5 "Protocol"). In T5 the four tags that reuse a reply body take a request vector only, their reply vectors already existing (rule T3-31) |
| 10 | Control JSON lines | `json.sock`, the `.json` form framed by newlines | `hydrangead-control/v1/jsonl/` line-framing vectors; `control.cddl` |
| 11 | `hydrangead-control/v2` (Stage 2) | daemon-to-client requests (delegate bridge), `transcriptAppend`, lock verbs, `meshSnapshot` and `meshDelta`, `drain` | new corpus `hydrangead-control/v2` |
| 12 | Product facet | guest grant editing and "Started by" are app UI; any new app-to-app command rides `com.nucleic.commands` | none |
| 13 | Swift SDK API (pairing), APPROVED 2026-11-10 (decision m) | additive, defaulted API for pairing as a guest and editing grants: `joinMesh(with:requestedGrants:requireGuestHolder:)`, `updateGuestGrant(deviceID:terms:)`, `receivedGrants()`, extra pairing request and response fields, `SyncHostBridge.decideInboundPairing` with a default implementation | none (API) |
| 14 | `SyncHost.beginPairing` (Swift SDK API), APPROVED 2026-11-12 (decision z), **built** 2026-11-13: `beginPairing(..., localRenderer: Bool = false)`; the mark is the minted secret itself, cleared on consumption, cancel, stop or replacement, and `ConnectionHandler` honours it only for a new device whose connection reports a loopback peer and whose hello requests no grants | an additive, defaulted flag that marks the pairing code as the local renderer's: a first pairing made with that exact code is pinned as a member without asking the user, never with a guest grant. It restores `nucleic-hostd` pairing its own renderer on a fresh install or reset (§7.1.8 Q6). T3's third public change, after `canEnforceGuests` (decision s) and `guestProjectKeys()` (decision t) | none (API) |
| 15 | `SyncClient.send`, `PeerClient.sendCommand` and `PeerClient.respondRemoteApproval` (Swift SDK API), approved 2026-11-13 (decision aa), **built** 2026-11-14 in `a912dc4b4a` | a public change so the three send calls return a result that distinguishes sent, no session and refused (a message whose content nests too deeply for the encoder is refused), instead of reporting nothing; existing callers continue to compile; the public wrappers `HydrangeaNodeClientLease.sendCommand` and `HydrangeaNodeClientLease.respondRemoteApproval` change with the three named calls, because they are the only way the result reaches the apps; they reuse the one public result type (`SyncClient.SendResult`, made public) and add no new declaration (the supervisor's reading of the approval, 2026-11-14; the owner may overturn); both apps show the true reason and keep an approval card on screen when a send is refused. Today the Mac shows its generic "isn't reachable" error and the iOS app only logs. The fourth public SDK change of this stretch, after item 14; landed with its own tests. `a912dc4b4a` found `sendCommand` answering sent for a client with no session and a frame handed to a dead channel reported as sent; both now answer no session. Typing into a chat on another Mac is item 18 | none (API) |
| 16 | `WireProject` (roster-adjacent wire, `Sync/Dashboard.swift`), APPROVED 2026-11-14 (decision ac), **BUILT** in `5883d03b19` (T4) | an optional `repoKey` (the project's repo identity), encoded only when set, set only in the project list sent to a guest, from the keys the Mac already filters that guest with; members and phones receive none. Exact declaration in §7.2.3 | a coding test (absent when nil, present when set); no `protocol-abi` vector changes |
| 17 | `hydrangead-control/v1`, APPROVED 2026-11-14 (decision ad), **BUILT** in `5883d03b19` (T4) | one new command, `meshDiff`, beside the four of item 9 that T4 ships (`meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`; `meshValues` and `meshProjectSettings` wait for T7, decision ab), and the public control message bodies of the mesh view commands as listed in §7.2.3 | a request and a reply vector per new command; `reply/welcome` regenerates |
| 18 | `PeerClient.sendRemoteInput` and `HydrangeaNodeClientLease.sendRemoteInput` (Swift SDK API), APPROVED 2026-11-14 (decision af), **BUILT** in `2c59c3525c` | a public change so the call that sends text typed into a chat on another Mac returns the `SyncClient.SendResult` that item 15 made public (sent, no session or refused), instead of nothing; the Mac app then says why the message was not sent and keeps the text. It reuses the existing type: no new declaration. The fifth public SDK change of this stretch, after item 15. Not covered by item 15, which names three calls | none (API) |
| 19 | `hydrangead-control/v1` error codes, APPROVED 2026-11-15 (decision ag, rule T3-26), **not built; built in T5** | two additive values of the open string `ControlErrorCode`, `hostNotConnected` and `timedOut`; T5's new commands use them from the start. Rule T3-26 describes T4 as built, which answers `failed` for both cases. *2026-11-15 (rule T3-28; T5a, §7.3):* `hostNotConnected` for a named host not connected to the daemon, which T4's commands answer `nodeUnavailable` today; `timedOut` for a request to a connected host that timed out; `nodeUnavailable` stays for the daemon's own node; a host that does not serve the request stays `failed`. T4's five commands move to the same mapping | a reply vector per code, in T5 |

*Update 2026-11-14 (owner decisions ab to ae):* item 9's six mesh view commands are split: T4 ships `meshPeers`, `meshSessions`,
`meshTranscript` and `meshPresence`, and T7 ships `meshValues` and `meshProjectSettings`. Items 16 and 17 are approved and built (`5883d03b19`); item 18 is built (`2c59c3525c`). The change
of `defaultApprovedRights` (decision ae) is configuration of the daemon's client registry, not wire or SDK surface. No capability
bit is added.

Deferred, not requested: binding the recipient device and grant revision into the credential seal's additional data for guests
(today the AAD is the kind; a guest-specific AAD needs a capability and a second open path).

## 7. Waves

Stage 1 waves are portable unless marked Darwin; Stage 2 waves follow D2. The waves are interleaved with existing platform
items, not run after them (owner, 2026-11-09): the last column names the item each wave rides with, as in the platform plan's
Track T Placement paragraph. Stage 2 overlaps the Hydrangea Platform Conversion: T10-T14 run in its owner-step tail and T15
follows it.

| Wave | Size | Days | Scope | Rides with (2026-11-09) |
|---|---|---|---|---|
| T0 Same-Mac groundwork | S | 3 | Store-root claim in both node hosts, with the `host-id` check (1). `hydrangead install --user` LaunchAgent, short runtime path and `sun_path` check, strict port default, Bonjour instance name, first Darwin run of both plists (1.5). `GitSpawnGate` knob (0.25). `--check` mode and coexistence lines (0.25) | Now, beside the B9 W4 two-Mac drill and the 1036 soak; the first Darwin launchd run is D2's launchd item, counted once |
| T1 Multi-client control socket | M | 5 | Declared client names, `clientVersion`, Darwin audit-token Team-ID check, Linux exe telemetry (1). Client registry, pending state, operator verbs and CLI (1.5). Per-client ownership of sessions and leases, approval routing, long-poll caps and fair wake-up (1.5). Corpus and caps tests (1) | D1's open items, beside moving the runner control plane to the v1 verbs |
| T2 Grants and guest trust (wire) | M | 7 | `headless`, `trust`, `GuestGrant` with signing and verification, `DeviceGrant` (1.5). Roster merge guest rules, per-recipient roster filtering, `canHoldGuests` floor, the extended forged-identity check (2). `requestedGrants` and `Welcome.grant` in the node pairing path, revocation and revision rules (1.5). `protocol-abi` round-trip tests, `guest-grant/v1` corpus, fake-mesh tests (2) | Before D2's runner image switch, which sets `node.kind = cloud` on the runner boxes. **Status 2026-11-10: T2 landed in code 2026-11-10 (`d44d1ff004`).** |
| T3 Mac enforcement and UI (Darwin) | M | ~11.5 (6 superseded 2026-11-11, §7.1.4) | Grant and project filters on lists, transcripts, dashboards, live views, approvals and starts; S1/S2/S3 guest rules; lane, mirror, durability and standby exclusions; `mayOwnSessions` at every recipient site (3). Headless pairing sheet, Peers row edit and revoke, Mesh Viewer guest section, Network activity rows (2). Darwin tests (1) | Lands before D2 closes (Stage 2 reuses T1-T3); guest rules follow the S1, S2 and S3 app waves. +G0; the gateway pairs as a guest from here (2026-11-11) |
| T4 View API on `hydrangead` | S | about 9.75 (4 until 2026-11-15, when the owner accepted the size built, §7.2.9) | `meshPeers`, `meshSessions`, `meshTranscript`, `meshPresence`, `meshValues`, `meshProjectSettings` over the node's fold and client APIs, right checks, CLI, vectors | Track S S2 and S3 follow-ups (the values map and project settings it serves). +gateway G3 (2026-11-11), which wraps its view layer: build it as an in-process node service. **Status 2026-11-14: T4 landed in code 2026-11-14 (`5883d03b19`; §7.2 has the status line and the as-built notes).** |
| T5 Dispatch from `hydrangead` | M | **23.25** since 2026-11-15, in two waves (rows below: T5a 6.5 + T5b 16.75), accepted by the owner's standing decision 'Accept; size at breakdown' (9.5 earlier the same day: 6, +3.5 for G-W12's start permit check, gateway plan §6.8a (g); 6 before); breakdown written 2026-11-15, not built | Direct start, input, interrupt, stop and approvals (1.5). Delegate split, source-only delegate, daemon dispatch store, `meshDispatch` and `meshDispatches` (2.5). `startedByDeviceID`, Mac-side guest start gate, tests (2). *2026-11-15 (§7.3, rule T3-29): no daemon dispatch store, source delegate or parking in T5; `meshDispatch` is a ranked direct start; those move to T7* | D2, as T7's prerequisite. + gateway G4's Mac half (taint; 2026-11-11) |
| T5a Steering from `hydrangead` | M | about 6.5 (breakdown written 2026-11-15, not built; counted in T5's 23.25) | Parts A-1 to A-3 (§7.3.5): the eight dispatch control tags, the two error codes and T4's move to them, per-client ownership of mesh sessions, ranked direct `meshDispatch`, the delegate split as API only, `mesh.dispatch` out of the default rights (TQ4). No Mac change | After vault E1, before vault V4 (T3-35) |
| T5b Guest starts on the Mac | L | about 16.75 (breakdown written 2026-11-15, not built; counted in T5's 23.25) | Parts B-1 to B-5 (§7.3.5), one commit: G-W12's start half, G-W1, G-W2, the gate, guest steering and approvals, the tainted profile in the app (G4's Mac half, about 3 of these days), the editor toggle and the notice. Ships closed until E1, E4 and trace are in place (TQ2 (a), T3-33) | After V4, and after the vault plan's proxy-secret wave and vault E4, which are built before T5b so that it opens when it lands (owner, 2026-11-15, decision ai; their place between V4 and T5b is the supervisor's) |
| T6 Credentials to headless devices | M | 5 | Recipient filter by grant kinds on Macs, consent UI, guest sender refusal (1.5). Access-only codecs for the rotating kinds and the Mac's re-seal before expiry, for guests only (1.5). Member `hydrangead` hosts and runner boxes take the refresh lease and send rotations back sealed (owner, 2026-11-10; sized when T6 is scheduled). The `vault-entry/*` grant pattern intersected with the vault's per-entry `delivery` and `canHoldVaultEntries`, `credentialStatus`, `credentialRead` behind `credentials.read`, audit (1). Tests (1) | S1's `mcp-secret-bundle` kind and platform open question 8 (decided 2026-11-10); vault part after V2 |
| T7 Runner on `hydrangead` (shared with D2) | L | 11.5 (10 until 2026-11-15, +about 1.5 moved from T5 by rule T3-29 and counted since the owner's acceptance of T5's size the same day) | `HydrangeadProjects` with clones and worktrees on `HydrangeaCore` (3). Runner delegate: `runDispatchedChat` into the session controller, `materializeProject`, card with `isolation`, no rebalance (3). Per-dispatch keys and Git bundles to runner guests with consent (2). Tests incl. a Linux two-node dispatch e2e (2). *Gained 2026-11-15 (rule T3-29):* the daemon's dispatch source delegate (set in `HydrangeadNodeFactory.make`), its dispatch store and parked `meshDispatch`, with a migration port that returns parked contexts and the project descriptor from the daemon's projects (about 1.5) | Is D2's runner switch, counted once |
| T8 Non-Swift clients | S | 3 | CDDL and its corpus check (1). `json.sock` (0.75). Python and TypeScript reference clients with examples (1.25) | Any time after T1, beside T2 and T3. +G1 (2026-11-11) |
| T9 Stage 1 acceptance | S | 3 | Drills A, B, C and D (§8), Linux suite serially in a scratch container, Darwin `make test` | D2's acceptance (M4) |
| **Stage 1** | | **82** (66.75 until T5's breakdown was accepted on 2026-11-15; 57.5 until T4's size was accepted the same day; 52 superseded 2026-11-11). The sum: 3 + 5 + 7 + 11.5 + 9.75 + 23.25 + 5 + 11.5 + 3 + 3 = 82, which is 66.75 + 13.75 (T5 9.5 to 23.25) + 1.5 (T7) | | |
| T10 Control v2 and delegate bridge | M | 8 | Bidirectional envelope, primary-client role, delegate calls with deadlines and fail-closed defaults, v2 corpus | The conversion's owner-step tail, after D2 and T1-T3 |
| T11 Node host switch in the app (Darwin) | L | 10 | `nodeHost` flag, a remote node facade covering what `AppStore` calls, `meshSnapshot` and `meshDelta`, health check, fallback to in-process | The conversion's owner-step tail, with `nodeHost` left at `inProcess` |
| T12 Lock table and ledger in the daemon | M | 7 | `HydrangeaLockClient`, the ~35 app call sites made async where they are not, re-assert on reconnect under the authority generation, latency budget and soak | The conversion's owner-step tail |
| T13 Mirror store, durability, custody and lanes across the boundary | M | 8 | Daemon-owned `TranscriptMirrorStore` with batched appends, durability source in the daemon, key custody single-process, convergence host delegate over the bridge | The conversion's owner-step tail |
| T14 Identity and lifecycle (Darwin) | M | 6 | Team-ID-signed bundled helper and Keychain read feasibility (first), `SMAppService` registration, store-claim handover, version-skew drain and restart, crash recovery | The conversion's owner-step tail |
| T15 Stage 2 acceptance and soak | M | 5 | Drills E and F, fold budget, one canary soak with `daemon` on both Macs | After the conversion, judged against the converted build |
| **Stage 2** | | **44** | | |
| **Total** | | **126** (82 + 44; 110.75 until T5's breakdown was accepted on 2026-11-15; 101.5 until T4's size was accepted; 96 superseded 2026-11-11). Dates and the completion estimate are not recomputed | | |

Size labels are the nearest tracker bucket (S=2, M=5, L=10, KG obs 5047); days allow for the review rounds recent waves took.

**Dependencies.** T0 and T1 need nothing. T2 needs T1 only for the control side of pairing. T3 needs T2. T4 and T5 need T2 (the
guest must be served). T6 needs T2 and T3, and the vault plan's `delivery` admission and `canHoldVaultEntries` for its vault part (the rest proceeds without). T7 needs
T5's delegate split and lands D2's runner gap with it. T8 can run after T1. Stage 2 needs D2 (§5.6) and T1-T3. Platform open
question 8 is decided (2026-11-10), and T6 implements that decision rather than being gated by it: member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed; guests stay access-only.

**Owner steps.**
1. Approve the §6 list (or strike items) and answer §11 (the defaults let T0-T2 proceed). Done 2026-11-10: §6 items 1 to 10 and 12 approved, item 11 held for Stage 2's detailed design, all 15 §11 defaults accepted.
2. After T0, install `hydrangead` in agent mode on octopus beside Nucleic and send `--check`.
3. After T3, pair it as a guest from octopus with view and dispatch, and run drill A.
4. Before T6, answer platform open question 8 (decision 4 proposes access-only for guests). Done 2026-11-10: guests stay access-only with the granting Mac re-sealing before expiry; member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed (decision k).
5. Before T14, confirm the Developer account can sign a bundled helper with the Keychain access group.

### 7.1 T3 work breakdown (2026-11-11)

Status: PLANNED 2026-11-11, read against the working tree at `b0ed9c06aa` (plus unrelated uncommitted fixes). Code is named by
symbol, never by line. Owner approvals s and t, owner decisions u to y (which confirm T3-7 to T3-11) and supervisor decisions T3-1
to T3-20 (T3-13 to T3-20 added 2026-11-12, after the reviews) are at the top of this plan. Dispatch a part by
saying "implement part T-x of the T3 work breakdown"; each part's section names its files, its regions, its order of work, what it
must not touch and its tests. Implementers do not build: one builder runs the Mac build and `make test`, and the hydrangea package
on Linux (serially, in a scratch container); the app targets do not build on Linux. Part T-F is the iOS app: it builds only on the
Mac with Xcode, by a separate worker.

*Brought in line with the code, 2026-11-12.* Two adversarial reviews of the implementation found defects, and three workers fixed
them under supervisor decisions T3-13 to T3-20. The text below is the 2026-11-11 specification. Where the code now differs, a
dated note beside the statement says so, the log list and the tables carry the new rows, and the closing note of §7.1.9, "Review
fixes recorded (2026-11-12)", lists every change.

**The one rule.** Pairing trust is chosen by the user for every new device, whatever kind it declares, and guest status overrides
kind at every recipient site. In code: every site where a peer can act or receive asks the pin (`PairedDevice.isGuest`,
`PairedDevice.grant`), never `Hello.deviceKind` or the pinned kind alone, and a guest is refused anything T3 does not admit by
name (deny by default).

#### 7.1.1 Findings verified in the code

| # | Finding | Verdict | Where |
|---|---|---|---|
| F1 | The app's conversion drops `trust` and `grant` | Confirmed. Every app site that asks `isGuest` reads false until it is fixed | `private extension PairedDevice { init(_ device: HydrangeaPairedDevice) }` in `Sources/NucleicCore/AppStore+HydrangeaNode.swift` |
| F2 | A 1042 Mac would serve a gossiped guest as a member | Confirmed in substance: 1042 advertises `canHoldGuests`, so `MeshRosterFilter.filtered` sends it guests, and 1042 has none of the enforcement below. Remedy: `canEnforceGuests` (decision s) | `MeshRosterFilter`, `ConnectionHandler.rosterForPeer`, `PeerClient.roster(_:for:)` |
| F3 | Revoking a guest does not close its live connections | Confirmed. `SyncHost.tombstone` and `SyncHost.revoke` touch only the store; nothing closes a registered `ConnectionHandler`. Also: a guest learns a revised grant only from a `Welcome` (`PeerClient.deliverReceivedGrant`), so a revision must close the connection too | `SyncHost.tombstone`, `HydrangeaNode.revokeNodePairedDevice`, `HydrangeaNode.updateNodeGuestGrant` |
| F4 | SDK views check only control scope | Confirmed. `HydrangeaNode.openSDKLiveView` checks `request.peer.grantedScope >= .control`; a guest holding `mesh.dispatch` is pinned at `control`, so it opens `org.hydrangea.workspace.lease` and `org.hydrangea.retention.roots`. The S2 and S3 producers check only `peerKind(...) == .mac`, which a guest that declared `mac` passes. `SyncAppMessagePeer` carries `deviceID`, `deviceName` and `grantedScope` only | `HydrangeaSDKLiveViewRouting.swift`, `HydrangeaProjectSettingsProducer`, `HydrangeaSharedPreferencesProducer`, `SyncHostBridge.swift` |
| F5 | Verbs gated only by `requireControl` | Confirmed, and wider: 37 inbound verbs pass on `requireControl` alone (and `laneRoleSwitch` on an inline control check), the five transfer verbs pass on `requireTransferPeer`, which reads `peerKind.canOwnSessions` (a guest that declared `mac` passes), and the rest pass on view or approve scope or on no check at all. Every one of the 79 has a rule in §7.1.2 | `ConnectionHandler.dispatch` |
| F6 | Unknown cast channels relay at view scope | Confirmed: `CastChannelRegistry.policy(for:)` gives an unknown channel `minimumScope` `.view`, and `ConnectionHandler.deliver` (`.casts`) and `serveCastSubscribe` check only scope | `MeshCastChannels.swift`, `ConnectionHandler` |
| F7 | The guest's roster carries no tombstones | Confirmed (`MeshRosterFilter.filtered` returns `tombstones: []` for a guest recipient). Consequences and decision: §7.1.6 | `MeshRosterFilter` |
| F8 | `PeerClient.reconcile` dials on kind | Confirmed: `reconcile` admits `record.kind.canOwnSessions && record.capabilities.canHost`, and `manage` re-checks only `canOwnSessions`; neither reads trust | `PeerClient.reconcile`, `PeerClient.manage` |

Found while building the inventory (not in the earlier lists; each is closed by a part below):
- **N1.** `SyncHost.register` pushes the runner-pool credential to any control-scope handler (`deliverRunnerPoolCredential`), so a
  guest holding `mesh.dispatch` would receive it; it also pushes credential tombstones, the credential need and agent auth status
  (account labels) to guests, and `registerIntelligenceWorkerIfOffered` enrolls a guest as an intelligence worker, which then
  receives digests of the user's sessions (`deliverIntelligenceRequest`).
- **N2.** `HostBroadcast.settings` and `.intelligenceCatalog` go to every connection whatever its scope, and `Welcome` carries the
  synced settings.
- **N3.** `fetchHydrangeaHeads`, `fetchHydrangeaManifests` and `fetchHydrangeaShards` are served at view scope, and
  `hydrangeaHeadAdvanced` is pushed to any client that advertised `canMirrorHydrangea`; the lock verbs pass on control scope.
- **N4.** The app's live views (`com.nucleic.view.terminal`, `.shell`, `.shell-payload`, `.files`, `.vm-screen`) reach
  `NucleicLiveViewService.openLiveView` with no trust check; a terminal is a shell on the Mac.
- **N5.** `AppStore.reconcileSupersededMacIdentities` tombstones an offline paired device whose label matches a connected one of
  kind `canOwnSessions`. A guest that declares `mac` and names itself after one of the user's Macs would get that Mac revoked while
  it is offline.
- **N6.** `AppStore.syncManagedCredentialsToPeers` seals the Git bundle and the provider logins to every connected pin whose kind
  `canOwnSessions` (a guest declaring `mac` gets the Mac's logins); `claudeRefreshHolder` could elect a guest declaring `mac`.
- **N7.** The phone path: `ClientMsg.respondMacPair` reaches `HydrangeaNode.respondToInboundPairing(generationID:deviceID:requestID:approved:)`,
  which resolves `.member` for any pending joiner, headless or grant-requesting ones included; and `.macPairRequested` is
  broadcast to every control-scope connection, guests included, which may then answer it.
- **N8.** A first pairing whose declared kind is neither session-owning nor `headless` (an unknown kind, or `iphone`) is pinned by
  trust on first use at up to control scope with no prompt (`ConnectionHandler.helloWelcome`). Unknown kinds are closed in T3
  (T3-6), and `iphone` too (T3-7). The joining direction (a Mac pasting another host's code pins it as a member,
  `PeerClient.pin`) is closed by T3-8.
- **N9.** `PeerClient.pair(with:requestedGrants:requireGuestHolder:)` checks `canHoldGuests`, which a 1042 Mac advertises; the 1042
  app shows its old alert and pins the joiner as a member. T3 checks `canEnforceGuests` there instead.
- **N10** (found 2026-11-11 while planning T-F). `ConnectionHandler.run` starts the inbound liveness watchdog
  (`startLivenessWatch`, `reapIfStale`; `SyncHost.connectionLivenessDeadline`, 60 s, checked every 20 s) before the handshake, and a
  joiner sends nothing between its `Hello` and the `Welcome`. So a pairing whose ask the user leaves open for more than 60 to 80 s
  is closed by the host while `helloWelcome` still awaits the answer; a Member answer given afterwards still pins the device
  (`store.upsert`, `didPair`), and the `Welcome` goes nowhere. This cuts every joiner's wait, a Mac's and a `hydrangead`'s
  included, well below the node's 120 s ask deadline. Closed by T3-12 (T-A).
- **N11** (the same day). The iOS app gives up on a relay pairing 10 s after joining the room without a `Welcome`
  (`HostConnection.attempt`, the `.relay` arm), and during a pairing it ignores every sealed `WireError` (the `.wireError` arm
  of `HostConnection.handle(_:pairingPayload:)` returns while `connectPlan` is set), so a decline closes the attempt and the
  app dials the next candidate, which asks the Mac a second time with the same, still armed, code. Closed by T-F (decision u).

#### 7.1.2 Enforcement inventory

How it was made exhaustive: (1) every one of the 79 `ClientMsg` cases (`MessageEnvelope.swift`) is in table A, and
`ConnectionHandler.dispatch` is the only switch over inbound mesh messages on a serving node (the `PeerClient.consume` switch
handles `HostMsg` from hosts a node dials; with F8 closed no guest is ever such a host, and its credential arms get a backstop);
(2) every one of the 16 `HostBroadcast` cases handled by `ConnectionHandler.deliver` and listed in `SyncHost.fanout` is in table B;
(3) every `ConnectionHandler.deliver*` method and every push in `SyncHost.register` is in table C; (4) every live view namespace
served (`HydrangeaNode.openSDKLiveView`, `NucleicLiveViewService.openLiveView`) is in table D; (5) the four channels of
`MeshCastChannel` plus unknown channels are in table E; (6) every caller of `kind.canOwnSessions`, `kind == .mac`, `kind == .cloud`,
`store.all()`, `pairedDevices`, `connectedDeviceIDs()` and `presences()` found by search in `hydrangea/Sources`,
`Sources/NucleicCore` and `Sources/NucleicApp` is in table F or noted there as needing nothing. Guarantee for later code: T-A writes
the guest verdicts as exhaustive switches over `ClientMsg` and `HostBroadcast` with no `default`, so a new case does not compile
until it has a guest rule.

The two layers: `ConnectionHandler` is the gate (every guest connection to a Mac ends there, because Macs never dial guests);
app and node methods that receive a `from deviceID` or a peer repeat the check as a backstop and log the same line. Grants named
below: V `mesh.view`, D `mesh.dispatch`, R `mesh.runner`, C `credentials.receive`, L `workspace.lease`. "Visible" means the session
is in this host's own `sessionSummaries()` and `GuestServingPolicy.mayView(projectID:grant:projectKeys:)` is true for its
`projectID`; a session this host only mirrors is never visible. *Revised by T3-18 (2026-11-12), for outbound broadcasts:* the
test is the same, but a broadcast to a guest does not re-read `sessionSummaries()`. Each guest connection keeps the sessions it
may see (session ID to project ID) and the sessions it may not, rebuilt from every filtered list sent to it and kept current by
`sessionUpdated`; a session in neither set has unknown visibility and is not sent until a lookup, made once and off the fan-out
path, finds it in this host's own list and granted. The inbound verbs (`subscribe`, `fetchDiff`, `fetchTranscript`) still read
the list afresh, since the guest asked, and the answer updates the sets.

Log shapes (`<8>` is the first eight characters of a device ID; the mesh lines go to the `mesh-lifecycle` category through
`GuestServingPolicy`, the node lines to the node's diagnostics log, the app lines to `meshDiag`):
- G1 `mesh: guest <8> served r<rev> (<grants>; projects <n>|all)` once per connection after `Welcome`.
- G2 `mesh: guest <8> refused <verb>: <reason>` the first time per connection and verb; later ones counted, the counts logged at
  close.
- G3 `mesh: guest <8> connection closed: <revoked|grant revised r<old> to r<new>|no verified grant>`.
- G4 `mesh: not dialing guest <8> (kind=<kind>)` once per device per `reconcile` that skips it.
- G5 `mesh: roster to <8> withheld <n> guest member(s): peer lacks canEnforceGuests`.
- G6 `pairing: <8> answered as <member|guest> (declared <kind>[; <grants>; projects <n>|all])`, or `pairing: <8> answered: declined`.
- G7 `pairing: phone answer for <8> ignored: joiner declares <kind>[ and requests grants]`.
- G8 `credentials: no seal to guest <8>`.
- G9 `credentials: dropped <n> record(s) from guest <8>`.
- G10 `dispatch: guest <8> excluded (no mesh.runner)`, or `(runner guests wait for T7)` when it holds R.
- G11 `standby: guest <8> excluded`.
- G12 (critic) `mesh: peer list to <8> withheld <n> guest(s): peer lacks canEnforceGuests`, once per connection.
- G13 (T3-10; revised 2026-11-12, T3-15) `mesh: pinned <8> (<kind>) as grantless guest: introduced by <8> (kind=<kind>), not a
  member mac` (the sender's kind reads `none` for a push with no sender and `unknown` for a sender with no pin), or
  `mesh: kept <8>'s kind, capabilities and label: <8> is not a member mac`. The second line read "kind and capabilities" until
  the label joined them.
- G14 (T3-9) `mesh: member <8> is now guest r<rev> (grant by <8>; roster from <8>)`; or, when the guest entry's grant does not
  verify, `mesh: kept member <8> from <8>: guest entry's grant <reason>` (added to this list 2026-11-12; the code had it).
- G15 (T3-8) `pairing: refused to join <8>: host declares <kind>`.
- G16 (T3-11) `mesh: leaving the mesh tombstoned <n> guest(s)`, from the node (`leaveNodeMesh`) and from the app (`leaveMesh`).
- G17 (T3-15, 2026-11-12) `mesh: kept <8>'s kind <kind>: gossip from <8> never makes a pin a mac`: a member Mac's roster named an
  existing pin of another kind a `mac`; the label and capabilities are still refreshed, the kind is not.
- G18 (T3-13, 2026-11-12) `mesh: held <8> (<kind>) is now a member: vouched for by member mac <8>`.
- G19 (T3-14, 2026-11-12) `mesh: dropped guest <8> from <8>: grant signed before its revocation`: the entry's gossiped `pairedAt`
  was newer than the revocation but its grant's signed time was not. Logged only then; an entry that is plainly older than the
  revocation is dropped silently, as every dominated entry is.
- G20 (T3-16, 2026-11-12) `pairing: <8> not answered within <n> s: declined`, from `ConnectionHandler`, when the cap passed
  before the bridge answered.
- G21 (T3-19, 2026-11-12) from the app, to `meshDiag`: `mesh: unknown sender <8> refused <verb>: no pin for the sender`, beside G2's
  `mesh: guest <8> refused <verb>: not available to guests on this build` for a guest; and for a requester of sealed credentials
  `credentials: no seal to unknown requester <8>: no pin for it`, beside G8 for a guest.

**A. Inbound `ClientMsg` (all 79; `ConnectionHandler.dispatch`; part T-A).**

| Cases | Guest rule in T3 | Answer to the guest | Log |
|---|---|---|---|
| `hello` (duplicate), `ping`, `unsubscribe`, `addressUpdate` (own record), `directOffer`, `directSelect` | unchanged | as today | none |
| `listSessions` | V: visible sessions only; no V: empty list | `sessionList`, filtered | none |
| `subscribe` | V and visible: served with `includeDescendantApprovals: false`; otherwise refused | `error(.unknownSession)` (existence is not disclosed) | G2 |
| `fetchDiff` | V and visible: served; otherwise refused | `error(.unknownSession)` | G2 |
| `fetchTranscript` | V and visible: served; otherwise refused (any mirrored session included) | `transcriptUnavailable(.notHeld)` | G2 |
| `listDashboard` | V: `GuestServingPolicy.dashboard` (granted `projects` and their `todos`; `counts` zeroed; `activity` and `statusFeeds` empty; `usage`, `codexUsage` and `grokUsage` nil); no V: the same with no projects | `dashboard` | none |
| `listPeers` | refused (the guest's roster already names the Macs it may dial) | `peerList([])` | G2 |
| `castSubscribe` | served; channels filtered by table E | `castCatchUp` for admitted channels only | none |
| `approvalRespond`, `sendInput`, `interrupt` | refused in T3; T5 opens them for D on sessions the guest started | `error(.unauthorized, "not available to guests on this build")` | G2 |
| `startChat`, `startChatDirect` | refused in T3; T5 opens them for D with the start gate and taint | `chatStarted(WireChatStarted(requestID:error:))` with "guest starts are not accepted on this build" when a `requestID` is present, else `error(.unauthorized)` | G2 |
| `skipToolCall`, `revert`, `stopBackgroundWatches`, `releaseLocks`, `resolveProcessStall`, `renameSession`, `setFavorite`, `setArchived`, `markSessionDone`, `deleteSession`, `integrate`, `discard`, `setSessionModel`, `setSessionEffort`, `setSessionIntelligence`, `setSessionAuto`, `setSessionAutoShip`, `setSessionShipBranch`, `cancelQueuedMessage`, `composerTyping` | refused for every grant (member-only session control; no T wave opens them) | `error(.unauthorized)` with the session ID | G2 |
| `captureTodo`, `dispatchTodo`, `setTodoStatus`, `deleteTodo`, `createProject` | refused for every grant | `error(.unauthorized)`; `createProject` answers `projectCreated(WireProjectCreated(requestID:error:))` | G2 |
| `transferOffer`, `transferChunk`, `transferCommit`, `transferCancel`, `requestSessionTransfer` | refused for every grant; the guest check runs before `requireTransferPeer`, which reads kind | `error(.unauthorized)` | G2 |
| `fetchHydrangeaHeads`, `fetchHydrangeaManifests`, `fetchHydrangeaShards`, `hydrangeaShardAck` | refused (durability; decision 15) | an empty heads reply (`refuseHydrangeaHeads`); `…Unavailable(.notHeld)` per id | G2 |
| `hydrangeaLockAcquire`, `hydrangeaLockRelease` | refused | `hydrangeaLockDecision` with `.refused` | G2 |
| `laneFollow`, `laneAck`, `laneRoleSwitch` | refused (§3.5 item 6); T-B repeats it in `HydrangeaNode.serveLaneFollow` | a `laneFrame` end `.notDesignated` for a follow; nothing otherwise | G2 |
| `viewOpen` | refused unless `GuestServingPolicy.admitsLiveView(namespace:grant:)`, which admits no namespace in T3 (table D) | the view closed with `.forbidden` | G2 (verb `view <namespace>`) |
| `viewUpdate`, `viewInput`, `viewAck`, `viewClose` | passed to the mux; inert, since a guest has no open view | as today | none |
| `requestPairingCode`, `cancelPairingCode`, `respondMacPair` | refused (only the user's own devices admit devices) | `error(.unauthorized)` | G2 |
| `credentialManifest`, `credentialProvision`, `credentialRevoke` | dropped (Track S: guest senders refused; T6 revisits the manifest for C) | none | G9 for `credentialProvision` (its record count), G2 otherwise |
| `agentLoginBegin`, `agentLoginCallback`, `agentLoginCancel` | refused | `error(.unauthorized)` | G2 |
| `appRequest`, `updateSettings` | refused | `error(.unauthorized)` | G2 |
| `registerLiveActivity`, `endLiveActivity`, `registerPushToStartToken`, `setForeground` | dropped (the glance is the whole mesh's aggregate) | none | G2 |
| `intelligenceResult` | dropped (a guest is never enrolled) | none | none |
| `meshRoster` | dropped before the bridge (`MeshRosterMerge.apply` already ignores a guest sender, rule 1) | none | G2 |
| (critic) `subscribe`, `fetchTranscript`: order of the check | the guest verdict runs before `subscriptions[sub.sessionID]` is written (today it is written before the snapshot is read, so a refusal after it would leave a live subscription that `deliver` feeds `.events` and `.toolSummaries` for) and before a fetch is handed to `deferTranscript` | as the rows above | as above |
| (critic) `laneFollow`, every subject | the refusal covers `.session`, `.projectRoot` and `.lease` alike: `HydrangeaNodeLanes.resolve` gives `.projectRoot` no scope floor at all (a view-scope peer is served the root checkout today when the writer is this host), and `ConnectionHandler` checks scope only for `.session`. Tests open all three subjects as a view-scope guest | `laneFrame` end `.notDesignated` | G2 |
| (critic) `listPeers` from a member that lacks `canEnforceGuests` (a phone, a 1042 Mac) | the answer omits every guest pin. Without this a 1042 Mac learns each guest from the peer list (decision s says it never does), and its `transferDestinations(for:)` offers a guest that declares `mac` as a transfer target, because `remotePeers` is the `peerList` answer and is filtered by kind only. A member that advertises the bit gets the list as today | `peerList`, filtered | G12 |
| (critic) `listDashboard`, the guest projection | `GuestServingPolicy.dashboard` also sets each kept `WireProject.rootPath` to nil (a local filesystem path, which names the user's home directory) | `dashboard` | none |

**B. Outbound fan-out (`ConnectionHandler.deliver`, the 16 `HostBroadcast` cases; part T-A).**

| Case | Guest rule |
|---|---|
| `events`, `toolSummaries` | only for subscriptions, which exist only for visible sessions; a grant revision closes the connection, so no subscription outlives its grant |
| `approvalRequested` | only for a subscribed visible session; the tree path is off for guests (`clientServesTreeApprovals` false) |
| `approvalResolved` | dropped (it names no session; T5 revisits) |
| `sessionUpdated`, `transcriptReverted` | V and visible only |
| `sessionList` | V: filtered; otherwise dropped |
| `dashboard` | `GuestServingPolicy.dashboard`, as for `listDashboard` |
| `macPairRequested`, `macPairResolved` | never (N7) |
| `casts` | table E, per cast |
| `settings`, `intelligenceCatalog` | never in T3 (N2); T5 may open the catalog for D |
| `hydrangeaHeadAdvanced`, `hydrangeaStorageChanged`, `hydrangeaLockLedgerAdvanced` | never (N3) |
| (critic) the owed-snapshot flush, `ConnectionHandler.flushOwedSnapshots` | it re-reads `bridge.sessionSummaries()` and `bridge.dashboardSnapshot()` and sends them whole when a `sessionList` or `dashboard` was deferred behind the backlog. A guest can force that path by draining slowly, so the filter of `listSessions` and `listDashboard` applies here too. Rule for T-A: every `sessionList` and `dashboard` this connection sends, whether a reply, a fan-out copy or an owed re-read, passes the one guest filter; a test holds the guest's backlog above `snapshotDeferBacklogBytes` and asserts the flushed list holds only visible sessions |
| (T3-18, 2026-11-12) `guestBroadcast`, the per-connection decision | `SyncHost.fanout` delivers to connections one after another, so the guest verdict runs on every member's path too. It never asks the bridge for the session list. `sessionUpdated` is sent when the session is in the connection's visible set (or leaves it, which ends any subscription), dropped when it is in the hidden set, and, for a session in neither, not sent: a granted one schedules one lookup in the host's own list, off the fan-out path (one lookup at a time, coalesced), which sends its current summary as a `sessionUpdated` when it is found visible; one it does not find visible joins the hidden set until the next rebuild, so a mirror or a Scratch chat costs one lookup. `transcriptReverted` is sent only for a session in the visible set. `bridge.guestProjectKeys()` is fetched at most once per connection and again only when a dashboard's project set changes, which also clears the hidden set. This supersedes table B's reading of "visible" as a fresh read of `sessionSummaries()` (§7.1.2) |

**C. Handshake, unsolicited pushes and wake paths (part T-A).**

| Site | Guest rule | Log |
|---|---|---|
| `ConnectionHandler.helloWelcome`, first pairing | every declared kind, `iphone` and unknown kinds included, goes through `bridge.decideInboundPairing` (today only `canOwnSessions` kinds and `headless` do; T3-6, T3-7). A `Hello` with no `deviceKind` reads as `iphone` (`Hello.kind`), which is what the iOS app sends, so a real phone now waits for the Mac's answer; a node whose inbound policy is `autoApprove` answers at once as today. The trust-on-first-use branch for phones is removed | G6 (T-B) |
| `ConnectionHandler.reapIfStale` while `helloWelcome` awaits a pairing answer (T3-12, N10) | not a guest rule, but in the same handshake: a new private flag, set around the `bridge.decideInboundPairing` call and the `bridge.approveMacPairing` promotion call, makes `reapIfStale` skip the connection; when the answer returns, `lastInboundAt` is reset to now and the watchdog runs as before. The bound on the wait is the bridge's (the node's 120 s ask deadline); a channel the joiner closes meanwhile is not detected until the answer, as today. *Revised by T3-16 (2026-11-12):* `ConnectionHandler` also caps the wait at 135 s (`SyncHost.pairingAnswerCap`, default `ConnectionHandler.defaultPairingAnswerCap`; internal, tests shrink it) and reads the cap as a decline, so the bound no longer rests on the bridge alone; and once the answer returns, a connection that was closed or whose inbound side ended (the joiner closed its socket, which `finishInbound` records while the watchdog is paused) is dropped before anything is pinned or the code is consumed, whatever the answer. The same wait and checks cover the promotion ask (T3-15) | G20 |
| `helloWelcome`, a guest's reconnect | unchanged from T2 (grantless refused; kind and capabilities pinned); new: `hello.pushToken` and `pushTopic` are neither stored nor forwarded to the relay for a guest | none |
| the `Welcome` built for a guest | `settings: nil`, `intelligence: .empty`, `grant` as today; the rest unchanged | G1 after it is sent |
| initial and later roster pushes (`rosterForPeer`, `deliverMeshRoster`) | `MeshRosterFilter`: a guest gets members of kind `mac` (plus `cloud` with R) and no tombstones (§7.1.6); a peer whose `Hello` lacks `canEnforceGuests` gets no guest | G5 |
| `deliverRelayMembership` | unchanged: a guest's relay membership comes from the Macs it dials (§3.5 item 4) | none |
| `deliverRunnerPoolCredential`, `deliverCredentialNeed`, `deliverCredentialRevocation`, `deliverCredentialUpdate` (through `SyncHost.pushCredentialUpdate`), `deliverAgentAuthStatus` | never to a guest (N1) | none |
| `registerIntelligenceWorkerIfOffered`, `deliverIntelligenceRequest` | a guest is never enrolled (N1) | none |
| `startAppEventStreamIfNegotiated` | never started for a guest | none |
| `SyncHost.fanout` (wake and clear pushes), `SyncHost.performLiveActivityPush` | skip every guest pin | none |
| `ConnectionHandler.boundedRetention` | unreachable for a guest (no heads are served) | none |
| (critic) `ConnectionHandler.run`, between `helloWelcome` and `host.register` | `helloWelcome` reads the pin, then `run` awaits `host.register`; `reauthorizeGuests()` walks only registered handlers, so a revocation or grant revision that lands in that gap is missed until the next store change. Once `register` returns, the handler re-reads its pin once and closes if it is gone, is a guest with no grant naming it, or carries a grant revision other than the welcomed one | G3 |
| `helloWelcome`, a hold met by a pairing handshake (T3-13, 2026-11-12) | a hold is a pinned guest with no grant. Met by a reconnect, it is refused as before ("awaiting confirmation"), and its declared kind counts for nothing. Met by a handshake that used this host's pairing code (`HandshakePreamble.mode == .pair`, recorded as `pairingHandshake`), it is answered as a fresh pairing through `decideInboundPairing`, so the user chooses Member or Guest; the just-authenticated static key must equal the held one (`device key mismatch` otherwise), and the held record is replaced only by the user's answer. A decline leaves the hold as it was. A pin that carries a grant is never answered this way | G6 |
| `helloWelcome`, a reconnect that changes a member pin's kind (T3-15, 2026-11-12) | `promotesKind` is true for a change to a session-owning kind from one that is not, for `headless` from a kind that neither owns sessions nor is `headless`, and now for any change to `mac` from another kind, `cloud` included (both own sessions, so it was silent). A guest is never asked (its kind is pinned). A promotion goes through `bridge.approveMacPairing` under T3-12's pause and T3-16's cap; declined or busy closes the connection with the sealed refusal. Cost: a device approved as a Mac on one Mac is asked again on each other Mac when it connects | G20 on a cap |
| `SyncHost.reauthorizeGuests()` through `ConnectionHandler.reauthorize()` (T3-17, 2026-11-12) | closes a connection welcomed as a guest whose pin is gone, revised or no longer a guest; a connection welcomed as a member whose pin became a guest (T3-9); and a connection whose pin's static key changed. A connection welcomed as a member whose pin was only tombstoned stays open until the peer disconnects, as before T3, so the roster carrying the tombstone still reaches it (the mesh leave depends on that); the device cannot reconnect. This replaces the first version, which also closed a member whose pin was gone | G3 |

**D. Live views (deny by default; nothing is admitted in T3).**

| Namespace | Producer | Guest rule | Part |
|---|---|---|---|
| any | the opener `ConnectionHandler.makeLiveViewMux` hands the mux | refused before the bridge unless `admitsLiveView` | T-A |
| `org.hydrangea.workspace.lease` | `HydrangeaNode.openSDKLiveView`, `openWorkspaceLeaseView` | refused for every grant; G7 admits L (the refusal half of gateway G-W11) | T-B |
| `org.hydrangea.retention.roots` | `HydrangeaRetentionRootsProducer` | refused (§3.5 item 6) | T-B |
| `org.hydrangea.project.settings` (S3), `org.hydrangea.shared.values` (S2) | `HydrangeaProjectSettingsProducer`, `HydrangeaSharedPreferencesProducer` | refused; the node's environment `peerKind` closure also answers nil for a guest pin, so the producers' `.mac` check fails closed on its own (the guest-safe S2 keys and read-only S3 of §3.6 wait for T4) | T-B |
| any other `org.hydrangea.*` | `openSDKLiveView`'s default | `.forbidden` for a guest (before `.unsupported`) | T-B |
| `com.nucleic.view.terminal`, `.shell`, `.shell-payload`, `.files`, `.vm-screen` | `NucleicLiveViewService.openLiveView` | refused; the backstop resolves the pin from `request.peer.deviceID` | T-D |
| S1 files | no mesh verb serves them to a client today | nothing to do; recorded so T4 adds the check with its verbs | none |

How trust reaches the decision (F4): not through `SyncAppMessagePeer`, whose public shape stays as it is (no SDK change beyond s
and t). `ConnectionHandler` knows its pin and refuses first; the node resolves the pin by `request.peer.deviceID` from its
committed server's `PairedDeviceStore`, as the S3 producer already resolves a kind (gateway plan §6.8 (f) 1, recommended there);
the app's backstop resolves it from `AppStore.pairedDevices`, which carries trust once F1 is fixed.

**E. Cast channels (`GuestServingPolicy.admitsCastChannel(_:grant:)`; part T-A).**

| Channel | Guest rule |
|---|---|
| `runner.presence` | admitted with V or D (decision 3: cards shown whole) |
| `activity`, `messages`, `composer.typing` | refused (they carry session titles and drafts across projects) |
| any channel this build does not name | refused, whatever `CastChannelRegistry.minimumScope` says (F6); `vault.audit` and `gateway.audit` admit guests by name when their waves add them |

Both `serveCastSubscribe` and the `.casts` arm of `deliver` apply it, on top of today's scope and echo checks.

**F. Candidate lists, recipient sites and dial paths.** Lists built from outbound presence (`PeerClient.presences()`, `MeshPeer`)
hold no guest once F8 is closed, because presence exists only for peers this node dials; the rows marked "backstop" check anyway,
so a later change to the dial rule cannot open them.

| Site (symbol) | What it builds | Guest rule in T3 | Part | Log |
|---|---|---|---|---|
| `PeerClient.reconcile`, `PeerClient.manage` | the dial set | never dial a guest pin, whatever its kind and `canHost`; a running dial loop for a pin that is a guest stops | T-A | G4 |
| `PeerClient.roster(_:for:)` | roster pushes to hosts this node dials | the filter keyed on the host's `Welcome.capabilities.canEnforceGuests` | T-A | G5 |
| `PeerClient.consume`, its `.ready` arm (corrected by the critic; the plan named only the `.credentialNeeded` and `.credentialUpdate` arms) | everything a dialed host's messages can cause here | backstop: when the welcome arrives and the host's pin is a guest, the session is closed before any other arm runs (G4). Per-arm checks missed `.credentialRevoked` (deletes this device's credentials and gossips the deletion), `.runnerPoolCredential`, `.intelligenceRequest`, `.casts` (runner cards feed dispatch), `.transcriptReverted` (truncates mirrors) and `.hydrangeaLockLedgerAdvanced`. The two credential arms keep their own check as well | T-A | G4, G8, G9 |
| `PeerClient.pair(with:requestedGrants:requireGuestHolder:)` | guest pairing toward a host | `requireGuestHolder` requires `canEnforceGuests` (N9); the error stays `PeerPairError.hostCannotHoldGuests` | T-A | none |
| `PeerClient.pairAcrossCandidates`, the `.ready` arm, before `pin(welcome:client:payload:)` (T3-8) | the host a joining Mac pins as a member | when `config.selfKind == .mac` and `welcome.kind` is neither `mac` nor `cloud`: disconnect, pin nothing, deliver no grant, and throw the existing `PeerPairError.declined("This device declares itself <kind>, not a Mac or a runner. Pair it from its own side (hydrangead pair --code).")`; no new error case, since `PeerPairError` is public. A joiner of another kind (a `hydrangead` pairing as `headless`) is unchanged. The host has already pinned this Mac by then; it is never dialed back and its pin is the user's to revoke there | T-A | G15 |
| `MeshRosterMerge.apply`, the arm for an unknown non-guest entry (T3-10) | members a roster introduces | auto-pin at control only when the sender is pinned here as a member (`!isGuest`) of kind `mac`; any other sender, and a nil `sender`, pins the entry as a grantless guest at `.view` through `pinNewGuest` (the rule 5 path, now also keyed on the sender's kind). Rule 5 (`headless` from a sender without `canHoldGuests`) stays for member Mac senders | T-A | G13 |
| `MeshRosterMerge.apply`, the existing-member arm, kind and capabilities (T3-10) | gossip updates to a member pin | a sender that is not a member Mac may refresh the label, the signing key when none is pinned, addresses and `lastSeenAt`, but not `kind` or `capabilities`. *Corrected 2026-11-12 (T3-15):* such a sender may not refresh the label either (labels feed the app's retirement of a superseded Mac identity), so it refreshes only a missing signing key, the addresses and `lastSeenAt`; and a member Mac's entry may change the label, capabilities and kind of an existing pin except that it never changes a pin's kind to `mac` (G17), whoever sends it | T-A | G13, G17 |
| `MeshRosterMerge.apply`, the existing-member arm, a guest entry (T3-9) | one device, two trusts | when the entry resolves to guest, carries the same static key, and `verifiedGrant(m.grant, for:store:)` is `.valid`: the pin becomes `trust: .guest`, `grant`, `scope: grant.scopeFloor`, keeping its pinned kind and capabilities and refreshing label, signing key and addresses as the member arm does; reports changed. A member entry never changes a guest (rule 4, unchanged; *except a hold, 2026-11-12, T3-13: see the row below*). The change reaches `refreshPairedDevices`, so `reauthorizeGuests()` closes the device's connections, and `reconcile` stops dialing it (F8 row) | T-A | G14 |
| `HydrangeaNode.dispatchCandidates` (`HydrangeaNodePresence.swift`), ranked in `HydrangeaNodeDispatch` | dispatch targets | backstop: every card whose origin pin is a guest is excluded | T-B | G10 |
| `HydrangeaNode.standbyElectionInputs` | standby and mirror election peers | backstop: guest pins excluded | T-B | G11 |
| the `mirrorPeerEligible` closure in `HydrangeaNode+Lanes.swift` | lane mirror peers | false for a guest pin | T-B | none |
| `HydrangeaNode.serveLaneFollow` | lane serving | refuses a guest peer with `.notDesignated` | T-B | G2 |
| `HydrangeaNode.replicationPeers` (feeds `MeshPeer.hydrangeaPlacementAdvertisement`) | durability placement members | backstop: guest pins excluded (decision 15) | T-B | none |
| the evacuation target gathering in `HydrangeaNodeEvacuation.swift` (input to `HydrangeaEvacuationPlanner`) | evacuation targets | backstop: guest pins excluded | T-B | none |
| the grantor candidate list in `HydrangeaNode+LeasePlacement.swift` | grantors this node borrows from | backstop: guest pins excluded | T-B | none |
| `HydrangeaLeaseGrantor.admit` | lease takers | unreachable for a guest in T3 (the view is refused); G7 adds the admission rule | none | none |
| `HydrangeaNodeDiagnostics` fleet-gate rows and `controllerIDs` | crypto floor, decode gate, controller count | guest pins left out of the gates and of `controllerIDs` | T-B | none |
| `HydrangeaNode.respondToInboundPairing(generationID:deviceID:requestID:approved:)` | phone answers | ignored unless the pending joiner declares `mac` and requests no grants (T3-2, kept by T3-7: an `iphone` joiner is answered on a Mac) | T-B | G7 |
| `HydrangeaNode.respondToInboundPairing(_:)` | the Mac's own answer | behaviour unchanged; logs | T-B | G6 |
| `HydrangeaNode.refreshPairedDevices` | the store-change funnel (revoke, grant edit and both roster merges reach it) | when the snapshot changed, `await committed.host.reauthorizeGuests()`. Critic: the snapshot carries `lastSeenAt`, which every hello and `addressUpdate` anywhere moves, so call it only when the set of (device ID, trust, grant revision) changed | T-B | G3 (written by T-A) |
| `HydrangeaNode.leaveNodeMesh` (`HydrangeaClientMembership.swift`; public entry `HydrangeaNode.leaveMesh()`) (T3-11) | the node's leave | the departing set is every pin whose kind `canOwnSessions` or that `isGuest`; phones and member `headless` pins stay. The existing `refreshPairedDevices` call then reaches `reauthorizeGuests()`, which closes each guest's connections, and the existing relay-membership loop revokes them. The return value names the guests too; the signature is unchanged and the doc comment on `leaveMesh()` in `HydrangeaNodeClient.swift` is updated | T-B | G16 |
| `HydrangeaNode.lockAuthorityKnownMembers`, `reachableMeshDeviceIDs` | lock succession and dead-holder clocks | no change: a guest can neither acquire nor release a lock | none | none |
| `HydrangeaNode.peerSummaries` | `listPeers` answers | no change in the node; a guest gets `peerList([])`, and a member without `canEnforceGuests` gets the list with guests removed (both in `ConnectionHandler`, table A) | none | none |
| (critic) `HydrangeaServerBridgeAdapter`, every forward that carries the sender: `receiveCredentialProvision`, `receiveCredentialRevocation`, `receiveCredentialManifest`, `beginAgentLogin`, `startChatAcknowledged`, `startChatDirect`, `createProject(_:from:)`, `receiveTransferOffer`, `receiveComposerTyping`, `handleAppRequest`, `appEvents(for:)`, `openLiveView`, `intelligenceWorkerConnected`, `receiveIntelligenceResult`, `laneFollow`, `laneAck`, `laneRoleSwitch` | the node-side route of the bridge. With a committed node server (every production Mac) `credentialRevoke` lands in `HydrangeaNode.landCredentialRevocation`, which records the tombstones, deletes the material through the credential delegate and re-broadcasts to every connection and every dialed host; `credentialProvision` lands in `hostLandCredentialProvision`; `agentLoginBegin` in `hostBeginAgentLogin`; `startChat` with an id in `HydrangeaNode.dispatch(chat:requestID:from:)`; `createProject` with `materialize` in `HydrangeaNode.materializeProject(_:from:)`, which binds a namespace to the sender and fetches from it; `transferOffer` in `HydrangeaNode.receiveTransferOffer`. `AppStore.receiveCredentialRevocation` and `AppStore.mergeMeshRoster` are not reached on this route, so the T-C backstops for them guard nothing in production | backstop: each forward resolves the sender's pin from the committed server's store and refuses a guest before it calls the node or the host bridge, with table A's answer; `openLiveView` refuses before `openSDKLiveView` and before the live-view delegate. Verbs whose bridge call carries no sender (approvals, input, session control, todo verbs, transfer chunk, commit and cancel, `respondToMacPairing`, whose `deviceID` is the joiner, `updateSyncedSettings`, the lock verbs) have no backstop: `ConnectionHandler` is their only gate, and table A's tests are their only proof | T-B | G2 |
| (critic) `AppStore.materializeProject(_:from:)` (`AppStore+HydrangeaNode.swift`) | the app half of materialization | backstop: a guest sender is refused with `WireError(.unauthorized)` before `materializeHydrangeaProject` | T-D | G2 |
| (critic) `HydrangeaNodeTransferTransport.openChannel` (`HydrangeaClientRuntime.swift`) | the transfer destination's channel | needs nothing: it requires a connected outbound presence, and with F8 closed no guest has one. Its `peer.kind.canOwnSessions` test reads the presence, not the pin | none | none |
| (critic) `HydrangeaNodeLanes.resolve` and the lane environment's `connectedPeerIDs`, `HydrangeaLockAuthorityHandover.connectedPeerIDs`, `HydrangeaStandbyElection` | lane, mirror, standby and lock handover peers | needs nothing beyond the rows above: each reads outbound presence only (`peerSnapshot`), which holds no guest once F8 is closed; lane serving is refused for guests before `resolve` (table A) | none | none |
| `AppStore.syncManagedCredentialsToPeers` | Git bundle, provider logins, project keys | guest pins dropped before `managedCredentialKinds` is asked (N6) | T-C | G8 |
| `AppStore.projectKeyRecipient(for:authenticatedAs:)` | project-key recipient | passes `isGuest: paired.isGuest`; `ProjectKeyRecipient` refuses a guest | T-C (call), T-D (type) | G8 |
| `AppStore.receiveCredentialProvision`, `receiveCredentialManifest`, `receiveCredentialRevocation`, `landProjectKeyBundle` | credentials from a sender | backstop: a guest sender is dropped | T-C | G9 |
| `AppStore.meshDispatchCandidateIsEligible`, `hasMeshDispatchHosts` | the app's dispatch targets | guest pins excluded | T-C | G10 |
| `AppStore.transferDestinations()`, `transferDestinations(for:)` | transfer targets | guest pins excluded. Critic: `transferDestinations(for:)` lists the owner's `remotePeers` (a `PeerSummary` has no trust), so an entry is offered only when this Mac pins that device as a member; an unknown or guest device ID is left out. *Recorded 2026-11-12 (T3-19):* a deliberate change for members, not only for guests: a Mac the owner has not yet pinned here (gossip not yet arrived) is not offered until it is | T-C | none |
| `AppStore.hasLiveCloudRunnerPeer`, `isCloudRunnerHost`, `liveCloudRunnerCount`, `pruneStaleCloudRunnerPeers`, `trackCloudRunnerDisconnects` | cloud runner bookkeeping | a guest that declares `cloud` is not a runner | T-C | none |
| `AppStore.reconcileSupersededMacIdentities` | superseded-identity tombstones | guests neither supersede nor are superseded (N5) | T-C | none |
| `AppStore.recordInboundDeviceChanges` | inbound connection log rows | a guest is labelled a guest, not a phone | T-C | none |
| `AppStore.sendMeshMessage`, `resolveMeshHost` | mesh message hosts | never resolve to a guest | T-C | none |
| `AppStore.startChatDirect(_:requestID:from:)`, both `startChatAcknowledged`, `createProject(_:from:)`, `receiveComposerTyping(_:from:)`, both `handleAppRequest(_:from:)`, `beginAgentLogin` (both files), `intelligenceWorkerConnected` | sender-attributed bridge calls | backstop refusal for a guest sender, with table A's answer. *Extended 2026-11-12 (T3-19):* every one of these asks `AppStore.refusesGuestSender`, which resolves the sender through `senderPinStanding` and refuses a guest (G2) and a sender with no pin (G21, logged as unknown, not as a guest) | T-C; T-D for the `AppStore+HydrangeaNode.swift` `beginAgentLogin` | G2, G21 |
| `AppStore.mergeMeshRoster` | the app's roster merge | no change (corrected by the critic). The adapter routes every merge to `HydrangeaNode.mergeClientMeshRoster` whenever a node server is committed, which is whenever a `ConnectionHandler` exists, and that path reaches `refreshPairedDevices`. Calling `reauthorizeGuests()` from the app would also need it `public` across the package boundary (§7.1.3) | none | none |
| `AppStore.leaveMesh` (T3-11) | leaving the mesh | the app's leave does not call the node's: it tombstones through `syncHost?.tombstone(deviceID:)`, and nothing on that route reaches the node's `refreshPairedDevices`, so a guest tombstoned the same way would keep its live connections. Rule (*order corrected 2026-11-12, T3-19: the guests are revoked first, then the members, then the gossip; the first version of this row said after the member loop; the code does it before it, so that the guests' tombstones and the final gossip reach the members over links that are still up, which decision y needs for the other Macs to revoke this Mac's guests too*): each pin in `pairedDevices` with `isGuest` is revoked through `hydrangeaNode?.revokePairedDevice(id:)` (the path Revoke in the Guests group takes: tombstone, refresh and `reauthorizeGuests()`, reconcile, gossip, relay revocation), its `projectKeySharingGrants` entry cleared and it is removed from `pairedDevices` with the departing members. The member set, the project-key purge, the lifecycle transaction and the resets are unchanged. The guests' tombstones ride the roster gossip the leave already sends, so members still connected apply them as they apply the member tombstones | T-C | G16 |
| `projectKeySharingHostIDs` (`AppStore+ProjectKeySharing.swift`) | per-dispatch key recipients | guest pins excluded (per-dispatch keys to guest runners are T7) | T-D | G8 |
| `claudeRefreshHolder`, `managedGitPeerStatuses` (`AppStore+ProviderCredentialSync.swift`) | refresh election, Managed Git rows | guest pins left out of `pairedMacs`, of the holders and of the rows | T-D | none |
| the peer-list sites in `AppStore+SharedPreferences.swift` and `AppStore+SharedProjectSettings.swift` | S2 and S3 consumers | backstop: guest pins excluded | T-D | none |
| `StandbyPickerModel` row building | the standby picker | guest pins excluded | T-D | none |
| `SidebarMeshStatus` (its `kind == .mac` rows) | the sidebar's Macs | guest pins excluded | T-D | none |
| the `.inboundPairingRequested` arm of the node event fold (`AppStore+HydrangeaNode.swift`) | `MacPairRequest` and the phone broadcast | `MacPairRequest` carries `kind` and `requestedGrants`; `.macPairRequested` is broadcast only for a joiner declaring `mac` with no requested grants, so an `iphone` joiner reaches the Mac's sheet and not the phones (T3-7) | T-D | none |
| `AppStore+HydrangeaNetworkActivity.swift` (`.inboundPairingRequested` and connection rows) | Network activity rows | rows name the declared kind, the requested grants and guest status | T-D | none |
| peer lists in `RemoteAccessView`, `HydrangeaMeshViewerWindow`, `MeshGraphView`, `HydrangeaStoreViewerWindow` | UI | a guest appears only in the Guests group or section, never as a Mac or a phone | T-E | none |
| (critic) `HydrangeaFleetGateView` (its rows from `store.pairedDevices`) | the app's fleet-gate summary | guest pins left out, matching T-B's node-side rows | T-E | none |
| the Leave mesh `confirmationDialog` message in `RemoteAccessView` (T3-11) | what the user is told before leaving | names the guests that will be removed with the Macs ("and <n> guest(s)"), from `store.guestPins` | T-E | none |
| `MeshRosterMerge.apply`, a hold meets a member entry (T3-13, 2026-11-12) | a pinned guest with no grant (rule 5 or the T3-10 arm) and a non-guest entry for the same device and static key | when the sender is a member Mac (`senderIntroducesMembers`) and, for a `headless` entry, advertised `canHoldGuests` (`endsHold`, the terms of that Mac's introduction of an unknown device), the pin becomes a member (`pinHeldAsMember`): `trust` and `grant` cleared, scope control, and kind, capabilities, label and `pairedAt` taken from the entry, the pinned key kept, a missing signing key filled, addresses merged; reports changed. Any other sender leaves the hold as it was. A pin that carries a grant goes down the existing-guest arm, which never makes it a member. The held device's own push never reaches here (rule 1) | T-A | G18 |
| `MeshRosterMerge.apply`, the tombstone comparison (T3-14, 2026-11-12) | whether a gossiped entry is dominated by a known revocation | the entry's time is `entryTime`: its `pairedAt`, or for a guest entry that carries a grant the earlier of `pairedAt` and the grant's signed `grantedAtMilliseconds` (unverified, so a forged grant can only make the entry older, which fails closed). It applies to a new guest, an existing guest's revision and the guest-wins conversion alike. A pin made from gossip (`pinNewGuest`) is dated no later than its grant's signed time (a hold, no later than now), since a pin dated ahead would outlive every older revocation | T-A | G19 |
| `InMemoryPairedDeviceStore.upsert`, `FilePairedDeviceStore.upsert`, and the `PairedDeviceStore` contract (T3-14, 2026-11-12) | what re-pairing does to a tombstone | `upsert` no longer clears a tombstone older than the new pin: both are kept, the newer pin wins by time wherever they meet (`tombstone(_:)` ignores a death older than the live pin; `MeshRosterMerge` passes an entry paired or granted after it), and the tombstone is still gossiped. Nothing may read "a tombstone exists" as "the device is dead" without that comparison. `removeTombstone` stays an explicit clear and nothing prunes by age or count. No file-format change: a device and a tombstone for one ID were always both representable. Build 1042 drops the kept tombstone at its next upsert | T-A | none |
| `AppStore.senderPinStanding`, `refusesGuestSender`, `isGuestSender` (`AppStore+GuestProjects.swift`, `AppStore.swift`) (T3-19, 2026-11-12) | the one rule behind the app's sender backstops | while the sync server runs the sender's pin is read from the paired-device store the connection layer itself checks (`syncPairedStore`), which `pairedDevices` trails by one fold, and a guest in either copy counts as a guest; with no server the projection is the only copy. The result is `member`, `guest` or `unknown` (no pin). Every sender-attributed entry point (table F's rows above, the app's live views, `intelligenceWorkerConnected`, `intelligenceResult`, `composerTyping`) refuses a guest and an unknown sender, logging G2 or G21. The credential receive paths (`receiveCredentialProvision`, `receiveCredentialManifest`, `receiveCredentialRevocation` and `landCredentialUpdate(_:from:kind:tombstones:)`) refuse a guest by the same store and leave an unknown sender to their own pin checks, which predate guests; so does the send side `mirrorRefreshedCredentials`, which skips a connected guest. The private `landProjectKeyBundle` keeps its own check against the projection (`isGuestPin`), now an inner backstop behind `receiveCredentialProvision`'s. `sealCredentials(for:requestedBy:kind:tombstones:)` seals nothing unless the requester resolves to a member pin (G8 for a guest, G21 for none): without this, a requester `projectKeyRecipient` could not find reached `sealedEnvelope` with no recipient, which skipped its guest test | T-C, T-D | G2, G8, G21 |
| `MacPairRequest.kind`, `answerPendingMacPairing(_:requestID:)`, `macPairSubmittingTimeout` (T3-19, 2026-11-12) | the app's pairing answers | `MacPairRequest.init`'s default kind is `.headless`, not `.mac`, so a construction that forgets the kind preselects Guest; `preselectsMember` is true only for `mac` or `iphone` with no requested rights. The legacy `answerPendingMacPairing(true)` answers Member only for such a request; for any other it logs `pairing: member approval for <8> ignored: declares <kind>[ and requests grants]` and leaves the request pending (declining is unchanged). A request left `.submitting` because the node's close never arrived is closed and retired after 150 s (the node's 120 s plus a margin), logged `pairing: answer for <8> never closed by the node; closed here after <duration>`, so it cannot make the fold drop every later request | T-C | none |
| `PairingRequestSheet`, `AppWidePairingSheet`, `PairingRequestMenuBarLabel`, `GuestGrantEditor` (T3-20, 2026-11-12) | the sheet and who presents it | the sheet is presented by exactly one host at a time (`PairingSheetPresenter`): `PairingQRSheet` while it is open, so answering cannot close that window, and otherwise the main window, through `RootView`'s `presentsPairingRequests()`. A request that arrives while no window exists opens the main window from the menu-bar extra's label (`PairingRequestMenuBarLabel`, present only while the background-mode item is inserted). Member is never the default key. The preselection (`PairingDecisionBuilder.preselectedChoice`) is unchanged. Only a right the device asked for and this build acts on (today `mesh.view`) starts ticked; the other known rights it asked for are shown unticked, tagged "Asked for"; rights this build does not know are counted ("<n> rights this version of Nucleic does not know"), never named, shown as a right or signed. An Edit or Confirm sheet compares the revision it opened on with the live pin when saving (`GuestGrantStaleCheck`) and refuses to save, saying why, when another Mac changed the grant or the device is no longer a guest | T-E | none |

#### 7.1.3 Frozen interfaces between parts

Every declaration below is added by one part and used by another. Signatures are exact; parts are written in parallel against them.

**HydrangeaProtocol (T-A; used by T-B).** `WireCapabilities` (`Sync/WireMessages.swift`) and `WireClientCapabilities`
(`Sync/PeerTypes.swift`), `Sendable`, `Codable` and `Equatable` as today, each in the same five places:
```swift
/// T3 (tenancy plan §7.1): this node enforces the guest rules at every serving site. It gates traffic: a node never sends a
/// guest roster entry to a peer that did not set it. Implies `canHoldGuests`. Encoded only when true; omitted means false.
public let canEnforceGuests: Bool
// memberwise init: a new last parameter, after `canHoldGuests: Bool = false`
canEnforceGuests: Bool = false
// CodingKeys: `case canEnforceGuests`, after `case canHoldGuests`
// init(from:): self.canEnforceGuests = try c.decodeIfPresent(Bool.self, forKey: .canEnforceGuests) ?? false
// encode(to:): if canEnforceGuests { try c.encode(true, forKey: .canEnforceGuests) }
```
Not added to `PeerWireObservation`, `PeerClient.PeerPresence` or `MeshPeer`: nothing reads it there, and a non-optional Bool on
`MeshPeer` breaks the pinned DTO fixtures (KG `MeshPeerPresenceFoldCapabilityDrop`). `MeshRosterMerge` rule 7 stays keyed on
`canHoldGuests`: keying it on the new bit would turn a 1042 Mac's gossip of member `headless` devices into grantless guests, which
the capability rule forbids. T3-10 adds a condition beside it keyed on the sender's pinned kind and trust, not on any capability
bit, so it gates nothing on `canEnforceGuests` either.

**HydrangeaMesh, `SyncHostBridge.swift` (T-A; used by T-B, T-D and T-E).**
```swift
/// One local project a guest grant can name (tenancy plan §7.1; owner decision t).
public struct GuestProjectKey: Sendable, Equatable, Hashable {
    /// `SharedProjectIdentity.key`: `project.<rootCommitSHA>`, else `project.remote:<normalizedRemote>`; the string a
    /// `GuestGrant.projects` entry holds.
    public let key: String
    /// The host's `SessionSummary.projectID` for sessions in this project.
    public let projectID: String
    /// The project's display name, for the picker.
    public let name: String
    public init(key: String, projectID: String, name: String)
}

// in `public protocol SyncHostBridge`:
/// The host's projects a guest grant can name. A project with no repo identity is left out, so a project-scoped guest never sees
/// it. The default returns none, so a host that does not implement it serves a project-scoped guest nothing.
func guestProjectKeys() async -> [GuestProjectKey]

// in `extension SyncHostBridge`, beside the `decideInboundPairing` default:
public func guestProjectKeys() async -> [GuestProjectKey] { [] }
```
`ConnectionHandler` asks for it on each filtering operation for a guest and never keeps it past one reply or broadcast.
*Revised 2026-11-12 (T3-18):* it keeps it. A guest connection fetches the keys once and caches them, fetching again only when a
dashboard's project set changes (`noteGuestProjectSet`); the grant needs no invalidation there, because a revised grant closes
the connection. Reading the keys and the session list afresh per broadcast made every status broadcast to members wait on that
scan.

**HydrangeaMesh, `SyncHost.swift` (T-A; called by T-B).** On `public actor SyncHost`:
```swift
/// Re-reads the pin of every registered connection and closes the connection when the pin is gone (revoked), when it is a guest
/// without a grant naming it, or when the guest's grant revision differs from the one its `Welcome` carried (the guest learns
/// the new grant on reconnect). A connection welcomed as a member whose pin is now a guest (T3-9) counts as a revision change
/// and closes. Idempotent; one store read per connection.
package func reauthorizeGuests() async
```
A member connection whose pin is gone is closed too, logged `mesh: <8> connection closed: revoked`; one whose pin became a guest is
logged G3 with `grant revised r0 to r<new>`.
*Corrected by the critic (2026-11-11):* `package`, not `public`. `hydrangea/` is its own Swift package (the root `Package.swift`
takes it by `.package(path: "hydrangea")`), so the planned T-C caller in `AppStore.mergeMeshRoster` needed `public`, which is a
third public SDK change beyond decisions s and t. That caller is not needed (table F), so the only caller is T-B's
`refreshPairedDevices`, in the same package. A registered handler can still miss a revocation that lands between its hello and
its registration, so `ConnectionHandler.run` re-checks its pin once after `register` returns (table C, critic row).
*Corrected 2026-11-12 (T3-17):* the paragraph above is the first version and is wrong in one place. A member connection whose pin
is gone is not closed: a connection welcomed as a member whose pin was only tombstoned stays open until the peer disconnects, as
before T3, so that the roster carrying the tombstone still reaches it (the leave gossip was otherwise lost whenever a guest
existed). What closes, each logged: a guest connection whose pin is gone, revised or no longer a guest (G3); a member connection
whose pin became a guest (G3, `grant revised r0 to r<new>`); and any connection whose pin carries another static key
(`mesh: <8> connection closed: revoked` for a member). The doc comment on `reauthorizeGuests()` in the code says the same.

**HydrangeaMesh, new `GuestServingPolicy.swift` (T-A; used by T-B).** `package` access, so it is not SDK surface; pure, so
callable from any isolation:
```swift
package enum GuestServingPolicy {
    /// T3: false for every namespace.
    package static func admitsLiveView(namespace: String, grant: GuestGrant?) -> Bool
    /// Table E.
    package static func admitsCastChannel(_ channel: String, grant: GuestGrant?) -> Bool
    /// The grant holds `mesh.view`, and covers `all` or the key `projectKeys` maps `projectID` to.
    package static func mayView(projectID: String, grant: GuestGrant?, projectKeys: [GuestProjectKey]) -> Bool
    /// The guest dashboard of table A.
    package static func dashboard(
        _ snapshot: DashboardSnapshot, grant: GuestGrant?, projectKeys: [GuestProjectKey]) -> DashboardSnapshot
    package static func logServed(deviceID: String, grant: GuestGrant)               // G1
    package static func logRefused(deviceID: String, verb: String, reason: String)   // G2
    package static func logClosed(deviceID: String, reason: String)                  // G3
}
```
The per-verb and per-broadcast verdicts stay private to `ConnectionHandler`.

**HydrangeaMesh, `PeerClient.swift` (T-A; set by T-B).** In `PeerClient.Config`: `package var advertisesCanEnforceGuests: Bool = true`,
sent as `WireClientCapabilities.canEnforceGuests` (corrected by the critic from `public var`: its only setter is T-B, in the same
package, and a public stored property on the SDK's `PeerClient.Config` would be a third public change; the iOS client builds
its `WireClientCapabilities` by hand and never sees this default). T-B sets it from `HydrangeaNode.advertisesCanEnforceGuests` (internal, default
true, beside `advertisesCanHoldGuests`, with `func setAdvertisesCanEnforceGuestsForTesting(_ value: Bool)`), and adds
`canEnforceGuests: Bool` parameters to the internal `WireCapabilities.replacingTransferEnabled` and `replacingNodeCapabilities`.

**Existing and unchanged, used by every part.** `PairedDevice.trust`, `.grant`, `.isGuest` and `.mayOwnSessions` (HydrangeaMesh);
`GuestGrant.holds(_:)`, `.covers(project:)`, `.coversAllProjects`, `.revision`, `.scopeFloor`,
`GuestGrantTerms(grants:projects:kinds:)` and `DeviceGrant.known` (HydrangeaProtocol); `HydrangeaNode.updateGuestGrant(deviceID:terms:)`,
`revokePairedDevice(id:)` and `respondToInboundPairing(_:)` with `HydrangeaInboundPairingResponse(requestID:approved:trust:guestTerms:)`.

**NucleicCore, `Sync/CredentialProvider.swift` (T-D; used by T-C).** In `public struct ProjectKeyRecipient`:
```swift
/// The pin is a guest: no project key is sealed to it, whatever its kind (per-dispatch delivery to guest runners is T7).
public let isGuest: Bool
public init(deviceID: String, kind: PeerKind, learnedSealingPublicKey: Data?, isGuest: Bool = false)
public var mayReceiveProjectKeys: Bool { !isGuest && kind == .cloud }
```
`sealedEnvelope(answering:requestedBy:)` returns nil for a guest recipient.

**NucleicCore, `AppStore.swift` (T-C; used by T-D and T-E).** `AppStore` stays `@MainActor`.
```swift
/// The user's answer to one inbound pairing request (tenancy plan §4).
public enum PairingDecision: Sendable, Equatable {
    case decline
    case member
    case guest(GuestGrantTerms)
}

// `MacPairRequest` gains two stored properties and two trailing init parameters:
public let kind: PeerKind
public let requestedGrants: [DeviceGrant]
public init(
    requestID: UUID, deviceID: String, label: String, staticPublicKey: Data?,
    kind: PeerKind = .mac, requestedGrants: [DeviceGrant] = [])

// on AppStore:
/// Synchronous, like the method it generalizes: claims the request, then answers the node in a task.
public func answerPendingPairing(requestID: UUID, decision: PairingDecision)
/// Kept for existing callers: `.member` when approved, `.decline` otherwise.
public func answerPendingMacPairing(_ approved: Bool, requestID: UUID)
/// Signs the next revision on this Mac; also Confirm for a grantless guest (it gets revision 1). Rethrows
/// `HydrangeaGuestGrantError`; throws `PeerPairError.meshOffline` without a node.
public func updateGuestGrant(deviceID: String, terms: GuestGrantTerms) async throws
/// `pairedDevices.filter(\.isGuest)`, sorted by label.
public var guestPins: [PairedDevice] { get }
// existing and unchanged: `revokeDevice(_:)`, `pendingMacPairRequest`, `pairedDevices`
```
`answerPendingPairing` sends `HydrangeaInboundPairingResponse(requestID:approved:trust:guestTerms:)`: `.member` as
`approved: true, trust: nil`; `.guest(t)` as `approved: true, trust: .guest, guestTerms: t`; `.decline` as `approved: false`.
*Corrected 2026-11-12 (T3-19), three places above:* `MacPairRequest.init`'s `kind` default is `.headless`, not `.mac`, so a
construction that leaves the kind out preselects Guest and never Member (the fold always passes the kind); `MacPairRequest` also
carries `preselectsMember` (true only for `mac` or `iphone` with no requested rights); and `answerPendingMacPairing(_:requestID:)`
is `.member` when approved only for a request that preselects Member, `.decline` when not approved, and an approval of any other
request is ignored and logged, leaving it pending (`pairing: member approval for <8> ignored: declares <kind>[ and requests
grants]`). `AppStore.senderPinStanding(_:)` is internal and added by T-C and T-D's rows of table F.

**NucleicCore, new `AppStore+GuestProjects.swift` (T-D; used by T-E, and by T-A through the bridge).**
`extension AppStore { public func guestProjectKeys() async -> [GuestProjectKey] }`: it satisfies the `SyncHostBridge` requirement
for the conformance declared in `AppStore.swift`; one entry per project with a `SharedProjectIdentity.key`. The node adapter
forwards to it (T-B).

**T3-7 to T3-11 add no declaration.** Each is a rule inside one part's own code, using what exists: `MeshRosterMerge.apply`
keeps its public signature (`sender: String? = nil`; a nil sender now reads as "not a member Mac", which no production caller
passes), `PeerPairError` gains no case (T3-8 throws `.declined(String)`), `HydrangeaNode.leaveMesh()` keeps its signature (its
result now names guests too), and the app's leave calls the existing public `HydrangeaNode.revokePairedDevice(id:)`. So the public
SDK changes stay decisions s and t. T3-12 is private to `ConnectionHandler`. T-F shares no declaration with another part: it uses
only what the iOS app already links (`SyncClient.handshakeHash()`, public in `HydrangeaProtocol`; `WireError.Code.unauthorized`
and `.pairingBusy`), and its new types are internal to the iOS target.

**T3-13 to T3-20 add no public declaration either (2026-11-12).** `MeshRosterMerge.apply` keeps its signature (its new helpers,
`entryTime`, `endsHold`, `pinHeldAsMember`, are private or internal); the stores' `upsert` keeps its signature and changes what it
does to a tombstone; `ConnectionHandler`'s cap is the internal `ConnectionHandler.defaultPairingAnswerCap`, held on `SyncHost` as
the internal `pairingAnswerCap` with a test seam, not an initializer parameter; `reauthorizeGuests()` stays `package`. Added in the
app only: `AppStore.SenderPinStanding` and `senderPinStanding(_:)` (internal), `MacPairRequest.preselectsMember` (app type), and
the sheet's types (`PairingDecisionBuilder`, `PairingSheetPresenter`, `AppWidePairingSheet`, `PairingRequestMenuBarLabel`,
`GuestGrantStaleCheck`). So the public SDK changes are still decisions s and t. One consequence for the part lists below: T3-14
edits `PairedDeviceStore.swift` and `FilePairedDeviceStore.swift`, which T-A's must-not-touch list names, and
`GuestServingPolicy.swift` carries more log helpers than the three the 2026-11-11 list names (one for each of G4, G5, G8, G9, G12
and G15, and one for a member connection closed as revoked); T-A's file list below is the 2026-11-11 one.

#### 7.1.4 The parts

A part owns only the symbols listed for a file; a file marked "whole file" has one writer. No symbol belongs to two parts, and no
file is shared between parts except by distinct symbols as listed. Tests drive the production path end to end: they send real
messages through a real `SyncHost` and `ConnectionHandler`, or real node events through the store's fold, and assert on what
arrives or what the store publishes, never on a value built by hand (the build-1040 regression came from tests that skipped the
fold which dropped a field).

**Part T-A, Mesh** (hydrangea package; builds on Mac and Linux).

Files and regions:
- `hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift`: in `WireCapabilities` only, the five places of §7.1.3.
- `hydrangea/Sources/HydrangeaProtocol/Sync/PeerTypes.swift`: in `WireClientCapabilities` only, the same five places.
- `hydrangea/Sources/HydrangeaMesh/GuestServingPolicy.swift`: new, whole file.
- `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift`: whole file.
- `hydrangea/Sources/HydrangeaMesh/SyncHost.swift`: new `reauthorizeGuests()`; `fanout`; `performLiveActivityPush`.
- `hydrangea/Sources/HydrangeaMesh/SyncHostBridge.swift`: new `GuestProjectKey`; the `guestProjectKeys()` requirement and its
  default.
- `hydrangea/Sources/HydrangeaMesh/MeshRosterFilter.swift`: whole file. The public `push(_:for:recipientHoldsGuests:)` keeps its
  signature (its documentation now says to pass the recipient's `canEnforceGuests`); the internal `outbound` parameter becomes
  `recipientEnforcesGuests`; the log becomes G5.
- `hydrangea/Sources/HydrangeaMesh/PeerClient.swift`: `Config` (one property); the `clientCaps` builder; `roster(_:for:)`;
  `reconcile` and `manage` through one new private `isDialable(_ record: PairedDevice) -> Bool`; the `.ready` arm of the event
  loop in `pairAcrossCandidates` (the `requireGuestHolder` check and the T3-8 host-kind refusal, both before `pin`); the `.ready`,
  `.credentialNeeded` and `.credentialUpdate` arms of `consume` (`.ready` added by the critic).
- `hydrangea/Sources/HydrangeaMesh/MeshRosterMerge.swift` (moved into T-A by T3-9 and T3-10): in `MeshRosterMerge.apply`, the
  existing-member arm and the arm that pins an unknown non-guest entry; two new private helpers,
  `senderIntroducesMembers(_ senderPin: PairedDevice?) -> Bool` (true only for a pin with `!isGuest && kind == .mac`) and
  `mergeGuestEntryIntoMember(_:from:introducedSigningKey:store:senderShort:) async -> Bool`; the type's doc comment (its rule list
  gains T3-9 and T3-10). Not `MeshMember.init(pinned:)`, `isForged`, `verifiedGrant`, `mergeExistingGuest`, `pinNewGuest` or the
  address helpers, which are called unchanged.
- `hydrangea/Sources/HydrangeaTestSupport/SyncTestSupport.swift`: the fake bridge only (`guestProjectKeysToServe` and the method;
  for T3-8's test, a settable `hostKind`, which the fake does not override today, defaulting to the protocol default; for
  T3-12's test, a settable delay before `decideInboundPairing` answers, defaulting to none).

Order: (1) the bit on both structs, with its coding test; (2) `GuestProjectKey` and the bridge requirement; (3)
`GuestServingPolicy`; (4) in `ConnectionHandler`: record `peerIsGuest`, `peerGrant`, `welcomedGrantRevision` and
`clientEnforcesGuests` at hello; then the guest verdicts for tables A, B, C and E as exhaustive switches; the gated live-view
opener; the guest `Welcome`; the roster filter on `clientEnforcesGuests`; `reauthorize()`; (5) `SyncHost.reauthorizeGuests()` and
the push loops; (6) `MeshRosterFilter`; (7) `PeerClient`; (8) `MeshRosterMerge` (T3-10, then T3-9); (9) the T3-12 pause of
`reapIfStale` (table C). The pushes table C lists
for `SyncHost.register` are refused inside the `ConnectionHandler` `deliver*` methods they call, so `register` itself is not
edited.

Must not touch: the rest of `MeshRosterMerge.swift` (above), `PairedDeviceStore.swift`, `SyncAppMessagePeer`, `LiveViewMux.swift`,
`MessageEnvelope.swift`, `MeshCastChannels.swift`, `GuestGrant.swift`, `PeerPairError` (no new case), anything in
`HydrangeaNode` or `hydrangead`.

Tests (through a real `SyncHost` and `ConnectionHandler` over `MemoryChannel` with a `SyncClient`, the harness of
`GuestHandshakeTests`, which exists):
- `hydrangea/Tests/HydrangeaProtocolTests/CanEnforceGuestsCodingTests.swift` (new): for both structs, the key is absent when false
  and present when true, removing it gives the false bytes, an old frame decodes false (the shape of T2's
  `canHoldGuestsEncodedOnlyWhenTrue`).
- `hydrangea/Tests/HydrangeaMeshTests/GuestServingInboundTests.swift` (new): one parameterized case per row of table A against the
  strongest guest (pinned at `control`, holding D and V, declaring `mac`), asserting the answer and that the fake bridge saw no
  call; a V guest sees only its project's sessions, `all` sees every local one, a project with no key is hidden.
- `GuestServingOutboundTests.swift` (new): tables B and E by yielding on the fake bridge's broadcast stream; table C by registering
  against a fake bridge that offers a pool credential, a credential need, tombstones and auth statuses, none of which reaches the
  guest; the guest's `Welcome` has no settings.
- `GuestReauthorizeTests.swift` (new): a tombstone, a grant revision and a grantless pin each close the guest's connection with
  G3; a member's connection survives a guest's revision.
- `PeerClientGuestDialTests.swift` (new): a guest pin of kind `mac` with `canHost` is never dialed (G4); a member is.
- `MeshRosterFilterTests.swift`: a recipient with `canHoldGuests` and without `canEnforceGuests` gets no guest (G5).
- Added by the critic, in the files above: a guest whose backlog holds a `sessionList` and a `dashboard` back receives the owed
  copies filtered (`flushOwedSnapshots`); a guest's `subscribe` to an invisible session leaves no subscription, so a later
  `events` broadcast for it does not reach the guest; `laneFollow` for `.projectRoot` and `.lease` from a view-scope guest ends
  `.notDesignated`; a member whose `Hello` lacks `canEnforceGuests` gets a `peerList` with no guest (G12); a guest revoked while
  its handler awaits `register` is closed once registration returns (G3); a dialed host pinned as a guest is closed at welcome,
  before a `credentialRevoked` it sends is landed (G4).
- Added for T3-7 (`hydrangea/Tests/HydrangeaMeshTests/SyncHostTests.swift`, the two tests that pin the old phone rule):
  `phonePairingSkipsTheMacConfirm` becomes `phonePairingAsksLikeAnyDevice` (a `Hello` with no `deviceKind` reaches the fake
  bridge's `inboundPairingAsks` with kind `iphone`; with `setApproveMacPairing(false)` the phone is refused and nothing is
  pinned); the pairing half of `reconnectPromotingToMacRequiresConfirm` expects that one ask. In `GuestServingInboundTests.swift`:
  an unknown declared kind is asked too (T3-6).
- Added for T3-8, `hydrangea/Tests/HydrangeaMeshTests/PeerClientJoinKindTests.swift` (new): a `PeerClient` with `selfKind .mac`
  pairing with a real `SyncHost` whose bridge's `hostKind` is `headless` (and one that is `iphone`) throws `.declined` with the T3-8
  text, stores no pin and logs G15; with `cloud` and `mac` it pins as today; a `PeerClient` with `selfKind .headless` pairing with
  a `headless` host pins as today.
- Added for T3-9 and T3-10, in `hydrangea/Tests/HydrangeaMeshTests/MeshRosterMergeTests.swift` (existing; both suites): a member
  pin plus a gossiped guest entry with a verified grant becomes a guest at the floor with its kind kept (G14), and the same entry
  with a bad or missing grant changes nothing; a stale guest entry dominated by a tombstone converts nothing; from a member
  `cloud` sender, from a member `headless` sender and from a nil sender, an unknown `mac` entry is pinned as a grantless guest
  at `.view` (G13), while from a member `mac` sender it is a member at control; a member `cloud` sender's entry for an existing
  member keeps that pin's kind and capabilities and still refreshes its label and addresses. Tests that pin the old rule and
  are updated to pass a member Mac `sender` (pinned with `pinMemberMac`): `autoPinsIntroducedMacMember`,
  `pinsPhoneMemberWithoutIntegrityCheck`, `rePairedMemberBeatsTombstone`, `reMergeIsIdempotent`. No fixture under
  `hydrangea/fixtures/protocol-abi` changes: the merge rules change no bytes. `HydrangeaRendezvousRuntimeTests.swift` calls
  `apply` with no sender and asserts only the signing key, which `pinNewGuest` sets the same way, so it is expected to pass
  unchanged; if it does not, T-A passes a member Mac sender there (that test only).
- Added for T3-12, in `hydrangea/Tests/HydrangeaMeshTests/SyncHostLivenessTests.swift` (existing; its harness builds a
  `SyncHost` with `connectionLivenessDeadline: .milliseconds(200)` to `400` and drives a silent client): a fake bridge that
  answers a phone's pairing ask Member after three times the deadline: the client receives its `Welcome` and the device is
  pinned; the same answered Declined: the client receives the sealed `unauthorized` error with `MeshPairing.declinedMessage`,
  not a bare close, and nothing is pinned; after the Member answer, a client that then goes silent is still reaped (the
  watchdog restarted from the answer).
Two-node cases (a T3 host pushing to a client that lacks the bit, and the reverse) use two `SyncHost`s over `MemoryChannel`
pairs; no new fixture is needed. The merge rules are driven end to end through real nodes in T-B's Linux tests.

**Part T-B, Node** (hydrangea package; builds on Mac and Linux).

Files and regions:
- `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift`: whole file.
- `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaProjectSettingsView.swift`: the `HydrangeaNode` extension that builds the
  environment (its `peerKind` closure); not the producer.
- `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaSharedPreferencesView.swift`: the same region.
- `hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift`: `HydrangeaServerBridgeAdapter.capabilities`; a new
  `guestProjectKeys()` that forwards to the host bridge; `laneFollow`; the `extension WireCapabilities` helpers
  (`replacingTransferEnabled`, `replacingNodeCapabilities`). Added by the critic: in the same class, the sender-attributed
  forwards of table F's critic row (`receiveCredentialProvision`, `receiveCredentialRevocation`, `receiveCredentialManifest`,
  `beginAgentLogin`, `startChatAcknowledged`, `startChatDirect`, `createProject(_:from:)`, `receiveTransferOffer`,
  `receiveComposerTyping`, `handleAppRequest`, `appEvents(for:)`, `openLiveView`, `intelligenceWorkerConnected`,
  `receiveIntelligenceResult`, `laneAck`, `laneRoleSwitch`) and one new private helper that resolves a sender's pin from the
  committed server's store. Not the observation bridge class later in the file.
- `hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift`: the `advertisesCanHoldGuests` neighbourhood; `respondToInboundPairing(_:)`.
- `hydrangea/Sources/HydrangeaNode/HydrangeaNodePairing.swift`: `refreshPairedDevices`;
  `respondToInboundPairing(generationID:deviceID:requestID:approved:)`.
- `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift`: the statement that sets `config.advertisesCanHoldGuests`
  (add the sibling); `replicationPeers`.
- `hydrangea/Sources/HydrangeaNode/Convergence/HydrangeaNode+Lanes.swift`: `serveLaneFollow`; the `mirrorPeerEligible` closure.
- `hydrangea/Sources/HydrangeaNode/Convergence/HydrangeaNode+Convergence.swift`: `standbyElectionInputs`.
- `hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodePresence.swift`: `dispatchCandidates`.
- `hydrangea/Sources/HydrangeaNode/Evacuation/HydrangeaNodeEvacuation.swift`: the function that gathers evacuation target peers.
- `hydrangea/Sources/HydrangeaNode/Lease/HydrangeaNode+LeasePlacement.swift`: the grantor candidate list.
- `hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift`: the fleet-gate row building and `controllerIDs`.
- `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientMembership.swift` (added by T3-11): `leaveNodeMesh` only.
- `hydrangea/Sources/HydrangeaNode/HydrangeaNodeClient.swift` (added by T3-11): the doc comment of `leaveMesh()` only ("Tombstones
  session-owning peers and guests; phones and member `headless` devices remain paired").

Order: (1) advertise `canEnforceGuests` (adapter, node flag, client config); (2) `refreshPairedDevices` calls
`reauthorizeGuests()` when the snapshot changed; (3) `openSDKLiveView` resolves the pin first and refuses a guest at every
namespace with G2 (verb `view <namespace>`), before the scope floor, and the S2 and S3 environments answer `peerKind` nil for a
guest; (4) the phone path (G7) and the G6 line; (5) the backstops of table F, the adapter's sender-attributed forwards first
(critic); (6) diagnostics; (7) `leaveNodeMesh` (T3-11).

Must not touch: `HydrangeaLeaseGrantor.swift` (G7 work), `HydrangeaNodeLanes.swift`, the S2 and S3 producer types, the rest of
`HydrangeaClientMembership.swift` (its other paths, `mergeClientMeshRoster` included, already reach `refreshPairedDevices`; the
T3-9 and T3-10 rules live in `MeshRosterMerge`, T-A), `HydrangeaMesh`, `HydrangeaProtocol`, `hydrangead`.

Tests:
- `hydrangea/Tests/HydrangeaNodeTests/HydrangeaSDKLiveViewGuestTests.swift` (new, portable): a node with a seeded guest pin at
  `control` holding D (one declaring `mac`, one `headless`) opens each SDK namespace through
  `HydrangeaServerBridgeAdapter.openLiveView` with a real `SyncLiveViewRequest`: `.forbidden` for all four and for an unknown
  `org.hydrangea.` one; a member still opens them. These are the T3 regression tests gateway §6.8 (e) asks for.
- Additions to `HydrangeaNodePairingTests.swift` (portable): a phone answer to a pending `headless` or grant-requesting joiner
  leaves it pending and logs G7; a phone answer to a plain `mac` joiner pins a member.
- `hydrangea/Tests/HydrangeaNodeTests/HydrangeaServerBridgeGuestTests.swift` (new, portable; added by the critic): with a seeded
  guest pin, each sender-attributed adapter forward is refused with G2 and reaches neither the node nor the host bridge; in
  particular `receiveCredentialRevocation` from a guest records no tombstone and broadcasts nothing, `createProject` with
  `materialize` from a guest reaches no dispatch delegate, and `receiveTransferOffer` from a guest stages nothing. A member sender
  passes each one.
- Additions to `hydrangea/Tests/HydrangeaNodeTests/Linux/LinuxGuestTrustEndToEndTests.swift` (Linux only; two real nodes over
  loopback TCP with the existing `GuestTrustEndpoint` fixture): revoking on the granting node closes the guest's connection within
  5 s and its redial fails; a grant revision closes it and the guest's `receivedGrants()` holds the new revision after
  reconnecting; the guest's opens of the lease and retention views answer `.forbidden`.
- `hydrangea/Tests/HydrangeaNodeTests/Linux/LinuxGuestThreeNodeTests.swift` (new, Linux only; three `GuestTrustEndpoint`s, a new
  arrangement of the existing fixture, which has no three-node test today; the fixture is `private final class
  GuestTrustEndpoint` in `LinuxGuestTrustEndToEndTests.swift`, so T-B makes it and the helpers the new file calls, such as
  `beginJoin`, internal there, found 2026-11-11): Mac A pairs the guest; Mac B, a member that enforces,
  learns it by gossip and serves it; Mac C with `setAdvertisesCanEnforceGuestsForTesting(false)` never learns it (G5 on A);
  revoking on A closes the guest's connection to B (the tombstone reaches B by gossip and B's `refreshPairedDevices`
  reauthorizes). Added for T3-9: B first pins the daemon as a member (seeded, as a 1042-era or phone-approved member would be)
  and the daemon is connected to B; A then pairs it as a guest; after gossip B's pin is a guest at the grant's floor (G14 on B)
  and B closes the daemon's connection (G3). Added for T3-10: a fourth `GuestTrustEndpoint` of kind `cloud`, paired with A as a
  member, admits a new `headless` device as a member on its own side and gossips it to A; A pins it as a grantless guest
  (G13) and refuses its hello until Confirm on A.
- Added for T3-11, in `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodePairingTests.swift` (portable): `leaveMesh()` on a node
  seeded with a member Mac, a `headless` guest, a guest declaring `mac`, a member `headless` device and a phone returns the Mac
  and both guests, tombstones them, and leaves the phone and the member `headless` pin; G16 counts two. In
  `LinuxGuestTrustEndToEndTests.swift`: the guest's live connection to a node that leaves the mesh closes within 5 s (G3) and its
  redial fails. The existing `leaveMeshRevokesEveryDevice` and `leaveMeshTombstonesTheBatchBeforeStalledRevocation` seed Macs only
  and stay as they are.
The Mac runs the portable tests; the Linux files compile only off Darwin.

**Part T-C, `Sources/NucleicCore/AppStore.swift`, sole writer.** No other part edits this file in T3.

Regions: `MacPairRequest`; a new `PairingDecision` beside it; `answerPendingMacPairing` and a new `answerPendingPairing`; new
`updateGuestGrant` and `guestPins` beside `revokeDevice`; and the `AppStore.swift` rows of table F: `syncManagedCredentialsToPeers`,
`projectKeyRecipient(for:authenticatedAs:)`, `receiveCredentialProvision`, `receiveCredentialManifest`,
`receiveCredentialRevocation`, `landProjectKeyBundle`, `meshDispatchCandidateIsEligible`, `hasMeshDispatchHosts`, both
`transferDestinations`, the five cloud-runner members, `reconcileSupersededMacIdentities`, `recordInboundDeviceChanges`,
`sendMeshMessage`, `resolveMeshHost`, `startChatDirect`, both `startChatAcknowledged`, `createProject(_:from:)`,
`receiveComposerTyping`, both `handleAppRequest`, `beginAgentLogin`, `intelligenceWorkerConnected`, and `leaveMesh` (added by
T3-11). (The critic removed `mergeMeshRoster`: table F.)

Order: (1) `MacPairRequest`'s fields, `PairingDecision` and `answerPendingPairing` (T-D and T-E build on them); (2)
`updateGuestGrant` and `guestPins`; (3) the credential sites (N6), then N5; (4) the other backstops; (5) `leaveMesh`.

Must not touch: the `SyncHostBridge` conformance header, `managedCredentialKinds` (filter at its caller), `mergeMeshRoster`,
`approveMacPairing` (it keeps declining: the node route answers pairing), any other source file. `guestProjectKeys()` is T-D's,
not here.

Tests (Darwin, `Tests/NucleicCoreTests/`, through the store's own entry points):
- `AppStoreGuestCredentialTests.swift` (new): with the node fold delivering a guest pin of kind `mac` (a real
  `.pairedDevicesChanged` event, so F1's fix is on the path), `syncManagedCredentialsToPeers` seals nothing to it (G8) while a
  member Mac is sealed; a guest sender's provision is dropped (G9).
- `AppStoreGuestIdentityTests.swift` (new): `reconcileSupersededMacIdentities` with a connected guest named like an offline member
  Mac tombstones nothing.
- `AppStorePairingDecisionTests.swift` (new): each `PairingDecision` reaches the node test double as the expected
  `HydrangeaInboundPairingResponse`; a stale `requestID` is ignored.
- `AppStoreGuestLeaveTests.swift` (new; T3-11), on the fixture of `leaveMeshTombstonesAndPurgesWhileMeshIsRunning`
  (`AppHydrangeaNodeRuntime`, `startSyncServer`): a member Mac, a `headless` guest and a phone upserted into `runtime.pairedStore`
  and delivered to `pairedDevices` by the node's fold (not assigned); after `leaveMesh()`, `runtime.pairedStore.isTombstoned` is
  true for the Mac and the guest and false for the phone, and the published `pairedDevices` holds only the phone. A guest
  connected through the fixture's listener over a `MemoryChannel` is closed (G3), which a bare `syncHost.tombstone` would not do.
- Fallout of T3-7 in `Tests/NucleicCoreTests/AppStoreSyncBridgeTests.swift` (existing; the client setup of
  `phoneSeesRealSessionsAndSnapshot` and `localRenamesPushFreshMetadataToConnectedInstances` only): both pair a client with no
  `deviceKind` against a `SyncHost` whose bridge is the `AppStore`, whose `approveMacPairing` declines every ask by design, so
  under T3-7 both would be refused. Seed the client's pin in the host's `InMemoryPairedDeviceStore` and connect in reconnect mode
  instead. The other app tests that pair with `.pair(secret:)` use `FakeSyncBridge`, which approves by default, and need nothing.

**Part T-D, the rest of NucleicCore.**

Files and regions:
- `Sources/NucleicCore/AppStore+HydrangeaNode.swift`: `private extension PairedDevice { init(_:) }` (F1: pass `trust` and `grant`);
  the `.inboundPairingRequested` arm of the node event fold (build `MacPairRequest` with `kind` and `requestedGrants`; broadcast
  `.macPairRequested` only for `mac` with no requested grants); `beginAgentLogin` (backstop); `materializeProject(_:from:)`
  (backstop; added by the critic).
- `Sources/NucleicCore/Sync/CredentialProvider.swift`: `ProjectKeyRecipient`; `sealedEnvelope(answering:requestedBy:)`.
- `Sources/NucleicCore/AppStore+ProjectKeySharing.swift`: `projectKeySharingHostIDs`.
- `Sources/NucleicCore/AppStore+ProviderCredentialSync.swift`: `claudeRefreshHolder`; `managedGitPeerStatuses`.
- `Sources/NucleicCore/AppStore+SharedPreferences.swift` and `Sources/NucleicCore/AppStore+SharedProjectSettings.swift`: the two
  peer-list sites in each.
- `Sources/NucleicCore/LiveViews/NucleicLiveViewService.swift`: `openLiveView` (a backstop at its top).
- `Sources/NucleicCore/StandbyPickerModel.swift`: row building.
- `Sources/NucleicCore/SidebarMeshStatus.swift`: the Mac rows.
- `Sources/NucleicCore/AppStore+HydrangeaNetworkActivity.swift`: the `.inboundPairingRequested` row and the connection rows.
- `Sources/NucleicCore/AppStore+GuestProjects.swift`: new, whole file.

Order: F1 first (every app check reads it), then the fold, then `CredentialProvider`, then the rest.

Must not touch: `AppStore.swift`, anything under `hydrangea/`, `Sources/NucleicApp`.

Tests (Darwin):
- `AppStoreGuestFoldTests.swift` (new): a `.pairedDevicesChanged` event carrying a guest yields a published `pairedDevices` entry
  with `isGuest`, its grant and revision (assert on the store's value after the fold); an `.inboundPairingRequested` event for a
  `headless` joiner yields a `MacPairRequest` with its kind and grants and no `.macPairRequested` broadcast; the same for an
  `iphone` joiner with no grants (T3-7: the Mac's sheet, not the phones); a `mac` joiner with no grants is still broadcast.
- `CredentialProviderGuestTests.swift` (new): a guest `.cloud` recipient authorizes no project key.
- `GuestProjectKeysTests.swift` (new): projects with and without a repo identity.

**Part T-E, UI** (`Sources/NucleicApp`, Darwin).

Files and regions:
- `Sources/NucleicApp/PairingRequestSheet.swift`: new, whole file. The fingerprint; the declared kind shown as a claim; Member or
  Guest for every kind (Member preselected only for a declared `mac` or `iphone` with no requested grants, T3-7); for Guest, the
  rights (requested ones checked, any may be unchecked), the project picker from `guestProjectKeys()` with "All projects", and for
  C the kinds. It calls `answerPendingPairing(requestID:decision:)`. *Revised 2026-11-12 (T3-20):* "requested ones checked" is now
  only the requested rights this build acts on (today `mesh.view`); the other known rights it asked for are shown unticked,
  tagged "Asked for"; rights this build does not know are counted and never shown or signed; Member is never the default key.
- `Sources/NucleicApp/GuestGrantEditor.swift`: new, whole file. The rights and project editor shared by the sheet and by Edit;
  every right T3 does not act on (D, R, C, and L once it exists) is shown with "not yet in use on this build".
- `Sources/NucleicApp/RemoteAccessView.swift`: the pairing `.alert` (replaced by `.sheet(item:)` on `pendingMacPairRequest`,
  presented from `PairingQRSheet`, where the alert is today, so that showing it does not dismiss the QR sheet: that sheet's
  `onDismiss` calls `AppStore.endPairing`, which closes the pairing window and declines the pending request; added
  2026-11-11 for decision u, since a phone now waits on this sheet); the
  Macs list and the other-devices list (guests excluded); a new Guests group (rights, projects, revision, Edit, Revoke, and
  Confirm for a grantless guest, labelled "Waiting for a Mac to confirm"; T3-10 holds devices there, and Confirm makes them guests
  at r1, so the row says a member needs Revoke and a fresh pairing); the Leave mesh `confirmationDialog` message (it names the
  guests that leaving removes, T3-11). The paste-a-code flow needs no change for T3-8: the refusal arrives as
  `PeerPairError.declined` with its text, which the flow already shows.
  *Revised 2026-11-12 (T3-20, T3-13):* the sheet is no longer presented only from `PairingQRSheet`. Exactly one host presents it
  at a time: `PairingQRSheet` while it is open (so answering still cannot close the window), otherwise the main window through
  `RootView`, and the menu-bar extra's label opens the main window for a request that arrives when none exists. The
  Leave message says the guests are revoked on this Mac and on the Macs connected right now. The held-guest text above is out of
  line with T3-13: the row still tells the user that a member needs Revoke and a fresh pairing, but a hold also becomes a member
  when a member Mac vouches for it or when it pairs with this Mac's code, with no Revoke. The code's text has not been changed.
- `Sources/NucleicApp/Panels/HydrangeaGuestsSection.swift`: new, whole file.
- `Sources/NucleicApp/Panels/HydrangeaMeshViewerWindow.swift`: the phone set and node rows (guests apart), and where the section
  is shown.
- `Sources/NucleicApp/Panels/MeshGraphView.swift`: node colour and label for guests. Corrected by the critic: the graph's nodes come
  from `AppStore.meshGraph` (`AppStore+MeshGraph.swift`) as `MeshGraphDevice`, a public `HydrangeaContinuity` type with no trust,
  and neither file is any part's. The view tells a guest apart by looking its node's device ID up in `store.pairedDevices`
  (which carries `isGuest` once F1 is fixed); `MeshGraphDevice` and `AppStore+MeshGraph.swift` stay unchanged.
- `Sources/NucleicApp/Panels/HydrangeaStoreViewerWindow.swift`: its peer list (guests excluded).
- `Sources/NucleicApp/Panels/HydrangeaFleetGateView.swift`: the rows it builds from `store.pairedDevices` (guests excluded; added
  by the critic).

Must not touch: `Sources/NucleicCore`, `hydrangea/`.

Tests (Darwin, `Tests/NucleicAppTests/PairingRequestSheetDecisionTests.swift`, new; file named 2026-11-11 so the scope is
complete): the sheet's decision builder (a small value type in `PairingRequestSheet.swift`) maps
each choice to its `PairingDecision`, preselects as above (Member for `mac` and for `iphone` with no grants, Guest otherwise), and
never yields `.member` once the user has switched to Guest.

**Part T-F, iOS pairing wait** (decision u; `ios/NucleicRemote`, built only on the Mac with Xcode, by a separate worker; added
2026-11-11).

What it fixes (N11). The iOS app sends no `deviceKind`, so under T3-7 a T3 Mac asks the user before it answers the phone's
`Hello`. Today the app waits for that answer only on LAN and tailnet, which have no bound after the socket is up (the LAN arm's
4 s `lanConnectTimeout` checks only that the socket became ready). Over the relay it closes the attempt 10 s after joining the
room unless the connection is live, because a room with no live Mac swallows frames silently. And a sealed refusal during
pairing is dropped, so a decline sends the app on to its next candidate, which asks the Mac again.

How the phone tells a waiting Mac from a dead room, with no wire change: the Noise handshake (XXpsk0) needs the Mac to answer,
and the Mac asks the user only after the handshake and the `Hello`. So once `SyncClient.handshakeHash()` is non-nil the Mac is
live and the code was accepted, and what remains is the user's answer. Before that point the relay keeps its 10 s bound.

Files and regions:
- `ios/NucleicRemote/NucleicRemote/Models/HostConnection.swift`:
  - `Callbacks`: one new callback, `pairingStateChanged: (PairingAttemptState?) -> Void = { _ in }`.
  - a new internal `enum PairingAttemptState: Equatable { case awaitingAnswer(hostName: String); case ended(String) }`, at file
    scope after `HostConnection`.
  - new private members of `HostConnection`: `static let pairingAnswerWait: Duration = .seconds(130)` (10 s above the Mac's
    120 s ask deadline, so the Mac's own decline normally arrives first; the same value as the 130 s `pairHandshake` deadline
    a joining Mac uses, `PeerConnectionCandidatePlanner.Deadlines.standard`, which the app does not link);
    `pairingAnswerTask: Task<Void, Never>?`; and one helper, `watchPairingHandshake(client:channel:hostName:)`.
  - `attempt(_:plan:)`: in each of its three arms, when `plan.pairingPayload != nil`, call `watchPairingHandshake` after
    `startClient`. In the `.relay` arm the 10 s watchdog stays as it is until the handshake completes.
  - `handle(_:pairingPayload:)`: the `.ready` arm (cancel `pairingAnswerTask`; `pairingStateChanged(nil)`), the `.wireError` arm
    and the `.closed` arm (below).
  - `teardownClient()`: cancel `pairingAnswerTask` beside `lanConnectTimeout`.
- `ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift`: a new `@Published private(set) var pairingAttempt:
  PairingAttemptState?`; in `callbacks(for:)`, the new callback sets it; `pair(with:)` clears it; a new
  `cancelPairingAttempt()` beside `pair(with:)`, which tears down and removes the pairing connection, clears `pairingAttempt`
  and rebuilds the aggregate.
- `ios/NucleicRemote/NucleicRemote/Views/SettingsView.swift`: `PairingIntroView.pairingStatus`; and in `SettingsView.body`, the
  Section that holds "Join a Hydrangea mesh" and "Enter code manually" (one status row, for a phone that is already paired and
  adds another Mac).

The change:
1. `watchPairingHandshake` polls `await client.handshakeHash()` every 250 ms while the attempt is not live. When it becomes
   non-nil: drop the remaining candidates (`connectPlan.remaining = []`: the Mac was reached, and another transport would only
   ask it again), cancel the relay's 10 s watchdog (`lanConnectTimeout`), call `pairingStateChanged(.awaitingAnswer(hostName:))`
   with the code's `hostName`, and start `pairingAnswerTask`, which sleeps `pairingAnswerWait` and, if the attempt is still not
   live, sets `connectivity = .failed(text)`, reports `.ended(text)` with text "No answer from <Mac>. Scan the code again to
   try again." and closes the channel. Reconnects
   (`plan.pairingPayload == nil`) are untouched: they keep 4 s and 10 s, and never meet a sheet.
2. While `.awaitingAnswer`, both views show a plain state in place of "Connecting to your Mac…": a progress indicator, "Waiting
   for <Mac> to confirm this iPhone", the line "Answer on your Mac, and keep this screen open." and a Cancel button that calls
   `cancelPairingAttempt()`. No countdown: the phone does not know when the Mac's 120 s began.
3. The `.wireError` arm: while a pairing attempt is running (`connectPlan?.pairingPayload != nil`), before today's
   `guard connectPlan == nil`, a code of `.unauthorized` or `.pairingBusy` ends the attempt: `connectPlan = nil` (so `.closed`
   dials nothing more), `connectivity = .failed(text)` and `pairingStateChanged(.ended(text))`. Texts: `.unauthorized`, "<Mac>
   didn't approve this iPhone: it was declined, or not answered within two minutes. Scan the code again to try again.";
   `.pairingBusy`, "<Mac> is answering another pairing request. Try again in a moment." The app matches codes only, never
   message text (`MeshPairing.declinedMessage` is in `HydrangeaMesh`, which the app does not link).
4. The `.closed` arm: when a pairing attempt that had reached `.awaitingAnswer` closes without a `Welcome` and with no `.ended`
   reported yet (the socket dropped, or the app was suspended; a `.failed` connectivity already set is kept, as today), report `.ended` with today's "Couldn't connect to your Mac"
   text. Unchanged otherwise.
5. Cancel and a new scan clear the state; success clears it at `.ready`.

*Final state machine, as built (2026-11-12; the steps above are the 2026-11-11 plan).* One task, `pairingAnswerTask`, holds both
phases: it polls `client.handshakeHash()` every 250 ms while the attempt is not live and, once it is non-nil, drops the remaining
candidates, cancels the relay's 10 s watchdog, reports `.awaitingAnswer(hostName:)` and sleeps the 130 s wait; if the attempt is
still not live then, it fails with "No answer from <Mac>. Scan the code again to try again.", reports `.ended` and closes the
channel. The relay arm's 10 s watchdog does not fail an attempt whose handshake completed in the last moments. A sealed
`unauthorized` or `pairingBusy` ends the attempt; a close or a transport failure while waiting reports `.ended` through
`endPairingWaitWithoutAnswer` (the failure's own text if one is set, else the "Couldn't connect to your Mac" text); a teardown
while waiting (Cancel, a new scan, a reconnect pass) clears the state. In `RemoteStore`, `pairingAttempt` is published and tied to
the one connection that runs the attempt (`pairingHostID`): events from any other are ignored, and a scan while an earlier
attempt waits on another Mac replaces it. `cancelPairingAttempt()` also reconnects a Mac the phone was already paired with.
`reconnect()` skips a pairing connection that is connecting or waiting for the answer (`pairingAttemptInFlightHostID`), because
its host is not in the paired registry until the Mac's user answers and the pass would otherwise tear it down, ending the wait
with no message while the Mac's sheet is still up. While waiting, both views show `PairingWaitingRow`: "Waiting for <Mac> to
confirm this iPhone", the phone's own key fingerprint in the grouping the Mac's sheet shows it in, so a person can compare the
two, and Cancel.
*The iOS app did not build at all before this wave, for two reasons older than T3, both fixed with it:*
`hydrangea/Sources/HydrangeaProtocol/Diagnostics/FileDescriptorLimit.swift` used libproc (`proc_pidinfo`) under
`canImport(Darwin)`, which is true on iOS, whose SDK lacks it (now `os(macOS)`, with iOS returning no breakdown); and
`RemoteStore.swift` lacked `.laneRoleSwitch` in two exhaustive switches over `ClientMsg`. `FileDescriptorLimit.swift` is in
`HydrangeaProtocol`, outside T-F's file list; the change is the one line condition and its iOS arm.

What the Mac side does meanwhile (checked 2026-11-11; nothing in T-F moves it):
- The node holds one pending ask at a time for 120 s (`requestInboundPairing`: the request's `deadline` and its `timeoutTask`),
  then resolves it as declined; a second joiner meanwhile gets `.pairingBusy`. This limit is the one the phone's 130 s sits above.
  It does not move.
- The pairing window has no time limit on the node. It ends when the user closes the QR sheet (`RemoteAccessView`'s
  `.sheet(onDismiss:)` calls `AppStore.endPairing`, then `closePairingWindow`), which declines a pending ask; T-E presents the
  pairing sheet from `PairingQRSheet` so that answering does not close the window first. A decline or a timeout does not consume
  the code (`SyncHost.didPair` runs only when a device is pinned), so while the QR sheet stays open the phone can scan the same
  code again.
- The accepting connection's liveness watchdog (60 s, `SyncHost.connectionLivenessDeadline`) closed a joiner waiting on the
  sheet 60 to 80 s after its hello (N10). This limit must move, and does: T3-12, in T-A. Without it a phone's wait ends at 60 to
  80 s whatever the app does.
- The relay room (`Room` in `cloud/nucleic-edge/src/room.ts`) has no per-socket idle limit, and both ends' `RelayWebSocket` ping
  every 25 s, so the room stays open for the whole wait. The relay connection token's TTL gates only the upgrade. Nothing moves.

Limitations, accepted with no wire change (decision u asked for none, and T-F adds no message or field):
- The phone cannot tell a decline from the Mac's 120 s timeout, or from the window closing on the Mac: all three arrive as the
  same sealed `unauthorized`. One text covers them.
- The Mac does not learn that the phone gave up (Cancel, the 130 s bound, a suspended app): the ask stays on the Mac until it is
  answered or times out, and a Member answer then pins a phone that is not listening. Scanning again works: the phone is already
  pinned, so a fresh code connects it with no second sheet (the first code was consumed by the pin). Withdrawing the ask when
  the joiner's channel closes would be Mac work on `ConnectionHandler` and the node's pending ask; it is not in T3.
  *Revised 2026-11-12 (T3-16):* the ask itself still stays on the Mac until it is answered or times out, but a Member answer no
  longer pins a phone that is not listening: after the answer `ConnectionHandler` checks that the joiner is still connected, and
  one that closed its socket meanwhile is neither pinned nor does it consume the code. The phone is then not pinned, and scanning
  the same code again pairs it while the QR sheet is open (with a sheet again). A joiner whose close the Mac has not seen by the
  time the answer returns is still pinned as described.
- iOS suspends the app soon after it leaves the foreground, which drops the socket; hence "keep this screen open".

Order: (1) `PairingAttemptState`, the callback and the store property; (2) the `.wireError` and `.closed` arms (the decline fix
stands on its own); (3) `watchPairingHandshake` and the 130 s bound; (4) the two views and Cancel.

Must not touch: `SyncClient` and anything else under `hydrangea/` (no new `SyncClient.Event`: every exhaustive switch over it,
the C bridge and the smoke client included, would have to learn it), `RemoteStore.Connectivity` (no new case; the state is the
separate `pairingAttempt`), the reconnect paths (`reconnect(to:preferRelay:preferLAN:)`, `buildCandidates`, the retry loop),
`AddDeviceView` and the phone's own code-minting flow, the widgets target, `Sources/`, and `NucleicRemote.xcodeproj` (no new
target or file reference is needed: every edit is in existing files).

Tests. The iOS project has no unit-test target (`NucleicRemote.xcodeproj` has two targets, the app and the widgets), and
`HostConnection` has no tests anywhere; the only host-testable iOS code is the `NucleicRemoteProjection` SwiftPM library, which
compiles just the transcript projection sources. T-F adds no test target (that, and making `HostConnection` testable without a
live `SyncClient`, is more than this part). Its proof is:
- the Mac-side contract it relies on, tested in the hydrangea package: T-A's rewritten `phonePairingAsksLikeAnyDevice` (a
  phone is asked, a decline pins nothing), T-A's T3-12 tests in `SyncHostLivenessTests.swift` (an answer after the liveness
  deadline is welcomed; a decline arrives sealed), and the existing `approvalAfterTimeoutPinsNothing` in
  `MacToMacPairingEndToEndTests.swift` (the 120 s ask deadline);
- the build: the Mac build worker runs `xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -scheme NucleicRemote
  -destination 'generic/platform=iOS Simulator' build` (shared scheme `NucleicRemote`). iOS code cannot be built in the Linux
  containers;
- the owner drill's phone steps (§7.1.7), and acceptance items 12 and 13.

Compatibility:
- An older iOS app against a T3 Mac still gives up 10 s after joining the relay room. Over the relay the user sees today's "Couldn't
  connect to your Mac" text, which ends "then scan again.", while the Mac's sheet stays up. On LAN it waits, and with
  T3-12 it waits for the answer; a Member answer pairs it; a decline is dropped by the old app, which dials the relay with the
  same code, so the Mac shows the sheet a second time and the phone gives up 10 s later with the same text. If the user answers
  Member after the phone gave up, the phone is pinned but does not know it; scanning a fresh code connects it (no sheet, it is
  already pinned). If the user declined or the ask timed out, scanning the same code works while the QR sheet is open.
  *Revised 2026-11-12 (T3-16):* the Member-after-it-gave-up case no longer pins the phone when the Mac has seen the phone's
  socket close: the phone is not pinned, the code is not consumed, and scanning the same code pairs it again (with a sheet again).
- A new iOS app against a 1042 Mac: 1042 pins phones by trust on first use, so the `Welcome` follows the `Hello` at once and the
  longer wait never applies; a dead relay room still fails at 10 s, because the wait is extended only after the handshake.
  1042 never declines a phone, so the new decline handling is not reached. Unchanged for the user.
- A new iOS app against a T3 Mac: the full behaviour above.

**Size.** About 11.5 eng-days against §7's 6: T-A 3.75, T-B 2, T-C 1.75, T-D 1, T-E 1.75, T-F 0.75, build and fixes 0.5. The
critic's pass made it about 9 (T-A 2.75, T-B 1.75); T3-7 to T3-11 added about 1.5 (T-A 0.75 for the merge rules, the host-kind
refusal and the rewritten phone tests; T-B 0.25 for the node's leave and the Linux merge cases; T-C 0.25 for the app's leave and
the two bridge tests; T-E 0.25 for the preselection, the held label and the Leave text), making 10.5; decision u adds about 1
(T-F 0.75, including its Xcode build and a simulator check against a T3 Mac; T-A 0.25 for T3-12 and its tests). §7 is not
changed here.

#### 7.1.5 Ordering

- All six parts can run at once against §7.1.3. T-F has no compile dependency on any other part and none on it: it edits only
  the iOS app and uses only declarations that already exist in `HydrangeaProtocol`. Its behaviour against a T3 Mac needs T-A's
  T3-7 and T3-12, but it is correct against a 1042 Mac too, so it can be written and built at any time. Compile-time
  dependencies among the other five: T-B on T-A (`GuestServingPolicy`,
  `reauthorizeGuests`, the bit, `GuestProjectKey`); T-C on T-D (`ProjectKeyRecipient.isGuest`; the critic removed T-C's use of
  `reauthorizeGuests`); T-D on T-C (`MacPairRequest`'s init) and T-A (`GuestProjectKey`); T-E on T-C and T-D, and on T-A for
  `GuestProjectKey` (corrected 2026-11-11: the list omitted it). T3-7 to T3-11 add no dependency: each lives in one part and uses
  existing declarations (`HydrangeaNode.revokePairedDevice(id:)`, `PeerPairError.declined`, `MeshRosterMerge`'s own helpers),
  and T-B's and T-C's leave rules close connections through `reauthorizeGuests()`, already frozen. If dispatch has to be
  staggered: T-A first, then T-B, T-C and T-D together, then T-E; T-F alongside any of them.
- `AppStore.swift` has exactly one writer, T-C.
- T3 lands on dev as one unit, and no canary carries a subset: the bit says "this build enforces", which is true only once all
  five Mac and hydrangea parts are in. T-F lands on dev with them; it is a separate app and changes no wire, so an iOS build that
  carries it may reach TestFlight before or after the Mac build.
- **Left tidy for vault V2** (another bit on the same two structs, and edits to `WireMessages.swift`, `PeerTypes.swift`,
  `ConnectionHandler.swift` and `PeerClient.swift`): `canEnforceGuests` is last in each struct in all five places, so V2 appends
  after it; every guest decision lives in `GuestServingPolicy` and the exhaustive verdict switches, so V2's `canHoldVaultEntries`
  and `vault.audit` admission are one entry each; the dial rule is the one helper `PeerClient.isDialable`; the coding test is its
  own file for V2 to copy. V2 must not gate anything on `canEnforceGuests` (gateway plan §6.1, capability bits).

#### 7.1.6 Wire and compatibility

**On the wire in T3:** the one bit, on `Welcome` and on `Hello`, encoded only when true. Nothing else: the refusals use existing
messages and error codes; `MacPairRequest` and `PairingDecision` are app-local; `WireMacPairRequest` is unchanged. `protocol-abi`
v1 and v2 keep every byte and the pinned file count, so the ABI check stays at its last count (545 of 545) and nothing is
regenerated; the bit's coverage is the new round-trip test `CanEnforceGuestsCodingTests`, as `canHoldGuests` was covered in T2.
`guest-grant/v1`, `hydrangead-control/v1`, `project-settings`, `shared-values`, `workspace-lease` and `retention-roots` are untouched.
T3-7 to T3-11 add nothing on the wire: they change what a node does with messages it already exchanges (who is asked at pairing,
which host a joiner pins, how a roster is merged, what a leave tombstones). Nor do T3-12 (when the host reaps a connection) and
T-F (how long the phone waits, and what it does with errors it already receives). *Added 2026-11-12:* nor do T3-13 to T3-20: they
change what a node does with rosters, handshakes and store writes it already exchanges (T3-14 keeps a tombstone in the stores
beside a re-paired pin, and changes no file format), and what the app does with the senders it already hears from.

**Mixed versions.**

| Pair | What each side does |
|---|---|
| T3 Mac and a 1042 Mac | The T3 Mac withholds every guest from the 1042 Mac's rosters (G5) in both directions (as host it reads the `Hello`, as client the `Welcome`), and from its `listPeers` answers (G12; critic). The guest's roster from the T3 Mac lists the 1042 Mac (kind `mac`); its dials there fail `unknown device` and back off; the 1042 Mac pins nothing. Residual: a guest product that pairs directly with a 1042 Mac meets the old alert and is pinned as a member; T3's `hydrangead pair --request` refuses such a host (N9); a client that skips the refusal is the known gap of §10 |
| T3 Mac and a phone | Phones lack both bits and get no guest in rosters, as on T2. A phone's answer for a `headless` or grant-requesting joiner is ignored (G7), and such requests are not forwarded to phones. Corrected by the critic: a phone's `listPeers` answer omits guests (G12), as it does for a 1042 Mac, whose `remotePeers` would otherwise learn every guest and offer one that declares `mac` as a transfer target |
| T3 Mac and a T2 `headless` node paired as a guest | Served by the T3 rules; nothing is required of the guest's build; it learns a revision on reconnect, which T2 already handles |
| T3 Mac and a T2 `headless` node that is a member | It lacks `canEnforceGuests`, so it never learns a guest; otherwise unchanged |
| T3 Mac and a T3 member `hydrangead` | It enforces at the mesh layer (T-A and T-B run in it), so it may hold guests; it never dials them, and its bridge's default `guestProjectKeys()` serves a project-scoped guest nothing. A guest's roster omits `headless` members, so a guest rarely reaches it |
| Two T3 Macs | Full rules; revocations and revisions converge by gossip, and each Mac closes its own connections to the guest |
| T3 Mac and a roster from a 1042 Mac (T3-9, T3-10) | A 1042 Mac is pinned as a member of kind `mac`, so it still introduces members: its unknown non-guest entries are auto-pinned at control as today, and an unknown `headless` one is a member too because 1042 advertises `canHoldGuests` (rule 7; the residual of row 1). Its member entries never change a pin's trust either way (rule 4 and T3-9 read only guest entries). It carries guest entries only for guests it learned from T2 Macs, and those are checked by signature like any other, whoever relays them. A device the 1042 Mac pinned as a member through its old alert becomes a guest on every T3 Mac once any member Mac gossips a grant for it (T3-9), while the 1042 Mac keeps serving it as a member, never learning the guest (decision s): the same residual as row 1, closed by upgrading that Mac. *Corrected 2026-11-12 (T3-13):* "its member entries never change a pin's trust" holds for a pin the user made, and not for a hold: a member entry from a member Mac (a 1042 Mac included) ends a hold, so a device a runner introduced and the user has not confirmed becomes a member when a 1042 Mac gossips it as one |
| T3 Mac and a member runner (`cloud` or `headless`, T2 or T3) gossiping its roster (T3-10) | Nothing it introduces becomes a member on the T3 Mac: each unknown entry is held as a grantless guest (G13) until Confirm, and it cannot change a pin's kind or capabilities. Runners admitted by a Mac (`pairAndJoinRunner`, a Mac pasting the runner's code) are unaffected, since the Mac is their introducer. A Mac that joined only through a runner's code (never a Mac's) is held on the other Macs; it is joined to them by pasting one of their codes. *Corrected 2026-11-12 (T3-13):* "nothing it introduces becomes a member" and "it is joined to them by pasting one of their codes" are the 2026-11-11 reading. A held device becomes a member when a member Mac that holds it as a member gossips it as one (`endsHold`), or when it pairs with a Mac's code (the Mac's user is asked, and the key must match the held one); only a runner's own roster, or a runner that reconnects declaring `mac`, cannot end it. So once the user pairs the device directly with one Mac, that Mac holds it as a member and its gossip ends the hold on the others; no revoke is needed |
| T3 Mac and an iPhone, first pairing (T3-7, decision u) | The iOS app sends no `deviceKind`, so it reads as `iphone` and waits for the Mac's sheet. An app with T-F shows "Waiting for <Mac> to confirm this iPhone" once the handshake completes and waits up to 130 s (the Mac's ask ends at 120 s); a decline or timeout ends the attempt with one text and no second ask. An older app closes a relay attempt 10 s after joining the room without a `Welcome` (`HostConnection.attempt`), so a sheet left longer fails it, and on LAN a decline sends it on to the relay, which asks the Mac a second time; scanning again works (a fresh code if the Mac pinned it, since the pin consumes the code). Detail in T-F's compatibility list |
| an iPhone with T-F and a 1042 Mac | 1042 pins the phone without asking, so the `Welcome` comes at once and the longer wait never applies; a dead relay room still fails at 10 s |
| T3 Mac and a joiner of any kind and build waiting on the sheet (T3-12) | The T3 Mac keeps the connection until the answer or its 120 s deadline, where before it closed it 60 to 80 s after the hello. A joining Mac (130 s `pairHandshake`) and a `hydrangead` now get the full window; nothing is required of their build. A 1042 Mac accepting a joiner still reaps at 60 to 80 s. *Revised 2026-11-12 (T3-16):* "until the answer or its 120 s deadline" is now "until the answer, the node's 120 s deadline or, as a backstop for a bridge that never answers, the host's own 135 s cap, which reads as a decline"; and a joiner seen to leave while the user decided is not pinned |
| T3 Mac joining a host by its code (T3-8) | A host declaring `mac` or `cloud` (any build) is joined as today; one declaring anything else is refused after its `Welcome` and before the pin (G15). The host may already have pinned this Mac; it is never dialed and is revoked there by its operator |
| T3 Mac leaving the mesh (T3-11) | The guests' tombstones ride the same gossip as the members' tombstones the leave already sends, and any member that still receives that roster applies them as it applies the member ones, whatever its build. So a guest the leaving Mac pinned can lose its pins on members that hear the leave, not only on the leaving Mac. That follows today's leave gossip, which T3 does not change; it fails closed, and the user re-pairs the guest from a remaining Mac. *Revised 2026-11-12 (T3-19, T3-20):* the Leave message tells the user the guests are revoked on this Mac and on the Macs connected at that moment; a Mac that is not connected then does not hear of it |
| A held device and a member Mac's roster (T3-13, 2026-11-12) | A hold ends on a T3 Mac when the roster of a member Mac (of any build) sends the device as a member, on the terms of an introduction (a `headless` entry needs the sender to advertise `canHoldGuests`), and when the device pairs with that Mac's code. Nothing changes on the wire. A hold that carries a grant is a guest the user made and is never changed by a member entry |
| A revoked, re-paired device and a Mac that was offline (T3-14, 2026-11-12) | The stores keep a revoked device's tombstone after it is re-paired, so the revocation reaches a Mac that was offline for both and its older, wider grant is dropped; the newer pin is taken from the next roster. No wire or file-format change: a device and a tombstone for one ID were always both representable. Build 1042 drops a kept tombstone at its next `upsert`. Open: if every Mac that saw a revocation loses its store, the replay is possible again; tombstones are never pruned |
| A runner or Mac that reconnects with a different kind (T3-15, 2026-11-12) | Any change of a pin's kind to `mac` on a T3 Mac asks the user, `cloud` to `mac` included; gossip never makes it. A device the user approved as a Mac on one Mac is asked about again on each other Mac when it first connects there as a `mac`, since gossip will not have changed that Mac's pin. A 1042 Mac still asks nothing for `cloud` to `mac` |
| T3 Mac and a joiner or peer that never answers or leaves (T3-16, T3-17, 2026-11-12) | The host waits at most 135 s for the answer (the node's ask ends at 120 s), reads the cap as a decline, and pins no joiner it has seen leave. A member Mac whose pin is only tombstoned keeps its connection until it disconnects, as before T3, so the roster carrying the tombstone reaches it; a guest is closed on revocation or revision as in T3's first version |

**The guest's roster has no tombstones (F7).** Consequences: a guest never learns that a member Mac was revoked, keeps that Mac's
pin and may keep dialing it (that Mac is no longer the user's; the user's Macs are unaffected); a guest is not told of its own
revocation by gossip, but by the closed connection and the refused redial (G3, then `unknown device`); a guest's own tombstones
are ignored by members (rule 1). T3 does not change it: tombstones would disclose the IDs of revoked members, and closing the
connection, not gossip, is what ends a guest's access.

**Consequences for the owner (2026-11-12).** What changes for the user that the rules above do not make obvious:
- **Adding an iPhone or iPad from another phone's "Add a device" screen is no longer hands-free.** The new device declares
  `iphone` or no kind, so it meets the pairing sheet (decision u), and the request is answered on the Mac that made the code, not
  on the phones. The sheet now appears on that Mac even with its window closed, when background mode's menu-bar extra is present
  (the extra's label opens the main window, T3-20). With background mode off and every window closed there is no observer: the
  request waits for the window to reopen until the node's 120 s deadline declines it.
- **A device approved as a Mac on one Mac is asked about again on each other Mac when it first connects there** (T3-15). The
  user answers the same question once per Mac.
- **A device a runner introduced is no longer stuck as a refused guest on the Macs** (T3-13): it becomes a member when any Mac that
  holds it as a member gossips it, or when it pairs directly with a Mac's code, with no Revoke. The Guests group's text for a held
  device still says a member needs Revoke and a fresh pairing, which is out of date (§7.1.4, T-E).
- **A revoked guest stays revoked across a re-pairing** (T3-14): a Mac that was offline for the revoke and the re-pair drops the
  old grant when it reconnects, instead of restoring it everywhere.
- **Leave says what it can do** (T3-20): guests are revoked on this Mac and on the Macs connected at that moment; a Mac that is
  not connected does not hear of it.
- **A known regression, not fixed, awaiting the owner:** the Windows host daemon cannot pair a fresh local renderer. See §7.1.8,
  Q6, for the cause and the two options.

#### 7.1.7 Acceptance

T3 is done when the builder's Mac and Linux runs pass with every new test green and the existing suites unchanged, and:
1. A `hydrangead` paired from a T3 Mac meets the sheet; answered Guest with V and one project, the Mac logs G6 and G1, the daemon's
   `receivedGrants()` holds r1, and its session list from that Mac holds that project's sessions only.
2. The same guest regranted with D, so pinned at `control`, is refused at `startChat`, `interrupt`, `revert`, `releaseLocks`,
   `transferOffer`, `hydrangeaLockAcquire`, `laneFollow`, `respondMacPair` and at opening `org.hydrangea.workspace.lease`,
   `org.hydrangea.retention.roots` and `com.nucleic.view.terminal`, each with G2; it receives no `settings`, no runner-pool
   credential, no agent auth status and no `activity` cast.
3. A device declaring `mac` paired as a guest with no grants receives no credential (G8), is never dialed (G4), is not a dispatch,
   standby, mirror, placement or transfer target, and does not get a same-named offline Mac tombstoned.
4. With a third Mac that does not advertise `canEnforceGuests`, the guest never appears there (G5).
5. Revoked on one Mac, the guest's connections to every Mac close within 5 s (G3) and its redials fail; after a grant edit it
   reconnects holding the new revision.
6. A phone's approval of a pending `headless` joiner is ignored (G7); its approval of a pending Mac is applied.
7. (T3-7) A new iPhone pairing with a T3 Mac waits for the sheet, with Member preselected; answered Member it pairs at control,
   answered Guest it is a guest; no phone is offered the request.
8. (T3-8) A T3 Mac pasting the code of a `hydrangead` that declares `headless` is refused with the T3-8 text and pins nothing
   (G15); pasting a runner's (`cloud`) or a Mac's code joins as before.
9. (T3-9) A device that one Mac pins as a member and another pairs as a guest ends as a guest on every T3 Mac after gossip (G14),
   and its member connections close (G3).
10. (T3-10) A device first introduced by a member runner is held on the Macs as a grantless guest (G13) and refused until Confirm.
11. (T3-11) Leaving the mesh on a Mac tombstones its guests with its Macs (G16) and closes their connections (G3); its phones stay.
12. (Decision u, T-F) The iOS build with T-F builds with Xcode, and an iPhone pairing with a T3 Mac over the relay shows "Waiting
    for <Mac> to confirm this iPhone" with Cancel; answered Member after more than 10 s (about 90 s, past the old 60 to 80 s
    reap too) it pairs; declined, it shows the decline text and the Mac shows no second sheet; Cancel returns it to the intro.
13. (T3-12) A joiner whose ask is answered after the host's liveness deadline is welcomed, and a declined one receives the
    sealed error (T-A's tests).
14. (T3-13, 2026-11-12) A device held as a grantless guest becomes a member when a member Mac sends it as a member (G18), and
    when it pairs with this Mac's code and the user answers Member; a `headless` entry needs a sender that advertised
    `canHoldGuests`. A non-Mac sender, a runner that reconnects declaring `mac`, and a pairing with another static key change
    nothing, and a pin that carries a grant is never changed by a member entry.
15. (T3-14) A device revoked and then re-paired keeps its tombstone in both stores and the tombstone is still gossiped; a guest
    entry whose grant was signed before the revocation is dropped even when its `pairedAt` is newer (G19), whether new, a
    revision or a guest-wins conversion; a pin made from gossip is dated no later than its grant's signed time.
16. (T3-15) A reconnect that changes a pin's kind to `mac`, `cloud` to `mac` included, asks the user once; gossip never changes an
    existing pin's kind to `mac` (G17); a sender that is not a member Mac changes neither kind, capabilities nor label (G13).
17. (T3-16) A pairing ask not answered within the cap reads as a decline (G20); a joiner that left while the user decided is not
    pinned and the code is not consumed.
18. (T3-17) A tombstoned member's connection stays open until it disconnects, and the roster carrying the tombstone reaches it; a
    guest's connection closes on revocation, revision or when its pin is no longer a guest; a member's connection closes when its
    pin became a guest or carries another key.
19. (T3-18) With a guest holding `mesh.view` connected, a status broadcast to members makes no read of the session list on the
    guest's account; a session of unknown visibility is not sent to the guest until it has been looked up once, off the fan-out
    path.
20. (T3-19) Each sender-attributed entry point in the app refuses a guest (G2) and a sender with no pin (G21); credentials are
    sealed only to a requester that resolves to a member pin; `leaveMesh` revokes guests first, then members, then gossips; a
    request built without a kind preselects Guest; `answerPendingMacPairing(true)` is ignored for a request that does not
    preselect Member; a request left submitting is closed after 150 s.
21. (T3-20) A pairing request raised with no QR sheet open is presented by the main window, and opens it from the menu-bar extra
    when none exists; Member is never the default key; only a right the device asked for and this build acts on starts ticked,
    and unknown rights are only counted; an Edit or Confirm sheet opened on an older revision refuses to save; the Leave message
    names the guests and says where they are revoked.

**Owner drill (T3; octopus and atlas).** Pair an agent-mode `hydrangead` on octopus as a guest with `mesh.view` and one project
(`hydrangead pair --code <code> --request mesh.view`). On octopus the sheet asks Member or Guest; the Guests group lists the daemon
with its project; the Mesh Viewer's guests section shows it on octopus and, after gossip, on atlas. From the daemon, its node lists
the granted project's sessions on both Macs and nothing else. Edit the grant to add `mesh.dispatch`: the row shows it as "not yet
in use on this build", the daemon reconnects with r2, and a start is refused. Revoke it on atlas: within 5 s both Macs log G3 and
the daemon's reconnects fail. This is owner step 3 at T3's scope; drill A's dispatch half waits for T5. Added for T3-7 and
T3-8: open a pairing window on the daemon (the control verb `pair open`) and paste its code on atlas: atlas refuses it with the
T3-8 text; then pair a phone that is not yet paired with octopus (or one re-paired after Revoke) and see the
sheet with Member preselected. Added for decision u (the phone on the T-F build, Wi-Fi off so it pairs over the relay): the
phone shows "Waiting for octopus to confirm this iPhone"; leave the sheet about 90 seconds, well past the old 10 s, then answer
Member: the phone pairs. Revoke it, show a new code on octopus, scan it, and decline: the phone shows the decline text and octopus shows no second sheet.
T3-9 to T3-11 are covered by the Linux tests and are not drilled on the owner's Macs, since each
revokes or demotes pins mesh-wide.

#### 7.1.8 Owner questions, resolved (2026-11-11)

The five questions the planner and the critic raised were first resolved at their restrictive defaults by supervisor decisions
T3-7 to T3-11, then decided by the owner the same day (third set, decisions u to y), each as recommended. No question remains
open in §7.1. The two narrower points the planner added (beside u and x) and T3-12 stay supervisor decisions, recorded at the
top of this plan.

*Update 2026-11-12:* one question is now open, Q6 below, a regression the reviews found and the implementation did not fix
because the fix needs a public change that only the owner approves. T3-13 to T3-20, made while fixing the other findings, are
supervisor decisions the owner may overturn; they are recorded at the top of this plan, and the "no question remains open"
sentence above is the 2026-11-11 reading.

- **Q1. A joiner that declares `iphone`.** Decided by owner decision **u** (T3-7): it meets the sheet, with Member preselected
  when it requests no grants, and the iOS app waits about two minutes for the answer (part T-F). The owner chose this over
  leaving the iOS app unchanged and over keeping phones on trust on first use. Narrower than the recommendation as first
  written, as a supervisor decision beside u: phones do not approve `iphone` joiners, because `WireMacPairRequest` has no kind
  and a phone would present the joiner as a Mac. Lands in `ConnectionHandler.helloWelcome` (T-A), the fold's broadcast rule
  (T-D, unchanged), the preselection (T-E) and the iOS wait (T-F); the host-side liveness pause the wait needs is T3-12 (T-A).
- **Q2. A Mac joining a host by pasting its code.** Decided by owner decision **v** (T3-8): a host declaring a kind other than
  `mac` or `cloud` is refused before the pin, with `PeerPairError.declined` and the T3-8 text. Lands in
  `PeerClient.pairAcrossCandidates` (T-A); the paste flow already shows the text.

Raised by the critic (2026-11-11), decided the same day:
- **Q3. One device, two trusts.** (A member on the Macs that pinned it first as one, a guest elsewhere, for good, because the
  merge ignored a gossiped entry's trust for an existing member.) Decided by owner decision **w** (T3-9), guest wins: a member
  pin that receives a guest entry whose grant verifies against a pinned member Mac becomes that guest at the grant's floor, and
  its connections close. Lands in `MeshRosterMerge.apply` (T-A, which gains the file) and `reauthorizeGuests()`.
- **Q4. Members admitted by a node that cannot issue grants.** (A product paired with a runner box became a member at control on
  every Mac, since rule 5 holds only `headless` entries from senders without `canHoldGuests`.) Decided by owner decision **x**
  (T3-10): only a member Mac introduces members; a device first learned from any other sender is held as a grantless guest
  until Confirm. As a supervisor decision beside x, such a sender also cannot change a pin's kind or capabilities. Lands in
  `MeshRosterMerge.apply` (T-A).
- **Q5. Guests after `leaveMesh`.** (A `headless` guest's pin survived on a Mac that left the mesh, with its grant on that Mac's
  sessions.) Decided by owner decision **y** (T3-11), superseding T3-5 in part: leaving tombstones every guest pin and closes
  its connections, which revokes those guests mesh-wide. Lands in `HydrangeaNode.leaveNodeMesh` (T-B), `AppStore.leaveMesh`
  (T-C) and the Leave text (T-E).

Raised by the reviews (2026-11-12), **decided by the owner the same day (decision z)**:
- **Q6. The Windows host daemon cannot pair a fresh local renderer. Decided 2026-11-12 by owner decision z: the recommended
  parameter on `SyncHost.beginPairing` is APPROVED (§6 item 14) and built (2026-11-13), in the wave after T3.** `nucleic-hostd` pairs its own WinUI renderer through
  `AppStore.beginLocalRendererPairing(port:)`, which arms a pairing secret on `SyncHost` (`SyncHost.beginPairing`) and opens no
  node pairing window. Under T3 every first pairing goes through `decideInboundPairing`, which on a node whose inbound policy is
  not `autoApprove` (hostd leaves `meshAutoApprovePairing` off; only `nucleicd` sets it) reaches
  `HydrangeaNode.requestInboundPairing`, and its guard that a pairing window is open declines the request at once. So a fresh
  install or a reset hostd cannot connect its renderer. A renderer that is already pinned reconnects by its pin and is
  unaffected. Not fixed in T3 (the fix lands in the wave after it).
  - **Chosen (decision z, 2026-11-12): a parameter on `SyncHost.beginPairing` marking the secret as the local renderer's**, so that
    a first pairing made with that secret is pinned as a member without asking, and never with a grant. It is a public change to
    the hydrangea package, which the owner approved (`OwnerCapabilityGating`, §6 item 14). The secret is minted for the owner-only
    rendezvous file on loopback, which is why no sheet is needed.
  - **Not chosen: leave hostd pairing broken until a later wave.** Nothing else in T3 depends on it; the cost would have been that
    a Windows host cannot be set up or reset until then.

#### 7.1.9 Notes: changes from the earlier planning pass

The earlier pass (its detail lost) was checked against the code; it was right in outline. Corrections and extensions:
1. The inventory is much wider (N1 to N9): pushes made on registration, the settings and catalog broadcasts, durability fetches at
   view scope, the lock verbs, the app's terminal and shell views, the superseded-identity sweep, the refresh election, the phone
   path's member-only resolution, unknown-kind trust on first use, and the `requireGuestHolder` check.
2. Trust does not reach `SyncAppMessagePeer`: `ConnectionHandler` refuses first and the node looks the pin up by device ID, so
   the only SDK changes stay the two approved (s and t). `GuestServingPolicy` is `package`, not public.
3. `reauthorizeGuests()` closes on any grant revision, not only on revocation, because a guest learns a revised grant only from a
   `Welcome`; its callers are the node's `refreshPairedDevices` funnel and the app's `mergeMeshRoster`.
4. The S2 and S3 refusals are node work (T-B: the producers' environments and the router); T-D keeps only the consumer-side
   backstops.
5. `MeshRosterFilter.push(_:for:recipientHoldsGuests:)` keeps its public signature; `MeshRosterMerge` rule 7 stays on
   `canHoldGuests`; the new bit is kept off `PeerPresence` and `MeshPeer`.
6. `MacPairRequest` is declared in T-C's file but built in T-D's fold; its init is frozen with defaulted trailing parameters so
   both compile in parallel.
7. `canEnforceGuests` now also gates `requireGuestHolder` (N9). That check shipped in T2, so this tightens an existing consumer;
   it is a deliberate, visible refusal of guest pairing toward 1042 hosts (`hostCannotHoldGuests`), not a silent loss of sync,
   which is what `MixedVersionCapabilityGateRegression` guards against. Flagged for review rather than assumed.
8. T3's size grows from 6 to about 11.5 eng-days (§7.1.4); this note first said about 8.5, superseded by the
   final figure in §7.1.4 and the closing owner-decisions paragraph.

**Critic pass (2026-11-11).** Read against the same tree, from the transport, the paired-device store and the outbound paths
inward. Changes, each marked "critic" where it lands:
1. Table B: `ConnectionHandler.flushOwedSnapshots` re-reads and sends the whole session list and dashboard when one was deferred
   behind the backlog; a slow-draining guest can force it. Every `sessionList` and `dashboard` to a guest now passes the one filter.
2. Table A: the guest verdict for `subscribe` runs before the subscription is recorded, and for `fetchTranscript` before deferral.
3. Table A: `laneFollow` is refused for every subject; `.projectRoot` has no scope floor in `HydrangeaNodeLanes.resolve`.
4. Table A, table F and §7.1.6: `listPeers` answers omit guests for a member without `canEnforceGuests` (phones, 1042 Macs), new
   log G12. Before, a 1042 Mac learned every guest from the peer list, against decision s, and offered one declaring `mac` as a
   transfer target.
5. Table A: the guest dashboard also clears `WireProject.rootPath`.
6. Table C: `ConnectionHandler.run` re-checks its pin once after `register`, closing the gap in which a revocation lands between
   the hello and registration and `reauthorizeGuests()` cannot see the handler.
7. Table F and T-B's scope: a backstop in `HydrangeaServerBridgeAdapter` for every sender-attributed forward. With a committed
   node server, `credentialRevoke` lands in `HydrangeaNode.landCredentialRevocation` (which records, deletes and re-broadcasts),
   not in `AppStore.receiveCredentialRevocation`; materialization, inbound dispatch, transfer offers, provisions and agent login
   also run on node paths that had no backstop. The verbs with no sender at the bridge are named, with `ConnectionHandler` as their
   only gate. New test file `HydrangeaServerBridgeGuestTests.swift`.
8. Table F and T-D's scope: a backstop in `AppStore.materializeProject(_:from:)`.
9. Table F and T-A's scope: the `PeerClient.consume` backstop moves to the `.ready` arm, closing a session to a host pinned as a
   guest before `.credentialRevoked`, `.runnerPoolCredential`, `.casts`, `.transcriptReverted` and the rest can act.
10. Table F: `transferDestinations(for:)` offers a remote peer only when this Mac pins it as a member.
11. Table F: `refreshPairedDevices` calls `reauthorizeGuests()` only when device IDs, trust or grant revisions changed, not on
    every `lastSeenAt` move.
12. Table F: rows recording why the transfer channel, lane, standby, mirror and lock-handover peer lists need nothing (outbound
    presence only).
13. §7.1.3: `SyncHost.reauthorizeGuests()` is `package`, not `public`, and `PeerClient.Config.advertisesCanEnforceGuests` is
    `package var`. `hydrangea/` is a separate Swift package, so as written the first was a third public SDK change (needed only for
    T-C's call from `AppStore.mergeMeshRoster`) and the second a fourth. With these two corrections the public changes are again
    only decisions s and t.
14. Table F, T-C's scope and §7.1.5: `AppStore.mergeMeshRoster` is unchanged. Every production merge goes through
    `HydrangeaNode.mergeClientMeshRoster`. T-C no longer depends on T-A at compile time. Note 3 above is superseded on this point.
15. T-E's scope: `MeshGraphView` finds guests through `store.pairedDevices`, because `MeshGraphDevice` (public, `HydrangeaContinuity`)
    and `AppStore+MeshGraph.swift` carry no trust and belong to no part; `HydrangeaFleetGateView` added.
16. §7.1.8: questions Q3 (one device, two trusts), Q4 (members admitted by a node that cannot issue grants) and Q5 (guest pins
    after `leaveMesh`), each with the restrictive default recommended.
17. Size: about +0.5 eng-day (T-A 0.25, T-B 0.25), so about 9 in all.

**Decisions folded (2026-11-11).** Q1 to Q5 resolved by supervisor decisions T3-7 to T3-11 under accepted defaults; read against
the same tree. Changes:
1. Decision record: T3-7 to T3-11 added; T3-5 marked superseded in part by T3-11; T3-6 confirmed. §7.1's status line names
   T3-1 to T3-11; N8 points at T3-7 and T3-8.
2. T3-7 is narrower than Q1 (a) as first written: phones still approve only `mac` joiners (T3-2 kept), since `WireMacPairRequest`
   carries no kind. Table C's first-pairing row now sends every kind through `decideInboundPairing`; table F's phone and fold
   rows say so; T-D's fold test and T-E's preselection cover `iphone`.
3. T3-7 test fallout named: T-A rewrites `phonePairingSkipsTheMacConfirm` and the pairing half of
   `reconnectPromotingToMacRequiresConfirm` in `SyncHostTests.swift`; T-C reworks the client setup of two tests in
   `AppStoreSyncBridgeTests.swift`, whose bridge (`AppStore`) declines every pairing ask. 7.1.6 records that the iOS relay attempt
   gives up 10 s after joining the room without a `Welcome`.
4. T3-8: a table F row for the `.ready` arm of `PeerClient.pairAcrossCandidates`, using the existing `PeerPairError.declined`
   (a new case would be a public change); T-A's `PeerClient` region and tests (`PeerClientJoinKindTests.swift`, a settable
   `hostKind` on the fake bridge); no T-E change.
5. T3-9 and T3-10: `MeshRosterMerge.swift` moves from T-A's must-not-touch list into its scope (two arms of `apply`, two new
   private helpers, the doc comment); three table F rows; `reauthorizeGuests()` closes a member-welcomed connection whose pin
   became a guest; `MeshRosterMergeTests.swift` gains the new cases and four nil-sender tests gain a member Mac sender; T-B's
   Linux three-node test drives both rules through real gossip; 7.1.6 says what a T3 Mac does with rosters from a 1042 Mac and
   from member runners. No protocol-abi fixture or golden pins the merge rule.
6. T3-10 also stops a non-Mac sender changing an existing pin's kind or capabilities: the existing-member arm let any member
   sender rewrite `kind` (a phone pin could be gossiped into a `mac`, which then received the Mac's logins, N6).
7. T3-11: `AppStore.leaveMesh` tombstones through `syncHost.tombstone`, which never reaches the node's `refreshPairedDevices`, so
   T-C revokes guests through `HydrangeaNode.revokePairedDevice(id:)`; T-B gains `leaveNodeMesh` and the `leaveMesh()` doc
   comment (`HydrangeaClientMembership.swift` and `HydrangeaNodeClient.swift`, those symbols only); T-E gains the Leave text.
   `AppStore.swift` keeps one writer, T-C.
8. Logs G13 to G16; acceptance items 7 to 11; the owner drill gains the T3-7 and T3-8 steps.
9. 7.1.3 records that T3-7 to T3-11 add no declaration, so the public SDK changes stay s and t.
10. Consistency fixes: 7.1.5 now lists T-E's dependency on T-A (`GuestProjectKey`); T-A's order says the `SyncHost.register`
    pushes are refused in the `ConnectionHandler` `deliver*` methods, so `register` is not edited; a missing blank line between
    tables C and D restored; the new three-node Linux test needs `GuestTrustEndpoint`, which is `private` in
    `LinuxGuestTrustEndToEndTests.swift`, so T-B widens it there; T-E's test file is named. All five parts can still start at once.
11. Size: about 10.5 eng-days (T-A 3.5, T-B 2, T-C 1.75, T-D 1, T-E 1.75, build and fixes 0.5).

**Owner decisions recorded (2026-11-11).** The owner's third set of the day confirmed T3-7 to T3-11 as owner decisions u to y
(phones meet the sheet and the iOS app waits about two minutes; a Mac joins only `mac` or `cloud` hosts; guest wins; only a member
Mac introduces members; leaving tombstones guests), and the rows at the top now point at them; the phone-approval narrowing
(beside u) and the kind-and-capabilities clause (beside x) stay supervisor decisions. Decision u adds part T-F (the iOS app:
`HostConnection`, `RemoteStore` and the two pairing views; a wait of 130 s once the handshake completes, a "Waiting for <Mac> to
confirm" state with Cancel, a decline that ends the attempt instead of asking again; no wire change, no test target, built with
Xcode by a separate worker), closing N11, which had been recorded in §7.1.6 as unowned ("the iOS app is not changed in T3").
Checking the Mac side for that wait found N10: the accepting host's 60 s liveness watchdog closes any joiner still waiting on
the sheet, so supervisor decision T3-12 pauses it during the ask (T-A: table C, order step 9, tests in
`SyncHostLivenessTests.swift`, the fake bridge's answer delay). The node's 120 s ask, the pairing window and the relay room need no
change; T-E presents its sheet from `PairingQRSheet` so answering cannot close the window. §7.1.6 gains rows for the phone, an
iPhone with T-F against 1042 and joiners under T3-12; §7.1.7 gains items 12 and 13 and the phone drill; §7.1.8 now cites the owner
decisions and keeps no open question. Size: about 11.5 eng-days (T-A 3.75, T-B 2, T-C 1.75, T-D 1, T-E 1.75, T-F 0.75, build and
fixes 0.5).

**Review fixes recorded (2026-11-12).** Two adversarial reviews of the T3 implementation found defects; three workers fixed them
and the supervisor made the rule decisions recorded as T3-13 to T3-20 (supervisor decisions, which the owner may overturn). Read
against the tree as it stands, uncommitted. Changes to this section, one line each:
1. Decision record: T3-13 to T3-20 added; T3-9, T3-10, T3-12 and the note beside decision x carry a dated note saying how the new
   rows extend or narrow them.
2. T3-13: a hold (a grantless guest pinned because something other than a member Mac introduced the device) ends when a member
   Mac sends it as a member, or when it pairs with this host's code; the T3-9 sentence that gossip never makes a guest a member
   has this one exception. Table F, table C, §7.1.6 and acceptance 14 say so; the 7.1.6 rows for a 1042 Mac's roster and for a
   member runner's roster were corrected.
3. T3-14: re-pairing no longer clears a tombstone in the stores; a guest entry is dated by the earlier of `pairedAt` and its
   grant's signed time; a gossip-made pin is never dated after its grant. Table F rows, G19, acceptance 15.
4. T3-15: any change of a pin's kind to `mac` on reconnect asks, `cloud` to `mac` included; gossip never makes a pin a `mac`;
   only a member Mac changes a pin's label, kind or capabilities. Table F's existing-member row corrected (label added), G13
   revised, G17, acceptance 16.
5. T3-16: the pairing wait is capped at 135 s and a joiner seen to leave is not pinned; table C's reaping row and T-F's
   limitation and compatibility notes about a phone that gave up are revised; G20, acceptance 17.
6. T3-17: `reauthorizeGuests()` leaves a tombstoned member's connection open; §7.1.3's first description of it (which closed a
   member whose pin is gone) is corrected; table C row, acceptance 18.
7. T3-18: broadcasts to a guest are decided from per-connection visible and hidden sets with cached project keys; the definition
   of "visible" in §7.1.2 and the statement in §7.1.3 that the keys are never kept are revised; a table B row, acceptance 19.
8. T3-19: the app's sender rule (`senderPinStanding`, guests and unknown senders refused, credential paths, `sealCredentials`,
   `leaveMesh` order, `MacPairRequest` default kind, the legacy member answer, the 150 s close); the `leaveMesh` row's order
   ("after the member loop") and §7.1.3's `MacPairRequest` default (`.mac`) and legacy answer are corrected; G21, acceptance 20.
9. T3-20: the sheet is presented app-wide, Member is never the default key, only rights this build acts on start ticked, a stale
   Edit or Confirm refuses to save, and the Leave message says where guests are revoked; T-E's note on where the sheet is
   presented is revised; acceptance 21.
10. Log list: G13 revised (kind, capabilities and label), G14 gains its second shape, and G17 to G21 added from the code.
11. T-F: the final state machine as built, and the two reasons the iOS app did not build before this wave, both fixed with it.
12. §7.1.6: consequences for the owner (an iPhone added from another phone's "Add a device" is no longer hands-free; a device
    approved as a Mac is asked about again on each other Mac).
13. §7.1.8: Q6 (the Windows host daemon cannot pair a fresh local renderer) added as open, awaiting the owner.
14. §7.1.3: T3-13 to T3-20 add no public declaration.

**Still open from the reviews, not fixed.**
- T3-14's residuals: if every Mac that saw a revocation loses its store, the replay is possible again (closing it needs a revision
  floor in the store or on the wire); member entries still rest on an unsigned `pairedAt`, accepted because only a member Mac
  introduces members; tombstones are never pruned (one per device ever revoked).
- Q6, the Windows host daemon's first renderer pairing, awaits the owner (§7.1.8).
- Concurrent grant edits on two Macs can both produce the same revision with different terms, and each Mac keeps its own. This is
  a T2 design limit; the stale-sheet check of T3-20 makes it rarer.
- The node's guest-credential revocation backstop test cannot observe a landed tombstone with the test runtime.
- The iOS app has no test target (T-F's proof is the Xcode build and the owner drill).
- Text the code has not caught up with: the Guests group's line for a held device still says a member needs Revoke and a fresh
  pairing (T3-13 makes that untrue).

### 7.2 T4 work breakdown (2026-11-13, revised 2026-11-14)

Status 2026-11-14: LANDED in `5883d03b19` (parts V-A, V-B and V-D; V-C and V-E not built, decision ab). Verified on macOS (hydrangea
6,011 Swift Testing and 43 XCTest; the app 4,762 and 136 with the one known issue; the iOS scheme builds) and on Linux (27
modules, 6,145 and 36, including nine end-to-end tests on real nodes that compile only on Linux); convergence 553 PASS and 0
DRIFT, ABI fixtures 545 of 545; purity 186 hits with 8 unclassified, unchanged. Two adversarial reviews found five faults, fixed in
the commit (§7.2.11 item 11). The text below is the frozen plan; where the code differs, a line marked "as built" says so
(§7.2.3, §7.2.7, §7.2.10, §7.2.11 item 12), and what is open is in §7.2.10 items 12 to 18. The supervisor decisions made
during the wave are T3-22 to T3-26.

Status: PLANNED 2026-11-13, read against the working tree at `bad5c30439` (T0 `76d28513e`, T1 `82f1dedb4`, T2 `d44d1ff004`, T3
`3cb97fdb10`, vault V2 `e06db41aee`, deep content on sync `9f48816a91`). REVISED 2026-11-14 against `927bbba540` after a critic
checked it against the code; the supervisor's decisions on the critic's findings are applied throughout and listed in §7.2.11.
Code is named by symbol, never by line. Owner decision o (gateway G3 rides with T4) and the 2026-11-11 decision that T4 is an
in-process node view layer which both the control verbs and gateway G3 call shape it. Two changes landed before T4 and are not
part of it: §6 item 15 (send calls report their result, landed in `a912dc4b4a`; V-A and V-B start after it, §7.2.6) and the drain
of the node's event stream in `hydrangead` (landed on its own in `c7a755383a`, in `HydrangeadDaemon.start()` beside
`startGateEvents`, with a counter). Dispatch a part by saying "implement part V-x of the T4 work breakdown". Implementers do not
build: one builder runs the Mac build and `make test`, and the hydrangea package on Linux (serially, in a scratch container).
The base of T4 is parts V-A, V-B and V-D. Parts V-C and V-E existed only if the owner answered Q1 with (B) or (C); the owner
answered (A) on 2026-11-14 (decision ab), so they are not built in T4. Questions Q1, Q2, Q3 and Q5 were answered at the
recommended option the same day (decisions ab to ae); Q4 was not put to the owner and stays as approved (§7.2.4).

#### 7.2.1 What T4 delivers, and what it does not

**Delivers (base).**
1. **A node view layer**, `HydrangeaNodeView` in `HydrangeaNode`, `package` access, so it adds no SDK surface. It answers, for one
   node, what that node may see of the hosts it dials: the hosts and their state, each host's projects and sessions, one
   session's summary, a transcript page (with a long-poll for new events), a session's diff and the runner presence cards. Every
   answer is narrowed by a caller scope (hosts, and on a guest's view repo identities) and bounded in count and bytes; the
   session list and transcripts are paged; the cursor carries a per-instance epoch so it never matches across a restart. That is
   what gateway G3's read-only tools need (gateway plan §5 U1 and U4).
2. **Four of §6 item 9's six approved `hydrangead-control/v1` verbs over that layer**: `meshPeers`, `meshSessions`,
   `meshTranscript`, `meshPresence`, plus `meshDiff` (new, Q3). Each needs the client right `mesh.view`, has a request and a reply
   vector, and has a `hydrangead control mesh ...` CLI form. The other two approved verbs, `meshValues` and
   `meshProjectSettings`, ship in T7 under Q1 (A) (in T4 under (B) or (C)).
3. **What the guest's view needs on the serving Mac**: with Q2, a guest's dashboard names each granted project's repo identity,
   so a guest (and a gateway connector) can narrow by the keys a grant names. The Mac tells a guest when a session leaves its
   view (a filtered `.sessionList`, an existing message), and re-reads the project keys every 30 s in one host-wide task.
4. **Fixes the layer depends on**: a per-session unsubscribe on `PeerClient` (today `closeRemoteSession()` ends every open
   remote session at once); a correlated `fetchDiff` on `PeerClient` (today no Swift client sends `ClientMsg.fetchDiff`, and
   `consume` drops `HostMsg.sessionDiff`); a `dashboardReceived` mark beside `sessionListReceived`; and a `canSyncTranscripts`
   mark, so "the host does not serve transcripts" is told apart from "offline".

**Conditional on Q1 (B) or (C).** The guest-safe S2 values and read-only S3 project settings (`meshValues`,
`meshProjectSettings`): a guest holding `mesh.view` may open `org.hydrangea.shared.values` and `org.hydrangea.project.settings`
and receives only the keys and fields the app marks guest-safe, only for its granted projects, read-only (parts V-C and V-E,
V-B's step 7, V-D's step 6).

**Does not deliver.** Any start, input, interrupt, stop or approval answer (T5); `meshDispatch`, `meshDispatches` and the delegate
split (T5); runner cards or projects on `hydrangead` (T7); `meshValues` and `meshProjectSettings` under Q1 (A) (T7); credentials
(T6); `json.sock` and the reference clients (T8); gateway G3 itself and G-W9's `org.hydrangea.guest.results` view (G3, still
proposed); per-client project lists in the T1 registry (Q4); any change to what a member Mac serves a member; the daemon's own
local sessions in the `mesh*` verbs (they stay on v1 `sessions`, under T1 ownership); anything read from local stores (mirrors,
durability shards, heads); the drain of `HydrangeaNode.events` in `hydrangead` (landed separately, above). No `protocol-abi`
vector changes (545 of 545); no capability bit.

#### 7.2.2 Inventory against the code

Verified by reading the code at `bad5c30439` and again at `927bbba540`. "Must go through" means the layer reaches the data only
through that path, so the serving Mac's T3 checks stay the only source of truth; "must not bypass" names what it may not read or
call around.

**A. Where the view's data comes from today (node side, the viewing node).**

| Site (symbol, file) | What it is today | What T4 does with it |
|---|---|---|
| `HydrangeaNode.peerSnapshot` (internal `var`, `HydrangeaNode.swift`), set by `publishPeerSnapshot(_:generationID:)` and `publishEmptyPeerSnapshot(generationID:)` (`Client/HydrangeaClientLifecycle.swift`), cleared to nil by `resetIdentityAndPairings()` (`HydrangeaNode.swift`, which also sets `nextPeerSequence = 0`) | the latest `HydrangeaPeerSnapshot` (`generationID`, `sequence`, `peers`): one `MeshPeer` per dialed host with `sessions`, `dashboard`, `connected`, `sessionListReceived`, `dialFailure` | read through a new package accessor; the two publish functions and the identity reset bump the layer's change feed (one line each) |
| `HydrangeaNode.events` (`HydrangeaNode.swift`) | one `AsyncStream<Event>`, made with `makeStream()` (unbounded buffer); its only reader is the app (`hydrangeaNodeEventsTask` in `Sources/NucleicCore/AppStore+HydrangeaNode.swift`) | **must not be read by the layer**: an `AsyncStream` has one reader, and in the app it is the app's. In `hydrangead` the supervisor's separate drain is its reader; T4 adds none |
| `MeshPeer.sessions`, `.dashboard`, `.sessionListReceived` (`HydrangeaNodeClient.swift`); `MeshPeer.init(_ presence:)` (`Client/HydrangeaClientLifecycle.swift`) | "Until [the session list] has [arrived], `sessions` is empty or held over". `PeerClient` sends `.listSessions` then `.listDashboard` on every connection, so between the two replies `sessionListReceived` is true while `dashboard` is still the previous connection's | **the layer serves sessions only for a peer with `connected && sessionListReceived`, and anything read from the dashboard (projects, `repoKey`) only when `dashboardReceived` is also true**. A held-over list or dashboard is the previous connection's, filtered under the previous grant |
| `PeerClient.PeerPresence.sessionListReceived` (`HydrangeaMesh/PeerClient.swift`), set true in `consume`'s `.sessionList` arm and false at three sites (the disconnect, the held-over expiry, the `.ready` arm) | no mark for the dashboard; the welcome's `canSyncTranscripts` is kept in the private `peerCapabilities`, not on the presence or on `MeshPeer` | V-A adds package `dashboardReceived` (true in the `.dashboard` arm, false at the same three sites) and package `canSyncTranscripts` (set in the `.ready` arm); V-B carries both onto `MeshPeer` as package stored properties, not encoded |
| `HydrangeaNode.runnerPresenceByHost`, `runnerPresenceOriginByHost` (`HydrangeaNode.swift`); `foldRunnerPresence(hostID:originHostID:presence:)` and the two sites that yield `.runnerPresenceRemoved` (`Dispatch/HydrangeaNodePresence.swift`) | the folded runner cards | read through a package accessor for `meshPresence`; the fold and the two removal sites bump the change feed |
| `PeerClient.openRemoteSession(_:on:sinceSeq:)` | subscribes with `.subscribe`; one stream per (device, session) in `openSessionSubs`, a second open of the same key finishes the first; `RemoteSessionUpdate` has `snapshot`, `events`, `approvalRequested`, `approvalResolved`, `toolSummaries`, `reverted`, `disconnected` and no refused case | the layer opens one per followed (host, session) and fans it out to every reader. A subscription the Mac refuses or ends is never reported on this stream, so the layer ends a follow from the host's session list instead (V-B) |
| `PeerClient.closeRemoteSession()` | unsubscribes and finishes **every** open remote session | **must not be called by the layer**; V-A adds `closeRemoteSession(_:on:)` for one key |
| `PeerClient.fetchTranscript(_:afterSeq:from:)` | correlated by request id, several at once; yields `.disconnected` at once both when the host is offline and when it lacks `canSyncTranscripts` | used to fill a transcript gap and for a reader whose cursor is older than the follow's buffer; the layer checks `connected` and `canSyncTranscripts` first, so the two cases give different answers |
| `PeerClient.openLiveView(namespace:sessionID:params:resume:paused:on:)` | any number at once | used only under Q1 (B) or (C), one-shot for S2 and S3 snapshots |
| `ClientMsg.fetchDiff(SessionID)`, `HostMsg.sessionDiff(WireSessionDiff)` (`HydrangeaProtocol/Sync/MessageEnvelope.swift`; `WireSessionDiff` in `Sync/StatusProjections.swift` carries `sessionID` and `truncated`) | only the iOS app sends `fetchDiff`; `PeerClient` has no send and `consume` has no `.sessionDiff` arm. The request carries no request ID. A refusal is `.error(WireError(code: .unknownSession, message: "no diff for session", sessionID:))`; a refused `.subscribe` sends the same code and session ID with the message `"no such session"` | V-A adds a correlated `fetchDiff`, keyed by (device, session), with a timeout; a refusal settles a waiter only when the message is the diff's (§7.2.3) |
| `HydrangeaPeerClientRuntime` (internal protocol) and its live implementation `private struct HydrangeaLivePeerClientRuntime` (`Client/HydrangeaClientRuntime.swift`); test doubles `NodeTestPeerClientRuntime` (`Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift`) and `PairingEndToEndPeerRuntime` (`Tests/HydrangeaNodeTests/MacToMacPairingEndToEndTests.swift`); `HydrangeaNodeClientLease` (`Client/HydrangeaClientLease.swift`) | the generation-fenced path from the node to `PeerClient` (`openRemoteSession`, `closeRemoteSession()`, `fetchTranscript`, `openLiveView`, `sendCommand`). `NodeTestPeerClientRuntime.openRemoteSession` returns a finished stream and its `fetchTranscript` yields `.disconnected` | the layer goes through the same fence (package forwards in a new `HydrangeaNode+View.swift`); two requirements added to the protocol with defaults, so `PairingEndToEndPeerRuntime` compiles unchanged; V-B makes `NodeTestPeerClientRuntime` scriptable (§7.2.5). `HydrangeaNodeClientLease` (public, the app's) is not changed |
| `PeerClient.isDialable(_:)` (private) | the dial rule: members of a session-owning kind that can host; never a guest | unchanged; it is why a node's view never holds a guest host |
| `PeerClient.sendCommand(_:to:)`, `SyncClient.send`, `respondRemoteApproval` | §6 item 15 changed their results, landed in `a912dc4b4a` in `PeerClient.swift`, `Client/HydrangeaClientRuntime.swift` and `Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift` (also `HydrangeaNodeClient.swift`, `Client/HydrangeaClientLease.swift`, `SyncClient.swift` and app files) | the layer sends no command (T4 is read-only); item 15 has landed, so V-A and V-B edit three of its files as it left them |

**B. What the serving Mac enforces for a guest (T3), which the layer must go through and must not bypass.** The layer runs on the
viewing node; every guest check is on the Mac that serves it, in `ConnectionHandler` (`HydrangeaMesh/ConnectionHandler.swift`) and
`GuestServingPolicy` (`HydrangeaMesh/GuestServingPolicy.swift`). The layer adds no check of its own that could stand in for them, and
reads nothing the Mac did not send over the guest's live connection.

| T3 check (symbol) | What it does | T4 consequence |
|---|---|---|
| `guestVerdict(for:)`, its `.listSessions`, `.listDashboard`, `.subscribe`, `.fetchDiff`, `.fetchTranscript`, `.castSubscribe` and `.viewOpen` arms | V and visible only; `subscribe` with `includeDescendantApprovals: false`; a refused session answers `error(.unknownSession)` or `transcriptUnavailable(.notHeld)` | the layer maps a refusal to `outOfScope`, the same answer as a session that does not exist; it never retries a refused session another way (no mirror, no other host). Because a refused `.subscribe` never reaches the follow's stream, `transcript`, `diff` and `session` first require the session in the host's list on the current connection and answer `outOfScope` without sending anything otherwise |
| `guestBroadcast(_:)` (its `.sessionUpdated` arm), `noteGuestProjectSet(_:)`, `rebuildGuestVisibility(fromOwnList:projectKeys:)`, `forgetGuestVisibleSession(_:)`; `guestVisibleSessions`, `guestHiddenSessionIDs` | per-connection visible and hidden sets. When a session stops being visible, `forgetGuestVisibleSession` and `rebuildGuestVisibility` clear `subscriptions[id]` and **send the guest nothing**: an open follow goes silent for ever, and the guest's `MeshPeer.sessions` keeps the hidden row (the `.sessionUpdated` arm appends and never removes) until the next full list. Only a `.sessionList` broadcast, which passes `sessionListForPeer(_:)`, removes it | **changed by V-A**: whenever a visible session is dropped other than by a list being sent (`forgetGuestVisibleSession`, from the key refresh, `noteGuestProjectSet`, the `.sessionUpdated` arm or an inbound verdict), the Mac sends that guest a filtered `.sessionList`, read off the fan-out path in one coalesced task. **Changed by V-B**: a follow ends with `refused` when the host's current list (on the current connection) stops containing its session |
| `cachedGuestProjectKeys()`, `noteGuestProjectSet(_:)`, `guestProjectKeysCache` | `bridge.guestProjectKeys()` fetched once per connection and again when a dashboard's project ID set changes, both inline on the fan-out path (`guestBroadcast` calls `cachedGuestProjectKeys()` on every `.sessionUpdated`, `.sessionList` and `.dashboard`). `AppStore.guestProjectKeys()` goes through `projectDescriptors()`, which runs a git probe for every project whose descriptor cache entry was cleared | **changed by V-A**: one `SyncHost`-wide read every 30 s, shared by all guest connections, in its own task and only while a guest connection is open; the result is pushed to each guest handler. `cachedGuestProjectKeys()` returns the pushed keys and reads the bridge only on a connection that opens before the first host-wide read finished (as today); `noteGuestProjectSet` asks the host task for an immediate re-read instead of reading inline (a new project fails closed meanwhile) |
| `GuestServingPolicy.mayView(projectID:grant:projectKeys:)`, `dashboard(_:grant:projectKeys:)` | the grant's `mesh.view` and projects; the guest dashboard (granted projects, `rootPath` nil, counts zeroed) | with Q2, `dashboard` also sets each kept project's `repoKey` from the same `projectKeys`; nothing else changes |
| `GuestServingPolicy.admitsLiveView(namespace:grant:)` | `false` for every namespace | unchanged under Q1 (A). Under (B) or (C), `true` for `org.hydrangea.shared.values` and `org.hydrangea.project.settings` when the grant holds `mesh.view` |
| `GuestServingPolicy.admitsCastChannel(_:grant:)` | `runner.presence` with V or D; nothing else | unchanged; `meshPresence` on a guest node holds what this admits |
| `HydrangeaNode.openSDKLiveView` (`LiveViews/HydrangeaSDKLiveViewRouting.swift`), `committedPin(_:)` | a guest pin is `.forbidden` at every SDK namespace unless `admitsLiveView` | unchanged under Q1 (A); under (B) or (C) the S2 and S3 arms open a guest-filtered producer |
| `HydrangeaSharedPreferencesProducer.open`, `HydrangeaProjectSettingsProducer.open` (`LiveViews/HydrangeaSharedPreferencesView.swift`, `LiveViews/HydrangeaProjectSettingsView.swift`); the environments' `peerKind` closure | `.forbidden` unless the opener's pinned kind is `.mac`: a member `headless` or `cloud` daemon is refused too | unchanged under Q1 (A). Under (B) a guest path beside the `.mac` path (a guest would then read what a member daemon cannot); under (C) the same filtered path also for member `headless` and `cloud` pins |
| `SyncHost.reauthorizeGuests()`, `ConnectionHandler.reauthorize()` | a revoked, revised or demoted guest's connection closes | the layer drops the host's sessions at once (`connected` false), ends its follows with `ended: disconnected`, and serves nothing for it until the next session list (`sessionListReceived`) |
| `HydrangeaServerBridgeAdapter` sender-attributed forwards (`Server/HydrangeaServerBridgeAdapter.swift`) | refuse a guest sender before the node or the host bridge | unchanged: T4 adds no inbound verb, so no new forward and no new backstop |
| `AppStore.senderPinStanding(_:)`, `refusesGuestSender` (`Sources/NucleicCore/AppStore+GuestProjects.swift`, `AppStore.swift`) | the app refuses a guest and an unknown sender at every sender-attributed entry point | unchanged: T4 adds no sender-attributed entry point in the app |
| `AppStore.guestProjectKeys()` (`AppStore+GuestProjects.swift`), `projectDescriptors()`, `projectDescriptorCache` (`AppStore.swift`) | maps local projects to `SharedProjectIdentity.key` from the descriptor cache; an entry is cleared on Hydrangea project activity (`noteHydrangeaProjectActivity(root:)`), `renameProject` and `deleteProject` | unchanged; with Q2 it is also where a guest's `repoKey` comes from. The 30 s read sees a changed repo identity only after its cache entry was cleared (§7.2.10 item 1) |

**C. The daemon's control side (T1), which the verbs must go through.**

| Site (symbol, file) | What it is | T4 use |
|---|---|---|
| `HydrangeadControlEndpoint.route(_:daemon:clients:client:connection:)` (`HydrangeadCore/Control/HydrangeadControlEndpoint.swift`) | one exhaustive `switch` over `ControlRequest`; rights read fresh per request through `HydrangeadClientRegistry.context(of:)` | the new arms, each starting with `Self.require(.meshView, client, for:)` |
| `HydrangeadClientContext.has(_:)`, `seesAll`, `mayAdministerClients`; `HydrangeadClientRegistry.operatorRights`, `defaultApprovedRights`, `HydrangeadClientRecord.teamID` (`HydrangeadCore/Clients/HydrangeadClientRegistry.swift`) | a pending client has only `sessions.own`; `has(_:)` makes `operator` imply every right but `credentials.read`. `operatorRights` (`sessions.own`, `sessions.all`, `mesh.view`, `mesh.dispatch`, `runner.admin`, `credentials.status`, `pairing.admin`, `operator`) is what a legacy client of the daemon's uid and the bootstrap operator receive; `defaultApprovedRights` (`sessions.own`, `mesh.view`, `mesh.dispatch`) is what `clientApprove` grants when it names no rights. `clientApprove` may pin a Team ID, verified on every connect (macOS only) | `mesh.view` is the only right the verbs need. A pending client gets `clientNotApproved`. Session ownership (`owner(of:)`, `claim`) is about the daemon's own sessions and is not consulted. Q5 decides whether `mesh.view` stays in `defaultApprovedRights` |
| `HydrangeadClientRegistry.beginLongPoll(on:)`, `endLongPoll(on:)`; `HydrangeadClientLimits` (16 per connection, 256 in all) | the caps on parked reads | every `mesh*` read with `waitSeconds > 0` takes a slot, like `sessionEvents` |
| `ControlRequest`, `ControlReply`, their `tags` (`HydrangeadControl/ControlEnvelope.swift`); the frame `Codable` switches | 23 request and 24 reply tags; `welcome.verbs` is `ControlRequest.tags.dropFirst()`. T1's pattern for a verb with an optional body: the bodiless v1 case stays its own case and the body form is a second case under the same tag (`sessions` and `sessionsQuery(ControlListQuery)`, `approvals` and `approvalsQuery`) | T4 follows that pattern: `meshPeers`/`meshPeersQuery`, `meshSessions`/`meshSessionsQuery`, `meshPresence`/`meshPresenceQuery` |
| `ControlFixtureVectors` (`Tests/HydrangeadControlTests/ControlFixtureVectors.swift`); corpus `hydrangea/fixtures/hydrangead-control/v1` (README: "a new tag the daemon lists in `welcome.verbs`" stays v1) | 46 request and 48 reply files (one vector per tag; T1's query forms took none, `request/sessions.json` is the bodiless form); `reply/welcome` builds its verbs from `ControlRequest.tags` | one request and one reply vector per new tag (the request vector carries the query form where there is one); `reply/welcome` regenerates, as T1's did and §6 item 9 says |
| `ControlErrorCode` (`HydrangeadControl/ControlMessages.swift`) | open string; `unknownSession`, `nodeUnavailable`, `busy`, `failed`, `clientNotApproved` exist | no new code: out of scope and refused-by-host answer `unknownSession`; host not connected `nodeUnavailable`; a follow cap `busy`; a host build that does not serve it `failed` with the reason |
| `HydrangeadControlAPI.maxFrameSize` (`HydrangeadControl/HydrangeadControl.swift`) | 4 MiB per control frame | every layer cap is below it (§7.2.3) |
| `HydrangeadControlClient` (`HydrangeadControl/ControlClient.swift`); `ControlCommand` (`Sources/hydrangead/ControlCommand.swift`) | the Swift client and `hydrangead control` | one method per verb; `hydrangead control mesh ...` |
| `HydrangeadDaemon.start()`, `stop()`, `requireNode()`, `startGateEvents(_:)` (`HydrangeadCore/HydrangeadDaemon.swift`) | builds the headless node; reads gate events. The drain of `node.events` beside `startGateEvents` landed in `c7a755383a` | builds one `HydrangeaNodeView` after the node starts and stops it in `stop()`; never reads `node.events` |

**D. What gateway G3 needs from the layer** (gateway plan §5 U1 and U4, §6.6). Read-only; each answer bounded so a tool result
stays under 100,000 characters (the gateway passes its own `limit` and `maxBytes`); ids it returns are bound to a connector by the
gateway (L6), not by the layer. G3 needs neither S2 values nor S3 project settings, and uses the in-process `diff`, not the control
verb.

| G3 tool | Layer call | Note |
|---|---|---|
| `mesh_status` | `hosts(scope:maxBytes:)` | label, kind, connected, transport, `dialFailure`; a guest learns nothing about standby coverage (not served to guests) |
| `projects_list` | `sessions(...)`, its `projects` per host | the guest dashboard's projects; narrowing by a connector's repo identities needs Q2's `repoKey` |
| `sessions_list(project?, state?)` | `sessions(...)`, paged | the gateway filters `state`; the layer filters host and project |
| `session_summary(session)` | `session(_:on:scope:)` | deterministic fields of `WireSessionSummary` |
| `attention_queue` | `sessions(...)` | from `pendingApprovalCount`, `pendingQuestionCount`, `firstApprovalIsHighRisk` and `title`; no new call |
| `transcript_tail(session, limit)` (`view.transcripts`, off by default) | `transcript(...)` with `holder` the connector | `after: nil` reads the tail |
| `session_diff(session, path?)` (`view.diffs`) | `diff(_:on:maxBytes:scope:)` | the fallback of G-W9 case (1) when a Mac lacks G-W9; path selection and paging are G-W9's |
| `session_trace_summary`, `branch_report` | none | G-W9 and C3; not in T4 |
| `dispatches_list` | none | T5 |

#### 7.2.3 Frozen interfaces between parts

Every declaration below is added by one part and used by another; signatures are exact. Everything is `package` (no SDK surface,
`PackageAccessKeepsHelpersOutOfTheSDK`) except what is marked **public**, each of which waits for its owner question in §7.2.4.

**HydrangeaMesh, `PeerClient.swift` (V-A; used by V-B).** On `public actor PeerClient`:
```swift
/// T4: unsubscribe one open remote session (`.unsubscribe` to the host) and finish its stream; every other open remote session
/// is left alone. `closeRemoteSession()` still ends all of them.
package func closeRemoteSession(_ sessionID: SessionID, on deviceID: String)

/// T4: the host's `WireSessionDiff` for one session, correlated by (device, session): a second call for the same key while one is
/// in flight joins it.
package func fetchDiff(
    _ sessionID: SessionID, on deviceID: String, timeout: Duration = .seconds(15)
) async -> PeerDiffResult

package enum PeerDiffResult: Sendable, Equatable {
    case diff(WireSessionDiff)
    /// The host's `WireError` (a guest refused gets `.unknownSession`, existence not disclosed).
    case refused(WireError)
    case notConnected
    case timedOut
}
// on `public struct PeerPresence`, beside `sessionListReceived` (not in the public init; local, never sent):
/// T4: whether the peer's `.dashboard` has arrived on the current connection; reset wherever `sessionListReceived` is.
package var dashboardReceived: Bool = false
/// T4: the peer's welcome advertised `canSyncTranscripts`, so transcript fetches are served.
package var canSyncTranscripts: Bool = false
```
`consume`'s event loop gains a `SyncClient` `.sessionDiff` arm (today absorbed by `default`) that settles the waiter by
`diff.sessionID`. Its `.wireError` arm settles a waiting diff only when the error has code `.unknownSession`, a session ID with a
waiter on this device, and the message `ConnectionHandler.noDiffMessage`. `ClientMsg.fetchDiff` carries no request ID, so a
refusal cannot be matched to a request; the message is what tells a diff refusal (`"no diff for session"`) from a subscribe
refusal (`"no such session"`) for the same session, both on the member path (`dispatch(_:)`) and in `guestVerdict(for:)`. V-A
names the string once, `package static let noDiffMessage = "no diff for session"` on `ConnectionHandler`, used at both refusal
sites (bytes unchanged). Any other error for that session leaves the waiter to its diff or its timeout. A reply nobody waits for is
dropped, as today.

**HydrangeaMesh, `ConnectionHandler.swift` and `SyncHost.swift` (V-A; nothing outside V-A calls them).**
```swift
// SyncHost:
/// T4: how often the host re-reads `bridge.guestProjectKeys()` while a guest connection is open. A test seam.
package var guestProjectKeysInterval: Duration = .seconds(30)
/// T4: re-read the keys now, in the host's task (a dashboard's project set changed). Never waits for the read.
package func requestGuestProjectKeysRefresh()
// ConnectionHandler:
/// T4: the host's latest keys. Re-checks every visible session against them; a dropped one triggers the list resend.
package func noteGuestProjectKeys(_ keys: [GuestProjectKey]) async
/// T4: whether this connection's peer is a guest (`peerIsGuest`); the host's key task reads only while one is.
package var servesGuest: Bool { get }
package static let noDiffMessage: String
```
The resend is one private, coalesced task per connection (`scheduleGuestSessionListResend()`, beside
`scheduleGuestVisibilityRefresh`): it reads `bridge.sessionSummaries()` and sends `.sessionList(await sessionListForPeer(list))`
through the existing path. `forgetGuestVisibleSession(_:)` calls it.

*As built (`5883d03b19`), three signatures differ from the block above.* The key refresh returns a generation, and the apply
call takes the generation of the read it carries and reports what it did:
```swift
// SyncHost:
@discardableResult package func requestGuestProjectKeysRefresh() -> UInt64   // the bumped generation
// ConnectionHandler:
@discardableResult package func noteGuestProjectKeys(
    _ keys: [GuestProjectKey], readGeneration: UInt64
) async -> GuestProjectKeysApplied
// GuestServingPolicy (V9):
static func logProjectKeysRefreshed(guestConnections: Int, before: Int, after: Int, dropped: Int)
```
A read that STARTED at or after the generation a connection's stale mark needs ends the mark; an earlier read leaves it set and
applies nothing (supervisor rule T3-22). `GuestProjectKeysApplied` (`applied`, `changed`, `before`, `dropped`) is what the host
sums into one V9 line per pass. `guestProjectKeysInterval` and `servesGuest` are as written; `noDiffMessage` is as written.

**HydrangeaNode, `HydrangeaNodeClient.swift` (V-B).** On `public struct MeshPeer`, beside `sessionListReceived`, not in
`CodingKeys` and not in the public init: `package var dashboardReceived: Bool = false` and `package var canSyncTranscripts: Bool =
false`, copied from the presence in `MeshPeer.init(_ presence:)` (`Client/HydrangeaClientLifecycle.swift`). No public change.

**HydrangeaNode, new `View/HydrangeaNodeViewChangeFeed.swift` (V-B).**
```swift
/// A counter the view layer waits on: bumped after every published or cleared peer snapshot and every runner card change.
package final class HydrangeaNodeViewChangeFeed: @unchecked Sendable {
    package init()
    package var current: UInt64 { get }
    package func bump()
    /// Returns as soon as `current > after`, or when `timeout` passes; the value it returns is `current`.
    package func wait(after: UInt64, timeout: Duration) async -> UInt64
}
// on HydrangeaNode (HydrangeaNode.swift):
package nonisolated let viewChanges: HydrangeaNodeViewChangeFeed
```

**HydrangeaNode, new `View/HydrangeaNodeView.swift` (V-B; used by V-D and later by gateway G3).**
```swift
/// What a caller may see. nil means no narrowing.
package struct HydrangeaNodeViewScope: Sendable, Equatable {
    /// Device IDs of hosts.
    package var hosts: Set<String>?
    /// Repo identities (`SharedProjectIdentity.key`, the strings `GuestGrant.projects` holds). Only a guest's dashboard carries
    /// `repoKey` (Q2 (A)), so this narrows a guest's view only: on a member's view every project is outside a non-nil set.
    /// A project whose host sent no `repoKey` is outside every non-nil set (fail closed).
    package var projectKeys: Set<String>?
    package init(hosts: Set<String>? = nil, projectKeys: Set<String>? = nil)
    package static let everything: HydrangeaNodeViewScope
}

package struct HydrangeaNodeViewLimits: Sendable, Equatable {
    package var maxFollows: Int            // 32 followed (host, session) pairs per node
    package var maxFollowsPerHolder: Int   // 8 per holder (a control client, or one gateway connector)
    package var followBufferEvents: Int    // 1,024 events kept per follow
    package var followBufferBytes: Int     // 1 MiB per follow (encoded size)
    package var followIdle: Duration       // 60 s without a reader closes a follow
    package var maxWait: Duration          // 60 s, as `sessionEvents`
    package var maxPageEvents: Int         // 512 transcript events
    package var maxPageSessions: Int       // 1,000 sessions; default 200
    package var maxPageBytes: Int          // 1 MiB, a quarter of the control socket's 4 MiB frame; default 256 KiB
    package var diffTimeout: Duration      // 15 s
    package static let standard: HydrangeaNodeViewLimits
}

/// Cursor over the node's view. `epoch` is random per `HydrangeaNodeView` instance, because generation IDs
/// (`nextGenerationID`) and the change feed start at 0 in every process: a cursor from another epoch is answered at once with
/// the current state, never parked.
package struct HydrangeaNodeViewCursor: Sendable, Equatable, Codable {
    package let epoch: UInt64
    package let generation: UInt64
    package let sequence: UInt64
}

/// Who holds a follow, for `maxFollowsPerHolder`: `control/<client id>` (`HydrangeadClientRecord.id`) or, for gateway G3,
/// `gateway/<connector id>`, so each connector counts on its own. A holder counts every follow it is a reader of.
package struct HydrangeaNodeViewHolder: Sendable, Hashable {
    package let id: String
    package init(_ id: String)
}

/// One page request. `limit` and `maxBytes` are capped at the limits; a page always holds at least one entry, so paging advances.
package struct HydrangeaNodeViewPage: Sendable, Equatable {
    package var limit: Int?        // sessions per page; nil is 200
    package var maxBytes: Int?     // nil is 256 KiB
    package var token: String?     // `nextPage` of the previous answer; opaque
    package init(limit: Int? = nil, maxBytes: Int? = nil, token: String? = nil)
}

package struct HydrangeaNodeViewHost: Sendable, Equatable {
    package let deviceID: String
    package let label: String
    package let kind: PeerKind
    package let connected: Bool
    package let transport: SyncTransportHint?
    /// The scope the host granted this node (`MeshPeer.grantedScope`).
    package let grantedScope: DeviceScope?
    package let dialFailure: PeerDialFailure?
    /// False until the host's session list arrived on the current connection; sessions are served only after it.
    package let sessionListReceived: Bool
    /// The host serves transcript fetches (`canSyncTranscripts`); false answers `unsupported`, not `hostNotConnected`.
    package let servesTranscripts: Bool
}

package struct HydrangeaNodeViewHostSessions: Sendable, Equatable {
    package let host: HydrangeaNodeViewHost
    /// The host's dashboard projects in scope (a guest receives its granted ones only); empty until `dashboardReceived`.
    package let projects: [WireProject]
    package let sessions: [WireSessionSummary]
}

package struct HydrangeaNodeViewSessions: Sendable, Equatable {
    package let cursor: HydrangeaNodeViewCursor
    package let hosts: [HydrangeaNodeViewHostSessions]
    /// Set when the answer stopped at `limit` or `maxBytes`; pass it as the next `page.token`.
    package let nextPage: String?
    package let truncated: Bool
}

package enum HydrangeaNodeViewEnd: String, Sendable, Equatable {
    case disconnected   // the host's connection closed (revocation, revision, network)
    case refused        // the host's current list no longer holds the session (no longer visible to this node)
    case reverted       // the owner reverted the session; read again from `after: nil`
}

package struct HydrangeaNodeViewTranscriptPage: Sendable, Equatable {
    package let hostID: String
    package let sessionID: SessionID
    /// Oldest first, each with its `seq`.
    package let events: [AgentEvent]
    /// The `seq` to pass as the next `after`.
    package let next: UInt64
    /// Events between `after` and the first one returned could not be read (the host's transcript no longer holds them).
    package let missed: Bool
    /// nil while the session is followed live.
    package let ended: HydrangeaNodeViewEnd?
}

package enum HydrangeaNodeViewError: Error, Sendable, Equatable {
    case hostNotConnected(String)
    /// Outside the caller's scope, not in the host's current list, unknown, or refused by the host: one answer, so existence is
    /// not disclosed.
    case outOfScope
    /// The host's build does not serve it (no `canSyncTranscripts`).
    case unsupported(String)
    /// `maxFollows` or `maxFollowsPerHolder` reached.
    case busy
    case timedOut
}

package actor HydrangeaNodeView {
    package init(node: HydrangeaNode, limits: HydrangeaNodeViewLimits = .standard)

    /// Cut at `maxBytes` (capped at `limits.maxPageBytes`) with `truncated` set; narrow by `scope.hosts` to read the rest.
    package func hosts(
        scope: HydrangeaNodeViewScope, maxBytes: Int?
    ) async -> (cursor: HydrangeaNodeViewCursor, hosts: [HydrangeaNodeViewHost], truncated: Bool)
    /// `project` matches a project's `repoKey` or its host-local `id`. With `after` and `wait`, parks until the view changed
    /// past `after` or `wait` (capped at `limits.maxWait`) passed. Sorted by host device ID, then session ID; a page token
    /// continues after the last (host, session) returned, in the current view.
    package func sessions(
        scope: HydrangeaNodeViewScope, project: String?, after: HydrangeaNodeViewCursor?, wait: Duration?,
        page: HydrangeaNodeViewPage
    ) async -> HydrangeaNodeViewSessions
    package func session(
        _ id: SessionID, on hostID: String, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> WireSessionSummary
    /// `after: nil` reads the tail (at most `limit` events). Follows the session live while readers keep asking.
    package func transcript(
        _ id: SessionID, on hostID: String, after: UInt64?, limit: Int, maxBytes: Int, wait: Duration?,
        holder: HydrangeaNodeViewHolder, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> HydrangeaNodeViewTranscriptPage
    /// The host's diff; `patch` cut further to `maxBytes` (capped at `limits.maxPageBytes`) with `truncated` set.
    package func diff(
        _ id: SessionID, on hostID: String, maxBytes: Int?, scope: HydrangeaNodeViewScope
    ) async throws(HydrangeaNodeViewError) -> WireSessionDiff
    /// Runner cards by host ID (cards are shown whole, decision 3; only `scope.hosts` narrows), cut at `maxBytes` as `hosts`.
    package func presence(
        scope: HydrangeaNodeViewScope, maxBytes: Int?
    ) async -> (cards: [String: RunnerPresence], truncated: Bool)
    /// Ends every follow and wakes every parked caller.
    package func stop() async
}
```
Bytes are counted as the `JSONEncoder` size of each summary, project, event or card, which is at least its CBOR size, so a page
under `maxBytes` fits the control frame and is also close to the characters a gateway tool result spends. Caps against the
transports: the largest control reply is 1 MiB of entries plus its envelope, a quarter of the 4 MiB frame; gateway G3 passes
`maxBytes` of at most 64 KiB, so a tool result with its wrapper stays under 100,000 characters.

The layer reads `peerSnapshot` and the runner cards through package accessors V-B adds in the new `HydrangeaNode+View.swift`
(`viewPeerSnapshot()`, `viewRunnerPresences()`), and reaches `PeerClient` through package forwards there that check the committed
client generation as `HydrangeaNodeClientLease` does (`viewOpenRemoteSession`, `viewCloseRemoteSession(_:on:)`,
`viewFetchTranscript`, `viewFetchDiff`). `HydrangeaPeerClientRuntime` gains `closeRemoteSession(_:on:)` and
`fetchDiff(_:on:timeout:)` as requirements with defaults in a protocol extension (no-op and `.notConnected`), so
`PairingEndToEndPeerRuntime` compiles unchanged; `HydrangeaLivePeerClientRuntime` forwards both to `PeerClient`.

*As built (`5883d03b19`), the view layer differs from the declarations above in these places* (the declarations themselves
compile as written, apart from the additions named):
- `HydrangeaNodeView.releaseHolder(_ holder:) async` (in `HydrangeaNodeViewFollows.swift`) is new: it drops a holder's readers and
  followers at once and ends that holder's parked transcript reads. The daemon calls it when a client's last connection closes.
- What counts toward `maxFollowsPerHolder`: a follow on which the holder has a `transcript` call in progress (priming wait and gap
  fill included), or on which it is a follower, meaning it made a call with a `wait` above zero (parked or not) since it last went
  idle (`followIdle`) or was released. A one-shot read (no `wait`) stops counting when it returns. This replaces the comment
  "a holder counts every follow it is a reader of".
- At `maxFollows`, a follow nobody counts on (no call in progress, no parked reader, no follower, no gap fill in flight), the one
  asked least recently, is closed to make room (log line `view: closing <tag> to make room: no holder counts on it`); only when
  there is none does the caller get `busy`.
- A follow's buffer is always one unbroken run of sequence numbers. An event that arrives past the head plus one (the serving Mac
  withholds a guest's events while its keys are stale and never replays them) restarts the buffer, and a reader before the
  restart takes the gap fill or is told `missed`. There is one gap fill (`fetchTranscript`) in flight per follow.
- A follow whose host has not sent its first snapshot within `HydrangeaNodeView.primeWait` (5 s) answers `timedOut`; it never
  answers a cursor of 0.
- New constants beside the limits: `HydrangeaNodeViewLimits.defaultPageSessions` (200), `.defaultPageBytes` (256 KiB),
  `.diffCacheLifetime` (3 s), `.diffCacheEntries` (8) and `.rememberedAnswers` (4). `standard` is unchanged: 32 follows per node,
  8 per holder, 1,024 events and 1 MiB per follow, 60 s idle and wait, 512 events per page, 1,000 sessions, 1 MiB, 15 s diff
  timeout. The worst case of the layer's memory is about 72 MiB plus four served views (comment at the limits).
- `diff` serves a fetched diff again for 3 s, per (host, session), only to a caller that passed the scope and host-list
  pre-check, and never across a change of the client generation or of the host's connection mark, or after the session's
  summary changed or left the host's list. `HydrangeaNodeViewPaging.cutDiff` bounds a diff's file list as well as its patch
  (the serving Mac caps only the patch), so a reply fits the control frame.
- A parked `sessions` reader whose wake leaves what it would be served unchanged parks again until the same deadline.
- Control bodies: `ControlMeshHostSessions.sessions` is `[SessionSummary]` (the underlying type of `WireSessionSummary`, which
  the control module does not import), not `[WireSessionSummary]`.

**Public, Q2: HydrangeaProtocol, `Sync/Dashboard.swift`, `WireProject` (V-A).**
```swift
/// T4: the project's repo identity (`SharedProjectIdentity.key`). Set only in a guest's dashboard, from the host's
/// `guestProjectKeys()`, so a guest can narrow by the keys its grant and its connectors name. Encoded only when set.
public let repoKey: String?
// memberwise init: a new last parameter `repoKey: String? = nil`; CodingKeys `case repoKey`; decodeIfPresent; encodeIfPresent
```

**Public, Q3: HydrangeadControl (V-D).** In `ControlEnvelope.swift`, appended after `clientRevoke` in `ControlRequest`, its `tags`
(four or five new tags), its `tag` switch and both `Codable` switches, and the same in `ControlReply`. The bodiless form stays its
own case and the query form is a second case under the same tag, as T1's `sessions` and `sessionsQuery` (an optional body would
make the bodiless case's meaning depend on a nil, which T1 avoided):
```swift
case meshPeers                                   // tag "meshPeers"
case meshPeersQuery(ControlMeshQuery)            // tag "meshPeers", with a body
case meshSessions                                // tag "meshSessions"
case meshSessionsQuery(ControlMeshQuery)         // tag "meshSessions", with a body
case meshTranscript(ControlMeshTranscriptRequest)
case meshPresence                                // tag "meshPresence"
case meshPresenceQuery(ControlMeshQuery)         // tag "meshPresence", with a body
case meshDiff(ControlMeshDiffRequest)            // new beyond §6 item 9 (Q3)
// ControlReply: meshPeers(ControlMeshPeers), meshSessions(ControlMeshSessions), meshTranscript(ControlMeshTranscript),
// meshPresence(ControlMeshPresence), meshDiff(ControlMeshDiff)
// Q1 (B) or (C) only: meshValues(ControlMeshHostRequest), meshProjectSettings(ControlMeshHostRequest) and their replies
```
In `ControlMessages.swift`, a new `// MARK: - Mesh view (node tenancy T4)` section placed before `// MARK: - Errors`; every optional
omitted when nil:
```swift
public struct ControlMeshCursor: Codable, Sendable, Equatable {
    public var epoch: UInt64; public var generation: UInt64; public var sequence: UInt64
}
public struct ControlMeshQuery: Codable, Sendable, Equatable {
    public var hosts: [String]?; public var project: String?
    public var after: ControlMeshCursor?; public var waitSeconds: Double?
    public var limit: Int?; public var maxBytes: Int?; public var page: String?
}
public struct ControlMeshHost: Codable, Sendable, Equatable {
    public var deviceID: String; public var label: String; public var kind: PeerKind; public var connected: Bool
    public var transport: String?; public var grantedScope: DeviceScope?; public var dialFailure: String?
    public var sessionListReceived: Bool; public var servesTranscripts: Bool
}
public struct ControlMeshPeers: Codable, Sendable, Equatable {
    public var cursor: ControlMeshCursor; public var hosts: [ControlMeshHost]; public var truncated: Bool?
}
public struct ControlMeshHostSessions: Codable, Sendable, Equatable {
    public var deviceID: String; public var projects: [WireProject]; public var sessions: [WireSessionSummary]
}
public struct ControlMeshSessions: Codable, Sendable, Equatable {
    public var cursor: ControlMeshCursor; public var hosts: [ControlMeshHostSessions]
    public var nextPage: String?; public var truncated: Bool?
}
public struct ControlMeshTranscriptRequest: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var after: UInt64?
    public var limit: Int?; public var maxBytes: Int?; public var waitSeconds: Double?
}
public struct ControlMeshTranscript: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var events: [AgentEvent]; public var next: UInt64
    public var missed: Bool?; public var ended: String?   // "disconnected" | "refused" | "reverted"; open string
}
public struct ControlMeshPresenceCard: Codable, Sendable, Equatable { public var hostID: String; public var presence: RunnerPresence }
public struct ControlMeshPresence: Codable, Sendable, Equatable {
    public var cards: [ControlMeshPresenceCard]; public var truncated: Bool?
}
public struct ControlMeshDiffRequest: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var maxBytes: Int?
}
public struct ControlMeshDiff: Codable, Sendable, Equatable { public var host: String; public var diff: WireSessionDiff }
// Q1 (B) or (C) only: ControlMeshHostRequest { host }, ControlMeshValues { host, records: [SharedPreferencesRecord] },
// ControlMeshProjectSettings { host, records: [SharedProjectSettingsRecord] }
```
Each struct also gets a public memberwise `init` with defaults for its optionals, as the T1 bodies do. Bodies reuse wire types
(`WireSessionSummary`, `WireProject`, `AgentEvent`, `RunnerPresence`), as v1 does (D1 §3.5 "Bodies"), so a wire type gaining an
optional field changes these bodies' bytes only when it is set. The control client's holder is `control/<client id>`.

**Public, Q1 (B) or (C) only: HydrangeaNode, `Convergence/HydrangeaConvergenceHostDelegate.swift` (V-C; implemented by V-E).**
```swift
/// T4: what a guest holding `mesh.view` may read of this host's S2 values and S3 project settings. Deny by default.
public struct HydrangeaGuestShareableFields: Sendable, Equatable {
    /// S2 keys a guest may read (display preferences; never a key that runs code or widens agent authority).
    public var preferenceKeys: Set<String>
    /// S3 fields a guest may read, for its granted projects (never an `executable` or `widening` field).
    public var projectSettingsFields: Set<String>
    public init(preferenceKeys: Set<String> = [], projectSettingsFields: Set<String> = [])
    public static let none: HydrangeaGuestShareableFields
}
// in `public protocol HydrangeaConvergenceHostDelegate`:
func guestShareableFields() async -> HydrangeaGuestShareableFields
// in its `public extension`, beside `sharedPreferencesRecords()`'s default:
func guestShareableFields() async -> HydrangeaGuestShareableFields { .none }
```
The node does not see the app's `SharedProjectSettingsPolicy`, so the list is the only gate; V-E's test pins that no `executable`
or `widening` field is in it. With Q1 (B) or (C), `GuestServingPolicy.admitsLiveView(namespace:grant:)` (V-A) returns
`grant?.holds(.meshView) == true` for `SharedPreferencesChannel.namespace` and `SharedProjectSettingsChannel.namespace`, and
V-A adds `package static func logServedSharedView(deviceID: String, namespace: String, records: Int, withheld: Int)` (V8).

**Existing and unchanged, used by every part.** `GuestGrant.holds(_:)`, `.covers(project:)`, `.coversAllProjects`;
`GuestProjectKey`; `SyncHostBridge.guestProjectKeys()`, `.sessionSummaries()`, `.sessionDiff(_:)`; `PairedDevice.isGuest`, `.grant`;
`HydrangeaPeerSnapshot`; `ControlClientRight.meshView`; `HydrangeadClientRegistry.beginLongPoll(on:)`, `endLongPoll(on:)`. New log
helper on `GuestServingPolicy` (V-A): `static func logProjectKeysRefreshed(deviceID: String, before: Int, after: Int, dropped: Int)`
(V9).

#### 7.2.4 Owner questions

Asked 2026-11-14; recommended option first. **Answered 2026-11-14: Q1, Q2, Q3 and Q5 at (A), the recommended option (owner
decisions ab to ae). Q4 was not put to the owner and stays as already approved (decision 2 of T1).** Options not chosen are kept
below as written, so the reasoning stays on record. Approved already and not asked again: §6 item 9's six tags (`meshPeers`,
`meshSessions`, `meshTranscript`, `meshPresence`, `meshValues`, `meshProjectSettings`) with a request and a reply vector each and
`reply/welcome` regenerated; under Q1 (A) T4 ships the first four and T7 the other two. No question asks for a capability bit
(none is needed: a pre-T4 Mac answers a guest's S2 or S3 open `.forbidden` as T3 does, and `repoKey` is absent from a pre-T4 Mac,
which fails closed for a scoped caller) and none changes a `protocol-abi` vector (545 of 545).

- **Q1. Guest-safe S2 values and read-only S3 project settings (`meshValues`, `meshProjectSettings`).** *ANSWERED 2026-11-14: (A),
  defer to T7 (decision ab). `guestShareableFields()` is not approved now.* The SDK never knows what a
  value or field means; the app does, so serving any of them takes one new, defaulted public method on
  `HydrangeaConvergenceHostDelegate` (`guestShareableFields()`, deny by default). Today both producers refuse every opener whose
  pinned kind is not `mac`, so a member `headless` or `cloud` daemon reads neither. Gateway G3 needs neither.
  - **(A) Recommended: defer to T7**, where runner guests need project settings to run work. Saves about 2.25 days and one public
    SDK method in T4, and never serves a guest more than a member daemon. T4 does not add the two control verbs; T7 does.
  - (B) Add it in T4 for guests only; member daemons stay refused (a guest would read what a member daemon cannot). +2.25 days
    (V-C, V-E, and steps in V-A, V-B and V-D).
  - (C) Add it in T4 for guests and for member `headless` and `cloud` devices, both through the guest-safe lists. +2.75 days.
- **Q2. A repo identity on a guest's project list (`WireProject.repoKey`).** *ANSWERED 2026-11-14: (A), approved (decision ac;
  §6 item 16).* A guest sees each Mac's local project IDs, but its
  grant, and every gateway connector, names projects by repo identity. Without the identity a guest cannot tell which sessions
  belong to a connector's projects. Additive wire field, encoded only when set.
  - **(A) Recommended: add it, set only in a guest's dashboard**, from the same keys the Mac already uses to filter that guest. A
    member's dashboard is unchanged. A member daemon therefore cannot narrow its view by repo identity (members receive no
    `repoKey`, and a project without one fails closed); `projectKeys` narrowing works on a guest's view only.
  - (B) Add it and set it for every peer, members and phones included (more uniform; sends repo identities where nothing needs
    them; lets a member daemon narrow too).
  - (C) No field: gateway connectors name projects by Mac and local project instead of by repo identity. This changes the
    connector record approved as G-W4 (D10) and breaks when a project exists on two Macs.
- **Q3. A diff verb on the local control socket (`meshDiff`, new beyond §6 item 9), and the public control bodies listed in
  §7.2.3.** *ANSWERED 2026-11-14: (A), approved (decision ad; §6 item 17).* The gateway needs session diffs (its `session_diff` tool falls back to them when a Mac lacks G-W9), but gateway G3
  uses the layer's in-process `diff`, not the control verb. So answering (C) costs the gateway nothing; only local programs wait.
  - **(A) Recommended: add `meshDiff` and approve the bodies as listed.** Local programs and the gateway see the same diffs, under
    the same `mesh.view` right; one reply, cut at `maxBytes` (at most 1 MiB) with `truncated` set.
  - (B) No control verb; the diff is in the in-process layer for the gateway only. Local programs wait for G-W9's paged view.
  - (C) Approve the four verbs' bodies only, and decide `meshDiff` with G-W9 at G3.
- **Q4. What a local program with `mesh.view` sees on a shared daemon.** *NOT PUT TO THE OWNER (2026-11-14): stays as already
  approved, rights only (decision 2 of T1); option (A) below is that standing design. Unchanged, not a new decision.* Today's design (decision 2, T1): rights belong to the
  device, and the daemon divides them among its local programs by right only, so every program holding `mesh.view` sees every
  project the Macs serve that device. T1 lets `clientApprove` pin a client to a Darwin Team ID (`HydrangeadClientRecord.teamID`,
  verified on every connect; macOS only), so a program's identity is authenticated only when the operator pins it; otherwise any
  program of the same user can claim its name.
  - **(A) Recommended: rights only, as approved.** The Macs' grant is the ceiling; a per-program project list on an unpinned
    program would suggest a boundary that same-user programs can step around.
  - (B) An optional project list per local program in `clientApprove` and the registry, applied by the `mesh*` verbs. +1 day; one
    more optional control field.
  - (C) Project lists only for Team-ID-pinned programs (macOS only). +1 day.
- **Q5. Which local programs get the view right without asking.** *ANSWERED 2026-11-14: (A), `mesh.view` removed from
  `defaultApprovedRights` (decision ae).* T4 lets a local program read transcripts from every Mac the
  daemon can see. Today a script of the daemon's own user that connects under a legacy name receives `operatorRights`, and an
  operator approving a program without naming rights grants `defaultApprovedRights`; both hold `mesh.view`. `has(_:)` also makes
  `operator` imply every right but `credentials.read`, and `operatorRights` holds `operator`, so removing `mesh.view` from
  `operatorRights` alone changes nothing.
  - **(A) Recommended: keep it for legacy clients and the operator; remove `mesh.view` from `defaultApprovedRights`**, so an
    approved program must be granted `mesh.view` by name. One line in `HydrangeadClientRegistry.swift` (V-D), +0.1 day.
  - (B) Also take it from legacy clients and the operator: `has(_:)` stops implying `mesh.view` from `operator` (as for
    `credentials.read`) and `operatorRights` drops it, so every client, the operator included, must be granted it by name. +0.25
    day; changes T1's behaviour for existing scripts.
  - (C) Keep both as today.

Also for the owner, recorded and not asked as a question (§7.2.10): a local program on a guest daemon reads transcripts with
nothing like the gateway's `view.transcripts` narrowing; and what the layer exposes to a peer auto-approved as a member Mac.

#### 7.2.5 The parts

A part owns only the symbols listed for a file; "whole file" means one writer. No line belongs to two parts. Tests drive the
production path: real `SyncHost` and `ConnectionHandler` over `MemoryChannel`, real nodes over loopback TCP on Linux, a real
`HydrangeadControlEndpoint` over its socket; they assert on what arrives, never on a value built by hand. **No part writes
`Sources/NucleicCore/AppStore.swift`.** Gates every part keeps: `make check-convergence` is unaffected (T4 writes no twinned file
and no `protocol-abi` fixture); new files under `hydrangea/Sources/HydrangeaNode/View/` keep clear of the design stems in
`tools/hydrangea-purity/check.py` (`DESIGN_STEMS`) and add no baseline row.

| Part | Base or conditional | Starts | Files (path: region) |
|---|---|---|---|
| V-A Mesh | base | after §6 item 15 (landed in `a912dc4b4a`) | `PeerClient.swift`: new functions, `PeerPresence` marks, `consume` arms; `ConnectionHandler.swift`: key cache, list resend, diff message; `SyncHost.swift`: host-wide key read; `GuestServingPolicy.swift`: `dashboard` (Q2), log helpers; `Dashboard.swift`: `WireProject` (Q2); `SyncTestSupport.swift`: fake bridge diff |
| V-B Node view layer | base | after item 15 (landed); builds after V-A | `HydrangeaNode/View/*` (four new files); `HydrangeaNode+View.swift` (new); `HydrangeaNode.swift`: `viewChanges` and the identity-reset bump; `HydrangeaNodeClient.swift`: two `MeshPeer` marks; `Client/HydrangeaClientLifecycle.swift`: bumps and `MeshPeer.init(_ presence:)`; `Dispatch/HydrangeaNodePresence.swift`: bumps; `Client/HydrangeaClientRuntime.swift`: two requirements; `Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift`: `NodeTestPeerClientRuntime` |
| V-D Daemon | base | now (steps 1 and 2); builds after V-B | `ControlEnvelope.swift`, `ControlMessages.swift`, `ControlClient.swift`, `HydrangeadControlEndpoint.swift`, `HydrangeadDaemon.swift`, `ControlCommand.swift`, the control corpus and vectors, `hydrangea/Package.swift`: two test-target dependency lines, docs; `HydrangeadClientRegistry.swift`: one line (Q5 (A) or (B) only) |
| V-C Guest S2 and S3 on the serving node | **only with Q1 (B) or (C)** | after Q1 | `HydrangeaConvergenceHostDelegate.swift`, `HydrangeaSDKLiveViewRouting.swift`, `HydrangeaSharedPreferencesView.swift`, `HydrangeaProjectSettingsView.swift` |
| V-E App guest-safe lists | **only with Q1 (B) or (C)** | after V-C's delegate type | `AppStore+SharedPreferences.swift`, `AppStore+SharedProjectSettings.swift` |

*Built (`5883d03b19`, 2026-11-14).* The table and the part descriptions below are the frozen plan and are written in the future tense of
the plan. V-A, V-B and V-D were built and landed together in that one commit, in the build order V-A, V-B, V-D; V-C and V-E were not
built (Q1 was answered (A), decision ab), so the "Starts" column no longer applies. Built as written except where the "as built" notes
of §7.2.3 and §7.2.7 and §7.2.11 items 11 and 12 say otherwise. Where the file lists differ from the commit: the registry file
`HydrangeadClientRegistry.swift` changed by more than one line (the one-time migration that drops `mesh.view`, T3-23); the commit adds
`HydrangeadCore/Control/HydrangeadMeshWords.swift` (§7.2.11 item 12), which V-D's list does not name; and `Package.swift` gained one
line, not two.

**Part V-A, Mesh** (hydrangea package; Mac and Linux).

Files and regions:
- `hydrangea/Sources/HydrangeaMesh/PeerClient.swift`: new `closeRemoteSession(_:on:)` beside `closeRemoteSession()`; new
  `fetchDiff(_:on:timeout:)`, `PeerDiffResult` and one private waiter table beside `fetchTranscript`; on `PeerPresence`, the two
  package marks beside `sessionListReceived`; in `consume`: a new `.sessionDiff` arm, the lines in the existing `.wireError` arm
  that settle a waiting diff, one line in the `.dashboard` arm (`dashboardReceived = true`), in the `.ready` arm's `setPresence`
  one line for `dashboardReceived = false` and one for `canSyncTranscripts`, and in the per-device teardown at the end of
  `consume` the lines that settle this device's waiting diffs `.notConnected`; in `manage(deviceID:)`, one line beside each of
  the two `sessionListReceived = false` (the disconnect and the held-over expiry). Nothing else (T3's `isDialable`,
  `roster(_:for:)`, the rest of the `.ready` arm, the V2 vault arms and item 15's send results are not this part's).
- `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift`: the guest project-key cache (`cachedGuestProjectKeys()`,
  `noteGuestProjectSet(_:)`, `guestProjectKeysCache`) and the new `noteGuestProjectKeys(_:)`; the new
  `scheduleGuestSessionListResend()` with its task state beside `scheduleGuestVisibilityRefresh`, and the one call to it in
  `forgetGuestVisibleSession(_:)`; `noDiffMessage` and the two `.fetchDiff` refusal sites that use it (in `dispatch(_:)` and
  `guestVerdict(for:)`). Not `guestBroadcast`, `rebuildGuestVisibility`, `makeLiveViewMux` or any other arm.
- `hydrangea/Sources/HydrangeaMesh/SyncHost.swift`: `guestProjectKeysInterval`, `requestGuestProjectKeysRefresh()`, one private
  task and its last keys, started in `start(listener:)` and cancelled in `stop()` (a few lines each), which reads
  `bridge.guestProjectKeys()` only while a registered handler answers `servesGuest` true, and calls `noteGuestProjectKeys(_:)` on
  each such handler when the keys changed. Nothing else. (`ConnectionHandler` gains `package var servesGuest: Bool`, reading its
  private `peerIsGuest`, in V-A's region of that file.)
- `hydrangea/Sources/HydrangeaMesh/GuestServingPolicy.swift`: `dashboard(_:grant:projectKeys:)` (Q2: set `repoKey`);
  `logProjectKeysRefreshed` (V9). With Q1 (B) or (C) also `admitsLiveView(namespace:grant:)` and `logServedSharedView` (V8).
  Not `admitsCastChannel` or `mayView`.
- `hydrangea/Sources/HydrangeaProtocol/Sync/Dashboard.swift` (Q2 only): in `WireProject` only, the five places of §7.2.3.
- `hydrangea/Sources/HydrangeaTestSupport/SyncTestSupport.swift`: the fake bridge only: a settable `sessionDiffToServe` that its
  `sessionDiff(_:)` returns (today it returns nil). `guestProjectKeysCalls` already exists and is reused.

Order: (1) `closeRemoteSession(_:on:)`; (2) `fetchDiff`, `noDiffMessage` and the `consume` arms; (3) the two presence marks;
(4) the host-wide key read, `noteGuestProjectKeys` and the list resend; (5) after Q2, `repoKey`; (6) only with Q1 (B) or (C), the
policy change.

Must not touch: `MessageEnvelope.swift`, `WireMessages.swift`, `PeerTypes.swift`, `MeshRosterMerge.swift`, `SyncClient.swift`,
anything in `HydrangeaNode`, `hydrangead`, the app.

Tests:
- `hydrangea/Tests/HydrangeaMeshTests/PeerClientViewTests.swift` (new): two sessions open on one host, `closeRemoteSession(_:on:)`
  of one leaves the other streaming and sends one `.unsubscribe`; `fetchDiff` against a real `SyncHost` returns the fake bridge's
  diff; two concurrent calls for one key send one `fetchDiff`; a guest whose grant does not cover the session gets
  `.refused(.unknownSession)`; a refused `.subscribe` for the same session while a diff waits does not settle it (the diff
  arrives or times out); a host that never answers gives `.timedOut`; an offline host gives `.notConnected`; `dashboardReceived`
  is false after the session list arrives and before the dashboard does, and false again after a reconnect; `canSyncTranscripts`
  follows the welcome.
- `hydrangea/Tests/HydrangeaMeshTests/GuestProjectKeyRefreshTests.swift` (new): a guest subscribed to a visible session; the fake
  bridge's keys change so the project no longer maps to a granted key; after the interval (`guestProjectKeysInterval` shrunk)
  the host reads the keys once for all guest connections (`guestProjectKeysCalls`), the subscription ends, V9 is logged and the
  guest receives a `.sessionList` without the session; no broadcast calls the bridge for keys (counter unchanged across 100
  `.sessionUpdated` fan-outs); with no guest connected the host reads nothing; a session moved to another device (the
  `.sessionUpdated` arm) also brings a filtered list.
- In `GuestServingInboundTests.swift` (existing): with Q2, a guest's `listDashboard` carries `repoKey` for each granted project, a
  member's carries none. With Q1 (B) or (C), a V guest opening `org.hydrangea.shared.values` passes the mux gate and a grantless or
  D-only guest does not.
- `hydrangea/Tests/HydrangeaProtocolTests/WireProjectRepoKeyCodingTests.swift` (new, Q2): absent when nil, present when set, an
  old frame decodes nil; `protocol-abi` stays 545 of 545 with no file regenerated.

**Part V-B, the node view layer** (hydrangea package; Mac and Linux).

Files and regions:
- `hydrangea/Sources/HydrangeaNode/View/HydrangeaNodeView.swift`: new, whole file (the actor, its types, scope filtering, paging).
- `hydrangea/Sources/HydrangeaNode/View/HydrangeaNodeViewFollows.swift`: new, whole file (one follow per (host, session): the shared
  `openRemoteSession` subscription, its buffer, readers and holders, idle close, gap refill by `fetchTranscript`, the end on a
  list without the session).
- `hydrangea/Sources/HydrangeaNode/View/HydrangeaNodeViewChangeFeed.swift`: new, whole file.
- `hydrangea/Sources/HydrangeaNode/View/HydrangeaNodeViewPaging.swift`: new, whole file (byte counting, page tokens, the cuts).
- `hydrangea/Sources/HydrangeaNode/HydrangeaNode+View.swift`: new, whole file (the package accessors and generation-fenced forwards
  of §7.2.3).
- `hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift`: one stored property, `viewChanges`, the one line in `init` that creates
  it, and in `resetIdentityAndPairings()` one `viewChanges.bump()` after `peerSnapshot = nil`. Nothing else.
- `hydrangea/Sources/HydrangeaNode/HydrangeaNodeClient.swift`: on `MeshPeer`, the two package marks beside `sessionListReceived`.
  Nothing else (no public change; `CodingKeys` and both inits unchanged).
- `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift`: in `publishPeerSnapshot(_:generationID:)` and
  `publishEmptyPeerSnapshot(generationID:)`, one `viewChanges.bump()` each, after the snapshot is stored; in
  `MeshPeer.init(_ presence:)`, the two lines that copy the marks.
- `hydrangea/Sources/HydrangeaNode/Dispatch/HydrangeaNodePresence.swift`: in `foldRunnerPresence(hostID:originHostID:presence:)` and
  at the two sites that yield `.runnerPresenceRemoved`, one `viewChanges.bump()` each.
- `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift`: in `HydrangeaPeerClientRuntime`, the two new
  requirements; a new protocol extension with their defaults; in `HydrangeaLivePeerClientRuntime`, the two forwards beside
  `closeRemoteSession()` and `fetchTranscript`.
- `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift`: in `NodeTestPeerClientRuntime` only: scripted streams for
  `openRemoteSession` (a test yields updates per (device, session)), a scripted `fetchTranscript`, a record of
  `closeRemoteSession()` and `closeRemoteSession(_:on:)` calls, and a settable `fetchDiff` answer.

Order: (1) the change feed, the marks and the accessors; (2) `hosts` and `sessions` with scope, paging and the
`connected && sessionListReceived` and `dashboardReceived` rules; (3) `session`, `presence`; (4) follows and `transcript`, with the
host-list pre-check, the end on a list without the session and the holder cap; (5) `diff`; (6) the test double; (7) only with Q1
(B) or (C), a new `View/HydrangeaNodeViewRecords.swift` (one-shot S2 and S3 readers over `openLiveView`, with `sharedValues` and
`projectSettings` on the actor and a `viewOpenLiveView` forward).

Must not touch: the public facade and `MeshPeer`'s public members, `HydrangeaClientLease.swift`, the `Event` enum,
`HydrangeaMesh`, `HydrangeaProtocol`, `hydrangead`, the live-view producers.

Rules the layer keeps: it never reads `HydrangeaNode.events` (§7.2.2 table A); `transcript`, `diff` and `session` answer
`outOfScope` without sending anything unless the session is in the host's list on the current connection
(`connected && sessionListReceived`); a follow ends with `refused` when a list arrives without its session, and with
`disconnected` on the stream's `.disconnected`; scope is checked on every read, not only when a follow opens.

Tests (portable unless marked):
- `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeViewTests.swift` (new), driving a node whose client runtime is
  `NodeTestPeerClientRuntime`, through real `publishPeerSnapshot` calls: scope by hosts and, on a guest's view, by `projectKeys`
  (a project with no `repoKey` is outside a non-nil set); a peer with `sessionListReceived` false or `connected` false contributes
  no sessions and no projects even when its `MeshPeer.sessions` is non-empty; a peer with `sessionListReceived` true and
  `dashboardReceived` false contributes its sessions and no projects (the held-over dashboard); `sessions` pages by `limit` and
  `maxBytes` and the token resumes exactly; a cursor from another epoch is answered at once; `sessions(after:wait:)` returns at the
  next bump (including the identity reset's) and at the wait's end; `stop()` wakes a parked caller.
- `HydrangeaNodeViewFollowTests.swift` (new): two readers of one session cause one `openRemoteSession` and share its events; a
  reader past the buffer's start is filled by one `fetchTranscript`; `maxBytes` and `limit` cut a page and `next` resumes it
  exactly; the stream's `.disconnected` ends the follow with `ended: .disconnected` and later reads answer `hostNotConnected`; a
  `.reverted` ends it with `.reverted`; a published list without the session ends it with `.refused`; a session not in the
  host's list answers `outOfScope` with no `openRemoteSession`; a host without `canSyncTranscripts` answers `unsupported` for a
  gap; the 33rd follow answers `busy`, and the 9th of one holder answers `busy` while another holder still opens one; an idle
  follow closes after `followIdle` with one `closeRemoteSession(_:on:)`, never `closeRemoteSession()`.
- `HydrangeaNodeViewDiffTests.swift` (new): each `PeerDiffResult` maps to the right answer (`refused` to `outOfScope`); `maxBytes`
  cuts `patch` and sets `truncated`.
- `hydrangea/Tests/HydrangeaNodeTests/Linux/LinuxNodeViewEndToEndTests.swift` and `LinuxNodeViewThreeNodeTests.swift` (new, Linux
  only; use the `GuestTrustEndpoint` fixture and `beginJoin` from `LinuxGuestTrustEndToEndTests.swift`), in §7.2.8.

**Part V-D, the daemon** (hydrangea package; Mac and Linux).

Files and regions:
- `hydrangea/Sources/HydrangeadControl/ControlEnvelope.swift`: the new cases, appended after `clientRevoke` in both enums, their
  `tags`, the `tag` switches and the four `Codable` switches.
- `hydrangea/Sources/HydrangeadControl/ControlMessages.swift`: the new `// MARK: - Mesh view (node tenancy T4)` section, placed
  directly before `// MARK: - Errors`. Nothing above or below it.
- `hydrangea/Sources/HydrangeadControl/ControlClient.swift`: one new `extension HydrangeadControlClient` at the end of the file with
  one method per verb.
- `hydrangea/Sources/HydrangeadCore/Control/HydrangeadControlEndpoint.swift`: in `route`, the new arms placed before
  `case .unknown(let tag)`, and one new private helper that maps `HydrangeaNodeViewError` to `ControlError` and the layer's types to
  the control bodies. Not the handshake, the T1 arms or the helpers below `route`.
- `hydrangea/Sources/HydrangeadCore/HydrangeadDaemon.swift`: one stored `meshView: HydrangeaNodeView?` property; in `start()`, after
  the node is started, the lines that build it; in `stop()`, the line that stops it. Not `startGateEvents`, the event drain (the
  supervisor's), the vault delegate wiring or any other step of `start()`.
- `hydrangea/Sources/hydrangead/ControlCommand.swift`: the `controlUsage` help text (a `mesh` line per verb) and the `mesh` verbs
  in the argument parser and its printer.
- `hydrangea/Sources/HydrangeadCore/Clients/HydrangeadClientRegistry.swift` (Q5 (A) or (B) only): `defaultApprovedRights`; with
  (B) also `operatorRights` and `HydrangeadClientContext.has(_:)`.
- `hydrangea/Package.swift`: in `hydrangeaNodeTestsTarget`'s dependencies only, `"HydrangeadCore"` and `"HydrangeadControl"`. This
  direction adds two edges and no file moves: the daemon end-to-end test needs `GuestTrustEndpoint` and `NodeTestHostDelegate`,
  which live in `HydrangeaNodeTests`; the other direction would add `HydrangeaNode` and `HydrangeaTestSupport` to
  `HydrangeadCoreTests` and still could not reach those fixtures.
- `hydrangea/Tests/HydrangeadControlTests/ControlFixtureVectors.swift`: the new vectors appended.
- `hydrangea/fixtures/hydrangead-control/v1/`: the new files (each new request and reply vector and its `.json` twin, generated once
  with `HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1`): 10 vectors, 20 files with Q3 (A); 8 and 16 without `meshDiff`; 4 vectors
  and 8 files more with Q1 (B) or (C). `reply/welcome.cbor.hex` and `reply/welcome.json` regenerated, and the README's counts and
  T4 note.
- Docs: the corpus README above is the only document that lists the v1 verbs today (`control.cddl` is T8's); V-D owns its T4 note
  and counts, and the `controlUsage` help text. §7's T4 row and §12 are the supervisor's.

Order: (1) bodies and envelope; (2) vectors; (3) endpoint arms against the frozen layer; (4) client, CLI and help text; (5) the
`Package.swift` lines and the daemon end-to-end test (§7.2.8); (6) only with Q1 (B) or (C), the two S2 and S3 verbs.

Must not touch: `HydrangeaNode`, `HydrangeaMesh`, `HydrangeaProtocol`, every other corpus, every other target in `Package.swift`,
`HydrangeadClientRegistry.swift` beyond the Q5 lines.

Tests:
- `ControlFixtureTests` (existing) passes with the new file set; `ControlEnvelopeTests` round-trips each new body with and without
  its optionals; a bodiless `meshPeers` decodes as `.meshPeers` and one with a body as `.meshPeersQuery`, and both encode back to
  their own bytes.
- `hydrangea/Tests/HydrangeadCoreTests/HydrangeadMeshViewTests.swift` (new, portable): through a real control socket (the harness of
  `HydrangeadMultiClientTests`): a pending client gets `clientNotApproved` on every `mesh*` verb; an approved client without
  `mesh.view` the same; a legacy client of the daemon's uid is served; with Q5 (A) a client approved without naming rights is
  refused; parked `meshSessions` reads count against the per-connection cap (`busy` at 17); a node with no committed client
  answers `nodeUnavailable`; a `limit` or `maxBytes` over the cap is clamped, and a reply never exceeds the frame.
- `hydrangea/Tests/HydrangeaNodeTests/Linux/LinuxDaemonMeshViewEndToEndTests.swift` (new, Linux only), in §7.2.8.

**Part V-C, guest S2 and S3 on the serving node** (hydrangea package; **only with Q1 (B) or (C)**; not in the base size).

Files and regions:
- `hydrangea/Sources/HydrangeaNode/Convergence/HydrangeaConvergenceHostDelegate.swift`: the new `HydrangeaGuestShareableFields`
  (beside the protocol), the requirement, and its default in the existing `public extension`. Nothing else.
- `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift`: the `SharedProjectSettingsChannel.namespace` and
  `SharedPreferencesChannel.namespace` arms of `openSDKLiveView`, so a guest pin admitted by `admitsLiveView` reaches a guest
  producer. The guest refusal at the top of the function stays as it is.
- `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaSharedPreferencesView.swift`: `HydrangeaSharedPreferencesEnvironment` (a new
  `guestFields` closure and a `guestGrant` closure resolving the opener's pin), `HydrangeaSharedPreferencesProducer.open` (the guest
  path beside the `.mac` check; with (C) also for member `headless` and `cloud` pins) and the record filter it applies; the
  `HydrangeaNode` extension that builds the environment.
- `hydrangea/Sources/HydrangeaNode/LiveViews/HydrangeaProjectSettingsView.swift`: the same three regions for S3, filtering records by
  `grant.covers(project: record.key)` (or `coversAllProjects`) and fields by `projectSettingsFields`.

Order: the delegate type and default; the environments; the producers; the routing arms. Must not touch: `HydrangeaMesh`,
`HydrangeaProtocol`, the consumer side of both views (`apply`), `HydrangeaNodeView*`.

Tests: `hydrangea/Tests/HydrangeaNodeTests/HydrangeaGuestSharedViewTests.swift` (new, portable): a node with a seeded guest pin
holding V and one project, a host delegate whose `guestShareableFields()` lists one S2 key and one S3 field: the guest's snapshot
holds only that key and that field, only in the granted project's record; `.none` serves no keys; a D-only guest and a grantless
guest are `.forbidden`; a member Mac's snapshot is byte-identical to today's; with (C) a member `headless` pin gets the guest-safe
snapshot; nothing the opener sends on the view is applied. The fixtures under `project-settings/v1` and `shared-values/v1` are
untouched.

**Part V-E, the app's guest-safe lists** (`Sources/NucleicCore`; Darwin; **only with Q1 (B) or (C)**; not in the base size).

Files and regions:
- `Sources/NucleicCore/AppStore+SharedPreferences.swift`: under `// MARK: Delegate hooks (HydrangeaConvergenceHostDelegate)`, the
  new `guestShareableFields()` (it returns both lists; the S3 list is read from the static it adds to the other file); and a new
  static `guestPreferenceKeys` beside `specs`, which lists display keys only and is checked against `specs` by test.
- `Sources/NucleicCore/AppStore+SharedProjectSettings.swift`: a new static `guestFields` beside `policy`; nothing under its delegate
  hooks.

Must not touch: `AppStore.swift`, every other file, `hydrangea/`. Tests (Darwin,
`Tests/NucleicCoreTests/AppStoreGuestShareableFieldsTests.swift`, new): every listed S2 key is in `specs` and has no `widening`; no
listed S3 field is in `executable`, in `widening`, in `localOnly`, or outside `shared`; `guestShareableFields()` returns both lists.

**Size by part (base):** V-A 2.25, V-B 4.25, V-D 2.5, build and fixes 0.75; conditional pieces in §7.2.9.

#### 7.2.6 Ordering

- **Before T4, not part of it.** §6 item 15 (send results) landed first, in `a912dc4b4a`: it edited `hydrangea/Sources/HydrangeaMesh/PeerClient.swift`,
  `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientRuntime.swift` and
  `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift`, all three of which V-A or V-B edit (it also edits
  `HydrangeaNodeClient.swift`, where V-B adds two marks). The drain of `HydrangeaNode.events` in `hydrangead` landed on
  its own, in `c7a755383a`; V-D builds on it but does not depend on it. §6 item 18 (typing into a chat on another Mac reports its
  result, decision af) edits `PeerClient.swift` and `Client/HydrangeaClientLease.swift`, so it landed before V-A started, in
  `2c59c3525c` (built 2026-11-14).
- **Start now:** V-D steps (1) and (2) (bodies, envelope, vectors): none of its files is item 15's.
- **Start now (item 15 has landed):** V-A and V-B, together, against §7.2.3. Compile dependencies: V-B on V-A
  (`closeRemoteSession(_:on:)`, `fetchDiff`, `PeerDiffResult`, the two presence marks); V-D's steps (3) to (5) on V-B. Build order
  V-A, V-B, V-D.
- **Owner answers (2026-11-14, nothing waits any more):** Q2 (A) puts V-A's step (5) and the `repoKey` lines in V-A's tests in T4;
  Q3 (A) puts `meshDiff`'s tags in V-D; Q5 (A) puts V-D's registry line in T4. Q1 was answered (A), so V-C, V-E, V-B's step (7) and
  V-D's step (6) are not dispatched: none of them exists in T4.
- **One writer of `AppStore.swift`:** none in T4.
- **Landing.** V-A, V-B and V-D land together on dev as T4 (the verbs advertise what the layer serves). Under Q1 (B) or (C), V-C and
  V-E land together, in T4 or in a later build: a Mac without them answers a guest's S2 or S3 open `.forbidden`, which the layer
  reports as `unsupported`. No bit gates any of it (§7.2.4 preamble).
- **Beside the vault V3 wave.** T4 writes no file the vault plan's V2 touched except `PeerClient.swift` (V-A's regions are new
  functions, two presence marks and `consume` arms, not the vault arms) and `HydrangeadDaemon.swift` (one property and a few lines in
  `start()`/`stop()`, not the vault delegate wiring). The file list is §7.2.10 item 9.

*Built (`5883d03b19`, 2026-11-14).* The bullets above are the frozen plan; "start now" and "is not dispatched" no longer apply. The
order held: §6 item 15 (`a912dc4b4a`), the drain (`c7a755383a`) and §6 item 18 (`2c59c3525c`) landed first; V-A, V-B and V-D then
landed together as one commit, `5883d03b19`, on the branch `nucleic/tidy-coral-lynx-jkxd` (not yet on `dev`: `dev` receives the
branch as the owner's squashes); V-C and V-E were not built. The control verbs and the layer they call landed together, as the
"Landing" bullet required.

#### 7.2.7 Log lines

`<8>` is the first eight characters of a device or session ID. Mac lines go to `mesh-lifecycle` through `GuestServingPolicy`; node
lines to the node's diagnostics log (`HydrangeaNodeDiagnosticsLog`); daemon lines to standard error with the `hydrangead: control:`
prefix the T1 lines use. A soak shows the layer working when V1, V2 and V10 appear with matching counts, V3 follows every T3 line
G3 (`connection closed`) on the Mac, and every V9 that drops a session is followed by V13.

- V1 `view: following <8> on <8> (readers <n>, holders <h>)`, when a follow opens.
- V2 `view: stopped following <8> on <8>: <idle|disconnected|refused|reverted|stopped> after <duration>, <n> events served`.
- V3 `view: <8> disconnected: <n> session(s) and <m> follow(s) dropped`, once per disconnect of a host that had sessions in view.
- V4 `view: <8> session list not yet received on this connection: serving no sessions for it`, once per connection; and
  `view: <8> dashboard not yet received on this connection: serving no projects for it`, once per connection.
- V5 `view: busy: <n> follows open (cap <cap>)` or `view: busy: holder <id> holds <n> follows (cap <cap>)`, at most once a minute
  each.
- V6 `view: transcript gap for <8> on <8>: refilled <n> event(s) by fetch`, `...: <n> missed (host holds no older events)` or
  `...: host does not serve transcripts`.
- V7 `view: diff for <8> on <8>: <bytes> B[, truncated]`, or `view: diff for <8> on <8> unavailable: <refused|not connected|timed out>`.
- V8 (Mac, Q1 (B) or (C) only) `mesh: guest <8> served <namespace>: <n> record(s), <k> field(s) withheld`, once per open.
- V9 (Mac) `mesh: project keys re-read for <g> guest connection(s): <before> to <after> key(s); <n> visible session(s) dropped`,
  only when the keys changed.
- V10 (daemon) `hydrangead: control: client <name> (<id>) uses <verb>`, once per connection and verb; refusals keep T1's
  `clientNotApproved` reply and add `hydrangead: control: client <name> (<id>) refused <verb>: needs mesh.view`, once per connection
  and verb.
- V11 retired: the drain's counter line belongs to the supervisor's separate change.
- V12 (node, Q1 (B) or (C) only) `view: <namespace> from <8>: <n> record(s)` or `view: <namespace> from <8> unsupported: host
  answered forbidden`.
- V13 (Mac) `mesh: guest <8> sent a filtered session list: <n> session(s) left its view`, once per resend.

*As built (`5883d03b19`), read from the code (`<tag>` is `<8> on <8>`, a session on a host).*
- V9 is one line per pass of the host's key task, not one per connection: `mesh: project keys re-read for <g> guest
  connection(s): <before> to <after> key(s); <n> visible session(s) dropped`, where `<g>` is the number of guest connections the
  pass reached and `<n>` the sessions dropped from all of them together. It is written only when some connection's keys changed
  (by project id and key, not by order or name).
- V13 is as planned, and is written only when the resend follows a drop (`<n>` above zero).
- V14 (Mac, new): `mesh: guest <8> view held until its project keys are re-read: the project set changed`, once per stale period,
  for a guest whose grant names projects. The period ends with no line when the next read leaves the keys unchanged and no
  session left the view; a host whose key task is not running keeps the guest held at nothing until a read arrives.
- V1 is `view: following <tag> (readers <n>, holders <h>)`. V2 is `view: stopped following <tag>: <stop> after <duration>, <n>
  events served`, where `<stop>` is `idle`, `disconnected`, `refused`, `reverted` or `stopped`. V3 is `view: <8> disconnected: <n>
  session(s) and <m> follow(s) dropped`. V4 and V5 are as planned (V5: `view: busy: <n> follows open (cap <cap>)` or `view: busy:
  holder <id> holds <n> follows (cap <cap>)`).
- V6 is `view: transcript gap for <tag>: refilled <n> event(s) by fetch`, `...: <n> missed (host holds no older events)` or
  `...: host does not serve transcripts`.
- V7 is `view: diff for <tag>: <n> file(s), <b> B patch[, truncated]` (with ` (cached)` after `patch` when served from the 3 s
  cache), or `view: diff for <tag> unavailable: <refused|not connected|timed out>`.
- New view lines: `view: closing <tag> to make room: no holder counts on it`, `view: released holder <id>: <n> follow(s) left
  without a reader`, `view: transcript for <tag>: host's snapshot not received in time`, `view: transcript hole for <tag>: <n>
  event(s) never sent; buffer restarted at <seq>`, and `view: <tag> still closing after <duration>`.
- V10 is as planned: `hydrangead: control: client <name> (<id>) uses <verb>` and `hydrangead: control: client <name> (<id>) refused
  <verb>: needs mesh.view`, each once per connection and verb (a `meshTranscript` or `meshDiff` read counts as a verb).
- Registry migration (daemon, new), once per migrated client at startup: `hydrangead: clients: client <name> (<id>) was approved
  with the former default rights: mesh.view dropped (grant it by name with `hydrangead clients approve <client> --rights ...`)`.
- V8 and V12 are not built (Q1 (A)).

#### 7.2.8 Tests and adversarial review

**Unit and component tests** are listed with each part (§7.2.5). Every refusal is tested on both sides: the Mac refuses (T3's
verdicts, unchanged, plus V-A's additions) and the layer reports `outOfScope` without retrying.

**Linux end-to-end, two nodes** (`LinuxNodeViewEndToEndTests.swift`, new; two `GuestTrustEndpoint`s over loopback TCP, a fake host
bridge on the Mac-like node serving two projects with two sessions each, project keys for both):
1. A `headless` node paired as a guest with V and project A: `sessions(scope: .everything)` holds A's two sessions only; with Q2 each
   project carries A's `repoKey`; `transcript` of an A session follows new events the fake bridge emits; `transcript` and `diff` of
   a B session answer `outOfScope` and send nothing to the host.
2. Revoking the guest on the host: within 5 s the layer's `hosts` shows it disconnected, `sessions` holds nothing for it, the open
   follow ends `disconnected` (V2, V3), and no held-over session appears while the guest's redials fail.
3. Revising the grant to project B: after the reconnect, no project A session is served before the new list arrives, and no
   project before the new dashboard arrives (V4); then only B's.
4. The host's key for project A changes (the fake bridge, `guestProjectKeysInterval` shrunk): the open follow of an A session ends
   `refused`, A's sessions leave `sessions` without a reconnect (V9, V13), and the guest's `MeshPeer.sessions` no longer holds them.
5. A member `headless` node (paired as a member): sees both projects, narrowed by `hosts` only (no `repoKey` on a member's view,
   Q2 (A)).

**Linux end-to-end, three nodes** (`LinuxNodeViewThreeNodeTests.swift`, new; the arrangement of `LinuxGuestThreeNodeTests`):
1. Macs A and B (both enforce) and a guest paired on A with V for project P; B learns the guest by gossip and serves it: the
   layer lists P's sessions from both, each under its own host, and a session B only mirrors is never listed under B.
2. Revoking on B only closes the guest's connection to B: B's sessions leave the view, A's stay, and A's follow is not disturbed.
3. Two readers following one session on A while a third reader follows a session on B: three readers, two subscriptions, and
   closing one follow sends one `unsubscribe` to its host only.

**Daemon end-to-end** (Linux, `hydrangea/Tests/HydrangeaNodeTests/Linux/LinuxDaemonMeshViewEndToEndTests.swift`, new, possible
once V-D's two `Package.swift` lines are in): a `hydrangead` (built by `HydrangeadDaemon` in a temporary state directory) paired
as a guest to a `GuestTrustEndpoint` Mac; a control client with `mesh.view` reads `meshSessions` and follows `meshTranscript` with
`waitSeconds`; a pending client gets `clientNotApproved`; the revocation of case 2 reaches the client as `ended: "disconnected"`
within 5 s.

**What the adversarial review after implementation should try to break.**
1. Held-over data: get the layer to serve a session or project from a previous connection after a revocation or a narrowing
   revision (the `sessionListReceived` rule; the window between the new list and the new dashboard, where `dashboardReceived` is
   false; the follow buffers; any cache keyed on host alone).
2. A follow that outlives its permission: a buffer read after the host ended the subscription, after the session left the host's
   list, after the guest was revoked, or by a reader whose scope does not cover the session (scope is checked on every read).
3. Scope bypass: reach a session outside `projectKeys` by naming its host-local project ID, by a session ID alone, by a project
   with no `repoKey`, by `presence`; reach a host outside `hosts`; open a follow on a session the host never listed and hold a slot.
4. Cross-talk: two readers with different scopes sharing one follow; a diff waiter settled by a refused `.subscribe` for the same
   session (same code and session ID, other message), by another session's reply or by an error for another request;
   `closeRemoteSession()` reachable from the layer.
5. Exhaustion: the follow cap and the per-holder cap (one client or one connector holding all 32), the long-poll caps, a huge
   transcript event, a `limit` or `maxBytes` over the cap, a reply over 4 MiB, a host that never answers a diff, a reader that
   never comes back.
6. Cursors: a cursor from before a daemon restart or an identity reset (another epoch) that parks or skips changes; a page token
   reused after the view changed.
7. The Mac side: `repoKey` of an ungranted project in any dashboard copy (reply, fan-out, owed flush); a project whose key changes
   while a subscription is open (the list resend must follow); a session dropped with no list sent; a key read on the fan-out path
   (`guestProjectKeysCalls` must not move with broadcasts); a host-wide read while no guest is connected.
8. The control side: a pending, revoked or rights-less client reaching any `mesh*` verb; a legacy name from another uid; a request
   that names `hosts` to widen beyond the device's view (it cannot: the layer has nothing more).
9. The single event stream: any T4 code that reads `HydrangeaNode.events` (in the app it would starve the app's fold; in the daemon
   it would split the drain).
10. (Q1 (B) or (C) only) A guest reading an S2 key or S3 field not on the list (relayed records of other Macs included), or an S3
    record of an ungranted project.

*Built (`5883d03b19`, 2026-11-14).* The three end-to-end files above were written as named (`LinuxNodeViewEndToEndTests.swift`,
`LinuxNodeViewThreeNodeTests.swift`, `LinuxDaemonMeshViewEndToEndTests.swift`): nine tests on real nodes, which compile only on Linux,
five of five runs on each platform. Item 10 of the list was not run, because Q1 (A) left V-C and V-E unbuilt. Two adversarial reviews
followed the implementation and found five faults, all fixed in the commit (§7.2.11 item 11).

#### 7.2.9 Size

**Base: about 9.75 eng-days** against §7's 4 for T4, with Q1 (A) (deferred to T7), Q2 (A), Q3 (A), Q4 (A), Q5 (A) and the event
drain landed separately: V-A 2.25, V-B 4.25, V-D 2.5, build and fixes 0.75.

| Optional piece | Change to the base |
|---|---|
| Q1 (B): guest S2 and S3 in T4 | +2.25 (V-C 1.25, V-E 0.5, V-B step 7 0.25, V-D step 6 with four vectors 0.25; V-A's two lines within its rounding) |
| Q1 (C): also member `headless` and `cloud` | +2.75 (as (B), plus the member path in both producers and its tests) |
| Q2 (B) | none; (C) −0.25 in V-A, with the cost moving to the gateway's connector record |
| Q3 (B) or (C): no `meshDiff` | −0.25 (V-D: two tags, two vectors, one arm, one CLI verb) |
| Q4 (B) or (C) | +1 |
| Q5 (B) | +0.15 over (A); (C) −0.1 |

The 2026-11-13 figure was "about 9.5" for the full plan with Q1 (A of that time), but its parts summed to 10 (V-A 1.5, V-B 3.5, V-C
1.25, V-D 2.5, V-E 0.5, build 0.75); its 7.75 without the S2 and S3 work was right. From that 7.75: the drain leaves (−0.25), and the
critic's findings add 2.25.

Why the base is more than twice §7's 4:
- The plan's line "over the node's fold" assumed a fold the daemon could read. The node's fold leaves on one `AsyncStream` that
  belongs to the app, so the layer needs its own change feed, generation-fenced accessors and the two presence marks (+0.75).
- Live transcripts need a multiplexer: `PeerClient` keeps one subscription per (host, session) and its only close ends all of them;
  several readers (control clients and gateway connectors) share one subscription with a buffer, per-key close, per-holder caps and
  an end driven by the host's list, because the Mac never says a subscription ended (+1.75, V-A and V-B).
- No Swift client fetches a diff today, and a refusal can only be matched by its message (+0.5, V-A).
- The Mac sends a guest nothing when a session leaves its view; T4 adds the filtered list resend and the host-wide key read off the
  fan-out path (+0.75, V-A).
- The gateway's needs (scope by repo identity, paging with byte caps, a cursor epoch) (+0.75, V-A and V-B).
- Two- and three-node Linux tests, the daemon end-to-end test with its test-target lines, and a scriptable runtime double, which
  the 4 days did not count (+1.25).
§7's table and the tracker summary (§12) are not changed here; the supervisor updates them when the owner answers §7.2.4.

*Built (`5883d03b19`, 2026-11-14).* The owner answered §7.2.4 on 2026-11-14 (decisions ab to ae; Q4 was not asked). T4 was built at the
base: V-A, V-B and V-D, with none of the optional pieces above, so the base figure is the one that applies. It is a plan figure: the
build did not record time per part, and nothing here is re-estimated. **The owner accepted the size on 2026-11-15** (about 9.75
eng-days against §7's 4; 'Accept; size at breakdown', platform plan Decisions table, 'Sizes accepted'). The tracker summary (§12)
and the platform plan carry 9.75 (T4 4 to 9.75, +5.75; Stage 1 57.5 to 63.25 on that account alone). §7's wave table now shows T4
about 9.75 (was 4), T5 9.5 (was 6, with G-W12's 3.5), Stage 1 66.75 (was 57.5) and the total 110.75 (was 101.5); T5's own
breakdown, when written, sizes T5 again.

#### 7.2.10 Open points and risks

1. **How stale a guest's project keys can be.** T3 re-read a guest's keys only when a dashboard's project ID set changed. V-A
   re-reads them every 30 s in one host-wide task, but `AppStore.guestProjectKeys()` reads `projectDescriptors()`, which re-probes
   a project's repo identity only after its `projectDescriptorCache` entry was cleared: on Hydrangea activity in that project
   (`noteHydrangeaProjectActivity(root:)`), `renameProject`, `deleteProject`, or an app relaunch. So the bound is "30 s after the
   next of those", not 30 s. A remote changed outside the app (in a terminal) in a project with no session activity is never
   re-read until one of them happens, and until then a guest is served under the old identity. Closing it needs the app to
   re-probe descriptors on its own schedule (git work in the app, not T4). Recorded, not closed.
2. **Concurrent grant edits (T3, open).** Two Macs that edit one guest's grant at once can sign the same revision with different
   terms; each Mac serves its own. The layer shows each host's answer under that host, so a guest can see project P on one Mac and
   not on the other. T4 neither closes nor worsens it; the closing fix (a revision floor or a tie-break by signer) is wire work
   outside T4.
3. **`transferSession` carries a destination, not a sender.** `SyncHostBridge.transferSession(_:to:)` (reached from
   `requestSessionTransfer`) names where a session goes, not who asked, so `ConnectionHandler` is the only gate (T3 refuses the
   verb for guests). A member could still ask a Mac to move a session to a guest; the transfer fails because Macs never dial guests
   (F8). T4 adds no transfer path. T5 should check the destination's pin when guest-started sessions exist.
4. **The daemon's node event stream.** `HydrangeaNode.events` has an unbounded buffer and, before the supervisor's separate drain,
   nothing in `hydrangead` read it, so every `peersChanged` snapshot stayed in the daemon's memory. The drain landed outside T4. Any
   later `hydrangead` consumer of node events must take the drain's place, not add a second reader; the view layer never reads it.
5. **What a member daemon's local programs see** (Q4): every project the Macs serve the daemon, to every local program holding
   `mesh.view`. A program's name is authenticated only when its approval pins a Team ID (macOS only).
6. **For the owner: transcript text on a guest daemon.** `mesh.view` includes transcripts (gateway plan §6.6); the gateway narrows
   with `view.transcripts`, off by default. A local program on a guest daemon holding `mesh.view` reads every transcript the Macs
   serve the device, with nothing like that narrowing. Q5 (A) makes an approved program need `mesh.view` by name; a separate local
   right for transcripts would be T1 registry work. Recorded for the owner, not changed.
7. **For the owner: a peer auto-approved as a member Mac on `hydrangead`. Fixed by rule T3-21, landed in `04ff42231a`: an
   auto-approving node declines a promotion of a pinned device to a Mac, and `hydrangead` refuses kind `mac` with auto-approve; the
   paragraph below describes the defect as it stood when T4 was planned.** With `node.inboundPairingPolicy: autoApprove`
   (`HydrangeadConfiguration`; the default is `requireApproval`), `HydrangeaNode.requestInboundPairing` answers `.member` at once for
   any request that asks no grants, and `requestInboundMacApproval` maps it to `.approved`. That covers a new device holding a live
   pairing code and, through `ConnectionHandler`'s promotion check and `SyncHostBridge.approveMacPairing`, a pinned member (a phone
   or `headless` device) that reconnects declaring `mac`: nobody is asked, and the pin is then a member Mac on that daemon. What the
   view layer exposes to that pin: nothing to read, since the layer answers only local programs and the in-process gateway, never
   a peer (what the daemon already serves a member Mac is unchanged by T4). What it exposes about it: the daemon now dials the pin
   (`isDialable` admits a member Mac), and the layer lists it as a host whose sessions, transcripts, diffs and runner cards are
   whatever that peer sends, beside the real Macs, to every local program holding `mesh.view` and to every gateway connector; only
   `scope.hosts` excludes it. Recommendation: T4 carries no fix; the fix belongs in the pairing path, which another critic is
   checking, and should land before gateway G3 is enabled on any daemon that auto-approves.
8. **Cost on the Macs.** Each follow is one more subscription per session on its Mac; the caps (32 per node, 8 per holder) bound it.
   The key read costs one `guestProjectKeys()` call per Mac per 30 s while a guest is connected, never on the fan-out path; it can
   run git probes only for projects whose descriptor cache entry was cleared. A list resend costs one `sessionSummaries()` read per
   drop, coalesced per connection.
9. **Files T4 writes** (base; for the vault V3 overlap check and the item 15 check):
   `hydrangea/Sources/HydrangeaMesh/PeerClient.swift`, `.../HydrangeaMesh/ConnectionHandler.swift`, `.../HydrangeaMesh/SyncHost.swift`,
   `.../HydrangeaMesh/GuestServingPolicy.swift`, `.../HydrangeaProtocol/Sync/Dashboard.swift` (Q2),
   `.../HydrangeaTestSupport/SyncTestSupport.swift`, `.../HydrangeaNode/View/HydrangeaNodeView.swift`,
   `.../View/HydrangeaNodeViewFollows.swift`, `.../View/HydrangeaNodeViewChangeFeed.swift`, `.../View/HydrangeaNodeViewPaging.swift`
   (four new), `.../HydrangeaNode/HydrangeaNode+View.swift` (new), `.../HydrangeaNode/HydrangeaNode.swift`,
   `.../HydrangeaNode/HydrangeaNodeClient.swift`, `.../HydrangeaNode/Client/HydrangeaClientLifecycle.swift`,
   `.../HydrangeaNode/Client/HydrangeaClientRuntime.swift`, `.../HydrangeaNode/Dispatch/HydrangeaNodePresence.swift`,
   `.../HydrangeadControl/ControlEnvelope.swift`, `.../HydrangeadControl/ControlMessages.swift`,
   `.../HydrangeadControl/ControlClient.swift`, `.../HydrangeadCore/Control/HydrangeadControlEndpoint.swift`,
   `.../HydrangeadCore/HydrangeadDaemon.swift`, `.../HydrangeadCore/Clients/HydrangeadClientRegistry.swift` (Q5 (A) or (B)),
   `hydrangea/Sources/hydrangead/ControlCommand.swift`, `hydrangea/Package.swift` (two test-target lines),
   `hydrangea/fixtures/hydrangead-control/v1/` (new vectors, `reply/welcome`, README),
   `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift`,
   `hydrangea/Tests/HydrangeadControlTests/ControlFixtureVectors.swift`, and the new test files of §7.2.5 and §7.2.8. Only with Q1
   (B) or (C): `.../View/HydrangeaNodeViewRecords.swift` (new), `.../Convergence/HydrangeaConvergenceHostDelegate.swift`,
   `.../LiveViews/HydrangeaSDKLiveViewRouting.swift`, `.../LiveViews/HydrangeaSharedPreferencesView.swift`,
   `.../LiveViews/HydrangeaProjectSettingsView.swift`, `Sources/NucleicCore/AppStore+SharedPreferences.swift`,
   `Sources/NucleicCore/AppStore+SharedProjectSettings.swift`.
10. **Item 15 overlap.** §6 item 15 landed in `a912dc4b4a`, in `PeerClient.swift`, `Client/HydrangeaClientRuntime.swift`,
    `Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift` (and `HydrangeaNodeClient.swift`, `Client/HydrangeaClientLease.swift`,
    `SyncClient.swift`, `MacToMacPairingEndToEndTests.swift`). V-A and V-B start after it; neither touches the send
    calls.
11. **A diff refusal is matched by its message.** `ClientMsg.fetchDiff` carries no request ID, so V-A tells a diff refusal from a
    subscribe refusal by `ConnectionHandler.noDiffMessage`. A Mac whose build changes either string would leave a refused diff to
    its timeout (`timedOut`, not a wrong answer). V-A's test pins both strings; a request ID would be wire work, not proposed.

*Open after T4 (`5883d03b19`; items 12 to 18, added 2026-11-14).* Items 1 to 11 stand as written, except that item 6 now describes
the built daemon (it applies as built, with no narrowing beyond the daemon's own grant).
12. **`repoKey` for a guest granted all projects: CLOSED 2026-11-15 (decision ah, keep as built).** The key is also set for such a
    guest (T3-24). For a project with no root commit the key is derived from the project's remote, so the guest learns the remote;
    it already sees every project and transcript. The owner chose to keep it; no code changes.
13. **A node built from the public host delegates serves a project-scoped guest nothing.** Its fallback bridge
    (`HydrangeaHostDelegateBridge`, `Server/HydrangeaServerBridgeAdapter.swift`) has no `guestProjectKeys`, so the project-scoped
    cases are tested at the mesh level and not end to end on such a node. Closes with a public requirement on the host delegates
    for the keys, which is a public SDK change and needs the owner.
14. **`sessionEvents` (T1) still ignores cancellation** when its client disconnects (T3-25); only the mesh reads are cancelled.
    Closes with the same cancellation on `sessionEvents`.
15. **No separate control error codes** for an unsupported host and a timeout (T3-26): both answer `failed`, told apart by the
    message. **Approved 2026-11-15 (decision ag): add `hostNotConnected` and `timedOut`, with fixtures; built in T5** (§6 item 19).
    The item stays open until T5 builds the codes.
16. **The diff cache's host mark is an approximation.** A reconnect that no read observes can serve a diff up to 3 s old of a
    session the new connection still lists. Closes with a mark taken from the connection itself, or the owner's acceptance of 3 s.
17. **The Darwin Team ID pin is untested.** A program's name is authenticated only when its approval pins a Team ID (macOS only),
    and no test runs on a signed Darwin client. Closes with the first drill on a Mac with a signed client.
18. **C1 and bidirectional control characters are not escaped in the CLI's output** (`hydrangead control mesh ...`), as in T1; a
    session's text can carry them to a terminal. Closes with an escape in the CLI's printer.

#### 7.2.11 Changes after the critic's review (2026-11-14)

The critic's findings and the supervisor's decisions on them, as applied above.
1. Silent drops: the Mac sends a filtered `.sessionList` whenever a visible session is dropped other than by a list (V-A), which
   also covers a session moved to another device (the `.sessionUpdated` arm), a case the critic named and the decision did not;
   a follow ends `refused` when the host's list drops its session, and `transcript`, `diff` and `session` require the session in
   the host's current list first (V-B). Table B's row is rewritten.
2. Held-over dashboard: `dashboardReceived` on `PeerPresence` (V-A) and on `MeshPeer` as a package mark (V-B, so the layer reads it
   from the same snapshot as `sessionListReceived`); tests and adversarial item 1.
3. The key read leaves the fan-out path: one `SyncHost`-wide read every 30 s in its own task; §7.2.10 item 1 states the real bound.
4. `projectKeys` narrows a guest's view only; the member narrowing test is gone; Q2 (A) says so.
5. Q1 rewritten with (A) defer to T7 recommended; V-C, V-E and the S2 and S3 steps are conditional and outside the base; T4 ships
   four of §6 item 9's six approved verbs and T7 the other two.
6. Names corrected: `HydrangeaPeerClientRuntime`, `HydrangeaLivePeerClientRuntime`, `HydrangeadControlClient`.
7. Cursor epoch in `HydrangeaNodeViewCursor` and `ControlMeshCursor`.
8. `sessions` paged (`HydrangeaNodeViewPage`, `nextPage`, `truncated`, and the same in `ControlMeshQuery` and `ControlMeshSessions`);
   `hosts`, `presence` and `diff` bounded too; caps stated against the 4 MiB frame and the 100,000-character tool result.
9. Test harness: V-D owns two dependency lines in `hydrangeaNodeTestsTarget`; the drain test is gone; V-B owns the runtime test
   double; `sessionDiffToServe` added, `guestProjectKeysCalls` reused.
10. Item 15's three shared files are named and V-A and V-B start after it.
Should-fix items adopted: diff cross-talk (matched by message, §7.2.3, §7.2.10 item 11); the identity-reset bump; the per-holder
follow cap (gateway connectors count each on their own); T1's two-case envelope pattern; the gates; `canSyncTranscripts`
(`servesTranscripts`, `unsupported`). The event drain left T4. Q4 corrected for Team ID pinning; Q5 added. Where the code differed
from a decision: removing `mesh.view` from `operatorRights` alone would change nothing, because `operator` implies it in `has(_:)`
(Q5 reflects this).

Changes made by the build and its reviews (2026-11-14, `5883d03b19`):
11. Two adversarial reviews found five faults, all fixed in the commit: (1) a dashboard was not re-sent after a key change; (2)
    programs approved earlier kept the view right (the registry migration, T3-23); (3) a kept subscription had a silent gap (the
    buffer is one unbroken run, §7.2.3 as built); (4) a large diff's file list exceeded the control frame and killed the client's
    connection (`cutDiff` bounds the file list); (5) a failed diff request waited out its 15 s timeout (`PeerClient.fetchDiff` settles
    `notConnected` at once when its request was not sent, instead of waiting out the 15 s timeout: with no live connection to the host
    it returns at the first line, and when `send(.fetchDiff)` answers anything but sent, every caller waiting on that session, those
    that joined included, leaves with `notConnected`). About twenty smaller points were fixed with them. The stale-key mark (T3-22) and its V14 line are beyond §7.2.
12. As built, beyond the declarations of §7.2.3 and the lines of §7.2.7: in `hydrangead`, `meshTranscript` and `meshDiff` always
    take a long-poll slot, and `meshSessions` takes one only when it has both a wait and a cursor (without a cursor it never
    parks); a parked read checks `mesh.view` again before it answers; mesh reads end when their client disconnects (T3-25); all
    legacy clients share one holder, `control/legacy`; the `mesh` option parser is `HydrangeadCore/Control/HydrangeadMeshWords.swift`;
    and the CLI has `hydrangead control mesh follow <host> <session>` beside the five read commands. The size of T4 is in §7.2.9
    (about 9.75 eng-days against §7's 4); the breakdown's sizes are not re-estimated here.

### 7.3 T5 work breakdown (2026-11-15)

Status: PLANNED, written 2026-11-15, revised after a critic pass; not built. Read against the working tree at `23ee276d8` (T4
`5883d03b19`, vault V3 `e93cccff0c`, T3-21 `04ff42231a`). The critic checked a draft against the code at the same tip; the
supervisor's decisions on its report are rules T3-27 to T3-36 at the top of this plan, and §7.3.14 maps every finding to the
place that answers it. Code is named by symbol, with a line number where the critic's finding cites one. T5 is split into two
waves (TQ1, default yes): **T5a**, steering from `hydrangead` (hydrangea package only), and **T5b**, guest starts on the Mac
(hydrangea package and the app). **T5b ships CLOSED if the owner keeps TQ2's default: every guest start is refused until vault
companion items E1 and E4 and forced trace recording are in place** (readiness reasons `tokenProxyUnavailable`,
`egressAllowlistUnavailable`, `traceUnavailable`; §7.3.4 table TP). Dispatch a part by saying "implement part A-x (or B-x) of the
T5 work breakdown". Implementers do not build: one builder runs the Mac build and `make test`, then the hydrangea package on
Linux, serially, in a scratch container. No worker uses a VM. Inputs: gateway plan §6.8a (G-W12, approved 2026-11-15) and its
decisions D3, D7, D13, D15 and D16 to D22; owner decisions ag and ah; rules T3-1 to T3-36.

#### 7.3.1 What T5a and T5b deliver, and what they do not

**T5a delivers** (checkable from a shell on a member `hydrangead`):
1. `hydrangead control mesh start <host> <project> <text>` starts a chat on a named Mac and prints its session ID; `mesh input`,
   `mesh interrupt`, `mesh stop`, `mesh approvals` and `mesh approve <host> <session> <approval> allow|deny|cancel` steer it;
   `mesh dispatch <project> <text>` starts it on the best-ranked Mac that accepts it; `mesh dispatches` lists the daemon's last
   256 ranked starts. Each needs the client right `mesh.dispatch`.
2. A program steers only the sessions it started (or every one, with `sessions.all` or `operator`), as §3.2 says for the daemon's
   own sessions (rule T3-31, M2). A second program holding `mesh.dispatch` gets `unknownSession` for the first one's sessions and
   for sessions started on the Mac.
3. The two control error codes of decision ag: `hostNotConnected` where T4's mesh commands answer `nodeUnavailable` today for a
   named host that is not connected, and `timedOut` where they answer `failed` for a request that timed out (rule T3-28).
4. `mesh.dispatch` leaves `defaultApprovedRights`, with a one-time migration (registry file version 3), if the owner keeps TQ4's
   default.
5. The dispatch delegate split of §6 item 8 as API only (no production conformer of the source half until T7).

**T5a does not deliver.** Any change on a Mac: Macs keep refusing every guest start (T3-1), so a guest `hydrangead` gets T3's
refusal and T5a can ship in any build. No parking: `meshDispatch` is a ranked direct start on every daemon, and the daemon has no
dispatch store and no source delegate (rule T3-29; this departs from §7's T5 row, which named a daemon dispatch store; that work
moves to T7). No `meshValues` or `meshProjectSettings` (T7, decision ab).

**T5b delivers** (checkable on two Macs and a guest daemon):
1. A Mac accepts a guest start only on `startChatDirect` and only through one gate (§7.3.4 tables GP, GS, GR, GL). A guest
   without `confirm.exempt` must carry a `GatewayStartPermit` signed by a member Mac, naming this Mac, this guest, the task text,
   project, mode, branch, model and effort, usable once, within 15 minutes plus 120 s of skew. The Mac builds the request it runs
   from the permit and fixed values, never from the guest's struct (G-W12). A guest whose grant holds `confirm.exempt` ("Does not
   need my approval") starts without a proof, in review mode only (T5-2).
2. Every guest-started session is tainted (D3, G-W2): container required; no host, VM, vault, knowledge-graph or Obsidian tools;
   never Auto; Claude only; no Git credential; an `ext/<id8>/<slug>` branch; no shipping; review mode read-only; project and local
   agent settings not loaded; prompts that write outside the worktree or into agent configuration raised to `destructive`. It
   records `startedByDeviceID`, `startedByClient` and `tainted` on its summary, survives a Mac restart, passes to forks, Orchestra
   workers and continuations, and is never served as a lane, mirror, standby or transfer to any peer. The sidebar row says
   "Started by guest <label>" and "Tainted".
3. A guest types into, interrupts, stops and answers approvals only on sessions it started, by `mesh.dispatch` and that check, not
   by `mesh.view` (rule T3-31, S-g); it allows only `readOnly` and `write` prompts, once; never a plan review, a question, "allow
   always", an edited input, or an `execute`, `network`, `destructive`, `unknown` or `hostExec` prompt.
4. A refused start answers `gateway proof refused: <code>[ <field>]` for G-W12's steps and `guest start refused: <code>[ <detail>]`
   for T5's own checks (TQ10); the first refused proof per guest per hour raises a notice on that Mac, shown in the Guests group.
5. At most 4 running tainted sessions and 30 starts per hour per guest, per Mac (TQ9, default these values; refusal
   `guestStartLimit`).

**T5b does not deliver.** Minting a permit (G4): in T5b's build no production code produces a permit, so only a `confirm.exempt`
guest can start anything, and under TQ2's default not even it until E1, E4 and trace are in place. Mandate proofs (G6; refused
`mandateUnsupported`). The lease half of G-W12 (G7, with G-W3). The gateway's budgets, cards and pending handles (G4). The egress
allowlist (E4) and the token proxy's inbound authentication (E1), which readiness requires and T5 does not build. Per-session trace
recording: T5b requires node-wide recording (`trace.configuration.enabled`) and forces nothing per session. Delivery of approvals
to a guest that holds `mesh.dispatch` without `mesh.view` (§7.3.13 item 2). Runner guests and dispatch *to* `hydrangead` (T7).
`json.sock` (T8). Any iOS change (phones ignore the new optional summary fields). Any change to what a member Mac or a phone may do.

**Acceptance drills within reach.** After T5a: drill D's dispatch rights (a client without `mesh.dispatch` is refused; a second
client cannot steer the first one's session) and a member daemon's start, steer, approve and stop of a chat on atlas. After T5b:
gateway drill GD5's Mac half (a guest that owes a proof is refused on every Mac); drill A's dispatch half over the CBOR CLI with an
exempt guest, only once E1, E4 and trace are in place (TQ2 (a)). The approve-on-a-card half waits for G4.

#### 7.3.2 Inventory against the code (`23ee276d8`)

**A. The Mac's serving side (HydrangeaMesh, HydrangeaNode, the app).**

| Site | Today | T5b |
|---|---|---|
| `ConnectionHandler.guestVerdict(for:)` (internal actor, `HydrangeaMesh/ConnectionHandler.swift:18`), arms `.startChat`, `.startChatDirect` | refuse with `guestStarts`, "guest starts are not accepted on this build", as `chatStarted(error:)` when a `requestID` is present (lock L1) | B-2: both go to the gate (table GP); `.startChat` is refused there (GP1) |
| same, arms `.approvalRespond`, `.sendInput`, `.interrupt` | refuse with `guestNotOnThisBuild` | B-2: tables GI and GA |
| `guestMayView(sessionID:)` (`ConnectionHandler.swift:3667`) | requires `mesh.view` and visibility | unchanged for reading; steering does not use it (T3-31) |
| `guestKeysStale` (`ConnectionHandler.swift:123`); `SyncHost.guestProjectKeysGeneration` (private, `SyncHost.swift:1177`, bumped by `requestGuestProjectKeysRefresh()`) | T3-22's stale mark and the host's key-read generation | B-2 reads both in GP5 and GR2 (M7); `SyncHost` gains a package accessor |
| `guestBroadcast(_:)`, its `approvalResolved` arm | dropped for guests ("T5 revisits") | B-2: delivered only for an approval ID this connection was sent (GB1) |
| `responderLabel()` (private) | the pinned label through `ResponderLabel.compose` | B-2: a guest's answers carry `guest ` before the label (GA6) |
| `HydrangeaServerBridgeAdapter.startChatDirect`, `.startChatAcknowledged` (`Server/HydrangeaServerBridgeAdapter.swift:260-268`, `:700-706`) | `refusesGuestSender` answers `guestStartRefusal` (lock L2) | keep refusing guests; B-3 adds three forwards |
| `HydrangeaNode.reconcileServerIfNeeded()` (`Server/HydrangeaServerLifecycle.swift`), which calls `serverDependencies.hostFactory.makeHost(...)` at line 448 and then `startHost` | builds and starts `SyncHost` | B-3: one call between the two that installs the gate |
| `SyncHost` (public actor, `SyncHost.swift:14`) | no gate | B-2: `package func installGuestStartGate(_:)` (a `package var` on a public actor cannot be set from HydrangeaNode) |
| `AppStore.startChatDirect` (`AppStore.swift:29834`) | `refusesGuestSender` answers the T3-1 refusal (lock L3) | keeps refusing guests; B-4a adds the only path that runs a guest start |
| `AppStore.createSession(...)` (`AppStore.swift:14944`, 11 call sites in `AppStore.swift`) | no taint | B-4a: derives taint from `spawnedBy`, `inheritWorktreeFrom` and the Orchestra parent; an explicit `nil` cannot clear it (M6) |
| app `SessionSummary` (`AppStore.swift:298`), wire `SessionSummary` (`HydrangeaProtocol/Sync/WireMessages.swift:934`); `AppStore.wireSummary(...)` (fileprivate, near `AppStore.swift:27339`); `NucleicSessionRow` (`Sources/NucleicProjection/NucleicSessionRow.swift`, built in `NucleicProjectionFold`); `SessionSummary(row:localHostID:)` (`AppStore+Projection.swift:1760`) | none of the three fields; the sidebar row comes from the wire summary through `NucleicSessionRow` | B-1 adds the wire fields; B-4a sets them in `wireSummary(...)`, carries them on `NucleicSessionRow`, copies them in `SessionSummary(row:localHostID:)`. The other builders of the app's `SessionSummary` (`AppStore.swift` 5023, 5025, 5980, 14278, 14655, 15266, 16932, 16970, 20299, 22025, 22115; `AppStore+Evacuation.swift:161`; `AppStore+SidebarPresentation.swift:664`, `:721`) keep the defaults: display only; taint is enforced from `Session.taint` |
| transfer: `transferDestinations(for:)` (`AppStore.swift:28740`), `transferSession(_:to:)` (`:28769`, `:28785`), `receiveTransferOffer` (`:28673`); the `ClientMsg` transfer request handled near `:28781` | no taint check | B-4a: no destination for a tainted session; both `transferSession` refuse it (M10) |
| lanes and standby: the app's `HydrangeaConvergenceHostDelegate` answers in `AppStore+ProjectConvergence.swift` (`sessionWorktree(_:)`, `mirrorWorktree(_:)`, `standbySessions()`, `standbyCandidates()`, `laneLeaseHolders(_:)`); `rebalanceCandidates()` (`AppStore+HydrangeaNode.swift:1413`); `AppStore+Evacuation.swift` | serve every session | B-4a: a tainted session is absent from every answer (nil worktree, no standby, no candidate), so the node serves no peer a lane, mirror or standby of it (M10) |
| `NucleicApprovalPolicy.requiresExplicitUserDecision` (`Sources/NucleicCore/Backend.swift:914-924`) | `toolName == AskUserQuestion.toolName \|\| PlanReview.isPlanTool(toolName)`; the daemon's policy returns `false` for everything (`HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift:27`); no plugin has a policy | GA3 refuses the portable constants (M4); B-4b's Darwin test checks the app's policy against them |
| `AskUserQuestion.toolName`, `.nucleicToolName`, `.qualifiedNucleicToolName` (`HydrangeaProtocol/AskUserQuestion.swift`); `PlanReview.isPlanTool(_:)` (`PlanReview.swift`; admits `nucleic_review_plan`, its qualified form and `ExitPlanMode.toolName`) | portable constants | GA3's list |
| `GitPublishGate`, `GitHubPublishGate` (app, `Sources/NucleicCore/`) | shell commands that publish, recognised by content (`mustBeSeenIndividually`) | shell calls are `execute` risk, which GA4 never lets a guest allow; TP6 removes Git credentials |
| `ClaudeCodeBackend` launch (`hydrangea/Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift:1095-1180`) | passes `--settings` and `--permission-mode default`, no setting-sources option; appends `run.extraArgs` (line 1171); a warm process is reused only when `extraArgs` match (line 887) | B-4b: a tainted run passes `--setting-sources user` in `RunSpec.extraArgs`, and on resume through the app's `ClaudeCodeBackend.runSpec(forResume:)` (M3); no public plugin declaration is needed (T3-30) |
| `NucleicToolEndpoint` (`Sources/NucleicCore/Runtime/NucleicToolEndpoint.swift`); the per-session bearer token in `Container/CommandInterceptor.swift` (`hookEnv`) | the container's agent can call the host's tool routes with its token | B-4b: the endpoint refuses, for a tainted session's token, every tool outside `GuestTaintProfile.allowedProductTools` (M11) |
| `ContainerSpec.Mount.readOnly` (`hydrangea/Sources/HydrangeaWorkspaces/Container/ContainerSpec.swift:12`) | exists, unused for taint | B-4b: review mode mounts the worktree read-only; the agent runs inside the container (`Claude/ClaudeCodeBackend+Nucleic.swift`), so the mount binds its file tools (M13) |
| `hydrangeaNode?.trace.configuration.enabled` (`AppStore+HydrangeaGate.swift:113`, `:213`) | node-wide trace switch | B-4b: readiness `traceUnavailable` unless it is on (M9, T3-33) |

**B. The daemon (HydrangeadCore, HydrangeadControl) and the node's client side.**

| Site | Today | T5a |
|---|---|---|
| `ControlRequest`, `ControlReply` (`HydrangeadControl/ControlEnvelope.swift`) | 28 request tags, 29 reply tags, `meshDiff` last | A-1 appends 8 request and 4 reply tags |
| `ControlErrorCode` (`ControlMessages.swift`, `// MARK: - Errors`) | `busy` last; no `hostNotConnected`, no `timedOut` | A-1 adds both after `busy` |
| `HydrangeadControlEndpoint.controlError(for:session:)` (`:860-882`) | `hostNotConnected` to `nodeUnavailable`; `unsupported` and `timedOut` both to `failed` | A-2: to `hostNotConnected` and `timedOut`; `unsupported` stays `failed` (T3-28) |
| `HydrangeadClientRegistry.defaultApprovedRights` (`:122`), `storedVersion = 2` (`:129`), `Stored.sessions` | `[.sessionsOwn, .meshDispatch]`; ownership of the daemon's own sessions only | A-2: mesh session claims (M2); TQ4's migration to version 3 |
| `HydrangeadNodeFactory.make` (`HydrangeadCore/Node/HydrangeadNodeDelegates.swift:107-109`) | builds the node's delegates with `dispatch: nil` | **not edited in T5** (T3-29); T7 sets the source delegate here; V4 edits its vault line |
| the node-event drain (`HydrangeadDaemon.swift:367-374`) | `for await _ in stream { counter.add(1) }`; no switch | unchanged; T5 reads no node event |
| `HydrangeaClientCorrelation.settleChatStarted` (`Client/HydrangeaClientCorrelation.swift:205-217`) | yields `.dispatchOutcome(.chatStarted…)` for every correlated start, with no dispatch record ID | not used: the ring of ranked starts is filled from return values (A-2) |
| `HydrangeaDispatchDelegate` (`HydrangeaNode/HydrangeaDispatchDelegate.swift:63-145`): `runDispatchedChat`, `materializeProject`, `canMaterializeProjectsNow` (defaulted), `placementFacts`, `sealProjectKeys` (defaulted), `recaptureForDispatch` (returns a non-optional `HydrangeaDispatchRecapture`), `presenceCard`, `dispatchStore`, `rebalanceCandidates`, `didRebalanceSession` | one protocol | A-3 splits it (§6 item 8) |
| parked dispatch on a daemon: `HydrangeaNodeDispatch` drains parked rows only with `castMigrationPort.queuedDispatchContexts()` (`Dispatch/HydrangeaNodeDispatch.swift:393-399`, `:439-445`); the daemon's port returns `[]` (`Client/HydrangeaClientRuntime.swift:1031`); `HydrangeaChatDispatch` needs a `ProjectDescriptor` (`HydrangeaNodeDispatch.swift:98-123`) | a parked row on a daemon would never drain | no parking in T5 (T3-29) |
| `HydrangeaNodeClientLease.startDirectChat`, `sendRemoteInput`, `respondRemoteApproval`, `sendCommand` (`Client/HydrangeaClientLease.swift`) and their internal `HydrangeaNode` forwards | generation-fenced; `startDirectChat` throws `HydrangeaRemoteRequestError` (`meshOffline`, `timedOut`, `cancelled`, `duplicateRequestID`); the send calls return `SyncClient.SendResult` (`sent`, `noSession`, `refused`) | A-3 adds package forwards in a new `HydrangeaNode+Steer.swift`; the public lease is unchanged |
| `HydrangeaNodeView`, `HydrangeaNodeViewFollows` (T4, package) | follows; `approvalRequested` and `approvalResolved` arrive on the follow's stream and are not kept | A-3 keeps a follow's pending approvals |

**C. Draft facts found wrong against the code** (the critic's table; each is corrected above and below). The daemon builds its node
delegates in `HydrangeadNodeFactory.make`, not in `HydrangeadDaemon.start()`; the drain has no switch; `recaptureForDispatch`
returns a non-optional value; `.dispatchOutcome` cannot be mapped to a dispatch ID; parked dispatch cannot drain on a daemon; no
plugin has an approval policy; `ConnectionHandler` is internal, so a `package static` on it is invisible to HydrangeaNode;
`SyncHost` is public, so a `package var` on it cannot be set from HydrangeaNode; the sidebar row is `NucleicSessionRow`; GI's
"visible" required `mesh.view`; `requestSessionTransfer` is a `ClientMsg`, not an app function. One more, found in this revision:
`guestMayView(sessionID:)` is at line 3667, not 3668.

#### 7.3.3 Frozen interfaces between parts

Everything is `package` unless marked **public**; each public item names its approval in §7.3.8. Signatures are exact. A `package`
member is declared only on a `package` or `public` type, so every module of the package that calls it can reach it.

**T5a. HydrangeadControl, `ControlMessages.swift` (A-1), public, decision ag.** In `ControlErrorCode`, after `busy`:
```swift
/// T5: the named remote host is not connected to this daemon's node (the node itself is up; `nodeUnavailable` says it is not).
public static let hostNotConnected: ControlErrorCode = "hostNotConnected"
/// T5: a request to a connected host was not answered in time; it may still have taken effect there (a start in particular).
public static let timedOut: ControlErrorCode = "timedOut"
```

**T5a. HydrangeadControl, new `ControlMeshSteering.swift` (A-1), public: tags by §6 item 9, bodies PROPOSED (TQ5).** Every
optional is omitted when nil; each struct has a public memberwise `init` with defaults for its optionals, as T4's bodies do.
```swift
public struct ControlMeshStartChatRequest: Codable, Sendable, Equatable {
    public var host: String             // device ID of the Mac
    public var project: String          // the host's local project ID, or a `repoKey` the caller's view holds for that host
    public var message: String          // 1 to 8,192 bytes
    public var model: String?; public var effort: String?; public var baseBranch: String?   // each at most 256 bytes
    public var waitSeconds: Double?     // default 60; below 1 is 1; above 120 is 120
}
public struct ControlMeshStartedChat: Codable, Sendable, Equatable { public var host: String; public var sessionID: SessionID }
public struct ControlMeshSessionInputRequest: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var text: String      // 1 to 65,536 bytes
}
/// `meshInterrupt` and `meshSessionStop` share it; both send `ClientMsg.interrupt` (there is no remote stop verb).
public struct ControlMeshInterruptRequest: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var reason: String?   // cut to 256 bytes
}
public struct ControlMeshApprovalsRequest: Codable, Sendable, Equatable { public var host: String; public var sessionID: SessionID }
public struct ControlMeshApprovals: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var approvals: [ApprovalRequest]
}
public struct ControlMeshApprovalResolveRequest: Codable, Sendable, Equatable {
    public var host: String; public var sessionID: SessionID; public var approvalID: ApprovalID
    public var decision: ControlMeshDecision
    public var reason: String?          // with `deny` only; cut to 256 bytes
}
/// Open string. Known values: "allow" (once, input unchanged), "deny", "cancelRun". Any other value is `invalidRequest`.
public struct ControlMeshDecision: ControlOpenString {
    public let rawValue: String
    public init(rawValue: String)
    public static let allow: ControlMeshDecision = "allow"
    public static let deny: ControlMeshDecision = "deny"
    public static let cancelRun: ControlMeshDecision = "cancelRun"
}
public struct ControlMeshDispatchRequest: Codable, Sendable, Equatable {
    public var project: String; public var message: String
    public var model: String?; public var effort: String?; public var baseBranch: String?
    public var hosts: [String]?         // narrows the candidates
    public var waitSeconds: Double?     // per attempt; as `ControlMeshStartChatRequest.waitSeconds`
}
public struct ControlMeshDispatch: Codable, Sendable, Equatable {
    public var dispatchID: String       // 32 lowercase hex, random per dispatch
    public var state: String            // "started" | "refused" | "timedOut"; open string
    public var host: String?            // the host started on, or the host that timed out
    public var sessionID: SessionID?
    public var tried: [String]?         // hosts that refused, in order
    public var reason: String?          // the last refusal's text (a host's or the gate's)
}
public struct ControlMeshDispatchesQuery: Codable, Sendable, Equatable { public var limit: Int? }   // default 64, at most 256
public struct ControlMeshDispatches: Codable, Sendable, Equatable {
    public var dispatches: [ControlMeshDispatch]; public var truncated: Bool?
}
```
`ControlEnvelope.swift` (A-1), appended after `meshDiff` in both enums, their `tags`, both `tag` switches and the four `Codable`
switches. Requests: `meshStartChat(ControlMeshStartChatRequest)`, `meshSessionInput(ControlMeshSessionInputRequest)`,
`meshInterrupt(ControlMeshInterruptRequest)`, `meshSessionStop(ControlMeshInterruptRequest)`,
`meshApprovals(ControlMeshApprovalsRequest)`, `meshApprovalResolve(ControlMeshApprovalResolveRequest)`,
`meshDispatch(ControlMeshDispatchRequest)`, and `meshDispatches` (bodiless) with `meshDispatchesQuery(ControlMeshDispatchesQuery)`
under the same tag (T1's two-case pattern). New replies: `meshStartChat(ControlMeshStartedChat)`,
`meshApprovals(ControlMeshApprovals)`, `meshDispatch(ControlMeshDispatch)`, `meshDispatches(ControlMeshDispatches)`. Existing
replies are reused where the meaning is the local verb's (rule T3-31, S-c): `meshSessionInput` answers `inputAccepted`,
`meshSessionStop` answers `sessionStopped(ControlSessionStopped(stopped: true))`, `meshApprovalResolve` answers
`approvalResolved(ControlApprovalResolved(outcome:))` (`resolved` when sent; `alreadyResolved` when the follow no longer holds the
approval), and `meshInterrupt` answers `done`. "Accepted", "stopped" and `resolved` mean the message was handed to the host's live
connection (`SyncClient.SendResult.sent`); the host's first-decision-wins rule can still discard an answer, which a later
`meshApprovals` read shows. After T5a: 36 request and 33 reply tags.

**T5a. HydrangeaNode, `HydrangeaDispatchDelegate.swift` (A-3), public, §6 item 8.**
```swift
/// The half of dispatch a node needs to SEND work.
public protocol HydrangeaDispatchSourceDelegate: Sendable {
    // placementFacts(...), sealProjectKeys(for:to:acquisitionRequestID:), recaptureForDispatch(_:), dispatchStore { get }
}
public extension HydrangeaDispatchSourceDelegate { /* sealProjectKeys' existing default, moved */ }
/// The half a node needs to TAKE work.
public protocol HydrangeaDispatchRunnerDelegate: Sendable {
    // runDispatchedChat(...), materializeProject(...), canMaterializeProjectsNow(), presenceCard(), rebalanceCandidates(),
    // didRebalanceSession(...)
}
public extension HydrangeaDispatchRunnerDelegate { /* canMaterializeProjectsNow's existing default, moved */ }
/// Both halves; its meaning is unchanged, so the app's conformance compiles unchanged.
public protocol HydrangeaDispatchDelegate: HydrangeaDispatchSourceDelegate, HydrangeaDispatchRunnerDelegate {}
// HydrangeaNodeConfiguration.Delegates: a new stored `public var dispatchSource: (any HydrangeaDispatchSourceDelegate)? = nil`,
// in neither init (set after construction, like `workspaceLeases`). The node's source reads take `dispatch ?? dispatchSource`;
// its runner reads take `dispatch` only. A `.full` profile still requires `dispatch`. No production code sets `dispatchSource`
// in T5 (T3-29); T7 sets it in `HydrangeadNodeFactory.make`.
```
Each requirement moves with its exact current signature and doc comment; nothing else changes.

**T5a. HydrangeaNode, new `HydrangeaNode+Steer.swift` (A-3; used by A-2, later by gateway G4 and G5).**
```swift
package enum HydrangeaSteerError: Error, Sendable, Equatable {
    /// No connection to the host: `SendResult.noSession`, `HydrangeaRemoteRequestError.meshOffline`, or the host absent from
    /// the committed client's peers.
    case hostNotConnected(String)
    /// The host answered `WireChatStarted.error`; the text is the host's (or its gate's).
    case refused(String)
    /// `SendResult.refused`: the message could not be encoded; retrying the same message cannot succeed.
    case notEncodable
    /// `HydrangeaRemoteRequestError.timedOut`: no answer to a start in time; the start may have happened.
    case timedOut
    /// No committed client generation (`HydrangeaRemoteRequestError.cancelled` and `duplicateRequestID` included).
    case unavailable
}
extension HydrangeaNode {
    package func steerStartDirectChat(
        _ request: StartChatRequest, on hostID: String, timeout: Duration
    ) async throws(HydrangeaSteerError) -> SessionID
    package func steerSendInput(_ input: AgentInput, to sessionID: SessionID, on hostID: String) async throws(HydrangeaSteerError)
    package func steerInterrupt(_ sessionID: SessionID, on hostID: String, reason: String?) async throws(HydrangeaSteerError)
    package func steerRespondApproval(
        _ id: ApprovalID, _ decision: Decision, on hostID: String
    ) async throws(HydrangeaSteerError)
    /// Hosts for `project` (a `repoKey` on a guest's view, else a host-local project ID), best first: the hosts whose current
    /// dashboard lists it (`connected`, `sessionListReceived` and `dashboardReceived`), narrowed by `hosts`, ranked by
    /// `MeshDispatchScorer.rank` over the folded runner cards with the facts of a node that holds nothing; a host without a card
    /// comes after every host with one, in device-ID order. Nothing is parked.
    package func steerRankDispatchTargets(project: String, hosts: Set<String>?) async -> [String]
}
```
`steerStartDirectChat` sends the request it is given. A `WireChatStarted` with `error` maps to `.refused(error)`, one with neither
`sessionID` nor `error` to `.refused("no session")`. Every forward checks the committed client generation as
`HydrangeaNodeClientLease` does.

**T5a. HydrangeaNode, `View/HydrangeaNodeView.swift`, `View/HydrangeaNodeViewFollows.swift` (A-3).**
```swift
// HydrangeaNodeView:
/// The session's pending approvals as its follow holds them (primed from the subscription's snapshot, kept current from
/// `approvalRequested` and `approvalResolved`, oldest first). Same pre-checks as `transcript`; opens a follow for `holder` if
/// none exists and counts as a one-shot read.
package func approvals(
    _ id: SessionID, on hostID: String, holder: HydrangeaNodeViewHolder, scope: HydrangeaNodeViewScope
) async throws(HydrangeaNodeViewError) -> [ApprovalRequest]
// HydrangeaNodeViewLimits: `package static let maxPendingApprovals = 64` (per follow; past it the oldest is dropped).
```

**T5a. HydrangeadCore, `Clients/HydrangeadClientRegistry.swift` (A-2).**
```swift
// Stored gains an optional (a version-2 file has none; synthesized decoding needs it optional):
var meshSessions: [HydrangeadMeshSessionClaim]? = nil
struct HydrangeadMeshSessionClaim: Codable, Sendable, Equatable {
    var host: String; var sessionID: String; var clientID: String; var claimedAt: Date
}
static let maxMeshSessionClaims = 4_096          // the oldest `claimedAt` is dropped first
func meshOwner(host: String, session: SessionID) -> String?
func claimMesh(host: String, session: SessionID, by clientID: String)
// Under TQ4 (a), storedVersion becomes 3 and `migrate(_:)` gains the version-3 step: drop `mesh.dispatch` from a record whose
// rights equal the version-2 default set (`sessions.own`, `mesh.dispatch`) and whose decider is neither `legacy` nor
// `bootstrap`, one log line each (J20). Under TQ4 (b) the version stays 2 and only the claims are added.
```

**T5a. HydrangeadCore, new `Control/HydrangeadMeshSteering.swift` (A-2).**
```swift
actor HydrangeadMeshSteering {
    init(node: HydrangeaNode, view: HydrangeaNodeView)
    static let ringCapacity = 256                 // ranked starts kept, newest last
    func record(_ dispatch: ControlMeshDispatch, clientID: String)
    /// `clientID` nil: every client's entries (a caller holding `sessions.all` or `operator`).
    func dispatches(clientID: String?, limit: Int) -> (entries: [ControlMeshDispatch], truncated: Bool)
}
// HydrangeadDaemon (A-2): `var meshSteering: HydrangeadMeshSteering?`, built in `start()` right after the mesh view and set to
// nil in `stop()`. The endpoint's new arms reach it as T4's arms reach the view.
```

**T5b. HydrangeaProtocol (B-1), public.**
```swift
// Sync/GuestGrant.swift (G-W12; D15 named the value):
/// T5: the guest needs no Mac-signed approval for dispatch (and, from G7, lending). Opens nothing; scope floor `view`.
public static let confirmExempt = DeviceGrant(rawValue: "confirm.exempt")   // appended to `known`, last

// New Gateway/GatewayStartPermit.swift (G-W12):
public struct GatewayStartPermit: Sendable, Codable, Equatable {
    public let permitID: String; public let gatewayDeviceID: String; public let connectorID: String
    public let requestID: String; public let answerDigest: Data; public let destinationDeviceID: String
    public let action: String; public let project: String; public let taskText: String; public let mode: String
    public let baseBranch: String; public let model: String; public let effort: String
    public let workspaceClass: String; public let maxDurationSeconds: UInt64; public let image: String
    public let issuedBy: String; public let issuedAtMilliseconds: UInt64; public let notAfter: UInt64
    public let signature: Data
    public init(permitID: String, gatewayDeviceID: String, connectorID: String, requestID: String, answerDigest: Data,
                destinationDeviceID: String, action: String, project: String, taskText: String, mode: String,
                baseBranch: String, model: String, effort: String, workspaceClass: String, maxDurationSeconds: UInt64,
                image: String, issuedBy: String, issuedAtMilliseconds: UInt64, notAfter: UInt64, signature: Data)
}
public struct GatewayStartProof: Sendable, Codable, Equatable {
    public let kind: String            // "card" | "mandate"; any other value refused `proofMalformed`
    public let permit: GatewayStartPermit?
    public let mandateStep: UInt64?
    public let mode: String?
    public init(kind: String, permit: GatewayStartPermit? = nil, mandateStep: UInt64? = nil, mode: String? = nil)
}
// package, same file: `static let domain = "hydrangea-gateway-start-permit-v1"`; `func canonicalBytes() throws -> Data` (§6.1's
// canonical CBOR over every field but `signature`); `func verify(signingPublicKey: Data) -> Bool` (Ed25519 over the domain, one
// NUL byte and the canonical bytes, fail closed as `GuestGrant.verify`); the caps of the constants table, checked on decode and
// by `canonicalBytes()`.

// Sync/Dashboard.swift, StartChatRequest (G-W12): `public let gatewayProof: GatewayStartProof?`, wire key `gatewayProof`, in
// `CodingKeys`, `decodeIfPresent`, `encodeIfPresent`, and a last memberwise-init parameter `gatewayProof: GatewayStartProof? = nil`.

// Sync/WireMessages.swift, SessionSummary:
public let startedByDeviceID: String?                 // §6 item 6
public let startedByClient: SessionStartedByClient?   // G-W1
public let tainted: Bool?                             // G-W2; encoded only when true
// three last memberwise-init parameters, each defaulted nil; `CodingKeys`; `decodeIfPresent`; `encodeIfPresent`.
/// G-W1: display only; taint never reads it.
public struct SessionStartedByClient: Sendable, Codable, Equatable, Hashable {
    public let connectorID: String; public let label: String
    public init(connectorID: String, label: String)
}
```
`GatewayStartProof` has no `mandate` field until G6 adds it as an additive optional key (rule T3-34; the type `GatewayMandate`
does not exist). A proof of kind `mandate` is refused `mandateUnsupported` whatever else it holds.

**T5b. HydrangeaMesh, `SyncHostBridge.swift` (B-1), public, PROPOSED (TQ3).**
```swift
/// T5: review (read-only worktree) or change. A start with no stated mode runs in review.
public enum GuestStartMode: String, Sendable, Codable, Equatable { case review, change }
/// T5: why a host cannot run a tainted session now. A closed set: `init(rawValue:)` maps any other value to `unavailable`, so
/// nothing the host computes reaches the guest or a log as free text.
public struct GuestStartReadinessReason: RawRepresentable, Sendable, Equatable, Hashable {
    public let rawValue: String
    public init(rawValue: String)
    public static let unknownProject, unsandboxedProject, sharedContainer, containerServiceOff, egressAllowlistUnavailable,
        tokenProxyUnavailable, traceUnavailable, backendNotAllowed, unavailable: GuestStartReadinessReason
}
public enum GuestStartReadiness: Sendable, Equatable { case ready; case unavailable(GuestStartReadinessReason) }
/// T5: what the gate admitted. Only the package can build one, so an embedder cannot call `startGuestChat` with an invented
/// admission (M8).
public struct GuestStartAdmission: Sendable, Equatable {
    public let guestDeviceID: String
    public let guestLabel: String              // the pinned label (T5-9)
    public let mode: GuestStartMode
    public let permitID: String?               // nil for an exempt start without a proof
    public let connectorID: String?            // the permit's; display and audit only
    public let issuedBy: String?               // the permit's signer
    package init(guestDeviceID: String, guestLabel: String, mode: GuestStartMode,
                 permitID: String?, connectorID: String?, issuedBy: String?)
}
/// T5: a refused proof, for the host's notice (M5). Sent at most once per guest per hour per host.
public struct GuestStartRefusedNotice: Sendable, Equatable {
    public let guestDeviceID: String
    public let guestLabel: String              // for the notice only; never logged
    public let reason: String                  // a `GuestStartRefusal.code`, e.g. "proofMissing"; never a value
    public let at: Date
    package init(guestDeviceID: String, guestLabel: String, reason: String, at: Date)
}
// in `public protocol SyncHostBridge`, with defaults in its `public extension`:
func guestStartReadiness(projectID: ProjectID, mode: GuestStartMode, model: String?) async -> GuestStartReadiness
    // default: .unavailable(.unavailable)
func startGuestChat(_ request: StartChatRequest, requestID: String, admission: GuestStartAdmission) async -> WireChatStarted
    // default: WireChatStarted(requestID: requestID, error: "guest start refused: hostDoesNotRunGuestStarts")
func guestStartRefused(_ notice: GuestStartRefusedNotice) async
    // default: nothing
```
There is no `package` alternative: the implementer is `AppStore`, in the root package, which is another Swift package. TQ3 (b) is
the alternative with fewer declarations.

**T5b. HydrangeaMesh, new `GuestStartGate.swift` (B-2; built by B-3).**
```swift
package enum GuestStartRefusal: Sendable, Equatable {
    // T5's own (prefix "guest start refused: "):
    case verbNotOpen, notGranted, gateUnavailable, projectNotGranted, projectKeysStale
    case taintUnavailable(GuestStartReadinessReason), guestStartLimit, grantChanged
    // G-W12's (prefix "gateway proof refused: "):
    case proofMissing, proofMalformed, mandateUnsupported, proofSignerNotMember, proofSignature, proofOtherGateway
    case proofOtherDestination, proofMismatch(String), proofExpired, proofUsed, proofLimit
    /// "<prefix><code>[ <detail>]"; a detail is a field name or a readiness reason, never a value.
    package var wireText: String { get }
    /// The code alone ("proofMismatch"), for logs and the notice.
    package var code: String { get }
    /// Whether the first such refusal per guest per hour raises the host's notice: every G-W12 case but `proofLimit` and
    /// `mandateUnsupported`.
    package var raisesNotice: Bool { get }
}
package actor GuestStartSpentStore {
    package init(fileURL: URL, clock: @escaping @Sendable () -> UInt64 /* ms since 1970 */)
    /// Reads and prunes. An unreadable or undecodable file is moved aside to `<name>.unreadable-<ms>` and the store starts
    /// empty with its floor at now + `GuestStartGate.maxSpanMilliseconds` + `GuestStartGate.clockSkewMilliseconds` (J8), which
    /// refuses every permit issued before the reset; it throws only when that move or the first write fails (S-f).
    package func load() throws
    package var pruningFloor: UInt64 { get }
    package enum MarkResult: Sendable, Equatable { case marked, used, expired, full, unwritable }
    /// One serialised call: reads the clock, answers `expired` when now > notAfter + skew or notAfter <= floor, `used` when
    /// either key is marked, `full` at capacity; otherwise writes both marks with an atomic replace and answers `marked`.
    package func checkAndMark(permitID: String, gatewayDeviceID: String, requestID: String, notAfter: UInt64) -> MarkResult
}
/// Per-guest start limits (TQ9). One per host.
package actor GuestStartLimiter {
    package init(clock: @escaping @Sendable () -> UInt64)
    package struct Reservation: Sendable, Hashable { package let id: UInt64 }
    /// nil when `running` + reservations in flight >= `maxRunningPerGuest`, or when starts in the last hour (reservations
    /// included) >= `maxStartsPerHourPerGuest`. Counts are in memory; a restart starts them at zero.
    package func reserve(guestDeviceID: String, running: Int) -> Reservation?
    /// A started reservation stays counted for the hour; a failed one is dropped.
    package func settle(_ reservation: Reservation, started: Bool)
}
package struct GuestStartGate: Sendable {
    package static let maxSpanMilliseconds: UInt64 = 900_000
    package static let clockSkewMilliseconds: UInt64 = 120_000
    package init(spent: GuestStartSpentStore, limiter: GuestStartLimiter, selfDeviceID: String,
                 selfSigningPublicKey: Data, clock: @escaping @Sendable () -> UInt64)
    package let spent: GuestStartSpentStore
    package let limiter: GuestStartLimiter
    package let selfDeviceID: String
    package let selfSigningPublicKey: Data
    package let clock: @Sendable () -> UInt64
}
// SyncHost (B-2):
package func installGuestStartGate(_ gate: GuestStartGate?)      // nil: every guest start refused `gateUnavailable`
package var guestStartGate: GuestStartGate? { get }
package var guestProjectKeysChangeGeneration: UInt64 { get }      // reads the private `guestProjectKeysGeneration`
```
The steps (tables GP to GR) run in `ConnectionHandler`, in one new private function `handleGuestStart(_:verb:)`, over these types;
nothing outside B-2 calls them.

**T5b. HydrangeaNode (B-3).** In `HydrangeaServerBridgeAdapter`: `guestStartReadiness`, `startGuestChat` and `guestStartRefused`
forward to the host bridge unchanged; its `startChatDirect` and `startChatAcknowledged` keep refusing guests. New
`HydrangeaNode+GuestStart.swift`: `func installGuestStartGate(on host: SyncHost) async`, which builds the spent store at
`<persistenceRoot>/hydrangea/gateway-permits-spent.json`, calls `load()`, builds the limiter and the gate from the node's identity
(device ID and signing public key) and calls `host.installGuestStartGate(_:)`; when `load()` throws it installs nil and logs J8.
Called in `reconcileServerIfNeeded()` between `makeHost(...)` and `startHost(...)`.

**T5b. App, internal to `NucleicCore` (B-4a and B-4b meet here).**
```swift
// New Sources/NucleicCore/GuestTaint.swift (B-4a):
struct GuestTaint: Codable, Sendable, Equatable {
    var startedByDeviceID: String; var guestLabel: String; var mode: GuestStartMode
    var permitID: String?; var connectorID: String?; var inheritedFrom: SessionID?
}
/// What readiness reads from the app, gathered by B-4a in `AppStore+GuestStart.swift`.
struct GuestTaintEnvironment: Sendable {
    var containerServiceRunning: Bool
    var tokenProxyAuthenticated: Bool         // E1's per-container proxy secret is in use for new containers
    var egressAllowlistAvailable: Bool        // false until E4 (a constant in T5b)
    var traceRecording: Bool                  // `hydrangeaNode?.trace.configuration.enabled == true`
    var defaultModel: String                  // this Mac's default model, resolved
    var backendForModel: @Sendable (String) -> String   // the backend ID of a model
}
// Session.swift (B-4a): `var taint: GuestTaint?` (persisted; absent decodes nil).

// New Sources/NucleicCore/GuestTaintProfile.swift (B-4b):
enum GuestTaintProfile {
    static func readiness(project: Project?, mode: GuestStartMode, model: String?, environment: GuestTaintEnvironment)
        -> GuestStartReadiness
    static func branchName(for taint: GuestTaint, slug: String) -> String   // "ext/<connectorID or guest ID, first 8>/<slug>"
    static let allowedProductTools: Set<String>
    /// Path components under which a guest-answerable prompt may not write (TP4b).
    static let agentConfigurationPaths: [String] = [".claude", ".mcp.json", ".git", ".nucleic", ".codex", ".grok"]
    /// The risk a tainted session publishes for a prompt: `destructive` for a write whose target path does not resolve inside
    /// `worktree` or resolves under one of `agentConfigurationPaths`, and for any write in review mode; else `risk`.
    static func publishedRisk(_ risk: Risk, toolName: String, input: JSONValue, worktree: String, mode: GuestStartMode) -> Risk
    /// Added to a tainted run's `RunSpec.extraArgs`.
    static let launchArguments: [String] = ["--setting-sources", "user"]
}
// AppStore (B-4a, in AppStore+GuestStart.swift): the three bridge methods, and the test hook
//   func startGuestChat(_ request: StartChatRequest, requestID: String, taint: GuestTaint) async -> WireChatStarted
// which the public bridge method calls after mapping the admission; B-4a's Darwin tests call it with `@testable import`
// (`HydrangeaTestSupport` is not a library product, so the app's tests cannot build an admission).
// AppStore.swift (B-4a): `var guestStartNotices: [String: GuestStartRefusedNotice] = [:]` (the latest per guest device ID; in
// memory, observed), read by B-5.
```

**Existing and unchanged, used by every part.** `GuestGrant.holds(_:)`, `.covers(project:)`, `.coversAllProjects`, `.verify`,
`GuestProjectKey`, `PairedDevice.isGuest`, `.grant`, `.scope`, `MeshMember.signingPublicKey`, `GuestServingPolicy.logRefused`,
`SyncHostBridge.pendingApprovals(for:)`, `.sessionSummaries()`, `.guestProjectKeys()`, `.resolveOwnedApproval(_:_:by:)`,
`OrchestrationMode.isOrchestra`, `MeshDispatchScorer.rank`, `HydrangeadClientRegistry.beginLongPoll(on:)`, `endLongPoll(on:)`,
`SessionStatus.isTerminal`.

**Constants.**

| Name | Value | Part |
|---|---|---|
| `GatewayStartPermit.maxCanonicalBytes` | 16 KiB | B-1 |
| `GatewayStartProof.maxWireBytes` | 20 KiB; a larger proof is refused `proofMalformed` before any signature work | B-1 |
| `GatewayStartPermit.maxTaskTextBytes` | 8,192 | B-1 |
| permit field caps | `gatewayDeviceID`, `destinationDeviceID`, `issuedBy` 1 to 128 B; `project` 0 to 256 B; `baseBranch`, `model`, `effort`, `image` 0 to 256 B; `permitID`, `connectorID` 32 lowercase hex; `requestID` a UUID; `answerDigest` 32 B; `signature` 64 B | B-1 |
| `GuestStartGate.maxSpanMilliseconds` | 900,000 (15 min) | B-2 |
| `GuestStartGate.clockSkewMilliseconds` | 120,000 | B-2 |
| `GuestStartSpentStore.capacity` | 4,096 marks | B-2 |
| spent mark retention | `notAfter` + 15 min + 120 s | B-2 |
| `GuestStartLimiter.maxRunningPerGuest` | 4 tainted sessions whose status is not `isTerminal` (TQ9) | B-2 |
| `GuestStartLimiter.maxStartsPerHourPerGuest` | 30 (TQ9) | B-2 |
| `GuestSteeringPolicy.maxGuestInputBytes` | 65,536 (UTF-8, all text parts) | B-2 |
| `GuestSteeringPolicy.maxInterruptReasonBytes` | 256 | B-2 |
| remembered approval IDs per guest connection | 256, oldest dropped | B-2 |
| sessions scanned per guest approval lookup | 64 | B-2 |
| guest notice rate | the first refused proof per guest per hour, per host | B-2 |
| `HydrangeaNodeViewLimits.maxPendingApprovals` | 64 per follow | A-3 |
| `meshStartChat` wait | default 60 s, at least 1 s, at most 120 s | A-2 |
| `meshDispatch` attempts | at most 3 hosts | A-2 |
| control text caps | `message` 8,192 B; `text` 65,536 B; `reason` cut to 256 B; `project`, `model`, `effort`, `baseBranch` 256 B | A-2 |
| `HydrangeadMeshSteering.ringCapacity` | 256 | A-2 |
| `meshDispatches` page | default 64, at most 256 | A-2 |
| `HydrangeadClientRegistry.maxMeshSessionClaims` | 4,096 | A-2 |

#### 7.3.4 Rules

**Table DS: the daemon's steering verbs (A-2), in order for every request.** Rights are read fresh per request
(`HydrangeadClientRegistry.context(of:)`), as T4's arms do.

| Row | Check | Reads, and waits | Answer when refused | Line |
|---|---|---|---|---|
| DS1 | the client holds `mesh.dispatch` (`Self.require(.meshDispatch, client, for:)`) | registry; no wait | `clientNotApproved` | J17 |
| DS2 | the caps of the constants table; a decision other than the three | the request | `invalidRequest` | none |
| DS3 | steering verbs (input, interrupt, stop, approvals, approval answers): `meshOwner(host:session:)` is this client, or the client holds `sessions.all` or `operator` (T3-31, M2) | registry | `unknownSession` (not disclosed) | none |
| DS4 | the session is in the view's scope and in the host's current list (`HydrangeaNodeView.session(_:on:scope:)`) | view; no wait | `unknownSession`; a host not connected `hostNotConnected` | none |
| DS5 | `meshStartChat` and `meshDispatch`: `project` maps to a project on the host's current dashboard (by `repoKey`, else local `id`) | view | `invalidRequest` "no such project on that host" | none |
| DS6 | the forward (`steer*`); `meshStartChat` and each `meshDispatch` attempt hold a long-poll slot for the wait | **wait**: the host; after it, DS1 is read again before the answer | as mapped below | J18, J19 |

The request built for `meshStartChat` and `meshDispatch`, every argument spelled out: `projectID` from DS5, `message`, `model`,
`effort`, `baseBranch` (empty is nil), `useWorktree: true`, `auto: false` (S-i), `ship: false`, `attachments: []`, `requestID` a
fresh UUID per attempt, `hydrangeaOriginDeviceID: nil`, `startOnRequestingDevice: false`, `intelligence: nil`, `purpose: nil`,
`worktreeMode: nil`, `sshOverCloudflared: nil`, `materializedCheckout: nil`, `gatewayProof: nil` (control verbs never carry a
proof, T5-4). On success the client claims `(host, sessionID)` (`claimMesh`). A start that timed out has no session ID to claim;
that session is steerable only with `sessions.all` or `operator`.

`meshDispatch` tries up to 3 hosts from `steerRankDispatchTargets`, in order (rule T3-29). It moves to the next host only after a
host's definite refusal (`.refused` with the host's text, or `.hostNotConnected`). It stops at `.timedOut` (state `timedOut`, that
host named: a second start could run the work twice), at a gate refusal (text beginning `gateway proof refused: ` or `guest start
refused: `, which concerns the guest, not the host), and at `.notEncodable`. Each outcome is recorded in the ring with the client's
ID; `meshDispatches` lists the caller's own entries, or every entry for `sessions.all` or `operator`.

Error mapping (rule T3-28): `HydrangeaSteerError.hostNotConnected` and `HydrangeaNodeViewError.hostNotConnected` to
`hostNotConnected`; `.timedOut` (both) to `timedOut`; `.refused(text)` and `.notEncodable` to `invalidRequest` with the text;
`HydrangeaNodeViewError.outOfScope` to `unknownSession`; `.unsupported` to `failed` with its message; `.busy` to `busy`; a daemon whose
node or view is not running (`.unavailable`, `requireNode()` failing) to `nodeUnavailable`. T4's five mesh commands answer the same
mapping from T5a on.

**Table GP: the start gate's pre-steps (B-2; first, in this order, for every guest `startChat` and `startChatDirect`).**

| Row | Check | Reads before, the wait, reads after | Refusal (`wireText`) | Line |
|---|---|---|---|---|
| GP1 | the verb is `startChatDirect`; a `startChat` (mesh dispatch, which may park) is refused for every guest (T5-1) | the message | with a proof: `gateway proof refused: proofMismatch action` (G-W12 step 7); without: `guest start refused: verbNotOpen` | J3 or J4 |
| GP2 | the welcomed pin is a guest at scope `control` or above whose grant holds `mesh.dispatch` | connection state (`peerGrant`, welcomed revision); no wait | `guest start refused: notGranted` | J4 |
| GP3 | `requestID` present | the message | the existing `malformed` error | none |
| GP4 | `host.guestStartGate` is installed | host state | `guest start refused: gateUnavailable` | J4 |
| GP5 | the connection is not stale; then the request's `projectID` maps, through a fresh `bridge.guestProjectKeys()`, to a key the grant covers | before: `guestKeysStale`, and `host.guestProjectKeysChangeGeneration` kept as *g0*; **wait W1** (`guestProjectKeys()`); after: `closed`, `guestKeysStale` | `guest start refused: projectKeysStale`; `guest start refused: projectNotGranted` (the same text for an unknown project) | J4 |
| GP6 | every "refused" row of G-W12's guest rule table (gateway plan §6.8a, 'The request the Mac runs') | the message | `gateway proof refused: proofMismatch <field>` (G-W12's answer for a refused field on a start, M14) | J3 |

**Tables GS, GR, GL: G-W12's verification steps in its approved wording, with T5's insertions** (after GP; the first failure ends
it; nothing starts). A guest whose grant holds `confirm.exempt` and whose start carries no proof skips GS2 to GS10 (it still passes
GS9's build, GR1, GL1 and GR2) and runs in review mode.

| Row | G-W12 step | Check | Reads before, the wait, reads after | Refusal | Line |
|---|---|---|---|---|---|
| GS1 | 1, is a proof required | the welcomed grant holds `confirm.exempt`, or a `gatewayProof` is present; a present proof is always verified | connection state | `proofMissing` | J3, notice |
| GS2 | 2, shape | within caps; `kind` is `card` with a `permit`, or `mandate` | the message | `proofMalformed`; `mandateUnsupported` for `mandate` | J3 |
| GS3 | 3, signer | `issuedBy` is this Mac, or a pin in this Mac's own paired-device store with member trust, kind `mac`, scope approve or higher, not tombstoned, never a roster push in flight | **wait W2** (the committed server's store); after: `closed` | `proofSignerNotMember` | J3 |
| GS4 | 4, signature | Ed25519 over the domain, one NUL and the canonical bytes, against that pin's `signingPublicKey` (or this Mac's own key) | CPU only | `proofSignature` | J3 |
| GS5 | 5, gateway | `gatewayDeviceID` equals the authenticated peer | connection state | `proofOtherGateway` | J3 |
| GS6 | 6, destination | `destinationDeviceID` equals this Mac | gate state | `proofOtherDestination` | J3 |
| GS7 | 7, action | `action` is `dispatch` and the verb `startChatDirect` | the message | `proofMismatch action` | J3 |
| GS8 | 8, time | span at most 15 min (else `proofMalformed`); `issuedAtMilliseconds` at most 120 s ahead; now at most `notAfter` + 120 s; `notAfter` above the floor | the clock; **wait W3** (`spent.pruningFloor`); after: `closed`. An early check: GS10 checks time and floor again inside the store | `proofExpired` (J5 with both times), `proofMalformed` | J3, J5 |
| GS9 | 9, content | `message` equals `taskText` byte for byte; GP5's key equals `project`; `baseBranch`, `model`, `effort` equal (empty equals nil); `mode` is `review` or `change`; an Orchestra effort refused; then the request is **built** with every initialiser argument spelled out, from the permit and G-W12's fixed values (for an exempt start, from the guest's values after GP) | GP5's keys (no new read) | `proofMismatch <field>` | J3 |
| GR1 | *(T5)* readiness | this host can run a tainted session for this project, mode and model | **wait W4** (`bridge.guestStartReadiness(projectID:mode:model:)`); after: `closed` | `guest start refused: taintUnavailable <reason>` | J4 |
| GL1 | *(T5, TQ9)* limits | the guest's running tainted sessions plus reservations under 4; starts in the last hour under 30 | **wait W5** (`bridge.sessionSummaries()`: summaries with `startedByDeviceID` equal to the guest, `tainted` true, status not `isTerminal`); **wait W6** (`limiter.reserve`); after: `closed` | `guest start refused: guestStartLimit` | J4 |
| GS10 | 10, single use | `spent.checkAndMark` for `permitID` and (`gatewayDeviceID`, `requestID`), the clock and floor re-read inside the call (M7); the marks are on disk before the start. Skipped for an exempt start without a proof | **wait W7** (the store actor and its atomic replace); after: `closed` | `proofUsed` (`used`); `proofExpired` (`expired`); `proofLimit` (`full`); `guest start refused: gateUnavailable` (`unwritable`, J8) | J3, J6 |
| GR2 | *(T5)* still granted, keys unchanged | directly before W9: the pin re-read from the store is the same guest at the welcomed grant revision, holding `mesh.dispatch` (and `confirm.exempt` if GS1 relied on it); `closed` false; `guestKeysStale` false; `host.guestProjectKeysChangeGeneration` equals *g0* (T3-22, M7). A refusal here has spent the permit, the safe direction G-W12 accepts | **wait W8** (the store); after it nothing waits before W9 | `guest start refused: grantChanged`; `guest start refused: projectKeysStale` | J4 |
| GS11 | 11, start | `bridge.startGuestChat(built, requestID:, admission:)` with a package-built admission; the app re-checks readiness, applies table TP and records `permitID` | **wait W9** (the host bridge) | the host's `WireChatStarted.error`, as returned | J1 or J2 |

After W9 the limiter reservation is settled (`started` when the reply carries a `sessionID`) and the connection adds the session ID
to its set of sessions this guest started (GB2). Every refusal answers `chatStarted(WireChatStarted(requestID:, error: wireText))`, is
counted by `GuestServingPolicy.logRefused`, releases any reservation, and leaves the connection and the guest's other sessions alone.
A refusal whose `raisesNotice` is true calls `bridge.guestStartRefused(_:)` when it is the first for that guest in the last hour on
this host (J12). GR1 and GL1 sit before GS10 so that an unready or saturated Mac does not spend the user's approval; GR2 sits after
it so that a revocation or key change landing anywhere in W1 to W7 is caught.

**Table GI: a guest's input, interrupt and stop (B-2; `sendInput`, `interrupt`; rule T3-31).**

| Row | Rule | Reads | Answer when refused | Line |
|---|---|---|---|---|
| GI1 | the welcomed grant holds `mesh.dispatch` (no `mesh.view` needed) | connection state | `error(.unknownSession)` | J9 |
| GI2 | the session's summary has `startedByDeviceID` equal to this guest and `tainted` true | a fresh `bridge.sessionSummaries()` lookup by ID | `error(.unknownSession)` (not disclosed) | J9 |
| GI3 | the session's project maps to a key the grant covers, and the connection is not stale | `cachedGuestProjectKeys()`, `guestKeysStale` | `error(.unknownSession)` | J9 |
| GI4 | the input holds only `.text` parts (no `.attachment`, no `.context`) | the message | `error(.unauthorized, "guest input is text only")` | J9 |
| GI5 | the first text part, after leading whitespace, does not begin with `/` (T5-6) | the message | `error(.unauthorized, "guest input may not begin with /")` | J9 |
| GI6 | the text is at most 65,536 bytes | the message | `error(.unauthorized, "guest input is over 64 KiB")` | J9 |
| GI7 | an interrupt's reason is cut to 256 bytes; after the lookup's wait, the connection is still open and GI1 still holds | the message, connection state | `error(.unknownSession)` | J9 |

**Table GA: a guest's approval answers (B-2; `approvalRespond`; D19, WQ8 (b)).**

| Row | Rule | Answer when refused | Line |
|---|---|---|---|
| GA1 | the decision is `allow(updatedInput: nil)`, `deny` or `cancelRun`; `allowAlways` and an edited input are refused | `error(.unauthorized, "decision not available to guests")` | J11 |
| GA2 | GI1 holds, and the approval is pending in a session that passes GI2 and GI3 (`sessionSummaries()` filtered, then `pendingApprovals(for:)` per session, at most 64 sessions) | `error(.alreadyResolved, "approval already resolved")`: an ID outside its sessions is not disclosed, and a card's ID is never pending in a guest-started session | J11 |
| GA3 | the `toolName` is none of `AskUserQuestion.toolName`, `.nucleicToolName`, `.qualifiedNucleicToolName`, and `PlanReview.isPlanTool(_:)` is false (`GuestSteeringPolicy.ownerOnlyTools`, M4); G4 adds the reserved card tools | `error(.unauthorized, "only the owner answers this prompt")` | J11 |
| GA4 | an allow needs risk `readOnly` or `write`; `deny` and `cancelRun` are accepted at any risk. The risk is the one the app published, which TP4b raises to `destructive` for a write outside the worktree, into agent configuration, or in review mode (M3) | `error(.unauthorized, "only the owner answers this prompt")` | J11 |
| GA5 | after the lookup's waits, the connection is still open and GI1 still holds | `error(.unknownSession)` | J11 |
| GA6 | forwarded through `resolveOwnedApproval` with the responder label `guest <pinned label>` | as the member path answers | J10 |

**Table GB: what a guest receives (B-2).**

| Row | Rule |
|---|---|
| GB1 | `approvalResolved` reaches a guest only for an approval ID this connection was sent in an `approvalRequested` (256 remembered) |
| GB2 | the connection keeps the set of sessions this guest started (added at GS11, rebuilt from each summary list it reads); nothing else reads it in T5 |
| GB3 | everything else is T3's tables A to E and T4's rules, unchanged: transcripts, snapshots and subscriptions need `mesh.view` (T3-31); `settings` and `intelligenceCatalog` stay closed (T5-7) |

**Table TP: the tainted profile on the Mac (B-4a, B-4b; D3, G-W2, gateway plan L4).** Applied by `AppStore.startGuestChat`,
persisted on the session (`Session.taint`), and applied again wherever a controller is created or re-created.

| Row | Rule | Part | If not met |
|---|---|---|---|
| TP1 | record `startedByDeviceID`, `startedByClient` (`connectorID` the permit's, `label` the pinned label; nil for an exempt start, S-h), `tainted`, `permitID`, the mode | B-4a | |
| TP2 | the project is sandboxed with per-session containers (`ProjectSandbox.enabled`, `perSessionContainers`); a project on the shared primary container refuses (T5-10) | B-4b | readiness `unsandboxedProject`, `sharedContainer`, `containerServiceOff` |
| TP3 | tools: no `host_exec`, no macOS or Linux VM tools, no vault tools, no knowledge-graph writes, no Obsidian, no host-bridged user MCP servers; product tools from `GuestTaintProfile.allowedProductTools` only, in the session's tool set (`SessionController`) and at the host's tool endpoint for the session's token (`NucleicToolEndpoint`, M11) | B-4b | |
| TP4 | never Auto; nothing above `readOnly` auto-allowed; no remembered "allow always" answers it (`ApprovalCoordinator`); host exec never auto-approved | B-4b | |
| TP4b | a prompt's published risk is `GuestTaintProfile.publishedRisk(...)`: a write outside the worktree, under `agentConfigurationPaths`, or in review mode is `destructive` (M3) | B-4b | |
| TP5 | Claude backend only (until E2 and E3); an empty `model` is resolved to this Mac's default first (M13) | B-4b | readiness `backendNotAllowed` |
| TP6 | the agent's login only through the token proxy with E1's per-container secret; no GitHub token, no Managed Git credential, no `gh` login in the container | B-4b | readiness `tokenProxyUnavailable` |
| TP7 | egress allowlist mode (E4) | B-4b | readiness `egressAllowlistUnavailable`, always, until E4 changes this row |
| TP8 | branch `GuestTaintProfile.branchName`; `autoShip` false, `shipBranch` nil; no automatic integration | B-4a | |
| TP9 | review mode: the worktree mounted read-only (`ContainerSpec.Mount.readOnly`) in the session's container, where the agent runs, and write tools denied; the mode cannot change (`setSession*` stay member-only) | B-4b | if the container is not the spawn path, readiness `containerServiceOff` |
| TP10 | `createSession` taints a child of a tainted session (`spawnedBy`, `inheritWorktreeFrom`, an Orchestra parent) with the same starter and mode, whatever the caller passes (M6) | B-4a | |
| TP11 | never moved or mirrored: no transfer destination; both `transferSession` refuse; absent from rebalancing, standby, evacuation and lane answers (`sessionWorktree(_:)` and `mirrorWorktree(_:)` nil), so no peer on any build receives it (M10) | B-4a | |
| TP12 | node-wide trace recording on (`trace.configuration.enabled`; T3-33, M9) | B-4b | readiness `traceUnavailable` |
| TP13 | on revoking a guest (`revokeDevice(_:)`, and a pin gone in `nodePairedDevicesChanged(_:)`), its running sessions are interrupted cooperatively and left for the owner (TQ6 (a)) | B-4a | |
| TP14 | project and local agent settings not loaded: `GuestTaintProfile.launchArguments` in `RunSpec.extraArgs` on start, and in the resumed run that `ClaudeCodeBackend.runSpec(forResume:)` builds from a Nucleic run extension key on the `ResumeSpec` (M3, T3-30) | B-4b | |

**The three locks (D13, D15: no build accepts an unrestricted guest start).** A guest start runs only when all three pass. **L1**:
the gate in `ConnectionHandler` (B-2) replaces T3's refusal; without an installed gate it refuses `gateUnavailable`. **L2**: the
adapter forwards a guest start only through `startGuestChat`, whose `GuestStartAdmission` only the hydrangea package can build; its
`startChatDirect` and `startChatAcknowledged` keep refusing guests. **L3**: only `AppStore.startGuestChat` (B-4a) runs a guest start,
always through table TP; `AppStore.startChatDirect` keeps refusing guests, and the bridge's default `startGuestChat` refuses. T5b
lands as **one commit** (B-1 to B-5): B-2 without B-3 has no installed gate, so L1 refuses; B-3 without B-4a reaches the bridge
default, which refuses; B-4a without B-2 is never called. Readiness (TP6, TP7, TP12) then keeps every start refused until E1, E4 and
trace are in place. No admission tickets (S-a): the chain from the gate to the app is in process and L2's `package` initialiser stops
a forged admission. T5a touches none of the three locks. A Linux end-to-end test proves the path; a unit test proves each lock
refuses alone.

#### 7.3.5 The parts

A part owns only the regions listed; no line belongs to two parts. Tests drive production paths: real `SyncHost` and
`ConnectionHandler` over `MemoryChannel`, real nodes over loopback TCP on Linux, a real `HydrangeadControlEndpoint` over its socket.
Every wait in a test is a latch the test releases or a deadline on a predicate, never a fixed delay (S-l). **One writer of
`Sources/NucleicCore/AppStore.swift`: B-4a.** Gates every part keeps: purity (`tools/hydrangea-purity/check.py`; no product names in
the package, new files clear of `DESIGN_STEMS`), convergence, ABI 545 of 545 (no `protocol-abi` vector changes; a test asserts the
existing `startChat` and `startChatDirect` vectors stay byte-identical).

| Part | Wave | Days | Files (region) |
|---|---|---|---|
| A-1 Control surface | T5a | 1.25 | `HydrangeadControl/ControlMessages.swift` (the two codes); `HydrangeadControl/ControlMeshSteering.swift` (new); `HydrangeadControl/ControlEnvelope.swift` (appended cases, tags, switches); `HydrangeadControl/ControlClient.swift` (one new extension at the end); `Sources/hydrangead/ControlCommand.swift` (help text, `mesh` verbs); `HydrangeadCore/Control/HydrangeadMeshWords.swift` (new words); `Tests/HydrangeadControlTests/ControlFixtureVectors.swift` (appended vectors, the regenerated welcome); `fixtures/hydrangead-control/v1/` (new files, `reply/welcome`, README) |
| A-2 Daemon | T5a | 2 | `HydrangeadCore/Control/HydrangeadControlEndpoint.swift` (new arms before `.unknown`; `controlError(for:session:)`); `HydrangeadCore/Control/HydrangeadMeshSteering.swift` (new); `HydrangeadCore/HydrangeadDaemon.swift` (`meshSteering` and its two lines); `HydrangeadCore/Clients/HydrangeadClientRegistry.swift` (claims; TQ4); the tests below |
| A-3 Node | T5a | 2 | `HydrangeaNode/HydrangeaDispatchDelegate.swift`; `HydrangeaNodeConfiguration.swift` (`Delegates.dispatchSource`); `Dispatch/HydrangeaNodeDispatch.swift` (source reads); `Dispatch/HydrangeaNodePresence.swift`, `Dispatch/HydrangeaNodeRebalance.swift` (runner reads); `HydrangeaNode.swift` (the `.full` check, its source and runner reads); `HydrangeaNode+Steer.swift` (new); `View/HydrangeaNodeView.swift` (`approvals`, the limit); `View/HydrangeaNodeViewFollows.swift` (pending approvals per follow); `Tests/HydrangeaNodeTests/HydrangeaNodeTestSupport.swift` (`NodeTestPeerClientRuntime`: scripted start, input and approval results) |
| B-1 Protocol and corpus | T5b | 2 | `HydrangeaProtocol/Sync/GuestGrant.swift` (`confirmExempt`, `known`); `HydrangeaProtocol/Gateway/GatewayStartPermit.swift` (new); `HydrangeaProtocol/Sync/Dashboard.swift` (`StartChatRequest`); `HydrangeaProtocol/Sync/WireMessages.swift` (`SessionSummary`, new `SessionStartedByClient` beside it); `HydrangeaMesh/SyncHostBridge.swift` (three requirements, defaults, five types); `fixtures/gateway-start-permit/v1/` (new); `fixtures/guest-grant/v1/` (new `confirm-grant.*` only) |
| B-2 Mesh gate | T5b | 3.5 | `HydrangeaMesh/GuestStartGate.swift` (new); `HydrangeaMesh/GuestSteeringPolicy.swift` (new: tables GI, GA, GB, `ownerOnlyTools`, caps); `HydrangeaMesh/ConnectionHandler.swift` (the `.startChat`, `.startChatDirect`, `.approvalRespond`, `.sendInput`, `.interrupt` arms of `guestVerdict(for:)`; `handleGuestStart`; the `.approvalRequested` and `.approvalResolved` arms of `guestBroadcast`; `responderLabel()` for a guest; the per-connection approval and started-session sets); `HydrangeaMesh/SyncHost.swift` (`installGuestStartGate`, `guestStartGate`, `guestProjectKeysChangeGeneration`, the notice rate table); `HydrangeaMesh/GuestServingPolicy.swift` (J helpers); `HydrangeaTestSupport/SyncTestSupport.swift` (the fake bridge: a `startGuestChat` recorder, scripted readiness behind a latch, scripted `pendingApprovals`, summaries with the new fields, a notice recorder) |
| B-3 Node wiring | T5b | 1.25 | `HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift` (the three forwards); `HydrangeaNode/HydrangeaNode+GuestStart.swift` (new); `HydrangeaNode/Server/HydrangeaServerLifecycle.swift` (one call in `reconcileServerIfNeeded()`); the tests below |
| B-4a App session model | T5b | 3.25 | `Sources/NucleicCore/AppStore.swift` (only writer: the app `SessionSummary`'s three fields; `createSession`'s derivation; `wireSummary(...)`; `transferDestinations(for:)`, both `transferSession`, `receiveTransferOffer`; `revokeDevice(_:)`; `guestStartNotices`); `AppStore+GuestStart.swift` (new); `GuestTaint.swift` (new); `Session.swift` (`taint`); `AppStore+Projection.swift` (`SessionSummary(row:localHostID:)`); `Sources/NucleicProjection/NucleicSessionRow.swift` (three fields from the wire summary); `AppStore+Evacuation.swift`; `AppStore+HydrangeaNode.swift` (`rebalanceCandidates()`, `nodePairedDevicesChanged(_:)`); `AppStore+ProjectConvergence.swift` (lane and standby answers) |
| B-4b App launch profile | T5b | 3.25 | `GuestTaintProfile.swift` (new); `SessionController.swift` (tool set, approval mode, published risk, `extraArgs` of a tainted run); `ApprovalCoordinator.swift` (never auto, no remembered allow); `Runtime/NucleicProductTools.swift` (the allowlist); `Runtime/NucleicToolEndpoint.swift`, `Container/CommandInterceptor.swift` (token filtering); `Container/` (the read-only worktree mount); `Claude/ClaudeCodeBackend+Nucleic.swift` (`runSpec(forResume:)`, the run extension key); `hydrangea/Plugins/HydrangeaPluginClaude/` (in scope by rule T3-30; edited only if step 1 finds that `RunSpec.extraArgs` does not reach the CLI on some spawn path; no public declaration) |
| B-5 App UI | T5b | 1 | `Sources/NucleicApp/GuestGrantEditor.swift` ("Does not need my approval"); `Sources/NucleicApp/RootView.swift` (`SessionRow` only); `Sources/NucleicApp/RemoteAccessView.swift` (`GuestsGroupView` only) |

**Must not touch, every part:** `MessageEnvelope.swift`, `PeerTypes.swift`, `MeshRosterMerge.swift`, `SyncClient.swift`,
`WorkspaceLeaseMessages.swift`, every `protocol-abi` fixture, every existing fixture file except `reply/welcome` and the control
corpus README, the vault modules, `HydrangeadSessionController.swift`, `HydrangeadCore/Node/HydrangeadNodeDelegates.swift`,
`DisplayContentBounding.swift`, `Client/HydrangeaClientLease.swift`, the iOS app, every plugin outside B-4b's scope. The A-parts
touch no `HydrangeaMesh` file and no app file; the B-parts touch no `HydrangeadCore` or `HydrangeadControl` file.

**A-1.** Order: the codes; the bodies and the envelope; the vectors; the client methods; the CLI. Fixtures, generated with
`HYDRANGEA_UPDATE_HYDRANGEAD_CONTROL_FIXTURES=1` (rule T3-32): 8 request vectors (`meshDispatches` in its body form, as T4's query
forms), 4 reply vectors (`meshStartChat`, `meshApprovals`, `meshDispatch`, `meshDispatches`), `reply/error-host-not-connected` and
`reply/error-timed-out`: 14 vectors, 28 files with their `.json` twins. `reply/welcome` is regenerated (its verbs end with the eight
T5 tags); every other existing vector stays byte-identical. The README gains a T5 section (the tags, the reused reply bodies, the
error mapping of T3-28, the default-rights change) and its counts (36 request and 33 reply tags, two extra error vectors), and its
T4 error bullet is corrected for the new mapping. Tests: `ControlFixtureTests` with the new file set; `ControlEnvelopeTests`
round-trips each body with and without its optionals; a bodiless `meshDispatches` decodes as `.meshDispatches` and one with a body
as `.meshDispatchesQuery`; `ControlMeshDecision` decodes an unknown value.

**A-2.** Order: the registry claims and TQ4 migration; the error mapping (T4's commands included); `HydrangeadMeshSteering`; the
arms. Tests: `Tests/HydrangeadCoreTests/HydrangeadMeshSteeringTests.swift` (new; the harness of `HydrangeadMultiClientTests`):
pending and right-less clients get `clientNotApproved` on all eight verbs; a client holding `mesh.view` only is refused; client B
gets `unknownSession` steering client A's session and a session never claimed, and a `sessions.all` client is served; a legacy
client of the daemon's uid is served; a decision outside the three and a message over 8,192 bytes are `invalidRequest`; with TQ4 (a)
a version-2 file with a record approved without rights loses `mesh.dispatch` once and J20 is written once; a start whose host never
answers gives `timedOut` within the wait (a scripted host behind a latch); claims survive a registry reload; the ring holds 256 and
`meshDispatches` lists only the caller's entries. `Tests/HydrangeadCoreTests/HydrangeadMeshErrorCodeTests.swift` (new): T4's
`meshTranscript` against a disconnected host answers `hostNotConnected`, a follow whose host never sends a snapshot answers
`timedOut`, an unsupported host answers `failed`, a stopped daemon `nodeUnavailable`.
`Tests/HydrangeaNodeTests/Linux/LinuxDaemonSteeringEndToEndTests.swift` (new, Linux only, through T4's dependency of
`HydrangeaNodeTests` on the daemon targets): a member `hydrangead` starts, steers, answers a read approval and stops a session on a
`GuestTrustEndpoint` Mac; a guest `hydrangead` gets T3's refusal from a Mac without T5b; a `meshDispatch` moves to the second Mac
after a definite refusal and stops after a timeout; T4's commands answer the two new codes.

**A-3.** Order: the split (moved requirements, defaults, composition, `dispatchSource`); the node's reads; `HydrangeaNode+Steer.swift`;
the view's approvals; the test double. Tests (new, in `Tests/HydrangeaNodeTests/`): `HydrangeaDispatchSplitTests.swift` (a test
source-only delegate ranks the Macs' cards and parks; the node publishes no runner card; an inbound `startChat` still answers "This
host can't accept mesh dispatches."; a full delegate behaves as before); `HydrangeaNodeSteerTests.swift` (each forward against
`NodeTestPeerClientRuntime`; each `SendResult` and `HydrangeaRemoteRequestError` mapping; a retired generation answers
`unavailable`; the ranking puts hosts with cards first and skips a host whose dashboard lacks the project);
`HydrangeaNodeViewApprovalsTests.swift` (primed from the snapshot, added and removed by updates, capped at 64, `outOfScope` with
nothing sent for a session not in the host's list).

**B-1.** Corpus `fixtures/gateway-start-permit/v1/`, generated once with `HYDRANGEA_UPDATE_GATEWAY_START_PERMIT_FIXTURES=1` and
never regenerated (its README says so, as `guest-grant/v1`'s does): `signer-public-key.hex` (a fixed test key whose seed lives only
in the test file); `permit-dispatch.canonical.hex`, `.signature.hex`, `.json`, `.cbor.hex`; the tamper cases `changed-task-text`,
`changed-project`, `changed-mode`, `changed-model`, `changed-destination`, `other-gateway`, `changed-action`, `extended-not-after`,
`long-span`, `changed-issuer`, `truncated-signature`, each with the verdict `rejected`; `start-with-proof.json` and `.cbor.hex`; and
**`verdicts-start.json`**, one row per GP, GS, GR and GL row (the input and the expected `wireText`). G6 and G7 add their own verdict
files and never edit this one (S-k). Not written in T5: `permit-lease.*`, `offer-with-proof.*`. `guest-grant/v1` gains
`confirm-grant.*`; its existing files stay byte-identical. Tests (new, in `Tests/HydrangeaProtocolTests/`):
`GatewayStartPermitTests.swift` (caps on decode and in `canonicalBytes`, the fixed key set, an unknown `kind` and a `mandate` kind),
`GatewayStartPermitFixtureTests.swift`, `StartChatRequestGuestKeyCoverageTests.swift` (encodes a value with every property set and
fails when the key set differs from G-W12's table; the existing start vectors byte-identical),
`SessionSummaryGuestFieldsCodingTests.swift` (absent when nil, `tainted` only when true, an old frame decodes nil),
`DeviceGrantConfirmExemptTests.swift` (scope floor `view`; a decoder without the value keeps it unknown); in
`Tests/HydrangeaMeshTests/`, `GuestStartReadinessReasonTests.swift` (an unknown raw value becomes `unavailable`).

**B-2.** Order: the refusals and their text; the spent store (load, recovery, prune, floor, full, atomic replace, the clock inside
the mark); the limiter; `handleGuestStart` over the rows in order with the reads named; the `ConnectionHandler` arms; tables GI, GA,
GB; the notice rate; the J helpers. Tests (new, in `Tests/HydrangeaMeshTests/`): `GuestStartGateTests.swift` (every
`verdicts-start.json` row through a real `ConnectionHandler` over `MemoryChannel`; GR2 with a revocation, and with a key-generation
bump, injected while readiness is held on a latch; GP5 refused while stale; an exempt start reaches the bridge in review with no
permit; a permit in change mode reaches it with `.change`; the built request ignores every "ignored" field; GL1 at the fifth running
session and at the 31st start in an hour; a refused proof calls `guestStartRefused` once per guest per hour);
`GuestStartSpentStoreTests.swift` (marks on disk before `checkAndMark` returns, and after a reload; two concurrent starts with one
permit give one start; two permits with one `requestID` give one start; `expired` when the clock passes `notAfter` + skew between GS8
and GS10; a permit at or below the floor after the clock steps back; full; an unreadable file is moved aside and the floor raised);
`GuestSteeringTests.swift` (GI1 to GI7, GA1 to GA6, GB1, GB2; a dispatch-only guest steers its own session; a card-shaped approval ID
refused; the responder label; a `destructive` write refused); `GuestStartSignerTests.swift` (refused: a pin whose kind gossip tried
to make `mac`, a Mac below approve scope, a tombstoned Mac, a `cloud` member, a phone, a guest; accepted: a Mac introduced by
another member Mac, and this Mac itself); a log test that no J line contains the task text, an input text, a model or branch name,
a label or signature bytes (a sentinel string in each).

**B-3.** Tests: `Tests/HydrangeaNodeTests/GuestStartWiringTests.swift` (new: the gate is installed before the host starts; an
unreadable store installs a gate with the raised floor; `startChatDirect` from a guest is still refused by the adapter). **Linux
end-to-end** (compile only on Linux; the `GuestTrustEndpoint` fixture and `beginJoin` from `LinuxGuestTrustEndToEndTests.swift`):
- `Tests/HydrangeaNodeTests/Linux/LinuxGuestStartEndToEndTests.swift`: (1) an exempt guest starts a chat; the fake bridge records
  review mode and no permit; the summary the guest then lists carries `startedByDeviceID` and `tainted`; (2) an owing guest without
  a proof is refused `proofMissing`; (3) a permit signed by the Mac's own key is accepted once; again it is `proofUsed`, also after
  the Mac node restarts from the same root; (4) the guest types into its session and is refused on another; a `readOnly` approval it
  answers is forwarded and a `network` one refused; (5) a revocation while readiness is held on a latch, released after the
  revocation lands, refuses `grantChanged`.
- `Tests/HydrangeaNodeTests/Linux/LinuxGuestStartThreeNodeTests.swift`: Macs A and B and a guest. A permit signed by A naming B is
  accepted on B and refused on A (`proofOtherDestination`); two permits with one `requestID`, signed by A and by B, give one start on
  B; after B adopts A's revocation, A's permit is refused on B (`proofSignerNotMember`).
- One case added to A-2's `LinuxDaemonSteeringEndToEndTests.swift`: with T5b, the guest daemon gets `gateway proof refused:
  proofMissing`, and, holding `confirm.exempt`, a started session.

**B-4a.** Order: (1) confirm the lane, standby and transfer sites of TP11 in `AppStore+ProjectConvergence.swift`,
`AppStore+HydrangeaNode.swift`, `AppStore+Evacuation.swift` and `AppStore.swift`, and report before writing any site the node serves
without asking the app (the supervisor resizes); (2) `Session.taint` and its persistence; (3) `startGuestChat`, readiness and the
notice store; (4) `createSession`'s derivation; (5) summaries and rows; (6) TP11; (7) the revoke interrupt. Tests (Darwin, new, in
`Tests/NucleicCoreTests/`): `AppStoreGuestStartTests.swift` (through the test hook: a tainted session with every TP1 field;
`startChatDirect` from a guest still refused; each readiness reason refuses; the notice store keeps the latest per guest);
`GuestTaintPersistenceTests.swift` (taint survives a store reload and a controller re-creation; every `createSession` call site with
a tainted parent yields a tainted child, an explicit nil included; a tainted session has no transfer destination, standby, rebalance
candidate, evacuation entry or lane worktree); `GuestRevokeInterruptTests.swift`.

**B-4b.** Order: (1) confirm in `SessionController`, `Container/`, `NucleicToolEndpoint` and the Claude spawn path that a tainted
run spawns in its container, that `RunSpec.extraArgs` reaches the CLI on start, on resume and on the warm-process path, that the CLI
version in the image accepts `--setting-sources`, and that the endpoint can tell a session's token; report any that fails before
writing; (2) `GuestTaintProfile`; (3) the tool set and the endpoint filter; (4) approvals (never auto, published risk); (5) the
read-only mount; (6) launch arguments; (7) readiness. Tests (Darwin, new): `GuestTaintProfileTests.swift` (no host or VM tools, never
Auto, no remembered allow, Claude only after resolving an empty model, an `ext/` branch, review mode read-only, `traceUnavailable`
with trace off, every reason of TP2 to TP7); `GuestTaintRiskTests.swift` (a write to `.claude/settings.local.json`, to `.git/config`,
outside the worktree, and any write in review mode is published `destructive`; a write inside the worktree in change mode stays
`write`); `GuestTaintEndpointTests.swift` (a direct call with a tainted session's token to a tool outside the allowlist is refused,
M11); a test that the app's `NucleicApprovalPolicy.requiresExplicitUserDecision` is true only for names GA3 refuses (M4); a test that
a tainted run's arguments, and its resumed run's, carry `--setting-sources user`.

**B-5.** "Does not need my approval", unticked, with one line saying the guest's dispatches then need no approval on a Mac; a stale
editor still refuses to save (T3-20); "Started by guest <label>" and a "Tainted" badge on `SessionRow`, for this Mac's sessions and a
remote Mac's (the word "guest" keeps a self-declared label from passing for a Mac's name, S-m); the Guests group shows the latest
notice per guest from `guestStartNotices`. Tests: the editor signs `confirm.exempt` only when ticked; a grant without it shows
unticked.

#### 7.3.6 Ordering, integration, and files shared with other waves

**Order with other waves (rule T3-35).** (1) Vault companion item E1 (about 2 eng-days, being broken down), first, by the owner's
decision j of 2026-11-11; (2) **T5a**; (3) vault wave V4 (the daemon as a vault host), which adds control tags in the same files;
(4) **T5b**, after V4, and after E4 if the owner keeps TQ2's default. T5 is written against the tree at `23ee276d8`.

*Status, 2026-11-15 (owner, decision ai):* the order is 'E1, T5a, V4, then T5b'. E1 is 5.5 eng-days at its breakdown (the vault plan's
§4.1.12), not about 2, and is being built now. The vault plan's proxy-secret wave and E4 are built before T5b, so T5b can open when
it lands; their exact place between V4 and T5b is the supervisor's to place. The vault plan's §4.1.11 says what E1 touches and
delivers, and it supersedes the statements about E1 in this section: **E1 does not touch `AppStore.swift` and does not deliver the
proxy secret**. (1) E1 freezes the predicate `ContainerServiceSettings.claudeContainerLoginProxied` and lands with legacy admission
(§4.1.11 item 1). (2) Required admission on the container listener, `GuestTaintEnvironment.tokenProxyAuthenticated` and readiness
reason `tokenProxyUnavailable` rest on the proxy-secret wave, not on E1 (§4.1.11 item 2). E1 touches neither `HydrangeadDaemon.swift`
nor `HydrangeadSessionPlacement.swift`, so wherever §7.3 writes 'E1' for the token proxy's inbound authentication or the per-container
secret (§7.3.1, TQ2, rule TP6, `tokenProxyAuthenticated` in §7.3.3), read 'the proxy-secret wave'; wherever it writes 'E1, E4 and
trace' as the conditions that keep T5b closed, read 'E1, the proxy-secret wave, E4 and trace'.

**T5a's integration.** A-1, A-2 and A-3 are written in parallel; build A-3, A-1, A-2, each building before the next; macOS `make
test`; then Linux, the whole package in a scratch container, `LinuxDaemonSteeringEndToEndTests` five times. Gates: convergence, ABI
545 of 545, purity. Three review rounds are counted in the size.

**T5b's integration.** B-1 to B-5 are written in parallel after T5a and V4 have landed; build B-1, B-2, B-3 (macOS, then Linux with
the two new suites five times each), then B-4a, B-4b and B-5 on macOS (`make test`, the app suite, the iOS scheme builds unchanged).
B-1 to B-5 land together as **one commit** (§7.3.4, the three locks).

**Files shared with other waves.**

| File | Region T5 writes | Other waves' regions | Re-read before |
|---|---|---|---|
| `HydrangeadControl/ControlEnvelope.swift` | T5a: cases after `meshDiff` | V4: vault cases after T5a's | V4's dispatch |
| `HydrangeadControl/ControlMessages.swift` | T5a: two codes after `busy` | V4: none (its bodies are in a new file) | — |
| `HydrangeadControl/ControlClient.swift`, `Sources/hydrangead/ControlCommand.swift`, `HydrangeadCore/Control/HydrangeadMeshWords.swift` | T5a: one extension; the `mesh` verbs | V4: vault verbs | V4's dispatch |
| `HydrangeadCore/Control/HydrangeadControlEndpoint.swift` | T5a: arms before `.unknown`; `controlError` | V4: vault arms, a check in `.approvalResolve` | V4's dispatch |
| `HydrangeadCore/HydrangeadDaemon.swift` | T5a: `meshSteering` and two lines | E1: none (vault plan §4.1.11; *corrected 2026-11-15*); V4: the vault host in `start()`, `stop()`, `releaseClientLease`, `controlStatus()` | T5a's dispatch (after E1), V4's dispatch |
| `HydrangeadCore/Node/HydrangeadNodeDelegates.swift` | **none in T5** | V4: the `HydrangeadVaultDelegate` line; T7: the source delegate | T7's breakdown |
| `Tests/HydrangeadControlTests/ControlFixtureVectors.swift`; `fixtures/hydrangead-control/v1/` (README, `reply/welcome`) | T5a: vectors, welcome, README section | V4: vectors, welcome regenerated again (T3-32), README section | V4's dispatch |
| `Tests/HydrangeaNodeTests/Linux/LinuxDaemonSteeringEndToEndTests.swift` | T5a creates it; T5b adds one case | — | T5b's dispatch |
| `Sources/NucleicCore/AppStore.swift`, `SessionController.swift`, `Project.swift`, `Claude/ClaudeCodeBackend+Nucleic.swift`, `hydrangea/Plugins/HydrangeaPluginClaude/` | T5b: B-4a's and B-4b's regions | E1 (vault plan §4.1.11; *corrected 2026-11-15*): `ClaudeTokenProxy.swift`, `ClaudeModelProxy.swift`, `SessionController.swift`, `Project.swift`, `ClaudeCodeBackend+Nucleic.swift`, `ApprovalServerRegistry.swift`, not `AppStore.swift`, and no proxy secret; the proxy-secret wave: required mode in the same plugin and registry files; E4: egress | T5b's dispatch: B-4b reads E1's as-built API for the predicate `claudeContainerLoginProxied` and the proxy-secret wave's for `tokenProxyAuthenticated` |
| `HydrangeaMesh/ConnectionHandler.swift`, `HydrangeaMesh/SyncHost.swift` | T5b: B-2's regions | V4: none planned | T5b's dispatch |

Before T5b's parts are dispatched, the supervisor re-reads every file of the last four rows at the tip after V4 (and E4) and checks
§7.3.3 against it; a difference is a revision of this section, not an integration decision.

#### 7.3.7 Log lines (the J series)

`<g8>`, `<s8>`, `<p8>`, `<m8>`, `<h8>`, `<a8>`, `<d8>`, `<c8>` are the first eight characters of a guest, session, permit, Mac,
host, approval, dispatch or client ID. Every other token is from a closed set named in the line. **Never logged:** task text, input
text, approval input, labels (a guest's or a client's), project names, model, effort or branch names, signatures, key material; a
project appears only as an 8-character prefix of its key. Mac lines go to `mesh-lifecycle` through `GuestServingPolicy`; app lines
to `meshDiag`; daemon lines to standard error with `hydrangead: control:`, `hydrangead: dispatch:` or `hydrangead: clients:`. The J
series continues the plan's G (T3) and V (T4) series; no plan uses a J number for anything else.

- J1 `mesh: guest <g8> start accepted permit <p8> from <m8> mode <review|change> session <s8>`
- J2 `mesh: guest <g8> start accepted without proof (exempt) mode review session <s8>`
- J3 `mesh: guest <g8> start refused proof <code>[ <field>]` (rate-limited as `logRefused`)
- J4 `mesh: guest <g8> start refused <code>[ <field or readiness reason>]` (rows GP, GR, GL; rate-limited the same way)
- J5 `mesh: guest <g8> proof expired: notAfter <ms> issuedAt <ms> now <ms>`
- J6 `mesh: gateway permits spent store full (<n>)`
- J7 `mesh: gateway permits spent store loaded: <n> mark(s), <k> pruned, floor <ms>` (once at server start)
- J8 `mesh: gateway permits spent store unreadable: moved aside, floor raised to <ms>`, or `...: unusable (<move|write> failed); guest starts refused`
- J9 `mesh: guest <g8> input to <s8> refused: <text only|slash|over 64 KiB|not its session>` (rate-limited)
- J10 `mesh: guest <g8> answered approval <a8> on <s8>: <allow|deny|cancel> (<risk>)`
- J11 `mesh: guest <g8> approval <a8> refused: <decision|not pending|owner only|closed>` (rate-limited)
- J12 `mesh: guest <g8> refused-proof notice raised (<code>)`, at most once per guest per hour
- J13 (app) `taint: session <s8> started by guest <g8> (<permit p8|exempt>) mode <review|change>`
- J14 (app) `taint: guest start refused on this Mac: <readiness reason>`
- J15 (app) `taint: <s8> inherits taint from <s8> (<fork|orchestra|continuation>)`
- J16 (app) `taint: <s8> prompt <a8> published destructive: <outside worktree|agent configuration|review mode>`
- J17 (daemon) T4's V10 for the new verbs: `hydrangead: control: client <c8> uses <verb>` and `... refused <verb>: needs mesh.dispatch`
- J18 (daemon) `hydrangead: control: client <c8> started <s8> on <h8> (project <k8>)`, `<k8>` the first eight characters of the project's key or local ID
- J19 (daemon) `hydrangead: dispatch: <d8> to <h8>: <started <s8>|refused|timed out|gate refused>` (one per attempt)
- J20 (daemon, TQ4) `hydrangead: clients: client <c8> was approved with the former default rights: mesh.dispatch dropped (grant it by name with hydrangead clients approve <client> --rights ...)`
- J21 (app, TQ6) `taint: guest <g8> revoked: interrupted <n> session(s) it started`

A soak with no guest shows none of J1 to J16 or J21; any one that appears is examined.

#### 7.3.8 Wire, control-protocol and public surface

| Item | Declarations | Covered by |
|---|---|---|
| `DeviceGrant.confirmExempt`, in `known` | one static | G-W12 (D15 chose the value) |
| `GatewayStartPermit`, `GatewayStartProof` (without `mandate`), their stored properties and initialisers | two types | G-W12; the narrower shape is rule T3-34 (G6 adds `mandate` as an additive key) |
| `StartChatRequest.gatewayProof` | property, init parameter, wire key | G-W12 |
| refusal text `gateway proof refused: <code>[ <field>]` in `WireChatStarted.error` | existing string field | G-W12 |
| corpus `gateway-start-permit/v1` (the start half, `verdicts-start.json`); `guest-grant/v1` gains `confirm-grant.*` | fixtures | G-W12 |
| `SessionSummary.startedByDeviceID` | property, init parameter | §6 item 6 |
| `SessionSummary.startedByClient`, `SessionStartedByClient` | property, type | G-W1 |
| `SessionSummary.tainted` and table TP | property, behaviour | G-W2 (D3) |
| `HydrangeaDispatchSourceDelegate`, `HydrangeaDispatchRunnerDelegate`, `HydrangeaDispatchDelegate` as their composition, `Delegates.dispatchSource` | two protocols, one changed, one property | §6 item 8 |
| control tags `meshStartChat`, `meshSessionInput`, `meshInterrupt`, `meshSessionStop`, `meshApprovals`, `meshApprovalResolve`, `meshDispatch`, `meshDispatches`; a request vector each; reply vectors for the four new reply tags; the other four reuse `inputAccepted`, `done`, `sessionStopped`, `approvalResolved`, whose vectors exist; `reply/welcome` regenerated | eight tags | §6 item 9; the reuse is rule T3-31, the welcome rule T3-32 |
| `ControlErrorCode.hostNotConnected`, `.timedOut`, a vector each | two codes | decision ag (§6 item 19); mapping T3-28 |
| **PROPOSED (TQ5):** the public bodies in `ControlMeshSteering.swift`, the open string `ControlMeshDecision` included | 12 types | not covered: item 9 approved the tags, and T4's bodies were approved separately (decision ad). No `package` alternative: control bodies are the public API of `HydrangeadControl` |
| **PROPOSED (TQ3):** three defaulted `SyncHostBridge` requirements (`guestStartReadiness`, `startGuestChat`, `guestStartRefused`) and five public types (`GuestStartMode`, `GuestStartReadinessReason`, `GuestStartReadiness`, `GuestStartAdmission` and `GuestStartRefusedNotice`, the last two with `package` initialisers) | three requirements, five types | not covered. No `package` alternative (the app is another Swift package); TQ3 (b) is the alternative with fewer declarations |
| **PROPOSED (TQ10):** refusal text `guest start refused: <code>[ <detail>]` for T5's own checks, in `WireChatStarted.error` | existing string field | not covered: G-W12 names only its own prefix. Alternative: T3's text for every T5-own refusal |
| the setting-sources launch option | none | the app passes it through the existing `RunSpec.extraArgs` (T3-30); no question |

No capability bit (G-W12 (c): the check ships with the only thing it guards); no `protocol-abi` vector; no new `ClientMsg` or
`HostMsg`. Everything else is `package`: the permit's canonical bytes and verification, the gate, the refusals, the spent store, the
limiter, the steering policy, the node forwards, the view's approvals, the registry claims, the log helpers.

#### 7.3.9 Security analysis (as an attacker)

| Attacker | Tries to | Rule that answers it | Test that proves it |
|---|---|---|---|
| A compromised gateway that owes proofs | start without the user's approval; change task, project, branch, model, effort or mode; add Auto, shipping, attachments, Orchestra, forwarding or an Intelligence stop; present a permit signed by a phone, guest, runner, low-scope or unpinned Mac | GP6, GS1 to GS11, the signer rule GS3 | `GuestStartGateTests`, `GuestStartSignerTests`, Linux e2e (2), (3) |
| the same | replay a permit on another Mac, after a restart, after the clock steps back; use two permits for one card | GS6; GS10 with two keys, the clock and floor inside the store | `GuestStartSpentStoreTests`, Linux e2e (3), the three-node test |
| the same | steer or approve someone else's session; answer a plan review, question, card, or an `execute`, `network` or `destructive` prompt; "allow always"; edit the input; type `/model`; attach files | GI1 to GI7, GA1 to GA6, GB1 | `GuestSteeringTests`, Linux e2e (4) |
| the same, after an approval | have the agent ask to edit `.claude/settings.local.json` (or `.git/config`) and allow it, so later prompts become silent allows | TP4b (published `destructive`, which GA4 refuses); TP14 (project and local settings not loaded) | `GuestTaintRiskTests`, the launch-argument test |
| the same, with `confirm.exempt` | start unlimited per-session containers | GL1 (4 running, 30 per hour, per Mac) | `GuestStartGateTests` |
| the same | flood refused starts | J3 and J4 rate-limited; the notice once per guest per hour | `GuestStartGateTests` (line and notice counts) |
| the same | land a start in a project that just left its key set | GP5 refuses while stale; GR2 refuses when the key generation moved | `GuestStartGateTests` |
| A guest revoked mid-start | land the start after the revocation | GR2 re-reads the pin directly before W9 | Linux e2e (5) |
| A hostile local program on a member daemon | type into, interrupt or answer approvals in the owner's sessions on every Mac | DS3 (claims; otherwise `sessions.all` or `operator` only) | `HydrangeadMeshSteeringTests` |
| A local program running as the daemon's user under a legacy name | escape TQ4 | it holds `operatorRights`, which keep `mesh.dispatch` as T3-23 kept `mesh.view`: accepted; only a separate uid or a Team-ID pin makes a client boundary real (§10) | `HydrangeadMeshSteeringTests` (legacy client served) |
| Any local program holding `mesh.dispatch` on an exempt guest daemon | start work as the guest without the user | it inherits the exemption (control verbs carry no proof); the start runs tainted, in review mode, under GL1; recorded for the owner (§7.3.13 item 4) | the Linux daemon e2e exempt case |
| A guest whose self-declared label mimics a Mac's name | pass a session off as the owner's | the row says "Started by guest <label>"; logs carry no labels | B-5's test, B-2's log test |
| A hostile agent in a guest-started session | escape, reach the network, publish, answer its own prompts, leave review mode, call host tools with its token, spawn an untainted worker, return untainted after a restart or a failover | TP2 to TP14; M11's endpoint filter; its prompts reach only the guest (GA) or the owner | B-4a's and B-4b's tests |
| An older Mac or another peer | resuscitate or receive a tainted session untainted | TP11 at the owning Mac: no lane, mirror, standby or transfer of a tainted session to any peer | `GuestTaintPersistenceTests` |
| A revoked signer Mac | keep its permits working | accepted until this Mac adopts the tombstone, at most about 17 minutes after signing (G-W12 (d), open) | the three-node test (after adoption) |

#### 7.3.10 Compatibility with a peer on the previous build

- **New guest daemon, old Mac (T3 or T4).** The Mac refuses every guest start with T3's text; the daemon answers `invalidRequest`
  with it and, in `meshDispatch`, treats it as a host's definite refusal. Fail-closed.
- **New member daemon, old Mac.** Starts, input, interrupt and approvals use verbs every Mac serves members today.
- **New Mac, old guest or phone.** Old guests never send `gatewayProof`; phones and old Macs ignore the new optional summary keys.
- **New Mac, old Mac that could hold a lane, mirror or standby.** An old Mac ignores `tainted`, so the owning Mac never gives it one:
  TP11 is enforced where the owning Mac serves lanes, standby and transfers (M10), not at the old peer.
- **Grant edits on an older Mac.** Its editor can untick `confirm.exempt`, which only makes the guest owe proofs (D15).
- **Control clients.** A pre-T5 client that read T4's `nodeUnavailable` for a disconnected host reads `hostNotConnected`; T4 is in no
  build that has shipped, so no shipped script sees the change (T3-28). Old clients read the new codes as unknown open strings.

#### 7.3.11 Owner questions, and choices made here

Each with options, the default first, and what it blocks.
- **TQ1. Split T5 into T5a and T5b.** (a, default) yes: T5a about 6.5 days, T5b about 16.75; (b) one wave, about 22.25 (one
  integration and one review cycle fewer, with two waves' findings in one review); (c) T5a, then T5b split again at the app, about +1
  day (the hydrangea half's acceptance path cannot run against the real app). Blocks dispatching any part.
  **ANSWERED 2026-11-15 (owner, decision ai): (a), yes.** T5 is T5a and T5b; T5a 6.5 and T5b 16.75 are accepted by the standing
  decision 'Accept; size at breakdown'.
- **TQ2. Guest starts while E1 (the token proxy's inbound authentication) or E4 (the egress allowlist) is not on `dev`.** (a, default)
  readiness refuses every guest start until both are there: T5b ships closed, an exempt guest's start is refused too, and drill A's
  dispatch half waits for E4; (b) a written, time-limited exception: guest starts run with the container's ordinary network until E4.
  This breaks D3's "egress allowlist": a hostile agent in a guest session could reach any host the container can, and send what the
  worktree holds there; (c) hold T5b's landing until E4. E1 lands before T5a by decision j; E4 rides with C3's A5 DNS wiring and has
  no date. Forced trace (T3-33) is not part of this question: it is a readiness condition under every option. Blocks B-4b's readiness
  rows and T5b's acceptance.
  **SETTLED 2026-11-15 by the order of the waves (owner, decision ai), in the sense of (a):** guest starts stay refused until E1,
  the vault plan's proxy-secret wave (this question's 'E1' for the proxy's inbound authentication, see §7.3.6), E4 and forced tracing
  exist, and those are scheduled ahead of T5b, so T5b can open when it lands instead of shipping closed. Where exactly the
  proxy-secret wave and E4 fall between V4 and T5b is the supervisor's to place. Options (b) and (c) are not taken.
- **TQ3. The public bridge between the gate and the app (§7.3.8).** (a, default) approve the three defaulted `SyncHostBridge`
  requirements and five types, with `GuestStartAdmission` and `GuestStartRefusedNotice` built only by the package; (b) no
  `guestStartReadiness`: the app checks readiness inside `startGuestChat`, after the mark (`startGuestChat` and `guestStartRefused`
  stay). One requirement and two types (`GuestStartReadinessReason`, `GuestStartReadiness`) fewer, and GR1 leaves the gate, but an
  unready Mac spends the user's approval on every start it refuses, which under TQ2 (a) is every start until E1, E4 and trace are in
  place. Blocks B-1, B-3, B-4a.
  **STILL OPEN (2026-11-15):** not asked; it is asked when T5b's wave comes up.
- **TQ4. `mesh.dispatch` leaves `defaultApprovedRights`, with a one-time migration like rule T3-23 (registry file version 3).** (a,
  default) yes, as decision ae did for `mesh.view`; legacy and bootstrap clients keep it; (b) keep it. Blocks A-2's registry lines.
  **ANSWERED 2026-11-15 (owner, decision aj): (a), 'Remove, with migration'.** Programs approved without named rights earlier lose
  `mesh.dispatch` by the one-time migration (stored version 3) and must be approved again with the right.
- **TQ5. The public control bodies of T5's eight tags (§7.3.3).** (a, default) approve as listed; (b) change a body. Two departures
  from §3.7's sketch: `meshStartChat` has no `backend` (the model decides), and `meshApprovals` is per session. Blocks A-1.
  **ANSWERED 2026-11-15 (owner, decision ak): (a), 'Approve as listed'.** The twelve public control bodies are approved; the
  'PROPOSED (TQ5)' labels at the heading of A-1 in §7.3.3 and in the table of §7.3.8 are superseded by this approval.
- **TQ6. On revoking a guest, interrupt the sessions it started.** (a, default) interrupt them cooperatively, log J21, leave them for
  the owner (+0.25 day in B-4a); (b) leave them running: each keeps its container and network until it finishes or the owner stops it,
  and the revoked guest can no longer steer or see it. Blocks TP13.
  **STILL OPEN (2026-11-15):** not asked; it is asked when T5b's wave comes up.
- **TQ9. Per-guest start limits.** (a, default) at most 4 running tainted sessions and 30 starts per hour per guest, per Mac, refused
  `guestStartLimit`; (b) other values; (c) no limit, so an exempt guest can start unlimited per-session containers. Blocks GL1.
  **STILL OPEN (2026-11-15):** not asked; it is asked when T5b's wave comes up.
- **TQ10. The refusal text of T5's own checks.** (a, default) `guest start refused: <code>[ <detail>]` beside G-W12's `gateway proof
  refused: `; (b) T3's text, "guest starts are not accepted on this build", for every T5-own refusal, which hides the reason from the
  guest. Blocks nothing; B-2 is written at (a).
  **STILL OPEN (2026-11-15):** not asked; it is asked when T5b's wave comes up.

The draft's TQ7 (a third control code) is closed by rule T3-28 and not asked; its TQ8 (the proof type without `mandate`) is rule
T3-34, of which the owner is told. The setting-sources launch option needs no public declaration (T3-30), so no question.

**Choices made in this breakdown (the owner may overturn any).**
- T5-1. Guests start only with `startChatDirect`; `startChat` (parked, idempotent mesh dispatch) stays refused for every guest.
- T5-2. A `confirm.exempt` start without a proof runs in review mode only: the start message has no mode field.
- T5-3. `startedByDeviceID` is set for guest starts only in T5; member and phone starts stay as they are.
- T5-4. Control verbs never carry a proof; the gateway (G4) calls the node in process.
- T5-5. `meshSessionStop` sends `interrupt` (there is no remote stop verb); `meshApprovals` is per session.
- T5-6. Guest input that begins with `/` is refused, rather than a per-backend proof that slash commands change nothing (G-W12 allows
  either; the refusal is testable on Linux).
- T5-7. `settings` and `intelligenceCatalog` stay closed to guests.
- T5-8. The branch is `ext/<connectorID or guest device ID, 8 characters>/<slug>`.
- T5-9. `startedByClient.label` is the guest's pinned label until G4 supplies a verified connector label; `startedByClient` is nil for
  an exempt start (S-h).
- T5-10. A project on Nucleic's shared primary container refuses guest starts (`sharedContainer`).

#### 7.3.12 Size (eng-days; integration and three review rounds counted in each wave)

**Status (2026-11-15): ACCEPTED** by the owner's standing decision 'Accept; size at breakdown' (rule T3-36). T5 counts 23.25 (T5a
6.5, T5b 16.75) against the 9.5 that §7 carried, and the daemon's source delegate and parking add about 1.5 to T7 (10 to 11.5). §7's
Stage 1 goes from 66.75 to 82 and the total from 110.75 to 126; gateway G4 shrinks by about 3 (13 to about 10; the gateway plan and
the platform plan carry it). The options below that change the size (TQ1 (b), TQ3 (b), TQ6 (b), TQ9 (c)) were not taken or are
still open with TQ3, TQ6 and TQ9.

| Part | Days | Most likely to grow |
|---|---|---|
| A-1 control surface | 1.25 | |
| A-2 daemon | 2 | the ranked start's stopping rules and the claims |
| A-3 node | 2 | the split's ripple through four node files |
| T5a integration, three review rounds, fixes | 1.25 | review findings |
| **T5a** | **6.5** | |
| B-1 protocol and corpus | 2 | |
| B-2 mesh gate | 3.5 | the re-checks after each wait and the store under concurrency |
| B-3 node wiring and Linux e2e | 1.25 | the three-node test on two cores |
| B-4a app session model | 3.25 | the lane, standby and transfer exclusions, if step 1 finds a site the node serves without asking the app |
| B-4b app launch profile | 3.25 | **the most likely**: the endpoint filter, the read-only mount and the launch arguments on every spawn path; step 1 may find one missing |
| B-5 app UI | 1 | |
| T5b integration, three review rounds, fixes | 2.5 | review findings (where T4's and V3's excess was) |
| **T5b** | **16.75** | |
| **T5** | **23.25** | against §7's 9.5 (6 plus G-W12's 3.5) |

About 3 days of B-4a, B-4b and B-5 are gateway G4's Mac half (taint), which decisions o and p put in T5's build, so G4 shrinks by
about 3 days (13 to about 10). TQ1 (b): about 22.25. TQ3 (b): about −0.5. TQ6 (b): −0.25. TQ9 (c): −0.25. The critic expected T5a
about 6 and T5b 16 to 17; T5a here is 0.5 above, for the claims' persistence and the T4 code migration. T4 was estimated at 4 and
took about 9.75, mostly in review fixes and integration, which is why each wave counts three review rounds. T5b's acceptance waits
on E1, E4 and trace, not on T5b's size. The daemon's source delegate and parking move to T7 (about 1.5 days there).

#### 7.3.13 Reviews, owner steps, open points

**Two adversarial review angles per wave, after the build.** T5a: (1) *the local attacker*: a hostile or confused program on the
control socket; rights, pending clients, claims and their persistence, the default-rights migration, caps, the error mapping, a
double start from `meshDispatch` after a timeout; (2) *the frozen-surface auditor*: every public declaration against §7.3.8, fixture
immutability, the split's source compatibility, the V4 overlap. T5b: (1) *the compromised gateway*: every GP, GS, GR, GL, GI, GA and
GB row, replay, clocks, revocation and key races at each wait, the three locks, any path that reaches the bridge without the gate;
(2) *the escaped agent*: every TP row, taint persistence and propagation, the serving-side exclusions, the endpoint token, published
risk, review mode, setting sources, and the logs (no task text, label, signature or key anywhere).

**The owner, on his machines, afterwards** (each needs a second real Mac, a phone or a signed app, so none can be a worker's test).
After T5a: a member `hydrangead` on octopus starts, steers, answers and stops a chat on atlas from the CLI; a second program is refused
on it. After T5b: pair the daemon as a guest with view and dispatch; a start is refused `proofMissing` and the notice appears in the
Guests group; tick "Does not need my approval"; the start is refused `taintUnavailable` until E1, E4 and trace are on (TQ2 (a)); then
it runs tainted in a container, in review mode, with "Started by guest" and "Tainted" in both Macs' sidebars (the phone ignores the
fields until G4), `/model` refused, a read approval answered by the guest and a network one only on the Mac; atlas offers no Move for
it; revoke the guest and see its session interrupted. The approve-on-a-card drill waits for G4 (a permit minted on a real Mac, with
Touch ID).

**Open points.**
1. T5b's acceptance depends on E1, E4 and trace (TQ2, T3-33).
2. A guest holding `mesh.dispatch` without `mesh.view` may steer and answer approvals on its sessions (T3-31), but the Mac sends
   `approvalRequested` only on a subscription, which needs `mesh.view`, so such a guest cannot list approvals or learn their IDs; the
   daemon's `meshApprovals` reads through a T4 follow, which a Mac serves a guest only with `mesh.view`. Delivering approvals without a
   subscription needs a Mac-side push and a node-side table (about +0.75 day); not in T5.
3. A revoked signer's permits are accepted until this Mac adopts the tombstone (G-W12 (d)).
4. On an exempt guest daemon every local program holding `mesh.dispatch` inherits the exemption, which belongs to the device.
5. The daemon's input, interrupt and approval verbs answer once the message is sent; a Mac's later refusal arrives as an uncorrelated
   `HostMsg.error` and is only logged on the node. Correlating it needs a request ID on those messages (wire work).
6. Concurrent grant edits (T3, open): a guest may hold `confirm.exempt` in one Mac's revision and not in another's until revisions
   converge; each Mac enforces its own pin.
7. A tainted session whose project leaves the guest's grant can no longer be steered by the guest (GI3), and keeps running.
8. `transferSession` names a destination, not a sender (§7.2.10 item 3): TP11 closes it for tainted sessions.
9. T4's open items 12 to 18 are unchanged, except item 15, which T5a's codes close.

#### 7.3.14 Changes after the critic's review (2026-11-15)

Must-change items: M1, no parking, a ranked direct start for every daemon, the split as API only (§7.3.1, table DS, T3-29). M2, mesh
session claims and DS3 (§7.3.3, T3-31). M3, TP4b, TP14 and GA4 (T3-30). M4, GA3's portable list and B-4b's policy test. M5,
`guestStartRefused`, `GuestStartRefusedNotice` and `guestStartNotices` (§7.3.3, TQ3). M6, `createSession` derives taint (TP10). M7,
GP5's stale check, GR2 after GS10 with the key generation, the clock and floor inside `checkAndMark` (§7.3.4). M8, `package`
initialisers and the app's test hook (§7.3.3). M9, `traceUnavailable` (TP12, T3-33). M10, the serving-side exclusions (TP11,
§7.3.10). M11, the endpoint's token filter (TP3). M12, the server-start site named, `GuestStartReadinessReason` closed, the
`SendResult` mapping, the 1 s lower bound (§7.3.3). M13, the default model resolved first, the agent in the container (TP5, TP9).
M14, `proofMismatch` for refused fields and for a permit on `startChat`, the new prefix put to the owner (GP1, GP6, TQ10).
Should-change items: S-a, no tickets (§7.3.4, the locks). S-b, B-4a and B-4b (§7.3.5). S-c, reused reply bodies and the vector
counts (§7.3.3, A-1). S-d, GL1 and TQ9. S-e, GI6, GI7 and the constants. S-f, the spent store's recovery (§7.3.3, J8). S-g, steering
by `mesh.dispatch` (table GI, T3-31; §7.3.13 item 2 for listing). S-h, `startedByClient` nil for an exempt start (TP1, T5-9). S-i,
`auto: false` (table DS). S-j, no labels in logs (§7.3.7). S-k, `verdicts-start.json` (B-1). S-l, latches in tests (§7.3.5). S-m,
three attacker rows (§7.3.9). The draft's D series of log lines is renamed J.

## 8. Acceptance drills

- **A. Two processes on one Mac (Stage 1).** On octopus, Nucleic and an agent-mode `hydrangead` under the same user. Pair the
  daemon as a guest from octopus with `mesh.view`, `mesh.dispatch` and two projects. Check: distinct strict ports, two Bonjour
  instances, both stores claimed and a deliberately misconfigured root refused with the holder named. A Python client on
  `json.sock` lists octopus's and atlas's sessions for the two projects only, follows a live transcript, ranks a dispatch onto
  atlas, steers and stops it, and answers its approval; a session in a third project is invisible. The sidebar shows "Started by".
  Concurrent git processes on the Mac stay at or under 9. Revoking the guest on atlas ends its access on both Macs within 5 s.
- **B. Third-party device (Stage 1).** A hydrangeaOS VM runs `hydrangead` as a guest with all four grants, and is also paired with a
  throwaway second mesh (drill identities, `NUCLEIC_DATA_DIR`). Check: neither mesh learns the other's members; a roster push from
  the guest is ignored; a tampered grant (widened kinds, kind changed to `mac`) is dropped by every Mac; the guest receives an
  access-only `claude-oauth` and a vault entry, runs a dispatched session as a runner with the project key delivered after the
  consent prompt, publishes a card with `isolation: container`, and is ranked by the Macs; revocation stops sealing and the guest
  purges what it holds. A second drill device that declares `cloud` (and then `mac`) is paired as a guest with no grants: the sheet
  asked member or guest despite the kind, and it receives no Git bundle, no project-key bundle, no credential, no transfer, no
  dispatch and no lane.
- **C. Old-build floor.** One Mac on a build without `canHoldGuests`: the guest never appears there, nothing is auto-pinned at
  control, and the other Mac serves the guest normally. Then pair that pre-T2 Mac directly to the guest: `hydrangead pair` refuses
  it; forced through with a patched client, the old Mac pins the guest at the requested scope (the known gap, §10), and the T2 Mac
  that hears of it through the old Mac's roster push pins it as a guest with no grants, pending confirmation.
- **D. Two products on one daemon.** Product A (same uid) and product B (another uid in `control.allowedGroups`) on one daemon: each
  sees only its own sessions and leases, approvals reach the owner, an unknown third client is pending and gets
  `clientNotApproved` on mesh verbs, and caps answer `busy`.
- **E. App as a client (Stage 2).** Switch octopus to `daemon`: the host ID is unchanged and no device re-pairs; a product and the
  app share one device; `kill -9` the daemon mid-turn: launchd restarts it, locks are re-asserted, no lock wedges, and the turn
  either completes or fails like a lock timeout; quit the app: products keep viewing and dispatching to atlas; flip back to
  `inProcess` with nothing lost; install an older daemon by hand: the app drains and restarts it.
- **F. Fold budget (Stage 2).** The 6-host, 2,496-session fixture over the socket meets §5.5's budget.

## 9. Tests

**Linux** (scratch container, serial): client registry, ownership, routing and caps; the CDDL against the corpus; `GuestGrant`
canonical bytes, signature and tamper cases; roster merge guest rules (no introduction, no auto-control, pinned kind and trust,
per-recipient filtering, `canHoldGuests` floor, forged `headless` identity, a `headless` member introduced by a sender without
`canHoldGuests` pinned as a grantless guest); trust over kind (a guest declaring `cloud` or `mac` gets no Git or project-key bundle,
no credential outside its grant, no transfer, no dispatch without `mesh.runner`, no lane, and no automatic executor-class
admission); `vault.audit` filtered per recipient and the fill view admitting `credentials.receive`; `hydrangead`'s default kind
`headless` and an explicit `cloud` kept; the view, dispatch, runner and credential verbs on a
fake mesh; a two-daemon dispatch with a runner guest; access-only codecs per plugin; the store-root claim across two processes;
control v2 bridge deadlines and fail-closed defaults.

**Darwin**: the Mac-side filters and gates in `ConnectionHandler` and `SyncHostBridge`, S1/S2/S3 guest rules, the pairing sheet
(member or guest asked for every kind, guest the default for an unrecognised device),
the audit-token Team-ID check, both launchd modes, `SMAppService` registration, the Keychain helper, the node host switch and
fallback, lock latency, and drills A to F.

**Gates.** Existing `protocol-abi` vectors byte-identical and the pinned count unchanged (new shapes in round-trip tests); `hydrangead-control/v1` only gains vectors and the
`welcome` regeneration; purity and convergence checkers green (guest and grant names are portable; product words stay app-side).

## 10. Risks

- **Old builds auto-pin at control.** Any guest gossiped to a pre-T2 Mac becomes a control-scope member there. The per-recipient
  `canHoldGuests` filter is the defence against gossip, so it is tested first and the guest pairing UI stays off until T3 ships
  everywhere. Mitigations for pairing: guests are paired only by Macs on or above the T2 build (only that sheet offers guest, and
  `hydrangead pair` refuses a Mac without `canHoldGuests`); roster pushes to pre-T2 members never include guests; a T2 Mac pins a
  `headless` member introduced by a pre-T2 sender as a grantless guest until confirmed; drill C checks it. Not mitigated: a pre-T2
  Mac paired directly to a guest (a client that ignores the refusal, and a user who accepts the old alert) pins it at the requested
  scope, control included, and serves it as a member until that Mac is updated.
  *Correction 2026-11-10 (decision n, second round): the `hydrangead pair` refusal named in this bullet applies only when grants are
  requested.*
- **`canHoldGuests` is advertised by every T2 node (engineering note, 2026-11-10).** Holding the bit back until T3 would make T2
  Macs treat every gossiped `headless` member as a grantless guest, so every node advertises it from the T2 build.
- **Pin before `Welcome` (engineering note, 2026-11-10).** `hydrangead pair` refusing a host without `canHoldGuests` cannot stop a
  build-1041 Mac from pinning the joiner first, because that pin happens before the `Welcome`. Closing it would need a pairing
  payload field, which is not approved and not planned. This is the same residual case as the pre-T2 Mac paired directly, above.
- **Default-kind change reach (engineering note, 2026-11-10).** Today's runner boxes run `nucleicd`, which hard-codes `cloud`, so
  the default-kind change (decisions e and l) affects only machines already running `hydrangead`.
- **Declared device kind is not authentication.** `Hello.deviceKind` is self-declared, so a program can claim `cloud` or `mac`. The
  pairing sheet asks member or guest for every device, and guest status overrides kind at every recipient site (§3.4); a member pin
  given to a program that lied about its kind is the user's choice on the sheet.
- **Credentials leave the Mac by design.** A compromised guest holds whatever it was granted; revocation cannot recall plaintext.
  Mitigations: per-kind grants, access-only rotating kinds, audit rows, plain-language consent.
- **Declared client names are not authentication.** Any same-uid process can claim any name; only the Darwin Team-ID pin or a
  separate uid makes a client boundary real. The docs say so, and `credentials.read` is off by default.
- **Darwin runner sessions run on the host.** No rung 2 on macOS; a guest runner on a Mac runs agents unsandboxed as the daemon's
  user. The card's `isolation` makes it visible and rankable.
- **Project keys on third-party machines.** Foreign custody rules hold, but a key delivered for a dispatch is readable there.
- **Refresh-token rotation** (platform open question 8) breaks the user's Macs if a guest refreshes. Decision 4.
- **Stage 2 concentrates failure.** A daemon crash takes the Mac's mesh, locks and durability down at once; lock latency on every
  gated write; projection fold over IPC. Budgets, the in-process fallback and drill E bound these.
- **Keychain entitlement for a helper** may need a provisioning profile and a nested bundle; if it cannot be done, option (b)
  weakens identity protection on Stage 2 Macs.
- **More devices, more mesh load.** Each embedded node or extra daemon dials every Mac it may reach and joins presence fan-out.
- **Scope creep into D2.** T7 and §5.6 overlap D2; the tracker must count T7 once.

## 11. Open decisions for the owner (each with a default)

All 15 defaults ACCEPTED by the owner on 2026-11-10 (decision i); each item below is marked decided with its default.

1. **Rights model.** Default: `DeviceScope` stays the floor and guests carry grant bits (§3.3). Alternative: new scope levels
   (breaks old decoders; cannot express credentials without dispatch). Decided 2026-11-10 (default).
2. **Guest roster view.** Default: Macs (and cloud runners for runner guests) only, no phones, guests or tombstones.
   Alternative: the whole roster. Decided 2026-11-10 (default).
3. **Project scoping.** Default: the user picks projects at pairing, with an "All projects" toggle; presence cards are shown whole.
   Alternatives: always all projects; or also redact cards to granted projects. Decided 2026-11-10 (default).
4. **Rotating logins for guests.** Default: access-only copies, the granting Mac re-seals before expiry (settles platform open
   question 8 for guests). Alternative: the full login file, with the guest refreshing and returning rotations. Decided 2026-11-10 (default accepted; for guests only: the owner's own member `hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed, decision k).
5. **`credentialRead` to local clients.** Default: off; a per-client right, logged on every read. Alternative: never offered. Decided 2026-11-10 (default).
6. **Who may grant and revoke.** Default: any member Mac; signed revisions, a revocation dominates. Alternative: only the Mac that
   paired the guest. Decided 2026-11-10 (default).
7. **`hydrangead` on a Mac.** Default: per-user LaunchAgent. Alternative: the system LaunchDaemon only. Decided 2026-11-10 (default).
8. **Non-Swift transport.** Default: CDDL plus JSON lines on `json.sock`. Alternative: an HTTP/JSON adapter. Decided 2026-11-10 (default).
9. **Unknown local clients.** Default: pending until approved for mesh verbs; today's v1 verbs on own sessions keep working.
   Alternative: any same-uid client gets every right. Decided 2026-11-10 (default).
10. **Stage 2 identity.** Default: a Team-ID-signed bundled helper reading the Keychain item. Alternative: export to daemon files. Decided 2026-11-10 (default).
11. **Stage 2 start.** Default: after D2's items in §5.6 and T1-T3. Alternative: start T10 in parallel with Stage 1. Decided 2026-11-10 (default).
12. **Tracker placement.** Default: a new "Track T: Node tenancy" in the platform plan, with T7 cross-listed under D2. Decided 2026-11-10 (default).
13. **Project settings to runner guests.** Default: read-only S3 records for granted projects, executable keys stripped.
    Alternative: none. Decided 2026-11-10 (default).
14. **Guest approvals.** Default: only on sessions the guest started. Alternative: all sessions in granted projects with `mesh.dispatch`. Decided 2026-11-10 (default).
15. **Durability placement.** Default: a guest is never a placement member. Alternative: runner guests may hold encrypted shards. Decided 2026-11-10 (default).

## 12. Tracker summary (Track T)

```
## Track T: Node tenancy (owner decisions 2026-11-08)
| Item | Size | Status |
|---|---|---|
| Stage 1: T0 same-Mac groundwork 3 d, T1 multi-client control socket 5 d, T2 grants and guest trust 7 d, T3 Mac enforcement and UI about 11.5 d (6 d until 2026-11-11), T4 view API about 9.75 d (4 d until 2026-11-15), T5 dispatch 23.25 d (T5a 6.5 d, T5b 16.75 d; 9.5 d until T5's breakdown was accepted on 2026-11-15, 6 d before that), T6 credentials 5 d, T7 runner (shared with D2) 11.5 d (10 d until 2026-11-15), T8 non-Swift clients 3 d, T9 acceptance 3 d | about 82 d (66.75 d until T5's breakdown was accepted on 2026-11-15, 57.5 d until T4's size was accepted the same day, 52 d until 2026-11-11) | planned (2026-11-08); T4 (a read-only mesh view for local programs on `hydrangead`, parts V-A, V-B and V-D) landed in code 2026-11-14 on the branch (`5883d03b19`, §7.2), in no build yet; its size, about 9.75 d against 4 d, and G-W12's 3.5 d in T5 were accepted by the owner on 2026-11-15; T5's work breakdown is written (§7.3, 2026-11-15) and its size accepted the same day; T5 no longer waits for the owner (G-W12, G-W1 and G-W2 approved, §6; the two control error codes of T3-26 approved, §6 item 19, built in T5); T5a is next after vault E1, then V4, then T5b (decision ai) |
| Stage 2: T10 control v2 and delegate bridge 8 d, T11 node host switch 10 d, T12 lock table in daemon 7 d, T13 mirror store, durability, custody, lanes 8 d, T14 identity and lifecycle 6 d, T15 acceptance 5 d | 44 d | planned; starts after D2 (§5.6) and T1-T3 |
Design: hydrangea/docs/HYDRANGEA_NODE_TENANCY_PLAN.md. Supersedes the timing in platform open question 3 and D2's "later option".
Stage 1: hydrangead is the shared local daemon (multi-client control socket, view/dispatch/runner/credential verbs, JSON lines);
external programs are `headless` guest devices with signed grants (mesh.view, mesh.dispatch, mesh.runner, credentials.receive);
guests never introduce, are never auto-pinned at control, see a filtered roster, and reach only canHoldGuests Macs.
Stage 2: the app is the primary client of one per-user hydrangead (bundled, Team-ID signed), serving delegates over control v2;
in-process node kept as fallback behind nucleic.hydrangea.nodeHost.
Wire (owner approval): PeerKind headless, trust and GuestGrant on roster entries, requestedGrants/grant in Hello/Welcome,
canHoldGuests, startedByDeviceID, RunnerPresence isolation, dispatch delegate split, control v1 tags, json.sock, control v2.
Vault: HYDRANGEA_CREDENTIAL_VAULT_PLAN.md (separate). Decided 2026-11-10: all 15 owner decisions with defaults; the §6 SDK list is approved except item 11.
Decided 2026-11-15: decision ag (control error codes `hostNotConnected` and `timedOut`, §6 item 19, built in T5), decision ah (`repoKey` for a guest granted all projects stays as built); T4's size accepted; gateway items G-W12, G-W1 and G-W2 approved (gateway plan D22). Total Stage 1 and Stage 2: about 126 d (110.75 d until T5's breakdown was accepted on 2026-11-15, 101.5 d until T4's size was accepted); §7's wave table carries the same figures.
2026-11-15: T5's work breakdown is written (§7.3; T5a about 6.5 d, T5b about 16.75 d, not built, size accepted by the owner's standing decision 'Accept; size at breakdown'; T5b ships closed until vault E1, the proxy-secret wave, E4 and trace are in place; rules T3-27 to T3-36).
2026-11-15, second set of answers (decisions ai to ak): the order is E1, T5a, V4, then T5b, with the proxy-secret wave and E4 built before T5b (TQ1 yes, TQ2 settled by the order); `mesh.dispatch` leaves `defaultApprovedRights` with a one-time migration, stored version 3 (TQ4); the twelve public control bodies of T5a's eight commands approved (TQ5). Still open, asked when T5b's wave comes up: TQ3 (the bridge's public surface), TQ6 (interrupting a revoked guest's sessions), TQ9 (per-guest limits), TQ10 (the text of T5's own refusals). T5 23.25 d (9.5 d before), T7 11.5 d (10 d before); dates not recomputed.
```
