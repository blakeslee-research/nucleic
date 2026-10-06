import Foundation
import Containerization
import ContainerizationOCI

/// Rootfs management, per-container clones, seeding, and on-disk GC.
///
/// The old runtime built the sandbox image on-device with `container build`. The framework has no
/// Dockerfile builder, and provisioning in a builder VM at runtime is slow and needs the agent's
/// package registries reachable — so instead the `nucleic-sandbox` image is built in CI and pushed
/// to a registry, and the engine just **pulls + unpacks** it to an ext4 (cached per image version),
/// then **clones** that per container so each gets an isolated writable rootfs. Users install no
/// build tools; the toolchain ships inside the published image.
extension ContainerEngine {
    // MARK: - On-disk layout

    private var rootfsDir: URL { storageRoot.appendingPathComponent("rootfs", isDirectory: true) }
    private var instancesDir: URL { storageRoot.appendingPathComponent("instances", isDirectory: true) }

    /// A filesystem-safe form of an image reference (e.g. `ghcr.io/blakeslee-research/nucleic-sandbox:v3` →
    /// `ghcr.io_blakeslee-research_nucleic-sandbox_v3`), used as the cache filename stem.
    static func sanitizeRef(_ ref: String) -> String {
        String(ref.map { ($0 == "/" || $0 == ":") ? "_" : $0 })
    }

    /// Cache file for an unpacked image, keyed by a filesystem-safe form of the ref.
    private func rootfsCacheURL(for imageRef: String) -> URL {
        rootfsDir.appendingPathComponent(Self.sanitizeRef(imageRef) + ".ext4")
    }

    /// Sidecar next to a cached rootfs recording the **manifest digest** of the image that produced
    /// it. The asset auto-update check compares this against the registry's current digest to decide
    /// whether a newer image is available — without a re-pull. Written on unpack; removed alongside
    /// the cache it describes.
    private func rootfsDigestURL(for imageRef: String) -> URL {
        rootfsDir.appendingPathComponent(Self.sanitizeRef(imageRef) + ".ext4.digest")
    }

    /// The manifest digest recorded for the currently-cached rootfs of `imageRef`, or `nil` if the
    /// rootfs isn't cached or predates digest tracking.
    func recordedRootfsDigest(for imageRef: String) -> String? {
        guard let text = try? String(contentsOf: rootfsDigestURL(for: imageRef), encoding: .utf8)
        else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Per-container writable rootfs clone.
    func instanceRootfsURL(for name: String) -> URL {
        instancesDir.appendingPathComponent(name + ".ext4")
    }

    /// Delete a container's on-disk rootfs clone **and** its `.seed` sidecar together. The two
    /// always live and die as a pair — a caller that removes only the `.ext4` (as ``remove(name:)``
    /// used to) leaves the sidecar behind with no clone left to pair it with, and
    /// ``reconcileDisk(keepNames:)`` only ever visits `.seed` files alongside the `.ext4` it's
    /// actively deleting, so an already-orphaned sidecar is never revisited. That leak is what
    /// accumulates stray files under `instances/`. Best-effort.
    func removeInstanceClone(named name: String) {
        try? FileManager.default.removeItem(at: instanceRootfsURL(for: name))
        try? FileManager.default.removeItem(at: instanceSeedRecipeURL(for: name))
    }

    /// Host-side sidecar recording the ``seedRecipe`` a reused clone was last seeded under, so a
    /// relaunch after an app update that changed the seed instrumentation (the `git`/`gh` interceptor
    /// shims, the command interceptor) can re-seed the clone in place — the container analogue of the
    /// VM base recipe check. Kept next to the clone; cleaned up with it in ``reconcileDisk``.
    private func instanceSeedRecipeURL(for name: String) -> URL {
        instancesDir.appendingPathComponent(name + ".seed")
    }

    /// The **seed-recipe version** the app currently installs into a fresh container. Bump this
    /// whenever the seed instrumentation changes in a way an already-cloned container must pick up: the
    /// `git`/`gh` interceptor shim sources (``gitInterceptorSource`` / ``ghInterceptorSource``) or the
    /// command interceptor (``CommandInterceptor/installScript()``). A relaunch then re-seeds reused
    /// clones so they get the new shims instead of keeping the old ones. (The image toolchain itself is
    /// versioned separately by the image tag — see `ProjectSandbox.defaultImage`.)
    ///
    /// `2` adds hydrashell's trusted policy file (docs/HYDRASHELL.md §4.3).
    /// `3` adds the Codex edit gate — its `PreToolUse` hook program plus the root-owned managed
    /// config that declares it (``CodexToolGate``, docs/LOCKING.md §4.6).
    /// `4` makes the `gh` shim ask the host before it publishes (``GitHubPublishGate``) — a reused
    /// clone keeping the old shim would keep posting to GitHub ungated, which is the whole point.
    /// `5` does the same for the `git` shim's `commit`/`push` (``GitPublishGate``); a reused clone
    /// keeping the old run-then-report shim would keep committing under the user's name unasked.
    /// `6` locks down agent containers (``CommandInterceptor/agentLockdownScript()``): a reused clone
    /// keeping its sudoers grant and real shells would keep both holes open.
    static let seedRecipe = 6

    /// The recipe *as recorded*, which is the version plus any seeded content that follows a live
    /// setting rather than the app build. Today that is the ``ContainerServiceSettings/legacyShell``
    /// rollback lever, which the hydrashell policy file carries: since the lever no longer travels as an
    /// (agent-writable) env var, flipping it has to invalidate a reused clone's seed so the next
    /// start rewrites the file. Without this, the emergency lever would only reach containers
    /// created after the flip.
    static var seedRecipeStamp: String {
        "\(seedRecipe)" + (ContainerServiceSettings.legacyShell ? "+legacyShell" : "")
    }

    /// Read the recipe stamp a reused clone was seeded under, or `nil` if never recorded
    /// (pre-tracking or never seeded).
    private func recordedSeedRecipe(for name: String) -> String? {
        guard let text = try? String(contentsOf: instanceSeedRecipeURL(for: name), encoding: .utf8)
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Record the current ``seedRecipeStamp`` for `name` after a (re)seed. Best-effort.
    func recordSeedRecipe(for name: String) {
        try? Self.seedRecipeStamp.write(
            to: instanceSeedRecipeURL(for: name), atomically: true, encoding: .utf8)
    }

    // MARK: - Per-container rootfs (clone of the cached image)

    /// Produce the writable rootfs `Mount` for a container: ensure the image's rootfs is built and
    /// cached, then return a per-container clone of it. `needsSeed` is true for a fresh clone and also
    /// when a reused clone was seeded under an older ``seedRecipe`` (an app update changed the
    /// interceptor shims) — so the caller re-installs the instrumentation in place either way.
    /// `freshlyCloned` distinguishes the two: a reused clone keeps the agent's working files, so
    /// heavier one-time checks (`verifyControlBridge`) that only depend on the unchanged image stay
    /// gated to a genuine fresh clone.
    func instanceRootfs(for spec: ContainerSpec) async throws
        -> (rootfs: Containerization.Mount, freshlyCloned: Bool, needsSeed: Bool)
    {
        try FileManager.default.createDirectory(at: instancesDir, withIntermediateDirectories: true)
        let instanceURL = instanceRootfsURL(for: spec.name)
        func reuse() -> (Containerization.Mount, Bool, Bool) {
            let staleSeed = recordedSeedRecipe(for: spec.name) != Self.seedRecipeStamp
            return (
                Containerization.Mount.block(format: "ext4", source: instanceURL.path, destination: "/"),
                false, staleSeed)
        }
        if FileManager.default.fileExists(atPath: instanceURL.path) { return reuse() }
        let cacheURL = try await ensureCachedRootfs(imageRef: spec.image)
        // Re-check after the pull: `ensureCachedRootfs` suspends for as long as a download takes
        // (minutes on a first run or an image update's re-pull), so the clone must not assume the
        // destination is still absent — a clone that appeared meanwhile is reused, not collided with.
        if FileManager.default.fileExists(atPath: instanceURL.path) { return reuse() }
        let base = Containerization.Mount.block(format: "ext4", source: cacheURL.path, destination: "/")
        // Copy to a temp sibling and publish with a rename, so a copy interrupted midway (app quit,
        // disk full) leaves no truncated `.ext4` behind for the next launch to reuse as a good clone.
        let tmpURL = instancesDir.appendingPathComponent(".clone-\(UUID().uuidString).partial")
        try? FileManager.default.removeItem(at: tmpURL)
        do {
            _ = try base.clone(to: tmpURL.path)
            try FileManager.default.moveItem(at: tmpURL, to: instanceURL)
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            throw error
        }
        let cloned = Containerization.Mount.block(
            format: "ext4", source: instanceURL.path, destination: "/")
        return (cloned, true, true)
    }

    // MARK: - Cached image rootfs

    /// Ensure the rootfs for `imageRef` is pulled and cached, returning the cache file URL. Every
    /// image — the default `nucleic-sandbox` (built in CI, pushed to a registry) and any custom
    /// bring-your-own ref alike — is simply pulled and unpacked. There is no on-device provisioning:
    /// the toolchain + Claude Code live in the published image, so users need no build tools.
    ///
    /// Coalesced per ref (see ``pulling``): concurrent cold starts on the same image share one
    /// pull+unpack rather than each downloading it into the same cache file.
    private func ensureCachedRootfs(imageRef: String) async throws -> URL {
        if let inFlight = pulling[imageRef] { return try await inFlight.value }
        // Slot cleared by the task itself, so a cancelled joiner can't free it mid-pull. See the
        // same shape in `ensureRunning`.
        let task = Task<URL, Error> {
            defer { pulling[imageRef] = nil }
            return try await pullAndUnpackRootfs(imageRef: imageRef)
        }
        pulling[imageRef] = task
        return try await task.value
    }

    /// Download + unpack the default sandbox image ahead of any session, so a fresh install has the
    /// Nucleic Control sandbox ready instead of making the user's first chat wait out a multi-GB
    /// pull. Called once per launch (``AppStore/prefetchSandboxImageIfNeeded()``).
    ///
    /// Strictly a *first*-install fetch: an already-cached rootfs returns immediately without so
    /// much as a digest check, so launch never spends bandwidth re-pulling — refreshing a superseded
    /// image stays the auto-update check's job (``checkDefaultImageUpdate``). Coalesced with a
    /// concurrent session-driven pull of the same ref, and reports through the same
    /// ``currentDownloadProgress`` the Control panel renders.
    public func prefetchDefaultImage() async {
        let imageRef = ProjectSandbox.defaultImage
        guard !FileManager.default.fileExists(atPath: rootfsCacheURL(for: imageRef).path) else {
            return
        }
        _ = try? await ensureCachedRootfs(imageRef: imageRef)
    }

    private func pullAndUnpackRootfs(imageRef: String) async throws -> URL {
        let cacheURL = rootfsCacheURL(for: imageRef)
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            // Auto-update on request: with the setting on, a freshly-requested sandbox picks up a
            // newer image rather than reusing the cached one. Compare the recorded manifest digest
            // against the registry's current digest (a cheap HEAD, no layer download); on a mismatch
            // discard the stale cache and fall through to re-pull the current image. Any check
            // failure (offline, auth, no recorded digest) leaves the cache in place — a sandbox that
            // could otherwise start must never be blocked on an update check.
            if ContainerServiceSettings.autoCheckImageUpdates,
                await cachedRootfsIsStale(imageRef: imageRef)
            {
                await discardCachedRootfs(imageRef: imageRef)
            } else {
                markRootfsUsed(cacheURL)
                return cacheURL
            }
        }
        try FileManager.default.createDirectory(at: rootfsDir, withIntermediateDirectories: true)

        // The dominant first-run download — surface it to the Control panel + chat for the whole
        // pull-then-unpack span (one begin/end, with the phase advanced from .image to .unpack).
        beginDownload(.image)
        defer { endDownload() }

        // Unpack into a temp file (EXT4Unpacker refuses to overwrite an existing path), then publish
        // atomically so a partial/interrupted pull never leaves a corrupt cache in place.
        let tmpURL = rootfsDir.appendingPathComponent(".pull-\(UUID().uuidString).ext4")
        try? FileManager.default.removeItem(at: tmpURL)
        do {
            let store = try sharedImageStore()
            let image: Containerization.Image
            do {
                // Pull with registry credentials when configured (private GHCR), else anonymously.
                // The progress handler streams layer byte totals into the panel's determinate bar.
                image = try await store.pull(
                    reference: imageRef, platform: .current, auth: registryAuth(for: imageRef),
                    progress: { [self] events in await advanceDownload(events, phase: .image) })
            } catch {
                throw ContainerError.imagePullFailed("\(imageRef): \(error)")
            }
            // 8 GiB ext4: room for the image contents plus the agent's working files. Unpack reports
            // no byte stream, so this stage shows as an indeterminate "Unpacking sandbox image" bar.
            setDownloadPhase(.unpack)
            let unpacker = EXT4Unpacker(blockSizeInBytes: 8 * 1024 * 1024 * 1024)
            _ = try await unpacker.unpack(image, for: .current, at: tmpURL)
            try? FileManager.default.removeItem(at: cacheURL)
            try FileManager.default.moveItem(at: tmpURL, to: cacheURL)
            // Record the manifest digest this rootfs was unpacked from, so the asset auto-update
            // check can tell whether the registry has moved on without a re-pull. Best-effort.
            try? image.digest.write(to: rootfsDigestURL(for: imageRef), atomically: true, encoding: .utf8)
            return cacheURL
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            if let ce = error as? ContainerError { throw ce }
            throw ContainerError.rootfsBuildFailed("\(imageRef): \(error)")
        }
    }

    // MARK: - Seeding (per fresh container)

    /// One-time per-container setup, run as root via `exec` (replaces the old `container exec sh -c`
    /// seed). Marks the bind-mounted repos as a git "safe directory" (the agent runs as the host
    /// uid against root-owned mounts, which trips git's dubious-ownership guard), gives the agent's
    /// uid a passwd entry, and — for Nucleic Control containers — installs the `git`/`gh` interceptor
    /// shims and the command interceptor ahead of the real binaries on PATH. Best-effort.
    func seed(_ spec: ContainerSpec, in container: LinuxContainer) async {
        var script = "git config --system --add safe.directory '*' 2>/dev/null || true"
        // hydrashell's trusted operator policy (docs/HYDRASHELL.md §4.3), written from the one place in the
        // container's life that runs as root. Unconditional: every image Nucleic starts may end up
        // running hydrashell (hydrangeaOS bakes it; older images get it seeded), and the file is inert where it
        // doesn't. hydrangeaOS also bakes a copy, so a container started outside this seed path is still
        // covered; this write refreshes it with the current lever state.
        script += "; " + CommandInterceptor.hydrashellPolicyInstallScript() + " || true"
        if spec.runAsUID != nil {
            // The agent lives in this container (it runs non-root here, unlike in the scratch
            // containers it creates): no sudo, no unobserved real shell (docs/CONTAINER_ISOLATION.md
            // §Agent privilege). The exec side drops its capabilities (``exec``).
            script += "; { " + CommandInterceptor.agentLockdownScript() + "; } || true"
        }
        if let uid = spec.runAsUID {
            // hydrangeaOS images bake the `agent` user (uid `ContainerSpec.hydrangeaosAgentUID` — the default
            // single-user-Mac host uid), so on the default path getent hits and nothing is
            // appended. A different host uid (second macOS user) or a legacy/custom image still
            // gets an entry, with hydrashell as the login shell where the image has it (HYDRASHELL.md §7.2)
            // and bash elsewhere.
            let gid = spec.runAsGID ?? 0
            script += "; getent passwd \(uid) >/dev/null 2>&1"
                + " || { s=/bin/bash; [ -x \(CommandInterceptor.hydrashellPath) ] && s=\(CommandInterceptor.hydrashellPath);"
                + " echo \"nucleic:x:\(uid):\(gid):Nucleic Agent:/tmp:$s\" >> /etc/passwd 2>/dev/null; } || true"
        }
        if spec.installGitInterceptor {
            script += "; mkdir -p /usr/local/bin"
            script += installShimSnippet(Self.gitInterceptorSource, at: "/usr/local/bin/git")
            script += installShimSnippet(Self.ghInterceptorSource, at: "/usr/local/bin/gh")
            script += "; " + CommandInterceptor.installScript()
            // The Codex edit gate (docs/LOCKING.md §4.6): a root-owned managed config declaring a
            // `PreToolUse` hook, so EVERY codex in this box — the app-server backend, `codex exec`,
            // a nested `codex` the agent runs itself — acquires its file locks before an
            // `apply_patch` lands, the way Claude's tool bridge does. Installed alongside the
            // interceptor shims and scoped identically (Nucleic Control containers, which is
            // locking's scope), and root-owned for the same reason hydrashell's policy is: a gate the
            // gated party can rewrite is not a gate.
            script += "; " + CodexToolGate.installScript() + " || true"
        }
        _ = try? await runToCompletion(container, ["sh", "-c", script])
    }

    /// Preflight for the mandatory vsock control plane: the guest must be able to run the
    /// in-container control bridge — `node` on PATH plus the bridge script the init already tried
    /// to launch at start. Both ship in every hydrangeaOS agent image and in sandbox images ≥ `v4`; a
    /// custom image lacking either would leave the agent with no route to the host control
    /// endpoint, surfacing only as the CLI's opaque "Available MCP tools: none". Run once per
    /// fresh clone; throws an actionable error.
    ///
    /// hydrangeaOS fast path (HYDRANGEAOS.md §7.3, HYDRASHELL.md §7.6): `ID=hydrangeaos` with an agent/runner `VARIANT_ID`
    /// in `/etc/os-release` means node, the bridge, and hydrashell are present by construction — probe
    /// done. Other hydrangeaOS variants (a bare `hydrangeaos-base`) and everything else run the per-component
    /// checks and keep the degrade posture.
    func verifyControlBridge(_ spec: ContainerSpec, in container: LinuxContainer) async throws {
        let probe = "{ grep -qs '^ID=hydrangeaos$' /etc/os-release"
            + " && grep -Eqs '^VARIANT_ID=(agent|runner)$' /etc/os-release; }"
            + " || { command -v node >/dev/null 2>&1 && test -f \(Self.controlBridgeGuestPath); }"
        let exitCode = (try? await runToCompletion(container, ["sh", "-c", probe])) ?? -1
        guard exitCode != 0 else { return }
        throw ContainerError.startFailed(
            "image \(spec.image) can't run the mandatory vsock control plane: it must provide "
                + "`node` and \(Self.controlBridgeGuestPath). Base custom images on "
                + "\(ProjectSandbox.defaultImage) (or convert a Debian-family image with "
                + "`apt install hydrangeaos-keyring hydrangeaos-tier-agent`).")
    }

    // MARK: - Disk GC (the daemonless replacement for orphan reaping)

    /// On launch, periodically while the app runs, and after teardown: delete per-container rootfs
    /// clones whose name isn't in `keepNames` and carries none of `keepPrefixes` (dead per-session
    /// containers, their abandoned scratch boxes, plus the shared control containers — which are
    /// always rebuilt fresh), then prune superseded image caches.
    ///
    /// LIVE CONTAINERS ARE ALWAYS KEPT, whatever the caller's keep-list says. At launch that guard
    /// is vacuous — daemonless, so the registry is empty in a fresh process and there are no live
    /// VMs to reap. It is load-bearing for the periodic sweep (``ContainerManager/reclaimIdleClones``),
    /// where deleting the backing `.ext4` out from under a running guest — or from under a clone
    /// that ``ensureRunning`` has staged but not yet registered — would corrupt a working session.
    /// Keeping the guard here rather than in the policy layer means no future caller can lose it.
    ///
    /// GC is scoped to THIS build channel: several installed builds (release + beta + local dev)
    /// share this store, each owning only its `ContainerManager.channelSuffix`-tagged clones, so a
    /// beta launch must not reap a release's per-session clones (and vice-versa).
    public func reconcileDisk(keepNames: Set<String>, keepPrefixes: Set<String> = []) async {
        // `starting` covers the window between staging a clone and publishing it in `live`.
        let keepNames = keepNames.union(live.keys).union(startingNames)
        func isKept(_ name: String) -> Bool {
            keepNames.contains(name) || keepPrefixes.contains(where: name.hasPrefix)
        }
        if let clones = try? FileManager.default.contentsOfDirectory(
            at: instancesDir, includingPropertiesForKeys: nil)
        {
            for clone in clones {
                // A `.clone-…partial` is a copy that never got renamed into place (the app quit
                // mid-clone) — garbage, unless a start is in flight right now and it's that copy.
                if clone.lastPathComponent.hasPrefix(".clone-") {
                    guard !isStarting else { continue }
                    try? FileManager.default.removeItem(at: clone)
                    continue
                }
                if clone.pathExtension == "seed" {
                    // An orphaned sidecar whose `.ext4` is already gone (e.g. a prior run's
                    // `remove(name:)` deleted only the clone before this pairing existed) — the
                    // `.ext4` branch below never revisits it, so sweep it here directly.
                    let name = clone.deletingPathExtension().lastPathComponent
                    guard ContainerManager.ownsContainer(named: name) else { continue }
                    if !isKept(name),
                        !FileManager.default.fileExists(atPath: instanceRootfsURL(for: name).path)
                    {
                        try? FileManager.default.removeItem(at: clone)
                    }
                    continue
                }
                guard clone.pathExtension == "ext4" else { continue }
                let name = clone.deletingPathExtension().lastPathComponent
                guard ContainerManager.ownsContainer(named: name) else { continue }  // not our channel
                if !isKept(name) {
                    removeInstanceClone(named: name)
                }
            }
        }
        // Same for an interrupted image pull's temp file, which no prefix/family check below matches
        // — skipped entirely while a pull is in flight, since one of them would be its staging file.
        if pulling.isEmpty,
            let staged = try? FileManager.default.contentsOfDirectory(
                at: rootfsDir, includingPropertiesForKeys: nil)
        {
            for file in staged where file.lastPathComponent.hasPrefix(".pull-") {
                try? FileManager.default.removeItem(at: file)
            }
        }
        await pruneObsoleteRootfs()
    }

    /// Force a genuinely fresh re-pull of the default image on the next session. Deletes the cached
    /// ext4 rootfs **and** evicts the image from the content-addressed image store (with a blob GC),
    /// so a tag re-pushed under the same name (e.g. a refreshed Codex CLI baked into a rebuilt image)
    /// is re-resolved and re-imported from the registry rather than served from locally-cached blobs.
    /// Without the store eviction the re-pull would still re-resolve the tag and download any *new*
    /// layers, but the superseded blobs would linger on disk; evicting reclaims that space and makes
    /// "fresh pull" unambiguous. Mirrors the old `removeDefaultImage` used by "Force re-creation".
    public func removeDefaultRootfs() async {
        await discardCachedRootfs(imageRef: ProjectSandbox.defaultImage)
    }

    /// Delete the cached ext4 rootfs and its digest sidecar for `imageRef`, and evict the image from
    /// the content-addressed store (with a blob GC), so the next `ensureCachedRootfs` re-resolves and
    /// re-pulls the current digest from the registry rather than serving locally-cached blobs. Shared
    /// by ``removeDefaultRootfs`` (Force re-creation) and the auto-update-on-request path.
    private func discardCachedRootfs(imageRef: String) async {
        try? FileManager.default.removeItem(at: rootfsCacheURL(for: imageRef))
        try? FileManager.default.removeItem(at: rootfsDigestURL(for: imageRef))
        if let store = try? sharedImageStore() {
            try? await store.delete(reference: imageRef, performCleanup: true)
        }
    }

    /// Whether the cached rootfs for `imageRef` is superseded by a newer image on the registry, used
    /// to gate the auto-update-on-request re-pull. Compares the digest recorded at unpack time against
    /// a fresh registry HEAD. Returns `false` (keep the cache) when there's no recorded digest to
    /// compare against or the registry can't be reached — availability beats freshness, so an
    /// unreachable registry or an untracked cache never blocks a sandbox that could otherwise start.
    private func cachedRootfsIsStale(imageRef: String) async -> Bool {
        guard let localDigest = recordedRootfsDigest(for: imageRef),
            let remoteDigest = try? await remoteImageDigest(for: imageRef)
        else { return false }
        return remoteDigest != localDigest
    }

    /// Remove cached rootfs files for superseded versions of the default image — the leftovers after
    /// the default image tag is bumped (e.g. an old `…nucleic-sandbox_v2` after moving to `v3`).
    /// Matches by the default ref's family (everything before its tag), so a custom bring-your-own
    /// cache is never touched. Best-effort.
    public func pruneObsoleteRootfs() async {
        let defaultRef = ProjectSandbox.defaultImage
        // The family is the ref without its tag; a ':' that sits after the last '/' is a tag
        // separator (not a registry host:port), so strip from there.
        let familyRef: String = {
            guard let colon = defaultRef.lastIndex(of: ":") else { return defaultRef }
            if let slash = defaultRef.lastIndex(of: "/"), slash > colon { return defaultRef }
            return String(defaultRef[..<colon])
        }()
        let familyPrefix = Self.sanitizeRef(familyRef) + "_"  // the sanitized tag separator
        let current = rootfsCacheURL(for: defaultRef).lastPathComponent
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: rootfsDir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "ext4" {
            let base = file.lastPathComponent
            if base.hasPrefix(familyPrefix) && base != current {
                try? FileManager.default.removeItem(at: file)
                try? FileManager.default.removeItem(at: file.appendingPathExtension("digest"))
            }
        }
    }

    /// How long an image's cached rootfs may go unused before ``pruneUnusedImages(keeping:now:)``
    /// drops it. Long enough that a project used weekly never re-pulls; short enough that the one-off
    /// images agents start `linux_container` boxes from (each a multi-GB rootfs plus its blobs) don't
    /// accumulate forever — measured at ~20 images, ~69 GB, on one Mac.
    static let unusedImageRetention: TimeInterval = 14 * 24 * 60 * 60

    /// The cached rootfs files (by filename) to drop: every `.ext4` that is not a `keep` image's
    /// cache and was last used before `cutoff`. Pure, so the policy is testable without an engine.
    static func unusedRootfsCaches(
        _ files: [(name: String, lastUsed: Date)], keeping keep: Set<String>, cutoff: Date
    ) -> Set<String> {
        let kept = Set(keep.map { sanitizeRef($0) + ".ext4" })
        return Set(files.filter { $0.name.hasSuffix(".ext4") && !kept.contains($0.name)
            && $0.lastUsed < cutoff }.map(\.name))
    }

    /// Stamp a cached rootfs as just used. A clone never touches its base, and APFS doesn't keep
    /// access times, so the cache's modification date is the last-use clock
    /// ``pruneUnusedImages(keeping:now:)`` reads. Best-effort.
    private func markRootfsUsed(_ cacheURL: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: cacheURL.path)
    }

    /// Drop every cached image nothing needs: its rootfs, digest sidecar, and image-store entry
    /// (with a blob GC), when the image is neither in `keep` — the caller's default and per-project
    /// images — nor used within ``unusedImageRetention``. Store entries with no rootfs behind them
    /// (an interrupted unpack) go too, except the VM init image, which lives in the same store.
    ///
    /// Existing containers never depend on a cache: each runs a full clone of it. The only reader is
    /// a start between its pull and its clone, so the whole pass stands down while any pull or start
    /// is in flight. Returns the number of images dropped.
    @discardableResult
    public func pruneUnusedImages(keeping keep: Set<String>, now: Date = Date()) async -> Int {
        guard pulling.isEmpty, !isStarting,
            let files = try? FileManager.default.contentsOfDirectory(
                at: rootfsDir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return 0 }
        let doomed = Self.unusedRootfsCaches(
            files.map { file in
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                return (file.lastPathComponent, date ?? .distantFuture)
            },
            keeping: keep, cutoff: now.addingTimeInterval(-Self.unusedImageRetention))
        for name in doomed {
            let file = rootfsDir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: file.appendingPathExtension("digest"))
        }
        if let store = try? sharedImageStore(), let images = try? await store.list() {
            let protected = Set(
                keep.union([Self.vminitReference]).flatMap { Self.referenceSpellings($0) })
            let liveCaches = Set(files.map(\.lastPathComponent)).subtracting(doomed)
            for image in images {
                let spellings = Self.referenceSpellings(image.reference)
                guard protected.isDisjoint(with: spellings),
                    liveCaches.isDisjoint(with: spellings.map { Self.sanitizeRef($0) + ".ext4" })
                else { continue }
                // `list()` suspended the actor; a start or pull may have begun meanwhile.
                guard pulling.isEmpty, !isStarting else { break }
                try? await store.delete(reference: image.reference, performCleanup: true)
            }
        }
        return doomed.count
    }

    /// The ways one image may be spelled: the store keeps references normalized
    /// (`docker.io/library/swift:latest`) while callers and cache filenames use whatever was
    /// requested (`swift`), so matching needs both.
    static func referenceSpellings(_ reference: String) -> Set<String> {
        var spellings: Set<String> = [reference]
        for prefix in ["docker.io/library/", "docker.io/"] where reference.hasPrefix(prefix) {
            spellings.insert(String(reference.dropFirst(prefix.count)))
        }
        for spelling in spellings where spelling.hasSuffix(":latest") {
            spellings.insert(String(spelling.dropLast(":latest".count)))
        }
        return spellings
    }

    // MARK: - Asset auto-update check (base image)

    /// The current manifest digest the registry serves for `imageRef` — a cheap HEAD request (no
    /// layer download), using the same reference parse + credentials as the pull. Throws on any
    /// network/registry/auth error so the caller can distinguish "couldn't check" from "up to date".
    private func remoteImageDigest(for imageRef: String) async throws -> String {
        let ref = try Reference.parse(imageRef)
        guard let tag = ref.tag ?? ref.digest else {
            throw ContainerError.imagePullFailed("\(imageRef): missing tag/digest")
        }
        let client = try RegistryClient(reference: imageRef, auth: registryAuth(for: imageRef))
        let descriptor = try await client.resolve(name: ref.path, tag: tag)
        return descriptor.digest
    }

    /// Check whether the registry serves a newer sandbox base image than the one currently unpacked,
    /// by comparing manifest digests (the recorded rootfs sidecar vs. a fresh registry HEAD). This is
    /// the asset auto-update check: it lets a refreshed image re-pushed to the pinned tag reach the
    /// app without an app release. Returns `.notInstalled` when nothing is cached yet (the first
    /// session pulls the latest anyway), `.unknown` when the registry can't be reached, and never
    /// re-pulls — applying an available update is the caller's explicit action (Force re-creation).
    public func checkDefaultImageUpdate() async -> ImageUpdateStatus {
        let imageRef = ProjectSandbox.defaultImage
        guard FileManager.default.fileExists(atPath: rootfsCacheURL(for: imageRef).path) else {
            return .notInstalled
        }
        // No recorded digest means this rootfs predates digest tracking; a fresh remote digest gives
        // us nothing to compare against, so report unknown rather than a spurious "update available".
        guard let localDigest = recordedRootfsDigest(for: imageRef) else {
            return .unknown("no local digest recorded")
        }
        do {
            let remoteDigest = try await remoteImageDigest(for: imageRef)
            return remoteDigest == localDigest ? .upToDate : .updateAvailable
        } catch {
            return .unknown("\(error)")
        }
    }

    // MARK: - Exec helper

    /// Run a one-shot command to completion in a container (no stdio piped) and return its exit
    /// code. Used for seeding and provisioning.
    private func runToCompletion(_ container: LinuxContainer, _ argv: [String], uid: UInt32 = 0)
        async throws -> Int32
    {
        let id = "admin-\(UUID().uuidString.prefix(8))"
        let process = try await container.exec(id) { p in
            p.arguments = argv
            p.user = ContainerizationOCI.User(uid: uid, gid: 0)
            p.terminal = false
        }
        try await process.start()
        return try await process.wait().exitCode
    }

    /// A `&& …` shell fragment that decodes a base64'd shim source to `path` and makes it
    /// executable. Centralized so the `git` and `gh` shims install identically.
    private func installShimSnippet(_ source: String, at path: String) -> String {
        let b64 = Data(source.utf8).base64EncodedString()
        return " && printf %s \(shellQuote(b64)) | base64 -d > \(path)"
            + " && chmod 0755 \(path)"
    }

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // The sandbox image's toolchain (git, gh, build-essential, python3, Claude Code, …) is now
    // baked into the published `nucleic-sandbox` image at build time — see
    // containers/nucleic-sandbox/Dockerfile and the CI workflow that pushes it. Nothing is
    // provisioned on-device; the engine only pulls + unpacks.

    // MARK: - In-guest interceptor shim sources

    /// Source of the `git` interceptor shim installed at `/usr/local/bin/git` (which precedes
    /// `/usr/bin` on the container's default PATH) in Nucleic Control containers. Two layers, in
    /// order — the same shape as ``ghInterceptorSource``:
    ///
    /// 1. **Gate (blocking).** For `commit` and `push` — ``GitPublishGate/gatedSubcommands``, the
    ///    two ops that put something under the user's name where colleagues read it — it asks the
    ///    host first, over `NUCLEIC_GIT_GATE_URL` (`POST /git-gate`), and does not spawn real git
    ///    until the answer comes back. Deny — or a timeout, transport error, or unreadable reply —
    ///    prints the reason and exits non-zero **without running git**: this layer fails closed. It
    ///    also resolves what the write would contain (the commit message from `-m`, a `-F` file, or
    ///    stdin; the staged-file stat; the outgoing commit list for a push) so the card shows the
    ///    user what they are approving. A message read from stdin is handed to real git explicitly,
    ///    since stdin is consumed to get it.
    /// 2. **Report (best-effort).** Then, exactly as before, it runs real git transparently (stdio
    ///    inherited, exit status preserved) and reports mutating ops to `NUCLEIC_GIT_HOOK_URL`
    ///    (`POST /git-event`) for the conflict coordinator and activity feed — never blocking.
    ///
    /// With no gate env set the shim behaves exactly as it did before the gate existed.
    /// Implemented in Node (always present in the image) so JSON encoding and the HTTP POST are
    /// robust.
    nonisolated static let gitInterceptorSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic git interceptor. See ContainerEngine.gitInterceptorSource.
        const { spawnSync } = require('child_process');
        const fs = require('fs');
        const http = require('http');

        const REAL_GIT = process.env.NUCLEIC_REAL_GIT || '/usr/bin/git';
        const args = process.argv.slice(2);
        const MESSAGE_CAP = 8192;
        const CONTEXT_CAP = 4096;

        function firstSubcommand(a) {
          for (let i = 0; i < a.length; i++) {
            const t = a[i];
            if (t === '-C' || t === '-c') { i++; continue; }
            if (t.charAt(0) === '-') continue;
            return t;
          }
          return null;
        }
        const sub = firstSubcommand(args);

        // The directory git itself would act in, so the context we gather describes the repo the
        // write lands in rather than wherever the shim was invoked from.
        function repoDir() {
          for (let i = 0; i < args.length; i++) {
            if (args[i] === '-C' && i + 1 < args.length) return args[i + 1];
            if (args[i] === '-c') { i++; continue; }
          }
          return process.cwd();
        }

        function parseTarget(url) {
          if (!url) return null;
          try { return new URL(url); } catch (e) { return null; }
        }

        function clip(s, cap) {
          if (typeof s !== 'string') return '';
          return s.length > cap ? s.slice(0, cap) + '\n… (truncated)' : s;
        }

        // A short-option bundle (`-am`, `-F-`) rather than a long flag or an operand.
        function isShortBundle(a) {
          return a.length > 1 && a.charAt(0) === '-' && a.charAt(1) !== '-';
        }

        // Values of `long` (as `--flag value` or `--flag=value`) and of the value-taking short
        // option `short` — including inside a bundle, which is how agents actually write it:
        // `git commit -am "msg"` is `-a -m "msg"`, and `-mfix` carries its value attached.
        // Stops at `--`, past which everything is an operand.
        function flagValues(long, short) {
          const out = [];
          for (let i = 0; i < args.length; i++) {
            const a = args[i];
            if (a === '--') break;
            let matched = false;
            for (const n of long) {
              if (a === n) { if (i + 1 < args.length) out.push(args[i + 1]); matched = true; }
              else if (a.startsWith(n + '=')) { out.push(a.slice(n.length + 1)); matched = true; }
            }
            if (matched || !short || !isShortBundle(a)) continue;
            const at = a.indexOf(short, 1);
            if (at < 0) continue;
            const attached = a.slice(at + 1);
            if (attached.length) out.push(attached);
            else if (i + 1 < args.length) out.push(args[i + 1]);
          }
          return out;
        }

        // Whether `long` or the boolean short option `short` is set, bundles included (`-a` in `-am`).
        function hasFlag(long, short) {
          for (const a of args) {
            if (a === '--') break;
            for (const n of long) { if (a === n || a.startsWith(n + '=')) return true; }
            if (short && isShortBundle(a) && a.indexOf(short, 1) >= 0) return true;
          }
          return false;
        }

        // Run real git read-only to describe what is about to be written. Never through this shim
        // (REAL_GIT directly), so a context query can't recurse into the gate.
        function readGit(argv) {
          try {
            const r = spawnSync(REAL_GIT, ['-C', repoDir()].concat(argv), { encoding: 'utf8' });
            if (r.status !== 0) return null;
            const out = (r.stdout || '').trim();
            return out.length ? out : null;
          } catch (e) { return null; }
        }

        // The literal commit message this command would write. `stdinBuf` is non-null only when
        // the message came from stdin, which then has to be handed to real git explicitly (we
        // consumed it).
        function resolveCommit() {
          let stdinBuf = null;
          const parts = flagValues(['--message'], 'm');
          for (const path of flagValues(['--file'], 'F')) {
            if (!path) continue;
            if (path === '-') {
              if (stdinBuf === null) {
                try { stdinBuf = fs.readFileSync(0); } catch (e) { stdinBuf = Buffer.alloc(0); }
              }
              parts.push(stdinBuf.toString('utf8'));
            } else {
              try { parts.push(fs.readFileSync(path, 'utf8')); } catch (e) { /* git will complain */ }
            }
          }
          let message = parts.length ? parts.join('\n\n') : null;
          // `git commit --amend` with no new message reuses the old one — which is what would land
          // in history, so it is what the user must see.
          if (!message && hasFlag(['--amend'], null)) message = readGit(['log', '-1', '--pretty=%B']);
          // `-a`/`--all` also commits unstaged tracked edits, so the staged-only stat would
          // understate it.
          const stat = hasFlag(['--all'], 'a')
            ? readGit(['diff', '--stat', 'HEAD'])
            : readGit(['diff', '--cached', '--stat']);
          return {
            message: message === null ? null : clip(message, MESSAGE_CAP),
            context: stat === null ? null : clip(stat, CONTEXT_CAP),
            stdinBuf: stdinBuf,
          };
        }

        // The commits this push would send. `@{u}..HEAD` is the honest answer when the branch
        // tracks something; without an upstream we say so rather than quietly showing history the
        // remote may already have.
        function resolvePush() {
          let out = readGit(['log', '--oneline', '--no-decorate', '-50', '@{u}..HEAD']);
          if (out === null) {
            const recent = readGit(['log', '--oneline', '--no-decorate', '-10', 'HEAD']);
            out = recent === null ? null
              : 'No upstream to compare against — the branch tip, most recent first:\n' + recent;
          }
          return { message: null, context: out === null ? null : clip(out, CONTEXT_CAP), stdinBuf: null };
        }

        // Run real git, then report (best-effort) and exit with its status.
        function runAndReport(stdinBuf) {
          const options = stdinBuf === null
            ? { stdio: 'inherit' }
            : { stdio: ['pipe', 'inherit', 'inherit'], input: stdinBuf };
          const result = spawnSync(REAL_GIT, args, options);
          const code = (result.status != null) ? result.status : (result.error ? 127 : (result.signal ? 1 : 0));

          let done = false;
          function finish() { if (done) return; done = true; process.exit(code); }

          // Report only mutating / state-changing ops; reads are skipped to avoid spamming the
          // host. The host re-classifies the argv authoritatively.
          const REPORTABLE = new Set([
            'merge','commit','rebase','cherry-pick','revert','reset','push','pull','fetch','clone',
            'switch','checkout','branch','tag','stash','init','am','restore','mv','rm','apply','format-patch',
          ]);

          const token = process.env.NUCLEIC_GIT_HOOK_TOKEN;
          const target = parseTarget(process.env.NUCLEIC_GIT_HOOK_URL);
          if (!token || !target || !sub || !REPORTABLE.has(sub)) {
            finish();
            return;
          }
          const body = JSON.stringify({
            argv: args, cwd: process.cwd(), exitCode: code,
            subcommand: sub, sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: target.hostname,
            port: target.port,
            path: target.pathname || '/git-event',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + token,
              'Content-Length': Buffer.byteLength(body),
            },
            timeout: 1500,
          }, function (res) { res.resume(); res.on('end', finish); res.on('error', finish); });
          req.on('error', finish);
          req.on('timeout', function () { req.destroy(); finish(); });
          req.end(body);
        }

        // Refuse the command without running it. The message goes to stderr, which is where the
        // agent reads git's own failures.
        function blocked(reason) {
          process.stderr.write(reason.replace(/\s*$/, '') + '\n');
          process.exit(1);
        }

        // The subcommands that write something under the user's name (GitPublishGate.gatedSubcommands).
        // A coarse pre-filter only: the host allows a `--dry-run` silently.
        const GATED = new Set(['commit','push']);
        const gateToken = process.env.NUCLEIC_GIT_HOOK_TOKEN;
        const gateTarget = parseTarget(process.env.NUCLEIC_GIT_GATE_URL);

        if (!sub || !GATED.has(sub) || !gateToken || !gateTarget) {
          runAndReport(null);
        } else {
          const resolved = sub === 'commit' ? resolveCommit() : resolvePush();
          const payload = JSON.stringify({
            argv: args, cwd: process.cwd(),
            message: resolved.message, context: resolved.context,
            sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: gateTarget.hostname,
            port: gateTarget.port,
            path: gateTarget.pathname || '/git-gate',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + gateToken,
              'Content-Length': Buffer.byteLength(payload),
            },
            // A person has to read the approval card; give them time. On expiry we deny.
            timeout: 900000,
          }, function (res) {
            let raw = '';
            res.setEncoding('utf8');
            res.on('data', function (chunk) { raw += chunk; });
            res.on('end', function () {
              let decision = null;
              try { decision = JSON.parse(raw); } catch (e) { decision = null; }
              if (res.statusCode === 200 && decision && decision.decision === 'allow') {
                runAndReport(resolved.stdinBuf);
              } else if (res.statusCode === 200 && decision && decision.decision === 'deny') {
                blocked(decision.reason || 'Blocked by Nucleic: the user did not approve this write.');
              } else {
                blocked(
                  'Blocked by Nucleic: the commit/push gate did not approve this command '
                  + '(HTTP ' + res.statusCode + '), so it was not run. Tell the user what you '
                  + 'wanted to commit or push instead of retrying.');
              }
            });
            res.on('error', function () {
              blocked('Blocked by Nucleic: the commit/push gate reply was lost, so the command was not run.');
            });
          });
          req.on('error', function () {
            blocked('Blocked by Nucleic: the commit/push gate is unreachable, so the command was not run.');
          });
          req.on('timeout', function () {
            req.destroy();
            blocked('Blocked by Nucleic: the commit/push gate timed out waiting for the user, so the command was not run.');
          });
          req.end(payload);
        }
        """#

    /// Source of the `gh` interceptor shim installed at `/usr/local/bin/gh` (ahead of `/usr/bin/gh`
    /// on PATH) in Nucleic Control containers. Two layers, in order:
    ///
    /// 1. **Gate (blocking).** For the nouns that can publish something other people read
    ///    (`pr`, `issue`, `release`, `gist`, `api` — ``GitHubPublishGate/gatedNouns``) it asks the
    ///    host first, over `NUCLEIC_GH_GATE_URL` (`POST /gh-gate`), and does not spawn real gh until
    ///    the answer comes back. The host classifies authoritatively and allows reads silently; a
    ///    real publish surfaces an approval card, so the reply can take as long as the user does.
    ///    Deny — or a timeout, transport error, or unreadable reply — prints the reason and exits
    ///    non-zero **without running gh**: this layer fails closed, because its whole job is to keep
    ///    a half-formed comment away from the user's colleagues. It also resolves the text that
    ///    would be published (`--body`, a `--body-file`, stdin) so the card can show it; a body read
    ///    from stdin is handed to real gh explicitly, since stdin is consumed to get it.
    /// 2. **Report (best-effort).** Then, exactly as before, it runs real gh transparently (stdio
    ///    inherited, exit status preserved) and reports the invocation to `NUCLEIC_GH_HOOK_URL`
    ///    (`POST /gh-event`) for the activity feed — never blocking or altering the call.
    ///
    /// With no gate env set the shim behaves exactly as it did before the gate existed. If real
    /// `gh` is missing it exits 127 rather than masking the failure with the shim's own 0.
    nonisolated static let ghInterceptorSource = #"""
        #!/usr/bin/env node
        'use strict';
        // Nucleic gh interceptor. See ContainerEngine.ghInterceptorSource.
        const { spawnSync } = require('child_process');
        const fs = require('fs');
        const http = require('http');

        const REAL_GH = process.env.NUCLEIC_REAL_GH || '/usr/bin/gh';
        const args = process.argv.slice(2);
        const BODY_CAP = 8192;

        // The first non-flag token is gh's noun (`pr`, `issue`, …); gh has no value-taking global
        // flags before it. The host decides verb-level mutating-vs-read.
        function firstNoun(a) {
          for (let i = 0; i < a.length; i++) {
            if (a[i].charAt(0) === '-') continue;
            return a[i];
          }
          return null;
        }
        const noun = firstNoun(args);

        function parseTarget(url) {
          if (!url) return null;
          try { return new URL(url); } catch (e) { return null; }
        }

        // Values of the given flags, handling both `--flag value` and `--flag=value`.
        function flagValues(names) {
          const out = [];
          for (let i = 0; i < args.length; i++) {
            const a = args[i];
            for (const n of names) {
              if (a === n) { if (i + 1 < args.length) out.push(args[i + 1]); }
              else if (a.startsWith(n + '=')) { out.push(a.slice(n.length + 1)); }
            }
          }
          return out;
        }

        function clip(s) {
          if (typeof s !== 'string') return '';
          return s.length > BODY_CAP ? s.slice(0, BODY_CAP) + '\n… (truncated)' : s;
        }

        // The text this command would publish, so the approval card shows what would actually
        // appear on GitHub rather than a file name. `stdinBuf` is non-null only when a body came
        // from stdin, which then has to be handed to real gh explicitly (we consumed it).
        function resolveBodies() {
          const bodies = [];
          let stdinBuf = null;
          const inline = flagValues(['--body', '-b', '--notes', '--title', '-t']);
          for (const v of inline) { if (v) bodies.push(clip(v)); }
          // `-F` is `--body-file` everywhere except `gh api`, where it means `--field`.
          const fileFlags = noun === 'api' ? ['--body-file', '--input'] : ['--body-file', '-F', '--notes-file'];
          for (const path of flagValues(fileFlags)) {
            if (!path) continue;
            if (path === '-') {
              if (stdinBuf === null) {
                try { stdinBuf = fs.readFileSync(0); } catch (e) { stdinBuf = Buffer.alloc(0); }
              }
              bodies.push(clip(stdinBuf.toString('utf8')));
            } else {
              try { bodies.push(clip(fs.readFileSync(path, 'utf8'))); } catch (e) { /* gh will complain */ }
            }
          }
          // `gh api -f body=…` / `--raw-field body=…` — the raw-HTTP way to post a comment.
          for (const field of flagValues(['-f', '--field', '--raw-field'])) {
            const eq = field ? field.indexOf('=') : -1;
            if (eq > 0 && ['body', 'title'].indexOf(field.slice(0, eq)) >= 0) {
              bodies.push(clip(field.slice(eq + 1)));
            }
          }
          return { bodies: bodies, stdinBuf: stdinBuf };
        }

        // Run real gh, then report (best-effort) and exit with its status.
        function runAndReport(stdinBuf) {
          const options = stdinBuf === null
            ? { stdio: 'inherit' }
            : { stdio: ['pipe', 'inherit', 'inherit'], input: stdinBuf };
          const result = spawnSync(REAL_GH, args, options);
          // A spawn error (e.g. real gh absent) must not be reported as success.
          const code = (result.status != null) ? result.status : (result.error ? 127 : (result.signal ? 1 : 0));

          let done = false;
          function finish() { if (done) return; done = true; process.exit(code); }

          // Report only the nouns that can carry an agentic action; the host (GhCommandSummary)
          // drops the read verbs (list/view/status) within them.
          const REPORTABLE = new Set([
            'pr','issue','release','repo','gist','workflow','run','secret','variable','label',
            'cache','ssh-key','gpg-key','api',
          ]);

          const token = process.env.NUCLEIC_GH_HOOK_TOKEN;
          const target = parseTarget(process.env.NUCLEIC_GH_HOOK_URL);
          if (!token || !target || !noun || !REPORTABLE.has(noun)) {
            finish();
            return;
          }
          const body = JSON.stringify({
            argv: args, cwd: process.cwd(), exitCode: code,
            subcommand: noun, sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: target.hostname,
            port: target.port,
            path: target.pathname || '/gh-event',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + token,
              'Content-Length': Buffer.byteLength(body),
            },
            timeout: 1500,
          }, function (res) { res.resume(); res.on('end', finish); res.on('error', finish); });
          req.on('error', finish);
          req.on('timeout', function () { req.destroy(); finish(); });
          req.end(body);
        }

        // Refuse the command without running it. The message goes to stderr, which is where the
        // agent reads gh's own failures.
        function blocked(reason) {
          process.stderr.write(reason.replace(/\s*$/, '') + '\n');
          process.exit(1);
        }

        // Nouns that can put something on GitHub other people read (GitHubPublishGate.gatedNouns).
        // A coarse pre-filter only: the host allows `gh pr view` and friends silently.
        const GATED = new Set(['pr','issue','release','gist','api']);
        const gateToken = process.env.NUCLEIC_GH_HOOK_TOKEN;
        const gateTarget = parseTarget(process.env.NUCLEIC_GH_GATE_URL);

        if (!noun || !GATED.has(noun) || !gateToken || !gateTarget) {
          runAndReport(null);
        } else {
          const resolved = resolveBodies();
          const payload = JSON.stringify({
            argv: args, cwd: process.cwd(), bodies: resolved.bodies,
            sessionId: process.env.NUCLEIC_SESSION_ID || null,
          });
          const req = http.request({
            hostname: gateTarget.hostname,
            port: gateTarget.port,
            path: gateTarget.pathname || '/gh-gate',
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer ' + gateToken,
              'Content-Length': Buffer.byteLength(payload),
            },
            // A person has to read the approval card; give them time. On expiry we deny.
            timeout: 900000,
          }, function (res) {
            let raw = '';
            res.setEncoding('utf8');
            res.on('data', function (chunk) { raw += chunk; });
            res.on('end', function () {
              let decision = null;
              try { decision = JSON.parse(raw); } catch (e) { decision = null; }
              if (res.statusCode === 200 && decision && decision.decision === 'allow') {
                runAndReport(resolved.stdinBuf);
              } else if (res.statusCode === 200 && decision && decision.decision === 'deny') {
                blocked(decision.reason || 'Blocked by Nucleic: the user did not approve this publish.');
              } else {
                blocked(
                  'Blocked by Nucleic: the GitHub publish gate did not approve this command '
                  + '(HTTP ' + res.statusCode + '), so it was not run. Tell the user what you '
                  + 'wanted to post instead of retrying.');
              }
            });
            res.on('error', function () {
              blocked('Blocked by Nucleic: the GitHub publish gate reply was lost, so the command was not run.');
            });
          });
          req.on('error', function () {
            blocked('Blocked by Nucleic: the GitHub publish gate is unreachable, so the command was not run.');
          });
          req.on('timeout', function () {
            req.destroy();
            blocked('Blocked by Nucleic: the GitHub publish gate timed out waiting for the user, so the command was not run.');
          });
          req.end(payload);
        }
        """#
}
