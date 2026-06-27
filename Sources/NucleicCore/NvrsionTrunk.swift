import Foundation
import os

/// nvrsion lifecycle tracing (NVRSION). Every trunk ensure / land / reground is logged so a
/// stuck edit can be diagnosed from `log stream --predicate 'subsystem == "com.nucleic"'`
/// (category "nvrsion"). Paths + session ids are `.public` (a local project's own data).
let nvrsionLog = Logger(subsystem: "com.nucleic", category: "nvrsion")

/// Outcome of landing one edit into the trunk (NVRSION §3).
public enum NvrLandResult: Sendable, Equatable {
    /// Committed — `sha` is the new trunk HEAD.
    case landed(sha: String)
    /// Nothing to commit (the edit left the file identical to HEAD) — treated as success.
    case noop
    /// The pre-land hook rejected the edit (NVRSION §5); `stderr` is fed back to the agent.
    /// (Wired in Phase D; defined here so the contract is stable.)
    case rejected(String)
    /// Git failed (after retries) — the edit stays on disk uncommitted; lock kept.
    case failed(String)
}

/// Outcome of promoting the trunk into the real base branch (NVRSION §6).
public enum NvrPromoteResult: Sendable, Equatable {
    /// The trunk's accumulated work was squashed into `base` as one commit (`sha`).
    case promoted(sha: String)
    /// The trunk already matches `base` — nothing to promote.
    case nothingToPromote
    /// The squash into `base` conflicted (e.g. the base was edited outside the trunk); `files` list it.
    case conflicted([String])
    case failed(String)
}

/// Host-side coordinator for the shared **nvrsion trunk** (NVRSION §2–3). Owns the single
/// `nucleic/trunk` checkout for a project and lands each *completed* edit into it as a
/// **path-scoped** commit. The host performs every commit (the agent only writes the file, which
/// the virtiofs mount reflects on the host), so lock release is **host-certain** — there is no
/// landing-detection poll, and "committed ≠ landed" can't strand a lock (NVRSION §4).
///
/// Although an `actor`, git work suspends at `await`, and Swift actors are *reentrant* — two
/// `land`s would otherwise interleave their `add`+`commit` on the one shared `.git/index`. So an
/// explicit serial gate (`withGate`) makes the add→commit sequence atomic against any other trunk
/// op; the agent's own in-container git can still race the index, handled by bounded retry.
public actor NvrsionTrunk {
    private let git: GitRunner

    public init(git: GitRunner = GitRunner()) { self.git = git }

    /// Trailer crediting Nucleic as a co-author on every trunk commit. The commit's **author and
    /// committer stay the human's own git identity** (inherited from the repo's `user.name`/`.email`,
    /// NOT forced to "Nucleic") — autoship work is attributed to the person, with Nucleic recorded
    /// alongside. GitHub recognizes `Co-authored-by:` and shows Nucleic as a co-author of the commit.
    static let coauthorTrailer = "Co-authored-by: Nucleic <nucleic@blakeslee.xyz>"

    // MARK: Serial gate (reentrancy-safe actor mutex)

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquireGate() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func releaseGate() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
    /// Run `body` with exclusive access to this trunk's git index (serializes add+commit etc.).
    private func withGate<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquireGate()
        do { let r = try await body(); releaseGate(); return r }
        catch { releaseGate(); throw error }
    }

    // MARK: State

    /// Trunk checkouts already ensured this run (idempotence), keyed by trunk path.
    private var ensured: Set<String> = []
    /// `observed[session][path]` = the trunk blob sha the session last had for `path` — drives the
    /// on-grant re-ground decision (NVRSION §3.2). Absent path → `""`.
    private var observed: [SessionID: [String: String]] = [:]

    // MARK: Ensure the trunk worktree exists (NVRSION §2)

    /// Idempotently ensure `<repo>/.nucleic/trunk` is a worktree checked out on `trunkBranch`,
    /// forking it from `base` when the branch is new. Safe to call on every nvrsion session create.
    public func ensureTrunk(root: String, trunkPath: String, trunkBranch: String, base: String) async throws {
        if ensured.contains(trunkPath) { return }
        try await withGate {
            if ensured.contains(trunkPath) { return }
            let dotGit = (trunkPath as NSString).appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: dotGit) {
                ensured.insert(trunkPath)
                nvrsionLog.info("nvrsion ensureTrunk reuse path=\(trunkPath, privacy: .public)")
                return
            }
            let parent = (trunkPath as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            // Drop any stale worktree registration for this path before re-adding.
            _ = try? await git.run(["worktree", "prune"], in: root)
            let branchExists =
                (try? await git.run(["rev-parse", "--verify", "--quiet", "\(trunkBranch)^{commit}"], in: root))?.ok == true
            let args = branchExists
                ? ["worktree", "add", trunkPath, trunkBranch]
                : ["worktree", "add", trunkPath, "-b", trunkBranch, base]
            let res = try await git.run(args, in: root)
            guard res.ok else {
                nvrsionLog.error("nvrsion ensureTrunk FAILED path=\(trunkPath, privacy: .public) stderr=\(res.stderr, privacy: .public)")
                throw GitError.commandFailed(
                    command: "git " + args.joined(separator: " "), status: res.status, stderr: res.stderr)
            }
            ensured.insert(trunkPath)
            nvrsionLog.notice("nvrsion ensureTrunk created path=\(trunkPath, privacy: .public) branch=\(trunkBranch, privacy: .public) base=\(base, privacy: .public)")
        }
    }

    // MARK: Land one edit (NVRSION §3)

    /// Commit exactly `paths` (repo-relative) into the trunk as one path-scoped commit, attributed
    /// to `session`. Serialized; retries a few times if the agent's own git holds `.git/index.lock`.
    /// Returns `.landed`/`.noop` on success (lock may release), or `.failed` (lock kept).
    ///
    /// `prelandHook` (NVRSION §5), when set, runs on the edited files *before* the commit; a non-zero
    /// exit returns `.rejected` so the edit does **not** land (its content stays on disk, lock kept).
    /// The hook runs OUTSIDE the index gate (it only reads files), so a slow hook can't wedge other
    /// sessions' lands — only its own edit waits.
    public func land(
        trunkPath: String, session: SessionID, paths: [String], message: String,
        prelandHook: String? = nil
    ) async -> NvrLandResult {
        let specs = paths.filter { !$0.isEmpty }
        guard !specs.isEmpty else { return .noop }
        if let prelandHook {
            let (passed, output) = await runPrelandHook(prelandHook, trunkPath: trunkPath, paths: specs)
            if !passed {
                nvrsionLog.notice("nvrsion preland REJECT session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public)")
                return .rejected(output.isEmpty ? "pre-land check failed" : output)
            }
        }
        return await withGate {
            for attempt in 0..<3 {
                // Stage adds/mods/deletes scoped to these paths only — never another session's
                // in-flight file (the per-edit isolation that keeps trunk consistent).
                let add = try? await git.run(["add", "-A", "--"] + specs, in: trunkPath)
                let commit = try? await git.run(
                    ["-c", "commit.gpgsign=false", "commit", "-m", message,
                     "--trailer", "Nucleic-Session: \(session.rawValue)",
                     "--trailer", Self.coauthorTrailer, "--"] + specs,
                    in: trunkPath)
                guard let commit else {
                    if attempt < 2 { try? await Task.sleep(nanoseconds: 60_000_000); continue }
                    return .failed("git did not run")
                }
                if commit.ok {
                    let head = (try? await git.run(["rev-parse", "HEAD"], in: trunkPath))?
                        .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    await recordObserved(session: session, trunkPath: trunkPath, paths: specs)
                    nvrsionLog.notice("nvrsion land session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public) sha=\(head, privacy: .public)")
                    return .landed(sha: head)
                }
                let blob = commit.stdout + commit.stderr
                if blob.contains("nothing to commit") || blob.contains("no changes added") {
                    // The edit produced no net change vs HEAD (identical content) — fine.
                    await recordObserved(session: session, trunkPath: trunkPath, paths: specs)
                    return .noop
                }
                if blob.contains("index.lock") && attempt < 2 {
                    try? await Task.sleep(nanoseconds: 60_000_000); continue  // agent's git holds it; retry
                }
                _ = add
                nvrsionLog.error("nvrsion land FAILED session=\(session.rawValue, privacy: .public) paths=\(specs.joined(separator: ","), privacy: .public) stderr=\(commit.stderr, privacy: .public)")
                return .failed(commit.stderr)
            }
            return .failed("exhausted retries")
        }
    }

    // MARK: Launch crash-recovery (NVRSION §8)

    /// Ensure the trunk exists, then commit any uncommitted residue a crash mid-edit may have left
    /// on it (the agent wrote a file but the app died before the `.fileChange` landed it), so the
    /// trunk starts each run clean and nothing is silently lost. Best-effort — failures only log.
    public func recover(root: String, trunkPath: String, trunkBranch: String, base: String) async {
        do {
            try await ensureTrunk(root: root, trunkPath: trunkPath, trunkBranch: trunkBranch, base: base)
        } catch {
            nvrsionLog.error("nvrsion recover ensure-failed path=\(trunkPath, privacy: .public)")
            return
        }
        await withGate {
            let status = (try? await git.run(["status", "--porcelain"], in: trunkPath))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !status.isEmpty else { return }
            _ = try? await git.run(["add", "-A"], in: trunkPath)
            _ = try? await git.run(
                ["-c", "commit.gpgsign=false", "commit",
                 "-m", "nvrsion: recovered uncommitted work after restart",
                 "--trailer", "Nucleic-Recovery: 1",
                 "--trailer", Self.coauthorTrailer],
                in: trunkPath)
            nvrsionLog.notice("nvrsion recovered dirty trunk path=\(trunkPath, privacy: .public)")
        }
    }

    // MARK: Re-ground on grant (NVRSION §3.2)

    /// The nvrsion update-on-grant: did any of `files` move in the trunk since `session` last had
    /// them? `.clean` on first acquaintance (matching LOCKING §4.5: re-ground only fires when a file
    /// the session *already had* advanced), else `.changed` so the host tells the agent to re-read.
    public func regroundOnGrant(
        trunkPath: String, session: SessionID, files: [String]
    ) async -> LockUpdateResult {
        let specs = files.filter { !$0.isEmpty }
        guard !specs.isEmpty else { return .clean }
        return await withGate {
            var moved: [String] = []
            for f in specs {
                let cur = await blobSha(trunkPath: trunkPath, path: f)
                if let last = observed[session]?[f], last != cur { moved.append(f) }
                observed[session, default: [:]][f] = cur  // now the session has seen the current content
            }
            if moved.isEmpty { return .clean }
            nvrsionLog.notice("nvrsion reground session=\(session.rawValue, privacy: .public) files=\(moved.joined(separator: ","), privacy: .public)")
            return .changed(files: moved, diff: "")  // empty diff → the host's notice says "re-read"
        }
    }

    /// Forget a finished session's observed-sha state (called on release-all / lifecycle).
    public func forget(_ session: SessionID) {
        observed[session] = nil
    }

    // MARK: Promotion — trunk → base (NVRSION §6)

    /// Squash the trunk's accumulated work into the real `base` branch as one clean commit, run in
    /// the project's root checkout (which is on `base` and untouched by nvrsion agents). Then
    /// best-effort merge `base` back into the trunk so the next promotion is incremental. Conflicts
    /// (e.g. `base` edited outside the trunk) leave both branches untouched and are reported.
    public func promote(
        root: String, trunkPath: String, trunkBranch: String, base: String, message: String
    ) async -> NvrPromoteResult {
        await withGate {
            // The squash merges trunk INTO whatever `root` has checked out — require that to be `base`,
            // so we never land trunk work on the wrong branch.
            let onBranch = (try? await git.run(["rev-parse", "--abbrev-ref", "HEAD"], in: root))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard onBranch == base else {
                return .failed("root checkout is on \(onBranch ?? "?"), not \(base) — can't promote")
            }
            // Nothing to do when the trunk's content already equals base.
            if let diff = try? await git.run(["diff", "--quiet", base, trunkBranch], in: root), diff.status == 0 {
                return .nothingToPromote
            }
            let merge = try? await git.run(["merge", "--squash", trunkBranch], in: root)
            guard let merge else { return .failed("git did not run") }
            if !merge.ok {
                // Capture the conflicted paths, then reset (── --squash sets no MERGE_HEAD, so only a
                // hard reset is the true inverse, mirroring WorktreeManager.integrate).
                let conflicts = (try? await git.run(
                    ["diff", "--name-only", "--diff-filter=U"], in: root))?
                    .stdout.split(separator: "\n").map(String.init) ?? []
                _ = try? await git.run(["reset", "--hard", "HEAD"], in: root)
                nvrsionLog.error("nvrsion promote CONFLICT base=\(base, privacy: .public) files=\(conflicts.joined(separator: ","), privacy: .public)")
                return .conflicted(conflicts.isEmpty ? ["<unknown>"] : conflicts)
            }
            // --squash stages without committing; commit unless the squash was a no-op.
            if let staged = try? await git.run(["diff", "--cached", "--quiet"], in: root), staged.status == 0 {
                return .nothingToPromote
            }
            let commit = try? await git.run(
                ["-c", "commit.gpgsign=false", "commit", "-m", message,
                 "--trailer", "Nucleic-Promote: 1",
                 "--trailer", Self.coauthorTrailer],
                in: root)
            guard let commit, commit.ok else {
                _ = try? await git.run(["reset", "--hard", "HEAD"], in: root)
                return .failed(commit?.stderr ?? "commit failed")
            }
            let head = (try? await git.run(["rev-parse", "HEAD"], in: root))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Resync the trunk onto the new base so the next promotion squashes only NEW work
            // (advances the merge-base). Best-effort: skipped harmlessly if the trunk is dirty.
            _ = try? await git.run(["merge", base], in: trunkPath)
            nvrsionLog.notice("nvrsion promote base=\(base, privacy: .public) sha=\(head, privacy: .public)")
            return .promoted(sha: head)
        }
    }

    // MARK: Per-session promotion — ship one chat's work (NVRSION §6)

    /// Promote a **single session's** landed work from the trunk into the real `base` branch, so a
    /// finished chat can ship without waiting for the rest of the project's chats to fall quiet
    /// (NVRSION §6 per-session promotion; the deferred autoship-on-completion, now implemented).
    ///
    /// Run in the project's root checkout (on `base`). Collects exactly `session`'s trunk commits
    /// (`base..trunkBranch`) by the `Nucleic-Session` trailer each `land` stamped, oldest-first, and
    /// replays them onto `base` with `cherry-pick -n` so they **squash into one commit** — skipping
    /// every interleaved sibling's commit. Siblings' in-flight work stays on the trunk, and the trunk
    /// branch is never reset or rewritten, so the lock domain and re-ground state other sessions rely
    /// on are untouched (NVRSION §4, §7).
    ///
    /// Because nvrsion re-grounds every edit on the latest trunk content (NVRSION §0.3), a session's
    /// commits to a file it *alone* touched replay cleanly. The one case that can't is a session whose
    /// edit *depended on* an interleaved sibling's change to the **same** file: replaying it without
    /// the sibling's commit conflicts. That's reported as `.conflicted` (base left untouched, mirroring
    /// `promote`); the remedy is a whole-trunk `promote` (which carries both) or resolving on `base`.
    public func promoteSession(
        root: String, trunkPath: String, trunkBranch: String, base: String,
        session: SessionID, message: String
    ) async -> NvrPromoteResult {
        await withGate {
            // The cherry-picks land on whatever `root` has checked out — require that to be `base`,
            // so a session's work never lands on the wrong branch (mirrors `promote`).
            let onBranch = (try? await git.run(["rev-parse", "--abbrev-ref", "HEAD"], in: root))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard onBranch == base else {
                return .failed("root checkout is on \(onBranch ?? "?"), not \(base) — can't promote")
            }
            // No trunk branch yet (no session has landed) ⇒ nothing this chat could have shipped.
            let exists = (try? await git.run(
                ["rev-parse", "--verify", "--quiet", "\(trunkBranch)^{commit}"], in: root))?.ok == true
            guard exists else { return .nothingToPromote }

            // This session's commits ahead of base, oldest-first, by attribution trailer. The format
            // is `<sha>\t<comma-joined session trailers>`; a commit with no trailer (e.g. recovery)
            // yields an empty field and is skipped.
            let log = try? await git.run(
                ["log", "--reverse",
                 "--format=%H%x09%(trailers:key=Nucleic-Session,valueonly,separator=%x2C)",
                 "\(base)..\(trunkBranch)"], in: root)
            guard let log else { return .failed("git did not run") }
            let shas: [String] = log.stdout.split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { return nil }
                let owners = parts[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                return owners.contains(session.rawValue) ? String(parts[0]) : nil
            }
            guard !shas.isEmpty else { return .nothingToPromote }

            // Replay the session's commits onto base, accumulating without committing so they squash.
            // A conflict means this edit depended on an interleaved sibling's change to the same file
            // — roll back to a pristine base and report it (heavier flow, like a promote conflict).
            for sha in shas {
                let pick = try? await git.run(["cherry-pick", "-n", sha], in: root)
                if pick?.ok != true {
                    let conflicts = (try? await git.run(
                        ["diff", "--name-only", "--diff-filter=U"], in: root))?
                        .stdout.split(separator: "\n").map(String.init) ?? []
                    _ = try? await git.run(["reset", "--hard", "HEAD"], in: root)
                    _ = try? await git.run(["cherry-pick", "--quit"], in: root)  // clear any sequencer state
                    nvrsionLog.error("nvrsion promoteSession CONFLICT session=\(session.rawValue, privacy: .public) files=\(conflicts.joined(separator: ","), privacy: .public)")
                    return .conflicted(conflicts.isEmpty ? ["<unknown>"] : conflicts)
                }
            }
            // The replay can net to nothing (e.g. the session added then deleted a file, or only
            // touched content already at base) — clean up and report nothing-to-promote.
            if let staged = try? await git.run(["diff", "--cached", "--quiet"], in: root), staged.status == 0 {
                _ = try? await git.run(["reset", "--hard", "HEAD"], in: root)
                return .nothingToPromote
            }
            let commit = try? await git.run(
                ["-c", "commit.gpgsign=false", "commit", "-m", message,
                 "--trailer", "Nucleic-Promote: 1", "--trailer", "Nucleic-Session: \(session.rawValue)",
                 "--trailer", Self.coauthorTrailer],
                in: root)
            guard let commit, commit.ok else {
                _ = try? await git.run(["reset", "--hard", "HEAD"], in: root)
                return .failed(commit?.stderr ?? "commit failed")
            }
            let head = (try? await git.run(["rev-parse", "HEAD"], in: root))?
                .stdout.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Resync the trunk onto the new base so the session's now-shipped files stop reading as
            // pending and no later promote double-ships them. Best-effort and merge-based: skipped
            // harmlessly if the trunk has an in-flight (uncommitted) edit, so it never disturbs a
            // sibling session's work — the locking/notification path is left fully intact.
            _ = try? await git.run(["merge", base], in: trunkPath)
            nvrsionLog.notice("nvrsion promoteSession session=\(session.rawValue, privacy: .public) base=\(base, privacy: .public) sha=\(head, privacy: .public)")
            return .promoted(sha: head)
        }
    }

    // MARK: Integration status — does the trunk hold work to promote? (NVRSION §6)

    /// Whether the trunk carries work not yet in `base` — i.e. the explicit Integrate action would
    /// have something to promote. Mirrors `promote`'s fast-path gate (`git diff --quiet base trunk`,
    /// run in `root`): a non-zero exit means the trees differ, so there's work to integrate. Drives
    /// the sidebar's Integrate affordance — an up-arrow while there's work, a checkmark once the
    /// trunk is back in sync. Read-only (a ref-to-ref diff that never touches the index), so it
    /// needn't take the gate and can't stall a land. Best-effort: if the trunk branch doesn't exist
    /// yet — or git won't run — it reports `false` (nothing landed ⇒ nothing to integrate).
    public func hasPendingWork(root: String, trunkBranch: String, base: String) async -> Bool {
        let exists = (try? await git.run(
            ["rev-parse", "--verify", "--quiet", "\(trunkBranch)^{commit}"], in: root))?.ok == true
        guard exists else { return false }
        guard let diff = try? await git.run(["diff", "--quiet", base, trunkBranch], in: root)
        else { return false }
        return diff.status != 0  // non-zero ⇒ trunk differs from base ⇒ there's work to integrate
    }

    // MARK: Pre-land hook (NVRSION §5)

    /// How long a pre-land hook may run before it's killed and the edit rejected.
    public static let prelandTimeoutSeconds: TimeInterval = 10

    private enum HookOutcome: Sendable { case exited(Int32); case spawnFailed; case timedOut }

    /// Run `command` via `/bin/sh -c` on the host in the trunk dir, with the edited paths in
    /// `NUCLEIC_NVR_PATHS`. Returns whether it passed (exit 0 within the timeout) and its combined
    /// output (stderr+stdout) to feed back. A timeout or spawn failure counts as a failure.
    private func runPrelandHook(
        _ command: String, trunkPath: String, paths: [String]
    ) async -> (passed: Bool, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.currentDirectoryURL = URL(fileURLWithPath: trunkPath)
        var env = ProcessInfo.processInfo.environment
        env["NUCLEIC_NVR_PATHS"] = paths.joined(separator: " ")
        process.environment = env
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        async let outData = Self.readToEnd(outPipe.fileHandleForReading)
        async let errData = Self.readToEnd(errPipe.fileHandleForReading)

        // Wait for exit (handler set *before* run, GitRunner-style, so a fast exit isn't missed).
        let exitWait = Task { () -> HookOutcome in
            await withCheckedContinuation { (c: CheckedContinuation<HookOutcome, Never>) in
                process.terminationHandler = { c.resume(returning: .exited($0.terminationStatus)) }
                do { try process.run() } catch {
                    process.terminationHandler = nil
                    c.resume(returning: .spawnFailed)
                }
            }
        }
        let outcome = await withTaskGroup(of: HookOutcome.self) { group -> HookOutcome in
            group.addTask { await exitWait.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(Self.prelandTimeoutSeconds)); return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        let out = (String(decoding: await errData, as: UTF8.self)
            + String(decoding: await outData, as: UTF8.self))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch outcome {
        case .timedOut:
            process.terminate()
            return (false, "pre-land hook timed out after \(Int(Self.prelandTimeoutSeconds))s"
                + (out.isEmpty ? "" : "\n\(out)"))
        case .spawnFailed:
            return (false, "could not start pre-land hook")
        case .exited(let status):
            return (status == 0, out)
        }
    }

    private static func readToEnd(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning: (try? handle.readToEnd()) ?? Data()) }
        }
    }

    // MARK: Helpers

    private func recordObserved(session: SessionID, trunkPath: String, paths: [String]) async {
        for p in paths { observed[session, default: [:]][p] = await blobSha(trunkPath: trunkPath, path: p) }
    }

    /// The trunk's current blob sha for `path` (`""` if absent — deleted/untracked).
    private func blobSha(trunkPath: String, path: String) async -> String {
        let res = try? await git.run(["rev-parse", "--verify", "--quiet", "HEAD:\(path)"], in: trunkPath)
        guard let res, res.ok else { return "" }
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
