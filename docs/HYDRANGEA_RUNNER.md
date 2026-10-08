# Nucleic — Hydrangea Cloud Runner

> **Status (2026-07-10): designed; foundation implemented and verified end to end** — a Linux
> `nucleicd` (both arches, incl. Cloudflare's required linux/amd64) boots, enrolls with the
> **deployed production relay**, listens on it, and mints working pairing codes; the Cloudflare
> control plane is written and unit-tested; the wire-protocol extensions are landed and
> capability-gated. **The dispatch gap is closed and the first real agent turns have run on a
> Linux runner**: a fresh runner seeds projects at boot (`NUCLEIC_RUNNER_PROJECTS`) or over the
> wire (`ClientMsg.createProject` → `HostMsg.projectCreated`, gated on
> `WireCapabilities.canCreateProjects`, with the iOS Add Project sheet driving it), and real
> `claude` sessions — dispatched via `startChat` through the **deployed production relay**,
> streaming events back, with a destructive Bash call surfacing an approval that a remote
> client answered over the wire — completed end to end on Linux (`nucleic-smoke`, §11.1).
> **Cloudflare container enablement (item 3) is code-complete**: the loopback `:9200` pairing
> endpoint is live (curl-verified), the presence→wake hook is built + tested on both Workers,
> and both image-publish CI workflows are authored (the runner image now publishes to
> Cloudflare's own managed registry, not GHCR). What remains is purely operational: set the
> `CLOUDFLARE_API_TOKEN` repo secret and run the two CI workflows (the `containers` block is now
> active, pinned to `registry.cloudflare.com/<ACCOUNT_ID>/nucleic-runner:v1`), then deploy with
> the secrets (`RUNNER_TOKEN_SECRET`, `RUNNER_ADMIN_SECRET`, `RUNNER_WAKE_SECRET` ×2 +
> `RUNNER_WAKE_URL`).
> **Settings→pool (item 4) is complete**: `RunnerPoolClient` PoP-enrolls, provisions, pushes
> the knobs, lists instances, pulls the one-shot pairing code — and the pool credential now
> rides the mesh to control-scope peers like relay memberships do. **The credential mesh
> (item 5) is complete, both directions**: a device (`CredentialProvider`) captures its
> Keychain credentials, gossips a manifest, and seals them to a runner answering
> `credentialNeeded`; the runner lands them 0600; and when a session's CLI refreshes the OAuth
> token, a digest-gated sweep mirrors the rotation back to each device (`credentialUpdate`),
> reconciled newest-wins into the Keychain. Proven E2E over the production relay
> (device→runner + a real authenticated `claude` turn) with the reverse-seal + change-gate
> unit-tested. All seven credential kinds now land (Claude/Codex logins, Grok config, GitHub
> token + Anthropic/OpenAI/xAI keys) via a table-driven vault, and Settings shows what a Mac
> shares. **Next up: item 6 — intelligence delegation's device-side executor.** §11 is the
> handoff brief for whoever picks this up.
> **(2026-07-13) Production lifecycle fixes landed:** the stale-host provision/wake wedge, the
> loopback-bind pairing failure inside Cloudflare Containers, and the missing
> auto-join-on-provision — plus heartbeat token adoption and image/Worker deploy CI. §11.2b is
> the postmortem.
> **(2026-07-13) Zero-touch runners landed (auto-provision + scale-to-zero):** manual
> provisioning is no longer required. The composer offers **Hydrangea** whenever a runner is live
> *or* Hydrangea Cloud is enabled (`AppStore.meshDispatchPossible`); selecting it with nothing
> running boots one automatically — `dispatchChatToMesh` calls `AppStore.provisionAndJoinRunner`
> (the provision→wait-ready→pull-pairing→`joinMesh` choreography, lifted out of `RemoteAccessView`
> and single-flighted) and the durable dispatch queue lands the parked chat once the runner
> publishes presence. A headless `nucleicd` now **auto-approves** the inbound pairing
> (`AppStore.meshAutoApprovePairing`, set in `Nucleicd.swift`) — it mints the one-shot code, so
> possession is the authorization and there is no operator to click the confirm; without this the
> runner declined the very device that provisioned it. The pool DO's `alarm()` now **scales the
> host to zero** when the whole pool is idle past `idleTimeoutSeconds` (no host sessions, no live
> sandbox); a later provision/wake or the relay-presence hook reboots it. Per-boot identity
> rotation leaves stale `.cloud` roster tombstones, so a successful join prunes older offline
> cloud peers (`pruneStaleCloudRunnerPeers`). *Follow-up:* the iOS composer still gates on a live
> runner (it dispatches through the Mac host, which owns the pool credential); originating a
> first provision from the phone needs a host-advertised "runner-enabled" capability.
>
> The Hydrangea Cloud Runner is a headless Nucleic host a user can dispatch agents onto *as if it
> were a macOS host*. It joins the user's Hydrangea mesh as `PeerKind.cloud`, speaks the
> existing Noise/CBOR sync protocol through the deployed relay, and provides the same backend
> functionality the macOS app's backend provides. First deployment target is the Cloudflare
> developer platform (Workers + Durable Objects + Containers); self-hosting (plain container,
> or a spare Mac running `nucleicd` directly) is a stated goal and shapes every seam below.
>
> Builds on [CLOUD_RUNTIME.md](CLOUD_RUNTIME.md) (the `nucleicd` port thesis) and
> [MESH_TRANSFER.md](MESH_TRANSFER.md) (the mesh the runner joins). Where CLOUD_RUNTIME is the
> business/platform plan, this doc is the runner's *product + integration* design: mesh
> membership, virtualization tiers, intelligence delegation, the credential mesh, and the
> runner fleet + Settings surface.
>
> **(2026-07-19) Pairing lifecycle hardened — re-mintable codes, orphan adoption, prune.** The
> one-shot mint→serve→burn pairing endpoint composed badly with the fleet model: any consumer
> failure after the burn (a dropped proxy response, a failed join) dead-ended the runner in 410
> "stop and provision again", and a **wake-hook reboot** (per-boot identity rotation, no device
> running the join choreography) produced a permanent *orphan* — "ready" in the pool, absent
> from the mesh, undispatchable, holding a slot. Changes: (1) `nucleicd`'s `GET /pairing` now
> mints a **fresh one-time code per call** (each code is still single-use; the endpoint is only
> reachable through the pool-credential-gated DO proxy, and a credential holder could always
> provision a fresh runner anyway, so re-minting grants no new power); (2) heartbeats' `roomId`
> is now **stored on the instance record** and exposed in `GET /v1/pool/status`, so a device can
> tell a joined runner from an orphan; (3) `provisionAndJoinRunner` **adopts** (pairs + joins) a
> ready runner whose roomId isn't a paired device before booting another slot, and Settings
> flags such rows "not in mesh — Provision to link"; (4) new `POST /v1/pool/prune` (Worker) /
> `POST /prune` (DO) deletes stopped registry rows — Settings ▸ "Delete stopped" drives it. The
> 410 client path survives only for runners on older images and no longer claims success just
> because some other cloud peer is live.
> **Follow-up, same day — the wake↔orphan loop is closed at both ends.** (5) The pool's
> *targeted* wake (`/wake {instanceId}`, the relay-presence hook's path) now **declines** a
> dead/stale slot (`identityRotated`) instead of rebooting it: a reboot mints a fresh
> in-container identity that can never serve the room the device is dialing, so it only
> manufactured orphans (a wedged-but-alive runner that resumes heartbeating now recovers
> instead of being fenced; a bare untargeted wake still behaves like `provision`). (6) Devices
> now revoke **every** disconnected `.cloud` tombstone once observed disconnected past a 5-min
> grace (`AppStore.cloudRunnerRevokeGrace`, stamped by the peer-presence stream — not
> `lastSeenAt`, which only updates on connect), replacing the "spare the newest" policy that
> kept exactly one dead identity dialing (and wake-nudging) forever. Scale-from-zero is
> device-driven: a parked dispatch provisions/adopts via `provisionAndJoinRunner`, which
> completes the join — the presence hook alone can't, so it no longer boots anything.
>
> **(2026-07-18) Scaling model reshaped — fleet of runner peers, not sandboxes in one host.** The
> "Maximum containers" setting became **"Maximum runners"** (`nucleic.runner.maxRunners`). A pool
> no longer runs one host-of-record `nucleicd` that fans sessions across sibling sandbox
> containers; it scales the **number of independent runner peers** (each a full `nucleicd` with its
> own mesh identity / relay enrollment / pairing) up to the cap on demand, and reaps idle ones to
> zero. Placement moved entirely to the owning device's mesh dispatcher (least-loaded across the
> peer fleet, same code that spreads chats across sibling Macs). The pool-side load balancer
> (`placeSandbox`/`acquire`/`release`) and the tier-1 sandbox seam (§0.2 item 7) are removed;
> §2/§4/§7/§8 describe the fleet model.
>
> **(2026-09-01) The composer's destination is gated on having a mesh, not on a host being free.**
> Supersedes the rule stated in the 2026-07-13 entry above. `showsMeshSelector` delegated to
> `AppStore.meshDispatchPossible`, which answers the narrow "would a dispatch land on a host this
> instant?" — it demands a *connected* peer that has already published a presence card carrying
> this exact repository. With cloud runners shipping dark on every release channel
> (`RunnerSettings.isAvailable == false`, see `AppCloudRunnersHiddenAtLaunch`) that was the only
> surviving arm, so the Here/Hydrangea control simply vanished for users who *do* have a mesh.
> Visibility now uses `AppStore.meshDispatchOfferable(for:)` — true whenever any paired device can
> own sessions (`PeerKind.canOwnSessions`, so a lone paired iPhone doesn't count, and a genuine
> single-Mac setup still sees no control). `meshDispatchPossible` now decides only whether the
> **Hydrangea row is selectable**: peers that are joined but offline/busy keep the control visible
> with that row **greyed out** and a caption saying why, so the mesh stays legible without offering
> a choice that wouldn't start anything. The menu is built from Buttons rather than a `Picker`
> because only a Button renders reliably as disabled inside a macOS menu. The send path still gates
> on the offer predicate, so a pick made while a host was free and sent after the mesh emptied
> **parks the dispatch durably** (`queue.json`, drained by `retryQueuedMeshDispatches`, cancellable
> from the pending row) rather than silently running it on this Mac. Pinned by
> `Tests/NucleicCoreTests/AppStoreMeshDispatchOfferTests.swift`.

## 0. Status

> **Project-materialization boundary (shipped; hardening complete).** macOS hosts and Linux headless `.cloud`
> runners can materialize any enrolled full worktree with a durable exact-key pin, including a
> forge-cloned project; the shard closure is preferred over cloning. A runner remains clone-only until the
> canonical all-project `hydrangea-project-key-bundle` has landed in its real
> `RunnerCredentialVault`; it then advertises `canMaterializeProjects` plus only the exact
> `(projectUUID, generation)` pairs that custody can recover. The aggregate survives a daemon
> restart in `$HOME/.nucleic/hydrangea-project-keys.json` (0600 under a 0700 directory). A
> per-project tombstone purges the affected local custody generations and removes those pairs
> from presence, suppressing further local use. Admission is checked both before the node forwards
> an inbound request and again in the AppStore delegate; an admitted materialization holds a lease
> whose phase-boundary checks abort transiently if landing or revocation closes the live gate. A
> shallow, partial/promisor, LFS, or capture-budget-refused source advertises no materialization
> pin; non-holders may only use a sanitized clone fallback, and no fallback reports its typed
> unavailable reason rather than treating clone as a shard source. This is not a remote-erasure
> guarantee for an offline or untrusted runner, and session transfer is unchanged.
>
> Linux readiness is **permanent**: the temporary build gate is deleted, and the single predicate
> is a compile-time `#if os(macOS) || os(Linux)` branch plus live runtime conjuncts read by both
> capability producers (Windows is compiled `false`). Custody is hardened —
> advisory directory locks with a once-per-directory `unsupportedSingleDaemonFallback`,
> descriptor-bound (TOCTOU-safe) reads, eight typed `HydrangeaKeyReadDiagnostic` reasons, the v52
> tombstone-retry intent, physical-media root proof, and process-group teardown for every git
> child. The normative reference is
> [HYDRANGEA_MATERIALIZATION.md](HYDRANGEA_MATERIALIZATION.md); rotation, generation retirement,
> Windows custody, transfer integration and a progress wire are **named follow-ups** there (§11),
> not work in progress.

### 0.1 Done (implemented + verified)

| Piece | Where | State |
|---|---|---|
| Runner control plane (Worker + `RunnerPool`/`RunnerContainer` DOs) | `cloud/nucleic-runner/` | Implemented + unit-tested (32 node:test tests; typecheck + wrangler dry-run clean; `make runner-{test,build,deploy}`). KV namespace provisioned; NOT yet `wrangler deploy`ed (needs the two secrets, §8) |
| Wire protocol: intelligence delegation + sealed credential mesh | `Sources/NucleicProtocol/Sync/RunnerMessages.swift` + envelope/capability plumbing in `MessageEnvelope`/`WireMessages`/`PeerTypes`/`SyncClient` | Implemented + tested; additive, capability-gated; every exhaustive switch handled (ConnectionHandler, iOS RemoteStore ×2, HostConnection) |
| Sealed-credential crypto (`SealedCredentialBox`) | `Sources/NucleicProtocol/Sync/SealedCredential.swift` | Implemented + tested (X25519 + HKDF + ChaChaPoly; AAD binds the credential kind); passes on Darwin AND Linux |
| `Welcome.hostKind` + `AppStore.meshSelfKind` + `PeerClient.Config.selfKind` | protocol + core | A runner truthfully pins as `.cloud` on peers; transfer destinations filter on `canOwnSessions` (not `== .mac`) |
| `nucleicd` headless host daemon | `Sources/nucleicd/` | Runs on **macOS** (self-host rung) and **Linux** — the CLOUD_RUNTIME Phase-2 port landed (§9). Boot-verified on aarch64-glibc and on **x86_64** (fully-static musl cross-build via `scripts/build-nucleicd-linux.sh`, run under qemu): enrolls with the production relay via PoP, `listening on: relay`, mints working pairing codes, clean SIGTERM shutdown, pool heartbeats with epoch fencing (409 → exit 75) |
| Linux protocol conformance | `swift test --filter NucleicProtocolTests` on Linux | All 162 tests green under swift-crypto — Noise handshake vectors, relay-enrollment PoP (byte-pinned against the Worker), sealed boxes. The CLOUD_RUNTIME go/no-go, answered **go** |
| Runner container image | `containers/nucleic-runner/` | Dockerfile ships the static amd64 `nucleicd`; proven build recipe scripted (`scripts/build-nucleicd-linux.sh`) |
| Settings ▸ Hydrangea ▸ Runner UI, wired to the pool (item 4) | `RunnerSection` in `Sources/NucleicApp/RemoteAccessView.swift` → `AppStore.runnerPoolClient()` → `RunnerPoolClient` (`Sources/NucleicCore/Sync/RunnerPoolClient.swift`); PoP enroll via `RunnerEnrollment` (NucleicProtocol, context `nucleic-runner-enroll-v1:`) | Implemented: knob changes debounce-push `PATCH /settings`, Provision/Refresh drive `/provision` + `/status` (per-instance list), the one-shot pairing code surfaces after provision. Proof byte-pinned against the Worker beside the relay vectors (RelayEnrollmentTests — 169 protocol tests green on Linux); credential in Keychain (Darwin) / 0600 file (Linux) with the 401-re-enroll retry. Mesh-riding the pool credential remains (item 4 note) |
| Project seeding — both layers of the former dispatch gap | `NUCLEIC_RUNNER_PROJECTS` boot seeding in `Sources/nucleicd/Nucleicd.swift`; `ClientMsg.createProject` (`WireCreateProjectRequest` in `RunnerMessages.swift`, gated on `WireCapabilities.canCreateProjects`) → `SyncHostBridge.createProject` → `AppStore.addClonedProject` (controlled clone; `branch` supported), answered by `HostMsg.projectCreated` correlated on `requestID` | Implemented + tested (wire round-trip/legacy tests; iOS switches handled). Idempotent by normalized origin remote (`AppStore.projectMatching(remote:)`) — a reboot or client retry never stacks `repo-2` clones. Boot-smoke-verified on Linux |
| Phone-initiated project creation (CLOUD_RUNTIME §6) | iOS `ProjectsView` Add Project sheet → `RemoteStore.createProject` (host picker over live hosts advertising `canCreateProjects`; `addProject` state settled by the correlated `projectCreated` reply) | Implemented; iOS builds. The project row itself arrives via the dashboard push |
| Loopback control endpoint (item 3d) | `Sources/nucleicd/ControlEndpoint.swift`: `GET /pairing` (one-shot mint → serve → burn, then 410) + `GET /health` on `127.0.0.1:9200`; auto-on in pool mode, `NUCLEIC_RUNNER_CONTROL_PORT` opts a self-host in | Implemented; curl-verified on Linux (ok / payload / 410 / 404 / clean shutdown). This is what the Worker's `GET /v1/pool/pairing` proxy reaches |
| Pool credential rides the mesh (item 4 tail) | `HostMsg.runnerPoolCredential` (`WireRunnerPoolCredential`) pushed post-hello via `SyncHost.register` → control-scope `ConnectionHandler` gate → defaulted `SyncHostBridge.runnerPoolCredential`; `PeerClient` routes into `AppStore.mergeRunnerPoolCredential` (updatedAt-monotonic); JSON credential store (legacy dot-form tolerated) | Implemented + wire-tested; a shared credential drives the owner's pool + control-plane URL, and only the OWN pool auto-re-enrolls on 401 |
| Credential mesh, both directions (item 5) | Runner: `RunnerCredentialVault` (sealing keypair + inventory + 0600 landing + mirror-back). Device: `CredentialProvider` (Keychain/store capture, manifest with sealing key, seal-to-runner, land-update). Wiring: `SyncHostBridge.credentialNeed` push, `PeerClient.setCredentialHandlers`, `AppStore.{receiveCredentialProvision,receiveCredentialManifest,mirrorRefreshedCredentials,credentialRefreshHolder}`, nucleicd 30s mirror sweep; `CredentialManifest.sealingPublicKey` added to the wire | **E2E-verified over the production relay**: device→runner provision + a real authenticated claude turn; runner→device reverse-seal, AAD binding, and the digest change-gate unit-tested (`CredentialMeshTests`); 171 protocol tests green on Linux. Refresh lease arbitrated by `CredentialRefreshLease.merged`. **All seven kinds** land via the table-driven `RunnerCredentialVault.landings` (Claude/Codex logins, Grok config, GitHub token + Anthropic/OpenAI/xAI keys → files + env vars); Settings ▸ Runner lists what the Mac shares |
| Presence→wake hook, both sides (item 3e) | Runner: `cloud/nucleic-runner/src/wake.ts` (+ index.ts route `POST /v1/hook/wake`, env `RUNNER_WAKE_SECRET`); nucleicd heartbeats carry `roomId`, the Worker refreshes `room:<roomId>` → poolId in KV. Edge: `handleRelay` stamps `x-nucleic-room`; `Room.maybeWakeRunner` nudges the hook on client-connect-without-host (30s throttle, fire-and-forget) | Implemented + unit-tested both sides (runner 40 green; edge 66 green; both typecheck + dry-run clean). Deploy gate: `RUNNER_WAKE_SECRET` on both Workers, `RUNNER_WAKE_URL` var on the edge |
| Image-publish CI (items 3a/3b) | `.github/workflows/sandbox-image.yml` (now multi-arch arm64+amd64, GHCR) and `.github/workflows/runner-image.yml` (static amd64 nucleicd → boot smoke vs the deployed relay → `wrangler containers push` to **Cloudflare's managed registry** `registry.cloudflare.com/<ACCOUNT_ID>/nucleic-runner`, NOT GHCR — Wrangler/Containers can't pull GHCR without extra config) | Authored; runner-image.yml needs the `CLOUDFLARE_API_TOKEN` CI secret and must run once to publish before the (now active) wrangler `containers` block deploys |
| **First real agent turns on a Linux runner** (was §0.2 item 2) | `nucleic-smoke` (`Sources/nucleic-smoke/`, NucleicProtocol-only executable) plays the iPhone programmatically: pair from the `--print-pairing` code, dial the **deployed production relay**, `startChat`, stream events, answer approvals | Verified end to end on Linux (glibc container): real `claude` turns ran Bash/Write/Read in a fresh worktree of the seeded controlled project and completed (`awaitingInput`); a destructive `rm` surfaced an approval even under Control-project auto mode (RiskClassifier) and the client's allow over the relay resumed the turn. Required fix: `ContainerServiceSettings.serviceEnabled` is hard-false on Linux (tier-0 in-place; the stub `ContainerManager` otherwise killed every dispatch because controlled projects pin the service on) |
| Darwin regression | host + xcodebuild | NucleicApp/nucleicd/NucleicCore build; 162 protocol + 100+ core sync/transfer tests pass; iOS app builds — all re-verified after every port wave |

### 0.2 Remaining (ordered — this is the work queue)

1. ~~**`createProject` — the dispatch gap.**~~ **Done** (kept here so items 2–8 keep their
   numbers; details in §0.1). Both layers landed: (a) `NUCLEIC_RUNNER_PROJECTS` boot seeding
   and (b) the capability-gated `createProject` wire verb, built via the §11.4 recipe. What
   remains of it is *client UI*: nothing sends `createProject` yet — the phone/Mac affordance
   ships with CLOUD_RUNTIME §6's phone-initiated project creation (the iOS `RemoteStore`
   switches already handle the case inertly).
2. ~~**First real agent turn on a Linux runner.**~~ **Done** (details in §0.1; numbering kept).
   Real `claude` turns ran on a Linux `nucleicd` — dispatched, streamed, and approved over the
   deployed relay via `nucleic-smoke` (§11.1 has the recipe). Credentials were copied files
   (`~/.claude/.credentials.json`), exactly the interim posture item 5 replaces. Two behaviors
   learned the hard way: Control projects force `auto` on (`createSession`'s `resolvedAuto`),
   so only **destructive** calls surface approvals on a runner's default project shape; and
   `ContainerServiceSettings.serviceEnabled` is now hard-false on Linux (tier-0 in-place) —
   see §11.3.
3. **Cloudflare container enablement — mostly landed; two ops gates + one edge edit remain.**
   - (a) ~~arm64-only base~~ **CI authored**: `sandbox-image.yml` now publishes the
     `nucleic-sandbox` multi-arch index (arm64 + amd64, same `v6` tag). *Gate: the workflow
     must actually run on a CI branch and the per-CLI `--version` checks pass on amd64.*
   - (b) ~~build + push runner image~~ **CI authored**: `runner-image.yml` cross-builds the
     static amd64 `nucleicd`, boot-smokes it against the deployed relay, and `wrangler
     containers push`es it to **Cloudflare's managed registry**
     `registry.cloudflare.com/<ACCOUNT_ID>/nucleic-runner:{v1,latest}` (GHCR isn't a valid
     Cloudflare Containers pull source). *Gate: needs the `CLOUDFLARE_API_TOKEN` repo secret and
     must run once.*
   - (c) `wrangler.jsonc` carries the **active** `containers` block pinned to
     `registry.cloudflare.com/<ACCOUNT_ID>/nucleic-runner:v1`. The managed registry needs no
     `wrangler containers registries configure` and no pull credentials — Cloudflare pulls it
     directly. `make runner-deploy` after (a)+(b) publish (deploying before the image is pushed
     404s on a missing image).
   - (d) ~~loopback pairing endpoint~~ **Done**: `nucleicd` serves `GET /pairing` (one-shot:
     mint → serve → burn, then 410) + `GET /health` on `127.0.0.1:9200`
     (`Sources/nucleicd/ControlEndpoint.swift`), on automatically in pool mode and via
     `NUCLEIC_RUNNER_CONTROL_PORT` on a self-host. Curl-verified on Linux end to end.
   - (e) ~~wake hook~~ **Done, both sides.** Host heartbeats carry the runner's relay
     `roomId`; the runner Worker registers `room:<roomId>` → poolId in KV (wake.ts, refreshed
     per heartbeat) and `POST /v1/hook/wake` (bearer: `RUNNER_WAKE_SECRET`) resolves it and
     forwards a pool-auth `/wake` — unit-tested (8 tests). Edge side: `handleRelay` stamps
     `x-nucleic-room` on the Room fetch, and `Room.fetch` nudges the hook (fire-and-forget,
     30s-throttled, first nudge always fires) when a **client** connects to a room with no
     host socket — an ordinary Mac's room just 404s at the runner Worker. Unit-tested (3
     tests: request shape + throttle, unconfigured no-op, unreachable-hook swallow). *Deploy
     gate: set `RUNNER_WAKE_SECRET` on both Workers + `RUNNER_WAKE_URL` on the edge.*
4. ~~**Wire Settings → pool.**~~ **Done, including the mesh ride.** `RunnerPoolClient`
   (NucleicCore) mirrors `RelayAccess`: PoP enroll under the `nucleic-runner-enroll-v1:`
   context (`RunnerEnrollment` in NucleicProtocol, byte-pinned against the Worker next to the
   relay vectors), Keychain/0600-file credential, `provision`/`wake`/`stopAll`,
   debounce-pushed `PATCH /settings`, `GET /status` → `RunnerPoolStatus`, and the
   `GET /v1/pool/pairing` proxy pull; `RunnerSection` drives it all from Settings. The
   credential **rides the mesh** like relay memberships: `HostMsg.runnerPoolCredential` is
   pushed post-hello to control-scope peers; receivers merge on `updatedAt` (newest wins —
   `AppStore.mergeRunnerPoolCredential`), so every trusted Mac manages the SAME pool. A
   client holding a *shared* credential manages that pool (and its control-plane URL) and
   only auto-re-enrolls on 401 for its OWN pool — a rotated shared credential says
   "re-share from the owning Mac" instead of silently creating the wrong pool.
5. ~~**Credential mesh, device side.**~~ **Done — both directions, proven end to end.**
   - *Runner receiving:* `RunnerCredentialVault` (NucleicCore) — the sealing keypair (minted
     first boot, secret-store-persisted, distinct from the Noise identity), the missing-kinds
     inventory, and 0600-file landing (`claude-oauth` → `~/.claude/.credentials.json`;
     `github-token` → `~/.nucleic/github-token` + `GITHUB_TOKEN` env, re-exported at boot).
     nucleicd sets the vault → `canReceiveSealedCredentials`; `HostMsg.credentialNeeded` is
     pushed post-hello to approve-scope peers; `receiveCredentialProvision` opens each box
     (kind-bound AAD) and lands it.
   - *Device providing:* `CredentialProvider` (NucleicCore) — captures the Mac's login
     credentials (Keychain OAuth via `ClaudeLoginKeychain`, the managed token via
     `GitHubCredentialStore`), gossips a `CredentialManifest` (records + the device's own
     sealing key, now on the wire) to a runner peer, and seals its held kinds to the runner's
     key answering `credentialNeeded`. `PeerClient` routes all three (manifest push on connect,
     seal-on-`credentialNeeded`, land-on-`credentialUpdate`) into `AppStore`.
   - *Mirror-back (runner → device, the `syncClaudeLoginBack` analogue):* a session's CLI
     refreshes the OAuth token in place during a turn; a 30s digest-gated sweep in nucleicd
     (`AppStore.mirrorRefreshedCredentials`) seals the rotation to each connected device's
     sealing key and pushes `HostMsg.credentialUpdate`; the device reconciles it newest-wins
     into its Keychain (`CredentialProvider.landUpdate` → `ClaudeLoginKeychain`).
   - *Refresh lease:* `AppStore.credentialRefreshHolder` arbitrates every device's gossiped
     leases with `CredentialRefreshLease.merged` (earliest live claim wins), so at most one
     device advances a rotating token; the runner's own session CLI is the de-facto refresher
     and the digest-gated mirror-back keeps everyone coherent.
   - **Verified:** device→runner E2E over the production relay (runner asked, `nucleic-smoke`
     provisioned, files landed 0600, a real `claude` turn authenticated); the runner→device
     seal + AAD binding and the digest change-gate are unit-tested (`CredentialMeshTests`);
     171 protocol tests green on Linux.
   - *All eight kinds land:* the vault is table-driven (`RunnerCredentialVault.landings`) —
     file-native rotating logins (`claude-oauth` → `~/.claude/.credentials.json`, `codex-auth`
     → `~/.codex/auth.json`, `grok-auth` → `~/.grok/auth.json`, all three mirrorable), the Grok
     config (`grok-config` → `~/.grok/config.toml`, non-secret and never rotating, so it rides
     along but is not mirrorable), and the env-backed secrets (GitHub token +
     Anthropic/OpenAI/xAI API keys, landed to a 0600 nucleic-owned file AND exported as their
     env var). `CredentialProvider` reads each from the Mac's real source (Keychain OAuth,
     `ControlAPIKeyStore`/`CodexControlAPIKeyStore`/`XAIControlAPIKeyStore`, the
     `~/.codex`/`~/.grok` files, `GitHubCredentialStore`, process env), and `landUpdate`
     reconciles a mirrored-back Codex rotation newest-wins by `last_refresh` (`CodexAuthFile`)
     the way it does Claude by `expiresAt` and Grok by `expires_at` (`GrokAuthFile`, which
     merges rather than replaces so a foreign issuer entry in `auth.json` survives). The two
     tables are lockstep-tested (`providerAndVaultKindsAgree`).
   - *Mac UI:* Settings ▸ Hydrangea ▸ Runner shows a read-only "Credentials shared with
     runners" list (`AppStore.credentialKindsSharedWithRunners`) — what a `credentialNeeded`
     would be answered with, sealed on request.
   - **Fully done.** Gotcha encoded in `RunnerCredentialVault.processHome`: on Linux
     `homeDirectoryForCurrentUser` reads passwd and ignores an overridden `HOME`, landing files
     where no CLI looks — resolve `$HOME` from the environment.
6. ~~**Intelligence executor, device side** (AFM behind `canProvideIntelligence`) + the runner's
   `AgentIntelligenceProvider` and `nucleic.runner.intelligenceMode` plumbing (§5).~~ **Done,
   generalized into a mesh-wide AFM queue** (design + file map in §5). Landed: the host-side
   `MeshIntelligenceQueue` (priority-ordered, parallel across devices, top tiers desktop-only,
   Apple-Silicon power bias), `DelegatedIntelligenceProvider` (`mesh` + `agent` modes over the
   shared `IntelligenceDelegate` templates, heuristics as guardrails, fail-closed audit),
   executors on BOTH device platforms (macOS `PeerClient` → `AppleIntelligenceProvider
   .generateText`; iOS `PhoneIntelligenceExecutor` on FoundationModels), the wire additions
   (`WireIntelligenceRequest.priority`, `WireClientCapabilities.intelligenceProfile`), and
   nucleicd's `NUCLEIC_RUNNER_INTELLIGENCE_MODE` / `nucleic.runner.intelligenceMode` selection
   (default `mesh`). The tail is done too: Settings ▸ Hydrangea ▸ Runner has the mode picker
   (rides the debounced `PATCH /settings` push), the pool control plane carries
   `intelligenceMode` in `PoolSettings` (server-clamped to the three modes; older stored
   records read the default) and injects `NUCLEIC_RUNNER_INTELLIGENCE_MODE` into every
   container boot (host + sandboxes), and `nucleic-smoke` plays an intelligence worker
   (`canProvideIntelligence`, desktop profile, canned answers; `--expect-intelligence` PASSes
   on the round trip). **E2E-verified over the production relay**: a Linux nucleicd in mesh
   mode delegated the chat-naming job (interactive tier → the desktop-class worker), the smoke
   answered a canned title, and the session came back renamed with it — with the agent turn
   itself dying (no `claude` in the container), proving naming never blocks on a dead turn.
7. ~~**Tier-1 sandboxes in nucleicd**~~ **Retired.** The old plan had one host-of-record `nucleicd`
   fan sessions across sibling `RunnerPool` containers via `/v1/pool/sandbox/acquire`/`release`.
   The **fleet-of-runners** model replaces it (§2, §7): the pool scales the *number* of full runner
   peers (each its own mesh identity, tier-0 in-place), and the owning device's mesh dispatcher
   places chats across them. `maxContainers`→`maxRunners`; `placeSandbox`/acquire/release removed.
8. **Hardening tail:** NucleicCoreTests on Linux (only the protocol suite runs there today —
   the fakes need `FileHandle.bytes` alternatives); checkpoint/restore to R2 (CLOUD_RUNTIME
   §3.5); golden-transcript conformance; weekly image-rebuild CI.
9. **Mesh remote environments (§4.1)** — *re-phased 2026-10-03: resource-aware placement first
   (landed 2026-10-03), then exec-only leases whose worktree visibility waits on
   LiveProjectConvergence's per-chat streaming, then computer-use; see the §4.1 amendment.* The
   environment-provider seam grows a *mesh leg*: an
   agent leases containers/VMs on other mesh members when its own host can't serve the class
   or arch — a Windows host's agent gets a macOS VM from a Mac; an Apple-silicon host gets a
   native x86_64 machine from an amd64 member (and vice versa); any member gets a Windows VM
   from a Windows member (Hyper-V — each OS served natively by its own platform), whose WSL
   engine also serves the Linux classes and whose WSA/Android-Emulator serves an `android`
   class; a Cloudflare runner borrows
   tier-2 desktops and macOS VMs from the user's own Macs. Pieces: the additive
   `environmentProfile` on the `RunnerPresence` cast (native + emulated arches, native
   preferred) plus a measured peer-RTT path signal; `env*` wire verbs behind
   `WireCapabilities.canServeEnvironments` (the §11.4 recipe), computer-use included in v1;
   fenced, idle-reaped `EnvironmentLease`s; per-class serving opt-in with local caps enforced
   by the serving member; the **live mesh-mounted workspace** (owner-answered file service
   bridged into the guest via FUSE→virtiofs — the long pole; build it first); and the
   **co-location rebalance** (a scorer term pulling a leased Hydrangea session toward its
   serving member between turns, so a high-latency owner streams only the thin steering leg —
   Here sessions get an offered move by default, auto-moved only on clear purpose behind the
   `nucleic.hydrangea.hereAutoMove` opt-in). Full design in §4.1.

## 1. Thesis

**Hydrangea Cloud** is the product name this ships under — what the app calls the feature in
`Settings ▸ Hydrangea ▸ Hydrangea Cloud` (`RemoteAccessView.swift:160,192-193`) and what the
dispatch surfaces say. A *runner* is one instance of it; use "Hydrangea Cloud" for the feature
and "runner" for the host, as the code does.

A runner is **just another mesh host**. `PeerKind.cloud` already exists, `PeerCapabilities
{canHost, canRunAgents}` already describe it, the relay (live at
`relay.nucleic.blakeslee.xyz`) already routes to any host that enrolls with proof-of-possession
of its static key, and every dispatch verb a phone or sibling Mac uses against a Mac host
(`startChat`, approvals, `integrate`, session transfer, transcript fetch) works unchanged
against a host that happens to run in a container. So the runner is not a new protocol — it is:

1. **`nucleicd`** — the headless NucleicCore host (single `SessionController` writer,
   `TranscriptWriter` seq authority, `ApprovalCoordinator`, `WorktreeManager`, the three+
   adapters, `SyncHost` over a relay-only listener).
2. **A control plane** (`cloud/nucleic-runner`) that provisions, wakes, scales, and caps the
   containers `nucleicd` runs in — the part that is Cloudflare-specific and deliberately thin,
   so a self-hosted docker/podman driver can replace it behind the same HTTP surface.
3. **Three integration seams** that make a cloud host *feel* like a macOS host: sandbox tiering
   (§4), intelligence delegation (§5), and the credential mesh (§6).

## 2. Topology

```
 iPhone ─┐ Noise/CBOR (E2EE)          ┌────────────── Cloudflare ─────────────────┐
 Mac ────┼── WebSocket ───────────────►│ nucleic-edge Worker + Room DO (deployed)  │
 Mac #2 ─┘  (ciphertext only)         │        │ ciphertext frames                 │
    ▲  ▲                              │        ▼                                   │
    │  │ Noise per runner peer        │ nucleic-runner Worker + RunnerPool DO      │
    │  └──────────────────────────────┤   fleet registry · maxRunners · fencing    │
    │                                 │        │ start/stop (per runner slot)      │
 Settings ▸ Hydrangea Cloud ─ REST ──►│        ▼                                   │
    (pool credential)                 │ ┌ runner-1 ┐ ┌ runner-2 ┐   … ≤ maxRunners │
                                      │ │ nucleicd │ │ nucleicd │  (each a full     │
                                      │ │ SyncHost │ │ SyncHost │   mesh peer:      │
                                      │ │ ◄ Noise  │ │ ◄ Noise  │   own identity,   │
                                      │ │ + agents │ │ + agents │   room, pairing)  │
                                      │ └──────────┘ └──────────┘                   │
                                      └────────────────────────────────────────────┘
```

- **Each runner is its own mesh peer.** A runner's `nucleicd` owns one `DeviceIdentity`; its
  `HostID`/relay `roomId` is `sha256(staticKey)` like any Mac. A fleet of N runners shows up as N
  "Cloud" peers in the mesh roster — the owning device pairs each one (roster gossip introduces
  them to the rest of the mesh). Each runner runs its chats in its own container (tier-0 in-place;
  `RunSpec.container = nil`), like the shared `nucleic-control` container locally.
- **The runner is the scaling unit**, not a sandbox inside one peer. The `RunnerPool` DO scales
  the *number* of runner peers up to `maxRunners` on demand and reaps idle ones to zero (§7); it
  does not place sessions. Placement — which runner peer a chat lands on — is decided on the
  owning device by the existing least-loaded mesh dispatcher, exactly as it spreads chats across
  sibling Macs.

## 3. Mesh integration (how devices see the runner)

Pairing and dispatch reuse mesh mechanics verbatim:

- **Enrollment/pairing.** Provisioning happens from the Mac app (Settings ▸ Hydrangea ▸
  Runner) or, later, iOS. The provisioning device calls the runner control plane, which boots
  the container; `nucleicd` generates its identity *inside* the container (the private key
  never leaves it), enrolls with the relay via the existing X25519 PoP flow, and returns a
  `PairingPayload` (host static key + fresh PSK + relay room fields — the QR payload, minus the
  QR) over the provisioning channel. The device completes Noise XXpsk0 through the relay and
  pins the runner like any host. Because the runner is a `MeshMember` with
  `kind: .cloud, capabilities: {canHost: true, canRunAgents: true}`, **roster gossip introduces
  it to every other mesh device automatically** — one device provisions, the whole mesh can
  dial it.
- **Dispatch.** `startChat` into a runner project, approvals (first-responder-wins), model/
  effort/auto/ship changes, `fetchDiff`, transcript fetch, and session transfer
  (`TransferOffer` → chunks → 2-phase commit) are the existing verbs; the runner advertises the
  matching `WireCapabilities` and the Mac sidebar's unified local/remote representation renders
  its projects and sessions like a sibling Mac's. "Move to Cloud" is the same "Move to Mac"
  flow gated on `canReceiveSessionTransfer` + `PeerKind.canOwnSessions` (already true for
  `.cloud`). A fresh runner's empty store is populated by `ClientMsg.createProject` (clone a
  git URL as a controlled repo, gated on `WireCapabilities.canCreateProjects` — any
  AppStore-backed host advertises it, cockpit or runner) or by boot-time seeding (§9); the new
  project reaches devices through the dashboard broadcast.
  In slice 3 this clone path is the runner's only fresh-project acquisition: runners must not
  advertise `canMaterializeProjects` or any `decryptableProjectKeyGenerations` until slice 4.
- **Unified representation.** A runner publishes the same generic summaries, lineage, paths,
  liveness, opaque facets and `canServeUnifiedProjection` capability as a Mac owner
  (HYDRANGEA_SDK_DESIGN §10). Mac and iOS admit those rows to `HydrangeaProjectionStore` under the
  runner's host id and render them through `NucleicProjection`; they do not grow a runner-only UI
  model. Runner worker sessions therefore nest under supervisors, and queued/monitoring states and
  descendant approvals behave like a sibling Mac. Readiness is two-part — the generic capability
  plus a `com.nucleic.projection` facet — and a runner missing either half is one update-required
  host row, not a partial project list, and is not offered as a transfer or dispatch destination.
- **Presence/wake.** A device connecting to the runner's room signals the RunnerPool DO to wake
  the container if asleep (relay presence → pool wake hook), mirroring CLOUD_RUNTIME §3.3.
  *(Runner side built — §0.2 item 3e: host heartbeats register `room:<roomId>` → poolId and the
  authenticated `POST /v1/hook/wake` forwards a pool `/wake`. The edge Room's nudge on
  client-connect-without-host is the one remaining edit, spelled out in item 3e.)* Provisioning
  now has both channels: `--print-pairing` on stdout (self-host) and the loopback `:9200`
  one-shot `GET /pairing` behind the Worker's `GET /v1/pool/pairing` proxy (container path).

## 4. Virtualization tiers (mirroring the macOS desktop's concept)

The macOS host tiers work as: **lightweight containers** (Apple containerization) for ordinary
build/test/scripting, **desktop VMs** (Linux/macOS, Virtualization.framework) for GUI work,
with per-tier caps (`nucleic.macvm.maxConcurrent`, enforced in `MacVMManager.ensureRunning`).
The runner mirrors the concept on Linux infrastructure:

| Tier | Local (Mac) analogue | Runner implementation | Status |
|---|---|---|---|
| 0 — in-place | shared `nucleic-control` container | agent runs in the runner's own container (`RunSpec.container = nil`) | now |
| 2 — Linux desktop VMs (GUI orchestration) | `linux_vm_exec` / `linux_vm_computer` | **future** — Cloudflare Containers cannot nest KVM, so tier 2 lands with self-host (QEMU/KVM on the operator's box) or an alternate provider slotted behind the same `RunnerSandboxProvider` seam | future, planned-for |
| R — remote (any tier, another mesh member) | the same agent tools, served by a different member | `MeshEnvironmentBroker` leases the environment on a peer advertising the class/arch (§4.1) | planned (§0.2 item 9) |

Scaling on the runner is by **number of runner peers**, not by fanning sessions across sandbox
containers inside one peer: each runner runs its chats in-place (tier 0) in its own container, and
the pool spins up more runners on demand (§7). The tier-1 "session sandbox inside a runner" seam
(an earlier design where one host-of-record fanned out to sibling `RunnerPool` containers via
`/v1/pool/sandbox/acquire`) has been **retired** — the fleet-of-runners model replaces it. Tier 2
still matters for GUI work: `nucleicd` asks an abstract *sandbox provider* for "a sandbox of tier
T"; the Cloudflare provider serves T0 today and rejects T2 with a typed "unsupported on this
provider" the UI can explain; a self-host provider maps T2 to a desktop VM. Agent-facing tools
stay identical (`linux_container` now; `linux_vm_*` when tier 2 exists), so sessions are portable
between a Mac host and a runner.

### 4.1 Mesh remote environments — planned (added 2026-07-29)

*(Platform decision 2026-10-08: the container and VM engines and these leases move into the
Hydrangea SDK, with Linux hosts serving workspaces as KVM microVMs on the hydrangeaOS kernel and
Windows hosts through a Hyper-V utility VM. Leases carry the owning session's kernel-gate policy,
and their trace events flow back to that session. The phasing below is unchanged; see
[HYDRANGEA_PLATFORM_PLAN.md](../hydrangea/docs/HYDRANGEA_PLATFORM_PLAN.md) C1, C4 and C5.)*

*(Amended 2026-10-03 — owner decisions on phasing. The design below is still the target; it now
ships in three phases, **capacity first, then capability**:*

*Prerequisite (met 2026-10-03, dev `85ce0083d7`): branch `nucleic/keen-coral-quail-87nk` fixed two
session-VM defects this design builds on. A guest restored from saved state has every share
force-remounted (`recreateHostPaths(_:forceRemount:)`, because the restored virtiofs device does
not honour the guest's cached node IDs). Session VMs, macOS and Linux alike, share the project
root and worktree base at their host paths beside the worktree (`RunSpec.vmShareRoots`,
`MacVMSpec.sessionShareDirectories` / `sessionMounts`, built by `ClaudeCodeBackend.vmMounts`), so a
linked worktree's git metadata resolves in the guest. VZ restore is configuration-exact, but the
engine already handles that: `MacVMSavedStateManifest` records the CPUs, memory and shares at
suspend, and `performBoot` restores from the recorded configuration rather than the caller's.*

1. ***Resource-aware placement (no new protocol).*** *An additive `environmentProfile` on
   `RunnerPresence` (classes with native/emulated arches, capacity, in-use and queued counts, plus
   coarse host-pressure buckets) feeds `MeshDispatchScorer`: `rank` takes the chat's likely
   environment demand as a tie-break inside each acquisition tier, and `rebalanceTarget` scores an
   effective load (the max of the session, requested-class and memory-pressure ratios) instead of
   sessions alone. A session whose turn queued on or failed VM admission carries pending demand,
   and the ordinary between-turn sweep may move it to a peer with a free slot of that class —
   every HYDRANGEA_QUEUE §3 gate applies, Here is never auto-moved, and a session with a suspended
   VM clone pays a stickiness penalty because the transfer does not carry VM state. With the
   remount fix that clone is real, resumable state bound to this host's paths and share layout,
   so the penalty is weighted to outlast an ordinary load margin: a move must free a slot the
   session is actually waiting for, not merely even out load. The penalty is waived when the save
   is already known to be lost: VZ refuses a save after a host macOS update, and a Nucleic update
   can change the device set (`MacVMSavedStateManifest.likelyRestoreFailureCause`). Phase 1 first
   re-runs the 300-file suspend/restore probe on an installed build, because the remount fix
   has only been unit-tested so far.*
2. ***Leases v1 — exec-only.*** *`MeshEnvironmentBroker` is consulted when
   local admission would otherwise queue with nothing evictable, or when the class/arch is
   unsupported locally. Verbs are `envOpen`/`envExec`/`envRelease` (no `envAction`/`envFrame` yet).
   Computer-use on a leased environment is deferred to phase 3 — a deliberate change from
   "computer-use ships in v1" below.*
   - *Worktree visibility (owner decision 2026-10-03): the serving member does **not** get a
     bespoke delta push. Phase 2's file sync **waits for LiveProjectConvergence's per-chat
     streaming** (its phase 5: chat worktree lanes on the sealed delta op stream), and the lease
     checkout is the serving member's live copy of the session's chat worktree from that lane.
     This avoids a second sync path that the live mount would later replace. The pieces that do
     not depend on it (the `env*` verbs and capability, the lease, the broker hook in the VM
     tool handlers, Linux `guestPath` support) may be built before it lands. Whether guest writes
     flow back is then a property of that lane, not of the lease.*
   - *Layout: the server cannot reproduce the owner's `vmShareRoots` (the owner's `<root>/.git`
     does not exist there), and sharing its own project root would expose its own sessions'
     worktrees to a borrower. So the lease checkout is a **standalone** clone (its own `.git`, not
     a linked worktree) in a lease-private directory, shared into the guest **alone** and mounted at
     the owner's absolute worktree path. Git and absolute build paths then resolve without a root
     share. The checkout never lives at the owner's path on the server's disk: the same user's
     other Mac may really have that path.*
   - *Mount builder: the session helpers cannot express this, because `sessionMounts` always
     mounts a share at its own host path. Add a sibling `MacVMSpec.leaseMounts(checkout:guestPath:)`
     that sets `Mount.guestPath` to the owner's worktree path and keeps the session naming
     (`workspace`). macOS already honours `guestPath` (`macOSMountPoint`). The Linux host-path
     script binds only at `m.host` today, so honouring `guestPath` there is new Phase 2 work, along
     with `MacVMSpec.linuxSharePath`, which matches on `host` alone.*
   - *Suspend: a leased VM restores from its recorded manifest like any session VM and gets the
     forced remount for free, provided the lease-private checkout still exists at its recorded host
     path. So the checkout lives exactly as long as the lease's VM clone. Releasing a lease deletes
     the clone and its saved state before the checkout, never the other way round.*
3. ***Full design.*** *The mesh file service (live mount), if the convergence lane does not
   already serve, then computer-use
   frames, the peer-RTT co-location term, and the cross-arch / Windows / android classes. The
   service exports only the session's worktree plus the git metadata that worktree needs
   (`.git/worktrees/<slug>`, objects, refs, config); never the whole project root that local
   session VMs share, because the root holds every sibling session's worktree.*

*Defaults also changed: a member serves environments to **the same account's paired devices by
default**, within its own caps, with per-class toggles to opt out; spill-over is automatic and
the transcript names the serving member. Remote leases never raise a member's own caps (macOS
guests stay at `maxConcurrentVMs`, Apple's two-guest limit).)*

The tiering above is *local*: what one host can virtualize on its own silicon. The mesh adds
the missing axis — **an agent on any mesh member can lease an environment on any other member**,
run as a remote container/VM, whenever its own host cannot provide the class or architecture
asked for:

- a **Windows or Linux host's** agent gets a real **macOS VM** from a Mac in the mesh — macOS
  guests exist only on Apple-silicon Virtualization.framework, so the subsystem WINDOWS_PORT
  excludes as "cannot exist on Windows" becomes *reachable* instead of impossible;
- an **Apple-silicon** host's agent gets a **native x86_64** Linux VM/container from an amd64
  member (a hydrangeaos box, a Windows machine, a self-host runner) instead of qemu emulation — and
  an amd64 member borrows native arm64 the other way;
- **any member's** agent gets a **Windows VM** from a Windows member — Hyper-V on Windows
  metal is the native, efficient home for a Windows guest (anywhere else it is emulated,
  arch-constrained, or licensing-awkward). This generalizes the macOS rule into the design's
  placement principle: **each OS is served natively by its own platform**, and the presence
  profile encodes who that is;
- a **Cloudflare runner** (which cannot nest KVM — tier 2 above is "future" there) borrows
  tier-2 Linux desktops and macOS VMs from the user's own Macs: the cloud borrowing from home,
  the inverse of every other Hydrangea flow.

Design — every piece reuses an existing discipline; nothing here is a new protocol:

- **The seam is the same sandbox provider.** A tool call the local provider answers with the
  typed "unsupported on this provider" (wrong class, wrong arch, caps exhausted) falls through
  to a `MeshEnvironmentBroker`, which consults presence and leases the environment remotely.
  Agent-facing tools are unchanged (`mac_vm_exec`/`mac_vm_computer`, `linux_vm_*`,
  `linux_container` — they may simply be served by a different member), so sessions stay
  portable between hosts with different local abilities.
- **Presence carries an environment profile** — an additive field on the `RunnerPresence` cast
  (the presence-card extension HYDRANGEA_QUEUE §6 anticipated): classes served
  (`linuxContainer`, `linuxVM`, `macVM`, `windowsVM`, `android`), native + emulated arches,
  per-class capacity and in-use counts. A class names what the guest *is*; the engine that
  serves it is the member's own business (Apple containerization / Virtualization.framework
  on a Mac, KVM/QEMU on a hydrangeaos box, Hyper-V and WSL on Windows) — the borrower never sees
  the engine, only the class. Placement prefers the native platform and native arch over
  emulation, and a LAN/tailnet path over the relay (computer-use frames are heavy), then
  least-loaded — the same `MeshDispatchScorer` discipline that places sessions.
- **Windows members are servers, not just borrowers.** `windowsVM` maps to Hyper-V; the Linux
  classes map to **WSL** — the same wslc engine the Windows port already drives for local
  containers (WINDOWS_PORT §13.1), so serving them to the mesh reuses that engine rather than
  adding one. WSL2's utility VM gives near-native amd64 Linux far cheaper than a full
  Hyper-V guest, and WSLg covers GUI Linux apps without a desktop-VM tier. The `android`
  class (mobile-app build/test driven over computer-use) can map to Windows Subsystem for
  Android where it is installed — but see the honesty note below before leaning on it.
- **Wire: the §11.4 additive recipe.** `ClientMsg.envOpen`/`envExec`/`envAction`/`envRelease`
  gated on a new `WireCapabilities.canServeEnvironments` (client→host tags must be
  capability-gated — `ClientMsg` decode throws on unknowns); `HostMsg.envOpened`/`envOutput`/
  `envFrame`/`envClosed` stream results back (exec chunks, screenshots) over the same E2EE
  Noise channel. The relay carries ciphertext only, as everywhere else. **Computer-use ships
  in v1, not as a follow-up**: the macOS-VM case — the headline (a Windows host driving
  Xcode, simulators, visual debugging) — is mostly *about* the GUI surface, so exec-only
  would defer exactly the flows the feature exists for.
- **When the path is bad, move the agent — not the bytes.** A lease has two very different
  legs. The agent↔environment leg is *thick*: file-service round trips, exec streams,
  computer-use frames. The user's steering leg is *thin*: transcript events and approvals —
  the same stream a phone already follows tolerably over cellular. A session on a
  hotspot-tethered laptop borrowing the desk Mac's VM must not stream the thick leg across
  the hotspot; and because sessions and transcripts already replicate across the mesh
  (transcript mirrors, the transfer engine), the *session* can move instead — to the member
  with the best path to the serving member, ideally the serving member itself, where the
  whole apparatus of this section degenerates to the local tiers (the mount is plain
  virtiofs, no mesh file service, no frames on the wire) and the user keeps steering over
  the thin link. Mechanics: peers gossip a measured **peer-RTT path signal** on the presence
  card (additive, beside the environment profile), which gives `MeshDispatchScorer` a
  **co-location term**; a Hydrangea-managed session with an active or pending lease is pulled
  toward the serving member by the ordinary between-turn sweep — every HYDRANGEA_QUEUE §3
  gate applies, so never mid-turn: a mid-turn `envOpen` takes the best path available and the
  next turn boundary fixes placement. A **Here** session is not auto-moved by default ("Here"
  is an explicit run-target choice); the UI offers the move — "this environment lives on Desk
  Mac; run the session there?" — which is just the existing Move-to-Mac flow. A Settings
  toggle (Settings ▸ Hydrangea ▸ "Move 'Here' sessions for a clear win",
  `nucleic.hydrangea.hereAutoMove`, default off) lets the sweep move Here sessions too — but
  only on a *clear purpose*, not the ordinary load margin: an active or pending lease whose
  co-location gain crosses the path-quality threshold (e.g. cutting virtualization/container
  latency by landing beside the serving member), under every §3 gate, with the move surfaced
  in the transcript so the user always knows where the session went. Projects that
  always need a class can carry an environment-class hint (additive) so dispatch places on
  or near a serving member from turn one instead of learning it at the first lease.
- **Leases, not sessions.** Leasing itself transfers nothing — opening an environment never
  changes who owns the session (if co-location moves it, that is the queue's between-turn
  transfer doing its ordinary job, not the lease) — no Hydrangea-queue invariant applies,
  and the *issuing* device is a legitimate serving target (your desk Mac serving a macOS VM to
  a cloud runner's session is the point). The borrowing host holds an `EnvironmentLease
  {leaseID, class, arch, epoch, idleTimeout}`, renewed by use; the serving member reaps stale
  leases exactly the way the pool reaps runners (fencing epoch, idle timeout, never evicting
  live work), so a dead borrower can never pin a VM slot.
- **Caps and consent stay with the owner of the metal.** Remote leases count against the same
  local caps as local work (`nucleic.macvm.maxConcurrent`, container caps); serving is opt-in
  per member and per class (Settings ▸ Hydrangea ▸ "Serve environments to the mesh").
  Approval semantics are unchanged: an environment tool call surfaces on the *owning*
  session's approval pipeline (first-responder-wins) before anything reaches the serving
  member.
- **The workspace is a live mount over the mesh, not a copy.** A local VM sees the worktree
  over virtiofs; a remote environment gets the same semantics, so host-side edits are visible
  in the guest mid-lease and guest writes land in the real worktree as they happen — no
  seed/sync-back divergence, no stale snapshot. The lease carries a **mesh file service** in
  the intelligence-delegation direction (the serving member asks, the owner answers):
  `HostMsg.envFsRequest` from the serving member, answered by `ClientMsg.envFsReply`, gated on
  a `WireClientCapabilities.canServeWorkspace` the borrowing host advertised at hello —
  streamed over the same E2EE channel as everything else. The serving member bridges it into
  the guest as an ordinary filesystem: FUSE on the member → the existing virtiofs share into a
  VM, a bind mount for a container — the guest never knows the files live elsewhere.
  Consistency is close-to-open (NFS-style): read caching keyed on the owner's change signal,
  write-through on close, with the practical single-writer discipline the session already has
  (one agent turn drives the guest; the owner's host is read-mostly during a lease).

Honesty notes: a macOS guest can only ever be served by Apple silicon (Virtualization.framework
plus Apple's license terms) — the mesh routes around that constraint, it does not dissolve it.
Windows guests are licensing-bound too (activation is tied to the serving machine; the member's
own license covers its own guests, not a floating pool). On the `android` class: Microsoft
**ended WSA support in March 2025**, so the class must not be *designed around* WSA — treat it
as one engine on members where it survives; the durable mapping is the standard Android
Emulator (WHPX-, Hypervisor.framework-, or KVM-accelerated), which any desktop-class member
can advertise.
A leased environment runs on someone's real machine: the trust tier is the same as dispatching
a session to that member (§10 — a trusted endpoint, never "E2EE execution"). Interactive
computer-use over the relay will be latency-bound, and the live mount doubles the stakes —
every cold read is a mesh round trip, so a build that stats thousands of files feels the path
it runs over. The first-line mitigation is **co-location** (move the agent to the environment
and stream only the thin steering leg — the bullet above); the profile's LAN/tailnet
preference is second, and the FUSE bridge's cache is the knob that makes the residual remote
reads tolerable. The mount is also the one piece
here that is genuinely *new* machinery (a mesh file protocol + a FUSE bridge), not a reuse —
it is the long pole of item 9 and should be built and load-tested first.

## 5. Intelligence: replacing Apple Foundation Models in the cloud — **implemented (item 6)**

`IntelligenceProviding` (12 methods — summaries, naming, turn classification, triage, bash
map/reduce, trunk-summary folds, host-exec reason audits) is the seam; AFMs are app-side only.
The runner offers **the user's choice** of replacement (`nucleic.runner.intelligenceMode`,
env-overridable via `NUCLEIC_RUNNER_INTELLIGENCE_MODE`; default `mesh`):

1. **`agent`** — `DelegatedIntelligenceProvider.agent(...)` (the doc's
   `AgentIntelligenceProvider`) backed by one of the user's authenticated agents (the
   credential mesh already puts Claude credentials on the runner): a one-shot `claude -p
   --model <SKU> --output-format text` per call (default SKU `haiku`, override
   `NUCLEIC_RUNNER_INTELLIGENCE_MODEL`), serialized through a private `AFMRequestQueue`,
   SIGKILLed at the tier's deadline, over the same strict templates and guardrails as mesh
   mode (`AgentCLIIntelligenceBackend` in `Sources/NucleicCore/DelegatedIntelligence.swift`).
2. **`mesh`** — the **mesh-wide AFM queue** (`MeshIntelligenceQueue`,
   `Sources/NucleicCore/Sync/MeshIntelligence.swift`): the host submits jobs; every connected
   device that advertised `WireClientCapabilities.canProvideIntelligence` (+ its
   `intelligenceProfile {deviceClass, chip}`) is a registered worker, and jobs run **in
   parallel across devices** (one in flight per worker — the device-side AFM queue is serial
   anyway). Scheduling:
   - **Priority tiers ride the wire** (`WireIntelligenceRequest.priority`:
     `interactive` > `bashSummary` > `completion` > `background`, mirroring
     `AFMRequestQueue.Priority`). Jobs dispatch highest-tier-first, and the tier also sets the
     executor's slot on its local AFM queue and the submit deadline (20/30/45/90 s).
   - **Device-class restriction**: the two top tiers need desktop-class tok/s, so
     `IntelligencePriority.allowsMobileExecution` keeps them off iPhones/iPads —
     `completion`/`background` may run there.
   - **Apple-Silicon power bias**: each job takes the most powerful *idle* eligible worker by
     `AppleSiliconChip.rank` (every M > every A; within M the tier dominates — Ultra > Max >
     Pro > base, LLM decoding being bandwidth-bound — generation breaking ties), so the
     hottest work always lands on the strongest chip currently free.
   - Deadlines, worker-disconnect re-dispatch (one retry), stale-result correlation, and a
     no-eligible-worker fast-fail all resolve nil → the caller's heuristic fallback.
   Executors render the request through the **shared templates**
   (`IntelligenceDelegate` in `Sources/NucleicProtocol/Sync/IntelligenceDelegation.swift` —
   kept in lockstep with `AppleIntelligenceProvider`'s prompts): macOS via `PeerClient` →
   `IntelligenceDelegateExecutor` → `AppleIntelligenceProvider.generateText` (the app
   advertises a `desktop` profile + `DeviceCapability.chipName` on macOS 26+); iOS via
   `PhoneIntelligenceExecutor` (FoundationModels on iOS 26, `mobile` profile + SoC name).
   Registration flows through hello → `ConnectionHandler` → `SyncHost.register` →
   `SyncHostBridge.intelligenceWorkerConnected` (connection-ID-guarded against the dedup race)
   into `AppStore.meshIntelligence`; answers route back via `receiveIntelligenceResult`.
3. **`heuristic`** — `HeuristicIntelligence`, the same model-free fallback the Mac uses with
   AI off. Always the terminal fallback of modes 1–2 (guardrails reuse
   `HeuristicSummary.echoesCommands` / `.isGrounded`; a model title still passes
   `HeuristicTitle.sanitizeModelTitle` + `looksLikeTitle`); `auditHostExecReason` stays
   fail-closed — no model path ⇒ `.notChecked`, a garbled verdict token ⇒ `.unclear`.

Delegation is capability-gated both directions: the host advertises
`WireCapabilities.canDelegateIntelligence` (set by nucleicd in mesh mode via
`AppStore.delegatesIntelligence`, so a client never sends an unsolicited result at a host that
would choke on the unknown `ClientMsg` tag), and only clients advertising
`canProvideIntelligence` are asked. Tests: `RunnerMessagesTests` (wire + chip hierarchy +
template coverage), `MeshIntelligenceQueueTests` (scheduling contracts),
`DelegatedIntelligenceTests` (encoding/parsing/guardrails/executor), and
`SyncHostTests.intelligenceWorkerRegistersAndRoundTripsAJob` (hello → registration → push →
result, end to end over the real Noise/CBOR pipe). Live E2E: boot nucleicd with
`NUCLEIC_RUNNER_INTELLIGENCE_MODE=mesh` + a seeded project and run
`nucleic-smoke '<pairing>' --expect-intelligence` — it advertises the worker capability,
serves the delegated `sessionName` job with a canned title, and PASSes when the
`sessionUpdated` comes back carrying it (verified over the production relay on Linux).

## 6. The credential mesh

Today, credentials live on the Mac (Keychain: Claude OAuth JSON, control API keys, GitHub
token; dot-dirs: `~/.codex/auth.json`, `~/.grok/config.toml`, …), get seeded into sandbox
containers per turn, and refreshed tokens are synced *back* (`syncClaudeLoginBack`,
`syncCodexLoginBack`). The runner generalizes exactly this, over the mesh's E2EE channel:

> **(2026-07-18) The phone can now *originate* a login, not just relay one** — remote agent
> sign-in ([REMOTE_AGENT_LOGIN.md](REMOTE_AGENT_LOGIN.md)): a device sends
> `ClientMsg.agentLoginBegin` at any host advertising `canBrokerAgentLogin` (Mac cockpit or
> runner), the host runs the Claude/Codex OAuth flow via its brokers' `loginRemotely`, the
> phone presents the consent page and captures the redirect on its own loopback, and the
> credential lands in the host's canonical store — from where everything below (first-landing
> mirror-back, `credentialNeeded`/provision, newest-wins) propagates it mesh-wide. This closes
> the "fresh runner, no credentialed Mac" bootstrap gap for logins; API keys from the phone
> shipped as REMOTE_AGENT_LOGIN §8 (one-shot sealed push, never stored on the phone).
>
> **(2026-07-18) The phone is now a full credential HOLDER, and any device can DELETE a
> credential mesh-wide.** iOS keeps the two mirrorable logins in an encrypted vault
> (`PhoneCredentialVault`: device-local key, SE-P-256-wrapped at rest where available — the
> honesty note below still holds), gossips a `CredentialManifest`, answers `credentialNeeded`
> for requested kinds, and lands `credentialUpdate` with the shared newest-wins comparators
> (`ClaudeCredentialFormat`/`CodexCredentialFormat` in NucleicProtocol). It records refresh
> leases but never acquires one. Deletion rides `CredentialTombstone` — `deletedAt`-monotonic
> per kind, exactly the roster-tombstone discipline — via `ClientMsg.credentialRevoke`
> (`WireCapabilities.canRevokeCredentials`), the `HostMsg.credentialRevoked` fan-out +
> post-hello table push, and a new `tombstones` field on the manifest, so a stale holder's
> gossip can never resurrect a deleted kind; a landed stone deletes the runner's 0600 file +
> env var and clears the Mac's Keychain stores, then `agentAuthStatus` rebroadcasts as the
> implicit ack.

- **The vault.** Each client device keeps a `CredentialManifest` — the mirrored set of
  credential records `{kind, payload, updatedAt, provenance}` for agents + platforms (Claude
  OAuth, Anthropic/OpenAI/xAI API keys, Codex auth.json, agent home files, GitHub token). The
  manifest is **mirrored across all mesh devices** (macOS, iOS) via the existing roster-gossip
  discipline (idempotent, `updatedAt`-monotonic per kind), so any single mesh member can serve
  a runner and any single member can run refreshes for the whole group.
- **At rest / Secure Enclave.** The vault is encrypted at rest with a device-local key. Where
  Secure Enclave exists, the vault key is wrapped by an SE-resident **P-256** key
  (`kSecAttrTokenIDSecureEnclave`); honesty note per CLOUD_RUNTIME §5: Curve25519 keys cannot
  live in the SE, so the *sealing* keypair (below) is Keychain-held, and what the SE protects
  is the at-rest wrap. Never claim more.
- **Sealed injection (device → runner).** The runner's `nucleicd` generates an ephemeral
  X25519 *credential-sealing* keypair at provisioning (inside the container; distinct from the
  Noise identity so credentials can be re-sealed across identity rotation). When it lacks or
  loses a credential (fresh boot, expiry), it pushes `HostMsg.credentialNeeded {kinds,
  sealingPublicKey}` to connected clients; a holding device replies
  `ClientMsg.credentialProvision(SealedCredentialEnvelope)` — each record sealed directly *to
  the runner's key* with `SealedCredentialBox` (ephemeral X25519 → HKDF-SHA256 →
  ChaChaPoly-AEAD, context `nucleic-sealed-credential-v1`, recipient key + kind bound as AAD).
  The relay and control plane only ever carry ciphertext — same posture as sandboxed sessions
  today, where the host seeds credential files straight into the container.
  A `credentialNeeded` is a *request*, not an authorization: the responder decides each kind
  against the **authenticated** remote device ID the transport reports, never against anything in
  the request. Agent/platform kinds are still sealed to whatever key the asker names, but
  `hydrangea-project-key-bundle` (HYDRANGEA_SHARDING §4.3) is sealed only when that authenticated
  peer is currently paired, its *local pin* is exactly `.cloud`, and the requested
  `sealingPublicKey` equals the key that peer advertised in its own `credentialManifest` — so a
  `.mac` or phone peer, an unpaired or unpinned peer, and a paired runner naming an attacker's key
  all get an envelope with no project-key record. Nothing learned yet fails closed.
  Project-key distribution has its own monotonic epoch, separate from materialization leases and
  landing admission. Revoke (live or whole-kind), leave, reset, and node-owned deletion advance it
  synchronously. Export captures the epoch, revalidates after the durability read and immediately
  before each reactive seal or proactive seal/send, and discards plus reschedules stale work.
  Export itself refuses while quarantine, the independent cleanup obligation, tombstone
  persistence, or an enclosing lifecycle transaction is pending.
  Every refusal — distribution and landing alike — is logged as a stable reason code naming the site
  that refused, plus the `#function` of each lifecycle verb currently holding the gate. A refused
  landing is transient and the producer retries, so without that line "the bundle never arrived" and
  "the bundle was refused while a lifecycle verb held the gate" are the same observation, and
  "a transaction is open" is not an attributable state. Reason codes only; nothing on these paths
  reads, formats, or approaches key material.
- **On the runner.** Records land as 0600 files/env exactly where the local sandbox seeding
  puts them (`.credentials.json`, `~/.codex/auth.json`, agent homes, `GITHUB_TOKEN`), then flow
  into session sandboxes through the existing per-turn seeding. After a project-key bundle lands,
  the runner immediately sends a fresh authenticated `CredentialManifest` whose optional
  `landedProjectKeyRevisions` maps each producer device ID to its highest durably merged revision.
  The producing Mac keeps a per-authenticated-runner `{pending, acked}` watermark: a successful
  transport push records `pending(revision)`, but only that runner's manifest entry for this Mac's
  producer device ID can advance `acked`. Every reconnect clears pending and re-pushes unless the
  exact producer revision is acknowledged; the aggregate bundle timestamp never counts as an ack.
  With no pending delivery, a cold manifest can reconstruct a watermark only inside the contiguous
  revision range this Mac has actually produced. A value ahead of the current local producer
  revision is ignored and diagnosed, so a paired runner cannot report `UInt64.max` once and suppress
  every future push. A pending delivery retains the stronger proof: an acknowledgement at or beyond
  that pending revision satisfies only the revision actually sent, while an older report leaves the
  newer bundle needing another push.
  The existing managed-credential coalescer retries pending delivery or security work with
  exponential backoff from two seconds, capped at 30 seconds.
  Project-key aggregate bytes are not a general vault read API: the vault exposes one internal
  generation-recovery closure, installed only at the custody binding boundary. Custody remains the
  sole authority that applies startup latching and durable suppression before returning a key.
- **Project-key quarantine and purge.** A tombstone landing durably suppresses every covered slot
  before the runner aggregate merge is allowed to write the tombstone. The vault first runs the
  store's complete-candidate preflight; a validation or conflict failure suppresses nothing. Only
  the exact slots in a successful preflight plan are suppressed, and its aggregate-state digest is
  required at commit. A changed digest causes a bounded three-attempt re-preflight; suppression is
  reconciled monotonically to the newest plan, and older-plan-only suppression remains explicit
  unresolved security work rather than being silently undone. Revoked generations are also
  suppressed in memory before the
  suppression list is persisted and read back. A failed suppression write records the affected
  slots in a slot-bearing `suppression-unverified` marker in the independent custody-control
  location; a failed whole-store purge writes and reads back `purge-pending` there before the
  failure may be treated as quarantined. Either verified marker makes every project-key read fail
  closed, keeps the runner clone-only, and removes every decryptable pair from presence.

  Every AppStore production custody and the standalone `.live` seam are constructed with
  `startLatched: true`, and that is now also the *default* for `HydrangeaKeyCustody.init` and
  `HydrangeaService.init` and the `HydrangeaDurabilityEscrowSeam` memberwise initializer: a caller
  gets a latched authority unless it opts out by name. The only
  unlatched construction paths are the explicitly named
  `HydrangeaKeyCustody.unsafeUnlatchedForTesting(...)` and
  `HydrangeaService.unsafeUnlatchedForTesting(...)` statics, which exist for fixtures that must
  observe pre-latch behaviour; no production site uses them. `.none` remains unlatched only because
  it constructs no custody at all, and standalone
  recover-only construction without reconstruction authority fails. Before producer callbacks,
  dispatch ticks, transport-driven project-key work, direct custody reads, or admission can use a
  key, the app first runs the explicit suppression retry—which revalidates directory identity and
  the complete control authority—and then unions slots
  from the suppression marker with revoked identities reconstructed from durable state and writes
  that suppression back. Runners use the recipient aggregate. Macs ordinarily use
  `revokedKeyGenerations()` from the producer inventory: that inventory retains revocation as the
  authority for future exports while custody suppression independently prevents local reads. An
  absent aggregate/inventory is genuinely empty; malformed or unreadable state and an undecodable
  marker are errors, not empty sets. Only a verified reconstruction/suppression pass releases the
  custody latch; on any failure direct reads, capability, and pair advertisement stay closed, the
  error is surfaced, and the coalesced security retry repeats the full pass.

  Before landing, leave, reset, whole-kind revocation, or node-owned project-key deletion performs
  its first suspension, it synchronously closes the live admission gate and invalidates every
  materialization lease. Empty presence is published, the leases receive a bounded drain, and only
  then may key material be purged. Each acquisition-journal phase boundary checks its lease; a
  closed lease returns the protocol's transient refusal so the origin can retry another host.
  This close/publish/drain boundary, active-slot capture and suppression, and verified custody
  purge are unconditional on Macs and runners alike; only deletion of the runner-only vault
  aggregate is conditional on a runner vault existing. A distinct landing epoch is captured at
  authenticated entry and checked again immediately before merge and at the post-merge boundary;
  the shared predicate also refuses while quarantine, v49 cleanup, or tombstone persistence is
  pending. Stale work and work entering after the last lifecycle owner releases but before those
  durable obligations clear are refused with the protocol transient prefix and never merge.

  Landing also honours the whole-kind tombstones the authenticated verb is already holding. Both
  entry points — the provision arm and the pushed-update arm — thread their tombstone list into
  `landProjectKeyBundle`, which applies the same `deletedAt`-monotonic freshness rejection as
  generic vault landing **before** the sealed box is opened. A bundle covered by a durable
  whole-kind tombstone is therefore never decrypted, so a generation this runner has never censused
  cannot re-enter the aggregate by replay after the material was purged. Tombstone absorption reads
  the runner aggregate's durable revision alongside the provider's, and the node delegate's revision
  stamps include it, so absorption can never mint a stone older than material the aggregate holds.

  The shared whole-store purge helper is itself a lifecycle transaction. Closing the materialization
  gate was not sufficient: landing admission consults the owner set and the landing epoch, not that
  flag, so a push or a queued provision could land a fresh slot between the census/suppression and
  the cleanup-obligation clear — including on the coalesced retry path, which runs with default
  reopening while the node is still connected. The helper now acquires its own owner before its
  first suspension and advances both epochs; that owner is always distinct from an enclosing
  transaction's, so a nested purge cannot reopen the enclosing verb's gate, and the reopen decision
  is taken only once the complete owner set is empty.

  Reset advances both epochs and re-arms the installed custody latch as its first suspension, then
  stops and invalidates the node and sync-host credential channels before purge. Only after purge
  does it mutate identity, reconstruct under the fresh identity, release the latch/gate, and start.
  Leave likewise advances both epochs, purges, and only then retires membership, while its owner
  fences the still-live credential channels. An authenticated push arriving after either purge
  began is therefore stale and cannot repopulate the old aggregate into the new authority.

  A live producer revoke uses the same boundary: close and drain first, then call
  `HydrangeaService.purgeProjectKeys(projectUUID:throughGeneration:)` to suppress and durably
  unlink the old local generation before committing and announcing the producer-inventory revoke.
  That entry point is legal only after every protected shard has been re-keyed to the successor
  generation. Admission reopens only when the call returns; failure leaves the gate closed and the
  retry/error visible. Exactly one revoke attempt per project is in flight at a time: the obligation
  is recorded before the first suspension and the coalesced worker sweeps the same map, so a sweep
  that found a parked revoke used to start a second attempt whose lifecycle transaction outlived the
  call the caller awaited — leaving distribution closed, and every later seal refused, after the
  revoke had been observed to finish. The sweep now skips a project already in flight; the
  obligation stays recorded and the owning attempt either clears it or rearms the sweep.

  A failed purge permits leave or reset to proceed only after the independent v49 cleanup
  obligation in the boot-volume metadata store has been written and separately read back. If live
  custody is reachable, `quarantineAllProjectKeys()` also attempts to durably verify
  `purge-pending`, and any failure remains visible for diagnosis and retry; the independently
  verified v49 row alone is the restart-safe transition authority. The transition may continue,
  but admission remains closed and startup keeps retrying the purge. If the v49 write or read-back fails, the
  lifecycle transition aborts before identity or pairing mutation. The bounded lease-drain timeout
  follows the same rule and carries any obligation failure out in its error rather than swallowing
  it.

  A missing durability runtime never proves the disk empty. For the **default** Hydrangea root
  under Application Support, no absence or filesystem-UUID proof is needed. The purge creates or
  opens the startup-latched runtime-independent custody and disk-backed producer inventory (an
  absent `keys/` or `control/` directory is harmless), unions `heldKeySlots()`,
  `heldKeyGenerations()`, suppressed and unresolved slots, suppresses that union durably, and runs
  verified `purgeAllKeys()` before clearing v49. A fresh Linux runner therefore takes a real
  verified purge even when `/dev/disk/by-uuid` is unavailable. Failure to create or read the
  default root's parent, or to enumerate and write its parent/root, is `.unprobeable`.

  An **effectively overridden** root may be removable or bind-mounted and keeps an instance-owned
  launch proof. Preflight canonicalizes only the trusted Application Support data root, then
  appends the entire computed-default suffix lexically. The symlink-followed Hydrangea root is
  compared with that lexical default, so a redirect at the root or any parent below the trusted
  boundary is an override even without a settings entry; the returned `ResolvedStorageLocations`
  also fixes the Hydrangea root at that canonical target for the process lifetime. The resolver canonicalizes the nearest existing ancestor, reattaches every missing
  component as a directory, and compares normalized paths so creation of the leaf cannot change
  authority through a trailing slash. Darwin uses the filesystem's canonical spelling and folds
  case only when that volume reports case-insensitive names; Linux comparisons remain exact.
  Darwin records `st_dev` plus
  `URLResourceKey.volumeUUIDStringKey`. Linux records `st_dev`, the filesystem UUID resolved from
  `/dev/disk/by-uuid`, and the owning `/proc/self/mountinfo` entry's zero-based `fields[3]` (`root`)
  and `fields[4]` (mount point), the one-based fourth and fifth fields. A disappeared bind mount that exposes its underlying empty directory therefore
  has different provenance. Any unavailable or changed component, missing root, vanished symlink
  target, or absent instance-owned proof is `.unprobeable`. When every field and the canonical root
  match and the root exists, the purge opens disk-backed custody/inventory and performs the same
  full census, suppression and verified purge as the default path; emptiness alone never clears
  v49.

  On an unprobeable override, a verified v49 obligation lets leave/reset continue while the
  surfaced error explains that cleanup remains pending. Startup reads that obligation before an
  absent-runtime shortcut, keeps custody latched and admission closed, and retries. When the volume
  returns, material is censused, suppressed and destroyed before v49 clears and the latch opens. A
  runner aggregate without custody remains a broken pairing once this obligation retry has had its
  chance. Accepted residual for slice 6: a bit-identical block-level clone substituted at the same
  mount path with recycled `st_dev`, filesystem UUID and mount provenance can pass this proof; the
  clone's copy is still destroyed, while physical device identity (`/dev/disk/by-id` / IORegistry
  media UUID) is needed to bind a later-returning original.

  Both default and effectively overridden roots are additionally bound to an incarnation UUID in
  the owner-only, directory-durable `control/store-authority` file, encoded exactly as
  `hydrangea-store-authority-v1:<lowercase UUID>\n`. Preflight creates or reads the file with
  `SecretFile`. GRDB migration v51 supersedes v50's global mirror with strict, root-keyed
  `(canonical root, authority UUID, epoch, active|retired)` bindings and read-back verification.
  A Hydrangea-root relocation first retires the source binding, installs a freshly generated
  destination authority file and active binding, and only then publishes the destination in
  `storage-locations.json`; copying explicitly excludes the source authority file. Any authority
  transition failure leaves the old root active and the destination inert. Source deletion remains
  best-effort, but a surviving source stays retired. Selecting a retired or unknown root through
  recovery is therefore cleanup-only: startup keeps custody and admission latched until a verified
  census, suppression, and purge reactivates the root with a new epoch. A same-volume rename-aside
  plus empty replacement is likewise `.unprobeable`. A bit-identical block clone still copies the
  UUID and remains the accepted physical-device-identity residual.

  The coalesced retry handles v49 through the runtime-independent verified purge before asking for
  live custody, then reacquires custody for per-slot work. Returned storage can therefore be purged
  and its obligation cleared even when no durability runtime has been installed yet.
  The purge also reacquires live custody after its awaited root probe and constructs fallback
  custody only if no runtime appeared during that suspension. A custody instance joining a
  coordinator whose startup latch was already released does not re-latch it; only the explicit
  `rearmStartupLatch()` transition may do that. A coordinator that has never released remains
  latched as before.

  Leaving the mesh does not stop the node. The lifecycle owner leave holds across its whole body,
  plus the second one the purge holds while it advances both epochs, already refuse every
  authenticated landing at admission and every in-flight seal on the distribution epoch — without
  depending on transport state, so a provision already queued behind the connection is refused too
  rather than delivered after a restart. Leave therefore runs on one uninterrupted node generation:
  drain, verified purge, tombstone through the live host, retire the projection, remove mirrors and
  casts, reconcile the roster on the generation that held it, release. Reset still stops and
  restarts the node, because a fresh identity has to be minted with it down.
  Whole-kind revocation is different: its authenticated tombstone is always attempted in the
  durable revocation ledger even when cleanup fails. A separate singleton
  `projectKeyMaterialCleanupPending` obligation in the session metadata database is written ahead
  of the two-store purge, is reconstructed at startup independently of custody's control directory,
  and is cleared only after directory-durable custody unlink plus the runner aggregate unlink when
  that store exists. Its v49 table is a strict singleton: a missing, duplicate, malformed, or
  unconfirmed row is an error that keeps the startup latch and admission closed; setting the
  obligation uses an upsert followed by read-back. Thus marker failure
  cannot make a restart forget the cleanup. The in-memory gate remains closed, the surfaced error
  directs the operator to the runner key-store disk and permissions, and a coalesced purge retry
  remains armed. Captured slots are also recorded in monotonic custody suppression before the
  ledger write, so a failed ledger commit cannot briefly re-enable materialization or let a restored
  old aggregate re-arm a purged key. The generic vault `remove` API refuses the project-key kind;
  callers must use the verified aggregate purge as part of the two-store lifecycle operation.
  Whole-store cleanup on a Mac also calls the producer inventory's identity-only
  `heldKeyGenerations()` census, which includes active, retained, and revoked generations. That
  union is durably suppressed before `purgeAllKeys()` and before v49 is cleared, so a generation
  present only in Keychain plus producer inventory cannot be recovered after deletion. Startup
  under a durable whole-kind tombstone repeats the all-generation inventory census rather than
  reconstructing revoked generations alone.
  Project-key writers accept `SecretFile.write(_:to:) throws -> SecretFile.CommitState` only when
  it returns `.committed`; its `.notCommitted`, `.committedButNotDurable`, and `.notOwnerOnly`
  errors remain failures. In particular, a committed-but-not-durable rename must not trigger
  deletion of the installed destination.
- **Custody hardening (shipped).** Full statement in
  [HYDRANGEA_MATERIALIZATION.md §5](HYDRANGEA_MATERIALIZATION.md#5-project-key-custody-and-distribution);
  on a runner it means five concrete things.
  **Descriptor-bound custody IO** — a key read is `openat(dirfd, name, O_RDONLY | O_CLOEXEC |
  O_NOFOLLOW)` (`ENOENT` ⇒ nil), `fstat` on the opened descriptor requiring `S_IFREG`,
  `st_uid == geteuid()` and `mode & 0o7177 == 0`, an `fstatat(..., AT_SYMLINK_NOFOLLOW)` comparing
  **both `st_dev` and `st_ino`**, an exact-length read, and a directory-identity revalidation
  before *and* after; writes are `openat(..., O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
  0o600)`. A failed read is a typed `HydrangeaKeyReadDiagnostic` — `startupLatched`,
  `suppressionUnreadable`, `directoryIdentityChanged`, `directoryLockUnavailable`, `unsafeKeyFile`,
  `malformedKeyFile`, `recoveryFailed`, `persistenceFailed` — logged as
  `hydrangea: project-key-read-failed project=… generation=… reason=…`.
  **Process locks and the fallback diagnostic** — custody takes `registryLock` →
  `Coordinator.lock` → keys-directory flock, each bundle store takes its static process lock
  **before** the directory flock (shared for reads, exclusive for mutations), and a platform that
  cannot provide the lock logs `unsupportedSingleDaemonFallback(canonicalDirectory:errno:)` exactly
  **once per canonical directory** and proceeds single-daemon. The directory itself must `fstat` as
  a directory owned by this euid at mode exactly `0o700`.
  **v52 tombstone recovery** — the pending-tombstone intent is written and read back *before* any
  lease drain (on persist failure **no key material is purged**), survives the physical purge and
  the ledger commit, and is cleared only once the ledger tombstone is read back and covers it.
  A daemon that dies anywhere in that window comes back with materialization closed and replays.
  **Physical root proof** — a purge of an *overridden* Hydrangea root is bound to real media via
  `StorageVolumeIdentity.physicalDeviceID` (`linux-by-id:` resolved through `/proc/self/mountinfo`
  → `/dev/disk/by-uuid` → `/dev/disk/by-id`, exact partition match, priority `wwn-` >
  `nvme-eui.` > `ata-` > `scsi-` > lexical) and fails closed when that identity is unavailable;
  the **default** Application Support root needs no such proof and still purges on a container
  without `/dev/disk/by-uuid`.
  **Process-group teardown** — every git child is spawned into its own process group
  (`posix_spawnattr_setpgroup`), and a timeout or cancellation sends SIGTERM to the group, waits
  3 s, then SIGKILL, so no grandchild survives a refused capture or a half-staged clone on a
  long-lived daemon.
- **Receiver clone URLs.** Published URLs are credential-free and network-only; the runner clones
  the **receiver** form from `ProjectDescriptor.receiverCloneURL(_:)`, which defaults a userless
  scp remote to `git@` and returns `nil` for anything refused (leading `-`, whitespace/control
  characters, a scheme-position case-insensitive `ext::`, a bare local path). Bracketed IPv6
  authorities are accepted like any other host.
- **Refresh, one member for the group.** OAuth refresh rotates refresh tokens, so concurrent
  refreshers revoke each other (the exact race `codexControlAuthMode == .apiKey` exists to
  dodge). The mesh elects **one refresher per credential kind** via a
  `CredentialRefreshLease {kind, holderDeviceID, expiresAt}` — gossiped like roster state,
  preferring a Mac (Keychain, usually awake), falling back to the runner itself. The lease
  holder refreshes; the rotated record propagates as a manifest update
  (`HostMsg.credentialUpdate` to devices, sealed per-device; ordinary mirror gossip between
  devices); everyone else only ever *reads*. A stale lease (holder offline past `expiresAt`)
  is simply re-acquired — monotonic `updatedAt` makes late writes harmless.

## 7. Runner fleet + Settings

The scaling unit is a whole **runner** — a full `nucleicd` host with its own mesh identity /
relay enrollment / pairing, appearing as its own `.cloud` peer in the roster. The pool scales the
*number* of runners; it does **not** place sessions. Which runner a chat lands on is decided on
the owning device by the existing mesh dispatcher (`runnerPresenceByHost`, least-loaded across the
peer fleet) — the same code that spreads chats across sibling Macs. There is no host-of-record and
no load balancer in the control plane.

- **The fleet registry.** `RunnerPool` DO owns `{instanceId, state, sessions, activeSessions,
  epoch, lastSeenAt, lastActiveAt, lastBusyAt}` per runner slot (`runner-<n>`). Every boot stamps a
  **monotonic fencing epoch** (a stale slot's heartbeat is 409'd — CLOUD_RUNTIME §3.3's
  zombie-writer answer). `sessions` (total) and `activeSessions` (still doing something — total
  minus the Done-and-quiet chats) are reported on each heartbeat for the status list and reaping,
  not placement.
- **Demand-driven scale-up.** `POST /v1/pool/provision` boots one more runner if the live count is
  below the cap (lowest free `runner-<n>` slot), else answers `at_capacity`. The owning device
  calls it when a mesh dispatch is parked and `liveCloudRunnerCount < maxRunners`
  (`AppStore.dispatchChatToMesh` → `provisionAndJoinRunner`, single-flighted); each newly joined
  runner publishes presence, which retries the parked dispatch. A later parked dispatch grows the
  fleet again until the cap is reached.
- **Max runners.** `Settings ▸ Hydrangea ▸ Hydrangea Cloud` has a stepper
  (`nucleic.runner.maxRunners`, default 4, clamp 1…16 — mirroring `nucleic.macvm.maxConcurrent`'s
  pattern). The Mac pushes it to `PATCH /v1/pool/settings` with the pool credential; the DO clamps
  server-side too (`clampSettings`, the same 1…16 bounds — keep `RunnerSettings.maxRunnersRange`
  and pool.ts `MAX_RUNNERS_RANGE` in lockstep). Past the cap, new chats simply queue on the mesh
  until a runner frees up — never a failed dispatch.
- **Scale-to-zero.** The DO alarm reaps runners uniformly: idle (zero sessions past
  `idleTimeoutSeconds` — parity with `ContainerManager`'s idle timers), all-done (still holds
  sessions but every one is Done and quiet — `activeSessions` reached 0 — for longer than
  `DONE_SLEEP_MS` = 300 s, so a container isn't torn down the instant an agent returns and the user
  can still follow up; a Done session holding a queued follow-up counts as active and blocks this),
  dead (silent past the staleness window, with a longer `BOOT_GRACE_MS` while a runner is still
  cold-pulling its image), or over a lowered cap (drained oldest-first, never evicting live work). Scale-*up* from zero is
  device-driven only: a parked dispatch calls `provision` and the device completes the mesh join
  (adopting any ready-but-unjoined runner first). The relay-presence wake hook is a no-op beyond
  confirming a live slot — it **declines** to reboot a dead one (`identityRotated`), because
  per-boot identity rotation means a reboot could never serve the room the device was dialing
  (see the 2026-07-19 note); devices likewise revoke disconnected `.cloud` tombstones after a
  5-minute grace so dead rooms stop being dialed at all.

## 8. Control plane (`cloud/nucleic-runner`)

Follows `nucleic-edge` conventions exactly (strict TS, node:test, hash-only KV storage,
constant-time compares, HMAC `payload.signature` tokens).

- **Auth.** Two-tier, mirroring `relayToken`: a **pool credential** (`poolId.poolSecret`,
  minted at pool creation, hash-only in KV) and short-lived **instance tokens** the DO mints
  for container↔pool calls. Pool creation requires X25519 PoP of the *provisioning device's*
  static key (context `nucleic-runner-enroll-v1:` — same algorithm as `relayEnroll`, different
  context string so proofs can't be replayed across services); the pool credential is then
  shared to other mesh devices over the E2EE mesh channel, like relay memberships are today.
- **Routes.**
  - `POST /v1/runner/enroll/challenge` / `POST /v1/runner/enroll` — PoP → `{poolId, poolSecret}`
  - `GET /v1/pool/status` · `PATCH /v1/pool/settings` (pool credential) — Settings surface
  - `POST /v1/pool/provision` (boot one more runner if under `maxRunners`) / `POST /v1/pool/wake`
    (reboot a specific slept runner slot) / `POST /v1/pool/stop` — runner fleet lifecycle
  - `GET /v1/pool/pairing?instance=runner-<n>` (pool credential) — proxy a runner's one-shot
    pairing payload from its nucleicd loopback control port
  - `POST /v1/pool/heartbeat` (instance token) — per-runner liveness + session counts + roomId
    (registers the room→pool→instance mapping the wake hook resolves)
- **Bindings.** `NUCLEIC_RUNNER_POOLS` DO namespace (`RunnerPool`), `NUCLEIC_RUNNER_CONTAINERS`
  DO namespace (`RunnerContainer`, wrapping the Containers runtime; image
  `containers/nucleic-runner`), KV `NUCLEIC_RUNNER_TOKENS` (provisioned), secrets
  `RUNNER_TOKEN_SECRET` / `RUNNER_ADMIN_SECRET` (set via `wrangler secret put` before the first
  deploy). Domain: `runner.nucleic.blakeslee.xyz`.
- **Self-hosting.** The Worker surface is deliberately plain HTTP + one DO; a self-host bundle
  is the same `nucleicd` image plus a small compose file where the "pool" is a local supervisor
  speaking the same routes (docker/podman). Nothing in `nucleicd` knows it's on Cloudflare.

## 9. `nucleicd`

The headless host daemon. It **runs on macOS and on Linux**: macOS for the spare-Mac self-host
rung, Linux for the runner container. The CLOUD_RUNTIME Phase-2 port is done — the seams landed
exactly where §3.1 predicted: CryptoKit→swift-crypto behind `canImport(CryptoKit)` (interop
pinned by the protocol suite passing on Linux), Keychain→0600-file `LinuxSecretStore`, the
approval server's TCP leg on BSD sockets (mirroring its AF_UNIX path), the relay WebSocket on
SwiftNIO (corelibs' URLSession WS rides libcurl's experimental WS, absent from distro builds),
`os.Logger`→a stderr shim, Apple containerization/Virtualization excluded with stub actors
(`LinuxSupport.swift`) so the shared object graph compiles unchanged. Design rules:

- **Relay-first, LAN-optional.** The runner listens on the relay (`RelayListener`) always; LAN
  and tailnet only when configured (a self-hosted Mac mini on your LAN wants both).
- **Config via env** (`NUCLEIC_RUNNER_*`): control-plane URL + instance token, relay URL,
  data dir, transports, display name. No interactive setup; `nucleicd --print-pairing` emits
  the pairing payload for the provisioning channel. `NUCLEIC_RUNNER_PROJECTS` (comma/
  whitespace-separated git URLs) clones + registers projects at boot — idempotent by
  normalized origin remote, and a failed seed logs and moves on rather than blocking boot.
- **Same single-writer runtime.** It drives the same `AppStore`-rooted object graph headlessly
  (the CLOUD_RUNTIME "no TS twin / no fork" commitment) — identical semantics local and cloud.
- **Project materialization is permanently on here (shipped; hardening complete).** A Linux
  runner acquires a project from the mesh on the same terms as a Mac: the temporary
  staged-rollout build gate was deleted from both trees, and eligibility
  is the single as-built predicate `AppStore.canMaterializeProjectsHere` — `#if os(macOS) ||
  os(Linux)` plus live runtime conjuncts (Hydrangea enabled, a usable store, a decryptable
  project key for the requested generation). `NUCLEIC_RUNNER_PROJECTS` cloning stays as the
  last-resort rung: the scorer prefers an exact applied holder, then an exact-key materializer,
  then a sanitized-URL cloner. Windows compiles the predicate to `false`
  (`HydrangeaWindowsProjectKeyCustody`). Normative reference:
  [docs/HYDRANGEA_MATERIALIZATION.md](HYDRANGEA_MATERIALIZATION.md).

## 10. Risks / honesty notes

- **Trust tier.** A runner container holds plaintext code, transcripts, and injected
  credentials while running — it is a *trusted endpoint like your Mac* on operated
  infrastructure, **never** "E2EE execution." Publish the CLOUD_RUNTIME §5 three-tier table
  wherever runner marketing appears; the credential mesh's sealed injection means Nucleic's
  edge code never sees plaintext credentials, which is the honest, strong claim.
- **Linux port has landed its go/no-go** (CLOUD_RUNTIME §11.1's tail risk is now bounded): the
  protocol vectors pass on Linux and a booted Linux `nucleicd` enrolls + listens on the deployed
  relay. Remaining Linux follow-ups are operational, not existential: run the *NucleicCore* test
  suite on Linux (only the protocol suite runs there today), verify a full agent turn in-container
  (`claude` on the BSD-socket approval server), image push + weekly rebuild CI, and the
  checkpoint/restore choreography (CLOUD_RUNTIME §3.5).
- **Anthropic ToS flux** on BYO subscription tokens: unchanged mitigation — API-key/Console
  fallback first-class (`controlAuthMode == .apiKey` already exists end-to-end).
- **SE overclaim hazard:** the SE wraps the vault at rest; sealing keys are Curve25519 in the
  Keychain. Copy must not blur this (see §6).
- **Project materialization: slice-6 hardening is complete, and what is left is named, not
  "almost done."** Shipped and closed: descriptor-bound custody IO (`openat` `O_NOFOLLOW`,
  `fstat` regular-file/euid/`mode & 0o7177 == 0`, same-`st_dev`/`st_ino` `fstatat`, exact-length
  reads, pre/post directory revalidation), `HydrangeaAdvisoryDirectoryLock` with its documented
  lock orders and the once-per-directory `unsupportedSingleDaemonFallback` diagnostic, the eight
  `HydrangeaKeyReadDiagnostic` reasons, the v52 tombstone-retry intent state machine,
  `StorageVolumeIdentity.physicalDeviceID` root proof, and GitRunner process-group teardown.
  Explicitly **not** shipped, each tracked as its own follow-up rather than as pending polish on
  this one: `HydrangeaProjectKeyRotationTransaction` (atomic cross-store rotation),
  `HydrangeaProjectKeyGenerationRetirement` (generations are retained, never collected),
  `HydrangeaWindowsProjectKeyCustody` (Windows materializes nothing),
  `HydrangeaTransferMaterializationIntegration` (rebalance/transfer stays holder-only), and
  `HydrangeaMaterializationProgressWire` (no progress `HostMsg` was added — a materializing
  acquisition is silent until it registers or fails). Copy must not imply a runner "syncs
  projects live"; it acquires one, once, at dispatch time.

## 11. Handoff — field notes for the next agent

Everything below was learned the hard way in the implementation passes; read it before
touching this subsystem.

### 11.1 How to build & verify each piece

| What | Where it runs | Command |
|---|---|---|
| Control-plane worker | any Linux/macOS with node | `make runner-test` · `make runner-build` (typecheck + wrangler dry-run) · `make runner-deploy` |
| Darwin Swift | macOS host | `swift build --target NucleicApp` / `--target nucleicd`; `swift test --filter NucleicProtocolTests` (+ `SyncHostTests`, `WireMessageTests`, `PeerClientTests`, `SessionTransferTests`) |
| iOS | macOS host, **xcodebuild only** | `xcodebuild -project ios/NucleicRemote/NucleicRemote.xcodeproj -scheme NucleicRemote -destination 'generic/platform=iOS' build` — `swift build` never compiles this target, and protocol changes have silently broken it before (MESH_TRANSFER's own warning; it bit again here) |
| Linux (glibc, native arch) | `swift:6.3-bookworm` container, repo mounted | `apt-get install -y unzip libsqlite3-dev` (unzip: SwiftPM validates the Sparkle **binary artifact** at resolution even on Linux!), then `swift build --scratch-path /build --product nucleicd` and `swift test --scratch-path /build --filter NucleicProtocolTests` — **always use a container-local `--scratch-path`**, never the shared worktree's `.build` (it would poison the macOS build) |
| Linux amd64 static (the Cloudflare artifact) | same container, any arch | `scripts/build-nucleicd-linux.sh` (installs the Static Linux SDK 0.1.0 for Swift 6.3.3 with pinned checksum, compiles the SQLite amalgamation into its sysroot for GRDB, `swift build --swift-sdk x86_64-swift-linux-musl -c release`) |
| Boot smoke test | any of the above | `NUCLEIC_RUNNER_DATA_DIR=/tmp/rd NUCLEIC_RUNNER_NAME=Test timeout --signal=TERM 25 <nucleicd> --print-pairing` → expect `listening on: relay`, a `nucleic://pair?d=…` line on stdout, `shutting down`. On a non-native arch: prefix `qemu-x86_64-static` (static binaries need no binfmt setup). Note: this enrolls a throwaway room on the **production** relay — harmless (hash-derived roomIds can't squat; credentials age out) |
| **Agent-turn smoke test** (`nucleic-smoke`) | Linux box/container with `claude` + credentials (`~/.claude/.credentials.json`) | Boot nucleicd with a seeded project and `--print-pairing` (pipe through `stdbuf -oL` when redirecting — the pairing line is otherwise stuck in stdio buffering), then `nucleic-smoke '<pairing-code>' --prompt '…' --model haiku --timeout 200` → pairs over the relay, starts a chat in the first project, streams events, answers approvals, exits 0 on turn completion. Gotchas: the pairing secret is **one-time** (restart nucleicd for a fresh code per run); make sure exactly ONE nucleicd is up — N daemons supersede each other's relay room socket and the room silently swallows client frames (and slim images lack `pkill`: kill by `/proc/*/comm` scan); a prompt needs a **destructive** call (e.g. `rm`) to surface an approval, because Control projects run auto |

### 11.2 Port gotchas (why the code looks the way it does)

- **`ClientMsg` decode THROWS on unknown tags; `HostMsg` falls back to `.unknown`.** Every new
  client→host verb must be gated on a `WireCapabilities` flag the host advertises (the
  `relayMembership` / `canFetchDiff` recipe). And every new `ClientMsg`/`SyncClient.Event`
  case breaks **four exhaustive switches**: `ConnectionHandler.messageLoop` (host),
  `SyncClient.messageLoop` (protocol), iOS `RemoteStore` (owner-routing + demo switches), and
  iOS `HostConnection` (event switch). The compiler only tells you about the iOS ones under
  xcodebuild.
- **Projection additions are not inert on iOS.** The iOS switches for `sessionList`,
  `sessionUpdated`, tree approvals, `appEvent`, `.queued`, and the new capabilities must feed or
  route through the shared projection modules. Only runner-execution/replication cases remain
  handle-as-inert. A compiling `default` branch is not acceptance: the Workers screen and
  update-required state must be exercised under xcodebuild/simulator.
- **swift-crypto ≠ CryptoKit in one visible way:** `Curve25519.*.PrivateKey` isn't `Sendable`
  on Linux — hence `DeviceIdentity`'s conditional `@unchecked Sendable` (SecureChannel.swift).
  Everything else was drop-in; the interop is *proven* by the vectors, not assumed.
- **corelibs-foundation's `URLSessionWebSocketTask` does not work on distro Linux** (it rides
  libcurl's experimental WS protocol, compiled out of Debian's libcurl). Symptom:
  `NSURLErrorDomain -1005` instantly at connect. Plain HTTPS via URLSession works fine (the
  PoP enrollment used it successfully). Hence the NIO-backed `RelayWebSocket` (`#else` leg of
  RelayTransport.swift): NIOSSL TLS → HTTP/1.1 upgrade → RFC 6455 **client** framing — client
  frames must be masked (`maskKey: .random()`), fragments reassembled, pings answered.
  `WireFraming.maxFrameSize` (16 MiB) equals NIO's decoder cap exactly; don't add headroom.
- **On Linux, `URLSession` lives in `FoundationNetworking`, `XMLParser` in `FoundationXML`** —
  every file touching them needs the `#if canImport(...)` import.
- **Three libcs, not two:** Darwin / Glibc / **Musl** (the static SDK). Gates that say
  `#if canImport(Glibc)` break under musl. Type spellings differ: `SOCK_STREAM` is `Int32`
  (Darwin), `__socket_type` (glibc — needs `.rawValue`), plain int (musl); `SHUT_RDWR` needs
  `Int32(...)`; there's no `SO_NOSIGPIPE` on Linux → `MSG_NOSIGNAL` per send
  (`writeNoSigpipe` in MCPApprovalServer.swift).
- **SwiftPM cross-platform manifest tricks that worked:** keep every package *dependency*
  declared on all platforms (identical `Package.resolved` everywhere — the Linux resolve never
  dirtied it) and condition the *products* with `.when(platforms:)`; compute the NucleicCore
  `exclude:` list per-platform for Apple-framework files; `#if os(Linux)` runs at
  manifest-evaluation time. Declare helper arrays **before** `let package` (top-level code
  executes in order). Node's strip-types runner (worker tests) rejects constructor parameter
  properties — that's why `RunnerPoolCore` declares fields explicitly.
- **The Linux stubs** (`Sources/NucleicCore/LinuxSupport.swift`) mirror the FULL externally
  referenced surfaces of `ContainerManager`/`MacVMManager` plus the value types from excluded
  files (`MacVMEntry`, `MacVMMaintenanceInfo`, `ContainerResourceSample`,
  `ContainerKillDiagnosis`, `UncheckedSendableBox`). The container **naming statics are
  duplicated** there (channel suffix, shared/control names) — flagged "keep in lockstep" in
  both files; if you touch naming in `Container/ContainerManager.swift`, touch the stub.
  Portable files that stayed compiled on Linux: `MacVMSpec/MacVMSurface/MacVMPackage`,
  `CommandInterceptor` (its only Apple import was `os`).
- **GRDB on Linux: works.** Glibc: `libsqlite3-dev`. Musl static: no sqlite in the sysroot —
  the build script compiles the amalgamation with Debian-equivalent flags
  (COLUMN_METADATA/FTS5/RTREE/SNAPSHOT/DBSTAT) and installs it into the SDK sysroot.
- **Static Linux SDK practicals:** version is per-toolchain (6.3.3 → bundle `0.1.0`; checksum
  from `https://www.swift.org/api/v1/install/releases.json`, platform `static-sdk`). The
  bundle carries BOTH arch sysroots (~2 GB unpacked) — extract selectively when disk-tight.
  `swift sdk install` of a local file needs no checksum flag; a URL does.
- **`Host.current()`, `Observation`, DispatchSource/DispatchIO, signal handling** all work on
  Linux as used. iCloud APIs (`startDownloadingUbiquitousItem`, `NSFileVersion`) don't exist —
  ProjectRelocator's iCloud passes are `#if canImport(Darwin)`-gated to no-ops.
- **AppStore runs headless** — the CLOUD_RUNTIME open question is answered: no AppKit in its
  transitive graph; `nucleicd` drives the same object graph as `NucleicApp.init` minus UI
  hooks and minus `ModelCatalog` (App-layer; a runner takes model/effort per-dispatch, and an
  empty `Welcome.modelCatalog` is the designed fallback).

### 11.2b Production lifecycle fixes (2026-07-13) — read before touching provisioning

A live investigation (throwaway pool enrolled against the deployed Worker) found the deployed
control plane, image, and secrets all working — a provisioned container booted and heartbeated
in seconds — while the *user-visible* flow was dead. Three causes, all fixed; the failure modes
are worth knowing because they were invisible from every dashboard:

- **The stale-host wedge.** `provision()` (and `wake()`, which is the same verb) answered
  `alreadyRunning` for ANY non-`stopped` host record — including one whose heartbeat was long
  stale (container crashed, evicted, or never really born; `container.start()` is
  fire-and-forget and nothing calls `monitor()`). The alarm never reaps the host slot, so one
  dead record wedged the pool forever: every Provision was a silent no-op and the presence→wake
  hook could never revive a slept container — the exact case it exists for. Now: a host record
  stale past `HEARTBEAT_STALE_MS` is treated as dead and re-booted with a bumped fencing epoch
  (zombies fence out via the 409 path); the alarm likewise reaps *sandboxes* whose heartbeat
  went stale even if their last report claimed live sessions (dead capacity otherwise held a
  `maxContainers` slot forever). Settings ▸ Hydrangea Cloud also gained a **Stop runner**
  button — the explicit reset.
- **The loopback-bind pairing failure.** `ControlEndpoint` bound `127.0.0.1:9200`, but the
  `RunnerContainer` DO's `getTcpPort(9200).fetch(…)` reaches the container over its *virtual
  network interface* — Cloudflare Containers require listening on `0.0.0.0`; a loopback
  listener is unreachable and every `GET /v1/pool/pairing` 500d, so no runner could ever hand
  out its pairing payload (= never join the mesh). Pool/container mode now binds `0.0.0.0`
  (still private: container ports are DO-proxy-only, never public); a bare self-host keeps
  loopback; `NUCLEIC_RUNNER_CONTROL_BIND` overrides.
- **Nobody completed the join.** The Settings flow pulled the one-shot pairing code exactly
  once, ~1s after provision (a race it usually lost even ignoring the bind bug), swallowed
  failures with `try?`, and only *displayed* the code. §3's design — the provisioning device
  completes XXpsk0 itself — is now implemented: provision polls `/status` until the host's
  first heartbeat, pulls the pairing payload with retries, and calls `AppStore.joinMesh(with:)`
  so the runner lands in the mesh with zero manual steps (the code stays visible as a manual
  fallback; a 410 means the one-shot was already consumed — Stop + re-provision re-arms it).

Related hardening from the same pass: `nucleicd` now **adopts the re-minted instance token**
each heartbeat returns (the pool re-mints precisely so a live container's token never lapses;
reusing the boot token forever would 401 after `INSTANCE_TTL` = 30 days) — the client became an
actor for that. CI: `runner-image.yml` now also triggers on `Sources/**` + `Package.*` (the
image's payload is the nucleicd binary; Swift-only changes used to ship a silently stale
daemon), and every successful image push **redeploys the Worker** (Cloudflare pins the image
digest at deploy — a re-pushed `:v1` only rolls out with a deploy); `runner-deploy.yml` deploys
on Worker-code changes and by hand. Worker secrets survive deploys.

*Ops note:* a pool wedged by the old bug shows a `stale` host row and inert Provision — after
this ships, either press Stop then Provision, or just Provision (stale-recovery reboots it).

### 11.3 Trip-wires for the next tasks

- **`createProject` (§0.2 item 1):** transfer import rejects unknown projects
  (`resolveTransferProject` — by UUID / root commit / normalized remote), so seeding projects
  is a prerequisite for BOTH dispatch paths, not just `startChat`.
- **Pairing proxy (§0.2 item 3d — done):** `RunnerContainer` DO proxies `GET /pairing` to
  loopback `:9200` (`NUCLEICD_CONTROL_PORT` in `cloud/nucleic-runner/src/container.ts`);
  nucleicd serves the payload there **once** (mint → serve → burn, then 410 — re-provisioning
  means a container restart), mirroring `--print-pairing`. `ControlEndpoint.swift` in the
  nucleicd target; the burn happens *before* the bytes go out, so a half-delivered payload
  counts as served rather than risking a double-armed secret.
- **Pool auth handshake:** `poolId = sha256(provisioning device's static key)` — the same
  string as that device's `HostID`/relay roomId, PoP context `nucleic-runner-enroll-v1:`
  (proofs can't replay across services). Re-enrolling rotates the pool secret.
- **Epoch fencing contract:** heartbeat 409 means "a newer boot of this slot exists" —
  nucleicd exits 75 (EX_TEMPFAIL) and the supervisor must NOT restart that epoch.
- **`swift test` on Linux builds the whole package graph** — a compile break in any target
  blocks the protocol suite; the Darwin-only test fixtures (`fake-claude`/`fake-grok`, which
  use `FileHandle.bytes`) are excluded from the Linux manifest for exactly this reason.
- **`ContainerServiceSettings.serviceEnabled` is hard-false on Linux.** The container service is
  always on everywhere else (Nucleic Control has no off switch), and with it on,
  `SessionController.isSandboxed` routes every dispatch on a controlled project — the runner's
  default project shape — into the stub `ContainerManager`, which throws ("the Apple-containerization sandbox
  service does not exist on Linux"). The `#if os(Linux)` gate in `Project.swift` makes tier-0
  in-place execution (`RunSpec.container == nil`) the only path, per §4. Don't "fix" a dead
  dispatch by enabling the service on Linux — wire the RunnerPool sandbox provider (item 7)
  instead.
- **`swift build` takes ONE `--product`** — repeated flags silently keep only the last one
  (this shipped a stale `nucleicd` mid-verification once). Build products in separate
  invocations.
- **Don't reintroduce a materialization build gate.** Eligibility is one predicate,
  `AppStore.canMaterializeProjectsHere`, and it is a platform `#if` plus live runtime conjuncts.
  If a runner won't materialize, the answer is in the runtime conjuncts (Hydrangea disabled, no
  usable store, no decryptable key for the pinned generation) or in a typed unavailable reason
  (`.projectContentPolicyExcluded`, `.unenrolledWithoutClone`, `.noDurableProjectState`,
  `.captureBudgetExceeded`, `.noDecryptingHost`, `.noFreeHost`) — never in a compile flag.
- **Custody failures are diagnosed, not guessed.** A refused project-key read emits
  `hydrangea: project-key-read-failed project=… generation=… reason=…` with one of the eight
  `HydrangeaKeyReadDiagnostic` reasons; read that line before theorising. A key file whose mode
  has any bit in `0o7177`, or whose directory changed identity mid-read, is *deliberately*
  refused — fix the permissions, don't loosen the predicate.
- **Lock order is project before session** (`HydrangeaProjectMutationFence`), and within custody
  it is registryLock → Coordinator.lock → keys-directory flock, with the store taking its static
  process lock before the store-directory flock. Reads take `shared`, mutations `exclusive`.
  Inverting either order deadlocks two daemons on the same volume.
- **The capture budget charges traversals, not unique objects** (`maxTraversedObjects`, 2,000,000,
  `adding: 1` per traversal). A repository that busts it is not broken — the host declines to
  materialize and the acquisition falls back to the sanitized-URL clone rung.

### 11.4 The additive-wire-change recipe (used for all runner verbs; reuse it)

1. New payload struct in `RunnerMessages.swift` (Sendable/Codable/Equatable, decode-defaulted
   optionals). 2. New `WireCapabilities` flag (decode-default false) if a client will *send* a
   new tag. 3. `ClientMsg`/`HostMsg` cases + `EnvelopeKey` + both codec switches in
   `MessageEnvelope.swift`. 4. `SyncClient.Event` + `messageLoop`. 5. Handle in
   `ConnectionHandler` (host) with a defaulted `SyncHostBridge` hook. 6. Handle-or-inert in
   iOS `RemoteStore` (×2) + `HostConnection`. 7. Round-trip + legacy-tolerance tests in
   `RunnerMessagesTests.swift`. 8. Build macOS AND iOS (xcodebuild) AND Linux.

For unified projection, apply the recipe with three stricter conventions. First, each of
`skipToolCall`, `revert`, `stopBackgroundWatches`, and `releaseLocks` has its own host capability;
tree approvals and app messages also negotiate their receive side in `WireClientCapabilities`.
Second, optional DTO/facet carriers encode only when non-nil so frozen v1 frames remain identical,
while capability keys intentionally update hello/welcome fixtures. Third, iOS **consumes** the
projection cases: exhaustive-switch work includes `MessageEnvelope`, `ProtocolJSON`,
`SyncClient.Event`, `ConnectionHandler`, `PeerClient`, `HostConnection`, the iOS reducer and both
demo/owner-routing switches. See HYDRANGEA_SDK_DESIGN §10.7/§10.13 for the pinned fixture counts and
full checklist.

> **Owner decision (2026-09-03).** Cloud runners are ordinary projection hosts. Capability gates,
> not `.cloud` or iOS platform checks, decide whether their rows and actions are available.
