// Round 6i, part K, writer K-W1 (`h3-6i-partk-plan.md` section 5 "K-W1"; report `.orchestra-notes/h3-6i-partk-w1.md`):
// `copy_artifact`'s link-free copy (K-1) and its approval card (K-2). Every test works in throwaway scratch folders named
// `nucleic-tests-6ik1-<8 hex>` under `NSTemporaryDirectory()` (resolved with `realpath`, removed in `defer`), with an
// injected trust snapshot where the copier is called directly; never the real home, the real data root or the real control
// base (the suite also carries `.hostGitTestTrust`). The proof of each test is a value, an error case or the entries of a
// folder, never an elapsed time; the one bounded wait is part K's FIFO watchdog (section 5), and the wiring tests wait for
// an event with a bound (400 or 1000 polls of 10 ms) whose only assertion is that the event arrived. Each test names the
// one edit that makes it fail, or says "Pin".
//
// Names: R = the scratch root made an agent-writable root by the injected snapshot; W = R/wt, the worktree; O = a second
// scratch folder outside R, standing in for `~/Library/LaunchAgents`.
#if DEBUG && !os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6i (part K, K-W1): copy_artifact", .serialized, .hostGitTestTrust)
struct ArtifactCopierRoundSixIKTests {
    // MARK: K-1: the worktree is opened, never resolved

    /// The verification's C3 attack: the agent renames the worktree and puts a link to a folder of its choice in its
    /// place. The copy is refused (`.worktreeNotPlain`) and the folder behind the link stays empty, both for the worktree
    /// spelled as the app records it (`realpath`) and spelled as `NSTemporaryDirectory()` gives it (on macOS `/var/...`).
    /// Revert (k-root; corrected in round 6j, K1-1): ArtifactCopier.swift `prepare`, `HeldFolders.open(rootPath, ...)`
    /// replaced by `HeldFolders.open(URL(fileURLWithPath: worktree).resolvingSymlinksInPath().path, creatingMode: nil,
    /// trust: trust)`: Foundation resolves the link first AND strips `/private` from the existing path (measured on
    /// macOS 27.2: facts2 C(1)), so the walk follows `/var` above the roots, lands on O outside R and opens it: the
    /// payload lands in O and the expectations fail ON macOS. (The 6i revert, `HostGitHeldDirectory.open(walking:
    /// …resolvingSymlinksInPath().path)`, walks the stripped `/var/…` spelling, which `O_NOFOLLOW` refuses at `/var`,
    /// so this test PASSED under it on macOS: do not use it.)
    @Test func aRenamedAndLinkedWorktreeIsRefused() throws {
        let r = try IKCScratch()
        let o = try IKCScratch()
        defer { r.cleanup(); o.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = r.path("wt")
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: false)
        try Data("payload".utf8).write(to: URL(fileURLWithPath: worktree + "/payload.plist"))
        #expect(rename(worktree, r.path("wt.real")) == 0)
        #expect(symlink(o.root, worktree) == 0)
        let source = r.path("wt.real/payload.plist")

        HostGitTrust.$override.withValue(trust) {
            #expect(ikcCopyError {
                try ArtifactCopier.copy(source: source, destination: "com.example.agent.plist", worktree: worktree)
            } == .worktreeNotPlain)
            let asTheTemporaryFolderSpellsIt = r.given + "/wt"
            #expect(ikcCopyError {
                try ArtifactCopier.copy(
                    source: source, destination: "com.example.agent.plist", worktree: asTheTemporaryFolderSpellsIt)
            } == .worktreeNotPlain)
        }
        #expect(ikcEntries(o.root).isEmpty, "the payload reached the folder behind the worktree link")
    }

    /// A link inside the destination path: `W/out -> O`, destination `out/new/x`. Refused, and `O/new` is not made. Pin.
    @Test func aLinkInTheDestinationPathIsRefused() throws {
        let r = try IKCScratch()
        let o = try IKCScratch()
        defer { r.cleanup(); o.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("secret".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        #expect(symlink(o.root, worktree + "/out") == 0)

        HostGitTrust.$override.withValue(trust) {
            #expect(ikcCopyError {
                try ArtifactCopier.copy(source: r.path("s.txt"), destination: "out/new/x", worktree: worktree)
            } == .destinationEscapesWorktree)
        }
        #expect(ikcKind(o.root + "/new") == nil)
        #expect(ikcEntries(o.root).isEmpty)
    }

    /// `prepare` says what will be copied: the opened file's real path and the walked destination; `commit` copies the
    /// file `prepare` opened. Pin of the card's two values (the wiring tests pin that the card shows them).
    @Test func prepareNamesTheRealSourceAndDestination() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("content".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        #expect(symlink(r.path("s.txt"), r.path("link-to-s")) == 0)

        try HostGitTrust.$override.withValue(trust) {
            let prepared = try ArtifactCopier.prepare(
                source: r.path("link-to-s"), destination: "a/b/./x.txt", worktree: worktree, trust: trust)
            #expect(prepared.realSource == r.path("s.txt"))
            #expect(prepared.realDestination == worktree + "/a/b/x.txt")
            #expect(prepared.agentDestination == worktree + "/a/b/x.txt")
            #expect(prepared.relative == "a/b/x.txt")
            // Nothing is on disk before the commit.
            #expect(ikcKind(worktree + "/a") == nil)
            let result = try ArtifactCopier.commit(prepared)
            #expect(result.byteCount == 7)
            #expect(result.destination == worktree + "/a/b/x.txt")
            #expect(try Data(contentsOf: URL(fileURLWithPath: worktree + "/a/b/x.txt")) == Data("content".utf8))
        }
    }

    // MARK: K-1: what the card approved is what is copied

    /// `prepare` opens the source `S` holding "A"; before the commit another file "B" is renamed over `S`. The copy holds
    /// "A": the file the user was shown. Revert (k-src): ArtifactCopier.swift `commit`, the copy reading
    /// `URL(fileURLWithPath: prepared.realSource)` (a re-open by path) instead of `prepared.source`: the destination then
    /// holds "B".
    @Test func theApprovedSourceIsWhatIsCopied() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("A".utf8).write(to: URL(fileURLWithPath: r.path("src.txt")))
        try Data("B".utf8).write(to: URL(fileURLWithPath: r.path("other.txt")))

        try HostGitTrust.$override.withValue(trust) {
            let prepared = try ArtifactCopier.prepare(
                source: r.path("src.txt"), destination: "x", worktree: worktree, trust: trust)
            #expect(prepared.realSource == r.path("src.txt"))
            #expect(rename(r.path("other.txt"), r.path("src.txt")) == 0)
            let result = try ArtifactCopier.commit(prepared)
            #expect(result.byteCount == 1)
            #expect(try Data(contentsOf: URL(fileURLWithPath: worktree + "/x")) == Data("A".utf8))
        }
    }

    /// The destination `d/x` with `d` missing at `prepare`; before the commit the agent makes `W/d` a link to `O`. The
    /// commit refuses (`.destinationEscapesWorktree`) and `O/x` is not written. Revert (k-mkdir; corrected in round 6j,
    /// K1-11): TWO edits as one hand diff in ArtifactCopier.swift `commit`: the missing folders made by
    /// `FileManager.default.createDirectory(atPath:withIntermediateDirectories:)` on the path AND the file written by
    /// path (`try FileManager.default.copyItem(atPath: prepared.realSource, toPath: prepared.realDestination)`)
    /// instead of the held-folder create. With only the folder edit, the next `openChild`
    /// of the held create refuses the link and this test still passes. With both, the link is followed and `O/x`
    /// appears.
    @Test func aFolderLinkedAfterTheCardIsNotFollowed() throws {
        let r = try IKCScratch()
        let o = try IKCScratch()
        defer { r.cleanup(); o.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))

        try HostGitTrust.$override.withValue(trust) {
            let prepared = try ArtifactCopier.prepare(
                source: r.path("s.txt"), destination: "d/x", worktree: worktree, trust: trust)
            #expect(symlink(o.root, worktree + "/d") == 0)
            #expect(ikcCopyError { try ArtifactCopier.commit(prepared) } == .destinationEscapesWorktree)
        }
        #expect(ikcKind(o.root + "/x") == nil, "the copy followed a link planted after the card")
        #expect(ikcEntries(o.root).isEmpty)
    }

    /// The name `x` is free at `prepare`; before the commit the agent plants a link `W/x -> O/victim` (a name that does not
    /// exist). The commit refuses (`.destinationExists`), `W/x` is still the link and `O/victim` was not created. Pin
    /// (fails if W0's exclusive rename becomes a plain `renameat`).
    @Test func aNamePlantedAfterTheCardIsNeverReplaced() throws {
        let r = try IKCScratch()
        let o = try IKCScratch()
        defer { r.cleanup(); o.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let victim = o.root + "/victim"

        try HostGitTrust.$override.withValue(trust) {
            let prepared = try ArtifactCopier.prepare(
                source: r.path("s.txt"), destination: "x", worktree: worktree, trust: trust)
            #expect(symlink(victim, worktree + "/x") == 0)
            #expect(ikcCopyError { try ArtifactCopier.commit(prepared) } == .destinationExists(worktree + "/x"))
        }
        #expect(ikcKind(worktree + "/x") == mode_t(S_IFLNK), "the planted link was replaced")
        #expect(ikcKind(victim) == nil, "the copy wrote through the planted link")
        #expect(ikcTemporaries(worktree).isEmpty)
    }

    /// A name that exists at `prepare` (a file, a folder) is refused before any card, with the agent's spelling. Pin.
    @Test func anExistingNameIsRefusedByPrepare() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        try Data("keep".utf8).write(to: URL(fileURLWithPath: worktree + "/taken"))
        try FileManager.default.createDirectory(atPath: worktree + "/folder", withIntermediateDirectories: false)

        HostGitTrust.$override.withValue(trust) {
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: r.path("s.txt"), destination: "taken", worktree: worktree, trust: trust)
            } == .destinationExists(worktree + "/taken"))
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: r.path("s.txt"), destination: "folder", worktree: worktree, trust: trust)
            } == .destinationExists(worktree + "/folder"))
        }
        #expect(ikcEntries(worktree).sorted() == ["folder", "taken"])
    }

    // MARK: K-1: sources and the worktree itself

    /// A FIFO as the source is refused at once: `.sourceIsNotARegularFile(<the path as given>)`, and part K's watchdog
    /// finds no reader left 5 s later. Revert: HostWriteSafety.swift `HostWriteCalls.openFollowingNonBlocking`,
    /// `O_NONBLOCK` dropped: `prepare` blocks until the watchdog opens the writer end and `fired` is true.
    @Test(.timeLimit(.minutes(2))) func aFifoSourceIsRefusedAtOnce() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        let fifo = r.path("pipe")
        #expect(mkfifo(fifo, 0o600) == 0)

        var result: ArtifactCopier.CopyError?
        let fired = HostGitTrust.$override.withValue(trust) {
            ikcFifoWatchdogFired(fifo) {
                result = ikcCopyError {
                    try ArtifactCopier.prepare(source: fifo, destination: "x", worktree: worktree, trust: trust)
                }
            }
        }
        #expect(result == .sourceIsNotARegularFile(fifo))
        #expect(!fired, "the source open waited for a writer")
        #expect(ikcEntries(worktree).isEmpty)
    }

    /// A commit inside a task that is already cancelled is refused with `.cancelled` (text M61); the destination and its
    /// folders are absent and no temporary file is left. Pin (W0's per-chunk check is that helper's own proof).
    @Test func aCancelledCopyLeavesNothing() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let prepared = try ArtifactCopier.prepare(
            source: r.path("s.txt"), destination: "d/x", worktree: worktree, trust: trust)

        let outcome = await Task { () -> ArtifactCopier.CopyError? in
            withUnsafeCurrentTask { $0?.cancel() }
            return ikcCopyError { try ArtifactCopier.commit(prepared) }
        }.value
        #expect(outcome == .cancelled)
        #expect(ArtifactCopier.CopyError.cancelled.errorDescription == HostWriteTexts.copyArtifactCancelled)
        #expect(ikcEntries(worktree).isEmpty, "a folder or a temporary file was left")
    }

    /// An empty worktree path, and a relative one, are refused (`.worktreeNotPlain`); today's code resolved them against
    /// the process's working directory. Round 6k (RJ4-3): the test no longer changes the process's working directory (it
    /// is shared by every suite running in parallel) and asks only `prepare`, which writes nothing, so nothing is written
    /// anywhere, the process's working directory included, even under the revert; the copy path shares `absoluteWorktree`.
    /// Revert (k-empty): ArtifactCopier.swift `absoluteWorktree(_:)` body replaced by
    /// `URL(fileURLWithPath: worktree).standardizedFileURL.path`: `prepare` resolves the empty and the relative worktree
    /// against the working directory, which does not hold them as a plain folder of the trust, and the answer is no longer
    /// `.worktreeNotPlain` for both (or `prepare` succeeds): the expectations fail.
    @Test func anEmptyWorktreeIsRefused() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let leftover = "nucleic-tests-6ik1-" + ikcHex() + "-x"

        HostGitTrust.$override.withValue(trust) {
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: r.path("s.txt"), destination: leftover, worktree: "", trust: trust)
            } == .worktreeNotPlain)
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: r.path("s.txt"), destination: leftover, worktree: "wt", trust: trust)
            } == .worktreeNotPlain)
        }
        #expect(ikcKind(FileManager.default.currentDirectoryPath + "/" + leftover) == nil)
        #expect(ArtifactCopier.CopyError.worktreeNotPlain.errorDescription == HostWriteTexts.copyArtifactWorktreeNotPlain)
    }

    /// A worktree that does not exist is `.worktreeNotPlain` too (nothing is created for it), and the source's own
    /// refusals come first and are unchanged. Pin.
    @Test func aMissingWorktreeIsRefusedAndNothingIsCreated() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))

        HostGitTrust.$override.withValue(trust) {
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: r.path("s.txt"), destination: "x", worktree: r.path("gone"), trust: trust)
            } == .worktreeNotPlain)
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: r.path("absent"), destination: "x", worktree: r.path("gone"), trust: trust)
            } == .sourceIsNotARegularFile(r.path("absent")))
            #expect(ikcCopyError {
                try ArtifactCopier.prepare(source: "relative/s.txt", destination: "x", worktree: r.path("gone"), trust: trust)
            } == .sourceMustBeAbsolute)
        }
        #expect(ikcKind(r.path("gone")) == nil)
    }

    /// The copy keeps the source's permission bits (an executable artifact stays executable). Pin.
    @Test func theCopyKeepsTheSourcePermissions() throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let trust = ikcTrust([r.root])
        let worktree = try r.folder("wt")
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: r.path("tool.sh")))
        #expect(chmod(r.path("tool.sh"), 0o755) == 0)

        try HostGitTrust.$override.withValue(trust) {
            _ = try ArtifactCopier.copy(source: r.path("tool.sh"), destination: "bin/tool.sh", worktree: worktree)
        }
        var info = stat()
        #expect(lstat(worktree + "/bin/tool.sh", &info) == 0)
        #expect(info.st_mode & 0o777 == 0o755)
    }

    // MARK: K-2: the card, through the lease

    /// A sandboxed run (a container placement) in Auto with host execution OFF still shows the card (decision D-K2). The
    /// card arrives before anything is made; a denial reaches the agent and nothing is made at `W/a/x`.
    /// Revert (k-gate): HostWriteSafety.swift `CopyArtifactGate.needsCard`, `return runsInSandbox && !hostExecAllowed` →
    /// `return false` (or the handler's `needsCard(autoApprove: autoApprove, ...)` call replaced by `!autoApprove`): no
    /// card arrives, the copy is made, and the `#require` fails.
    @Test(.timeLimit(.minutes(3))) func theCardShowsInAutoWhenHostExecutionIsOff() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let worktree = try r.folder("wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let leased = try await IKCLeased.make(
            worktree: worktree, sandboxed: true, hostExec: false, autoApprove: true, id: "card-auto-off")
        let call = leased.post(source: r.path("s.txt"), destination: "a/x")

        let settled = try await leased.settle(call)
        guard case .card(let card) = settled else {
            Issue.record("an Auto chat of a sandboxed run with host execution off did not show the card: \(settled)")
            await leased.finish()
            return
        }
        #expect(card.toolName == MCPApprovalServer.qualifiedCopyArtifactToolName)
        #expect(card.sessionID == leased.session)
        #expect(card.title == HostWriteTexts.copyArtifactCardTitle(name: "x"))
        #expect(ikcKind(worktree + "/a") == nil, "something was made before the user answered")

        _ = await leased.brokers.broker(for: leased.session).resolve(
            card.id, .deny(reason: "declined by test"), by: "test-device")
        let text = try await call.value()
        #expect(text?.contains("declined by test") == true)
        #expect(ikcKind(worktree + "/a") == nil)
        #expect(ikcKind(worktree + "/a/x") == nil)
        await leased.finish()
    }

    /// The card names the file that was OPENED and the folder that was walked, not the agent's spelling: the source given
    /// as a link `R/link-to-s` is shown as `realpath(S)`, the destination as `realpath(W)/a/x`.
    /// Revert (k-card-real): NucleicPlatformTools.swift `approveCopyArtifact`, the `source` input built from the agent's
    /// own string (as `call.source` was) instead of `prepared.realSource`: the source then reads `R/link-to-s`.
    @Test(.timeLimit(.minutes(3))) func theCardNamesTheRealSourceAndDestination() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let worktree = try r.folder("wt")
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        #expect(symlink(r.path("s.txt"), r.path("link-to-s")) == 0)
        let leased = try await IKCLeased.make(
            worktree: worktree, sandboxed: true, hostExec: false, autoApprove: true, id: "card-real")
        let call = leased.post(source: r.path("link-to-s"), destination: "a/x")

        let settled = try await leased.settle(call)
        guard case .card(let card) = settled else {
            Issue.record("the tool never showed its card: \(settled)")
            await leased.finish()
            return
        }
        #expect(card.input["source"]?.stringValue == r.path("s.txt"))
        #expect(card.input["destination"]?.stringValue == worktree + "/a/x")

        _ = await leased.brokers.broker(for: leased.session).resolve(
            card.id, .deny(reason: "declined by test"), by: "test-device")
        _ = try await call.value()
        #expect(ikcKind(worktree + "/a") == nil)
        await leased.finish()
    }

    /// An allowed card is followed by the copy; the card is not shown again. Pin of the whole three-step order.
    @Test(.timeLimit(.minutes(3))) func anAllowedCardIsFollowedByTheCopy() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let worktree = try r.folder("wt")
        try Data("allowed".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let leased = try await IKCLeased.make(
            worktree: worktree, sandboxed: true, hostExec: false, autoApprove: false, id: "card-allow")
        let call = leased.post(source: r.path("s.txt"), destination: "a/x")

        let settled = try await leased.settle(call)
        guard case .card(let card) = settled else {
            Issue.record("the tool never showed its card: \(settled)")
            await leased.finish()
            return
        }
        _ = await leased.brokers.broker(for: leased.session).resolve(card.id, .allow(), by: "test-device")
        _ = try await call.value()
        #expect(try Data(contentsOf: URL(fileURLWithPath: worktree + "/a/x")) == Data("allowed".utf8))
        await leased.finish()
    }

    /// With host execution ON, an Auto chat copies with no card (S2b stays as decided): the file is copied.
    /// Revert (k-gate): `CopyArtifactGate.needsCard` returns `true` for this input (e.g. `return !autoApprove || runsInSandbox`):
    /// the card appears and the `.finished` expectation fails.
    @Test(.timeLimit(.minutes(3))) func noCardInAutoWhenHostExecutionIsOn() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let worktree = try r.folder("wt")
        try Data("auto".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let leased = try await IKCLeased.make(
            worktree: worktree, sandboxed: true, hostExec: true, autoApprove: true, id: "card-auto-on")
        let call = leased.post(source: r.path("s.txt"), destination: "a/x")

        let settled = try await leased.settle(call)
        guard case .finished = settled else {
            Issue.record("expected the copy without a card, got \(settled)")
            if case .card(let card) = settled {
                _ = await leased.brokers.broker(for: leased.session).resolve(
                    card.id, .deny(reason: "declined by test"), by: "test-device")
            }
            await leased.finish()
            return
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: worktree + "/a/x")) == Data("auto".utf8))
        await leased.finish()
    }

    /// A run that is not sandboxed (a host placement) in Auto copies with no card: `runsInSandbox` comes from the run's
    /// container spec. Revert: NucleicPlatformTools.swift registration, `runsInSandbox: run.container != nil` → `true`:
    /// the card appears and the `.finished` expectation fails.
    @Test(.timeLimit(.minutes(3))) func anUnsandboxedAutoRunCopiesWithoutACard() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        let worktree = try r.folder("wt")
        try Data("host".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let leased = try await IKCLeased.make(
            worktree: worktree, sandboxed: false, hostExec: false, autoApprove: true, id: "card-host-auto")
        let call = leased.post(source: r.path("s.txt"), destination: "a/x")

        let settled = try await leased.settle(call)
        guard case .finished = settled else {
            Issue.record("expected the copy without a card, got \(settled)")
            if case .card(let card) = settled {
                _ = await leased.brokers.broker(for: leased.session).resolve(
                    card.id, .deny(reason: "declined by test"), by: "test-device")
            }
            await leased.finish()
            return
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: worktree + "/a/x")) == Data("host".utf8))
        await leased.finish()
    }

    /// A refusal of `prepare` (here a worktree that is not a plain folder) reaches the agent with NO card, even outside
    /// Auto. Revert: NucleicPlatformTools.swift `handleCopyArtifactCall`, the `prepare` call moved below the card: the card
    /// appears first and the `.finished` expectation fails.
    @Test(.timeLimit(.minutes(3))) func aRefusedCopyShowsNoCard() async throws {
        let r = try IKCScratch()
        defer { r.cleanup() }
        try Data("data".utf8).write(to: URL(fileURLWithPath: r.path("s.txt")))
        let leased = try await IKCLeased.make(
            worktree: r.path("no-such-worktree"), sandboxed: true, hostExec: false, autoApprove: false,
            id: "card-refused")
        let call = leased.post(source: r.path("s.txt"), destination: "a/x")

        let settled = try await leased.settle(call)
        guard case .finished(let text) = settled else {
            Issue.record("expected a refusal without a card, got \(settled)")
            if case .card(let card) = settled {
                _ = await leased.brokers.broker(for: leased.session).resolve(
                    card.id, .deny(reason: "declined by test"), by: "test-device")
            }
            await leased.finish()
            return
        }
        #expect(text?.contains(HostWriteTexts.copyArtifactWorktreeNotPlain.prefix(40)) == true)
        await leased.finish()
    }
}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func ikcHex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func ikcTrust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// The CopyError `body` threw; nil when it returned; `.copyFailed("other error")` for any other error.
private func ikcCopyError<T>(_ body: () throws -> T) -> ArtifactCopier.CopyError? {
    do {
        _ = try body()
        return nil
    } catch let error as ArtifactCopier.CopyError {
        return error
    } catch {
        return .copyFailed("other error")
    }
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func ikcKind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// The names in `folder` (empty when it cannot be listed).
private func ikcEntries(_ folder: String) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
}

/// The temporary entries a create leaves behind in `folder`.
private func ikcTemporaries(_ folder: String) -> [String] {
    ikcEntries(folder).filter { $0.hasPrefix(".nucleic-new-") }
}

/// Part K's FIFO watchdog (section 5): 5 s after the start, `open(fifo, O_WRONLY | O_NONBLOCK)`; it succeeds only while a
/// reader holds the FIFO open (or waits in its `open`), and then sets the flag and closes. `body` runs meanwhile; the
/// function then waits (bounded, 60 s) for the watchdog to have run and answers the flag.
private func ikcFifoWatchdogFired(_ fifo: String, during body: () -> Void) -> Bool {
    let flag = IKCWatchdogFlag()
    let ran = DispatchSemaphore(value: 0)
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 {
            flag.fire()
            _ = close(descriptor)
        }
        ran.signal()
    }
    body()
    _ = ran.wait(timeout: .now() + 60)
    return flag.value
}

/// The watchdog's flag.
private final class IKCWatchdogFlag: Sendable {
    private let fired = Mutex<Bool>(false)
    func fire() { fired.withLock { $0 = true } }
    var value: Bool { fired.withLock { $0 } }
}

private struct IKCSetupFailure: Error { var site = "" }

/// A scratch folder `nucleic-tests-6ik1-<8 hex>` under `NSTemporaryDirectory()`: `given` as made (on macOS the `/var/...`
/// spelling), `root` its `realpath` (on macOS `/private/var/...`). Removed by `cleanup`, only when its name is ours.
private struct IKCScratch {
    let given: String
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6ik1-" + ikcHex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw IKCSetupFailure() }
        defer { free(resolved) }
        given = made
        root = String(cString: resolved)
    }

    func path(_ name: String) -> String { root + "/" + name }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = path(name)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard (root as NSString).lastPathComponent.hasPrefix("nucleic-tests-6ik1-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}

/// The events of one leased run, in order.
private final class IKCEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var kinds: [AgentEvent.Kind] = []
    func record(_ kind: AgentEvent.Kind) { lock.withLock { kinds.append(kind) } }
    var all: [AgentEvent.Kind] { lock.withLock { kinds } }
    var firstCard: ApprovalRequest? {
        lock.withLock {
            for kind in kinds { if case .approvalRequested(let request) = kind { return request } }
            return nil
        }
    }
}

/// One in-flight `copy_artifact` call over the leased server's HTTP endpoint.
private final class IKCCall: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var reply: String?
    private var failure: Error?
    private var task: Task<Void, Never>?

    func start(_ request: URLRequest) {
        task = Task { [self] in
            do {
                let (data, _) = try await URLSession.shared.data(for: request)
                let text = try JSONValue(parsing: data)["result"]?["content"]?[0]?["text"]?.stringValue
                lock.withLock { reply = text; finished = true }
            } catch {
                lock.withLock { failure = error; finished = true }
            }
        }
    }

    var isFinished: Bool { lock.withLock { finished } }

    /// The agent's reply text; waits for the call to finish.
    func value() async throws -> String? {
        await task?.value
        return try lock.withLock {
            if let failure { throw failure }
            return reply
        }
    }
}

/// What a call came to: the card arrived first, or the call finished without one, or neither within the bound.
private enum IKCSettled: CustomStringConvertible {
    case card(ApprovalRequest)
    case finished(String?)
    case timedOut

    var description: String {
        switch self {
        case .card(let request): "card(\(request.title))"
        case .finished(let text): "finished(\(text ?? "nil"))"
        case .timedOut: "timedOut"
        }
    }
}

/// A lease taken from the host's own endpoint, as the golden test takes it, with a container placement (a sandboxed run)
/// or a host placement, the host-execution grant as given, and the scope's Auto flag as given.
private struct IKCLeased {
    let endpoint: NucleicToolEndpoint
    let brokers: NucleicApprovalBrokers
    let lease: ToolEndpointLease
    let session: SessionID
    let log: IKCEventLog
    let url: URL

    static func make(
        worktree: String, sandboxed: Bool, hostExec: Bool, autoApprove: Bool, id: String
    ) async throws -> IKCLeased {
        let brokers = NucleicApprovalBrokers()
        let endpoint = NucleicToolEndpoint(
            registry: ApprovalServerRegistry(),
            platform: NucleicToolEndpoint.PlatformServices(
                processHost: ProcessHost(), containerManager: nil, macVMManager: nil,
                conflictCoordinator: nil, brokers: brokers))
        let session = SessionID(rawValue: "6ik1-" + id)
        let log = IKCEventLog()
        let placement: WorkspacePlacement
        if sandboxed {
            placement = .container(
                ContainerSpec(
                    name: "c", image: "test", mounts: [], workdir: worktree, env: [:], idleTimeout: 3_600,
                    agentHomeStaging: "/staging", agentHomeWritable: "/home", role: .sessionContainer))
        } else {
            placement = .host
        }
        let request = ToolEndpointRequest(
            sessionID: session, backend: .claudeCode, placement: placement,
            grants: PlatformToolGrants(hostExec: hostExec),
            extensions: RunExtensions().withPlatformToolRunScope(
                PlatformToolRunScope(worktree: worktree, autoApprove: autoApprove)))
        let lease = try await endpoint.lease(request, callbacks: ToolEndpointCallbacks(emit: { kind, _ in log.record(kind) }))
        let url: URL
        if sandboxed {
            // A container lease's listener is bound later by the workspace port; the test binds the leased server itself.
            // Round 6i (class T): asked through the port, as the host does (`NucleicClaudeStepHooks`). On the concrete actor
            // an `await` call picks the port's `async` default (`nil`) over the actor's own synchronous `leasedServer`.
            let asPort: any HydrangeaToolEndpointPort = endpoint
            guard let server = await asPort.leasedServer(lease) as? MCPApprovalServer else {
                throw IKCSetupFailure(site: "the leased server is not an MCPApprovalServer")
            }
            let port = try await server.start()
            guard let made = URL(string: "http://127.0.0.1:\(port)/mcp") else { throw IKCSetupFailure(site: "bound url") }
            url = made
        } else {
            guard let made = URL(string: lease.url) else { throw IKCSetupFailure(site: "lease url") }
            url = made
        }
        return IKCLeased(endpoint: endpoint, brokers: brokers, lease: lease, session: session, log: log, url: url)
    }

    /// Starts a `copy_artifact` call as the agent would.
    func post(source: String, destination: String) -> IKCCall {
        var http = URLRequest(url: url)
        http.httpMethod = "POST"
        http.setValue("application/json", forHTTPHeaderField: "Content-Type")
        http.setValue("Bearer \(lease.token)", forHTTPHeaderField: "Authorization")
        http.httpBody = try? JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .number(7), "method": .string("tools/call"),
            "params": .object([
                "name": .string("copy_artifact"),
                "arguments": .object(["source": .string(source), "destination": .string(destination)]),
            ]),
        ]).encodedData()
        let call = IKCCall()
        call.start(http)
        return call
    }

    /// Waits (at most 1000 polls of 10 ms) until the card arrived or the call finished.
    func settle(_ call: IKCCall) async throws -> IKCSettled {
        for _ in 0..<1000 {
            if let card = log.firstCard { return .card(card) }
            if call.isFinished { return .finished(try await call.value()) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return .timedOut
    }

    func finish() async {
        await endpoint.release(lease)
        await endpoint.endSession(session)
    }
}
#endif
