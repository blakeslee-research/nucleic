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
`hydrangead` hosts per entry, never by default; phones never in v1. A guest device (`HYDRANGEA_NODE_TENANCY_PLAN.md` §3.9) also
needs its signed `credentials.receive` grant to name `vault-entry/*`. `hydrangead`'s accept list gains the prefix. A new capability
bit `WireCapabilities.canHoldVaultEntries`, encoded only when true, is required before anything is sealed to a device, so an old
build never receives a record it would store as an opaque unknown kind.

**Sealing.** Each record is a `SealedCredentialBox` to the recipient's sealing key, kind as AAD, exactly as today. Because the
existing AAD omits `updatedAt` (§2), the plaintext carries `id`, `version` and `clock`, and the receiver refuses a record whose
plaintext disagrees with the clear `kind` and `updatedAt`, or whose version is not newer than what it holds. That closes the
replay-and-redate hole for vault kinds without a wire change.

**Arrival: hold unless auto-accepted.** An entry, or a new version of one, arriving from another device is stored at once (it is
sealed, and its sender chose this device) but classified against the version held:
- *Narrowing* (grant to per-use or disabled, a binding removed, limits lowered, a device or executor removed, the lease shortened)
  applies at once, from any holder that may author.
- *Rotation* (a new secret, username or TOTP seed under unchanged bindings and grant) applies at once, from any holder that may
  author, and is audited.
- *Widening* (a new entry, a binding added or relaxed to registrable-domain, per-use to standing, limits raised, an executor,
  device, product or lower tier added, `revealUsername` turned on) is **held**: the entry keeps its previous fillability (a new
  entry is not fillable and not listed to agents) until confirmed on this device.

A held change is confirmed in the receiving Mac's Mesh Viewer (Confirm and Dismiss, the Track S pattern) or with `hydrangead vault
confirm <id>` for that daemon's own copy. It applies without confirmation only when the change was authored on a **member Mac** (a
user-facing device): `authoredBy` verifies against a device in this device's roster with member trust, kind `mac` and control scope
(never a tenancy-plan guest, whatever kind it declares), and the entry's `delivery` marks this device `autoAccept`. A widening
authored by any `hydrangead` (its authoring CLI included) is held on every receiver, `autoAccept` or not, until confirmed on a Mac;
confirming re-signs it as that Mac's version, which then auto-applies where `autoAccept` is set. A guest never authors: its credential
records, vault entries included, are dropped (`HYDRANGEA_NODE_TENANCY_PLAN.md` §3.9).

*Why.* Under standing grants a widening is the most dangerous edit there is: one compromised device that could rebind a bank login
to an attacker origin, or flip it to standing on every peer, would turn the whole mesh into its executor. Holding makes a widening
need the user on each receiving device, as S2 and S3 hold `hostExecAutoApprove` and executable config. A headless device has no one
to confirm, which is exactly the case decision 2 exists for, so the escape hatch is the sender's explicit, signed, per-device
`autoAccept`, set on the Mac where the user authored the change and gated there by local authentication (Touch ID or the login
password through LocalAuthentication) for every widening. Rotations apply at once because a stale password helps nobody and does
not move authority.

**Conflicts.** Whole-record last writer wins by `(version, clock)`; the loser's secret goes into `history`, so two Macs editing the
same entry within seconds lose nothing that cannot be restored. A concurrent narrowing and widening resolve to the narrowing for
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

**Audit: replicated, recommended.** Every broker decision (fill, refusal with its reason code, approval, hold, confirm, revoke,
lease expiry, circuit-breaker trip) is one audit event: entry ID, label digest, origin, executor, device, session, outcome, never a
secret or a username. Each device appends to a local hash chain signed by its identity key and publishes events on a new cast
channel `vault.audit` (stream, `minimumScope: .control`, 90-day retention, Macs and `hydrangead` hosts as subscribers). It is
filtered per recipient: members receive every event; a tenancy-plan guest, admitted when it holds `credentials.receive`, receives
only the events for fills it requested or executed (`HYDRANGEA_NODE_TENANCY_PLAN.md` §3.5, item 8). Replicated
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
| V2 Replication (portable) | M | 6 | `vault-entry/<uuid>` kinds, prefix admission in the SDK and `hydrangead`, `canHoldVaultEntries`, plaintext version and clock checks, widening classifier and held store, `autoAccept` honoured only for member-Mac authors (a `hydrangead`-authored widening held until confirmed on a Mac, confirm re-signs), withdrawn stubs, tombstones, conflict rule with `history` (3.5). Grant lease renewed by member heartbeats (never the broker's own), hard expiry, per-entry kill switch (1). Audit hash chain and the `vault.audit` cast channel with per-recipient filtering for guests (1.5) | After V1 and Track T's T2, with S1's sealed `mcp-secret-bundle` kind. Its audit hash chain and per-recipient filtering are reused by the external agent gateway's `gateway.audit` channel (gateway G2; 2026-11-11) |
| V3 Broker and tools (portable) | M | 6 | `HydrangeaVault` module: `credentials_list`, `credentials_fill`, `credentials_request_operator` on the tool endpoint, session-scoped handles, the decision pipeline with reason codes, nonces, token buckets, breaker (2.5). Executor registry and `vault.executors` channel (automatic class admission on member Macs only), signed attestations and receipts, the `org.hydrangea.vault.fill` live view admitting control scope or `credentials.receive` (2). Private-result marker, log redaction, TOTP, `fixtures/vault-fill/v1`, a fake executor and the conformance suite (1.5). The attestation and receipt formats, the fake executor and the conformance suite follow §8 item 7 as approved in its revised shape (2026-11-10, second round; no longer blocked on the owner); the suite gains V0's cases (Safari's save-password sheet, a background target, a minimised window, Firefox's element replacement, a CSS look-alike that reads as bullets, an event-less set, the reveal toggle, a `SetTextContents` that returns `true` and does nothing), absorbed in the 1.5 d | A3 (approvals and session control in the SDK), after V2 |
| V4 `hydrangead` | S | 3 | Daemon wiring, control verbs and CLI with tty secret entry, `fixtures/hydrangead-control` additions, a Linux end-to-end run with the fake executor | D2, after T2's `headless` kind and grants |
| V5 macOS guest executor | M | 6 → 7 (approved 2026-11-10, +1: the fill-mode table, the per-keystroke gate, the fresh-frontmost fix and value redaction below are not in the 6 d; an estimate, not measured) | `vault_attest`, `vault_fill`, `vault_watch`; bundle ID, designated-requirement code identity and `AXURL` attestation; every §3.5 check; re-verify-then-set; read-back (length and masking only); a fill mode chosen per attested app (AX set for Chrome and Firefox, in-guest `CGEventPostToPid` typing for Safari) and written into the attestation and receipt; the foreground gate before focusing, before the fill and after (per keystroke when the owner agrees, §10 Q23), comparing the app's `AXFocusedUIElement`; operator handoff when no accessible secure field exists (no host keystrokes, decision f); watch and clear, re-resolving by URL chain, DOM identifier and frame and tripping on an invalidated element; privileged key helper; `ax_dump` `bundleID`, `pid`, `url` per web area, `domId`, window `main`/`minimized`, a frontmost flag and a fresh frontmost source, with the value of an executor-filled element redacted by fingerprint; registration through the VM engine; the engine's input lock and screenshot blanking keyed on that fingerprint; agent protocol version bump | C5's remaining VM lease items (guest-agent feed, kernel facets): one agent protocol bump |
| V5b Tier B base image (Darwin) | M | 4 → 5 (approved 2026-11-10, +1: the browsers' password managers and PPPC are untested, the Chrome keys need confirming under the real `com.google.Chrome` domain, and V0's own red-team pass was not run, so the base build carries it; an estimate) | A separate hardened macOS base (decision g) beside today's unchanged one: a provisioning variant with a non-admin `agent` user (1); the lockdown profile as a configuration profile, with the measured per-product keys (§3.6: Safari `AllowJavaScriptFromAppleEvents` and `IncludeDevelopMenu`, Chrome `DeveloperToolsAvailability=2` and `RemoteDebuggingAllowed=false` under `com.google.Chrome`, Firefox `DisableDeveloperTools`), extension installs and `javascript:` URLs turned off, Terminal, Script Editor and `osascript` blocked, and, untested and proposed, the browsers' password managers off (§10 Q21) and Automation pre-denied by PPPC (§10 Q25) (1); the VM engine booting this base for sessions that hold standing-grant fills, with no exec tool bound, and reporting the tier (1); a base build and the red-team pass (V0 did not run it) on it (1); the key effects not recorded in V0 (Safari `AutoFillPasswords`, `WebKitDeveloperExtrasEnabledPreferenceKey`) and the Chrome keys under `com.google.Chrome` verified on the built base (1) | The UAMDM base build under provisioning recipe 21 (a C1 owner step): one base-build round |
| V6 Linux AT-SPI executor | S | 3 → 4 (approved 2026-11-10, +1: the fill is a uinput typing helper whose same-uid caller authentication is not designed, not a `SetTextContents` call, and the dump needs active-frame selection and redaction; an estimate) | The same ops over AT-SPI; role `password text`, `DocURL`/`URI` origin, process attestation through the bus pid and `/proc/<pid>/exe`; the fill by uinput typing through a root, socket-activated helper holding the key (not `SetTextContents`), after an AT-SPI focus, under the input lock; the frame `active` plus element `focused` gate with Chromium's asynchronous focus, before and after; app selection by active frame; value redaction in the dump; reports Tier C until a hardened Linux base exists (§10 Q17, Q19); version bump | Right after V5, reusing its executor contract (no tracker item touches the Linux desktop guest agent) |
| V7 Nucleic Mac UI and wiring | M | 8 | Settings, Passwords (hard expiry and "Disable now" per entry); the per-use approval card; the Mesh Viewer Vault section with held, executors, audit, breaker and Revoke all; the transcript card and private diversion in the session event path; `CommandLabelRedaction`; the "no exec tool" state and Tier B base selection for fill-capable VMs; the kill switch (6). The three vault tools on the Nucleic side, through `MCPApprovalServer` and `NucleicToolEndpoint`, over the same broker (2) | The next app-surface slice: the rest of B9 W3 and S3's held-entry UI |
| V8 Acceptance | M | 6 | Drills D1 to D7, Darwin `make test`, a cross-device run (3). A minimal relay of computer-use actions over the workspace-lease view for D1's cross-host leg, unless C5 carries computer-use frames first (3) | D2's acceptance and C5's VM lease acceptance (M4, M5). Its computer-use relay is built as a reusable piece consumed by the external agent gateway's G7 and G8 (2026-11-11) |
| **Core total** | | **52** (approved 2026-11-10: V5 7, V5b 5, V6 4); the earlier approved figure was 49 (V5 6, V5b 4, V6 3) | | |
| V9 Host-side browser executor (optional, Tier A) | M | 6 | Playwright outside the container, the constrained action API, DOM attestation, conformance | After V8 |
| E1-E4 Companion (approved 2026-11-10: GO after V3, E1 first) | L | 17 | §4 | E2 with platform open question 8, E3 with the S5 follow-up, E4 with C3's A5 DNS wiring; E1 after V8. *Superseded 2026-11-11 (owner, D4) for E1:* right after V3, with its per-container proxy secret in the next wave. E1 (2) and E4 (6) now count in the platform total with Track G (gateway G4 and G7 need them); E2 and E3 stay optional |

Size labels are the nearest tracker bucket (S=2, M=5, L=10, B9 §4); days allow for the review rounds recent waves took.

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

## 7. Tests

- **Store.** List and presence never return bytes and never raise UI; prefix filtering; the gated wrapper refuses before startup;
  dual-write read-back.
- **Model and matching.** Canonical round trips; exact host versus registrable domain across the PSL edge cases (`github.io`,
  `co.uk`, IDN, ports, trailing dots); http refused unless `allowInsecure`.
- **Replication.** Per-entry admission; nothing sealed without the capability bit; redated replay refused; every widening class
  held and every narrowing applied at once; `autoAccept` honoured only with a valid `authoredBy` from a member Mac, and a `hydrangead`-authored
  widening held on every receiver even with `autoAccept` set; withdrawal deletes; tombstone wins; concurrent edits keep
  `history`; lease expiry and renewal.
- **Grant lease.** With no Mac online, a second member `hydrangead`'s heartbeat keeps a standing grant filling; the broker's own
  heartbeat never extends it; with only the broker reachable, the lease expires and the next standing fill refuses
  `grantLeaseExpired`; a `limits.notAfter` hard expiry stops fills although heartbeats continue; "Disable now" stops fills at
  once on any holder.
- **Audit filter.** `vault.audit` delivers every event to a member; a guest holding `credentials.receive` receives only the
  events for fills it requested or executed.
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
under it as superseded. Items 7 and 9 are no longer blocked on the owner.

1. **New `CredentialKind` family** `vault-entry/<uuid>`, and prefix-based admission in `managedCredentialKinds` and in
   `hydrangead`'s accept list (today both are fixed lists).
2. **Capability bit** `WireCapabilities.canHoldVaultEntries`, encoded only when true; and an executor-hosting bit
   `canHostVaultExecutors` so a broker only opens `org.hydrangea.vault.fill` to devices that serve it.
3. **Cast channels** `vault.audit` (stream, control scope, 90 days; it also admits guests holding `credentials.receive`, filtered
   per recipient so a guest sees only the fills it requested or executed, while members see all) and `vault.executors` (state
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

Not changed: `SealedCredentialBox`, `SealedCredentialRecord`, `CredentialManifest`, `Risk`, `ApprovalRequest`, every existing
message kind.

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
defaults. Items 26 to 34 are the V1 defaults accepted in the same round.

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

## 11. Tracker summary (Track V)

```
Track V Credential vault and fill broker | L | planned 2026-11-08, 52 eng-days core (49 until V0; 52 approved 2026-11-10) (HYDRANGEA_CREDENTIAL_VAULT_PLAN.md).
V0 done 2026-11-10 (docs/spikes/VAULT_V0_RESULTS.md): §8 items 7 and 9 approved as revised 2026-11-10 (second round); §10 Q16 to Q25 decided at their defaults and the V1 defaults Q26 to Q34 accepted; V5 +1, V5b +1, V6 +1 approved (core 52).
Owner decisions 2026-11-08: Hydrangea owns the vault and fill-broker contract (hydrangead serves it, no Nucleic needed); per-entry standing grants with site/app binding, per-use optional; fills only by host-trusted executors into verified secure fields, never by code in the agent container.
Second round 2026-11-08: hydrangead defaults to PeerKind headless (runner boxes set node.kind=cloud); secrets never typed by host keystrokes, set only by the attesting guest a11y agent under the host input lock, else operator handoff; Tier B is a separate hardened macOS base (non-admin agent user, lockdown profile, no exec) for sessions with standing-grant fills.
Entries: one CredentialKind per entry (vault-entry/<uuid>) on SecretStore, sealed per consenting device; widening changes held until confirmed, auto-applied by signed autoAccept only when authored on a member Mac; grant lease 7 d renewed by any other member's heartbeat, optional hard expiry, per-entry kill switch; replicated signed audit (vault.audit), filtered per recipient for guests.
Broker: agents hold session handles; credentials_list / credentials_fill / credentials_request_operator (SDK tool endpoint, and on the Nucleic side through MCPApprovalServer / NucleicToolEndpoint); no read verb; executor attests app, origin and secure field over org.hydrangea.vault.fill (admits control scope or credentials.receive), re-verifies before set, watches after; tiers A/B/C, standing needs B.
Wire: new kinds family, canHoldVaultEntries + canHostVaultExecutors bits, two cast channels, one SDK live view, EnumerableSecretStore (closes S5 presence gap); protocol-abi byte-identical.
Waves: V0 spike 2 (done), V1 store 5, V2 replication 6, V3 broker 6, V4 hydrangead 3, V5 macOS executor 7 (6 before V0), V5b Tier B base image 5 (4 before V0), V6 Linux executor 4 (3 before V0), V7 Mac UI and Nucleic-side tools 8, V8 acceptance with the cross-host computer-use relay 6; optional V9 browser executor 6; companion E1-E4 (no plaintext creds in containers, egress policy) 17.
Decided 2026-11-10: all 14 owner decisions with defaults (Q14 decided by g), including external password-manager import; the §8 SDK list is approved and the companion item is a GO.
```
