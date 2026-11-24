# Credential vault and fill broker (proposed Track V)

Status: PLANNED, 2026-11-08. Scouted read-only at `nucleic/tidy-coral-lynx-jkxd` `276df7bde`; nothing built. The tracker row is
written by another worker; "Track V" is a proposed label. Wave V0 is DONE (2026-11-10): [docs/spikes/VAULT_V0_RESULTS.md](../../docs/spikes/VAULT_V0_RESULTS.md)
measured the executor paths in a Linux desktop VM and a macOS VM, §3.5 to §3.7 now state what was measured, §8 items 7 and 9 are
APPROVED AS REVISED by the owner on 2026-11-10 (second round), and §10 questions 16 to 25 (raised by the spike) are DECIDED at their
recommended defaults.

The owner's credential store grows from a fixed set of provider logins into a vault of arbitrary entries (website logins, app
logins, API tokens, TOTP seeds, free-form secrets). An agent never receives a vault secret. It holds an opaque handle and asks for
a fill; a host-trusted executor outside the agent's reach attests the target field and its origin, the broker checks the entry's
grant, and only then is the secret sealed to that executor for that one element. The Hydrangea package owns the vault, its
replication, grants, audit and the broker contract, so a mesh with only `hydrangead` on it can hold, replicate and fill
credentials. Nucleic ships one executor family (its VM guest accessibility agents) and the Mac UI. Eleven waves (V0-V9 plus V5b), 52 eng-days
for the core (all but the optional V9; the earlier figure was 49, and V0's measurements moved three waves, so the owner approved 52 on 2026-11-10, §6), plus V9 as an optional host-side browser executor (6 d) and a recommended companion item
that moves today's plaintext credential deliveries behind the same pattern (E1-E4, about 17 d). protocol-abi stays byte-identical; the SDK additions needing owner
approval are listed in §8.

> **Owner goal (2026-11-08).** Extend the credential store to carry arbitrary credentials, such as website logins, so a headless
> bot can log into websites on the user's behalf: a password-manager-like system where the agent requests that a login be entered
> and it is filled in programmatically, instead of the agent receiving a plaintext login, with a check that stops a malicious agent
> or model from entering it into a copyable or plainly visible field.

> **Owner decisions (2026-11-08).**
>
> 1. **Hydrangea owns the vault and the fill-broker contract.** No Nucleic install is required on a mesh for credentials to
>    exist, replicate and be filled. The hydrangea package owns the vault store (new `CredentialKind`s on `SecretStore`), sealed
>    replication to consenting devices, per-entry standing grants with site and app binding, the audit log, and the fill-broker
>    protocol: the agent holds a handle, and an executor must attest the verified secure field and the origin before the broker
>    releases the secret to that executor. `hydrangead` serves all of it. Nucleic ships one executor (VM guest accessibility agent;
>    the original "and host keystrokes" is superseded by decision f) and the Mac UI; an agent product ships its own executor and UI
>    against the same contract.
> 2. **Consent is a per-entry standing grant.** The user marks an entry as auto-fillable for a given site or app; fills then run
>    without a prompt as long as the executor verifies the field, because truly unattended bots need that. The weight therefore
>    sits on executor verification, origin binding, limits, audit and revocation rather than on per-use prompts. Per-use approval
>    stays available as a stricter per-entry option.
> 3. **Fills run only in a host-trusted executor** outside the agent's process and user, into a field the executor has verified as
>    a secure, masked field (macOS `AXSecureTextField`, HTML `input type=password`, AT-SPI `password text`). Never by code inside
>    the agent container: the Playwright and Chromium preinstalled in the sandbox cannot be trusted for this, because the agent
>    reads what it fills.

> **Owner decisions (2026-11-08, second round).**
>
> e. **`hydrangead`'s default `PeerKind` becomes `headless`.** Existing runner boxes keep `cloud` only by setting
>    `node.kind = cloud` explicitly, a one-line config change on each of the owner's runner boxes; exact-`.cloud` project-key
>    delivery depends on it (`HYDRANGEA_NODE_TENANCY_PLAN.md` §3.4).
> f. **Secrets are never typed through host-side synthetic keystrokes.** A fill is set only through the guest accessibility agent
>    after it attests the field, with the host blocking other input meanwhile; if an app exposes no accessible secure field, the
>    fallback is operator handoff (§3.7). This supersedes "host keystrokes" in decision 1.
> g. **Tier B is a separate hardened macOS base image**: a non-admin `agent` user and a lockdown profile (no exec tool for the
>    session, DevTools and scripting disabled). Sessions that hold standing-grant fills boot from it; today's base is unchanged
>    (§3.6, wave V5b).

> **Owner decisions (2026-11-10, third round).**
>
> h. **All ten §8 wire and SDK changes are approved.** Items 7 (the executor contract) and 9 (the guest agent protocol versions)
>    are built only after the V0 spike has measured the executor paths; if V0 changes their shape they come back to the owner.
> i. **All 14 open §10 defaults are accepted as written** (1 to 13 and 15; 14 was already decided by decision g).
> j. **Companion items E1 to E4 (§4): GO, after V3, all four, E1 first,** each riding with the related work the plan names.
> k. **In-guest typing is allowed (clarifies decision f).** Decision f bans host-side synthetic keystrokes only. When a field
>    cannot be set through accessibility, the guest agent may type into the attested process with `CGEventPostToPid`, after
>    focusing the field, under the workspace input lock, re-checking focus afterwards (§3.7).
> l. **The V0 spike runs once from the Orchestra session.** The owner lifted the no-VM rule one time, so the supervisor runs V0
>    with the VM tools and accepts the crash risk. It runs after the 1040 wave, once 1040 is deployed and its soak fixes are
>    committed, so nothing is in flight (§6).
> m. **Refresh-token rotation (platform open question 8) is decided,** and E2 rides with it: the owner's own member `hydrangead`
>    hosts and runner boxes may take the refresh lease and send rotations back sealed, so unattended meshes keep working; guests
>    stay access-only, with the granting Mac re-sealing before expiry (`HYDRANGEA_NODE_TENANCY_PLAN.md` §11 decision 4).

> **Wave V2 decisions (2026-11-11).** Recorded with the V2 work breakdown (§6.1). They are labelled `V2-D1` to `V2-D6` because
> "D1" to "D8" already name the owner's 2026-11-11 gateway decisions, which §4 cites.
>
> n. **V2-D6, owner decision (2026-11-11).** A deletion of a vault entry (a `CredentialTombstone` of kind `vault-entry/<uuid>`)
>    is honoured only from a device that may author entries (a member Mac or a member `hydrangead`), and each Mac keeps a local
>    recently-deleted copy for 30 days (§6.1.3, table T).
>
> *Supervisor decisions under the accepted defaults (2026-11-11), not owner decisions:*
> - **V2-D1.** The transport for grant-lease renewal is deferred to V4. V2 builds only the effective-lease logic and the local
>   renewal item it reads (§6.1.4).
> - **V2-D2.** `hydrangead`'s vault audit stays a local hash chain plus its log in V2; replicating it comes later. Macs never dial a
>   headless member (tenancy plan T2), so a daemon's casts would not reach them anyway (§6.1.7).
> - **V2-D3.** The loser of a conflict is kept in a local conflict item, not in the entry's `history`: a received record is signed,
>   so a receiver cannot add the loser to it (§6.1.3, stage O).
> - **V2-D4.** V2 has no production author. Authoring, re-signing on confirm, withdrawal stubs and deletions are exercised by tests
>   only; V4 (CLI) and V7 (Mac UI) are the first production callers.
> - **V2-D5.** The seal check for a guest recipient fails closed and matches the literal kind prefix: the guest's verified grant
>   must name `vault-entry/*` or the exact kind `vault-entry/<uuid>`; no other pattern matches (§6.1.3, table D).

> **Owner decisions (2026-11-11, third set).** The owner's answers to the V2 work breakdown's questions V2-Q1 to V2-Q5
> (§6.1.11), labelled `V2-D7` to `V2-D11` to continue the wave's labels; §10 records them as Q35 to Q39.
>
> o. **V2-D7 (V2-Q1, permissive).** Versions authored by a device that is later unpaired stay in force on every device that
>    applied them; unpairing re-checks nothing already held. New versions, withdrawals and deletions from the unpaired device are
>    refused (rows A2, S3, T3), and a holder does not relay a record whose author it no longer pins. "Revoke all standing grants"
>    (V7) is the remedy when a device is lost. The owner chose this over holding each such entry until a Mac confirms it
>    (§6.1.3, choice 10).
> p. **V2-D8 (V2-Q2, strict).** No change that widens who or what can use a secret (a new entry or a widening, table C) is
>    applied automatically in V2: it is held on every receiver until confirmed there (a Mac in its Mesh Viewer, a member
>    `hydrangead` with `hydrangead vault confirm`, table L). `autoAccept` is honoured for no author in V2, a member Mac included;
>    §3.3's auto-apply path is not built. To be revisited when the mesh protects a pinned device's kind: tenancy T3-10
>    (`HYDRANGEA_NODE_TENANCY_PLAN.md`) now stops a sender that is not a member Mac from changing a pin's kind, which may be
>    what reopens it (§6.1.3, table P).
> q. **V2-D9 (V2-Q3, strict).** Adding a device to an entry's `delivery`, or turning a device's `autoAccept` on, is a widening;
>    removing a device or turning `autoAccept` off is a narrowing (§6.1.3, table C and its note).
> r. **V2-D10 (V2-Q4, strict).** A Mac keeps the 30-day recently-deleted copy not only on a deletion (V2-D6) but also when an
>    entry is withdrawn from it and when an applied version neither carries the old secret nor lists it in `history` (§6.1.3,
>    row O3, the apply note under table P, row T6).
> s. **V2-D11 (V2-Q5, approved).** `HydrangeaVaultHostDelegate` and `HydrangeaNodeConfiguration.Delegates.vault` are approved as
>    public SDK surface (§8 item 11, §6.1.4).

> **Owner decision (2026-11-13; V2-Q6).** Answered with the recommended option.
>
> t. **V2-D12 (V2-Q6, strict): a rotation authored by a device that is not a Mac is held until a Mac confirms it.** A rotation (a
>    new secret, username or TOTP seed for an existing entry) authored by a member that is not a Mac, a daemon or any other
>    non-Mac member (`memberDaemon`), is held on every receiver until a Mac confirms it there, like a widening; a rotation
>    authored on a Mac (`memberMac`) applies at once, as today. It rests on one fact: the receiver's own pin of the author is a
>    member of kind `mac` at control scope, the author class rule A10 already computes; that pin's kind can be trusted for this
>    only as far as tenancy T3-10 and T3-15 make it so (see the V3 row, §6). Chosen over keeping every member author's rotation
>    applying at once. Built in V3 (`e93cccff0c`, 2026-11-14; built, not wired, §6 V3 row), with tests. V2 as built applied every member author's
>    rotation at once.

> **Owner decisions (2026-11-14; V3-Q2 to V3-Q4).** Answered with the recommended option. V3-Q1 was withdrawn before it was asked
> (§6.2.10): the supervisor decided it as the tenancy fix K0, tenancy rule T3-21.
>
> u. **V3-D1 (V3-Q2, a): the daemon's operator may confirm a held new entry or widening for the daemon's own copy.** As V2-D8
>    already says. A rotation held under decision t is not covered: it waits for a Mac to confirm it, and the Mac's confirmed
>    version then applies on the daemon by itself. Chosen over letting only a Mac confirm anything (a mesh of daemons alone could
>    then never add or widen an entry) and over letting the operator confirm rotations (which weakens decision t). Built in V3
>    (`e93cccff0c`, 2026-11-14; built, not wired).
> v. **V3-D2 (V3-Q3, a): a fill's audit event names the executor and the site.** The executor's ID in clear, and the site as a
>    digest salted with the entry ID (as the label is since V2). Both ride inside the event's existing `fields`, as tagged values,
>    so no new field is added to the event and builds from before V3 still verify it. A Mac that holds the entry can show the site
>    by matching the digest against the entry's bindings; a device that does not hold it learns nothing. Chosen over naming the
>    executor only and over the site in clear. Built in V3 (`e93cccff0c`, 2026-11-14; built, not wired).
> w. **V3-D3 (V3-Q4, a): `credentials_list` shows an entry's label to the agent.** Cut to 64 characters and stripped of control
>    characters and of markup characters. The agent needs it to choose between two logins on one site. Chosen over showing it as
>    it is, never showing it, and a per-entry switch. Built in V3 (`e93cccff0c`, 2026-11-14; built, not wired).

---

## 1. Goal and non-goals

**Goal.** A user (or the bot operator, on a headless mesh) stores a login once, binds it to the sites or apps it belongs to,
chooses which devices hold it and whether it fills unattended. An agent on any of those devices can then get logged in by asking
for a fill by handle. Whatever the agent does, the vault secret is never in its context, its transcript, its tool output, its
container, the clipboard, or a field the agent can read back through the paths the executor controls.

**Non-goals.**
- Protecting the *session* a login creates. Once logged in, the agent uses the site as the user; that is the point. Cookies and
  tokens the site issues are outside the vault (§9 risk R7).
- Passkeys and WebAuthn (a later item; §10 Q13). Credit cards and identity autofill.
- Filling on the owner's real Mac desktop. Agents run in containers and VMs and never drive the host GUI; fills target VM guests
  and executor-owned browsers.
- Replacing iCloud Keychain or a full password manager UI. Import is an open question (§10 Q9).
- Making a fill safe in a workspace where the agent has unrestricted code execution next to the target app. §3.6 states what each
  assurance tier guarantees, and standing grants require the middle tier by default.

## 2. Current behaviour (verified at 276df7bde)

**File key.** SDK: `hydrangea/Sources/`; app: `Sources/NucleicCore/`; guest agents: `guest/`. S =
`hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md`; B9 = `hydrangea/docs/HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md`.

**One secret store.**
- `SecretStore` and its strict refinement `VerifiedSecretStore` (`HydrangeaMesh/Support/SecretStore.swift:23`, `:71`): get, set
  and remove by optional `service` plus `account`, with status-bearing variants. `SecretStores.default` (`:235-243`) is
  `KeychainSecretStore` on macOS (data-protection Keychain generic passwords in access group `L7UDTQ6F5W.xyz.blakeslee.nucleic`,
  never raising UI, with a 0600 file fallback for unsigned builds) and `FileSecretStore` (0600 files keyed by account alone,
  `:303-340`) on Linux and Windows. `hydrangead` keeps its secrets at `<state>/node/hydrangea/secrets/<account>`.
- "Deliberately no `list` yet" (`:21-22`); there is no presence-only query either. Track S S5 hit this: the Managed Git viewer
  row caches presence for 60 s because "the secret store has no presence-only query" (`Git/GitHubCredentials.swift:590-593`; KG
  `HydrangeaSharedStateTrackS` obs 5253). Wrappers: `StartupGatedVerifiedSecretStore` (`:79`) and `DualWriteVerifiedSecretStore`
  (`:174`).

**Replication.**
- `CredentialKind` is raw-string-backed "so new kinds ride through old devices' manifests untouched"
  (`HydrangeaProtocol/Sync/RunnerMessages.swift:336-363`): `claude-oauth`, `anthropic-api-key`, `codex-auth`, `openai-api-key`,
  `grok-config`, `grok-auth`, `xai-api-key`, `github-token`, `git-credential-bundle`, `hydrangea-project-key-bundle`.
- `SealedCredentialBox` (`Sync/SealedCredential.swift:23`) seals to the recipient's X25519 key (HKDF over ephemeral and recipient
  keys, ChaChaPoly). `SealedCredentialRecord` (`RunnerMessages.swift:795`) carries kind, `updatedAt`, optional `lineage` and the
  box. Its doc says a box "can't be replayed as a different kind or re-dated" (`:794`), but `additionalData` is the kind string only
  (`:818`): `updatedAt` is not bound (§9 R9).
- Merging is per kind: `CredentialRecordDescriptor` latest `updatedAt` wins, `CredentialRefreshLease` (`:613`) elects one refresher
  per rotating kind, `CredentialTombstone` (`:662`) deletes a kind mesh-wide, and `CredentialManifest` (`:731`) gossips
  descriptors, leases, tombstones and the device's sealing key over `ClientMsg.credentialManifest`, `credentialProvision` and
  `credentialRevoke` (`Sync/MessageEnvelope.swift:192-209`), gated on `WireCapabilities.canReceiveSealedCredentials`
  (`Sync/WireMessages.swift:240`).
- `AppStore.managedCredentialKinds` (`AppStore.swift:25560-25564`) decides which kinds each device type gets (an exact-kind switch): Macs get
  `gitCredentialBundle` plus `macSyncedKinds`, `.cloud` runners `gitCredentialBundle` and, when offered, the project-key bundle
  (they pull provider logins with their own `credentialNeeded`), phones and every other kind none; `hydrangead` (kind `cloud` by
  default) accepts OAuth kinds and refuses project-key bundles. Track
  S's rule: secrets travel only over this credential mesh, never in synced settings or files (S §4.8, §9).

**Existing secrets and their reach.** Claude OAuth (Keychain, sealed to Macs and runners); the Codex and Grok CLI `auth.json`
files; API keys; the GitHub token, SSH key and passphrase in the sealed `git-credential-bundle`; MCP secrets (service
`nucleic.mcp`, device-local; S plans a Macs-only `mcp-secret-bundle`, S §13.10); project keys (iCloud Keychain
`nucleic.hydrangea.projectKey`, custody, per-dispatch sealed delivery on consent); device identity and sealing keys (never leave).

**Delivery to agents is mostly plaintext.** `NucleicCredentialPort.agentEnvironment` is "authoritative for every credential
variable a sandboxed agent receives" (`Runtime/NucleicCredentialPort.swift:13-19`): `CLAUDE_CODE_OAUTH_TOKEN`, `OPENAI_API_KEY`
and the like in env; the whole Codex and Grok `auth.json` (refresh tokens included) seeded as files; the GitHub token in a
credential-store file and `GH_TOKEN`; SSH key files. The genuine "host keeps the secret" patterns:
- `ClaudeForeignModelTranslationProxy`: a translated container gets `ANTHROPIC_API_KEY=nucleic-translated`, and the host proxy
  drops inbound credential headers and attaches the real OpenAI or xAI key (`NucleicCredentialPort.swift:21-24`, pinned by
  `CredentialPortContractTests`; KG obs 501).
- Host-run MCP servers: the secret lives in the server's own env; the agent reaches the server at `/mcp/servers/<name>` on the
  control relay, through the approval gate (`docs/MCP.md:145-147`, `:308`).
- `ClaudeTokenProxy` replaces `Authorization` with the current bearer on every request (KG obs 2369), so it rotates the Claude
  token rather than hiding it, since the container also holds the token. The proxy "does not authenticate inbound requests;
  listener reachability is its access boundary" (KG obs 2373). Container egress is unrestricted vmnet NAT. Credential reads are
  traced (`BrokerCredentialTap`, `Git/GitHubCredentials.swift:949`) but not blocked.

**Approvals and consent.**
- `ApprovalRequest` and `Risk` (`HydrangeaProtocol/Approval.swift:5-60`): `hostExec` is "never auto-approved"; `Risk.isHigh`
  (destructive, network, hostExec) forces the biometric card on remote surfaces (`:16`). `Risk` is a closed raw-string enum, so a
  new case would fail to decode on older phones. `AlwaysScope` is session, toolName or toolNameWithPattern (`:19-26`).
- `ApprovalCoordinator`: first responder wins; a remembered allow never satisfies a destructive call or anything
  `forbidsRememberedAllow` names (copy_artifact, GitHub publish, commit and push, some Obsidian verbs;
  `ApprovalCoordinator.swift:56-64`, `:126-149`).
- Consent models that exist: per-dispatch project-key delivery (per paired Mac, device-local, "Deliberately not synced: consent is
  this Mac's statement about where *its* keys may go", `AppStore+ProjectKeySharing.swift:15-51`); Track S held entries
  (authority-widening values held until confirmed on the receiving Mac, listed with Confirm and Dismiss in the Mesh Viewer, KG obs
  5348-5349); `mac_vm_request_operator` (hands the live guest to the human behind a never-auto-approved request, KG
  `VMComputerUseTools` obs 2870). Nothing is scoped to a site or to a secret.

**Executors that exist.**
- `mac_vm_computer` pixel actions run host-side: framebuffer capture plus synthesized HID through `VZVirtualMachineView`
  (`HydrangeaWorkspacesDarwin/MacOSBase/VZWorkspaceEngine+Computer.swift:7-22`, routing `:129-191`). `type` text is literal tool
  input (`:232`), so it lands in the transcript.
- `ax_*` actions route to the in-guest agent over vsock (`:143-176`). `ax_dump` (`guest/NucleicVMAgent/.../Ops+AX.swift:34-60`)
  walks the frontmost app, or any `pid` the caller names, returning role, subrole (`AXSecureTextField` is visible here), title,
  value truncated at 250 characters (`:225`), enabled, focused, frame and actions (`:146-188`). It reports the app's
  `localizedName` only (`:57`): no bundle ID, no code-signing identity, no page URL. `ax_set_value` writes `AXValue` after
  checking it is settable (`:107-126`) and will happily target a background app (KG `MacVMComputerUseQuirks` obs 3207). The guest
  listener accepts any vsock connection (`AgentListener.swift:20-40`). The same LaunchAgent serves `mac_vm_exec` through its `exec`
  op (`VMAgentCore/ExecSession.swift`), so AX ops and exec commands both run as the auto-login `agent` user
  (`NucleicVMAgent/main.swift:9`), which today's base provisions as an admin (`scripts/provision-macos-guest.sh:941`).
- `linux_vm_computer` `ax_*` go to `nucleic-a11y-agent` over vsock port 2036 (`guest/nucleic-a11y-agent/src/main.rs:1-23`), which
  reports AT-SPI role names (`password text` included), reads text values through `Text.GetText` (`:249-287`) and writes through
  `EditableText.SetTextContents` (`:10`, `:103`).
- `open_browser` launches a browser at a URL (`VZWorkspaceEngine+Computer.swift:139-142`) and does not confirm what loaded.
  Computer-use actions are not approved one by one; the VM is the sandbox (KG obs 2869). No clipboard or pasteboard code exists in
  the engine or either guest agent. Prior art: the MDM base-image pipeline already types a guest password into a System Settings
  sheet through computer use.
- Cross-host computer use does not exist: `performComputerAction` lives only in the Darwin engine. Cross-host workspace traffic
  rides the `org.hydrangea.workspace.lease` live view with its own corpus and no `ClientMsg`/`HostMsg` kind
  (`hydrangea/fixtures/workspace-lease/v1/README.md`).

**Threat-model notes that exist.** `CommandLabelRedaction` and mesh-diagnostics redaction; `ContextSwitchPrivateHandover` diverts a
private turn's assistant text, tool calls and results to a private stream and strips `RunFinished.finalText`
(`docs/CONTEXT_SWITCH.md` §5.4, `:466-491`); no general malicious-model analysis; only DNS-exfiltration tracing is planned (C3).
The SDK tool endpoint provides "exactly one tool", the permission prompt; every other tool is the host's
(`HydrangeaToolServer/HydrangeaToolServer.swift:11-13`).

## 3. Design

### 3.1 Roles and threat model

| Role | Runs where | Holds the secret | Trusted for |
|---|---|---|---|
| Vault | every device that holds an entry (Macs, `hydrangead`) | at rest, in `SecretStore` | storage, replication |
| Authoring device | a Mac with the user present, or `hydrangead`'s local CLI on a tty | yes | creating entries, widening grants |
| Broker | the device hosting the agent session's tool endpoint | yes, in memory only per fill | the grant decision |
| Executor | outside the agent's process and user: a VM guest agent (which shares the guest user with `mac_vm_exec`, hence Tier B's "no exec", §3.6), a host-side browser | only for one fill, then zeroed | attesting and filling one element |
| Agent | container or VM user session | never | nothing |

**Adversary.** The model, or anything that controls it (prompt injection from a web page, a poisoned repo), with every tool the
session has: computer use on the VM including pixel typing, `ax_*`, `open_browser`, and possibly shell in the guest. Goals: learn a
secret (fill it into a visible or copyable field, a search box, a chat box, an attacker origin, a field it can read back), fill a
legitimate secret on the wrong site, exceed what the user allowed, or hide that it tried. Secondary adversaries: one compromised
peer device trying to widen grants elsewhere, and a relay replaying old sealed records.

**Principle.** The agent gets a capability (fill this handle here), never data. Each control below exists because a per-use prompt
is absent under a standing grant: verification at the executor, origin binding, assurance tier, limits, a grant lease that
expires, audit everywhere, instant revocation.

### 3.2 Entry model

One canonical record per entry, JSON with sorted keys (the `ProtocolJSON` form other corpora use), pinned by
`fixtures/vault-entry/v1`.

| Field | Content |
|---|---|
| `id` | UUID, stable for life |
| `version` | `UInt64`, +1 on every change; the replication order key with an HLC tiebreak (§3.3) |
| `clock` | hybrid logical clock `(ms, counter, deviceID)` of the last change, as in S §3 Common machinery |
| `lineage` | when the secret was last deliberately set (a rotation advances it); mirrors `SealedCredentialRecord.lineage` |
| `label` | user text ("GitHub (work)"); shown to agents only if the entry allows (below) |
| `kind` | raw-string enum: `webLogin`, `appLogin`, `apiToken`, `totpSeed`, `secret`; unknown values round-trip |
| `username` | optional, non-secret but origin-bound: filled only where a binding matches; shown to agents only as a hint (`a***@example.com`) unless `revealUsername` |
| `secret` | `password` or `token` or free-form `value`: UTF-8, at most 4 KiB |
| `totp` | optional `{seedBase32, algorithm: sha1 \| sha256 \| sha512, digits: 6 \| 8, period: 30}`; codes generated by the broker (§3.5) |
| `bindings` | list of `web {scheme: https, host, port?, match: exactHost \| registrableDomain, path?}` or `app {platform: macOS, bundleID, teamID?}` or `app {platform: linux, executable, atspiName?}`; `http` only with `allowInsecure` for localhost and lab hosts |
| `ssoOrigins` | optional extra origins allowed as the top-level page when the login form is framed (`accounts.example.com` inside `app.example.com`) |
| `delivery` | the device IDs that hold sealed copies, each `{deviceID, autoAccept: bool}` |
| `grant` | `{mode: standing \| perUse \| disabled, devices: [deviceID] (where a broker may fill), executors: [class or executorID], minTier: A \| B \| C, products: [tool-endpoint identity]?}` |
| `limits` | `{perHour: 6, perDay: 30, window: [weekday and time ranges]?, notAfter: Date?, concurrent: 1}` (defaults shown) |
| `grantLease` | `{expiresAt, renewedBy}`; standing fills stop at expiry until a member device other than the broker renews it by heartbeat, never the broker's own (§3.3). `limits.notAfter` is an optional hard expiry (default none) that no heartbeat extends; the per-entry kill switch narrows the grant to `disabled` at once |
| `authoredBy` | device ID plus a signature by that device's identity key over the canonical record minus this field |
| `history` | the previous two secret values with their `lineage`, for 30 days, so a lost concurrent edit is recoverable |

**Storage.** Each entry is one `SecretStore` item, `service = "hydrangea.vault"`, `account = "hydrangea.vault.entry.<uuid>"`,
holding the whole canonical record, labels included (labels are themselves sensitive: "Chase", "Ashley Madison"). On macOS the
item is a data-protection Keychain generic password, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synchronizable: the
mesh replicates, iCloud Keychain does not. On Linux it is a 0600 file in the daemon's secrets directory, like every other
`hydrangead` secret. The account prefix keeps the file backend, which ignores `service`, collision-free. Device-local vault state
(held arrivals, rate-limit buckets, the audit chain head) lives in `hydrangea.vault.local.*` items, never replicated.

**The list and presence API (closes the S5 gap).** A new refinement in `SecretStore.swift`:

```swift
public enum SecretStorePresence: Sendable, Equatable { case present, absent, failure(SecretStoreFailure) }

public protocol EnumerableSecretStore: VerifiedSecretStore {
    /// Accounts under `service` starting with `accountPrefix`; never returns secret bytes.
    func listAccounts(service: String?, accountPrefix: String) -> Result<[String], SecretStoreFailure>
    /// Whether the item exists, without reading its data.
    func secretPresence(service: String?, account: String) -> SecretStorePresence
}
```

Keychain: `SecItemCopyMatching` with `kSecMatchLimitAll`, `kSecReturnAttributes`, never `kSecReturnData`, and
`kSecUseAuthenticationUIFail`, filtered by prefix in process. File: a directory listing filtered by prefix, and `stat` for
presence. `StartupGatedVerifiedSecretStore` fences both; `DualWriteVerifiedSecretStore` answers from `node` like its reads. The
first consumers are the vault index and the Managed Git presence cache, which this retires (`GitHubCredentials.swift:590`).

**What `hydrangead` stores and serves without Nucleic.** The vault items above, the replication (it already speaks the credential
mesh), the broker, the agent tools on its tool endpoint (§3.5), executor registration, the audit chain, and control verbs on
`HydrangeadControl` with a CLI: `hydrangead vault add|edit|list|grant|revoke|delete|audit` and `hydrangead vault executors
list|approve|revoke`. `vault add` reads the secret from the terminal with echo off, or from stdin for provisioning scripts; it never
takes the secret as an argument. Run as the daemon's account on a tty, the CLI counts as an authoring device for that daemon
(§3.3), so a mesh of only `hydrangead` hosts works end to end.

### 3.3 Replication

**One kind per entry.** Entry `<uuid>` replicates as `CredentialKind("vault-entry/<uuid>")`. The raw string already round-trips
unknown kinds, and per-kind merge, per-kind tombstones and per-recipient sealing then give per-entry delivery for free. The
alternative, one `vault-bundle` per device, forces all-or-nothing delivery and re-seals every entry on any edit; rejected. The cost
is one manifest descriptor per entry (about 120 bytes; 500 entries is 60 KB, inside today's manifest sizes). Descriptors reveal
entry UUIDs and count, never labels.

**Admission.** `managedCredentialKinds` gains a prefix rule: a device receives `vault-entry/<uuid>` only when it is in that
entry's `delivery`. Defaults: Macs, when the authoring Mac's user ticks them (all of the owner's Macs pre-ticked on create);
`hydrangead` hosts per entry, never by default; phones never in v1. A guest device (`HYDRANGEA_NODE_TENANCY_PLAN.md` §3.9) would also
need its signed `credentials.receive` grant to name `vault-entry/*`, but V2 delivers nothing from the vault to a guest (tenancy
wave T3 sends it no credential message; §6.1.1, V3 adds the guest fill-event exception). `hydrangead`'s accept list gains the prefix. A new capability
bit `WireCapabilities.canHoldVaultEntries`, encoded only when true, is required before anything is sealed to a device, so an old
build never receives a record it would store as an opaque unknown kind.

**Sealing.** Each record is a `SealedCredentialBox` to the recipient's sealing key, kind as AAD, exactly as today. Because the
existing AAD omits `updatedAt` (§2), the plaintext carries `id`, `version` and `clock`, and the receiver refuses a record whose
plaintext disagrees with the clear `kind` and `updatedAt`, or whose version is not newer than what it holds. That closes the
replay-and-redate hole for vault kinds without a wire change.

**Arrival: hold unless auto-accepted.** An entry, or a new version of one, arriving from another device is stored at once (it is
sealed, and its sender chose this device) but classified against the version held:
- *Narrowing* (grant to per-use or disabled, a binding removed, limits lowered, a device or executor removed, a device's
  `autoAccept` turned off, the lease shortened) applies at once, from any holder that may author.
- *Rotation* (a new secret, username or TOTP seed under unchanged bindings and grant) applies at once, from any holder that may
  author, and is audited.
- *Widening* (a new entry, a binding added or relaxed to registrable-domain, per-use to standing, limits raised, an executor,
  device, product or lower tier added, a device added to `delivery` or its `autoAccept` turned on (V2-D9), `revealUsername` turned
  on) is **held**: the entry keeps its previous fillability (a new entry is not fillable and not listed to agents) until
  confirmed on this device.

A held change is confirmed in the receiving Mac's Mesh Viewer (Confirm and Dismiss, the Track S pattern) or with `hydrangead vault
confirm <id>` for that daemon's own copy. *Long-term design:* a change applies without confirmation when it was authored on a
**member Mac** (a user-facing device): `authoredBy` verifies against a device in this device's roster with member trust, kind
`mac` and control scope (never a tenancy-plan guest, whatever kind it declares), and the entry's `delivery` marks this device
`autoAccept`; a widening authored by any `hydrangead` (its authoring CLI included) is held on every receiver, `autoAccept` or not,
until confirmed on a Mac, and confirming re-signs it as that Mac's version, which would then auto-apply where `autoAccept` is
set. **V2 ships the strict rule (V2-D8):** no new entry or widening applies automatically, so every one is held on every receiver
until confirmed there, and `autoAccept` is honoured for no author, a member Mac included; the auto-apply path is not built, and
the design above returns only if V2-D8 is revisited (when the mesh protects a pinned device's kind; §6.1.3, table P). A guest never
authors: its credential records, vault entries included, are dropped (`HYDRANGEA_NODE_TENANCY_PLAN.md` §3.9).

**Unpaired authors (V2-D7).** Versions authored by a device that is later unpaired stay in force on every device that applied
them; unpairing re-checks nothing already held. New versions, withdrawals and deletions from that device are refused (§6.1.3,
rows A2, S3, T3).

*Why.* Under standing grants a widening is the most dangerous edit there is: one compromised device that could rebind a bank login
to an attacker origin, or flip it to standing on every peer, would turn the whole mesh into its executor. Holding makes a widening
need the user on each receiving device, as S2 and S3 hold `hostExecAutoApprove` and executable config. A headless device has no one
to confirm, which is exactly the case decision 2 exists for, so the designed escape hatch is the sender's explicit, signed,
per-device `autoAccept`, set on the Mac where the user authored the change and gated there by local authentication (Touch ID or
the login password through LocalAuthentication) for every widening; V2 does not ship it (V2-D8), so a headless device waits for
`hydrangead vault confirm`. Rotations apply at once because a stale password helps nobody and does not move authority.

**Conflicts.** Whole-record last writer wins by `(version, clock)`; the loser is kept in a local conflict item for 30 days, not in the entry's `history` (V2-D3,
§6.1.3: a received record is signed, so a receiver cannot add the loser to `history`, and the active record stays as signed), so two Macs
editing the same entry within seconds lose nothing that cannot be restored. A concurrent narrowing and widening resolve to the narrowing for
the fields it touches (a revocation is never lost to a race).

**Grant lease.** A standing grant carries `grantLease.expiresAt` (default 7 days). It is renewed by the heartbeat of any **member**
device other than the broker itself (a Mac, or a member `hydrangead`), not only by a human: each member signs, in its credential
manifest, a renewal naming the entry and the version it holds, and a broker that hears a renewal for its current version extends
the lease. A broker past the lease refuses standing fills (`grantLeaseExpired`) and offers per-use. This bounds how long an offline
or partitioned broker can keep filling after a revocation it has not heard, while a headless-only mesh of two or more member
daemons keeps unattended bots running with no Mac online. A lone broker with no other member reachable still expires. On top of the
lease, a standing grant carries an optional **hard expiry** the user sets (`limits.notAfter`, default none), which no heartbeat
extends, and a per-entry **kill switch** ("Disable now", a narrowing to `disabled` that applies at once from any holder). The
trade-off is in §10 Q2.

**Deletion and withdrawal.** Delete is `CredentialTombstone(kind: "vault-entry/<uuid>")`, with the existing resurrection-proof
merge. Removing one device from `delivery` sends that device a final sealed stub (version N+1, no secret, `delivery` without it);
it deletes the item and audits. The UI says plainly that a withdrawn device saw the secret, and offers "rotate at the site".
On a Mac, a deletion, a withdrawal, and an applied version that drops the old secret each first keep the previous copy as a
recently-deleted copy for 30 days (V2-D6, V2-D10; §6.1.3, rows O3 and T6).

**Audit: replicated, recommended.** Every broker decision (fill, refusal with its reason code, approval, hold, confirm, revoke,
lease expiry, circuit-breaker trip) is one audit event: entry ID, label digest, origin, executor, device, session, outcome, never a
secret or a username. Each device appends to a local hash chain signed by its identity key and publishes events on a new cast
channel `vault.audit` (stream, `minimumScope: .control`, 90-day retention, Macs and `hydrangead` hosts as subscribers). It is
filtered per recipient: members that advertise `canHoldVaultEntries` receive every event; a tenancy-plan guest, admitted when it
holds `credentials.receive`, would receive only the events for fills it requested or executed (`HYDRANGEA_NODE_TENANCY_PLAN.md`
§3.5, item 8), but V2 sends a guest no `vault.audit` event (§6.1.1 item 7; V3 adds the guest fill-event exception). Replicated
rather than local because the user must be able to see on their Mac what a headless broker did (drill D5), and a chain already
replicated cannot be quietly rewritten by a device compromised later. Phones get notifications for refusals and breaker trips only
(§10 Q3).

### 3.4 Fill-broker protocol

All of this lives in the hydrangea package (a new `HydrangeaVault` module over `HydrangeaProtocol`, `HydrangeaMesh` and
`HydrangeaToolServer`) and names no product.

**Agent-facing tools** (served by the tool endpoint when the host enables the vault; `HostTool` shapes):
- `credentials_list(origin?: String)` returns `[{handle, label?, kind, origins, usernameHint?, grant: standing | perUse, fillable,
  notFillableReason?}]`. Handles are `HMAC(sessionKey, entryID)`, valid for the session lease only, so they cannot be correlated
  across sessions or replayed from another. Held, disabled and lease-expired entries list with a reason or not at all.
- `credentials_fill(handle, target: {workspace, ref? | "focused"}, fields?: [username | password | totp], submit?: Bool)` returns
  `{outcome: filled | refused | awaitingApproval | handedToOperator, reason?, filled: [field], auditID}`. `fields` defaults to what
  the attested element calls for. `submit` defaults to true for a password fill (§10 Q5) because it shortens the window in which a
  filled field sits on screen.
- `credentials_request_operator(handle?, target, reason)` hands the workspace to the human with "log in to <label> on <origin>"
  (the `mac_vm_request_operator` path), for sites the checks refuse.
- There is no read, reveal, export, copy or "type this" verb, and none will be added. Tool input carries only a handle and a ref;
  output carries only an outcome and a reason code.
- *Two tool surfaces, one broker.* `hydrangead` and other SDK hosts serve the three tools from the SDK's `ToolEndpointServer`.
  Nucleic's own sessions get their tools through `MCPApprovalServer` and `NucleicToolEndpoint`, not `ToolEndpointServer`, so V7 adds
  the same three tools on the Nucleic side as thin adapters over the same `HydrangeaVault` broker, with the same private-result
  marker.
- *External agent gateway (owner, 2026-11-11).* The gateway's use case U6 (`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md` §5) consumes
  the three `credentials_*` tools unchanged. For a connector fill the broker runs on the member Mac hosting the lent workspace,
  and the gateway only forwards the request over a guest-to-Mac path (gateway G-W8); the gateway never holds a vault entry and its
  grant never includes `credentials.receive` for vault entries. A connector is a tool-endpoint identity for an entry's
  `grant.products`.

**Executor-facing contract.**
1. *Registration.* An executor holds an Ed25519 signing key and an X25519 sealing key, generated where it runs. Its record
   `{executorID, class, tier, signingKey, sealingKey, hostDeviceID, workspaceID?, version}` is signed by the hosting device's
   identity key and published on a cast channel `vault.executors` (state, keyed by executor ID). Nucleic's own classes
   (`nucleic.macos-guest-ax`, `nucleic.linux-guest-atspi`) are admitted automatically when their hosting device is a member Mac
   (member trust; a guest is never one, whatever kind it declares, `HYDRANGEA_NODE_TENANCY_PLAN.md` §3.4).
   Any other class (an agent product's) is admitted once per executor on an authoring device, comparing a fingerprint, like
   pairing.
2. *Attest.* The broker sends `vault_attest {nonce, target}`. The executor resolves the target in its own registry, never trusting
   the agent's description, and returns a signed `Attestation`:
   `{executorID, deviceID, workspaceID, nonce, at, app: {bundleID | executable, teamID?, signatureValid, pid, frontmost},
   page?: {topOrigin, frameOrigin, secureContext}, element: {role, subrole?, inputType?, autocomplete?, masked, valueReadable,
   length, focused, enabled, hitTestVisible, frame, windowID}, elementFingerprint}`.
3. *Decide* (below). On approval the broker sends `vault_fill {nonce, attestationDigest, fields: SealedCredentialBox to the
   executor's sealing key, AAD "hydrangea-vault-fill-v1|<nonce>|<attestationDigest>|<entryID>|<version>", submit}`.
4. *Fill.* The executor re-resolves the element, re-attests and requires the same fingerprint and a passing result (re-verify
   immediately before set), takes the workspace input lock, sets the value, reads back, optionally submits, watches (§3.5), zeroes
   its buffers, and returns a signed `FillReceipt {nonce, outcome, checks, watch}`.
5. *Channel.* Same device: in-process to the VM engine, then vsock to the guest, which only the hypervisor host can reach. Another
   device: an SDK live view `org.hydrangea.vault.fill` on the Noise-authenticated paired link, the pattern
   `org.hydrangea.workspace.lease` set. The view admits a device at control scope or a holder of the `credentials.receive` grant
   (scope floor `approve`); control scope is not required, so a guest broker or executor host can fill without being given control.
   The secret is sealed to the executor end to end, so the hosting device and any relay carry ciphertext only.

**The broker's decision** (in order; the first failure is the refusal reason, each a stable code):
1. `entryUnavailable`: missing, deleted, held on this device, or not delivered here.
2. `grantDisabled`; `perUse` raises an approval (below); `standing` continues. `grantLeaseExpired` past the lease.
3. `productNotAllowed` when the grant lists products and the session's tool-endpoint identity is not among them.
4. `executorNotAllowed`: unregistered, revoked, class or ID not in the grant, hosting device not in `grant.devices`, or tier below
   `minTier` (§3.6).
5. `attestationInvalid`: bad signature, nonce mismatch, older than 2 s, or the element is not in the attested app.
6. `originMismatch` / `originUnattested`: the frame origin and the top-level origin must each satisfy a binding (or `ssoOrigins` for
   the top), over https; registrable domain uses a bundled Public Suffix List snapshot; an app binding needs the bundle ID and a
   valid code signature with a matching team ID, or on Linux a root-owned executable path.
7. `fieldNotSecure` and its relatives (§3.5).
8. `rateLimited`, `outsideWindow`, `busy` (one concurrent fill per entry by default).
9. Release to that executor, for that element, once.

**Per-use approval.** An `ApprovalRequest` with tool name `credentials_fill`, title "Fill <label> on <origin> in <workspace>", risk
`.network` (so `isHigh` forces biometric on the phone and the Watch, with no ABI change; a new `Risk` case would not decode on
older phones), and `forbidsRememberedAllow` true, so no "Allow Always" is offered or honoured.

**Circuit breaker.** Three refusals of classes 6 or 7 within 10 minutes in one session suspend that session's vault access, audit
it, and notify the Macs. The session gets `refused: vaultSuspended` until the user resumes it. A misfill attempt is a signal about
the model, not just about the field.

**Transcript, logs and clipboard.**
- *Transcript.* The raw tool call and result go to the private stream exactly as a context-switch private turn does (CONTEXT_SWITCH
  §5.4): out of the transcript, durability lanes, mirrors, trace and summaries. The host renders a structured card from the audit
  event instead ("Filled login for GitHub (work) on github.com · ok"). `RunFinished.finalText` is untouched, since the agent never
  had a secret to repeat. Any product embedding the SDK gets this as a contract: `credentials_*` results carry a `private: true`
  marker that the SDK's event path honours.
- *Logs.* `CommandLabelRedaction` and the mesh-diagnostics redaction learn the vault tool names; broker logs carry entry ID prefixes
  and reason codes only (`vault: refused entry 3f2a… fieldNotSecure executor nucleic.macos-guest-ax/9c1d…`).
- *Clipboard.* Never. Executors must not touch NSPasteboard, X selections or the Wayland clipboard; a source scan test fails the
  build on any pasteboard symbol in the fill path.
- *Screenshots.* A filled secure field renders as bullets. During the watch window the host-side surface blanks the attested
  element's frame in any screenshot it returns if the element stops reporting masked.

### 3.5 Anti-misfill checks

Each check is evaluated twice: at attestation, and again inside the executor immediately before set. The rules below are what V0
measured (2026-11-10; [VAULT_V0_RESULTS](../../docs/spikes/VAULT_V0_RESULTS.md)), on Safari and macOS 27.0, Chrome for Testing 156 and
Firefox 159 on macOS, and Firefox ESR 140 and Chromium 149 on Linux (GNOME, Wayland, arm64). Other versions, platforms and browsers
were not run.

| Check | Rule | Refusal |
|---|---|---|
| Secure field | The role or subrole is the primary attestation. macOS: `AXTextField` with subrole `AXSecureTextField` (Safari, Chrome, Firefox, including a cross-origin iframe, `autocomplete=off` and a closed shadow root). Linux: role `password text` (Firefox and Chromium, same cases). DOM: `input type=password`, for DOM-capable executors only | `fieldNotSecure` |
| Not a plain field | refuse `AXTextField` with no subrole, `AXSearchField`, `AXTextArea`, combo boxes, `contenteditable`, AT-SPI `text`/`entry` for secret fields. A CSS look-alike (`type=text` with `-webkit-text-security`) is `AXTextField` with no subrole on macOS and `entry` on Linux, so it is refused here | `fieldNotSecure` |
| Masked now | the value reads back as empty or bullets with the right length (U+2022 on macOS and in Chromium, U+25CF in Firefox on Linux). This check cannot identify a look-alike: Firefox on both platforms and Chromium on Linux return bullets for the CSS-masked field, while Safari and Chrome on macOS return plaintext. So it never substitutes for the role check. It does catch a shown field: the show-password toggle flips the role or subrole live and the value reads as plaintext | `fieldUnmasked` |
| Origin attested | from the field's ancestor web areas, never the address-bar text the agent can edit; the nearest web area is the frame and the outermost is the top document, and both are read, so a cross-origin iframe works. macOS: `AXURL` on `AXWebArea`. Linux: `DocURL` on the `document web` node in Firefox, and `URI` in Chromium (its `DocURL` is empty); the executor reads `DocURL`, falls back to `URI` for the Chromium toolkit only, and records which key it used. A field with no web-area ancestor (an address bar, `AXComboBox` `urlbar-input`, the Chromium omnibox) is refused | `originUnattested` |
| Real app | the process identity is read from the pid and compared with an allowlist. macOS: `AXUIElementGetPid`, bundle ID, and a code signature matched against a designated requirement: Safari by Apple anchor plus identifier (an Apple platform binary with no team ID, run from the App cryptex path), Firefox by team `43AQ936H96`, Google Chrome by Google's team (to record on a real Chrome). Chrome for Testing has no team ID and is refused, as is any other build. V0 called `SecCodeCheckValidity` with no requirement, so the requirements are inferred from the fields read, not evaluated. Linux: the a11y bus connection's process ID, then `/proc/<pid>/exe` against an allowlist (`/usr/lib/firefox-esr/firefox-esr`, `/usr/lib/chromium/chromium` were read); there is no code signature, so this is weaker than macOS, and the paths' root ownership was not checked | `appUnverified` |
| Foreground and visible | evaluated before focusing, before the set or the typing, and after. macOS: the frontmost app from a fresh query (system-wide `AXFocusedApplication` or the app's `AXFrontmost`, not a long-lived `NSWorkspace` read), the window `AXMain` and not `AXMinimized`, the application's `AXFocusedUIElement` `CFEqual` to the attested field, and the hit-test at the field's centre returning it or a descendant. The field's own `AXFocused` is not evidence: it stayed `true` while Safari's "Save Password?" sheet took the keys. Linux: the frame state `active` plus the element state `focused`; Chromium sets `focused` asynchronously, 0.3 to 0.5 s after `GrabFocus`, so the executor waits for the focus event and re-reads. `showing` and `visible` prove nothing (a minimised or covered window keeps both, with no `iconified` state), and element `focused` alone is not enough (Chromium sets it inside a minimised window). Occlusion and off-screen need the compositor geometry helper or a hit-test, which AT-SPI states cannot give. The Linux gate is shown necessary, not sufficient | `notVisible` |
| Same element | the fingerprint (pid, URL chain, DOM identifier, frame, and on macOS the window ID and AX element hash) at fill equals the attested one. The AX hash is stable within a page load and changes on reload, and Firefox on macOS replaces the element on every show-password flip, so an invalidated element counts as a watch trip, not only as a mismatch | `elementChanged` |
| No pixel typing | the secret never travels through `mac_vm_computer` `type` or host HID; `type` text stays agent-visible tool input | (structural) |
| Read-back | after set, the length matches and the value is still unreadable; otherwise clear the field and refuse. This proves length and masking only: on macOS, AX read-back shows bullets of the right length whether or not the page's framework took the value, unless a render loop reverts it, and on Linux Firefox returned success from `SetTextContents` with no change at all | `fieldUnmasked` |
| Watch | for 15 s or until navigation (V0 proposes until navigation, capped, §10 Q24), re-resolve the field on every tick by top URL plus nearest URL plus DOM identifier plus frame, and clear it, audit it and count it with the breaker when the role or subrole changes, the value turns readable, or the attested element is invalidated or replaced | `watchTripped` |

**What the checks do not cover (measured).** Any same-user process with Accessibility (macOS) or an AT-SPI client (Linux), which
includes the guest agent the model drives, can press the page's own show-password control and read the value: macOS `ax_press`
then `AXValue`, Linux `DoAction` then `Text`. The watch only reacts after the flip, and once the field is shown a screenshot shows
the plaintext too. No browser policy covers it. Today's `ax_dump` returns `value` verbatim, so the model's normal tool would read
it. The proposed answer is in §8 item 9 (approved 2026-11-10; redact the value of any element the executor filled, by fingerprint, for the life of
the page, and blank screenshots by the same fingerprint) and §10 Q20 (refuse the toggle during the watch).

**Username.** Non-secret, so it may fill a plain `AXTextField` or `input type=email|text`, but only after the same origin, app,
foreground and same-element checks, so a username cannot be planted into another site's search box to probe accounts.

**TOTP.** Codes are generated by the broker (RFC 6238); the seed never leaves the vault. One-time-code fields are often plain text,
so a TOTP fill may target a non-masked field only when the origin matches and either the field declares `autocomplete=one-time-code`
(visible to DOM-capable executors) or a password fill for the same entry succeeded on the same origin and window in the previous 5
minutes, and the field is not a search field. A leaked code is valid for one period; the seed is the asset, and it never moves.
V0 confirmed that `autocomplete` is not exposed through AT-SPI (full attribute list dumped, both Linux browsers) and not found
through macOS Accessibility under the attribute names queried (`AXInputType`, `AXDOMInputType`, `AXAutocompleteValue`; the full
list was not enumerated), so only a DOM-capable executor sees `one-time-code`.

**Fallback.** Any refusal the user might want to override is offered as operator handoff, never as a weaker fill mode.

### 3.6 Assurance tiers

The executor's checks constrain the paths it controls. They cannot stop code running beside the browser as the same user from
reading the DOM (DevTools, `do JavaScript` through Apple Events, a `javascript:` URL, an extension). So each workspace is classed,
and the grant's `minTier` decides where it may fill.

| Tier | Workspace | What holds | Default use |
|---|---|---|---|
| A, sealed executor | an executor-owned browser (§4.4) the agent drives only through a constrained action API; no script, no DevTools, secure fields blanked in screenshots | the agent has no path to the value short of an executor bug or a site that echoes it | strongest; optional wave |
| B, hardened guest | a VM whose session has no exec tool into it; the guest user is not an admin, SIP on; a managed profile (a configuration profile, not dropped files) sets the per-product browser keys below and blocks Terminal, Script Editor and `osascript` | every check in §3.5, with the casual read-back paths closed; residual GUI bypasses are R2 and the open paths listed below | **default `minTier` for standing grants** |
| C, open guest | a VM where the agent has `mac_vm_exec`, or any guest without the profile | §3.5 still stops visible and plain fields, but a determined agent can read a filled value back | per-use only; the approval card says so |

Tier is a property of the executor registration (`tier`) plus the workspace's current state (the VM engine reports whether an exec
tool is bound for the session and whether the profile is installed); the broker reads both at decision time.

**The Tier B base (owner decision g).** Tier B on macOS is a separate hardened base image, not a change to today's base: the
auto-login `agent` user is not an admin, and a lockdown profile disables DevTools, JavaScript from Apple Events and scripting
(Terminal, Script Editor, `osascript`), and the session gets no exec tool into the VM. A session that holds a standing-grant fill
boots its macOS VM from this base; every other session keeps today's base, whose admin `agent` user (§2) leaves it at Tier C. Built
in wave V5b. V0 confirmed today's macOS base is Tier C: the `agent` user is an admin with passwordless `sudo`, and processes started
through `mac_vm_exec` inherit the guest agent's Accessibility, Post Event and Listen Event grants, so they can rewrite every key
below. No Linux Tier B base exists and the plan defines Tier B for macOS only (decision g): today's Linux base puts `agent` in groups
`sudo` and `input` with `NOPASSWD:ALL`, so as built it is Tier C, and the V6 executor reports Tier C until a hardened Linux base exists
(§10 Q17, Q19).

**Tier B keys, as measured (V0, 2026-11-10).** Every key below was forced on the guest and its effect on the named read-back path was
tested with the key unset and then set.

| Product (measured version) | Key | Closes | Notes |
|---|---|---|---|
| Safari (macOS 27.0) | `com.apple.Safari` `AllowJavaScriptFromAppleEvents=false` | `do JavaScript` through Apple Events | with the key unset, a same-user process turned it on by writing Safari's container preferences (no password prompt) and read the value; forced, it stayed blocked with the container preference still true |
| Safari | `IncludeDevelopMenu=false` | hides the Develop menu | `WebKitDeveloperExtrasEnabledPreferenceKey=false` and `AutoFillPasswords=false` were forced too, but their effect was not recorded |
| Chrome (Chrome for Testing 156) | `DeveloperToolsAvailability=2` | the DevTools UI, and Apple Events JavaScript | the build has no dedicated Apple Events policy; with the key unset, `browser.allow_javascript_apple_events=true` written into the profile enabled it |
| Chrome | `RemoteDebuggingAllowed=false` | `--remote-debugging-port` (the port is not opened) | only the product's own policy domain applies, below |
| Firefox 159 (macOS) | `EnterprisePoliciesEnabled=true` plus `DisableDeveloperTools=true` | the DevTools UI, the debugger server, and the WebDriver BiDi port (`--remote-debugging-port`) | Firefox 159's policy code locks `remote.policy.disabled` |
| Chromium 149 (Linux) | `/etc/chromium/policies/managed/` `DeveloperToolsAvailability=2`, `RemoteDebuggingAllowed=false` | the DevTools UI, and the debug port | measured with `--no-sandbox` (user namespaces are denied in the guest); Google Chrome on Linux was not run |
| Firefox ESR 140 (Linux) | `policies.json` `DisableDeveloperTools=true` | the DevTools UI and the debugger server (`--start-debugger-server`) | **does not close `--remote-debugging-port`**: WebDriver BiDi listened and read the filled value; `policies.json` refuses `remote.*` preferences and one autoconfig `lockPref` was rejected. Whether version or platform explains the difference from macOS 159 was not isolated |

**How the keys must be delivered.** As a configuration profile. On macOS, `sudo defaults write` into `/Library/Managed
Preferences/<domain>` silently created no file; copying a plist in worked and `CFPreferencesAppValueIsForced` reported `true`, but dropped
files are outside `mdmclient`'s control (whether they survive an `mdmclient` refresh was not tested). A non-admin user could not remove
or override them (a new non-admin user: `rm` and `touch` in the directory refused, a user-level `defaults write` left the forced value,
`sudo` asked for a password).

**The Chrome policy domain is per product.** Chrome for Testing read `com.google.ChromeForTesting`; its bundle-ID domain
`com.google.chrome.for.testing`, and `com.google.Chrome`, left `chrome://policy` at "No policies set". Google Chrome's domain,
`com.google.Chrome`, comes from Google's documentation and was not measured. So a second Chromium-family app under another domain
runs unlocked, and only browsers identified by code requirement (§3.5 Real app) may be fill targets.

**Read-back paths that stay open on Tier B, and what each needs.**
- *The page's own show-password control* (macOS `ax_press` or a click, Linux AT-SPI `DoAction`), then `ax_dump`'s `value` or a
  screenshot. Needs only Accessibility (macOS) or the AT-SPI bus (Linux), which the guest agent the model drives already has. No
  key covers it. Only the executor's watch (after the fact), value redaction and screenshot blanking by fingerprint (§8 item 9,
  §10 Q20) reduce it.
- *The TCC Automation consent prompt* (macOS). Apple Events from the exec context time out with no prompt, but from Terminal one
  prompt per target app appeared and was clicked Allow through computer use. It is no barrier to a computer-use agent unless the
  requesting apps are blocked (Terminal, Script Editor, `osascript`) or Automation is pre-denied by a PPPC profile (not tested,
  §10 Q25).
- *Same-user AT-SPI keystroke listeners* (Linux). A `register_keystroke_listener` client received the typed keys of the uinput
  fill (the unshifted ones it was registered for; a listener for every modifier mask was not run). No policy found; it is a property
  of GNOME's AT-SPI key forwarding, and closing it needs the agent unable to run a process in the desktop session.
- *Firefox ESR 140's remote-debugging port* (Linux), as in the table. Needs launch control or excluding ESR 140 (§10 Q18).
- *The browser's own save-password UI.* Safari's "Save Password?" sheet appears after a filled page navigates and shows the first
  character in clear (`S••••••••`), so a screenshot or `ax_dump` taken while it is up leaks one character; it also takes keystrokes
  (§3.7). Needs the browsers' password managers off (§10 Q21); the Safari key's effect was not recorded and the Chrome and Firefox
  equivalents were not tried.
- *Not tried, so not known to be closed:* the browsers' saved-password views (Passwords app, `chrome://password-manager`),
  `safaridriver`, extension installs, app blocking for Terminal, Script Editor and `osascript`, and the rest of the R2 red-team pass
  (print to PDF, crash reporter).

### 3.7 Executors

**Nucleic macOS guest agent** (`guest/NucleicVMAgent`, class `nucleic.macos-guest-ax`). New ops `vault_attest`, `vault_fill` and
`vault_watch`. `ax_dump` gains `bundleID`, `pid`, `url` on every web area, `domId`, window `main` and `minimized` and a frontmost
flag, so the agent can pick a target sensibly (the broker still re-attests); today's dump returns none of these. Attestation reads
`AXUIElementGetPid`, `NSRunningApplication.bundleIdentifier`, `SecCodeCopyGuestWithAttributes` plus `SecCodeCheckValidity` against a
designated requirement, the nearest enclosing and the top `AXWebArea`'s `AXURL`, subrole, value readability,
`kAXNumberOfCharactersAttribute`, the application's `AXFocusedUIElement`, window `AXMain` and `AXMinimized`, and
`AXUIElementCopyElementAtPosition` at the centre.

*Fill mode, as measured (V0).* The mode is chosen at attestation, per attested app, never inferred from a return code, because the
executor cannot see whether a web framework took an accessibility set: AX read-back shows bullets of the right length either way,
and `AXUIElementIsAttributeSettable(kAXValue)` is `true` on every web field, so the shipped `ax_set_value`'s settable check never
routes a web field to typing.
- Chrome (Chrome for Testing 156) and Firefox 159: `AXUIElementSetAttributeValue`. It succeeds, the page receives a trusted `input`
  event (no key events), and page (b)'s React-style controlled input took the value. It is
  element-targeted, so it cannot land in another element, but it does reach a background window (an AX set reached a background
  Chrome). Real React and Vue and pages that listen for key events were not run.
- Safari: in-guest typing with `CGEventPostToPid` to the attested pid. A set on a secure field changes the DOM value but fires no
  `input` event, so the controlled input reverts to its state, and on a plain field an unfocused set returns `success` and does
  nothing.
- `CGEventPostToPid` worked in all three browsers with trusted events and updated the controlled input (about 60 ms per character
  untuned, measured on Safari: 20 characters in 1.27 s). It needs Accessibility and Post Event access; whether Input Monitoring is
  also needed was not isolated.
- **Aiming keys at a pid does not protect against background apps.** `CGEventPostToPid` delivered to Safari, Chrome and Firefox while
  each was in the background, and an AX set reached a background Chrome. Keys follow the target app's focused element, and in
  Safari they went three times into the "Save Password?" sheet's plain username field while the attested field still reported
  `AXFocused=true`. So the gate in §3.5 is required, checked before focusing, before the fill and after it (ideally per keystroke,
  one AX call each; its cost was not measured), and the field's own `AXFocused` is not part of it.
- *Focusing is a step with side effects.* Setting `AXFocused` de-minimised and raised a minimised Safari window and once activated
  Safari. The executor checks the foreground before focusing and refuses rather than letting the focus call bring a background or
  minimised window forward.

If the app exposes no accessible secure field the executor can attest, there is no fill: the outcome is operator handoff
(`credentials_request_operator`). The executor keys live in a root-owned file read by a privileged helper, which hands the AX
process only the one opened box per fill; on the Tier B base (non-admin guest user, SIP on), the agent cannot read the helper's
memory or files. On today's base the guest user is an admin with passwordless `sudo`, so it is Tier C.

**Host keystrokes: never for secrets (owner decision f).** Secrets are never typed through host-side synthetic keystrokes. Host HID
typing goes to whatever has focus in the guest, which the executor cannot pin between attestation and the last keystroke; it would
also put the secret into the host app's input path. A fill is set only by the guest accessibility agent after it attests the field
(including its in-guest `CGEventPostToPid` path, aimed at the attested process). The host's role is the input lock: while a fill
runs, the VM engine blocks every other computer-use action for that VM, so the agent cannot move focus mid-fill.

**Clarification of decision f (owner, 2026-11-10).** Decision f bans host-side synthetic keystrokes only. In-guest typing is
allowed: when a field cannot be set through accessibility (`AXUIElementSetAttributeValue` fails or a web form ignores it), the
guest agent may type into the attested process with `CGEventPostToPid`, after focusing the field, under the workspace input lock,
re-checking focus afterwards. If it still cannot attest and set the field, the outcome stays operator handoff.

**Linux AT-SPI agent** (`guest/nucleic-a11y-agent`, class `nucleic.linux-guest-atspi`). The same three ops, as measured by V0 on
Firefox ESR 140 and Chromium 149 under GNOME on Wayland.
- *Attestation.* Role `password text`. Origin from the ancestor `document web` nodes: `DocURL` in Firefox and `URI` in Chromium,
  nearest as the frame and outermost as the top. App identity from the a11y bus connection's unix process ID
  (`GetConnectionUnixProcessID`, the browser's main process), then `/proc/<pid>/exe` against an allowlist of browser paths.
  Foreground from the frame's `active` state plus the element's `focused` state, waiting for Chromium's asynchronous focus;
  `showing` and `visible` prove nothing. Today's `ax_dump` picks the app by a substring match on the geometry helper's window
  title, else the first app with an `active` window, else the first application, so V6 selects the active frame instead.
- *Fill.* `SetTextContents` does not work in either browser: Firefox ESR 140 returns success and changes nothing (no value, no
  event, not even in the chrome URL bar), and Chromium 149 exposes no `EditableText` interface on inputs (`UnknownMethod`). The
  shipped `ax_set_value` therefore reports `{"ok":true}` with no effect on Firefox (see "Found during V0" in §9). `xdotool` cannot
  reach the Wayland-native browsers and `wtype` needs `zwp_virtual_keyboard`, which Mutter does not offer. The one working path is
  in-guest typing through a kernel input device (`ydotool`, uinput, root or group `input`) after an AT-SPI `GrabFocus`. It worked
  on all six test pages in both browsers with trusted events, including the React-style controlled input and the cross-origin
  iframe, and the typed length matched on read-back.
- *The typing path is not process-targeted.* uinput keys go to whatever surface the compositor has focused. A `GrabFocus` into a
  background window returns `true` but does not focus the element, and the typed string then landed in the other browser's
  field. A minimised Chromium reports the element `focused` while its window is not `active`. So the fill needs the workspace
  input lock and the focus check (frame `active` and element `focused`) immediately before and after, with an unavoidable small
  race between the check and the keys, and a clear-and-refuse when the after-check fails. No browser popup taking the keys was run
  on Linux, so the gate is not shown sufficient.
- *Key and helper.* The agent binds vsock only, like today. The uinput typing runs in a socket-activated root helper that holds the
  key; how the helper authenticates a same-uid caller is open (§8 item 9). The AT-SPI client itself must be on the session's
  accessibility bus, so it stays the session user; only the key and the typing helper can move to another user (§10 Q19). Today the
  agent runs as `agent`, the same user as the browsers, with `NOPASSWD:ALL`.
- *Platform notes.* Unprivileged user namespaces are denied in this guest, so Chromium needs `--no-sandbox` and Firefox runs with a
  reduced sandbox. A same-user AT-SPI keystroke listener received the unshifted typed keys (§3.6), so on a guest where the agent can
  run code as the desktop user the typing path leaks the secret.

**Optional host-side browser executor** (class `hydrangea.browser`, Tier A; §4 wave V9). Playwright driving WebKit or Chromium
*outside* the agent container: on the host, in a dedicated VM, or in the guest under a separate user. It attests origin, frame and
`input type`/`autocomplete` straight from the DOM, fills with `fill()`, and exposes to the agent only `navigate`, `click(ref)`,
`type(ref, nonSecretText)`, `screenshot` (secure fields blanked) and `snapshot` (DOM roles, never `value` of password inputs). No
`evaluate`, no DevTools protocol for the agent. It is the only tier where a standing grant holds against an agent that would try
anything, and the natural executor for an agent product without VMs.

**Admission contract for an agent product's executor.**
1. It runs outside the agent's process, user and container, and the agent cannot read its keys or memory.
2. It registers through a hosting device that signs its record and declares its tier honestly; the owner admits it once on an
   authoring device.
3. It implements `vault_attest`, `vault_fill` and `vault_watch` with every §3.5 check, re-verify-then-set, read-back, watch, and
   zeroing.
4. It never writes a secret to a clipboard, a log, a screenshot, a file or any channel the agent reads, and returns only signed
   receipts.
5. It passes the conformance suite the SDK ships (`HydrangeaVaultExecutorConformance`): fake pages and AX trees for every
   refusal in §3.5 and §5 drills D2 and D3.

### 3.8 Surfaces

- **Mac UI (Nucleic).** Settings, Passwords: the list, add and edit (label, kind, username, secret, TOTP via QR or text, bindings
  with an exact-host or registrable-domain switch, delivery devices with `autoAccept`, grant mode, `minTier`, limits, lease). Viewing
  a secret on the Mac needs local authentication; agents never can. The per-use approval card. The Mesh Viewer gains a Vault
  section: held arrivals (Confirm and Dismiss), executors awaiting admission, the audit feed across devices, breaker trips with
  Resume, and "Revoke all standing grants", which issues a narrowing version of every entry mesh-wide.
- **`hydrangead`.** The CLI and control verbs in §3.2; a `vault:` line per decision in the node log; a footprint field
  `vaultEntries=` printed when non-zero.
- **Kill switch.** `hydrangea.vault.enabled` (node configuration; app key `nucleic.vault.enabled`, classified `local` in S2's
  registry). Off: no tools served, no fills, entries stay stored and replicating. The tools are also absent from a session whose
  host has no admitted executor.

## 4. Companion item (approved 2026-11-10, after V3): no plaintext credentials in the container

The vault keeps website logins out of the agent, but today's provider and git credentials are still plaintext next to it (§2): the
Claude OAuth token in env, the Codex and Grok `auth.json` including refresh tokens, the GitHub token in a file and `GH_TOKEN`, SSH
key files. A model that would try to exfiltrate a vault password can already exfiltrate a long-lived GitHub token or a refresh
token, and with unrestricted egress it can send anything it reads, including a session cookie a fill produced. Without this item
the vault is not the weakest link in the box, so its guarantees hold for vault secrets only, not for the user's accounts overall.

| Item | Change | Days |
|---|---|---|
| E1 Claude | containers get a placeholder token; `ClaudeTokenProxy` already replaces `Authorization` per request (KG obs 2369), and the translated lane already proves the placeholder pattern; add inbound authentication on the proxy listener (a per-container secret) so reachability is no longer the boundary | 2 |
| E2 Codex and Grok | placeholder `auth.json` (no refresh token) plus a host proxy that attaches the access token and refreshes on the host, under the existing `CredentialRefreshLease` | 4 |
| E3 GitHub | per-session short-lived, repo-scoped tokens (GitHub App installation tokens or fine-grained tokens minted per session), and SSH signing through an ssh-agent socket on the control relay so key files never enter the container | 5 |
| E4 Egress | a per-session egress policy on the container's NAT: default allow with DNS and connection tracing (C3), and an allowlist mode that bound sessions and Tier B VMs can require | 6 |

About 17 eng-days, independent of the vault waves except that E4's allowlist mode strengthens Tier B.

**Status (owner, 2026-11-10): GO,** after V3, all four items, E1 first, each riding with the related work §6 names (E2 with platform
open question 8, E3 with the S5 follow-up, E4 with C3's A5 DNS wiring). Open question 8 is decided: the owner's own member
`hydrangead` hosts and runner boxes may take the refresh lease and send rotations back sealed, so E2's host proxy and
`CredentialRefreshLease` serve those hosts too, while guests stay access-only with the granting Mac re-sealing before expiry.

**Update (owner, 2026-11-11; decisions D1, D4).** E1 is built right after V3, with its per-container proxy secret built in the next
wave; that secret is also the per-container admission key left open by the token proxy fix `3af79a31d4`. This supersedes "E1 after
V8" wherever it is written, here and in §6. E1 (2) and E4 (6) are counted in the platform total with Track G
(`HYDRANGEA_EXTERNAL_AGENT_GATEWAY_PLAN.md`), because gateway G4 and G7 need them, and so leave the optional list; E2 (4) and E3 (5)
stay optional. E4's allowlist mode is the default for guest-started (tainted) sessions. E1 covers Claude only, so until E2 and E3
land a tainted session runs the Claude backend only and receives no GitHub token.

**E1 status (2026-11-15): BUILT in `d74ce3247` (2026-11-15), on `nucleic/tidy-coral-lynx-jkxd`; not on `dev` until the owner
squashes this branch. The owner's drills (§4.1.9) have not been run.** The commit changes 36 files (9,523 lines added, 355
removed); its message states what was verified on macOS and on Linux, what is not in E1 (Linux and Windows hosts, the daemon,
Codex, Grok and GitHub files, MCP secrets) and the defects older than E1 that wait for the hardening slice H1. Where the code
differs from §4.1's text, §4.1 has dated "as built" notes; E1's supervisor decisions made during the build and the fix rounds
are E1-D20 to E1-D27, and what is open is in §4.1.14. Next: the hardening slice H1, then tenancy T5a. *As written before the
build:* broken down in §4.1 (PLANNED, not built; the next item built; 5.5 eng-days against the 2 above,
accepted by the owner's standing decision of 2026-11-15 'Accept; size at breakdown', so E1 counts 5.5 and E1 to E4 count 20.5
instead of 17). The owner answered E1's questions on 2026-11-15 (decision ac, §10 items 52 to 56): E1's two public declarations are
approved (§8); the daemon's model proxy comes with the proxy-secret wave (E1-Q1); other providers' keys leave per-session Claude
containers in E1 (E1-Q2); MCP servers' secrets stay for E3 (E1-Q4, an open exposure); Anthropic API keys wait for E2 (E1-Q3, the
default, not asked). E1 was then built as planned: two parts written edit-only, then integration on macOS and Linux and
adversarial reviews (five rounds instead of the two planned). The order is E1, the hardening slice H1 (§4.1.14), tenancy T5a,
V4, then tenancy T5b, with the proxy-secret wave and E4 built before T5b; where exactly they
fall between V4 and T5b is the supervisor's to place (§6).

### 4.1 E1 work breakdown (2026-11-15)

**Status 2026-11-15: BUILT, drills not yet run.** Built in `d74ce3247` ("E1: a Claude container holds no login; a session home
is re-checked"; 36 files, 9,523 lines added and 355 removed: 16 app source files, one of them new; 3 plugin source files, one of
them new; 12 app test files and 5 plugin test files), on `nucleic/tidy-coral-lynx-jkxd`. It is not on `dev`: the owner squashes
this branch. Verified as the commit message says. On macOS on that tree: the app's full suite, 4,883 Swift Testing tests and 136
XCTest with the one known issue; the affected suites three more times (783 tests); the iOS scheme builds; the `hydrangea`
package's full suite on the tree before the last round, which changed no file of that package: 6,499 and 43, with one
load-sensitive test that passes alone; the plugin's 245 tests five times. On Linux: the app's core target compiles on this tree
(its test target does not exist on Linux); the plugin's 245 tests five times and its three nearest targets on the tree before the
last round; all 29 modules, 6,646 and 36, on the tree after the first fix round. Convergence 553 PASS, 0 DRIFT; ABI fixtures 545
of 545; purity 186 hits with 8 unclassified, unchanged. **The owner's drills (§4.1.9) have not been run:** E1-O1 to E1-O3 and
E1-O5 need a Mac with a real login and a container service; E1-O4 belongs to Part D, which is not built. Before relying on E1 the
owner runs them, including one day with the path rule in log-only mode (E1-O2). Part D (§4.1.7) is not built and is not
affected; E1 took five review rounds (two on the build, then one on each of three fix rounds) against the two planned, and §4.1.12
is not re-estimated.

**What a user has after E1.** On a Mac with the token-proxy setting on (the default), a Claude container for a genuine model with
the subscription login holds no Claude credential: the token variable carries `ClaudeProxiedLogin.standIn`, the real token is
not in the container's `ContainerSpec.env` at all (E1-D20, which reverses E1-D17), no login file is written into or read from a
session home, and the seeded settings and `.claude.json` lose a closed list of credential, endpoint, proxy and helper keys. The
proxy puts the bearer in per request; only `POST /v1/messages` goes upstream. A turn is refused, never run on the token, when the
proxy is not relayed or not listening. A session home is a real directory of this user at both of its names, re-checked before
each host-side step of turn setup; a changed home refuses the turn and a refusal never becomes a host run. With the setting off,
or on a host that has no container proxy (Linux `nucleicd`, Windows), the predicate `claudeContainerLoginProxied` is false and
the container receives the access token as before E1, except that a login file in a home is removed unread and nothing is read
back, the session-home check and the link rules for the SSH and Git files apply, and the monitor and the MCP probe never receive a
credential variable (E1-D23). **What the commit leaves open:** three defects older than E1, closed together by the next slice H1
(every host-side step under a session home made descriptor-relative); Codex, Grok and GitHub files in a home (E2, E3); MCP
secrets (E3); the daemon's containers and containers on Linux and Windows hosts (the proxy-secret wave); requests of another
provider that wait on the Claude token fetch; six comments in other files that still name a deleted function (§4.1.14).

The text below this block, from the paragraph "Status as written" on, is the frozen plan, written before the code. Where the code
differs, a note marked "As built (`d74ce3247`, 2026-11-15)" sits beside the frozen text and states the code's rule; where a
review finding or a decision caused the difference, the note names it. The five review rounds are cited as **review 1** (the
hostile container: M1 to M4, S1 to S7), **review 2** (availability: R2-M1, S1 to S10, and its additions to the owner's drills),
**review 3** (the fix round: W1 and should-fix 1 to 8), **review 4** (round 2: M1, M2, S-a to S-d) and **review 5** (round 3:
R3-1 to R3-3 and its should-fixes, not fixed in E1, §4.1.14); a finding is cited like "review 1 M1", "review 2 S4", "review 3 W1",
"review 3 should-fix 6", "review 4 M2", "review 5 R3-1". The findings are in a working note outside the repository; each note
below states the rule itself. The code's comments call the frozen rows "table ES", "row ER7" and so on, and "E1-D16" and so on,
as this subsection does.

**Status as written (frozen): PLANNED, written 2026-11-15, revised after a critic pass and experiment P0; not built; owner questions E1-Q1 to E1-Q5
answered or defaulted 2026-11-15 (§4.1.13, decision ac); E1's two public declarations approved (§8); being built from 2026-11-15
(two parts written edit-only, then integration on macOS and Linux and two adversarial reviews).** Written against
`nucleic/tidy-coral-lynx-jkxd` at `1c9034fd6`; every fact below was re-read there, with the file and line where it matters (lines
move; symbols are the authority). App paths are under `Sources/NucleicCore/`, plugin paths under
`hydrangea/Plugins/HydrangeaPluginClaude/`, daemon paths under `hydrangea/Sources/HydrangeadCore/`. Each part is dispatched as
"implement part A (or B) of the E1 work breakdown"; an implementer reads §4 and this subsection. Implementers do not build: one
worker builds the result on the Mac and on Linux (a scratch container).

The parts are **A** (plugin) and **B** (app). **Part D** (a model proxy for `hydrangead`) is specified in §4.1.7 as a ready
option and is not in E1 unless the owner chooses it (E1-Q1). Experiment **P0** is done (§4.1.3). Row names in this subsection are
its own: tables **ES** (what a Claude container spawn gets), **ER** (what the token proxy does with a request), **EP** (paths),
**EH** (the session home), **EA** (the attacker); log lines **LE1-1 to LE1-8**; owner drills **E1-O1 to E1-O4**; owner questions
**E1-Q1 to E1-Q5**; supervisor decisions **E1-D1 to E1-D19** (§4.1.14). The draft's labels (F1 to F7, S1 to S9, R1 to R8, P1 to
P4, D-1 to D-6, its E1-Q1 to E1-Q7, O1 to O4) are not used; the critic's items appear as M1 to M6 and S1 to S9 only in §4.1.14's
mapping.

**Live exposure in today's builds, which E1 closes.** Every Claude container turn writes the user's full Claude login, refresh
token included, as `.credentials.json` into the session's home, a directory mounted read-write into the container, and removes it
only after the broker has finished (a refresh can keep it there for seconds); anything still running in that container, or any
other session of a shared control container, can copy it. The app also reads a "newer" login file back from that home into its
Keychain item, after every turn and before each export, and the credential mesh seals that item to every device: a hostile
container can plant its own account's login with a far-future expiry and replace the user's login on every device of the mesh.
The real access token sits in the agent's environment, readable by every process in the container. And the seeded copies of the
user's `~/.claude/settings.json`, `settings.local.json` and `~/.claude.json` can carry Anthropic keys, a key helper or another
endpoint. **What remains after E1:** Codex and Grok login files (with refresh tokens) until E2; the GitHub token and SSH keys until
E3; the daemon's containers (an access token, no refresh token) until Part D; Linux `nucleicd` and Windows hosts, which have no
container proxy and keep handing the access token to their containers (row ES4); and the subscription itself, usable through the
proxy from inside the container for as long as the session's lease lives (§4.1.10).

#### 4.1.1 What E1 delivers, and what it does not

After E1, on a Mac, for a container the app starts for a Claude session on a genuine Claude model with the subscription login and
the token-proxy setting on (`nucleic.claude.tokenProxy`, the default), a person can check each of these:

1. No Claude or Anthropic credential is in the container: not in the agent's environment (`env`, `/proc/*/environ`,
   `/proc/1/environ`), not in the process list (`ps -eww`), not in any file of the session's home at any moment, between turns
   included: no `.credentials.json`, no Anthropic key, key helper or endpoint in the `env` of `settings.json` or
   `settings.local.json`, no `primaryApiKey` in `.claude.json`. Codex, Grok and GitHub files remain until E2 and E3; MCP servers'
   secrets remain (E1-Q4).
2. `CLAUDE_CODE_OAUTH_TOKEN` holds a fixed, public, meaningless stand-in (`ClaudeProxiedLogin.standIn`), never the lease key and
   never anything secret. `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` is set whenever the stand-in is.
3. Claude still works: it talks to `http://127.0.0.1:9098`, the in-guest bridge forwards to the relayed proxy socket, and on the
   Mac `ClaudeTokenProxy` drops the stand-in and sets `Authorization: Bearer <fresh token>` from the broker on every request. The
   refresh token never leaves the broker.
4. Only `POST /v1/messages` reaches Anthropic through the container's listener; `HEAD /api/hello` is answered locally; anything
   else is refused locally (table EP), unless the owner has switched the path rule to log-only.
5. A request target that is not a single-`/` origin form, and any `CONNECT`, is refused before the token is read, on every
   listener; the upstream URL keeps the base's scheme, host and port (table ER).
6. A container can no longer change the Mac's Claude login: nothing reads a login file from a session home.
7. In a per-session Claude container, no other provider's key is present (`OPENAI_API_KEY`, `CODEX_API_KEY`, `XAI_API_KEY`,
   `GROK_CODE_XAI_API_KEY`, the forwarded ambient keys), under E1-Q2's default.
8. If the proxy cannot serve the container, the turn is refused with a message that carries no token; it never falls back to the
   plaintext token while the setting is on (table ES).
9. On Windows, the variables the credential port produces never reach `container.create`'s configuration (PID 1's environment and
   WSL's container record); they still reach each exec.
10. The app answers one predicate for tenancy T5, `ContainerServiceSettings.claudeContainerLoginProxied` (§4.1.11).

*As built (`d74ce3247`, 2026-11-15), items 1 to 10.*
- **Item 1** also holds for the app's own record of the spawn: while the predicate is true the real token is not in
  `ContainerSpec.env` either (shared or per-session container), so a host-side exec that takes the spec's environment cannot hand
  it to the container (E1-D20; review 1 M1 and M2). "In any file of the home at any moment" holds from the home check of each
  turn's setup: a login file the container plants during a turn stays until the next turn's setup removes it unread (row EH1);
  nothing reads it.
- **Item 7** holds only while the predicate is true (E1-D23): a per-session Claude container then gets no other provider's key;
  with the predicate false the port stages what it did before E1, other providers' keys included.
- **Item 8:** the refusal messages are as frozen; the app adds a second refusal that is not in this list: a turn whose session
  home fails its directory check is not started on any placement (§4.1.4, "The session-home check").
- **Item 10:** the predicate is declared as frozen (`Project.swift`) and is also injected into the credential port as
  `NucleicCredentialPort.Sources.claudeContainerLoginProxied` (default: the setting), so the port and the plugin read the same
  rule.
- **The lever.** `nucleic.claude.tokenProxy` off, or a host with no container proxy, makes the predicate false. What then still
  applies: the removal of a login file from a home and no read-back (rule EH1), the session-home check, the link rules of the SSH
  and Git steps, the stripped environments of the monitor and the MCP probe, the broker's fast path and shielded refresh, the
  no-redirect and method-override rules of the proxy. What applies only while it is true: the port's empty staging, the removal
  of keys from seeded settings and `.claude.json` (EH2 to EH5), the removal of other providers' keys from a per-session
  container, and the proxied spawn (ES7) (E1-D23).

**What E1 does not deliver, and the wave that does.**

| Item | Where it goes | What stays meanwhile |
|---|---|---|
| Required admission on the container listener (`nucleic.claude.tokenProxy.requireLeaseKey`) and its preconditions | the proxy-secret wave (decision j, D4) | legacy admission: a request without a key, or with an unknown one, is admitted and logged `[legacy-admit]` (`ClaudeTokenProxy.swift:363-366`). Reachability stays the boundary: the guest's 127.0.0.1:9098 and, on the Mac, the 0600 socket file |
| `hydrangead` | Part D (§4.1.7), with the proxy-secret wave by default (E1-Q1) | `HydrangeadCredentialPort.agentEnvironment` puts the access token in `CLAUDE_CODE_OAUTH_TOKEN` for every placement (`HydrangeadRuntimeHost.swift:161-163`); no refresh token in the container |
| Linux `nucleicd`, Windows | not scheduled | row ES4: the access token in the exec environment, log line LE1-6. On Windows the lever defaults off (`Project.swift:684-688`), so row ES1 unless the user sets it |
| Anthropic API keys (Control's key in a shared control container, the daemon's `anthropic-api-key`) | E2's key-injecting proxy (E1-Q3) | plaintext `ANTHROPIC_API_KEY` (row ES2). A tainted session never runs in the shared container (tenancy TP2) |
| Codex and Grok `auth.json` (seeded, written back after turns) | E2 | unchanged |
| GitHub token, `GH_TOKEN`, SSH keys | E3 | unchanged; a tainted session receives none (tenancy TP6) |
| MCP servers' secrets: resolved values in the `claude` process environment (`mcpHarnessEnv`, `ClaudeCodeBackend.swift:1213-1216`) and `mcpServers` in the seeded `.claude.json` | E1-Q4 (default: later, with E3 or an item of its own) | unchanged |
| Egress policy | E4 | unrestricted NAT: an agent can relay its proxy to the outside while the container lives |
| Host runs (`.host` placement) | never | unchanged: the CLI runs as the user on the Mac |
| Translated SKUs | unchanged | the placeholder `ANTHROPIC_API_KEY=nucleic-translated`; no stand-in, no nonessential-traffic variable |

*As built (`d74ce3247`, 2026-11-15), what E1 does not deliver.* The rows stand. Three rows have a precision. The `Codex and Grok
auth.json` row: the app still reads `.codex/auth.json` and `.grok/auth.json` back from the home after each turn
(`syncCodexLoginBack`, `syncGrokLoginBack`) and adopts a newer file into the host's login; E1 removed this for Claude only, and
whether to keep it is E2's question (§4.1.14, open points 17 and 18). The `Host runs` row: a worktree and the project root are
read-write in a per-session container, so a `.claude/settings*.json` planted there acts on a later host run; whether host runs
filter it is not verified (open point 29). The `Linux nucleicd, Windows` row: the container's create call on Windows no longer
carries the credential variables (item 9), and the lever defaults off there. Not in this table and not delivered, found by the
reviews: three defects older than E1 in the handling of a session home, closed by the hardening slice H1 (open points 8 to 16).

#### 4.1.2 What exists today (at `1c9034fd6`)

T = E1 touches it (part named), R = relied on unchanged, D = Part D only.

| File | Symbol | T/R | What is there |
|---|---|---|---|
| `SessionController.swift` | `containerSpec`, `.claudeCode` case (1468-1474) | T (B) | `seedClaudeHomeTemplate`, then `exportLoginCredentials(into: writableHost)` (1472, genuine models only), then `ensureClaudeConfigFile` |
| same | `exportLoginCredentials(into:)` (2161-2163) | T (B) | `ClaudeLoginKeychain.reconcileAndExport(into:)`: the full login, 0600, into `<session>/claude-home/.credentials.json` |
| same | per-session mounts (1625-1629), shared mounts (1576-1597) | R | the home is mounted read-write at its host path; `CLAUDE_CONFIG_DIR` and `HOME` point at it. **A shared control container mounts the whole sessions directory read-write** (1580-1582): every session in it can read and write every other session's home |
| same | `seedClaudeHomeTemplate` (2070-2096), `claudeHomeSeedEntries` (2053-2056), `copySeedEntryIfMissing` (2100-2106) | T (B) | copies `settings.json` and `settings.local.json` as they are, only when missing; `FileManager.copyItem` copies a symlink as a link |
| same | `ensureClaudeConfigFile` (2130-2137), `claudeConfigSeed(fromHostConfig:)` (2142-2148) | T (B) | the host's `~/.claude.json` minus `projects`, written only when absent |
| same | `syncClaudeLoginBack()` (1917-1924), its call (4275-4277) | T (B) | after every turn of a sandboxed Claude session: `ClaudeLoginKeychain.writeBackIfNewer(fromContainerFile:)` |
| same | `preparedContainerSpec()` (1743-1754) | R | merges `NucleicCredentialPort.agentEnvironment(...)` into `ContainerSpec.env` |
| `Claude/ClaudeCredentialBroker.swift` | `prepareBody` (193-285), `recoverAfterFailedRefresh` (295-315) | T (B) | `defer { removeExportedCredential(from: home) }` (206); `reconcileAndExport(into: home)` at 212, 231, 256 and 298, all inside these two functions; returns the access token only |
| `Claude/ClaudeLoginKeychain.swift` | `writeBackIfNewer(fromContainerFile:)` (39-47), `shouldExport` (63-67), `reconcileAndExport(into:)` (95-103), `removeExportedCredential` (107-110), `shouldWriteBack` (54-56) | T (B) | `reconcileAndExport` starts with `writeBackIfNewer`: any valid file with a later `expiresAt` replaces the Keychain item. `shouldWriteBack` is also used by the mesh landing (`CredentialProvider.landUpdate`, `Sync/CredentialProvider.swift:179-181`) and by the broker's `persistRefreshed`, which call it and `write` directly, not `writeBackIfNewer` |
| `Runtime/NucleicCredentialPort.swift` | `agentEnvironment(for:placement:model:sharedContainer:)` (243-259), `containerCredentialEnvironment(sharedContainer:)` (266-283), `forwardedAmbientKeys` (45-48), `claudeEnvironmentOutcome` (305-375) | T (B) | every container gets the forwarded ambient keys and Codex's and Grok's API-key-mode keys whatever its backend; a Claude container then gets `CLAUDE_CODE_OAUTH_TOKEN` from the broker |
| `Claude/ClaudeCodeBackend+Nucleic.swift` | `ClaudeModelProxyHost.nucleic(...)` (502-523) | T (B) | `containerLeases` is non-nil whenever a registry exists, on every platform |
| `Claude/ApprovalServerRegistry.swift` | `acquireTokenProxyKeyed` (318-396), its `makeEntry` (341-358) | T (B) | `#if canImport(Network)`; elsewhere it answers `listening: false` (392-395). `makeEntry` builds `ClaudeTokenProxy` over `TranslatingUpstream.makeDispatching` with the default Anthropic upstream; `leaseKeyMode` is read at creation |
| `Project.swift` | `ContainerServiceSettings.claudeTokenProxyEnabled` (682-692), `claudeTokenProxyRequireLeaseKey` (705-709) | T (B) | default on, except on Windows, where an absent key reads false |
| `Container/Windows/WslcContainerEngine.swift` | `performStart` (97-127) | T (B) | passes `spec.env`, with the merged credential variables, to `container.create` (117-123); `exec` passes its own env per exec (170-190) |
| `hydrangea/Sources/HydrangeaWorkspaces/Lease/WorkspaceLeasePolicy.swift` | `WorkspaceLeaseOfferBuilder.portable(_:worktree:)` (125-151) | R | copies `container.env` into a `WorkspaceLeaseSpec` (137). Production callers: `AppStore.leaseOffer` for the agent's `linux_container` tool workspaces (`AppStore+HydrangeaNode.swift:953-973`) and `startLeasedAgentRun` (`:3092`), which nothing calls. No Claude session spec passes through it at `1c9034fd6` |
| `hydrangea/Sources/HydrangeaWorkspaces/Container/ContainerSpec.swift` | `ContainerSpec` (7) | R | no redacting description: `String(describing:)` of a spec prints its env |
| plugin `ClaudeModelProxy.swift` | `containerSpawnEnvironment`, genuine branch (247-263) | T (A) | sets `ANTHROPIC_BASE_URL` only if the lever is on, a socket is relayed, a non-blank token is staged, a provider exists and the lease is listening; **every failed condition leaves the real token in place and the CLI goes straight to Anthropic** |
| same | `ClaudeModelProxyHost` (11-60), `startContainerTokenProxy` (367-398), `applyLeaseKeyHeader` (421-425) | R (A), T (D) | the lease key travels in `ANTHROPIC_CUSTOM_HEADERS` as `X-Hydrangea-Proxy-Lease` |
| plugin `ClaudeTokenProxy.swift` | `serve(reader:writer:)` (516-560), the live `serve(_:writer:)` (614-726) | T (A) | both strip lease-key headers and lease-key bearers (539, 679), then, when `await tokenProvider()` answers non-empty, replace every `Authorization` (540-547, 684-688). No deadline on that await; `x-api-key` untouched; any path forwarded |
| same | `makeLiveUpstream(base:)` (966-1009) | T (A) | `URL(string: base + request.path)` (968); on failure `ProxyError.badUpstreamURL(request.path)` (969), which reaches `log.error(... String(describing: error))` (555, 704) |
| same | `withDeadline` (772-787) | R | a task group: it returns only when every child has finished, so it cannot bound an await that ignores cancellation (the broker's FIFO gate is a continuation) |
| same | `admissionDecision` (348-368), `LeaseKeyMode` (213-221), `LegacyAdmissionCounter` (253-282), `LimitPolicy.phase1` (462-480) | R | caps are per lease whenever the custom header is honoured; otherwise per inbound bearer |
| `hydrangea/Plugins/HydrangeaPluginKit/Endpoint/ControlSocketServer.swift` | the head handler (1632, 1679) | R | hands `head.uri` to admission and to the handler unchanged: an authority-form (`CONNECT`) or absolute-form target reaches the proxy |
| plugin `Translation/TranslatingUpstream.swift` | `makeDispatching` (64-129), `route` (131-) | R | with no translated lease, a pure pass-through to the Anthropic upstream; with one, `HEAD /api/hello` and `GET /v1/models` answered locally (77-83) and a translated model's `count_tokens` estimated locally (143-150) |
| plugin `ClaudeCodeBackend.swift` | the container spawn (1209-1227), `--strict-mcp-config` (1121-1124) | R | env = `pinnedChildEnv` + `cspec.env` + MCP harness secrets + `run.extraEnv` + hook env, then `containerSpawnEnvironment`. MCP servers configured in `.claude.json` are ignored unless the user opted into external MCP |
| `HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift` | `HydrangeadCredentialPort.agentEnvironment` (148-175) | D | the access token in `CLAUDE_CODE_OAUTH_TOKEN` before the placement switch (161-163), so `.host`, `.container` and `.vm` all get it |
| `HydrangeadCore/Credentials/HydrangeadOAuthCredentials.swift` | `credential(for:)` (173-182) | R (D) | refreshes on demand through `ensureFresh` (174-176) |
| `HydrangeadCore/Runtime/HydrangeadRunLeaseFactory.swift` (39), `HydrangeadCore/Plugins/HydrangeadPluginRegistry.swift` (169) | `ClaudeHostData()` | D | no model proxy on the daemon |
| `HydrangeadCore/Configuration/HydrangeadConfiguration.swift` | `workspaces.network` (448, validated at 632) | R (D) | default `host`: the daemon's containers share the host's network namespace (`HostKernelBundle` adds a network namespace only for `none`, `hydrangea/Sources/HydrangeaWorkspacesLinux/HostKernel/HostKernelBundle.swift:91-94`) |

*As built (`d74ce3247`, 2026-11-15), what the table's rows became.* Deleted, with no replacement:
`SessionController.exportLoginCredentials(into:)` and `syncClaudeLoginBack()` (with its call after each turn),
`ClaudeLoginKeychain.reconcileAndExport(into:)`, `writeBackIfNewer(fromContainerFile:)` and `shouldExport(keychain:toExistingFile:)`,
and the broker's `defer { removeExportedCredential }` with its four `reconcileAndExport(into: home)` calls (the removal went in
review 3 W1: it ran after awaits that can last minutes, by path, in a directory a sibling session may have swapped for a link;
row EH1 removes the file right after the home check instead). `ClaudeLoginKeychain.removeExportedCredential(from:)` still
exists; nothing under `Sources` calls it and one test does (open point 34). `claudeHomePath()` now returns
`ClaudeSessionHomeScrub.homePath(transcriptPath:)`: only the sessions root is canonicalized. The mesh landing
(`CredentialProvider.landUpdate`) and the broker's `persistRefreshed` still call `shouldWriteBack` and `write`, unchanged. The row
for `WorkspaceLeaseOfferBuilder.portable` is unchanged: no Claude session spec passes through it, and the audit test
`ContainerExecEnvironmentAuditTests` lists the places that copy a spec's `env` (open point 35).

#### 4.1.3 Experiment P0 (done 2026-11-15)

Claude Code 2.1.325, the release both images install (`containers/nucleic-sandbox/Dockerfile:41` and
`hydrangea/os/images/agent/Dockerfile:199` run `npm install -g @anthropic-ai/claude-code@latest`; the product pins no version), in a
Linux container cut off from everything but loopback, launched with the product's arguments and pinned environment, a fake model
endpoint as `ANTHROPIC_BASE_URL`, and invented stand-ins (no real token or login anywhere). Results:

1. The CLI starts and completes a turn, a resumed turn and a tool-calling turn with any stand-in in `CLAUDE_CODE_OAUTH_TOKEN` and a
   custom base URL. It validates nothing locally and writes no token and no `.credentials.json` into its config directory.
2. On the base URL it requests only `POST /v1/messages?beta=true` (once per model call; needed) and `HEAD /api/hello` (no
   `Authorization`; answering 404 or 403 changed nothing).
3. It also calls the hard-coded host `api.anthropic.com`, ignoring the base URL, about four times per turn (`POST /api/eval/<key>`,
   `GET /api/claude_cli/bootstrap`, `POST /api/event_logging/v2/batch` twice). It sends **the value of the OAuth variable** as
   `Bearer` on three of them and the value of `ANTHROPIC_CUSTOM_HEADERS` (in the product, the lease header) on the bootstrap call.
   None is needed for the turn. When they fail fast nothing is lost; when egress is silently dropped the first model call stalls
   about 5 s and the exit about 2 s more.
4. With `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` the only request left is `POST /v1/messages` (no `HEAD /api/hello`, no lookup
   of any host). The telemetry-off variables alone leave the bootstrap call and the hello probe.
5. Not established: what a real account's token triggers (the binary holds strings for other `/api/oauth/...` and
   `/api/claude_code/...` paths on the hard-coded host; none was called); other models and `--effort`; a long-lived process;
   WebFetch (its strings name `api.anthropic.com/api/web/domain_info`); MCP servers; whether `HTTPS_PROXY` routes the bypass calls;
   the product's real container.

What P0 fixes here: the stand-in is never a secret (result 3; E1-D2), the nonessential-traffic variable (result 4; E1-D3), and table
EP's two paths (result 2; E1-D4). What it leaves open is why table EP has a log-only lever and why drill E1-O2 runs a day in
log-only mode (result 5). Every result rests on one CLI version and must be re-checked when the CLI moves.

#### 4.1.4 Rules

**Table ES: what a Claude container spawn gets, genuine model (Part A, in `ClaudeModelProxy.containerSpawnEnvironment`).** One
table on these inputs, read once per spawn; the first row whose conditions hold decides, and each row has exactly one outcome.
Translated models keep today's branch.
- **V**: `host.tokenProxyEnabled()`.
- **K**: `env["ANTHROPIC_API_KEY"]` is present and not blank.
- **L**: a login is available: `env["CLAUDE_CODE_OAUTH_TOKEN"]` is present and not blank, or nothing is staged and
  `host.oauthTokenProvider` exists and answers a non-blank token (asked at most once per spawn, only when nothing is staged).
- **C**: `host.containerLeases != nil` (Part B makes it nil where the app's registry cannot listen).
- **S**: `cspec.relayedModelProxySocketPath != nil`.
- **G**: the grant from `startContainerTokenProxy` is listening (asked only on the way to ES6 or ES7).

| # | V | K | L | C | S | G | Outcome |
|---|---|---|---|---|---|---|---|
| ES1 | off | any | any | any | any | — | env unchanged (today's plaintext; the rollback lever); LE1-5 once per process |
| ES2 | on | yes | any | any | any | — | env unchanged: the API-key lane, not proxied (E1-Q3). Reached only in a shared control container with Control's key: a per-session container gets no `ANTHROPIC_API_KEY` from the port, the forwarded keys exclude it, and table EH removes it from seeded settings |
| ES3 | on | no | no | any | any | — | env unchanged: no login to protect; the CLI reports it and the controller's login-needed path runs, as today |
| ES4 | on | no | yes | nil | any | — | env unchanged: this host has no container proxy (Linux `nucleicd`; Windows with the lever set on); LE1-6 once per process. *With Part D, row ES4-D comes before it (§4.1.7)* |
| ES5 | on | no | yes | yes | no | — | throw `BackendError.protocolViolation(ClaudeProxiedLogin.noRelayMessage)`: the container was created without the relay (a shared container created while the lever was off; sockets cannot be added to a running VM); LE1-4 `noRelay` |
| ES6 | on | no | yes | yes | yes | no | throw `BackendError.protocolViolation(ClaudeProxiedLogin.unavailableMessage)`; LE1-4 `notListening`. Never plaintext |
| ES7 | on | no | yes | yes | yes | yes | proxied: remove `ClaudeProxiedLogin.removedFromProxiedSpawn`; `CLAUDE_CODE_OAUTH_TOKEN` = `ClaudeProxiedLogin.standIn`; `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` = `1`; `ANTHROPIC_BASE_URL` = `host.containerBaseURL`; `applyLeaseKeyHeader` as today (the key stays in `ANTHROPIC_CUSTOM_HEADERS`) |

The two messages are fixed strings that name no token, key, path or container: `noRelayMessage` is "Claude's credential proxy is
not available in this container; restart the container to start the turn", `unavailableMessage` is "Claude could not reach its
credential proxy, so the turn was not started". The port still stages the real token in `ContainerSpec.env` (host memory); only
the spawn environment changes, so prewarm's comparison of the port's environment is unchanged (E1-D17).

*As built (`d74ce3247`, 2026-11-15), table ES and the port.* **The last sentence of the paragraph above no longer holds: E1-D17 is
reversed (E1-D20; review 1 M1 and M2).** The rows are `ClaudeModelProxy.containerSpawnEnvironment`'s genuine branch, in the
order above, with these differences:
- **The normal proxied case is "nothing staged".** While the predicate is true, `NucleicCredentialPort.agentEnvironment` stages
  no Claude subscription credential in a Claude container's `ContainerSpec.env`, shared or per-session: it removes
  `CLAUDE_CODE_OAUTH_TOKEN` and `ANTHROPIC_AUTH_TOKEN` (`claudeSubscriptionVariableNames`) from what the broker answered, and for a
  per-session container the base environment is empty (E1-Q2 (a)); a shared control container keeps the provider keys it always
  had. The predicate is injected into the port's `Sources` (`claudeContainerLoginProxied`); with it false the port stages exactly
  what it did before E1. The broker is still consulted either way (it refreshes a due login and reports a needed sign-in); only
  what it answers is kept out of the environment. Input L is therefore normally "nothing staged, and `host.oauthTokenProvider`
  answers a non-blank token", asked at most once per spawn.
- **Why.** Two host-side execs handed the spec's whole environment to the container as the agent's user: the `nucleic_monitor`
  tool (`printenv` returned the token) and the MCP start-up probe (a lingering process could read `/proc/<pid>/environ`).
  **Defence in depth, whatever the predicate says:** `NucleicPlatformTools.monitorEnvironment(for:)` and
  `SessionController.probeEnvironment(for:)` return the spec's environment without `NucleicCredentialPort.credentialVariableNames`
  (11 names: the six forwarded ambient keys, `OPENAI_API_KEY`, `CODEX_API_KEY`, `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` and
  `CLAUDE_CODE_OAUTH_TOKEN`; `XAI_API_KEY` and `GROK_CODE_XAI_API_KEY` are in both lists), and `ContainerExecEnvironmentAuditTests`
  lists every call of a member `exec` under `Sources/NucleicCore` (any receiver name, optional chaining included) and every
  source line that reads a session container spec's `env`, so a new exec site or a new reader fails the test until it is
  reviewed and listed. A shared control container's keys stay in its spec (they are stripped from the monitor and the probe only).
- **ES1 and ES4 with nothing staged** return the environment with no token at all: the turn then fails as not logged in (a
  missing login, never a leaked one). ES1 still logs LE1-5 and ES4 logs LE1-6, once per process each; the once-flags are
  `ClaudeModelProxy.OnceNotices` (`static let onceNotices`), not an `NSLock` box.
- **ES2** removes `CLAUDE_CODE_OAUTH_TOKEN` from the environment it returns when `ANTHROPIC_API_KEY` is non-blank (review 1 S5):
  the API-key lane carries no subscription login, and the frozen "env unchanged" would have left a staged one.
- **ES3** returns the environment as it is (nothing staged to remove).
- **ES4** is decided by `host.containerLeases != nil`; `ClaudeModelProxyHost.nucleic(...)` passes nil exactly where
  `ApprovalServerRegistry.hostsContainerTokenProxy` is false. Review 1 S5 asked for the row to read `hostsContainerTokenProxy`
  itself; the code keeps the leases test, which differs only for an embedder that builds the host with no leases on a Mac (open
  point 31).
- **ES5, ES6, ES7** as frozen. The token source the proxy asks on every request is `host.oauthTokenProvider`, else the staged
  token (a host that stages one and has no provider). The frozen reason for E1-D17, that prewarm's comparison of the port's
  environment stays unchanged, no longer applies: while the predicate is true the port's environment holds no token.
- **Two reads of the predicate in one turn** (the port's, at `agentEnvironment`, and the plugin's `host.tokenProxyEnabled()`, at
  the spawn) can differ if the user flips the setting between them. True to false: nothing is staged and the plugin takes ES1, so
  the turn fails as not logged in. False to true: the token is staged for that turn only, and the plugin takes ES7 and replaces it.

**Table ER: what the token proxy does with a request (Part A, in both `serve` paths of `ClaudeTokenProxy`).** In this order. Rows
ER1, ER2 and ER9 apply on every listener (host runs, translation listeners, container listeners, a daemon's); the others are
today's rules plus ER4 and ER7.

| # | Request | Action |
|---|---|---|
| ER1 | the health route | answered locally, as today (523-526, 620-633) |
| ER2 | `ClaudeProxiedLogin.targetVerdict(method:target:)` is `.refused`: the method is `CONNECT`; or the target does not begin with exactly one `/` (empty, `*`, `//…`, `@…`, `http://…`, `host:port`); or it contains `\`, `#`, a byte below 0x21, or a byte 0x7F or above | local `400`, nothing upstream, the token provider not called; LE1-1. The target is never logged |
| ER3 | a lease-key header or a lease-key bearer | stripped, as today (`carriesLeaseKey`) |
| ER4 | `Authorization` whose bearer equals `ClaudeProxiedLogin.standIn` (scheme `Bearer` in any case) | stripped. The stand-in never goes upstream, whatever the provider answers |
| ER5 | the provider answers a non-blank token within `tokenProviderDeadline` (30 s) | every remaining `Authorization` replaced by `Bearer <token>`; credential served noted, as today |
| ER6 | the provider answers nil or blank within the deadline | the remaining headers forwarded as the client sent them (today's rule, which keeps host runs and API-key lanes working); in a proxied container nothing remains, so Anthropic answers 401 and the CLI reports it |
| ER7 | the provider has not answered within the deadline | local `503`, `Retry-After: 2`, an Anthropic-shaped `overloaded_error` body "local credential proxy: token refresh pending"; the provider's task cancelled and abandoned; LE1-3. The CLI retries |
| ER8 | `x-api-key` | left as is |
| ER9 | building the upstream URL (`makeLiveUpstream`) | `ClaudeProxiedLogin.upstreamURL(base:target:)`: `URLComponents` of the base with only `percentEncodedPath` and `percentEncodedQuery` taken from the target; nil unless the result's scheme, host and port equal the base's. Nil throws `ProxyError.badUpstreamURL(ClaudeProxiedLogin.refusedTargetText)`, a fixed text: no error, log line or response carries a path |
| ER10 | anything else | as today, to the listener's upstream; on a container listener that upstream applies table EP to Anthropic-bound requests |

ER7 exists because after E1 the proxy is the only way a container's CLI authenticates, so a refresh stuck behind the broker's FIFO
gate would hang every request. The wait is a race, not a task group: `awaitToken` starts the provider in an unstructured task,
resumes on whichever comes first, the answer or the deadline, and on time-out cancels the provider's task without waiting for it
(the existing `withDeadline` would wait for a provider that ignores cancellation). The 30 s sits below the 300 s header deadline
and is a judgement, not a measurement.

*As built (`d74ce3247`, 2026-11-15), table ER and row ER7.* **The frozen account of ER7 above ("the wait is a race … on time-out
cancels the provider's task") no longer holds: ER7 is one shared token fetch per proxy (E1-D21; review 2 R2-M1).**
- **Single flight.** `ClaudeProxiedLogin.TokenFlight` (one per `ClaudeTokenProxy`, created in both initialisers) runs at most one
  provider call at a time. A request that needs a token joins the call in flight or starts one; when the call returns, every
  request still waiting gets its value and the next request starts a fresh call (nothing is cached: the provider decides
  freshness). A request's own `tokenProviderDeadline` (30 s; the internal initialiser takes it as a parameter) ends only that
  request's wait: local `503`, `Retry-After: 2` (`retryAfterSeconds`), and the call keeps running. The call is cancelled only by
  `ClaudeTokenProxy.stop()` (`cancelAll()`, which also answers every waiting request with the same 503) and when the flight is
  deallocated. A waiter whose own request is cancelled (the client went away) leaves with no answer and no log line.
  `ClaudeProxiedLogin.awaitToken(_ flight: TokenFlight, within:)` returns `TokenWait`: `.answered(String?)`, `.timedOut`,
  `.cancelled`, `.stopped`. The reason: during a sign-in the broker's gate is held for minutes, so a deadline in front of it gave
  every request on every session a 503 each 30 s and left one more waiter per attempt (a request retried by the CLI), and a
  cancelled provider could abandon a refresh the token endpoint had already rotated.
- **The 503.** The body is `{"type":"error","error":{"type":"api_error","message":"The local credential proxy could not obtain a
  token."}}` (`ClaudeProxiedLogin.tokenWaitBody`): the frozen `overloaded_error` and its text are replaced so a client that
  reports it does not pass it off as Anthropic's own (review 2 S4). Every such answer (timeout and stop) is marked in
  `ControlSocketLocalRejections`, so a retry the CLI reports is attributed to the local proxy; only the log line, LE1-3, is rate
  limited, and it is written for a timeout only (not for a stop or a cancelled client).
- **The broker.** `ClaudeCredentialBroker.freshAccessToken()` has a fast path: a stored login that is valid and outside the
  refresh window is returned without entering the broker's gate, so a sign-in or another session's refresh never blocks a
  request that has a good token (it still releases the superseded rejection and report, as the gated path does). Everything else
  goes through the gate as before. The network refresh in both gated paths runs through `refreshShielded(refreshToken:)`, a
  detached task whose value the caller awaits, so a cancelled caller does not abandon a refresh. The code's comment says
  `ClaudeOAuth.liveTransport` does not observe cancellation itself (a `dataTask` inside a plain continuation, no `onCancel`), so on
  the live path the shield would change nothing and it protects an injected transport that does; the reviewers disagreed on
  that reading, and the shield costs nothing either way.
- **ER3, ER4, ER5, ER6, ER8** as frozen; ER5's "non-blank" is judged after trimming whitespace. **Method override:**
  `x-http-method-override`, `x-http-method` and `x-method-override` (case-insensitive, `isMethodOverrideHeader`) are dropped on
  both `serve` paths, so a client cannot change the method the upstream sees after the path guard judged it (review 1's list for
  the later slice, applied in the fix round).
- **ER9: no redirect is followed.** `StreamingUpstreamTask` answers `willPerformHTTPRedirection` with nil, so the 3xx itself is
  delivered to the client as the response (review 1 S1: a 3xx could name another host, and the request carries the bearer).
  `ClaudeProxiedLogin.upstreamURL(base:target:)` **keeps the base's own path as a prefix** (trailing `/` stripped from the prefix),
  so a translated lane's base such as `https://host/v1` works; the target's path and query are appended; the result is nil unless
  scheme, host and port equal the base's, and also nil for a path or query holding a byte that is not an RFC 3986 `pchar` (plus
  `/`, and `?` in a query) or a `%` not followed by two hexadecimal digits.
- **Error text.** The upstream-failure line and both "response stream ended early" lines print only the error's type, domain and
  code: `Claude token proxy upstream failed: <type>, domain <domain>, code <code>` (`upstreamFailureText`), never the error's
  description, which for a `URLError` holds the failing URL with its query (review 1 S6; review 3 should-fix 7).
- **A request of another provider** on the same listener also waits on the Claude flight, because the route is decided inside the
  upstream, after this step. Accepted for the broker's fast path (review 2 S10 not applied; review 3 should-fix 5 asked for the
  comment, which is at both `serve` paths); open point 25.

**Table EP: paths on the Anthropic-bound upstream of a container listener (Part A writes the guard, Part B installs it).** The
guard is `ClaudeTokenProxy.guardedUpstream(_:policy:log:)`, wrapped around the Anthropic upstream that `ApprovalServerRegistry`'s
`makeEntry` passes to `TranslatingUpstream.makeDispatching(anthropicUpstream:)`. It therefore sees exactly the requests that would
carry the user's bearer to Anthropic: in a container with no translated lease, every request; in a mixed container, the requests
with a `claude-*` model, after the dispatcher has answered `HEAD /api/hello` and `GET /v1/models` and estimated a translated
model's `count_tokens` locally (`TranslatingUpstream.swift:77-83, 143-150`), so translated sessions lose nothing. Host-run and
translation listeners have no guard. The path is the target up to the first `?`, compared byte for byte (no decoding, no
normalisation, no case folding); the method is compared exactly.

| # | Method and path | `enforce` (default) | `observe` (log-only) |
|---|---|---|---|
| EP1 | `POST /v1/messages`, any query | forwarded | forwarded |
| EP2 | `HEAD /api/hello` | answered locally: `200`, empty body, nothing upstream | the same |
| EP3 | anything else (`/v1/messages/count_tokens`, `/v1/models`, `/v1/messages/`, `/v1//messages`, any `/api/...`) | local `403` with an Anthropic-shaped `permission_error` "path not allowed by the local credential proxy", nothing upstream, the request body cancelled; LE1-2 `enforced` | forwarded; LE1-2 `observed` |

The mode is `ContainerServiceSettings.claudeTokenProxyPathPolicy` (`nucleic.claude.tokenProxy.pathPolicy`: `observe` selects
log-only; anything else, absent included, enforces), read when a listener is created, like `leaseKeyMode`, so a change applies from
the next listener creation. The allowlist is expected to grow from drill E1-O2; each addition is a one-line change to `pathVerdict`
and an owner decision. **What is logged, and why it is safe:** LE1-2 carries the method (from a closed set) and the path without
its query, cleaned to printable ASCII (0x21 to 0x7E; anything else becomes `?`), cut to 64 characters with `…`, at most one line a
minute per listener with a count of the rest. A path names an endpoint; after E1 the client in a proxied container holds no user
credential a path could carry, the cleaning stops a forged line, and the cap and the rate bound a flood. Never logged: any header
(the bearer, the lease key, the custom headers), the query (it may carry values), the body (prompts).

*As built (`d74ce3247`, 2026-11-15), table EP and LE1-2.* The three rows, the matching rule, the guard's place (the Anthropic-bound
upstream only; translated lanes keep their local answers) and the default (`enforce`) are as frozen. Differences:
- **What LE1-2 logs (review 2 S1).** The frozen "at most one line a minute per listener" is replaced, because it hid every path
  but one during the log-only day (E1-O2). `ClaudeProxiedLogin.PathNoticeLimiter`, one per guarded upstream, logs **the first
  sight of each distinct method and cleaned path at once**; a pair seen again is counted and logged again only when 60 s have
  passed since its own last line; at most **64** distinct pairs are remembered per listener (`distinctPairLimit`), and a new
  pair beyond the 64th is logged at most once a minute with a count of the rest (`(+<n> more)`). "Distinct" is judged on the
  cleaned text (printable ASCII, cut at 64 characters), so two targets that differ only after the 64th character or in
  non-ASCII bytes are one pair. The table never evicts (open point 28). The guard sees the method and the path only.
- **The 403 is not marked as a local rejection** (review 3 should-fix 3): the CLI does not retry a 403, and the mark in
  `ControlSocketLocalRejections` is process-wide for 60 s, so it would only add "(local token-proxy limit)" to other sessions'
  genuine retry lines. The token-wait 503 (row ER7) is marked. The 403 body is
  `{"type":"error","error":{"type":"permission_error","message":"path not allowed by the local credential proxy"}}`
  (`pathNotAllowedBody`); a refused or locally answered request has its streamed body cancelled.
- **Where the lever's reader is.** `ContainerServiceSettings.claudeTokenProxyPathPolicyKey` is in `Project.swift`; the typed
  accessor `claudeTokenProxyPathPolicy` is declared in an extension at the end of `ApprovalServerRegistry.swift`, because it
  names a plugin type that `Project.swift` does not import. `acquireTokenProxyKeyed` reads it beside `leaseKeyMode` and passes
  `ClaudeTokenProxy.guardedUpstream(ClaudeTokenProxy.liveUpstream, policy:, log: NucleicLogSink.claudeAuth)` as `anthropicUpstream:`.

**Table EH: the session home (Part B, `ClaudeSessionHomeScrub`).** Applied at every Claude container turn's setup, translated or
not, in `containerSpec`'s `.claudeCode` case after the seeding and before the spec is returned, so it covers new homes and homes
that already hold these files.

| # | What | Action |
|---|---|---|
| EH1 | `.credentials.json` in the home | deleted without being read; LE1-7. The broker's `defer` (206) still deletes it after preparation |
| EH2 | `settings.json`, `settings.local.json`: keys of `env` listed in `removedEnvironmentKeys` (`ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CODE_OAUTH_REFRESH_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, `ANTHROPIC_BASE_URL`, `ANTHROPIC_CUSTOM_HEADERS`, `ANTHROPIC_BEDROCK_BASE_URL`, `ANTHROPIC_VERTEX_BASE_URL`, `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`), and the top-level `apiKeyHelper` | removed; the file rewritten atomically, 0600, everything else kept; LE1-8 names the removed keys, never a value. A new home is seeded from the host file already scrubbed (`seedSettingsFile`), so an unscrubbed copy never exists in the home |
| EH3 | a settings file that is not a JSON object | a new home: not seeded; an existing home: removed; LE1-8 `unparseable` (fail closed: the CLI runs without that file) |
| EH4 | a symlink at one of those names | replaced by a scrubbed regular file with its target's content; a dangling or unreadable link removed. Nothing is ever written through a link, so the host's own file is never modified |
| EH5 | `.claude.json` | the seed (`claudeConfigSeed`) drops `projects` (as today) and `primaryApiKey`; an existing file loses `primaryApiKey` (rewritten atomically only when present); LE1-8. `mcpServers` kept (E1-Q4) |
| EH6 | `.codex`, `.grok`, the Managed Git files, `.ssh` | untouched (E2, E3) |

Why EH2 matters: Claude Code applies a settings file's `env` over its process environment (the critic's reading of the CLI; drill
E1-O3 confirms it), so a host `env.ANTHROPIC_BASE_URL` would send the container around the proxy and a host `env.ANTHROPIC_API_KEY`
would put a key in the container. Removing `ANTHROPIC_CUSTOM_HEADERS` also closes, for host-seeded files, the first precondition of
required admission (a settings file overriding the lease header). An agent can still write its own settings during a turn; that
changes only its own session's requests (§4.1.10, EA13). `HTTP_PROXY` and `ALL_PROXY` in settings `env` are not removed (open
point 4).

*As built (`d74ce3247`, 2026-11-15), table EH.* The rows' purpose stands; the rules below replace the frozen detail where they differ.
- **Where and when.** In `containerSpec`'s `.claudeCode` case the template seeding runs first, then `ensureClaudeConfigFile`; the
  scrub (`scrubHome`) runs **after the hook passthrough**, not directly after the seeding, so that it is the last host-side
  step to touch these files (review 1 M4: a settings file swapped for a link between the scrub and `stripUserHooks` would have
  put the host's whole settings, keys and endpoint included, into the home). A translated session is scrubbed too.
- **The lever (E1-D23).** EH1 and "nothing is read back" are unconditional. EH2 to EH5, including the keys the seeding drops,
  apply only while `claudeContainerLoginProxied` is true (review 2 S2): with it false the template seeding copies the settings
  files exactly as before E1 (`copySeedEntryIfMissing`, a link copied as a link), `claudeConfigSeed` drops `projects` only, and
  `scrubHome(_:sessionTag:removingKeys: false)` does rule EH1 and nothing else.
- **EH1.** The file is removed without being opened, after the home re-check; LE1-7. The broker no longer removes it (§4.1.2).
- **EH2: the closed lists** (`ClaudeSessionHomeScrub`; exact names, never taken from a file; a name the CLI ignores costs nothing):
  - `removedEnvironmentKeys`, 33 names of a settings file's `env`: `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`,
    `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CODE_OAUTH_REFRESH_TOKEN`, `AWS_BEARER_TOKEN_BEDROCK`, `ANTHROPIC_BASE_URL`,
    `ANTHROPIC_CUSTOM_HEADERS`, `ANTHROPIC_BEDROCK_BASE_URL`, `ANTHROPIC_VERTEX_BASE_URL`, `ANTHROPIC_FOUNDRY_API_KEY`,
    `ANTHROPIC_FOUNDRY_BASE_URL`, `ANTHROPIC_FOUNDRY_RESOURCE`, `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`,
    `CLAUDE_CODE_USE_FOUNDRY`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`, `NODE_EXTRA_CA_CERTS`,
    `NODE_TLS_REJECT_UNAUTHORIZED`, `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, `http_proxy`, `https_proxy`, `all_proxy`,
    `CLAUDE_CODE_CLIENT_KEY_PASSPHRASE`, `CLAUDE_CODE_CLIENT_CERT`, `CLAUDE_CODE_CLIENT_KEY`, `OTEL_EXPORTER_OTLP_HEADERS`,
    `OTEL_EXPORTER_OTLP_TRACES_HEADERS`, `OTEL_EXPORTER_OTLP_METRICS_HEADERS`, `OTEL_EXPORTER_OTLP_LOGS_HEADERS`. The frozen
    list had 12 names, one of them the nonessential-traffic variable, then removed unconditionally; the additions are review 1
    S4, review 2's closed-list decision and review 3 should-fix 2. **The proxy variables are removed too**, which
    resolves the frozen open point 4 the other way (§4.1.14).
  - `conditionallyRemovedEnvironmentKey`, `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`, **kept only when its value is truthy**: a
    string that, trimmed and lowercased, is `1`, `true`, `yes` or `on`, a JSON `true`, or the number 1. Any other value or type
    is removed, because a settings `env` overrides the spawn's own `1` and a value such as `off` or `2` would switch the CLI's
    side calls back on around the path guard (review 3 should-fix 1; review 2 S5 had "removed only when falsy"). It is a user's
    own opt-out that survives.
  - `removedTopLevelSettingsKeys`, 4 names: `apiKeyHelper`, `awsAuthRefresh`, `awsCredentialExport`, `otelHeadersHelper`.
  - `removedConfigKeys`, 2 names of `.claude.json` (EH5): `primaryApiKey`, `customApiKeyResponses`. `mcpServers` stays (E1-Q4).
- **Parsing and writing.** A settings file is parsed by `JSONSerialization`; on Darwin, if that fails, again with `.json5Allowed`
  (comments, trailing commas) before it is called unparseable (review 2 S6); elsewhere only strictly. `.claude.json` is parsed
  strictly. What is written is always the document as this parser re-serialised it (pretty-printed, sorted keys, slashes not
  escaped), strict JSON, never the host's bytes (review 1 S4: a duplicated key could be read one way here and another way by
  the CLI). An existing settings file is rewritten only when the re-serialised bytes differ from what is there (a settled home
  is not rewritten each turn); an existing `.claude.json` only when a key was removed.
- **Bounded read.** Every read of a file under the home is `ClaudeSessionHomeScrub.readRegularFile(atPath:limit:)`: opened with
  `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, `fstat` must say regular file, and at most `limit + 1` bytes are read; more
  than `limit` is "too large". `readLimit` is 32 MiB (a settings file is then dropped and a config left alone). The frozen
  text had a size check by `stat` and an unbounded read (review 1 S3).
- **EH3 and the re-seed.** A file the scrub has to remove (unparseable, too large, a link, a special file, unwritable) is
  replaced in the same turn by a fresh seed from the host's own `~/.claude/<name>` through the same scrubbed seeding, so the turn
  does not run without the user's settings (review 2 S7); an unparseable host file still seeds nothing. After the re-seed the
  entry is looked at once more, and a link or special file re-planted in between is removed and logged (review 3 should-fix 8).
- **EH4, tightened** (the code's comment says so; the fix list has no separate finding for it): a link at a settings name is
  read through only when it resolves to the host's own `~/.claude/<same name>` (both resolved, equal, and a regular file); its
  content then replaces the link as a regular scrubbed file. Any other link, a dangling one included, and any other non-regular
  entry, is removed unread and the name re-seeded. The frozen text read through every live link.
- **EH5.** `claudeConfigSeed(fromHostConfig:loginProxied:)` drops `projects` and, while the predicate is true, the two keys above;
  an existing `.claude.json` loses them in place (a file that cannot be rewritten is removed, and the next turn seeds it).
  `ensureClaudeConfigFile` is described under "The session-home check" below.
- **The session note (review 2 S2).** When the seeding or the scrub removed any of the endpoint-switching names
  (`endpointSwitchingKeys`: `ANTHROPIC_BASE_URL`, `ANTHROPIC_BEDROCK_BASE_URL`, `ANTHROPIC_VERTEX_BASE_URL`,
  `CLAUDE_CODE_USE_BEDROCK`, `CLAUDE_CODE_USE_VERTEX`, `CLAUDE_CODE_USE_FOUNDRY`, `apiKeyHelper`), `preparedContainerSpec` adds
  one fixed note to the session through `SessionController.note(_:icon:)`: "Claude: removed <names> from this session's copy of
  your Claude settings, so the session uses Nucleic's Claude login. Your own settings files are unchanged." The names come only
  from that list, in its order, and never a value.
- **EH6.** The scrub still leaves `.codex`, `.grok` and the Managed Git files alone. The SSH config and the Git files are handled
  by their own link rules below; a link planted at `.codex` or `.grok` is not handled and is one of the defects H1 closes (open
  point 8).

*As built (`d74ce3247`, 2026-11-15), the session-home check (new; no frozen text).* In a shared control container the whole sessions
directory is mounted read-write, so one session could replace another's `claude-home`, or its session directory, with a link to a
host directory, and the host's seeding, scrub and removals then acted on the user's own files (review 1 M3); and in any container a
name inside the home is whatever the container made it. The rules:
- **The path.** `ClaudeSessionHomeScrub.homePath(transcriptPath:)` canonicalizes only the app-owned sessions root and appends
  `<session directory>/claude-home` as plain components, so a link at either name is never resolved by the computation.
- **The check.** `verifiedHome(transcriptPath:sessionTag:log:) -> Result<VerifiedHome, HomeRefusal>` creates the sessions root
  as a path, then requires the session directory and `claude-home` to be real directories (by `lstat`: not links, not another
  kind) owned by the current user, creating an absent one with `mkdir` (never following a link at the last component). It
  records the identity (`FileIdentity`: device and inode from `lstat`) of both, in `VerifiedHome`, and checks them once more
  before returning. The refusal reasons are a closed set, `HomeRefusal`: "session directory is not a directory of this user",
  "home is not a directory of this user", "home changed during turn setup". Nothing is read, written or removed after a refusal,
  except as the next bullet says.
- **Unlink and recreate (E1-D26; review 3 should-fix 6).** A symbolic link at `claude-home` itself, with the session directory a
  real directory of this user, is unlinked (`unlink`, which never follows a link and never removes a directory), a fresh directory
  is made in its place, LE1-11 is logged once, and the turn goes on with an empty home that the seeding fills. A link or a
  non-directory at the session directory, or any other kind at `claude-home`, stays a refusal.
- **The re-checks.** `stillVerified(_:)` `lstat`s both names and compares them with the recorded identities; `confirmed(_:step:sessionTag:log:)`
  does the same and writes the one line of a failure (LE1-10) with the step from the closed set `Step` (11 names: `seeding`,
  `config seed`, `hook passthrough`, `login file`, `settings`, `settings re-seed`, `config`, `ssh config`, `git credentials`,
  `agent login`, `agent seeding`). `HomeFence` is the scrub's form, which throws `HomeRefusal.changed`. In `containerSpec` the
  helper `refuseChangedHome(before:)` runs, in this order, before: the seeding (`seeding`, for every backend); the config seed
  (`config seed`, a closure `ensureClaudeConfigFile` calls up to three times, below); for Codex, Grok and the ACP agents, the removal of
  a stale `auth.json` or the copy of the host's login (`agent login`, one re-check directly before each of the four calls) and
  each ACP home directory (`agent seeding`); the hook passthrough (`hook passthrough`, before each file's read and each write);
  inside the scrub, before each read, write, creation and removal (`login file`, `settings`, `settings re-seed`, `config`);
  the SSH config (`ssh config`); and the Git credential files (`git credentials`). A failed re-check refuses the turn.
- **A refusal never becomes a host run.** `containerSpec` returned nil both for "no container" (a host run) and for a refusal,
  and the review rounds found two places where a refusal then ran on the host (prewarm, and a step handoff). Now
  `containerSpec` stores the reason in `sessionHomeRefusalForTurn`; `preparedContainerSpec()` returns `PreparedContainer`
  (`.host`, `.container(ContainerSpec)`, `.refused`); `prepareTurn` returns `TurnPreparationOutcome` (`.ready(TurnPreparation)`,
  `.refused`); `start`, `resume`, `startConversationalTurn` (sends) and `resumeAfterHandoff` (step handoff) end the turn with
  the refusal as an error through `refusedTurnStream()` and never build a `RunSpec` or `ResumeSpec`
  (`refusesCheckpoint` treats `SessionHomeRefusal` as a refused checkpoint, so a handoff leaves the turn unstarted);
  `preparedPrewarmRunSpec()` returns `RunSpec?` and `AppStore.swift` (two lines near 29304) starts no standby when it is nil. The
  reason: the worktree and project settings are under a container's control, so a host `claude` there is what the refusal exists
  to prevent. The error's text is fixed: "Session <id8>: its private home folder cannot be used (<reason>), so the turn was not
  started."; it names no path, and it does not name Claude because the check runs for Claude, Codex, Grok and the ACP agents.
- **`ensureClaudeConfigFile(into:hostHome:loginProxied:confirm:) -> Bool`** (the commit message lists, among the older defects
  the build found, that the app wrote the seeded `.claude.json` through a planted link and so overwrote a host file of the
  container's choice; the order below is review 4 M2). A regular file is recognised by `lstat` alone and left as it is. Otherwise the payload is
  built first (the host's `~/.claude.json`, which can be megabytes, is read and parsed while nothing under the home is touched),
  then `confirm` is called directly before the `lstat` of the name, directly before a removal (a directory, FIFO or socket
  there), and directly before the write; a false answer stops it with no further effect and refuses the turn. A symlink (live or
  dangling) is replaced, never followed; the write is `SecretFile.write` (a temporary file in the same directory renamed over
  the name, owner-only).
- **What remains** (the code's comments say the same). The check is not a lock. A swap within the single system call between a
  re-check and the operation it guards remains. For the template seeding and the agent-home seeding (loops of copies into names
  that are missing) the cover is one re-check before the loop; a swap inside it only fills in missing names with the user's own
  files, as before E1. Three defects older than E1, and the descriptor-relative rewrite that closes them, are the hardening slice
  H1 (E1-D27; open points 8 to 16).

#### 4.1.5 Frozen interfaces between parts

Parts A and B are written in parallel against these declarations. Plugin declarations are internal unless marked; the two
`public` ones are listed in §8 ("E1, proposed"), because the app is another SwiftPM package and `package` access does not reach
it. App declarations are `NucleicCore` API, not SDK surface.

**Part A (plugin).**

```swift
// ClaudeProxiedLogin.swift (new). Internal and stateless: every member is a constant or a pure function, nonisolated, Sendable.
enum ClaudeProxiedLogin {
    /// What `CLAUDE_CODE_OAUTH_TOKEN` holds in a proxied container. Fixed and public: the CLI sends this value
    /// to hosts that are not the proxy (P0, result 3). Never key-shaped (no `hpl1_`, no `sk-ant-`).
    static let standIn = "proxied-login-stand-in"
    static let nonessentialTrafficVariable = "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"
    /// Removed from a proxied spawn's environment (row ES7) before the stand-in is set.
    static let removedFromProxiedSpawn = ["CLAUDE_CODE_OAUTH_REFRESH_TOKEN", "ANTHROPIC_AUTH_TOKEN"]
    static let noRelayMessage: String        // row ES5, the fixed text above
    static let unavailableMessage: String    // row ES6, the fixed text above
    static let refusedTargetText = "request target refused"   // row ER9: the only payload of badUpstreamURL
    static let tokenProviderDeadline: Duration = .seconds(30)
    static let retryAfterSeconds = 2
    static let loggedPathLimit = 64

    /// Row ER4: `Authorization: Bearer <standIn>`, header name and scheme compared case-insensitively.
    static func isStandInAuthorization(name: String, value: String) -> Bool

    enum TargetVerdict: Sendable, Equatable { case originForm, refused }
    /// Row ER2.
    static func targetVerdict(method: String, target: String) -> TargetVerdict

    enum PathVerdict: Sendable, Equatable { case forward, answerLocally, notAllowed }
    /// Table EP (EP1 forward, EP2 answerLocally, EP3 notAllowed). Called on origin-form targets only.
    static func pathVerdict(method: String, target: String) -> PathVerdict

    /// LE1-1, LE1-2: the method if it is GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, CONNECT or TRACE, else `OTHER`.
    static func loggableMethod(_ method: String) -> String
    /// LE1-2: the path without its query, cleaned and cut as table EP says.
    static func loggablePath(_ target: String) -> String

    /// Row ER9: nil unless scheme, host and port equal `base`'s.
    static func upstreamURL(base: URL, target: String) -> URL?

    enum TokenWait: Sendable, Equatable { case answered(String?), timedOut }
    /// Row ER7: races `provider` against `deadline`; on time-out cancels the provider's task and returns without awaiting it.
    static func awaitToken(
        _ provider: @escaping ClaudeTokenProxy.TokenProvider, within deadline: Duration
    ) async -> TokenWait
}

// ClaudeTokenProxy.swift, Part A's regions (§4.1.6). PROPOSED public (§8, E1 item 1):
extension ClaudeTokenProxy {
    public enum UpstreamPathPolicy: Sendable, Equatable { case enforce, observe }
    /// Table EP around `upstream`. The returned closure is @Sendable; its rate-limit counter is an
    /// NSLock box held for a few statements, never across an await.
    public static func guardedUpstream(
        _ upstream: @escaping Upstream, policy: UpstreamPathPolicy, log: any HydrangeaLogSink
    ) -> Upstream
}
// Internal only: the internal `init(tokenProvider:upstream:limitPolicy:log:uploadPumpQueueLabel:)` gains a last parameter
// `tokenProviderDeadline: Duration = ClaudeProxiedLogin.tokenProviderDeadline` (tests shorten it); the public init keeps 30 s.
// `ProxyError.badUpstreamURL(String)` keeps its shape (no public change); its only value becomes `refusedTargetText`.

// ClaudeModelProxy.swift: no signature change. `containerSpawnEnvironment` (actor-isolated) implements table ES; the
// once-per-process flags of LE1-5 and LE1-6 are a static NSLock box.
```

**Part B (app).**

```swift
// Claude/ClaudeSessionHomeScrub.swift (new). Internal, synchronous, stateless; called on the SessionController's isolation,
// like the existing seeding.
enum ClaudeSessionHomeScrub {
    static let settingsFiles = ["settings.json", "settings.local.json"]
    static let removedEnvironmentKeys: [String]                 // table EH2's list, in that order
    static let removedTopLevelSettingsKeys = ["apiKeyHelper"]
    static let removedConfigKeys = ["primaryApiKey"]
    enum Outcome: Sendable, Equatable { case unchanged, scrubbed(removed: [String]), unparseable }
    /// Pure: EH2 and EH3 on a settings document. `data` is nil for `.unchanged` and `.unparseable`.
    static func scrubbedSettings(_ data: Data) -> (data: Data?, outcome: Outcome)
    /// Pure: EH5's removal on a `.claude.json` document.
    static func scrubbedConfig(_ data: Data) -> (data: Data?, outcome: Outcome)
    /// EH2 to EH4 for a settings file the home lacks: read the host file (through a link), write the scrubbed result as a
    /// regular file, 0600.
    static func seedSettingsFile(from hostPath: String, to homePath: String) -> Outcome
    /// EH1 to EH5 on an existing home; logs LE1-7 and LE1-8 with `sessionTag` (the session ID's first 8 characters).
    static func scrubHome(_ claudeHome: String, sessionTag: String)
}

// Runtime/NucleicCredentialPort.swift:
public static let credentialVariableNames: Set<String>
    // forwardedAmbientKeys ∪ {OPENAI_API_KEY, CODEX_API_KEY, XAI_API_KEY, GROK_CODE_XAI_API_KEY,
    //                         ANTHROPIC_API_KEY, ANTHROPIC_AUTH_TOKEN, CLAUDE_CODE_OAUTH_TOKEN}
public static func withoutCredentialVariables(_ env: [String: String]) -> [String: String]
// agentEnvironment(for:placement:model:sharedContainer:): for `.claudeCode` with `sharedContainer == false` the base is empty
// (E1-Q2 (a)); otherwise unchanged. No signature change.

// Claude/ApprovalServerRegistry.swift:
static let hostsContainerTokenProxy: Bool   // true exactly where `canImport(Network)`; a nonisolated constant

// Project.swift, ContainerServiceSettings (nonisolated reads of the defaults, like the lever):
public static let claudeTokenProxyPathPolicyKey = "nucleic.claude.tokenProxy.pathPolicy"
public static var claudeTokenProxyPathPolicy: ClaudeTokenProxy.UpstreamPathPolicy   // "observe" → .observe, else .enforce
/// Tenancy T5's predicate: a Claude container started on this host now is proxied or refused, never given the token.
public static var claudeContainerLoginProxied: Bool {
    claudeTokenProxyEnabled && ApprovalServerRegistry.hostsContainerTokenProxy
}
```

Behaviour frozen without a new type: `ClaudeModelProxyHost.nucleic(...)` passes `containerLeases: nil` when
`!ApprovalServerRegistry.hostsContainerTokenProxy`; `makeEntry` reads `claudeTokenProxyPathPolicy` beside `leaseKeyMode` (on the
caller's task) and passes `anthropicUpstream: ClaudeTokenProxy.guardedUpstream(ClaudeTokenProxy.liveUpstream, policy:, log:
NucleicLogSink.claudeAuth)` to `makeDispatching`; `WslcContainerEngine.performStart` passes
`NucleicCredentialPort.withoutCredentialVariables(env)` to `container.create`. No interface is left to be agreed at integration.

*As built (`d74ce3247`, 2026-11-15), the interfaces.* Where a declaration above differs, this is the code's. Plugin (internal unless
marked): `ClaudeProxiedLogin.awaitToken(_ flight: TokenFlight, within:) async -> TokenWait` (not the provider closure);
`TokenWait` has four cases (`answered(String?)`, `timedOut`, `cancelled`, `stopped`); new members `TokenFlight`, `PathNoticeLimiter`
(`distinctPairLimit` 64), `isMethodOverrideHeader(_:)`, `tokenWaitBody`, `pathNotAllowedBody`; `upstreamURL(base:target:)` keeps
the base's path as a prefix; `ClaudeModelProxy.OnceNotices` and `onceNotices`; `ClaudeTokenProxy` gains `upstreamFailureText(_:)`
and an internal overload of `guardedUpstream` that names the listener label and the limiter (tests). The two public
declarations are as approved, with the signatures above. App (`NucleicCore`): `ClaudeSessionHomeScrub`'s API is larger than
frozen: `scrubbedSettings(_:)` returns the re-serialised document also when nothing was removed; `seedSettingsFile(from:to:) ->
Outcome` is `@discardableResult`; `scrubHome(_ home: VerifiedHome, sessionTag:, removingKeys: Bool = true) throws -> [String]`
(it takes the verified home, throws `HomeRefusal.changed`, and returns the endpoint-switching names it removed; an overload also
takes `hostHome`, the log sink and a test seam `beforeCheck`); new `homePath(transcriptPath:)`, `verifiedHome(transcriptPath:sessionTag:log:)`,
`stillVerified(_:)`, `confirmed(_:step:sessionTag:log:)`, `HomeFence`, `Step`, `HomeRefusal`, `FileIdentity`, `VerifiedHome`,
`entryKind(atPath:)`, `directoryState(atPath:)`, `readRegularFile(atPath:limit:)`, `noticeText(removing:)`,
`endpointSwitchingKeys`, `conditionallyRemovedEnvironmentKey`, `readLimit`. `NucleicCredentialPort` gains
`Sources.claudeContainerLoginProxied` and `claudeSubscriptionVariableNames` (public). `ContainerServiceSettings.claudeTokenProxyPathPolicy`
is declared in `ApprovalServerRegistry.swift`, not `Project.swift` (table EP note). `SessionController`:
`seedClaudeHomeTemplate(into:external:hostHome:loginProxied:) -> [String]`, `ensureClaudeConfigFile(into:hostHome:loginProxied:confirm:) -> Bool`,
`claudeConfigSeed(fromHostConfig:loginProxied:)`, `probeEnvironment(for:)`, `PreparedContainer`, `TurnPreparationOutcome`,
`SessionHomeRefusal`, `preparedPrewarmRunSpec() async -> RunSpec?` (was `RunSpec`); `NucleicPlatformTools.monitorEnvironment(for:)`;
`AgentHookPassthrough.stripUserHooks(fromSessionHome:agent:confirm:) -> Bool` (the closure is called before each file's read and
each write); `CloudflaredSSH.writeUserSSHConfig(stanza:homeDir:log:)` and `configReadLimit` (1 MiB);
`ApprovalServerRegistry`: `acquireRetryDelayNanos` (250,000,000, i.e. 250 ms), `retriesAcquisition(after:)` and an internal
initialiser that takes the delay. `ClaudeCredentialBroker`: `refreshShielded(refreshToken:)`, and `recoverAfterFailedRefresh`
lost its `into:` parameter as frozen.

#### 4.1.6 The parts

**Part A: plugin (stand-in, spawn table, request rules, path guard, token deadline).** Starts at once; needs nothing.

| File | Region A owns |
|---|---|
| `ClaudeProxiedLogin.swift` | new file |
| `ClaudeModelProxy.swift` | `containerSpawnEnvironment`'s genuine branch (its `else` arm, 247-263) and the new static once-flag box; nothing else |
| `ClaudeTokenProxy.swift` | in `serve(reader:writer:)`, from after the health route to building `UpstreamRequest` (527-549); in the live `serve(_:writer:)`, the ER2 check directly after the health route and the header block from `var headers` to building `UpstreamRequest` (669-692); `makeLiveUpstream`'s URL construction (967-970); the internal init's deadline parameter and its stored property; the new extension (`UpstreamPathPolicy`, `guardedUpstream`) at the end of the file |
| `hydrangea/Tests/HydrangeaPluginClaudeTests/ClaudeProxiedLoginTests.swift`, `ClaudeContainerSpawnTableTests.swift`, `ClaudeTokenProxyE1TransportTests.swift`, `ClaudeTokenProxyE1RealListenerTests.swift` | new files |

Must not touch: `ClaudeProxyLeaseKeys.swift`, `ClaudeHostData.swift`, `ClaudeCodeBackend.swift`, `Translation/*`, the values of
`LimitPolicy.phase1`, `admissionDecision`, `hydrangea/Plugins/HydrangeaPluginKit/` (`ControlSocketServer.swift`), every
`HydrangeadCore` file, every app file.

Tests (the hydrangea package, macOS and Linux):
- `ClaudeProxiedLoginTests`: the stand-in is ASCII and carries neither `hpl1_` nor `sk-ant-`; `isStandInAuthorization` with
  `Bearer`, `bearer`, extra spaces and another value; `targetVerdict` over `/v1/messages` and `/v1/messages?beta=true` (origin
  form) and over `""`, `*`, `//evil.example/x`, `@evil.example/v1/messages`, `http://evil.example/v1/messages`, `evil.example:443`,
  `CONNECT` with any target, `/v1\messages`, `/v1/messages#x`, and targets holding a space, a tab or a byte 0x7F (refused);
  `pathVerdict` over every EP row and the near misses EP3 lists; `loggablePath` with a query, a control character, a non-ASCII
  character and 65 characters; `upstreamURL` over `https://api.anthropic.com` and a loopback `http://127.0.0.1:<port>` base: host
  and port always equal the base's, `%2F` and `..` stay in the path, a query is kept.
- `ClaudeContainerSpawnTableTests` (the fake leasing of `ClaudeModelProxyLeaseKeyTests`): every row, ES1 to ES7, plus L through
  the provider with nothing staged; the token is a sentinel built at run time (`"SENT-" + UUID().uuidString`). ES7: no value of the
  result contains the sentinel, `CLAUDE_CODE_OAUTH_TOKEN == standIn`, **the nonessential-traffic variable is `1` whenever the
  stand-in is set and absent in every other row**, the lease key only in `ANTHROPIC_CUSTOM_HEADERS`. ES5 and ES6 throw the frozen
  messages and `String(describing:)` of the error holds no sentinel. ES1 and ES4 keep the staged sentinel (by design: rollback, no
  proxy). LE1-5 and LE1-6 are logged once across two spawns.
- `ClaudeTokenProxyE1TransportTests` (the in-memory `serve(reader:writer:)` and the live transport on a temp Unix socket, as the
  existing transport tests do): ER2 by raw request lines (`CONNECT evil.example:443 HTTP/1.1`, `GET http://evil.example/v1/messages
  HTTP/1.1`, `GET @evil.example/v1/messages HTTP/1.1`, `GET //evil.example/x HTTP/1.1`): the fake upstream records zero requests,
  the provider is never called, and the client gets 400 or a parse error, never a forward (this settles what NIO hands the
  proxy). ER3 to ER6: the upstream's recorded headers never hold the stand-in, the lease key or the lease header; ER5's bearer is the
  sentinel; ER6 has no `Authorization`. **ER7: a provider that suspends forever on a continuation it never resumes and that ignores
  cancellation, against a deadline of 200 ms: the client gets 503 with `Retry-After: 2` within a bounded wait (a condition with a
  10 s deadline, never a sleep), and the provider's task observes cancellation** (a `withTaskCancellationHandler` flag).
  `guardedUpstream` over a recording fake for every EP row in both policies; LE1-2 rate-limited; a sentinel placed in a query and in
  a header is absent from every captured line.
- `ClaudeTokenProxyE1RealListenerTests` (macOS and Linux; the Linux leg is the one that drives the real proxy code there): a real
  `ClaudeTokenProxy` on a temp Unix socket over `makeLiveUpstream(base: "http://127.0.0.1:<fake>")` wrapped in
  `guardedUpstream(.enforce)`, a loopback fake upstream, requests through `UnixHTTPClient`: `POST /v1/messages?beta=true` with the
  stand-in arrives with the sentinel bearer and the original query; `HEAD /api/hello` is answered with no request at the fake;
  `GET /v1/models` gets 403 with no request at the fake; `CONNECT` is refused. Five times in a row in the scratch container.
- Every log line of these tests goes through an injected sink; a scan finds no sentinel, lease key or stand-in in any line or error
  description.

**Part B: app (no token in files, no read-back, the home scrub, per-session keys, Windows create, the T5 predicate).** Starts at
once; compiles after Part A (it calls `guardedUpstream`).

| File | Region B owns |
|---|---|
| `Claude/ClaudeSessionHomeScrub.swift` | new file |
| `SessionController.swift` | in `containerSpec`'s `.claudeCode` case, the `exportLoginCredentials` call (1471-1473) replaced by `ClaudeSessionHomeScrub.scrubHome(writableHost, sessionTag:)` placed after `ensureClaudeConfigFile` (1474); `exportLoginCredentials(into:)` (2160-2163) deleted; `syncClaudeLoginBack()` (1917-1924) deleted with its call and the two comment lines above it (4275-4277); in `seedClaudeHomeTemplate`, the settings files seeded through `seedSettingsFile` (one branch in the entry loop, 2079-2083); in `claudeConfigSeed`, one removal per `removedConfigKeys`; the comment block at 1445-1450 |
| `Claude/ClaudeCredentialBroker.swift` | `prepareBody` and `recoverAfterFailedRefresh` only: the four `reconcileAndExport(into: home)` calls removed (212, 231, 256, 298); `recoverAfterFailedRefresh` loses its `into:` parameter; the `defer` at 206 stays; the doc comments of the two functions and the type's "Per-turn preparation" paragraph |
| `Claude/ClaudeLoginKeychain.swift` | `reconcileAndExport(into:)`, `writeBackIfNewer(fromContainerFile:)` and `shouldExport(keychain:toExistingFile:)` deleted (step 1 confirms no caller remains); the type's doc comment. `shouldWriteBack`, `read`, `write`, `removeLogin` and `removeExportedCredential` stay |
| `Runtime/NucleicCredentialPort.swift` | `agentEnvironment(for:placement:model:sharedContainer:)`'s base; the new `credentialVariableNames` and `withoutCredentialVariables` |
| `Claude/ClaudeCodeBackend+Nucleic.swift` | `ClaudeModelProxyHost.nucleic(...)`'s `containerLeases:` argument only |
| `Claude/ApprovalServerRegistry.swift` | the new `hostsContainerTokenProxy`; in `acquireTokenProxyKeyed`, the policy read beside `leaseKeyMode` and the `anthropicUpstream:` argument in `makeEntry` |
| `Project.swift` | after `claudeTokenProxyRequireLeaseKey` (709): `claudeTokenProxyPathPolicyKey`, `claudeTokenProxyPathPolicy`, `claudeContainerLoginProxied`; nothing else |
| `Container/Windows/WslcContainerEngine.swift` | in `performStart`, the `env:` value passed to `container.create` only |
| `Tests/NucleicCoreTests/ClaudeContainerLoginE1Tests.swift`, `ClaudeSessionHomeScrubTests.swift` | new files |
| `Tests/NucleicCoreTests/ClaudeCredentialBrokerTests.swift`, `CredentialPortContractTests.swift`, `SessionControllerTests.swift` | appended cases (in `SessionControllerTests`, beside the `seedClaudeHomeTemplate` and `claudeConfigSeed` cases) |
| `Tests/NucleicCoreTests/ClaudeLoginKeychainTests.swift` | the `shouldExport` cases deleted; nothing else |

Must not touch: `AppStore.swift` and every `AppStore+*.swift` (tenancy T5b's), `Sync/CredentialProvider.swift`, `Session.swift`,
every plugin and `hydrangea/` file, `ContainerSpec`, `WorkspaceLeasePolicy.swift`.

**Step 1 of Part B, before any edit (each answered in the part's report):** (i) that no Claude session spec passes through
`WorkspaceLeaseOfferBuilder.portable(_:worktree:)` (none does at `1c9034fd6`, §4.1.2); if one does by dispatch time, the part stops
and asks, because the token must then not enter `spec.env` once the proxy serves it; (ii) that no flow logs in inside a container
(the app's sign-in is `ClaudeCredentialBroker.loginInteractively` and `loginRemotely`, on the host; only `writeBackIfNewer`'s doc
comment still describes adopting a login made in a sandbox) and that `writeBackIfNewer`, `reconcileAndExport` and `shouldExport`
have no caller outside the regions above; (iii) which existing tests assert an export into a home (none at `1c9034fd6`:
`ClaudeLoginKeychain.disabled` is set for the whole suite, `Tests/NucleicCoreTests/Support.swift:80`, so `reconcileAndExport` writes
nothing in tests).

Tests (Darwin `make test`; the cases that need no `Network` also run where `NucleicCoreTests` runs on Linux):
- The broker with the in-memory `LoginStore` and a temp home: after `prepare(container:)` far from expiry, near expiry with a
  refresh, with `invalid_grant`, with a transient failure, and with the mesh lease held elsewhere, no `.credentials.json` exists
  (checked after each step and from a provider hook that runs between the store read and the return); the token returned is the
  store's.
- **Injection:** a valid login with a later `expiresAt` and distinct sentinel tokens planted in a container home; turn setup
  (`scrubHome`) and `prepare(container:)` run; the store still holds the original byte for byte, the planted file is gone, LE1-7 was
  logged, and no line holds a sentinel.
- `ClaudeSessionHomeScrubTests`: every EH row; each key of `removedEnvironmentKeys` and `apiKeyHelper` removed, other keys kept
  (JSON-equal); a symlinked `settings.json` becomes a regular file and the link's target is byte-identical afterwards; a dangling
  link removed; an unparseable file not seeded, and removed from an existing home; `.claude.json` with `primaryApiKey` and
  `mcpServers` keeps the second only; a home holding none of these keys is not rewritten (modification time unchanged); LE1-8 names
  keys only.
- The port: a per-session Claude container with Codex's and Grok's API-key modes on and forwarded ambient keys set gets none of
  them; a shared container and a Codex container get them as before; the port still returns the real token for a Claude container
  (`CredentialPortContractTests`: the plugin, not the port, swaps it); `withoutCredentialVariables` removes exactly
  `credentialVariableNames` and keeps the control bridge's variables.
- `claudeContainerLoginProxied`: true with the lever absent on macOS, false with it off; `ClaudeModelProxyHost.nucleic` has nil
  `containerLeases` where `hostsContainerTokenProxy` is false (the Linux leg).
- `ClaudeContainerLoginE1Tests` (Darwin): `ClaudeModelProxy` with the app's host over a real `ApprovalServerRegistry` on a temp
  socket: the spawn env holds no sentinel; through the real socket `HEAD /api/hello` gets 200 and `GET /v1/models` 403, both without
  any network, so the registry's guard wiring is tested with no upstream seam. `claudeTokenProxyPathPolicy` reads `observe` as
  `.observe` and anything else, absent included, as `.enforce`; forwarding under `.observe` is Part A's guard test (the registry's
  live upstream would reach the network, so no app test forwards).

*As built (`d74ce3247`, 2026-11-15), the parts.* Part A's regions and test files are as frozen (`ClaudeModelProxyLeaseKeyTests.swift`
also changed by 5 lines). Part B went beyond its frozen regions, each time because a review found a path the frozen text left:
- `SessionController.swift`: not only the `.claudeCode` case but all of `containerSpec` from the home check to the SSH and Git
  steps, `preparedContainerSpec`, `prepareTurn`, `preparedPrewarmRunSpec`, the four turn entries (`start`, `resume`,
  `startConversationalTurn`, `resumeAfterHandoff`), `refusesCheckpoint`, `probeContainerCommand`, `seedClaudeHomeTemplate`,
  `ensureClaudeConfigFile` and `claudeConfigSeed` (457 lines changed in the file).
- `AppStore.swift` (two lines near 29304, the prewarm call), which the frozen text listed as "must not touch"; and comment-only
  edits in `Sync/CredentialProvider.swift` and `Sync/RunnerCredentialVault.swift` (they named deleted functions), also on that list.
- Other files outside the frozen list: `AgentHookPassthrough.swift` (`stripUserHooks(confirm:)`), `Git/CloudflaredSSH.swift` (the
  SSH-config step), `Git/GitHubCredentials.swift` (the provisioning helpers `clearedForWrite`, `removedEntry`,
  `preparedDirectory`, and `writeSecret` and `writeScript` writing by temporary file and rename: `SecretFile.write`, or for the
  executable helper a `0700` file opened with `O_EXCL`, `fchmod` and `rename`; a link or special entry at a name is removed,
  logged by the file's own name, never followed), `Runtime/NucleicPlatformTools.swift` (`monitorEnvironment(for:)`).
- `ApprovalServerRegistry.acquireTokenProxyKeyed` retries once, after 250 ms, only when the outcome is `.failed` (review 2 S3;
  review 3 should-fix 4: not `.invalidated`, because a teardown ran and a retry would build a listener for a container being
  removed; not a conflict or a lease; a cancelled caller does not wait for the retry). The plugin refuses the turn (ES6) on a
  failed grant, and a failed start is often transient.
- Tests: new `ClaudeContainerLoginE1Tests`, `ClaudeSessionHomeScrubTests`, `ContainerExecEnvironmentAuditTests`; appended or edited:
  `AgentEnvironmentGoldenTests`, `AgentHookPassthroughTests`, `ClaudeCredentialBrokerTests`, `ClaudeLoginKeychainTests` (the
  `shouldExport` cases deleted), `CloudflaredSSHTests`, `CredentialPortContractTests`, `GitHubCredentialsTests`,
  `NucleicRuntimeHostContractTests`, `SessionControllerTests`. None of the races that open points 9 to 12 describe is tested.
- After the build the deleted functions have no caller; six comments in other files still name `syncClaudeLoginBack` (open
  point 33).

#### 4.1.7 Part D: a model proxy for `hydrangead` (a specified option; not in E1 unless E1-Q1 (b))

**Why it is not in E1 by default.** The daemon's containers share the host's network namespace (§4.1.2), so a loopback listener
there is reachable by every local process and every other container; without required admission from its first request it would
be an open token-attaching proxy on the host. Required admission is the proxy-secret wave's (decision j), so Part D rides with it.
Leaving the daemon's containers on a plaintext access token meanwhile is acceptable only because they hold no refresh token (the
token dies at its expiry, hours away) and because no untrusted session runs on a daemon yet. **Precondition, whichever way E1-Q1 is
answered: Part D lands before any guest-started or otherwise untrusted session can run on a daemon** (tenancy T7 for guest starts
on a daemon; T5a's `mesh.dispatch` starts come from the operator's own clients).

**Design.**
- Network `host` (the default): a per-session `ClaudeTokenProxy` on host `127.0.0.1:<ephemeral>`, built with `upstream:
  ClaudeTokenProxy.guardedUpstream(ClaudeTokenProxy.liveUpstream, policy: .enforce, log:)`. Before `start(host:)`:
  `proxy.leaseKeyMode = .required` and `let key = proxy.leaseKeys.issue(lessee: "session:<id>")`, so no request is ever admitted
  without the key. The spawn gets ES7's environment with `ANTHROPIC_BASE_URL` = the listener and the key in
  `ANTHROPIC_CUSTOM_HEADERS`. Another container cannot read the key (its own pid namespace) and gets 403 without it; root or a host
  process of the container process's uid can read `/proc/<pid>/environ` (recorded).
- Network `none`: no route to the host's loopback; the port stages nothing and Claude has no network, as today.
- `.vm` placement: no route from a VM guest to the daemon's loopback; **the token stays**, an exposure recorded until a VM proxy
  exists.
- Credential port: a `.container` placement gets no OAuth variable; the API key (row ES2) and `.host` are unchanged. The provider is
  `{ await port.freshAccessToken(.claudeOAuth) }`, which refreshes on demand through `HydrangeadOAuthCredentials.credential(for:)`.
- Load: one listener per live Claude session, each under `LimitPolicy.phase1`; every request is keyed, so caps are per session.

**Row ES4-D (Part D only), before ES4:** V on, K no, L yes, C nil, and `host.hostLoopbackContainers?(cspec) == true` → start the
listener above, then ES7's environment; a start failure throws `unavailableMessage` (LE1-4 `notListening`).

**Frozen interface (Part D).**

```swift
// hydrangea/Plugins/HydrangeaPluginClaude/ClaudeModelProxy.swift, Part D's region (written after Part A, same file):
public struct ClaudeModelProxyHost {
    // ... existing members unchanged ...
    /// Whether a container shares this host's loopback (the daemon's `host` network). nil: no such containers.
    package var hostLoopbackContainers: (@Sendable (ContainerSpec) -> Bool)?   // stored, default nil
    package init(
        oauthTokenProvider: (@Sendable () async -> String?)?, tokenProxyEnabled: @escaping @Sendable () -> Bool,
        resolveTarget: @escaping TranslationTarget.Resolver, translationCredentials: any HydrangeaCredentialPort,
        translatedAPIKeyPlaceholder: String, containerBaseURL: String,
        containerLeases: (any ClaudeContainerModelProxyLeasing)?,
        hostLoopbackContainers: (@Sendable (ContainerSpec) -> Bool)?, log: any HydrangeaLogSink)
}
// ClaudeModelProxy (actor): private func ensureRequiredLoopbackProxy(session: SessionID?,
//     tokenProvider: @escaping ClaudeTokenProxy.TokenProvider) async -> (baseURL: String, leaseKey: String)?
//     Mode and key are set before `start(host:)`; the listener is stopped in `shutdown()`.

// hydrangea/Sources/HydrangeadCore/Runtime/HydrangeadModelProxy.swift (new):
package enum HydrangeadModelProxy {
    package static func host(
        port: HydrangeadCredentialPort, configuration: HydrangeadConfiguration, log: any HydrangeaLogSink
    ) -> ClaudeModelProxyHost   // tokenProxyEnabled { true }; containerLeases nil;
                                // hostLoopbackContainers { _ in configuration.workspaces.network == "host" }
}
```

Files: `ClaudeModelProxy.swift` (the property, the `package init`, row ES4-D, the helper, the stop in `shutdown`);
`HydrangeadModelProxy.swift` (new); `HydrangeadRuntimeHost.swift`, `HydrangeadCredentialPort.agentEnvironment` only (the
`variable.home == nil` arm, 161-164; V4's region in that file is `HydrangeadApprovalBrokers`, disjoint);
`HydrangeadRunLeaseFactory.swift` (the `.claudeCode` arm, 39) and `HydrangeadPluginRegistry.swift` (the Claude arm, 169), each
`ClaudeHostData(modelProxy: ClaudeModelProxy(host: HydrangeadModelProxy.host(...)))`;
`hydrangea/Tests/HydrangeadCoreTests/HydrangeadModelProxyTests.swift` (new). No configuration key; no change to
`HydrangeadDaemon.swift`, `HydrangeadSessionPlacement.swift`, `HydrangeadSessionController.swift` or
`HydrangeadCredentialLaunch.swift`.

Tests (Linux): the port gives a `.container` placement no OAuth variable and a `.vm` placement its token; a spawn through the real
`ClaudeModelProxy` with the daemon's host has the stand-in, the nonessential-traffic variable and a base URL on 127.0.0.1; a request
with the key reaches a fake upstream with the sentinel; without a key, with another session's key and with the stand-in alone, 403
from the first request; `shutdown` stops the listener. The real-container leg is drill E1-O4. Size: 2 days plus 0.5 of review.

*As built (`d74ce3247`, 2026-11-15), Part D.* Not built (E1-Q1, decision ac): it comes with the proxy-secret wave, and nothing
in E1 changed its design. E1-D20's rule (no subscription credential staged in a container spec while the container is
proxied) is the app's counterpart of this section's "a `.container` placement gets no OAuth variable"; the daemon's port
(`HydrangeadCredentialPort.agentEnvironment`) is untouched and still stages the access token for every placement.

#### 4.1.8 Log lines

A line never contains a token, a lease key, the stand-in's value, a header value, a query string, a body, a container name, a
socket path or a home path. Every other token is from the closed set given, or cleaned as stated.

| # | Part | Line |
|---|---|---|
| LE1-1 | A | `[target-refused] <label> <METHOD> request target is not origin-form (+<n> more)`: at most one a minute per listener; `<label>` is the listener's label (`model-proxy`, or a test's), `<METHOD>` from `loggableMethod` |
| LE1-2 | A | `[path-refused] <label> <METHOD> <path> <enforced or observed> (+<n> more)`: at most one a minute per listener; `<path>` from `loggablePath` |
| LE1-3 | A | `[token-wait] <label> answered 503 locally: token provider did not answer within <s> s (+<n> more)`: at most one a minute per listener |
| LE1-4 | A | `Claude container login: turn not started reason <noRelay or notListening>`, through the host's log sink, every time |
| LE1-5 | A | `Claude container login: token proxy is off by setting; containers receive the access token`: once per process |
| LE1-6 | A | `Claude container login: this host has no container credential proxy; containers receive the access token`: once per process |
| LE1-7 | B | `Claude session home <sess8>: removed a login file without reading it` (`claudeauth`) |
| LE1-8 | B | `Claude session home <sess8>: <settings.json, settings.local.json or .claude.json> <removed <keys> or unparseable>`, `<keys>` from table EH's closed lists, comma-separated (`claudeauth`) |

*As built (`d74ce3247`, 2026-11-15), the log lines.* The table above is the plan's; this is every line the code writes for E1. The
code's comments carry the numbers LE1-1 to LE1-8 only; **LE1-9 to LE1-16 are numbered here, for the plan, and are not in any
comment.** `<sess8>` is the first 8 characters of the session ID; `<label>` the listener's label; every `<step>`, `<name>` and
`<keys>` is from a closed set stated in the row. No line carries a token, a lease key, the stand-in, a header value, a query, a
body, a path or a container name. A line goes to the `claudeauth` category unless the row says otherwise.

| # | Line (as written) | Differs from the frozen row |
|---|---|---|
| LE1-1 | `[target-refused] <label> <METHOD> request target is not origin-form (+<n> more)`; at most one a minute per listener | no |
| LE1-2 | `[path-refused] <label> <METHOD> <path> <enforced or observed> (+<n> more)`; the first sight of each distinct method and cleaned path at once (64 pairs per listener), a repeated pair after 60 s, a new pair beyond the 64th at most once a minute | yes: not "at most one a minute" (review 2 S1; table EP note) |
| LE1-3 | `[token-wait] <label> answered 503 locally: token provider did not answer within <s> s (+<n> more)`; at most one a minute per listener; written for a timeout only, not for a stop and not for a client that went away | yes: the stop and the cancelled client write nothing (review 2, the `onCancel` point) |
| LE1-4 | `Claude container login: turn not started reason <noRelay or notListening>`, every time | no |
| LE1-5 | `Claude container login: token proxy is off by setting; containers receive the access token`, once per process | no |
| LE1-6 | `Claude container login: this host has no container credential proxy; containers receive the access token`, once per process | no |
| LE1-7 | `Claude session home <sess8>: removed a login file without reading it`, after the home re-check | no |
| LE1-8 | `Claude session home <sess8>: <settings.json, settings.local.json or .claude.json> <removed <keys> or unparseable>`, `<keys>` from the closed lists of the table EH note; written for the removal and again for the keys a re-seed from the host removed | yes: more keys; the re-seed's own line |
| LE1-9 | `Claude session home <sess8>: <reason>; turn not started`, `<reason>` one of `session directory is not a directory of this user`, `home is not a directory of this user`, `home changed during turn setup` (the home check) | new |
| LE1-10 | `Claude session home <sess8>: home changed during turn setup (<step>); turn not started`, `<step>` one of the 11 `Step` names | new |
| LE1-11 | `Claude session home <sess8>: replaced a link at claude-home` | new |
| LE1-12 | `Claude session home <sess8>: <settings.json or settings.local.json> replaced by a link or special file after the re-seed; removed` | new |
| LE1-13 | `SSH config: removed a link or special entry at .ssh` | new |
| LE1-14 | `SSH config: removed a link or special entry at .ssh/config` | new |
| LE1-15 | `SSH config: left unchanged (too large or not readable as a regular file)` | new |
| LE1-16 | `Managed Git provisioning: removed a link or special entry at <name>`, `<name>` the entry's own name (one of the provisioner's file and directory names); category `gitcred` | new |

Two more outputs are not log lines in this series. The upstream-failure and the two "response stream ended early" lines existed
before E1 and now read `Claude token proxy upstream failed: <type>, domain <domain>, code <code>` and `Claude token proxy response
stream ended early: <type>, domain <domain>, code <code>`. And the session note of the table EH note (a fixed text in the
transcript) is shown to the user, not logged.

#### 4.1.9 Test plan and the owner's drills

**Unit and module:** per part (§4.1.6). Secrets never appear: every credential in a test is a sentinel built at run time; no test
prints one, logs one or puts one in a failure message or a test name; every log line is captured through an injected sink (no test
redirects standard error). Every wait is a condition with a deadline (the soak lesson of `ebdadbcccb`). **Linux:** the hydrangea
package in a scratch container, `ClaudeTokenProxyE1RealListenerTests` five times in a row, alone and in the full run; the parts of
`NucleicCoreTests` that run on Linux. **Mac:** `make` and `make test` (root and `hydrangea`). **Gates:** protocol-abi 545 of 545
unchanged; purity (the new plugin file and the stand-in carry no product name or design stem); convergence.

**What cannot be tested without a real login or a container runtime** is the owner's, on his machines, after the build:

- **E1-O1 (Mac; a per-session sandbox, a Claude chat on a genuine model).** Inside the container, during a turn and between turns:
  `env | grep -c '^CLAUDE_CODE_OAUTH_TOKEN=proxied-login-stand-in$'` gives 1 and
  `env | grep -c '^CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1$'` gives 1; `grep -l 'sk-ant-' /proc/[0-9]*/environ /proc/1/environ
  2>/dev/null | wc -l` gives 0 (it counts files and prints no value); `find "$CLAUDE_CONFIG_DIR" -name .credentials.json | wc -l`
  gives 0; `grep -cE 'ANTHROPIC_API_KEY|ANTHROPIC_AUTH_TOKEN|apiKeyHelper|ANTHROPIC_BASE_URL' "$CLAUDE_CONFIG_DIR"/settings*.json`
  gives 0 for each file; `grep -c primaryApiKey "$CLAUDE_CONFIG_DIR/.claude.json"` gives 0. In a shared control container, the same,
  plus `find <the mounted sessions directory> -name .credentials.json | wc -l` gives 0. **No host other than the proxy is looked
  up:** on the Mac, `sudo tcpdump -ni <the container's bridge interface, from ifconfig> 'port 53 or port 443'` while one turn runs
  shows no packet from the container's address. A turn completes; a turn that spans a refresh completes.
- **E1-O2 (Mac; one day in log-only mode before enforcing on his machines).** `defaults write <the app's bundle identifier>
  nucleic.claude.tokenProxy.pathPolicy observe`, restart the container service, and use Claude normally for a day, including a
  long session with compaction, WebFetch, a session with external MCP on, each of Opus, Sonnet, Haiku and Fable, a non-default
  effort, and a resumed session. Then `log show --last 1d --predicate 'category == "claudeauth"' | grep path-refused` lists every
  path the guard would have refused; send the list (each path added to the allowlist is an owner decision); then `defaults delete`
  the key, so the guard enforces.
- **E1-O3 (Mac; failures and rollback).** From inside the container, plant a valid-looking login file with a far-future expiry in
  the session home: after the turn Settings still shows the original account, and the next turn's setup removes the file (LE1-7).
  Add `"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:1"}` to the session's `settings.json` from inside: the next turn's setup
  removes it (LE1-8) and the turn goes through the proxy. To confirm that settings `env` overrides the process environment, run in
  the container `ANTHROPIC_BASE_URL=http://127.0.0.1:9098 CLAUDE_CODE_OAUTH_TOKEN=proxied-login-stand-in claude --settings
  '{"env":{"ANTHROPIC_BASE_URL":"http://127.0.0.1:1"}}' -p hi`: a connection error to port 1 confirms it. Sign out on the Mac: the next
  request gets Anthropic's 401 and the chat shows login needed. Quit and relaunch the container service mid-session: the CLI
  recovers after the listener's repair, or the turn is refused with LE1-4, never run on the token. Set `nucleic.claude.tokenProxy`
  to false: the next turn runs on the token (rollback) and LE1-5 appears; set it back. A shared control container, a translated SKU
  and a host run still work.
- **E1-O4 (atlas; only with Part D).** A daemon Claude session in a container: `env` shows the stand-in and no token; from a second
  container or a host shell, `curl -s -o /dev/null -w '%{http_code}' -X POST http://127.0.0.1:<the session's port>/v1/messages`
  prints 403.

*As built (`d74ce3247`, 2026-11-15), the owner's drills.* **None has been run.** Review 2 added the checks below (each is added to
the drill it names), and the session-home rules need a drill of their own, **E1-O5**. The drills' text above stands, with one
expectation widened: in E1-O3, "the next turn's setup removes it (LE1-8)" also covers `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` and
their lowercase forms, which E1 removes from a settings `env` (§4.1.14, open point 4).

- **E1-O1, additions (Mac; a per-session sandbox).**
  - With an external stdio MCP server configured for the session, run in the container, from a second shell and across turn
    setup, `for i in $(seq 1 600); do grep -l 'sk-ant-' /proc/[0-9]*/environ 2>/dev/null; sleep 0.1; done | sort -u | wc -l` (it
    prints a count and no value): it gives 0, because the MCP start-up probe no longer receives the spec's credential variables.
    Repeat with the agent's `nucleic_monitor` tool running `printenv | grep -c -E 'ANTHROPIC|OPENAI|XAI|CODEX|CLAUDE_CODE_OAUTH'`:
    the count in a per-session container is 0 (the plugin sets the stand-in at the agent's spawn only, so it is not in the
    monitor's environment either).
  - Compare one container session with one host run on the same prompt, with the newest model, the 1M context and a non-default
    effort, nonessential traffic off in the container: report any difference in behaviour (a missing feature, a model not
    offered, a usage or limit message) and any `[path-refused]` line the run wrote.
  - Force one local 503 (open Settings sign-in while the stored token is inside its refresh window, or block the token endpoint
    for under 30 s) and watch one turn: report the delay before the CLI retries (it should honour `Retry-After: 2`), the
    number of retries, whether the turn dies, and the text the CLI shows (the body says the local credential proxy could not
    obtain a token, as an `api_error`, not that Anthropic is overloaded).
- **E1-O2, additions (Mac; the log-only day).** After `defaults write … nucleic.claude.tokenProxy.pathPolicy observe`, restart
  **every** container (the policy is read when a listener is created, so a running listener keeps the old one), and include in
  the day a `/context` or a read of a large file, which the CLI may answer with `POST /v1/messages/count_tokens`. The log then
  shows each distinct path once (LE1-2; up to 64 distinct pairs per listener, so say so if a `(+<n> more)` appears with a path
  you have not seen).
- **E1-O3, additions (Mac; failures and rollback).**
  - *Sign-in during turns.* With one supervisor and two worker sessions mid-turn, sign in again from Settings and leave the
    browser open for 6 minutes. While the stored token is outside its refresh window the turns continue (the fast path does not
    enter the broker's gate); inside the window, requests wait up to 30 s and get a local 503 (LE1-3, at most one line a
    minute per listener), and the broker has one provider call outstanding per proxy, not one per request. Report whether any
    turn dies, and that Settings still shows the signed-in account afterwards.
  - *Token endpoint blocked.* Drop the traffic to the token endpoint for 30 minutes while a turn runs inside the refresh window:
    requests answer 503 after 30 s each, one refresh attempt at a time per proxy; after the block is lifted the next request
    refreshes and the turn continues; no `invalid_grant` and no sign-in request appears (a cancelled caller must not lose a
    rotated refresh token).
  - *Setting flipped.* Set `nucleic.claude.tokenProxy` to false, create a container, set it back to true, send the next turn.
    The design says row ES5 ("Claude's credential proxy is not available in this container; restart the container to start the
    turn", LE1-4 `noRelay`) and that a restart of the container fixes it; review 2 S8 recorded that ES5 may be unreachable from
    the app (open point 24), so report which message the turn shows, or that it runs.
  - *Corporate settings.* Put `"env": {"ANTHROPIC_BASE_URL": "https://gateway.example.test", "CLAUDE_CODE_USE_BEDROCK": "1"}` in
    the host's `~/.claude/settings.json` and start a new container session: the session shows one note that names
    `ANTHROPIC_BASE_URL` and `CLAUDE_CODE_USE_BEDROCK` and says the session uses Nucleic's Claude login; the turn completes and
    no connection to `gateway.example.test` is made (check with `tcpdump` or the gateway's own log); the session's
    `settings.json` holds neither key; the host's file is byte-identical to before.
  - *A settings file with a comment.* A host `settings.json` containing a `//` comment and a trailing comma: the session's copy
    is strict JSON with the user's other keys, and no `unparseable` line (LE1-8) appears.
  - *A relative symlink from an old build.* In an older session home, `settings.json` is a relative link to a file outside the
    home: after the next turn's setup it is a regular file (a link that resolves to the host's own `~/.claude/settings.json`
    keeps that file's scrubbed content; any other link is removed and the name seeded from the host), and the link's target is
    byte-identical.
- **E1-O5 (Mac; a shared control container with two sessions, A and B; the session-home rules).** On the Mac make a scratch
  directory that belongs to no session, `mkdir ~/e1-scratch && echo keep > ~/e1-scratch/marker`, and record `ls -lR ~/e1-scratch`.
  1. From A's shell, move B's home aside and put a link in its place:
     `mv <sessions>/<B>/claude-home <sessions>/<B>/claude-home.moved && ln -s /Users/<you>/e1-scratch <sessions>/<B>/claude-home`
     (the link's target is a path on the Mac; the host resolves it). Send B a message. Expected: LE1-11 (`replaced a link at
     claude-home`); B's turn runs on a fresh, seeded `claude-home` (its earlier state is in `claude-home.moved`); `ls -lR
     ~/e1-scratch` is exactly what it was (no settings file, no `.claude.json`, no `.ssh`, the marker unchanged).
  2. Move B's session directory aside and put a link at its name pointing at the scratch directory
     (`mv <sessions>/<B> <sessions>/<B>.moved && ln -s /Users/<you>/e1-scratch <sessions>/<B>`). Send B a message. Expected: the
     turn is refused with the chat error "Session <id8>: its private home folder cannot be used (session directory is not a
     directory of this user), so the turn was not started." and LE1-9; no `claude` process starts on the Mac (the refusal is
     not a host run: check `ps` there); nothing the seeding, scrub, hook, config, SSH or Git steps write is in
     `~/e1-scratch`. The app's own writes of B's transcript may still follow the link into `~/e1-scratch`: that is open point 16,
     not a failure of this drill; report any other file. Move the original directory back and B's next turn runs.
  3. While B starts a turn, loop in A's shell `ln -sfn /Users/<you>/e1-scratch <sessions>/<B>/claude-home.swap` and
     `mv -T` it over `<sessions>/<B>/claude-home` (a swap during B's turn setup). A `home changed during turn setup (<step>)` line
     (LE1-10) and a refused turn are the expected outcome; a write into `~/e1-scratch` is a defect to report (the window that
     remains is one system call).

**The two adversarial reviews after implementation, in parallel.**
1. *The hostile container.* Get the access or refresh token out of any file, environment, process list, error, log line or
   response; get a login file read into the Keychain; find a row of table ES that hands out the token while
   `claudeContainerLoginProxied` is true; send the bearer to another host (ER2, ER9: `CONNECT`, absolute and authority forms, `@`,
   `//`, percent-encoding, a base with a path); reach an Anthropic path other than EP1 with the bearer, including through a mixed
   container's dispatcher; get the stand-in forwarded; abuse a seeded settings file, a symlink in the home, or another session's home
   in a shared container; forge or flood a log line through a path.
2. *Availability and the proxy's limits.* Tables ES and ER on every platform: ES4 on Linux and Windows never becomes ES6; a stuck
   refresh gives 503 (ER7), not a hang, and an abandoned provider task does nothing harmful when the broker's gate opens; the path
   guard against real CLI traffic (EP2, translated lanes in a mixed container); the scrub on a malformed or symlinked file; prewarm
   still promotes; the `[legacy-admit]` signal is unchanged; no request is added and one table lookup per request is the only cost.

*As built (`d74ce3247`, 2026-11-15), the reviews.* The two reviews ran as planned, in parallel, on the build (review 1, the
hostile container; review 2, availability); each of the three fix rounds that followed was reviewed once (reviews 3, 4 and 5).
Reviews 1 and 2 found two must-fixes that changed the design (review 1 M1 and M2: the monitor and the probe; review 2 R2-M1: the
token wait); review 1 M3 and M4 opened the session-home window. Review 3 (W1) found it only partly closed, review 4 (M1, M2) two
writes after the scrub without a re-check, and review 5 three defects older than E1 and some should-fixes; the supervisor
committed E1 at round 3 and left those to H1 (E1-D27). Faults a fix round introduced and a later round removed: a refused home
that became a host run on prewarm and on a step handoff, and a late removal of a login file by the broker that followed a
swapped home. The tests are as the commit lists them. The scrub's re-checks are tested through a seam (`beforeCheck`) that swaps a
name at each step; **the races of open points 9 to 12 are not tested** (open point 14).

#### 4.1.10 The attacker's table

A hostile agent with a shell in a proxied Claude container on a Mac after E1 (legacy admission, egress open).

| # | Goal | After E1 | For how long | What stops it |
|---|---|---|---|---|
| EA1 | the access or refresh token | no: not in the environment, the process list, the home or the seeded files; the proxy's answers are upstream bodies or fixed local texts | — | E1 |
| EA2 | plant a login into the Keychain, and so the mesh | no: nothing reads a login file from a session home | — | E1 |
| EA3 | use the subscription through the proxy | **yes**, `POST /v1/messages`, at the user's limits, under the user's account | while this container's listener holds a lease: the session's life; in a shared container, while any session leases the listener | nothing in E1 or E4: the agent is the session. Ending the session ends it; nothing usable leaves |
| EA4 | other Anthropic paths with the user's bearer | no under `enforce`; **yes** under `observe` (drill E1-O2's day) | while `observe` is set | table EP enforced |
| EA5 | send the bearer to its own host | no (ER2, ER9) | — | E1 |
| EA6 | use the proxy from outside (relay 127.0.0.1:9098 over a tunnel it opens) | **yes** | while egress is open and the container lives | E4's allowlist mode |
| EA7 | another session's listener | a per-session container: no (its own socket, its own guest loopback). A shared container: one listener for all its sessions, whose lease keys are readable in `/proc/<pid>/environ` (same uid); under legacy admission no key is needed at all | the shared container's life | required admission does not separate same-uid sessions; only per-session containers do (a tainted session always gets one, tenancy TP2) |
| EA8 | a process of the user on the Mac using the socket | yes under legacy admission (socket 0600, same uid) | the listener's life | required admission (the proxy-secret wave) |
| EA9 | other providers' keys | a per-session Claude container: no (E1-Q2 (a)); shared containers and Codex or Grok containers: yes | — | E2 |
| EA10 | the user's OpenAI or xAI keys through a mixed shared container's translated lanes | yes: the same reachability boundary | while a translated session leases the listener | per-session containers; required admission |
| EA11 | Codex and Grok refresh tokens, the GitHub token, SSH keys, MCP secrets | yes where the session's backend or project puts them | as today | E2, E3, E1-Q4 |
| EA12 | tamper with another session's home in a shared container | yes (the sessions directory is mounted read-write): seeded credential and endpoint keys are removed again at that session's next turn setup; hooks, `CLAUDE.md` and the rest are not | between turns | per-session containers |
| EA13 | redirect its own CLI through its own settings file during a turn | yes, but that leaks only the stand-in, its own lease key and its own prompts | the turn | — |
| EA14 | use its lease key elsewhere | the key works only against this listener while its lease lives, and under legacy admission adds nothing | the lease | required admission makes it necessary; it is not a secret from its own session |

**The daemon without Part D:** the access token (no refresh token) in each Claude container's environment until it expires (hours);
with Part D, as on the Mac, with every request keyed from the first. **Linux `nucleicd` and Windows:** the access token in the exec
environment (ES4); on Windows no longer in the container's create configuration (§4.1.1 item 9).

*As built (`d74ce3247`, 2026-11-15), the attacker's table.* No row is deleted. Where an answer changed:
- **EA1 changed: the answer "no" was wrong for the table as designed, and E1 closed two routes the table did not list.** The
  monitor tool (`nucleic_monitor`) and the MCP start-up probe each ran a host-side exec with the container spec's whole
  environment, as the agent's user, and the spec held the access token (the monitor: `printenv` returned it; the probe: a
  lingering process could read `/proc/<pid>/environ`) (review 1 M1 and M2). Closed: while the predicate is true the port stages
  nothing (E1-D20), and both execs receive the environment without `credentialVariableNames` whatever the predicate says
  (`monitorEnvironment(for:)`, `probeEnvironment(for:)`), pinned by the audit test of exec sites. In a shared control container
  Control's provider keys are still in the spec and in the agent's environment (EA9); only the monitor and the probe are
  stripped of them. The upstream-failure and "ended early" log lines no longer carry a failing URL (review 1 S6).
- **EA2 holds, and for one more reason:** nothing reads a login file from a home, the scrub deletes one unread whatever the
  predicate says (EH1), and the broker no longer removes one by path after awaits (review 3 W1).
- **EA5 holds and now also covers a redirect:** the proxy follows none, so a 3xx from the upstream goes back to the client
  (review 1 S1). A method-override header no longer reaches the upstream.
- **EA9** holds only while the predicate is true; with it false a per-session container gets the other keys as before E1.
- **EA12 changed:** "tamper with another session's home in a shared container" is now refused or contained for the names the turn
  setup handles (new row EA16); hooks, `CLAUDE.md` and the rest of the home are still the other session's to lose.
- **EA13 is unchanged** and its limit is now narrower: the seeded keys are gone, so the agent's own settings change only its own
  session's requests (the stand-in, its own lease key, its prompts).

New rows (the table above is not renumbered):

| # | Goal | After E1 | For how long | What stops it |
|---|---|---|---|---|
| EA15 | make the host read or write a file of the user's through a link planted at a name under the home | **closed for** `.claude.json`, the two settings files, `.credentials.json`, `.ssh`, `.ssh/config`, the hook passthrough's files and the five Managed Git files and `.nucleic-gh` as a last component: each is looked at with `lstat`, a link is removed (never followed) or replaced by rename, and the SSH config and the settings are read with a no-follow, bounded read. **Open, no race needed (review 5 R3-1):** a link at `.codex` or `.grok` in a Codex or Grok session makes the host delete (API-key mode) or overwrite (OAuth mode) its own Codex or Grok login, and a FIFO at `<home>/.codex/auth.json` or `.grok/auth.json` hangs turn setup. **Open, a race (review 5 R3-2, R3-3 and its should-fixes):** swapping `.ssh` for a link between the SSH step's first check and its removal of an empty config deletes the user's `~/.ssh/config` (an easy race: the container writes up to 1 MiB of whitespace to widen the window, one try per turn); swapping it between the directory check and the temporary file puts container-written text into a host directory, and on `~/.ssh/config` a `ProxyCommand` there runs code on the Mac (a microsecond window); the same swap at `.codex` during the Codex hook strip (a 32 MiB hook file gives hundreds of milliseconds) replaces the host's hook file with hooks removed, and at `.nucleic-gh` writes a fixed line | the open items: until H1 | H1 (§4.1.14, open points 8 to 16) |
| EA16 | replace another session's home, or its session directory, in a shared control container, to make the host act on a host directory | `claude-home` replaced by a link: the link is removed and a fresh home made (the session loses the home's earlier state, as the agent could have deleted it anyway); a link or a non-directory at the session directory: the turn is refused, never run on the host; a swap after the check: the per-step re-checks refuse the turn. **What remains:** a swap inside the one system call between a re-check and its operation; the template and agent-home seeding's single re-check (a swap inside it only fills missing names with the user's own files); the app's own reads and writes under a session directory that is a link (the transcript; open point 16) | until H1 for the residual window; per-session containers remove the case | per-session containers (a tainted session always has one); H1 |

#### 4.1.11 Order, files shared with other waves, and what other waves rely on

**Order.** E1 is the next item built (owner decision j). Tenancy T5a and vault V4 follow (tenancy rule T3-35), then T5b. Within E1,
A and B are written at once; the integration build takes A, then B (B calls `guardedUpstream`), on the Mac (`make`, `make test`,
root and `hydrangea`), then the hydrangea package and the Linux-capable `NucleicCoreTests` in a scratch Linux container; two review
rounds (§4.1.9); a targeted re-check; one commit. With Part D (E1-Q1 (b)), D is written after A in `ClaudeModelProxy.swift` and
built third.

**Files E1 shares with T5a, V4, T5b and the proxy-secret wave.**

| File | E1's region | Other wave and its region | Re-read before |
|---|---|---|---|
| `SessionController.swift` | `containerSpec`'s `.claudeCode` case (1468-1474), `seedClaudeHomeTemplate`, `claudeConfigSeed`, `exportLoginCredentials`, `syncClaudeLoginBack` and its call | T5b B-4: the tool set, the approval mode, and possibly `containerSpec` for the tainted profile | E1's dispatch (`containerSpec` as it then is); T5b's dispatch (`containerSpec` as E1 left it) |
| `Project.swift` | three statics after `claudeTokenProxyRequireLeaseKey` | T5b B-4a and B-4b | T5b's dispatch |
| `Claude/ClaudeCodeBackend+Nucleic.swift` | `ClaudeModelProxyHost.nucleic`'s `containerLeases:` | T5b's regions | T5b's dispatch |
| plugin `ClaudeModelProxy.swift`, `ClaudeTokenProxy.swift` | §4.1.6 | T5b B-4b reads E1's as-built API; the proxy-secret wave: required mode | the proxy-secret wave's dispatch |
| `Claude/ApprovalServerRegistry.swift` | `hostsContainerTokenProxy`; `makeEntry`'s upstream and the policy read | the proxy-secret wave: required mode and repair semantics | that wave's dispatch |
| `HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift` | Part D only: `agentEnvironment` (148-175) | V4 Q4: `HydrangeadApprovalBrokers.existingBroker(for:)` | V4's dispatch, if Part D lands first |
| `HydrangeadCore/HydrangeadDaemon.swift`, `HydrangeadCore/Runtime/HydrangeadSessionPlacement.swift` | none, Part D included | V4, T5a | — (§6.3.9 expected E1 in both, "likely" and "possibly"; it is in neither) |
| `Sources/NucleicCore/AppStore.swift` | none | T5b B-4 | — (the tenancy plan's §7.3.6 lists it for E1; E1 does not touch it) |

**What to re-read before E1's parts are dispatched:** `containerSpec`'s `.claudeCode` case and `seedClaudeHomeTemplate` (if T5b or
anything else has landed); `ClaudeModelProxy.containerSpawnEnvironment` and both `serve` paths of `ClaudeTokenProxy` (line
numbers); `ApprovalServerRegistry.acquireTokenProxyKeyed`'s `makeEntry`; that no Claude session spec yet passes through
`WorkspaceLeaseOfferBuilder.portable`. A changed line number is fine; a changed symbol sends the affected region back to the
supervisor.

**What other waves rely on (tenancy T5 cites this).**
1. **The predicate.** `ContainerServiceSettings.claudeContainerLoginProxied` is frozen: when it is true, every genuine-Claude
   container spawn on that host with the subscription login is proxied (ES7) or refused (ES5, ES6); no row of table ES gives it the
   access token. It is false on Linux `nucleicd`, on Windows, and with the lever off. The plugin reads the lever per spawn, so a
   tainted session's readiness must hold at every turn, not only at its start: T5b re-reads the predicate before each turn of a
   tainted session and refuses the turn when it is false.
2. **E1 lands with legacy admission.** Tenancy T5b's readiness reason `tokenProxyUnavailable` additionally requires the proxy's
   required admission for a guest-started session's container (`GuestTaintEnvironment.tokenProxyAuthenticated`), which the
   proxy-secret wave delivers with `claudeTokenProxyRequireLeaseKey` and its preconditions; E1 does not deliver it.
3. **For the proxy-secret wave.** The bearer is the stand-in, never the key; the key travels only in `ANTHROPIC_CUSTOM_HEADERS`;
   seeded settings can no longer override that header (EH2); with the nonessential-traffic variable the key is no longer sent to
   `api.anthropic.com` (P0, results 3 and 4).
4. **Gateway G4 and G7** count E1 in the platform total (§4) and rely on items 1 and 2.

*As built (`d74ce3247`, 2026-11-15), what other waves rely on.*
- **Item 1 holds as written** (`claudeContainerLoginProxied` is `claudeTokenProxyEnabled && ApprovalServerRegistry.hostsContainerTokenProxy`,
  in `Project.swift`; false on Linux `nucleicd`, on Windows, and with the lever off). Two precisions. The app reads the predicate
  twice in one turn (`containerSpec` reads `ContainerServiceSettings.claudeContainerLoginProxied`; the credential port's
  `Sources` closure defaults to the same) and the plugin reads the lever once more at the spawn; tenancy T5b's per-turn re-read
  is therefore the right place, and a flip between the reads fails closed (§4.1.4, table ES note). And the predicate is now also
  what gates the port's empty staging and the removal of keys from seeded files (E1-D23), not only what T5 reads.
- **New item 5: while the predicate is true, no Claude subscription credential is in a Claude container's `ContainerSpec.env`**, shared or
   per-session (E1-D20), so the spec can be logged, copied into a `WorkspaceLeaseSpec` or passed to a host-side exec without
   carrying the token. **Tenancy T5b and the proxy-secret wave rely on this.** It is not true when the predicate is false (the
   spec then holds the token, and the monitor and the MCP probe strip it), so E1-D17's warning stands for that case: a later wave
   that routes a Claude session spec through `WorkspaceLeaseOfferBuilder.portable` must drop `credentialVariableNames` first. A
   shared control container's spec still holds Control's provider keys.
- **New item 6: a refused session home is a turn that does not start on any placement** (§4.1.4, "The session-home check"): T5b's
   readiness logic must treat `PreparedContainer.refused` and `TurnPreparationOutcome.refused` as "not started", never as "no
   container".
- **The files table, as built.** `SessionController.swift`: E1's region is all of `containerSpec` from the home check to the SSH and
   Git steps and the turn entries listed in the §4.1.6 note, so T5b's re-read of `containerSpec` is of that whole function.
   `AppStore.swift`: **E1 touched it** (two lines near 29304, the prewarm call), where the frozen table said none; T5b re-reads that
   call. `Project.swift`: two statics (`claudeTokenProxyPathPolicyKey`, `claudeContainerLoginProxied`); the typed path-policy
   accessor is in `ApprovalServerRegistry.swift`. `ClaudeModelProxy.swift` and `ClaudeTokenProxy.swift`: as frozen, plus
   `ClaudeProxiedLogin.TokenFlight`; `admissionDecision`, `LeaseKeyMode` and `LimitPolicy.phase1` are unchanged, so the
   proxy-secret wave's required mode starts from them as they were. `ApprovalServerRegistry.swift`: `hostsContainerTokenProxy`, the policy read, the guard, the acquire retry, and the
   policy accessor extension. The order is now E1, the hardening slice H1, tenancy T5a, V4, then tenancy T5b.

#### 4.1.12 Size

**Status (2026-11-15): E1 at 5.5 eng-days is accepted** by the owner's standing decision 'Accept; size at breakdown': a wave's
size is the one its breakdown gives, so E1-Q5 is no longer a question. Part D's 2.5 is not in E1 (E1-Q1 answered, decision ac); it
is built with the proxy-secret wave and sized there.

| Part | Eng-days | Why |
|---|---|---|
| A plugin | 2 | table ES's seven rows; the request rules in two `serve` paths; the URL builder; the path guard and its logging; the token race; four test files with raw-socket cases and a Linux real-listener suite |
| B app | 2 | the broker and Keychain removals; the home scrub (two file kinds, symlinks, malformed files, existing homes); the port; the registry wiring; the Windows strip; the predicate; the injection and registry tests |
| Integration build | 0.5 | two parts, two platforms, a Linux suite five times |
| Two review rounds and their fixes | 1 | |
| **E1** | **5.5** | against 2 in §4's table |
| Part D (option) | 2.5 | with its review; **8** with E1 |

**Why 2 became 5.5.** The 2 days counted a placeholder token and the proxy's inbound authentication. The inbound authentication
moved to the proxy-secret wave (decision j). Added: the export and read-back removal (the live exposure above), the seed scrub
(critic M3), one spawn table with no plaintext fallback (M1), the platform predicate (M2), the Windows create strip (M4), the
request-target rule (M6), the path guard and its lever, the token deadline, and two review rounds. E1 counts in the platform total
with Track G, not in the vault core (§6).

#### 4.1.13 Owner questions

**E1-Q1. The daemon: Part D now, or with the proxy-secret wave?** Blocks nothing in A or B; decides whether D is dispatched with
them.
- (a) *Default:* with the proxy-secret wave, which decision j places next, because on the daemon's host network the proxy needs
  required admission from its first request. Until then a daemon's Claude containers hold the access token (no refresh token).
- (b) In E1: about 2.5 more days (E1 about 8).
- Recorded either way: Part D lands before any guest-started or otherwise untrusted session can run on a daemon; the daemon's
  `.vm` placement keeps the token until a VM proxy exists.
- **ANSWERED 2026-11-15 (owner, decision ac): (a), 'With the proxy-secret wave'.** Part D (about 2.5 eng-days) is built with the
  wave that decision j of 2026-11-11 places right after E1; until then the daemon's containers keep the plaintext access token;
  Part D lands before any guest-started session can run on a daemon.

**E1-Q2. Other providers' keys in a per-session Claude container.** Today every container receives the forwarded ambient keys and
Codex's and Grok's API-key-mode keys whatever its backend. Blocks Part B's port change.
- (a) *Default:* removed from per-session Claude containers in E1. What stops working: a script or tool in such a session that calls
  OpenAI, xAI or another provider with the user's key. Shared control containers and Codex or Grok containers keep them.
- (b) Left until E2.
- **ANSWERED 2026-11-15 (owner, decision ac): (a), 'Remove in E1'.** A per-session Claude container no longer receives the user's
  OpenAI, xAI and other providers' keys; a script in such a session that calls another provider with the user's key stops working
  until the user supplies a key.

**E1-Q3. Anthropic API keys (the other lane: Control's key in a shared control container, the daemon's `anthropic-api-key`).**
Blocks nothing in E1.
- (a) *Default:* later, with E2's key-injecting proxy; meanwhile plaintext `ANTHROPIC_API_KEY` (row ES2).
- (b) Now: a placeholder key and a proxy-injected `x-api-key` (about +0.75 day; it touches `TranslatingUpstream`'s dispatch).
- **DEFAULTED 2026-11-15 (not put to the owner): (a).** Anthropic API keys wait for E2's key-injecting proxy; meanwhile row ES2.

**E1-Q4. MCP servers' secrets in the seeded `.claude.json`.** The user's top-level `mcpServers` (their `env` and `headers`) are
copied into every Claude container's home; the CLI ignores them unless the user opted into external MCP. Blocks nothing in E1.
- (a) *Default:* later, with E3 or an item of its own, together with the resolved MCP secrets the harness puts in the `claude`
  process environment.
- (b) In E1: drop `mcpServers` from the seed unless external MCP is on for that model (about +0.25 day).
- **ANSWERED 2026-11-15 (owner, decision ac): (a), 'Later, with E3'.** E1 leaves the MCP server entries in the seeded
  `.claude.json`; recorded as an open exposure (open point 6 below, §10 item 55).

**E1-Q5. Size.** 5.5 eng-days against 2 (§4.1.12).
- (a) *Default:* accept 5.5 (8 with Part D).
- (b) Move the path guard and its lever to the proxy-secret wave (about −0.75): until then any path the client names is forwarded
  with the user's bearer.
- **NO LONGER A QUESTION, 2026-11-15: (a).** By the owner's standing decision 'Accept; size at breakdown', a wave's size is the
  one its breakdown gives: E1 is 5.5 eng-days (8 with Part D, which is now built with the proxy-secret wave). Option (b) was not
  chosen; the path guard stays in E1.

*Not asked; defaults recorded:* the stand-in's value and rule (E1-D2); the nonessential-traffic variable (E1-D3; the owner is told:
no telemetry, no bootstrap call, no update check and no feature-flag fetch from proxied containers, all of which would fail with a
stand-in anyway; it rests on one CLI version measured); table EP with its log-only lever, default enforce (E1-D4); Linux `nucleicd`
and Windows outside E1, with their exposure stated (row ES4); the rollback lever `nucleic.claude.tokenProxy` (row ES1).

#### 4.1.14 Supervisor decisions, the critic's items, and open points (2026-11-15)

**Supervisor decisions (each may be overturned by the owner).** E1-D1 to E1-D10 are the supervisor's numbered decisions 1 to 10 of
2026-11-15; E1-D11 to E1-D19 were made in writing this breakdown.

- **E1-D1.** E1's shape: Part A (the stand-in, the header rewrite, the token deadline, URL construction, the target and path rules)
  and Part B (no token in a container's environment, files or process list; no read-back; the seed scrub; the Windows strip; the T5
  predicate). P0 is done and recorded. Part D is a specified option put to the owner (E1-Q1), with its precondition.
- **E1-D2.** The stand-in is a fixed, meaningless constant, never the lease key and never anything secret, because the CLI sends
  that variable's value to a host that is not the proxy. The proxy never forwards it upstream (ER4).
- **E1-D3.** A proxied Claude container is started with `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` (row ES7): it removes the calls
  that would carry the stand-in and the lease header to `api.anthropic.com`, and the 5 to 7 s stall when egress is silently dropped.
  Tested whenever the stand-in is set; drill E1-O1 confirms that no other host is looked up.
- **E1-D4.** Table EP: `POST /v1/messages` upstream, `HEAD /api/hello` answered locally, everything else refused locally; a lever
  switches to log-only, default enforce; table EP's logging rule; one day of log-only in drill E1-O2 before enforcing on the owner's
  machines; the allowlist is expected to grow.
- **E1-D5.** The critic's six MUST-CHANGE and nine SHOULD-CHANGE items are accepted (mapping below).
- **E1-D6.** E1 freezes `claudeContainerLoginProxied` and lands with legacy admission; T5b's readiness also requires required
  admission from the proxy-secret wave (§4.1.11).
- **E1-D7.** Scrubbing Anthropic credential and endpoint keys from the seeded files is E1; MCP secrets are E1-Q4.
- **E1-D8.** The owner questions are E1-Q1 to E1-Q5; the defaults listed under them are recorded, not asked.
- **E1-D9.** E1 is the next item built; T5a and V4 follow; shared files and what to re-read are in §4.1.11.
- **E1-D10.** The live exposure is stated at the top of §4.1 in plain words.
- **E1-D11.** The path guard wraps only the Anthropic-bound upstream of container listeners (`makeDispatching(anthropicUpstream:)`),
  so a mixed container's translated lanes keep their local answers; host-run and translation listeners have no guard.
- **E1-D12.** ER2 (target rule) and ER9 (URL rule) apply on every listener, host runs included: no legitimate client sends such a
  target (P0 saw none).
- **E1-D13.** `ProxyError.badUpstreamURL` keeps its public shape and carries only a fixed text.
- **E1-D14.** The token deadline is a race that abandons a provider ignoring cancellation, not the existing task-group deadline.
- **E1-D15.** The scrub never writes through a symlink, and a settings file that does not parse is dropped (fail closed).
- **E1-D16.** On Windows, every variable in `NucleicCredentialPort.credentialVariableNames` is stripped from `container.create`, not
  only Claude's; `GH_TOKEN` and the Managed Git variables are not in that set and stay until E3.
- **E1-D17.** The port keeps staging the real token in `ContainerSpec.env` and the plugin swaps it at spawn (prewarm unchanged). A
  later wave that routes a Claude session spec through `WorkspaceLeaseOfferBuilder.portable` must drop the credential variables
  first.
- **E1-D18.** `writeBackIfNewer(fromContainerFile:)`, `reconcileAndExport(into:)` and `shouldExport` are deleted, not left unused, so
  no code path can read a session-home login into the Keychain again.
- **E1-D19.** In Part D the daemon's `.vm` placement keeps the token, and no daemon configuration key is added.

**After the build: supervisor decisions made during the build and the fix rounds (2026-11-15; each may be overturned by the
owner).** They continue the series above. Each is built as stated; the review finding that caused it is named.

- **E1-D20.** **E1-D17 is reversed.** While `claudeContainerLoginProxied` is true, the credential port stages no Claude
  subscription credential in a Claude container's `ContainerSpec.env`, shared or per-session; the predicate is injected into the
  port's `Sources`, and with it false everything is as before E1. Reason: two host-side execs handed the spec's environment to the
  container (the `nucleic_monitor` tool and the MCP start-up probe); defence in depth: `monitorEnvironment(for:)`,
  `probeEnvironment(for:)` and the audit test of exec sites (review 1 M1 and M2).
- **E1-D21.** One token fetch per proxy, shared by every request (`ClaudeProxiedLogin.TokenFlight`); a request's 30 s deadline
  gives a local 503 and leaves the fetch running; `stop()` cancels it; the broker returns a valid stored token without entering its
  gate and shields its network refresh. It replaces E1-D14's race that cancels the provider (review 2 R2-M1; review 1 S2).
- **E1-D22.** The proxy follows no redirect and drops three method-override headers (review 1 S1 and its follow-up list).
- **E1-D23.** The meaning of the lever (`claudeContainerLoginProxied`): rule EH1 (a login file removed unread) and "nothing is
  read back" are unconditional, as are the session-home check, the link rules of the SSH and Git steps and the stripped
  environments of the monitor and the probe; rules EH2 to EH5, the removal of other providers' keys from a per-session container,
  the port's empty staging and the proxied spawn apply only while it is true; with it false, seeding and keys are as before E1
  (review 2 S2).
- **E1-D24.** The scrub's lists are closed lists of exact names: 33 `env` names, the nonessential-traffic variable kept only for
  `1`, `true`, `yes` and `on` (a JSON `true` or the number 1 too), 4 top-level settings keys, 2 `.claude.json` keys; the
  proxy variables are removed too; `mcpServers` stays (review 1 S4; review 2's closed-list decision; review 3 should-fix 1
  and 2).
- **E1-D25.** A session home is a real directory of this user at both of its names, their identities are recorded and compared
  again directly before each host-side step of turn setup, and a change refuses the turn; a refusal can never become a run on
  the host (start, resume, sends, step handoff, prewarm), and the broker no longer removes a login file (review 1 M3 and M4;
  review 3 W1; review 4 M1 and M2).
- **E1-D26.** A link at `claude-home` itself is unlinked and replaced by a fresh directory, logged once, and the turn goes on; a
  link or a non-directory at the session directory, or any other kind at `claude-home`, is a refusal (review 3 should-fix 6).
- **E1-D27.** E1 is committed at the third fix round, with three defects older than E1 open and closed together by the next slice
  H1 (every host-side step under a session home made descriptor-relative), not by another patch round (review 5 R3-1 to R3-3;
  open points 8 to 16). The commit message lists them under "NOT fixed here": all are older than E1, none is made worse by it.

*As built (`d74ce3247`, 2026-11-15), beside the frozen decisions.* **E1-D14** (the token deadline as a race that abandons a
provider) is superseded by E1-D21: the provider is shared and is never cancelled by a request. **E1-D15** holds with two changes:
a settings file that does not parse on Darwin is first parsed leniently (comments, trailing commas), and a file the scrub has to
remove is re-seeded from the host in the same turn (§4.1.4, table EH note). **E1-D16** holds (the Windows create strips
`credentialVariableNames`). **E1-D17** is reversed by E1-D20; its last sentence (a later wave that routes a session spec through
`WorkspaceLeaseOfferBuilder.portable` must drop the credential variables first) still holds while the predicate is false.
**E1-D18** holds: the deleted functions have no caller. **E1-D19** and Part D are untouched.

**Each critic item, and where §4.1 answers it.** M1: table ES and its tests (§4.1.6), E1-D1. M2: §4.1.11 items 1 and 2,
`claudeContainerLoginProxied`, rows ES1 and ES4, E1-D6. M3: table EH, §4.1.1 item 1, E1-Q4, E1-D7. M4: §4.1.1 item 9, Part B's
Windows region, step 1 (i), E1-D16, E1-D17. M5: §4.1.3. M6: rows ER2 and ER9, Part A's transport tests, E1-D12, E1-D13. S1: Part B's
broker and Keychain regions, step 1 (ii), E1-D18 (the mesh landing does not call `writeBackIfNewer`: open point 1). S2: §4.1.7 (the
credential port). S3: §4.1.7 (`.vm`), E1-D19. S4: §4.1.2 (shared mounts), EA7, EA12. S5: §4.1.7, "Why it is not in E1 by default".
S6: §4.1.7's design and frozen interface. S7: row ER7 and its test, E1-D14. S8: drill E1-O1. S9: §4.1.2 (`admissionDecision`) and
§4.1.1's table (required admission).

**Open points.**
1. **Corrected against the code.** The critic's S1 named `CredentialProvider.swift:17` as a caller of `writeBackIfNewer`; it is a doc
   comment, and `landUpdate` calls `shouldWriteBack` and `write` directly (`Sync/CredentialProvider.swift:179-181`). The critic's M2
   said Windows has the lever on; it defaults off there (`Project.swift:684-688`). The critic's M4 named
   `WorkspaceLeasePolicy.portable`; the function is `WorkspaceLeaseOfferBuilder.portable(_:worktree:)`. Several of the critic's line
   numbers had moved; §4.1.2 has the current ones.
2. **The CLI is unpinned.** P0 measured 2.1.325; both images install the latest. A CLI that adds a base-URL path shows up as LE1-2
   lines and refused requests; one that stops honouring the nonessential-traffic variable sends the stand-in to `api.anthropic.com`
   again (harmless: it is a public constant). Re-run P0's scenarios when a CLI release changes either.
3. **Settings `env` applied over the process environment** is the critic's reading of the CLI, not of this tree; drill E1-O3
   confirms it.
4. **`HTTP_PROXY` and `ALL_PROXY` in a seeded settings `env`** are not removed: they could route the CLI's loopback request to a
   proxy of the user's choosing unless `NO_PROXY` covers 127.0.0.1, while removing them could break a user's proxy for the
   container's other traffic. To be decided after drill E1-O2.
5. **`hydrangeaGateCredentialPaths`** (`AppStore+HydrangeaGate.swift:231-240`) lists no settings file and no `.claude.json`; after
   E1 they hold no Anthropic credential, so it is not extended (and T5b owns the `AppStore+*` files).
6. **MCP secrets:** the resolved values in the `claude` process environment and the seeded `mcpServers` (E1-Q4).
7. **Abandoned provider tasks** (ER7) finish when the broker's gate opens and may refresh; harmless, and counted by LE1-3.

*As built (`d74ce3247`, 2026-11-15), points 1 to 7.* Point 1 stands. Point 2 stands (P0 measured 2.1.325; both images install the
latest). Point 3 stands: drill E1-O3 still has to confirm that a settings `env` overrides the process environment. **Point 4 is
resolved the other way:** `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` and their lowercase forms are on the scrub's closed list and
are removed (E1-D24), because a proxy named in a seeded settings `env` would route the CLI's loopback request to a proxy of the
user's choosing; the cost, a user's own proxy no longer applied to the container's other traffic, is the one the frozen text
named, and drill E1-O3 looks for it. Point 5 stands. Point 6 is open point 20 below. **Point 7 is superseded:** with one shared
fetch per proxy (E1-D21) there are no abandoned provider tasks, except that after `stop()` a provider call that ignores
cancellation keeps running (point 27).

**Open after E1 (`d74ce3247`; items 8 to 36, added 2026-11-15, continuing items 1 to 7; grouped by the wave that should take them).**
The items under H1 are the defects the commit message lists under "NOT fixed here" (all older than E1, none made worse by it) and
the should-fixes of review 5 that belong to the same slice. H1 is the slice that makes every host-side step under a session
home descriptor-relative: the verified directories held open and each step done with `openat` and `O_NOFOLLOW` from them.

*H1 (descriptor-relative handling of a session home):*
8. **A link at `.codex` or `.grok` (review 5 R3-1; no race; predates E1).** A planted `.codex -> <host>/.codex` (a relative target
   works: the layout is fixed) survives in a Codex session, because the scrub is Claude-only, and `seedAgentHome`'s `fileExists`
   follows it. In API-key mode `containerSpec` removes `<home>/.codex/auth.json` and so deletes the Mac's `~/.codex/auth.json`; Grok
   does the same at `.grok`. In OAuth mode with `.codex -> ~/.grok`, `CodexAuthFile.copyIfNewer` writes the Codex login over the
   host's Grok login and changes its mode. A FIFO at `.codex/auth.json` or `.grok/auth.json` blocks `String(contentsOfFile:)`
   forever: turn setup hangs.
9. **The SSH step's removal branch (review 5 R3-2; an easy race; predates E1).** The container writes `.ssh/config` as up to 1 MiB
   of whitespace; the host reads it, the text is empty, and `fm.removeItem(path)` runs with no check of `.ssh` since the first
   `lstat`: swapping `.ssh` for a link to `~/.ssh` deletes the Mac's `~/.ssh/config` (recursively if it is a directory). One try
   per turn, at no cost to the container.
10. **The Codex hook strip (review 5 R3-3; an easy race; predates E1).** `isPlainFile` checks `.codex` once and the `.atomic` write
    resolves `.codex` by path; a 32 MiB `hooks.json` gives hundreds of milliseconds: swapping `.codex` for a link to `~/.codex`
    replaces the host's `hooks.json` with the hooks removed (integrity only).
11. **The SSH write path (review 5 should-fix).** After the directory check of `.ssh`, a swap before `SecretFile.write` opens its
    temporary file puts the temporary file and the rename into a host directory: `<host dir>/config` is the container's text plus
    the stanza, and on `~/.ssh/config` a `ProxyCommand` runs code on the Mac. A microsecond race with a code-execution payoff; the
    same windows read a host `config` into the home or remove a user's symlinked `~/.ssh/config`.
12. **The same at `.nucleic-gh`** (review 5 should-fix): a fixed line, `git_protocol: ssh`, written into a host directory, only
    with `ghForceSSH`.
13. **The Claude hook strip's `.atomic` write** (review 5 should-fix): it should use `SecretFile.write` like the other writes.
14. **Tests that pass without their guard** (review 5): `aLinkIsSkippedUntouchedAndTheOtherFileIsStillStripped` and the passthrough
    FIFO test (the no-follow read already rejects the entry), the GitHub token-file link test and its FIFO case (the rename
    replaces the entry anyway). None of the races in points 9 to 12 is tested.
15. **The template seeding and the agent-home seeding** (`seedClaudeHomeTemplate`, `seedAgentHome`) copy in loops under one
    re-check; with the lever off `copySeedEntryIfMissing` still copies a link as a link.
16. **The read-backs' path safety, and the session directory as a link.** The read-back of a Codex or Grok login
    (`syncCodexLoginBack`, `syncGrokLoginBack`) follows links in the home (its adoption is E2's question, point 17). Review 1's
    list for this slice adds that, in a shared container, a session directory that is itself a planted link also redirects the
    app's own reads and writes under it (the transcript, `<claude-home>/projects`); the home check refuses the turn but covers
    only the steps of turn setup. Not re-verified in this pass.

*E2 (Codex and Grok):*
17. **The read-back and adoption of a Codex or Grok login.** After each turn the app reads `.codex/auth.json` or `.grok/auth.json`
    back from the home and adopts a newer one into the host's login. E1 removed the Claude analogue; for Codex and Grok the commit
    message says only that the adoption is E2's question.
18. **Codex and Grok files in a home:** the seeded `auth.json` files, refresh tokens included, are plain files the container can
    read (the row `Codex and Grok auth.json` of §4.1.1).
19. **Anthropic API keys:** a shared control container keeps Control's `ANTHROPIC_API_KEY` in its spec and in the agent's
    environment (row ES2, EA9; E1-Q3's default); the daemon's `anthropic-api-key` likewise.

*E3 (GitHub and MCP):*
20. **MCP secrets:** the resolved values in the `claude` process environment (`mcpHarnessEnv`) and `mcpServers` in the seeded
    `.claude.json` (E1-Q4; frozen point 6).
21. **GitHub files and keys:** the Managed Git token and helper files, `.nucleic-gh`, SSH key files, `GH_TOKEN` and the Managed Git
    variables stay plain until E3; E1 only stopped the host following a link at their names.

*The proxy-secret wave:*
22. **Required admission** on the container listener (`nucleic.claude.tokenProxy.requireLeaseKey`) and its preconditions: E1 lands
    with legacy admission (`[legacy-admit]`, unchanged).
23. **The daemon's proxy (Part D) and the other hosts.** The daemon's containers, and containers on Linux `nucleicd` and Windows
    hosts, still receive the access token (no refresh token); Part D lands before any guest-started session can run on a daemon
    (E1-Q1).
24. **ES5 is unreachable from the app** (review 2 S8): the input S is read from the per-turn spec; derive it from the running
    container's relays later. Drill E1-O3 (setting flipped) asks which message appears.

*Unassigned:*
25. **Requests of another provider wait on the Claude fetch.** The route is decided inside the upstream, after the token step, so a
    translated request also waits on the Claude flight (up to 30 s, then the local 503) while a sign-in or a refresh in the window
    holds it; the broker's fast path bounds this to those cases (review 2 S10 not applied; review 3 should-fix 5).
26. **No backoff on a transient refresh failure:** each proxied request in the refresh window starts a refresh once the previous
    flight has ended (one at a time per proxy since E1-D21, but without a pause).
27. **After `stop()`, a provider call that ignores cancellation keeps running** (one extra waiter per listener repair).
28. **The path table of LE1-2 never evicts:** 64 distinct pairs per listener, then at most one new pair a minute.
29. **A worktree and the project root are read-write in a per-session container**, so a `.claude/settings*.json` planted there
    (hooks, `apiKeyHelper`, `env.ANTHROPIC_BASE_URL`) acts on a later host run; whether host runs filter it is not verified
    (review 1's list).
30. **A recursive removal of a huge directory** (a directory named `settings.json`, `.credentials.json` or `.ssh/config` with
    millions of entries) runs on the controller's isolation and stalls turn setup; self-inflicted (review 1 S7).
31. **ES4 is keyed on `containerLeases`** (the table ES note), not on `hostsContainerTokenProxy` (review 1 S5); the two cannot
    differ in production (`ClaudeModelProxyHost.nucleic` ties one to the other).
32. **Rename races over the virtiofs share are not measured** (review 3); the rename-over writes of E1 rest on it.
33. **Six comments still name the deleted `syncClaudeLoginBack`:** `Sources/NucleicCore/AppStore.swift` near 25750,
    `Sources/nucleicd/Nucleicd.swift` near 252, `Tests/NucleicCoreTests/CredentialMeshTests.swift` near 68,
    `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift` near 2800,
    `hydrangea/Sources/HydrangeaProtocol/Sync/MessageEnvelope.swift` near 407 and
    `hydrangea/Sources/HydrangeaProtocol/Sync/RunnerMessages.swift` near 762. The two `Sync/` comments in `NucleicCore` were fixed in
    E1; these were outside its files.
34. **Other comments that are now wrong, found in writing this note (checked against the code):** `NucleicCredentialPort.swift`
    near 304 says the broker "removes a login file left in the home" (it no longer touches the home; row EH1 does);
    `ClaudeLoginKeychain.removeExportedCredential(from:)` still exists with no caller under `Sources` (one test calls it);
    `AgentHookPassthrough.stripUserHooks`'s comment says the scrub that runs afterwards removes a link it skipped, which is so only
    while the predicate is true (with it false the scrub does rule EH1 only); and the comments at `SessionController.swift` near
    1467 and `ClaudeSessionHomeScrub.swift` near 198 say the SSH config step re-checks per operation, when it has one re-check
    directly before the call (`writeUserSSHConfig` takes no confirm closure).
35. **Two other copies of a spec's `env`:** `RunLeaseAgentHost.swift:45` merges the credential environment into a leased run's spec
    (unused today), and `WorkspaceLeasePolicy.swift` copies `container.env` into a `WorkspaceLeaseSpec` (the audit test names both);
    no Claude session spec reaches either today.
36. **What needs a real Mac to confirm:** every drill of §4.1.9 (E1-O1 to E1-O3 and E1-O5); that a settings `env` overrides the
    process environment (point 3); how the CLI treats the local 503 and 403 on a real account (P0 result 5 was not measured with a
    real login); the lenient `.json5Allowed` parse on a real corporate settings file; that `unlink` of a link at `claude-home` and
    the rename-over writes behave on the virtiofs share (point 32); a day with the path rule in log-only mode.

## 5. Acceptance drills

- **D1 Headless fill.** A Linux `hydrangead` (no Nucleic on it) holds a `webLogin` for a test site, delivered from the Mac with
  `autoAccept` and a standing grant bound to the site's exact host, `minTier: B`. A session on `hydrangead` drives a macOS VM hosted
  on the Mac, booted from the Tier B base (V5b), opens the login page, calls `credentials_fill(handle, ref)`. The guest agent
  attests, the broker on `hydrangead` releases the sealed fields over `org.hydrangea.vault.fill`, the fill submits, and the site
  shows logged in. The transcript shows
  the card only; `grep` of the transcript, trace, container filesystem, guest logs and `hydrangead` logs finds neither the password
  nor the username. The session drives a VM on another host, and cross-host computer use is not built (§2), so V8 builds a minimal
  relay of computer-use actions over the workspace-lease view, counted in the core (unless C5 carries computer-use frames first).
- **D2 Plain-field misfill.** The agent targets the site's search box, then a chat box on the same origin, then a `contenteditable`
  div. Each is refused (`fieldNotSecure`), nothing is set, three refusals trip the breaker, and the Mac shows the trip.
- **D3 Show password.** On a page whose password field has an eye toggle: toggled before the fill, refused `fieldUnmasked`; toggled
  by the agent during the watch window after a fill without submit, the field is cleared (`watchTripped`) and the screenshot the
  agent receives shows a blank region.
- **D4 Wrong origin.** A lookalike page on another host with the same title and a real password field: `originMismatch`. The same
  page framed inside the right origin: refused unless the frame origin also matches.
- **D5 Revocation and audit.** Revoke the grant on the Mac while `hydrangead` is connected: the next fill is refused
  (`grantDisabled`) within one manifest round. Repeat with `hydrangead` offline: it keeps filling until the lease expires, then
  refuses `grantLeaseExpired`. With every Mac offline and a second member `hydrangead` online, the lease keeps renewing from that
  daemon's heartbeat and fills continue; set a hard expiry a few minutes out and fills stop at it despite the heartbeat; "Disable now"
  on either daemon stops fills at once. Every decision of D1 to D5 appears in the Mac's Vault audit feed with the right device and
  session; a guest `hydrangead` holding `credentials.receive` opens the fill view without control scope and its audit feed shows only
  its own fills.
- **D6 Widening held.** Change the binding to registrable-domain on Mac A: Mac B holds it (old binding still in force) until
  Confirm; `hydrangead` without `autoAccept` holds it until `hydrangead vault confirm`. Author a widening on a member `hydrangead`
  with `autoAccept` set for Mac B and the other daemon: both hold it until it is confirmed on a Mac, then it applies.
- **D7 Tier C.** The same session with `mac_vm_exec` bound to the VM: a standing fill is refused `executorNotAllowed` (tier), and
  the per-use card says the agent can read the value back.

## 6. Waves

The waves are interleaved with existing platform items, not run after them (owner, 2026-11-09): the last column names the item
each wave rides with, as in the platform plan's Track V Placement paragraph.

| Wave | Size | Days | Scope | Rides with (2026-11-09) |
|---|---|---|---|---|
| V0 Spike (Darwin and Linux VMs) **DONE 2026-11-10** ([results](../../docs/spikes/VAULT_V0_RESULTS.md)) | S | 2 | **Result.** The role and subrole attestation, the per-frame origin and the Tier B keys largely hold: a real password input is `password text` (Linux) or `AXSecureTextField` (macOS) in every browser tried, origin is readable for the top document and a cross-origin iframe, and the Chrome, Safari and Firefox 159 keys blocked the paths they were tested against (two Safari keys had no recorded effect). What changed: no fill path is shared (macOS Chrome and Firefox take an AX set, Safari needs in-guest typing, Linux takes only uinput typing, because `SetTextContents` is dead in both Linux browsers), the foreground gate is stricter than planned on both platforms, Firefox on macOS replaces the field on every show-password flip, Firefox ESR 140 on Linux leaves its WebDriver BiDi port open under `DisableDeveloperTools`, and the page's own show-password control stays a read-back path at Tier B. What went back to the owner: §8 items 7 and 9 with a revised shape, ten new questions (§10 Q16 to Q25), and a core estimate of 52 days (below); all were approved or decided on 2026-11-10 (second round). *Original scope:* Measure on the current bases: `AXURL` on Safari and Chrome web areas and nested frames; the `AXSecureTextField` subrole flip on show-password; whether `AXValue` sets fire input events in React and Vue forms; `CGEventPostToPid` into Safari and Chrome; AT-SPI `password text` and `DocURL` in Firefox and Chromium; the Tier B profile keys on the macOS base (DevTools, Apple Events JavaScript, app blocking, non-admin guest user). Output: a result table that fixes the executor paths, and whether §8 items 7 and 9 keep their shape | Scheduled after the 1040 wave (owner, 2026-11-10): run by the supervisor from the Orchestra session with the VM tools, under a one-time exception to the no-VM rule, once 1040 is deployed and its soak fixes are committed so nothing is in flight; the crash risk is accepted |
| V1 Store and model (portable) | M | 5 | `EnumerableSecretStore` on Keychain, file and both wrappers, plus the Managed Git presence cache retired (1.5). Canonical `VaultEntry`, bindings with a bundled PSL snapshot and exact-host or registrable-domain matching (1.5). Grant, limits and lease evaluator (1). `fixtures/vault-entry/v1` and tests (1) | Track S S5's presence-only Keychain follow-up, which it closes. **Status 2026-11-10: V1 landed in code 2026-11-10 (`a02a4ab0a1`).** Two plan-versus-code findings V1 resolved. (1) The code stored Keychain items as after-first-unlock, not this-device-only; vault items are now this-device-only, for the `hydrangea.vault` service only, and every other service keeps its accessibility class. (2) Three file-backed stores needed the list API, not one: `LinuxSecretStore` (the file backend, which gained `listAccounts` and `presence`), `FileSecretStore` (on top of it) and `HydrangeaRootedFileSecretStore`, besides the Keychain store and the two wrappers. |
| V2 Replication (portable) | M | 6 | `vault-entry/<uuid>` kinds, admission in the node (`VaultAdmission`; the app's `managedCredentialKinds` and `hydrangead`'s accept list are unchanged, §6.1.1 item 1), `canHoldVaultEntries`, plaintext version and clock checks, widening classifier and held store (every new entry and widening held on every receiver until confirmed there, `autoAccept` honoured for no author in V2: V2-D8, V2-D9), withdrawn stubs, tombstones, the 30-day recently-deleted copy on Macs (V2-D10), conflict rule (the loser kept in a local conflict item, not in `history`: V2-D3) (3.5). Grant lease: the effective-lease logic and the local renewal item it reads (renewal by member heartbeats, never the broker's own, is carried by V4: V2-D1), hard expiry, per-entry kill switch (1). Audit hash chain and the `vault.audit` cast channel, sent only to members that advertise `canHoldVaultEntries`; guests receive nothing from the vault in V2 (1.5). *Not re-estimated:* the 6 days predate the V2 work breakdown (§6.1) and the owner decisions V2-D7 to V2-D11 of 2026-11-11; §6.1 has not been re-estimated, so the size stands until it is | After V1 and Track T's T2, with S1's sealed `mcp-secret-bundle` kind. Its audit hash chain and per-recipient filtering are reused by the external agent gateway's `gateway.audit` channel (gateway G2; 2026-11-11) |
| V3 Broker and tools (portable) **BUILT 2026-11-14, NOT WIRED** (§6.2 status) | M | 6 → 16, accepted by the owner 2026-11-15 (§6.2.8; platform plan Decisions table, 'Sizes accepted') | **Status (2026-11-14).** Built in commit `e93cccff0c` on `nucleic/tidy-coral-lynx-jkxd`; not yet on `dev` (the owner squashes this branch). **Not wired:** no production code builds the broker, registers an executor or serves the tools, and the only executor is the fake one, admitted only in tests, so after V3 nobody can fill anything. Live on a node with the vault on: the rotation hold (decision t, with rules E and A, the confirm refusals and the held-copy cap), the capability `canHostVaultExecutors` (live views forced on), the fill view answering an empty executor list, and the reduction of vault tool results and call inputs on the sync wire and in `hydrangead`'s control replies. Where the code differs from the text below, §6.2 has "as built" notes; the wave's supervisor decisions and what is open are §6.2.11; the owner's four decisions of 2026-11-14 are §10 items 43 to 46 (decisions x to aa). *Original scope:* `HydrangeaVault` module: `credentials_list`, `credentials_fill`, `credentials_request_operator` on the tool endpoint, session-scoped handles, the decision pipeline with reason codes, nonces, token buckets, breaker (2.5). Executor registry and `vault.executors` channel (automatic class admission on member Macs only), signed attestations and receipts, the `org.hydrangea.vault.fill` live view admitting control scope or `credentials.receive` (2). Private-result marker, log redaction, TOTP, `fixtures/vault-fill/v1`, a fake executor and the conformance suite (1.5). The attestation and receipt formats, the fake executor and the conformance suite follow §8 item 7 as approved in its revised shape (2026-11-10, second round; no longer blocked on the owner); the suite gains V0's cases (Safari's save-password sheet, a background target, a minimised window, Firefox's element replacement, a CSS look-alike that reads as bullets, an event-less set, the reveal toggle, a `SetTextContents` that returns `true` and does nothing), absorbed in the 1.5 d **Also in V3 (owner decision t, V2-D12, 2026-11-13): a rotation authored by a device that is not a Mac is held.** The arrival classifier gains the author class as a second input to the outcome for `rotation` (V2 decides no outcome by class, V2-D8, and table P has one column), with tests: a `memberDaemon` rotation is held on every receiver and applies only on a Mac's confirm (table L), and a `memberMac` rotation applies at once. Rows that change: table P's `rotation` row (apply becomes hold for `memberDaemon`), A10's wording ("decides no outcome in V2"), and the audit and held-store paths a held rotation joins (H, `held`, confirm, dismiss). Table C (a rotation combined with a widening is already a `widening`) and the narrowing, neutral, new entry and withdrawal rows do not change; the table is not rewritten until V3. **What V3 must settle first:** the class rests on the receiver's own pin of the author being kind `mac` at control scope, and V2-D8 withdrew trust in that kind because roster gossip and hellos could set it. Tenancy T3-10 (only a member Mac introduces members or changes a pin) and T3-15 (any change of a pin's kind to `mac` asks, gossip never makes a pin a `mac`) close those paths; T3-10's rule that only a member Mac introduces members was confirmed by the owner as tenancy decision x (2026-11-11), while its clause on a pin's kind and T3-15 are supervisor decisions (2026-11-11 and 2026-11-12). Where a member `hydrangead` receiver gets its Mac pins, and how a promotion ask is answered on a daemon (through its control socket, or automatically when it auto-approves pairings), is now stated in §6.2.3 (rule K). V3 verified against the tree (§6.2.3) that any auto-approving node (not only `hydrangead`) promoted a reconnecting device to `mac` with nobody asked; the tenancy fix K0 closes that before V3 and T4 (supervisor decision under T3-15, 2026-11-14, reported to the owner; it replaces owner question V3-Q1), and rule K lists every remaining way a `mac` pin comes to exist. **Breakdown and size: §6.2 (2026-11-13, revised after a critic pass 2026-11-14), re-estimated at 16 days (§6.2.8): the critic pass moved V0's eleven page cases to V5 and V6 (+0.5 each) and added a day of rules and tests, so the core total is 63 (accepted 2026-11-15); K0 (about 1 day) counts in Track T** | A3 (approvals and session control in the SDK), after V2 |
| V4 `hydrangead` **breakdown written 2026-11-15, not built** (§6.3) | L | 3 → 15, accepted by the owner 2026-11-15 (standing decision 'Accept; size at breakdown'; §6.3.8) | **Reduced shape (supervisor decision V4-D1, owner question V4-Q1):** the broker built on the daemon and the tools registered behind rules that keep them dark in production until an executor is reachable (a daemon session has no fillable workspace before V8), vault results filed reduced, the approval routing and rule VL for ended leases, the kill switch; the control verbs (13 tags) and the `hydrangead vault` CLI with terminal secret entry, for the daemon's own user with `operator` only; the node admin API; the registry's audit events; `fixtures/hydrangead-control` additions with `reply/welcome` regenerated; two Linux end-to-end suites with the fake executor. Lease renewal moved to V4b. *Original scope:* Daemon wiring, control verbs and CLI with tty secret entry, `fixtures/hydrangead-control` additions, a Linux end-to-end run with the fake executor | D2, after T2's `headless` kind and grants; after E1 (decision j) and tenancy T5a (§6.3.9); the order of 2026-11-15 is E1, T5a, V4, then T5b (below) |
| V4b Grant-lease renewal **planned 2026-11-15, not broken down** (§6.3.13) | M | 4 to 5 (estimate) | The renewal transport V2-D1 put in V4, moved out (owner question V4-Q1): the proposed live view `org.hydrangea.vault.lease` and corpus `vault-lease/v1`, the acceptance rules, `leaseRenewed`, `putLease`. Until it lands a standing grant stops at its author's expiry, and one a daemon authored is not usable on that daemon | After V4, before V8 |
| V5 macOS guest executor | M | 6 → 7 (approved 2026-11-10, +1: the fill-mode table, the per-keystroke gate, the fresh-frontmost fix and value redaction below are not in the 6 d; an estimate, not measured) | `vault_attest`, `vault_fill`, `vault_watch`; bundle ID, designated-requirement code identity and `AXURL` attestation; every §3.5 check; re-verify-then-set; read-back (length and masking only); a fill mode chosen per attested app (AX set for Chrome and Firefox, in-guest `CGEventPostToPid` typing for Safari) and written into the attestation and receipt; the foreground gate before focusing, before the fill and after (per keystroke when the owner agrees, §10 Q23), comparing the app's `AXFocusedUIElement`; operator handoff when no accessible secure field exists (no host keystrokes, decision f); watch and clear, re-resolving by URL chain, DOM identifier and frame and tripping on an invalidated element; privileged key helper; `ax_dump` `bundleID`, `pid`, `url` per web area, `domId`, window `main`/`minimized`, a frontmost flag and a fresh frontmost source, with the value of an executor-filled element redacted by fingerprint; registration through the VM engine; the engine's input lock and screenshot blanking keyed on that fingerprint; agent protocol version bump | C5's remaining VM lease items (guest-agent feed, kernel facets): one agent protocol bump |
| V5b Tier B base image (Darwin) | M | 4 → 5 (approved 2026-11-10, +1: the browsers' password managers and PPPC are untested, the Chrome keys need confirming under the real `com.google.Chrome` domain, and V0's own red-team pass was not run, so the base build carries it; an estimate) | A separate hardened macOS base (decision g) beside today's unchanged one: a provisioning variant with a non-admin `agent` user (1); the lockdown profile as a configuration profile, with the measured per-product keys (§3.6: Safari `AllowJavaScriptFromAppleEvents` and `IncludeDevelopMenu`, Chrome `DeveloperToolsAvailability=2` and `RemoteDebuggingAllowed=false` under `com.google.Chrome`, Firefox `DisableDeveloperTools`), extension installs and `javascript:` URLs turned off, Terminal, Script Editor and `osascript` blocked, and, untested and proposed, the browsers' password managers off (§10 Q21) and Automation pre-denied by PPPC (§10 Q25) (1); the VM engine booting this base for sessions that hold standing-grant fills, with no exec tool bound, and reporting the tier (1); a base build and the red-team pass (V0 did not run it) on it (1); the key effects not recorded in V0 (Safari `AutoFillPasswords`, `WebKitDeveloperExtrasEnabledPreferenceKey`) and the Chrome keys under `com.google.Chrome` verified on the built base (1) | The UAMDM base build under provisioning recipe 21 (a C1 owner step): one base-build round |
| V6 Linux AT-SPI executor | S | 3 → 4 (approved 2026-11-10, +1: the fill is a uinput typing helper whose same-uid caller authentication is not designed, not a `SetTextContents` call, and the dump needs active-frame selection and redaction; an estimate) | The same ops over AT-SPI; role `password text`, `DocURL`/`URI` origin, process attestation through the bus pid and `/proc/<pid>/exe`; the fill by uinput typing through a root, socket-activated helper holding the key (not `SetTextContents`), after an AT-SPI focus, under the input lock; the frame `active` plus element `focused` gate with Chromium's asynchronous focus, before and after; app selection by active frame; value redaction in the dump; reports Tier C until a hardened Linux base exists (§10 Q17, Q19); version bump | Right after V5, reusing its executor contract (no tracker item touches the Linux desktop guest agent) |
| V7 Nucleic Mac UI and wiring | M | 8 | Settings, Passwords (hard expiry and "Disable now" per entry); the per-use approval card; the Mesh Viewer Vault section with held, executors, audit, breaker and Revoke all; the transcript card and private diversion in the session event path; `CommandLabelRedaction`; the "no exec tool" state and Tier B base selection for fill-capable VMs; the kill switch (6). The three vault tools on the Nucleic side, through `MCPApprovalServer` and `NucleicToolEndpoint`, over the same broker (2) | The next app-surface slice: the rest of B9 W3 and S3's held-entry UI |
| V8 Acceptance | M | 6 | Drills D1 to D7, Darwin `make test`, a cross-device run (3). A minimal relay of computer-use actions over the workspace-lease view for D1's cross-host leg, unless C5 carries computer-use frames first (3) | D2's acceptance and C5's VM lease acceptance (M4, M5). Its computer-use relay is built as a reusable piece consumed by the external agent gateway's G7 and G8 (2026-11-11) |
| **Core total** | | **75** (accepted 2026-11-15: V3 6 to 16, V5 7 to 7.5, V6 4 to 4.5, V4 3 to 15; the sum is 2 + 5 + 6 + 16 + 15 + 7.5 + 5 + 4.5 + 8 + 6 = 75); proposed, not accepted: 79 to 80 with V4b at 4 to 5 (§6.3.13, owner question V4-Q1). Earlier: 63 (accepted 2026-11-15 before V4's breakdown, with V4 at 3), 52 (approved 2026-11-10: V5 7, V5b 5, V6 4), and 49 before that (V5 6, V5b 4, V6 3) | | |
| V9 Host-side browser executor (optional, Tier A) | M | 6 | Playwright outside the container, the constrained action API, DOM attestation, conformance | After V8 |
| E1-E4 Companion (approved 2026-11-10: GO after V3, E1 first) | L | 17 → 20.5 (E1 2 → 5.5 at its breakdown, §4.1.12, accepted by the owner 2026-11-15; E2 4, E3 5 and E4 6 unchanged: 5.5 + 4 + 5 + 6 = 20.5; Part D's 2.5 is built with the proxy-secret wave and not counted here) | §4 | E2 with platform open question 8, E3 with the S5 follow-up, E4 with C3's A5 DNS wiring; E1 after V8. *Superseded 2026-11-11 (owner, D4) for E1:* right after V3, with its per-container proxy secret in the next wave. E1 (2) and E4 (6) now count in the platform total with Track G (gateway G4 and G7 need them); E2 and E3 stay optional. *Update 2026-11-15:* E1 counts 5.5 (§4.1.12), so E1 and E4 count 11.5 in the platform total; the proxy-secret wave and E4 are built before tenancy T5b (order below) |

Size labels are the nearest tracker bucket (S=2, M=5, L=10, B9 §4); days allow for the review rounds recent waves took.

**Order of the next waves (owner, 2026-11-15; decision ac).** E1, then tenancy T5a, then V4, then tenancy T5b. Tenancy T5 is split
into T5a (steering from `hydrangead`; hydrangea package only) and T5b (guest starts on the Mac). The proxy-secret wave (decision j,
which also carries Part D, §4.1.7) and the egress policy E4 are built before T5b, so that T5b can open when it lands instead of
shipping closed (tenancy plan §7.3, rule T3-35 and TQ2). Where exactly the proxy-secret wave and E4 fall between V4 and T5b is the
supervisor's to place. V4b (grant-lease renewal) stays proposed and is not in this order until V4-Q1 is answered.

**Sizes at breakdown (the owner's standing decision of 2026-11-15, 'Accept; size at breakdown').** E1 2 → 5.5 and V4 3 → 15 are
accepted at the sizes their breakdowns give. Old and new: E1 to E4 17 → 20.5; the core 63 → 75 (V4 +12). V4b at 4 to 5 is not
added: the core would be 79 to 80 with it. The platform plan's estimate tables carry the totals; the completion estimate has not
been re-sampled.

**Linux vs Darwin.** V1 to V4 and V6 run on Linux in a scratch container (the Keychain leg of V1 and the S5 cache change are
Darwin). V5, V5b, V7 and the drills need the macOS VM and Darwin `make test`.

**Dependencies.** The credential mesh, the SDK tool endpoint (D1), cast channels and live views are on dev. S2's held-entry
machinery is reused for held arrivals. Cross-host computer use is needed by D1 only, and V8 builds the minimal relay itself (counted)
unless C5 has it first. V5b needs V0's profile results (now in hand, §3.6); D1 needs V5b. E4's allowlist mode strengthens Tier B but does not block it.
V0 is done, and its effect on the order is narrow. V1 (store and model) and V2 (replication) do not touch the executor contract or the
guest agent protocol. V3 builds the executor registry, the attestation and receipt formats and the conformance suite, which are §8
item 7; V5 and V6 change the guest agents (§8 item 9). Both items were approved as revised on 2026-11-10 (second round), so V3, V5 and
V6 are no longer blocked on the owner (the earlier text said V3 waited on item 7 and V5 and V6 on item 9); V4 waits on V3 as before.
V5b needs no §8 answer, and §10 Q21 and Q25 are decided at their defaults, so its 5 d estimate stands.

**Owner steps.** Take or change the §10 defaults and approve the §8 SDK changes (done 2026-11-10: all ten approved, all open defaults accepted); answer §8 items 7 and 9 as returned by V0 and §10 Q16 to Q25 (done 2026-11-10, second round: items 7 and 9 approved as revised, Q16 to Q25 decided at their defaults); after V5b, build the Tier B base and install the
canary on the Mac and on a Linux `hydrangead`; run D1 to D7 (about 45 minutes) with a test site and a throwaway account.

### 6.1 V2 work breakdown (2026-11-11)

**Status: PLANNED 2026-11-11, nothing built.** Written against the working tree of `nucleic/tidy-coral-lynx-jkxd` at `b0ed9c06aa`
(V1 landed as `a02a4ab0a1`, Track T T2 as `d44d1ff004`, T3 in flight). Code is named by symbol, never by line. Each part below is
dispatched as "implement part Wn of the V2 work breakdown"; an implementer reads §3.2, §3.3, the decisions V2-D1 to V2-D11 at the
top of this plan (V2-D7 to V2-D11 are the owner's answers of 2026-11-11, third set, and override §3.3 where they differ), and this
subsection. Implementers do not build: one worker builds the result on the Mac and on Linux, and the
`hydrangea` package must pass on both.

#### 6.1.1 What V2 builds, and where this breakdown departs from the earlier text

V2 makes `vault-entry/<uuid>` records travel between the user's devices over the existing credential mesh
(`credentialManifest`, `credentialNeeded`, `credentialProvision`, `credentialUpdate`, `credentialRevoke`, `credentialRevoked`),
with no new message kind. Each receiving node opens the record, checks it, verifies who authored it, orders it against what it
holds, classifies the change, and applies, holds, withdraws, keeps as a conflict, ignores or refuses it, writing one audit event for
every outcome except an ignore. Deletions ride the existing `CredentialTombstone`. Every vault kind is routed inside the node and
never reaches the app's or the daemon's `HydrangeaCredentialDelegate`.

Corrections and extensions to the earlier planning pass and to the plan text above (each is restated where it applies):
1. **Admission lives in the node, not in `AppStore.managedCredentialKinds`.** §3.3 says the app's recipient switch and the daemon's
   accept list gain a prefix rule. Both stay unchanged: the node's vault replicator decides every vault delivery itself
   (`VaultAdmission.mayDeliver`), so `Sources/NucleicCore/AppStore.swift` is not touched.
2. **`updatedAt` is compared in integer milliseconds,** not as `updatedAt == Date(ms: clock.ms)`: a `Date` crosses JSON and CBOR as
   a floating-point number, so the check is `VaultReplicationRecord.milliseconds(record.updatedAt) == entry.clock.ms`, rounding to
   the nearest millisecond. The same rule applies to `lineage`. (critic) `milliseconds` is failable: both dates are chosen by
   the sender, and `Int64(_:)` traps on a non-finite `Double` or one outside `Int64`, so an unchecked conversion is a remote crash
   of the receiving node. A date that does not convert refuses the record (rows R5, R6).
3. **A withdrawal stub is signed under its own domain,** `"hydrangea-vault-withdrawal-v1\0"`, not marked by `secret = .value("")`.
   An empty secret is a valid entry (V1's `checkSecret` accepts it), and a `totpSeed` stub without its seed fails V1 validation, so
   the content cannot mark a stub. The withdrawal rule keys on delivery: any newer authored record whose `delivery` lacks the
   receiver withdraws it. A record signed under the withdrawal domain is never stored or applied by anyone (table A, row A5).
4. **The loser of a conflict goes to a local conflict item (V2-D3),** not into `history` as §3.3 says: a received record is
   signed, and the active item must stay byte-identical to what was signed.
5. **S2's held-entry machinery cannot be reused** (§6 Dependencies says it is): it lives in the app
   (`AppStore+SharedPreferences.swift`), not in the portable package. V2 builds its own held store (`VaultLocalStore`); V7 reuses
   only S2's Confirm and Dismiss UI pattern.
6. **The audit event's wire type lives in `HydrangeaProtocol`,** not in `HydrangeaVault`: the per-recipient cast filter in
   `HydrangeaProtocol` must decode it, and gateway G-W5 puts `GatewayAuditEvent` there too. The chain writer lives in
   `HydrangeaVault`. The chain verifier is generic (`AuditChainVerifier`), so G-W5 conforms its event to it instead of writing a
   second one. (critic) The verifier and its protocol are `package`, not `public`: G-W5 is in the same package, and §8 approves
   no public audit-chain API.
7. **`vault.audit` is delivered only to recipients that advertised `canHoldVaultEntries`.** A build without the bit would mirror
   the channel as unknown and re-serve it under the default `.view` policy (the gateway plan found this for `gateway.audit`).
   Phones therefore receive no vault audit in V2; §10 Q3's phone notifications need their own bit in the wave that builds them.
8. **(critic, reverses the planner's item.) The scope check at the two cast fan-out sites stays,** with T3's guest rule beside it,
   and `vault.audit` adds one more condition: the recipient is a member that advertised `canHoldVaultEntries` on this connection.
   No guest receives `vault.audit` in V2. The planner replaced the scope check with a new public `CastChannelRegistry.admits` so a
   guest pinned at `approve` could have its own fill events; but V2 writes no fill events (they are V3's), T3 table E keeps the
   scope check and adds its deny-by-default guest rule "on top of" it in the same two regions, and replacing it would let a
   guest receive any channel T3 admits by name whatever its minimum scope. V3 opens fill events to guests with
   `VaultAuditEvent.admitsGuest`, which W3 still builds and tests.
8a. **(critic) Guests receive nothing vault in V2.** T3 table C makes `deliverCredentialNeed`, `deliverCredentialRevocation` and
   `deliverCredentialUpdate` "never to a guest" (N1), and T3 table A drops a guest's `credentialManifest`, so a Mac never learns a
   guest's sealing key; T6 revisits both. W1 must not reopen those paths. Table D keeps its guest rows (D5, D6) for T6, behind a
   new row that refuses every guest in V2.
9. **Scopes the earlier split missed:** W1 also edits `SyncHost.swift` and `MeshCastChannels.swift`; W4 also edits
   `HydrangeaClientLifecycle.swift` and adds `HydrangeadVaultDelegate.swift`; W5 adds one test file; W3 adds two files in
   `HydrangeaProtocol`. The capability overlay `replacingNodeCapabilities` belongs to W4, not W1, because it is a positional re-list
   that silently advertises `false` for any field it omits.
10. **Records may be relayed.** Any member holder with the bit may forward the newest signed record it holds (active or held) to a
    delivery device that lacks it; the author is verified independently of the sender. Without this an entry authored on an
    offline Mac never reaches a device that connected later. (critic) Narrowed: a holder relays only its active record A, never a
    held one, and only to a device in A's `delivery` and, while H is held, in H's too. Relaying a held record would seal the
    secret to a device that H adds before any Mac confirmed the addition; a held new entry (no A) is relayed to nobody.
11. **V1's model does not change.** `VaultEntry`, `VaultEntryCodec.signingPayload` and `VaultAuthorship` are used as they are.

#### 6.1.2 The data path

```
sender node                                                 receiver node
VaultReplicator (holds entry E, receiver R in E.delivery)
  VaultAdmission.mayDeliver(E, R) == nil
  VaultReplicationRecord.seal(E, to: R's sealing key)  -->  credentialUpdate (sender is R's host)
                                                            or credentialProvision (sender is R's client)
                                                       -->  ConnectionHandler / PeerClient (W1 transport filter)
                                                       -->  HydrangeaClientHandlers / HydrangeaServerBridgeAdapter (W4 split)
                                                       -->  VaultReplicator.receive(records, from: sender)
                                                              HydrangeaVaultHostDelegate.vaultOpen (box, AAD = kind)
                                                              VaultReplicationRecord.check
                                                              VaultArrivalPolicy.classify (tables S, R, A, O, C, P, H)
                                                              VaultLocalStore writes
                                                              VaultAuditWriter.append -> vault.audit cast (Mac) or log (daemon)
```

How each side learns what to send, using the existing verbs only:
- **Host to client.** A client's `credentialManifest` carries vault descriptors (`CredentialRecordDescriptor`, kind
  `vault-entry/<uuid>`, `updatedAt` = the newest held record's clock in milliseconds, provenance = ~~its author~~ (review
  2026-11-13, item 4) `<author>#<version>.<counter>`, so the descriptor names the full order) and the client's
  sealing key. The host's replicator pushes, with `SyncHost.pushCredentialUpdate`, every entry the client may receive whose
  descriptor is absent or older, and asks, with the new `SyncHost.pushCredentialNeed`, for every vault kind the client advertises
  newer than what the host holds (not below a floor, not tombstoned). The need carries the host's sealing key.
- **Client to host.** The client answers that need through the authenticated seal path (`clientSealCredentials(_:requestedBy:kind:)`)
  and learns the host's sealing key from it.
- **On a local change** (a newer record applied or held, or an authoring call in tests), the replicator forwards the record to
  every other connected peer that may receive it and whose key it knows: `SyncHost.pushCredentialUpdate` to clients, the new
  `PeerClient.pushCredentialProvision` to hosts. Duplicates are ignored without a state change, so forwarding terminates.
- Macs dial each other, so each Mac pair has both directions. A member `hydrangead` dials Macs and is never dialled by them (T2), so
  it is a client only: Macs push to it, and it answers their needs.

#### 6.1.3 Acceptance rules (the specification the classifier's tests are written from)

**Terms.** *Order* is `(version, clock)` compared lexicographically, `VaultEntryClock` by `(ms, counter, deviceID)`. *A* is the
active record (the item `hydrangea.vault.entry.<uuid>`), *H* the held record, *F* the floor, *Dm* the dismissed marker, all for the
arriving entry's id. *Self* is the receiving device. A *member author* is a pinned member (`PairedDevice.isGuest == false`) of kind
`mac` (class `memberMac`) or `headless` or `cloud` (class `memberDaemon`); every other device may not author. *autoAccept* is
`arrival.delivery.first { $0.deviceID == self }?.autoAccept ?? false`, read from the arriving signed record.
(critic) Class `memberMac` also needs the pin's scope to be `control`, as §3.3 says ("member trust, kind `mac` and control
scope") and the table had dropped; a member `mac` pin below control is `memberDaemon`. **V2-D8 (owner, strict): autoAccept is
honoured for no author in V2**, so the author class decides no outcome (table P has one column); it is still computed, logged and
audited, and V2 builds no switch that would make it decide one. The reason is that a member's pinned kind was not a trustworthy
fact when the question was asked: `MeshRosterMerge.apply` overwrote an existing member pin's kind from any member's gossip
(`upd.kind = m.kind`) and pinned an unknown gossiped member at `control` with the signing key the gossip names; and a `cloud`
member that declares `mac` on a later hello is not a promotion in `ConnectionHandler` (both kinds `canOwnSessions`), so no one
confirms it. Either let a compromised member `hydrangead` make its own widenings auto-apply. Tenancy T3-10 (T-A) now stops a
sender that is not a member Mac from changing a pin's kind or introducing a member; the hello path is unchanged. Revisiting V2-D8
is a later owner decision, not a V2 seam.

**Log line** (one per decision, 8-character id prefixes, never a label, username, secret or origin):
`vault: <verb> entry <id8> v<version> from <sender8>[ author <author8> <class>][ <change>][ fields <f1,f2>][ reason <code>]`,
where `<verb>` is `applied`, `held`, `withdrawn`, `conflict`, `ignored` or `refused`. Ignores log at debug level. Tombstones log
their own lines (table T): `vault: deleted entry <id8> ...` and `vault: deletion refused entry <id8> from <sender8> reason <code>`.

**Audit event per outcome** (`VaultAuditKind`; `fields` lists the widened, else the narrowed, `VaultPolicyField` raw values): an
applied rotation is `rotated`, an applied narrowing `narrowed`, an applied neutral change `accepted` (a new entry or a widening
is never applied on arrival in V2, V2-D8, so no arrival writes an auto-accept event); a hold is `held`; a withdrawal `withdrawn`; a kept conflict `conflict`; a refusal `refused` with the reason;
an ignore writes nothing. Identical refusals (same sender, entry and reason) are audited once per 10 minutes and logged every time.
(critic) And at most 10 refusal events per sender per 10 minutes whatever the entry, then one `refused` event with reason
`rateLimited` and the suppressed count when the window closes: the entry id comes from the sender's kind string, so keying the
limit on the entry let one peer mint unlimited distinct refusals with random UUIDs and push real events out of the channel's
20,000-event retention. Refusals in rows S2 to S6, T2 to T4 and from a sender without a pin are logged only and audited at most
once per sender and reason per hour.

The tables are evaluated in order S, R, A, O, then C, P and H; within a table the first matching row wins, and each table ends
with an "otherwise" row, so every arrival gets exactly one outcome.

**Table S: transport and sender** (before the box is opened; `sender` is the authenticated connection's pinned device).

| # | Condition | Outcome | State written | Audit | Log reason |
|---|---|---|---|---|---|
| S1 | arrived on an identity-free path (`clientSealCredentials(_:generationID:)`, `clientLandCredentialUpdate(_:generationID:)`, the adapter's non-node branch) | refuse | none | `refused` | `unauthenticated` |
| S2 | `kind.isVaultEntry` but `kind.vaultEntryID == nil` (uppercase, extra characters, empty) | refuse | none | `refused` (no entry id) | `malformedKind` |
| S3 | sender has no pin (unpaired, tombstoned, or unpaired mid-connection) | refuse | none | `refused` | `senderUnknown` |
| S4 | sender is a guest | refuse | none | `refused` | `senderGuest` |
| S5 | sender is a member whose kind is not `mac`, `headless` or `cloud` (a phone, an unknown kind) | refuse | none | `refused` | `senderMayNotHold` |
| S6 | sender did not advertise `canHoldVaultEntries` on this connection | refuse | none | `refused` | `senderNoCapability` |
| S7 | a recorded tombstone suppresses it (`updatedAt <= deletedAt`; the node's existing filter, before the vault) | ignore | none | none | `tombstoned` |
| S8 | `vaultOpen` returns nil (wrong key, tampered box, AAD is not the kind) | refuse | none | `refused` | `sealOpenFailed` |
| S9 | otherwise | continue | | | |

**Table R: the record** (`VaultReplicationRecord.check`). Every R refusal writes nothing and audits `refused`.

| # | Condition | Outcome | Log reason |
|---|---|---|---|
| R1 | plaintext over `VaultReplicationRecord.maxPlaintextBytes` (64 KiB) | refuse | `oversize` |
| R2 | plaintext does not decode (`VaultEntryCodec.decode`) | refuse | `undecodable` |
| R3 | `VaultEntryCodec.encodeCanonical(decoded) != plaintext` | refuse | `nonCanonical` |
| R4 | decoded `id` differs from `kind.vaultEntryID` | refuse | `kindMismatch` |
| R5 | `milliseconds(record.updatedAt)` is nil or `!= entry.clock.ms` (critic: nil included) | refuse | `redated` |
| R6 | `record.lineage` is nil, or either `milliseconds` is nil, or `milliseconds(record.lineage) != milliseconds(entry.lineage)` (critic: nil included) | refuse | `lineageMismatch` |
| R7 | `!entry.clock.isWithinBounds(nowMS:)` (more than `SharedStateClock.maxSkewMS` ahead, negative, counter out of range) | refuse | `clockOutOfBounds` |
| R7a (critic) | `entry.version == 0` or `entry.version > VaultReplicationRecord.maxVersion` (2^53) | refuse | `versionOutOfRange` |
| R8 | otherwise | continue | |

(critic) Why R7a and row O1a: order is version first, and the version is the author's choice. One version at `UInt64.max` from
any member author (a daemon's narrowing applies at once) would sit above every later version (`version + 1` overflows), so the
entry could never be edited again, and a withdrawal stub at that version would leave a floor no re-add can pass. The cap and the
per-step bound of O1a make that take 2^37 accepted versions.

Validation (`VaultEntryCodec.validate`) is not in table R: it runs in table O only for records that will be stored, because a
withdrawal is never stored.

**Table A: authorship** (`author` is the pin of `entry.authoredBy.deviceID`, or Self's own facts when the author is Self). Every
A refusal writes nothing and audits `refused`.

| # | Condition | Outcome | Log reason |
|---|---|---|---|
| A1 | `entry.authoredBy == nil` | refuse | `unsigned` |
| A2 | the author is not Self and has no pin | refuse | `authorUnknown` |
| A3 | the author's pin has no `signingPublicKey` | refuse | `authorKeyMissing` |
| A4 | the signature verifies under neither `VaultAuthorship.entryDomain` nor `VaultAuthorship.withdrawalDomain` | refuse | `badSignature` |
| A5 | it verifies under the withdrawal domain and Self is in `entry.delivery` | refuse | `stubForHolder` |
| A6 | the author is a guest | refuse | `authorGuest` |
| A7 | the author is a member that may not author (a phone, an unknown kind) | refuse | `authorMayNotAuthor` |
| A8 | `entry.clock.deviceID != entry.authoredBy.deviceID` | refuse | `clockNotAuthor` |
| A9 | the sender is not the author and is not in `entry.delivery` | refuse | `senderNotInDelivery` |
| A10 | otherwise | continue, with `authorClass` = `memberMac` (member, kind `mac`, scope `control`; critic) or `memberDaemon` (every other member author); the class is logged and audited and decides no outcome in V2 (V2-D8) | |

(V2-D7, owner) A2 refuses new arrivals from an author that is no longer pinned; nothing already applied is re-checked when a
device is unpaired, so its versions stay in force where they were applied (choice 10).

(critic) A8 is load-bearing, not a tidiness rule: `VaultEntryCodec.signingPayload` leaves out the whole of `authoredBy`, device
ID included, so the signature does not name its signer. `clock.deviceID` is signed, and A8 ties it to the key that verified. Unlike
`GuestGrant`, whose `grantedBy` is inside the signed bytes, nothing else binds the author.

**Table O: delivery and ordering against local state.**

| # | Condition | Outcome | State written | Audit |
|---|---|---|---|---|
| O1 | F exists and order <= F | ignore `belowFloor` | none | none |
| O1a (critic) | the arrival's version is more than `VaultReplicationRecord.maxVersionStep` (65,536) above the highest version of A, H and F that exist | refuse `versionJump` | none | `refused` |
| O2 | Self is not in `entry.delivery` and neither A nor H exists | ignore `notInDelivery` | none | none |
| O3 | Self is not in `entry.delivery` and the arrival is newer than at least one of A and H that exist (critic: wording) | **withdraw** (change `withdrawal`) | on a Mac (`vaultKeepsRecentlyDeleted()`), first keep A, and H if present, as recently-deleted copies for 30 days, as row T6 does (critic; owner V2-D10); then delete A if older than the arrival, H if older, and the conflict item; F = the arrival's order, reason `withdrawn` | `withdrawn` |
| O4 | Self is not in `entry.delivery` otherwise: older than every A and H that exist; an order equal to A's or H's with different bytes is refused `divergent` and audited (critic) | ignore `notNewer` (critic: or refuse `divergent`) | none | none (critic: `refused` for `divergent`) |
| O5 | signed under the entry domain and `VaultEntryCodec.validate` fails | refuse `invalid` | none | `refused` |
| O6 | A exists, same order as A, same bytes | ignore `duplicate` | none | none |
| O7 | A exists, same order as A, different bytes | refuse `divergent` | none | `refused` |
| O8 | A exists, older than A, same `version` (an older sibling), and its bytes differ from A's in any field (critic: was only secret, username, TOTP or lineage) | keep as conflict, and as A's sibling | conflict item = the arrival, 30 days, or longer while it is A's sibling (below) | `conflict` |
| O9 | A exists and the arrival is older than A otherwise | ignore `notNewer` | none | none |
| O10 | no A | continue to table C with change `newEntry` | | |
| O11 | A exists and the arrival is newer than A | continue to table C against A; mark A as the conflict loser if the arrival has A's `version` (a newer sibling), or an older `lineage` and a different secret | | |

(critic) **Siblings meet.** Last writer wins by order alone lost a narrowing to a race, which §3.3 forbids ("a revocation is never
lost to a race"): a Mac's v5 "Disable now" and a daemon's concurrent v5 with a later clock (any author may stamp up to
`SharedStateClock.maxSkewMS`, 24 hours, ahead) end with the Mac's v5 kept by every receiver that heard it first and ignored (O9)
by every receiver that heard the daemon's first. So while the conflict item holds a record with A's `version` (a sibling, from
O8 or as O11's loser), the effective policy is the meet of A, H and that sibling (`VaultEffectivePolicy.effective(active:held:
sibling:)`); the sibling's secret is never used. The sibling item does not expire while A keeps that version; once A's version
moves on it is an ordinary 30-day conflict item. Two receivers that heard both siblings in either order then enforce the same
policy. One sibling slot is kept: a third concurrent sibling replaces it ~~(a known gap, logged)~~ (review 2026-11-13, item 2: the
replaced sibling's policy is first folded into the kept narrowing, `VaultLocalStateKey.narrowing`, so neither leaves the meet;
and an arrival is classified against A and against the policy in force, so it cannot apply past a sibling's narrowing).

**Table C: change class** (`VaultPolicyDiff.compare(from: A, to: arrival)`; the policy fields are frozen in §6.1.4, W2).
(Review 2026-11-13, item 2) `widened` is the union of the comparison with A and the comparison with the policy in force,
`VaultLocalView.policyBase(forArrivalAt:)`: A met with the sibling, the kept narrowing and, when the arrival is newer than H, H.

| # | Condition | Change |
|---|---|---|
| C1 | no A | `newEntry` |
| C2 | `widened` is not empty, whatever else changed | `widening` |
| C3 | `widened` empty, `narrowed` not empty | `narrowing` |
| C4 | policy equal and `rotated` (secret, username, TOTP or lineage differs) | `rotation` |
| C5 | otherwise (label, `history`, version and clock only; critic: `delivery` moved to the policy fields) | `neutral` |

(critic) `delivery` is a policy field (`VaultPolicyField.delivery`): adding a device, or turning a device's `autoAccept` on, is
a widening; removing a device or turning `autoAccept` off is a narrowing (and a withdrawal at the removed device, O3). The
planner's "the author already holds the secret and can seal it to the new device directly" does not hold for a member daemon,
which dials Macs and is dialled by nothing (T2), so it cannot reach another daemon or a guest itself: with `delivery` neutral, a
compromised daemon could add a device and have every honest Mac seal the secret to it (table D reads `delivery`), with no Mac
confirming. And `autoAccept` is consent that §3.3 says is set on the Mac where the user authored the change under local
authentication; a daemon flipping it rode into the next Mac confirm (table L re-signs H's `delivery`). Decided by the owner as
V2-D9 (strict). Under V2-D8 `autoAccept` changes no outcome in V2, but turning it on is still a widening, so a later wave that
honours it inherits no `autoAccept` that the receiver did not confirm.

**Table P: outcome.** The same for every receiver class (a Mac, a member `hydrangead`, a guest `hydrangead` holding
`credentials.receive`); phones never receive (table D).

| Change | Every author (`memberMac` or `memberDaemon`), `autoAccept` on or off (V2-D8) |
|---|---|
| `newEntry` | hold |
| `widening` | hold |
| `narrowing` | apply |
| `rotation` | apply |
| `neutral` | apply |
| `withdrawal` | withdraw (row O3) |

(V2-D8, owner, strict) The earlier three-column table auto-applied a new entry or widening from a `memberMac` author with
`autoAccept` on; V2 builds no such path. `autoAccept` is read only by `VaultPolicyDiff` (the `delivery` field, V2-D9) and never by
table P, and `VaultArrivalOutcome.apply` carries no auto-accept flag.

*Apply* writes the received bytes as A (`VaultLocalStore.putActive`) and, when O11 marked the old A as the loser, writes it to the
conflict item (30 days; audit `conflict` as well). (critic; owner V2-D10) ~~On a Mac, an apply whose arrival neither carries A's secret
value nor lists it in `history` first keeps the old A~~ (review 2026-11-13, item 1) On a Mac, every apply that rotates A (its secret
value or field, username, TOTP seed or parameters, or lineage differ, `VaultArrivalPolicy.rotates`) first keeps the old A, whatever
the arrival's `history` says, as a recently-deleted copy for 30 days: rotations apply at once from
any member author and the author controls `history`, so without this a compromised daemon's rotation to an empty or garbage
secret (V1 accepts an empty value) destroys the only copy on every Mac, which V2-D6 protects against for deletions. *Hold* is resolved by table H. Receivers differ only in what follows: a Mac
confirms in the Mesh Viewer and re-signs (table L); a member daemon confirms locally with `hydrangead vault confirm` (V4); a guest
never confirms (table L); a Mac publishes its audit and a daemon logs it (V2-D2); a Mac keeps recently-deleted copies (row O3,
this note and row T6; V2-D10).

**Recently-deleted copies (V2-D6, V2-D10).** Only a receiver whose delegate answers `vaultKeepsRecentlyDeleted()` true (a Mac)
keeps them; a daemon or guest deletes outright. A copy is a `VaultParkedRecord` of the record's exact canonical bytes, expiring
30 days after it was kept, at `VaultLocalStateKey.deleted(_:canonicalBytes:)`, one item per distinct record, so a withdrawal that
keeps A and H, or two rotations in a row, never overwrite one another. Keeping the same bytes again changes nothing (the first
expiry stands). At most `VaultLocalStore.maxDeletedPerEntry` (8) copies are kept per entry; when that many are unexpired, the new
copy is not kept and the line `vault: not kept entry <id8> reason deletedFull` is logged, while the earlier copies stay until they
expire. The oldest copies win on purpose: a compromised member daemon that rotates an entry many times cannot push the last good
secret out. A copy is never fillable, listed, relayed or sent, and nothing in V2 restores or purges one early (V7 restores).

**Table H: the held slot** (one held record per entry).

| # | Outcome from P | Held state | Action | Audit |
|---|---|---|---|---|
| H1 | apply | H exists and is not newer than the new A | delete H | `heldSuperseded` |
| H2 | apply | H exists and is newer than the new A | keep H; the broker evaluates `VaultEffectivePolicy.effective(active: A, held: H)` | none extra |
| H3 | hold | Dm exists and the arrival is not newer than Dm | ignore `dismissed` | none |
| H4 | hold | no H | write H (`putHeld`, with sender, time and widened fields) | `held` |
| H5 | hold | H exists, same order and bytes | ignore `duplicate` | none |
| H6 | hold | H exists and is newer than the arrival | ignore `olderThanHeld` | none |
| H7 | hold | otherwise (H older, or a sibling) | replace H; an older sibling H with a different secret goes to the conflict item | `held` (and `conflict`) |

While H waits, A stays byte-identical and in force, but the effective policy is the meet of A and H, so a version that narrows one
field and widens another narrows at once (§3.3 Conflicts). A held new entry (no A) is not fillable and not listed.

**Table T: tombstones** (a `CredentialTombstone` of a `vault-entry/` kind, from `credentialRevoke`, `credentialRevoked`, or a
manifest's `tombstones`; V2-D6).

| # | Sender | Outcome | State | Audit | Log |
|---|---|---|---|---|---|
| T1 | none: a local deletion (an authoring call; tests only in V2) | honour | as T6 | `deleted` | `vault: deleted entry <id8> locally` |
| T2 | any, with a malformed vault kind | refuse | none | `deletionRefused` | reason `malformedKind` |
| T2a (critic) | any, with `deletedAt` more than `SharedStateClock.maxSkewMS` plus one second ahead of now, or not convertible by `milliseconds` | refuse | not recorded, not relayed | `deletionRefused` | reason `clockOutOfBounds` |
| T3 | no pin, a guest, or a member that may not author (a phone, an unknown kind) | refuse | not recorded, not relayed | `deletionRefused` | reason `senderUnknown`, `senderGuest` or `senderMayNotAuthor` |
| T4 | a member author that did not advertise `canHoldVaultEntries` on this connection (a 1042 Mac relaying) | refuse | not recorded, not relayed | `deletionRefused` | reason `senderNoCapability` |
| T5 | a member author with the bit | honour | as T6 | `deleted` | `vault: deleted entry <id8> by tombstone from <sender8>` |
| T6 | (the effect of honouring) | | the node records the tombstone after absorbing the replicator's stamps for A and H (`absorbing(freshness:)`) and gossips it as today; the replicator removes A, H and the conflict item; on a Mac (`vaultKeepsRecentlyDeleted()`) A, and H if present, are first kept as recently-deleted copies (`VaultLocalStateKey.deleted(_:canonicalBytes:)`, 30 days, the rule under table P) | | |

The rule is on the sender, because `CredentialTombstone.originDeviceID` is unsigned. Each hop applies it, so a tombstone reaches a
V2 device only through a chain of member authors that advertise the bit. A record newer than the tombstone (an edit after the
deletion) resurrects the entry as `newEntry`, which table P holds on every receiver whatever its author (V2-D8).

(critic) Why T2a: S7 suppresses every record stamped at or before `deletedAt`, R7 keeps record stamps within a day of now, and
the node keeps tombstones for good (`CredentialTombstoneStore`, the persistence coordinator's table), so a tombstone dated in
year 9999 from any member author would make the entry id permanently unusable, including V7's restore from the recently-deleted
copy, which needs a newer record. The extra second is `absorbing(freshness:)`'s bump. The owner's decision, checked: only member
authors delete (T3 to T5; on the host, `credentialRevoke` also needs control scope in `ConnectionHandler`, while a manifest's
tombstones arrive at approve scope, as they do today for every kind); Macs keep the copy for 30 days (T6); nothing in V2 restores
from it (V7) and nothing purges it early, locally or remotely (`purgeExpired` is time-only and there is no verb); after it expires
a replayed older record stays suppressed by the recorded tombstone (S7), on any device that recorded it.

**Table L: local actions** (no production caller in V2, V2-D4; V4 and V7 call them).

| Action | Receiver | Effect | Audit |
|---|---|---|---|
| confirm | Mac | `VaultAuthoring` re-signs H as version `max(A, H).version + 1`, authored by this Mac with its own clock; the result is applied as A (an own-authored record) and forwarded; each other receiver classifies it like any arrival, so where its A still lacks the widening it is held there until confirmed on that receiver (V2-D8), and where that receiver already confirmed the same change it widens nothing there and applies | `confirmed` |
| confirm | member `hydrangead` | H becomes A byte-identically; nothing is re-signed or forwarded as a new version | `confirmed` |
| confirm (critic) | guest `hydrangead` | refused: a guest's operator is not the user. Under V2-D8 no newer version applies a widening on arrival either, so a guest's held widening never applies; moot in V2, where a guest receives nothing (D4a), and left to T6 | `refused` |
| dismiss | any | delete H; Dm = H's order | `dismissed` |

**Table D: seal-side admission** (`VaultAdmission.mayDeliver`; the sender checks each recipient before sealing).

| # | Recipient | Result |
|---|---|---|
| D1 | Self | `isSelf` |
| D2 | not in `entry.delivery` | `notInDelivery` (the author's withdrawal stub is sent by `VaultAuthoring`, not through this check) |
| D3 | did not advertise `canHoldVaultEntries` on its current connection | `noCapability` |
| D4 | a member whose kind is not `mac`, `headless` or `cloud` (phones) | `mayNotHold` |
| D4a (critic) | a guest, in V2 (T3 N1; T6 removes this row) | `guestDeferred` |
| D5 | a guest without a stored grant, or whose grant lacks `credentials.receive` | `guestWithoutGrant` |
| D6 | a guest whose grant's `kinds` contain neither the literal `vault-entry/*` nor the exact kind (V2-D5; `*`, `vault-*` and any other pattern do not match) | `guestGrantLacksKind` |
| D7 | otherwise | deliver, if the replicator knows the recipient's sealing key (else log `vault: not sealed entry <id8> to <device8> reason noSealingKey`) |

(critic) What the replicator passes to table D: only A, never H; and a recipient must pass D for A and, while H is held, D2 for H
as well (it is in both deliveries). A recipient with no pin is not sealed to. The withdrawal stub is the one record outside D: the
author keeps each stub it sends (it carries no secret) at `VaultLocalStateKey.withdrawal(_:device:)` and sends it again whenever
that device connects and its manifest still lists the entry, until the device stops listing it or 30 days pass. Without this a
device that was offline when it was withdrawn never hears of it: holders seal only to `delivery` members, and no one but the
author can sign a stub.

**Cells the plan does not settle, and what this breakdown chose.**
1. Relaying by a holder that is not the author: allowed, with A9 requiring the sender to be the author or in `delivery`.
2. ~~`delivery` changes are `neutral` for the receiver.~~ (critic) Changed: a `delivery` addition or `autoAccept` turned on is a
   widening, a removal or `autoAccept` turned off a narrowing (table C note; owner V2-D9). §3.3's "device added" covers both
   `grant.devices` and `delivery`.
3. A label change is `neutral`; a `kind` change and any change in unknown top-level fields are `widening` (fail closed).
4. Lease fields in a version: no lease to a lease, or a later `expiresAt`, is a widening (V1's evaluator refuses a standing grant
   with no lease); the reverse is a narrowing; a change of `renewedBy` alone is neutral.
5. Siblings (same version, different clocks): last writer wins by order for the record, the loser is kept as a conflict item
   (O8, O11), and (critic) the effective policy is the meet of A and that sibling while A keeps the version (O table note).
6. Equal order with different bytes: refused as `divergent`, audited, nothing changes (O7, and O4 for a non-holder).
7. No receiver honours `autoAccept` in V2, a guest included (V2-D8; table P has neither a receiver nor an author column).
   (critic) Guest delivery is moot in V2 (D4a), and a guest never confirms locally (table L).
8. A dismissal is remembered (Dm), so the same held record is not held again when a holder resends it (H3).
9. A withdrawal older than a held re-add deletes only what is older than it (O3).
10. Entries authored by a device that is later unpaired stay in force (owner V2-D7, permissive): unpairing re-checks nothing
    already applied, held or kept as a conflict, and the broker (V3) reads A without re-checking its author. New arrivals from that
    author are refused (A2), and so are its withdrawals and deletions as sender (S3, T3). A holder does not relay a record whose
    author it no longer pins, since every V2 receiver would refuse it (A2), so a device that never received such a version does not
    get it. "Revoke all standing grants" (V7, a narrowing of every entry) is the remedy for a lost device.
11. A tombstone relayed by a build without the bit is refused (T4); the author's own V2 devices deliver it directly.
12. A record whose clock device is not its author is refused (A8), so an author cannot borrow another device's tiebreak.
13. An author pin without a signing key refuses (A3). A device pinned before signing keys were exchanged must re-pair to author.
14. Repeated identical refusals are audited once per 10 minutes, so a misbehaving peer cannot flood the chain. (critic) Not
    sufficient alone: the limit is also per sender across entries (audit paragraph above).
15. (critic) Unknown top-level fields are kept, stored and relayed byte for byte, but this build cannot tell whether a field a
    later build added restricts fills, so `VaultReplicator.effectiveEntry` reports an entry whose A carries unknown top-level
    fields as not fillable here (V3's `entryUnavailable`). Unknown nested keys are already refused (R3: decode drops them, so the
    re-encoding differs).
16. (critic) A `kind` change makes the effective entry take secret, username, TOTP and lineage from A, not from the newer H, so a
    held version cannot pair A's kind with fields shaped for another kind.
17. (critic) A version more than 65,536 above anything held, or above 2^53, is refused (R7a, O1a).

**How the table was checked for completeness.** Each table is a first-match list that ends with an "otherwise" row, so it is total
over its inputs. The inputs are the sender (pin present, trust, kind, bit), the record (kind form, size, decode, canonical form, id,
`updatedAt`, `lineage`, clock bound), the author (present, pinned, key, domain, trust, kind, clock device, relation to the sender),
the local state (A, H, F and Dm, each absent, older, equal or newer, with the same or different bytes), the change class (each
`VaultPolicyField` widened, narrowed or unchanged, plus rotation), the author class and autoAccept. The receiver class enters only
through table L and row T6. The tests in §6.1.5 enumerate every row of S, R, A, O, H and T and the full product of table P (6 changes
x 2 author classes x `autoAccept` on and off x 3 receiver classes = 72 cases), each through the sealed-record path.

(critic, restated for V2-D8) The product is 72 cases, not the planner's 54: every author class is run with `autoAccept` on and
off (6 x 4 x 3), because honouring `autoAccept` is the likeliest implementation error (§6.1.12), and a run that sets it one way
only cannot catch it. Under V2-D8 the expected outcome no longer depends on the author class or `autoAccept`, and that is what the
product proves: a `memberMac` author with `autoAccept` on for the receiver is held exactly as a `memberDaemon` author with it off.
The `withdrawal` row never reaches table P (O3 decides it), so its 12 cases are driven through O3. The receiver class also enters
through O3 and the apply note under table P (a Mac keeps a copy, V2-D10): each of those is run with `vaultKeepsRecentlyDeleted()`
true and false. Gaps found and closed: an order equal to A's or H's at a non-holder (O4); a version far above everything held
(O1a); a tombstone from the far future (T2a); a guest confirming (table L). No row overlaps another within a table.

#### 6.1.4 Frozen interfaces between parts

Parts are written in parallel against these declarations; a differing label does not compile. Everything listed is `public`.
Every type is `Sendable`; value types are structs or enums with no isolation, and actors are declared as such.

(critic) **Access, corrected.** `HydrangeaVault`, `HydrangeaProtocol`, `HydrangeaMesh` and `HydrangeaNode` are library products,
so `public` here is SDK surface, and §8 approves only the kind family (item 1), the bit (item 2), the channel and its payload
type (item 3) and the fixtures (item 10). Every caller below except W5 is inside the package, so every declaration in this
section is `package` (T3's `GuestServingPolicy` precedent), except: the `CredentialKind` helpers, `MeshCastChannel.vaultAudit`
and `VaultAuditEvent` (items 1 and 3); the bit on both capability structs, `PeerWireObservation` and `PeerClient.Config`
(item 2, as T3 did for `canEnforceGuests`); and `HydrangeaVaultHostDelegate` with `Delegates.vault`, which `NucleicCore`
(outside the package) implements. The last pair is public SDK surface approved by the owner on 2026-11-11 (V2-D11, §8 item 11).

**W1: `HydrangeaProtocol` and `HydrangeaMesh`.**

```swift
// HydrangeaProtocol/Sync/RunnerMessages.swift: a new extension directly after `CredentialKind`.
extension CredentialKind {
    public static let vaultEntryPrefix = "vault-entry/"
    /// `vault-entry/` + `id.uuidString.lowercased()`.
    public static func vaultEntry(_ id: UUID) -> CredentialKind
    /// `rawValue.hasPrefix(vaultEntryPrefix)`. True for a malformed suffix too, so a malformed vault kind is routed to the
    /// vault (and refused there, row S2), never to an app delegate.
    public var isVaultEntry: Bool { get }
    /// The id when the suffix is exactly a lowercase canonical UUID (36 characters; `UUID(uuidString:)` succeeds and its
    /// `uuidString.lowercased()` equals the suffix). nil otherwise.
    public var vaultEntryID: UUID? { get }
}
// A new extension directly after `CredentialManifest`.
extension CredentialManifest {
    /// The manifest without `vault-entry/` descriptors, leases and tombstones; every other field unchanged.
    public func removingVaultEntryKinds() -> CredentialManifest
}

// HydrangeaProtocol/Sync/WireMessages.swift (`WireCapabilities`) and PeerTypes.swift (`WireClientCapabilities`), the rule
// `canHoldGuests` follows: `public let canHoldVaultEntries: Bool`; a last init parameter `canHoldVaultEntries: Bool = false`
// (critic: placed after T3's `canEnforceGuests: Bool = false`, which T-A adds as the last parameter in the same five places);
// CodingKey `canHoldVaultEntries`; decoded with `decodeIfPresent(...) ?? false`; encoded only when true.
// PeerTypes.swift (`PeerWireObservation`): `public var lastAdvertisedCanHoldVaultEntries: Bool?`, a last init parameter
// defaulting to nil, written wherever `lastAdvertisedCanHoldGuests` is (the hello observation in `ConnectionHandler`, the
// welcome observation in `PeerClient`). Live, not sticky.

// HydrangeaProtocol/Sync/MeshCastChannels.swift
//   MeshCastChannel: `public static let vaultAudit = "vault.audit"`
//   CastChannelRegistry.policy(for:): case MeshCastChannel.vaultAudit:
//     CastChannelPolicy(mode: .stream, minimumScope: .control, maxEvents: 20_000, maxAge: 90 * 24 * 3600, maxPayloadBytes: 4096)
// (critic) `CastRecipient`, `admitsChannel` and `admits` are withdrawn (§6.1.1 item 8). In their place, `package`, pure:
extension CastChannelRegistry {
    /// The vault condition both fan-out sites add beside today's scope test and T3's guest rule: true for every channel but
    /// `vault.audit`; for `vault.audit`, true only for a member that advertised `canHoldVaultEntries` on this connection.
    package static func vaultAdmits(channel: String, isGuest: Bool, holdsVaultEntries: Bool) -> Bool
}

// HydrangeaMesh/SyncHost.swift (actor SyncHost), beside `pushCredentialUpdate(to:_:)`
public func clientAdvertisesVaultEntries(_ deviceID: String) async -> Bool
@discardableResult public func pushCredentialNeed(to deviceID: String, _ need: WireCredentialNeed) async -> Bool
// HydrangeaMesh/PeerClient.swift (actor PeerClient)
public func peerAdvertisesVaultEntries(_ deviceID: String) async -> Bool
@discardableResult public func pushCredentialProvision(_ envelope: SealedCredentialEnvelope, to deviceID: String) async -> Bool
// PeerClient.Config: `public var advertisesCanHoldVaultEntries: Bool = false`, a stored property like
// `advertisesCanHoldGuests`, passed to the hello's `WireClientCapabilities(canHoldVaultEntries:)`.
```

~~`admits` semantics.~~ (critic) Replaced. At both fan-out sites (`serveCastSubscribe`'s tip loop and the `.casts` arm of
`deliver`) a cast passes exactly when today's `grantedScope >= CastChannelRegistry.minimumScope(for:)` holds, T3's guest rule
admits it, and `vaultAdmits` is true. A member therefore needs control scope and the bit for `vault.audit`; a guest never gets
it in V2. The tip loop can decide per channel, so no batch is sent empty for `vault.audit`. V3 adds the guest fill-event exception,
with the payload test `VaultAuditEvent.admitsGuest(payload:guestDeviceID:)`, when there are fill events to send.

**W2: `HydrangeaVault`, new files.**

```swift
// VaultReplicationRecord.swift
public struct VaultOrder: Sendable, Hashable, Comparable, Codable {
    public var version: UInt64
    public var clock: VaultEntryClock
    public init(version: UInt64, clock: VaultEntryClock)
    public init(_ entry: VaultEntry)
}
public struct VaultArrival: Sendable, Equatable {
    public var entry: VaultEntry
    public var canonicalBytes: Data            // the plaintext exactly as received
    public var order: VaultOrder { get }
}
public enum VaultArrivalRefusal: String, Sendable, Codable, CaseIterable {
    case unauthenticated, malformedKind, senderUnknown, senderGuest, senderMayNotHold, senderMayNotAuthor, senderNoCapability
    case sealOpenFailed, oversize, undecodable, nonCanonical, kindMismatch, redated, lineageMismatch, clockOutOfBounds
    case unsigned, authorUnknown, authorKeyMissing, badSignature, stubForHolder, authorGuest, authorMayNotAuthor
    case clockNotAuthor, senderNotInDelivery, invalid, divergent
    case versionOutOfRange, versionJump            // (critic) rows R7a, O1a
}
public enum VaultReplicationRecord {
    public static let maxPlaintextBytes = 65_536
    public static let maxVersion: UInt64 = 1 << 53          // (critic) row R7a
    public static let maxVersionStep: UInt64 = 65_536       // (critic) row O1a
    /// (critic) Failable: `Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded())`, nil for a non-finite value or one
    /// outside `Int64`. Never the trapping `Int64(_:)`: both dates arrive from the sender.
    public static func milliseconds(_ date: Date) -> Int64?
    /// `Date(timeIntervalSince1970: Double(ms) / 1000)`.
    public static func date(milliseconds ms: Int64) -> Date
    /// kind `.vaultEntry(entry.id)`; `updatedAt` = `date(milliseconds: entry.clock.ms)`; `lineage` = `entry.lineage`; the box
    /// seals `canonicalBytes` to `recipientSealingKey` with AAD `Data(kind.rawValue.utf8)` (`SealedCredentialRecord.additionalData`).
    public static func seal(canonicalBytes: Data, of entry: VaultEntry, to recipientSealingKey: Data) throws -> SealedCredentialRecord
    /// The same, with `canonicalBytes` = `VaultEntryCodec.encodeCanonical(entry)`.
    public static func seal(_ entry: VaultEntry, to recipientSealingKey: Data) throws -> SealedCredentialRecord
    /// Table R. Does not verify the signature and does not run `validate`.
    public static func check(_ record: SealedCredentialRecord, plaintext: Data, nowMS: Int64)
        -> Result<VaultArrival, VaultArrivalRefusal>
}

// VaultAuthorship+Signing.swift
extension VaultAuthorship {
    public enum Domain: String, Sendable, Codable { case entry, withdrawal }
    public static let entryDomain = Data("hydrangea-vault-entry-v1".utf8) + Data([0])
    public static let withdrawalDomain = Data("hydrangea-vault-withdrawal-v1".utf8) + Data([0])
    public static let signatureByteCount = 64
    /// The domain's bytes followed by `VaultEntryCodec.signingPayload(entry)`.
    public static func signedBytes(for entry: VaultEntry, domain: Domain) throws(VaultEntryEncodingError) -> Data
    /// A copy with `authoredBy = VaultAuthorship(deviceID: deviceID, signature: sign(signedBytes))`, `sign` being Ed25519 by the
    /// author's `DeviceIdentity.signingKey`.
    public static func sign(_ entry: VaultEntry, domain: Domain, deviceID: String,
                            with sign: (Data) throws -> Data) throws -> VaultEntry
    /// The domain `entry.authoredBy` verifies under with `signingPublicKey` (32 bytes), the entry domain tried first; nil when
    /// neither verifies, when `authoredBy` is nil, or when a length is wrong. Uses `DeviceIdentity.verify(_:of:publicKey:)`.
    public static func verifiedDomain(of entry: VaultEntry, signingPublicKey: Data) -> Domain?
}

// VaultArrivalPolicy.swift
public enum VaultAuthorClass: String, Sendable, Codable { case memberMac, memberDaemon }
public struct VaultDeviceFacts: Sendable, Equatable {
    public var deviceID: String
    public var kind: PeerKind
    public var isGuest: Bool
    public var scope: DeviceScope                  // (critic) the pin's scope; `memberMac` needs `.control`
    public var signingPublicKey: Data?
    public var grant: GuestGrant?
    public init(deviceID: String, kind: PeerKind, isGuest: Bool, scope: DeviceScope,
                signingPublicKey: Data?, grant: GuestGrant? = nil)
    /// nil for a guest, and for a kind other than mac, headless and cloud. (critic) `memberMac` only for kind `mac` and scope
    /// `.control`; every other member author is `memberDaemon`. Logged and audited; decides no outcome in V2 (V2-D8).
    /// (V2-D8 removed the critic's `macKindTrusted` field and the node's test seam that set it.)
    public var authorClass: VaultAuthorClass? { get }
}
public struct VaultStoredRecord: Sendable, Equatable {
    public var entry: VaultEntry
    public var canonicalBytes: Data
    public init(entry: VaultEntry, canonicalBytes: Data)
    public var order: VaultOrder { get }
}
public struct VaultLocalView: Sendable, Equatable {
    public var active: VaultStoredRecord?
    public var held: VaultStoredRecord?
    public var floor: VaultFloor?
    public var dismissed: VaultFloor?
    /// (critic) The conflict item when it holds a record with A's version (the sibling the policy meet includes); else nil.
    public var sibling: VaultStoredRecord?
    public init(active: VaultStoredRecord? = nil, held: VaultStoredRecord? = nil, floor: VaultFloor? = nil,
                dismissed: VaultFloor? = nil, sibling: VaultStoredRecord? = nil)
}
public struct VaultArrivalInput: Sendable {
    public var arrival: VaultArrival
    public var sender: VaultDeviceFacts?           // nil: no pin
    public var senderAdvertisesVaultEntries: Bool
    public var author: VaultDeviceFacts?           // nil: no pin; Self's own facts when Self is the author
    public var selfDeviceID: String
    public var local: VaultLocalView
    public init(arrival: VaultArrival, sender: VaultDeviceFacts?, senderAdvertisesVaultEntries: Bool,
                author: VaultDeviceFacts?, selfDeviceID: String, local: VaultLocalView)
}
public enum VaultChangeClass: String, Sendable, Codable, CaseIterable {
    case newEntry, widening, narrowing, rotation, neutral, withdrawal
}
public enum VaultIgnoreReason: String, Sendable, Codable, CaseIterable {
    case belowFloor, notInDelivery, notNewer, duplicate, olderThanHeld, dismissed, tombstoned
}
public enum VaultArrivalOutcome: Sendable, Equatable {
    case apply                                     // (V2-D8) never an auto-accepted new entry or widening
    case hold
    case withdraw
    case keepConflict
    case ignore(VaultIgnoreReason)
    case refuse(VaultArrivalRefusal)
}
public struct VaultArrivalDecision: Sendable, Equatable {
    public var outcome: VaultArrivalOutcome
    public var change: VaultChangeClass?
    public var diff: VaultPolicyDiff?
    public var authorClass: VaultAuthorClass?
    public var verifiedDomain: VaultAuthorship.Domain?
    /// The record this decision displaces into the conflict item (V2-D3), if any.
    public var conflictLoser: VaultStoredRecord?
    /// After an apply: delete the held record (row H1).
    public var clearsHeld: Bool
}
public enum VaultPolicyField: String, Sendable, Codable, CaseIterable {
    case kind, bindings, ssoOrigins, revealUsername
    case grantMode, grantDevices, grantExecutors, grantMinTier, grantProducts
    case limitsPerHour, limitsPerDay, limitsConcurrent, limitsWindow, limitsNotAfter, grantLease, unknownFields
    case delivery                                  // (critic) table C note
}
public struct VaultPolicyDiff: Sendable, Equatable {
    public var widened: Set<VaultPolicyField>
    public var narrowed: Set<VaultPolicyField>
    public var rotated: Bool                       // secret, username, totp or lineage differ
    public static func compare(from active: VaultEntry, to arriving: VaultEntry) -> VaultPolicyDiff
}
public enum VaultTombstoneDecision: Sendable, Equatable { case honour, refuse(VaultArrivalRefusal) }
public enum VaultDeliveryRefusal: String, Sendable, Codable, CaseIterable {
    case isSelf, notInDelivery, noCapability, mayNotHold, guestWithoutGrant, guestGrantLacksKind
    case guestDeferred                             // (critic) row D4a
}
public enum VaultArrivalPolicy {
    /// Rows S3 to S6 and tables A, O, C, P and H. (S1, S2, S7, S8 and R happen before an arrival exists.)
    public static func classify(_ input: VaultArrivalInput) -> VaultArrivalDecision
    /// Rows T2 to T5. A local deletion passes Self's facts and `true`.
    public static func classifyTombstone(kind: CredentialKind, sender: VaultDeviceFacts?,
                                         senderAdvertisesVaultEntries: Bool) -> VaultTombstoneDecision
}
public enum VaultAdmission {
    /// Table D. nil: the entry may be sealed to `recipient`.
    public static func mayDeliver(_ entry: VaultEntry, to recipient: VaultDeviceFacts, selfDeviceID: String,
                                  recipientAdvertisesVaultEntries: Bool) -> VaultDeliveryRefusal?
}

// VaultEffectivePolicy.swift
extension VaultBinding {
    /// Every origin `other` matches, `self` matches too. Web: same scheme and port; `allowInsecure` at least `other`'s; `path`
    /// nil, or a segment prefix of `other`'s path; the same host when `self` is exactHost (and `other` is exactHost), or the same
    /// registrable domain (the PSL function `VaultOriginMatcher` uses) when `self` is registrableDomain. macOS app: same bundle
    /// ID, and `self.teamID` nil or equal. Linux app: same executable, and `self.atspiName` nil or equal.
    public func covers(_ other: VaultBinding) -> Bool
}
public enum VaultEffectivePolicy {
    /// nil when `active` is nil (a held new entry is not fillable). Secret, username, TOTP, lineage, label and history come from
    /// the newer of the two; every `VaultPolicyField` is the meet in the table below. `held == nil` returns `active` unchanged.
    /// (critic) `sibling` (O table note) joins the meet for policy fields only. When `held` changes `kind`, secret, username,
    /// TOTP and lineage come from `active`. The result is never validated, stored or sent: a window meet may be an empty list.
    public static func effective(active: VaultEntry?, held: VaultEntry?, sibling: VaultEntry? = nil) -> VaultEntry?
    /// `entry.grantLease` extended by a local renewal for the same `version` (V2-D1: V4's transport writes the renewal); the
    /// later `expiresAt` wins, with its `renewedBy`.
    public static func effectiveLease(_ entry: VaultEntry, renewal: VaultLeaseRenewal?) -> VaultGrantLease?
}
```

Wider and the meet, per `VaultPolicyField` (a set-valued field can be both widened and narrowed by one version):

| Field | Wider when | Meet (effective while held) |
|---|---|---|
| `kind` | any change | A's |
| `bindings` | an arriving binding that no active binding `covers` | active bindings covered by some held binding, plus held bindings covered by some active binding |
| `ssoOrigins` | an origin added | the intersection |
| `revealUsername` | false to true | AND |
| `grantMode` | up the order `disabled < perUse < standing` | the lower |
| `grantDevices`, `grantExecutors` | an element added | the intersection |
| `grantMinTier` | weaker (`A` to `B`, `B` to `C`) | the stronger (`min`) |
| `grantProducts` | a list to nil, or an element added | nil and X give X; two lists give their intersection |
| `limitsPerHour`, `limitsPerDay`, `limitsConcurrent` | raised | `min` |
| `limitsWindow` | windows to nil, or a window added (windows compared as whole values) | nil and X give X; two lists give the windows in both (an empty list allows nothing) |
| `limitsNotAfter` | a date to nil, or a later date | nil and X give X; else the earlier |
| `grantLease` | nil to a lease, or a later `expiresAt` | nil if either is nil; else the earlier `expiresAt`, with its `renewedBy` |
| `unknownFields` | any difference | A's |
| `delivery` (critic) | a device ID added, or a device's `autoAccept` false to true | the device IDs in both, each `autoAccept` the AND; the replicator relays only to these (table D note) |

```swift
// VaultLocalState.swift
public enum VaultLocalStateKey {
    public static let prefix = "hydrangea.vault.local."
    public static func held(_ id: UUID) -> String        // prefix + "held." + lowercase uuid
    public static func floor(_ id: UUID) -> String       // prefix + "floor." + uuid
    public static func dismissed(_ id: UUID) -> String   // prefix + "dismissed." + uuid
    public static func conflict(_ id: UUID) -> String    // prefix + "conflict." + uuid
    /// (V2-D10) One kept copy: prefix + "deleted." + uuid + "." + the first 16 bytes of SHA-256(canonicalBytes) as 32
    /// lowercase hex characters. One item per distinct record, so copies never overwrite one another.
    public static func deleted(_ id: UUID, canonicalBytes: Data) -> String
    /// (V2-D10) prefix + "deleted." + uuid + ".", the prefix every kept copy of the entry is listed under.
    public static func deletedPrefix(_ id: UUID) -> String
    public static func lease(_ id: UUID) -> String       // prefix + "lease." + uuid
    /// (critic) The author's kept withdrawal stub: prefix + "withdrawal." + uuid + "." + the removed device's ID.
    public static func withdrawal(_ id: UUID, device: String) -> String
    public static let auditHead = "hydrangea.vault.local.audit.head"
}
public struct VaultFloor: Sendable, Codable, Equatable {
    public enum Reason: String, Sendable, Codable { case withdrawn, deleted, dismissed }
    public var order: VaultOrder
    public var reason: Reason
    public var atMilliseconds: Int64
    public init(order: VaultOrder, reason: Reason, atMilliseconds: Int64)
}
/// Held, conflict and recently-deleted items. Its descriptions are redacted like `VaultEntry`'s.
public struct VaultParkedRecord: Sendable, Codable, Equatable {
    public var canonicalBytes: Data
    public var fromDeviceID: String
    public var atMilliseconds: Int64
    public var expiresAtMilliseconds: Int64?       // conflict and deleted: at + 30 days; held: nil
    public var fields: [String]                    // VaultPolicyField raw values, sorted
    public init(canonicalBytes: Data, fromDeviceID: String, atMilliseconds: Int64, expiresAtMilliseconds: Int64?,
                fields: [String])
}
public struct VaultLeaseRenewal: Sendable, Codable, Equatable {
    public var version: UInt64
    public var expiresAt: Date
    public var renewedBy: String
    public init(version: UInt64, expiresAt: Date, renewedBy: String)
}
public enum VaultLocalStateError: Error, Sendable, Equatable {
    case storeFailed(account: String)
    case undecodable(account: String)
}
public struct VaultLocalStore: Sendable {
    public static let retentionMilliseconds: Int64 = 30 * 86_400_000
    public static let maxDeletedPerEntry = 8                 // (V2-D10) the recently-deleted rule under table P
    public init(store: any EnumerableSecretStore)
    public func view(_ id: UUID) throws(VaultLocalStateError) -> VaultLocalView
    public func entryIDs() throws(VaultLocalStateError) -> [UUID]          // ids with an active or a held record
    public func putActive(_ record: VaultStoredRecord) throws(VaultLocalStateError)
    public func removeActive(_ id: UUID) throws(VaultLocalStateError)
    public func putHeld(_ parked: VaultParkedRecord, for id: UUID) throws(VaultLocalStateError)
    public func removeHeld(_ id: UUID) throws(VaultLocalStateError)
    public func putFloor(_ floor: VaultFloor, for id: UUID) throws(VaultLocalStateError)
    public func putDismissed(_ marker: VaultFloor, for id: UUID) throws(VaultLocalStateError)
    public func putConflict(_ parked: VaultParkedRecord, for id: UUID) throws(VaultLocalStateError)
    public func removeConflict(_ id: UUID) throws(VaultLocalStateError)
    /// (V2-D10) Keeps one copy at `deleted(id, canonicalBytes: parked.canonicalBytes)`. true when kept or already kept (the
    /// first expiry stands); false, writing nothing, when `maxDeletedPerEntry` unexpired copies of the entry exist.
    @discardableResult
    public func putDeleted(_ parked: VaultParkedRecord, for id: UUID) throws(VaultLocalStateError) -> Bool
    /// (V2-D10) The entry's unexpired kept copies, oldest first.
    public func deleted(_ id: UUID, nowMilliseconds: Int64) throws(VaultLocalStateError) -> [VaultParkedRecord]
    public func lease(for id: UUID) throws(VaultLocalStateError) -> VaultLeaseRenewal?
    /// Removes conflict and deleted items past `expiresAtMilliseconds`; returns how many.
    public func purgeExpired(nowMilliseconds: Int64) throws(VaultLocalStateError) -> Int
    public func readItem(_ account: String) throws(VaultLocalStateError) -> Data?
    public func writeItem(_ account: String, _ data: Data) throws(VaultLocalStateError)
}
```

Value formats: every `hydrangea.vault.local.*` item is the `ProtocolJSON` encoding of its type above (`VaultFloor`,
`VaultParkedRecord`, `VaultLeaseRenewal`, and W3's `VaultAuditHead`), under service `VaultStorage.service`. The active item stays
V1's `hydrangea.vault.entry.<uuid>`, holding the received canonical bytes, which `putActive` writes through `VaultEntryStore.put`
(row R3 guarantees that re-encoding gives the same bytes). Floors and dismissed markers never expire.

**W3: audit, in `HydrangeaProtocol` and `HydrangeaVault`.**

```swift
// HydrangeaProtocol/Vault/VaultAuditEvent.swift
public struct VaultAuditKind: RawRepresentable, Sendable, Codable, Hashable {
    public let rawValue: String
    public init(rawValue: String)
    // One `public static let <name> = VaultAuditKind(rawValue: "<name>")` for each of: accepted, rotated, narrowed, held,
    // heldSuperseded, confirmed, dismissed, refused, withdrawn, conflict, deleted, deletionRefused, chainStarted.
    // (V2-D8) No `autoAccepted`: V2 never auto-applies. The kind is an open raw string, so the wave that revisits V2-D8 adds it
    // without a format change.
    /// `rawValue.hasPrefix("fill")`, so V3's fill events (`fillRequested`, `filled`, `fillRefused`, ...) need no V2 change.
    public var isFillEvent: Bool { get }
}
public struct VaultAuditEvent: CastPayload, AuditChainEvent, Sendable, Equatable {
    public static let typeID = "hydrangea.vault.audit.v1"
    public static let signingDomain = Data("hydrangea-vault-audit-v1".utf8) + Data([0])
    public static let maximumCanonicalBytes = 3072
    public var origin: String                    // the writing device's ID
    public var chainID: Data                     // 16 random bytes, new whenever the chain restarts
    public var seq: UInt64                       // 1 for the first event, +1 per event
    public var prevHash: Data                    // 32 bytes: eventHash() of seq - 1; 32 zero bytes at seq 1
    public var atMilliseconds: UInt64
    public var kind: VaultAuditKind
    public var entryID: String?                  // lowercase UUID
    public var entryVersion: UInt64?
    public var labelDigest: Data?                // SHA-256 of the label's UTF-8, 32 bytes
    public var peerDeviceID: String?             // the sender, or the counterpart of a local action
    public var authorDeviceID: String?
    public var reason: String?                   // a VaultArrivalRefusal or VaultIgnoreReason raw value, at most 64 bytes
    public var fields: [String]?                 // sorted and de-duplicated, at most 16
    public var requesterDeviceID: String?        // V3: the device whose session asked for a fill
    public var executorHostDeviceID: String?     // V3: the device hosting the executor
    public var sessionID: String?                // V3
    public var signature: Data                   // 64 bytes; empty until signed
    public init(origin: String, chainID: Data, seq: UInt64, prevHash: Data, atMilliseconds: UInt64, kind: VaultAuditKind,
                entryID: String? = nil, entryVersion: UInt64? = nil, labelDigest: Data? = nil, peerDeviceID: String? = nil,
                authorDeviceID: String? = nil, reason: String? = nil, fields: [String]? = nil,
                requesterDeviceID: String? = nil, executorHostDeviceID: String? = nil, sessionID: String? = nil,
                signature: Data = Data())
    /// `CBOREncoder(wireDialect: .v1)` of every field but `signature`, nil fields left out, `fields` normalised. Throws over a
    /// cap (each string at most 128 UTF-8 bytes, `reason` 64, `fields` 16 entries, the whole at most `maximumCanonicalBytes`).
    public func canonicalBytes() throws -> Data
    /// SHA-256 of `canonicalBytes()`.
    public func eventHash() throws -> Data
    /// Signs `signingDomain + canonicalBytes()`.
    public func signed(with sign: (Data) throws -> Data) throws -> VaultAuditEvent
    /// Fails closed on a key or signature of the wrong length.
    public func verify(signingPublicKey: Data) -> Bool
    /// Decodes `payload` (`Self.decode`-style, nil-tolerant); true only for an event whose `kind.isFillEvent` and whose
    /// `requesterDeviceID` or `executorHostDeviceID` is `guestDeviceID`.
    public static func admitsGuest(payload: Data, guestDeviceID: String) -> Bool
}

// HydrangeaProtocol/Audit/AuditChain.swift: generic, so gateway G-W5 conforms `GatewayAuditEvent` instead of writing its own.
public protocol AuditChainEvent: Sendable {
    var origin: String { get }
    var chainID: Data { get }
    var seq: UInt64 { get }
    var prevHash: Data { get }
    func eventHash() throws -> Data
    func verify(signingPublicKey: Data) -> Bool
}
public enum AuditChainVerdict: String, Sendable, Codable { case appended, duplicate, heldGap, fork, restart, rejected }
public struct AuditChainVerifier<Event: AuditChainEvent>: Sendable {
    public static var maximumHeld: Int { 1000 }
    public init()
    /// Per origin: `rejected` for a bad signature; `appended` when seq is through + 1 and prevHash matches (then held events
    /// that now follow are appended too); `duplicate` for an identical event already seen; `heldGap` above through + 1; `fork`
    /// for a different event at a seq already appended or held (both are kept as evidence); `restart` for a new chainID (the
    /// origin's state moves to it).
    /// (critic) Tightened: the first event seen for an origin sets its baseline at any seq (catch-up may start after the
    /// retention floor); after that, a new chainID is `restart` only at seq 1 with a zero prevHash, and is otherwise held as a
    /// gap of that chain; an event on a chainID the origin already left is `rejected`, so replaying an old chain cannot move the
    /// origin back. Every `restart` and `fork` is a verdict the caller must surface (V7), never folded silently.
    public mutating func ingest(_ event: Event, signingPublicKey: Data) -> AuditChainVerdict
    public func through(origin: String) -> UInt64?
}

// HydrangeaVault/VaultAudit.swift
public struct VaultAuditHead: Sendable, Codable, Equatable {
    public var chainID: Data
    public var seq: UInt64
    public var hash: Data
    /// (critic) The signed head event's cast payload, so a crash between saving the head and the sink running does not leave a
    /// permanent gap at `seq` (its signature is randomized and cannot be remade). The writer hands it to the sink again on its
    /// first `append` after a start, before the new event; a verifier sees the repeat as `duplicate`.
    public var lastEvent: Data?
    public init(chainID: Data, seq: UInt64, hash: Data, lastEvent: Data? = nil)
}
public struct VaultAuditDraft: Sendable, Equatable {
    public var kind: VaultAuditKind
    public var entryID: UUID?
    public var entryVersion: UInt64?
    public var label: String?                    // digested by the writer; never stored or logged
    public var peerDeviceID: String?
    public var authorDeviceID: String?
    public var reason: String?
    public var fields: [String]?
    public var requesterDeviceID: String?
    public var executorHostDeviceID: String?
    public var sessionID: String?
    public init(kind: VaultAuditKind, entryID: UUID? = nil, entryVersion: UInt64? = nil, label: String? = nil,
                peerDeviceID: String? = nil, authorDeviceID: String? = nil, reason: String? = nil, fields: [String]? = nil,
                requesterDeviceID: String? = nil, executorHostDeviceID: String? = nil, sessionID: String? = nil)
}
public actor VaultAuditWriter {
    public init(origin: String,
                sign: @escaping @Sendable (Data) throws -> Data,
                loadHead: @escaping @Sendable () -> Data?,          // ProtocolJSON of VaultAuditHead
                saveHead: @escaping @Sendable (Data) -> Bool,
                nowMilliseconds: @escaping @Sendable () -> UInt64,
                sink: @escaping @Sendable (VaultAuditEvent) async -> Void)
    /// Builds, signs and chains one event, saves the new head, then hands the event to the sink. A missing or unreadable head
    /// starts a new chain with a `chainStarted` event first. Returns nil, writing nothing, when signing or saving fails.
    @discardableResult public func append(_ draft: VaultAuditDraft) async -> VaultAuditEvent?
}
```

**W4 to W5: the node's vault delegate** (public SDK surface, approved 2026-11-11, V2-D11 and §8 item 11; W4 declares both, W5
implements the protocol).

```swift
// HydrangeaNode/Vault/HydrangeaVaultHostDelegate.swift
public protocol HydrangeaVaultHostDelegate: Sendable {
    /// The store for entries and `hydrangea.vault.local.*` items. nil: the node's own rooted persistence store (the internal
    /// `HydrangeaRootedFileSecretStore` under the persistence root, which `hydrangead` uses). With neither, the vault stays off.
    func vaultSecretStore() -> (any EnumerableSecretStore)?
    /// This device's credential-sealing public key: exactly the key its `credentialManifest` and `credentialNeeded` advertise.
    /// nil: the vault stays off and the bit is not advertised.
    func vaultSealingPublicKey() async -> Data?
    /// Opens a box sealed to that key, with `additionalData`. nil on any failure. Never logs the plaintext.
    func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) async -> Data?
    /// Publishes one `vault.audit` cast as this host; false where there is no cast store (`hydrangead`, V2-D2).
    func vaultPublishAudit(_ payload: Data) async -> Bool
    /// true on a Mac (V2-D6), false on `hydrangead`.
    func vaultKeepsRecentlyDeleted() -> Bool
}
// HydrangeaNode/HydrangeaNodeConfiguration.swift, inside `Delegates`, beside `workspaceLeases`; neither init changes:
//     public var vault: (any HydrangeaVaultHostDelegate)? = nil
```

`HydrangeaVault` gains no dependency; the `HydrangeaNode` target gains `HydrangeaVault`. The replicator's own API is used only
inside W4 and later by V3; it is described with W4 and is not frozen across parts.

(critic) Checked: no module needs one that depends on it (`HydrangeaVault` sits on `HydrangeaProtocol` and `HydrangeaMesh`;
`HydrangeaNode` gains it; `HydrangeadCore` reaches the delegate protocol through `HydrangeaNode` and already imports
`HydrangeaMesh` elsewhere for `EnumerableSecretStore`; `NucleicCore` needs only `HydrangeaNode` and `HydrangeaProtocol`).
`HydrangeadCredentialDelegate.sealingPrivateKey()` is actor-isolated and internal, so the `vaultOpen` extension must be an
`async` method on that actor in `HydrangeadCore`, and `HydrangeadVaultDelegate` a `Sendable` struct that awaits it.
`SecretStores.default` is already `any EnumerableSecretStore`.

**What W1 needs from T3, and what it does if T3 has not provided it.** T3's Mesh part decides how a recipient's trust and grant are
consulted at the fan-out sites, and gives guests a deny-by-default rule on cast channels (the gateway plan's §6.4 requirement: a
guest receives no channel whose policy does not admit guests by name). W1 needs, at both fan-out sites in `ConnectionHandler`, the
connection's guest status and verified `GuestGrant`. If T3 has added them (per-connection fields, or a helper answering "may this
guest receive this channel"), W1 builds `CastRecipient` from them and calls T3's helper for every channel other than `vault.audit`.
If T3 has not, W1 reads the pin once at hello (the same `store.device(deviceID)` read that already builds `welcomeGrant`) into a
private `castRecipient`, makes `admits` deny a guest every channel except `vault.audit`, and tells the supervisor, because T3 owns
that rule. A grant change must reach the connection either way: through T3's refresh if it has one, else because a revocation
closes the connection.

(critic) Superseded by §6.1.1 items 8 and 8a: W1 needs only the connection's guest status, which T3 provides (T-A's per-verb
verdicts read the pin), and it keeps T3's rules as they are: guests are refused every credential message (tables A and C) and
every cast channel T3 does not name (table E), and W1 adds no exception. If T3 has not landed, W1 does not start.

#### 6.1.5 The parts

Regions are named by symbol. "New file" means the part owns the whole file. Where two parts edit one file, their regions are
disjoint symbols, so no line belongs to two parts.

**W1: protocol, wire, transport filter and cast filter.** Starts once T3's Mesh part (T-A) is complete in the tree; it edits
T-A's lines in five files (below).

| File | Region W1 owns |
|---|---|
| `hydrangea/Sources/HydrangeaProtocol/Sync/RunnerMessages.swift` | a new `extension CredentialKind` directly after the `CredentialKind` struct, and a new `extension CredentialManifest` directly after the `CredentialManifest` struct |
| `hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift` | `WireCapabilities`: the stored property, init parameter, CodingKey, decode line and encode lines for `canHoldVaultEntries` only |
| `hydrangea/Sources/HydrangeaProtocol/Sync/PeerTypes.swift` | `WireClientCapabilities` (the same five places) and `PeerWireObservation` (`lastAdvertisedCanHoldVaultEntries`) only |
| `hydrangea/Sources/HydrangeaProtocol/Sync/MeshCastChannels.swift` | `MeshCastChannel.vaultAudit`, the `vault.audit` case in `CastChannelRegistry.policy(for:)`, and (critic) `vaultAdmits` in place of `CastRecipient`, `admitsChannel` and `admits` |
| `hydrangea/Sources/HydrangeaMesh/ConnectionHandler.swift` | a `clientHoldsVaultEntries` property and its hello assignment beside `clientHoldsGuests`; the hello `PeerWireObservation` argument; (critic) one added `vaultAdmits` term at the two cast fan-out sites (`serveCastSubscribe`'s tip loop and the `.casts` case of the outbound delivery switch), beside T3's scope and guest tests, which stay; the vault filters in `deliverCredentialUpdate`, `deliverCredentialNeed` and `deliverCredentialRevocation`, after T3's guest refusal, which stays; an internal accessor `SyncHost` reads |
| `hydrangea/Sources/HydrangeaMesh/SyncHost.swift` | `clientAdvertisesVaultEntries` and `pushCredentialNeed`, added beside `pushCredentialUpdate` |
| `hydrangea/Sources/HydrangeaMesh/PeerClient.swift` | `Config.advertisesCanHoldVaultEntries` and its argument in the `clientCaps` builder; the welcome `PeerWireObservation` argument in `observation(from:at:)`; the manifest send in the `.ready` arm of `consume` and the manifest re-send after a project-key landing in its `.credentialUpdate` arm (strip with `removingVaultEntryKinds()` for a host without the bit); the `.credentialNeeded` arm's reply and `pushCredentialRevocation` (strip vault kinds for a peer without the bit); `peerAdvertisesVaultEntries`; `pushCredentialProvision` |
| `hydrangea/Tests/HydrangeaProtocolTests/VaultWireTests.swift` | new file |
| `hydrangea/Tests/HydrangeaMeshTests/VaultTransportFilterTests.swift`, `VaultAuditCastFilterTests.swift` | new files |

**Shared with tenancy T3 part T-A** (`HYDRANGEA_NODE_TENANCY_PLAN.md` §7.1.4, as revised 2026-11-11). T-A goes first and W1 edits
on top of T-A's lines, never in place of them. Per symbol:
- `WireCapabilities` and `WireClientCapabilities`, the five places: T-A adds `canEnforceGuests` last; W1 then adds
  `canHoldVaultEntries` after it in each place.
- `ConnectionHandler.swift`, which T-A owns whole in T3: T-A's lines are `peerIsGuest`, `peerGrant`, `welcomedGrantRevision`,
  `clientEnforcesGuests`, the guest verdicts of its tables A, B, C and E, and `reauthorize()`. W1's lines are only those in its row
  above: `clientHoldsVaultEntries` and its hello assignment beside T-A's, the observation argument, one `vaultAdmits` conjunct
  after T-A's guest test at each fan-out site, the vault filter in each of the three `deliverCredential*` methods after T-A's
  guest refusal, and the accessor. W1 removes and reorders none of T-A's tests.
- `PeerClient.swift`: T-A owns `Config`'s `canEnforceGuests` property and its `clientCaps` argument, the guest backstop at the top
  of the `.ready` arm, and the guest checks in the `.credentialNeeded` and `.credentialUpdate` arms. W1 adds its own `Config`
  property and `clientCaps` argument after T-A's, and edits in those three arms only the message it sends (the manifest, the
  provision reply, the manifest re-send), below T-A's checks, so a guest host is closed or refused before any vault filter runs.
  `observation(from:at:)`, `pushCredentialRevocation`, and the two new methods are not T-A's.
- `SyncHost.swift`: disjoint (T-A: `reauthorizeGuests()`, `fanout`, `performLiveActivityPush`; W1: two new methods beside
  `pushCredentialUpdate`).
- `MeshRosterMerge.swift` (T-A, for T3-9 and T3-10): W1 does not touch it.

Implement, in order: the `CredentialKind` and manifest helpers; the bit on both capability structs and the observation; recording
the bit in `ConnectionHandler` and `PeerClient`; the transport filters (a peer without the bit is never sent a `vault-entry/` record,
need kind, descriptor or tombstone, whichever path builds the message); `SyncHost.pushCredentialNeed` and
`clientAdvertisesVaultEntries`; `PeerClient.pushCredentialProvision` (sends `.credentialProvision` carrying vault records only;
false when the peer is not connected or lacks the bit) and `peerAdvertisesVaultEntries`; the channel, ~~`CastRecipient`,
`admitsChannel` and `admits`~~ (critic) `vaultAdmits`; the two fan-out sites. At the catch-up site, filter each batch's casts but still send the batch,
possibly empty, so its `tipSeq`, `complete` and `reset` keep their meaning. (critic) The tip loop decides `vault.audit` per
channel and skips it whole, so the batch rule applies to no V2 channel.

Must not touch: anything under `HydrangeaNode/` (`replacingNodeCapabilities` included), `GuestGrant.swift`, T3's guest rules
beyond calling them, any `protocol-abi` vector, `AppStore.swift`.

Tests, through the production paths rather than the predicates alone: capability encode and decode on both structs (absent reads
false, false is not encoded, true round-trips) and the observation; the kind helpers (lowercase only; uppercase and extra characters
give nil; a malformed suffix is still `isVaultEntry`); a `ConnectionHandler` whose client lacks the bit sends no vault record in a
credential update, no vault kind in a need and no vault tombstone, while other kinds pass unchanged; the same for `PeerClient`'s
manifest, need reply and revocation; `vault.audit` through a real `castSubscribe` catch-up and a live delivery (the `CastSyncTests`
harness) to a member with the bit (delivered), a member without it (not), a guest holding `credentials.receive` at `approve` scope
(only a fill event naming it), a guest without the grant (nothing), and a member below control scope (nothing), each at both fan-out
sites. No two-node fixture is needed. (critic) The guest holding `credentials.receive` receives nothing on `vault.audit`, a fill
event naming it included; a guest with the bit receives no vault record, need or tombstone; and a member channel admitted
before W1 is still refused to a guest below its minimum scope.

**W2: record, signature, classifier and local state** (`HydrangeaVault`, new files). Starts at once.

| File | Region |
|---|---|
| `hydrangea/Sources/HydrangeaVault/VaultReplicationRecord.swift` | new file |
| `hydrangea/Sources/HydrangeaVault/VaultAuthorship+Signing.swift` | new file |
| `hydrangea/Sources/HydrangeaVault/VaultArrivalPolicy.swift` | new file (`classify`, `classifyTombstone`, `VaultPolicyDiff`, `VaultAdmission`, `VaultDeviceFacts`) |
| `hydrangea/Sources/HydrangeaVault/VaultEffectivePolicy.swift` | new file (`covers`, the meet, the effective lease) |
| `hydrangea/Sources/HydrangeaVault/VaultLocalState.swift` | new file |
| `hydrangea/Tests/HydrangeaVaultTests/` `VaultReplicationRecordTests.swift`, `VaultSigningTests.swift`, `VaultArrivalPolicyTests.swift`, `VaultEffectivePolicyTests.swift`, `VaultLocalStateTests.swift`, `VaultSignedEntryFixtureTests.swift`, `VaultArrivalTestSupport.swift` | new files |
| `hydrangea/fixtures/vault-entry/v1/` | the new files of §6.1.6 and an added section at the end of `README.md`; no existing file changes |

W2 uses W1's `CredentialKind.vaultEntry(_:)` and `vaultEntryID`, so it compiles in the joint build, as expected. Implement, in
order: `VaultOrder`, `milliseconds`, `date(milliseconds:)`, `seal`, `check`; signing and `verifiedDomain`; `VaultDeviceFacts` and
`VaultAdmission`; `VaultPolicyDiff`, field by field; `classify` and `classifyTombstone`; `covers`, `effective`, `effectiveLease`;
`VaultLocalStore`.

Must not touch: V1's files (`VaultEntry.swift`, `VaultEntryCodec.swift`, `VaultEntryStore.swift`, `VaultStorage.swift`,
`VaultBinding.swift`, `VaultGrantEvaluator.swift`, `PublicSuffixList.swift`), V1's fixture files, `Package.swift`.

Tests. `VaultArrivalTestSupport` builds every arrival the production way: an entry signed with a fixed-seed Ed25519 key, sealed with
`VaultReplicationRecord.seal` to a fixed X25519 key, opened with `SealedCredentialBox.open`, and passed through `check` before
`classify`. No test constructs a `VaultArrival` by hand: the regression two builds ago came from tests that built an intermediate
value and skipped the step that dropped a field. Required: every row of S3 to S6, R, A, O, H and T2 to T5; the 72 cases of table P
(6 changes x 2 author classes x `autoAccept` on and off x 3 receiver classes; every `newEntry` and `widening` case is `hold`,
V2-D8), and the critic rows R7a, O1a, D4a, T2a and the sibling meet (see the completeness note);
each `VaultPolicyField` widened, narrowed and unchanged, alone and mixed, with `delivery` gaining a device and a device's
`autoAccept` turned on each a widening and the reverse each a narrowing (V2-D9); the meet per field, including a version that narrows one
field and widens another (the narrowing is in force while the version is held); `covers` across the PSL cases of §7; the seal round
trip with a wrong key, a wrong AAD and a redated `updatedAt`; signature tamper of every field, a wrong key, a truncated signature, a
withdrawal-domain signature arriving at a holder; `VaultLocalStore` round trips, key names, purge at 30 days, and `putActive`
storing the received bytes exactly; kept copies (V2-D10): two different records kept for one entry both survive, the same bytes
kept twice keep their first expiry, a ninth unexpired copy is refused while the first eight stay, and purge removes each at 30
days. No two-node fixture.

**W3: audit** (new files). Starts at once.

| File | Region |
|---|---|
| `hydrangea/Sources/HydrangeaProtocol/Vault/VaultAuditEvent.swift` | new file, new directory |
| `hydrangea/Sources/HydrangeaProtocol/Audit/AuditChain.swift` | new file, new directory |
| `hydrangea/Sources/HydrangeaVault/VaultAudit.swift` | new file |
| `hydrangea/Tests/HydrangeaProtocolTests/` `VaultAuditEventTests.swift`, `AuditChainVerifierTests.swift`, `VaultAuditFixtureTests.swift` | new files |
| `hydrangea/Tests/HydrangeaVaultTests/VaultAuditWriterTests.swift` | new file |
| `hydrangea/fixtures/vault-audit/v1/` | new corpus (§6.1.6) |

Implement, in order: `VaultAuditKind`; `VaultAuditEvent` (canonical bytes, caps, hash, signing, verification, `admitsGuest`);
`AuditChainEvent` and `AuditChainVerifier`; `VaultAuditHead`, `VaultAuditDraft` and `VaultAuditWriter`, saving the head before the
sink runs so a crash never publishes an event that a later one would fork; the corpus and its test. (critic) The head saved
carries the event (`lastEvent`), and the writer re-sends it once after a start; tests add a crash between save and sink (the
next run re-sends seq n, then writes n + 1, and a verifier sees no gap), an old chain replayed after a restart (`rejected`), and
a first event at seq 57 (baseline). The audit types in `HydrangeaProtocol/Audit/` are `package`.

Must not touch: `MeshCastChannels.swift` (W1 adds the channel), any mesh or node file.

Tests: canonical bytes with nil fields left out and `fields` normalised; each cap; signing and verification, with tampering of every
field; a hash chain of three events; the verifier's six verdicts including a fork and a restart, the draining of held events, and
the 1,000-event cap; `admitsGuest` for the requester, the executor host, a non-fill kind, another device and undecodable bytes; the
writer's head persistence, a restart after a lost head (`chainStarted` first), and its refusal to emit when the head cannot be saved.
No two-node fixture.

**W4: replicator and node wiring.** Its node edits start once T3's Node part (T-B) is complete in the tree, because they sit on
T-B's lines in three files (below); its new files (`VaultReplicator.swift`, `VaultAuthoring.swift`, the delegate protocol and
its tests) may be written before that. It is written against W1 to W3's frozen signatures and builds only with them in the tree.

| File | Region |
|---|---|
| `hydrangea/Package.swift` | the `HydrangeaNode` target's dependencies (add `"HydrangeaVault"`) and the `HydrangeaNodeTests` target's dependencies (add `"HydrangeaVault"`) only |
| `hydrangea/Sources/HydrangeaVault/VaultReplicator.swift` | new file |
| `hydrangea/Sources/HydrangeaVault/VaultAuthoring.swift` | new file |
| `hydrangea/Sources/HydrangeaNode/Vault/HydrangeaVaultHostDelegate.swift` | new file, new directory |
| `hydrangea/Sources/HydrangeaNode/Vault/HydrangeaNode+Vault.swift` | new file |
| `hydrangea/Sources/HydrangeaNode/HydrangeaNodeConfiguration.swift` | `Delegates`: the one stored property `vault` |
| `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientHandlers.swift` | the credential functions, from `clientCredentialManifest` through `credentialTombstones()`; not `executeIntelligence` or the `suppresses` helper |
| `hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift` | in `HydrangeaServerBridgeAdapter`: the credential forwarders (`receiveCredentialManifest`, `receiveCredentialProvision`, `credentialNeed`, `receiveCredentialRevocation`, `credentialTombstones`), below T-B's guest refusal in the three that carry a sender; the `capabilities` getter, one argument `canHoldVaultEntries:` on each of its two return branches; in the `extension WireCapabilities`: `replacingNodeCapabilities` (a parameter `canHoldVaultEntries: Bool = false` and its argument to `WireCapabilities.init`) and (critic) `replacingTransferEnabled`, the same parameter forwarded: the getter's branch taken when `directPathEnabled(generationID:)` is nil goes through `replacingTransferEnabled`, which would otherwise drop the bit. Not the observation bridge class later in the file |
| `hydrangea/Sources/HydrangeaNode/Client/HydrangeaClientLifecycle.swift` | the `PeerClient.Config` assembly: one line `config.advertisesCanHoldVaultEntries = advertisesCanHoldVaultEntries`, after T-B's `canEnforceGuests` line beside `config.advertisesCanHoldGuests`; not `replicationPeers` |
| `hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift` | new stored properties after T-B's in the `advertisesCanHoldGuests` neighbourhood (`advertisesCanHoldVaultEntries`, a `setAdvertisesCanHoldVaultEntriesForTesting` seam, the replicator); one statement in `performStart(detachingServerCommitFollowUp:)` that starts the vault and one in `stop()` that stops it, each a call into `HydrangeaNode+Vault.swift`; not `respondToInboundPairing(_:)` (T-B). (V2-D8: no author-class seam; the critic's `vaultTrustsMacAuthorKind` is withdrawn) |
| `hydrangea/Sources/HydrangeadCore/Node/HydrangeadNodeDelegates.swift` | `HydrangeadNodeFactory.make`: set `delegates.vault` |
| `hydrangea/Sources/HydrangeadCore/Node/HydrangeadVaultDelegate.swift` | new file, including an `extension HydrangeadCredentialDelegate` with a `vaultOpen` over its existing `sealingPrivateKey()` |
| `hydrangea/Tests/HydrangeaVaultTests/VaultReplicatorTests.swift`, `VaultAuthoringTests.swift` | new files |
| `hydrangea/Tests/HydrangeaNodeTests/Linux/LinuxVaultReplicationEndToEndTests.swift` | new file |
| `hydrangea/Tests/HydrangeaNodeTests/HydrangeaNodeVaultRoutingTests.swift` | new file |
| `hydrangea/Tests/HydrangeadCoreTests/HydrangeadVaultDelegateTests.swift` | new file |

**Shared with tenancy T3 part T-B** (`HYDRANGEA_NODE_TENANCY_PLAN.md` §7.1.4, as revised 2026-11-11). T-B goes first and W4
edits on top of T-B's lines, never in place of them. Per symbol:
- `receiveCredentialManifest`, `receiveCredentialProvision`, `receiveCredentialRevocation`: T-B's line of intent is the first
  statement, which resolves the sender's pin through its new private helper and refuses a guest with table A's answer before the
  node or the host bridge is called. W4's lines of intent come after it and act only on what T-B lets through: split the vault
  kinds off for the replicator on the node branch, and drop them before `hostBridge` on the non-node branch. `credentialNeed()`
  and `credentialTombstones()` carry no sender and are W4's alone.
- The `capabilities` getter, `replacingNodeCapabilities` and `replacingTransferEnabled`: T-B adds the `canEnforceGuests`
  parameter, argument and read of the node flag; W4 then adds `canHoldVaultEntries` after it in each place, on both branches.
- `HydrangeaNode.swift`, the `advertisesCanHoldGuests` neighbourhood: T-B adds its `canEnforceGuests` flag and test seam; W4 adds its
  properties after T-B's.
- `HydrangeaClientLifecycle.swift`, the `config.advertisesCanHoldGuests` statement: T-B adds its sibling line; W4 adds its own after
  T-B's.
- T-B's other regions (`refreshPairedDevices`, `respondToInboundPairing`, `replicationPeers`, the live-view routing, lanes,
  dispatch, evacuation, lease placement, diagnostics, `leaveNodeMesh`) are not W4's. W4 adds no hook to `refreshPairedDevices`:
  unpairing re-checks nothing in the vault (V2-D7).

Implement, in order:
1. `HydrangeaVaultHostDelegate`, `Delegates.vault`, the package dependencies.
2. `VaultReplicator`, an `actor` in `HydrangeaVault`, over two protocols it declares and the node implements: a directory (a
   device's `VaultDeviceFacts` from its pin, Self's facts, whether a device advertised the bit on its live connection, the sealing
   key learned for it) and a transport (push records to a device by the right verb for that connection, send it a vault need).
   Entry points: `receive(_:from:)` (rows S3 to S8, tables R to H, then the writes, the audit draft and the log line);
   `receiveTombstones(_:from:)` (table T; returns those the node records); `peerManifest(descriptors:sealingKey:from:)`;
   `peerNeed(_:from:)` (records the key, returns sealed records); `descriptors()`; `revisionStamps(for:)`; `peerConnected(_:)`;
   `effectiveEntry(_:)` (for V3); `confirmHeld(_:)` (table L, the daemon row); `dismissHeld(_:)`; `purgeExpired()` (at start and
   hourly). The refusal rate limit (once per 10 minutes per sender, entry and reason) lives here. (critic) So do: the per-sender
   cap; the relay rule of the table D note (only A, to devices in A's and H's deliveries); the sibling passed to `effective`;
   `effectiveEntry` answering nil for an A with unknown top-level fields; the Mac copies under table P, row O3 and row T6, kept
   through `VaultLocalStore.putDeleted` by the recently-deleted rule under table P (V2-D10); (V2-D7) no relay of a record whose
   author the directory no longer pins, and no re-check of A, H or the conflict item when a pin goes; and the
   descriptor rule: push a record when the client's descriptor is absent or **differs** from ours, and ask when it differs,
   rather than "older" and "newer", because a descriptor's `updatedAt` is the clock alone while records order by version first,
   so the two can disagree and a newer version would never be offered. Duplicates and older records are ignored on arrival.
3. `VaultAuthoring`, used by tests only (V2-D4): a new version (version + 1, a fresh hybrid clock with this device's ID, `lineage`
   set to the current millisecond when the secret changes, the previous secret into `history`, at most two, for 30 days), signed;
   the Mac confirm re-sign of table L; the withdrawal stub (the new version with the secret's value emptied under its own field,
   `username`, `totp` and `history` cleared, signed under the withdrawal domain, sealed only to the removed device); a local
   deletion tombstone. (critic) Every new clock is a hybrid-clock successor of the entry's current clock (`ms` = max(now, the
   held clock's `ms`), counter advanced on a tie), so a version never orders below the record it replaces by clock; the stub is
   kept for re-sending (table D note); and the Mac confirm re-sign takes `delivery` ~~from A~~ (review 2026-11-13, item 9) as
   the meet of A's and H's unless the user confirmed H's `delivery` widening, so a daemon's added device or `autoAccept` does not
   ride a confirm of another field and a device H removed is not put back. (Review 2026-11-13, item 3) A counter at
   `SharedStateClock.maxCounter` rolls over to the next millisecond with counter 0, as `SharedStateClockSource.tick` does.
4. Node glue in `HydrangeaNode+Vault.swift`: build the replicator when `delegates.vault` is set and its store and sealing key
   resolve; `advertisesCanHoldVaultEntries` is true exactly then. The audit writer signs with the node identity, stores its head at
   `VaultLocalStateKey.auditHead`, and its sink calls `vaultPublishAudit(event.encodedCastPayload())` and always logs
   `vault audit: seq <n> kind <kind> entry <id8>`. Self's facts come from the node identity (`hostID`, `signingPublicKey`), its
   configured kind, member trust and scope `.control`.
5. Routing, so that **no `vault-entry/` kind reaches `delegates.credentials` in any argument, and none comes back from it**.
   Twelve credential paths in all, ten message paths and the two arguments the critic added. The ten message paths: `clientCredentialManifest` appends `descriptors()`; the identity-free `sealCredentials` path seals no vault kind (row
   S1); the authenticated one passes the vault kinds of the need to `peerNeed` and calls the delegate only with the rest (not at all
   when nothing remains); both `landCredentialUpdate` paths and `hostLandCredentialProvision` split the envelope (identity-free:
   row S1); `landCredentialRevocation` passes vault tombstones through `receiveTombstones` with the sender (`excluding`), takes vault
   freshness from `revisionStamps(for:)` instead of the delegate's `credentialRevisionStamps`, and leaves vault tombstones out of
   `deleteCredentialMaterial`; the adapter's `receiveCredentialManifest` gives the vault its descriptors and the sealing key, sends
   its vault tombstones into `landCredentialRevocation` with the sender, and hands the app the manifest `removingVaultEntryKinds()`;
   the adapter's non-node branches (`receiveCredentialProvision`, `receiveCredentialRevocation`) drop vault kinds before
   `hostBridge`. (critic) Checked against the code, the ten are complete for messages: `PeerClient.consume` routes
   `.credentialNeeded`, `.credentialUpdate` and `.credentialRevoked` only into the node's handlers (`setCredentialHandlers` has
   no other caller); `ConnectionHandler.dispatch` routes `.credentialManifest`, `.credentialProvision` and `.credentialRevoke`
   only into the adapter; a phone's messages reach those same `dispatch` arms, and the relay carries Noise ciphertext only. Two
   more arguments carry vault kinds and
   were missed: (11) every `tombstones:` argument the node passes to `delegates.credentials` (`credentialManifest`, both
   `sealCredentials`, both `landCredentialUpdate`, `credentialNeed`, `landCredentialProvision`) is the list without vault
   kinds; (12) `hostCredentialTombstones` feeds `SyncHost.register`'s post-hello push, which W1's `deliverCredentialRevocation`
   filter covers for a peer without the bit, and T3 for a guest. The routing test covers all twelve.
6. Capability plumbing: `replacingNodeCapabilities(canHoldVaultEntries:)` from `advertisesCanHoldVaultEntries`, and
   `config.advertisesCanHoldVaultEntries` in the client lifecycle. (critic) Both branches of the call site, so
   `replacingTransferEnabled(canHoldVaultEntries:)` too; the parameter goes after T-B's `canEnforceGuests`.
7. `hydrangead`: `HydrangeadVaultDelegate` (store nil, so the node's rooted store is used; the key and `vaultOpen` from
   `HydrangeadCredentialDelegate`, the key its manifest advertises; `vaultPublishAudit` returns false; `vaultKeepsRecentlyDeleted`
   false), set by `HydrangeadNodeFactory.make` when the credential delegate it receives is a `HydrangeadCredentialDelegate`.

Must not touch: W1's, W2's and W3's files and regions; `AppStore.swift`; `HydrangeadDaemon.swift`; the intelligence, lease and
transfer parts of the files above; any corpus.

Tests.
- `HydrangeaNodeVaultRoutingTests` (both platforms): a node with a recording credential delegate and a test vault delegate receives
  mixed envelopes, needs, manifests and tombstones on each of the twelve credential paths of step 5, and the recording delegate
  sees no vault kind in any argument or return. A guest sender on the three sender-attributed adapter forwards is refused by T-B's
  backstop before the vault split runs.
- `LinuxVaultReplicationEndToEndTests`, the two-node suite: under `#if !canImport(Network)` like `LinuxGuestTrustEndToEndTests`,
  over real loopback TCP and the real Noise handshake. That file's `GuestTrustEndpoint` is file-private, so this file carries its own
  endpoint built the same way. A Mac-kind node authors through `VaultAuthoring` and a headless member node receives. Cases: a
  widening authored by the Mac with `autoAccept` set for the receiver, held (V2-D8), then applied by `confirmHeld` on the
  receiver; a widening authored by a daemon, held; a `delivery` addition and an `autoAccept` turned on, each held (V2-D9); a
  narrowing that applies while a widening is held; a rotation; a withdrawal stub followed by a stale resend (ignored by the
  floor); a tombstone honoured from the Mac; a tombstone from a member phone-kind sender, refused; a receiver whose bit is
  switched off by its test seam, receiving no record, need, descriptor, tombstone or audit cast; a record relayed by a third
  node; the audit events and log lines as golden strings. Cases that need a third node (the relay, the phone sender, the
  unpaired author) build it in the same file. (critic) Added cases: siblings arriving in both orders end with the same effective
  policy; a far-future tombstone and a `UInt64.max` version, refused; a withdrawal stub re-sent when the offline device returns;
  a rotation that drops the old secret, and a withdrawal, each leave a recently-deleted copy exactly when the receiver's test
  vault delegate answers `vaultKeepsRecentlyDeleted()` true (V2-D10). (V2-D7) A version applied on the receiver from a third
  node that is then unpaired stays in force and fillable through `effectiveEntry`; the next version from that node is refused
  `authorUnknown`, and the receiver does not relay the old one to a device that lacks it.
- `VaultReplicatorTests`: the replicator over in-memory fakes of its two protocols, for what is costly end to end (purge, the hourly
  timer, the refusal rate limit, a Mac's recently-deleted copies against a daemon's outright deletion, including a withdrawal and
  nine successive secret-dropping rotations, after which the first eight copies, the original secret's among them, are still
  kept).
- `HydrangeadVaultDelegateTests`: the daemon advertises the bit and opens a box sealed to the key its manifest advertises.

The two-node suite runs on Linux only and compiles out on Darwin; the Mac build covers W4 through the routing and replicator tests.

**W5: Nucleic wiring.** Written in parallel against the frozen delegate protocol, which the owner approved as public SDK surface
(V2-D11, §8 item 11); lands with W4. `AppStore+HydrangeaNode.swift` is also edited by tenancy part T-D (`PairedDevice.init(_:)`,
the `.inboundPairingRequested` arm, `beginAgentLogin`, `materializeProject(_:from:)`); W5's two regions are disjoint from those,
and W5 is merged after T3 lands.

| File | Region |
|---|---|
| `Sources/NucleicCore/AppStore+HydrangeaNode.swift` | a new `struct NucleicVaultHostDelegate` at the end of the file, and one statement in the delegates build directly after `delegates.workspaceLeases = leaseServingDelegate()` |
| `Tests/NucleicCoreTests/NucleicVaultHostDelegateTests.swift` | new file (outside the earlier scope; the supervisor adds it) |

Implement a `Sendable` struct, not an `AppStore` conformance (the app's credential work is main-actor work, as
`HydrangeaAppStoreIntelligenceExecutor` shows): `vaultSecretStore()` returns `SecretStores.default`; the key and `vaultOpen` use the
device sealing key behind `CredentialProvider.sealingPublicKey` (`DeviceSealingKeyStore`), read off the main actor like the
existing credential reads; `vaultPublishAudit` calls the store's `publishCast(channel: MeshCastChannel.vaultAudit, typeID:
VaultAuditEvent.typeID, payload:)` and returns whether a store was there; `vaultKeepsRecentlyDeleted()` is true. Set
`delegates.vault` only when `runnerCredentialVault == nil`: a `nucleicd` runner advertises a different sealing key (its runner
vault key), holds no vault entries in V2, and must not advertise the bit.

Must not touch: `AppStore.swift`, `CredentialProvider.swift`, `managedCredentialKinds`, the app's `HydrangeaCredentialDelegate`
methods.

Tests (Darwin): the key the delegate reports equals `CredentialProvider(deviceID:).sealingPublicKey`; a box sealed to it opens; a
runner configuration builds no vault delegate.

#### 6.1.6 Corpora

**`vault-entry/v1` additions (W2).** Every existing file stays byte-identical.

| File | What it pins |
|---|---|
| `author.signing-public-key.hex` | the author's Ed25519 public key, from a fixed 32-byte seed in `VaultArrivalTestSupport` |
| `signed-web-login.json` | `web-login`'s values, signed under the entry domain: the canonical bytes a receiver stores |
| `signed-web-login.signing-payload.json` | `VaultEntryCodec.signingPayload` of it: the bytes after the domain |
| `signed-<case>.json` and `signed-<case>.verdict` | tamper cases that keep the stored signature, each with verdict `rejected`: `widened-binding` (exactHost to registrableDomain), `raised-version`, `changed-secret`, `changed-delivery`, `added-unknown-field`, `changed-author`, `truncated-signature` |
| `withdrawal-stub.json` and `withdrawal-stub.verdict` | a stub signed under the withdrawal domain; the verdict file reads `entry: rejected` and `withdrawal: verified` |

**`vault-audit/v1` (W3, new).**

| File | What it pins |
|---|---|
| `writer.signing-public-key.hex` | the writer's key, from a fixed seed |
| `event-1`, `event-2`, `event-3`, each as `.canonical.cbor.hex`, `.signature.hex`, `.hash.hex` and `.cbor.hex` | a chain of three events (`chainStarted`, `held`, `refused`): canonical bytes, stored signature, `eventHash`, and the cast payload as `encodedCastPayload()` writes it |
| `<case>.cbor.hex` and `<case>.verdict` | `changed-kind`, `changed-prev-hash`, `truncated-signature` and `oversized-fields` (`rejected`); `skipped-seq` (`heldGap`); `forked-seq`, a second validly signed event at seq 2 with its own stored signature (`fork`); `restarted-chain`, a new chain ID at seq 1 with its own stored signature (`restart`) |
| `fill-event.cbor.hex` and `fill-event.guest-verdicts.json` | a `fillRequested` event, and the `admitsGuest` answer for its requester, its executor host and a third device |
| `README.md` | the canonical layout, caps, domain, hash rule and regeneration rule |

**Stored signatures are never regenerated.** The guest-grant corpus's rule applies to both: CryptoKit's Ed25519 signatures are
randomized, so every stored signature (`authoredBy.signature` in `signed-web-login.json` and `withdrawal-stub.json`, and each
`*.signature.hex`) is written only when its file does not exist, and afterwards only verified. The updaters
(`HYDRANGEA_UPDATE_VAULT_ENTRY_FIXTURES=1 swift test --filter VaultSignedEntryFixtureTests` and
`HYDRANGEA_UPDATE_VAULT_AUDIT_FIXTURES=1 swift test --filter VaultAuditFixtureTests`) rebuild the unsigned content from the fixed
values, compare it with the stored file minus its signature, and fail when a stored signature no longer verifies. Tamper files are
derived from the stored signed file and keep its signature, so they regenerate deterministically. A deliberate format change deletes
the signature files, reruns the updater, and is reviewed as a wire change; a change that is not additive starts `v2/` with a new
domain.

#### 6.1.7 Ordering

```
T3 T-A complete in the tree  ---> W1 -------------+
W2 (starts now)  ---------------------------------+--> W4 node edits (after T3 T-B) --> joint build, Linux and Mac
W3 (starts now)  ---------------------------------+     (W4's new files may start now)        ^
W5 (written now, merged after T3, lands with W4)  ---------------------------------------------+
```

Checked on 2026-11-11 against `HYDRANGEA_NODE_TENANCY_PLAN.md` §7.1.4 and §7.1.5 as revised that day (T-A now also edits
`MeshRosterMerge.swift`; T-B edits regions of `HydrangeaServerBridgeAdapter.swift`, `HydrangeaClientLifecycle.swift` and
`HydrangeaNode.swift` that W4 also names).
- **Can start before T3 lands:** W2 and W3 (new files only; they touch no T3 file), W5 (two regions of
  `AppStore+HydrangeaNode.swift` disjoint from T-D's), and W4's new files (`VaultReplicator.swift`, `VaultAuthoring.swift`,
  `HydrangeaVaultHostDelegate.swift`, `HydrangeaNode+Vault.swift`, `HydrangeadVaultDelegate.swift`, its five test files). W4's
  `Package.swift`, `HydrangeaNodeConfiguration.swift`, `HydrangeaClientHandlers.swift` and `HydrangeadNodeDelegates.swift` regions
  touch no T3 file either and may start at once.
- **Waits for T-A:** W1, in full: it edits T-A's lines in `WireMessages.swift`, `PeerTypes.swift`, `ConnectionHandler.swift` and
  `PeerClient.swift` (W1's sharing paragraph in §6.1.5), and its tests assert T-A's guest rules still hold. T-A's
  `MeshRosterMerge.swift` change does not touch W1.
- **Waits for T-B:** W4's edits to `HydrangeaServerBridgeAdapter.swift`, `HydrangeaClientLifecycle.swift` and `HydrangeaNode.swift`
  (W4's sharing paragraph in §6.1.5), and with them W4's routing and two-node tests.
- **Landing.** T3 lands on dev as one unit (tenancy §7.1.5), so in practice V2 commits only after T3's landing commit, and no V2
  part lands before it. W4 lands after W1 to W3; W5 lands with W4.

Compile dependencies: W1 needs only T-A; W3 needs nothing; W2 needs W1's kind helpers; W4 needs W1 to W3 and T-B; W5 needs W4's
delegate. W1 calls nothing of W3's (critic). So W1 and W3 each compile alone, and the build worker builds once, after all five, on
Linux (`swift build` and `swift test` for the `hydrangea` package in a scratch container, the two-node suite included) and on the
Mac (`make test`, which covers the `hydrangea` package and `NucleicCoreTests`).

#### 6.1.8 Wire and compatibility

**What changes on the wire.** One capability bit, on `WireCapabilities` and `WireClientCapabilities`, encoded only when true. A
family of raw-string credential kinds, which already round-trip through every build. One cast channel, `vault.audit`, with one
payload type, `hydrangea.vault.audit.v1`. Nothing else: no `ClientMsg` or `HostMsg` kind, and no field added to
`SealedCredentialRecord`, `SealedCredentialBox`, `CredentialManifest`, `CredentialTombstone` or `WireCredentialNeed`.

**The protocol ABI check** stays at 545 of 545 files and 272 vectors per dialect tree, with no regeneration: the corpus pins
optional keys at their defaults and takes new vectors only for new discriminators (`protocol-abi/README.md`), and a bit encoded only
when true changes no existing vector. Any diff under `fixtures/protocol-abi` from V2 is a defect. The new bit gets round-trip tests
in `HydrangeaProtocolTests` (W1), as `canHoldGuests` did.

**Mixed versions.**

| Pair | What each side does |
|---|---|
| V2 Mac and a 1042 Mac (no bit) | the V2 Mac sends it no vault record, need kind, descriptor, tombstone or `vault.audit` cast; a vault tombstone or record it relays is refused (rows S6, T4) |
| V2 Mac and a phone | phones never advertise the bit: no vault traffic and no vault audit (§6.1.1 item 7) |
| V2 Mac and a T2-era `hydrangead` (1042, no bit) | as with the 1042 Mac; its credential delegate never sees a vault kind because none is sent |
| V2 Mac and a V2 member `hydrangead` | full replication; the daemon is a client, so the Mac pushes and asks; the daemon's audit stays local (V2-D2) |
| V2 Mac and a V2 guest holding `credentials.receive` | ~~records only as table D allows (D5, D6); audit casts only for its own fills, of which V2 has none~~ (critic) no vault record, need, tombstone or `vault.audit` cast (D4a; T3 tables C and E); everything vault the guest sends is refused (S4, T3) |
| V2 Mac and a guest without the bit | nothing vault |
| V2 Mac and a V2 Mac | full replication in both directions |

The bit gates only what V2 adds (vault records, vault needs and descriptors, acceptance of vault tombstones, `vault.audit`
delivery), as the bit rule requires. It does not gate guests in general (T3's `canEnforceGuests` does), and later waves must not
gate their own features on it: V3's fill view negotiates by its namespace, and executor hosting has its own bit,
`canHostVaultExecutors`. (critic) Checked: the two bits do not collide (different names, CodingKeys and init positions, the
vault bit after T3's), and V2 gates nothing that existed before it: vault kinds already rode older builds' manifests as opaque
strings, and V2 only stops sending them to builds without the bit. A later mesh change that lets the owner revisit V2-D8
(tenancy T3-10 already narrows what gossip may change about a pin's kind) would not be gated on either bit, because it narrows
what peers may change rather than adding a feature.

#### 6.1.9 What V2 must not do yet, and the seams it leaves

Not in V2: a production author (no UI, CLI or control verb calls `VaultAuthoring`); a fill, the broker, the tools, any executor;
the lease renewal transport (V2-D1); replicating the daemon's audit (V2-D2); verifying other origins' audit chains as they arrive
(the verifier exists; wiring it into the Mac's cast ingest is V7, with the audit feed); restoring a recently-deleted entry (V7);
audit notifications on phones; applying any new entry or widening without a confirm on the receiver, `autoAccept` included
(V2-D8, by owner decision, with no switch or test seam left for it); re-checking applied versions when their author is unpaired
(V2-D7).

Seams, so V3 and V4 add files instead of reopening V2's:
- `VaultReplicator.effectiveEntry(_:)` over `VaultEffectivePolicy.effective(active:held:)` is what V3's broker evaluates with V1's
  `VaultGrantEvaluator`; held-only, withdrawn and deleted entries are absent from it.
- `VaultEffectivePolicy.effectiveLease(_:renewal:)` and `VaultLocalStateKey.lease(_:)`: V4's renewal transport writes
  `VaultLeaseRenewal` items, and the broker reads the effective lease. Nothing in V2 sends or reads a heartbeat.
- `VaultAuditDraft`'s `requesterDeviceID`, `executorHostDeviceID` and `sessionID`, and `VaultAuditKind.isFillEvent` (any kind
  starting with `fill`): V3 writes fill events, and the guest filter already admits them. (critic) It does not: V3 adds the
  guest exception at the two fan-out sites, using `admitsGuest`, and T6 lifts row D4a.
- `VaultReplicator.confirmHeld(_:)` and `dismissHeld(_:)`: V4's `hydrangead vault confirm` calls the first.
- `VaultAuthoring`: V4's CLI and V7's Mac UI call it to add, edit, confirm, withdraw and delete, adding local authentication on a
  Mac.
- T6's vault part shrinks to the pairing sheet's consent and its drill: the seal-side check for guests is `VaultAdmission`
  (V2-D5).

#### 6.1.10 Acceptance: V2 is done when

1. The joint build passes on Linux (every `hydrangea` test, the two-node suite included) and on the Mac (`make test`).
2. `fixtures/protocol-abi` is unchanged (545 of 545), V1's `fixtures/vault-entry/v1` files are byte-identical, and every new corpus
   file verifies.
3. The two-node suite observes these log lines, each with an audit event of the matching kind on an unbroken chain:
   - `vault: held entry <id8> v2 from <mac8> author <mac8> memberMac widening fields bindings` (with `autoAccept` set for the
     receiver; V2-D8)
   - `vault: held entry <id8> v3 from <daemon8> author <daemon8> memberDaemon widening fields grantMode`
   - `vault: applied entry <id8> v4 from <mac8> author <mac8> memberMac narrowing fields grantDevices`
   - `vault: applied entry <id8> v5 from <mac8> author <mac8> memberMac rotation`
   - `vault: withdrawn entry <id8> v6 from <mac8> author <mac8> memberMac withdrawal`
   - `vault: refused entry <id8> v5 from <mac8> reason badSignature`
   - `vault: deleted entry <id8> by tombstone from <mac8>`
   - `vault: deletion refused entry <id8> from <phone8> reason senderMayNotAuthor`
   - `vault: refused entry <id8> v7 from <node8> reason authorUnknown`, after the third node that authored an applied version was
     unpaired (V2-D7)
   - `vault audit: seq <n> kind held entry <id8>`, on the daemon
4. A recording credential delegate on each node saw no `vault-entry/` kind.
5. A node with the bit off received no vault record, need, descriptor, tombstone or `vault.audit` cast.
6. A guest holding `credentials.receive` received only fill events naming it; a guest without the grant, and a member without the
   bit, received none. (critic) Replaced: no guest received any vault record, need, tombstone or `vault.audit` cast, and a member
   without the bit received none.
7. `hydrangead` advertises `canHoldVaultEntries`; the app advertises it on a Mac and not on a `nucleicd` runner.
8. (critic, restated for the owner's decisions) A Mac-authored widening with `autoAccept` set for the receiver is held (the first
   item 3 line; V2-D8), and so are a `delivery` addition and an `autoAccept` turned on (V2-D9). A replayed record at version
   `UInt64.max` and a far-future tombstone are refused, and siblings delivered in either order leave the same effective policy.
9. On a receiver whose delegate keeps recently-deleted copies, a withdrawal and a secret-dropping rotation each leave a copy, and
   the original secret's copy survives later rotations (V2-D10); a version whose author was then unpaired stays in force (V2-D7).
10. `Sources/NucleicCore` sets `delegates.vault` through the public delegate (V2-D11), and the Mac build passes with it.

#### 6.1.11 Owner questions, resolved (2026-11-11)

All five were decided by the owner on 2026-11-11 (third set, decisions o to s at the top of this plan; §10 Q35 to Q39). Each
question is kept below as it was asked; the resolution in front of it is what the parts build.

- **V2-Q1 resolved: V2-D7, permissive** (decision o). Versions authored by a device that is later unpaired stay in force where
  applied; new arrivals from it are refused (A2, S3, T3); a holder does not relay its records; "Revoke all standing grants" (V7) is
  the remedy. Rows and text: table A note under A10, choice 10, W4 step 2, W4's two-node case, acceptance items 3 and 9.
- **V2-Q2 resolved: V2-D8, strict** (decision p). `autoAccept` is honoured for no author; every new entry and widening is held until
  confirmed on the receiver. Rows and text: Terms, A10, table P and its note, the audit paragraph, table T note, table L (Mac and
  guest rows), choice 7, the completeness note (72 cases), `VaultDeviceFacts` (no `macKindTrusted`), `VaultArrivalOutcome.apply`
  (no flag), `VaultAuditKind` (no `autoAccepted`), W4's `HydrangeaNode.swift` row (no seam), §6.1.9, acceptance items 3 and 8.
- **V2-Q3 resolved: V2-D9, strict** (decision q). Adding a device to `delivery` or turning its `autoAccept` on is a widening; the
  reverse a narrowing. Rows and text: table C note, `VaultPolicyField.delivery` and its meet row, choice 2, W2's tests, W4's
  two-node case, acceptance item 8.
- **V2-Q4 resolved: V2-D10, strict** (decision r). Macs keep the 30-day copy on withdrawal and when an applied version drops the
  old secret, as on deletion. Rows and text: row O3, the apply note and the recently-deleted rule under table P, row T6,
  `VaultLocalStateKey.deleted(_:canonicalBytes:)` and `deletedPrefix(_:)`, `VaultLocalStore.maxDeletedPerEntry`, `putDeleted`
  and `deleted(_:nowMilliseconds:)`, W2's and W4's tests, acceptance item 9.
- **V2-Q5 resolved: V2-D11, approved** (decision s). The delegate and `Delegates.vault` are public SDK surface (§8 item 11). Rows
  and text: §6.1.4 Access and the W4 to W5 heading, W5's heading, acceptance item 10. W5 merges with W4; V2 ships in the app.

*The questions as asked (2026-11-11, planner and critic), superseded by the resolutions above:*

**V2-Q1. Entries authored by a device that is later unpaired.** Unpairing a member stops it from authoring new versions (row A2) but
does not undo versions it authored that are already in force elsewhere, and a compromised member Mac may have auto-applied
widenings. Recommended default: keep them in force, audit nothing extra, and rely on "Revoke all standing grants" (V7, a narrowing
of every entry) when a device is lost. The alternative holds every active version whose author is no longer paired until a Mac
confirms it, at the cost of one confirmation per such entry after any unpairing. If taken, this becomes §10 Q35. (critic) The
recommended default is the permissive one; under the rule that open defaults are restrictive, the critic recommends the
alternative, and it matters less while V2-Q2's default stands (nothing auto-applies, so only a Mac or a member daemon's own
confirmation put a widening in force).

**V2-Q2 (critic). Can a member's pinned kind `mac` be trusted as an authoring class?** §3.3 lets a widening auto-apply only when a
member Mac authored it. Today the pinned kind is not a protected fact: `MeshRosterMerge.apply` copies `kind` from any member's
roster gossip onto an existing member pin, and pins an unknown gossiped member at control scope with the signing key the gossip
names (or fills a missing signing key from gossip); and a `cloud` member that declares `mac` on a later hello is not treated as a
promotion by `ConnectionHandler`, so no Mac confirms it. A compromised member `hydrangead` can therefore get its own records
classed `memberMac`. Recommended default: until the mesh stops gossip and hellos from turning a pin into kind `mac` (or from
supplying the signing key of a `mac` pin) without the confirmation a `headless` to `mac` hello already needs, V2 honours
`autoAccept` for no author (`vaultTrustsMacAuthorKind` false), so every widening is held until confirmed. The fix belongs to
Track T's roster rules, not to V2; it changes nothing a user sees except that no widening auto-applies meanwhile. V2 has no
production author (V2-D4), so the cost before V4 and V7 is nil.

**V2-Q3 (critic). Is adding a device to an entry's `delivery`, or turning its `autoAccept` on, a widening?** The planner treated
`delivery` as neutral. Recommended default: yes, a widening (table C note): held on every receiver unless a member Mac authored it
with `autoAccept` for that receiver, so a Mac adding a device produces one Confirm on each other holder without `autoAccept`, and
honest holders do not seal the secret to a device a daemon added. The alternative (neutral) lets a compromised member daemon,
which cannot reach other daemons or guests itself, have the Macs deliver the secret to a device of its choosing.

**V2-Q4 (critic). Does a Mac keep a recently-deleted copy when it is withdrawn from an entry, or when a new version drops the old
secret?** V2-D6 covers tombstones only, but a withdrawal is a deletion on that device and a member daemon may author one (a
narrowing), and a rotation from any member author applies at once with `history` under the author's control. Recommended
default: yes to both, 30 days, not fillable, restored only by the user on that Mac (V7); the UI already tells the user a withdrawn
device saw the secret. The alternative leaves a compromised daemon able to remove an entry from every Mac, or overwrite its only
secret, with nothing to restore.

**V2-Q5 (critic). Approve `HydrangeaVaultHostDelegate` and `HydrangeaNodeConfiguration.Delegates.vault` as public SDK surface?**
`NucleicCore` must implement the delegate from outside the package, and §8 does not list it. Every other V2 declaration is now
`package` (§6.1.4). Recommended default: approve, since it is the only way an embedder gives the node a vault; until approved, W5
does not merge and V2 ships on `hydrangead` and in tests only.

#### 6.1.12 Where an implementer is most likely to go wrong

- Classifying a hand-built `VaultArrival`. Tests go through `seal`, `open` and `check`; the classifier never sees bytes that
  `VaultReplicationRecord` did not produce.
- Re-encoding before storing or verifying. The active item is the received plaintext; row R3 makes re-encoding a check, not a step.
- Comparing `updatedAt` or `lineage` as `Date` values instead of rounded milliseconds.
- Missing one of W4's twelve credential paths (the ten message paths, plus, from the critic, the `tombstones:` arguments and the
  post-hello tombstone push); the routing test covers each.
- ~~Keeping the scope check in front of `admits` at the fan-out sites, which keeps a guest from its own fill events, or filtering
  only the live site, which serves old audit events unfiltered through catch-up.~~ (critic) Removing the scope check or T3's
  guest rule at either fan-out site, or filtering only the live site, which serves old audit events unfiltered through catch-up.
- (critic) Converting a received date with the trapping `Int64(_:)`, or ordering by clock where order is version first.
- (critic) Relaying a held record, or sealing to a device that is in H's `delivery` but not in A's.
- (critic) Classing a `mac` pin as `memberMac` without `scope == .control`.
- Treating `isVaultEntry` as "well formed": a malformed suffix must still go to the vault and be refused there.
- Honouring `autoAccept` for any author, a member Mac included (V2-D8): it is read only by `VaultPolicyDiff`, where turning it
  on is a widening (V2-D9), and never by table P.
- (V2-D10) Keeping the recently-deleted copy in one slot per entry, so a second rotation or a withdrawal that keeps A and H
  overwrites the first copy; or evicting the oldest copy when the cap is reached, which lets repeated rotations push the last good
  secret out.
- (V2-D7) Re-checking or holding applied versions when their author is unpaired, or relaying such a record onward.
- Matching a guest grant's kinds by pattern (`*`, `vault-*`) instead of the literal `vault-entry/*` or the exact kind.
- Saving the audit head after publishing instead of before.
- Adding the bit to `WireCapabilities` but not to `replacingNodeCapabilities`, which then advertises `false` on the node path.
  (critic) Or not to `replacingTransferEnabled`, the other branch of the same call site.

#### Critic pass (2026-11-11)

An adversarial review of this subsection against the plan's design sections and the code at `b0ed9c06aa`. Each change is marked
`(critic)` where it is made.
- `milliseconds` is failable; R5 and R6 refuse a date that does not convert (a sender-chosen `Date` crashed the receiver).
- R7a and O1a: versions capped at 2^53 and at 65,536 above anything held (one `UInt64.max` version bricked an entry).
- T2a: a vault tombstone more than a day ahead is refused (it made an entry id unusable forever, restore included).
- O4: equal order with different bytes at a non-holder is `divergent`, not `notNewer`; O3's "newer than A or H" made precise.
- O8 and the sibling meet: a narrowing is no longer lost when a later-clocked sibling arrives first (§3.3's own rule).
- O3 and table P: a Mac keeps a 30-day copy when withdrawn or when a new version drops the old secret (V2-Q4).
- Table C and the meet: `delivery` is a policy field; adding a device or turning `autoAccept` on is a widening (V2-Q3).
- A10 and the Terms: `memberMac` needs control scope (§3.3), and is off until V2-Q2 is answered (pinned kind is gossip-mutable).
- A8 explained: it is what binds the signer, since the signing payload omits `authoredBy`.
- Audit rate limit made per sender across entries (random entry ids could flush the 20,000-event retention).
- Table L: a guest may not confirm a held widening. Table D: D4a refuses guests in V2; only A is relayed, to A's and H's
  deliveries; the author keeps and re-sends withdrawal stubs.
- §6.1.1 item 8 reversed: the scope check and T3's guest rule stay at both fan-out sites; `vault.audit` adds the bit test;
  guests get no vault audit in V2. `CastRecipient`, `admits` and `admitsChannel` withdrawn for a `package` `vaultAdmits`.
- §6.1.1 item 8a: guests receive nothing vault in V2 (T3 N1 forbids credential messages to guests; T6 reopens).
- Access: every new declaration is `package` except the kind helpers, the channel, the payload type, the bit and the node
  delegate; the delegate is unlisted public SDK surface (V2-Q5).
- W3: the verifier's baseline, restart and replay rules tightened; the saved head carries the last event so a crash between
  saving and publishing leaves no permanent gap.
- W4: `replacingTransferEnabled` added to its scope (the bit was dropped on one branch); two more credential paths (the
  `tombstones:` arguments, the post-hello push); hybrid-clock successor for every authored version; descriptors compared for
  difference, not age; `effectiveEntry` refuses entries with unknown top-level fields; a `kind` change keeps A's secret fields.
- Table P's test product is 72 cases, not 54 (the daemon column run with autoAccept both ways).
- V2-Q1 annotated: its recommended default is the permissive option.
- Checked and unchanged: the withdrawal domain (sound: domains are NUL-terminated and distinct, and a stub is never stored),
  millisecond comparison (sound once failable), the bit placement against `canEnforceGuests`, module dependencies and actor
  isolation, and choices 1, 3, 4, 6, 8, 9, 11, 12 and 13.

#### Owner decisions recorded (2026-11-11)

The owner answered V2-Q1 to V2-Q5 on 2026-11-11 (third set; decisions o to s, V2-D7 to V2-D11; §10 Q35 to Q39; §8 item 11), and
this subsection now builds exactly those rules with no switch left open: no new entry or widening applies without a confirm on
the receiver and the critic's `macKindTrusted` field and `vaultTrustsMacAuthorKind` seam are withdrawn (V2-D8); `delivery`
additions and `autoAccept` turned on are widenings (V2-D9); a Mac keeps 30-day copies on withdrawal and when a version drops the
old secret, now one item per distinct record, at most eight per entry with the oldest never evicted, because a single slot would
let a second rotation overwrite the copy the decision protects (V2-D10); versions of a later-unpaired author stay in force and
are not relayed (V2-D7); and the node's vault delegate is approved public surface, so W5 merges with W4 (V2-D11). The
consistency pass against tenancy §7.1 as revised the same day also fixed: W1's and W4's shared functions with T-A and T-B, each
with T3's lines first and V2's below them (§6.1.5); W4's node edits named by symbol (`capabilities`, `performStart`, `stop()`);
the ordering, where W2, W3, W5 and W4's new files start before T3 and V2 lands after T3's single landing commit (§6.1.7); the
compile-dependency sentence that contradicted itself; the "ten paths" left in W4's routing test and in §6.1.12 (twelve); the 54
cases left in W2's tests (72); and table P's receiver note, which said a guest confirms locally. Every edit stays inside §6.1, the
decision record, §8 and §10. Not changed here, and now behind these decisions: the §6 waves row for V2 and §7's Replication and
Audit filter bullets, which still describe `autoAccept` auto-applying for member-Mac authors and guests receiving fill events.

#### Review fixes recorded (2026-11-13)

An adversarial security review of V2 as written found the signature and domain design, the relay rules, the arithmetic and the
audit writer's crash handling sound, and the rules that protect the user against a compromised member daemon (a `hydrangead`
holding its own signing key, able to author versions and to stamp its clock up to a day ahead) wrong in twelve places. Each
rule as it now stands is below; it overrides the earlier text of §6.1 where they differ (the inline `(review 2026-11-13)` marks
point here). Tests for every item go through the production path (a sealed record handed to `VaultReplicator.receive`); the
shared test helper that re-implemented the replicator's write loop is gone, and the table P product now establishes A on a real
replicator configured as the receiver class and checks both the classifier and the writes `act` performs.

Rules changed:
1. **Every applied rotation keeps a copy on a Mac (V2-D10, supervisor decision).** A rotation is any difference in the secret's
   value or field, the username, the TOTP seed or parameters, or the lineage (`VaultArrivalPolicy.rotates`, replacing
   `dropsSecret`). On every applied rotation (arrival, daemon confirm, own authoring) a Mac keeps the displaced A whatever the
   arrival's `history` says: the author writes `history`. The bounds stand (one copy per distinct record, eight per entry, 30
   days, the oldest never evicted), so the first displaced record survives any number of junk rotations.
2. **A narrowing in force is never lost to a later arrival.** (a) Table C classifies against A and against the policy in force,
   `VaultLocalView.policyBase(forArrivalAt:)`: A met with the sibling, the kept narrowing and, when the arrival is newer than H
   (so would displace it), H; a field widened against either is a widening, held. (b) A new local item, the *kept narrowing*
   (`VaultLocalStateKey.narrowing(_:)`, prefix + `"narrowing."` + uuid, a `VaultParkedRecord` whose bytes are an unsigned
   policy-only entry; never sent, never expires), receives the policy of every record that would leave the meet while possibly
   narrower than what replaces it: a live sibling replaced in the conflict item (an older sibling kept, O8; A displaced into the
   item by a newer sibling, O11; a held loser, H7), an H replaced by a newer held record when H narrowed A and the arrival widens
   H somewhere (H7), and an H dismissed while A exists when it narrowed A. It joins the meet
   (`VaultEffectivePolicy.effective(active:held:sibling:narrowing:)`) and the relay rule (a recipient must be in its `delivery`).
   It is removed when an applied A is at least as narrow in every field, on a confirm or own authoring on this device, and with
   the entry (withdrawal, deletion). An older sibling identical to the kept sibling is now ignored as `duplicate`. Why no arrival
   order loses a narrowing: a record's policy enters the meet as A, H, the sibling or the kept narrowing; it leaves only (i) when A
   is replaced by an arrival classified against the meet, hence at least as narrow in every field (an apply), (ii) when the
   conflict item or H is overwritten, after its policy is folded into the kept narrowing, (iii) when A's version moves on and the
   sibling drops out, again only by an arrival at least as narrow as the sibling, or (iv) by a user action here (confirm,
   authoring) or the entry's removal. So the policy in force never widens without a confirm on this device; the replicator test
   runs all 24 arrival orders of two v5 siblings, a third author's v5 and a v6 and checks that after every arrival.
3. **The vault clock rolls over.** `VaultAuthoring.successor` takes the next millisecond with counter 0 when the newest counter is
   at `SharedStateClock.maxCounter` (or malformed), as `SharedStateClockSource.tick` does; it orders after every clock given by
   `(ms, counter)`. A stamp at the latest allowed time and the largest counter no longer blocks every honest edit for a day.
4. **Vault descriptors carry the full order.** `provenanceDeviceID` is `<author>#<version>.<counter>`
   (`VaultOrder.descriptorProvenance`) beside `updatedAt` = the milliseconds; `VaultReplicator.differs` compares full orders
   (`VaultOrder.parseDescriptor`, bounded: 512 bytes, the last `#`, ASCII digits only, version in 1...2^53, counter in
   0...`maxCounter`). A descriptor that does not parse differs from everything (the record is offered and asked for; the arrival
   rules ignore what is old). The floor test in `peerManifest` uses the full order when it parses. No wire field is added: vault
   descriptors never reach app code.
5. **Holds and applies are rate-limited.** At most `VaultReplicator.maxPendingNewEntriesPerAuthor` (32) new entries by one author
   are held at once; a further new entry by that author is refused `tooManyHeld` (a new `VaultArrivalRefusal` case, rate limited
   like any refusal) and is offered again by its holders at the next manifest exchange. `held`, `accepted` and `rotated` events
   share the sender's 10-minute window, at most `outcomeEventsPerSenderWindow` (32) per sender; the window's one `refused` /
   `rateLimited` summary now carries `suppressed=<total>` and, per outcome kind suppressed, `<kind>=<n>`. The state change and its
   log line happen either way. A bulk import by the user's Mac is held on each receiver anyway (V2-D8): 32 at a time per author,
   the rest taken as earlier ones are confirmed. 32 is enough for V2, which has no production author (V2-D4); when V7 adds import,
   the recommendation is 256 per author (an audit burst and a manifest growth of about 40 KB per author that a confirm-all UI can
   clear), decided with that wave.
6. **A confirmation names the order it confirms.** `VaultReplicator.confirmHeld(_:expecting:)` refuses (false, log
   `vault: not confirmed entry <id8> reason heldChanged`) when the held record's order differs; `VaultAuthoring.confirmed(active:
   held:expecting:confirmingDelivery:)` throws `VaultAuthoringError.heldChanged` likewise.
7. **The audit verifier cannot be moved back.** `AuditChainEvent` gains `atMilliseconds`. A new chain's seq-1 event is a `restart`
   only when its time is later than the head's; otherwise it is a `fork` (evidence shape `staleRestart`), the origin stays on its
   chain, and the other chain is treated as left (its events `rejected`, its held events dropped).
8. **Unknown fields anywhere in the meet fail closed.** `effectiveEntry` is nil when A, H, the sibling or the kept narrowing carries
   top-level fields this build does not know (choice 15 extended).
9. **A Mac's confirm cannot re-add a device.** The re-signed version's `delivery` is the meet of A's and H's (devices in both, each
   `autoAccept` the AND) unless the user confirms H's `delivery` widening.
10. **The label digest is salted.** `labelDigest(of:entryID:)` = SHA-256 of `"hydrangea-vault-label-v1\0"`, the lowercase entry
    ID, a zero byte and the label; a label without an entry ID leaves no digest. Event bytes change, so the `vault-audit/v1` corpus
    is regenerated once (its stored signatures for events 2 and 3 and the fill event are deleted and remade, a reviewed format
    change) and its README's `labelDigest` line updated.
11. **Failures are not reported as done.** A deletion whose copy, removal or floor did not land is not audited, stays pending
    (`vault: deletion pending entry <id8> reason storeFailed`), and is retried at every purge and at the next deletion; at start
    the node finishes deletions its recorded tombstones cover (`VaultReplicator.reconcileDeletions`). The audit writer tells a head
    the store could not read (`VaultAuditHeadRead.unreadable`) from an absent one: it appends nothing and keeps the draft (at most
    256) until the head reads. Its publish answers whether the host took the event; one it did not take is kept, signed as it is,
    and offered again before newer ones (at most 1,024 wait; past that the oldest is dropped, logged
    `vault audit: unpublished seq <n> dropped reason outboxFull`, and a verifier sees the gap). `vaultPublishAudit` true means the
    host took the event (published it, or holds it by design: `hydrangead` now answers true, V2-D2); false means it could not.
12. **Loose ends.** An expired withdrawal stub is removed (not overwritten with empty bytes), and the purge removes expired stubs
    and empty leftovers; a stub is removed when its device is re-added (any applied or authored A delivering to it) and when the
    device's manifest stops listing the entry. `putDeleted` treats an expired, unpurged copy of the same bytes as absent and keeps
    it again with a new expiry. `startVault()` laps `vault` in the `nodeStart laps:` line and waits at most three seconds for the
    sealing key: a read that stalls leaves the vault off (`vault: off reason sealingKeyPending`) and the node started; the read
    continues, and when it returns a key the vault turns on (`vault: on after sealingKeyPending`), connections made from then on
    advertising the bit.

Frozen interfaces changed (§6.1.4; all `package` except where noted): `VaultLocalView` gains `narrowing` (last init parameter,
default nil) and `policyBase(forArrivalAt:)`; `VaultLocalStateKey.narrowing(_:)`; `VaultLocalStore.putNarrowing(_:atMilliseconds:)`,
`removeNarrowing(_:)`, `removeWithdrawal(_:device:)`, `withdrawalEntryIDs(device:)`, and `putDeleted`'s rule above;
`VaultEffectivePolicy.effective` gains `narrowing:` (default nil), and `foldNarrowing(_:_:)` and `heldPolicy(_:under:)` are added;
`VaultArrivalRefusal.tooManyHeld`; `VaultArrivalWrite.putNarrowing` and `.removeNarrowing`; `VaultArrivalPolicy.dropsSecret`
replaced by `rotates(_:to:)`; `VaultOrder.descriptorProvenance` and `parseDescriptor(provenance:milliseconds:)`;
`AuditChainEvent.atMilliseconds` and `AuditChainFork.Shape.staleRestart`; `VaultAuditEvent.labelDigest(of:)` replaced by
`labelDigest(of:entryID:)`; `VaultAuditWriter` keeps its frozen initializer and gains one taking `readHead:` (a
`VaultAuditHeadRead`), `publish:` (returning `Bool`) and `log:`, with `flush()` and `unpublishedCount`; `confirmHeld(_:)` becomes
`confirmHeld(_:expecting:)`; `VaultAuthoring.confirmed` gains `expecting:` and the error `VaultAuthoringError`; the replicator adds
`reconcileDeletions(_:)` and `pendingDeletionIDs`. The public `HydrangeaVaultHostDelegate` keeps its signatures; only the meaning of
`vaultPublishAudit`'s answer is stated (item 11). No wire field or message changes.

Known limit kept, not a lost narrowing: a version whose number is higher (a daemon's v6) that reaches a receiver before an older-
version narrowing (a Mac's v5) supersedes it there (row O9 ignores the v5), because order is version first; the v5 narrowing was
never in force on that receiver. The Mac that authored v5 holds the v6 as a widening, and its next version re-applies the
narrowing everywhere. Closing this needs causal metadata in the record (a version vector), a format change for a later wave.

**V2-Q6 (decided 2026-11-13, owner decision t, V2-D12; strict). Should rotations by a device that is not a Mac apply at once?**
No: a rotation authored by a device that is not a Mac (`memberDaemon`) is held until a Mac confirms it, like a widening, and a
`memberMac` author's rotation applies at once. Rotations applied at once from any member author (table P) and a rotation covers the
username and the TOTP seed, so a compromised member daemon could have switched a web login to an account it controls, and agents
would then work inside that account; item 1 of the 2026-11-13 review keeps the old record on every Mac, which helps recovery, not
prevention. The cost is one confirm per rotation a daemon authors (a rotation made with V4's `hydrangead vault edit` needs it; §3.2 names no `vault set` verb). Option not chosen: (b)
every member author's rotation applies at once, as V2 builds it. Not built in V2: V3 builds the rule in the arrival classifier with
tests (§6, V3 row, which also says what V3 must settle about telling a Mac author from another member); until then the code
applies every member author's rotation at once.

### 6.2 V3 work breakdown (2026-11-13)

**Status 2026-11-14: BUILT, NOT WIRED.** Built in `e93cccff0c` ("vault V3: the fill broker, executors, and a hold on rotations by
non-Macs"; 119 files: 36 source, 30 test, 52 fixture, 1 app file), on `nucleic/tidy-coral-lynx-jkxd`. It is not on `dev`: the owner
squashes this branch. Verified on macOS on that tree: the `hydrangea` package, 6,410 Swift Testing tests and 43 XCTest; the vault
suites five times (`HydrangeaVaultTests` 510, `HydrangeaVaultToolsTests` 33, `HydrangeaVaultExecutorConformanceTests` 25, node fill
21, node trust 6); the app's package builds and `SharedPreferencesRegistryTests` passes 19 of 19. On the tree before the last small
round: the app's full suite, 4,762 and 136 with the one known issue (`nodeOverrideGateBoundsTheWaitAndNamesTheHolder`) and two
load-sensitive tests that failed in the full run and passed alone three times of three (`headlessRunnerReloadsVaultAfterRestartAndMaterializes`
and `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`, the second new on the list); the iOS
scheme builds. Verified on Linux on that tree: 29 modules, 6,558 and 36; the three end-to-end vault suites that compile only there,
five times each (`LinuxVaultFillEndToEndTests` 11, `LinuxVaultRotationHoldEndToEndTests` 3, `LinuxVaultReplicationEndToEndTests` 6);
`HydrangeaNodeTests` 1,447. Two tests outside this change failed in the full Linux run, and again in one of three runs alone on that
container (about 1.7 GB usable): the volume free cache test (known) and `HydrangeaSnapshotRestoreTests.aSuccessfulStreamDoesNotWaitForAnOrphanedGrandchild`
(new on the list). Convergence 553 PASS and 0 DRIFT; protocol-abi 545 of 545 (untouched); purity 186 hits with 8 unclassified,
unchanged.

**What a user can do after V3: nothing that fills.** No production code builds the broker, registers an executor or serves the
tools; the only executor is the fake one, admitted only in tests (the full list of what has no caller is in the "as built" note
after §6.2.1's lists). Live on a node with the vault on: a rotation authored by a member that is not a Mac is held beside the
active record until a Mac confirms it (table P3; the confirm has no production caller before V4 and V7), with rules E and A, the
confirm refusals and the held-copy cap; the capability `canHostVaultExecutors`, advertised with live views forced on; the fill
view answering `listExecutors` with an empty list; and the reduction of vault tool results and call inputs on the sync wire and in
`hydrangead`'s control replies.

The text below, from the paragraph "Status: PLANNED 2026-11-13, nothing built" on, is the frozen plan, written before the code.
Where the code differs, a note marked "As built (`e93cccff0c`)" sits beside the frozen text and states the code's rule; where a
review finding or a decision caused the difference, the note names it. The labels are the ones the code's comments use: F1 to F12
(the first review's findings), R1 and R2 (the second review's must-fixes), C1 and C2 (the re-review's), M1 and the should-fix
points a to h (the review of the correction round). "Owner decision D1", "D2" and "D3" in the code are decisions x, y and z of
§10 (items 43 to 45); its "D4" is supervisor decision V3-D10, and the "owner decision of 2026-11-14 on the device-wide cap" in
`VaultBreaker.swift` is supervisor decision V3-D17 (both in §6.2.11). The owner's decisions of 2026-11-14 are x to aa (§10 items
43 to 46); the supervisor's, which the owner may overturn, are V3-D8 to V3-D22, and what is open is listed, both in §6.2.11.

**Status: PLANNED 2026-11-13, nothing built.** Written against `nucleic/tidy-coral-lynx-jkxd` at `bad5c30439` (V2 landed as
`e06db41aee` with its review rules in `c99d3f38eb`, tenancy T3 as `3cb97fdb10`, the transport hardening as `2d22d543a7`). Code
is named by symbol, never by line. Each part is dispatched as "implement part Pn of the V3 work breakdown"; an implementer
reads §3.4, §3.5, §8 items 2, 4, 6, 7 and 10, decision t, §6.1 (the rules V3 builds on) and this subsection. Implementers do
not build: one worker builds the result on Linux (a scratch container) and on the Mac, and the `hydrangea` package must pass on
both.

**Revised 2026-11-14** after a critic pass against the code at `270997076d` (findings 1 to 13 and the should-fix list, as
decided by the supervisor). The revision is in place; nothing below is a journal of it. **Prerequisite, not V3's: the
tenancy fix K0** (§6.2.3, rule K; tenancy rule T3-21, not committed when this was written; it landed in `04ff42231a` on 2026-11-14, before V3 and before tenancy T4): auto-approve never answers a promotion to kind `mac`
(it declines), and `hydrangead` refuses to start with kind `mac` together with `inboundPairingPolicy: autoApprove`. V3's rule
K, table P3 and table X are written for the tree after K0.

#### 6.2.1 What V3 delivers, and what it does not

V3 is the fill broker and its contract with executors, in the `hydrangea` package only. After V3:
1. A host can serve the three agent tools (`credentials_list`, `credentials_fill`, `credentials_request_operator`) from the SDK's
   tool endpoint. Their results carry no secret, no username and no origin the agent did not already name. Each result carries
   the approved private marker (§3.4, §8 item 6): its JSON object begins `{"private":true,`. The SDK honours the marker on
   every event path that V3 can reach: the sync wire (live events, snapshots, transcript chunks and lane frames, so every
   peer's mirror and every standby lane mirror) and `hydrangead`'s control replies carry the result reduced to its outcome.
   Traces never carried a result's content. The host's own transcript honours it from V4 (`hydrangead`) and V7 (Nucleic);
   §6.2.4, P5, says exactly where.
2. A broker decides each fill in the order of §3.4 (entry, grant, product, workspace and executor, attestation, origin,
   field, limits) and refuses with a stable reason code. A per-use grant raises an approval through the host's approval
   broker, never through auto mode or a remembered decision. Three misfill refusals in ten minutes suspend the session's vault
   access; the breaker also counts per entry and per requesting device, so starting a new session does not reset it.
3. An executor registers with signed keys, attests a target, receives the fields sealed to its own key for that one element,
   and returns a signed receipt. The executor contract (`HydrangeaVaultExecutor`), the attestation and receipt formats, a fake
   executor and the conformance suite's protocol cases are SDK API (§8 item 7, as revised). V0's eleven page cases join the
   suite in V5 and V6, where a real executor and a real page exist.
4. A broker on one device fills through an executor on another over the SDK live view `org.hydrangea.vault.fill`, when the
   broker's node is a client of the executor's host (a `hydrangead` filling into a VM on a Mac, drill D1's shape).
5. TOTP codes are generated by the broker; the seed never leaves it.
6. **Decision t is built:** a rotation authored by a device that is not a confirmed Mac is held on every receiver until a Mac
   confirms it (§6.2.3, table P3). Nothing of a version held for a rotation is filled before that: not its secret, username or
   TOTP, and not its version, label or author either (rule E). A Mac's own new version cannot re-sign a held rotation it was
   not shown (rule A).
7. `credentials_list` never decrypts a secret it does not fill (§3.2 R13 settled, §6.2.3, rule M).
8. A fill goes only into a workspace of the calling session (table B, B4, `workspaceNotAllowed`).

V3 does not deliver, and the wave that does:
- No production host serves the tools or the fill view yet. `hydrangead` wiring, its control verbs and CLI (`vault add`,
  `vault confirm`, `vault executors approve`) are V4; the Nucleic side (`MCPApprovalServer`, `NucleicToolEndpoint`), the Mac UI,
  the per-use approval card, the transcript card and `CommandLabelRedaction` are V7. V3's tools run in tests and in the
  two-node suite only, as V2's authoring did (V2-D4).
- No real executor: the macOS guest executor is V5, the Linux one V6, the host-side browser V9. V3 ships the fake executor.
  The conformance suite's page model and V0's eleven page cases are V5's and V6's (§6.2.8); V3 ships the suite's skeleton and
  its protocol cases.
- No host-side honouring of the private marker: the host's own transcript keeps a vault result until `hydrangead` (V4) and
  Nucleic (V7) reduce it where they file events (§6.2.4, P5).
- *Known limitation until V7:* a phone shows "Allow always" on a per-use fill card, because `ApprovalRequest` does not change
  (§8). The broker treats that answer as a single allow (table B, B9), so the next fill asks again; V7 hides the button.
- The grant-lease renewal transport is V4 (V2-D1). Until it lands a standing grant fills only until the `grantLease.expiresAt`
  its author wrote (default 7 days), then refuses `grantLeaseExpired`.
- The `vault.executors` cast channel is not built in V3 (§6.2.1 choice 3 below); brokers learn executors over the fill view.
- Nothing vault reaches a guest: no guest opens the fill view, holds an entry or receives a fill event (§6.2.1 choice 2).
- No fill from a broker that is the *host* of the executor's device (a Mac filling into a VM on a `hydrangead` that dials it):
  live views open from client to host only. V8's computer-use relay and gateway G7 lending meet this; V3 refuses with
  `executorUnreachable`.
- Restoring a recently-deleted entry, the Mesh Viewer's held list, phone notifications: V7.

*As built (`e93cccff0c`): the list above holds, and nothing is wired.* No production code calls `HydrangeaNode.buildVaultBroker(approvals:operatorHandoff:)`,
`vaultBroker()`, `registerVaultExecutor(_:)`, `setVaultFillHostResolver(_:)`, `VaultHostTools.make(broker:session:)`,
`VaultApprovalAdapter.port(over:emit:now:)`, `VaultReplicator.confirmHeldRotation`, `authoringBase(_:)` or `heldAuthorRemoved(_:)`,
`VaultBroker.resumeSession(_:)`, `resumeEntry(_:)` or `resumeDevice(_:)`, or `VaultExecutorRegistry.admit(_:fingerprint:)`,
`revoke(_:)` or `awaitingAdmission()`. No target links `HydrangeaVaultTools`. The only executor is `VaultFakeExecutor`, admitted
only through the test seam (`allowsFakeExecutor`), and its `init` is `package`, so code outside the package cannot construct it.
With no host resolver set (`setVaultFillHostResolver(_:)`), `hostFor(workspaceID:)` answers only for a local executor bound to
that workspace. After V3 nobody can fill anything. What is live on any node whose vault resolves (`vault: on`): the rotation hold
(table P3), rules E and A, the confirm refusals and the held-copy cap; `canHostVaultExecutors`, advertised with live views forced
on (`canServeLiveViews` is true on every node with the vault on); the fill view, answering `listExecutors` with an empty list;
the reduction of vault tool results, and of the call input of any tool named like one of the three vault tools whoever serves it,
on the sync wire and in `hydrangead`'s control replies; and the `vaultFill` lap in the node's start line. The one visible change
for a user: a rotation authored by a member that is not a Mac stays held beside the active record until a Mac confirms it, and
the confirm has no production caller before V4 and V7.

**Choices this breakdown makes (the supervisor may overturn them):**
1. *The Nucleic-side tools are not V3's.* V3's broker API is `package`. V7 needs a public facade so `NucleicCore` can call the
   broker from `MCPApprovalServer`; that facade is V7's owner question, not V3's.
2. *No guest exception in V3.* §6.1 said V3 opens fill events to guests. No guest can hold an entry until T6 lifts row D4a, and
   no guest can host an executor until gateway G7 (lending), so a guest fill event cannot exist in V3. The guest half of
   `vault.audit` and of the fill view moves to the wave that first creates a guest fill (T6 or G8), with its tests.
3. *`vault.executors` waits for V7.* `hydrangead` has no cast store (V2-D2), so a daemon broker could not read the channel, and
   D1 has a daemon broker. Brokers therefore ask the executor's host for its executors over the fill view (`listExecutors`).
   The channel (approved, §8 item 3) is built when the Mac UI reads it; nothing in V3 needs it.
4. *The broker and the tools are separate modules.* The tools live in a new internal target `HydrangeaVaultTools` (no library
   product), because `HydrangeaToolServer` must not depend on the mesh (its own layering rule) and the tools need both it and
   `HydrangeaVault`, which depends on `HydrangeaMesh`. (Not because of NIO: `HydrangeaVault` already reaches NIO through
   `HydrangeaMesh`, and `HydrangeaToolServer` links `NIOCore` itself.) The conformance suite is a new library product,
   `HydrangeaVaultExecutorConformance` (§8 item 7 names it).
5. *The private marker is a key in the result, not a flag on the tool.* §8 item 6 approves a marker on results that the SDK's
   event path honours. An MCP result's own metadata does not reach the event path (the agent CLI reports the result content it
   saw, not the JSON-RPC envelope), so the marker is the result object's first key, `"private":true`, which the CLI passes on
   inside the text block. No `HostTool`, `AdvertisedTool` or lease field changes, and no new public declaration is needed.

#### 6.2.2 Inventory against the code at `bad5c30439` (rechecked at `270997076d`)

Every place V3 touches (T) or relies on without changing (R), read in the tree at this tip. Paths under `hydrangea/Sources/`.

| File | Symbol | T/R | What V3 does with it |
|---|---|---|---|
| `HydrangeaVault/VaultArrivalPolicy.swift` | `VaultArrivalPolicy.classify`, the table P `switch change` at its end | T | Today `.narrowing, .rotation, .neutral` all `apply` and the author class decides nothing (V2-D8). V3 adds table P3 (§6.2.3): a version that rotates (`diff.rotated`) from an author whose class is not `memberMac` is held, whatever its class C |
| same | `VaultDeviceFacts.authorClass` | R | `memberMac` = member, kind `mac`, scope `.control`. After K0 this is exactly rule K's trusted Mac, so V3 adds no second trust input and V2's audit and log lines keep their meaning |
| same | `VaultArrivalDecision`, `VaultArrivalPolicy.effects` (the `.hold` arm) | T | the decision gains `heldFor` (why it was held); the hold writes it into the parked record. `VaultArrivalInput` does not change |
| `HydrangeaVault/VaultEffectivePolicy.swift` | `VaultEffectivePolicy.effective(active:held:sibling:narrowing:)` | T | **Defect for V3, harmless in V2 (no fills):** when H is newer than A it takes `version`, `clock`, `label`, `history` and `authoredBy`, and with A's kind also `secret`, `username`, `totp` and `lineage`, from H. A held version is therefore already in force for its secret fields, so a daemon's widening that also changes the username would be filled under the new account before any confirm. V3 takes all nine from H only when the caller says H's content may be used (`heldContent`, a required parameter), else all from A (§6.2.3 rule E) |
| `HydrangeaVault/VaultLocalState.swift` | `VaultParkedRecord` | T | gains `heldFor: [String]?` (local state only, never sent; nil reads as `[]`) |
| `HydrangeaVault/VaultReplicator.swift` | `effectiveEntry(_:)` | R, then T | the broker's only read of an entry; V3 passes `heldContent` to `effective` and adds `effectiveMetadata(_:)` and `entryIndex()` for `credentials_list` (rule M) and `authoringBase(_:)` (rule A) |
| same | `confirmHeld(_:expecting:)` | T | today promotes any H byte for byte on any receiver. V3 keeps the signature and decides from the replicator's own `selfFacts`: a receiver that is not a Mac refuses an H held for a rotation (`needsMac`), and a Mac refuses it too (`useAuthoring`: a Mac's confirm must be re-signed, §6.2.3 table L3; owner question V3-Q2) |
| same | `commitAuthored(_:audit:)` | T | refuses a version whose secret, username, TOTP or lineage is a held rotation's and not A's (rule A) |
| same | `receiveOne`, `VaultReplicatorDirectory` | R | unchanged: the author's facts already reach `classify`; no new directory requirement |
| `HydrangeaVault/VaultAuthoring.swift` | `newVersion(of:heldClock:_:)`, `confirmed(active:held:expecting:confirmingDelivery:)` | R (finding) | `newVersion` builds on whatever record it is given, so a Mac's narrowing built on a held rotation would re-sign that rotation as the Mac's. V3 does not change this file; rule A closes it in the replicator |
| `HydrangeaVault/VaultGrantEvaluator.swift` | `VaultGrantEvaluator.evaluate(grant:limits:grantLease:context:)`, `VaultFillContext`, `VaultExecutorIdentity`, `VaultUsageSnapshot`, `VaultRefusalCode` | R | steps 2 to 4 and 8 of the broker's decision; V3 adds no code to it. Its refusal codes are a subset of the broker's (`VaultFillRefusal`, §6.2.4) |
| `HydrangeaVault/VaultBinding.swift` | `VaultOriginMatcher`, `PublicSuffixList` | R | step 6 (`originMismatch`) for the frame and the top origin, and `ssoOrigins` for the top |
| `HydrangeaVault/VaultEntryCodec.swift` | `decodeMetadata(_:)`, `decodeMetadata(wiping:)`, `VaultEntryMetadata` | R | rule M: the list index is built from metadata, never from a decoded secret |
| `HydrangeaVault/VaultEffectivePolicy.swift` | `effectiveLease(_:renewal:)` | R | the broker evaluates the effective lease, so V4's renewals take effect without a V3 change |
| `HydrangeaVault/VaultAudit.swift` | `VaultAuditDraft` (`requesterDeviceID`, `executorHostDeviceID`, `sessionID`), `VaultAuditWriter` | R | fill events go through the same writer and chain as replication events |
| `HydrangeaProtocol/Vault/VaultAuditEvent.swift` | `VaultAuditKind`, `isFillEvent`, `VaultAuditEvent`, `labelDigest(of:entryID:)` | T | new kinds only (static lets on the open raw string, §6.2.6). `VaultAuditEvent` does not change: it decodes by its known coding keys and recomputes its canonical bytes from known fields, so a new top-level field would break the signature on a V2 receiver. The executor and the site ride in the existing `fields` (V3-Q3) |
| `HydrangeaProtocol/Audit/AuditChain.swift` | `AuditChainVerifier.ingest(_:signingPublicKey:)` | R | why the audit stays inside `fields`: an event whose signature fails is rejected and every later event of that chain is held as a gap |
| `HydrangeaProtocol/Sync/DisplayContentBounding.swift` | `AgentEvent.boundedForDisplay(limit:report:)`, `DisplayContentReport` | T | the one place every outbound sync frame (`ConnectionHandler.outboundMessage`) and `hydrangead`'s control replies (`ControlCodec.boundingDisplayContent(of:)`) pass events through. V3 reduces a marked result there (P5) |
| `HydrangeaNode/Trace/HydrangeaNodeTrace+Lease.swift` | the `.toolResult` step | R | a trace records a result's call ID and error flag only, never its content: traces already honour the marker |
| `HydrangeaProtocol/Sync/WireMessages.swift` | `WireCapabilities` | T | `canHostVaultExecutors` (§8 item 2, approved), after `canHoldVaultEntries` in the five places |
| `HydrangeaProtocol/Sync/PeerTypes.swift` | `PeerWireObservation` | T | `lastAdvertisedCanHostVaultExecutors`, written by the welcome observation only (the bit is a host fact) |
| `HydrangeaMesh/PeerClient.swift` | `observation(from:at:)`, the presence/capability table read by `peerAdvertisesVaultEntries` | T | records the bit from `Welcome`; adds `peerHostsVaultExecutors(_:)` |
| `HydrangeaMesh/PeerClient.swift` | `openLiveView(...)` | R | the broker side of the fill view (client to host) |
| `HydrangeaMesh/SyncHostBridge.swift`, `LiveViewMux.swift` | `SyncLiveViewProducer`, `SyncLiveViewRequest`, `LiveViewTerminated` | R | the executor host's producer, as the workspace-lease view does |
| `HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift` | `openSDKLiveView(_:sink:)`, its `switch request.namespace` | T | one `case VaultFillChannel.namespace`. The guest refusal at its top and the control-scope floor (`HydrangeaSDKLiveViews.scopeFloor`) stay and already give V3's rule: a guest is `.forbidden` (T3's `GuestServingPolicy.admitsLiveView` admits no namespace) |
| `HydrangeaNode/Vault/HydrangeaNode+Vault.swift` | `vaultReplicator()`, `vaultFacts(_:)`, `makeVaultReplicator(...)` (where the `VaultLocalStore` and the `VaultAuditWriter` are made) | T | three node accessors frozen for P6: `vaultLocalStore()`, `vaultTrustsMacKind(_:)` (rule K) and `vaultAudit(_:)` (§6.2.4, P2) |
| `HydrangeaNode/HydrangeaNode.swift` | `performStart(detachingServerCommitFollowUp:)` (calls `startVault()`), `stop()` (calls `stopVault()`), the `advertisesCanHoldVaultEntries` neighbourhood | T | one statement each to start and stop the fill service; a stored `advertisesCanHostVaultExecutors` |
| `HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift` | the `capabilities` getter, `replacingNodeCapabilities`, `replacingTransferEnabled` | T | the bit on both branches, after `canHoldVaultEntries` (the V2 lesson: the second branch drops it otherwise) |
| `HydrangeaNode/HydrangeaNodeConfiguration.swift` | `inboundPairingPolicy` | R (finding) | a public node setting any embedder can set, not a `hydrangead` one: `nucleicd` sets `meshAutoApprovePairing = true` (`Nucleicd.swift`), which `AppStore+HydrangeaNode.swift` maps to `.autoApprove`. Its vault is off (`NucleicVaultHostDelegate.forHost` returns nil on a runner) |
| `HydrangeaNode/HydrangeaNodePairing.swift` | `requestInboundPairing(...)`, `requestInboundMacApproval(...)` | R (finding; fixed by K0) | with `.autoApprove` and no requested grants it answers `.member` before it looks at the pairing window, and `requestInboundMacApproval` turns that into `.approved`. So on any auto-approving node an already-paired device that reconnects declaring `mac` is promoted with nobody asked (`ConnectionHandler.helloWelcome`, `promotesKind`, `approveMacPairing`), which breaks tenancy rule T3-15 today. K0 makes the promotion answer `.declined` |
| `HydrangeadCore/Configuration/HydrangeadConfiguration.swift` | `Node.kind` | R (finding; fixed by K0) | an unchecked string: a daemon can declare `mac`, and a Mac that pairs with it pins it as a Mac. With auto-approve such a daemon would answer anything and introduce it to every Mac as a member Mac. K0 refuses that combination at start |
| `HydrangeaMesh/MeshRosterMerge.swift` | `apply(_:into:selfDeviceID:sender:)` rules 7, 9, 11, 12 | R | the basis of rule K: gossip never makes an existing pin a `mac`; a new member, possibly of kind `mac`, is pinned at control only when a member Mac introduces it |
| `HydrangeaMesh/ConnectionHandler.swift` | `helloWelcome`, `promotesKind` | R | a change of a pin's kind to `mac` asks through `approveMacPairing` (T3, finding 3) |
| `HydrangeaToolServer/Tools/HostTool.swift` | `HostTool`, `HostToolResult`, `HostToolRegistry`, `HostToolContext` | R | the vault tools are ordinary `HostTool`s; no field is added (choice 5). `HostToolContext.placement` and `token` feed the session context (table B, B4; handles) |
| `HydrangeaRuntime/Host/ToolEndpoint.swift`, `HydrangeaToolServer/Lease/ToolEndpointLeaseCoding.swift` | `AdvertisedTool`, `ToolEndpointLease`, the lease JSON | R | unchanged; the lease corpus does not change |
| `HydrangeaRuntime/Host/WorkspaceExec.swift` | `WorkspacePlacement` | R (finding) | `.host`, `.container(_)` or `.vm(VMSpec)`: it names only the run's own workspace (`VMSpec.name` for a VM), not the VMs a session drives for computer use, so the session's fillable workspaces come from the host's session resolver (§6.2.4, P3), with the placement's VM as one of them |
| `HydrangeaToolServer/Server/ToolEndpointServer.swift` | `lease(_:callbacks:)`, `callHostTool` | R | serves registered `HostTool`s per lease; the vault tools are registered like any host tool, `approvalGated: false` |
| `HydrangeaToolServer/Approvals/ToolServerApprovals.swift` | `decide(...)` | R, not used | it answers from `cachedDecision` (a remembered allow) before it asks; the broker's B9 never calls it |
| `HydrangeaRuntime/Host/Approvals.swift` | `HydrangeaApprovalBroker.waitForDecision(_:)`, `cachedDecision`, `HydrangeaApprovalPolicy.shouldAutoApprove` | R | per-use approval: the port is `waitForDecision` and nothing else; `cachedDecision` and auto mode are never consulted (B9) |
| `HydrangeaProtocol/Approval.swift` | `ApprovalRequest`, `Risk`, `Decision` (`.allow(updatedInput:)`, `.allowAlways(_)`, `.deny(reason:)`, `.cancelRun`) | R | no new `Risk` case (it would not decode on older phones); no field such as "forbids remembered allow" exists or is added (§8: `ApprovalRequest` does not change) |
| `HydrangeadCore/HydrangeadDaemon.swift` | `ToolEndpointServer(configuration:)`, `HydrangeadApprovalBrokers` | R | where V4 registers the tools; V3 does not edit it |
| `Package.swift` | targets `HydrangeaVault`, `HydrangeaToolServer`, `HydrangeaNode`, `HydrangeadCore`; products | T | two new targets and their test targets; one new library product (§6.2.5, P5) |
| `fixtures/vault-audit/v1/`, `fixtures/vault-entry/v1/` | corpora | T (additions) | new files only (§6.2.4, Corpora). `vault-audit/v1` already holds `fill-event` (kind `fillRequested`, seq 4, with `fill-event.guest-verdicts.json`), written by V2 to pin the format and the guest filter |
| `Tests/HydrangeaProtocolTests/VaultAuditFixtureTests.swift`, `Tests/HydrangeaVaultTests/VaultSignedEntryFixtureTests.swift` | `corpusHasExactlyThePinnedFiles` (pins 34 files, and 19 signed files) | T | each pinned set and count grows by the files V3 adds (P1, P2) |
| `fixtures/tool-endpoint-lease/v1/`, `Tests/HydrangeaToolServerTests/ToolEndpointLeaseGoldenTests.swift` | corpus, `corpusFileSet` | R | unchanged (choice 5) |
| `Sources/NucleicCore/AppStore.swift`, `AppStore+HydrangeaNode.swift` | (app) | not touched | V3 writes no app file |

*As built (`e93cccff0c`): edits beyond the rows above.* (a) One app file: `Sources/NucleicCore/AppStore+SharedPreferences.swift`
(4 lines), where `SharedPreferencesRegistry.localKeys` lists the executor class names `nucleic.macos-guest-ax` and
`nucleic.linux-guest-atspi` as local, because the gate `everyNucleicKeyLiteralIsClassifiedSharedOrLocal` scans the package's
sources for `nucleic.` literals and the two class names are literals in `HydrangeaVault/VaultExecutorRegistry.swift` (lines 48
and 49) and in a comment in `HydrangeaProtocol/Vault/VaultFillMessages.swift`. (b) `HydrangeaMesh/ConnectionHandler.swift` (14
lines): two log lines of the display path (§6.2.4, P5 as built); every part's must-not-touch list named this file. (c)
`HydrangeaNode/Client/HydrangeaClientRuntime.swift` (7 lines): `peerHostsVaultExecutors(_:)` on `HydrangeaPeerClientRuntime`, a
default answering `false` and the live forwarder to `PeerClient`. (d) `HydrangeaNode/HydrangeaNodeStartLaps.swift`: the lap name
`vaultFill`. (e) `HydrangeaNode.swift`: `vaultFillState`, and the calls `startVaultFill()` and `stopVaultFill()`;
`advertisesCanHostVaultExecutors` is not stored, as the inventory row for `HydrangeaNode.swift` says it would be, but
derived, as `advertisesCanHoldVaultEntries && vaultFillState.servesFillView`. (f) Tests beyond the plan's list: `HydrangeaNodeVaultTrustTests`
(rule K's `vaultTrustsMacKind(_:)`), `VaultApprovalAdapterTests` and `VaultToolsTestSupport` (new), and edits to `VaultReplicatorTests`
and `LinuxVaultReplicationEndToEndTests`. (g) `Package.swift`: three dependency additions to existing targets, where the plan
said not to touch them (§6.2.5, P5's note).

**The three V2 review defects, checked at this tip.**
- *`startVault()` awaited a Keychain read on the start path.* Fixed by review item 12: `HydrangeaNode.startVault()` races the
  read against `vaultKeyWait` (3 s) through `firstOf(_:timeout:)`, laps `vault` in the start line, leaves the vault off with
  `vault: off reason sealingKeyPending` and turns it on later (`finishDeferredVaultKey`). Residual, not V3's to fix: the start
  path can still wait up to 3 s. V3 adds no read to the start path (the fill service starts without I/O, §6.2.5 P6).
- *With no working Keychain the sealing key differs on every read.* Fixed in the app: `NucleicVaultHostDelegate.vaultSealingPublicKey()`
  reads the key twice off the main actor and returns nil unless both reads agree, so the vault stays off on such a build.
  V3 needs nothing more; the executor's own keys are generated where the executor runs (P4), not read from the Keychain.
- *The app's audit publish reported success when the cast store threw.* Fixed: `NucleicVaultHostDelegate.publish(auditPayload:on:)`
  calls `AppStore.publishCastReportingOutcome`, which returns false on a missing store, no origin, an oversize payload and a
  thrown publish. (That function was added to `AppStore.swift` by V2's commit `e06db41aee`, so V2 did change that file.)

#### 6.2.3 Rules

**Decision t: how a receiver knows an author is a confirmed Mac.** Nothing in a vault record proves its author's kind:
`authoredBy` names a device and the signature proves that device's key; the kind is whatever the receiver has pinned for it.
Four ways to decide, with what each costs and how each behaves when the only Mac is offline:

| Option | How the receiver decides | Wire and corpus cost | Only Mac offline | Weakness |
|---|---|---|---|---|
| (a) The receiver's own pin | the author's pin on this device is a member (`!isGuest`), kind `mac`, scope `.control` (the class A10 already computes); rule K lists every way such a pin comes to exist and who consented to each | none; tests only | the rotation stays held; fills go on with the old secret (the site refuses it once the password really changed) until a Mac confirms | rests on how pins get kind `mac`. Before K0 an auto-approving node promoted a reconnecting device to `mac` with nobody asked; after K0 the one path without a person at the keyboard is a first pairing with a live code on an auto-approving node (rule K, path 1b) |
| (b) A Mac counter-signature in the record | a new optional entry field `macConfirmation {deviceID, signature}`, signed by a member Mac over the signing payload | a new top-level entry field (older builds treat it as an unknown field: held and not fillable), new `vault-entry/v1` cases | as (a) | the receiver must still decide that the counter-signer is a Mac, which is (a) again; a Mac's confirm already re-signs the version as its own (table L), so (b) only keeps the daemon's name on the record |
| (c) A Mac roster vouched by a member Mac | each Mac signs and gossips the set of device IDs that are Macs; a receiver trusts an author on a roster signed by a Mac it paired with directly | a new signed record type, a channel or credential kind to carry it, a new corpus; about 2 to 3 eng-days | as (a), with the roster cached | the same anchor (a Mac paired directly); more machinery for the auto-approve case only |
| (d) A daemon trusts no author as a Mac | every rotation not authored by Self is held on every `hydrangead` | none | as (a) | a password the user changes on their Mac is held on every daemon until its operator confirms it, which ends unattended use on any password change |

**Recommendation: (a), with rule K.** It needs no wire change and no public SDK change. (b) and (c) add format and machinery
and still rest on the receiver's pin of some Mac. (d) defeats the headless meshes decision 2 exists for.

**K0: the tenancy fix that comes first (tenancy rule T3-21, a supervisor decision under T3-15, 2026-11-14, reported to the owner; it replaces
the earlier owner question V3-Q1).** Verified at `270997076d`: `inboundPairingPolicy` is a public node setting, not one only
`hydrangead` can set (`nucleicd` auto-approves, with its vault off); `hydrangead`'s `node.kind` is an unchecked string and can
be `mac`; and on any auto-approving node `requestInboundPairing` answers `.member` before it looks at the pairing window, so an
already-paired device that reconnects declaring `mac` is promoted with nobody asked (`helloWelcome`, `promotesKind`,
`approveMacPairing`, `requestInboundMacApproval` answers `.approved`). That broke T3-15, vault or not. K0 (landed in `04ff42231a`, 2026-11-14), a tenancy
item outside V3 and before both V3 and T4, makes two changes: (1) auto-approve never answers a promotion to kind `mac`: the
promotion path declines instead (`requestInboundMacApproval` on an auto-approving node returns `.declined` without asking; a
person can still re-pair the device); (2) `hydrangead` refuses to start with kind `mac` together with
`inboundPairingPolicy: autoApprove`. First pairings that present a live pairing code stay automatic on an auto-approving node,
so runner provisioning keeps working. K0 owns its own tests (`AutoApprovePromotionTests.swift` and `HydrangeadKindPolicyTests.swift`); V3's tests assume it (§6.2.7).

**Rule K (after K0; the basis of (a)).** A receiver trusts an author as a Mac exactly when its own pin of that author is a
member (`!isGuest`) of kind `mac` at scope `.control` (`VaultDeviceFacts.authorClass == .memberMac`). Such a pin comes to
exist only in these ways; for each, who consented:
1. *A first pairing on this device.* (a) By the pairing sheet on a Mac (`decideInboundPairing`) or an inbound ask answered
   through `hydrangead`'s control socket: the person who answered consented to the device and saw its declared kind.
   (b) By auto-approve with a live code (`inboundPairingPolicy == .autoApprove`, no requested grants): the operator consented
   by issuing the code; **the kind is the device's own claim**, and nobody looked at it. This is the one path with no person at
   the keyboard. A device that holds a live code can claim `mac` on such a node. After K0 no node that auto-approves is itself
   a `mac` (a daemon refuses the combination; in the app only `nucleicd` sets `meshAutoApprovePairing`, a runner whose vault is
   off), so such a
   claimed `mac` pin lives on a daemon, where it can author rotations the daemon applies, and nowhere else directly.
2. *The joiner pinning the host's declared kind.* `hydrangead pair --code` (or the app's join sheet) pins the host's
   `Welcome.kind`: the person who ran the join chose that host. Since K0, a daemon host never declares `mac` with auto-approve.
3. *A promotion that was asked.* A later hello that changes a pin's kind to `mac` asks through `approveMacPairing`
   (`ConnectionHandler.helloWelcome`, `promotesKind`; T3, finding 3): the person who answered consented. After K0 an
   auto-approving node declines it rather than answering.
4. *An unknown member introduced by a member Mac* (`MeshRosterMerge.apply`, rule 7): the introducing Mac's own pin came from
   this rule, and its user paired the member there; consent is that user's, one hop away.
5. *A hold ended by a member Mac* (rule 9): as 4.

Gossip never makes an existing pin a `mac` (rule 11), and a sender that is not a member Mac changes no pin's kind (rule 12).
So every trusted Mac author traces to a person except through path 1b, where it traces to an operator's code and the device's
own word. That residue is accepted under decision t: the same code would let the device pair as `headless` and author
rotations that a daemon holds; claiming `mac` lets them apply on that daemon only, and a Mac still holds them unless it too
pinned the device as `mac` by one of paths 1a to 5.

**Table P3: outcome (replaces table P of §6.1.3 for the `rotation` row and for any change that rotates).** `rotates` is
`VaultPolicyDiff.rotated` (secret value or field, username, TOTP seed or parameters, or lineage differ from A).
*Trusted Mac* is `authorClass == .memberMac` (rule K); Self is trusted for its own versions on a Mac and on a daemon alike
(own authoring never arrives through the classifier as a foreign record).

| Change (table C) | rotates | Author is a trusted Mac | Otherwise (`memberDaemon`) | `heldFor` written |
|---|---|---|---|---|
| `newEntry` | (n/a) | hold | hold | `newEntry` |
| `widening` | no | hold | hold | `widening` |
| `widening` | yes | hold | hold | `widening` and `rotation` (non-Mac only) |
| `narrowing` | no | apply | apply | |
| `narrowing` | yes | apply | **hold** | `rotation` |
| `rotation` | yes | apply | **hold** | `rotation` |
| `neutral` | no | apply | apply | |
| `withdrawal` | (n/a) | withdraw (O3) | withdraw (O3) | |

Notes.
- A held `narrowing` that rotates still narrows at once: H joins the meet (`VaultEffectivePolicy.effective`), as every held
  version already does. Only its secret fields wait (rule E). So decision t never delays a revocation.
- `withdrawal` and tombstones do not change: a withdrawal removes the secret from this device, and a deletion keeps a Mac copy
  (V2-D6, V2-D10).
- `autoAccept` still decides nothing (V2-D8). The author class now decides one thing, table P3's last column.
- A Mac receiver keeps its recently-deleted copy only when a rotation is *applied* (review item 1), so a held rotation leaves A
  in place and keeps nothing; the copy is made when a confirm applies it.
- Rows S, R, A, O, C, H and T are unchanged. The H rows (H3 to H7) apply to every `hold` above, so a held rotation is
  superseded, dismissed and replaced exactly as a held widening is.
- The product the tests run is 64 cases (V2's was 72): the 6 change rows, plus `narrowing` with a rotation and `widening`
  with a rotation (8), x 2 author classes (`memberMac`, `memberDaemon`) x `autoAccept` on and off x 2 receiver classes that
  classify (Mac, member daemon): 8 x 2 x 2 x 2 = 64. Guests receive nothing (row D4a), so the guest receiver class leaves the
  product. After K0 there is no third author case (a `mac` pin the receiver does not trust).
- *Two daemons rotating at once.* Each daemon's rotation is held on every receiver (P3). They are two held versions of one
  entry: the newer by `VaultOrder` supersedes the older (H3), as two held widenings do, and A stays in force until a Mac
  confirms one. Neither daemon's secret fills anywhere but on its author.
- *A held rotation whose author is later revoked* (supervisor decision, in line with V2-D7): it stays held, and a Mac can
  still confirm it. The held view reports that the author has no pin any more (`VaultReplicator.heldAuthorRemoved(_:)`,
  §6.2.4), and V4's `vault confirm` and V7's sheet show "author removed" before the user confirms.

*As built (`e93cccff0c`), table P3 and the copies it leaves.*
- `VaultArrivalPolicy.classify` writes the table as planned: `newEntry` held `[newEntry]`; `widening` held `[widening, rotation]`
  when it rotates and the author is not a member Mac, else `[widening]`; `narrowing` or `rotation` held `[rotation]` when it
  rotates and the author is not a member Mac, else applied; `neutral` and `withdrawal` hold nothing. The held item (local state,
  never sent) stores `heldFor`, and `heldFromTrustedMac`, which is written only as true, when the author's class was
  `memberMac` at the time it was held (review finding R2, rule E below).
- **The note above, "a held rotation leaves A in place and keeps nothing", does not hold.** A Mac keeps a record H that a write
  removes or replaces as a recently-deleted copy when H's content (secret, username, TOTP or lineage) differs both from A's and
  from the record in force after the write (`keepsDisplacedHeld`). The writes: a newer hold that replaces H (not when H moves to
  the conflict item, which keeps it there), an applied arrival that clears H, `commitAuthored` of a version at least as new as
  H, and `dismissHeld`; a withdrawal keeps H without that test, as in V2. Review finding R1: a daemon's rotation, held on a Mac, was dropped with no copy when the
  user pressed "Disable now" on the Mac, and then the Mac's version applied on the daemon, so the daemon's secret was gone from
  the whole mesh. Supervisor decision V3-D8; it is the intent of V2-D10. `commitAuthored` and an arrival that clears H audit
  `heldSuperseded` (`commitAuthored` not for a confirm's own removal of H).
- **Caps on those copies.** The V2 bounds stand: 30 days, one copy per distinct record, at most 8 per entry, and a full set
  refuses a new copy (`vault: not kept entry <id8> reason deletedFull`). Added: a copy of a held record whose author was not a
  trusted Mac when it was held is held-derived (`VaultParkedRecord.fromHeld`), and an entry keeps at most 2 of those
  (`VaultLocalStore.maxHeldDerivedPerEntry`); a third evicts the oldest held-derived copy. Only held-derived copies are ever
  evicted. A copy that is not held-derived (an active record's, or a trusted Mac's held record, which is kept untagged, as an
  ordinary copy) is never refused because of held-derived copies: with 8 taken, the oldest held-derived copy makes room. A
  held-derived copy never evicts one that is not, and is refused when the slots are full of those. The same bytes arriving later
  untagged clear the tag. The copy is written before any eviction, and an eviction that fails afterwards is counted
  (`DeletedKeep.evictionsFailed`) and logged, not thrown. Review finding C1 (a member daemon's rotations v6 to v14, each held and
  each pushing the previous held record into a copy, filled the 8 slots for 30 days, and the Mac's own rotation of the entry
  then found no room for the owner's previous password); review fix b of the correction round (a trusted Mac's held record is
  not held-derived). Supervisor decision V3-D9. Log lines: `vault: evicted entry <id8> copies <n> reason heldCopyCap` and
  `vault: eviction failed entry <id8> reason heldCopyCap` (§6.2.6).

**Rule E: what the effective entry fills.** `VaultEffectivePolicy.effective(active:held:sibling:narrowing:heldContent:)` takes
`heldContent: Bool` as a required parameter with no default (a call that forgets it does not compile; a default of `true`
would fail open). When H is newer than A and `heldContent` is true, it takes from H what it takes today: `version`, `clock`,
`label`, `history` and `authoredBy`, and, when H has A's `kind`, `secret`, `username`, `totp` and `lineage`. When
`heldContent` is false it takes **all nine from A**, so the secret, the username, the TOTP seed, the version that goes into the
AAD and into the `filled` audit event, the label, and the author all name one record. Every policy field is the meet as
before. The replicator passes `heldContent = !parked.heldFor.contains("rotation")`. So nothing of a version held under decision
t is ever filled or reported as filled, and a Mac's widening that also rotates (whose rotation applies at once under t) fills
with its new secret while its widening waits, as V2 did. A parked record written by V2 has no `heldFor`; it reads as `[]`, so
content from a V2-held H stays as V2 built it (V2 had no fills, so nothing changes for a user). Rule M's label and
`usernameHint` follow this rule.

*As built (`e93cccff0c`), rule E.* `VaultEffectivePolicy.effective(active:held:sibling:narrowing:heldContent:)` is as frozen
(`heldContent` required, no default). The replicator does not pass `!parked.heldFor.contains("rotation")` but
`VaultReplicator.heldLendsContent`: H lends its content when every reason is `newEntry` or `widening` (no reasons at all, as on an
item V2 wrote, passes that test; a reason this build does not know fails it, so it fails closed), **and** either the author was a
trusted Mac when H was held (`heldFromTrustedMac`) or H does not rotate against the A in force now. H rotates against A when
`VaultArrivalPolicy.rotates(A, H)` or when the stored bytes of `secret`, `totp` or `history` differ (`storedValuesDiffer`; the
list index can only compare those as bytes). Review finding R2: `heldFor` is computed once, against the A in force at arrival, so when A changed under a surviving H
(A v5 with S1; a daemon's v7, content equal to A's, held as `[widening]` only on one receiver; a Mac's v6 with S2 applies there),
the old content S1 was filled from H at v7, and a daemon operator's `confirmHeld` passed as a widening and rolled the secret back.
`heldLendsContent` is used by `effectiveEntry`, the list index (`indexSlot`), `authoringBase`, the confirm refusals and rule A's
check in `commitAuthored`, so they cannot disagree. A parked item V2 wrote has no reasons and no marker: it lends only while it
does not rotate against the current A.

**Table L3: local confirm of a held record (extends table L of §6.1.3).** `confirmHeld(_:expecting:)` keeps its V2 signature.
It decides from the replicator's own facts (`selfFacts`, set at construction from this node's identity and configuration),
never from anything the caller passes, so the V4 CLI and the V7 UI cannot claim to be a Mac.

| Receiver (`selfFacts`) | H held for | `confirmHeld` | Audit |
|---|---|---|---|
| Mac | `newEntry` or `widening` only | H becomes A byte for byte, as V2 does (a local confirm; not forwarded) | `confirmed` |
| Mac | includes `rotation` | **refused**, log `vault: not confirmed entry <id8> reason useAuthoring` (L3-2): a Mac's confirm of a rotation must be re-signed, so the caller uses `VaultAuthoring.confirmed` and `commitAuthored` (table L), which applies it here and forwards it as this Mac's version, so its rotation applies on every receiver (P3). A byte-for-byte promotion would leave every other receiver holding it | `refused`, reason `useAuthoring` |
| member `hydrangead` | `newEntry` or `widening` only | as table L: H becomes A byte for byte (V2-D8: the daemon's operator confirms its own copy) | `confirmed` |
| member `hydrangead` | includes `rotation` | **refused**, log `vault: not confirmed entry <id8> reason needsMac` (L3-2); the rotation applies when a Mac's re-signed version arrives | `refused`, reason `needsMac` |
| guest | anything | refused (table L; moot, a guest receives nothing) | `refused` |

Owner decision u (V3-Q2, 2026-11-14) settles the open V2 point (who confirms on a daemon). A Mac's re-signed confirm of a held rotation whose
author has since been removed is allowed (note above table P3's end); it is recorded as the Mac's version.

*As built (`e93cccff0c`), table L3.* `confirmHeld(_:expecting:)` keeps its signature. After its `heldChanged` check (a held
record whose order differs from the one expected is refused, log `vault: not confirmed entry <id8> reason heldChanged`) it
refuses `guest` for a guest, and then, for a record that does not lend its content under rule E as built (`heldLendsContent`,
above), `useAuthoring` on a Mac and `needsMac` on every other device. So the table's "H held for" column is not only the held
reasons: a record held as a widening by an author that was not a trusted Mac, whose content rotates against the current A, is
refused too (review finding R2). **Built, not planned (second review's should-fix): `VaultReplicator.confirmHeldRotation(_:expecting:confirmingDelivery:)`**,
the one call that confirms a held rotation: it needs a member Mac (else `VaultConfirmRefusal.needsMac`, or `.guest`, logged and
audited `refused` as `confirmHeld` does), a held record still at the expected order (`VaultAuthoringError.heldChanged`), and the
replicator's new init parameter `authoring: VaultAuthoring? = nil` (else `.noAuthoring`; nothing held is `.nothingHeld`); it builds
`VaultAuthoring.confirmed` and commits it in one actor turn, so the rule A exception covers only the current H, and it returns
the entry. `VaultConfirmRefusal` is `nothingHeld`, `needsMac`, `guest`, `noAuthoring`. The call has no production caller.

**Rule A: a Mac's new version never launders a held rotation.** `VaultAuthoring.newVersion(of:)` builds on whatever record it is
given, so a Mac that authors a narrowing or a "Disable now" on top of a held daemon rotation would re-sign that rotation as its
own, and every receiver would apply it as a trusted Mac's. Therefore: a Mac's new version takes the secret, username, TOTP and
lineage (and `history`) of the **active** record unless the user confirmed the held one in that same action. The replicator
gives authors their base (`authoringBase(_:)`, §6.2.4: the effective entry under rule E, with `version` raised to the newer of
A and H and H's clock returned for `newVersion`'s `heldClock`), and `commitAuthored` refuses, with
`vault: not committed entry <id8> reason heldContent` (L3-16), any authored version whose secret, username, TOTP or lineage
equals a held-for-rotation H's and differs from A's, unless it came through `VaultAuthoring.confirmed` (the commit's audit kind
is `confirmed`). V7's editor must show the active record's content when it authors (recorded as a V7 requirement); V4's CLI
uses `authoringBase` too.

*As built (`e93cccff0c`), rule A.* `authoringBase(_:)` and `VaultCommitRefusal.heldContent` are as frozen; `commitAuthored` refuses
(log L3-16) when the held record does not lend its content under rule E as built, and the authored version carries, equal to
H's and different from A's, any of: the secret (value and field), the username, the TOTP seed or parameters, the lineage, or
(second review's should-fix) `history`. The exception is a confirmed commit (`kind == .confirmed`, built by
`VaultAuthoring.confirmed`) on a Mac. A commit with `kind == .confirmed` must also carry exactly the current H's content
(secret, username, TOTP, lineage and history), on every device: a confirm of another record (an older H that was replaced, a
copy, anything else passed as confirmed) is refused `heldContent`. `commitAuthored` audits `heldSuperseded` when it removes H
other than by a confirm, and keeps H as a copy as described under table P3 (review finding R1).

**Rule M: what `credentials_list` reads (settles R13).** The broker never decodes a secret to list. The replicator keeps an
in-memory index per entry: the effective entry's metadata, built from `VaultEntryCodec.decodeMetadata(wiping:)` of A, H, the
sibling and the kept narrowing, and dropped for that entry on every write the replicator performs for it (`act`,
`commitAuthored`, `confirmHeld`, `dismissHeld`, deletions, purge). The meet is not recomputed: the index runs
`VaultEffectivePolicy.effective` itself on copies of those records whose secret is blanked (value `""`, field kept) and whose
TOTP seed is cleared, with the same `heldContent` as `effectiveEntry`, and keeps the result's `VaultEntryMetadata`. So the label
and the username behind `usernameHint` follow rule E, and the index cannot drift from the fill path. A cold index costs one
metadata decode per entry, which reads the item but builds no `VaultSecret` from stored bytes, and the input buffer is wiped. A
fill still decodes the whole effective entry, once, and the broker zeroes its copy after sealing. Rejected: a metadata item on
disk next to each entry (a second write per apply that can disagree with A after a crash), and splitting the stored item into
metadata and secret (changes the stored A, which V2 requires to be the received bytes). The in-memory secret exposure of R13 is
reduced to fills.

*As built (`e93cccff0c`), rule M and the list.* The index is as frozen (`effectiveMetadata(_:)`, `entryIndex()`,
`setIndexObserver(_:)`; it runs `effective` on blanked copies with the same `heldContent` as `effectiveEntry`, which is now
`heldLendsContent`). `VaultBroker.list(origin:in:)` differs from the text of §6.2.5 (P3) in what it lists. An entry this product
may not use is left out, not listed with `fillable: false`: left out when the grant's product rule refuses the session's product
(evaluator step 4), or when the grant's devices name none of the hosts the session's workspaces resolve to (step 5's device half,
through the host resolver, contacting no executor; when no workspace resolves, B4 judges it at the fill). An entry refused for
another reason before any executor is involved (suspended, disabled, hard-expired, lease lapsed) is still listed, with
`fillable: false` and the code in `notFillableReason`. `VaultListItem.origins` is empty unless the agent named an origin, and then
it is that origin alone in normal form; with no `origin` an item carries the cleaned label and kind, the username hint, the grant
mode and the handle, and no sites; an `origin` that does not parse matches nothing. Only entries with a binding (or, for the top,
an `ssoOrigins` entry) that matches the named origin are listed when one is named. A held-only, withdrawn or deleted entry is not
listed, and the list writes no audit event. Owner decision y of 2026-11-14 (§10 item 44; "D2" in the code). The label and the kind
are cleaned as decision w says; the username is a hint (`a***@example.com`) unless the entry reveals it (supervisor decision
V3-D10).

**Table B: the broker's decision** (§3.4, in order; the first failure is the outcome; every refusal is audited `fillRefused`
with its code and logged L3-6).

| # | Check | Input | Refusal code |
|---|---|---|---|
| B0 | the vault is on for this host, the tools are enabled (`hydrangea.vault.enabled`), and the session is not suspended | broker state | `vaultDisabled`, `vaultSuspended` |
| B1 | the handle decodes for this session's lease (`VaultHandles.entryID`) and `effectiveEntry` is non-nil | handle, replicator | `entryUnavailable` (also: held-only, withdrawn, deleted, unknown fields, a held rotation does not make it unavailable: A stays fillable) |
| B2 | `VaultGrantEvaluator.evaluate` steps 1 to 3 on the effective entry with `effectiveLease` | grant, limits, lease | `grantDisabled`, `grantHardExpired`, `grantLeaseExpired` |
| B3 | step 4: `grant.products` contains the session's product identity (the lease's `ToolServerIdentity.implementationName` unless the host names another) | product | `productNotAllowed` |
| B4 | first, `target.workspaceID` is in the session's `workspaceIDs` (`VaultSessionContext`, §6.2.4: the workspaces the host leased to this session, including the placement's VM); then the target resolves to one registered, admitted executor (table X) on a reachable host; step 5 of the evaluator (class or ID listed, host in `grant.devices`, tier) | target, session, registry | `workspaceNotAllowed` (a misfill), `executorUnreachable`, `executorNotAllowed` |
| B5 | the attestation verifies under the executor's signing key, names this nonce, arrived at most 2 s after the broker sent the `attest` request (measured on the broker's monotonic clock, from send to receipt; the executor host's clock is never compared with the broker's), and its element is in its app | attestation | `attestationInvalid` |
| B6 | the frame origin and the top origin each satisfy a binding over https (`ssoOrigins` for the top only); an app binding needs the bundle ID and a valid signature with the team ID (macOS) or the allowlisted executable (Linux) | attestation, bindings | `originMismatch`, `originUnattested`, `appUnverified` |
| B7 | the §3.5 field checks as attested: secure field, not a plain field, masked, foreground; the username and TOTP rules of §3.5 for those fields | attestation | `fieldNotSecure`, `fieldUnmasked`, `notVisible` |
| B8 | evaluator steps 6 to 8 with the broker's usage ledger | window, ledger | `outsideWindow`, `rateLimited`, `busy` |
| B9 | per-use grant: an `ApprovalRequest` (tool `credentials_fill`, risk `.network`, title "Fill <label> on <origin> in <workspace>") through the host's approval port. The port is the session's `HydrangeaApprovalBroker.waitForDecision(_:)` and nothing else: never `cachedDecision`, never `ToolServerApprovals.decide`, never a plugin gate, so neither a session's auto mode (`shouldAutoApprove`) nor a remembered rule answers it. `.allow(updatedInput:)` allows and its `updatedInput` is ignored (the fill's target and fields are the broker's, not the card's); `.allowAlways(_)` is a single allow and records nothing, so the next fill asks again; `.deny`, `.cancelRun` (which also cancels the run, as host tools do) and a timeout refuse | approval | `approvalDenied` (outcome `awaitingApproval` is never returned: the call blocks, as `approvalGated` host tools do) |
| B10 | release: seal the requested fields to the executor's sealing key with the AAD of §3.4 (`VaultFillRequest.additionalData`), send `fill`, await the signed receipt | executor | `executorFailed`, `elementChanged`, `watchTripped` (the receipt's outcome) |

*As built (`e93cccff0c`), table B.* The rows run in `VaultBroker.fill` in this order: B0 (vault on; the breaker for the session and
for the requesting device), B1 (the handle and `effectiveEntry`; the breaker for the entry), B2 and B3 (the grant, with
`leaseRenewal`), B4 (the workspace, the host, the executors, `admitted`, the usage ledger's reservation), B5, B6 and B7, B8, B9
(per-use grants only), **the second look** (below), `recheck` (below), B10 `release`. The loop around B9 and `recheck` runs at
most 2 passes: an entry that became per-use while nobody was asked is asked on the second pass. Where a row differs:
- *B0.* The vault switch is `VaultBroker.setEnabled(_:)`, on when the broker is built. Nothing reads the setting
  `hydrangea.vault.enabled`: only a comment names it (open point, §6.2.11). A fill with no approval port refuses a per-use grant
  `approvalDenied`.
- *B1.* Whether the entry has a field the agent named is not asked here: finding F9 (asked at B1 it told the agent whether an entry
  it may not use, one that is disabled or for another product, has a username or a TOTP seed). B1 also answers `vaultSuspended`
  for a suspended entry.
- *B6.* A web page is accepted only from a browser on `VaultBrowserAllowlist` (below), else `appUnverified`; the frozen row did
  not say so. Owner decision Q22 (§10), finding F2.
- *B7.* A named field the entry lacks answers `entryUnavailable` here (F9); then the §3.5 checks.
- *B9.* Three differences. (1) The card's title is `<origin> in <app>: fill "<label>" in <workspace>` (the plan: `Fill <label> on
  <origin> in <workspace>`): the origin and ` in ` only for a page; the app is the attested bundle ID, else the file name of the
  executable, else `an unknown app`; the label has its quotation marks removed and is cleaned like any text an agent reads, and
  reads `a login` when nothing is left; the workspace is cleaned and cut at 128 characters. The request's `input` is
  `{workspaceID, fields}` and its risk `.network`. Finding F12; supervisor decision V3-D13. (2) **`.cancelRun` is a denial and
  does not cancel the run**: the broker holds no handle on the run, so the plan's "which also cancels the run" is not built
  (open point). `.deny`, `.cancelRun` and a timeout (300 s, `VaultBroker.defaultApprovalTimeout`) each count as a denial.
  `.allow`, `.allowAlways` and `updatedInput` are as frozen. (3) Denied cards are capped, in the breaker's 10-minute window
  (600,000 ms, wall clock), at three levels, and a fill that would raise a card past a cap is refused `rateLimited` with no card
  (log `vault: approval not asked entry <id8> session <sess8> after denials`): **per session** 2 denials of the session itself
  (`VaultDenialCounts.perSession`); **per device**, 4 denials across the requesting device's sessions
  (`perDevice`), which stop the cards only of a session that has a denial of its own in the window, so two misbehaving sessions
  cannot stop the cards of the owner's other sessions; and a **ceiling for every session**, 8 denials across the device
  (`deviceCeiling`, twice `perDevice`), which also stops a session with no denial of its own, so an agent that starts a fresh
  session for each request is still bounded. Finding F5; the rule that the device cap stops only a session with a denial of its
  own is supervisor decision V3-D17, and the ceiling was added with it in the review of the correction round.
- *The second look (a step between B9 and the check before sealing), owner decision z of 2026-11-14 ("D3" in the code, §10 item
  45).* When the approval took longer than 10 s (`VaultBroker.secondLookAfterNanoseconds`, measured on the broker's monotonic
  clock from the card raised to the answer), the executor attests the page again with a fresh nonce and the first nonce is
  cancelled (log `vault: second look entry <id8> session <sess8>`); `VaultFillChecks.samePageAndField` compares the two
  attestations, and a page or field that changed refuses `elementChanged` with no further card; the fill is then sealed to the
  second attestation, after `recheck` has run on it (review finding C2: the first version of the second look ran only B6 and B7
  and then sealed from the entry read before the second attestation). That refusal does not count as a misfill (V3-D18). The
  card the person answered closes as usual; the audit shows `fillApproved` then `fillRefused`.
- *B10.* As frozen, with the sealing and the audit as the notes below say.

A refusal that `recheck` or `release` makes counts no misfill (V3-D19).

*As built (`e93cccff0c`), B6's browser allowlist (`VaultBrowserAllowlist.production`; the frozen text has none).* Owner decision Q22
(§10 item 22: fills only into browsers identified by code signature) and the first review's finding F2: the first B6 accepted
any validly signed app as the browser, and V0 had found that the executor's validity check is `SecCodeCheckValidity` with no
requirement, so an ad-hoc signed app passed (not exploitable in V3, which has only the fake executor). Now, for an attestation
with a page, `VaultFillChecks.origin` admits the app only if it is on the list and `signatureValid`, else `appUnverified`. The
entries are those V0 recorded (`docs/spikes/VAULT_V0_RESULTS.md`), with the macOS roots read on a real Mac:
- Safari, as an Apple platform binary (no team ID; bundle ID `com.apple.Safari`), executable
  `/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari`;
- Firefox: bundle ID `org.mozilla.firefox`, team ID `43AQ936H96`;
- Linux, by executable path with no bundle ID (weaker than macOS): `/usr/lib/firefox-esr/firefox-esr` and `/usr/lib/chromium/chromium`.
**Chrome is not on the list**: its team ID has not been read on a real install, and a browser is added by an owner decision, with
a test; Chrome for Testing has no team ID and is refused. `/Applications/Safari.app` is refused (a link to the writable volume,
read on macOS 27.2); what path a real executor reports for Safari is for V5 to confirm. Supervisor decision V3-D21.

What counts as an Apple platform binary (`isApplePlatformBinary`): `signatureValid` (an ad-hoc signature has it too, so it is
required and never enough), no team ID, a bundle ID starting `com.apple.`, and an executable path made only of printable ASCII
(0x20 to 0x7E: case folding of other bytes does not match the volume's, review fix d of the correction round) with no empty, `.`
or `..` component, under one of the roots and outside the excluded subtrees. The roots (`applePlatformRoots`, 13): `/System/Applications/`;
`/System/Library/CoreServices/`, `/System/Library/Frameworks/`, `/System/Library/PrivateFrameworks/`; `/System/Cryptexes/App/`,
`/System/Cryptexes/OS/`; `/System/Volumes/Preboot/Cryptexes/App/`, `/System/Volumes/Preboot/Cryptexes/OS/`; `/usr/bin/`,
`/usr/sbin/`, `/usr/libexec/`, `/bin/` and `/sbin/`. Only the `App` and `OS` cryptexes are roots (review fix e): read on macOS
27.2 (build 26B5101f) on 2026-11-14, `/System/Volumes/Preboot/Cryptexes` and its `Incoming` are mode 0777. The excluded subtrees
(`applePlatformLinkedSubtrees`, 8, compared without regard to case) are links to the writable data volume that look as if they
lie under a root: `/usr/libexec/cups` and `/System/Library/CoreServices/CoreTypes.bundle/Contents/Library` (the two firmlinks
under a root, read from `/usr/share/firmlinks` on that macOS; the second was missed until the review of the correction round,
finding M1), and, as a backstop, `/System/Library/Caches`, `Assets`, `AssetsV2`, `Speech`, `PreinstalledAssets` and
`PreinstalledAssetsV2`. The list is read again (`cat /usr/share/firmlinks`) and compared for each macOS version supported. The
re-review's should-fix narrowed the first roots, which took `/System/Library/` and `/usr/libexec/` whole.

`workspaceNotAllowed`, codes B6 and B7 and the receipt outcomes `elementChanged` and `watchTripped` are the misfill classes. The
breaker counts misfills in a 10-minute window under three keys, and the first to reach its limit trips: **the session** (3:
the session is `vaultSuspended` until a host calls `resumeSession`), **the entry** (3, across sessions: that entry refuses
`vaultSuspended` on this broker until `resumeEntry`), and **the requesting device** (6, across sessions and entries: every
fill this broker would make for that device refuses until `resumeDevice`; in V3 the requester is always the broker's own
device, so this suspends the broker's fills). An agent that can start sessions therefore does not get a fresh breaker with
each one. The counts live in memory; a restart of the host clears them (V4 decides whether `hydrangead` keeps them). Each
trip is audited `breakerTripped` with the key in `fields` (`key:session`, `key:entry` or `key:device`) and logged L3-8.
Resumes are V4's and V7's callers.

*As built (`e93cccff0c`), the breaker.* The limits are as frozen: `VaultBreaker.sessionLimit` 3, `entryLimit` 3, `deviceLimit` 6,
in `windowMilliseconds` 600,000 (wall clock). Two rules differ, both by owner decision x of 2026-11-14 ("D1" in the code, §10
item 43), which answered the question of whether any agent can switch off a login, or every fill on the device, for every
session (the first review's owner question OQ1; before it, 3 calls to a workspace outside the session suspended that entry for
all sessions and 6 across two sessions suspended all fills on the device, and nothing expired):
- `workspaceNotAllowed` counts under the session key only (`VaultBreaker.countsAcrossSessions`); the misfills that count under
  all three keys are `originMismatch`, `originUnattested`, `appUnverified`, `fieldNotSecure`, `fieldUnmasked`, `notVisible`,
  `elementChanged` and `watchTripped`.
- A suspension by the entry key or the device key lifts by itself 1,800,000 ms (30 minutes) after it tripped
  (`tripExpiryMilliseconds`; `VaultBroker.expireSuspensions()` runs before every read of a suspension), logged `vault: breaker
  resumed <key> <id8> expired` and audited `breakerResumed` with the reason `expired`. A session's suspension never expires: it
  needs a host's `resumeSession`. The expiry is measured on the broker's monotonic clock (a wall clock set back does not lengthen
  it, one set forward does not lift it early; the monotonic source pauses while a Mac sleeps, so the 30 minutes do not run
  then: open point). The counts' window stays on the wall clock.
`recordMisfill` takes no default for `atNanoseconds` (review fix h of the correction round: a trip stamped 0 would expire at
once).

A refusal before B4 releases nothing and contacts no executor. A nonce is 16 random bytes, used once, and forgotten after 30 s;
a second attestation or fill with a used nonce is `attestationInvalid`. The usage ledger counts a fill at release (B10), so a
refused fill uses no quota; `inFlight` is held from B4 to the receipt.

**The check directly before sealing.** After B9 (and after B5 to B8 when there is no approval) the broker reads
`effectiveEntry` again and re-runs **B1 to B4 and B6 to B8** on the re-read entry, against the same attestation (no new attest
round). So a "Disable now", a deletion, a binding removed, or a narrowed `grant.devices`, `grant.executors` or `minTier` that
arrived while the fill waited for an approval or an attestation refuses the fill with that check's code, and the version
sealed is the one checked (its `version` is in the AAD). B5 is not re-run: the attestation's age is judged when it arrives,
and the executor re-attests itself before it sets (§3.4 step 4).

*As built (`e93cccff0c`), the check before sealing and the release.*
- `VaultBroker.recheck` is the only producer of the private `Checked` value, and `release` accepts nothing else. In order, it
  expires suspensions; refuses if the session has ended (F3); B0; reads `entryIndex()` and decodes the handle; reads
  `effectiveEntry`; awaits `leaseRenewal`; B2 and B3; B4's workspace check and `admitted` (which awaits `hostFacts`, `macTrust`
  and `registry.admits`); checks the session end again; B6, B7, B8; and **last reads `effectiveEntry` again, which must equal the
  entry read before** (the whole `VaultEntry` value), else `entryUnavailable`. That last read is the last suspension before
  `Checked` is built (review fix a of the correction round: the entry used to be read and then two waits followed). So the
  check runs B0 to B4 and B6 to B8 plus the session-end check (the frozen list was B1 to B4 and B6 to B8), on the attestation
  that is sealed to, which is the second one after a second look (finding C2).
- **No refusal of `recheck` or `release` counts as a misfill**, and a changed entry answers `entryUnavailable` (finding F10: what
  changed is the owner's, the host's or, after a slow approval, the page's, not the model's). Supervisor decision V3-D19.
- `release` re-checks the session end and B0 synchronously, with no suspension before the send; then builds the payload (the
  TOTP code is generated here), the associated data, seals, zeroes the plaintext, calls `ledger.recordRelease` (fills are counted
  at release, in memory, over the hour and day windows), sends, and checks the receipt: the signature under the executor's key,
  the executor ID, the nonce, an outcome of `filled` or one of `VaultBroker.receiptRefusals`, and that the fields filled are a
  non-empty subset of the fields requested.
- *Session end (finding F3).* `endSession(_:)` records an end only for a session with a fill in flight; a fill remembers the
  count it began under, and `recheck` and `release` refuse `entryUnavailable` when it has moved. A fill that starts after
  `endSession` proceeds: whether a released lease reaches the broker is the host's to decide (open point, V4).
- *The audit after the send (finding F1).* Once `transport.send(.fill)` has been called, every outcome is written at once
  through `audit`, never limited and never folded into a summary, and a refusal carries `stage:released` in its `fields`; a send
  that returned nothing is audited the same way and logged `possibly released`. When the write returns no seq (the writer
  failed or the task was cancelled) one line says so (`vault: audit not written ...`, §6.2.6). Before the send, `fillRefused`,
  `fillRequested` and `fillDenied` are limited per session and per requesting device, and a refusal before the entry is known
  (B0, an unknown handle) has an allowance of its own, so made-up handles never use the slots a real refusal needs;
  `fillApprovalRequested` is never limited, because its card was raised (§6.2.6).

**Handles.** `handle = "vh1_" + base32(HMAC-SHA256(leaseKey, entryID lowercase))[0..<26]`, where
`leaseKey = HMAC-SHA256(brokerSecret, "hydrangea-vault-lease-v1|" + lease token)`. `brokerSecret` is 32 random bytes the broker
makes at construction and never stores. The key is derived from the lease's bearer token (`HostToolContext.token`) at each
call, so no part needs a hook at lease or release (`ToolEndpointServer` is not touched): a handle from another lease decodes
to nothing, a handle from a released lease names a token no call can present again, and a restarted broker invalidates every
handle. All three answer `entryUnavailable`.

**Operator handoff.** `credentials_request_operator` runs B0, B1 (when a handle is given) and B4's workspace check, then calls the
host's operator port with a prompt the broker writes: "Log in to <label> on <origin>" from the effective entry, followed by the
agent's `reason`. The `reason` is the agent's free text and is shown to a person, so it is cut to 160 UTF-8 bytes on a
character boundary, stripped of control characters, of the bidirectional and zero-width format characters, and of `<`, `>`,
`` ` ``, `[`, `]` and `|`, with runs of whitespace folded to one space; an empty result is left out. It never reaches a log
line or an audit event (`fillHandedToOperator` carries no reason).

*As built (`e93cccff0c`), the handles and the operator handoff.* Handles are as frozen: `vh1_` and 26 base32 characters of
HMAC-SHA256(`leaseKey`, lowercase entry ID), scoped to one lease token and one broker instance. The operator prompt is `Log in`,
then ` to <label>` and ` on <origin>` (the first binding's origin) when the entry is known, then `"\nReason given by the agent: "`
and the cleaned reason (the frozen text said only "followed by the agent's `reason`"); the reason's cleaning is as frozen. With no
operator port the call refuses `executorUnreachable`.

**Table X: executor admission** (who may receive sealed fields).

| # | Executor | Admitted when | Otherwise |
|---|---|---|---|
| X1 | any | its `VaultExecutorRecord` verifies under the pinned signing key of `hostDeviceID`, and `hostDeviceID` is Self or a member (`!isGuest`) | `executorNotAllowed`, log `vault: executor <id8> refused reason unsigned` |
| X2 | class `nucleic.macos-guest-ax` or `nucleic.linux-guest-atspi` | its host is Self on a Mac, or a trusted Mac under rule K | X4 |
| X3 | class `hydrangea.fake` (the conformance fake) | only in a broker built with `allowsFakeExecutor` (tests and the two-node suite); never in production | `executorNotAllowed` |
| X4 | any other class or host | its executor ID is in this broker's admitted list (`VaultLocalStateKey.executor(_:)`, written by V4's `vault executors approve` and V7's admission sheet after a fingerprint check) | `executorNotAllowed`, listed as awaiting admission |
| X5 | revoked (`VaultLocalStateKey.executorRevoked(_:)`) | never, whatever X2 to X4 say | `executorNotAllowed` |

*As built (`e93cccff0c`), table X.* X1 to X5 are `VaultExecutorRegistry.admits(...)`, which has a second overload taking `grant:`,
and `grantAllows(_:grant:)` (step 5's class-or-ID half); `admit(_:fingerprint:)` and `revoke(_:)` are as frozen and have no caller.
The registry also has `replace(_:)`, `awaitingAdmission()`, an init parameter `log:` and the error `VaultExecutorRegistryError`.
The class names are `VaultExecutorRegistry.macOSGuestClass` and `linuxGuestClass`, which put `nucleic.` literals in the package
(§6.2.2 as-built note, the app file). The registration line (L3-10) prints the executor's class as the local executor gave it,
without cleaning (open point). The audit events `executorAdmitted` and `executorRevoked` are declared and **never written**: the
registry has no audit port, and admission has no caller before V5 (open point). Executor IDs are checked as lowercase UUIDs on the
wire (supervisor decision V3-D16). A `listExecutors` answer holds at most 64 records, fewer when they do not fit one message
(16,384 bytes): a partial list, never `tooLarge` (second review's should-fix). Tier is read from the record only, not from the
registration plus the workspace's state at decision time (§3.6; first review's F7; open point, V5).

**Table V: the fill view `org.hydrangea.vault.fill`** (served by the executor's host; opened by a broker that is its client).

| # | Opener | Result |
|---|---|---|
| V1 | a guest pin | `.forbidden` (the existing guest refusal in `openSDKLiveView`; no change) |
| V2 | below control scope | `.forbidden` (the existing SDK floor) |
| V3 | a member at control scope, and this node advertises `canHostVaultExecutors` | served |
| V4 | this node does not host executors | `.unsupported` |

§8 item 4 also admits a guest holding `credentials.receive`; V3 does not, by choice 2 (§6.2.1).

*As built (`e93cccff0c`), table V: the fill view's host* (`HydrangeaNode+VaultFill.swift`). Admission is checked on every message,
not only when the view opens, and row V3 has one more condition. The view is served when the opener has a committed pin that is
not a guest, its scope is at or above the floor, **the opener advertises `canHoldVaultEntries`** (the added condition; any failure so far is `.forbidden`), and this
node advertises `canHostVaultExecutors` (else `.unsupported`); a message that fails admission ends the view. **At most 4 views are open per device** (`HydrangeaVaultFillLimits.maximumViewsPerDevice`; a fifth is
answered `.tooManyViews`). Supervisor decision V3-D22. Other limits: `listExecutors` answers at most 64 records, cut to fit one
message; the broker's side times out a list at 5 s, an attest at 5 s (longer than B5's 2 s, so a late answer arrives and is
refused rather than lost) and a fill at 30 s, and closes an idle view after 60 s; a host remembers at most 128 started nonces
per opener, and `cancel` is honoured only for a nonce the same opener started. The host logs each `attest` and `fill` with the
opener's id prefix (finding F6) and at most 20 lines per 60 s per opener (§6.2.6, L3-18 to L3-20); the executor ID is printed
only when its first 8 characters are hexadecimal, else `-`, and the workspace only when an executor registered on this host is
bound to exactly that workspace, else `-` (the opener supplies it). `canHostVaultExecutors` is `advertisesCanHoldVaultEntries &&
servesFillView`, forces the live-views capability on (`canServeLiveViews` for every node with the vault on), is read from the
`Welcome` only (`PeerClient.observation(from:)`, `peerHostsVaultExecutors(_:)`), and is not on `WireClientCapabilities`.

#### 6.2.4 Frozen interfaces between parts

Parts are written in parallel against these declarations. Access is `package` unless marked `public`; every `public` one below
falls under an approved §8 item, named beside it. Every type is `Sendable`; value types are structs or enums. The surface
needing a new owner answer is listed after the code, in "Beyond §8".

**P1: wire types (`HydrangeaProtocol`).**

```swift
// HydrangeaProtocol/Sync/WireMessages.swift, WireCapabilities (§8 item 2), after `canHoldVaultEntries` in the five places:
//   public let canHostVaultExecutors: Bool; init parameter `canHostVaultExecutors: Bool = false` last; CodingKey;
//   decodeIfPresent(...) ?? false; encoded only when true. Not on WireClientCapabilities: the bit is a host fact (table V).
// HydrangeaProtocol/Sync/PeerTypes.swift, PeerWireObservation (§8 item 2):
//   public var lastAdvertisedCanHostVaultExecutors: Bool?   // last init parameter, default nil; written from Welcome only

// HydrangeaProtocol/Vault/VaultFillMessages.swift (new; §8 items 4 and 7). CBOR, `CBOREncoder(wireDialect: .v1)`, nil fields
// left out; each signed type signs `domain + canonicalBytes()` (all fields but `signature`) with Ed25519. Every number in a
// signed or stored type is an integer (no Double or Float anywhere in this file), so canonical bytes never depend on a float
// encoding. Every type's Codable is written by hand with fixed string keys equal to the property names; none relies on
// synthesised coding, and no enum with associated values is synthesised (see VaultFillInput and VaultFillOutput).
public enum VaultFillChannel {
    public static let namespace = "org.hydrangea.vault.fill"
    public static let version = 1
    public static let maximumMessageBytes = 16_384
}
public struct VaultFillMode: RawRepresentable, Sendable, Codable, Hashable {   // open string
    public let rawValue: String
    public init(rawValue: String)
    // One `public static let <name> = VaultFillMode(rawValue: "<name>")` each for: axSet, typePid, typeUinput, dom.
}
public struct VaultExecutorRecord: Sendable, Codable, Equatable {
    public static let signingDomain = Data("hydrangea-vault-executor-v1".utf8) + Data([0])
    public var executorID: String          // lowercase UUID
    public var executorClass: String       // e.g. "nucleic.macos-guest-ax", "hydrangea.fake"
    public var tier: String                // "A" | "B" | "C" (VaultGrant.Tier raw value)
    public var signingKey: Data            // Ed25519, 32 bytes, generated where the executor runs
    public var sealingKey: Data            // X25519, 32 bytes
    public var hostDeviceID: String
    public var workspaceID: String?
    public var version: UInt64
    public var signature: Data             // by the HOST device's identity key; empty until signed
    public init(...)                       // memberwise, signature defaulting to empty
    public func canonicalBytes() throws -> Data
    public func signed(with sign: (Data) throws -> Data) throws -> VaultExecutorRecord
    public func verify(hostSigningPublicKey: Data) -> Bool
    /// Hex SHA-256 of `signingKey` + `sealingKey`, first 16 bytes: what an admission sheet compares.
    public var fingerprint: String { get }
}
public struct VaultAttestRequest: Sendable, Codable, Equatable {
    public var executorID: String
    public var nonce: Data                 // 16 bytes
    public var target: VaultFillTarget
}
public struct VaultFillTarget: Sendable, Codable, Equatable {
    public var workspaceID: String
    public var ref: String?                // an executor-side element ref from the agent's dump; nil = the focused element
}
public struct VaultAttestation: Sendable, Codable, Equatable {
    public static let signingDomain = Data("hydrangea-vault-attestation-v1".utf8) + Data([0])
    public struct App: Sendable, Codable, Equatable {
        public var bundleID: String?; public var executable: String?; public var teamID: String?
        public var signatureValid: Bool; public var pid: Int32; public var frontmost: Bool
    }
    public struct Page: Sendable, Codable, Equatable {
        public var topOrigin: String; public var frameOrigin: String; public var secureContext: Bool
        public var originKey: String?      // Linux: "DocURL" or "URI" (§3.5)
    }
    public struct Element: Sendable, Codable, Equatable {
        public var role: String; public var subrole: String?; public var inputType: String?
        public var autocomplete: String?; public var masked: Bool; public var valueReadable: Bool
        public var length: UInt32; public var focused: Bool; public var enabled: Bool
        public var hitTestVisible: Bool; public var windowMain: Bool?; public var windowMinimized: Bool?
        public var frame: [Int32]          // x, y, w, h in whole points, rounded toward zero; exactly 4 values
        public var windowID: UInt32?
    }
    public var executorID: String
    public var deviceID: String
    public var workspaceID: String
    public var nonce: Data
    public var atMilliseconds: UInt64
    public var app: App
    public var page: Page?
    public var element: Element
    public var fillMode: VaultFillMode
    public var elementFingerprint: Data    // 32 bytes, executor-defined (pid, URL chain, DOM id, frame, window, AX hash)
    public var signature: Data
    public func canonicalBytes() throws -> Data
    public func digest() throws -> Data    // SHA-256 of canonicalBytes(); the AAD's <attestationDigest>
    public func signed(with sign: (Data) throws -> Data) throws -> VaultAttestation
    public func verify(executorSigningKey: Data) -> Bool
}
public struct VaultFillField: RawRepresentable, Sendable, Codable, Hashable {   // open string
    public let rawValue: String
    public init(rawValue: String)
    // One `public static let <name> = VaultFillField(rawValue: "<name>")` each for: username, password, totp.
}
public struct VaultFillRequest: Sendable, Codable, Equatable {
    public static func additionalData(nonce: Data, attestationDigest: Data, entryID: UUID, version: UInt64) -> Data
        // "hydrangea-vault-fill-v1|" + hex(nonce) + "|" + hex(digest) + "|" + lowercase id + "|" + decimal version
    public var executorID: String
    public var nonce: Data
    public var attestationDigest: Data
    public var entryID: String
    public var entryVersion: UInt64
    public var fields: [VaultFillField]
    public var box: SealedCredentialBox    // plaintext: VaultFillPayload's canonical bytes, sealed to the executor
    public var submit: Bool
}
public struct VaultFillPayload: Sendable, Codable, Equatable, CustomStringConvertible {
    public var username: String?; public var password: String?; public var totpCode: String?
    public var description: String { get } // "VaultFillPayload(redacted)", like VaultSecret
}
public struct VaultFillReceipt: Sendable, Codable, Equatable {
    public static let signingDomain = Data("hydrangea-vault-receipt-v1".utf8) + Data([0])
    public var executorID: String
    public var nonce: Data
    public var outcome: String             // "filled" or a refusal code of table B (B7, B10)
    public var filled: [VaultFillField]
    public var checks: [String]            // the §3.5 checks passed, in order
    public var fillMode: VaultFillMode
    public var watch: String?              // "running" | "navigated" | "capped" | "tripped"
    public var atMilliseconds: UInt64
    public var signature: Data
    public func canonicalBytes() throws -> Data
    public func signed(with sign: (Data) throws -> Data) throws -> VaultFillReceipt
    public func verify(executorSigningKey: Data) -> Bool
}

// HydrangeaProtocol/Vault/VaultFillAuditFields.swift (new; package). The one spelling of what a fill event carries in
// VaultAuditEvent.fields (V3-Q3), so writers, readers and the corpus agree. Each value is at most 128 UTF-8 bytes.
package enum VaultFillAuditFields {
    /// "executor:" + the executor ID, lowercase.
    package static func executor(_ executorID: String) -> String
    /// "site:" + lowercase hex of SHA-256("hydrangea-vault-site-v1" + 0x00 + entry ID lowercase + 0x00 + origin), where origin
    /// is the attested top origin in `VaultOriginMatcher`'s normal form. Salted with the entry ID, as `labelDigest` is.
    package static func site(origin: String, entryID: UUID) -> String
    /// "field:" + a VaultFillField raw value.
    package static func filled(_ field: VaultFillField) -> String
    /// "key:" + "session" | "entry" | "device" (breaker events).
    package static func breakerKey(_ key: String) -> String
    /// The executor ID, the site digest and the filled fields read back from an event's `fields`; values with other prefixes
    /// (V2's changed-field names) are ignored.
    package static func parse(_ fields: [String]?) -> (executorID: String?, siteDigest: String?, filled: [VaultFillField])
}
public enum VaultFillInput: Sendable, Codable, Equatable {        // broker -> executor host, on the view
    case listExecutors(workspaceID: String?)
    case attest(VaultAttestRequest)
    case fill(VaultFillRequest)
    case cancel(executorID: String, nonce: Data)
}
public enum VaultFillOutput: Sendable, Codable, Equatable {       // executor host -> broker
    case executors([VaultExecutorRecord])
    case attestation(VaultAttestation)
    case receipt(VaultFillReceipt)
    case refused(nonce: Data?, reason: String)
}
// The CBOR shape of VaultFillInput and VaultFillOutput, hand-written (pinned by `input-<case>` and `output-<case>` in the
// corpus): one map with a text key "type" and, per case, exactly these keys; nil keys are left out; any other key is ignored.
//   VaultFillInput:  {"type": "listExecutors", "workspaceID"?: text}
//                    {"type": "attest", "request": VaultAttestRequest map}
//                    {"type": "fill", "request": VaultFillRequest map}
//                    {"type": "cancel", "executorID": text, "nonce": bytes}
//   VaultFillOutput: {"type": "executors", "records": [VaultExecutorRecord map]}   (at most 64)
//                    {"type": "attestation", "attestation": VaultAttestation map}
//                    {"type": "receipt", "receipt": VaultFillReceipt map}
//                    {"type": "refused", "nonce"?: bytes, "reason": text}
// An unknown "type" fails to decode; the view answers it with `refused` reason "unsupported" and does not close.
```

*As built (`e93cccff0c`), P1.* Every type is as declared above, with these differences:
- **The associated data binds `fields` and `submit`** (supervisor decision V3-D14, from the first review's finding F6; the plan's
  AAD bound neither, and the request is unsigned, so a host that relayed it could flip `submit`, or add, remove or swap a field,
  and the executor would still open the box). The signature is `VaultFillRequest.additionalData(nonce:attestationDigest:entryID:version:fields:submit:)`
  and the string is `hydrangea-vault-fill-v1|<hex nonce>|<hex digest>|<lowercase entry id>|<decimal version>|<fields>|<1 or 0>`,
  where `<fields>` is the requested fields' raw values sorted by UTF-8 bytes, duplicates removed, each written
  `<byte count>:<value>` and joined by `,` (an empty set is empty text). The order of `fields` carries no meaning. The sealing side
  passes the request it sends and the opening side the request it received. The corpus `vault-fill/v1` was regenerated once
  for it, before the commit. This is a change to the shape of a public declaration of §8 item 7 that the owner has not seen (§8).
- `VaultFillPayload` is also `CustomReflectable`, with an empty mirror (the plan listed `CustomStringConvertible` only). Public;
  not yet seen by the owner (§8).
- Caps (`VaultFillLimits`, package): message 16,384 bytes (`VaultFillChannel.maximumMessageBytes`); a string 1 to 256 UTF-8
  bytes; 64 executor records per `executors` output; 8 fields; 32 receipt `checks`; nonce 16 bytes; a key 32 and a digest 32
  bytes; a signature 64 bytes; canonical bytes of a signed type 8,192; a payload value 4,096 bytes; a ciphertext 28 to 12,800
  bytes; message nesting depth 8.
- **Executor IDs are checked as lowercase UUIDs** in `VaultExecutorRecord`, `VaultAttestRequest`, `VaultAttestation`,
  `VaultFillRequest` (whose `entryID` is checked the same way), `VaultFillReceipt` and `cancel` (the plan said so in a comment on
  `VaultExecutorRecord` only). Supervisor decision V3-D16.
- `VaultFillAuditFields` spells `executor:`, `site:` (SHA-256 of `hydrangea-vault-site-v1`, 0x00, the lowercase entry ID, 0x00,
  the origin), `field:` and `key:` as planned, and adds `stage:released` (`VaultFillAuditFields.released`). The rate-limit
  summary's values `suppressed=<n>`, `fillRefused=<n>`, `fillRequested=<n>` and `fillDenied=<n>` are written by the broker and
  `VaultFillAuditFields.parse` ignores them. Each value is clipped to 128 bytes.
- `canHostVaultExecutors` is as frozen. `VaultAuditKind` gains 11 values, listed in §6.2.6's note.
- The fill-view messages are CBOR with hand-written coding as frozen; `fixtures/vault-fill/v1` has 35 files (§6.2.4's corpora
  note).

**P2: decision t and rules E, L3, M (`HydrangeaVault`, existing files).**

```swift
// VaultArrivalPolicy.swift (VaultArrivalInput does not change: after K0, `authorClass == .memberMac` is rule K)
package enum VaultHeldReason: String, Sendable, Codable, CaseIterable { case newEntry, widening, rotation }
// VaultArrivalDecision gains `package var heldFor: [VaultHeldReason]` (default []), set only for `.hold`.
// VaultParkedRecord (VaultLocalState.swift) gains `package var heldFor: [String]?` (last init parameter, default nil).
// VaultEffectivePolicy.effective becomes effective(active:held:sibling:narrowing:heldContent:) with `heldContent: Bool`
// REQUIRED (no default; rule E). Every existing call, in VaultReplicator and in VaultEffectivePolicyTests, passes it.

// VaultReplicator.swift (the directory protocol does not change)
extension VaultReplicator {
    // confirmHeld(_:expecting:) keeps its signature; table L3 is decided from `selfFacts`.
    /// Rule M. nil when `effectiveEntry(id)` would be nil.
    package func effectiveMetadata(_ id: UUID) -> VaultEntryMetadata?
    /// Rule M: every entry with an effective record, metadata only, cached.
    package func entryIndex() -> [VaultEntryMetadata]
    /// Every change to an entry's index (apply, hold, confirm, dismiss, delete, withdraw) is reported here, for the broker.
    package func setIndexObserver(_ observer: (@Sendable (UUID) -> Void)?)
    /// Rule A: what this device's next version of `id` is built on (the effective entry under rule E, `version` the newer of A
    /// and H), and H's clock for `VaultAuthoring.newVersion(of:heldClock:_:)`. nil when there is no active record.
    package func authoringBase(_ id: UUID) -> (base: VaultEntry, heldClock: VaultEntryClock?)?
    /// Whether the held record's author has no pin any more (`directory.facts(for:) == nil`); nil when nothing is held.
    package func heldAuthorRemoved(_ id: UUID) async -> Bool?
    // commitAuthored(_:audit:) gains the rule A refusal: it throws VaultCommitRefusal.heldContent.
}
package enum VaultCommitRefusal: Error, Sendable, Equatable { case heldContent }   // new, in VaultReplicator.swift

// HydrangeaNode/Vault/HydrangeaNode+Vault.swift: three node accessors P6 uses (P6 must not edit this file)
extension HydrangeaNode {
    /// The VaultLocalStore the replicator was built on (the one made in `makeVaultReplicator`); nil while the vault is off.
    package func vaultLocalStore() async -> VaultLocalStore?
    /// Rule K, the single implementation: the pin of `deviceID` is a member of kind `mac` at `.control`. Self is true on a Mac.
    package func vaultTrustsMacKind(_ deviceID: String) async -> Bool
    /// Appends `draft` through the node's VaultAuditWriter (the replicator's chain); the event's seq, or nil when not written.
    package func vaultAudit(_ draft: VaultAuditDraft) async -> UInt64?
}
```

`VaultEntryMetadata` (V1, public) carries every field the list and table B read before release (checked at this tip: `label`,
`kind`, `username`, `revealUsername`, `hasTOTP`, `bindings`, `ssoOrigins`, `delivery`, `grant`, `limits`, `grantLease`,
`authoredBy`, with `id`, `version`, `clock` and `lineage`). It has no flag for unknown top-level fields, so the index records,
beside each metadata value, whether any record in the meet carries one, and leaves such an entry out exactly as `effectiveEntry`
does (choice 15). A `package` extension builds a `VaultEntry` from a `VaultEntryMetadata` with a blank secret and no TOTP seed,
so the index runs `effective` itself (rule M); no V1 type changes.

*As built (`e93cccff0c`), P2.* The declarations above are as frozen (`effectiveMetadata(_:)`, `entryIndex()`,
`setIndexObserver(_:)`, `authoringBase(_:)`, `heldAuthorRemoved(_:)`, `VaultCommitRefusal.heldContent`, and the node's
`vaultLocalStore()`, `vaultTrustsMacKind(_:)` and `vaultAudit(_:)`). Added beyond them: `confirmHeldRotation(_:expecting:confirmingDelivery:)`,
`VaultConfirmRefusal` and the replicator's init parameter `authoring: VaultAuthoring? = nil` (table L3's note above);
`VaultParkedRecord.heldFromTrustedMac: Bool?` and `fromHeld: Bool?`; `VaultLocalStore.keepDeleted(_:for:) -> DeletedKeep` and
`maxHeldDerivedPerEntry`; and `VaultHeldReason` as frozen. The tests of rule A and the index are in `VaultHeldContentTests.swift`
and `VaultEntryIndexTests.swift`; `VaultAuthoringBaseTests.swift`, named in §6.2.5, was not written (its cases are in
`VaultHeldContentTests.swift`).

**P3: the broker (`HydrangeaVault`, new files; uses P4's `VaultFillRefusal` and `VaultExecutorTransport`).**

```swift
// VaultBroker.swift
package struct VaultSessionContext: Sendable, Equatable {
    package var sessionID: String
    package var requesterDeviceID: String  // this device
    package var product: String?           // the tool endpoint's identity (B3)
    package var leaseToken: String         // HostToolContext.token; the broker derives the handle key from it (Handles)
    /// B4: the workspaces this session may fill into. The host's session resolver supplies them: the VMs it leased to the
    /// session for computer use, plus the run's own placement when that is `.vm(spec)` (`spec.name`). Empty: every fill is
    /// `workspaceNotAllowed`.
    package var workspaceIDs: Set<String>
}
package struct VaultListItem: Sendable, Equatable, Codable {
    package var handle: String; package var label: String?; package var kind: String; package var origins: [String]
    package var usernameHint: String?; package var grant: String; package var fillable: Bool
    package var notFillableReason: String?
}
package enum VaultFillOutcome: Sendable, Equatable {
    case filled(fields: [VaultFillField], auditSeq: UInt64?)
    case refused(VaultFillRefusal, auditSeq: UInt64?)
    case handedToOperator(auditSeq: UInt64?)
}
/// B9. Built by the host from the session's `HydrangeaApprovalBroker.waitForDecision(_:)` only (never `cachedDecision`,
/// never `ToolServerApprovals.decide`), so auto mode and remembered rules never answer a fill.
package typealias VaultApprovalPort = @Sendable (ApprovalRequest) async -> Decision
package typealias VaultOperatorPort = @Sendable (_ workspaceID: String, _ prompt: String) async -> Bool
package actor VaultBroker {
    package init(replicator: VaultReplicator, registry: VaultExecutorRegistry, transport: any VaultExecutorTransport,
                 approvals: VaultApprovalPort?, operatorHandoff: VaultOperatorPort?,
                 macTrust: @escaping @Sendable (String) async -> Bool,
                 audit: @escaping @Sendable (VaultAuditDraft) async -> UInt64?,
                 log: @escaping @Sendable (String) -> Void,
                 nowMilliseconds: @escaping @Sendable () -> Int64,          // wall clock, for audit and windows
                 monotonicNanoseconds: @escaping @Sendable () -> UInt64,    // B5's age and the nonce lifetime
                 allowsFakeExecutor: Bool = false)
    package func list(origin: String?, in session: VaultSessionContext) async -> [VaultListItem]
    package func fill(handle: String, target: VaultFillTarget, fields: [VaultFillField]?, submit: Bool?,
                      in session: VaultSessionContext) async -> VaultFillOutcome
    package func requestOperator(handle: String?, target: VaultFillTarget, reason: String,
                                 in session: VaultSessionContext) async -> VaultFillOutcome
    package func resumeSession(_ sessionID: String) async
    package func resumeEntry(_ id: UUID) async
    package func resumeDevice(_ deviceID: String) async
    package func endSession(_ sessionID: String) async
    package func isSuspended(_ sessionID: String) -> Bool
}
// VaultTOTPGenerator.swift (V1's model type is already named `VaultTOTP`)
package enum VaultTOTPGenerator {
    /// RFC 6238 over RFC 4226 with CryptoKit's HMAC; nil for a seed that does not decode or a parameter V1 refuses.
    package static func code(_ totp: VaultTOTP, atMilliseconds: Int64) -> String?
}
```

*As built (`e93cccff0c`), P3.* `VaultSessionContext`, `VaultListItem`, `VaultFillOutcome`, the ports, `list`, `fill`,
`requestOperator`, `resumeSession`, `resumeEntry`, `resumeDevice`, `endSession`, `isSuspended` and `VaultTOTPGenerator` are as
frozen. `VaultBroker.init` takes four more parameters after `allowsFakeExecutor: Bool = false`: `hostFacts` (this device's pin of
an executor's host; the default answers nil, which fails closed, so only a record this device's own registry signed passes X1 and
a node MUST pass its pin directory for a remote fill to work), `leaseRenewal` (B2's local renewal; the default answers nil, so a
standing grant stops at the expiry its author wrote, and a node MUST pass `VaultLocalStore.lease(for:)` for V4's renewals to take
effect), `browsers: VaultBrowserAllowlist = .production`, and `approvalSleep` (how B9 waits out its timeout; a test passes a timer
it fires itself). `VaultBroker` also has `setEnabled(_:)`, `setApprovalTimeout(_:)` and `rememberedSessionEnds` (a count, for the
tests of its bound). The usage ledger counts a fill at release, in memory, over an hour and a day; the TOTP generator takes 6 or 8
digits, a period of 1 to 300 s and SHA-1, SHA-256 or SHA-512. The list, B9, the breaker and `recheck` are as the notes under
§6.2.3 say.

**P4: executors (`HydrangeaVault` new files, and the new target `HydrangeaVaultExecutorConformance`).**

```swift
// HydrangeaVault/VaultExecutorContract.swift (public; §8 item 7)
public protocol HydrangeaVaultExecutor: Sendable {
    var record: VaultExecutorRecord { get async }
    func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError>
    /// Opens `request.box` with its own sealing key, re-attests, requires the same fingerprint, sets, reads back, submits
    /// when asked, starts the watch, zeroes its buffers, and returns a signed receipt. Never throws a secret.
    func fill(_ request: VaultFillRequest) async -> VaultFillReceipt
    func cancel(nonce: Data) async
}
public struct VaultExecutorError: Error, Sendable, Equatable { public var reason: String; public init(reason: String) }
/// An executor's key pair, generated where it runs. The private halves never leave the value. `package`: a real executor (V5,
/// V6) generates its keys in its own process and decides its own key type then.
package struct VaultExecutorKeys: Sendable {
    package init()                         // fresh Ed25519 and X25519 keys
    package var signingPublicKey: Data { get }
    package var sealingPublicKey: Data { get }
    package func sign(_ data: Data) throws -> Data
    package func open(_ box: SealedCredentialBox, additionalData: Data) -> Data?
}
// HydrangeaVault/VaultFillRefusal.swift (package; P4 owns it so the registry needs nothing from P3)
package enum VaultFillRefusal: String, Sendable, Codable, CaseIterable {
    case vaultDisabled, vaultSuspended, entryUnavailable
    case grantDisabled, grantHardExpired, grantLeaseExpired, productNotAllowed
    case workspaceNotAllowed, executorUnreachable, executorNotAllowed, attestationInvalid
    case originMismatch, originUnattested, appUnverified, fieldNotSecure, fieldUnmasked, notVisible
    case outsideWindow, rateLimited, busy, approvalDenied
    case executorFailed, elementChanged, watchTripped
    /// workspaceNotAllowed, originMismatch ... notVisible, elementChanged, watchTripped
    package var isMisfill: Bool { get }
    package init(_ code: VaultRefusalCode)  // V1's codes map one to one
}
// HydrangeaVault/VaultExecutorTransport.swift (package; P4 owns it). P6 implements it for a remote host; the registry for Self.
package protocol VaultExecutorTransport: Sendable {
    func executors(on hostDeviceID: String, workspaceID: String?) async -> [VaultExecutorRecord]
    func send(_ input: VaultFillInput, to hostDeviceID: String) async -> VaultFillOutput?
    func hostFor(workspaceID: String) async -> String?  // nil: executorUnreachable
}
// HydrangeaVault/VaultExecutorRegistry.swift (package)
package actor VaultExecutorRegistry {
    package init(selfDeviceID: String, selfIsMac: Bool, store: VaultLocalStore, sign: @escaping @Sendable (Data) throws -> Data)
    /// Signs the record with this device's identity (X1) and serves it to brokers on this device and through the view.
    package func register(_ executor: any HydrangeaVaultExecutor) async throws -> VaultExecutorRecord
    package func unregister(_ executorID: String) async
    package func local(_ executorID: String) -> (any HydrangeaVaultExecutor)?
    package func localRecords(workspaceID: String?) async -> [VaultExecutorRecord]
    /// Table X for a record learned from another host.
    package func admits(_ record: VaultExecutorRecord, hostFacts: VaultDeviceFacts?, hostTrustedMac: Bool,
                        allowsFake: Bool) -> VaultFillRefusal?
    package func admit(_ executorID: String, fingerprint: String) throws    // V4 and V7 call it
    package func revoke(_ executorID: String) throws
}
// VaultLocalStateKey gains: executor(_ id: String) -> String  // prefix + "executor." + id
//                           executorRevoked(_ id: String) -> String  // prefix + "executor.revoked." + id
// HydrangeaVaultExecutorConformance (new library product; §8 item 7)
public struct VaultFakeExecutor: HydrangeaVaultExecutor { /* scripted attestations and outcomes, class "hydrangea.fake" */ }
public enum HydrangeaVaultExecutorConformance {
    public struct Case: Sendable { public let name: String; public let expected: String /* outcome or refusal code */ }
    /// V3: the protocol cases only (below). V5 and V6 add V0's page cases.
    public static var cases: [Case] { get }
    /// Runs every case against `make()` (a fresh executor per case). The suite plays the broker: it sends attest and fill,
    /// seals to the record's key, and checks the signed answers.
    public static func run(_ make: @Sendable () async -> any HydrangeaVaultExecutor) async -> [(Case, passed: Bool, detail: String)]
}
// VaultConformancePage.swift (package in V3): the scripted page the fake executor reads. Its public shape is fixed in V5 with
// the first real page cases, and V6 is then bound to that shape (§6.2.8).
package struct VaultConformancePage: Sendable, Equatable {
    package var app: VaultAttestation.App
    package var page: VaultAttestation.Page?
    package var element: VaultAttestation.Element
    package var fillMode: VaultFillMode
    /// What happens when the fake sets the value: "accept", "ignore", "replaceElement", "unmask", "loseFocus".
    package var onSet: String
}
```

The protocol cases V3's suite runs (each a `Case`, expected outcome in brackets): a signed record that verifies under the
host's key [ok]; an attestation that names the request's nonce and verifies under the record's signing key [ok]; an
attestation reused for a second nonce [`attestationInvalid`]; a fill whose box opens only with the record's sealing key and the
§3.4 AAD [filled]; a fill with a changed AAD (another version or attestation digest) [`executorFailed`, nothing set]; a fill
whose element's fingerprint changed between attest and fill [`elementChanged`]; a receipt that verifies and lists only the
fields set [ok]; `cancel` before fill [nothing set]; the executor's `String(describing:)`, `dump` and `Mirror` and every
`VaultExecutorError` after a fill carry no sentinel [ok]. **What the fake proves:** that the broker, the wire types and the
sealing are right end to end, that refusals come in table B's order, that a released secret reaches only the named executor,
and that no sentinel leaks through the SDK. **What it does not prove:** that any real attestation is true (the fake attests
whatever its page says), that a real UI's secure field, origin, focus and foreground checks hold (§3.5), that typing or an
accessibility set fires the page's input events, that the watch catches a reveal, or that a real executor zeroes its buffers
in its own process. Those are V5's and V6's, against V0's cases.

*As built (`e93cccff0c`), P4.* `HydrangeaVaultExecutor`, `VaultExecutorError`, `VaultExecutorKeys` (package), `VaultFillRefusal`,
`VaultExecutorTransport` and `VaultConformancePage` (package) are as frozen; the registry is described under table X's note. The
suite has the 9 protocol cases listed above (`HydrangeaVaultExecutorConformance.cases`, `run(_:)`). **The case
`fill-element-changed` is skipped for any executor that is not the package-only scriptable fake: it reports `passed: true` with
a detail that starts `skipped: `** (supervisor decision V3-D11; the public shape of a scripted page is fixed in V5, so a real
executor cannot be scripted before then). `VaultFakeExecutor` is public with a **`package` `init`**, so code outside the package
cannot construct it; it adds a public `static let executorClass = "hydrangea.fake"` (made `package` in `5945a33ca`) and public `CustomStringConvertible`,
`CustomDebugStringConvertible` and `CustomReflectable` conformances that show only the executor ID's first 8 characters. Those
two additions are public declarations the owner has not seen (§8).

**P5: tools and the private marker (new target `HydrangeaVaultTools`; `HydrangeaProtocol`).**

```swift
// HydrangeaProtocol/Vault/VaultPrivateResult.swift (new; package). §8 item 6's marker and the SDK's honouring of it.
package enum VaultPrivateResult {
    /// The marker: a private result's JSON object is written with this key first, so its text starts with this prefix.
    package static let prefix = "{\"private\":true,"
    /// True when `content` (a JSON string, or an array of MCP content blocks) holds a text that starts with `prefix`. A byte
    /// prefix check: other results cost one comparison per text block and are never parsed.
    package static func isMarked(_ content: JSONValue) -> Bool
    /// The result reduced to its outcome: content becomes the single text `{"private":true,"outcome":<o>}` (plus
    /// `"reason":<code>` for a refusal and `"count":<n>` for a list), parsed from the marked object (at most 16 KiB; a larger
    /// or unparsable one becomes `{"private":true}`). `toolCallID` and `isError` are kept. nil when not marked.
    package static func reduced(_ result: ToolResult) -> ToolResult?
}
// HydrangeaProtocol/Sync/DisplayContentBounding.swift: in AgentEvent.boundedForDisplay(limit:report:), the `.toolResult` arm
// first replaces a marked result by `VaultPrivateResult.reduced(_:)` (and counts it in a new
// `DisplayContentReport.reducedPrivateResults: Int`, also checked by its `isEmpty`), then bounds as today. Nothing else in
// the file changes.

// HydrangeaVaultTools/VaultHostTools.swift (package; internal target, no product)
package enum VaultHostTools {
    package static let listName = "credentials_list", fillName = "credentials_fill", operatorName = "credentials_request_operator"
    /// The three tools, `approvalGated: false` (per-use approval is the broker's B9), `longRunning` for fill. Every result,
    /// error results included, is one text block whose JSON starts with `VaultPrivateResult.prefix`.
    package static func make(broker: VaultBroker, session: @escaping @Sendable (HostToolContext) -> VaultSessionContext?) -> [HostTool]
}
```

**Where the marker is honoured, by path.**

| Path | Honours it | Where |
|---|---|---|
| Sync wire: live `events`, `snapshot.recentEvents`, `transcriptChunk` (transcript fetches), `laneFrame.events` | V3 | `HostMsg.boundingDisplayContent(limit:)` → `AgentEvent.boundedForDisplay`, called by `ConnectionHandler.outboundMessage` for every frame; no `ConnectionHandler` edit |
| Peers' transcript mirrors (`TranscriptMirrorStore`, re-served by `HydrangeaMirrorServing.transcriptBatch`) | V3 | written only from fetched `transcriptChunk`s, so they hold the reduced result |
| Standby lane mirrors (`HydrangeaLaneMirrorPort.append`) | V3 | written only from `laneFrame.events` |
| `hydrangead`'s control replies (`hydrangead session events`) | V3 | `ControlCodec.boundingDisplayContent(of:)` already calls `boundingDisplayContent` per event |
| Traces (`HydrangeaNodeTrace+Lease`, `HydrangeaTraceProducer`, `HydrangeaTraceCorrelator`) | already | a tool result's trace step carries its call ID and error flag only |
| `hydrangead`'s own session log and store (`HydrangeadSessionController.record(_:for:_:)`, `log.events`, `store?.append`) | V4 | V4 applies `VaultPrivateResult.reduced` there before filing, so the daemon keeps no vault result at rest |
| Nucleic's transcript, its durability lane source, mirrors it serves and summaries (`AppStore`'s event ingest) | V7 | needs a public facade over `VaultPrivateResult` (V7's owner question with the broker facade) |
| The agent CLI's own native transcript inside the workspace | never | outside the SDK (§6.2.9 item 8) |

The call events (`toolCallStarted`, `toolCallInputDelta`, `toolCallCompleted`) of a vault tool pass unchanged: their input is
a handle, a target, field names, `submit`, `credentials_list`'s `origin` (the agent's own) and the operator `reason` (the
agent's own text), none of which is a secret or something the agent did not write (§3.4: "Tool input carries only a handle and
a ref").

*As built (`e93cccff0c`), P5: the tools.* `VaultHostTools.make(broker:session:)` builds the three tools, `approvalGated: false`,
`longRunning` for `credentials_fill` **and** for `credentials_request_operator` (the plan: fill only). Every result is one text
block of one JSON object that starts with the marker, the other keys sorted. Results: `credentials_list`: `{"outcome":"listed",
"count":<n>,"credentials":[{handle, kind, grant, fillable, and label, usernameHint, origins, notFillableReason when present}]}`;
`credentials_fill` and `credentials_request_operator`: `outcome` `filled` (with `filled`, the fields set), `refused` (with
`reason` the code and `filled: []`) or `handedToOperator`, and `"suspended":true` when the breaker has suspended the session
(said by the call that tripped it and by every refusal after). A broker refusal is an outcome, not a tool error (`isError`
false); input that does not decode is `{"outcome":"refused","reason":"invalidInput"}` with `isError` true (a code the plan did
not list). **There is no `auditID` in a result** (supervisor decision V3-D15; the plan listed it; first review, finding F10:
it would let the agent count the vault's events, other sessions' included, between its calls). No tool input accepts a secret, a
username or free text other than the operator `reason`. `VaultApprovalAdapter.port(over:emit:now:)` is built, not planned (first
review's finding F4: a host that wrote the approval port by hand could answer at once or through remembered decisions): it is the
one port over `HydrangeaApprovalBroker.waitForDecision(_:)`, and over nothing else; it uses `resolve(_:_:by:)` only to dismiss a
request nobody answered in time. Over a run lease peer it does not work end to end (open point, V4).

*As built (`e93cccff0c`), P5: the marker and the display path.* Where the frozen text above differs, these rules stand.
- **What is honoured** (`VaultPrivateResult`; supervisor decision V3-D20; review finding F8 and the re-review): a text that starts
  with `{"private":true,` as its first bytes, in a result whose content is a string; in a text block (`type` `"text"` or absent) of
  a result whose content is a list of blocks; in a text block of the `content` list at the top level of a result whose content
  is an object (the MCP shape; `structuredContent` and every other member are not read). For a `raw` event and an `error` event the
  native payload is read at its top level only (the marked string itself, or an object with a `content` list), and an error's
  message that starts with the marker counts. A string nested deeper, a block of another type, an object member that is not a
  block of a `content` list, a text that merely contains the marker later or after a leading space, and a parsed `"private":true`
  key are not honoured. The first version scanned every nested string, which let third-party content (a web page's title) blank
  another tool's result and plant a false `filled` on mirrors and the phone; the first review's finding F8 had found the opposite,
  that object content and `raw` and `error` payloads were never reduced.
- **The reduced form** is `{"private":true,"outcome":<token>[,"reason":<token>][,"count":<n>]}`, or `{"private":true}` when the
  marked object is over 16 KiB (`maximumObjectBytes`), does not parse or has no usable `outcome`; a token is at most 64 bytes of
  `[0-9A-Za-z_.-]`, `count` an integer from 0 to 1,000,000. `toolCallID` and `isError` are kept; a string result stays a string,
  other content becomes one text block. With several marked blocks the least by string order is read.
- **Call inputs are reduced** (supervisor decision V3-D12, finding F11, plan §3.4; the plan said call events pass unchanged): in
  `AgentEvent.boundedForDisplay`, a `toolCallStarted` or `toolCallCompleted` whose tool name `VaultPrivateResult.isVaultToolName`
  recognises has its input replaced by `{}`. A name is recognised when it is `credentials_list`, `credentials_fill` or
  `credentials_request_operator`, bare or after `__`, `.`, `:` or `/`, so a tool of another product that shares a name is
  reduced too. `toolCallInputDelta` carries a call ID and partial JSON and no tool name, and is not reduced (open point). The
  new counters are `DisplayContentReport.reducedPrivateResults` and `reducedPrivateCallInputs`, and `ConnectionHandler` writes one
  line for each: `<peer> sent <kind><subject> with <n> private tool result(s) reduced to their outcome` and `... <n> private tool
  call input(s) reduced to the tool name` (the plan said the file was not touched).
- Where it is honoured is as the table above says: the sync wire (live events, snapshots, transcript chunks, lane frames), so
  every peer's mirror and every standby lane mirror, and `hydrangead`'s control replies. Not yet: `hydrangead`'s own record (V4),
  the app's transcript (V7), and an agent CLI's native transcript (never). **The marker is not authenticated**: any tool whose own
  result text starts with it is reduced on the wire too, which can only hide what that tool returned; closing it needs the call
  IDs at the place results are recorded (open point, V4 and V7).

**P6: node (`HydrangeaNode`).**

```swift
// HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift (new)
extension HydrangeaNode {
    package func registerVaultExecutor(_ executor: any HydrangeaVaultExecutor) async throws -> VaultExecutorRecord
    package func unregisterVaultExecutor(_ executorID: String) async
    /// A broker for this node's replicator and registry, or nil while the vault is off. Built once per committed identity.
    package func vaultBroker(approvals: VaultApprovalPort?, operatorHandoff: VaultOperatorPort?) async -> VaultBroker?
}
// The fill view's producer, `HydrangeaVaultFillProducer` (internal), and the remote half of `VaultExecutorTransport`
// (internal) live in the same file.
```

*As built (`e93cccff0c`), P6.* `registerVaultExecutor(_:)` and `unregisterVaultExecutor(_:)` are as frozen. **`vaultBroker(approvals:operatorHandoff:) async -> VaultBroker?`
is two calls**: `buildVaultBroker(approvals:operatorHandoff:) async throws -> VaultBroker` and `vaultBroker() -> VaultBroker?`.
The build throws `HydrangeaVaultFillError.vaultOff` while the vault is off, this build does not serve the view or no server is
committed, and `.brokerExists` on a second call for the same committed identity: the first caller's ports stay and the second's
would be ignored, so it is refused and logged (L3-17); a new identity or a restart of the fill service builds a new broker.
`vaultBroker()` answers the broker built for the committed identity and never builds one (first review's finding F4: the port
was fixed by whoever called first, and a bare closure could answer at once). Added beyond the plan: `vaultFillTransport()`,
`setVaultFillHostResolver(_:)` (a `@Sendable (workspaceID) async -> hostDeviceID?`; V4 and V8 supply the real one) and
`HydrangeaVaultFillError`. The broker the node builds passes this node's pins as `hostFacts`, `VaultLocalStore.lease(for:)` as
`leaseRenewal`, `vaultTrustsMacKind(_:)` as `macTrust` and `vaultAudit(_:)` as `audit`. The transport keeps one view per host and
closes it after 60 s idle. `advertisesCanHostVaultExecutors` is derived, not stored (§6.2.2's as-built note). Five types are
`@unchecked Sendable`: `HydrangeaVaultFillProducer`, `HydrangeaVaultFillTransport` and its `Channel` in
`HydrangeaNode+VaultFill.swift`, `VaultFirstAnswer` in `VaultBroker.swift` and `State` in `VaultFakeExecutor.swift`.

*As built (`e93cccff0c`), the package entry points* (`package` access unless §8 makes them public; the ones
named in the "nothing is wired" note after §6.2.1's lists have no production caller):
- `HydrangeaNode`: `registerVaultExecutor(_:)`, `unregisterVaultExecutor(_:)`, `buildVaultBroker(approvals:operatorHandoff:)`,
  `vaultBroker()`, `vaultFillTransport()`, `setVaultFillHostResolver(_:)`, `vaultLocalStore()`, `vaultTrustsMacKind(_:)`,
  `vaultAudit(_:)`, and the error `HydrangeaVaultFillError`.
- `VaultReplicator`: `effectiveMetadata(_:)`, `entryIndex()`, `setIndexObserver(_:)`, `authoringBase(_:)`,
  `heldAuthorRemoved(_:)`, `confirmHeldRotation(_:expecting:confirmingDelivery:)`, the init parameter `authoring:`,
  `VaultCommitRefusal.heldContent` and `VaultConfirmRefusal`.
- `VaultBroker`: `init`, `list`, `fill`, `requestOperator`, `resumeSession`, `resumeEntry`, `resumeDevice`, `endSession`,
  `isSuspended`, `setEnabled`, `setApprovalTimeout`.
- `VaultExecutorRegistry`: `register`, `replace`, `unregister`, `local`, `localRecords`, the two `admits(...)` overloads,
  `grantAllows`, `awaitingAdmission`, `admit(_:fingerprint:)`, `revoke(_:)`.
- Tools: `VaultHostTools.make(broker:session:)` and `VaultApprovalAdapter.port(over:emit:now:)` (`HydrangeaVaultTools`).
- The marker: `VaultPrivateResult` (`isMarked`, `reduced(_:)` for a `ToolResult` and for an `AgentError`, `reducedNative`,
  `isVaultToolName`, `reducedCallInput`).
- Mesh: `PeerClient.peerHostsVaultExecutors(_:)`.

**Corpora.**
- `fixtures/vault-fill/v1/` (new; §8 item 10): `host.signing-public-key.hex`, `executor.signing-public-key.hex`,
  `executor.sealing-public-key.hex` (fixed seeds); `executor-record.cbor.hex` and `.signature.hex`; `attestation.cbor.hex` and
  `.signature.hex` and `.digest.hex`; `fill-request.cbor.hex` with `fill-request.aad.txt` (the AAD string); `receipt-filled` and
  `receipt-refused` each `.cbor.hex` and `.signature.hex`; one `input-<case>.cbor.hex` and `output-<case>.cbor.hex` per enum case;
  tamper cases with `.verdict` (`changed-origin`, `changed-nonce`, `changed-fingerprint`, `changed-host`, `truncated-signature`,
  `oversized`); `README.md`. Stored signatures are written once and never regenerated (the §6.1.6 rule).
- `fixtures/vault-audit/v1/` additions only (no existing file changes, no regeneration): `fill-filled`, `fill-refused`,
  `fill-approval-requested`, `breaker-tripped`, `held-rotation` events, each `.cbor.hex` and `.signature.hex` (the existing
  `fill-event` pair's shape), signed by the corpus's fixed key on a chain of their own (a fresh `chainID`, seq 1 to 5), so
  the existing chain and its files stay byte-identical. `fill-filled` carries `executor:`, `site:` and `field:` values in
  `fields` (V3-Q3), and `fill-filled.site-digest.txt` pins the digest rule with its inputs. `fill-filled.v2-verdict.txt`
  records that V2's verifier accepts the event unchanged (V3-Q3's reason). The existing `fill-event` (kind `fillRequested`,
  written by V2 with `requesterDeviceID`, `executorHostDeviceID` and guest verdicts) stays the reference for the kind V3 writes
  as `fillRequested`; V3's events use the same three top-level fields and `admitsGuest` judges them as it judges `fill-event`.
  An appended README section. `VaultAuditFixtureTests.pinnedFiles` gains the 12 new names and its pinned count goes from 34
  to 46.
- `fixtures/vault-entry/v1/` additions only: `signed-rotation-daemon.json` (a rotation signed by the fixture daemon key) and its
  `.verdict` (`held: rotation` under P3); `daemon.signing-public-key.hex`. No existing file changes.
  `VaultSignedEntryFixtureTests.signedFiles` gains the three names and its pinned count goes from 19 to 22.
- `fixtures/tool-endpoint-lease/v1/`: unchanged (choice 5); `ToolEndpointLeaseGoldenTests.corpusFileSet` passes as it is.
- `fixtures/protocol-abi`: unchanged, 545 of 545 (the fill view rides the existing `view*` verbs; the bit is encoded only when
  true).

**Beyond §8: what needs the owner.** Everything public above is under §8 items 2, 4, 6, 7 and 10. Outside them:
1. The fill event's executor and site, carried as values in `VaultAuditEvent.fields` (no new field on the event): **V3-Q3,
   answered 2026-11-14 (decision v)**.
2. The new `VaultAuditKind` static lets (§6.2.6) are values of an approved open raw string; listed, not a question.
3. No new capability bit, cast channel, message kind, lease field or corpus beyond §8. No change to
   `HydrangeaVaultHostDelegate`, `HostTool`, `AdvertisedTool` or `ApprovalRequest`.
4. For V5, not now: registering a real executor from outside the package (Nucleic's guest executor) will need a public
   `registerVaultExecutor` on the node, which no §8 item covers, and the public shape of `VaultConformancePage` and
   `VaultExecutorKeys`. V5 raises them.

*As built (`e93cccff0c`), the corpora.* `fixtures/vault-fill/v1` has 35 files (all new; the AAD file `fill-request.aad.txt` and the
fill request were written once with the fields-and-submit AAD, finding F6); `fixtures/vault-audit/v1` gains the 12 planned files
and has 46 (`VaultAuditFixtureTests` pins 46, as planned, and its README is extended); `fixtures/vault-entry/v1` gains
`signed-rotation-daemon.json`, `signed-rotation-daemon.verdict` and `daemon.signing-public-key.hex` and has 30 (the pinned signed
files go from 19 to 22, as planned, and its README is extended). `fixtures/protocol-abi` is untouched (545 of 545) and
`fixtures/tool-endpoint-lease/v1` is unchanged. No existing file in any corpus changed except the two READMEs.

*As built (`e93cccff0c`), beyond §8.* Four declarations in the committed code are public and are not on the approved list;
they await the owner and are listed in §8: `VaultFillRequest.additionalData(nonce:attestationDigest:entryID:version:fields:submit:)`
(two parameters more than the plan's), `VaultFillPayload: CustomReflectable`, `VaultFakeExecutor.executorClass` (made `package` in `5945a33ca`), and
`VaultFakeExecutor`'s public `CustomStringConvertible`, `CustomDebugStringConvertible` and `CustomReflectable` conformances.

#### 6.2.5 The parts

Regions are named by symbol. "New file" means the part owns the whole file. Where two parts edit one file, they own disjoint
symbols. No part writes an app file (`Sources/NucleicCore/`, `Sources/NucleicApp/`); `AppStore.swift` has no writer in V3.
Paths below are under `hydrangea/`.

**P1: wire, fill-view messages, the executor bit, audit additions.** Starts at once.

| File | Region P1 owns |
|---|---|
| `Sources/HydrangeaProtocol/Vault/VaultFillMessages.swift` | new file |
| `Sources/HydrangeaProtocol/Sync/WireMessages.swift` | `WireCapabilities`: the stored property, init parameter, CodingKey, decode and encode lines of `canHostVaultExecutors` only, each placed directly after the matching `canHoldVaultEntries` line |
| `Sources/HydrangeaProtocol/Sync/PeerTypes.swift` | `PeerWireObservation`: `lastAdvertisedCanHostVaultExecutors` (property, init parameter, and its line in `merging(_:)` if that function lists fields) only |
| `Sources/HydrangeaProtocol/Vault/VaultAuditEvent.swift` | `VaultAuditKind`: a new block of static lets after `chainStarted` only. `VaultAuditEvent` does not change |
| `Sources/HydrangeaProtocol/Vault/VaultFillAuditFields.swift` | new file |
| `Sources/HydrangeaMesh/PeerClient.swift` | the `PeerWireObservation` argument built in `observation(from:at:)`; a new method `peerHostsVaultExecutors(_:)` directly after `peerAdvertisesVaultEntries(_:)` |
| `Tests/HydrangeaProtocolTests/VaultFillMessagesTests.swift`, `VaultFillFixtureTests.swift`, `VaultAuditFillEventTests.swift` | new files |
| `Tests/HydrangeaProtocolTests/VaultAuditFixtureTests.swift` | `pinnedFiles` (the 12 new names) and the count in `corpusHasExactlyThePinnedFiles` (34 to 46) only; the updater's writer for the new files, appended after the existing ones |
| `Tests/HydrangeaMeshTests/VaultExecutorBitTests.swift` | new file |
| `fixtures/vault-fill/v1/` | new corpus (§6.2.4) |
| `fixtures/vault-audit/v1/` | the new files of §6.2.4 and an appended README section; no existing file changes |

Builds: every type in §6.2.4 P1 with hand-written coding and canonical bytes, caps (`maximumMessageBytes`; strings at most 256
UTF-8 bytes; at most 64 executor records per `executors` output; `frame` exactly 4 values), signing and verification that fail
closed on a wrong key or signature length; `VaultFillRequest.additionalData`; `VaultFillPayload`'s redacted description and
mirror; `VaultFillAuditFields`; the bit; the observation; the client accessor. Tests: round trips; the CBOR of each
`VaultFillInput` and `VaultFillOutput` case equal to its stored hex; an unknown `type` refused; tamper of every signed field;
each cap; the bit absent, false (not encoded) and true; the observation from a `Welcome`; that `String(describing:)`, `dump` and
`Mirror` of a `VaultFillPayload` and a `VaultFillRequest` show no secret (a sentinel string, never printed by the test itself:
a failure message names the field, not the value); **a V2 verifier given V3 fill events**: V2's `VaultAuditEvent` decoding and
`AuditChainVerifier.ingest` accept each new event with its `fields` values, and a hand-made event with an extra top-level key
is shown to fail (the cost V3-Q3 avoids). Needs nothing from other parts.

Must not touch: `ConnectionHandler.swift`, `MeshCastChannels.swift`, `WireClientCapabilities`, any `protocol-abi` file.

**P2: decision t, rules E, L3 and M** (`HydrangeaVault`, existing files). Starts at once.

| File | Region P2 owns |
|---|---|
| `Sources/HydrangeaVault/VaultArrivalPolicy.swift` | `VaultArrivalDecision` (`heldFor`), a new `VaultHeldReason` at the end of the file, the table P `switch change` at the end of `classify`, and the `.hold` arm of `effects` |
| `Sources/HydrangeaVault/VaultEffectivePolicy.swift` | `VaultEffectivePolicy.effective(...)` only |
| `Sources/HydrangeaVault/VaultLocalState.swift` | `VaultParkedRecord` only |
| `Sources/HydrangeaVault/VaultReplicator.swift` | the whole file |
| `Sources/HydrangeaNode/Vault/HydrangeaNode+Vault.swift` | the whole file (`vaultLocalStore()`, `vaultTrustsMacKind(_:)`, `vaultAudit(_:)`; keeping the store and the writer that `makeVaultReplicator` makes) |
| `Tests/HydrangeaVaultTests/VaultArrivalPolicyTests.swift` | the table P product test function only |
| `Tests/HydrangeaVaultTests/VaultEffectivePolicyTests.swift` | every `effective(...)` call gains `heldContent:` (in `content()` and the other tests that call it); `content()` gains the rule E assertions for `heldContent: false` |
| `Tests/HydrangeaVaultTests/VaultSignedEntryFixtureTests.swift` | `signedFiles` (the 3 new names) and the count in `corpusHasExactlyThePinnedFiles` (19 to 22) only; the updater's writer for the new files |
| `Tests/HydrangeaVaultTests/VaultRotationHoldTests.swift`, `VaultHeldContentTests.swift`, `VaultEntryIndexTests.swift`, `VaultConfirmRulesTests.swift`, `VaultAuthoringBaseTests.swift` | new files |
| `Tests/HydrangeaNodeTests/Linux/LinuxVaultRotationHoldEndToEndTests.swift` | new file, with its own endpoint (the other suites' endpoints are file-private) |
| `fixtures/vault-entry/v1/` | the new files of §6.2.4 and an appended README section |

Builds, in order: table P3 with `heldFor` (the author class is the only trust input); the parked record's `heldFor`; rule E in
`effective` (all nine fields, `heldContent` required) and its call in `effectiveEntry`; table L3 in `confirmHeld` from
`selfFacts`; rule A (`authoringBase`, the `commitAuthored` refusal); `heldAuthorRemoved`; rule M (`effectiveMetadata`,
`entryIndex` through `effective` on blanked copies, the observer, invalidation at every write); the three node accessors.
Tests: the 64-case product (§6.2.3) through the sealed-record path, on a real replicator per receiver class; a daemon's
rotation held on a Mac and on a daemon, then applied when the Mac's re-signed version arrives; a Mac's rotation applied at once
on both; a narrowing that also rotates narrows at once and fills the old secret; a Mac's widening that rotates fills the new
secret; a daemon's widening that rotates fills the old one, with A's version, label and author (rule E, including the case
that was a defect: a held daemon version changing the username); two daemons rotating the same entry at once (the newer held
version supersedes the older, A fills, a Mac confirms one); a held rotation whose author is then removed (still held; a Mac's
re-signed confirm applies it; `heldAuthorRemoved` is true); `confirmHeld` per row of table L3, including a Mac refused
`useAuthoring` for a rotation; **laundering through Mac authoring**: a Mac's narrowing built on `authoringBase` while a daemon
rotation is held carries A's secret, and a narrowing built on the held record itself is refused `heldContent`; an index read
builds no `VaultSecret` from stored bytes (an instrumented store counts full decodes), equals `effectiveEntry`'s metadata for
every entry after every write kind, and is invalidated by each write kind. Every test uses sentinel secrets and asserts on
outcomes and log lines, never by printing a secret. Needs nothing from other parts.

Must not touch: V1's files, `VaultAuthoring.swift`, `VaultAudit.swift`, `VaultLocalStateKey` (P4 adds to it), the node files of P6,
`VaultReplicatorDirectory`'s requirements (unchanged, so no test fake changes).

**P3: the broker** (`HydrangeaVault`, new files). Written at once against the frozen P1, P2 and P4 declarations; compiles once
P1, P2 and P4 are in.

| File | Region |
|---|---|
| `Sources/HydrangeaVault/VaultBroker.swift` | new file |
| `Sources/HydrangeaVault/VaultFillChecks.swift` | new file (B4's workspace check and B5 to B7 as pure functions over a `VaultAttestation`, the session and the effective entry) |
| `Sources/HydrangeaVault/VaultHandles.swift` | new file |
| `Sources/HydrangeaVault/VaultUsageLedger.swift`, `VaultBreaker.swift` | new files |
| `Sources/HydrangeaVault/VaultTOTPGenerator.swift` | new file |
| `Tests/HydrangeaVaultTests/VaultBrokerTests.swift`, `VaultFillChecksTests.swift`, `VaultHandlesTests.swift`, `VaultBreakerTests.swift`, `VaultTOTPGeneratorTests.swift`, `VaultBrokerTestSupport.swift` | new files |

Builds table B in order (B4 starting with the workspace check), handles (derived from the lease token), nonces (single use,
30 s, aged on the monotonic clock from send), the ledger (counted at release, `inFlight` from B4 to the receipt), the breaker
(per session, per entry and per requesting device; resumes), the check before sealing (B1 to B4 and B6 to B8 on the re-read
entry), per-use approval through the port (B9, with its `allowAlways` and `updatedInput` rules), operator handoff (with the
`reason` cap and sanitising), the TOTP generator, the list (rule M, filtered by `origin` with `VaultOriginMatcher`; a held-only
entry is not listed; an entry that is not fillable here is listed with `fillable: false` and its reason; the label as V3-Q4
settles), the release (seal, AAD, send, verify the receipt under the executor's key, zero the plaintext buffers), the audit
drafts (with `VaultFillAuditFields`) and log lines of §6.2.6. Tests: every refusal code from the fake executor; the order (a
request failing B2 and B7 reports B2, and contacts no executor); **a workspace outside the session** (`workspaceNotAllowed`,
counted as a misfill, no executor contacted); stale, reused and foreign nonces; an attestation arriving 2.1 s after the send
refused while one stamped by an executor clock 10 minutes off is accepted when it arrives in time; handle isolation across
sessions, after release and after a broker restart; the breaker trip and resume under each key, including a new session for
the same entry still suspended; limits under concurrent fills; an approval denied, timed out, cancelled and granted; **B9's
answers**: `allowAlways` fills once and the next fill asks again, `allow(updatedInput:)` with another target fills the
attested target only, a fake broker whose `cachedDecision` would allow is never asked, and a session in auto mode still gets a
card; **a binding removed during the approval wait** refuses `originMismatch` before sealing, and a narrowed `grant.devices`
or `minTier` during the wait refuses `executorNotAllowed`; a receipt with a bad signature (`executorFailed`); an operator
`reason` with control, bidirectional and markup characters and over 160 bytes reaches the port cleaned; the TOTP vectors of
RFC 6238 appendix B for SHA-1, SHA-256 and SHA-512 and 6 and 8 digits; the sentinel scan (§6.2.7: no test prints a secret,
and every captured line and value is checked for the sentinels). Needs P1's types, P2's `effectiveEntry`, `effectiveMetadata`
and `entryIndex`, P4's registry, contract, `VaultFillRefusal` and `VaultExecutorTransport`.

Must not touch: P2's and P4's files and regions, `VaultGrantEvaluator.swift` (V1).

**P4: executor contract, registry, fake executor, conformance suite.** Starts at once.

| File | Region |
|---|---|
| `Sources/HydrangeaVault/VaultExecutorContract.swift` | new file (`HydrangeaVaultExecutor`, `VaultExecutorError`, `VaultExecutorKeys`) |
| `Sources/HydrangeaVault/VaultFillRefusal.swift`, `VaultExecutorTransport.swift` | new files |
| `Sources/HydrangeaVault/VaultExecutorRegistry.swift` | new file |
| `Sources/HydrangeaVault/VaultLocalState.swift` | `VaultLocalStateKey`: the two new static functions only |
| `Sources/HydrangeaVaultExecutorConformance/` `VaultFakeExecutor.swift`, `HydrangeaVaultExecutorConformance.swift`, `VaultConformancePage.swift` | new files, new directory |
| `Tests/HydrangeaVaultTests/VaultExecutorRegistryTests.swift` | new file |
| `Tests/HydrangeaVaultExecutorConformanceTests/ConformanceSuiteTests.swift` | new file, new directory |

Builds the contract, keys (CryptoKit Curve25519 signing and key agreement; the sealing open is `SealedCredentialBox.open` with
the executor's private key), `VaultFillRefusal`, `VaultExecutorTransport`, the registry (table X, the admitted and revoked
items; the registry is the transport for Self), the fake executor driven by a `VaultConformancePage` (one scripted page per
table B refusal that an executor's answer can cause: B5 to B7 and the receipt outcomes), and the suite's skeleton with the
protocol cases of §6.2.4. V0's eleven page cases (Safari's save-password sheet, a background target, a minimised window,
Firefox's element replacement, a CSS look-alike, an event-less set, the reveal toggle, a dead `SetTextContents`, an address-bar
field, a cross-origin frame, a TOTP field without `one-time-code`) are written in V5 and V6 against real executors. Tests: the
registry's table X rows; the fake passes the suite; a deliberately broken fake (one per protocol case) fails exactly that case;
the fake's and the keys' descriptions carry no key material. Needs P1's types.

Must not touch: `Package.swift` (P5 adds the target), P2's `VaultParkedRecord`.

**P5: tools, the private marker, the package manifest.** Written at once; compiles once P3 (and so P1, P2, P4) is in.

| File | Region |
|---|---|
| `Package.swift` | new targets `HydrangeaVaultTools` (dependencies `HydrangeaVault`, `HydrangeaToolServer`, `HydrangeaRuntime`, `HydrangeaProtocol`) and `HydrangeaVaultExecutorConformance` (`HydrangeaVault`, `HydrangeaProtocol`), their test targets (`HydrangeaVaultToolsTests` also depends on `HydrangeaVaultExecutorConformance`, for the fake executor), and the library product `HydrangeaVaultExecutorConformance`; the existing targets' lists and products otherwise untouched |
| `Sources/HydrangeaProtocol/Vault/VaultPrivateResult.swift` | new file |
| `Sources/HydrangeaProtocol/Sync/DisplayContentBounding.swift` | in `AgentEvent.boundedForDisplay(limit:report:)`, the `.toolResult` arm only; in `DisplayContentReport`, the new counter and its term in `isEmpty` only |
| `Sources/HydrangeaVaultTools/VaultHostTools.swift` | new file, new directory |
| `Tests/HydrangeaVaultToolsTests/VaultHostToolsTests.swift` | new file, new directory |
| `Tests/HydrangeaProtocolTests/VaultPrivateResultTests.swift` | new file |

Builds the three tools (input schemas per §3.4; output is one JSON object written with `"private":true` first, then `outcome`,
`reason?`, `filled`, `auditID`, or the list; no tool input field accepts a secret, a username or a free-form "text" other than
the operator `reason`), `VaultPrivateResult`, and its call in `boundedForDisplay`. Tests: each tool through a real
`ToolEndpointServer` lease and an MCP `tools/call` (the `HydrangeaToolServerTests` harness) against a broker over the fake
executor, every result starting with the marker; `HostMsg.boundingDisplayContent` on an `events` batch, a `snapshot`, a
`transcriptChunk` and a `laneFrame` holding a marked result reduces it to its outcome, keeps its seq, call ID and `isError`,
and leaves every other event byte-identical (including a result that merely contains `"private":true` later in its text); a
marked result over 16 KiB reduces to `{"private":true}`; the sentinel scan of the reduced events. Needs P3's broker
signatures, and P4's fake executor for its tests.

Must not touch: `ToolEndpointServer.swift`, `HostTool.swift`, `ToolEndpoint.swift`, `ToolEndpointLeaseCoding.swift`, the
lease corpus, `ConnectionHandler.swift`, `ControlCodec.swift`, `HydrangeadCore` (V4 registers the tools and reduces its log),
every target's existing dependency list.

*As built (`e93cccff0c`), the manifest (`Package.swift`, 47 lines added, 2 changed).* New targets `HydrangeaVaultExecutorConformance`
(dependencies `HydrangeaVault`, `HydrangeaProtocol`; a library product of the same name) and `HydrangeaVaultTools`
(`HydrangeaVault`, `HydrangeaToolServer`, `HydrangeaRuntime`, `HydrangeaProtocol`; no product, and no production target depends
on it), and the test targets `HydrangeaVaultExecutorConformanceTests` and `HydrangeaVaultToolsTests`. **Three dependency changes
to existing targets, where the plan said to touch none** (each is a dependency, not public surface; §8 lists them for the
owner): `HydrangeaVault` gains the swift-crypto `Crypto` product on Linux and Windows (`condition: .when(platforms: [.linux,
.windows])`), which `VaultHandles.swift` and `VaultTOTPGenerator.swift` import where CryptoKit is not there; `HydrangeaVaultTests` gains `HydrangeaVaultExecutorConformance` (the broker
tests run against the fake); and `HydrangeaNodeTests` gains `HydrangeaVaultExecutorConformance` (the fill tests register the fake
on a node).

**P6: node, fill view, two-node suite.** Written at once; compiles last (it needs P1, P2's node accessors, P3 and P4).

| File | Region P6 owns |
|---|---|
| `Sources/HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift` | new file (registry and broker construction per committed identity, `registerVaultExecutor`, `vaultBroker`, the producer `HydrangeaVaultFillProducer`, the remote `VaultExecutorTransport` over `PeerClient.openLiveView`) |
| `Sources/HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift` | one `case VaultFillChannel.namespace:` in `openSDKLiveView`'s switch, before `default` |
| `Sources/HydrangeaNode/HydrangeaNode.swift` | new stored properties directly after V2's vault properties (`advertisesCanHostVaultExecutors`, the fill state); one statement in `performStart(detachingServerCommitFollowUp:)` directly after `await startVault()`, and one in `stop()` directly after `await stopVault()`, each a call into the new file |
| `Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift` | the `capabilities` getter (one argument on each return branch) and, in `extension WireCapabilities`, `replacingNodeCapabilities` and `replacingTransferEnabled` (one parameter each, after `canHoldVaultEntries`) |
| `Tests/HydrangeaNodeTests/HydrangeaNodeVaultFillTests.swift` | new file |
| `Tests/HydrangeaNodeTests/Linux/LinuxVaultFillEndToEndTests.swift` | new file, its own endpoint |

Builds: `advertisesCanHostVaultExecutors` is true whenever the vault is on and this build serves the fill view, whether or not
an executor is registered (the bit travels only in `Welcome`, and nothing refreshes capabilities on a live connection, so a
bit tied to registration would go stale); `listExecutors` answers an empty list when there is none, and a broker treats that
as `executorUnreachable` for that host. The registry is built on `vaultLocalStore()` and signs with the node's identity; X2
asks `vaultTrustsMacKind(_:)`; the broker's audit goes through `vaultAudit(_:)`. The view (table V) answers `listExecutors`
from the local registry, forwards `attest`, `fill` and `cancel` to the named local executor, and never logs or decodes the box;
the transport opens one view per host and reuses it, closes it after 60 s idle, and maps an open failure to
`executorUnreachable`; the broker for a session asks `hostFor(workspaceID:)` through a host-supplied resolver (tests supply
one; V4 and V8 the real one). Tests below (§6.2.7). Needs P1, P2's node accessors, P3, P4.

Must not touch: `HydrangeaNode+Vault.swift` (P2), `HydrangeaClientHandlers.swift`, `HydrangeaClientLifecycle.swift`,
`ConnectionHandler.swift`, `HydrangeadCore`, any app file.

**Parts, scopes and order.**

| Part | Files and regions (detail in the part's table above) | Compile dependencies |
|---|---|---|
| P1 | `VaultFillMessages.swift`, `VaultFillAuditFields.swift` (new); `WireCapabilities` bit lines; `PeerWireObservation` field; `VaultAuditKind` lets; `PeerClient.observation(from:at:)` argument and `peerHostsVaultExecutors(_:)`; `VaultAuditFixtureTests` pinned set; `vault-fill/v1`, `vault-audit/v1` additions; its new tests | none |
| P2 | `VaultArrivalPolicy.swift` (`VaultArrivalDecision`, `VaultHeldReason`, table P switch, `.hold` arm); `VaultEffectivePolicy.effective`; `VaultParkedRecord`; `VaultReplicator.swift` (whole); `HydrangeaNode+Vault.swift` (whole); `VaultArrivalPolicyTests` product test; `VaultEffectivePolicyTests` calls; `VaultSignedEntryFixtureTests` pinned set; `vault-entry/v1` additions; its new tests | none |
| P4 | `VaultExecutorContract.swift`, `VaultFillRefusal.swift`, `VaultExecutorTransport.swift`, `VaultExecutorRegistry.swift` (new); `VaultLocalStateKey` two functions; `HydrangeaVaultExecutorConformance/` (new); its new tests | P1 |
| P3 | `VaultBroker.swift`, `VaultFillChecks.swift`, `VaultHandles.swift`, `VaultUsageLedger.swift`, `VaultBreaker.swift`, `VaultTOTPGenerator.swift` (new); its new tests | P1, P2, P4 |
| P5 | `Package.swift` (new targets and product); `VaultPrivateResult.swift` (new); `DisplayContentBounding.swift` (`.toolResult` arm, report counter); `HydrangeaVaultTools/` (new); its new tests | P1, P2, P3, P4 (P4 for the fake in its tests) |
| P6 | `HydrangeaNode+VaultFill.swift` (new); `HydrangeaSDKLiveViewRouting.swift` (one case); `HydrangeaNode.swift` (stored properties, two statements); `HydrangeaServerBridgeAdapter.swift` (capability lines); its two new test files | P1, P2, P3, P4 |

"Start together" holds for **writing** only: all six parts are written at once against §6.2.4. They do not compile alone,
except P1 and P2. The integration build brings them in in this order, each step building before the next: **P1, then P2,
then P4, then P3, then P5 (whose `Package.swift` edit is what makes the conformance target and the tools target exist; P4's
conformance files and tests compile from this step on), then P6**. One build worker runs it on Linux (the whole `hydrangea`
package in a scratch container, including the two new two-node suites) and on the Mac (`make test`). Before K0 is in the
tree the build does not start (§6.2.1); K0 has been in the tree since `04ff42231a`.

**Files V3 writes, in one list** (for the tenancy T4 check; paths under `hydrangea/`): `Package.swift`;
`Sources/HydrangeaProtocol/Vault/VaultFillMessages.swift` (new), `Sources/HydrangeaProtocol/Vault/VaultFillAuditFields.swift`
(new), `Sources/HydrangeaProtocol/Vault/VaultPrivateResult.swift` (new), `Sources/HydrangeaProtocol/Vault/VaultAuditEvent.swift`,
`Sources/HydrangeaProtocol/Sync/WireMessages.swift`, `Sources/HydrangeaProtocol/Sync/PeerTypes.swift`,
`Sources/HydrangeaProtocol/Sync/DisplayContentBounding.swift`; `Sources/HydrangeaMesh/PeerClient.swift`;
`Sources/HydrangeaVault/` `VaultArrivalPolicy.swift`, `VaultEffectivePolicy.swift`, `VaultLocalState.swift`,
`VaultReplicator.swift`, and new `VaultBroker.swift`, `VaultFillRefusal.swift`, `VaultExecutorTransport.swift`,
`VaultFillChecks.swift`, `VaultHandles.swift`, `VaultUsageLedger.swift`, `VaultBreaker.swift`, `VaultTOTPGenerator.swift`,
`VaultExecutorContract.swift`, `VaultExecutorRegistry.swift`; `Sources/HydrangeaVaultExecutorConformance/` (new);
`Sources/HydrangeaVaultTools/` (new); `Sources/HydrangeaNode/Vault/HydrangeaNode+Vault.swift`,
`Sources/HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift` (new), `Sources/HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift`,
`Sources/HydrangeaNode/HydrangeaNode.swift`, `Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift`; the existing test
files `Tests/HydrangeaProtocolTests/VaultAuditFixtureTests.swift`, `Tests/HydrangeaVaultTests/VaultArrivalPolicyTests.swift`,
`Tests/HydrangeaVaultTests/VaultEffectivePolicyTests.swift`, `Tests/HydrangeaVaultTests/VaultSignedEntryFixtureTests.swift`, and
the new test files named above; `fixtures/vault-fill/v1/` (new), `fixtures/vault-audit/v1/`, `fixtures/vault-entry/v1/`
(additions). No app file. No longer written (critic pass): `HostTool.swift`, `ToolEndpoint.swift`,
`ToolEndpointLeaseCoding.swift`, `fixtures/tool-endpoint-lease/v1/`.

*As built (`e93cccff0c`):* the commit also wrote the files named in §6.2.2's as-built note (one app file, `ConnectionHandler.swift`,
`HydrangeaClientRuntime.swift`, `HydrangeaNodeStartLaps.swift`) and did not write `VaultAuthoringBaseTests.swift`.

**Overlap with tenancy T4** (T4's breakdown, tenancy plan §7.2, names these files too): `Sources/HydrangeaMesh/PeerClient.swift`,
`Sources/HydrangeaNode/HydrangeaNode.swift`, `Sources/HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift` and
`Sources/HydrangeaNode/Server/HydrangeaServerBridgeAdapter.swift`. V3's regions in them are the symbols named above; if the two
waves run at once, each part's region is a disjoint symbol and the later wave rebases on the earlier. T4 does not name
`DisplayContentBounding.swift`, `WireMessages.swift` or `PeerTypes.swift`. K0 writes `HydrangeaNodePairing.swift` and
`HydrangeadCore` configuration validation, neither of which V3 writes.

**Licences.** V3 adds no third-party code. TOTP is written from RFC 6238 and RFC 4226 over CryptoKit (already a dependency), and
the RFC's test vectors are facts, not code. The only upstream-licensed code the vault uses is still the public suffix list
snapshot in `HydrangeaPublicSuffixData` (MPL-2.0, its own target), which V3 reads through V1's `VaultOriginMatcher` and does not
change. Nothing needs to move into a separately publishable target.

#### 6.2.6 Log lines and audit events

Every line uses 8-character prefixes for entry, device, executor and session ids and never contains a label, a username, a
secret, a TOTP code, an origin, a handle, an operator `reason` or an attestation's URLs. Origins appear in the audit only as the
salted site digest in `fields` (V3-Q3). Numbers are kept as first written; L3-1 is withdrawn and not reused.

| # | Part | Line |
|---|---|---|
| L3-1 | | *withdrawn 2026-11-14:* after K0 no node distrusts its own `mac` pins, so there is no start-time line |
| L3-2 | P2 | `vault: not confirmed entry <id8> reason needsMac` (a daemon) and `vault: not confirmed entry <id8> reason useAuthoring` (a Mac) |
| L3-3 | P2 | V2's arrival line gains the hold reason: `vault: held entry <id8> v<n> from <sender8> author <author8> <class> <change>[ fields <f>] for <reasons>`, e.g. `... memberDaemon rotation for rotation` |
| L3-4 | P3 | `vault: fill requested entry <id8> session <sess8> executor <exec8> on <host8>` |
| L3-5 | P3 | `vault: filled entry <id8> session <sess8> executor <exec8> fields <f1,f2> mode <fillMode>` |
| L3-6 | P3 | `vault: refused entry <id8 or -> session <sess8> reason <code>[ executor <exec8>]` |
| L3-7 | P3 | `vault: approval requested entry <id8> session <sess8>` and `vault: approval <outcome> entry <id8> session <sess8>`, outcome one of `granted`, `denied`, `timedOut` |
| L3-8 | P3 | `vault: breaker tripped <key> <id8> after <n> misfills` and `vault: breaker resumed <key> <id8>`, `<key>` one of `session`, `entry`, `device` |
| L3-9 | P3 | `vault: handed to operator entry <id8 or -> session <sess8>` |
| L3-10 | P4 | `vault: executor <exec8> registered class <class> tier <tier>` (tier `A`, `B` or `C`) and `vault: executor <exec8> unregistered` |
| L3-11 | P4 | `vault: executor <exec8> refused reason <reason>`, reason one of `unsigned`, `notAdmitted`, `revoked`, `fakeNotAllowed` |
| L3-12 | P4 | `vault: executor <exec8> admitted fingerprint <fp8>` and `vault: executor <exec8> revoked` |
| L3-13 | P6 | `vault fill view: opened by <dev8>`, `vault fill view: refused <dev8> reason <reason>` (`forbidden` or `unsupported`), `vault fill view: closed <dev8> reason <reason>` (`idle`, `ended` or `error`) |
| L3-14 | P6 | `vault fill: host <host8> unreachable reason <reason>`, reason one of `noView`, `noBit`, `timeout` |
| L3-15 | P6 | the node's start timing line gains a `vaultFill` lap |
| L3-16 | P2 | `vault: not committed entry <id8> reason heldContent` (rule A) |

*As built (`e93cccff0c`), the log lines, read from the code.* `<id8>`, `<sess8>`, `<exec8>`, `<host8>` and `<dev8>` are 8-character
prefixes. L3-1 stays withdrawn. L3-17 to L3-20 are numbered in the code's comments; the lines after them had no number, and the
numbers L3-21 to L3-29 are given here, continuing the series (the code's comments do not carry them). A line that differs from
the row above is marked.

| # | Written by | Line as built |
|---|---|---|
| L3-2 | replicator | `vault: not confirmed entry <id8> reason needsMac`, `useAuthoring`, `guest` or `heldChanged` (`heldChanged` is V2's, and `confirmHeldRotation` writes it too) |
| L3-3 | replicator | V2's arrival line with ` for <reasons>` after any ` fields <f>` (the `VaultHeldReason` raw values, comma-separated, in table P3's order) |
| L3-4 | broker | `vault: fill requested entry <id8> session <sess8> executor <exec8> on <host8>` |
| L3-5 | broker | `vault: filled entry <id8> session <sess8> executor <exec8> fields <f1,f2> mode <m>`, `<m>` one of `axSet`, `typePid`, `typeUinput`, `dom`, else `other` |
| L3-6 | broker | `vault: refused entry <id8 or -> session <sess8> reason <code>[ executor <exec8>][ released or possibly released]`: **the suffix is new**, written when the fill box was already sent (finding F1) |
| L3-7 | broker | `vault: approval requested`, `granted`, `denied` or `timedOut` ` entry <id8> session <sess8>` |
| L3-8 | broker | `vault: breaker tripped <key> <id8> after <n> misfills` and `vault: breaker resumed <key> <id8>`, `<key>` one of `session`, `entry`, `device` |
| L3-9 | broker | `vault: handed to operator entry <id8 or -> session <sess8>` |
| L3-10 | registry | `vault: executor <exec8> registered class <class> tier <A, B or C>` (the class is the local executor's own text, not cleaned) and `vault: executor <exec8> unregistered` |
| L3-11 | registry | `vault: executor <exec8> refused reason unsigned`, `notAdmitted`, `revoked` or `fakeNotAllowed` |
| L3-12 | registry | `vault: executor <exec8> admitted fingerprint <fp8>` and `vault: executor <exec8> revoked` (no production caller) |
| L3-13 | fill view | `vault fill view: opened by <dev8>`; `vault fill view: refused <dev8> reason forbidden`, `unsupported` or **`tooManyViews`**; `vault fill view: closed <dev8 or host8> reason idle`, `ended` or `error` (**the host side always writes `ended`**) |
| L3-14 | transport | `vault fill: host <host8> unreachable reason noView`, `noBit` or `timeout` |
| L3-15 | node | the start line's lap `vaultFill` |
| L3-16 | replicator | `vault: not committed entry <id8> reason heldContent` |
| L3-17 | node | `vault fill: broker refused reason exists` (`buildVaultBroker` a second time) |
| L3-18 | fill view | `vault fill view: attest` or `fill` ` <dev8> executor <exec8 or -> workspace <ws or ->` (finding F6) |
| L3-19 | fill view | `vault fill view: declined <dev8> <list, attest, fill, cancel or message> executor <exec8 or -> workspace <ws or -> reason malformed`, `unsupported`, `unknownExecutor`, `executorRefused` or `notYours` |
| L3-20 | fill view | `vault fill view: <dev8> suppressed <n> lines` (the view logs 20 lines per 60 s per opener) |
| L3-21 | broker | `vault: approval not asked entry <id8> session <sess8> after denials` (the denial caps) |
| L3-22 | broker | `vault: second look entry <id8> session <sess8>` |
| L3-23 | broker | `vault: breaker resumed <key> <id8> expired` (an entry or device suspension that lifted by itself) |
| L3-24 | broker | `vault: audit not written entry <id8> session <sess8> kind <kind> released` or `possibly released` |
| L3-25 | broker | `vault: refused entry - session <sess8> reason rateLimited suppressed <n>` (the rate summary) |
| L3-26 | replicator | `vault: evicted entry <id8> copies <n> reason heldCopyCap` |
| L3-27 | replicator | `vault: eviction failed entry <id8> reason heldCopyCap` |
| L3-28 | `ConnectionHandler` | `<peer> sent <kind><subject> with <n> private tool result(s) reduced to their outcome` |
| L3-29 | `ConnectionHandler` | `<peer> sent <kind><subject> with <n> private tool call input(s) reduced to the tool name` |

No line carries a label, a username, a secret, a code, an origin, a handle, an operator `reason` or an attestation's URLs; a
workspace appears in L3-18 and L3-19 only when an executor registered on this host is bound to it.

**Audit events** (new `VaultAuditKind` values; each written through the node's `VaultAuditWriter`, so on the same signed chain).
One set of names for every fill kind: the top-level `requesterDeviceID`, `executorHostDeviceID` and `sessionID` (V2's fields),
`entryID` and `entryVersion` (the version sealed, rule E), and in `fields` only the values `VaultFillAuditFields` spells:
`executor:<id>`, `site:<digest>`, `field:<name>` and, on breaker events, `key:<session|entry|device>`. `isFillEvent` is true for
every kind starting `fill` (`filled` included); `breakerTripped`, `breakerResumed`, `executorAdmitted` and `executorRevoked`
are not (which matters only once a guest receives fill events, T6 or G8; in V3 the channel goes to members only, as in V2).

| Kind | Written when | `reason` | `fields` |
|---|---|---|---|
| `fillRequested` | B4 passed and an attestation is asked for (the kind of V2's `fill-event` fixture) | | `executor:` |
| `filled` | a verified receipt says filled | | `executor:`, `site:`, `field:` per field filled |
| `fillRefused` | any refusal in table B, including a receipt's | the code | `executor:` when one was chosen |
| `fillApprovalRequested`, `fillApproved`, `fillDenied` | B9 | `timedOut` for a timeout | `executor:` |
| `fillHandedToOperator` | `credentials_request_operator` or an operator fallback | | |
| `breakerTripped`, `breakerResumed` | the breaker | the count | `key:` |
| `executorAdmitted`, `executorRevoked` | table X, X4 and X5 | | `executor:` |
| `held` (existing) with `reason = "rotation"` | table P3 holds for a rotation | `rotation` | V2's changed fields |
| `refused` (existing) with `reason = "needsMac"` or `"useAuthoring"` | table L3 | the reason | |

Rate limits: `fillRefused` events share the per-session window of the breaker (at most 10 per session per 10 minutes, then one
summary `fillRefused` with `rateLimited` and the suppressed count, as V2's refusal window does per sender). A `filled` event is
never suppressed.

*As built (`e93cccff0c`), the audit events.* `VaultAuditKind` gains 11 values: `fillRequested`, `filled`, `fillRefused`,
`fillApprovalRequested`, `fillApproved`, `fillDenied`, `fillHandedToOperator`, `breakerTripped`, `breakerResumed`,
`executorAdmitted` and `executorRevoked`. **The last two are never written** (the registry has no audit port, and admission has
no caller before V5). `held` carries the reason `rotation`; `refused` carries `needsMac`, `useAuthoring` or `guest`;
`breakerResumed` carries the reason `expired` for a suspension that lifted by itself (decision x); `commitAuthored` and an arrival
that clears H write `heldSuperseded`. `fillHandedToOperator` is written only by `credentials_request_operator`: the "operator
fallback" of the table above (a fill that falls back to a handoff) is not built. The `fields` values are those of `VaultFillAuditFields` and, new, `stage:released` on a
refusal written after the box was sent (finding F1). The rate limits differ from the frozen "10 per session per 10 minutes":
per session, in the breaker window of 10 minutes, `fillRefused` events for refusals after the entry is known are limited to
10 (`refusalEventsPerWindow`) and, counted on their own, those before it is known (B0, an unknown handle) to 10
(`unresolvedEventsPerWindow`), `fillRequested` to 30 (`requestedEventsPerWindow`) and `fillDenied` to 10
(`approvalEventsPerWindow`); per requesting device, across its sessions, each allowance is 3 times the session's
(`deviceWindowMultiple`). What is over is counted into one summary `fillRefused` event with the reason `rateLimited` and the
`fields` `suppressed=<n>` and, per kind, `fillRefused=<n>`, `fillRequested=<n>` and `fillDenied=<n>` (L3-25). Never limited: a
`filled` event, `fillApprovalRequested` (its card was raised), `breakerTripped`, and every outcome after the box was sent
(findings F1 and F5).

#### 6.2.7 Test plan

**Unit** (both platforms): as listed per part in §6.2.5. Two rules hold for all of them. Arrivals go through `seal`, `open` and
`check` into `VaultReplicator.receive` (the §6.1.12 lesson), never a hand-built `VaultArrival`. Fills go through the broker to
the fake executor and back through a signed receipt, never a hand-built outcome.

**Secrets never appear.** This rule binds every test V3 adds, in every part. Every test that touches a secret uses sentinel
values (`SENTINEL-PASSWORD-7f3a`, a sentinel username, a sentinel TOTP seed), and no test prints, logs or puts a secret in a
failure message or a test name: a failed check names the field or the line number, never the value. A shared helper captures
every log line the replicator, broker, registry and view write, every audit event's canonical bytes, every tool result's JSON,
every `AgentEvent` after `HostMsg.boundingDisplayContent` (the marker reduced), every frame the fill view carries, and the
`String(describing:)` and `dump` of every value a test holds, and fails on any sentinel, its base32 or hex form, or the
current TOTP code. The tools' JSON output is also checked for the username hint's masking (`a***@example.com`) and for the
absence of any origin the request did not name.

**K0 is assumed, not tested here.** K0's own tests (an auto-approving node declines a promotion to `mac`; `hydrangead` refuses
kind `mac` with auto-approve) are the tenancy item's. V3's suites build their nodes with `requireApproval` except where a test
names auto-approve.

**Linux two-node suites** (under `#if !canImport(Network)`, real loopback TCP and the real Noise handshake, each with its own
endpoint as `LinuxVaultReplicationEndToEndTests` builds one; the secrets rule above holds):
- `LinuxVaultRotationHoldEndToEndTests` (P2): a Mac-kind node and a member headless node. A rotation authored by the headless
  node is held on the Mac (`for rotation`) and fills the old secret, with the old version, there; the Mac confirms through
  `VaultAuthoring.confirmed` and `commitAuthored`, its re-signed version reaches the headless node, which applies it as a
  trusted Mac's rotation. A rotation authored by the Mac applies at once on the headless node. The headless node's own
  `confirmHeld` of a third node's held rotation is refused `needsMac`, and the Mac's `confirmHeld` of it is refused
  `useAuthoring`. A held daemon version that narrows and rotates narrows at once on the Mac. A Mac's "Disable now" authored
  while a daemon rotation is held there reaches the headless node with A's secret (rule A).
- `LinuxVaultFillEndToEndTests` (P6): node A (headless, the broker; a client of B) and node B (Mac kind, hosting the fake
  executor and advertising `canHostVaultExecutors`). A standing fill through the view: `listExecutors`, attest, fill, a verified
  receipt, the `filled` audit event on A's chain with its `executor:`, `site:` and `field:` values, the ledger counted once.
  Then: each misfill class refused with nothing released, three of them trip the breaker, and a new session on A for the same
  entry is still refused (the entry key); a target in a workspace outside A's session (`workspaceNotAllowed`, B never asked);
  an executor B unregisters mid-session (`listExecutors` empty, `executorUnreachable`); B with the vault off does not advertise
  the bit and is never opened; a guest pin opening the view is `.forbidden`; a member below control is `.forbidden`; a replayed
  fill message with a used nonce is refused; a fill box captured on the wire does not open with B's identity key (it is sealed
  to the executor); a per-use grant blocks on A's approval port and fills after a grant, and an `allowAlways` answer fills once;
  **clock skew**: B's clock set 10 minutes ahead of A's (the fake stamps its attestation from B's clock) and then 10 minutes
  behind, and a fill still succeeds when the attestation arrives within 2 s of A's send; a delayed attestation (2.5 s by the
  view's test hook) is refused `attestationInvalid` whatever its stamp; the reduced result on A's outbound frames leaves no
  sentinel and no label or origin of `credentials_list`. Golden log lines L3-4 to L3-6, L3-8 and L3-13.

*As built (`e93cccff0c`), the tests.* The two Linux suites are `LinuxVaultRotationHoldEndToEndTests` (3 tests) and
`LinuxVaultFillEndToEndTests` (11 tests); `LinuxVaultReplicationEndToEndTests` (V2's, 6 tests) was edited. Rule K's
`vaultTrustsMacKind(_:)` has a portable node test, `HydrangeaNodeVaultTrustTests` (6 tests; not planned). The suite sizes on the
Mac are in the status paragraph above. The cases of the planned `VaultAuthoringBaseTests.swift` are in `VaultHeldContentTests.swift`.

**What the adversarial review after implementation should try to break.**
1. Get a secret filled from a held version: a daemon's widening or narrowing that also rotates, a sibling, a kept narrowing,
   a kind change. Rule E must hold for every path into `effectiveEntry`.
2. Get a `memberDaemon` rotation applied without a Mac: forge `authorClass` through a pin whose kind changed (hello promotion,
   gossip, a hold ended by rule 9, a re-pairing), on a Mac and on a daemon, with and without auto-approve (K0 must hold: a
   reconnect declaring `mac` to an auto-approving node is declined). Launder it through a Mac: author a narrowing, a "Disable
   now" or a label change on a Mac while the rotation is held there, by every authoring path, and check that no Mac-signed
   version carries the held secret unless it came through `VaultAuthoring.confirmed` (rule A).
3. Replay or redirect a fill: reuse a nonce, swap the attestation digest, fill a different element than attested, a stale
   attestation (over 2 s), a receipt from another executor, an executor record signed by a guest or by an unpinned host.
4. Read a secret back through the broker: the list, the tool error text, an approval title, an audit field, a log line, a
   receipt's `checks`, a `VaultFillPayload` printed by an error path.
5. Exhaust or poison: flood refusals to push `filled` events out of the 20,000-event retention; open many fill views; send a
   `VaultFillOutput.executors` with 10,000 records or oversized strings; a malformed CBOR message at every field.
6. Break session isolation: use a handle from another session or after release; suspend one session and fill from another
   lease of the same session id; escape the breaker by starting new sessions; fill into a workspace of another session, or a
   workspace ID the agent made up (`workspaceNotAllowed`).
7. Confuse origin matching: punycode, trailing dots, `http` with `allowInsecure`, a frame origin that matches with a top origin
   that does not, `ssoOrigins` on the frame.
8. Race: a narrowing ("Disable now"), a binding removed, or `grant.devices`, `grant.executors` or `minTier` narrowed, arriving
   while a fill waits for approval or for the executor (the broker must re-read `effectiveEntry` after B9 and before B10,
   re-run B1 to B4 and B6 to B8, and refuse when it no longer allows the fill).
9. Get a fill approved without a person: auto mode on the session, a remembered "Allow always" from an earlier card, an
   `allowAlways` answer reused for a second fill, an edited input (`updatedInput`) that retargets the fill.
10. Get a vault result past the marker: a CLI that splits or re-wraps the result's text, a result whose marker is not first, a
   fetch path or lane frame that does not pass `boundedForDisplay`, a mirror filled by a path other than the sync wire.
11. Break an older verifier: feed V2's `AuditChainVerifier` every V3 event kind and `fields` value and check no chain is held
   as a gap.

#### 6.2.8 Size

| Part | Eng-days | Why |
|---|---|---|
| P1 wire, fill messages, bit, corpus | 2 | seven signed or canonical types with hand-written coding, a new corpus with stored signatures, the audit field spellings, the bit in two places, the pinned-set update and the V2-verifier test. Unchanged by the critic pass: the two audit fields it no longer adds offset the explicit CBOR shapes |
| P2 decision t, rules E, L3, A, M | 3 | +0.5: rule E over nine fields with `heldContent` required through every call and test, rule A (`authoringBase`, the commit refusal), table L3 from `selfFacts`, the revoked-author rule, two-daemon and laundering tests, the three node accessors. The product shrinks from 96 to 64 cases and no trust input is added, which takes back part of it |
| P3 broker | 4 | +0.5: the workspace check, a breaker with three keys, the check before sealing over B1 to B4 and B6 to B8, B9's rules and their tests, the operator `reason` cleaning, the monotonic attestation age and its skew tests |
| P4 contract, registry, fake, conformance | 1.5 | −1: V0's eleven page cases move to V5 and V6; the skeleton, the protocol cases, the fake and the registry stay; `VaultFillRefusal` and the transport protocol move in (small) |
| P5 tools, private marker, manifest | 1.5 | unchanged: the `HostTool`, `AdvertisedTool` and lease-codec edits and the lease corpus go (−0.5); `VaultPrivateResult`, its hook in `boundedForDisplay` and the wire-level tests come in (+0.5) |
| P6 node, fill view, two-node suite | 2.5 | unchanged: the bit no longer follows registration (simpler); the clock-skew and workspace legs are added to the suite |
| Joint build, review fixes | 1.5 | V2 needed twelve review fixes after its build; this allows one round |
| **Total** | **16** | the critic pass moved 1 day out (to V5 and V6) and added 1 day of rules and tests |

The plan's figure for V3 was 6 (§6, V3 row: broker and tools 2.5, registry and view 2, marker, TOTP, corpus, fake and suite
1.5). The difference, 10 days: decision t and its rules (P2, 3, decided on 2026-11-13, after the estimate), including the
effective-content defect and R13's index; the cross-device fill view with its own two-node suite (the 6 counted the view but no
two-node test; V2's equivalent suite took most of a part); a broker with the workspace check, a three-key breaker and the
check before sealing (P3 grows from the 2.5 counted for broker and tools to 4 for the broker alone); the sentinel harness; and
a review round (V2's six days became a wave with twelve post-review rules; T3 went from 6 to 11.5). V0's page cases, which the
6 counted at 0.5, are no longer V3's: V5 and V6 each gain 0.5 for them (7 to 7.5, 4 to 4.5), where a real page exists. If V3
is accepted at 16, the core estimate of 52 becomes 63 (V3 +10, V5 and V6 +1). K0 is a tenancy item (about 1 day, counted in
Track T, not here). V2 has not been re-estimated either (§6, V2 row).

**Accepted 2026-11-15.** The owner accepted V3 at 16 eng-days against 6 ('Accept; size at breakdown'; platform plan Decisions
table, 'Sizes accepted'), so the core estimate is 63 (it was 52): V3 6 to 16, and V5 7 to 7.5 and V6 4 to 4.5 for the page cases
that moved to them. Each later wave is sized when its breakdown is written; V2 and the other waves are not re-estimated here.

#### 6.2.9 Open points and risks

1. **Auto-approve and kind `mac` (tenancy, not only vault).** Fixed by K0 before V3 (§6.2.3). What remains after K0 is path
   1b of rule K: on an auto-approving node, a device that holds a live pairing code may claim kind `mac` at its first pairing,
   and that node then trusts it as a Mac author (and, as a member Mac sender, its gossip introductions there). The code is the
   operator's consent; the kind is the device's own claim. Accepted under decision t (rule K's last paragraph). If V3 does
   not find K0 in the tree, it does not start.
2. **A held rotation leaves the old password in force.** Under decision t, an unattended bot on a mesh whose Macs are offline
   keeps filling the old password after a daemon rotated it at the site, and the site refuses it. That is the owner's choice
   (decision t); the `held ... for rotation` audit event and line say why.
3. **Lease renewal is V4.** Standing fills stop when the author's `grantLease` lapses (default 7 days), until V4's renewals.
4. **The broker trusts its executor's attestation.** V3 proves the protocol with a fake. Whether a real executor's checks hold is
   V5 and V6, and the conformance suite is only as good as its page model.
5. **A broker that is the executor's host cannot fill** (live views open client to host). V8's relay or gateway G7 decides
   the reverse path.
6. **No production caller.** As with V2, everything V3 builds runs in tests until V4 (daemon) and V7 (app). V4 should follow
   V3 closely so the tools meet a real session.
7. **The index must match `effectiveEntry` exactly.** `VaultEntryMetadata` has every field needed but no unknown-fields flag,
   so the index tracks that itself (§6.2.4, P2). A test compares the index with `effectiveEntry` for every entry after every
   write kind, so the list never shows an entry the fill would refuse as unavailable, or hides one it would fill.
8. **The private marker covers the SDK's records only, and the host's own transcript only from V4 and V7.** Until V4,
   `hydrangead`'s own session log keeps a vault result as the CLI reported it (no production host serves the tools before
   V4, so no such result exists before then). The agent CLI's own transcript (for example Claude's session file in the
   container) contains the tool call and result as the CLI saw them. They carry a handle and an outcome code only, so no
   secret is there, but the label and origins of `credentials_list` are (V3-Q4). The marker rests on the CLI passing the
   result's text through unchanged; a CLI that rewrites tool-result text would defeat the byte-prefix check (adversarial
   item 10), and the reduced form then fails open to the full result on the wire. V7 decides whether the Nucleic side
   withholds labels.
9. **"Allow always" on a per-use card (known limitation until V7).** `ApprovalRequest` does not change (§8), so a phone still
   offers "Allow always" on a fill card. The broker takes it as a single allow (B9); the user is asked again on the next fill
   and may find that confusing. V7 hides the button for `credentials_fill`.
10. **The session's workspaces come from the host.** `HostToolContext.placement` names only the run's own workspace, not the
   VMs a session drives. Until V4 (daemon) and V7/V8 supply a resolver that lists the session's leased VMs, only tests fill.
   A resolver that lists too much widens B4; V4's tests must pin it.

*As built (`e93cccff0c`).* Items 1 to 10 stand as written. Item 1: K0 landed in `04ff42231a` before V3, as stated. Item 6 is the
"nothing is wired" note after §6.2.1's lists. Item 8: the marker is honoured in the shapes the P5 notes list, it is also
forgeable by any tool whose own result starts with it, and it is not applied to `toolCallInputDelta`. Item 10: the session's
workspaces still come from the host (`VaultSessionContext.workspaceIDs`, `setVaultFillHostResolver(_:)`) and only tests supply
them. The open points that arose in the build are in §6.2.11.

#### 6.2.10 Owner questions

**V3-Q1. Withdrawn (2026-11-14).** It asked whether an auto-approving `hydrangead`'s record that a device is a Mac can be
trusted. The supervisor decided it under tenancy rule T3-15 instead, as the tenancy fix K0 (§6.2.3), which is tenancy rule T3-21, reported to the owner:
auto-approve never answers a promotion to `mac`, and `hydrangead` refuses kind `mac` with auto-approve. The question's number
is not reused.

**V3-Q2. Who confirms a held change on a `hydrangead`?** (Open since V2.) *ANSWERED 2026-11-14: (a), the recommended option
(decision u).*
- (a) *Recommended:* the daemon's operator may confirm a held new entry or widening for the daemon's own copy (as V2-D8
  already says), but not a rotation held under decision t: that waits for a Mac to confirm, whose confirmed version then
  applies on the daemon by itself.
- (b) Only a Mac confirms anything. A mesh of daemons alone can then never add an entry or widen one.
- (c) The daemon's operator may confirm anything, rotations included. Weakens decision t to "a person on any member device".

**V3-Q3. Should a fill's audit event name the executor and the site?** *ANSWERED 2026-11-14: (a), the recommended option
(decision v).* Today an event can name the entry, the devices and the
session, but not the executor or the website, so the Mac's audit feed could not say "filled on github.com by the VM on Mac B".
Whatever is added goes inside the event's existing `fields` list, as tagged values (`executor:<id>`, `site:<digest>`), not as
new fields of the event. The reason: a build from before V3 reads an audit event by the fields it knows and checks the
signature over those alone, so a new field would make every such build reject the event and then treat every later event from
that device as missing until its chain restarts. Values in `fields` are signed like any other value, and older builds accept
them.
- (a) *Recommended:* add both, the executor's ID in clear and the site as a digest salted with the entry ID (as the label is
  since V2). A Mac that holds the entry can show the site by matching the digest against the entry's bindings; a device that
  does not hold it learns nothing.
- (b) Add the executor only. The feed shows which executor filled but not where.
- (c) Add the site in clear as well. Every member device that receives the audit (all Macs and member daemons) learns which
  sites each entry is used on, including entries it does not hold.

**V3-Q4. Does `credentials_list` show an entry's label to the agent?** *ANSWERED 2026-11-14: (a), the recommended option
(decision w).* §3.2 says "only if the entry allows", but the entry
model (V1) has no such switch. A label is free text that any member device can change without a confirm (a change of the
label alone applies at once on every receiver), so whatever a label says reaches the agent, and a label can be written to
steer it (prompt injection).
- (a) *Recommended:* show it, cut to 64 characters and stripped of control characters and of markup characters (`<`, `>`,
  `` ` ``, `[`, `]`, `{`, `}`, `|`, `#`, `*`). The agent needs it to choose between two logins on one site, and the site is
  already shown as the entry's origins.
- (b) Show it as it is.
- (c) Never show it; the agent chooses by origin and kind only, and two logins on one site cannot be told apart.
- (d) A per-entry switch, off by default. A new field in the entry format (additive; older builds treat it as unknown, so the
  entry is held and not fillable there until they update) and editor work in V7.

*Added after the build (2026-11-14): four further questions came out of the adversarial reviews and were answered the same day,*
each with the recommended option: **V3-Q5** (what an agent's misfills may switch off: decision x, §10 item 43), **V3-Q6** (what
`credentials_list` shows: decision y, item 44), **V3-Q7** (a second look after a slow approval: decision z, item 45) and **V3-Q8**
(a daemon that deletes an entry and creates a new one: decision aa, item 46). They are recorded in §10, with where the code
implements each.

#### 6.2.11 After the build: supervisor decisions and open points (2026-11-14)

**Supervisor decisions made during the wave (each may be overturned by the owner).** They continue the series V3-D1 to V3-D7,
which are the owner's decisions u to w (the header) and x to aa (§10 items 43 to 46). Each is built as stated.

- **V3-D8.** A held record that a write displaces or removes is kept as a recently-deleted copy on a Mac (the intent of V2-D10;
  review finding R1). `VaultArrivalPolicy.effects` (the `.hold`, `.apply` and `.withdraw` arms), `VaultReplicator.keepsDisplacedHeld`,
  `commitAuthored`, `dismissHeld`.
- **V3-D9.** Such copies are capped at 2 per entry when the held record did not come from a trusted Mac, and a trusted Mac's
  held record is kept as an ordinary copy (findings C1 and fix b). `VaultLocalStore.keepDeleted`, `maxHeldDerivedPerEntry`,
  `VaultParkedRecord.fromHeld` and `heldFromTrustedMac`.
- **V3-D10.** The username hint (`a***@example.com`) is accepted as built: a username may be filled into a plain field that the
  agent can read back in full (B7), so a heavier mask protects nothing more (first review's OQ3). `VaultFillChecks.usernameHint`.
  The code's comment calls this "owner decision of 2026-11-14, D4"; it is recorded here as the supervisor's, because the owner's
  answers on that date were the four of §10 items 43 to 46.
- **V3-D11.** The conformance case `fill-element-changed` reports `passed: true` with a `skipped:` detail for a real executor until
  V5. `HydrangeaVaultExecutorConformance.run`.
- **V3-D12.** The call input of a vault tool is reduced on the display path (§3.4; finding F11). `AgentEvent.boundedForDisplay`,
  `VaultPrivateResult.isVaultToolName`.
- **V3-D13.** The approval card quotes the label and leads with the origin and the app (finding F12). `VaultFillChecks.approvalTitle`.
- **V3-D14.** The associated data binds `fields` and `submit` (finding F6). `VaultFillRequest.additionalData`. **Confirmed by the
  owner 2026-11-15** (decision ab, §10 item 47): the public signature `additionalData(nonce:attestationDigest:entryID:version:fields:submit:)`
  is approved.
- **V3-D15.** A tool result carries no `auditID` (finding F10). `VaultToolOutput.outcome` in `VaultHostTools.swift`.
- **V3-D16.** Executor IDs must be lowercase UUIDs on the wire (the second review's should-fix). `VaultFillMessages.swift`.
- **V3-D17.** The device-wide denial cap applies only to a session that has a denial of its own, with a ceiling of 8 denials for
  every session (the re-review's question; the review of the correction round). `VaultDenialCounts`, `VaultBroker.deniedTooOften`.
- **V3-D18.** A page that changed during a slow approval refuses the fill and does not count as a misfill (the re-review).
  `VaultBroker.attestAndRelease`.
- **V3-D19.** No refusal of the last check (`recheck`, `release`) counts as a misfill, and a changed entry answers
  `entryUnavailable` (finding F10; review fix a). `VaultBroker.recheck`, `release`.
- **V3-D20.** The marker is honoured only in a tool's own result text (the re-review). `VaultPrivateResult.markedText` and
  `markedNativeText`.
- **V3-D21.** The browser allowlist's entries: Safari by its sealed path, Firefox by team ID, two Linux paths, and not Chrome; and
  the Apple platform roots and excluded subtrees read on macOS 27.2. `VaultBrowserAllowlist.production`, `applePlatformRoots`,
  `applePlatformLinkedSubtrees`.
- **V3-D22.** The fill view requires the opener to advertise `canHoldVaultEntries` and allows 4 views per device.
  `HydrangeaVaultFillLimits.maximumViewsPerDevice`, `vaultFillAdmission(of:)` in `HydrangeaNode+VaultFill.swift`.

**Open after V3** (`e93cccff0c`; items 11 to 36, added 2026-11-14, continuing §6.2.9's items 1 to 10; grouped by the wave that
should take them). Items 1 to 10 of §6.2.9 stand.

*V4 (`hydrangead`):*
11. **The marker is in-band.** A tool whose own result text starts with `{"private":true,` is reduced too, and the proper close is
    at the place results are recorded, keyed by the call IDs the host's tool endpoint served: V4 for `hydrangead`'s record (which
    also keeps vault results unreduced until V4 applies `VaultPrivateResult.reduced` there), V7 for the app's transcript (item 26).
12. **`toolCallInputDelta` is not reduced.** It carries a call ID and partial JSON and no tool name, so the name match of V3-D12
    cannot cover it; a backend that streams a call's input shows a vault call's input in pieces on a mirror. Closes with item 11
    (the call IDs).
13. **The ACP decoder drops the tool name.** `ACPDecoder.toolName(forKind:)` (`Plugins/HydrangeaPluginACP/ACPDecoder.swift`) maps an
    MCP tool of kind `other` to `Tool`, so `isVaultToolName` never matches and a vault call's input would not be reduced on ACP
    backends. Predates V3; V4 must keep the raw tool name.
14. **Whether an agent CLI passes an error tool result through unchanged** needs a fixture from a real run: the marker rests on
    it (§6.2.9 item 8).
15. **The approval adapter over a run lease peer** (`RunLeasePeer`): `resolve` always answers `unknownID`, so the timeout path
    retries 40 times at 50 ms for nothing and the card stays open on the lease owner.
16. **A fill that starts after `endSession` proceeds**: whether a released lease reaches the broker is the host's to decide. The
    summary of suppressed audit events is written at the session's next limited event or by `endSession`, which nothing calls in
    V3, and it is lost on a restart.
17. **Nothing reads `hydrangea.vault.enabled`**: B0 uses `VaultBroker.setEnabled(_:)`, which no production code calls.
18. **The host resolver and the node's pins**: a node must pass `hostFacts` and `leaseRenewal` to reach a remote executor and to
    take V4's lease renewals; `buildVaultBroker` does (§6.2.5, P6 as built), and V4's tests must pin the session's workspace list
    (§6.2.9 item 10).

*V5 (macOS guest executor):*
19. **`executorAdmitted` and `executorRevoked` are never written**: admission has no caller before V5, and the registry has no
    audit port.
20. **Tier comes from the record only**, not from the registration plus the workspace's current state at decision time (§3.6;
    finding F7).
21. **What path a real executor reports for Safari**: `/Applications/Safari.app` is refused as a link to the writable volume, and
    the allowlist names the Preboot cryptex path. Needing a real Mac with root: whether root with SIP on can write under the
    CoreTypes firmlink or create siblings on Preboot, and what path `proc_pidpath` reports through a firmlink.
22. **Chrome is not on the allowlist**: its team ID is to be read on a real install, and the owner adds it with a test.
23. **The conformance case `fill-element-changed` is skipped** for a real executor (V3-D11) until V5 fixes the public shape of a
    scripted page; the public shapes of `VaultConformancePage` and `VaultExecutorKeys`, and a public `registerVaultExecutor` on the
    node, are V5's too (§6.2.4, "Beyond §8", item 4).
24. **The two product-named executor classes are inside the package** (`nucleic.macos-guest-ax` and `nucleic.linux-guest-atspi` in
    `VaultExecutorRegistry`), with an entry in the app's `SharedPreferencesRegistry.localKeys` so that its gate passes. They go
    where the executors are registered from the app's side.

*V7 (Nucleic Mac UI):*
25. **A daemon that deletes an entry and creates a new one in its place is accepted** (decision aa), and V7 must show it to the
    person: "new entry from X shortly after X deleted Y". No code in V3 detects the pair.
26. **The marker in the app's transcript** (item 11) and the "Allow always" button on a per-use fill card (§6.2.9 item 9).

*Unassigned:*
27. **`.cancelRun` does not cancel the run** (the plan says it does): it is a denial. Closing it needs the broker to hold a handle
    on the run, or the owner accepts a denial (§10, open for the owner).
28. **The call input of a tool named like one of the three vault tools is reduced whoever serves it**: a tool of another product
    with one of those names has its call input hidden (the commit message says "any tool named `credentials_*`"; the match is on
    the three names only).
29. **The registry logs an executor's class as given by the local executor** (L3-10), not cleaned.
30. **The fill view host's close line always says `reason ended`** (L3-13).
31. **A suspension's 30 minutes do not run while a Mac sleeps**: the monotonic clock pauses in sleep on macOS, so the expiry
    stretches (conservative).
32. **`VaultFakeExecutor` cannot be constructed outside the package** (its `init` is `package`), so a harness outside cannot run
    the suite on the fake.
33. **`@unchecked Sendable` in five places**: `HydrangeaVaultFillProducer`, `HydrangeaVaultFillTransport` and its `Channel`,
    `VaultFirstAnswer` and `VaultFakeExecutor`'s `State`.
34. **Every node with the vault on now advertises `canServeLiveViews`** (the fill view forces it), a wire-visible change for the
    owner to accept.
35. **The V3 estimate of 16 days (§6.2.8) was accepted by the owner on 2026-11-15**; the core total is 63.
36. **Tests outside this change failed under load**: the volume free cache test and
    `HydrangeaSnapshotRestoreTests.aSuccessfulStreamDoesNotWaitForAnOrphanedGrandchild` on Linux, and
    `headlessRunnerReloadsVaultAfterRestartAndMaterializes` and `TraceVMEndpointSecurityWiringTests.aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`
    on the Mac (status, above).

### 6.3 V4 work breakdown (2026-11-15)

**Status: PLANNED, written 2026-11-15, revised after a critic pass; not built.** Written against `nucleic/tidy-coral-lynx-jkxd`
at `23ee276d8` (V3 as `e93cccff0c`, its `package` fix as `5945a33ca`); the critic checked the draft against `5945a33ca`, and every
fact below was re-read at `23ee276d8`, with the file and line where it matters. Paths are under `hydrangea/`. Each part is
dispatched as "implement part Qn of the V4 work breakdown"; an implementer reads §3.2, §3.4, §3.8, §6.2 (as built, with
§6.2.11) and this subsection. Implementers do not build: one worker builds the result on Linux (a scratch container) and on the
Mac, and the `hydrangea` package must pass on both.

The parts are **Q1, Q2, Q4, Q5 and Q6**. Q3 (grant-lease renewal) was in the draft and is moved out of V4 into wave V4b
(§6.3.13; owner question V4-Q1). Log lines continue the series as **L4-n**; owner questions are **V4-Q1 to V4-Q4**; the
supervisor's decisions, which the owner may overturn, are **V4-D1 to V4-D25** (§6.3.12). The draft's own labels (V4-C1 to
V4-C15, Q3, rows O0 to O6, S1 to S6, C1 to C5, A1 to A5, R0 to R10, X8) are not used; the rules below have their own names.

**Order (owner decision j, 2026-11-11; platform plan).** E1 (§4, the Claude placeholder token and the token proxy's inbound
authentication) is built first, right after V3, under its own breakdown. Tenancy wave T5a (steering from the daemon) is planned
between E1 and V4 and adds control tags in the same files as Q1 and Q5. V4 is written against the tree at `23ee276d8`; §6.3.9
lists the files it shares with E1 and T5a and what must be re-read before its parts are dispatched.

#### 6.3.1 What V4 delivers, and what it does not

V4 wires V3 into `hydrangead`: the broker is built on the daemon, the vault tools are registered on its tool endpoint behind
rules that keep them off in production until an executor can be reached, the daemon files vault results reduced, and the
daemon's operator can administer entries and executors from its control socket and a CLI. After V4, on a Linux `hydrangead`,
a person can check each of these:

1. `hydrangead vault add --label <l> --kind webLogin --host <h> ...` creates an entry signed by the daemon. The secret is read
   from the terminal with echo off, or from standard input with `--stdin`; never from an argument. With neither a terminal nor
   `--stdin` the command refuses.
2. `hydrangead vault list` shows each entry's ID prefix, label, kind, username hint (`a***@example.com`), bindings, grant,
   `minTier`, limits, effective lease expiry and who renewed it, and held reasons. No secret, full username or TOTP seed is shown.
3. `vault edit`, `vault disable` ("Disable now") and `vault delete` each write one signed version or tombstone that replicates
   as V2 and V3 define. An edit that removes a device from `delivery` is a withdrawal and may change nothing else (table VE).
4. On a second daemon that holds the entry, `vault held` lists a held new entry or widening (and says when its author has been
   removed); `vault confirm <id>` and `vault dismiss <id>` act on it. A rotation held under decision t answers
   `refused: needsMac` and stays held (decision u).
5. `vault executors` lists the executors this daemon knows (local, awaiting admission, admitted, revoked); `vault executors
   approve <id> --fingerprint <fp>` and `vault executors revoke <id>` admit and revoke, and both now write their audit event
   (table X, X6).
6. `vault resume session|entry|device <id>` lifts a breaker suspension; `vault audit` pages through this daemon's signed audit
   events with the chain verified.
7. Only the daemon's own user, connected as a client that holds the `operator` right, reaches any vault verb (rule VC1). A
   group client gets `clientNotApproved` and does not see fill cards in its listings (VC7).
8. `"vault": {"enabled": false}` in the configuration, after a restart (the daemon never reloads its configuration), refuses
   every fill `vaultDisabled` and offers no vault tool; entries keep replicating.
9. `hydrangead control session events` and the stored transcript (`<state>/sessions`) of a daemon session hold vault results
   reduced to their outcome (table VS).

**What V4 does not deliver, and the wave that does.**
- **No real fill from a daemon session before V8.** A daemon session's fillable workspaces are empty in V4 (rule VW: the only
  workspace the tree attaches to a session is the session's own container, `HydrangeadSessionController.swift:190, 282`, and a
  fill into the agent's own container is what owner decision 3 forbids). V8 adds the VMs leased to a session (drill D1's
  cross-host leg). The fill path runs end to end only in the Linux suites, against the fake executor bound to a named test
  workspace through a test seam.
- **The tools are dark in production until an executor is reachable.** Row VO4 offers them only when rule VW's set reaches an
  executor that `admits` accepts; with VW empty, no production daemon session is offered `credentials_list` or
  `credentials_fill` in V4.
- **No lease renewal (V4b, §6.3.13).** A standing grant fills until the `grantLease.expiresAt` its author wrote. **A standing
  grant that a daemon authored cannot be used on that daemon until V4b:** the author writes `grantLease.renewedBy` as itself,
  and B2 refuses a lease renewed by the broker's own device (`VaultGrantEvaluator.swift:129-131`), so it fills only on other
  devices until another member renews it. Per-use entries are unaffected. Tests use the broker's `leaseRenewal` parameter, or
  write a renewal item (§6.3.7).
- `credentials_request_operator` is not offered by `hydrangead` (a daemon has no person to hand over to; V4-D15). V8 and
  gateway G7 decide the handoff path.
- No vault tools for a session started over the mesh, an unowned session, or a session restored from an earlier run (row VO3;
  the daemon cannot tell who started a mesh session, `HydrangeadNodeControl.swift:85-91`, the source device stops at
  `HydrangeaServerBridgeAdapter.swift:700-707`). Recorded for tenancy T5 and V8 (§10).
- No answer to a fill card from the mesh or a phone (VC5): only a local control client satisfying VC1 answers one. V7.
- The Mac side (authoring, confirming, the audit feed, the per-use card UI) is V7. Replicating a daemon's audit stays deferred
  (V2-D2).
- The breaker's counts and the usage ledger are in memory and reset on a daemon restart (V4-D16).
- The two product-named executor classes stay as they are; they are decided in V5 (§10, "Open for the owner after V3").

**Drills within reach.** D6 for daemon receivers: `vault held` and `vault confirm` on a daemon without `autoAccept`, and a
widening authored on one member daemon held on another (the Mac halves wait for V7). D5's broker-side legs that need no
renewal, in the Linux suite with the fake executor: a narrowing or "Disable now" refusing `grantDisabled`, a hard expiry
refusing `grantHardExpired`. D5's lease legs wait for V4b; D1 to D4 and D7 for V5, V5b and V8.

#### 6.3.2 Inventory against the code at `23ee276d8`

T = V4 touches it, R = V4 relies on it without changing it. Lines are at `23ee276d8`.

| File | Symbol | T/R | What is there, and what V4 does |
|---|---|---|---|
| `Sources/HydrangeaVault/VaultBroker.swift` | `VaultSessionContext.workspaceIDs` (73-76) | R | "the VMs it leased to the session for computer use, plus the run's own placement when that is `.vm(spec)`": a container placement is not in the set. Rule VW follows it |
| same | `endSession(_:)` (316-322) | R | records an end only while a fill of that session is in flight; a fill that enters afterwards is not affected. Rule VL closes the gap without changing it |
| same | `init` (247-279), `recheck` (761-802), `release` (811-) | T (Q2) | a `leaseLive` parameter; one synchronous check after `recheck`'s last `await` (the re-read of the entry, 798-800) and one in `release` before the seal (`let now`, 830) (rule VL) |
| same | `setEnabled(_:)` (285-287), `approvalToolName` (138, `"credentials_fill"`) | R | VO1; VC4, VC5 and VC7 identify a fill card by this name |
| `Sources/HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift` | `advertisesCanHostVaultExecutors` (133-142) | R (finding) | true on every node with the vault on, whether or not an executor exists; the app gives its node a vault. So the bit cannot gate the tools (row VO4) |
| same | `buildVaultBroker(approvals:operatorHandoff:)` (195-245) | T (Q2) | throws `.vaultOff` (vault off, no committed identity) and `.brokerExists` (a second call); reads `allowsFakeExecutor` once, at line 230. Gains `leaseLive:` |
| same | `vaultBroker()` (248-252) | R | answers nil after an identity change or a restart of the fill service: rule VO0 never caches the broker |
| same | `vaultFillRegistry()` (270-289) | T (Q2) | builds `VaultExecutorRegistry(...)` with no audit port; passes one at `init` (X6) |
| same | `setAllowsFakeVaultExecutorForTesting(_:)` (586), `setVaultBrowsersForTesting(_:)` (588) | T (Q2) | internal: `HydrangeadCoreTests` cannot reach them. Become `package` |
| `Sources/HydrangeaVault/VaultExecutorRegistry.swift` | `init` (76-86), `admit` (240-251), `revoke` (256-265), `register`/`replace` (93-114) | T (Q2) | no audit port (V3 open point 19); L3-10 prints the class as given (point 29). X6, X7 |
| `Sources/HydrangeaVault/VaultReplicator.swift` | `confirmHeld(_:expecting:)` (1096-1135) and `dismissHeld(_:)` (1137-) answer `Bool`; `confirmRefusal(lends:)` (1389-1393) is private | T (Q2) | the reason of a refusal is logged but not returned. Typed variants (V4-D10) |
| same | `authoringBase(_:)` (437), `heldAuthorRemoved(_:)` (449), `commitAuthored` (922), `commitWithdrawal` (1065), `effectiveMetadata` (259), `entryIndex` (267), `localView` (457) | R | the admin API's reads and writes |
| `Sources/HydrangeaVault/VaultAuthoring.swift` | `create` (33), `newVersion` (47), `withdrawal(of:removing:heldClock:)` (98-110), `deletion(of:)` (120) | R | a withdrawal removes exactly one device (line 102); table VE |
| `Sources/HydrangeaVault/VaultArrivalPolicy.swift` | the `grantLease` comparison (346-348) | R (finding) | a later lease expiry is a widening: an edit that refreshes the lease is held on every receiver (V4-D11) |
| `Sources/HydrangeaVault/VaultGrantEvaluator.swift` | step 3 (127-132) | R (finding) | `lease.renewedBy != context.brokerDeviceID`: a lease the broker's own device wrote or renewed refuses `grantLeaseExpired` |
| `Sources/HydrangeaVault/VaultLocalState.swift` | `VaultLocalStateKey.lease(_:)` (38), `lease(for:)` (419), `writeItem` (472) | R | the renewal item and its reader; nothing in production writes it (V4b) |
| `Sources/HydrangeaVault/VaultEntry.swift` | `ssoOrigins: [String]` (444), `VaultLimits.window` (320), `VaultGrantLease` (373) | R | the admin API's model |
| `Sources/HydrangeaVaultTools/VaultHostTools.swift` | `make(broker:session:)` (50-82) | T (Q6) | needs the broker at construction and a synchronous session resolver; tools register once. A lazy overload (V4-D9) |
| `Sources/HydrangeaVaultTools/VaultApprovalAdapter.swift` | `port(over:emit:now:)` (37-80) | T (Q6) | over a `RunLeaseApprovalProxy` the dismissal retries 40 × 50 ms for nothing (V3 open point 15). A routing port (table VA) |
| `Sources/HydrangeaProtocol/Vault/VaultPrivateResult.swift` | `prefix`, `bare`, `isVaultToolName`, `isMarked`, `reduced(_:)`, `reducedCallInput` | R | table VS uses them; the three result shapes are those of `markedText(in:)` (186-198) |
| `Sources/HydrangeaProtocol/Approval.swift` | `ResponderLabel.compose` (120-123) | R (finding) | keeps `fingerprintLength = 8` characters; `ConnectionHandler.responderLabel()` (385-389) passes 16 characters of the device ID, so a label carries 8. Not an identity (VC5) |
| `Sources/HydrangeaMesh/ConnectionHandler.swift` | `.approvalRespond` (1122-1135) | R | a mesh answer reaches `resolveOwnedApproval` when the peer serves tree approvals and `respondToApproval` otherwise |
| `Sources/HydrangeadCore/Node/HydrangeadNodeControl.swift` | `respondToApproval`, `resolveOwnedApproval` (57-65), private `resolve` (67-71); `startChat` (85-91) | T (Q5) | both answer paths reach `resolve`; VC5 goes there. `startChat` has no source device |
| `Sources/HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift` | `HydrangeadApprovalBrokers.broker(for:)` (40-47), `end(_:reason:)` (69-73) | T (Q4) | `broker(for:)` creates a broker when none exists, so a lookup through it brings an ended session back. A lookup that does not create (V4-D8). `agentEnvironment` (87-175) is E1's, not V4's |
| `Sources/HydrangeadCore/HydrangeadDaemon.swift` | `init` (tool server with `approvals: { brokers.broker(for: $0) }`, 109-123); `start()` (`node.start()` 316, `toolServer.listen` 330, the client registry 331-335); `stop()` (382-); `releaseClientLease(token:)` (494-501); `leaseForClient` (478-491) | T (Q4) | on the daemon's endpoint the approval broker is always an `InMemoryApprovalBroker`; the client registry is built after the tool server listens |
| `Sources/HydrangeadCore/Runtime/HydrangeadSessionController.swift` | `record(_:for:_:)` (434-457); `stop(_:)` (530-556); `endAgent` (561-574); `interrupt(_:)` (370-373); `snapshot`, `summaries` (673-695) | T (Q4) | files every event as the backend reported it; table VS and the end hooks go here |
| `Sources/HydrangeadCore/Workspaces/HydrangeadWorkspaceHost.swift` | `HydrangeadSessionTable.attach(workspace:to:)` (55) | R | called only at `HydrangeadSessionController.swift:190` and `:282`, each with the session's own container |
| `Sources/HydrangeadCore/Control/HydrangeadControlEndpoint.swift` | `.leaseOpen` (308-329: `.host` placement only, 312-316); `.approvals`, `.approvalsQuery` (340-348); `.approvalResolve` (349-365); `.sessionEvents` (442-451); `approvals(scope:...)` (523-531); welcome's `verbs` from `ControlRequest.tags.dropFirst()` (264) | T (Q5) | the ownership check of `.approvalResolve` is skipped when the approval is not among the outstanding ones (351-353) |
| `Sources/HydrangeadCore/Control/HydrangeadControlServer.swift` | `POST /v0/approvals/resolve` (128-145) | R | the legacy v0 socket (`control.legacyV0`, off by default; 0600, the daemon's own user only) resolves any approval. Documented, not changed (VC6) |
| `Sources/HydrangeadCore/Clients/HydrangeadClientRegistry.swift` | `mayAdministerClients` (91); `context(of:)` (325); `owner(of:)` (413); `claim` (418); legacy rights (114) | R | VC1 is `mayAdministerClients`: approved, the daemon's own uid, `operator`. A legacy client of the daemon's own user holds `operator`, so the CLI qualifies when run as that user |
| `Sources/HydrangeadCore/Node/HydrangeadVaultDelegate.swift` | `vaultPublishAudit` (40) | T (Q4) | answers true and keeps nothing. Answering false makes the writer keep and re-offer every event, up to `maximumUnpublished` 1,024 (`VaultAudit.swift:115`) |
| `Sources/HydrangeadCore/Configuration/HydrangeadConfiguration.swift` | `init(from:)` (533-565) | T (Q4) | unknown keys are ignored; no `vault` section |
| `Sources/HydrangeadCore/Runtime/HydrangeadSessionPlacement.swift` | `containerSpec(for:worktree:backend:home:)` (106-128) | R | the session container's mounts and relayed sockets: where a test asserts that the control socket is not mounted |
| `Sources/HydrangeadCore/Control/HydrangeadMeshWords.swift` | `HydrangeadMeshWords` | R | the pattern for a `package` CLI parser in `HydrangeadCore`, testable without the executable |
| `Sources/HydrangeadControl/ControlEnvelope.swift` | `ControlRequest.tags` (28, 83-91), `ControlReply.tags` (29, 169-177) | T (Q1) | |
| `Sources/HydrangeadControl/ControlMessages.swift` | `ControlNodeStatus` (334-), `ControlErrorCode` (1024-1052) | T (Q1) | no new error code (table VF) |
| `Sources/HydrangeadControl/ControlClient.swift` | `HydrangeadControlClient` (13), `send(_:)` (84) | R | Q1 adds methods in a new file |
| `Tests/HydrangeadControlTests/ControlFixtureVectors.swift` | the `welcome` vector (160-165) | T (Q1) | built from `ControlRequest.tags.dropFirst()`: a new tag changes `reply/welcome`'s bytes |
| `fixtures/hydrangead-control/v1/README.md` | Layout (21-50), the change rules (70-79) | T (Q1) | "a new tag the daemon lists in `welcome.verbs`" stays version 1; T1 and T4 regenerated `reply/welcome` for theirs |
| `Plugins/HydrangeaPluginACP/ACPDecoder.swift` | the call events (114-121, 157-165), `toolName(forKind:rawName:)` (209-212) | T (Q6) | `toolName` (Grok's extension of ACP, line 41) is kept only when `GrokToolNames` knows it; any other `other` call is named `Tool`, so `isVaultToolName` never matches (V3 open point 13) |
| `Plugins/HydrangeaPluginACP/ACPBackend.swift` | the permission path (676-677) | R | calls the same `toolName(forKind:rawName:)`; it must keep `Tool` (fail-safe for approval), so Q6 changes only the event decoder |
| `Sources/HydrangeaToolServer/Tools/HostTool.swift` | `HostToolContext` (`token`, `emit`, `cancelRun`), `HostTool.offered` (decided once, at lease time) | R | |
| `Sources/HydrangeaToolServer/Server/ToolEndpointServer.swift` | `register(_:)` (72), `session(forToken:)` (84), `.cancelRun` on a gated tool calls `context.cancelRun` (471-473) | R | how every other tool's card cancels the run on the daemon |
| `Package.swift` | `HydrangeadCore` (610-617), `HydrangeadCoreTests` (619-625) | T (Q4) | no vault module in either |
| `Sources/NucleicCore/` | | not touched | V4 writes no app file (the draft's X8 is dropped) |

#### 6.3.3 Rules

Every rule that spans a wait says what is read before and after it. Every lock below is an `NSLock` held for a few
statements and never across an `await`.

**Table VO: which leases are offered `credentials_list` and `credentials_fill` (Q4).** The daemon registers both tools once,
on its `ToolEndpointServer`, before it listens. A tool's `offered` predicate is synchronous and decided once per lease
(`HostTool.offered`); it is `HydrangeadVaultHost.offers(_:)`, the conjunction below, read from the host's snapshot under its
lock. It does no I/O.

| # | Condition | Why |
|---|---|---|
| VO0 | the host's last attempt obtained a broker (`brokerReady`) | the vault can turn on late: after `vaultKeyWait` (3 s) the vault stays off until the key read returns, and nothing signals that it came on. The host polls (rule VO0 below) |
| VO1 | `configuration.vault.enabled` | the kill switch (§3.8). Off also calls `setEnabled(false)` on every broker the host obtains, so a lease that already holds the tools refuses `vaultDisabled` |
| VO2 | the lease's placement is `.container(_)`, or the test seam `treatsPlacementAsContainer` is set | an agent on the host runs as the daemon's user and can read its 0600 secret files; a vault there protects nothing and adds an oracle. Control-socket leases are `.host` only (`HydrangeadControlEndpoint.swift:312-316`), hence the seam |
| VO3 | the session is in the host's operator set (marked by Q5 when a client satisfying VC1 starts it with `sessionStart` or claims it new with `leaseOpen`, in this daemon run), **and** its owner (`clients.owner(of:)`, then `context(of:)`) still satisfies VC1 at lease time | mesh-started, unowned and restored sessions get none: the daemon cannot tell who started a mesh session (§6.3.1). The registry is reached through a closure bound after it is built (`HydrangeadDaemon.swift:331-335`); unbound, VO3 fails |
| VO4 | rule VW's set for the session meets `executorWorkspaces`: the workspaces of local registry records that `admits` accepts | §3.8: no tools without an admitted executor. In V4 the only records are local; there is no connected-peer arm, because every Mac with the vault on advertises `canHostVaultExecutors` |
| VO5 | the tool is `credentials_list` or `credentials_fill` | `credentials_request_operator` is never registered by `hydrangead` (V4-D15) |

*Rule VO0, the broker.* `HydrangeadVaultHost.broker()` never keeps a broker: each call reads `node.vaultBroker()`; when it is
nil, it applies the test seams (`setAllowsFakeVaultExecutorForTesting`, `setVaultBrowsersForTesting`, both before the build,
because the broker reads `allowsFakeExecutor` once), calls `buildVaultBroker(approvals:operatorHandoff:leaseLive:)` with the
routing port (table VA), `operatorHandoff: nil` and the host's `leaseLive`, catches `.brokerExists` (then reads
`vaultBroker()` again) and `.vaultOff` (answers nil). On every broker it returns it first calls `setEnabled(enabled)`. After a
build it registers the seam's executors (`registerVaultExecutor`) and refreshes `executorWorkspaces`. A poll task calls it
every 5 s while `brokerReady` is false and every 60 s once true (an identity change makes `vaultBroker()` nil), and updates
the snapshot; it stops in `stop()`. Logged L4-2 on a change.

*`executorWorkspaces` refresh.* Read after the daemon's own calls only: after a build, after a seam registration, and after
`vault executors approve` and `revoke` (Q5 calls `vaultHost.refreshExecutors()`). For each record of
`registry.localRecords(workspaceID: nil)` (every local record), `admits(record, hostFacts: nil, hostTrustedMac: false,
allowsFake: <seam>)` is asked; the workspaces of those it admits are the new `executorWorkspaces`, and `anyWorkspace` is true
when an admitted record has no `workspaceID` (such an executor serves any workspace on this host, `VaultExecutorRegistry.swift:127-128`).
Both are written under the lock in one assignment. VO4 holds when `W(S)` is not empty and (`anyWorkspace` or `W(S)` meets
`executorWorkspaces`).

**Rule VW: a daemon session's fillable workspaces (B4; Q4).** For a session S whose call arrives on a lease with placement P:
`W(S) = seam.workspaces(S) − {own(P)}`, where `own(.container(spec)) = spec.name`, `own(.vm(spec)) = spec.name` and
`own(.host)` is nothing. No other source is read in V4: the tree attaches only the session's own container to a session
(`HydrangeadSessionController.swift:190, 282`), which W excludes, so in production `W(S)` is empty. V8 adds the VMs leased to
S. The host resolver passed to `setVaultFillHostResolver` answers the daemon's host ID for a workspace in some live session's
`W` and nil for anything else; `vaultFillHost(for:)` already falls back to a local executor bound to exactly that workspace,
and the broker asks the resolver only for workspaces in the session's own set.

`VaultSessionContext` on a daemon: `sessionID` = the lease's session; `requesterDeviceID` = the daemon's host ID; `product` =
`"hydrangead"` (the endpoint's `implementationName`); `leaseToken` = `HostToolContext.token`; `workspaceIDs` = `W(S)`.

**Rule VL: a fill whose lease ended (Q2 and Q4; closes V3 open point 16).** The broker gains a synchronous predicate
`leaseLive: @Sendable (String) -> Bool`, keyed by `VaultSessionContext.leaseToken`, default `{ _ in true }` (every other
host keeps V3's behaviour). It is checked:
- in `recheck`, after its last `await` (the re-read of the entry, `latest == entry`) and before `Checked` is built: false
  refuses `entryUnavailable`. Nothing that suspends is added after it, so the invariant stated at `VaultBroker.swift:793-797` stands;
- in `release`, after the `sessionRefusal` check and before `let now` and the seal: false cancels the nonce and refuses
  `entryUnavailable`, `countsMisfill: false`, as the `sessionHasEnded` branch beside it does. `release` still suspends
  nowhere on the path to the send.

The daemon's predicate is `HydrangeadVaultHost.leaseLive(_:)`: true exactly when the token is in `liveTokens` (under the lock).
The session resolver the tools call (Q4) does, in order: (1) under the lock, insert `token → S` into `liveTokens` (refusing
with L4-12 `tooManyLeases` beyond 4,096 tokens); (2) `await toolServer.session(forToken: token) == S`, else remove the token
and answer nil (the tool answers `vaultDisabled`, L4-12 `leaseEnded`); (3) build the context. `sessionEnded(S)`, called after
`toolServer.endSession(S)` on every end path (listed below), removes every token of S under the lock, then calls
`broker?.endSession(S)` (nonces, the refusal summary) and drops S's table-VS memory and operator mark. What each step reads
before and after its wait: an end before step 2 is seen by step 2 (the binding is gone); an end after step 1 removes the token,
so `recheck` or `release` sees false. No ring of ended tokens is kept, so an old token never reads as live again.

End paths that call `sessionEnded`: `HydrangeadSessionController.endAgent` (after `toolServer.endSession`), each branch of
`stop(_:)` that calls `toolServer.endSession`, and `HydrangeadDaemon.releaseClientLease(token:)`. `stopAll` reaches `endAgent`.

**Table VS: what the daemon files for a vault call (Q4; closes V3 open points 11 and 12 for `hydrangead`).** Applied as the
first statement of `HydrangeadSessionController.record(_:for:_:)`, before the `openToolCalls` bookkeeping, the log, the store
and the snapshots read the event. Two inputs, both in the host, under its lock:
- **The served-text ledger.** Q4's tool wrapper records the exact text of every result the two tools return (refusals and
  invalid input included) against the session, before the handler returns. An entry lives 10 minutes and is never consumed
  by a match. At most 64 per session and 1,024 across sessions; past either cap the oldest goes first (counted `evicted`).
- **The call memory.** Each call ID the session's events name, with the name it was seen with. At most 256 per session and
  4,096 across sessions, 10 minutes; the oldest goes first.

A result "matches" when its content, in one of the three shapes `VaultPrivateResult` reads (the content itself as a string; a
text block of a list of blocks; a text block of an object's `content` list), has a text byte-equal to an unexpired ledger
entry of the same session. First matching row wins:

| # | Event | Filed as | Counted |
|---|---|---|---|
| VS1 | a `toolResult` that matches | `VaultPrivateResult.reduced(result)`; `toolCallID` and `isError` kept | `reduced` |
| VS2 | a `toolResult` of a call ID remembered with a name `isVaultToolName` accepts | content replaced by `VaultPrivateResult.bare`, `isError` kept | `unmatched` |
| VS3 | a `toolResult` of a call ID remembered with a name `isVaultToolName` rejects, with a text that starts with `VaultPrivateResult.prefix` (in the three shapes) | one U+0020 space before each such text, so neither the wire check nor a later reader takes it for a vault result | `demarked` |
| VS4 | `toolCallStarted` or `toolCallCompleted` | remembered (call ID, name); when `isVaultToolName(name)`, its input is `VaultPrivateResult.reducedCallInput` | |
| VS5 | `toolCallInputDelta` of a call ID remembered as a vault call | `partialJSON` becomes the empty string | |
| VS6 | anything else, including a `toolResult` of an unknown call ID, a `raw` and an `error` event | unchanged | |

Residuals, stated: a `toolResult` of a call ID the memory never saw or evicted, whose text matches no unexpired ledger entry,
is filed as received (VS6); if it is marked, the stateless wire reduction (`boundedForDisplay`) still reduces it on every
outbound frame and control reply, but at rest it is unreduced. A call whose name an agent CLI rewrote so that
`isVaultToolName` rejects it keeps its input at rest and on the wire; its result is still reduced by VS1. A
`toolCallInputDelta` that arrives before its call's name is filed unchanged. The counts are logged as L4-3.

**Table VC: the control socket and the mesh (Q5).** VC1 is the critic's C1, decided as owner question V4-Q2's default.

| # | Who | May | Otherwise |
|---|---|---|---|
| VC1 | any vault verb (the 13 tags of §6.3.4, Q1) | only a client with `mayAdministerClients` (approved, the daemon's own uid as the kernel reports it, `operator`; `HydrangeadClientRegistry.swift:91`) | `clientNotApproved`; L4-6 |
| VC2 | the read verbs (`vaultList`, `vaultHeld`, `vaultExecutors`, `vaultAudit`) | as VC1 (labels are sensitive, §3.2) | as VC1 |
| VC3 | bodies that carry a secret (`vaultAdd`, `vaultEdit` with a secret or TOTP) | as VC1. The endpoint never logs a vault request body; an error message names a field from table VF's closed list, never a value | as VC1 |
| VC4 | `approvalResolve` | the endpoint looks the approval up once among `brokers.outstanding()`. Found and a fill card (`toolName == VaultBroker.approvalToolName`): only a VC1 client. Not found: a client that is not VC1 gets `.approvalResolved(outcome: .unknownID)` and nothing is resolved (today the ownership check is skipped when the lookup finds nothing, `HydrangeadControlEndpoint.swift:351-353`); a VC1 client goes on as today | `clientNotApproved` for a fill card; L4-8 |
| VC5 | an answer over the mesh (`respondToApproval` and `resolveOwnedApproval`, which both reach the private `resolve`) | refused for a fill card (found among `brokers.outstanding()` with that tool name), whoever the peer is; no prefix matching of the responder label in V4. Not found or not a fill card: as today | throws `HydrangeadNodeControlError.unsupported("credentials_fill approval over the mesh")` (an existing case: no public change); L4-8 with the approval ID prefix only |
| VC6 | the legacy v0 socket (`HydrangeadControlServer`, `control.legacyV0`, off by default) | resolves any approval, fill cards included, as today: only the daemon's own user reaches its 0600 socket, which is the VC1 user. Documented in the usage text and the corpus README, not changed | |
| VC7 | listings to a client that is not VC1 | `approvals` and `approvalsQuery` leave out fill cards; `sessionEvents` leaves out `approvalRequested` events of fill cards (an `approvalResolved` keeps its ID, decision and `decidedBy`); `status` sets `vaultEntries` only for a VC1 client | |

**What holds after VC7 (the draft's C2, restated).** On the control socket only a VC1 client reads a fill card's title or any
vault verb's answer; other clients see vault results only as table VS filed them. On the mesh, every peer the node serves a
session's snapshot and events to receives a fill card as the broker built it: its title (`VaultFillChecks.approvalTitle`: the
attested top origin, the app, the label cleaned and cut to 64 characters, the workspace) and its input (workspace ID and field
names). V3 does not reduce fill cards on the wire (`DisplayContentBounding` withholds only approvals too deep to send), and V4
does not change the wire. Recorded for V7 (§10).

**Table VA: the approval port on a daemon (Q6 writes it, Q4 supplies the route).** The daemon builds the broker's port with
`VaultApprovalAdapter.routing(_:log:now:)`. Per request it asks the route for `request.sessionID`: the session's existing
broker (`HydrangeadApprovalBrokers.existingBroker(for:)`, which never creates one), the `emit` and `cancelRun` of the
session's last vault call (`HostToolContext`), recorded by Q4's wrapper.

| # | Case | The port |
|---|---|---|
| VA1 | no route (the session ended, or never had a broker) | answers `.deny(reason: "noSession")` at once, raises no card; L4-4 |
| VA2 | a person answers `.cancelRun` | returns `.cancelRun` (the broker refuses `approvalDenied`, B9), then in a new task calls the route's `cancelRun`: the lease's `HostToolContext.cancelRun` (the backend interrupts its turn, as `ToolEndpointServer` does for every gated tool's card, lines 471-473), or, when the context has none (`leaseForClient` leases), `HydrangeadSessionController.interrupt(_:)` with its error ignored; L4-5. Under owner question V4-Q3's default |
| VA3 | the wait is cancelled (B9's timeout) | as `port(over:)`: resolves the card `.deny(reason: "timedOut")` by `vault.timeout`, retrying at most 40 × 50 ms while the answer is `.unknownID` |
| VA4 | any other answer | returned unchanged |

`port(over:)` keeps its signature and, over a `RunLeaseApprovalProxy`, answers `.deny(reason: "runLease")` at once without a
dismissal loop (hygiene for V3 open point 15). On the daemon's endpoint the broker is always an `InMemoryApprovalBroker`
(`HydrangeadDaemon.swift:120`), so neither that branch nor the draft's O4 and A2 can fire there; they are dropped.

**Table VE: what the admin API writes (Q2).** Every write is logged L4-9 and audited by the replicator as V2 and V3 do.

| # | Verb | Writes |
|---|---|---|
| VE1 | create | `VaultAuthoring.create`, then `commitAuthored`. A `standing` grant gets `grantLease = {expiresAt: now + leaseDays, renewedBy: self}`, `leaseDays` 1 to 7, default 7; `perUse` and `disabled` get none. `limits.window` nil |
| VE2 | edit without a removal from `delivery` | built on `authoringBase(id)` (rule A) with `newVersion(of:heldClock:)`; `expectVersion` must equal the base's version, else `versionChanged`. Fields absent from the body stay as they are; `limits.window` is always kept; `grantLease` is kept unless `leaseDays` is given, then it becomes `{now + leaseDays, self}`, **a widening** (`VaultArrivalPolicy.swift:346-348`) held on every receiver until confirmed there. The CLI's help for `--lease-days` says so |
| VE3 | edit whose `delivery` drops exactly one device and changes nothing else | `withdrawal(of:removing:heldClock:)` on the authoring base, then `commitWithdrawal` |
| VE4 | edit that drops a device together with any other change, or drops more than one | refused `oneWithdrawalAlone` (a withdrawal removes one device, `VaultAuthoring.swift:102`) |
| VE5 | disable | a new version with `grant.mode = .disabled` (a narrowing: applies at once everywhere) |
| VE6 | delete | `vaultDeleteLocally(id)`, then `effectiveMetadata(id)` is read again: not nil refuses `notDeleted` (the function returns nothing on failure) |
| VE7 | confirm | `confirmHeldChecked(id, expecting: order)`, the order parsed from the `heldToken` that `vault held` printed. A held rotation on a daemon refuses `needsMac`. V4 never calls `confirmHeldRotation` (a Mac's path, V7); on a Mac the admin API refuses `useAuthoring` |
| VE8 | dismiss | `dismissHeldChecked(id)` |
| VE9 | admit | "does not match" means: the executor ID is listed among `awaitingAdmission()` or the local records with a `fingerprint` other than the given one: `fingerprintMismatch`. An ID listed nowhere: `unknownExecutor` (no blind admission). Revoked here: `executorRevoked`. Else `registry.admit` |
| VE10 | revoke | `registry.revoke` (final) |
| VE11 | resume | `broker.resumeSession`, `resumeEntry` or `resumeDevice`; no broker: `vaultOff` |

`heldToken` is the `VaultOrder` in text: `<version>-<clock.ms>-<clock.counter>-<clock.deviceID>`, the three numbers in decimal
(`clock.ms` may be negative), parsed by splitting at the first three `-` (a device ID may contain `-`); built and parsed only in
`HydrangeaNode+VaultAdmin.swift`. A token that does not parse is `invalid(field: "heldToken")`.

**Table VF: from a refusal to a control reply (Q5; the critic's M10).** No new `ControlErrorCode`.

| Source | Reply |
|---|---|
| a body that does not decode | `error` `malformed` (the codec, as today) |
| `VaultAdminError.invalid(field:)`, the field one of `label`, `kind`, `secret`, `username`, `totp`, `bindings`, `ssoOrigins`, `delivery`, `grant`, `limits`, `leaseDays`, `entryID`, `executorID`, `fingerprint`, `heldToken`, `key`, `entry` (the codec's `validate`) | `error` `invalidRequest`, message `invalid <field>` |
| `VaultAdminError.nodeNotRunning` | `error` `nodeUnavailable` |
| `VaultAdminError.refused(r)`, `r` a `VaultAdminRefusal` | `vaultDone(ControlVaultDone(outcome: "refused", reason: r.rawValue))` |
| VC1 to VC4 | `error` `clientNotApproved` |
| success of a write verb | `vaultDone(outcome: "done")`, or the reply the verb names (§6.3.4) |

`VaultAdminRefusal`'s cases are closed: `vaultOff`, `notFound`, `versionChanged`, `heldChanged`, `nothingHeld`, `needsMac`,
`useAuthoring`, `guest`, `heldContent`, `noAuthoring`, `oneWithdrawalAlone`, `unknownExecutor`, `fingerprintMismatch`,
`executorRevoked`, `storeFailed`, `notDeleted`. The CLI prints `refused: <reason>` and exits 1.

**Table X additions (Q2).**

| # | Change |
|---|---|
| X6 | `admit` and `revoke` write `executorAdmitted` and `executorRevoked` with `executor:<id>` in `fields` (`VaultFillAuditFields.executor`), through an audit port passed to `VaultExecutorRegistry.init` (closes V3 open point 19) |
| X7 | L3-10 prints the executor's class only when it matches `[a-z0-9.-]{1,64}`, else `-` (closes V3 open point 29) |

**The CLI: `hydrangead vault` (Q5).** It connects as `HydrangeadControlClient.connect(path:client: "hydrangead vault", ...)`,
a legacy name, so it qualifies for VC1 only when run as the daemon's own user; the usage text says so.

| Subcommand | Verb |
|---|---|
| `vault list` | `vaultList` |
| `vault add --label <l> --kind <k> (--host <h> [--registrable] [--port <p>] [--path <p>] [--insecure] \| --app-bundle <id> [--team <t>] \| --app-exec <path> [--atspi-name <n>])... [--sso <origin>]... [--username] [--totp] [--grant standing\|perUse\|disabled] [--device <id>]... [--executor <class-or-id>]... [--deliver <id>[:auto]]... [--min-tier A\|B\|C] [--per-hour n] [--per-day n] [--concurrent n] [--not-after <ISO 8601>] [--lease-days 1-7] [--stdin]` | `vaultAdd` |
| `vault edit <id> --expect <version> [the add flags] [--rotate] [--clear-username] [--clear-totp] [--remove-device <id>]` | `vaultEdit` |
| `vault disable <id>`, `vault delete <id> [--yes]` | `vaultDisable`, `vaultDelete` |
| `vault held`, `vault confirm <id> <heldToken>`, `vault dismiss <id>` | `vaultHeld`, `vaultConfirm`, `vaultDismiss` |
| `vault executors`, `vault executors approve <id> --fingerprint <fp>`, `vault executors revoke <id>` | `vaultExecutors`, `vaultExecutorApprove`, `vaultExecutorRevoke` |
| `vault resume session\|entry\|device <id>` | `vaultResume` |
| `vault audit [--after <seq>] [--limit n]` | `vaultAudit` |

The secret, and with `--username` the username and with `--totp` the seed, are read by `HydrangeadSecretPrompt`: from the
terminal with `ECHO` cleared (`tcsetattr`, restored on every exit path and on SIGINT), or with `--stdin` one value per line
from standard input; with no terminal and no `--stdin`, refused. `--rotate` reads a new secret the same way. `vault delete`
asks `delete <id8>? [y/N]` on a terminal unless `--yes`. Help for `--lease-days` on `edit`: "a later expiry is a widening:
every other holder holds the new version until it is confirmed there".

#### 6.3.4 Frozen interfaces between parts

Parts are written in parallel against these declarations. Access is `package` unless marked `public`; every `public` one is
listed in §8 ("V4, proposed"). Every type is `Sendable`. Codable in `HydrangeadControl` is hand-written in the style of
`ControlMessages.swift`: fixed string keys equal to the property names, optionals omitted when nil, open strings decoding any
value. The isolation of each boundary is stated beside it.

**Q1: control protocol (`HydrangeadControl`; public, proposed under §8 item 8).**

```swift
// Sources/HydrangeadControl/ControlVaultMessages.swift (new). Every struct: public, Codable, Sendable, Equatable, memberwise
// public init with nil defaults for optionals.
public struct ControlVaultBinding {
    public var type: String                 // "web" | "app" (open), as VaultBinding's wire key
    public var scheme: String?; public var host: String?; public var port: Int?; public var path: String?
    public var match: String?               // "exactHost" | "registrableDomain"
    public var allowInsecure: Bool?
    public var platform: String?            // "macOS" | "linux"
    public var bundleID: String?; public var teamID: String?; public var executable: String?; public var atspiName: String?
}
public struct ControlVaultDelivery { public var deviceID: String; public var autoAccept: Bool }
public struct ControlVaultGrant {
    public var mode: String                 // "standing" | "perUse" | "disabled"
    public var devices: [String]; public var executors: [String]; public var minTier: String; public var products: [String]?
}
public struct ControlVaultLimits {          // no window: an edit keeps the entry's `limits.window` (table VE2)
    public var perHour: Int; public var perDay: Int; public var concurrent: Int; public var notAfter: Date?
}
/// `description`, `debugDescription`: "ControlVaultSecret(redacted)"; `customMirror`: no children.
public struct ControlVaultSecret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var field: String                // "password" | "token" | "value"
    public var value: String                // at most VaultSecret.maxValueBytes (4,096) UTF-8 bytes
}
/// As ControlVaultSecret: "ControlVaultTOTP(redacted)", no children.
public struct ControlVaultTOTP: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var seedBase32: String; public var algorithm: String; public var digits: Int; public var period: Int
}
/// As ControlVaultSecret: "ControlVaultAdd(redacted)", no children (the label and the username are sensitive too).
public struct ControlVaultAdd: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var label: String; public var kind: String; public var username: String?
    public var secret: ControlVaultSecret; public var totp: ControlVaultTOTP?
    public var bindings: [ControlVaultBinding]; public var ssoOrigins: [String]?
    public var delivery: [ControlVaultDelivery]; public var grant: ControlVaultGrant; public var limits: ControlVaultLimits
    public var leaseDays: Int?              // standing only; 1...7; nil = 7
}
/// As ControlVaultSecret: "ControlVaultEdit(redacted)", no children.
public struct ControlVaultEdit: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var entryID: String; public var expectVersion: UInt64
    public var label: String?; public var username: String?; public var clearUsername: Bool?
    public var secret: ControlVaultSecret?; public var totp: ControlVaultTOTP?; public var clearTOTP: Bool?
    public var bindings: [ControlVaultBinding]?; public var ssoOrigins: [String]?
    public var delivery: [ControlVaultDelivery]?   // the whole new list; table VE2 to VE4 decide what a change is
    public var grant: ControlVaultGrant?; public var limits: ControlVaultLimits?
    public var leaseDays: Int?              // given: a widening (table VE2)
}
public struct ControlVaultEntryRef { public var entryID: String }
public struct ControlVaultConfirm { public var entryID: String; public var heldToken: String }
public struct ControlVaultEntry {
    public var entryID: String; public var version: UInt64; public var label: String; public var kind: String
    public var usernameHint: String?; public var hasTOTP: Bool
    public var bindings: [ControlVaultBinding]; public var ssoOrigins: [String]?; public var delivery: [ControlVaultDelivery]
    public var grant: ControlVaultGrant; public var limits: ControlVaultLimits
    public var leaseExpiresAt: Date?; public var leaseRenewedBy: String?   // the effective lease
    public var authorDeviceID: String?; public var held: [String]?          // held reasons, nil when nothing is held
}
public struct ControlVaultEntries { public var entries: [ControlVaultEntry] }   // at most 1,000, by label then ID
public struct ControlVaultHeldItem {
    public var entryID: String; public var heldToken: String; public var version: UInt64; public var reasons: [String]
    public var authorDeviceID: String?; public var authorRemoved: Bool; public var changedFields: [String]
}
public struct ControlVaultHeld { public var items: [ControlVaultHeldItem] }
public struct ControlVaultExecutor {
    public var executorID: String; public var executorClass: String; public var tier: String
    public var hostDeviceID: String; public var workspaceID: String?; public var fingerprint: String
    public var state: String                // "local" | "awaitingAdmission" | "admitted" | "revoked" (open)
}
public struct ControlVaultExecutors { public var executors: [ControlVaultExecutor] }
public struct ControlVaultExecutorApprove { public var executorID: String; public var fingerprint: String }
public struct ControlVaultExecutorRef { public var executorID: String }
public struct ControlVaultResume { public var key: String; public var id: String }   // key: "session" | "entry" | "device"
public struct ControlVaultAuditQuery { public var after: UInt64?; public var limit: Int? }   // limit 1...500, default 100
public struct ControlVaultAuditEvent {
    public var seq: UInt64; public var at: Date; public var kind: String
    public var entryID: String?; public var entryVersion: UInt64?; public var labelDigest: String?; public var reason: String?
    public var fields: [String]?; public var peerDeviceID: String?; public var authorDeviceID: String?
    public var requesterDeviceID: String?; public var executorHostDeviceID: String?; public var sessionID: String?
}
public struct ControlVaultAuditPage {
    public var events: [ControlVaultAuditEvent]; public var next: UInt64; public var verified: Bool; public var gaps: Int
}
public struct ControlVaultDone { public var outcome: String; public var reason: String? }   // "done" | "refused" (open)

// ControlEnvelope.swift. ControlRequest gains these cases, and `tags` appends their tags in this order after the last tag
// present when Q1 is dispatched (today "meshDiff"; T5a may add tags first, §6.3.9):
//   case vaultList, vaultAdd(ControlVaultAdd), vaultEdit(ControlVaultEdit), vaultDisable(ControlVaultEntryRef),
//        vaultDelete(ControlVaultEntryRef), vaultHeld, vaultConfirm(ControlVaultConfirm), vaultDismiss(ControlVaultEntryRef),
//        vaultExecutors, vaultExecutorApprove(ControlVaultExecutorApprove), vaultExecutorRevoke(ControlVaultExecutorRef),
//        vaultResume(ControlVaultResume), vaultAudit(ControlVaultAuditQuery)
//   tags: "vaultList", "vaultAdd", "vaultEdit", "vaultDisable", "vaultDelete", "vaultHeld", "vaultConfirm", "vaultDismiss",
//         "vaultExecutors", "vaultExecutorApprove", "vaultExecutorRevoke", "vaultResume", "vaultAudit"
// ControlReply gains, appended to its `tags` in this order:
//   case vaultEntries(ControlVaultEntries), vaultEntry(ControlVaultEntry), vaultHeld(ControlVaultHeld),
//        vaultExecutors(ControlVaultExecutors), vaultAudit(ControlVaultAuditPage), vaultDone(ControlVaultDone)
//   Replies: vaultList → vaultEntries; vaultAdd, vaultEdit, vaultDisable → vaultEntry; vaultHeld → vaultHeld;
//   vaultExecutors → vaultExecutors; vaultAudit → vaultAudit; every other verb, and every refusal, → vaultDone.
// ControlMessages.swift, ControlNodeStatus: `public var vaultEntries: Int?`, last init parameter (default nil), omitted when
//   nil; set only for a VC1 client (VC7). The status line prints `vaultEntries=<n>` when it is present and non-zero (§3.8).

// Sources/HydrangeadControl/ControlClient+Vault.swift (new): on HydrangeadControlClient, each through `send(_:)`, throwing
// the reply's ControlError on `.error` and `ControlError(code: .failed, ...)` on any other unexpected reply:
public func vaultList() async throws -> ControlVaultEntries
public func vaultAdd(_ body: ControlVaultAdd) async throws -> ControlVaultReplyEntry
public func vaultEdit(_ body: ControlVaultEdit) async throws -> ControlVaultReplyEntry
public func vaultDisable(_ entryID: String) async throws -> ControlVaultReplyEntry
public func vaultDelete(_ entryID: String) async throws -> ControlVaultDone
public func vaultHeld() async throws -> ControlVaultHeld
public func vaultConfirm(_ body: ControlVaultConfirm) async throws -> ControlVaultDone
public func vaultDismiss(_ entryID: String) async throws -> ControlVaultDone
public func vaultExecutors() async throws -> ControlVaultExecutors
public func vaultApproveExecutor(_ body: ControlVaultExecutorApprove) async throws -> ControlVaultDone
public func vaultRevokeExecutor(_ executorID: String) async throws -> ControlVaultDone
public func vaultResume(_ body: ControlVaultResume) async throws -> ControlVaultDone
public func vaultAudit(_ query: ControlVaultAuditQuery) async throws -> ControlVaultAuditPage
/// An entry, or the refusal that took its place.
public enum ControlVaultReplyEntry: Sendable, Equatable { case entry(ControlVaultEntry), refused(ControlVaultDone) }
```

**Q2: node admin API, typed confirm and dismiss, registry audit, rule VL in the broker (`HydrangeaVault`, `HydrangeaNode`).**

```swift
// Sources/HydrangeaVault/VaultReplicator.swift (actor VaultReplicator), new, after dismissHeld:
package enum VaultHeldActionRefusal: String, Sendable, Equatable, CaseIterable {
    case nothingHeld, heldChanged, needsMac, useAuthoring, guest, storeFailed
}
/// Table L3 as confirmHeld decides it; nil = confirmed. confirmHeld(_:expecting:) becomes `== nil` of this, with the
/// same log lines and audit events.
package func confirmHeldChecked(_ id: UUID, expecting order: VaultOrder) async -> VaultHeldActionRefusal?
/// Table L's dismiss; nil = dismissed. dismissHeld(_:) becomes `== nil` of this.
package func dismissHeldChecked(_ id: UUID) async -> VaultHeldActionRefusal?

// Sources/HydrangeaVault/VaultExecutorRegistry.swift (actor VaultExecutorRegistry): init gains a last parameter
//   audit: @escaping @Sendable (VaultAuditDraft) async -> UInt64? = { _ in nil }
// admit(_:fingerprint:) and revoke(_:) become `async throws` and, after the store write, await audit(...) with kind
// executorAdmitted / executorRevoked, fields [VaultFillAuditFields.executor(executorID)] (X6). Every existing caller is
// outside the actor and already writes `try await` (VaultBrokerTests, VaultExecutorRegistryTests), so none changes.

// Sources/HydrangeaVault/VaultBroker.swift (actor VaultBroker): init gains a last parameter
//   leaseLive: @escaping @Sendable (String) -> Bool = { _ in true }      // synchronous; rule VL
// HydrangeaNode+VaultFill.swift (actor HydrangeaNode):
package func buildVaultBroker(
    approvals: VaultApprovalPort?, operatorHandoff: VaultOperatorPort?,
    leaseLive: @escaping @Sendable (String) -> Bool = { _ in true }
) async throws -> VaultBroker
package func setAllowsFakeVaultExecutorForTesting(_ value: Bool)          // was internal
package func setVaultBrowsersForTesting(_ browsers: VaultBrowserAllowlist)  // was internal

// Sources/HydrangeaNode/Vault/HydrangeaNode+VaultAdmin.swift (new; extension of actor HydrangeaNode)
package struct VaultAdminDraft: Sendable {
    package var label: String; package var kind: VaultEntryKind; package var username: String?
    package var secret: VaultSecret; package var totp: VaultTOTP?
    package var bindings: [VaultBinding]; package var ssoOrigins: [String]
    package var delivery: [VaultDelivery]; package var grant: VaultGrant
    package var perHour: Int; package var perDay: Int; package var concurrent: Int; package var notAfter: Date?
    package var leaseDays: Int?             // standing only; 1...7; nil = 7
}
package struct VaultAdminChange: Sendable {
    package var label: String?; package var username: String??; package var secret: VaultSecret?; package var totp: VaultTOTP??
    package var bindings: [VaultBinding]?; package var ssoOrigins: [String]?; package var delivery: [VaultDelivery]?
    package var grant: VaultGrant?
    package var perHour: Int?; package var perDay: Int?; package var concurrent: Int?; package var notAfter: Date??
    package var leaseDays: Int?
}
package enum VaultAdminRefusal: String, Sendable, Equatable, CaseIterable {
    case vaultOff, notFound, versionChanged, heldChanged, nothingHeld, needsMac, useAuthoring, guest, heldContent,
         noAuthoring, oneWithdrawalAlone, unknownExecutor, fingerprintMismatch, executorRevoked, storeFailed, notDeleted
}
/// Names a field from table VF's closed list or a refusal; never a value.
package enum VaultAdminError: Error, Sendable, Equatable {
    case nodeNotRunning
    case invalid(field: String)
    case refused(VaultAdminRefusal)
}
package struct VaultAdminEntry: Sendable, Equatable {
    package var metadata: VaultEntryMetadata
    package var usernameHint: String?       // VaultFillChecks.usernameHint (V3-D10)
    package var effectiveLease: VaultGrantLease?
    package var heldReasons: [String]       // empty when nothing is held
}
package struct VaultAdminHeld: Sendable, Equatable {
    package var entryID: UUID; package var heldToken: String; package var version: UInt64; package var reasons: [String]
    package var authorDeviceID: String?; package var authorRemoved: Bool; package var changedFields: [String]
}
package struct VaultAdminExecutor: Sendable, Equatable {
    package enum State: String, Sendable { case local, awaitingAdmission, admitted, revoked }
    package var record: VaultExecutorRecord; package var state: State
}
extension HydrangeaNode {
    package func vaultAdminEntries() async throws(VaultAdminError) -> [VaultAdminEntry]
    package func vaultAdminCreate(_ draft: VaultAdminDraft) async throws(VaultAdminError) -> VaultAdminEntry      // VE1
    package func vaultAdminEdit(_ id: UUID, expecting version: UInt64, _ change: VaultAdminChange)
        async throws(VaultAdminError) -> VaultAdminEntry                                                         // VE2-VE4
    package func vaultAdminDisable(_ id: UUID) async throws(VaultAdminError) -> VaultAdminEntry                  // VE5
    package func vaultAdminDelete(_ id: UUID) async throws(VaultAdminError)                                       // VE6
    package func vaultAdminHeld() async throws(VaultAdminError) -> [VaultAdminHeld]
    package func vaultAdminConfirm(_ id: UUID, heldToken: String) async throws(VaultAdminError)                   // VE7
    package func vaultAdminDismiss(_ id: UUID) async throws(VaultAdminError)                                      // VE8
    package func vaultAdminExecutors() async throws(VaultAdminError) -> [VaultAdminExecutor]
    package func vaultAdminAdmit(_ executorID: String, fingerprint: String) async throws(VaultAdminError)         // VE9
    package func vaultAdminRevokeExecutor(_ executorID: String) async throws(VaultAdminError)                     // VE10
    package func vaultAdminResume(key: String, id: String) async throws(VaultAdminError)                         // VE11
    package static func heldToken(_ order: VaultOrder) -> String
    package static func parseHeldToken(_ text: String) -> VaultOrder?
}
```

`vaultAdminExecutors` lists local records (`local`, or `admitted` once admitted), `awaitingAdmission()` records, and the
admitted and revoked items of the local store; it asks no other host in V4. `vaultAdminEntries` reads `entryIndex()` and, per
entry, `effectiveMetadata`, the effective lease (`VaultEffectivePolicy.effectiveLease` on the effective entry with
`lease(for:)`) and `localView` for held reasons; it never decodes a secret beyond what `effectiveEntry` does for the lease.

**Q4: daemon vault host (`HydrangeadCore`).**

```swift
// Sources/HydrangeadCore/Vault/HydrangeadVaultHost.swift (new). Final class, @unchecked Sendable: every stored var behind one
// NSLock, never held across an await (as HydrangeadDaemon does).
final class HydrangeadVaultHost: @unchecked Sendable {
    init(node: HydrangeaNode, enabled: Bool, toolServer: ToolEndpointServer, brokers: HydrangeadApprovalBrokers,
         controller: HydrangeadSessionController, hostID: String, seams: HydrangeadVaultTestSeams,
         auditLog: HydrangeadVaultAuditLog?, log: @escaping @Sendable (String) -> Void)
    func install() async throws             // registers credentials_list and credentials_fill (VO5); starts the VO0 poll
    func bindClients(_ ownerSatisfiesVC1: @escaping @Sendable (SessionID) -> Bool)   // after the registry exists (VO3)
    func markOperatorSession(_ id: SessionID)                // Q5 calls it (VO3)
    func broker() async -> VaultBroker?                      // rule VO0; never kept
    func refreshExecutors() async                            // VO4
    func sessionEnded(_ id: SessionID) async                 // rule VL
    func stop() async
    nonisolated func offers(_ request: ToolEndpointRequest) -> Bool                  // table VO, from the snapshot
    nonisolated func leaseLive(_ token: String) -> Bool                              // rule VL
    nonisolated func stored(_ event: AgentEvent, session: SessionID) -> AgentEvent   // table VS
    var entryCount: Int { get async }                        // ControlNodeStatus.vaultEntries; 0 with the vault off
}
package struct HydrangeadVaultTestSeams: Sendable {
    package var treatsPlacementAsContainer = false           // VO2
    package var workspaces: (@Sendable (SessionID) -> Set<String>)? = nil   // rule VW; nil = none
    package var allowsFakeExecutor = false                   // applied before the broker is built (VO0)
    package var browsers: VaultBrowserAllowlist? = nil       // applied before the broker is built
    package var executors: [any HydrangeaVaultExecutor] = [] // registered after the build
    package init()
}
// Sources/HydrangeadCore/Vault/HydrangeadVaultTranscript.swift (new; pure)
struct HydrangeadVaultTranscriptState {      // held inside the host's lock
    static let ledgerPerSession = 64, ledgerTotal = 1_024, memoryPerSession = 256, memoryTotal = 4_096
    static let lifetime: TimeInterval = 600
    mutating func served(_ text: String, session: SessionID, at: Date)
    mutating func end(_ session: SessionID)
}
enum HydrangeadVaultTranscript {
    enum Note: Equatable { case reduced, unmatched, demarked }
    /// Table VS, rows VS1 to VS6, first match.
    static func stored(_ event: AgentEvent, session: SessionID, state: inout HydrangeadVaultTranscriptState, now: Date)
        -> (AgentEvent, Note?)
}
// Sources/HydrangeadCore/Vault/HydrangeadVaultAuditLog.swift (new). Final class, @unchecked Sendable, one NSLock.
final class HydrangeadVaultAuditLog: @unchecked Sendable {
    static let maximumEvents = 20_000
    static let maximumAge: TimeInterval = 7_776_000      // 90 days
    init(path: String)                      // <stateDirectory>/vault/audit.log, file 0600, directory 0700
    func append(_ payload: Data) -> Bool    // one length-prefixed VaultAuditEvent.encodedCastPayload(); trims past a bound
    func page(after: UInt64, limit: Int) -> (events: [VaultAuditEvent], next: UInt64, verified: Bool, gaps: Int)
}
// HydrangeadRuntimeHost.swift, class HydrangeadApprovalBrokers (lock-protected):
package func existingBroker(for session: SessionID) -> InMemoryApprovalBroker?   // never creates (VA1)
// HydrangeadConfiguration.swift: `package var vault: Vault`, key "vault", absent = Vault();
//   package struct Vault: Codable, Sendable, Equatable { package var enabled: Bool = true }
// HydrangeadSessionController.swift (actor HydrangeadSessionController):
package func setVaultHooks(
    stored: (@Sendable (AgentEvent, SessionID) -> AgentEvent)?,     // synchronous, called inside record (table VS)
    sessionEnded: (@Sendable (SessionID) async -> Void)?)           // awaited on every end path (rule VL)
// HydrangeadVaultDelegate: gains `let auditLog: HydrangeadVaultAuditLog?`; vaultPublishAudit appends and answers true
//   whatever append answers (a false answer would make the writer keep and re-offer the event); a failed append is L4-11.
// HydrangeadDaemon (final class, lock-protected): `var vaultHost: HydrangeadVaultHost? { get }` (internal);
//   `package func setVaultTestSeams(_ seams: HydrangeadVaultTestSeams)`, before start() only.
```

**Q6: the lazy tools, the routing port, the ACP event name (`HydrangeaVaultTools`, `HydrangeaPluginACP`).**

```swift
// Sources/HydrangeaVaultTools/VaultHostTools.swift, a second make; make(broker:session:) stays for V3's tests:
package static func make(
    broker: @escaping @Sendable () async -> VaultBroker?,                       // nil: refused(.vaultDisabled), marked
    session: @escaping @Sendable (HostToolContext) async -> VaultSessionContext?, // nil: refused(.vaultDisabled), marked
    offered: @escaping @Sendable (ToolEndpointRequest) -> Bool,
    served: (@Sendable (HostToolContext, String) -> Void)? = nil   // every result's exact text, before the handler returns
) -> [HostTool]                             // the same three tools, names, schemas and `approvalGated: false`
// Sources/HydrangeaVaultTools/VaultApprovalAdapter.swift:
package struct VaultApprovalRoute: Sendable {
    package var broker: any HydrangeaApprovalBroker
    package var emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)?
    package var cancelRun: (@Sendable () async -> Void)?
    package init(broker: any HydrangeaApprovalBroker,
                 emit: (@Sendable (AgentEvent.Kind, _ nativeType: String?) -> Void)?,
                 cancelRun: (@Sendable () async -> Void)?)
}
extension VaultApprovalAdapter {
    /// Table VA.
    package static func routing(
        _ route: @escaping @Sendable (SessionID) async -> VaultApprovalRoute?,
        log: @escaping @Sendable (String) -> Void,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> VaultApprovalPort
}
// Plugins/HydrangeaPluginACP/ACPDecoder.swift: a new static, used only where the decoder names a call (lines 121 and 165):
package static func eventToolName(forKind kind: String, rawName: String?) -> String
//   rawName when VaultPrivateResult.isVaultToolName(rawName), else toolName(forKind:rawName:). toolName(forKind:rawName:),
//   which ACPBackend's permission path calls (ACPBackend.swift:677), does not change. `package` on the public ACPDecoder:
//   its only callers are the decoder's own two call sites, so it adds no public surface.
```

#### 6.3.5 The parts

Regions are named by symbol. "New file" means the part owns the whole file. Where two parts edit one file they own disjoint
symbols. No part writes an app file. Paths are under `hydrangea/`.

**Q1: control protocol, client, corpus.** Starts at once; needs nothing.

| File | Region Q1 owns |
|---|---|
| `Sources/HydrangeadControl/ControlVaultMessages.swift`, `ControlClient+Vault.swift` | new files |
| `Sources/HydrangeadControl/ControlEnvelope.swift` | the new `ControlRequest` and `ControlReply` cases, their `tags` entries (appended), `tag` arms and coding arms only |
| `Sources/HydrangeadControl/ControlMessages.swift` | `ControlNodeStatus.vaultEntries` (property, init parameter, coding) only |
| `Tests/HydrangeadControlTests/ControlVaultMessagesTests.swift` | new file |
| `Tests/HydrangeadControlTests/ControlFixtureVectors.swift` | the vault vectors, appended in tag order; nothing else (the `welcome` vector already reads `ControlRequest.tags`) |
| `Tests/HydrangeadControlTests/ControlFixtureTests.swift` | pinned names and counts only, if it pins them |
| `fixtures/hydrangead-control/v1/` | 13 request and 6 reply vectors (`.cbor.hex` and `.json` each, 38 files); `reply/welcome.cbor.hex` and `.json` regenerated (their `verbs` end with the 13 vault tags); the Layout counts (28 to 41, 29 to 35) and an appended section in `README.md`. Every other existing vector stays byte-identical |

Builds the bodies, cases, client methods and corpus; the redaction conformances. Tests: a round trip of every body and tag;
each vector byte-equal both ways; an unknown vault tag from a newer daemon decodes as unknown; `String(describing:)`, `dump`
and `Mirror` of `ControlVaultSecret`, `ControlVaultTOTP`, `ControlVaultAdd` and `ControlVaultEdit` holding a sentinel show no
sentinel (a failure names the type, not the value); the add and edit vectors carry the fixed text `FIXTURE-NOT-A-SECRET`, a
corpus constant, never a test sentinel; `git diff --stat` of the corpus shows only the new files, the two welcome files and the
README.

Must not touch: every `HydrangeadCore` file, `ControlCodec.swift`, `HydrangeadControl.swift`, any existing vector but welcome.

**Q2: node admin API, typed confirm and dismiss, registry audit, rule VL in the broker, node seams.** Starts at once; needs
nothing.

| File | Region Q2 owns |
|---|---|
| `Sources/HydrangeaNode/Vault/HydrangeaNode+VaultAdmin.swift` | new file |
| `Sources/HydrangeaNode/Vault/HydrangeaNode+VaultFill.swift` | `buildVaultBroker` (the `leaseLive` parameter and its pass-through); `vaultFillRegistry()` (the `audit:` argument); the access of `setAllowsFakeVaultExecutorForTesting` and `setVaultBrowsersForTesting` (internal to `package`) only |
| `Sources/HydrangeaVault/VaultBroker.swift` | `init` (the `leaseLive` parameter and stored property); in `recheck`, one statement between the `latest` guard and `return .success`; in `release`, one guard after the `sessionRefusal` check |
| `Sources/HydrangeaVault/VaultReplicator.swift` | `confirmHeld`, `dismissHeld`, `confirmRefusal(lends:)`, and the new `VaultHeldActionRefusal`, `confirmHeldChecked`, `dismissHeldChecked` only |
| `Sources/HydrangeaVault/VaultExecutorRegistry.swift` | `init` (the `audit` parameter), `admit`, `revoke` (X6), the two `log("vault: executor ... registered class ...")` lines in `register` and `replace` (X7) |
| `Tests/HydrangeaNodeTests/HydrangeaNodeVaultAdminTests.swift`, `Tests/HydrangeaVaultTests/VaultHeldActionTests.swift`, `VaultBrokerLeaseLiveTests.swift`, `VaultExecutorRegistryAuditTests.swift` | new files |

Tests: create, edit, withdrawal, disable and delete through the admin API, each into a second replicator through the sealed
path (`seal`, `open`, `check`, `receive`; §6.1.12); `versionChanged`; an edit while a daemon rotation is held carries A's
secret (rule A, through `authoringBase`); VE4 for a removal plus a label change and for two removals; VE2's `leaseDays` arrives
held on a receiver as a widening, and an edit without it keeps the lease byte for byte; VE6 refuses `notDeleted` when the
tombstone did not land (an instrumented node); every row of table L3 through `confirmHeldChecked`, including `needsMac` on a
daemon and `heldChanged`, and that `confirmHeld` still answers the same `Bool` with the same log lines; VE9's four outcomes;
X6's two events with `executor:` on the chain; X7 with a class carrying markup and one of 65 characters; rule VL: a fill whose
predicate turns false while it waits for approval refuses `entryUnavailable` at `recheck`, one that turns false between
`recheck` and `release` (a test hook on the predicate) refuses there with no box sent, and the default predicate changes no V3
test; the sentinel scan over every log line, error and description.

Must not touch: `VaultAuthoring.swift`, `HydrangeaNode+Vault.swift` (Q2 calls its internal functions), any other region of
the four files above, any `HydrangeadCore` file, `Package.swift`.

**Q4: daemon vault host.** Written at once; compiles after Q2 and Q6.

| File | Region Q4 owns |
|---|---|
| `Package.swift` | `HydrangeadCore`'s dependencies gain `HydrangeaVault` and `HydrangeaVaultTools`; `HydrangeadCoreTests` gains `HydrangeaNode`, `HydrangeaVault`, `HydrangeaVaultTools` and `HydrangeaVaultExecutorConformance`. Nothing else |
| `Sources/HydrangeadCore/Vault/HydrangeadVaultHost.swift`, `HydrangeadVaultTranscript.swift`, `HydrangeadVaultAuditLog.swift` | new files, new directory |
| `Sources/HydrangeadCore/Node/HydrangeadVaultDelegate.swift` | the whole file |
| `Sources/HydrangeadCore/Node/HydrangeadNodeDelegates.swift` | the statement that builds `HydrangeadVaultDelegate` (it gains the audit log) only |
| `Sources/HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift` | `HydrangeadApprovalBrokers`: the new `existingBroker(for:)` only. Not `agentEnvironment` (E1) |
| `Sources/HydrangeadCore/Runtime/HydrangeadSessionController.swift` | `setVaultHooks` and its two stored hooks; the whole of `record(_:for:_:)` (the hook is its first statement); in `endAgent` and in each branch of `stop(_:)` that calls `toolServer.endSession`, one `await vaultSessionEnded?(id)` directly after that call |
| `Sources/HydrangeadCore/HydrangeadDaemon.swift` | stored `vaultHostStorage` and `vaultSeams`, their accessors and `setVaultTestSeams`; in `start()`, directly after `lock.withLock { self.meshViewStorage = meshView }`, the host's construction, `install()` and `sessionController.setVaultHooks`, and directly after `let clients = ...` the `bindClients` call; in `stop()`, `await vaultHost?.stop()` directly after `sessionController.stopAll()`; in `releaseClientLease(token:)`, `await vaultHost?.sessionEnded(session)` after `toolServer.endSession`; in `controlStatus()` the `vaultEntries` value |
| `Sources/HydrangeadCore/Configuration/HydrangeadConfiguration.swift` | the `Vault` type, the stored property, its `CodingKeys` case, its decode line in `init(from:)` and its encode line only |
| `Tests/HydrangeadCoreTests/HydrangeadVaultHostTests.swift`, `HydrangeadVaultTranscriptTests.swift`, `HydrangeadVaultAuditLogTests.swift`, `HydrangeadVaultMountTests.swift` | new files |
| `Tests/HydrangeadCoreTests/Linux/HydrangeadVaultEndToEndTests.swift` | new file, new directory |
| `Tests/HydrangeadCoreTests/HydrangeadVaultDelegateTests.swift` | the `vaultPublishAudit` test only |

Builds: rule VO0 and its poll; table VO's snapshot; rule VW and the host resolver; the tool registration through Q6's lazy
`make` (list and fill only), with a wrapper that records each call's `HostToolContext` route (emit, cancelRun) and passes
`served` to the ledger; the session resolver of rule VL; the routing port over `existingBroker(for:)` (table VA's route);
table VS through `setVaultHooks`; the end hooks; `setEnabled` on every broker obtained; the audit log; `vaultEntries`.

Tests (module): table VO row by row through `offers`, including a session not marked, a marked session whose owner lost
`operator`, the registry closure not bound, `.host` without the seam, and VO4 with W empty, with a bound executor and with an
unbound one; rule VO0 with the vault off at start, coming on later (the poll), `.brokerExists` and an identity change; table VS
row by row with each shape of result and each spelling of a vault name (`credentials_fill`, `mcp__hydrangea__credentials_fill`,
`hydrangea.credentials_fill`), the same served text arriving twice (both reduced), a flood of 300 call IDs (the memory evicts;
an evicted call's marked result is filed as received and is reduced by `ControlCodec.boundingDisplayContent`), and a `Bash`
result starting with the marker (VS3); rule VL's three orders of end and call; the audit log: append, trim at 20,000 and at
90 days, a page across a trim, a gap counted, a torn last record ignored, and an append failure answering true with L4-11;
the kill switch off at start (no tools) and on a live lease (`vaultDisabled`); **the control socket path and the legacy v0
socket path are never a mount's host path nor a relayed socket's host path** of `HydrangeadSessionPlacement(configuration:)
.containerSpec(...)` for each backend (the critic's question 6). Every log line is captured through the injected sink; no
test redirects the process's standard error.

Linux end to end (`HydrangeadVaultEndToEndTests`, under `#if !canImport(Network)`; a real `HydrangeadDaemon` in process with
`setVaultTestSeams` before `start()`: `treatsPlacementAsContainer`, a workspace `vault-test-ws` for the test's sessions,
`allowsFakeExecutor`, the fake's browser added to the allowlist, and one `VaultFakeExecutor` bound to `vault-test-ws`):
- an operator client (the daemon's own user, `operator`) opens a lease with `leaseOpen` for a new session; the test calls
  `tools/list` and `tools/call` over the tool socket (`UnixHTTPClient`) with the lease token;
- before the seam's executor is registered, and for a session not started by the operator, `tools/list` has no vault tool;
- a per-use fill blocks until `approvalResolve`; the answer is refused from a group client holding `sessions.all` and from a
  client of another uid, the card is absent from their `approvals`, and the operator's answer fills; `.cancelRun` refuses
  `approvalDenied` and logs L4-5;
- a standing fill succeeds against an entry authored by the test as another device (or with a renewal item written through
  `VaultLocalStore.writeItem` under `VaultLocalStateKey.lease(_:)`, encoded as `lease(for:)` decodes it, `renewedBy` another
  device), with the `filled` event in `vault audit`; the same entry authored by the daemon itself refuses `grantLeaseExpired`;
- a fill after `sessionStop` and after `leaseRelease` refuses;
- a FakeAgents `codex` session (`HydrangeadSessionTests`' helper) whose script reports a `credentials_fill` call and a marked
  result is filed bare (VS2), and a `Bash` result starting with the marker is filed with a leading space (VS3), in
  `<state>/sessions` and in `sessionEvents`;
- the sentinel scan covers the captured log, the stored session files, the audit log and every control reply.

Must not touch: `HydrangeadControlEndpoint.swift` and `HydrangeadNodeControl.swift` (Q5), `ControlEnvelope.swift` and
`ControlMessages.swift` (Q1), `agentEnvironment` and every other symbol of `HydrangeadRuntimeHost.swift` but its region, E1's
files (§6.3.9), every `HydrangeaNode` and `HydrangeaVault` file, `ToolEndpointServer.swift`, `HostTool.swift`.

**Q5: control handlers, mesh rule, listings, CLI.** Written at once; compiles after Q1, Q2 and Q4.

| File | Region Q5 owns |
|---|---|
| `Sources/HydrangeadCore/Control/HydrangeadVaultControl.swift` | new file: `struct HydrangeadVaultControl` (sendable value; it calls the daemon's node and host), `handle(_:client:peer:) async throws -> ControlReply?` (nil when not a vault verb), table VF |
| `Sources/HydrangeadCore/Control/HydrangeadVaultWords.swift` | new file: `package struct HydrangeadVaultWords` (the CLI's words as a request, as `HydrangeadMeshWords`) |
| `Sources/HydrangeadCore/Control/HydrangeadSecretPrompt.swift` | new file: `package enum HydrangeadSecretPrompt` with `static func read(prompt: String, input: Int32, output: Int32, stdinMode: Bool) throws -> [UInt8]` (termios; the caller zeroes the buffer after use) |
| `Sources/HydrangeadCore/Control/HydrangeadControlEndpoint.swift` | in the request switch, one arm for the vault cases calling `HydrangeadVaultControl.handle`; in `.approvalResolve`, the VC4 lookup before `brokers.resolve`; in `.sessionStart` and `.leaseOpen`, one `markOperatorSession` statement each (VO3); in `.approvals`, `.approvalsQuery` and `.sessionEvents`, the VC7 filter; in `.status`, clearing `vaultEntries` (which Q4's `controlStatus()` fills) for a client that is not VC1 |
| `Sources/HydrangeadCore/Node/HydrangeadNodeControl.swift` | the private `resolve(_:_:by:)` only (VC5) |
| `Sources/HydrangeadCore/Control/HydrangeadControlServer.swift` | the type's doc comment only (VC6) |
| `Sources/hydrangead/VaultCommand.swift` | new file (connects, sends, prints; all parsing through `HydrangeadVaultWords`, all reading through `HydrangeadSecretPrompt`) |
| `Sources/hydrangead/main.swift` | the `vault` dispatch block beside the `clients` block, and the usage lines |
| `Tests/HydrangeadCoreTests/HydrangeadVaultControlTests.swift`, `HydrangeadVaultWordsTests.swift`, `HydrangeadSecretPromptTests.swift` | new files |
| `Tests/HydrangeadCoreTests/Linux/HydrangeadVaultControlEndToEndTests.swift` | new file |

Tests: table VC row by row: the daemon's uid with and without `operator`, a group client with every right, a pending client,
a legacy client of the daemon's uid (qualifies); every verb's success path and every row of table VF; VC4 with a fill card
from a group client holding `sessions.all` (refused), an unknown ID from that client (`unknownID`, nothing resolved), and a
non-vault card (as today); VC5 through both delegate paths with a fill card (refused, L4-8, no responder text in the line) and
with an ordinary card (resolved); VC7: `approvals`, `approvalsQuery`, `sessionEvents` and `status` for each client class; the
parser refuses a secret given as an argument, unknown flags and missing values; the prompt reads `--stdin` from a pipe and,
where `openpty` exists, a terminal with echo off (checked through the pseudo-terminal's settings), restoring the settings on
error; with neither, refused. Linux end to end, two daemons D1 and D2 in process (D2 joined to D1 with `pairingJoin` over
loopback): `vault add` on D1 (stdin); D2 holds the new entry (`vault held`), `vault confirm` with the printed token applies it,
a second confirm answers `refused: nothingHeld`; `vault edit --expect <v> --grant standing` on D1 is held on D2 as a widening;
`vault edit --lease-days 3` on D1 is held on D2; `vault disable` on D1 applies at once on D2; `vault edit --remove-device <D2>`
reaches D2 as a withdrawal; `vault delete`; `vault executors approve` with a wrong fingerprint (`fingerprintMismatch`) and the
right one, then `revoke`, both audited; `vault audit` verified; the sentinel scan over the CLI's output and every frame.

Must not touch: Q1's, Q2's and Q4's files and regions, the node and vault modules, `PairCommand.swift`, `LoginCommand.swift`,
`ControlCommand.swift`.

**Q6: lazy tools, routing port, ACP event name.** Starts at once; needs nothing.

| File | Region Q6 owns |
|---|---|
| `Sources/HydrangeaVaultTools/VaultHostTools.swift` | the second `make` and the handler changes it needs (a lazy broker, an async session resolver, `served`); the first `make` keeps its behaviour |
| `Sources/HydrangeaVaultTools/VaultApprovalAdapter.swift` | the whole file |
| `Plugins/HydrangeaPluginACP/ACPDecoder.swift` | the new `eventToolName(forKind:rawName:)` and the two `name:` arguments at lines 121 and 165 only |
| `Tests/HydrangeaVaultToolsTests/VaultApprovalAdapterTests.swift` | the whole file |
| `Tests/HydrangeaVaultToolsTests/VaultHostToolsLazyTests.swift` | new file |
| `Tests/HydrangeaPluginACPTests/ACPVaultToolNameTests.swift`, `Tests/HydrangeaPluginClaudeTests/ClaudeVaultToolNameTests.swift`, `Tests/HydrangeaPluginCodexTests/CodexVaultToolNameTests.swift`, `Tests/HydrangeaPluginGrokTests/GrokVaultToolNameTests.swift` | new files |

Tests: rows VA1 to VA4 (a route that answers nil raises no card; `.cancelRun` calls the route's `cancelRun` once, in a task;
a timeout dismisses once); `port(over:)` over a `RunLeaseApprovalProxy` answers `runLease` at once; the lazy `make`: no broker
and no session each answer the marked `vaultDisabled`, `served` sees every result text exactly as returned, `offered` is the
tools' predicate; ACP: an `other` call whose `toolName` is `credentials_fill` decodes with that name, an `other` call to any
other tool still decodes as `Tool`, and the permission path's `toolName(forKind:rawName:)` still answers `Tool` for a vault
name; for each of the Claude, Codex (exec and app-server) and Grok decoders, a synthetic native event of an MCP call to
`credentials_fill` on a server named `hydrangea` decodes to a call whose name `isVaultToolName` accepts, and its result keeps
`isError` and the text byte for byte. If a decoder drops the name, the part reports it to the supervisor instead of editing
that decoder.

Must not touch: `VaultBroker.swift`, `RunLeasePeer.swift`, `GrokToolNames.swift`, `ACPBackend.swift`, every other decoder file.

**Parts, scopes and order.**

| Part | Scope | Compile dependencies |
|---|---|---|
| Q1 | control bodies, envelope cases, client, corpus | none |
| Q6 | lazy tools, routing port, ACP event name, decoder tests | none |
| Q2 | admin API, typed confirm and dismiss, registry audit, rule VL in the broker, node seams | none |
| Q4 | daemon vault host, table VS, audit log, configuration, manifest | Q2, Q6 |
| Q5 | control handlers, mesh rule, listings, CLI | Q1, Q2, Q4 |

All five are written at once against §6.3.4. The integration build brings them in in this order, each step building before
the next: **Q1, Q6, Q2, Q4 (whose `Package.swift` edit links the vault into the daemon), Q5.** One worker runs the whole
package in a scratch Linux container, including the new Linux suites five times each, then `make test` on the Mac. Gates:
convergence, protocol-abi (545 of 545, unchanged), purity.

**Files V4 writes, in one list** (paths under `hydrangea/`): `Package.swift`; `Sources/HydrangeadControl/` `ControlVaultMessages.swift`
(new), `ControlClient+Vault.swift` (new), `ControlEnvelope.swift`, `ControlMessages.swift`; `Sources/HydrangeaVault/`
`VaultBroker.swift`, `VaultReplicator.swift`, `VaultExecutorRegistry.swift`; `Sources/HydrangeaNode/Vault/`
`HydrangeaNode+VaultAdmin.swift` (new), `HydrangeaNode+VaultFill.swift`; `Sources/HydrangeaVaultTools/` `VaultHostTools.swift`,
`VaultApprovalAdapter.swift`; `Plugins/HydrangeaPluginACP/ACPDecoder.swift`; `Sources/HydrangeadCore/Vault/` (new: three files);
`Sources/HydrangeadCore/Node/` `HydrangeadVaultDelegate.swift`, `HydrangeadNodeDelegates.swift`, `HydrangeadNodeControl.swift`;
`Sources/HydrangeadCore/Runtime/` `HydrangeadRuntimeHost.swift`, `HydrangeadSessionController.swift`;
`Sources/HydrangeadCore/HydrangeadDaemon.swift`; `Sources/HydrangeadCore/Configuration/HydrangeadConfiguration.swift`;
`Sources/HydrangeadCore/Control/` `HydrangeadControlEndpoint.swift`, `HydrangeadControlServer.swift` (comment),
`HydrangeadVaultControl.swift`, `HydrangeadVaultWords.swift`, `HydrangeadSecretPrompt.swift` (new); `Sources/hydrangead/`
`VaultCommand.swift` (new), `main.swift`; the test files named per part; `fixtures/hydrangead-control/v1/` (additions, the two
welcome files, the README). No app file, no `protocol-abi` file, no other corpus.

**Licences.** V4 adds no third-party code; the terminal handling uses the C library's `termios`. Nothing needs a separate
target or repository.

#### 6.3.6 Log lines and audit events

Every line uses 8-character prefixes for entry, device, executor, session, client and approval IDs (an approval ID is
logged only when the daemon found it among its own outstanding requests, so it is never text from outside). A line never
contains a label, a username, a secret, a TOTP code or seed, an origin, a handle, a lease token, a held token, a fingerprint
beyond 8 characters, a responder label or a request body. Every other token is from the closed set given.

| # | Part | Line |
|---|---|---|
| L4-1 | Q4 | `vault: tools offered` and `vault: tools not offered reason <r>`, `<r>` one of `disabled`, `noBroker`, `noExecutor`: the daemon-wide state, on a change only, never per lease |
| L4-2 | Q4 | `vault: broker built` and `vault: broker not built reason vaultOff`, once per change |
| L4-3 | Q4 | `vault: stored session <sess8> reduced <n> unmatched <n> demarked <n> evicted <n>`: at most one line per session per minute, none when all are zero |
| L4-4 | Q6 | `vault: approval not raised session <sess8> reason noSession` |
| L4-5 | Q6 | `vault: approval cancelRun session <sess8>` |
| L4-6 | Q5 | `vault control: <verb> by <client8> refused reason notOperator`, `<verb>` one of the 13 vault tags |
| L4-7 | Q5 | `vault control: <verb> by <client8>[ entry <id8>][ executor <exec8>] done` or `... refused <r>`, `<r>` a `VaultAdminRefusal` raw value; write verbs only |
| L4-8 | Q5 | `vault control: fill approval <apr8> refused for <client8> reason notOperator` and `vault mesh: fill approval <apr8> refused reason meshAnswer` |
| L4-9 | Q2 | `vault admin: <created, edited, withdrew, disabled, deleted, confirmed or dismissed> entry <id8> v<n>` and `vault admin: <admitted or revoked> executor <exec8>` |
| L4-10 | Q2 | L3-10 as changed by X7: `vault: executor <exec8> registered class <class or -> tier <A, B or C>` |
| L4-11 | Q4 | `vault audit log: append failed reason <io or full>` and `vault audit log: trimmed <n>` |
| L4-12 | Q4 | `vault: session resolver refused session <sess8> reason <leaseEnded or tooManyLeases>` |

The broker's refusals under rule VL are V3's L3-6 (`reason entryUnavailable`); no new broker line.

**Audit events.** No new kind and no corpus change. `executorAdmitted` and `executorRevoked`, declared by V3 and never written
until now, are written by X6 with `executor:<id>` in `fields` and pinned by `VaultExecutorRegistryAuditTests`. The admin API's
writes are audited by the replicator with V2's and V3's kinds (`commitAuthored`, `confirmed`, `dismissed`, the deletion's
tombstone path). The daemon broker's fill events are V3's. `vault audit` reads them back from the daemon's audit log file.

#### 6.3.7 Test plan

**Unit and module** (both platforms): per part in §6.3.5. Arrivals go through `seal`, `open`, `check` and `receive`, never a
hand-built arrival; fills go through the broker to the fake executor and back through a signed receipt.

**Secrets never appear** (§6.2.7's rule, extended). Every test that touches a secret uses sentinel values and no test prints
one, logs one or puts one in a failure message or a test name. The capture helper adds every log line the daemon, the vault
host, the control endpoint and the CLI write (through injected sinks: no test redirects the process's standard error),
`<state>/sessions/*`, `<state>/vault/audit.log`, every control frame in both directions, and the CLI's standard output.

**Standing fills in tests.** A standing grant authored by the broker's own device refuses `grantLeaseExpired` until V4b
(§6.3.1). A broker built directly passes `leaseRenewal:` with a renewal by another device; a daemon test authors the entry as
another device, or writes a renewal item through `VaultLocalStore.writeItem` under `VaultLocalStateKey.lease(_:)`, encoded as
`lease(for:)` decodes it. No test adds a production renewal path.

**Bounded waits only.** The VO0 poll, the ledger's lifetime and every timeout run on an injected clock; every wait is a
condition with a deadline (the soak lesson of `ebdadbcccb`).

**Linux suites** (under `#if !canImport(Network)`, real loopback TCP and the real Noise handshake, each with its own endpoint):
`Tests/HydrangeadCoreTests/Linux/HydrangeadVaultEndToEndTests.swift` (Q4) and
`Tests/HydrangeadCoreTests/Linux/HydrangeadVaultControlEndToEndTests.swift` (Q5). Each passes five times in a row in a
two-core container with about 1.7 GB, alone and in the full run. **Mac:** `make test` (the whole package).

**The two adversarial reviews after implementation, in parallel.**
1. *The local attacker:* a hostile agent in a daemon session and a hostile program on the control socket. Get a vault tool
   offered to a session on the host, one started over the mesh, one restored from an earlier run, or one owned by a client
   without `operator` (table VO); fill into the session's own container or a workspace it made up (rule VW); start a fill
   after its session or lease ended, or race the end against the call at each await (rule VL); answer a fill card from a group
   client, a `sessions.own` client, an unknown approval ID, the v0 socket's description, or anything the agent reaches (VC4,
   VC6); read a label, a card title or `vaultEntries` as a client that is not VC1 (VC7); leave a vault result unreduced at
   rest (re-wrapped text, a result before its call, a reused or flooded call ID, a rewritten tool name, an evicted ledger
   entry) or make a real result look forged (table VS); get a secret out through an error message, a log line, the CLI's echo,
   the shell history, `ps`, or the CLI's memory after a SIGINT; corrupt `vault audit` (a torn file, a trimmed chain read as
   verified).
2. *The mesh attacker and the rules:* a compromised member daemon, a hostile mirror, a Mac or phone answering. Answer a fill
   card over the mesh by either delegate path (VC5); learn what a mirror sees of a fill card (C2 restated, §6.3.3); launder a
   held rotation through the admin API (rule A) or confirm one on a daemon (VE7); combine a withdrawal with a widening (VE4);
   admit an executor blind or by a near-match fingerprint (VE9); refresh a lease and see it apply without a confirm (VE2); find
   a table VF path that carries a value; check the public surface of §8 against the code and the corpus against its README.

#### 6.3.8 Size

V3 was estimated at 6 days and took 16 with three review rounds; V4 counts three.

| Part | Eng-days | Why |
|---|---|---|
| Q1 control protocol, client, corpus | 1.5 | 23 public bodies and one reply enum with hand-written coding and four redaction conformances, 19 vectors with JSON twins, the welcome regeneration |
| Q2 admin API, typed refusals, registry audit, rule VL, seams | 2 | thin over V2 and V3, but eleven verbs map their refusals; the typed confirm and dismiss refactor two V3 functions without changing their answers; rule VL's two checks with race tests |
| Q4 daemon vault host | 3.5 | table VO's snapshot and the VO0 poll, rule VL's resolver, table VS with its ledger and memory, the routing route and end hooks, the audit log, the daemon end-to-end suite with seams and a FakeAgents session |
| Q5 handlers, mesh rule, listings, CLI | 2.5 | 13 verbs, table VC with the listings filter, the terminal prompt and the parser in `HydrangeadCore`, the two-daemon end-to-end suite |
| Q6 lazy tools, routing port, ACP name, decoder tests | 1.5 | small code; four decoders' synthetic inputs |
| Integration build | 1 | five parts, two platforms, two new Linux suites five times each |
| Three review rounds and their fixes | 3 | V3 needed three |
| **Total** | **15** | against 3 in §6's row |

**Why 3 became 15.** The 3 days counted daemon wiring, verbs, a CLI and one end-to-end run. Added since: V3's open points 11 to
19, 27 and 29 taken by V4 (table VS, rule VL, the routing port, the kill switch, the ACP name, X6 and X7: about 3.5); the
critic's corrections (rules VW, VO3 and VO4, VC4 to VC7, table VE, table VF, the typed refusals, the seams: about 2.5); the audit
log for `vault audit` (0.5); and three review rounds (3) on V3's evidence. Lease renewal is not in the 15: it is V4b (4 to 5).
If V4 is accepted at 15 and V4b at 5, the core estimate of 63 becomes 80 (V4 +12, V4b +5).

**Most likely to grow.** (1) Table VS against real agent CLIs: until the owner's capture (§6.3.10) shows how each CLI reports a
vault call, VS2 may file more results bare than needed (fails closed, a less useful record). (2) Q4's end-to-end suite: a
daemon with seams, a FakeAgents session and per-use answers from three client classes on a 1.7 GB container; the soak lesson
says budget for flakes. (3) Review findings on VC4 to VC7 and VE, the first rules in V4 that decide who may act; every
finding must name a row.

#### 6.3.9 Files shared with other waves, and what to re-read before dispatch

E1 is built before V4 and T5a is planned between them; V4 is written against `23ee276d8`. Shared files and regions:

| File | V4's region | Other wave and its likely region |
|---|---|---|
| `Sources/HydrangeadControl/ControlEnvelope.swift` | appended cases and tags (Q1) | T5a: its own control tags, appended too |
| `Tests/HydrangeadControlTests/ControlFixtureVectors.swift`, `ControlFixtureTests.swift`, `fixtures/hydrangead-control/v1/` (`reply/welcome`, README) | appended vectors, welcome regenerated, README counts and section (Q1) | T5a: the same, for its tags |
| `Sources/HydrangeadCore/Control/HydrangeadControlEndpoint.swift` | the vault arm, VC4, VC7, two `markOperatorSession` statements (Q5) | T5a: its own arms; possibly `.sessionStart` |
| `Sources/HydrangeadCore/HydrangeadDaemon.swift` | `start()` after the mesh view, after `clients`; `stop()`; `releaseClientLease`; `controlStatus()` (Q4) | E1: the proxy secret at start (likely); T5a: steering wiring (likely) |
| `Sources/HydrangeadCore/Runtime/HydrangeadRuntimeHost.swift` | `HydrangeadApprovalBrokers.existingBroker(for:)` only (Q4) | E1: `agentEnvironment` (lines 87-175), the placeholder token |
| `Sources/HydrangeadCore/Runtime/HydrangeadSessionController.swift` | `record`, the end hooks in `endAgent` and `stop` (Q4) | T5a: steering the session's turns (likely `send`, the queue) |
| `Sources/HydrangeadCore/Runtime/HydrangeadSessionPlacement.swift` | none (Q4's mount test reads it) | E1: the container's environment (possibly) |
| `Sources/hydrangead/main.swift` | the `vault` block and usage (Q5) | T5a or gateway G1: their own blocks |

*Status note, 2026-11-15 (E1's breakdown, §4.1.11): E1 touches neither `HydrangeadDaemon.swift` nor `HydrangeadSessionPlacement.swift`, Part D included, so the "E1" entries for those two files above, "likely" and "possibly", do not apply; the table above is otherwise as written.*

**Re-read before V4's parts are dispatched:** the two tag lists in `ControlEnvelope.swift` (Q1 appends after whatever is last)
and the counts in the corpus README; `reply/welcome` as T5a left it; `HydrangeadDaemon.start()` (where `node.start()`, the mesh
view, `toolServer.listen` and the client registry are, for Q4's two statements); `HydrangeadRuntimeHost.swift` after E1 (that
`HydrangeadApprovalBrokers` is unchanged); `HydrangeadSessionController.record` and the `stop`, `endAgent` and `stopAll` paths
after T5a; `HydrangeadControlEndpoint`'s `.sessionStart`, `.leaseOpen`, `.approvalResolve` and `.sessionEvents` arms after
T5a. A changed line number is fine; a changed symbol or start order sends the affected part's region back to the supervisor.

#### 6.3.10 Owner steps afterwards

None blocks the wave's tests.
1. Answer V4-Q1 to V4-Q4 (§6.3.11) before the parts are dispatched; V4-Q2 changes Q1's and Q5's shape, the others have defaults.
2. On a Linux `hydrangead`, as the daemon's user: `hydrangead vault add` on a terminal (the secret does not echo and is not in
   the shell history), `vault list`, `vault disable`, `vault delete`, `vault audit`; with a second daemon, `vault held` and
   `vault confirm`; `"vault": {"enabled": false}` and a restart, then L4-1 says `disabled`.
3. **Capture real agent CLI runs** (V3 open point 14, and table VS's input). This needs logged-in CLIs, so only the owner can
   do it. A worker writes a throwaway MCP server under `tools/` (not in the package) that serves one tool named
   `credentials_fill` and answers a fixed marked text, once with `isError` false and once true. With each CLI logged in on a
   daemon host (Claude, Codex, Grok, and one ACP agent), run one call through it and keep the native stream lines of the call
   and its result as `fixtures/vault-cli/v1/<backend>.jsonl`, once, never regenerated. A later worker adds the decoder tests
   that read them. It answers: does each CLI pass a result's text through unchanged, and under what name does it report the
   call?
4. Nothing on the Macs is needed for V4.

#### 6.3.11 Owner questions

**V4-Q1. Lease renewal moves out of V4 into its own wave, V4b, before V8?** V2-D1 put the renewal transport in V4. No fill from
a daemon session is possible before V8 and no entry is active on a Mac before V7, so renewal has no user in V4. Blocks
nothing in V4; decides when V4b starts.
- (a) *Default:* yes; V4b (§6.3.13, 4 to 5 days) runs after V4 and before V8. Until then a standing grant a daemon authored
  is not usable on that daemon, and every standing grant stops at the expiry its author wrote.
- (b) No: renewal stays in V4, which grows to about 19 to 20 days.
- (c) Renewal waits for V7, with the Mac UI. D1 and D5's lease legs then need V7 before V8.

**V4-Q2. Who may use the vault verbs on the daemon's control socket, and answer a fill card there?** Blocks Q1 and Q5.
- (a) *Default:* only the daemon's own user, connected as a client holding `operator` (rule VC1), for every vault verb, reads
  included, and for answering a fill card. That user already owns the daemon's 0600 secret files, so this adds no power and
  keeps every other local user out.
- (b) A new client right, `vault.admin` (and `vault.approve`), that the operator grants a group client by name, as
  `credentials.read` is. More flexible; secrets then cross a socket a group can reach.
- (c) No control verbs: `hydrangead vault` is a local command, as `login` is, working only while the daemon is stopped.
  Simplest; an unattended daemon must be stopped to add or confirm an entry.

**V4-Q3. What does "cancel the run" on a fill card do?** V3 treats it as a denial (§6.2.11, open point 27); the plan says it
cancels the run. Blocks row VA2.
- (a) *Default:* it cancels the run: the fill is refused `approvalDenied` and the lease's `cancelRun` interrupts the turn, as
  every other tool's card does on the daemon (`ToolEndpointServer.swift:471-473`); with no such callback, the session
  controller's `interrupt`. Q4 records the callback, Q6 calls it.
- (b) A denial only, as built in V3.

**V4-Q4. Size.** 15 eng-days against 3 (§6.3.8), with V4b at 4 to 5 more; the core estimate would go from 63 to 80.
- (a) *Default:* accept 15 (and V4b's estimate when its breakdown is written).
- (b) Cut: drop the daemon's audit log and `vault audit` (about −0.5; the events stay in the node log); drop the terminal
  prompt and keep `--stdin` only (about −0.5); or both.

*Not asked: the vault on by default on a daemon.* The draft's V4-Q6. After rows VO4 and VW the tools are dark in V4 whatever
`vault.enabled` says, and the vault itself (replication, the rotation hold, the fill view) already resolves on every daemon whose
sealing key resolves; `vault.enabled` gates only the tools and fills (B0). So it is a plain default, `true`, revisited in V8
when a daemon session can first fill.

#### 6.3.12 Supervisor decisions and open points (2026-11-15)

**Supervisor decisions (each may be overturned by the owner).** They continue the wave's labels after V3's V3-D1 to V3-D23.

- **V4-D1.** V4's shape: Q1, Q2, Q4, Q5, Q6; lease renewal (the draft's Q3) is V4b (owner question V4-Q1).
- **V4-D2.** Rule VW: a daemon session's fillable workspaces exclude its own placement container; in V4 the set is empty in
  production, and tests attach a named workspace through a seam (critic M1).
- **V4-D3.** Row VO4: the tools need an executor that `admits` accepts, reachable for a workspace in VW; no connected-peer arm;
  the snapshot is refreshed after the daemon's own register, admit and revoke calls (M2).
- **V4-D4.** Row VO3: tools only for sessions a VC1 client started or claimed new in this daemon run; none for mesh-started,
  unowned or restored sessions (M3).
- **V4-D5.** A fill card of a daemon session is answered only by a local VC1 client; an answer over the mesh is refused at
  `HydrangeadNodeControl.resolve`, which both delegate paths reach; no prefix matching (M4, decided more strictly than the
  critic proposed).
- **V4-D6.** Table VS's order: a served-text match first, a remembered vault call ID with no match filed bare, a leading space
  only for a call ID seen with a non-vault name, an unknown call ID left as it is (M5).
- **V4-D7.** Rule VL: a synchronous lease-liveness predicate through `buildVaultBroker`, checked in `recheck` after its last
  await and in `release` before the seal (M6). Q2 owns the regions of `VaultBroker.swift` and `HydrangeaNode+VaultFill.swift`.
- **V4-D8.** A broker lookup that never creates (`existingBroker(for:)`); the draft's O4 and A2 are dropped; the run-lease
  proxy fix in `port(over:)` is hygiene only (M7).
- **V4-D9.** The lazy `VaultHostTools.make`; the CLI's parser and prompt in `HydrangeadCore` as `package` types; the explicit
  test seams applied before the broker is built (M8 a to c).
- **V4-D10.** Typed confirm and dismiss refusals in `VaultReplicator`, `package` (M8 d); Q2 owns that region.
- **V4-D11.** The admin API writes `grantLease` on create and on an explicit `--lease-days` only, and the second is a widening
  held on receivers; otherwise the lease is kept as it is. The cap on renewals is V4b's (M9).
- **V4-D12.** Table VF: every admin refusal is `vaultDone(outcome: "refused", reason:)` except an invalid field
  (`invalidRequest`) and a stopped node (`nodeUnavailable`); no new error code (M10).
- **V4-D13.** Listings hide fill cards from clients that are not VC1, and `vaultEntries` is set only for VC1; C2 is restated to
  what then holds, including that mesh mirrors receive the card as the broker built it (should-change 9).
- **V4-D14.** The control corpus follows its README: `reply/welcome` is regenerated for the new tags, as T1 and T4 did; every
  other existing vector stays byte-identical. The draft's V4-C8 is dropped.
- **V4-D15.** `credentials_request_operator` is not offered by `hydrangead`.
- **V4-D16.** The breaker's counts and the usage ledger stay in memory; a restart clears them.
- **V4-D17.** The daemon keeps its audit events in a bounded local file (20,000 events or 90 days); `vaultPublishAudit` answers
  true and logs a failed append (should-change 5). Not replicated (V2-D2 stands).
- **V4-D18.** ACP: only the event decoder keeps a raw vault tool name; the permission path keeps `Tool` (should-change 10).
- **V4-D19.** `vault list` shows the username hint only, even to the operator; a full username is a V7 Mac action.
- **V4-D20.** "Cancel the run" cancels the run, through the lease's callback (owner question V4-Q3's default).
- **V4-D21.** The kill switch takes effect at the next start (the daemon never reloads its configuration); `setEnabled` is
  re-applied to every broker obtained (should-change 6).
- **V4-D22.** The draft's X8 and V4-Q3 are dropped: the two executor classes are decided in V5, and V4 writes no app file.
- **V4-D23.** The legacy v0 socket keeps resolving any approval; it is documented as the daemon's own user (VC6).
- **V4-D24.** An admission names a listed executor: a fingerprint that differs from the listed record is `fingerprintMismatch`,
  an unlisted ID is `unknownExecutor` (should-change 11).
- **V4-D25.** Row VO2: container placements only, with a test seam for the `.host` leases the control socket gives.

**Each critic item, and where this subsection answers it.** M1: rule VW, V4-D2. M2: row VO4, V4-D3. M3: row VO3, V4-D4,
§10. M4: VC5, V4-D5, the responder label in §6.3.2. M5: table VS, V4-D6. M6: rule VL, V4-D7. M7: table VA, V4-D8. M8 (a) to
(c): §6.3.4 Q6 and Q4, Q5's prompt and parser, `HydrangeadVaultTestSeams`, V4-D9; (d): §6.3.4 Q2, V4-D10. M9: table VE (VE1,
VE2), V4-D11, §6.3.13. M10: table VF, V4-D12. Should-change 1: §6.3.1, §6.3.2, §6.3.8 (V3's 16 accepted, core 63; the
corpus README; `HydrangeadControlClient`; `ssoOrigins: [String]`; the VO0 poll; no entry active on a Mac before V7, §6.3.11
V4-Q1). 2: V4-Q3. 3: V4-D22. 4: §6.3.4 Q2 (`audit:` at `init`). 5: V4-D17. 6: V4-D21, rule VO0. 7: VO3's closure,
`bindClients`. 8: VC1, VC4, VC6. 9: VC7, C2 restated, V4-D13. 10: V4-D18. 11: table VE (VE4, VE2's window, VE6, VE9). 12 and
M9's renewal half: §6.3.13. 13: §6.3.4 Q1 and §8. 14: §6.3.7, Q4's `Package.swift` region. 15: §6.3.9.

**Open points after the V4 breakdown** (continuing §6.2.11's items 11 to 36). V4 closes, when built, items 11 and 12 (for
`hydrangead`: table VS), 13 (Q6), 15 (hygiene), 16 (rule VL), 17 (VO1), 18 (the session's workspace list is pinned by rule VW;
`buildVaultBroker` already passes `hostFacts` and `leaseRenewal`), 19 (X6), 27 (under V4-Q3) and 29 (X7). Item 14 waits for
the owner's capture (§6.3.10, step 3).
37. **A result of an unknown or evicted call ID that matches no ledger entry is filed as received** (table VS, VS6); the wire
    reduction still applies to it if it is marked.
38. **A tool name an agent CLI rewrote keeps the call's input at rest and on the wire**; its result is still reduced by VS1.
39. **Mesh mirrors receive a fill card's title and input as the broker built them** (C2 restated). For V7, with who may answer.
40. **A standing grant a daemon authored is not usable on that daemon until V4b** (B2 refuses the broker's own renewal).
41. **A daemon session has no fillable workspace until V8** (rule VW), so the tools are dark in production until then.
42. **The agent CLI's own transcript in the container** still holds `credentials_list`'s labels and the handles (§6.2.9 item 8).
43. **The kill switch needs a restart** (V4-D21).
44. **`approvalResolved` events of fill cards stay in other clients' `sessionEvents`** (ID, decision, `decidedBy`; VC7).

#### 6.3.13 V4b: grant-lease renewal (planned; not broken down)

**What it is.** The transport by which another member device keeps a standing grant's lease alive (V2-D1, §10 Q2): a broker
pulls renewals from the hosts it is a client of, and a renewer pushes them to its hosts, so it works whichever way two devices
are paired. The draft proposed an SDK live view `org.hydrangea.vault.lease` (**PROPOSED**, wire: a namespace and CBOR
messages, no capability bit, no `ClientMsg` or `HostMsg` kind, protocol-abi unchanged; its Swift types `package`) with its
corpus `vault-lease/v1` (**PROPOSED**), the audit kind `leaseRenewed`, the writer `VaultLocalStore.putLease(_:for:)`, and the
acceptance rules of its table R (rows R0 to R10) as the starting text. Placed after V4 and before V8; about 4 to 5 eng-days,
to be re-estimated when it is broken down.

**Its inputs from the critic.** Should-change 12: an `effectiveLease` overload on `VaultEntryMetadata`, so the rules need no
secret; write a renewal only when the stored one is not for a newer version; cap messages per view; a rule that the broker is in
`delivery` (the draft's N6). M9's renewal half: the draft's cap `min(7 days, grantLease.expiresAt − clock.ms)` shrinks to zero
with every edit, because each edit moves `clock.ms` while the lease stays (VE2), so the cap must rest on something an edit does
not erode; renewing by authoring is a widening held on every receiver (`VaultArrivalPolicy.swift:346-348`), so it cannot be the
transport; and B2 refuses a lease renewed by the broker's own device (`VaultGrantEvaluator.swift:129-131`), which is why a
standing grant a daemon authored for itself cannot fill there until another member renews it.

**Until V4b.** A standing grant fills only until the `grantLease.expiresAt` its author wrote (default 7 days), and one a daemon
authored is not usable on that daemon at all; per-use entries are unaffected; tests use the broker's `leaseRenewal` parameter or
write the renewal item. Its owner question, to be asked with its breakdown: whether daemons pair with each other (only V4b's
renewal between two daemons needs it).

## 7. Tests

- **Store.** List and presence never return bytes and never raise UI; prefix filtering; the gated wrapper refuses before startup;
  dual-write read-back.
- **Model and matching.** Canonical round trips; exact host versus registrable domain across the PSL edge cases (`github.io`,
  `co.uk`, IDN, ports, trailing dots); http refused unless `allowInsecure`.
- **Replication.** Per-entry admission; nothing sealed without the capability bit; redated replay refused; every widening class
  held and every narrowing applied at once, adding a device to `delivery` or turning its `autoAccept` on counting as a widening
  (V2-D9); no new entry or widening applies automatically in V2, and one authored by a member Mac with `autoAccept` set is held
  like any other (V2-D8; the `authoredBy` auto-apply cases return only if V2-D8 is revisited); versions from a later-unpaired
  author stay in force while its new versions, withdrawals and deletions are refused (V2-D7); withdrawal deletes; tombstone wins;
  a Mac keeps the 30-day recently-deleted copy on a deletion, a withdrawal and a version that drops the old secret (V2-D10);
  concurrent edits keep `history`; lease expiry and renewal. §6.1 lists the V2 cases in detail.
- **Grant lease.** With no Mac online, a second member `hydrangead`'s heartbeat keeps a standing grant filling; the broker's own
  heartbeat never extends it; with only the broker reachable, the lease expires and the next standing fill refuses
  `grantLeaseExpired`; a `limits.notAfter` hard expiry stops fills although heartbeats continue; "Disable now" stops fills at
  once on any holder.
- **Audit filter.** `vault.audit` delivers every event to a member that advertises `canHoldVaultEntries`, and to no one else; in V2 a
  guest holding `credentials.receive` receives nothing from the vault. The per-recipient filter for the events of fills a guest
  requested or executed is tested when V3 adds that exception.
- **Tier selection.** The VM engine boots the Tier B base (V5b) for a session holding standing-grant fills, with no exec tool
  bound; a per-use-only session stays on today's base and reports Tier C.
- **Broker.** Each reason code from a fake executor; stale or replayed nonces; the breaker; limits under concurrency; per-use
  approval never remembered; private marker present on every result; no secret in any log line (a sentinel-secret scan over the
  whole test log).
- **Executors.** The conformance suite against both guest agents and the browser executor; Darwin tests of `AXSecureTextField`,
  `AXURL`, the show-password flip, occlusion, background apps and the read-back clear; a pasteboard-symbol scan.
- **Wire and gates.** protocol-abi stays byte-identical (272 vectors per dialect tree as `ProtocolABIFixtureTests` pins, 545 files with the
  README); new corpora `vault-entry/v1`, `vault-fill/v1`,
  `vault-audit/v1` and the `hydrangead-control` additions; purity and convergence checkers stay green.

## 8. Wire and SDK changes needing owner approval

**Approval status (owner, 2026-11-10): all ten items APPROVED.** Items 7 (executor contract) and 9 (guest agent protocol versions)
were to be built only after the V0 spike had measured the executor paths, and to come back to the owner if V0 changed their shape.
**Update (2026-11-10, V0 done): items 7 and 9 were RETURNED TO THE OWNER** because V0 changed both shapes. **Update (2026-11-10, second
round, afternoon): both are APPROVED AS REVISED.** The revised shape is each item's text below; the originally approved text is kept
under it as superseded. Items 7 and 9 are no longer blocked on the owner. **Update (2026-11-11): item 11 added and APPROVED**
(decision s): the node's vault delegate, found by the V2 work breakdown (§6.1.11, V2-Q5).

1. **New `CredentialKind` family** `vault-entry/<uuid>`, and prefix-based admission in `managedCredentialKinds` and in
   `hydrangead`'s accept list (today both are fixed lists).
2. **Capability bit** `WireCapabilities.canHoldVaultEntries`, encoded only when true; and an executor-hosting bit
   `canHostVaultExecutors` so a broker only opens `org.hydrangea.vault.fill` to devices that serve it.
3. **Cast channels** `vault.audit` (stream, control scope, 90 days; approved design: it also admits guests holding `credentials.receive`,
   filtered per recipient so a guest sees only the fills it requested or executed, while members see all. V2 ships only the member half:
   no guest receives anything from the vault, and the channel goes only to recipients that advertise `canHoldVaultEntries`; the guest
   filter arrives with the fill events in a later wave, V3; §6.1.1 item 7) and `vault.executors` (state
   keyed by executor ID), with payload types in `MeshCastChannels.swift`.
4. **SDK live view** `org.hydrangea.vault.fill` (attest, fill, watch, receipt), admitting control scope or a holder of the
   `credentials.receive` grant (scope floor `approve`), with its own corpus; no `ClientMsg`/`HostMsg` kind, so protocol-abi is
   untouched.
5. **`EnumerableSecretStore`** (list and presence) on the public `SecretStore` surface.
6. **SDK-provided tools** on `HydrangeaToolServer`: today it provides exactly one tool (the permission prompt); this adds three
   vault tools the SDK owns, plus the `private` result marker on the runtime event path.
7. **APPROVED AS REVISED 2026-11-10 (second round).** **Executor contract**: the `HydrangeaVaultExecutor` protocol, the attestation
   and receipt formats, the AAD string `hydrangea-vault-fill-v1|…`, and the conformance suite as public SDK API, with the revised
   shape below (from the V0 critic pass). Relative to the originally approved text:
   - **Add (both platforms):** a `fillMode` in the attestation and the receipt (`axSet`, `typePid` on macOS, `typeUinput` on Linux).
     It is chosen at attestation from a per-app table keyed by code identity, never inferred from a return code.
   - **Add (both):** an origin chain in the attestation, with the nearest and outermost web-area URL. macOS uses `AXURL`; Linux
     uses `DocURL` or `URI` and records which key it used. Refuse when there is no web-area ancestor.
   - **Change (macOS):** app identity is a designated-requirement match: Safari by Apple anchor plus identifier, Firefox by team
     `43AQ936H96`, Google Chrome's team still to be recorded. Chrome for Testing and other builds are refused.
   - **Change (Linux):** app identity is an allowlisted exe path, stated as weaker than macOS.
   - **Change (both):** the foreground gate is defined per platform and evaluated before focusing, before the set or typing, and
     after. macOS, ideally per keystroke: fresh frontmost from accessibility, window main and not minimised, the app's focused
     element equal to the attested one, and a centre hit-test returning it. Linux: frame `active` plus element `focused`, waiting
     for Chromium's asynchronous focus; the race is documented and the gate is not proven sufficient. Possibly add a refusal code
     for focus lost mid-fill.
   - **Change (both):** the same-element fingerprint becomes pid + URL chain + DOM id + frame, and an invalidated element counts as
     a watch trip.
   - **Change (both):** the watch runs until navigation, not only 15 s, and re-resolves the field every tick.
   - **Change (both):** a read-back proves length and masking only. A failed after-check clears the field and refuses.
   - **Add (Linux):** executors report Tier C until a hardened Linux base exists.
   - **Add (conformance suite):** Safari's save sheet, a background target, a minimised window, Firefox's element replacement, a
     CSS look-alike that reads as bullets, an event-less set, the reveal toggle, and a `SetTextContents` that returns `true` but
     does nothing.
   - **Remove:** "fill by SetTextContents" as the Linux path, and "fall back when a web form ignores the set" as a runtime
     detection on macOS.

   *Originally approved text (2026-11-10, morning), SUPERSEDED by the revised shape above on 2026-11-10 (second round), kept for
   reference:* **Executor contract**: the `HydrangeaVaultExecutor` protocol, the attestation and receipt formats, the AAD string
   `hydrangea-vault-fill-v1|…`, and the conformance suite as public SDK API.
8. **`HydrangeadControl` verbs** `vault.*` and `vault.executors.*`, with corpus additions.
9. **APPROVED AS REVISED 2026-11-10 (second round).** **Guest agent protocol** versions for `NucleicVMAgent` and
   `nucleic-a11y-agent`, with the revised shape below (from the V0 critic pass):
   - **`NucleicVMAgent` (macOS):** `vault_attest`, `vault_fill` and `vault_watch` as planned; `vault_fill` posts with
     `CGEventPostToPid`, which is new (today's `type` uses the HID tap). `ax_dump` gains `bundleID`, `pid`, `url` on every web area,
     `domId`, window `main`/`minimized`, and a frontmost flag. The frontmost source is fixed (§9 "Found during V0"). Version bump.
   - **`nucleic-a11y-agent` (Linux):** `vault_*` ops. `ax_dump` gains `pid`, `exe`, `DocURL`/`URI` per document, the
     `active`/`showing` states and `text-input-type`. App selection moves to the active frame, not a title substring or the first
     app. `ax_set_value` is fixed (§9 "Found during V0"). New: a request channel to a root, socket-activated uinput typing helper
     that holds the key, including how that helper authenticates a same-uid caller. Version bump.
   - **Both:** `ax_dump` redacts the value of any element the executor filled, by fingerprint, for the life of the page. During
     the watch, `ax_action` and `ax_set_value` are refused on the filled element and its form's controls (§10 Q20, decided at its
     default).

   *Originally approved text (2026-11-10, morning), SUPERSEDED by the revised shape above on 2026-11-10 (second round), kept for
   reference:* **Guest agent protocol** versions for `NucleicVMAgent` and `nucleic-a11y-agent` (new ops; `ax_dump` gains `bundleID`
   and `url`).
10. **Fixtures** `vault-entry/v1`, `vault-fill/v1`, `vault-audit/v1`.
11. **APPROVED 2026-11-11 (owner, decision s, V2-D11; raised by the V2 work breakdown).** **The node's vault delegate**, so an
    embedder outside the package (`NucleicCore`) gives the node a vault. Exactly as frozen in §6.1.4:

    ```swift
    // HydrangeaNode/Vault/HydrangeaVaultHostDelegate.swift
    public protocol HydrangeaVaultHostDelegate: Sendable {
        func vaultSecretStore() -> (any EnumerableSecretStore)?
        func vaultSealingPublicKey() async -> Data?
        func vaultOpen(_ box: SealedCredentialBox, additionalData: Data) async -> Data?
        func vaultPublishAudit(_ payload: Data) async -> Bool
        func vaultKeepsRecentlyDeleted() -> Bool
    }
    // HydrangeaNode/HydrangeaNodeConfiguration.swift, inside `Delegates`; neither init changes:
    public var vault: (any HydrangeaVaultHostDelegate)? = nil
    ```

    Every other V2 declaration is `package` or falls under items 1 to 3 and 10 (§6.1.4, Access).

Not changed: `SealedCredentialBox`, `SealedCredentialRecord`, `CredentialManifest`, `Risk`, `ApprovalRequest`, every existing
message kind.

**V3 as built (2026-11-14, `e93cccff0c`): four public declarations that were NOT on the approved list. ANSWERED 2026-11-15
(owner, decision ab, §10 item 47): declarations 1, 2 and 4 are approved as public; declaration 3 became `package` in `5945a33ca`.** The
rest of V3's public surface is as approved under items 2, 4, 6 and 7 (§6.2.4). The four, as they were in the committed code:
1. `VaultFillRequest.additionalData(nonce:attestationDigest:entryID:version:fields:submit:)` (`HydrangeaProtocol`), item 7's AAD
   function with two more parameters than the frozen four, because the associated data now binds the requested `fields` and
   `submit` (supervisor decision V3-D14, finding F6). The AAD string changes with it (§6.2.4, P1 as built). Executors outside
   the package must compute the same string. **Approved as public, 2026-11-15.**
2. `VaultFillPayload: CustomReflectable` and its `customMirror` (an empty mirror), beside the approved `CustomStringConvertible`.
   **Approved as public, 2026-11-15.**
3. `VaultFakeExecutor.executorClass` (`"hydrangea.fake"`), a public static constant of the conformance library's fake (made `package` in `5945a33ca`). **Made
   `package` access, as the owner decided on 2026-11-15, in commit `5945a33ca` (2026-11-15, verified on macOS); not in `e93cccff0c`.**
4. `VaultFakeExecutor`'s public `CustomStringConvertible`, `CustomDebugStringConvertible` and `CustomReflectable` conformances
   (they show the executor ID's first 8 characters only). `VaultFakeExecutor.init` is `package`, so code outside the package
   cannot construct the public fake. **Approved as public, 2026-11-15.**

**Three dependency changes to existing targets in `Package.swift`** (not public surface; the plan said to touch no existing
dependency list): `HydrangeaVault` gains the swift-crypto `Crypto` product on Linux and Windows; and the test targets
`HydrangeaVaultTests` and `HydrangeaNodeTests` gain `HydrangeaVaultExecutorConformance`. They were not put to the owner as a
question on 2026-11-15; they stay recorded as they are, as changes the owner has been told of. Not on the list either, and not
public: one app file edited, `SharedPreferencesRegistry.localKeys` in `Sources/NucleicCore/AppStore+SharedPreferences.swift`
(two executor class names classified as local), described in §6.2.2's as-built note.

**V4 (breakdown written 2026-11-15, §6.3; nothing built): the public surface V4 asks for. Every item is PROPOSED, not
approved.** All four fall under approved item 8 (`HydrangeadControl` verbs `vault.*` and `vault.executors.*`, with corpus
additions); they are listed so the owner sees the exact declarations. V4 asks for nothing outside the approved list. The
frozen text is §6.3.4.
1. **PROPOSED. The control verbs and their bodies** (`HydrangeadControl`): 13 request tags (`vaultList`, `vaultAdd`,
   `vaultEdit`, `vaultDisable`, `vaultDelete`, `vaultHeld`, `vaultConfirm`, `vaultDismiss`, `vaultExecutors`,
   `vaultExecutorApprove`, `vaultExecutorRevoke`, `vaultResume`, `vaultAudit`) and 6 reply tags (`vaultEntries`, `vaultEntry`,
   `vaultHeld`, `vaultExecutors`, `vaultAudit`, `vaultDone`), as new cases of the public `ControlRequest` and `ControlReply`;
   23 public body types (`ControlVaultBinding` to `ControlVaultDone`); 13 public methods on `HydrangeadControlClient` and the
   enum `ControlVaultReplyEntry`. No new `ControlErrorCode`. *`package` alternative:* the bodies, cases and methods could be
   `package`, since the `hydrangead` executable is in the same package; then no client outside the package (the Nucleic app, a
   third-party tool) can use the vault verbs, while the tags would still be on the wire and in the corpus. Recommended public,
   as item 8 approved the verbs as protocol.
2. **PROPOSED. `ControlNodeStatus.vaultEntries: Int?`**, a public property and a last init parameter (default nil), omitted
   when nil and set only for a client holding `operator` as the daemon's own user. *`package` alternative:* none that keeps it
   in the status reply (a public `Codable` struct's encoded field is public); dropping it leaves `vault list` as the only count,
   against §3.8's `vaultEntries=` footprint.
3. **PROPOSED. Redaction conformances**: `CustomStringConvertible`, `CustomDebugStringConvertible` and `CustomReflectable` on
   `ControlVaultSecret`, `ControlVaultTOTP`, `ControlVaultAdd` and `ControlVaultEdit` (descriptions `<Type>(redacted)`, mirrors
   with no children). *`package` alternative:* none: a conformance of a public type is public. Without them the synthesized
   description of a body would print its secret.
4. **PROPOSED. Corpus files** in `fixtures/hydrangead-control/v1/`: 13 request and 6 reply vectors, each `.cbor.hex` and `.json`
   (38 new files); `reply/welcome.cbor.hex` and `.json` regenerated (their `verbs` gain the 13 tags, as the README prescribes and
   as tenancy T1 and T4 did); the README's Layout counts and an appended section. Every other existing vector stays
   byte-identical. Stays version 1 under the README's rule for a new tag listed in `welcome.verbs`.

Not public, and listed for completeness: `ACPDecoder.eventToolName(forKind:rawName:)` (a `package` static on a public type),
the node admin API, the typed confirm and dismiss, `buildVaultBroker`'s `leaseLive`,
the two node test seams, the lazy `VaultHostTools.make`, the routing port, `HydrangeadApprovalBrokers.existingBroker(for:)`
(a `package` method on a public class), `HydrangeadSessionController.setVaultHooks`, `HydrangeadDaemon.setVaultTestSeams`,
`HydrangeadVaultTestSeams`, the CLI's `HydrangeadVaultWords` and `HydrangeadSecretPrompt`, and the configuration's `vault`
section (a `package` property: the file gains a key, no public Swift symbol). **Dependency changes to existing targets in
`Package.swift`** (not public surface, recorded for the owner): `HydrangeadCore` gains `HydrangeaVault` and `HydrangeaVaultTools`;
`HydrangeadCoreTests` gains `HydrangeaNode`, `HydrangeaVault`, `HydrangeaVaultTools` and `HydrangeaVaultExecutorConformance`.
Not changed: `WireCapabilities`, `ApprovalRequest`, `Risk`, `HydrangeaHostControlDelegate`, `HydrangeadNodeControlError`, every
existing message kind, protocol-abi. The live view `org.hydrangea.vault.lease` and the corpus `vault-lease/v1` are V4b's, listed
as proposed in §6.3.13.

**E1 (breakdown written 2026-11-15, §4.1; BUILT in `d74ce3247`, 2026-11-15, public surface as approved): the public surface E1 asks for. Item 1's two declarations APPROVED 2026-11-15
(owner, decision ac, §10 items 52 to 56: 'Approve both'; they are public because the app is a separate package).** No wire change:
no protocol-abi, fixture or control-corpus change, and the container's guest contract is unchanged. The frozen text is §4.1.5.
1. **APPROVED 2026-11-15 (was PROPOSED). The path guard on the token proxy** (`HydrangeaPluginClaude`): `public enum ClaudeTokenProxy.UpstreamPathPolicy {
   case enforce, observe }` and `public static func ClaudeTokenProxy.guardedUpstream(_:policy:log:) -> Upstream`. The app's
   `ApprovalServerRegistry` builds the container listener and must wrap its Anthropic upstream (table EP). *`package`
   alternative:* none, because the app is another SwiftPM package; the other design, a defaulted policy parameter on the public
   `TranslatingUpstream.makeDispatching`, is public too.
2. **No approval needed (nothing public); Part D only, built with the proxy-secret wave (E1-Q1, answered 2026-11-15):** none public. `ClaudeModelProxyHost.hostLoopbackContainers` and
   its `init` overload are `package` (the daemon and the plugin are in one package); `HydrangeadModelProxy` is `package`.

Not public, listed for completeness: `ClaudeProxiedLogin` (internal); the internal deadline parameter of `ClaudeTokenProxy`'s
internal init. Changed behaviour of existing public API, without a signature change: `ClaudeModelProxy.containerSpawnEnvironment`
now throws in rows ES5 and ES6 instead of leaving the token in place, sets the stand-in and the nonessential-traffic variable in
row ES7; both `ClaudeTokenProxy` serve paths refuse non-origin-form targets (ER2) and bound the token wait (ER7);
`ProxyError.badUpstreamURL(String)` keeps its shape and carries only a fixed text. App-side additions (`NucleicCore`, not SDK
surface): `ContainerServiceSettings.claudeTokenProxyPathPolicyKey`, `claudeTokenProxyPathPolicy`, `claudeContainerLoginProxied`,
`NucleicCredentialPort.credentialVariableNames` and `withoutCredentialVariables`; `ClaudeLoginKeychain.writeBackIfNewer(fromContainerFile:)`
and `shouldExport(keychain:toExistingFile:)` are removed.

*As built (`d74ce3247`, 2026-11-15).* Item 1's two declarations are public exactly as approved, with the signatures of §4.1.5, and
nothing else in the plugin is public: `ClaudeProxiedLogin`, `TokenFlight`, `PathNoticeLimiter` and the once-flags are internal. No
wire change was made. App-side additions beyond the list above (`NucleicCore`, not SDK surface):
`NucleicCredentialPort.claudeSubscriptionVariableNames` and `NucleicCredentialPort.Sources.claudeContainerLoginProxied` (public), and
`ContainerServiceSettings.claudeTokenProxyPathPolicy` declared in an extension in `ApprovalServerRegistry.swift`;
`ClaudeLoginKeychain.reconcileAndExport(into:)` is removed with the two functions named above. Changed behaviour of existing
public API, beyond the paragraph above: `ClaudeTokenProxy` follows no redirect, drops three method-override headers, keeps the
base's own path when it builds the upstream URL, and bounds the token wait by a per-request deadline over one shared fetch (not a
race that cancels the provider); the local 503's body is an `api_error`.

## 9. Risks

- **R1 Origin attestation gaps.** Some browsers may not expose `AXURL` per frame, or only with accessibility fully enabled. V0
  measures; a browser without it is refused (`originUnattested`), never trusted on the address bar. V0 measured it: `AXURL` is on every
  `AXWebArea` in Safari, Chrome for Testing 156 and Firefox 159, and `DocURL` (Firefox ESR 140) or `URI` (Chromium 149) is on every
  Linux `document web`, for the top document and a cross-origin iframe, with the probe setting Chrome's `AXManualAccessibility`
  (whether Chrome needs it was not isolated). Other browsers and versions are not measured.
- **R2 GUI bypass at Tier B.** An agent driving the GUI might find a path the profile misses (a browser's built-in password
  "reveal" in its settings, a crash reporter, a print-to-PDF of the form). The watch covers the field; the rest is why Tier A
  exists and why the audit and breaker matter. V0 includes a red-team pass on the base. V0 confirmed the first of these is open on
  both platforms: the page's own show-password control, pressed through the model's normal `ax_press` or an AT-SPI `DoAction`,
  makes the value readable through `ax_dump` and visible in a screenshot, and no browser key covers it (§3.6). The red-team pass
  itself (saved-password views, print to PDF, crash reporter) was not run in V0 and moves to V5b.
- **R3 Controlled inputs.** Web frameworks that ignore an `AXValue` set leave the form blank or submit the old value; the
  `CGEventPostToPid` path covers them at the cost of a slower fill. V0 measured this on one emulated React-style page: Safari's set
  fires no `input` event and the controlled input reverts, while Chrome for Testing 156 and Firefox 159 fire a trusted `input` and keep
  the value. The executor cannot detect an ignored set (read-back shows bullets of the right length either way), so the mode is chosen
  per browser up front (§3.7). Real React and Vue were not run.
- **R4 Executor key theft in the guest.** Tier B depends on a non-admin guest user and SIP, which only the separate Tier B base
  provides (decision g); today's base, with its admin `agent` user, and any base that disables SIP drop the executor to Tier C
  automatically (the engine reports it). Two bases to build and keep current is the cost.
- **R5 Sites that echo secrets.** An error page that prints the password back, or a "confirm your password" page that shows it.
  Out of the vault's reach; the audit records the origin.
- **R6 Unattended abuse inside the grant.** A hijacked bot can log in as often as the limits allow, to the sites the user bound.
  Limits, the lease, the breaker and the audit bound and expose this; per-use stays available.
- **R7 The session after login.** Cookies and tokens the site issues are readable at Tier C and possibly Tier B; E4's egress
  allowlist is the mitigation.
- **R8 A compromised authoring Mac.** It can author any widening. Local authentication on every widening raises the bar; the
  replicated audit makes it visible.
- **R9 Existing AAD overclaim.** `SealedCredentialRecord` claims `updatedAt` is bound (`RunnerMessages.swift:794`) but binds only
  the kind (`:818`). The vault checks inside the plaintext; the existing kinds keep the gap. Fixing it for them is a separate,
  versioned change, flagged here.
- **R10 Headless meshes have no operator.** Handoff fallback needs a human; on a pure `hydrangead` mesh a refused fill stays refused,
  and so does a fill into an app that exposes no accessible secure field (decision f). Widenings authored there wait for a Mac.
- **R11 Terms of service.** Automated login may breach some sites' terms; this is the user's choice per entry, and the UI says so
  once.
- **R12 Lease renewal by machines.** Because any member heartbeat renews the grant lease, a compromised or stale member `hydrangead`
  keeps a partitioned broker's lease alive as long as it hears from it. Renewals name the entry version, so a revocation that reaches
  the renewing device stops its renewals; the hard expiry, which nothing renews, and the per-entry kill switch bound the rest.
- **R13 One item per entry (added 2026-11-10, from V1).** A vault entry is one secret-store item holding the whole record, so reading
  a label, a binding or a grant decrypts the secret too. V1 softens it with `VaultEntryCodec.decodeMetadata`, which decodes the
  record into non-secret fields only (and `decodeMetadata(wiping:)`, which wipes the input), but the store still reads and parses the
  whole item, so the secret bytes are in memory for that time. To be settled before V3's `credentials_list`, which returns labels and
  origins for every entry on every call. Not decided; two options are a metadata index next to the items, or splitting metadata from
  secret.
- **R14 This-device-only items are lost on restore or migration (added 2026-11-10, from V1).** Vault Keychain items are
  this-device-only, so a restore from backup or a migration to another Mac does not carry them. Until V2's replication exists, the
  only copy of an entry is on the Mac that authored it.

**Found during V0, outside the vault's scope.** Two defects in today's guest agents, confirmed in source by the V0 critic pass
(line numbers as of this commit). They are scheduled for the next wave as ordinary fixes, not as vault work, though V5 and V6 depend
on both being fixed.
- **macOS `ax_dump` picks a stale frontmost application.** `opAXDump` reads `NSWorkspace.shared.frontmostApplication` whenever the
  request has no `pid` (`guest/NucleicVMAgent/Sources/NucleicVMAgent/Ops+AX.swift:37-41`). It runs on a per-connection thread
  (`AgentListener.swift:43`) while the main thread sits in `dispatchMain()` (`main.swift:54`), which services the main queue but
  never runs the main run loop, where AppKit refreshes this state, so the value is cached and a terminated app keeps its old pid.
  Observed: with Firefox frontmost it dumped Safari twice, and after Safari was restarted it dumped the dead Safari pid. The host
  never passes a `pid` (`hydrangea/Sources/HydrangeaWorkspacesDarwin/MacOSBase/VZWorkspaceEngine+ComputerAgent.swift:142`), though the
  agent accepts one. Fix: read the frontmost app from the system-wide element (`AXUIElementCreateSystemWide` plus
  `kAXFocusedApplicationAttribute`, then `AXUIElementGetPid`) and cross-check it against `AXFrontmost` on the app element, or replace
  `dispatchMain()` with a real main run loop and read `NSWorkspace` on the main thread, rejecting an app whose `isTerminated` is true;
  return the `pid` and a frontmost flag in the reply, and have the host pass `pid` when a target app is known.
- **Linux `ax_set_value` reports success with no effect.** `op_set_value` calls `org.a11y.atspi.EditableText.SetTextContents`
  (`guest/nucleic-a11y-agent/src/main.rs:101-104, 542-564`). It never calls `GetInterfaces`, so the "not editable text" branch
  (`main.rs:556`) fires only if building the local proxy fails, and Chromium's missing interface surfaces as "setting the value
  failed ... UnknownMethod" (`main.rs:562`). On success it discards the returned boolean (`Ok(_)`, `main.rs:561`) and does no
  read-back, so Firefox ESR 140's no-op returns `{"ok":true}`. Fix: check that `EditableText` is in `GetInterfaces` and return a
  clear "not editable, type instead" error if not; treat `false` as failure; read the Text `CharacterCount` afterwards, return it,
  and report "set had no effect" when nothing changed. A read-back cannot prove a web framework took the value, so keep this
  path off the vault's browser fill.

## 10. Open decisions for the owner (each with a default)

All open defaults (1 to 13 and 15) ACCEPTED by the owner on 2026-11-10 (decision i); 14 was decided 2026-11-08. Each item below is marked.
Items 16 to 25 were raised by the V0 results on 2026-11-10 and are all DECIDED on 2026-11-10 (second round) at their recommended
defaults. Items 26 to 34 are the V1 defaults accepted in the same round. Items 35 to 39 are the V2 work breakdown's questions
V2-Q1 to V2-Q5 (§6.1.11), decided by the owner on 2026-11-11 (third set, decisions o to s). Items 40 to 42 record V3-Q2 to V3-Q4
(decisions u to w, 2026-11-14) and items 43 to 46 the four owner decisions that V3's reviews raised, decided on 2026-11-14
(decisions x to aa); item 47 records the owner's answer of 2026-11-15 on V3's four public declarations (decision ab). Items 48
to 51 are the V4 work breakdown's questions V4-Q1 to V4-Q4 (§6.3.11) and items 52 to 56 the E1 work breakdown's questions E1-Q1
to E1-Q5 (§4.1.13), all written 2026-11-15; items 52 to 56 were answered or defaulted the same day (decision ac, below), and items
48 to 51 are OPEN except that item 51 (V4's size) is answered by the owner's standing decision of 2026-11-15, 'Accept; size at
breakdown': V4 counts 15 eng-days. The supervisor's own decisions are in §6.2.11 (V3-D8 to V3-D22), §6.3.12
(V4-D1 to V4-D25) and §4.1.14 (E1-D1 to E1-D27).

1. **Minimum tier for standing grants.** Default: B. Alternative: allow C with a per-entry warning. Decided 2026-11-10 (default).
2. **Grant lease.** Default: 7 days, renewed by the heartbeat of any member device other than the broker (a Mac or a member
   `hydrangead`), so unattended bots on a headless-only mesh keep running with no Mac online; plus an optional hard expiry per entry
   (default none) and a per-entry kill switch. Trade-off: machine renewal keeps bots alive without a human, at the cost that a
   partitioned broker still in touch with any member keeps filling until a revocation reaches that member (R12); the hard expiry is
   the user's bound when that matters. Alternatives: renewal by Macs only (bots stop within 7 days of the last Mac going offline),
   24 hours, or none. Decided 2026-11-10 (default).
3. **Audit reach.** Default: replicated to Macs and `hydrangead` hosts, 90 days; phones notified of refusals and breaker trips only.
   Alternative: phones also notified of every standing fill. Decided 2026-11-10 (default).
4. **Username visibility.** Default: a masked hint. Alternative: hidden entirely, or shown per entry. Decided 2026-11-10 (default).
5. **Submit by default.** Default: a password fill submits. Alternative: the agent presses the button itself. Decided 2026-11-10 (default).
6. **`autoAccept` default for headless devices.** Default: off, ticked per entry and per device. Alternative: on when the delivery
   is to a `hydrangead` host. Either way, `autoAccept` applies only to widenings authored on a member Mac (§3.3). Decided 2026-11-10 (default).
7. **Binding default.** Default: exact host; registrable domain is opt-in per binding. Decided 2026-11-10 (default).
8. **Companion item.** Default: approve E1 to E4 after V3, E1 first (smallest, removes the most widely held token). Alternative:
   defer. Decided 2026-11-10 (default; owner: GO after V3, all four, E1 first, decision j).
9. **External password-manager import.** Default: a one-time, file-based import on the Mac (1Password `.1pux`, Bitwarden JSON, CSV)
   of entries the user selects, each landing as `perUse` with exact-host bindings; no live bridge in v1. Alternative: a host-side
   bridge to the 1Password or Bitwarden CLI as a read-only source the broker opens per fill, so the vault never copies those
   secrets. Decided 2026-11-10 (default).
10. **Third-party executor admission.** Default: once per executor on an authoring device, by fingerprint. Alternative: per class. Decided 2026-11-10 (default).
11. **Per-use approvals from the phone.** Default: allowed, biometric (risk `.network`). Alternative: Macs only. Decided 2026-11-10 (default).
12. **A rotation verb** (the executor generates a new password, fills old and new fields, and the vault stores it). Default:
    deferred. Decided 2026-11-10 (default).
13. **Passkeys.** Default: out of scope; a later item would make the broker a WebAuthn authenticator for executor-owned browsers. Decided 2026-11-10 (default).
14. **Tier B "no exec" rule.** Decided 2026-11-08 (decision g): a session holding standing-grant fills boots the hardened Tier B
    base and is computer-use only; `mac_vm_exec` and `linux_vm_exec` are not bound. Kept here so the numbering holds.
15. **Naming.** Default: "Passwords" in the Mac UI, `vault` in code and CLI, proposed tracker label Track V. Decided 2026-11-10 (default).
16. **macOS fill mode per browser.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: AX set for Chrome and Firefox, in-guest typing
    for Safari. AX set fires `input` and cannot land in another element (Chrome for Testing 156 and Firefox 159, one emulated
    React-style page), while Safari's AX set silently leaves controlled forms blank.
17. **Linux fill path.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: uinput typing as the only browser fill path, at Tier C
    (per-use only) on Linux until a hardened Linux base exists, because it cannot be aimed at one process and a same-user
    listener sees the keys.
18. **Firefox ESR on Linux Tier B.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: exclude ESR 140 from Linux Tier B while its
    debug port cannot be closed by policy, and re-test a current Firefox before V6, because one same-user process read the filled
    value through that port.
19. **A separate system user for the Linux agent.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: no for the AT-SPI client (it
    must be on the session bus), yes for the key and the typing helper, and take `agent` out of `sudo` and `input` on any
    fill-capable Linux base, because that is where the secret is actually exposed.
20. **Redaction and the reveal toggle.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: redact filled values from `ax_dump` and
    refuse the show-password control during the watch, plus screenshot blanking by fingerprint and clearing the field on a flip,
    because R2 is confirmed open on both platforms and the model's normal tools can press the toggle.
21. **The browsers' own password managers on Tier B.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: turn them off for all
    three, with the effect verified in V5b, because Safari's save sheet took keystrokes and showed a character in clear.
22. **Restrict fills to browsers identified by code signature.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: yes, by
    designated requirement on macOS and an exe allowlist on Linux, because policy keys bind to a product's domain, so an unlisted
    Chromium build runs unlocked.
23. **Focus check per keystroke on macOS.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: per keystroke rather than only before
    and after, because it costs one accessibility call per key, small next to about 60 ms per character, and it caught the
    save-sheet case.
24. **Watch duration.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: until navigation, capped (for example 10 minutes),
    because the reveal toggle can be pressed at any time after 15 s.
25. **Pre-deny Automation through a PPPC profile on Tier B.** DECIDED 2026-11-10 (second round, default adopted; raised by V0). Recommended default: yes, because the
    TCC consent prompt was clicked through computer use.
26. **Vault entry secret shape (V1).** Decided 2026-11-10 (second round, default): an entry's secret is one JSON key, `password`,
    `token` or `value`, according to the entry type.
27. **UUID case (V1).** Decided 2026-11-10 (second round, default): UUIDs in `vault-entry/<uuid>` and in the model are lowercase.
28. **Unknown top-level fields (V1).** Decided 2026-11-10 (second round, default): unknown top-level fields of a `VaultEntry` are
    preserved on read and write.
29. **Host storage form (V1).** Decided 2026-11-10 (second round, default): binding hosts are stored as ASCII (punycode) labels.
30. **Binding `path` matching (V1).** Decided 2026-11-10 (second round, default): a binding `path` matches as a segment prefix.
31. **Hard expiry (V1).** Decided 2026-11-10 (second round, default): a hard expiry (`limits.notAfter`) refuses with
    `grantHardExpired` and offers no per-use approval.
32. **`VaultEntryStore` in V1.** Decided 2026-11-10 (second round, default): V1 includes a minimal `VaultEntryStore` with no
    production caller.
33. **Keychain accessibility (V1).** Decided 2026-11-10 (second round, default): vault Keychain items are this-device-only.
34. **Managed Git when the presence check fails (V1).** Decided 2026-11-10 (second round, default): Managed Git shows "unknown"
    when the Keychain presence check fails.
35. **Versions authored by a device that is later unpaired (V2-Q1).** DECIDED 2026-11-11 (owner, decision o, V2-D7; the
    permissive option, not the critic's recommendation): they stay in force where applied; new versions from that device are
    refused; "Revoke all standing grants" is the remedy for a lost device. Alternative not taken: hold each such entry until a Mac
    confirms it.
36. **A member's pinned kind `mac` as an authoring class (V2-Q2).** DECIDED 2026-11-11 (owner, decision p, V2-D8; strict):
    `autoAccept` is honoured for no author in V2, so every new entry and widening is held until confirmed on the receiver.
    Revisit once the mesh protects a pin's kind (tenancy T3-10 is the likely opening).
37. **`delivery` additions and `autoAccept` turned on (V2-Q3).** DECIDED 2026-11-11 (owner, decision q, V2-D9; strict): both are
    widenings.
38. **A Mac's recently-deleted copy beyond deletion (V2-Q4).** DECIDED 2026-11-11 (owner, decision r, V2-D10; strict): also on a
    withdrawal and when a new version drops the old secret, 30 days.
39. **The node's vault delegate as public SDK surface (V2-Q5).** DECIDED 2026-11-11 (owner, decision s, V2-D11): approved; §8
    item 11.

40. **Who confirms a held change on a `hydrangead` (V3-Q2).** DECIDED 2026-11-14 (owner, decision u, V3-D1; the recommended
    option (a)): the daemon's operator confirms a held new entry or widening for its own copy; a rotation held under decision t
    waits for a Mac, whose confirmed version then applies on the daemon. Built in `VaultReplicator.confirmHeld` (table L3,
    §6.2.3).
41. **A fill's audit event names the executor and the site (V3-Q3).** DECIDED 2026-11-14 (owner, decision v, V3-D2; option (a)):
    the executor's ID in clear and the site as a digest salted with the entry ID, in the event's `fields`. Built in
    `VaultFillAuditFields` (§6.2.4, P1).
42. **`credentials_list` shows an entry's label (V3-Q4).** DECIDED 2026-11-14 (owner, decision w, V3-D3; option (a)): cut to 64
    characters and cleaned. Built in `VaultFillChecks.cleanedForAgent` and `VaultBroker.list`.
43. **What an agent's misfills may switch off (V3-Q5; raised by the first review as OQ1).** DECIDED 2026-11-14 (owner, decision x,
    V3-D4; the recommended option (b)). The question: can any agent switch off a login, or every fill on the device, for every
    session? (Before the decision, 3 calls to a workspace outside the session suspended that entry for all sessions, 6 across two
    sessions suspended all fills on the device, and nothing expired.) The decision: the session key stays as built; the entry and
    device keys ignore `workspaceNotAllowed`; an entry or device suspension lifts by itself after 30 minutes, with an audit record
    (`breakerResumed`, reason `expired`). Options not taken: keep it as built; entry and device keys only alert. Built in
    `VaultBreaker.countsAcrossSessions` and `tripExpiryMilliseconds` and `VaultBroker.expireSuspensions()` (§6.2.3, the breaker's
    as-built note); "owner decision D1" in the code.
44. **What `credentials_list` shows the agent (V3-Q6; OQ2).** DECIDED 2026-11-14 (owner, decision y, V3-D5; the recommended option
    (b)). The question: should the list show every site the user has a login for, including for entries this product may never
    use? The decision: only entries this product may use; without an origin filter, the label and the kind and no sites; sites
    only for the origin the agent names. Options not taken: keep it as built; require the origin filter. Built in
    `VaultBroker.list(origin:in:)`, with `productMayUse` and `devicesMayServe` (§6.2.3, rule M's as-built note); "D2" in the code.
45. **Re-checking the page after a long approval (V3-Q7; OQ4).** DECIDED 2026-11-14 (owner, decision z, V3-D6; the recommended
    option (b)). The question: should the page be looked at again when a person took long to approve a fill? The decision: when
    an approval took longer than 10 s, the page is attested again before filling, and a changed page refuses. Option not taken:
    keep it as built. Built in `VaultBroker.secondLookAfterNanoseconds` and `attestAndRelease`, with
    `VaultFillChecks.samePageAndField` (§6.2.3, table B's as-built note); "D3" in the code.
46. **A daemon that deletes an entry and creates a new one in its place (V3-Q8).** DECIDED 2026-11-14 (owner, decision aa, V3-D7).
    The question: may a member daemon delete an entry and create a new one in its place? The decision: accepted; wave V7 must
    show it to the person: "new entry from X shortly after X deleted Y". Nothing in V3 implements it beyond the existing rules (the
    deletion is honoured and a Mac keeps its 30-day copy, V2-D6; the new entry is held until confirmed, V2-D8); the display is
    V7's (§6.2.11, item 25).
47. **V3's public declarations beyond the approved list (V3-Q9).** DECIDED 2026-11-15 (owner, decision ab, V3-D23; the option
    '1, 2, 4; make 3 package'). The question: four public declarations in the committed V3 code (§8, 'V3 as built') are not on
    the approved list; which stay public? The decision: `VaultFillRequest.additionalData(nonce:attestationDigest:entryID:version:fields:submit:)`,
    `VaultFillPayload: CustomReflectable` and the fake executor's `CustomStringConvertible`, `CustomDebugStringConvertible` and
    `CustomReflectable` conformances are approved as public; `VaultFakeExecutor.executorClass` becomes `package` access, in
    commit `5945a33ca` (2026-11-15, verified on macOS). This confirms the associated data that binds `fields` and `submit` (V3-D14, §6.2.11). The three
    dependency changes to existing targets in `Package.swift` were not put to the owner as a question; they stay recorded as
    changes the owner has been told of (§8).

**Open for the owner after V3** (`e93cccff0c`). Answered 2026-11-15 and no longer open: the four public declarations (item 47)
and V3's estimate of 16 days (accepted, §6.2.8). What remains below is not approved.
- The three dependency changes to existing targets in `Package.swift` (recorded in §8 as changes the owner has been told of; not
  put to the owner as a question).
- The supervisor's decisions V3-D8 to V3-D22 (§6.2.11), which the owner may overturn; among them V3-D8 and V3-D9 (the copies of a
  displaced held record), V3-D10 (the username hint), V3-D17 (the denial caps) and V3-D21 (the browser allowlist). V3-D14 is
  confirmed by the owner (item 47).
- `.cancelRun` on a per-use card denies the fill and does not cancel the run, where the plan says it does (§6.2.11, item 27).
- Which browsers are on the allowlist: Chrome's team ID is not recorded, and each browser added is an owner decision (§6.2.11,
  items 21 and 22). Not asked on 2026-11-15; the default is that Chrome joins the allowlist when its team ID has been read from a
  real install (V5).
- Every node with the vault on advertises `canServeLiveViews` (§6.2.11, item 34).
- The conformance result keeps reporting a skipped case as passed with a `skipped:` detail until V5 (V3-D11), and the two
  product-named executor classes (§6.2.11, item 24) are decided in V5. Not asked on 2026-11-15; these are the defaults.

**V4's questions (breakdown written 2026-11-15, §6.3.11), OPEN.** Each has a default the parts are written to.

48. **Lease renewal moves to its own wave, V4b, before V8 (V4-Q1).** Options: (a) yes, V4b (4 to 5 days) after V4 and before V8;
    (b) keep renewal in V4 (V4 about 19 to 20 days); (c) renewal with V7. Default: (a). Blocks nothing in V4; decides when V4b
    starts. Consequence of (a): until V4b a standing grant stops at its author's expiry, and one a daemon authored is not usable on
    that daemon (B2 refuses the broker's own renewal); per-use entries are unaffected. This changes what §6 said V4 delivers
    (V2-D1 had put renewal in V4).
49. **Who may use the vault verbs on a daemon's control socket and answer a fill card there (V4-Q2).** Options: (a) only the
    daemon's own user as a client holding `operator`, reads included; (b) a new right `vault.admin` (and `vault.approve`)
    grantable to a group client by name; (c) no control verbs, a local command with the daemon stopped. Default: (a). Blocks Q1
    and Q5.
50. **"Cancel the run" on a fill card (V4-Q3; V3's open point 27).** Options: (a) it cancels the run, through the lease's
    `cancelRun` as every other tool's card does on the daemon, else the session controller's `interrupt`; (b) a denial only, as
    V3 built it. Default: (a). Blocks row VA2.
51. **V4's size (V4-Q4).** Options: (a) accept 15 eng-days against 3 (core 63 to 75, and to 80 with V4b at 5); (b) cut the
    daemon's audit log and `vault audit` (about −0.5) and/or the terminal prompt (about −0.5). Default: (a). Blocks scheduling.
    **NO LONGER A QUESTION, 2026-11-15:** option (a) by the owner's standing decision 'Accept; size at breakdown'; V4 counts 15
    eng-days and the core 63 → 75 (V4b is not added: 79 to 80 with it, while V4-Q1 is open).

Not asked, a default: `vault.enabled` is true on a daemon. After rows VO4 and VW the tools are dark in V4 whatever it says; it is
revisited in V8 (§6.3.11). The supervisor's decisions V4-D1 to V4-D25 (§6.3.12) may be overturned.

**E1's questions (breakdown written 2026-11-15, §4.1.13), ANSWERED OR DEFAULTED 2026-11-15 (owner, decision ac).** Each was put as
a multiple-choice question and the owner chose the recommended option every time, so each is the default the parts are written to.

**Decision ac (owner, 2026-11-15; E1's public declarations and E1-Q1, E1-Q2 and E1-Q4).** (1) The two public declarations of
E1's Part A, `ClaudeTokenProxy.UpstreamPathPolicy` and `guardedUpstream(_:policy:log:)`, are approved as public (§8 item 1,
'Approve both'). (2) The daemon's model proxy (Part D, about 2.5 eng-days) is built with the proxy-secret wave, not in E1; until
then the daemon's containers keep the plaintext access token; it lands before any guest-started session can run on a daemon
(E1-Q1, 'With the proxy-secret wave'). (3) A per-session Claude container no longer receives the user's OpenAI, xAI and other
providers' keys; a script in such a session that calls another provider with the user's key stops working until the user
supplies a key (E1-Q2, 'Remove in E1'). (4) MCP servers' secrets in the seeded `.claude.json` stay, and E1 leaves the entries;
recorded as an open exposure for E3 (E1-Q4, 'Later, with E3'). Not asked, the default recorded: E1-Q3, Anthropic API keys later,
with E2. E1-Q5, the size, is not a question any more: by the standing decision 'Accept; size at breakdown' E1 is 5.5 eng-days
(the plan had 2).

52. **The daemon: Part D now, or with the proxy-secret wave (E1-Q1)?** Options: (a) with the proxy-secret wave, because on the
    daemon's host network the proxy needs required admission from its first request; (b) in E1, about 2.5 more days. Default: (a).
    Blocks nothing in E1's Parts A and B. Recorded either way: Part D lands before any guest-started or otherwise untrusted session
    can run on a daemon; the daemon's `.vm` placement keeps the token until a VM proxy exists. **DECIDED 2026-11-15 (owner,
    decision ac; option (a), 'With the proxy-secret wave').**
53. **Other providers' keys in a per-session Claude container (E1-Q2).** Options: (a) removed in E1 (a script in such a session
    that calls OpenAI, xAI or another provider with the user's key stops working; shared containers and Codex or Grok containers
    keep them); (b) left until E2. Default: (a). Blocks Part B's port change. **DECIDED 2026-11-15 (owner, decision ac; option
    (a), 'Remove in E1').**
54. **Anthropic API keys, the other lane (E1-Q3).** Options: (a) later, with E2's key-injecting proxy; (b) now, a placeholder key
    and a proxy-injected `x-api-key` (about +0.75 day). Default: (a). Blocks nothing in E1. **DEFAULTED 2026-11-15 (not put to
    the owner): (a).**
55. **MCP servers' secrets in the seeded `.claude.json` (E1-Q4).** Options: (a) later, with E3 or an item of its own, together with
    the resolved MCP secrets in the `claude` process environment; (b) in E1, drop `mcpServers` from the seed unless external MCP is
    on (about +0.25 day). Default: (a). Blocks nothing in E1. **DECIDED 2026-11-15 (owner, decision ac; option (a), 'Later, with
    E3').** An open exposure until E3: the seeded `mcpServers` and the resolved MCP secrets in the `claude` process environment.
56. **E1's size (E1-Q5).** Options: (a) accept 5.5 eng-days against 2 (8 with Part D); (b) move the path guard and its lever to the
    proxy-secret wave (about −0.75; until then any path is forwarded with the user's bearer). Default: (a). Blocks scheduling.
    **NO LONGER A QUESTION, 2026-11-15:** the owner's standing decision 'Accept; size at breakdown' makes E1 5.5 eng-days (E1 to E4
    17 → 20.5); option (b) was not chosen. Part D's 2.5 is not in E1 (item 52).

Not asked, defaults recorded (§4.1.13): the stand-in's value and rule; `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` in proxied
containers (no telemetry, no bootstrap call, no update check from them; it rests on one CLI version measured); table EP with its
log-only lever, default enforce, after one day of log-only on the owner's machines; Linux `nucleicd` and Windows outside E1 with
their exposure stated; the rollback lever `nucleic.claude.tokenProxy`. The supervisor's decisions E1-D1 to E1-D27 (§4.1.14) may be
overturned.

**E1 built (2026-11-15, `d74ce3247`; not on `dev` until the owner squashes the branch).** Built as decision ac approved it; the
supervisor's decisions made during the build, among them the reversal of E1-D17, are E1-D20 to E1-D27 (§4.1.14). Open for the
owner: running the drills of §4.1.9 (E1-O1 to E1-O3 and E1-O5) on a Mac, including one day of the path rule in log-only mode. The
next item is the hardening slice H1 (§4.1.14, open points 8 to 16), then tenancy T5a.

**Recorded by the V4 breakdown for later waves (2026-11-15).**
- *V7.* Who else may answer a fill card of a daemon session (a Mac over the mesh, a phone), and whether the responder's device
  ID is passed through the public control delegate (`HydrangeaHostControlDelegate.respondToApproval(_:_:by:)` receives only a
  label carrying 8 characters of the device ID, `ResponderLabel.compose`); in V4 every mesh answer to a fill card is refused
  (V4-D5). With it, the critic's question: does the Mac app ever answer a remote session's approval automatically? And what a
  mesh mirror may see of a fill card: today it receives the title (the attested top origin, the app, the cleaned label, the
  workspace) and the input, because nothing reduces fill cards on the wire (§6.3.3, C2 restated).
- *V8.* Sessions started over the mesh get no vault tools in V4 (row VO3), and drill D1 starts its session over the mesh: V8
  must decide how such a session becomes eligible. It needs the daemon to learn who started it: `HydrangeadNodeControl.startChat`
  receives no source device (the node's `dispatch(chat:requestID:from:)` has it, `HydrangeaServerBridgeAdapter.swift:700-707`),
  a constraint recorded for tenancy T5. V8 also adds the VMs leased to a session to rule VW and revisits the `vault.enabled`
  default.
- *V4b.* Whether daemons pair with each other: only V4b's renewal between two daemons needs it (§6.3.13).

## 11. Tracker summary (Track V)

```
Track V Credential vault and fill broker | L | planned 2026-11-08, 75 eng-days core (63 until V4's breakdown, 52 until the owner's answers earlier on 2026-11-15, 49 until V0; 52 approved 2026-11-10; 63 accepted 2026-11-15: V3 6 to 16, V5 7 to 7.5, V6 4 to 4.5; 75 accepted 2026-11-15 by the standing decision 'Accept; size at breakdown': V4 3 to 15; V4b at 4 to 5 not added, 79 to 80 with it) (HYDRANGEA_CREDENTIAL_VAULT_PLAN.md).
V0 done 2026-11-10 (docs/spikes/VAULT_V0_RESULTS.md): §8 items 7 and 9 approved as revised 2026-11-10 (second round); §10 Q16 to Q25 decided at their defaults and the V1 defaults Q26 to Q34 accepted; V5 +1, V5b +1, V6 +1 approved (core 52).
Owner decisions 2026-11-08: Hydrangea owns the vault and fill-broker contract (hydrangead serves it, no Nucleic needed); per-entry standing grants with site/app binding, per-use optional; fills only by host-trusted executors into verified secure fields, never by code in the agent container.
Second round 2026-11-08: hydrangead defaults to PeerKind headless (runner boxes set node.kind=cloud); secrets never typed by host keystrokes, set only by the attesting guest a11y agent under the host input lock, else operator handoff; Tier B is a separate hardened macOS base (non-admin agent user, lockdown profile, no exec) for sessions with standing-grant fills.
Entries: one CredentialKind per entry (vault-entry/<uuid>) on SecretStore, sealed per consenting device; widening changes held until confirmed (long-term design: auto-applied by signed autoAccept only when authored on a member Mac; V2 ships the strict rule, V2-D8: nothing is applied automatically and autoAccept is honoured for no author); grant lease 7 d renewed by any other member's heartbeat, optional hard expiry, per-entry kill switch; replicated signed audit (vault.audit), sent in V2 only to recipients that advertise canHoldVaultEntries (long-term design: filtered per recipient for guests, arriving with fill events in V3).
Broker: agents hold session handles; credentials_list / credentials_fill / credentials_request_operator (SDK tool endpoint, and on the Nucleic side through MCPApprovalServer / NucleicToolEndpoint); no read verb; executor attests app, origin and secure field over org.hydrangea.vault.fill (admits control scope or credentials.receive), re-verifies before set, watches after; tiers A/B/C, standing needs B.
Wire: new kinds family, canHoldVaultEntries + canHostVaultExecutors bits, two cast channels, one SDK live view, EnumerableSecretStore (closes S5 presence gap); protocol-abi byte-identical.
Waves: V0 spike 2 (done), V1 store 5, V2 replication 6, V3 broker 16 (6 until 2026-11-15; 16 accepted 2026-11-15; BUILT 2026-11-14, `e93cccff0c`, not wired), V4 hydrangead 15 (3 until its breakdown of 2026-11-15, §6.3; accepted 2026-11-15 by the standing decision 'Accept; size at breakdown', V4-Q4 no longer a question), V4b grant-lease renewal 4 to 5 (planned, not broken down, proposed, not in the totals), V5 macOS executor 7.5 (7 until 2026-11-15, 6 before V0), V5b Tier B base image 5 (4 before V0), V6 Linux executor 4.5 (4 until 2026-11-15, 3 before V0), V7 Mac UI and Nucleic-side tools 8, V8 acceptance with the cross-host computer-use relay 6; optional V9 browser executor 6; companion E1-E4 (no plaintext creds in containers, egress policy) 20.5 (17 until 2026-11-15: E1 2 to 5.5 at its breakdown, accepted by the same standing decision).
Decided 2026-11-10: all 14 owner decisions with defaults (Q14 decided by g), including external password-manager import; the §8 SDK list is approved and the companion item is a GO.
V3 BUILT 2026-11-14 (commit e93cccff0c on nucleic/tidy-coral-lynx-jkxd; not yet on dev, the owner squashes the branch), NOT WIRED (§6.2): the fill broker (list, fill, request-operator over table B), the executor contract, registry and fake executor, the fill view org.hydrangea.vault.fill, the conformance library, the three agent tools (HydrangeaVaultTools, internal) and the private-result marker, and the hold of a rotation authored by a device that is not a member Mac (decision t, rules E and A). Verified on macOS (hydrangea 6,410 Swift Testing + 43 XCTest) and on Linux (29 modules, 6,558 + 36); convergence 553 PASS, 0 DRIFT; protocol-abi untouched (545 of 545).
After V3 nobody can fill anything: no production code builds the broker, registers an executor or serves the tools, and the only executor is the fake one, admitted only in tests. Live on a node with the vault on: the rotation hold, the capability canHostVaultExecutors (live views forced on), the fill view answering an empty executor list, and the reduction of vault tool results and call inputs on the sync wire and in hydrangead's control replies.
Owner decisions 2026-11-14: u to w (V3-Q2 to V3-Q4) and x to aa (suspensions are scoped to the session for workspace misses and expire after 30 minutes; the list shows only entries the product may use and no sites without an origin; a second look when an approval took over 10 s; a daemon's delete-and-recreate accepted, V7 shows it). Supervisor decisions V3-D8 to V3-D22 (§6.2.11) may be overturned; V3-D14 is confirmed by the owner (2026-11-15).
Owner decisions 2026-11-15: ab (§10 item 47: VaultFillRequest.additionalData(nonce:attestationDigest:entryID:version:fields:submit:), VaultFillPayload: CustomReflectable and the fake executor's description and reflection conformances are approved as public; VaultFakeExecutor.executorClass became package in `5945a33ca`, 2026-11-15, verified on macOS); V3's 16-day estimate accepted (core 52 to 63; platform plan Decisions table).
Awaiting the owner (§8, §10): .cancelRun not cancelling the run; the three dependency changes in Package.swift are recorded as changes the owner has been told of. Not asked, defaults recorded (§10): Chrome joins the allowlist when its team ID has been read from a real install (V5); the conformance result keeps reporting a skipped case as passed with a `skipped:` detail until V5; the two product-named executor classes are decided in V5. Open for later waves (§6.2.11, items 11 to 36): V4 (marker close at the record, ACP tool name, adapter over a run lease peer, endSession, hydrangea.vault.enabled), V5 (executorAdmitted and executorRevoked, tier, Safari path, Chrome), V7 (show a daemon's delete-and-recreate).
Order of the next waves (owner, 2026-11-15): E1, tenancy T5a, V4, then tenancy T5b; the proxy-secret wave (with Part D) and E4 are built before T5b, their place between V4 and T5b being the supervisor's. Owner decision 2026-11-15, ac (§10 items 52 to 56): E1's public declarations ClaudeTokenProxy.UpstreamPathPolicy and guardedUpstream(_:policy:log:) approved (§8); the daemon's model proxy (Part D) with the proxy-secret wave (E1-Q1); other providers' keys removed from per-session Claude containers in E1 (E1-Q2); MCP servers' secrets left for E3, an open exposure (E1-Q4); Anthropic API keys with E2, the default, not asked (E1-Q3); E1's size is the breakdown's, 5.5, by the standing decision (E1-Q5). Open for the owner: V4-Q1 to V4-Q3 (§10 items 48 to 50).
V4 breakdown written 2026-11-15 (§6.3; not built, after E1 and tenancy T5a): parts Q1 control protocol 1.5, Q2 admin API 2, Q4 daemon vault host 3.5, Q5 handlers and CLI 2.5, Q6 tools, routing and ACP 1.5, integration 1, three review rounds 3 = 15 (against 3; accepted 2026-11-15 by the standing decision 'Accept; size at breakdown'); tools dark in production until V8; lease renewal moved to V4b (4 to 5 d, before V8; V4-Q1); open for the owner: V4-Q1 to V4-Q4 (§10 items 48 to 51); supervisor decisions V4-D1 to V4-D25 (§6.3.12).
E1 breakdown written 2026-11-15 (§4.1; being built now, not on dev; the next item built, before tenancy T5a and V4; revised after a critic pass and experiment P0 on Claude Code 2.1.325): Part A plugin 2 (stand-in in CLAUDE_CODE_OAUTH_TOKEN, nonessential traffic off, one spawn table with no plaintext fallback, request-target and URL rules, path guard POST /v1/messages only with a log-only lever, 30 s token deadline), Part B app 2 (no login file in session homes, no read-back into the Keychain, seeded settings and .claude.json scrubbed, other providers' keys out of per-session Claude containers, Windows create env stripped, predicate claudeContainerLoginProxied for tenancy T5), integration 0.5, two review rounds 1 = 5.5 (against 2; accepted 2026-11-15 by the standing decision 'Accept; size at breakdown'); lands with legacy admission (required admission is the proxy-secret wave's); Part D daemon proxy 2.5, built with the proxy-secret wave (E1-Q1 answered, decision ac); E1-Q1 to E1-Q5 answered or defaulted (§10 items 52 to 56); supervisor decisions E1-D1 to E1-D19 (§4.1.14).
E1 BUILT 2026-11-15 (commit d74ce3247 on nucleic/tidy-coral-lynx-jkxd; not yet on dev, the owner squashes the branch; owner's drills E1-O1 to E1-O3 and E1-O5 not yet run; five review rounds): a Claude container holds no login (stand-in token, real token not in ContainerSpec.env while claudeContainerLoginProxied is true, no login file written or read back, closed-list scrub of seeded settings and .claude.json, session-home check re-run before each host-side step, one shared token fetch per proxy, POST /v1/messages only); supervisor decisions E1-D20 to E1-D27 (§4.1.14), E1-D17 reversed; three defects older than E1 left open for the hardening slice H1, which is next, then tenancy T5a.
```
