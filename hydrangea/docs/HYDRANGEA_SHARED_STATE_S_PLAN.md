# Track S: Shared state across the owner's devices (same on every device)

Status: PLANNED, 2026-11-01.

This design makes the owner's configuration the same on every device. Opaque home files (the `~/.claude` seed
entries, `~/.codex` and MCP files) travel as a content-addressed file set; everything keyed (app preferences,
per-project settings, `~/.gitconfig` and portable `.git/config` keys) as one per-key versioned map. Both ride two
new `org.hydrangea.shared.*` live views between the owner's Macs; cloud runners receive an allowlist and the
iPhone three display preferences. Nucleic injects a managed shared copy into sandboxes and session homes; host git
and writing a Mac's real dotfiles are per-Mac opt-ins that never overwrite a local edit, and config that runs code
waits for a per-Mac confirmation. S5 verifies the Managed Git bundle and fixes one stuck-divergence case. About 36
eng-days in five items, no `protocol-abi` change, thirteen owner decisions with defaults.

---

# Shared state (Track S): scout + design

Scout 2026-11-01 against `nucleic/tidy-coral-lynx-jkxd` (HEAD `4255302d2`). Read-only; nothing built.

## 1. Goal, non-goals and devices

**Goal (owner decision 2026-11-01).** Everything that defines how the owner works is the same on every device:
(a) `~/.gitconfig`; (b) per-project `.git/config`; (c) Nucleic per-project settings; (d) the Managed Git identity;
(e) the `~/.claude` seed files; (f) MCP and agent-runtime configs (`~/.codex` and similar); (g) app preferences. An
edit on any Mac reaches the other Macs and every new session turn.

**Non-goals.** The knowledge graph, machine-local by design (`docs/KNOWLEDGE_GRAPH.md:452-457`). Transcripts and
session state, which Hydrangea durability owns. Any secret outside the credential mesh, and all of `~/.ssh`. Plugin
payload trees and the per-process state the seed allowlist keeps out (`Sources/NucleicCore/SessionController.swift:2047-2052`).
Other macOS users, Windows and Linux desktops, and `hydrangead` (no session-home seeder to deliver into).

**Devices.**
- **Macs** (octopus, atlas; `docs/spikes/OWNER_DOGFOOD_2026-10-12.md:3`) read and write. atlas runs Nucleic as the
  user `services` (2026-11-01 brief), so its `$HOME` differs from octopus's; every home path is normalized (§4.4).
- **iPhone** gets only three display preferences (§5): no files and no git config.
- **Cloud runners** (the AppStore-based Nucleic runner) receive an allowlist: `CLAUDE.md`, `agents/`, `commands/`,
  `output-styles/`, `skills/`, `settings.json` minus `env`, `hooks`, `statusLine` and helper keys, Codex `AGENTS.md`
  and `prompts/`, portable `gitconfig.global.*` minus `url.*` and executable keys, and S3 records. They never
  receive `settings.local.json`, `config.toml`, the `.claude.json` splice, hooks or MCP records, and never capture
  or publish (the credential mesh likewise gives a runner only the Managed Git bundle and project keys,
  `Sources/NucleicCore/AppStore.swift:25164-25173,25194-25205`).

## 2. Verified: what syncs today

1. **One boolean, and never Mac to Mac.** `SyncedSettings` is "the first (and, today, only) synced-preferences
   payload", with one field, `resolveApprovalsViaCloud`
   (`hydrangea/Sources/HydrangeaProtocol/Sync/SyncedSettings.swift:3-27`). The host is authoritative: the Mac stamps
   it into `Welcome.settings` and broadcasts `HostMsg.settings` (`MessageEnvelope.swift:441-447`,
   `Sources/NucleicCore/AppStore.swift:26153-26173`); a device asks with `ClientMsg.updateSettings`
   (`MessageEnvelope.swift:233-239`). The phone adopts it and fans its whole payload out to every live Mac
   (`ios/NucleicRemote/NucleicRemote/Models/RemoteStore.swift:3071-3094`), where it is applied wholesale
   (`AppStore.swift:26165-26172`). A Mac never adopts a peer Mac's value: its `PeerClient` drops the event
   (`hydrangea/Sources/HydrangeaMesh/PeerClient.swift:2614-2615`). Its doc calls theme and transcript toggles
   "deliberately local" (`SyncedSettings.swift:5-7`); the owner decision supersedes that.
2. **Credentials.** Provider logins converge between Macs (`.macSyncedKinds`,
   `Sources/NucleicCore/Sync/CredentialLineage.swift:18-23`), each record sealed to the recipient's X25519 key
   (`HydrangeaProtocol/Sync/RunnerMessages.swift:777-783`, `SealedCredential.swift:23`). The **Managed Git bundle**
   (`git-credential-bundle`, `RunnerMessages.swift:362`) carries mode, token, SSH or managed keys, the Settings ▸ Git
   flags, the commit name and email, and `updatedAt` (`Sources/NucleicCore/Git/GitHubCredentials.swift:540-606`).
   `capture()` returns nil unless the mode has a usable secret (`:618-620`; `isActive` `:500-507`). Landing is
   strictly newer-wins (`applyIfNewer`, `:675-698`), and a content fingerprint stops ping-pong (`:181-215`).
   Recipients are Macs and cloud runners, never phones; Mac pairs dial both ways (`AppStore.swift:25157-25205`).
3. **Nothing else syncs.**
   - **Host git** reads the running Mac's own gitconfig. `GitRunner` is `.managed` or `.inherit`
     (`Git/GitRunner.swift:48-62`); `HydrangeaCore.GitRunner` is a second runner for lane capture, the convergence
     follower and `LaneWorktree` (`hydrangea/Sources/HydrangeaConvergence/LaneCapturer.swift:192`,
     `ProjectConvergenceFollower.swift:66`, `LaneWorktree.swift:26`). The credential chokepoint treats any
     `GIT_CONFIG_COUNT` as already provisioned and skips Managed Git (`Git/GitCredentialPolicy.swift:68-89`). The
     identity comes from `-c user.name/email` only for a managed key (`GitHubCredentials.swift:1133-1145`).
   - **Sandbox git** gets only Managed Git's `GIT_CONFIG_COUNT/KEY_n/VALUE_n` (`GitHubCredentials.swift:841-844,978-984`)
     and `safe.directory '*'` at system level (`Container/NucleicWorkspaceProvisioner.swift:76`); `$HOME` is the
     writable claude-home with no `.gitconfig` (`SessionController.swift:1639-1645`). Plugin payloads are mounted
     read-only at the real host path `~/.claude/plugins`, not copied (`:1603,1631,2065-2069,2110-2117`).
   - **`~/.claude`** allowlist entries are copied fill-missing every turn from the *running* Mac's `~/.claude`
     (`SessionController.swift:1469-1470,2053-2106`). `~/.codex` is copied once, when absent, minus its exclusions
     (`:1475-1501,1976-1980`); later turns refill only `plugins` (`:1995-2003`). A session on atlas sees atlas's
     files, and hooks run from each Mac's real files (`AgentHookPassthrough.swift:100-105,143-156`).
   - **Projects** are per device, with different `ProjectID`s (`hydrangea/docs/MESH_TRANSFER.md:311-320`,
     `Sources/NucleicCore/Project.swift:1523-1557`).
   - **`.git/config`** is read by Nucleic (`Transfer/TransferGit.swift:46-52`) and written by `remote add|set-url`
     (`Git/GitRemotes.swift:142,156`; `AppStore.swift:4160-4162`; `ProjectCloner.swift:176`) and `push -u`
     (`WorktreeManager.swift:1206`; `AppStore.swift:4165,32545`).
   - **MCP servers** are GRDB rows (`MCP/MCPServerRegistry.swift:40-58`) whose env and headers hold literals or
     `MCPSecretRef`s into the Keychain (`MCPServerConfig.swift:31,40-46`); imports read `~/.claude.json`, `.mcp.json`
     and `~/.codex/config.toml` (`MCPConfigImporter.swift:255,269,283`).
4. **Constraints this design inherits.** SDK views use the `org.hydrangea.` prefix with a control-scope floor that
   checks scope, not device kind (`HydrangeaNode/LiveViews/HydrangeaSDKLiveViewRouting.swift:5-45`; the peer carries
   `deviceID`, `deviceName` and `grantedScope`, `HydrangeaMesh/SyncHostBridge.swift:51-61`). Views are lossy: 256 KiB
   append cap local, 64 KiB relayed (`HydrangeaMesh/LiveViewMux.swift:129-130`), 8 frames queued
   (`LiveViewMessages.swift:17`), so frames are sized to cap/10. Lanes and the tree watcher skip `.git/`
   (`HydrangeaTreeChange.swift:32-33`, `LaneCapturer.swift:427-428`). Nothing watches `~/.claude` or `~/.codex`
   today, and the registry supports only `excludedPrefixes` (`HydrangeaTreeWatchRegistry.swift:8-13`). The 541
   `protocol-abi` files stay byte-identical.

## 3. Taxonomy and transports

| Class | Members | Transport |
|---|---|---|
| (i) Opaque files | `~/.claude` seed entries, `skills` and plugin config; `~/.codex` config, hooks and instructions; the `mcpServers` object of `~/.claude.json` | **S1** `org.hydrangea.shared.files`: a paged manifest plus content-addressed blobs |
| (ii) Values | app preferences (S2); per-project settings (S3, `project.*`); Nucleic-owned MCP server records (`mcp.server.*`) | **S2** `org.hydrangea.shared.values`: one per-key versioned map |
| (iii) Git config | `~/.gitconfig` (`gitconfig.global.*`, gated by S1's flag); portable per-repo `.git/config` keys (S4, `repo.<identity>.*`) | The same map, captured and applied key by key through `git config` |
| Secrets | Managed Git bundle, provider logins, MCP secret values | **The credential mesh only.** S5 verifies the bundle; MCP secrets become a new sealed kind |

**Why this split.** Values and git config are keyed: a per-key last-writer-wins register merges concurrent edits of
*different* keys, and exclusions apply per key. `~/.gitconfig` is a file, but git exposes it as keys. Opaque files
(agents, JSON settings, hook scripts) need whole-file semantics with backups. One map serves S2–S4: one clock, one
conflict rule, one corpus and one viewer section.

**Why not a lane with a new `LaneSubject.sharedHome`.** Lanes are single-writer op logs; every Mac writes here, so it
would take N lanes plus an N-way merge that does not exist, and an unknown subject throws in older builds. Lane
capture is git-aware, and root lanes were the 2026-10-23 incident's blast radius (`LaneFollowerPolicy.swift:24-28`).
Per-path transforms (tokens, splices, secret holds) do not fit a byte-exact stream. A head field would reach only
projects under durability, and `SyncedSettings` alone has no merge between Macs (§2.1). **Reused from lanes:**
`LaneBackup.preserve` (`HydrangeaConvergence/LaneBackup.swift:127-196`), `PendingReconcileLog`
(`Convergence/LaneFollowerPolicy.swift:96-148`), the unmodified-copy rule (`:55-65`) and the watch registry.

### Common machinery

- **Clock.** Each entry carries a hybrid logical clock `(ms, counter, deviceID)`, compared in that order. A local
  write takes `max(now, last.ms)`, and receiving an entry advances `last`, which is persisted in `values.json`. A
  write that has seen another always beats it despite clock skew; concurrent writes go to the later wall clock,
  with ties broken by device ID.
- **Bootstrap rule.** Pre-existing local state enters at clock zero. A clock-zero value fills a key the receiver has
  never set. Two different clock-zero values never override each other: each Mac keeps its own, and a Mac with none
  leaves the key unset rather than taking whichever arrived first, until the "differs" review is answered (§4.9).
  Only edits made after enabling carry real clocks, so a Mac that joins later never clobbers what is shared.
- **Echo suppression.** A landed entry records the *incoming* clock as its own, as the Managed Git bundle does
  (`GitHubCredentials.swift:160-167,685-698`).
- **Wire.** A single additive host bit, `WireCapabilities.canShareState`: encoded only when true, omitted ⇒ false
  (`hydrangea/Sources/HydrangeaProtocol/Sync/WireMessages.swift:648-653`), implying `canServeLiveViews`. The node's
  capability overlay silently advertises false for a bit it does not re-list
  (`HydrangeaServerBridgeAdapter.swift:717-718`), so the bit is set only when the embedder supplies
  `Delegates.sharedState`, which is nil on `hydrangead` and the iOS host. Each Mac opens both views, at control
  scope, on every same-account peer that advertises the bit; runners only subscribe. **The producer looks up the
  opener's paired kind by device ID and answers `.forbidden` unless it is `.mac` (both views) or `.cloud` (the
  runner allowlist, receive only)**, so a phone paired at control scope never gets them. A producer streams a paged
  `replace` (header: count, digest, clock; at most 2048 entries), then `append` deltas; a resync starts from a fresh
  `replace`, and a 10-minute digest check re-opens a view whose producer digest differs. Corpora:
  `fixtures/shared-files/v1/` and `fixtures/shared-values/v1/`. No new `ClientMsg`/`HostMsg` kind.
- **Store.** `<dataRoot>/shared-state/v1/` holds `home/` (the managed shared copy), `manifest.json`, `values.json`,
  `held.json`, `backups/` and `history/` (the last five versions of each path).

## 4. S1 Shared home files

### 4.1 The set

- **`~/.claude/`:** `settings.json`, `settings.local.json` (sealed, §9), `CLAUDE.md`, `keybindings.json`, `agents/`,
  `commands/`, `output-styles/` and `hooks/` (the allowlist, `SessionController.swift:2053-2056`), plus `skills/`
  and the top-level files of `plugins/` where those integrations are on (`:2078,2084-2095`).
- **`~/.codex/`:** `config.toml` (sealed), `hooks.json`, `AGENTS.md` and `prompts/`; `~/.grok` the same, opt-in.
- **The `mcpServers` object of `~/.claude.json`,** spliced in (§4.6). The file itself never travels: it holds
  account state and per-project history (`SessionController.swift:2119-2129`).
- **Never replicated:** credential files (`.credentials.json`, `auth.json`); `projects`, `todos`, `file-history`
  and caches; plugin payloads (`plugins/cache`, `plugins/marketplaces`); `~/.ssh`.

### 4.2 Manifest entries

Each entry carries `path` (home-relative), `kind` (`file`, `dir` or `tombstone`), `size`, `digest` (SHA-256 of the
canonical bytes: canonical JSON and TOML, so reformatting is not an edit), `executable` (hook scripts need the
bit), `mtimeMs` (display only), `writer`, `vv` (the version vector), `clock` and `sealed`. `vv` keys are
`<deviceID>.<incarnation>`, with the incarnation UUID minted when the store is created, so a reinstall or reset
starts a new counter instead of being dominated by peers' old ones. Blobs move on demand: the subscriber answers the
manifest with `viewInput{want: [digest…≤64]}`, the producer streams chunks `{digest, offset, total}` sized to cap/10
(about 6 KiB relayed), and the subscriber verifies each digest and asks again for any still missing.

### 4.3 Direction: a managed shared copy, injected (recommended)

Nucleic owns `shared-state/v1/home/` and injects it (§4.6) without touching a Mac's dotfiles. Each Mac sets two
opt-ins per file group:
- **source** ("share edits from this Mac's files"): the Mac's real file is captured once it passes the secrets scan.
- **apply** ("write the shared copy into my home"): the shared copy is applied back to the real file.

Source plus apply on every Mac (real dotfiles as both source and target) stays reachable per group but is not the
default: it clobbers a hand-edited `~/.gitconfig`; paths such as `includeIf "gitdir:~/work/"` differ per Mac and user
(`/Users/services`); dotfiles hold secrets; stow and chezmoi symlink into a repo; and a second Mac's first capture
would look like a mass edit.

A capture diffs a Mac's real file against *that Mac's own* previous capture, never against the shared copy, so a key
or file a Mac never had is never read as a delete. The first source capture on a Mac opens a review ("3 keys differ
from the shared config: keep shared / take this Mac's") instead of winning automatically. A group may have several
sources only if each of them also applies it; otherwise the UI allows one source per group. For JSON and TOML, a
source publishes a key-level patch against its previous capture, merged onto the current shared version (3-way), so
edits to different keys on two Macs both survive. After an apply write, the written digest becomes this Mac's
capture baseline, so apply never reads as an edit.

### 4.4 Conflicts, deletes and normalization

- **Winner.** A dominating `vv` wins outright. For concurrent writes the newer `clock` wins, then the larger device
  ID. The losing version goes to `history/`, and, if it was a real file under apply, also to `backups/` through
  `LaneBackup.preserve`. A conflict row ("kept atlas's `settings.json`; octopus's copy is in Backups") stays until
  dismissed. Unlike B9's session mirrors (the host wins, an untouched copy gets no pre-image,
  `HYDRANGEA_SESSION_MIRRORS_B9_PLAN.md:324-327`, decision 12 at `:454`), apply never overwrites a locally edited dotfile, and an untouched
  copy needs no pre-image because `history/` holds its previous version.
- **Deletes.** A delete is a tombstone, kept 90 days and then reviewed on first contact; applying it removes the
  entry from the shared copy, and the old version stays in `history/`. Under apply a delete is parked as
  `PendingReconcile(.delete)` and runs the root-lane `nonDestructive` policy and unmodified-copy rule
  (`LaneFollowerPolicy.swift:13-35,55-65`): a real file is overwritten only if untouched and backed up, and never
  through a symlink. The session seeder treats a tombstoned path as absent: it never fills it from local files, and
  removes a seeded copy that still equals what was seeded.
- **Path tokens.** On capture, inside JSON and TOML strings (hook commands, `permissions.additionalDirectories`),
  the writer's home becomes `${HOME}`, `~/.claude` becomes `${CLAUDE_CONFIG_DIR}` and `~/.codex` becomes
  `${CODEX_HOME}`. Inside `plugins/*.json`, `~/.claude/plugins` becomes `${CLAUDE_PLUGINS_DIR}`, which always
  expands to the receiving Mac's real `~/.claude/plugins`, where the payloads are mounted
  (`SessionController.swift:1603,1631,2110-2117`). `${CLAUDE_CONFIG_DIR}` expands to the session's home only for
  paths under the seeded entries, and to the real home under apply. A `${HOME}` path outside the set is held.
- **Plugin config** is applied only where the receiving Mac holds the payloads it references; otherwise it is held,
  with an "Install plugins" action.

### 4.5 Per-device exclusions (defaults, editable in Settings)

These keys never leave the Mac that has them:
- **Credentials and signing:** `credential.*`; `gpg.program`, `gpg.ssh.program`, `gpg.ssh.allowedSignersFile`,
  `user.signingkey`, plus `commit.gpgsign` and `tag.gpgsign`, which follow the signing key. Managed Git owns
  Nucleic's signing (`GitHubCredentials.swift:1109-1161`).
- **Machine paths and secrets:** `core.sshCommand`, `core.askPass`, `safe.directory`,
  `http.sslCAInfo|sslCert|sslKey|cookieFile`, `http.*.extraHeader` (a secret), `core.fsmonitor`,
  `core.untrackedCache`, `maintenance.*` and `gc.*`.
- **Transport:** `url.*` (`insteadOf`, `pushInsteadOf`). Managed Git picks transport per Mac, a token
  `credential.helper` or its own `url.git@github.com:.insteadOf` (`GitHubCredentials.swift:850-860,946-955`), and
  one Mac's SSH rewrite would break another's token-mode HTTPS.
- **JSON:** the secret locations of §4.8, `apiKeyHelper`, `awsAuthRefresh` and `awsCredentialExport`; the apply side
  splices the local values back in.

Path-bearing keys (`include.path`, `includeIf.*.path`, `core.excludesFile`, `core.attributesFile`, `core.hooksPath`)
are shared only when the path is `~/`-relative and its target is itself in the set. `difftool` and `mergetool`
commands with absolute app paths are shared, with a warning. Executable keys (§9) wait for confirmation.

**Capture rules.** `git config --global --list -z`; section and variable names match case-insensitively, subsections
exactly. A multi-valued key is one ordered list, applied with `--unset-all`+`--add` in one batch. A key whose
subsection carries user-info (`url."https://u:tok@host/".insteadof`) stays local and is logged as
`<section>.<redacted>.<var>`. If `~/.gitconfig` is a symlink (`git config` writes through it), the batch is parked.

### 4.6 Delivery

- **Host git (opt-in; default off).** Host git reads the Mac's own files, as Terminal git does; the shared copy
  reaches it only through apply (per key, via `git config --file`, symlinks parked). Optionally, per Mac (meant for
  one whose dotfiles nobody edits, such as atlas's `services`), one env provider used by **both**
  `NucleicCore.GitRunner(.managed)` and `HydrangeaCore.GitRunner` sets `GIT_CONFIG_GLOBAL` to a generated file.
  With it set, git reads neither `~/.gitconfig` nor `$XDG_CONFIG_HOME/git/config` (git-config(1)), so the file
  includes, in order: the device-filtered shared copy, `$XDG_CONFIG_HOME/git/config` (default
  `~/.config/git/config`), then `~/.gitconfig`; this Mac's files win every clash, and Settings lists the keys they
  override. Never set it for `gh` or `.inherit`, and never inject through `GIT_CONFIG_COUNT`, which drops Managed
  Git (`GitCredentialPolicy.swift:86-89`).
- **Sandboxes.** The portable keys, minus `url.*` and executable keys, go to `<claudeHome>/.gitconfig` with tokens
  expanded to the container's home. Precedence: Managed Git's env and `-c` flags, then the repo config, then this
  file, then `/etc/gitconfig`.
- **Session seeder.** `seedClaudeHomeTemplate` and `seedAgentHome` read the shared copy first, then fill gaps from
  local files (`SessionController.swift:2070-2096,1982-1999`). A seeded file is refreshed when the shared copy has
  changed *and* the session's copy still equals what was seeded, as recorded in `<claudeHome>/.nucleic-seed.json`
  with the digest taken after `stripUserHooks` runs (`SessionController.swift:1536-1547`); otherwise every stripped
  `settings.json` reads as a session edit and is never refreshed. An edit the session made is never overwritten.
- **`~/.claude.json` splice.** Capture digests only the `mcpServers` subtree, and only `command`, `args`, `url` and
  `type` travel. Apply never writes `~/.claude.json` in v1: the CLI rewrites it on every run, so a write races it.
  `ensureClaudeConfigFile` takes `mcpServers` from the shared copy when it creates a new session's file; existing
  sessions keep theirs (`SessionController.swift:2130-2137`).
- **A6.** The hook strip and A6's predicate (`HYDRANGEA_HOOK_FORWARDING_A6_PLAN.md:111-114`) must also cover hooks
  seeded from the shared copy. Host-side and watcher-side hooks read each Mac's real files
  (`AgentHookPassthrough.swift:143-156,243-249`), so S1 makes them identical only where apply is on for `~/.claude`.
  **Runners** receive the §1 allowlist into their own home, read by the same seeder.

### 4.7 Watchers and capture

- **Trees.** Subscribe the allowlisted directories (`agents/`, `commands/`, `output-styles/`, `hooks/`, `skills/`,
  `prompts/`) to `HydrangeaTreeWatchRegistry` and stat-poll the top-level files, so no stream covers transcripts (the
  1019 lesson, `HYDRANGEA_PLATFORM_PLAN.md:1976-1982`). `~/.gitconfig` and `~/.claude.json` are stat-polled every 3 s
  and every `.git/config` (S4) every 30 s (mtime, size, inode), holding no descriptor (the file-table lesson,
  `docs/INCIDENT_2026-10-25_CANARY_FILE_TABLE.md`). Changes settle after 2 s of quiet, 5 s at most; a full digest
  rescan runs every 10 minutes.
- **Safe reads.** A capture `lstat`s before and after the streamed hash and retries unless size, mtime and inode
  match. An empty or failed read never becomes a delete (the D4/D5 lesson, `LaneFollowerPolicy.swift:6-11`); a
  dataless file is skipped (`LaneBackup.swift:208`). Caps: 1 MiB per file ("too large to share") and 32 MiB per set.

### 4.8 Secrets rule

**Structural rule first.** Values in known secret locations never travel; each Mac splices its local values back
in. These are: `env` in `settings*.json` (except an allowlist such as `CLAUDE_CODE_*`, `DISABLE_*`,
`MAX_THINKING_TOKENS`); `mcpServers.*.env|headers`; in `config.toml`, `mcp_servers.*.env`, `http_headers`,
`env_http_headers`, `bearer_token` and `experimental_bearer_token`; and the literal env and header values of Nucleic
MCP records (`MCPServerConfig.swift:40-46`; only `MCPSecretRef`s travel). **Then the scanner** runs over everything
else: the existing prefixes (`github_pat_ ghp_ gho_ sk- xoxb- AKIA`, `Sources/NucleicCore/CommandLabelRedaction.swift:28`)
plus `ghu_ ghs_ ghr_ xoxp- xapp- sk_live_ rk_live_ AIza ya29. npm_ hf_ glpat- xai-`, JWT shape, PEM `PRIVATE KEY`
blocks, URL user-info, webhook URLs, `Authorization` values, and any non-empty value under a key matching
`*pass*|*secret*|*token*`, whatever its length.

On a finding, a structured file has the offending key stripped and kept local. An opaque file is held whole
("held: possible secret, line 12, `sk-ant-` prefix"). The value is never logged, shown or sent. The owner may allow
one finding, keyed by the digest of its line.

### 4.9 What the user sees

Settings ▸ Shared state shows each group with "Share edits from this Mac" and "Apply to this Mac's files" switches,
per-key "Keep on this Mac only", and a caption on each synced control ("Synced from atlas · 2 min ago"). It also
holds the secrets report (Allow per finding); the one-time review (keep / take / seed from a chosen Mac), which also
answers keys that arrived with two different clock-zero values (a third Mac fills everything else silently); pending
confirmations (§9, §5); and conflicts, with Restore from Backups. The Mesh Viewer (§10) is read-only status.

## 5. S2 App preferences

**Status: LANDED 2026-11-05 (`132b1787e`).** Kill switch `nucleic.sharedState.preferences`, default on; leaving the mesh or resetting its identity clears both shared-state stores; `hydrangea/fixtures/shared-values/v1` pins the record; protocol-abi 541/541.
As built: the registry shares 32 keys (models and efforts, the Orchestra worker model and cap, intelligence routing, approval policy, appearance, composer and chat sounds, archive policies) and keeps every device-bound family local by prefix or name; branch deletion on cleanup stays local. The held set (confirmed on the receiving Mac): `defaultAuto`, `hostExecAutoApprove` and `defaultAutoShip` turning on, unlimited Orchestra workers, archive cleanup leaving Never, and cloud approvals while the relay is off.
Open: the phone projection of the three display keys, the Settings attribution captions, and migration adopters beyond the launch reconcile.

- **Registry.** Every `nucleic.*` key is `synced`, `synced+phone` or `local`. A completeness test fails on any key
  literal in `Sources/` or `hydrangea/Sources` (`nucleic.sync.transports` lives at
  `hydrangea/Sources/HydrangeaMesh/TailnetTransport.swift:21`) without a class, and classifies interpolated
  families by prefix.
- **Synced keys:** model pins and Orchestra defaults (`Sources/NucleicApp/ModelCatalog.swift:454-461`) and
  `nucleic.compactionModel` (`ConversationCompaction.swift:22`); intelligence routing, i.e. the slider, level,
  pinned provider, context switch and misroute (`ModelCatalog.swift:464-478`), and `nucleic.intelligenceModel`
  (`AppleIntelligence.swift:111`); approval policy, i.e. `nucleic.defaultAuto` and `defaultAutoShip`
  (`ModelCatalog.swift:462-463`) and `nucleic.container.hostExecAutoApprove`; theme, i.e. `nucleic.appearance` and
  `nucleic.textSize` (`AppTheme.swift:232,386`), high contrast, ultra glass and color vision; composer and chat
  (`nucleic.composer.submitKey`, `ChatInputField.swift:16`), sounds, transcript-summary toggles, archive policies. `resolveApprovalsViaCloud` also joins the map, so a Mac's change reaches the other Mac (today only phone
  changes do, §2.1); `updateSyncedSettings` keeps enforcing the relay.
- **Local keys:** the standby Mac pin (`AppStore+HydrangeaNode.swift:156`), automatic evacuation (`:614`) and the
  failover project IDs; paths and VM or container sizes; the disk cap and the session-storage and retention policies
  (`ModelCatalog.swift:775`); power; lease serving; window and sidebar state; hook passthrough
  (`AgentHookPassthrough.swift:43`), per Mac by A6's design; `nucleic.github.*`, which rides the Managed Git bundle;
  `nucleic.container.hostExecEnabled`, a security setting (§13.6); `nucleic.sharedState.*`; `nucleic.convergence.*`
  (B9's `sessionMirrors` included); `nucleic.hydrangea.projectKeySharing` ("Deliberately not synced: consent",
  `AppStore+ProjectKeySharing.swift:47-50`); `nucleic.credentialLineage.*`; `nucleic.obsidian.*` (vault IDs are per
  install); `nucleic.sync.transport(s)`.
- **Entry and conflict rule.** `{key, value | sealedValue | tombstone, clock, writer}`; the newest clock wins per
  key, and a per-key "Keep on this Mac only" override stops a Mac applying and publishing it. A change that widens
  agent authority (`hostExecAutoApprove`, `defaultAuto`, off→on) arriving from another Mac is held until confirmed on
  this Mac, because `hostExecEnabled` defaults to true and host execution escapes the sandbox (`Project.swift:755-771`);
  a change that narrows authority applies at once.
- **Apply.** Incoming values are written to `UserDefaults` on the main actor. Only writes made through a
  user-facing control are published, so migrations and derived writes (superseded model SKUs, `onChange` handlers)
  stay local, and remote arrivals are not re-published (the echo rule). A value this build does not recognise is
  kept in the map and not applied; it is never repaired and re-published.
- **Phone.** Model pins and the intelligence level already reach the phone through `Welcome`
  (`ModelCatalog.swift:594-600`, `Sources/NucleicCore/Sync/RemoteIntelligence.swift:297-300`), and the iOS app stores
  only `nucleic.appearance`, `nucleic.textSize` and `nucleic.colorVision`. So an optional
  `SyncedSettings.preferences` carries only those three keys, with clocks, encoded only when non-nil so the
  `settings` and `updateSettings` vectors stay byte-identical. The phone merges them per key across Macs, and
  `updateSettings` sends only the keys the user changed; the Mac stamps only those and treats an absent
  `preferences` as "no change", so a stale phone cannot revert newer Mac edits. Approval-policy keys are not
  editable from the phone, and the "deliberately local" comment (`SyncedSettings.swift:5-7`) is updated.

## 6. S3 Nucleic per-project settings

**Status: LANDED 2026-11-04 (`ffed45aee`).** Kill switch `nucleic.sharedState.projectSettings`, default on; no protocol-abi change; `hydrangea/fixtures/project-settings/v1` pins the record. Open: the UI for held entries, the leave-mesh reset call (`resetSharedProjectSettings`), and the `canShareState` capability bit.
Update 2026-11-05 (`132b1787e`): the held-entry UI, the leave-mesh reset and the `canShareState` bit landed with S2. The project-settings consumer was left ungated so 1031 peers kept syncing, to be restored in the build after next.
Decision 2026-11-10 (owner): RESTORE the S3 `canShareState` gate in the wave after 1040 (it has been marked due since 1034, and the platform plan's follow-ups carry it).
Restored 2026-11-10: S3 is gated on `canShareState` in both directions. `syncProjectSettings` does not open the view on a peer that did not advertise the bit, `HydrangeaProjectSettingsProducer.open` answers such a peer `unsupported`, and the consumer applies nothing from it; a Welcome not held yet reads as no bit. The skip is logged once per peer (`project settings: peer <8> does not advertise canShareState; not syncing`). The kill switch and held entries are unchanged.
Widening holds as built: a change that widens authority on the receiving Mac is held until confirmed there. Held: sandbox turned off or its image set; autoship turned on or retargeted; the push PR prompt suppressed; an MCP server becoming launchable, auto-allowed or host-placed (resolved through the registry before and after); and the executable `setupScript` and `prelandHook` entries always. Local only: `allowHostExec`, `worktreeBase`, `obsidian`, `resuscitationOptOut`, per-session containers.

- **Shared fields:** `defaultBranch`; `autoShipBranch`, including the push token (`Project.swift:1528-1534`);
  `suppressPushPRPrompt` (`:1535-1537`); `defaultBackend`; `sandbox.enabled|image|idleTimeoutSeconds|sshOverCloudflared`
  (the settings sheet is mainly the sandbox section, `Sources/NucleicApp/Sheets.swift:195-197,225-231`);
  `nvrsion.*` (`Project.swift:194-228`), which matters only where `nvrsionActive`; `setupPolicy`; and the project's
  `mcp` overrides, secret refs only (`:1543-1557`). `setupScript` and `nvrsion.prelandHook` (run before each land,
  `:206-210`) are executable and get the §9 confirmation. "Branch flow" is not a field: ship mode derives from
  `autoShipBranch` (`Sources/NucleicCore/MergeQueue.swift:37-44`), flagged in §13.7.
- **Local fields:** `sandbox.allowHostExec`, `worktreeBase`, `obsidian` and `resuscitationOptOut`, which "governs
  what *this* Mac publishes" (`Project.swift:1538-1542`). The owner listed it, so it is flagged in §13.8; syncing it
  is a one-line registry change.
- **Key.** `project.<rootCommitSHA>`, else `project.remote:<normalizedRemote>`, the facts that
  `ProjectDescriptor.matches` uses (`HydrangeaProtocol/Sync/TransferMessages.swift:269-332`). Records never re-key, so
  a clone without an origin or with a renamed remote cannot split one repo into two keys.
- **Matching.** The receiver runs `materializationIdentityMatch` against each local project (`:471-495`; one
  agreeing fact is a `.match`) and applies, per field, the newest clock across all records whose descriptor is
  `.match`. `.conflict`, such as a fork that shares upstream's root commit, is ignored and logged. No match keeps the
  record dormant until a matching repo is registered, so a new Mac adopts the shared settings. A branch field
  applies only if the ref exists locally; otherwise it waits. S3 never creates a project.
- **Transport.** The S2 map. A per-project view would mean one view per project instead of one per peer.

## 7. S4 Per-repo `.git/config`

- **Converged (an allowlist):** `remote.<name>.url|pushurl|fetch|push|tagopt|prune`, with URLs that must pass
  `publishableCloneURL` (`TransferMessages.swift:345-347`) and local-path remotes held;
  `branch.<name>.remote|merge|rebase|pushRemote`, only for branches that exist locally, never for `nucleic/*`
  session branches, and filling only empty values (two Macs' local branches may be unrelated); `user.name|email`,
  `gpg.format`, `core.hooksPath` (repo-relative only), `core.autocrlf|eol|whitespace`, `pull.*`,
  `push.default|autoSetupRemote|followTags`, `merge.ff|conflictStyle`, `rebase.autoStash|updateRefs`,
  `rerere.enabled`, `fetch.prune`, `submodule.<name>.url|branch|update` and `lfs.url`.
- **Never converged:** `core.repositoryformatversion|bare|worktree` and `extensions.*`; `remote.*.promisor|partialclonefilter`
  (partial-clone state Nucleic reads, `TransferGit.swift:46-52`); every exclusion of §4.5 plus `include*`, `safe.*`,
  `http.*`, `core.sharedRepository`; `.git/worktrees/*/config` and `config.worktree`. **`core.ignorecase` is excluded, against the brief:** git probes it
  per filesystem at init and clone (like `core.filemode` and `core.symlinks`), so converging APFS's `true` onto a
  case-sensitive runner volume would corrupt that clone.
- **Capture.** `git config --local --list -z` runs on the stat-poll (§4.7) and after Nucleic's own config-writing
  verbs (`remote add|set-url`, `push -u`), diffed against this Mac's previous capture. A multi-valued key such as
  `remote.*.fetch` is one ordered value.
- **Apply.** A URL is applied only when the normalized remote changes, and the receiver keeps its own scheme (§4.5).
  A batch is written whole: apply it with `git config --file` to a copy, then take `.git/config.lock` and rename
  (retrying while it exists), so an interrupted `--unset-all`+`--add` never leaves a remote without its fetch
  refspec. `LaneBackup.preserve` saves `.git/config` first. The newest clock wins per key; a tombstone is `--unset-all`.
- **Scope.** Macs only in v1. A runner's clone is created from `cloneURL` and keeps its own remotes (§13.9).

## 8. S5 Managed Git bundle verification

**Status: LANDED 2026-11-03 (`4a80d1757`).** Adoption rule as built: an inactive Mac adopts a usable active bundle regardless of stamps unless `nucleic.github.keepOffOnThisMac` (per-device, unsynced) is set; a non-managed bundle keeps the managed key pair.
Bundles are landed from Mac senders only and must pass the usability check in every branch; active Macs keep newest-wins.

**Diagnostic.** The owner runs this on each Mac; on atlas as `services`, because defaults and the Keychain are per
user.

```sh
D=xyz.blakeslee.nucleic.desktop.canary   # scripts/package-app.sh:14; on atlas prefix: sudo -iu services
defaults read $D nucleic.github.authMode; defaults read $D nucleic.github.updatedAt
defaults read $D nucleic.github.revision      # content fingerprint, not a secret
defaults read $D nucleic.github.managedPublicKey | ssh-keygen -lf -     # the key's fingerprint
```

Converged means both Macs show the same mode, `updatedAt` and fingerprint (`GitHubCredentials.swift:98-105,199-215`).
S5 also adds a Mesh Viewer row: for this Mac, mode and key fingerprint; for each peer, whether it is active
(advertises `git-credential-bundle`), the bundle's `updatedAt`, whether its sealing key is known (a push skips a peer
without one, `AppStore.swift:25219-25221`), and the last seal. A peer's manifest carries only `kind`, `updatedAt` and
provenance, for kinds it holds, so an inactive Mac publishes nothing (`RunnerMessages.swift:596-607`,
`Sources/NucleicCore/Sync/CredentialProvider.swift:103-110`).

**A stuck case found while scouting.** A device in mode `.none` never captures (`:618-620`), yet `applyIfNewer`
still compares the incoming bundle against its local stamp (`:691-693`). If atlas's stamp is later than octopus's,
atlas refuses octopus's bundle until octopus's next content change mints a newer stamp (`:191-196`), and pushes
nothing back. In `.token` mode atlas's newer bundle switches octopus to `.token` and **deletes its managed private
key** (`:626-627,670-672`), and clears its public key if atlas has none (`:663`); returning to managed mode mints a
new key that must be registered on GitHub again. Don't edit Settings ▸ Git on atlas before reading the diagnostic.

**Fix path.** (1) Read both Macs. (2) If atlas has no sealing key, relaunch it so it re-sends its credential
manifest. (3) If atlas's stamp is newer, change octopus's commit name to a different value, wait 2 s (the debounce,
`AppStore.swift:25004-25011`), then change it back; re-saving an unchanged name changes nothing (`:194`). First
confirm that octopus's token is stored in Nucleic, not read from the `gh` CLI: only a stored token rides the bundle,
and landing clears any slot the bundle lacks (`:645-673`). (4) Code change: `applyIfNewer` reads an inactive local
config as `.distantPast`, so an inactive Mac adopts an active bundle; turning Managed Git off mesh-wide stays the
tombstone path (`AppStore.swift:25178-25181`). That removes local opt-out, so it adds a local-only "Keep Managed Git
off on this Mac" override, which `applyIfNewer` honours.

## 9. Security

- **Never replicated by Track S:** OAuth tokens and API keys (the credential mesh owns them); SSH private keys
  outside the Managed Git bundle, and all of `~/.ssh`; values in the structural secret locations of §4.8; MCP secret
  values, which become a sealed credential kind, `mcp-secret-bundle`, for Macs only (§13.10); and credentialed git
  URLs and headers (§4.5, §7).
- **Code that runs.** Hook commands and scripts, `statusLine.command`, helper keys, `!` aliases, `core.fsmonitor`,
  `core.pager`, `core.editor`, `sequence.editor`, `diff.*.textconv`, `diff.external`,
  `filter.*.clean|smudge|process|required`, `merge.*.driver`, `init.templateDir`, `commit.template`,
  `nvrsion.prelandHook` and `setupScript` are executable. With apply on, a hook from another Mac would run here with
  no prompt, so a new or changed executable entry is held until confirmed on this Mac ("octopus added a Stop hook
  `…/notify.sh`: Allow on this Mac?"), keyed by digest. Runners never receive them.
- **Transport.** The views ride the Noise-authenticated paired link, at control scope, between same-account devices
  only, and the producer enforces device kind (§3 Wire). Entries marked `sealed` (`settings.local.json`,
  `config.toml`, MCP records, the `.claude.json` splice) are sealed to the recipient's X25519 credential-sealing key
  with `SealedCredentialBox`, the path or key as AAD. Sealing protects transit only: a sealed entry is still copied
  to every recipient (so runners get none, §1). At rest: `0700` directories and `0600` files.
- **Audit.** Every apply, hold and conflict writes a Network activity row under a new
  `HydrangeaNetworkFlowKind.sharedState` (`Sources/NucleicCore/HydrangeaNetworkActivity.swift:6-8`) and a structural
  `MeshDiagnosticsEvent` in a new `sharedState` category, under the existing redaction invariant
  (`hydrangea/Sources/HydrangeaContinuity/MeshDiagnostics.swift:33-37`). `Category` is a closed Codable enum
  (`:40-68`), so, as in B9 W3, a persisted-ring check proves an old ring tolerates the new case.

## 10. Gates, flags, diagnostics and the viewer

| Kill switch (UserDefaults) | Gates | Recommended default |
|---|---|---|
| `nucleic.sharedState.files` | S1 and `gitconfig.global.*` | **on**, inert until a Mac shares its files; apply and host-git injection off |
| `nucleic.sharedState.preferences` | S2 | **on** (the bootstrap rule prevents first-contact overrides) |
| `nucleic.sharedState.projectSettings` | S3 | **on** |
| `nucleic.sharedState.repoConfig` | S4 | **off** for the first canary, because it writes into real repos; then on |

Diagnostics ring strings go to the node ring (500 entries,
`hydrangea/Sources/HydrangeaNode/HydrangeaNodeDiagnostics.swift:1144-1147`). Paths are redacted with
`PendingReconcile.redacted` (`LaneFollowerPolicy.swift:96-107`).
- `shared-state: manifest peer=<id> paths=<n> new=<n> changed=<n> held=<n>`; `applied <…/a/b> from <id> clock=<ms.c>
  backup=<dir|none>`; `conflict <…/a/b> kept=<id> lost=<id> backup=<dir>`; `value <key> from <id> clock=<ms.c>` (never
  the value; user-info in a subsection logs as `<redacted>`)
- `shared-state: held <…/a/b> (<secret:<detector> line <n>|path-outside-home|too-large|plugin-payload-missing|executable>)`
- `shared-state: project <id8> <matched|dormant|identity-conflict>`; `repo-config <id8> <key> <applied|held>`;
  `managed-git peer=<id> active=<yes|no> rev=<iso> sealingKey=<yes|no>`

The Mesh Viewer gets a "Shared state" section per peer: capability, last exchanges, files in sync, held and in
conflict, value count and newest clock, projects matched and dormant, repo configs, and the S5 row.

## 11. Tests

- **Linux.** The schema-blind engine lives in `HydrangeaProtocol`, `HydrangeaConvergence` and `HydrangeaNode`; the
  registry, file groups, tokens, exclusions, detectors and transforms are app-side (the purity gate flags
  `orchestra`, `nvrsion`, `autoShip`, `contextSwitch`, `misroute` and `obsidian`, `tools/hydrangea-purity/check.py:20-36`,
  the S2/S3 key names) and reach the engine through `Delegates.sharedState`. Linux covers clock order under ±10 min
  skew; `vv` dominance, concurrency and incarnation reset; tie-breaks; the bootstrap rule; tombstones; JSON and TOML
  patch merge and canonical digests; every secret detector plus a no-false-positive suite; the device-kind refusal.
- **Darwin-only** (`NucleicCoreTests` do not build on Linux): the gitconfig exclusion table, the `env`/`apiKeyHelper`
  splice, the `${HOME}` round trip between `/Users/blakeslee` and `/Users/services`, S3 matching (including no
  origin), the S4 classifier, S5's `applyIfNewer` truth table including the inactive case, registry completeness, the
  watchers, the dual-runner `GIT_CONFIG_GLOBAL` provider (Managed Git still signing, `~/.config/git/config`
  honoured), the sandbox `.gitconfig` in a real container (the macOS VM has no nested virtualization), the Settings
  UI and the two-Mac run.
- **Corpora,** byte-exact, regenerated with `HYDRANGEA_UPDATE_SHARED_*_FIXTURES=1`: `shared-files/v1` (params, header,
  page, delta, want, blob chunk, tombstone, sealed entry) and `shared-values/v1` (plus `SyncedSettings` with
  `preferences`).
- **Fault injection:** a file replaced mid-read; a truncated or zero-length read after content; a secret in a file
  (held, and absent from the log and the wire); a dataless file; a symlinked dotfile under apply (parked); a failed
  backup (parked, as D6 requires); a peer drop mid-blob; a held `.git/config.lock`; a reformatted settings file (no
  edit); concurrent edits on two Macs within the same second.
- **Gates:** `protocol-abi` stays 541/541 byte-identical; the purity and convergence checkers stay green; the full
  Linux SDK suite runs serially in a scratch container.

## 12. Waves, estimates and dependencies

| Wave | Work | Eng-days |
|---|---|---|
| 1 (no owner dependencies) | S5 diagnostic, viewer row and `applyIfNewer` fix; S2 core (values map, clock, registry, `shared-values` wire and corpus); S1 engine core (manifest, `vv`, canonicalization and patch merge, TOML writer, exclusions, tokens, secrets scan) | 2.5 + 3.5 + 6 |
| 2 | S1 node and app (views, watchers, seeder, runner subscriber, `GIT_CONFIG_GLOBAL` provider, sandbox `.gitconfig`, apply, `mcp-secret-bundle`, review, held and conflict UI, Darwin leg); S2 app binding, captions and phone projection; S3 | 11 + 4 + 4 |
| 3 | S4, including its Darwin leg; the owner's two-Mac end-to-end run joins the combined two-Mac session | 5 |

The total is **36 eng-days**: S1 17 (L), S2 7.5 (M), S3 4 (S), S4 5 (M) and S5 2.5 (S). S1 counts what a file sync
hides: a formatting-preserving TOML writer (the only TOML code is the read-only `MCPTOMLReader.swift`), JSON
splice-back and canonicalization, the secret bundle kind, two corpora and the dual-runner env; S2 the 190
`nucleic.*` literals to classify. About 10 days verify on Linux; the rest is app-side.

**Dependencies,** all already on dev: the credential mesh, the B5 lane parts and SDK live-view routing. A6 blocks
nothing here, in either direction: if A6 lands first, S1's seeder keeps its strip predicate; if S1 lands first, A6
inherits converged hooks where apply is on.

**Owner steps.**
1. Run the §8 diagnostic on both Macs and paste the output back.
2. Review the default exclusions and the secrets report, then press "Share this Mac's files" once on octopus.
3. Answer the open decisions in §13.
4. Do the two-Mac run: a `~/.gitconfig` alias added on octopus shows in a new session on atlas (and in atlas's host
   git once injection is on there); a theme change on octopus reaches atlas and the iPhone; a default-branch change
   on atlas reaches octopus; with `repoConfig` on, a `git remote set-url` reaches the other Mac.

**Acceptance MS** (a Track S line, not a row of the video-beat milestone table, `HYDRANGEA_PLATFORM_PLAN.md:2071-2079`):
an edit to a shared config, preference or project setting on one Mac reaches the other Mac and new sessions on both
within 10 s on LAN, except within 45 s for `.git/config` (§4.7). Status todo; independent of M0–M6.

## 13. Open decisions for the owner (the defaults let work proceed)

All 13 defaults ACCEPTED by the owner on 2026-11-10 as written; each item is marked decided with its default.

1. **Direction.** Default: the managed copy, with source and apply per file group; first captures reviewed. Decided 2026-11-10 (default).
2. **Apply defaults.** Default: off for the first canary, then on for the `~/.claude` groups; `~/.gitconfig` stays off. Decided 2026-11-10 (default).
3. **Seeding Mac.** Default: octopus. Decided 2026-11-10 (default).
4. **Caps.** Default: 1 MiB per file and 32 MiB per set. The `skills` group is the likely overflow. Decided 2026-11-10 (default).
5. **A Mac missing a plugin payload.** Default: hold the plugin config and offer an Install action. Decided 2026-11-10 (default).
6. **`hostExecEnabled`.** Default: per Mac, as a security setting. `hostExecAutoApprove` syncs, but a widening
   change is held for confirmation on each receiving Mac. Decided 2026-11-10 (default).
7. **"Branch flow".** Default reading: `autoShipBranch` plus the nvrsion settings. Decided 2026-11-10 (default).
8. **Resuscitation opt-out.** Default: per host; syncing it would make "not rescuable" apply to the whole account. Decided 2026-11-10 (default).
9. **S4 on runners.** Default: Macs only. Decided 2026-11-10 (default).
10. **MCP secret values.** Default: a sealed `mcp-secret-bundle` kind, Macs only (alternative: sync refs only). Decided 2026-11-10 (default).
11. **S5 fix.** Default: an inactive Mac adopts an active bundle, with a local "Keep Managed Git off" override. Decided 2026-11-10 (default).
12. **The `repoConfig` kill switch.** Default: off for one canary. Decided 2026-11-10 (default).
13. **Host-git injection** (`GIT_CONFIG_GLOBAL`). Default: off on every Mac; offered per Mac, for atlas's `services`. Decided 2026-11-10 (default).

## Tracker summary (for HYDRANGEA_PLATFORM_PLAN.md, new Track S)

```
## Track S: Shared state ("same on every device"; owner decision 2026-11-01)
| Item | Size | Status |
|---|---|---|
| S1 Shared home files (~/.claude seed, ~/.codex, MCP files; ~/.gitconfig as keys) | L (17 d) | planned (2026-11-01) |
| S2 App preferences (per-key versioned map between Macs; 3-key phone projection via SyncedSettings) | M (7.5 d) | planned (2026-11-01) |
| S3 Nucleic per-project settings (keyed by repo identity; dormant until registered) | S (4 d) | landed 2026-11-04 (`ffed45aee`); open: held-entry UI, leave-mesh reset call, `canShareState` bit |
| S4 Per-repo .git/config (portable allowlist; whole-batch git config writes with backup) | M (5 d) | planned (2026-11-01) |
| S5 Managed Git bundle verification (diagnostic, viewer row, inactive-adopts fix) | S (2.5 d) | landed 2026-11-03 (`4a80d1757`) |
Transport: org.hydrangea.shared.files + org.hydrangea.shared.values live views behind canShareState,
own corpora, protocol-abi unchanged. Design: hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md.
Needs (all on dev): credential mesh, B5 lane parts, SDK live views; A6 independent. Acceptance MS (Track S).
Total 36 eng-days; 13 owner decisions with defaults (§13).
```
