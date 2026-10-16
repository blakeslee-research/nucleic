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

    /// Host-side sidecar recording the seed recipe (``WorkspaceSeed/recipe``) a reused clone was last
    /// seeded under, so a relaunch after an update that changed the host's seed can re-seed the clone
    /// in place — the container analogue of the VM base recipe check. Kept next to the clone;
    /// cleaned up with it in ``reconcileDisk``.
    private func instanceSeedRecipeURL(for name: String) -> URL {
        instancesDir.appendingPathComponent(name + ".seed")
    }

    /// Read the recipe stamp a reused clone was seeded under, or `nil` if never recorded
    /// (pre-tracking or never seeded).
    private func recordedSeedRecipe(for name: String) -> String? {
        guard let text = try? String(contentsOf: instanceSeedRecipeURL(for: name), encoding: .utf8)
        else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Record `recipe` for `name` after a (re)seed. Best-effort.
    func recordSeedRecipe(_ recipe: String, for name: String) {
        try? recipe.write(
            to: instanceSeedRecipeURL(for: name), atomically: true, encoding: .utf8)
    }

    // MARK: - Per-container rootfs (clone of the cached image)

    /// Produce the writable rootfs `Mount` for a container: ensure the image's rootfs is built and
    /// cached, then return a per-container clone of it. `needsSeed` is true for a fresh clone and also
    /// when a reused clone was seeded under a recipe other than `seedRecipe` (an update changed the
    /// host's seed) — so the caller re-installs the instrumentation in place either way.
    /// `freshlyCloned` distinguishes the two: a reused clone keeps the agent's working files, so
    /// heavier one-time checks (`verifyControlBridge`) that only depend on the unchanged image stay
    /// gated to a genuine fresh clone.
    func instanceRootfs(for spec: ContainerSpec, seedRecipe: String) async throws
        -> (rootfs: Containerization.Mount, freshlyCloned: Bool, needsSeed: Bool)
    {
        try FileManager.default.createDirectory(at: instancesDir, withIntermediateDirectories: true)
        let instanceURL = instanceRootfsURL(for: spec.name)
        func reuse() -> (Containerization.Mount, Bool, Bool) {
            let staleSeed = recordedSeedRecipe(for: spec.name) != seedRecipe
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
        let imageRef = configuration.artifacts.defaultImage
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
            if configuration.policy().images.autoCheckUpdates,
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

    /// One-time per-container setup: run the host's seed script (``WorkspaceProvisioner/seed(for:)``)
    /// as root via `exec`. The engine only runs it; what it installs is the host's business.
    /// Best-effort.
    func seed(_ seed: WorkspaceSeed, in container: LinuxContainer) async {
        _ = try? await runToCompletion(container, ["sh", "-c", seed.script])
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
            + " || { command -v node >/dev/null 2>&1 && test -f \(configuration.guestContract.controlBridgeGuestPath); }"
        let exitCode = (try? await runToCompletion(container, ["sh", "-c", probe])) ?? -1
        guard exitCode != 0 else { return }
        throw ContainerError.startFailed(
            "image \(spec.image) can't run the mandatory vsock control plane: it must provide "
                + "`node` and \(configuration.guestContract.controlBridgeGuestPath). Base custom images on "
                + "\(configuration.artifacts.defaultImage) (or convert a Debian-family image with "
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
    /// share this store, each owning only the clones its `WorkspaceNaming` channel suffix tags, so a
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
                    guard configuration.naming.owns(name) else { continue }
                    if !isKept(name),
                        !FileManager.default.fileExists(atPath: instanceRootfsURL(for: name).path)
                    {
                        try? FileManager.default.removeItem(at: clone)
                    }
                    continue
                }
                guard clone.pathExtension == "ext4" else { continue }
                let name = clone.deletingPathExtension().lastPathComponent
                guard configuration.naming.owns(name) else { continue }  // not our channel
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
        await discardCachedRootfs(imageRef: configuration.artifacts.defaultImage)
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
        let defaultRef = configuration.artifacts.defaultImage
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
                keep.union([configuration.artifacts.initfs]).flatMap { Self.referenceSpellings($0) })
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
    public func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus {
        let imageRef = configuration.artifacts.defaultImage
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

    // The sandbox image's toolchain is baked into the published image at build time. Nothing is
    // provisioned on-device beyond the host's seed (`WorkspaceProvisioner`); the engine only
    // pulls + unpacks.
}
