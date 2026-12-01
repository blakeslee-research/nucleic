import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Round 6j, writer 6j-W0 (plan `h3-6j-plan.md`, section 6 "6j-W0" (g); reviews S6i-2, S6i-3, S6i-6, S6i-7; decisions H3-D208,
// H3-D209; the supervisor's addendum P3 (host-run wins in `make` and in `merging` alike)):
// - H3-D209: the case-fold-only scalars (final sigma and its eight companions) are one key with their folds.
// - H3-D208: a root above the firmlink point (`/System/Volumes/Data`, `/System`, ...) also holds the short names.
// - S6i-6: a real, existing nested project under the other name of its folder reaches the exempt filter and is not exempt.
// - S6i-7: "outermost" compares the folded key's length.
// - P3: the host-run hashes follow the project ids that hold them (`HostGitTrustSnapshot.hostRunHolders`).
// Scratch folders are `nucleic-tests-6j0-<8 hex>` under the system temporary folder, removed in `defer`; nothing touches the
// real home, data root or control base (the snapshots are built by value from scratch paths).

#if DEBUG && !os(Windows)
@Suite("Host git trust spelling, round 6j", .hostGitTestTrust)
struct HostGitTrustSpellingRoundSixJTests {
    // MARK: H3-D209, case folding

    /// Final sigma and sigma are one key (a case-insensitive APFS treats them as one name), as are the other symbol forms
    /// whose case fold differs from their lower-case mapping. Round 6k (H3-D214): the micro sign and U+1C80 too. Round 6l
    /// (RK1-1): the dotless i is NOT merged with i (APFS keeps two entries), as in round 6j.
    /// Revert that fails it (row j-fold-sigma): HostPathBytes.swift, `apfsFoldKey`: the `else if let folded =
    /// caseFoldOnly(scalar) { … }` branch removed.
    @Test func finalSigmaAndSigmaAreOneKey() {
        #expect(HostPathBytes.apfsFoldKey("a\u{3C2}") == HostPathBytes.apfsFoldKey("a\u{3C3}"))
        #expect(HostPathBytes.apfsFoldKey("\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C2}") == HostPathBytes.apfsFoldKey("\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C3}"))
        // Each of the nine: the scalar and its fold.
        for (scalar, folded) in [
            (0x3C2, 0x3C3), (0x3D0, 0x3B2), (0x3D1, 0x3B8), (0x3D5, 0x3C6), (0x3D6, 0x3C0), (0x3F0, 0x3BA),
            (0x3F1, 0x3C1), (0x3F5, 0x3B5), (0x345, 0x3B9),
            // Round 6k (class T, H3-D214; RJ5-5): the micro sign and the first Cyrillic form of U+1C80-U+1C88.
            (0xB5, 0x3BC), (0x1C80, 0x432),
        ] as [(UInt32, UInt32)] {
            let left = String(Character(Unicode.Scalar(scalar)!))
            let right = String(Character(Unicode.Scalar(folded)!))
            #expect(HostPathBytes.apfsFoldKey("n" + left) == HostPathBytes.apfsFoldKey("n" + right), "U+\(String(scalar, radix: 16))")
            #expect(HostPathBytes.caseFoldOnly(Unicode.Scalar(scalar)!) == Unicode.Scalar(folded)!)
        }
        #expect(HostPathBytes.caseFoldOnly("a") == nil && HostPathBytes.caseFoldOnly("\u{3C3}") == nil)
        // The dotless i is not merged with i: APFS keeps two entries (measured). Round 6k turned this line to `==` (the full
        // fold reached it); round 6l (RK1-1) turned it back, with its own arm in `apfsFoldKey`.
        #expect(HostPathBytes.apfsFoldKey("\u{131}") != HostPathBytes.apfsFoldKey("i"))
        // Not merged: ordinary different letters.
        #expect(HostPathBytes.apfsFoldKey("\u{3C3}") != HostPathBytes.apfsFoldKey("\u{3C4}"))
        // The old keys are unchanged: ASCII, `ſ`, canonical equivalence.
        #expect(HostPathBytes.apfsFoldKey("Projects") == HostPathBytes.apfsFoldKey("project\u{17F}"))
        #expect(HostPathBytes.apfsFoldKey("\u{E9}") == HostPathBytes.apfsFoldKey("E\u{301}"))
        // Through a containment question: a root spelled with the final sigma holds the name spelled with the sigma.
        let roots = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6j0/\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C2}"],
            exemptCommonDirectories: [])
        #expect(roots.isInsideAgentWritableRoot("/Users/u-6j0/\u{39B}\u{3CC}\u{3B3}\u{3BF}\u{3C3}/B"))
    }

    // MARK: H3-D208, a root above the firmlink point

    /// A root at an ancestor of the firmlink point holds the short names of the folders below it too (strings only, so it
    /// also runs on Linux). Roots `/System/Volumes/Data` and `/System` hold `/Users/u/B` as well as the long name; a root
    /// that is not above an entry does not.
    /// Revert that fails it (row j-fold-ancestor): HostGitTypes.swift, `HostGitTrustRootIndex.init`: the `for alias in
    /// HostPathBytes.firmlinkAliases(ofRootKey: key) { … }` loop removed (the aliases are not indexed).
    @Test func aRootAboveTheFirmlinkPointHoldsBothNames() {
        func snapshot(_ roots: [String]) -> HostGitTrustSnapshot {
            HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
        }
        for root in ["/System/Volumes/Data", "/System", "/System/Volumes", "/system/volumes/DATA"] {
            let held = snapshot([root])
            #expect(held.isInsideAgentWritableRoot("/System/Volumes/Data/Users/u/B"), "\(root)")
            #expect(held.isInsideAgentWritableRoot("/Users/u/B"), "\(root)")
            #expect(held.isInsideAgentWritableRoot("/Users"), "\(root)")
            #expect(held.isInsideAgentWritableRoot("/private/var/folders/x"), "\(root)")
            #expect(held.isInsideAgentWritableRoot("/usr/local/bin"), "\(root)")
            #expect(held.isInsideAgentWritableRoot("/System/Library/Caches/c"), "\(root)")
            // Strictly inside: the root's own key is another one.
            #expect(held.isNestedInAnotherRoot("/Users/u/B"), "\(root)")
            #expect(held.outermostAgentWritableRoot(containing: "/Users/u/B") == root, "\(root)")
            // Not below an entry of the list: not held.
            #expect(!held.isInsideAgentWritableRoot("/Other/x"), "\(root)")
            #expect(!held.isInsideAgentWritableRoot("/Usersx/x"), "\(root)")
        }
        // A root only above `usr/local` holds `/usr/local/…` and not `/usr/bin`.
        let usr = snapshot(["/System/Volumes/Data/usr"])
        #expect(usr.isInsideAgentWritableRoot("/usr/local/bin"))
        #expect(!usr.isInsideAgentWritableRoot("/usr/bin"))
        // A root below the firmlink point, or elsewhere, gains no alias.
        #expect(!snapshot(["/System/Volumes/Data/Users/u/A"]).isInsideAgentWritableRoot("/Users/u/B"))
        #expect(!snapshot(["/Library"]).isInsideAgentWritableRoot("/Users/u/B"))
        // The aliases themselves: the root key `/system/volumes/data` gives every entry; `/` and the empty key give none.
        let aliases = HostPathBytes.firmlinkAliases(ofRootKey: Array("/system/volumes/data".utf8))
        #expect(aliases.count == HostPathBytes.firmlinkedEntries.count)
        #expect(aliases.contains(Array("/users".utf8)) && aliases.contains(Array("/usr/local".utf8)))
        #expect(HostPathBytes.firmlinkAliases(ofRootKey: Array("/".utf8)).isEmpty)
        #expect(HostPathBytes.firmlinkAliases(ofRootKey: []).isEmpty)
        #expect(HostPathBytes.firmlinkAliases(ofRootKey: Array("/system/volumes/datax".utf8)).isEmpty)
        // The owners' union asks the same index: a directory one snapshot exempts is not exempt when another snapshot's root
        // is above the firmlink point, whichever name the directory is spelled with.
        let exempting = HostGitTrustSnapshot(
            recordedCommonDirectories: ["/Users/u-6j0/P/.git"], agentWritableRoots: [],
            exemptCommonDirectories: ["/Users/u-6j0/P/.git"])
        let union = HostGitTrustOwners.union([exempting, snapshot(["/System/Volumes/Data"])])
        #expect(union.exemptCommonDirectories.isEmpty)
    }

    // MARK: S6i-6, real folders through the exempt filter

    /// A non-sandboxed project that EXISTS, nested in a sandboxed one under the other name of its folder, is recorded and
    /// then filtered out of the exempt set (its git runs hardened), in both namings. macOS only: `/System/Volumes/Data` is
    /// the firmlink of the boot volume. Unlike round 6i's string-only test, B exists, so it reaches the exempt filter
    /// (an absent B was dropped as "missing below a root" before it).
    /// Revert that fails it (row j-fold-exempt, the same edit as i-fold): HostPathBytes.swift, `containmentKey`: `return
    /// PathKey(bytes: Array(rest))` → `return PathKey(bytes: folded)` (B is then outside every root and exempt).
    @Test func anExistingNestedProjectUnderTheDataNameIsNotExempt() throws {
        #if os(macOS)
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let a = try scratch.directory("A")
        let b = try scratch.directory("A/B")
        let long = "/System/Volumes/Data"
        try #require(FileManager.default.fileExists(atPath: long + a), "the firmlink name of the scratch folder does not exist")
        for (sandboxedRoot, nestedRoot) in [(a, long + b), (long + a, b)] {
            let boxed = Project(
                name: "A", rootPath: sandboxedRoot, defaultBranch: "main", sandbox: ProjectSandbox(enabled: true))
            let nested = Project(name: "B", rootPath: nestedRoot, defaultBranch: "main", sandbox: nil)
            let snapshot = HostGitTrustSnapshot.make(projects: [boxed, nested], controlBase: control, sessionsRoot: sessions)
            // B was recorded (it reached the filter) ...
            #expect(snapshot.recordedCommonDirectories.contains { $0.hasSuffix("/B/.git") }, "\(snapshot.recordedCommonDirectories)")
            // ... and is not exempt, in either spelling of its common directory.
            #expect(snapshot.exemptCommonDirectories.isEmpty, "\(sandboxedRoot) / \(nestedRoot): \(snapshot.exemptCommonDirectories)")
            #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: nestedRoot + "/.git"))
            #expect(snapshot.isInsideAgentWritableRoot(nestedRoot))
        }
        #endif
    }

    // MARK: S6i-7, the outermost root

    /// Of the roots that hold a path, the outermost is the one with the SHORTEST FOLDED KEY, not the one whose spelling has
    /// the fewest bytes: `/System/Volumes/Data/Users/u` is 20 bytes longer than `/Users/u/A` but holds it.
    /// Pin (the old 6h test `theOutermostRootIsTheOldFilterThenMin` keeps the equal-key tie-breaks).
    /// Revert that fails it (no row, a pin): HostGitTypes.swift, `outermostRoot`: compare `roots[left].utf8.count` first.
    @Test func theOutermostRootIsChosenByItsKey() {
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6j0/A", "/System/Volumes/Data/Users/u-6j0"],
            exemptCommonDirectories: [])
        #expect(trust.outermostAgentWritableRoot(containing: "/Users/u-6j0/A/x") == "/System/Volumes/Data/Users/u-6j0")
        let reversed = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/System/Volumes/Data/Users/u-6j0", "/Users/u-6j0/A"],
            exemptCommonDirectories: [])
        #expect(reversed.outermostAgentWritableRoot(containing: "/Users/u-6j0/A/x") == "/System/Volumes/Data/Users/u-6j0")
        // A path under the inner root only gets the inner one.
        let separate = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/Users/u-6j0/A", "/System/Volumes/Data/Users/u-6j1"],
            exemptCommonDirectories: [])
        #expect(separate.outermostAgentWritableRoot(containing: "/Users/u-6j0/A/x") == "/Users/u-6j0/A")
    }

    // MARK: P3, host-run wins; hashes leave with the project that held them

    /// A repository shared by a project whose chats run on the Mac and a sandboxed one keeps its host-run hash in `make`
    /// AND in `merging`, whichever project is merged last: the hash decides whether a text hands a git command to an agent,
    /// and the agent of the unsandboxed project would run it with the user's rights. `merging` equals `make` over the union.
    /// Revert that fails it (row j-hostrun-merge; a two-hunk edit, HostGitTypes.swift, `build`): restore `sandboxedHere`
    /// (the `else { sandboxedHere.formUnion(hashes) }` arm of the `chatsRunOnHost` test) and replace the holder block
    /// and the `hostRun` line by `let hostRun = priorHostRun.subtracting(sandboxedHere).union(hostRunHere)`.
    @Test func aHostRunProjectKeepsItsHashWhenASandboxedOneOnTheSameRepositoryIsMerged() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let fixture = try Fixture(scratch)
        let plain = fixture.project("plain")
        let boxed = fixture.project("boxed", sandboxed: true)
        #expect(plain.id != boxed.id && plain.rootPath == boxed.rootPath)

        // One call: host-run wins.
        let together = fixture.make([plain, boxed])
        #expect(together.hostRunRepositoryHashes.contains(fixture.hash))
        // Both orders of merging.
        let hostRunFirst = fixture.make([plain]).merging(projects: [boxed])
        #expect(hostRunFirst.hostRunRepositoryHashes.contains(fixture.hash))
        let sandboxedFirst = fixture.make([boxed])
        #expect(!sandboxedFirst.hostRunRepositoryHashes.contains(fixture.hash))
        #expect(sandboxedFirst.merging(projects: [plain]).hostRunRepositoryHashes.contains(fixture.hash))
        // A merge of the sandboxed project alone, given after another repository's project: still kept.
        let other = fixture.project("other", at: "other")
        let mixed = fixture.make([plain]).merging(projects: [other, boxed])
        #expect(mixed.hostRunRepositoryHashes.contains(fixture.hash))
        #expect(mixed.hostRunRepositoryHashes.contains(fixture.hash(of: "other")))
        // The same set as `make` over the union, in every order.
        #expect(hostRunFirst.hostRunRepositoryHashes == together.hostRunRepositoryHashes)
        #expect(fixture.make([boxed]).merging(projects: [plain]).hostRunRepositoryHashes == together.hostRunRepositoryHashes)
    }

    /// The host-run project of the two turns its sandbox on (the same `Project` value, as the app keeps a project's id):
    /// the hash leaves, because nobody runs that repository on the Mac any more. With a second host-run project on the
    /// repository that was not given to the merge, it stays.
    /// Revert that fails it (row j-hostrun-leave): HostGitTypes.swift, `build`: `let remaining = ids.subtracting(given)` →
    /// `let remaining = ids` (a hash never leaves in a merge).
    @Test func aHashLeavesWhenTheProjectThatHeldItTurnsItsSandboxOn() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let fixture = try Fixture(scratch)
        let plain = fixture.project("plain")
        let boxed = fixture.project("boxed", sandboxed: true)
        var turnedOn = plain
        turnedOn.sandbox = ProjectSandbox(enabled: true)

        let before = fixture.make([plain, boxed])
        #expect(before.hostRunRepositoryHashes.contains(fixture.hash))
        let after = before.merging(projects: [turnedOn])
        #expect(!after.hostRunRepositoryHashes.contains(fixture.hash))
        #expect(after.hostRunHolders[fixture.hash] == nil)
        // The same through the app's real path: base roots added first, then the merge.
        let viaFixedRoots = before.addingFixedRoots(["/nucleic-tests-6j0-fixed-\(scratch.hex)"]).merging(projects: [turnedOn])
        #expect(!viaFixedRoots.hostRunRepositoryHashes.contains(fixture.hash))

        // A second host-run project on the repository, not given to the merge, keeps the hash.
        let second = fixture.project("second")
        let two = fixture.make([plain, second])
        #expect(two.hostRunHolders[fixture.hash] == [plain.id, second.id])
        let one = two.merging(projects: [turnedOn])
        #expect(one.hostRunRepositoryHashes.contains(fixture.hash))
        #expect(one.hostRunHolders[fixture.hash] == [second.id])
        // And it leaves when the second one turns its sandbox on as well.
        var secondOn = second
        secondOn.sandbox = ProjectSandbox(enabled: true)
        #expect(!one.merging(projects: [secondOn]).hostRunRepositoryHashes.contains(fixture.hash))
    }

    /// A prior snapshot with a hash and no recorded holder (built without ids) cannot know whether another project still
    /// runs the repository on the Mac: a merge of a sandboxed project on that repository keeps the hash.
    /// Revert that fails it (row j-hostrun-noholder): HostGitTypes.swift, `build`: the final `filter { … }` →
    /// `filter { !boxedHashes.contains($0) }` with the given sandboxed projects' hashes (the old subtraction).
    @Test func aHashWithNoRecordedHolderNeverLeavesInAMerge() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let fixture = try Fixture(scratch)
        let prior = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [], exemptCommonDirectories: [],
            hostRunRepositoryHashes: [fixture.hash])
        #expect(prior.hostRunHolders.isEmpty)
        let boxed = fixture.project("boxed", sandboxed: true)
        let merged = prior.merging(projects: [boxed])
        #expect(merged.hostRunRepositoryHashes.contains(fixture.hash))
        // Not even when a project with the same id was once host-run elsewhere: no holder is recorded for this hash.
        var turnedOn = fixture.project("plain")
        turnedOn.sandbox = ProjectSandbox(enabled: true)
        #expect(prior.merging(projects: [turnedOn]).hostRunRepositoryHashes.contains(fixture.hash))
        // `initial` starts with no hash and no holder.
        let initial = HostGitTrustSnapshot.initial(controlBase: fixture.control, sessionsRoot: fixture.sessions)
        #expect(initial.hostRunRepositoryHashes.isEmpty && initial.hostRunHolders.isEmpty)
    }

    /// The owners' union carries the holders: after a union, the project that turns its sandbox on still makes its hash
    /// leave, and a hash another snapshot's project still holds stays.
    /// Revert that fails it (row j-hostrun-union): HostGitTrust.swift, `union`: `hostRunHolders: holders` removed from the
    /// `withCommonDirectories` call (the union has no holders, so the hash never leaves in a merge).
    @Test func theUnionKeepsTheHoldersSoThatAHashStillLeaves() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let fixture = try Fixture(scratch)
        let plain = fixture.project("plain")
        let other = fixture.project("other", at: "other")
        var turnedOn = plain
        turnedOn.sandbox = ProjectSandbox(enabled: true)

        let left = fixture.make([plain])
        let right = fixture.make([other])
        let union = HostGitTrustOwners.union([left, right])
        #expect(union.hostRunRepositoryHashes == left.hostRunRepositoryHashes.union(right.hostRunRepositoryHashes))
        #expect(union.hostRunHolders[fixture.hash] == [plain.id])
        #expect(union.hostRunHolders[fixture.hash(of: "other")] == [other.id])
        let after = union.merging(projects: [turnedOn])
        #expect(!after.hostRunRepositoryHashes.contains(fixture.hash), "the holders were not merged by the union")
        #expect(after.hostRunRepositoryHashes.contains(fixture.hash(of: "other")))
        // The same holder in two snapshots: its id set is the union, and one of them turning off is not enough.
        let both = HostGitTrustOwners.union([fixture.make([plain]), fixture.make([fixture.project("second")])])
        #expect(both.hostRunHolders[fixture.hash]?.count == 2)
        #expect(both.merging(projects: [turnedOn]).hostRunRepositoryHashes.contains(fixture.hash))
        // One snapshot: returned as it is.
        #expect(HostGitTrustOwners.union([left]).hostRunHolders == left.hostRunHolders)
    }

    /// The holders survive every path that builds a snapshot, are not part of `==`, and are part of `hasSameBytes` (a
    /// write that changes only who holds a hash must not be skipped by the owners' table).
    /// Revert that fails it (row j-hostrun-bytes): HostGitTypes.swift, `hasSameBytes`: the `&& hostRunHolders ==
    /// other.hostRunHolders` line removed.
    @Test func theHoldersSurviveEveryPathAndCountAsBytes() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let fixture = try Fixture(scratch)
        let plain = fixture.project("plain")
        let made = fixture.make([plain])
        let holders = made.hostRunHolders
        #expect(holders[fixture.hash] == [plain.id])
        // `addingFixedRoots` (a root added: a new snapshot; none added: the same one), `withCommonDirectories`, `merging`.
        #expect(made.addingFixedRoots(["/nucleic-tests-6j0-more-\(scratch.hex)"]).hostRunHolders == holders)
        #expect(made.addingFixedRoots([]).hostRunHolders == holders)
        #expect(made.withCommonDirectories(recorded: [], exempt: []).hostRunHolders == holders)
        #expect(made.withCommonDirectories(recorded: [], exempt: [], hostRunRepositoryHashes: []).hostRunHolders == holders)
        #expect(made.merging(projects: []).hostRunHolders == holders)
        #expect(made.merging(projects: [fixture.project("boxed", sandboxed: true)]).hostRunHolders == holders)
        // Not part of `==`; part of `hasSameBytes`.
        let rebuilt = HostGitTrustSnapshot(
            recordedCommonDirectories: made.recordedCommonDirectories, agentWritableRoots: made.agentWritableRoots,
            exemptCommonDirectories: made.exemptCommonDirectories, hostRunRepositoryHashes: made.hostRunRepositoryHashes,
            hostRunHolders: [fixture.hash: [plain.id, fixture.project("second").id]])
        #expect(rebuilt == made)
        #expect(!rebuilt.hasSameBytes(as: made))
        #expect(made.hasSameBytes(as: made))
    }

    // MARK: H3-D188, the route key

    /// A refusal that carries no repository carries `routeKey(forWorkTree:)`; a work tree outside every agent-writable
    /// folder is in no sandbox's mounts, so its text names no command, while one inside keeps the agent route.
    /// Round 6k (class T, inverted by H3-D216; RJ5-1): the withheld form shows the route key's own text M96
    /// (`outsideAgentFoldersRouteText`), not M68, in the refusal and in the banner; and the snapshot still answers
    /// "withhold" for the key (`agentsRunOnHost`), which callers that only ask that question rely on.
    /// Revert that fails it (row j-route-nohash): HostGitTypes.swift, `agentsRunOnHost`: the
    /// `repositoryHash == HostGitRefusal.outsideAgentFoldersRouteKey ||` part removed (the `agentsRunOnHost` expectation
    /// fails; since H3-D216 the texts take the key's branch of `withAgentRoute` first). Row k-route-text (the key's
    /// branch of `withAgentRoute` removed) fails it too (M68 shows).
    @Test func aHostRunProjectsMovedWorktreeGetsNoCommand() throws {
        let scratch = try Scratch6j0()
        defer { scratch.remove() }
        let rooted = try scratch.directory("sandboxed-root")
        let moved = try scratch.directory("outside/chat-wt")
        // A `.git` file naming a missing admin folder: the moved chat folder of M3.
        try "gitdir: \(scratch.base)/outside/missing-admin\n".write(
            toFile: moved + "/.git", atomically: true, encoding: .utf8)
        let snapshot = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: [rooted], exemptCommonDirectories: [])
        HostGitTrust.$override.withValue(snapshot) {
            let outside = HostGitRefusal.routeKey(forWorkTree: moved)
            #expect(outside == HostGitRefusal.outsideAgentFoldersRouteKey)
            #expect(snapshot.agentsRunOnHost(repositoryHash: outside))
            let withheld = HostGitRefusal.location(.pointerMismatch, repositoryHash: outside).description
            #expect(withheld.contains(HostGitRefusal.outsideAgentFoldersRouteText))   // round 6k: was M68 (H3-D216)
            #expect(!withheld.contains(HostGitRefusal.agentRouteWithheld))
            #expect(!withheld.contains(HostGitRefusal.agentCommandLead))
            #expect(!withheld.contains("`git"))
            #expect(!withheld.contains(HostGitRefusal.agentSandboxReason))
            // A work tree inside a root keeps the route, and so does no key at all.
            let inside = HostGitRefusal.routeKey(forWorkTree: rooted + "/wt")
            #expect(inside == nil)
            #expect(HostGitRefusal.location(.pointerMismatch, repositoryHash: inside).description.contains("`git worktree repair`"))
            #expect(HostGitRefusal.location(.pointerMismatch, repositoryHash: nil).description.contains("`git worktree repair`"))
            // The banner path asks the same question of the notice's work tree when it carries no common directory.
            let banner = AppStore.hostGitNoticeText(
                HostGitNotice(kind: .locationRefused, commonDirectory: nil, workTree: moved, redactedKeys: [],
                              verb: "status", detail: "pointer-mismatch"),
                projectName: "Demo", isNucleicControlled: false)
            // Round 6k (class T, inverted by H3-D216): M96, not M68.
            #expect(banner.contains(HostGitRefusal.outsideAgentFoldersRouteText) && !banner.contains("`git"))
            #expect(!banner.contains(HostGitRefusal.agentRouteWithheld))
            let insideBanner = AppStore.hostGitNoticeText(
                HostGitNotice(kind: .locationRefused, commonDirectory: nil, workTree: rooted + "/wt", redactedKeys: [],
                              verb: "status", detail: "pointer-mismatch"),
                projectName: "Demo", isNucleicControlled: false)
            #expect(insideBanner.contains("`git worktree repair`"))
        }
    }

    // MARK: Helpers

    /// Two projects' worth of folders under one scratch root, the control base and the sessions root, and the hash the
    /// texts ask with for a project at `repo`.
    private struct Fixture {
        let scratch: Scratch6j0
        let control: String
        let sessions: String

        init(_ scratch: Scratch6j0) throws {
            self.scratch = scratch
            control = try scratch.directory("control")
            sessions = try scratch.directory("sessions")
            try scratch.directory("repo")
            try scratch.directory("other")
        }

        var hash: String { hash(of: "repo") }

        func hash(of name: String) -> String {
            HostGitNotices.repositoryHash(commonDirectory: scratch.base + "/" + name + "/.git")
        }

        /// A project at `repo` (or at `at`), sandboxed or not; every call makes a new project id.
        func project(_ name: String, at folder: String = "repo", sandboxed: Bool = false) -> Project {
            Project(
                name: name, rootPath: scratch.base + "/" + folder, defaultBranch: "main",
                sandbox: sandboxed ? ProjectSandbox(enabled: true) : nil)
        }

        func make(_ projects: [Project]) -> HostGitTrustSnapshot {
            HostGitTrustSnapshot.make(projects: projects, controlBase: control, sessionsRoot: sessions)
        }
    }
}

/// A fresh folder `nucleic-tests-6j0-<8 hex>` under the system temporary directory, by its real path.
private struct Scratch6j0 {
    let base: String
    let hex: String

    init() throws {
        hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6j0-\(hex)")
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw CocoaError(.fileNoSuchFile) }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = base + "/" + relative
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
}
#endif
