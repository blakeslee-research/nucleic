// Part B of H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.2, 3.5 and 5.3 B): the location rule, the
// trust snapshot's union and the quarantine set. Fixtures are made by a real `git init` and `git worktree add` in a fresh
// temporary directory, run directly through `Process` (never through `GitRunner`, which belongs to part D), with the
// temporary directory registered as an agent-writable root through an injected snapshot. The file uses links and FIFOs,
// so it is POSIX only.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

// MARK: - Suite 1: needs parts A and B only

@Suite("Host git location resolver and trust (part B)")
struct HostGitLocationResolverTests {
    // MARK: Steps 3 to 5

    @Test func linkedWorktreeResolvesToRecordedCommonDir() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
        // The same worktree with its common directory not recorded: refused (step 4 inside a root).
        #expect(resolve(layout.worktree, trustSnapshot(roots: [layout.root])) == .failure(.pointerMismatch))
    }

    @Test func foreignPointerRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        // Another repository inside the same root, with a real worktree whose admin directory the forged pointer names;
        // its back-link is rewritten to the forged worktree, so only the recorded set can refuse it.
        let other = layout.root + "/o"
        try Fixture.repository(at: other)
        try Fixture.worktree(of: other, at: layout.root + "/wt/ow", branch: "ow")
        let foreignAdmin = other + "/.git/worktrees/ow"
        let forged = try layout.scratch.directory("q/wt/forged")
        try writeText("gitdir: \(foreignAdmin)\n", to: forged + "/.git")
        try writeText(forged + "/.git\n", to: foreignAdmin + "/gitdir")

        #expect(resolve(forged, layout.trust) == .failure(.pointerMismatch))
        let both = trustSnapshot(recorded: [layout.common, other + "/.git"], roots: [layout.root])
        #expect(resolve(forged, both) == located(HostGitLocation(
            workTree: forged, gitDirectory: foreignAdmin, commonDirectory: other + "/.git", isLinkedWorktree: true)))
    }

    @Test func commondirMismatchRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let elsewhere = try layout.scratch.directory("q/elsewhere/.git")
        try writeText(elsewhere + "\n", to: layout.admin + "/commondir")
        #expect(resolve(layout.worktree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func dotGitFifoRefusedWithoutBlocking() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let tree = try layout.scratch.directory("q/wt/fifo")
        try makeFIFO(tree + "/.git")
        // A FIFO where a pointer file is read (`<T>/commondir`): the bounded read must not block on it either.
        try removeEntry(layout.admin + "/commondir")
        try makeFIFO(layout.admin + "/commondir")

        let watchdog = Watchdog<[Result<HostGitLocation?, HostGitLocationRefusal>]>()
        let trust = layout.trust
        let worktree = layout.worktree
        Thread.detachNewThread {
            watchdog.finish([resolve(tree, trust), resolve(worktree, trust)])
        }
        let results = watchdog.wait(seconds: 10)
        #expect(results != nil, "the resolver blocked on a FIFO for 10 seconds")
        let expected: [Result<HostGitLocation?, HostGitLocationRefusal>] = [
            .failure(.gitEntryNotRegular), .failure(.pointerMismatch),
        ]
        #expect(results == expected)
    }

    // MARK: Section 3.5.4: the after-call check

    // MARK: M1 of review 2: the identity re-checks what the check accepted

    /// A swap between the runner's `resolve` and its later `identity(of:)` (the runner awaits in between): the identity
    /// refuses instead of recording the swapped entry as the baseline, and `resolve` run now refuses the same swap.
    @Test func identityRefusesASwapAfterTheCheck() throws {
        let swaps: [(name: String, alsoMain: Bool, apply: (Layout) throws -> Void)] = [
            ("the common directory replaced by a link", true, { layout in
                try FileManager.default.moveItem(atPath: layout.common, toPath: layout.repo + "/.git-real")
                try makeLink(layout.common, to: layout.repo + "/.git-real")
            }),
            ("the admin directory replaced by a link", false, { layout in
                try FileManager.default.moveItem(atPath: layout.admin, toPath: layout.scratch.path("moved-admin"))
                try makeLink(layout.admin, to: layout.scratch.path("moved-admin"))
            }),
            ("the work tree replaced by a link", false, { layout in
                try FileManager.default.moveItem(atPath: layout.worktree, toPath: layout.root + "/wt/w1-away")
                try makeLink(layout.worktree, to: layout.root + "/wt/w1-away")
            }),
            ("a folder above the work tree replaced by a link", false, { layout in
                try FileManager.default.moveItem(atPath: layout.root + "/wt", toPath: layout.root + "/wt-real")
                try makeLink(layout.root + "/wt", to: layout.root + "/wt-real")
            }),
            ("a folder above the common directory replaced by a link", true, { layout in
                try FileManager.default.moveItem(atPath: layout.repo, toPath: layout.root + "/r-real")
                try makeLink(layout.repo, to: layout.root + "/r-real")
            }),
            ("the admin directory's commondir rewritten", false, { layout in
                let elsewhere = try layout.scratch.directory("q/elsewhere/.git")
                try writeText(elsewhere + "\n", to: layout.admin + "/commondir")
            }),
            ("the admin directory's back-link rewritten", false, { layout in
                try writeText(layout.root + "/wt/other/.git\n", to: layout.admin + "/gitdir")
            }),
            ("a commondir planted in the common directory", true, { layout in
                try writeText(".\n", to: layout.common + "/commondir")
            }),
            ("refs replaced by a link", true, { layout in
                try FileManager.default.moveItem(atPath: layout.common + "/refs", toPath: layout.scratch.path("aside-refs"))
                try makeLink(layout.common + "/refs", to: layout.scratch.path("aside-refs"))
            }),
            ("config replaced by a link", true, { layout in
                try FileManager.default.moveItem(
                    atPath: layout.common + "/config", toPath: layout.scratch.path("aside-config"))
                try makeLink(layout.common + "/config", to: layout.scratch.path("aside-config"))
            }),
        ]
        for (name, alsoMain, apply) in swaps {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation), "\(name): before")
            #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "\(name): before")
            try apply(layout)
            #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) == nil, "\(name)")
            #expect(resolve(layout.worktree, layout.trust) != located(layout.linkedLocation), "\(name): resolve")
            if alsoMain {
                #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "\(name), main checkout")
                #expect(resolve(layout.repo, layout.trust) != located(layout.mainLocation), "\(name): resolve, main")
            }
        }
    }

    // MARK: M3 of review 2: `ls-remote` is located like any verb

    // MARK: Step 5a: the common directory's children

    // MARK: Fix round 2, item 1: the names git writes by name (step 5b; the git-writes drill's option (i))

    /// (c) M4 of review 2: the reflogs and the refs of the branch `HEAD` names, and the stash's, have real directories on
    /// the way and a regular file or nothing at the end; `<G>/logs` is a real directory and `<G>/logs/HEAD` a regular
    /// file. git appends through a link at a reflog (the drill; seen again on 2.47.3 for `logs/refs/heads/main`).
    @Test func reflogAndBranchPathsChecked() throws {
        let cases: [(path: String, kind: Planted, main: Bool, linked: Bool)] = [
            ("C/logs/HEAD", .linkToFile, true, false),
            ("C/logs/refs/heads/main", .linkToFile, true, false),
            ("C/logs/refs/heads/main", .fifo, true, false),
            ("C/logs/refs/heads/w1", .danglingLink, false, true),
            ("C/refs/heads/w1", .linkToFile, false, true),
            ("C/refs/heads/main", .directory, true, false),
            ("C/logs/refs", .linkToDirectory, true, true),
            ("C/logs/refs/heads", .linkToDirectory, true, true),
            ("C/refs/heads", .linkToDirectory, true, true),
            ("C/refs/stash", .danglingLink, true, true),
            ("C/logs/refs/stash", .linkToFile, true, true),
            ("T/logs/HEAD", .linkToFile, false, true),
            ("T/logs", .linkToDirectory, false, true),
        ]
        for (path, kind, main, linked) in cases {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            try plant(kind, at: layout.path(path), in: layout.scratch)
            guard let results = resolveBothWithoutBlocking(layout) else {
                Issue.record("\(path): the resolver blocked for 10 seconds")
                continue
            }
            #expect(results.main == (main ? .failure(.linkBelowRoot) : located(layout.mainLocation)), "\(path): main")
            #expect(results.linked == (linked ? .failure(.linkBelowRoot) : located(layout.linkedLocation)),
                    "\(path): linked")
            if main { #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "\(path): main") }
            if linked { #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) == nil, "\(path): linked") }
        }
    }

    // MARK: Fix round 2, item 2: the alternates file (M3 of review 5)

    /// `<C>/objects/info/alternates` is absent or holds no entry by git's own reading; anything else refuses, read without
    /// following a link and without blocking.
    @Test func alternatesHoldingAnEntryRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let other = layout.scratch.path("out/other")
        try Fixture.repository(at: other)
        let file = layout.common + "/objects/info/alternates"
        for content in ["", "\n", "# a comment\n\n#another\n", "#no newline at the end"] {
            try writeText(content, to: file)
            #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "no entry")
            #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation), "no entry")
            #expect(HostGitLocationResolver.identity(of: layout.mainLocation) != nil, "no entry")
        }
        // An entry as git reads one (checked on 2.47.3: absolute, relative to the object folder, C-quoted, after a
        // comment); a line of white space or a lone carriage return is an entry too.
        let entries = [
            other + "/.git/objects\n", "../../../../out/other/.git/objects\n", "\"\(other)/.git/objects\"\n",
            "# comment\n\(other)/.git/objects\n", " \(other)/.git/objects\n", "#c\r\n\r\n", "x",
        ]
        // Round 6d (item 2; honest-use review T1): an entry is its own case, `sharedObjectStore` (M23, was
        // `linkBelowRoot`); a link, a FIFO, a folder or an oversize file below stays `linkBelowRoot`.
        for content in entries {
            try writeText(content, to: file)
            #expect(resolve(layout.repo, layout.trust) == .failure(.sharedObjectStore), "an entry")
            #expect(resolve(layout.worktree, layout.trust) == .failure(.sharedObjectStore), "an entry")
            #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "an entry")
        }
        try removeEntry(file)
        for kind in [Planted.linkToFile, .danglingLink, .fifo, .directory] {
            let planted = try plant(kind, at: file, in: layout.scratch)
            let results = resolveBothWithoutBlocking(layout)
            #expect(results != nil, "\(kind): the resolver blocked for 10 seconds")
            #expect(results?.main == .failure(.linkBelowRoot), "\(kind)")
            #expect(results?.linked == .failure(.linkBelowRoot), "\(kind)")
            try planted.restore()
        }
        // Over the bounded read (4096 bytes), comments only: refused.
        try writeText(String(repeating: "# padding\n", count: 500), to: file)
        #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "oversize")
        try removeEntry(file)
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
    }

    // MARK: Fix round 3, item 2: step 5b only inside a root; a linked `hooks` allowed

    // MARK: Fix round 4 (delta review 2): D1 names in another letter case

    // MARK: Fix round 4: D2 to D4, the ref `HEAD` names

    /// D2: the current branch's loose ref file holding `ref: <other>` makes git update the other branch and append to its
    /// reflog (measured on 2.47.3: a link at `logs/refs/heads/y` received the commit's line). Refused, with or without the
    /// link; a packed branch (no loose file) is fine; the branch made symbolic during the call is a change.
    @Test func symbolicBranchRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try Git.run(["branch", "y"], in: layout.repo)
        try writeText("ref: refs/heads/y\n", to: layout.common + "/refs/heads/x")
        try writeText("ref: refs/heads/x\n", to: layout.common + "/HEAD")
        // Round 6d (item 2, delta review 6 R6-3): still refused (an accepted loss for the honest alias), now with its own
        // case and text, `symbolicBranch` (M21), was `linkBelowRoot`.
        #expect(resolve(layout.repo, layout.trust) == .failure(.symbolicBranch), "symbolic branch")
        #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "symbolic branch")
        try plant(.linkToFile, at: layout.path("C/logs/refs/heads/y"), in: layout.scratch)
        #expect(resolve(layout.repo, layout.trust) == .failure(.symbolicBranch), "symbolic branch and a link at its target")
        // In a linked worktree: `T/HEAD` on `w1`, `C/refs/heads/w1` symbolic.
        try writeText("ref: refs/heads/y\n", to: layout.common + "/refs/heads/w1")
        #expect(resolve(layout.worktree, layout.trust) == .failure(.symbolicBranch), "linked")

        let packed = try Layout()
        defer { packed.scratch.remove() }
        try Git.run(["pack-refs", "--all"], in: packed.repo)
        #expect(!exists(packed.common + "/refs/heads/main"), "the branch is packed")
        #expect(resolve(packed.repo, packed.trust) == located(packed.mainLocation), "a packed branch")
        #expect(resolve(packed.worktree, packed.trust) == located(packed.linkedLocation), "a packed branch")
        let identity = try #require(HostGitLocationResolver.identity(of: packed.mainLocation))
        try writeText("ref: refs/heads/w1\n", to: packed.common + "/refs/heads/main")
        #expect(HostGitLocationResolver.change(after: packed.mainLocation, since: identity) == .commonChildIdentity)
    }

    // MARK: Fix round 4: D5, every ref and reflog for the verbs that update other refs

    // MARK: Fix round 5b: the identity is told the call; names outside ASCII in refs and worktrees

    // MARK: Fix round 4: D6, `objects/info` and `objects/pack`

    // MARK: Fix round 4: D7, N1 and N9

    // MARK: Fix round 3, item 3: comparisons against recorded directories fold

    // MARK: Fix round 2, item 3: the spelling of a path

    /// S2 of review 2, the walk's part: a prefix spelled like an agent-writable root in another letter case counts as
    /// inside it, so a link below it is refused, not followed. On a case-insensitive volume the variant is the root
    /// itself; on a case-sensitive one it is another folder, and the walk is only stricter.
    @Test func linkBelowACaseVariantOfARootRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let variant = layout.scratch.path("Q")
        if !Volume.foldsCase(in: layout.scratch) {
            try FileManager.default.createDirectory(atPath: variant, withIntermediateDirectories: false)
        }
        try makeLink(variant + "/lnk", to: layout.repo)
        #expect(resolve(variant + "/lnk", layout.trust) == .failure(.pointerMismatch))
        #expect(HostGitLocationResolver.linkFreePath(variant + "/lnk", trust: layout.trust) == nil)
    }

    // MARK: Step 3: the link-free walk

    @Test func worktreeReplacedByLinkBeforeCallRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let other = layout.root + "/o"
        try Fixture.repository(at: other)
        try Fixture.worktree(of: other, at: layout.root + "/wt/ow", branch: "ow")
        let headBefore = try String(contentsOfFile: other + "/.git/HEAD", encoding: .utf8)
        let trust = trustSnapshot(recorded: [layout.common, other + "/.git"], roots: [layout.root])

        try FileManager.default.moveItem(atPath: layout.worktree, toPath: layout.root + "/wt/w1-away")
        try makeLink(layout.worktree, to: layout.root + "/wt/ow")
        #expect(resolve(layout.worktree, trust) == .failure(.pointerMismatch))
        #expect(HostGitLocationResolver.checkWorkTree(layout.worktree, trust: trust) == .failure(.pointerMismatch))
        #expect(try String(contentsOfFile: other + "/.git/HEAD", encoding: .utf8) == headBefore)
    }

    @Test func intermediateDirectoryLinkRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try FileManager.default.moveItem(atPath: layout.root + "/wt", toPath: layout.root + "/wt-real")
        try makeLink(layout.root + "/wt", to: layout.root + "/wt-real")
        #expect(resolve(layout.worktree, layout.trust) == .failure(.pointerMismatch))
    }

    // MARK: Layouts and scopes

    // MARK: Section 3.2: the union of owners

    @Test func unionKeepsEveryLiveOwner() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let first = TrustOwner()
        let second = TrustOwner()
        let a = scratch.path("a/.git")
        let b = scratch.path("b/.git")
        HostGitTrust.publish(trustSnapshot(recorded: [a], roots: [scratch.path("ra")]), by: first)
        HostGitTrust.publish(trustSnapshot(recorded: [b], roots: [scratch.path("rb")]), by: second)
        withExtendedLifetime((first, second)) {
            let current = HostGitTrust.current
            #expect(current.recordedCommonDirectories.isSuperset(of: [a, b]))
            #expect(current.agentWritableRoots.contains(scratch.path("ra")))
            #expect(current.agentWritableRoots.contains(scratch.path("rb")))
        }
        // A publish replaces only that owner's snapshot.
        HostGitTrust.publish(trustSnapshot(recorded: [], roots: [scratch.path("ra")]), by: first)
        withExtendedLifetime((first, second)) {
            let current = HostGitTrust.current
            #expect(!current.recordedCommonDirectories.contains(a))
            #expect(current.recordedCommonDirectories.contains(b))
        }
    }

    // MARK: Section 3.10: the quarantine set

}

// MARK: - Suite 2: waits for part C (the snapshot's LOG2 line goes through `HostGitNotices`)

@Suite("Host git location resolver, after part C")
struct HostGitLocationResolverAfterPartCTests {
    /// Reaches part A's `HostGitTrustSnapshot.make`, which logs LOG2 `verb=snapshot reason=root-is-link` through part C's
    /// `HostGitNotices.log` and `repositoryHash`.
    @Test func controlProjectRootLinkRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let real = scratch.path("out/real")
        try Fixture.repository(at: real)
        let project = control + "/proj"
        try makeLink(project, to: real)

        let snapshot = HostGitTrustSnapshot.make(
            projects: [Project(name: "proj", rootPath: project, defaultBranch: "main")],
            controlBase: control, sessionsRoot: sessions)
        #expect(!snapshot.recordedCommonDirectories.contains(project + "/.git"))
        #expect(!snapshot.recordedCommonDirectories.contains(real + "/.git"))
        #expect(resolve(project, snapshot) == .failure(.pointerMismatch))
    }

    /// S6 of review 2: a `merge` whose transform raced newer publishes never writes its stale result over them. The race is
    /// driven without concurrency: the merged project has a link below a root, so every run of the merge's transform logs
    /// LOG2 through the capture, and the capture's clock publishes a newer snapshot for the same owner, three times.
    @Test func staleMergeNeverOverwritesNewerPublish() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("q")
        let target = try scratch.directory("target")
        try makeLink(root + "/lnk", to: target)
        let owner = TrustOwner()
        let newer = (1...3).map { trustSnapshot(roots: [root, scratch.path("newer-\($0)")]) }
        let publisher = InterleavedPublisher(owner: owner, snapshots: newer)
        HostGitTrust.publish(trustSnapshot(roots: [root]), by: owner)

        let capture = HostGitLogCapture(now: {
            publisher.publishNext()
            return Date()
        })
        HostGitNotices.$testCapture.withValue(capture) {
            HostGitTrust.merge(
                projects: [Project(name: "linked", rootPath: root + "/lnk/p", defaultBranch: "main")], by: owner)
        }
        withExtendedLifetime(owner) {
            #expect(publisher.published == 3, "the interleaving did not happen")
            // The last publish's root survives the merge (with the forced third write it was lost).
            #expect(HostGitTrust.current.agentWritableRoots.contains(scratch.path("newer-3")))
            #expect(HostGitTrust.current.agentWritableRoots.contains(root))
        }
    }
}

// MARK: - Suite 3: waits for part D (the runner), and through it every app part but J

// MARK: - Private helpers

private struct FixtureError: Error, CustomStringConvertible {
    let description: String
}

/// A fresh temporary directory, canonical (`realpath`), removed by `remove()`.
private struct Scratch {
    let base: String

    init() throws {
        TestProcessGuards.install()  // integration round 5a: the developer-free git settings (assigned item a)
        let raw = FileManager.default.temporaryDirectory
            .appendingPathComponent("hostgit-b-" + UUID().uuidString, isDirectory: true).path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw FixtureError(description: "realpath failed") }
        defer { free(resolved) }
        base = String(cString: resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let full = path(relative)
        try FileManager.default.createDirectory(atPath: full, withIntermediateDirectories: true)
        return full
    }
}

/// Real git, run directly (not through `GitRunner`), with no system or global config and no hooks.
private enum Git {
    static func run(_ args: [String], in directory: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "git", "-c", "user.name=Nucleic Test", "-c", "user.email=test@nucleic.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main",
        ] + args
        process.currentDirectoryURL = URL(fileURLWithPath: directory)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_TERMINAL_PROMPT"] = "0"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw FixtureError(description: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
        }
    }
}

private enum Fixture {
    /// `git init` and one empty commit at `root`.
    static func repository(at root: String) throws {
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        try Git.run(["init", "-q", "-b", "main", root], in: root)
        try Git.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: root)
    }

    /// `git worktree add -b <branch> <path>`; the admin directory is `<root>/.git/worktrees/<last component of path>`.
    static func worktree(of root: String, at path: String, branch: String) throws {
        try Git.run(["worktree", "add", "-q", "-b", branch, path], in: root)
    }
}

/// The common fixture: an agent-writable root `Q` = `<scratch>/q`, a recorded repository `Q/r`, and its linked worktree
/// `Q/wt/w1` (the worktree base `Q/wt`).
private struct Layout {
    let scratch: Scratch
    let root: String
    let repo: String
    let worktree: String

    var common: String { repo + "/.git" }
    var admin: String { common + "/worktrees/w1" }
    var trust: HostGitTrustSnapshot { trustSnapshot(recorded: [common], roots: [root]) }
    var mainLocation: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }
    var linkedLocation: HostGitLocation {
        HostGitLocation(workTree: worktree, gitDirectory: admin, commonDirectory: common, isLinkedWorktree: true)
    }

    /// `"C/<relative>"` below the common directory, `"T/<relative>"` below the admin directory.
    func path(_ place: String) -> String {
        let relative = String(place.dropFirst(2))
        return (place.hasPrefix("T/") ? admin : common) + "/" + relative
    }

    init() throws {
        scratch = try Scratch()
        do {
            root = try scratch.directory("q")
            repo = root + "/r"
            worktree = root + "/wt/w1"
            try Fixture.repository(at: repo)
            try Fixture.worktree(of: repo, at: worktree, branch: "w1")
        } catch {
            scratch.remove()
            throw error
        }
    }
}

private final class TrustOwner: Sendable {}

/// Publishes the next of `snapshots` for `owner` on each call until none is left: the newer write that lands while
/// another update's transform runs (S6).
private final class InterleavedPublisher: @unchecked Sendable {
    private let lock = NSLock()
    private let owner: TrustOwner
    private var remaining: [HostGitTrustSnapshot]
    private var count = 0

    init(owner: TrustOwner, snapshots: [HostGitTrustSnapshot]) {
        self.owner = owner
        remaining = snapshots
    }

    var published: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func publishNext() {
        lock.lock()
        let next = remaining.isEmpty ? nil : remaining.removeFirst()
        lock.unlock()
        guard let next else { return }
        HostGitTrust.publish(next, by: owner)
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// Collects the resolver's results on another thread; `wait(seconds:)` waits on a condition with a deadline.
private final class Watchdog<Value>: @unchecked Sendable {
    private let condition = NSCondition()
    private var results: Value?

    func finish(_ values: Value) {
        condition.lock()
        results = values
        condition.broadcast()
        condition.unlock()
    }

    func wait(seconds: TimeInterval) -> Value? {
        let deadline = Date().addingTimeInterval(seconds)
        condition.lock()
        defer { condition.unlock() }
        while results == nil {
            if !condition.wait(until: deadline) { break }
        }
        return results
    }
}

private func trustSnapshot(
    recorded: [String] = [], roots: [String], exempt: [String] = []
) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(
        recordedCommonDirectories: Set(recorded), agentWritableRoots: roots, exemptCommonDirectories: Set(exempt))
}

private func resolve(
    _ cwd: String, _ trust: HostGitTrustSnapshot, args: [String] = ["status"], env: [String: String] = [:]
) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    HostGitLocationResolver.resolve(cwd: cwd, args: args, callerEnvironment: env, trust: trust)
}

private func located(_ location: HostGitLocation) -> Result<HostGitLocation?, HostGitLocationRefusal> {
    .success(location)
}

private func writeText(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func makeLink(_ path: String, to target: String) throws {
    try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
}

private func makeFIFO(_ path: String) throws {
    guard mkfifo(path, 0o600) == 0 else { throw FixtureError(description: "mkfifo failed with errno \(errno)") }
}

/// By `lstat`: a link counts as present.
private func exists(_ path: String) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: path)) != nil
}

private func removeEntry(_ path: String) throws {
    try FileManager.default.removeItem(atPath: path)
}

/// What `plant(_:at:in:)` puts at a name (fix round 2).
private enum Planted {
    case linkToFile, linkToDirectory, danglingLink, fifo, directory, regularFile
}

/// What `plant(_:at:in:)` moved aside, to put back.
private struct PlantedEntry {
    let path: String
    let aside: String?

    func restore() throws {
        try removeEntry(path)
        if let aside { try FileManager.default.moveItem(atPath: aside, toPath: path) }
    }
}

/// Moves whatever is at `path` aside (into the scratch directory) and puts an entry of `kind` there. Link targets are made
/// in the scratch directory's `out`, outside the agent-writable root.
@discardableResult
private func plant(_ kind: Planted, at path: String, in scratch: Scratch) throws -> PlantedEntry {
    var aside: String?
    if exists(path) {
        let moved = scratch.path("aside-" + UUID().uuidString)
        try FileManager.default.moveItem(atPath: path, toPath: moved)
        aside = moved
    }
    switch kind {
    case .linkToFile:
        let target = scratch.path("out/target-" + UUID().uuidString)
        try writeText("sentinel\n", to: target)
        try makeLink(path, to: target)
    case .linkToDirectory:
        try makeLink(path, to: try scratch.directory("out/target-" + UUID().uuidString))
    case .danglingLink:
        try makeLink(path, to: scratch.path("out/missing-" + UUID().uuidString))
    case .fifo:
        try makeFIFO(path)
    case .directory:
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
    case .regularFile:
        try writeText("x\n", to: path)
    }
    return PlantedEntry(path: path, aside: aside)
}

/// The main checkout and the linked worktree of `layout`, resolved on another thread with a deadline; nil when the
/// resolver blocked (on a FIFO) for 10 seconds.
private func resolveBothWithoutBlocking(_ layout: Layout) -> (
    main: Result<HostGitLocation?, HostGitLocationRefusal>, linked: Result<HostGitLocation?, HostGitLocationRefusal>
)? {
    let watchdog = Watchdog<[Result<HostGitLocation?, HostGitLocationRefusal>]>()
    let trust = layout.trust
    let repo = layout.repo
    let worktree = layout.worktree
    Thread.detachNewThread {
        watchdog.finish([resolve(repo, trust), resolve(worktree, trust)])
    }
    guard let results = watchdog.wait(seconds: 10), results.count == 2 else { return nil }
    return (results[0], results[1])
}

/// How the volume of the temporary directory compares names (fix round 2, item 3), measured, never assumed.
private enum Volume {

    static func foldsCase(in scratch: Scratch) -> Bool {
        guard (try? scratch.directory("caseprobe")) != nil else { return false }
        return lstatSucceeds(scratch.path("CASEPROBE"))
    }

}

/// By `lstat`: the name exists (a link counts).
private func lstatSucceeds(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

// MARK: - Suite 4: the DEBUG test prefixes and the D12 check (fix round 6c, G1)

#if DEBUG

#endif

// MARK: - Suite 5: a reftable repository inside an agent-writable root (fix round 6c, E20)

#endif
