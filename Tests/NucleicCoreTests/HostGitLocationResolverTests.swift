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

    @Test func mainCheckoutResolves() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        #expect(HostGitLocationResolver.checkWorkTree(layout.repo, trust: layout.trust) == .success(layout.mainLocation))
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

    @Test func pointerToPlainDirectoryRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let plain = try layout.scratch.directory("plain")
        let tree = try layout.scratch.directory("q/wt/p")
        try writeText("gitdir: \(plain)\n", to: tree + "/.git")
        #expect(resolve(tree, layout.trust) == .failure(.pointerMismatch))

        // Shaped like `<C>/worktrees/<name>`, but a plain directory with no pointer files.
        let fakeAdmin = layout.common + "/worktrees/plain"
        try FileManager.default.createDirectory(atPath: fakeAdmin, withIntermediateDirectories: true)
        try writeText("gitdir: \(fakeAdmin)\n", to: tree + "/.git")
        #expect(resolve(tree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func commondirInMainGitDirRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try writeText(".\n", to: layout.common + "/commondir")
        #expect(resolve(layout.repo, layout.trust) == .failure(.pointerMismatch))
        #expect(resolve(layout.worktree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func commondirMismatchRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let elsewhere = try layout.scratch.directory("q/elsewhere/.git")
        try writeText(elsewhere + "\n", to: layout.admin + "/commondir")
        #expect(resolve(layout.worktree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func backLinkMismatchRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try writeText(layout.root + "/wt/other/.git\n", to: layout.admin + "/gitdir")
        #expect(resolve(layout.worktree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func dotGitLinkRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let tree = try layout.scratch.directory("q/wt/linked")
        try makeLink(tree + "/.git", to: layout.common)
        #expect(resolve(tree, layout.trust) == .failure(.gitEntryNotRegular))
        // A link to a pointer file is refused the same way.
        try removeEntry(tree + "/.git")
        let pointer = layout.scratch.path("pointer")
        try writeText("gitdir: \(layout.admin)\n", to: pointer)
        try makeLink(tree + "/.git", to: pointer)
        #expect(resolve(tree, layout.trust) == .failure(.gitEntryNotRegular))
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

    @Test func adminDirectoryLinkRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let moved = layout.scratch.path("moved-admin")
        try FileManager.default.moveItem(atPath: layout.admin, toPath: moved)
        try makeLink(layout.admin, to: moved)
        #expect(resolve(layout.worktree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func noRepositoryInsideRootRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let empty = try layout.scratch.directory("q/empty/sub")
        #expect(resolve(empty, layout.trust) == .failure(.noRepository))
        // A read-class probe gets the same answer from the resolver; part D turns it into status 128 without spawning.
        #expect(resolve(empty, layout.trust, args: ["rev-parse", "--show-toplevel"]) == .failure(.noRepository))
        // Outside every root there is no location instead.
        let outside = try layout.scratch.directory("out/empty")
        #expect(resolve(outside, layout.trust) == .success(nil))
    }

    @Test func bareOutsideRootsAccepted() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let bare = try layout.scratch.directory("out/bare.git")
        try Git.run(["init", "-q", "--bare", bare], in: bare)
        #expect(resolve(bare, layout.trust) == located(HostGitLocation(
            workTree: nil, gitDirectory: bare, commonDirectory: bare, isLinkedWorktree: false)))

        // The same inside a root is no repository (step 7).
        let insideBare = try layout.scratch.directory("q/bare.git")
        try Git.run(["init", "-q", "--bare", insideBare], in: insideBare)
        #expect(resolve(insideBare, layout.trust) == .failure(.noRepository))
    }

    @Test func outsideRootsUsesStructuralRule() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let repo = layout.scratch.path("out/r2")
        let tree = layout.scratch.path("out/w2")
        try Fixture.repository(at: repo)
        try Fixture.worktree(of: repo, at: tree, branch: "w2")
        let admin = repo + "/.git/worktrees/w2"
        // Not recorded, outside every root: the structural checks suffice.
        #expect(resolve(tree, layout.trust) == located(HostGitLocation(
            workTree: tree, gitDirectory: admin, commonDirectory: repo + "/.git", isLinkedWorktree: true)))
        // The structural checks still apply there.
        try writeText("../../../elsewhere\n", to: admin + "/commondir")
        #expect(resolve(tree, layout.trust) == .failure(.pointerMismatch))
    }

    @Test func explicitGitDirArgumentIsChecked() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let reclaim = ["--git-dir=\(layout.admin)", "rev-parse", "--verify", "--quiet", "HEAD^{commit}"]
        let expected = HostGitLocation(
            workTree: nil, gitDirectory: layout.admin, commonDirectory: layout.common, isLinkedWorktree: true)
        #expect(resolve(layout.repo, layout.trust, args: reclaim) == located(expected))
        #expect(resolve(layout.repo, layout.trust, args: ["rev-parse", "HEAD"], env: ["GIT_DIR": layout.admin])
            == located(expected))
        // Not trusted as given: an unrecorded common directory inside a root is refused.
        #expect(resolve(layout.repo, trustSnapshot(roots: [layout.root]), args: reclaim) == .failure(.pointerMismatch))
        // A link below the root on the way to the git directory is refused.
        let alias = layout.root + "/alias"
        try makeLink(alias, to: layout.repo)
        #expect(resolve(layout.repo, layout.trust, args: ["--git-dir=\(alias)/.git/worktrees/w1", "rev-parse", "HEAD"])
            == .failure(.pointerMismatch))
        // Its `commondir` naming another directory: refused.
        let elsewhere = try layout.scratch.directory("q/elsewhere/.git")
        try writeText(elsewhere + "\n", to: layout.admin + "/commondir")
        #expect(resolve(layout.repo, layout.trust, args: reclaim) == .failure(.pointerMismatch))
    }

    /// Fix round 3, item 1 (rule (e)): inside an agent-writable root the work tree is the working directory itself, so a
    /// subdirectory of an honest worktree or main checkout is no repository; outside every root the walk up is unchanged.
    @Test func subdirectoryIsNoRepositoryInsideARootAndWalksUpOutside() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let deep = try layout.scratch.directory("q/wt/w1/a/b")
        #expect(resolve(deep, layout.trust) == .failure(.noRepository))
        let mainDeep = try layout.scratch.directory("q/r/src/x")
        #expect(resolve(mainDeep, layout.trust) == .failure(.noRepository))
        #expect(resolve(mainDeep, layout.trust, args: ["rev-parse", "--show-toplevel"]) == .failure(.noRepository))

        let outside = OutsideRepository(layout)
        try outside.make()
        #expect(resolve(try layout.scratch.directory("out/r2/src/x"), layout.trust) == located(outside.mainLocation))
        #expect(resolve(try layout.scratch.directory("out/w2/a"), layout.trust) == located(outside.linkedLocation))
    }

    /// `GIT_CEILING_DIRECTORIES` is not honoured (step 3): outside every root the walk passes a ceiling git itself would
    /// stop at; inside a root there is no walk for a ceiling to stop.
    @Test func ceilingDirectoriesIgnoredOutsideAndNoWalkInside() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let sub = try layout.scratch.directory("q/wt/w1/sub")
        #expect(resolve(sub, layout.trust, env: ["GIT_CEILING_DIRECTORIES": layout.worktree]) == .failure(.noRepository))
        let outside = OutsideRepository(layout)
        try outside.make()
        let outsideSub = try layout.scratch.directory("out/r2/sub")
        #expect(resolve(outsideSub, layout.trust, env: ["GIT_CEILING_DIRECTORIES": outside.repo])
            == located(outside.mainLocation))
    }

    /// Fix round 3, item 1, layout (2) of the walk analysis: the chat's worktree at `<project>/.nucleic/worktrees/<name>`,
    /// below the project's own main checkout. With its `.git` file deleted (what an agent can do in its own mount), every
    /// call there finds no repository; none is run in the main checkout, as git's own discovery would.
    @Test func deletedWorktreePointerNeverReachesTheMainCheckout() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let project = scratch.path("q/p")
        try Fixture.repository(at: project)
        let base = project + "/.nucleic/worktrees"
        let worktree = base + "/w"
        try Fixture.worktree(of: project, at: worktree, branch: "w")
        let common = project + "/.git"
        let trust = trustSnapshot(recorded: [common], roots: [scratch.path("q"), project, base])
        let main = HostGitLocation(workTree: project, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        #expect(resolve(worktree, trust) == located(HostGitLocation(
            workTree: worktree, gitDirectory: common + "/worktrees/w", commonDirectory: common, isLinkedWorktree: true)))

        try removeEntry(worktree + "/.git")
        // git alone, from that folder, would use the main repository.
        try Git.run(["rev-parse", "--git-dir"], in: worktree)
        let calls = [
            ["status", "--porcelain"], ["add", "-A"], ["commit", "-m", "chat"], ["merge", "--no-edit", "main"],
            ["push", "origin", "HEAD:refs/heads/w"], ["rev-parse", "--show-toplevel"],
        ]
        for args in calls {
            #expect(resolve(worktree, trust, args: args) == .failure(.noRepository), "\(args[0])")
        }
        // The trunk and a promotion workspace below the project's `.nucleic` folder, without a `.git` of their own.
        #expect(resolve(try scratch.directory("q/p/.nucleic/trunk"), trust) == .failure(.noRepository))
        #expect(resolve(try scratch.directory("q/p/.nucleic/promotions/x"), trust) == .failure(.noRepository))
        // The `.git` replaced by an empty folder: an unrecorded git directory inside a root, refused as before; never the
        // main checkout either.
        try FileManager.default.createDirectory(atPath: worktree + "/.git", withIntermediateDirectories: false)
        #expect(resolve(worktree, trust) == .failure(.pointerMismatch))
        // The main checkout itself, at its own top, is unaffected.
        #expect(resolve(project, trust) == located(main))
    }

    /// Fix round 3, item 1, layout (1): project B nested in project A's folder, both sandboxed. B's agent deletes its
    /// worktree's `.git` file and moves B's own `.git` away: no call of B's ever reaches A's repository.
    @Test func nestedProjectNeverReachesTheEnclosingRepository() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let outer = scratch.path("q/a")
        let inner = outer + "/b"
        try Fixture.repository(at: outer)
        try Fixture.repository(at: inner)
        let innerTree = inner + "/.nucleic/worktrees/w"
        try Fixture.worktree(of: inner, at: innerTree, branch: "w")
        let trust = trustSnapshot(
            recorded: [outer + "/.git", inner + "/.git"],
            roots: [outer, outer + "/.nucleic/worktrees", inner, inner + "/.nucleic/worktrees"])
        let outerMain = HostGitLocation(
            workTree: outer, gitDirectory: outer + "/.git", commonDirectory: outer + "/.git", isLinkedWorktree: false)

        try removeEntry(innerTree + "/.git")
        #expect(resolve(innerTree, trust) == .failure(.noRepository), "B's own main checkout is not taken either")
        try FileManager.default.moveItem(atPath: inner + "/.git", toPath: inner + "/.git-away")
        #expect(resolve(inner, trust) == .failure(.noRepository))
        #expect(resolve(innerTree, trust) == .failure(.noRepository))
        #expect(resolve(try scratch.directory("q/a/b/src"), trust) == .failure(.noRepository))
        #expect(resolve(outer, trust) == located(outerMain))
    }

    // MARK: Section 3.5.4: the after-call check

    @Test func changeDetectedAfterCommondirRewrite() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let identity = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == nil)
        let elsewhere = try layout.scratch.directory("q/elsewhere")
        try writeText(elsewhere + "\n", to: layout.admin + "/commondir")
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == .commondir)
    }

    @Test func changeDetectedAfterCommonDirReplacedByLink() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let identity = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
        try FileManager.default.moveItem(atPath: layout.common, toPath: layout.repo + "/.git-real")
        try makeLink(layout.common, to: ".git-real")
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == .commonIdentity)
    }

    @Test func changeDetectedAfterWorkTreeReplacedByLink() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let identity = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
        let target = try layout.scratch.directory("out/home")
        try FileManager.default.moveItem(atPath: layout.worktree, toPath: layout.root + "/wt/w1-away")
        try makeLink(layout.worktree, to: target)
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == .workTreeIdentity)
    }

    @Test func childReplacedDuringCallDetected() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let location = layout.mainLocation
        let identity = try #require(HostGitLocationResolver.identity(of: location))
        for name in ["objects", "refs", "logs", "worktrees"] {
            let path = layout.common + "/" + name
            let aside = layout.scratch.path("aside-" + name)
            #expect(exists(path), "\(name) should exist in the fixture")
            try FileManager.default.moveItem(atPath: path, toPath: aside)
            try makeLink(path, to: aside)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == .commonChildIdentity, "\(name)")
            try removeEntry(path)
            try FileManager.default.moveItem(atPath: aside, toPath: path)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == nil, "\(name) restored")
        }
    }

    /// S1 of review 2: `objects`, `refs` or `logs` gone after the call is a change; only `worktrees`, which git removes
    /// itself, may disappear.
    @Test func disappearedChildIsAChangeExceptWorktrees() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let location = layout.mainLocation
        let identity = try #require(HostGitLocationResolver.identity(of: location))
        for name in ["objects", "refs", "logs"] {
            let path = layout.common + "/" + name
            let aside = layout.scratch.path("aside-" + name)
            #expect(exists(path), "\(name) should exist in the fixture")
            try FileManager.default.moveItem(atPath: path, toPath: aside)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == .commonChildIdentity, "\(name)")
            // A link put in its place during the call and removed again before the check leaves the same trace.
            try makeLink(path, to: aside)
            try removeEntry(path)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == .commonChildIdentity, "\(name)")
            try FileManager.default.moveItem(atPath: aside, toPath: path)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == nil, "\(name) restored")
        }
        // git removes `worktrees` once its last admin directory goes: not a change.
        #expect(exists(layout.common + "/worktrees"))
        try Git.run(["worktree", "remove", layout.worktree], in: layout.repo)
        #expect(!exists(layout.common + "/worktrees"))
        #expect(HostGitLocationResolver.change(after: location, since: identity) == nil)
    }

    // MARK: M1 of review 2: the identity re-checks what the check accepted

    /// Every shape `resolve` accepts gets an identity: the shared check is no stricter in `identity(of:)`.
    @Test func identityTakenForEveryAcceptedShape() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let bare = try layout.scratch.directory("out/bare.git")
        try Git.run(["init", "-q", "--bare", bare], in: bare)
        let reclaim = ["--git-dir=\(layout.admin)", "rev-parse", "--verify", "--quiet", "HEAD^{commit}"]
        let explicitTree = ["--git-dir=\(layout.admin)", "--work-tree=\(layout.worktree)", "status"]
        let accepted: [(name: String, result: Result<HostGitLocation?, HostGitLocationRefusal>)] = [
            ("main checkout", resolve(layout.repo, layout.trust)),
            ("linked worktree", resolve(layout.worktree, layout.trust)),
            ("admin directory given, no work tree", resolve(layout.repo, layout.trust, args: reclaim)),
            ("admin directory and work tree given", resolve(layout.repo, layout.trust, args: explicitTree)),
            ("bare repository outside the roots", resolve(bare, layout.trust)),
        ]
        for (name, result) in accepted {
            guard case .success(.some(let location)) = result else {
                Issue.record("\(name): not located: \(result)")
                continue
            }
            let identity = HostGitLocationResolver.identity(of: location)
            #expect(identity != nil, "\(name)")
            if let identity {
                #expect(HostGitLocationResolver.change(after: location, since: identity) == nil, "\(name)")
            }
        }
    }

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

    /// An admin directory given with a work tree is checked like a found one, back-link included, so that `resolve` and
    /// `identity(of:)` accept the same locations.
    @Test func explicitAdminWithAWorkTreeNeedsItsBackLink() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let own = ["--git-dir=\(layout.admin)", "--work-tree=\(layout.worktree)", "status"]
        #expect(resolve(layout.repo, layout.trust, args: own) == located(layout.linkedLocation))
        #expect(resolve(layout.repo, layout.trust, args: ["status"], env: [
            "GIT_DIR": layout.admin, "GIT_WORK_TREE": layout.worktree,
        ]) == located(layout.linkedLocation))

        let other = try layout.scratch.directory("q/wt/other")
        let foreign = ["--git-dir=\(layout.admin)", "--work-tree=\(other)", "status"]
        #expect(resolve(layout.repo, layout.trust, args: foreign) == .failure(.pointerMismatch))
        let foreignLocation = HostGitLocation(
            workTree: other, gitDirectory: layout.admin, commonDirectory: layout.common, isLinkedWorktree: true)
        #expect(HostGitLocationResolver.identity(of: foreignLocation) == nil)
    }

    // MARK: M3 of review 2: `ls-remote` is located like any verb

    @Test func lsRemoteResolvesLikeAnyVerb() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        // Whatever the remote, from config or not: the worktree's own location, so the call is profiled.
        for remote in ["https://example.invalid/r.git", "git@example.invalid:r.git", "/srv/r.git", "origin"] {
            let args = ["ls-remote", "--heads", remote, "refs/heads/w1"]
            #expect(resolve(layout.worktree, layout.trust, args: args) == located(layout.linkedLocation), "\(remote)")
        }
        let url = ["ls-remote", "--heads", "https://example.invalid/r.git"]
        // A planted `.git` file inside a root naming a repository of the agent's choice: refused, never left to git's
        // own discovery.
        let victim = try layout.scratch.directory("out/victim.git")
        try Git.run(["init", "-q", "--bare", victim], in: victim)
        let planted = try layout.scratch.directory("q/planted")
        try writeText("gitdir: \(victim)\n", to: planted + "/.git")
        #expect(resolve(planted, layout.trust, args: url) == .failure(.pointerMismatch))
        // No repository inside a root, and none outside every root: the ordinary outcomes.
        let empty = try layout.scratch.directory("q/empty")
        #expect(resolve(empty, layout.trust, args: url) == .failure(.noRepository))
        let outside = try layout.scratch.directory("out/empty")
        #expect(resolve(outside, layout.trust, args: url) == .success(nil))
        // Step 2 keeps its other verbs.
        #expect(resolve(layout.worktree, layout.trust, args: ["version"]) == .success(nil))
        #expect(resolve(layout.worktree, layout.trust, args: ["--version"]) == .success(nil))
    }

    // MARK: Step 5a: the common directory's children

    @Test func childLinkOfCommonDirRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let directories = ["objects", "refs", "logs", "worktrees", "rr-cache", "lfs", "reftable", "info"]
        let files = ["packed-refs", "shallow", "HEAD", "config"]
        #expect(HostGitLocationResolver.checkCommonDirectoryChildren(layout.common) == nil)
        for name in directories + files {
            let path = layout.common + "/" + name
            let aside = layout.scratch.path("aside-" + name)
            let existed = exists(path)
            if existed { try FileManager.default.moveItem(atPath: path, toPath: aside) }

            // As a link (to a real directory, or to a regular file).
            let target: String
            if directories.contains(name) {
                target = try layout.scratch.directory("targets/" + name)
            } else {
                target = layout.scratch.path("targets/" + name + ".file")
                try writeText("ref: refs/heads/main\n", to: target)
            }
            try makeLink(path, to: target)
            #expect(HostGitLocationResolver.checkCommonDirectoryChildren(layout.common) == .linkBelowRoot, "\(name) link")
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "\(name) link")
            if case .success = resolve(layout.worktree, layout.trust) {
                Issue.record("the linked worktree resolved with \(name) as a link")
            }
            try removeEntry(path)

            // As a FIFO.
            try makeFIFO(path)
            #expect(HostGitLocationResolver.checkCommonDirectoryChildren(layout.common) == .linkBelowRoot, "\(name) FIFO")
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "\(name) FIFO")
            try removeEntry(path)

            if existed { try FileManager.default.moveItem(atPath: aside, toPath: path) }
        }
        // Restored: everything resolves again, and nothing was spawned on the way (the resolver starts no process).
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
    }

    // MARK: Fix round 2, item 1: the names git writes by name (step 5b; the git-writes drill's option (i))

    /// (a) Inside an agent-writable root, no entry directly inside G or C is a link, whatever its name but `hooks` (fix
    /// round 3, `linkedHooksAllowedInsideARoot`): one where step 5a does not look (`description`), one at a name git writes
    /// through (the drill measured `index`, `COMMIT_EDITMSG`, `FETCH_HEAD`, `MERGE_MSG`, `SQUASH_MSG`, `logs`), dangling or
    /// not. Both `resolve` and `identity(of:)` refuse.
    @Test func linkDirectlyInsideAnAdminDirectoryRefused() throws {
        let cases: [(inAdmin: Bool, name: String, kind: Planted)] = [
            (false, "hooks.d", .linkToDirectory), (false, "description", .linkToFile), (false, "index", .linkToFile),
            (false, "COMMIT_EDITMSG", .danglingLink), (false, "FETCH_HEAD", .linkToFile), (false, "gc.log", .linkToFile),
            (false, "ORIG_HEAD", .linkToFile), (false, "MERGE_MSG", .danglingLink),
            (true, "index", .linkToFile), (true, "logs", .linkToDirectory), (true, "COMMIT_EDITMSG", .linkToFile),
            (true, "MERGE_MSG", .danglingLink), (true, "SQUASH_MSG", .linkToFile), (true, "FETCH_HEAD", .linkToFile),
            (true, "refs", .linkToDirectory), (true, "anything", .danglingLink),
        ]
        for (inAdmin, name, kind) in cases {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            let label = (inAdmin ? "T/" : "C/") + name
            try plant(kind, at: (inAdmin ? layout.admin : layout.common) + "/" + name, in: layout.scratch)
            #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot), "\(label): linked")
            #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) == nil, "\(label): linked identity")
            if inAdmin {
                // T is not read for the main checkout, whose git directory is C.
                #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "\(label): main")
            } else {
                #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "\(label): main")
                #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "\(label): main identity")
            }
        }
    }

    /// (b) A name git writes by name in G (and `gc.log` in C) is a regular file or absent: a FIFO or a directory there
    /// refuses, and the resolver never blocks on the FIFO (it opens none of these names).
    @Test func writtenNamesAreRegularFilesOrAbsent() throws {
        // Where, what, and whether the main checkout and the linked worktree are refused.
        let cases: [(path: String, kind: Planted, main: Bool, linked: Bool)] = [
            ("T/index", .fifo, false, true), ("T/MERGE_MSG", .fifo, false, true), ("T/HEAD", .fifo, false, true),
            ("T/FETCH_HEAD", .directory, false, true), ("T/COMMIT_EDITMSG", .directory, false, true),
            ("T/MERGE_MODE", .fifo, false, true), ("T/AUTO_MERGE", .directory, false, true),
            ("T/logs/HEAD", .fifo, false, true),
            ("C/index", .fifo, true, false), ("C/SQUASH_MSG", .directory, true, false),
            ("C/logs/HEAD", .directory, true, false), ("C/gc.log", .fifo, true, true),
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
        }
    }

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

    /// (c) with a branch name of several components, and `HEAD` in each form git reads: every directory on the way is
    /// checked; a `HEAD` git would not take as a ref refuses; git's own removal of a deleted branch's folders is no change.
    @Test func nestedBranchAndHeadForms() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try Git.run(["checkout", "-q", "-b", "feat/x"], in: layout.repo)
        try Git.run(["commit", "-q", "--allow-empty", "-m", "nested"], in: layout.repo)
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        for relative in ["C/refs/heads/feat", "C/logs/refs/heads/feat"] {
            let planted = try plant(.linkToDirectory, at: layout.path(relative), in: layout.scratch)
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "\(relative)")
            #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "\(relative)")
            try planted.restore()
            #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "\(relative) restored")
        }
        // `ref:` without a space, or with a tab and trailing blanks: git names the same branch (checked on 2.47.3).
        for head in ["ref:refs/heads/feat/x  \n", "ref:\trefs/heads/feat/x\n"] {
            try writeText(head, to: layout.common + "/HEAD")
            #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "an honest HEAD form")
            let planted = try plant(.linkToFile, at: layout.path("C/logs/refs/heads/feat/x"), in: layout.scratch)
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "a HEAD form, a link at the reflog")
            try planted.restore()
        }
        // Outside `refs/`, or with a `..` component: refused (git refuses the first; the second names no branch).
        for head in ["ref: heads/main\n", "ref: refs/heads/../../../elsewhere\n", "ref: refs//heads\n"] {
            try writeText(head, to: layout.common + "/HEAD")
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "a HEAD that names no branch")
        }
        try writeText("ref: refs/heads/feat/x\n", to: layout.common + "/HEAD")
        let identity = try #require(HostGitLocationResolver.identity(of: layout.mainLocation))
        try Git.run(["update-ref", "-d", "refs/heads/feat/x"], in: layout.repo)
        #expect(!exists(layout.common + "/refs/heads/feat"), "git removed the branch's folder")
        #expect(HostGitLocationResolver.change(after: layout.mainLocation, since: identity) == nil)
    }

    /// (d) No direct child of `<C>/objects` is a link (a fan-out folder as a link redirects the turn-end commit's objects,
    /// the drill); `objects/pack` and `objects/info` are real directories or absent.
    @Test func objectStoreChildrenChecked() throws {
        // `4b`: the fan-out folder of the empty tree, which every fixture's first commit writes (seen on 2.47.3; when
        // absent, the link is a new direct child, refused the same way).
        let cases: [(name: String, kind: Planted)] = [
            ("4b", .linkToDirectory), ("zz", .danglingLink), ("pack", .linkToDirectory), ("info", .linkToDirectory),
            ("pack", .regularFile), ("info", .fifo),
        ]
        for (name, kind) in cases {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            try plant(kind, at: layout.common + "/objects/" + name, in: layout.scratch)
            guard let results = resolveBothWithoutBlocking(layout) else {
                Issue.record("objects/\(name): the resolver blocked for 10 seconds")
                continue
            }
            #expect(results.main == .failure(.linkBelowRoot), "objects/\(name): main")
            #expect(results.linked == .failure(.linkBelowRoot), "objects/\(name): linked")
        }
    }

    /// (a) The directory read is bounded: more than 1024 entries in a directory read refuses; an ordinary number passes.
    @Test func directoryReadIsBounded() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        for index in 0..<1100 {
            #expect(FileManager.default.createFile(atPath: layout.common + "/extra-\(index)", contents: nil))
        }
        #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot))
        #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot))
        for index in 100..<1100 { try removeEntry(layout.common + "/extra-\(index)") }
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
    }

    /// (e) After the call, by kind: a name that became a link, a FIFO or another kind is a change, and so is a fixed
    /// directory present at the check and gone after (moved away, perhaps for a link removed again).
    @Test func nameChangedDuringTheCallDetected() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let location = layout.linkedLocation
        // As the runner does: `resolve` (inside the root), then the identity.
        #expect(resolve(layout.worktree, layout.trust) == located(location))
        let identity = try #require(HostGitLocationResolver.identity(of: location))
        #expect(HostGitLocationResolver.change(after: location, since: identity) == nil)
        let swaps: [(path: String, kind: Planted)] = [
            ("T/COMMIT_EDITMSG", .danglingLink), ("T/index", .fifo), ("T/logs", .linkToDirectory),
            ("T/logs/HEAD", .linkToFile), ("T/FETCH_HEAD", .directory), ("C/logs/refs/heads/w1", .linkToFile),
            ("C/refs/heads", .linkToDirectory), ("C/objects/pack", .linkToDirectory),
            ("C/description", .linkToFile), ("C/gc.log", .fifo),
        ]
        for (path, kind) in swaps {
            let planted = try plant(kind, at: layout.path(path), in: layout.scratch)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == .commonChildIdentity, "\(path)")
            try planted.restore()
            #expect(HostGitLocationResolver.change(after: location, since: identity) == nil, "\(path) restored")
        }
        for path in ["T/logs", "C/objects/pack", "C/objects/info", "C/logs/refs/heads", "C/refs/heads"] {
            let aside = layout.scratch.path("aside-gone")
            try FileManager.default.moveItem(atPath: layout.path(path), toPath: aside)
            #expect(HostGitLocationResolver.change(after: location, since: identity) == .commonChildIdentity, "\(path) gone")
            try FileManager.default.moveItem(atPath: aside, toPath: layout.path(path))
            #expect(HostGitLocationResolver.change(after: location, since: identity) == nil, "\(path) back")
        }
    }

    /// (e) The other direction: honest rewrites and git's own calls are no change, and the branch recorded at the check
    /// stays checked after `HEAD` moved to another one.
    @Test func honestWritesAreNoChange() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let linked = layout.linkedLocation
        let main = layout.mainLocation
        #expect(resolve(layout.worktree, layout.trust) == located(linked))
        let identity = try #require(HostGitLocationResolver.identity(of: linked))
        let mainIdentity = try #require(HostGitLocationResolver.identity(of: main))

        // `index` replaced by a rename (a new inode, as git's lock file does), a file appearing, a file going.
        let index = layout.admin + "/index"
        let bytes = try Data(contentsOf: URL(fileURLWithPath: index))
        try bytes.write(to: URL(fileURLWithPath: index + ".new"))
        #expect(rename(index + ".new", index) == 0)
        try writeText("message\n", to: layout.admin + "/COMMIT_EDITMSG")
        try writeText("message\n", to: layout.admin + "/MERGE_MSG")
        try removeEntry(layout.admin + "/MERGE_MSG")
        #expect(HostGitLocationResolver.change(after: linked, since: identity) == nil, "honest rewrites")

        // git's own calls, in the worktree and in the main checkout.
        let upstream = layout.scratch.path("out/up")
        try Fixture.repository(at: upstream)
        let calls: [(name: String, args: [String], in: String)] = [
            ("commit", ["commit", "-q", "--allow-empty", "-m", "w"], layout.worktree),
            ("merge", ["merge", "-q", "--no-ff", "-m", "m", "w1"], layout.repo),
            ("fetch", ["fetch", "-q", upstream, "main:refs/remotes/up/main"], layout.repo),
            ("pack-refs", ["pack-refs", "--all"], layout.repo),
            ("gc", ["gc", "-q"], layout.repo),
        ]
        for call in calls {
            try Git.run(call.args, in: call.in)
            #expect(HostGitLocationResolver.change(after: linked, since: identity) == nil, "\(call.name): linked")
            #expect(HostGitLocationResolver.change(after: main, since: mainIdentity) == nil, "\(call.name): main")
            #expect(HostGitLocationResolver.identity(of: linked) != nil, "\(call.name): linked")
            #expect(HostGitLocationResolver.identity(of: main) != nil, "\(call.name): main")
        }
        try writeText("x\n", to: layout.repo + "/untracked.txt")
        try Git.run(["stash", "push", "-q", "-u", "-m", "s"], in: layout.repo)
        #expect(HostGitLocationResolver.change(after: main, since: mainIdentity) == nil, "stash")

        // `HEAD` moves to another branch during the call: no change; the branch named at the check is still looked at.
        try Git.run(["checkout", "-q", "-b", "other"], in: layout.worktree)
        #expect(HostGitLocationResolver.change(after: linked, since: identity) == nil, "checkout")
        try plant(.linkToFile, at: layout.path("C/logs/refs/heads/w1"), in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: linked, since: identity) == .commonChildIdentity,
                "a link at the reflog of the branch named at the check")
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

    /// The honest layout this refuses: a clone made with `--shared` or `--reference`. Dissociating it (`repack -a -d`, then
    /// removing the file, as `clone --dissociate` does) makes it usable again.
    @Test func cloneSharingAnotherObjectStoreRefusedUntilDissociated() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let shared = layout.root + "/shared"
        let referenced = layout.root + "/referenced"
        try Git.run(["clone", "-q", "--shared", layout.repo, shared], in: layout.root)
        try Git.run(["clone", "-q", "--reference", layout.repo, layout.repo, referenced], in: layout.root)
        let trust = trustSnapshot(
            recorded: [layout.common, shared + "/.git", referenced + "/.git"], roots: [layout.root])
        // Round 6d (item 2, T1): `sharedObjectStore` (M23, whose text gives this remedy), was `linkBelowRoot`.
        #expect(resolve(shared, trust) == .failure(.sharedObjectStore))
        #expect(resolve(referenced, trust) == .failure(.sharedObjectStore))
        try Git.run(["repack", "-q", "-a", "-d"], in: shared)
        try removeEntry(shared + "/.git/objects/info/alternates")
        #expect(resolve(shared, trust) == located(HostGitLocation(
            workTree: shared, gitDirectory: shared + "/.git", commonDirectory: shared + "/.git", isLinkedWorktree: false)))
    }

    /// After the call: the alternates file appeared (even with no entry), gained an entry in place, was replaced or went
    /// away: each is a change.
    @Test func alternatesChangedDuringTheCallDetected() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let location = layout.linkedLocation
        let file = layout.common + "/objects/info/alternates"
        #expect(resolve(layout.worktree, layout.trust) == located(location))
        let none = try #require(HostGitLocationResolver.identity(of: location))
        try writeText("# appeared\n", to: file)
        #expect(HostGitLocationResolver.change(after: location, since: none) == .commonChildIdentity, "appeared")
        try removeEntry(file)
        #expect(HostGitLocationResolver.change(after: location, since: none) == nil, "gone again")

        try writeText("# present at the check\n", to: file)
        let present = try #require(HostGitLocationResolver.identity(of: location))
        #expect(HostGitLocationResolver.change(after: location, since: present) == nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((layout.scratch.path("out/elsewhere") + "\n").utf8))
        try handle.close()
        #expect(HostGitLocationResolver.change(after: location, since: present) == .commonChildIdentity, "an entry")
        try writeText("# replaced\n", to: file + ".new")
        #expect(rename(file + ".new", file) == 0)
        #expect(HostGitLocationResolver.change(after: location, since: present) == .commonChildIdentity, "replaced")
        try removeEntry(file)
        #expect(HostGitLocationResolver.change(after: location, since: present) == .commonChildIdentity, "removed")
    }

    // MARK: Fix round 3, item 2: step 5b only inside a root; a linked `hooks` allowed

    /// (a) Outside every agent-writable root, a repository no agent can reach resolves as it did before fix round 2: a link
    /// at `COMMIT_EDITMSG`, a linked child of `objects` and an alternates entry are not looked at, by `resolve`, by
    /// `identity(of:)` or by the after-call check. The same plants in the repository inside the root refuse.
    @Test func namesCheckedOnlyInsideARoot() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let outside = OutsideRepository(layout)
        try outside.make()
        let shared = layout.scratch.path("out/other")
        try Fixture.repository(at: shared)
        for common in [outside.common, layout.common] {
            try plant(.linkToFile, at: common + "/COMMIT_EDITMSG", in: layout.scratch)
            try plant(.linkToDirectory, at: common + "/objects/zz", in: layout.scratch)
            try writeText(shared + "/.git/objects\n", to: common + "/objects/info/alternates")
        }
        try HostGitTrust.$override.withValue(layout.trust) {
            #expect(resolve(outside.repo, layout.trust) == located(outside.mainLocation))
            #expect(resolve(outside.tree, layout.trust) == located(outside.linkedLocation))
            for location in [outside.mainLocation, outside.linkedLocation] {
                let identity = try #require(HostGitLocationResolver.identity(of: location))
                try plant(.danglingLink, at: location.gitDirectory + "/MERGE_MSG", in: layout.scratch)
                #expect(HostGitLocationResolver.change(after: location, since: identity) == nil)
                try removeEntry(location.gitDirectory + "/MERGE_MSG")
            }
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot))
            #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot))
            #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil)
            #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) == nil)
        }
    }

    /// (a) Which snapshot `identity(of:)` uses. A location `resolve` found inside a root is checked as such by the identity
    /// taken after it, even when the process's snapshot no longer lists that root (a publish in between); one never
    /// resolved is checked against the process's current snapshot. The after-call check follows the identity, whatever
    /// the snapshot is by then.
    @Test func identityAppliesNamesWhereResolveDid() throws {
        let noRoots = trustSnapshot(roots: [])
        // Resolved inside the root, then the root gone from the current snapshot.
        let resolved = try Layout()
        defer { resolved.scratch.remove() }
        #expect(resolve(resolved.worktree, resolved.trust) == located(resolved.linkedLocation))
        try plant(.linkToFile, at: resolved.path("T/COMMIT_EDITMSG"), in: resolved.scratch)
        HostGitTrust.$override.withValue(noRoots) {
            #expect(HostGitLocationResolver.identity(of: resolved.linkedLocation) == nil, "remembered from resolve")
        }
        // Never resolved: the current snapshot decides.
        let fresh = try Layout()
        defer { fresh.scratch.remove() }
        try plant(.linkToFile, at: fresh.path("C/FETCH_HEAD"), in: fresh.scratch)
        HostGitTrust.$override.withValue(fresh.trust) {
            #expect(HostGitLocationResolver.identity(of: fresh.mainLocation) == nil, "inside the current snapshot's root")
        }
        try removeEntry(fresh.path("C/FETCH_HEAD"))
        let identity = try HostGitTrust.$override.withValue(fresh.trust) {
            try #require(HostGitLocationResolver.identity(of: fresh.mainLocation))
        }
        // The after-call check, with the root gone from the snapshot meanwhile: the identity applied step 5b, so it does.
        try plant(.danglingLink, at: fresh.path("C/COMMIT_EDITMSG"), in: fresh.scratch)
        HostGitTrust.$override.withValue(noRoots) {
            #expect(HostGitLocationResolver.change(after: fresh.mainLocation, since: identity) == .commonChildIdentity)
        }
    }

    /// (b) Inside a root, a link at `hooks` directly inside the common directory or the git directory is an honest layout
    /// (a hooks folder shared by a link) and resolves: the app's calls run with `core.hooksPath` pinned elsewhere and no
    /// verb they issue writes there (2.47.3). Every other name stays refused: `description`, and names that only look
    /// alike.
    @Test func linkedHooksAllowedInsideARoot() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
        let identity = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
        // A `hooks` link appearing during the call is no change; at the next call it resolves.
        try plant(.linkToDirectory, at: layout.path("C/hooks"), in: layout.scratch)
        try plant(.danglingLink, at: layout.path("T/hooks"), in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == nil)
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
        #expect(HostGitLocationResolver.identity(of: layout.mainLocation) != nil)
        #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) != nil)

        for (name, kind) in [("description", Planted.linkToFile), ("hooks.d", .linkToDirectory), ("hook", .danglingLink)] {
            let planted = try plant(kind, at: layout.path("C/" + name), in: layout.scratch)
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "\(name)")
            #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot), "\(name)")
            #expect(HostGitLocationResolver.identity(of: layout.mainLocation) == nil, "\(name)")
            #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == .commonChildIdentity,
                    "\(name)")
            try planted.restore()
        }
    }

    // MARK: Fix round 4 (delta review 2): D1 names in another letter case

    /// D1, every volume: a name git opens is checked whatever letter case the listing shows it in. `T/HEAD` stored as
    /// `T/head` is read by its path (a volume that ignores case finds the content, and a link at the branch's reflog
    /// refuses; one that keeps case finds no `HEAD`, which git does not take either); `C/objects` stored as `C/OBJECTS` is
    /// looked up folded (the objects checks run on it, or, where the volume keeps case, the folder git would open is not
    /// there). Without the fold both resolve on a volume that keeps case, and the reflog link passes.
    @Test func nameStoredInAnotherCaseIsLookedUpFolded() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(rename(layout.admin + "/HEAD", layout.admin + "/head") == 0)
        try plant(.linkToFile, at: layout.path("C/logs/refs/heads/w1"), in: layout.scratch)
        #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot), "T/head")
        #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) == nil, "T/head")
        // `HEAD` is read by its path, not because the listing shows one: with none at all, refused too.
        try removeEntry(layout.admin + "/head")
        #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot), "no T/HEAD")

        let objects = try Layout()
        defer { objects.scratch.remove() }
        let other = objects.scratch.path("out/other")
        try Fixture.repository(at: other)
        try writeText(other + "/.git/objects\n", to: objects.common + "/objects/info/alternates")
        #expect(rename(objects.common + "/objects", objects.common + "/OBJECTS") == 0)
        // Round 6d (item 2): where the volume finds `objects` as `OBJECTS`, the alternates entry is read and refused as a
        // shared object store (`sharedObjectStore`, was `linkBelowRoot`); where it keeps case, the folder git opens is not
        // there and the listing fails (`linkBelowRoot`, as before).
        let expected: HostGitLocationRefusal = Volume.temporaryFoldsCase ? .sharedObjectStore : .linkBelowRoot
        #expect(resolve(objects.repo, objects.trust) == .failure(expected), "C/OBJECTS")
        #expect(resolve(objects.worktree, objects.trust) == .failure(expected), "C/OBJECTS")
    }

    /// D1 on a volume that ignores letter case (APFS and HFS+ by default; measured first): the review's three renames each
    /// leave git opening the same entries, and each is refused with the plant git would follow; a rename after the identity
    /// is a change.
    @Test(.enabled(if: Volume.temporaryFoldsCase, "needs a case-insensitive volume: elsewhere git does not open the renamed names"))
    func caseVariantNamesStillCheckedInsideARoot() throws {
        // (a) `HEAD` stored as `head`, a link at the branch's reflog.
        let head = try Layout()
        defer { head.scratch.remove() }
        #expect(rename(head.common + "/HEAD", head.common + "/head") == 0)
        try plant(.linkToFile, at: head.path("C/logs/refs/heads/main"), in: head.scratch)
        #expect(resolve(head.repo, head.trust) == .failure(.linkBelowRoot), "C/head")
        #expect(HostGitLocationResolver.identity(of: head.mainLocation) == nil, "C/head")
        // (b) `logs` stored as `LOGS`, a link at `LOGS/HEAD`.
        let logs = try Layout()
        defer { logs.scratch.remove() }
        #expect(rename(logs.common + "/logs", logs.common + "/LOGS") == 0)
        try plant(.linkToFile, at: logs.common + "/LOGS/HEAD", in: logs.scratch)
        #expect(resolve(logs.repo, logs.trust) == .failure(.linkBelowRoot), "C/LOGS")
        // (c) `objects` stored as `OBJECTS`, an alternates entry.
        let objects = try Layout()
        defer { objects.scratch.remove() }
        try writeText(objects.scratch.path("out") + "\n", to: objects.common + "/objects/info/alternates")
        #expect(rename(objects.common + "/objects", objects.common + "/OBJECTS") == 0)
        // Round 6d (item 2, T1): the entry is found through the folded name and refused as a shared object store
        // (`sharedObjectStore`, was `linkBelowRoot`).
        #expect(resolve(objects.repo, objects.trust) == .failure(.sharedObjectStore), "C/OBJECTS")
        #expect(resolve(objects.worktree, objects.trust) == .failure(.sharedObjectStore), "C/OBJECTS")
        // After the identity: `HEAD` renamed and a link at the reflog during the call.
        let after = try Layout()
        defer { after.scratch.remove() }
        #expect(resolve(after.repo, after.trust) == located(after.mainLocation))
        let identity = try #require(HostGitLocationResolver.identity(of: after.mainLocation))
        #expect(rename(after.common + "/HEAD", after.common + "/head") == 0)
        try plant(.linkToFile, at: after.path("C/logs/refs/heads/main"), in: after.scratch)
        #expect(HostGitLocationResolver.change(after: after.mainLocation, since: identity) == .commonChildIdentity)
    }

    /// D1, the collision rule, on a volume that can hold both names: two entries that fold alike in a directory step 5b
    /// reads leave it open which one git uses on another volume, and are refused; so is a `hooks` link spelled otherwise.
    @Test(.enabled(if: !Volume.temporaryFoldsCase, "needs a case-sensitive volume to hold both names"))
    func twoNamesThatFoldAlikeRefused() throws {
        let cases: [(path: String, kind: Planted)] = [
            ("C/LOGS", .directory), ("T/Head", .regularFile), ("C/Packed-Refs", .regularFile), ("C/objects/PACK", .directory),
            ("C/objects/info/Alternates", .regularFile), ("C/HOOKS", .directory),
        ]
        for (path, kind) in cases {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            try writeText("", to: layout.common + "/packed-refs")
            try writeText("# comment\n", to: layout.common + "/objects/info/alternates")
            try FileManager.default.createDirectory(atPath: layout.common + "/hooks", withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: layout.common + "/objects/pack", withIntermediateDirectories: true)
            try plant(kind, at: layout.path(path), in: layout.scratch)
            let main = path.hasPrefix("T/") ? located(layout.mainLocation) : .failure(.linkBelowRoot)
            #expect(resolve(layout.repo, layout.trust) == main, "\(path): main")
            #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot), "\(path): linked")
        }
    }

    /// D1 and N2 of delta review 2, every volume: a name outside ASCII in a directory step 5b reads is refused. A volume's
    /// case folding goes further than Swift's lower-casing (`ſ` folds to `s`), and a canonical equivalent (`K`, the Kelvin
    /// sign) decodes onto an ASCII name: neither may hide the entry git opens. Where the volume itself takes the name for
    /// the ASCII one, it cannot be created, and nothing is to check. A link named `Hooks` is no allowed `hooks`.
    @Test func nameOutsideASCIIRefused() throws {
        for (place, name) in [("C/", "log\u{17F}"), ("C/", "CHERRY_PIC\u{212A}_HEAD"), ("T/", "ind\u{E9}x"), ("C/objects/", "p\u{E4}ck")] {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            let path = layout.path(place + name)
            guard !lstatSucceeds(path) else { continue }   // the volume finds the ASCII name by it
            try writeText("x\n", to: path)
            // The FIFO only where it is another entry than the file just written (never opened by the test).
            if name.hasPrefix("CHERRY"), !lstatSucceeds(layout.common + "/CHERRY_PICK_HEAD") {
                try makeFIFO(layout.common + "/CHERRY_PICK_HEAD")
            }
            guard let results = resolveBothWithoutBlocking(layout) else {
                Issue.record("\(place)\(name.count): the resolver blocked for 10 seconds")
                continue
            }
            #expect(results.linked == .failure(.linkBelowRoot), "\(place) non-ASCII: linked")
            if place != "T/" { #expect(results.main == .failure(.linkBelowRoot), "\(place) non-ASCII: main") }
        }
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try? removeEntry(layout.common + "/hooks")
        try plant(.linkToDirectory, at: layout.common + "/Hooks", in: layout.scratch)
        #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "Hooks")
    }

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

    /// D3: `HEAD` names a local branch or nothing (detached). A per-worktree ref (`refs/worktree/…`, `refs/bisect/…`,
    /// `refs/rewritten/…`) lives below the linked worktree's own admin directory, where the branch checks do not look
    /// (measured: a link at `T/refs` received the ref file, one at the per-worktree reflog the commit's line); other
    /// namespaces are never the app's `HEAD`. The honest states that use such refs keep `HEAD` detached (a bisect, a
    /// stopped rebase; measured), and resolve.
    @Test func headNamingAnythingButALocalBranchRefused() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        for target in [
            "refs/worktree/x", "refs/bisect/bad", "refs/rewritten/x", "refs/remotes/origin/x", "refs/tags/t", "refs/heads",
            "refs/heads/", "refs/stash",
        ] {
            try writeText("ref: \(target)\n", to: layout.admin + "/HEAD")
            #expect(resolve(layout.worktree, layout.trust) == .failure(.linkBelowRoot), "T: \(target)")
            #expect(HostGitLocationResolver.identity(of: layout.linkedLocation) == nil, "T: \(target)")
            try writeText("ref: \(target)\n", to: layout.common + "/HEAD")
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "C: \(target)")
        }
        try writeText("ref: refs/heads/w1\n", to: layout.admin + "/HEAD")
        try writeText("ref: refs/heads/main\n", to: layout.common + "/HEAD")
        // A link where per-worktree reflogs would go is not looked at while `HEAD` is a branch (git writes nothing there).
        try FileManager.default.createDirectory(atPath: layout.admin + "/logs/refs", withIntermediateDirectories: true)
        let planted = try plant(.linkToDirectory, at: layout.admin + "/logs/refs/worktree", in: layout.scratch)
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
        try planted.restore()
        // A bisect in progress in the worktree: `HEAD` detached, `T/refs/bisect/*` real files.
        try Git.run(["commit", "-q", "--allow-empty", "-m", "b1"], in: layout.worktree)
        try Git.run(["commit", "-q", "--allow-empty", "-m", "b2"], in: layout.worktree)
        try Git.run(["bisect", "start", "HEAD", "HEAD~2"], in: layout.worktree)
        let head = try String(contentsOfFile: layout.admin + "/HEAD", encoding: .utf8)
        #expect(!head.hasPrefix("ref:"), "bisect detaches HEAD")
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation), "bisect")
        try Git.run(["bisect", "reset"], in: layout.worktree)
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation), "after bisect")
    }

    /// D4: `HEAD`'s content is trimmed as git trims it (space, tab, newline and carriage return; never `\v` or `\f`, which
    /// git keeps in the name: measured, it commits onto `main<FF>` and appends through a link at that reflog), and a name
    /// `check_refname_format` refuses is refused.
    @Test func headTrimmedAsGitTrimsIt() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try plant(.linkToFile, at: layout.common + "/logs/refs/heads/main\u{0C}", in: layout.scratch)
        let refused = [
            "main\u{0C}", "main\u{0B}", "ma in", "ma\tin", "a..b", "x.lock", ".hidden", "a/.b", "a@{b", "x/", "x.", "a\\b",
            "a\u{7F}", "a\u{01}", "a~1", "a^", "a:b", "a?", "a[b", "a*", "a//b",
        ]
        for name in refused {
            try writeText("ref: refs/heads/\(name)\n", to: layout.common + "/HEAD")
            #expect(resolve(layout.repo, layout.trust) == .failure(.linkBelowRoot), "refs/heads/\(name.utf8.count) bytes")
        }
        let accepted = [
            "ref: refs/heads/main\n", "ref:refs/heads/main \t\r\n", "ref: \t refs/heads/main\n", "ref: refs/heads/main",
            "ref: refs/heads/caf\u{E9}\n", "ref: refs/heads/feat/x-1.2_y@z\n", "ref: refs/heads/@\n",
        ]
        for content in accepted {
            try writeText(content, to: layout.common + "/HEAD")
            #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "an honest form")
        }
    }

    // MARK: Fix round 4: D5, every ref and reflog for the verbs that update other refs

    /// D5: for a verb that updates refs other than the current branch, every entry below `refs` and `logs/refs` is a real
    /// directory or a regular file (measured: a push, even with `core.logAllRefUpdates=false`, appended through a link at
    /// `logs/refs/remotes/origin/b`; a refspec from the repository's config can aim at any ref). Other verbs do not pay for
    /// the walk; outside every root it does not apply.
    @Test func refsAndReflogsWalkedForVerbsThatUpdateOtherRefs() throws {
        let walked: [[String]] = [
            ["push", "origin", "HEAD:refs/heads/b"], ["-c", "core.logAllRefUpdates=false", "push", "origin", "HEAD"],
            ["fetch", "origin"], ["pull", "--ff-only"], ["branch", "n"], ["tag", "t"], ["update-ref", "refs/x", "HEAD"],
            ["symbolic-ref", "HEAD", "refs/heads/n"], ["stash", "push"], ["notes", "add", "-m", "n"],
            ["replace", "a", "b"], ["checkout", "-b", "n"], ["checkout", "n"], ["switch", "-c", "n"], ["rebase", "main"],
            ["bisect", "start"], ["pack-refs", "--all"], ["gc"], ["reflog", "expire", "--all"], ["maintenance", "run"],
            ["worktree", "add", "-b", "n", "p"], ["remote", "rename", "origin", "o"], ["remote", "remove", "origin"],
            ["remote", "prune", "origin"], ["remote", "update"], ["remote", "set-head", "origin", "-a"],
            ["remote", "add", "-f", "o", "u"],
        ]
        let notWalked: [[String]] = [
            ["status"], ["commit", "-m", "x"], ["merge", "--no-edit", "n"], ["reset", "--hard"], ["log"],
            ["rev-parse", "HEAD"], ["remote"], ["remote", "-v"], ["remote", "get-url", "origin"],
            ["remote", "set-url", "origin", "u"], ["remote", "add", "o", "u"], ["remote", "show", "origin"],
            ["worktree", "list"], ["worktree", "remove", "p"], ["ls-remote", "origin"],
            // Round 6f (class T, review RB, RB-13; the package's `symbolicRefWrites`): `symbolic-ref` with one operand and
            // only reading options reads `HEAD` and writes no ref, so it pays for no walk. Its writing forms stay in
            // `walked` above (`symbolic-ref HEAD refs/heads/n`).
            ["symbolic-ref", "HEAD"], ["symbolic-ref", "-q", "HEAD"], ["symbolic-ref", "--quiet", "--short", "HEAD"],
        ]
        let plants: [(path: String, kind: Planted)] = [
            ("C/logs/refs/remotes/origin/b", .linkToFile), ("C/refs/remotes/origin", .linkToDirectory),
            ("C/logs/refs/x", .linkToDirectory), ("C/refs/tags/t", .fifo), ("C/refs/notes/commits", .danglingLink),
            ("T/refs/bisect", .linkToDirectory), ("T/logs/refs/worktree/x", .linkToFile),
        ]
        for (path, kind) in plants {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            let full = layout.path(path)
            try FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try plant(kind, at: full, in: layout.scratch)
            let inAdmin = path.hasPrefix("T/")
            // Integration round 5a (class T): since round 6e (worker E2, item 1's audit) the `worktree` verbs read every
            // administrative directory below `<C>/worktrees` (`worktree list` printed a commit through a link there), so
            // a link planted in T refuses every `worktree` call inside the root, from the main checkout too, and also the
            // `worktree` forms that walk no refs (`ResolverNames.adminDirectoriesHoldNoLink`).
            for args in walked {
                #expect(resolve(layout.worktree, layout.trust, args: args) == .failure(.linkBelowRoot),
                        "\(path): \(args.joined(separator: " ")): linked")
                let main = inAdmin && args.first != "worktree" ? located(layout.mainLocation) : .failure(.linkBelowRoot)
                #expect(resolve(layout.repo, layout.trust, args: args) == main, "\(path): \(args.joined(separator: " ")): main")
            }
            for args in notWalked {
                let linked = !(inAdmin && args.first == "worktree") ? located(layout.linkedLocation) : .failure(.linkBelowRoot)
                #expect(resolve(layout.worktree, layout.trust, args: args) == linked,
                        "\(path): \(args.joined(separator: " ")): not walked")
            }
        }
        // Outside every root the walk does not apply, as the rest of step 5b.
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let outside = OutsideRepository(layout)
        try outside.make()
        try FileManager.default.createDirectory(
            atPath: outside.common + "/logs/refs/remotes/origin", withIntermediateDirectories: true)
        try plant(.linkToFile, at: outside.common + "/logs/refs/remotes/origin/b", in: layout.scratch)
        #expect(resolve(outside.repo, layout.trust, args: ["push", "origin", "HEAD"]) == located(outside.mainLocation))
    }

    /// D5, the identity and the after-call check (fix round 5b: the identity is told the call, `forCall:`). The identity
    /// taken for a call of a verb that updates other refs walks again and records it, and the after-call check then
    /// reports a link that appeared below `refs` or `logs/refs` during the call. An identity taken for the call of another
    /// verb, or for no call (the default), does not walk, and the after-call check does not either.
    @Test func refsWalkRecordedByTheIdentityAndRepeatedAfterTheCall() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let main = layout.mainLocation
        let reflog = layout.path("C/logs/refs/remotes/origin/b")
        try FileManager.default.createDirectory(
            atPath: (reflog as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let push = ["push", "origin", "HEAD:refs/heads/b"]

        #expect(resolve(layout.repo, layout.trust, args: push) == located(main))
        let walked = try #require(HostGitLocationResolver.identity(of: main, forCall: push))
        #expect(HostGitLocationResolver.change(after: main, since: walked) == nil)
        var planted = try plant(.linkToFile, at: reflog, in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: main, since: walked) == .commonChildIdentity, "a link after a push")
        try planted.restore()
        #expect(HostGitLocationResolver.change(after: main, since: walked) == nil, "restored")

        // A link planted between `resolve` and the identity: the identity refuses.
        #expect(resolve(layout.repo, layout.trust, args: push) == located(main))
        planted = try plant(.linkToFile, at: reflog, in: layout.scratch)
        #expect(HostGitLocationResolver.identity(of: main, forCall: push) == nil, "planted before the identity")
        try planted.restore()

        // Another verb, or no call: no walk at the identity, none after the call. What the identity walks is decided by the
        // call it is given and by nothing else: a `resolve` of a pushing call just before does not make the next identity
        // walk, and no `resolve` is needed for one that is told the call.
        #expect(resolve(layout.repo, layout.trust, args: ["status"]) == located(main))
        let plain = try #require(HostGitLocationResolver.identity(of: main, forCall: ["status"]))
        let unknown = try #require(HostGitLocationResolver.identity(of: main))
        #expect(resolve(layout.repo, layout.trust, args: push) == located(main))
        let afterPushResolve = try #require(HostGitLocationResolver.identity(of: main))
        planted = try plant(.linkToFile, at: reflog, in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: main, since: plain) == nil, "status pays for no walk")
        #expect(HostGitLocationResolver.change(after: main, since: unknown) == nil, "no call, no walk")
        #expect(HostGitLocationResolver.change(after: main, since: afterPushResolve) == nil, "nothing is handed over")
        #expect(HostGitLocationResolver.identity(of: main) != nil, "no call: the planted link is not looked at")
        #expect(HostGitLocationResolver.identity(of: layout.linkedLocation, forCall: ["status"]) != nil)
        #expect(HostGitLocationResolver.identity(of: layout.linkedLocation, forCall: push) == nil, "told the call: walks")
        // Global options before the verb do not hide it, as in `resolve`.
        #expect(HostGitLocationResolver.identity(of: main, forCall: ["-C", layout.repo, "-c", "a.b=c", "fetch", "origin"]) == nil)
        try planted.restore()
        let linked = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation, forCall: push))
        planted = try plant(.linkToFile, at: reflog, in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: linked) == .commonChildIdentity,
                "a linked worktree's identity walks too")
        try planted.restore()

        // A real push and fetch leave no change behind.
        let upstream = layout.scratch.path("out/up.git")
        try Git.run(["init", "-q", "--bare", upstream], in: layout.scratch.base)
        try Git.run(["remote", "add", "origin", upstream], in: layout.repo)
        #expect(resolve(layout.repo, layout.trust, args: push) == located(main))
        let beforePush = try #require(HostGitLocationResolver.identity(of: main, forCall: push))
        try Git.run(push, in: layout.repo)
        #expect(exists(layout.common + "/refs/remotes/origin/b"), "the push wrote the remote-tracking ref")
        #expect(HostGitLocationResolver.change(after: main, since: beforePush) == nil, "push")
        let fetch = ["fetch", "origin"]
        #expect(resolve(layout.repo, layout.trust, args: fetch) == located(main))
        let beforeFetch = try #require(HostGitLocationResolver.identity(of: main, forCall: fetch))
        try Git.run(["fetch", "-q", "origin"], in: layout.repo)
        #expect(HostGitLocationResolver.change(after: main, since: beforeFetch) == nil, "fetch")
    }

    /// D5's bounds: more than 50,000 entries in all, or more than 32 directory levels, refuse the verbs that walk (an honest
    /// repository that large packs its refs and expires its reflogs); just below either passes.
    @Test func refsWalkIsBounded() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let push = ["push", "origin", "HEAD"]
        var deep = layout.common + "/refs"
        for level in 1...31 { deep += "/d\(level)" }
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        #expect(resolve(layout.repo, layout.trust, args: push) == located(layout.mainLocation), "32 levels")
        try FileManager.default.createDirectory(atPath: deep + "/d32", withIntermediateDirectories: false)
        #expect(resolve(layout.repo, layout.trust, args: push) == .failure(.linkBelowRoot), "33 levels")
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation), "status does not walk")
        try removeEntry(layout.common + "/refs/d1")

        let many = layout.common + "/refs/many"
        try FileManager.default.createDirectory(atPath: many, withIntermediateDirectories: false)
        for index in 0..<50_000 { #expect(close(open(many + "/r\(index)", O_CREAT | O_WRONLY, 0o644)) == 0) }
        // Round 6d (item 2; honest-use review T1, H2-4): the entry bound is its own case, `tooManyRefs` (M24: `git
        // pack-refs --all`), was `linkBelowRoot`; the depth bound above stays `linkBelowRoot`.
        #expect(resolve(layout.repo, layout.trust, args: push) == .failure(.tooManyRefs), "over 50,000 entries")
        for index in 0..<100 { try removeEntry(many + "/r\(index)") }
        #expect(resolve(layout.repo, layout.trust, args: push) == located(layout.mainLocation), "under 50,000 entries")
        try removeEntry(many)
    }

    // MARK: Fix round 5b: the identity is told the call; names outside ASCII in refs and worktrees

    /// 5b, item 1: what the identity walks follows the call it is given, and nothing is handed over from `resolve`, so it
    /// does not matter which thread or task takes it. With the earlier per-thread slot the identity taken on another thread
    /// than `resolve` (or after a suspension that resumed elsewhere) did not walk, and the after-call check then missed a
    /// link planted below `logs/refs`. Protects `identity(of:forCall:)`'s decision from `arguments`.
    @Test func identityToldTheCallWalksWhicheverThreadOrTaskTakesIt() async throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let main = layout.mainLocation
        let reflog = layout.path("C/logs/refs/remotes/origin/b")
        try FileManager.default.createDirectory(
            atPath: (reflog as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let push = ["push", "origin", "HEAD:refs/heads/b"]
        #expect(resolve(layout.repo, layout.trust, args: push) == located(main))

        /// The identity for `call`, taken on a thread of its own (never this one).
        func onAnotherThread(_ call: [String]) throws -> HostGitLocationIdentity? {
            let finished = Watchdog<[HostGitLocationIdentity?]>()
            Thread.detachNewThread { finished.finish([HostGitLocationResolver.identity(of: main, forCall: call)]) }
            return try #require(finished.wait(seconds: 10))[0]
        }

        // (a) Another thread, told the call: it walks, and the after-call check walks again.
        let viaThread = try #require(try onAnotherThread(push))
        var planted = try plant(.linkToFile, at: reflog, in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: main, since: viaThread) == .commonChildIdentity, "another thread")
        // (b) The link is there before the identity: the identity itself refuses, on another thread too.
        #expect(try onAnotherThread(push) == nil, "planted before the identity, another thread")
        // (c) Told no call, on another thread: no walk.
        #expect(try onAnotherThread([]) != nil, "no call, another thread")
        try planted.restore()

        // (d) A task, after suspension points that may resume on another thread, told the call.
        for _ in 0..<5 { await Task.yield() }
        let viaTask = try #require(await Task.detached { HostGitLocationResolver.identity(of: main, forCall: push) }.value)
        for _ in 0..<5 { await Task.yield() }
        let sameTask = try #require(HostGitLocationResolver.identity(of: main, forCall: push))
        planted = try plant(.linkToFile, at: reflog, in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: main, since: viaTask) == .commonChildIdentity, "another task")
        #expect(HostGitLocationResolver.change(after: main, since: sameTask) == .commonChildIdentity, "after yields")
        try planted.restore()
        #expect(HostGitLocationResolver.change(after: main, since: viaTask) == nil, "restored")
    }

    /// 5b, item 2: a branch name outside ASCII is ordinary and honest, and the ASCII rule of the name check (the directories
    /// read by name: G, C, `objects`, `objects/info`, `objects/pack`) does not reach it. The current branch's `refs/heads/<name>`
    /// and its reflog are reached by path (`chainHolds`, the D2 read), and the complete walk of `refs` and `logs/refs` goes by
    /// kind: a branch, a tag and a remote-tracking ref with such names resolve for an ordinary verb and for a ref-updating
    /// one, and a link at the current branch's reflog, at a neighbouring branch's reflog or below a directory of such a
    /// name is found. Protects the ASCII rule's reach (`listing` is applied to G, C and the `objects` directories only).
    @Test func branchTagAndRemoteNamesOutsideASCIIResolve() throws {
        let names = [
            "caf\u{E9}", "\u{432}\u{435}\u{442}\u{43A}\u{430}/\u{43E}\u{434}\u{438}\u{43D}", "\u{65E5}\u{672C}\u{8A9E}",
        ]
        for name in names {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let root = try scratch.directory("q")
            let repo = root + "/r"
            let common = repo + "/.git"
            try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
            try Git.run(["init", "-q", "-b", name, repo], in: repo)
            try Git.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
            try Git.run(["branch", "\u{E9}t\u{E9}"], in: repo)
            try Git.run(["tag", "v\u{E9}"], in: repo)
            try Git.run(["update-ref", "refs/remotes/r\u{E9}mote/\u{43C}\u{430}\u{439}\u{43D}", "HEAD"], in: repo)
            let main = HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
            let trust = trustSnapshot(recorded: [common], roots: [root])
            #expect(exists(common + "/refs/heads/" + name), "\(name): the branch is a loose ref")
            #expect(exists(common + "/logs/refs/heads/" + name), "\(name): and has a reflog")

            // Resolves: an ordinary verb, and the verbs that walk every ref and reflog (names outside ASCII everywhere).
            for args in [["status"], ["commit", "-m", "x"], ["push", "origin", "HEAD"], ["branch", "n"], ["fetch", "r\u{E9}mote"],
                         ["checkout", "-b", "n"]] {
                #expect(resolve(repo, trust, args: args) == located(main), "\(name): \(args.joined(separator: " "))")
            }
            let walked = try #require(HostGitLocationResolver.identity(of: main, forCall: ["push", "origin", "HEAD"]))
            #expect(HostGitLocationResolver.change(after: main, since: walked) == nil, "\(name): the walk passes")
            #expect(HostGitLocationResolver.identity(of: main) != nil, "\(name): identity without a call")

            // The current branch's own reflog as a link: found by path, for an ordinary verb too.
            let ownLog = common + "/logs/refs/heads/" + name
            var planted = try plant(.linkToFile, at: ownLog, in: scratch)
            #expect(resolve(repo, trust) == .failure(.linkBelowRoot), "\(name): own reflog, status")
            #expect(resolve(repo, trust, args: ["push", "origin", "HEAD"]) == .failure(.linkBelowRoot), "\(name): own reflog, push")
            try planted.restore()
            // The branch made symbolic: the D2 read of its loose file by path.
            let loose = common + "/refs/heads/" + name
            let saved = try Data(contentsOf: URL(fileURLWithPath: loose))
            try writeText("ref: refs/heads/\u{E9}t\u{E9}\n", to: loose)
            // Round 6d (item 2, R6-3): `symbolicBranch` (M21), was `linkBelowRoot`.
            #expect(resolve(repo, trust) == .failure(.symbolicBranch), "\(name): symbolic")
            try saved.write(to: URL(fileURLWithPath: loose))
            #expect(resolve(repo, trust) == located(main), "\(name): restored")

            // A neighbouring branch's reflog, a tag directory and a remote-tracking directory of such names: only the walk
            // looks, so only a verb that walks refuses; the walk found the entries by their kinds, whatever the names.
            let neighbours: [(place: String, kind: Planted)] = [
                ("logs/refs/heads/\u{E9}t\u{E9}", .linkToFile), ("refs/tags/v\u{E9}", .linkToFile),
                ("logs/refs/remotes/r\u{E9}mote", .linkToDirectory),
            ]
            for (place, kind) in neighbours {
                planted = try plant(kind, at: common + "/" + place, in: scratch)
                #expect(resolve(repo, trust) == located(main), "\(name): \(place), status")
                #expect(resolve(repo, trust, args: ["push", "origin", "HEAD"]) == .failure(.linkBelowRoot),
                        "\(name): \(place), push")
                try planted.restore()
            }
            #expect(resolve(repo, trust, args: ["push", "origin", "HEAD"]) == located(main), "\(name): all restored")
        }
    }

    /// 5b, item 2: a linked worktree created at a path whose last component is outside ASCII. Real git (2.47.3) names the
    /// administrative directory `<C>/worktrees/<last component>` byte for byte (also a decomposed one), so the name of `T` is
    /// outside ASCII. DECIDED: it resolves. The name is the one directory name the resolver never looks up by a constant
    /// (it is reached by the pointer's own bytes, checked by `realpath` and the recorded set, `checkShape`), so no fold
    /// has to find it and nothing can hide behind it; the ASCII rule is for names git opens by constant. The names INSIDE
    /// `T` stay subject to the rule (`nameOutsideASCIIRefused`). The walk of `<T>/refs` reaches such a `T`.
    @Test func linkedWorktreeNamedOutsideASCIIResolves() throws {
        for leaf in ["tr\u{E9}\u{E9}", "\u{65E5}\u{672C}\u{8A9E}"] {
            let scratch = try Scratch()
            defer { scratch.remove() }
            let root = try scratch.directory("q")
            let repo = root + "/r"
            let common = repo + "/.git"
            try Fixture.repository(at: repo)
            let tree = root + "/wt/" + leaf
            try Fixture.worktree(of: repo, at: tree, branch: "wt1")
            let names = try FileManager.default.contentsOfDirectory(atPath: common + "/worktrees")
            #expect(names.map { $0.precomposedStringWithCanonicalMapping } == [leaf], "\(leaf): git names it as the path's last component")
            let admin = common + "/worktrees/" + (names.first ?? leaf)
            let main = HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
            let linked = HostGitLocation(workTree: tree, gitDirectory: admin, commonDirectory: common, isLinkedWorktree: true)
            let trust = trustSnapshot(recorded: [common], roots: [root])

            let push = ["push", "origin", "HEAD"]
            for args in [["status"], ["commit", "-m", "x"], push, ["checkout", "-b", "n"]] {
                #expect(resolve(tree, trust, args: args) == located(linked), "\(leaf): \(args.joined(separator: " "))")
                #expect(resolve(repo, trust, args: args) == located(main), "\(leaf): main, \(args.joined(separator: " "))")
            }
            let identity = try #require(HostGitLocationResolver.identity(of: linked, forCall: push))
            #expect(HostGitLocationResolver.change(after: linked, since: identity) == nil, "\(leaf): no change")
            // The walk reaches `<T>/refs` of such a `T`; the names inside `T` are still ASCII-only.
            let planted = try plant(.linkToDirectory, at: admin + "/refs/bisect", in: scratch)
            #expect(resolve(tree, trust) == located(linked), "\(leaf): status")
            #expect(resolve(tree, trust, args: push) == .failure(.linkBelowRoot), "\(leaf): push")
            #expect(HostGitLocationResolver.change(after: linked, since: identity) == .commonChildIdentity, "\(leaf): after")
            try planted.restore()
            let inside = try plant(.regularFile, at: admin + "/ind\u{E9}x", in: scratch)
            #expect(resolve(tree, trust) == .failure(.linkBelowRoot), "\(leaf): a name outside ASCII inside T")
            try inside.restore()
            #expect(resolve(tree, trust) == located(linked), "\(leaf): restored")
        }
    }

    // MARK: Fix round 4: D6, `objects/info` and `objects/pack`

    /// D6: no direct child of `objects/info` or `objects/pack` is a link (measured: a fetch with `fetch.writeCommitGraph`
    /// wrote `commit-graph-chain` and a graph file through a link at `objects/info/commit-graphs`), the names git writes in
    /// `objects/info` have their kinds, and git's own commit-graph and repack writes pass.
    @Test func objectInfoAndPackChildrenChecked() throws {
        let cases: [(path: String, kind: Planted)] = [
            ("C/objects/info/commit-graphs", .linkToDirectory), ("C/objects/info/commit-graphs", .regularFile),
            ("C/objects/info/commit-graph", .linkToFile), ("C/objects/info/commit-graph", .fifo),
            ("C/objects/info/packs", .danglingLink), ("C/objects/info/grafts", .directory),
            ("C/objects/info/http-alternates", .linkToFile), ("C/objects/info/other", .danglingLink),
            ("C/objects/pack/pack-0.pack", .linkToFile), ("C/objects/pack/multi-pack-index", .danglingLink),
        ]
        for (path, kind) in cases {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            try FileManager.default.createDirectory(
                atPath: layout.common + "/objects/pack", withIntermediateDirectories: true)
            try plant(kind, at: layout.path(path), in: layout.scratch)
            guard let results = resolveBothWithoutBlocking(layout) else {
                Issue.record("\(path): the resolver blocked for 10 seconds")
                continue
            }
            #expect(results.main == .failure(.linkBelowRoot), "\(path): main")
            #expect(results.linked == .failure(.linkBelowRoot), "\(path): linked")
        }
        // git's own writes: a split commit-graph, a repack, a fetch writing a commit-graph.
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        let identity = try #require(HostGitLocationResolver.identity(of: layout.mainLocation))
        try Git.run(["commit-graph", "write", "--split", "--reachable"], in: layout.repo)
        try Git.run(["repack", "-q", "-a", "-d"], in: layout.repo)
        let upstream = layout.scratch.path("out/up")
        try Fixture.repository(at: upstream)
        try Git.run(["-c", "fetch.writeCommitGraph=true", "fetch", "-q", upstream, "main:refs/remotes/up/main"], in: layout.repo)
        #expect(exists(layout.common + "/objects/info/commit-graphs"), "git wrote a split commit-graph")
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        #expect(HostGitLocationResolver.change(after: layout.mainLocation, since: identity) == nil)
        // A link appearing there during the call is a change.
        let planted = try plant(.linkToDirectory, at: layout.common + "/objects/info/commit-graphs", in: layout.scratch)
        #expect(HostGitLocationResolver.change(after: layout.mainLocation, since: identity) == .commonChildIdentity)
        try planted.restore()
    }

    /// D6's bound on `objects/pack`: more than 10,000 entries refuse; fewer pass.
    @Test func packDirectoryReadIsBounded() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let pack = layout.common + "/objects/pack"
        try FileManager.default.createDirectory(atPath: pack, withIntermediateDirectories: true)
        for index in 0..<10_001 { #expect(close(open(pack + "/tmp_\(index)", O_CREAT | O_WRONLY, 0o644)) == 0) }
        // Integration round 5a (class T): round 6d (W0's case (i), mapped by W2) gives this bound its own cause, M25
        // `tooManyPacks` ("too many pack files"), where it was the general `linkBelowRoot`.
        #expect(resolve(layout.repo, layout.trust) == .failure(.tooManyPacks))
        for index in 0..<10 { try removeEntry(pack + "/tmp_\(index)") }
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        for index in 10..<10_001 { try removeEntry(pack + "/tmp_\(index)") }
    }

    // MARK: Fix round 4: D7, N1 and N9

    /// D7, the resolver's part, on a volume that keeps case: the remembered set is keyed by the folded common directory, so
    /// a repository whose common directory folds like one `resolve` found inside a root is checked as inside one, even when
    /// the current snapshot lists no root (stricter only).
    @Test(.enabled(if: !Volume.temporaryFoldsCase, "needs a case-sensitive volume to hold both folders"))
    func rememberedSetIgnoresLetterCase() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(resolve(layout.repo, layout.trust) == located(layout.mainLocation))
        let variant = layout.root + "/R"
        try Fixture.repository(at: variant)
        try plant(.linkToFile, at: variant + "/.git/COMMIT_EDITMSG", in: layout.scratch)
        let location = HostGitLocation(
            workTree: variant, gitDirectory: variant + "/.git", commonDirectory: variant + "/.git", isLinkedWorktree: false)
        HostGitTrust.$override.withValue(trustSnapshot(roots: [])) {
            #expect(HostGitLocationResolver.identity(of: location) == nil)
        }
    }

    /// D7 on a volume that ignores case: `.git` renamed to `.GIT` gives the common directory the new spelling on disk;
    /// `resolve` returns that spelling for a linked worktree (the spelling is the disk's, whoever spelled the call), and the
    /// remembered set still knows it as found inside a root.
    @Test(.enabled(if: Volume.temporaryFoldsCase, "needs a case-insensitive volume"))
    func caseRenamedCommonDirectoryStaysRemembered() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
        #expect(rename(layout.common, layout.repo + "/.GIT") == 0)
        // Built by hand, not resolved: a `resolve` inside the root would remember the new spelling by itself.
        let renamed = HostGitLocation(
            workTree: layout.worktree, gitDirectory: layout.repo + "/.GIT/worktrees/w1",
            commonDirectory: layout.repo + "/.GIT", isLinkedWorktree: true)
        try plant(.linkToFile, at: renamed.gitDirectory + "/COMMIT_EDITMSG", in: layout.scratch)
        HostGitTrust.$override.withValue(trustSnapshot(roots: [])) {
            #expect(HostGitLocationResolver.identity(of: renamed) == nil)
        }
    }

    /// N1 of delta review 2: an ancestor of W or C replaced, during the call, by a link to the same directory keeps every
    /// `lstat` identity (they follow it) but not the path: a change.
    @Test func ancestorLinkToTheSameDirectoryIsAChange() throws {
        for ancestor in ["wt", "r"] {
            let layout = try Layout()
            defer { layout.scratch.remove() }
            #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
            let identity = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
            let path = layout.root + "/" + ancestor
            #expect(rename(path, path + "-real") == 0)
            try makeLink(path, to: path + "-real")
            let expected: HostGitLocationChange = ancestor == "wt" ? .workTreeIdentity : .commonIdentity
            #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == expected, "\(ancestor)")
            try removeEntry(path)
            #expect(rename(path + "-real", path) == 0)
            #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == nil, "\(ancestor) back")
        }
    }

    /// N9 of delta review 2, on a volume that keeps both Unicode normal forms (ext4; measured first): a path is compared
    /// with its resolution, a recorded directory and a pointer's content byte for byte. A link from the composed name to a
    /// folder with the decomposed name, and a recorded entry in the other form, do not pass.
    @Test(.enabled(if: Volume.temporaryKeepsNormalForms, "needs a volume that keeps both normal forms"))
    func pathComparisonsAreByteExact() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        // A repository at `<root>/café/x`, `café` decomposed; the composed `café` a link to it, so the last component of
        // every path through it is a real directory and only `realpath` sees the link.
        let decomposed = layout.root + "/cafe\u{301}"
        let composed = layout.root + "/caf\u{E9}"
        try Fixture.repository(at: decomposed + "/x")
        try makeLink(composed, to: decomposed)
        let viaLink = HostGitLocation(
            workTree: composed + "/x", gitDirectory: composed + "/x/.git", commonDirectory: composed + "/x/.git",
            isLinkedWorktree: false)
        #expect(HostGitLocationResolver.identity(of: viaLink) == nil, "realpath answers the other form")
        try removeEntry(composed)
        let trust = trustSnapshot(recorded: [layout.common, composed + "/x/.git"], roots: [layout.root])
        #expect(resolve(decomposed + "/x", trust) == .failure(.pointerMismatch), "recorded in the other form only")
        let exact = trustSnapshot(recorded: [layout.common, decomposed + "/x/.git"], roots: [layout.root])
        #expect(resolve(decomposed + "/x", exact) == located(HostGitLocation(
            workTree: decomposed + "/x", gitDirectory: decomposed + "/x/.git", commonDirectory: decomposed + "/x/.git",
            isLinkedWorktree: false)))
        // `<T>/commondir` rewritten during the call: the same bytes are no change, the other normal form of the same text
        // is one (Swift's `==` takes the two as equal).
        #expect(resolve(layout.worktree, layout.trust) == located(layout.linkedLocation))
        let identity = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
        let original = try String(contentsOfFile: layout.admin + "/commondir", encoding: .utf8)
        try writeText(original, to: layout.admin + "/commondir")
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: identity) == nil, "the same bytes")
        try writeText("../../../../\u{C5}/../r/.git\n", to: layout.admin + "/commondir")
        let before = try #require(HostGitLocationResolver.identity(of: layout.linkedLocation))
        try writeText("../../../../A\u{30A}/../r/.git\n", to: layout.admin + "/commondir")
        #expect(HostGitLocationResolver.change(after: layout.linkedLocation, since: before) == .commondir, "other form")
    }

    // MARK: Fix round 3, item 3: comparisons against recorded directories fold

    /// A recorded common directory spelled in another letter case names the repository on a case-insensitive volume. What
    /// counts depends on what `realpath` answers there, which the test measures first; on a case-sensitive volume the two
    /// spellings are two folders and the test does not run.
    @Test(.enabled(if: Volume.temporaryFoldsCase, "needs a case-insensitive volume: elsewhere the spellings are two folders"))
    func recordedCommonDirectoryInAnotherLetterCase() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let variantRoot = layout.scratch.path("Q/R")
        let trust = trustSnapshot(recorded: [variantRoot + "/.git"], roots: [layout.root])
        guard realPathBytes(variantRoot + "/.git") == Array(layout.common.utf8) else {
            #expect(resolve(layout.repo, trust) == .failure(.pointerMismatch),
                    "realpath answers the given spelling: a third spelling stays unrecorded")
            return
        }
        #expect(resolve(layout.repo, trust) == located(layout.mainLocation))
        #expect(resolve(layout.worktree, trust) == located(layout.linkedLocation))
        HostGitTrust.$pending.withValue(variantRoot) {
            #expect(resolve(layout.repo, trustSnapshot(roots: [layout.root])) == located(layout.mainLocation), "pending")
        }
    }

    /// The other direction, on a volume that can hold both names: a recorded spelling in another letter case that is a
    /// link to the repository's folder is not that repository's spelling, and does not record it.
    @Test(.enabled(if: !Volume.temporaryFoldsCase, "needs a case-sensitive volume to hold both names"))
    func caseVariantOfARecordedDirectoryThroughALinkStaysUnrecorded() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try makeLink(layout.root + "/R", to: layout.repo)
        let trust = trustSnapshot(recorded: [layout.root + "/R/.git"], roots: [layout.root])
        #expect(resolve(layout.repo, trust) == .failure(.pointerMismatch))
        #expect(resolve(layout.worktree, trust) == .failure(.pointerMismatch))
    }

    /// `HostGitTrustOwners.union` (fix round 3, item 3): a directory one owner exempts is not exempt when another owner
    /// records it in another letter case without exempting it, or has a root in another letter case enclosing its folder.
    /// Pure strings: every volume.
    @Test func unionFoldsItsExemptionComparisons() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let first = TrustOwner()
        let second = TrustOwner()
        let exempt = scratch.path("u/Repo/.git")
        HostGitTrust.publish(trustSnapshot(recorded: [exempt], roots: [scratch.path("r1")], exempt: [exempt]), by: first)
        HostGitTrust.publish(trustSnapshot(recorded: [], roots: [scratch.path("r2")]), by: second)
        withExtendedLifetime((first, second)) {
            #expect(HostGitTrust.current.keepsRepositoryPrograms(commonDirectory: exempt), "control: exempt")
        }
        HostGitTrust.publish(trustSnapshot(recorded: [scratch.path("u/repo/.git")], roots: [scratch.path("r2")]), by: second)
        withExtendedLifetime((first, second)) {
            #expect(!HostGitTrust.current.keepsRepositoryPrograms(commonDirectory: exempt), "recorded, not exempt, elsewhere")
        }
        HostGitTrust.publish(trustSnapshot(recorded: [], roots: [scratch.path("U")]), by: second)
        withExtendedLifetime((first, second)) {
            #expect(!HostGitTrust.current.keepsRepositoryPrograms(commonDirectory: exempt), "inside another owner's root")
        }
    }

    // MARK: Fix round 2, item 3: the spelling of a path

    /// Every volume: a path spelled as on disk keeps its exact bytes; on a case-sensitive volume a path that differs only
    /// in letter case names nothing, and nothing is respelled.
    @Test func exactSpellingKeptAndCaseSensitiveVolumeUnchanged() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let result = resolve(layout.repo, layout.trust)
        #expect(result == located(layout.mainLocation))
        if case .success(.some(let location)) = result {
            #expect(location.commonDirectory.utf8.elementsEqual(layout.common.utf8))
        }
        if !Volume.foldsCase(in: layout.scratch) {
            #expect(resolve(layout.root + "/R", layout.trust) == .failure(.pointerMismatch), "case-sensitive volume")
            #expect(resolve(layout.root + "/WT/w1", layout.trust) == .failure(.pointerMismatch), "case-sensitive volume")
        }
    }

    /// Condition (3) of the rule: a link whose name differs from its target's only in letter case is never adopted as a
    /// spelling. Only a case-sensitive volume can hold both names.
    @Test(.enabled(if: !Volume.temporaryFoldsCase, "needs a case-sensitive volume to hold both names"))
    func linkSpelledLikeItsTargetNeverRespelled() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        try makeLink(layout.root + "/R", to: layout.repo)
        try makeLink(layout.root + "/WT", to: layout.root + "/wt")
        #expect(resolve(layout.root + "/R", layout.trust) == .failure(.pointerMismatch))
        #expect(resolve(layout.root + "/WT/w1", layout.trust) == .failure(.pointerMismatch))
        #expect(HostGitLocationResolver.checkWorkTree(layout.root + "/WT/w1", trust: layout.trust)
            == .failure(.pointerMismatch))
    }

    /// A case-insensitive volume (APFS and HFS+ by default): what is checked depends on what `realpath` answers there,
    /// which the test measures first. When it answers with the names on disk (Apple's Libc takes each component's
    /// `ATTR_CMN_NAME`), every spelling yields the location, and the repository key, of the names on disk, including a
    /// worktree whose back-link git wrote in another spelling. When it answers with the given spelling, the step changes
    /// nothing and the recorded spelling decides.
    @Test(.enabled(if: Volume.temporaryFoldsCase, "needs a case-insensitive volume"))
    func caseVariantResolvesToTheDiskSpelling() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let variantRepo = layout.root + "/R"
        let variantTree = layout.root + "/WT/w1"
        let variantRoot = layout.scratch.path("Q/r")
        let answersDiskNames = realPathBytes(variantRepo) == Array(layout.repo.utf8)
        guard answersDiskNames else {
            #expect(resolve(variantRepo, layout.trust) == .failure(.pointerMismatch),
                    "realpath answers the given spelling: nothing respelled, the recorded spelling decides")
            return
        }
        #expect(resolve(variantRepo, layout.trust) == located(layout.mainLocation), "realpath answers the disk names")
        #expect(resolve(variantRoot, layout.trust) == located(layout.mainLocation), "realpath answers the disk names")
        #expect(resolve(variantTree, layout.trust) == located(layout.linkedLocation), "realpath answers the disk names")
        #expect(HostGitLocationResolver.checkWorkTree(variantTree, trust: layout.trust) == .success(layout.linkedLocation))
        if case .success(.some(let location)) = resolve(variantRepo, layout.trust) {
            #expect(location.commonDirectory.utf8.elementsEqual(layout.common.utf8))
            #expect(HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory)
                == HostGitProfile.repositoryKey(commonDirectory: layout.common))
        }
        // git writes a new worktree's back-link in the spelling it was given.
        try Git.run(["worktree", "add", "-q", "-b", "w2", layout.root + "/WT/w2"], in: layout.repo)
        let second = HostGitLocation(
            workTree: layout.root + "/wt/w2", gitDirectory: layout.common + "/worktrees/w2",
            commonDirectory: layout.common, isLinkedWorktree: true)
        #expect(resolve(layout.root + "/wt/w2", layout.trust) == located(second))
        #expect(resolve(layout.root + "/WT/w2", layout.trust) == located(second))
    }

    /// The Unicode normal form, on every volume. A repository whose folder name is stored composed (`é` as one code point),
    /// asked for in the decomposed form: on a volume that ignores the normal form, and where `realpath` answers the stored
    /// name, the location carries the stored bytes and the same repository key; on a volume that compares bytes (Linux),
    /// the decomposed spelling names nothing and nothing is respelled.
    @Test func normalFormVariantYieldsOneSpelling() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let composed = layout.root + "/caf\u{E9}"
        let decomposed = layout.root + "/cafe\u{301}"
        // Made by bytes: a repository at an ASCII path, renamed with rename(2), so no API chooses the stored form.
        let ascii = layout.root + "/cafe-ascii"
        try Fixture.repository(at: ascii)
        #expect(rename(ascii, composed) == 0)
        let trust = trustSnapshot(recorded: [layout.common, composed + "/.git"], roots: [layout.root])
        let expected = HostGitLocation(
            workTree: composed, gitDirectory: composed + "/.git", commonDirectory: composed + "/.git",
            isLinkedWorktree: false)
        // The bytes the volume stores (HFS+ would have stored the decomposed form).
        let stored = try #require(realPathBytes(composed))
        let direct = resolve(composed, trust)
        #expect(direct == located(expected))
        guard case .success(.some(let viaComposed)) = direct else { return }
        #expect(Array(viaComposed.commonDirectory.utf8) == stored + Array("/.git".utf8), "the stored bytes")
        guard lstatSucceeds(decomposed) else {
            #expect(resolve(decomposed, trust) == .failure(.pointerMismatch), "a volume that compares bytes")
            return
        }
        let result = resolve(decomposed, trust)
        #expect(result == located(expected), "a volume that ignores the normal form")
        guard case .success(.some(let viaDecomposed)) = result else { return }
        if realPathBytes(decomposed) == stored {
            #expect(Array(viaDecomposed.commonDirectory.utf8) == stored + Array("/.git".utf8),
                    "realpath answers the stored form: one spelling")
            #expect(HostGitProfile.repositoryKey(commonDirectory: viaDecomposed.commonDirectory)
                == HostGitProfile.repositoryKey(commonDirectory: viaComposed.commonDirectory), "one repository key")
        }
    }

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

    @Test func linkAboveRootFollowed() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        // `<scratch>/alias` -> `<scratch>`: a link above the root, as `/var` is on macOS.
        let alias = layout.scratch.path("alias")
        try makeLink(alias, to: layout.scratch.base)
        #expect(resolve(alias + "/q/wt/w1", layout.trust) == located(layout.linkedLocation))
        #expect(resolve(alias + "/q/r", layout.trust) == located(layout.mainLocation))
    }

    @Test func walkStopsAtOutermostAgentRoot() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        // The user's own repository encloses the agent-writable root (a dotfiles repository in the home folder).
        let user = scratch.path("u")
        try Fixture.repository(at: user)
        let outer = try scratch.directory("u/q")
        let project = try scratch.directory("u/q/proj")
        let sub = try scratch.directory("u/q/proj/sub")
        let trust = trustSnapshot(recorded: [project + "/.git"], roots: [outer, project])
        #expect(resolve(project, trust) == .failure(.unsupportedLayout))
        #expect(resolve(sub, trust) == .failure(.unsupportedLayout))
        // Without the enclosing repository: no repository.
        try removeEntry(user + "/.git")
        #expect(resolve(project, trust) == .failure(.noRepository))
    }

    @Test func linkFreePathRefusesALinkBelowARoot() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        #expect(HostGitLocationResolver.linkFreePath(layout.worktree, trust: layout.trust) == layout.worktree)
        #expect(HostGitLocationResolver.linkFreePath(layout.worktree + "/../w1/.", trust: layout.trust) == layout.worktree)
        let below = layout.root + "/lnk"
        try makeLink(below, to: layout.root + "/wt")
        #expect(HostGitLocationResolver.linkFreePath(below + "/w1", trust: layout.trust) == nil)
        let above = layout.scratch.path("alias")
        try makeLink(above, to: layout.scratch.base)
        #expect(HostGitLocationResolver.linkFreePath(above + "/q/wt/w1", trust: layout.trust) == layout.worktree)
        // A non-directory below a root is refused too.
        try writeText("x", to: layout.root + "/file")
        #expect(HostGitLocationResolver.linkFreePath(layout.root + "/file", trust: layout.trust) == nil)
    }

    // MARK: Layouts and scopes

    @Test func unsupportedLayoutForSandboxedProject() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        // The sandboxed project's folder is itself a linked worktree of a repository outside the roots.
        let upstream = layout.scratch.path("out/up")
        try Fixture.repository(at: upstream)
        let project = layout.root + "/proj"
        try Fixture.worktree(of: upstream, at: project, branch: "proj")
        let trust = trustSnapshot(recorded: [layout.common, project + "/.git"], roots: [layout.root])
        #expect(resolve(project, trust) == .failure(.unsupportedLayout))
        #expect(HostGitLocationResolver.checkWorkTree(project, trust: trust) == .failure(.unsupportedLayout))
    }

    @Test func pendingScopeAcceptsItsRootAndItsWorktreesOnly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("q")
        let pending = root + "/p"
        try Fixture.repository(at: pending)
        let pendingWorktree = root + "/wt/pw"
        try Fixture.worktree(of: pending, at: pendingWorktree, branch: "pw")
        let otherRoot = root + "/o"
        try Fixture.repository(at: otherRoot)
        // A forged admin directory under the pending root, and a worktree whose pointers name it consistently.
        let forgedCommon = pending + "/fake"
        let forgedAdmin = forgedCommon + "/worktrees/x"
        let forgedTree = try scratch.directory("q/wt/fw")
        try FileManager.default.createDirectory(atPath: forgedAdmin + "/refs", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: forgedCommon + "/objects", withIntermediateDirectories: true)
        try writeText("ref: refs/heads/main\n", to: forgedCommon + "/HEAD")
        try writeText("ref: refs/heads/main\n", to: forgedAdmin + "/HEAD")
        try writeText("../..\n", to: forgedAdmin + "/commondir")
        try writeText(forgedTree + "/.git\n", to: forgedAdmin + "/gitdir")
        try writeText("gitdir: \(forgedAdmin)\n", to: forgedTree + "/.git")

        let trust = trustSnapshot(roots: [root])
        let main = HostGitLocation(
            workTree: pending, gitDirectory: pending + "/.git", commonDirectory: pending + "/.git", isLinkedWorktree: false)
        let linked = HostGitLocation(
            workTree: pendingWorktree, gitDirectory: pending + "/.git/worktrees/pw", commonDirectory: pending + "/.git",
            isLinkedWorktree: true)

        HostGitTrust.$pending.withValue(pending) {
            #expect(resolve(pending, trust) == located(main))
            #expect(resolve(pendingWorktree, trust) == located(linked))
            #expect(resolve(forgedTree, trust) == .failure(.pointerMismatch))
            #expect(resolve(otherRoot, trust) == .failure(.pointerMismatch))
        }
        #expect(resolve(pending, trust) == .failure(.pointerMismatch))
        #expect(resolve(pendingWorktree, trust) == .failure(.pointerMismatch))
    }

    // MARK: Section 3.2: the union of owners

    @Test func trustMergeUnionsLaunchRecoveryProjects() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let launched = try layout.scratch.directory("out/launched")
        let owner = TrustOwner()
        HostGitTrust.publish(layout.trust, by: owner)
        HostGitTrust.merge(
            projects: [Project(name: "launched", rootPath: launched, defaultBranch: "main")], by: owner)
        withExtendedLifetime(owner) {
            let current = HostGitTrust.current
            #expect(current.recordedCommonDirectories.contains(layout.common))
            #expect(current.recordedCommonDirectories.contains(launched + "/.git"))
            #expect(current.agentWritableRoots.contains(layout.root))
        }

        // An owner that has published nothing yet starts from the base roots.
        let fresh = TrustOwner()
        let other = try layout.scratch.directory("out/other")
        HostGitTrust.merge(projects: [Project(name: "other", rootPath: other, defaultBranch: "main")], by: fresh)
        withExtendedLifetime(fresh) {
            let current = HostGitTrust.current
            #expect(current.recordedCommonDirectories.contains(other + "/.git"))
            let base = HostGitTrustSnapshot.initial(
                controlBase: ProjectCloner.controlBase, sessionsRoot: NucleicPaths.storageLocations.sessions.path)
            for root in base.agentWritableRoots {
                #expect(current.agentWritableRoots.contains(root))
            }
        }
    }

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

    @Test func deallocatedOwnerDropsOut() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let gone = scratch.path("gone/.git")
        do {
            let owner = TrustOwner()
            HostGitTrust.publish(trustSnapshot(recorded: [gone], roots: [scratch.path("r")]), by: owner)
            withExtendedLifetime(owner) {
                #expect(HostGitTrust.current.recordedCommonDirectories.contains(gone))
            }
        }
        #expect(!HostGitTrust.current.recordedCommonDirectories.contains(gone))
        #expect(!HostGitTrust.current.agentWritableRoots.contains(scratch.path("r")))
    }

    @Test func overrideWinsOverUnion() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let owner = TrustOwner()
        let published = scratch.path("published/.git")
        HostGitTrust.publish(trustSnapshot(recorded: [published], roots: [scratch.path("r")]), by: owner)
        let replacement = trustSnapshot(recorded: [scratch.path("override/.git")], roots: [scratch.path("o")])
        withExtendedLifetime(owner) {
            HostGitTrust.$override.withValue(replacement) {
                #expect(HostGitTrust.current == replacement)
            }
            #expect(HostGitTrust.current.recordedCommonDirectories.contains(published))
        }
    }

    // MARK: Section 3.10: the quarantine set

    @Test func quarantineSetIsPerRepository() {
        // Two `HostGitProfile.repositoryKey`-shaped keys (16 hexadecimal digits) that share their first 8 (H3-D118).
        let prefix = String(format: "%08x", UInt32.random(in: 0...UInt32.max))
        let first = prefix + "00000001"
        let second = prefix + "00000002"
        #expect(!HostGitQuarantine.contains(repositoryHash: first))
        HostGitQuarantine.add(repositoryHash: first)
        #expect(HostGitQuarantine.contains(repositoryHash: first))
        #expect(!HostGitQuarantine.contains(repositoryHash: second))
        #expect(!HostGitQuarantine.contains(repositoryHash: prefix))
        HostGitQuarantine.add(repositoryHash: second)
        #expect(HostGitQuarantine.contains(repositoryHash: first))
        #expect(HostGitQuarantine.contains(repositoryHash: second))
    }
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

@Suite("Host git location resolver, after part D")
struct HostGitLocationResolverAfterPartDTests {
    /// Section 3.5.1 step 7 and H3-D37: a read-class call with no repository inside an agent-writable root returns status
    /// 128 and git's own text without spawning. The runner is pointed at a marker `git` that records its arguments and
    /// exits 0, so a spawn of the call itself would show in the log and as status 0.
    @Test func noRepositoryReadReturnsFailedResult() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let root = try scratch.directory("q")
        let empty = try scratch.directory("q/empty")
        let bin = try scratch.directory("bin")
        let log = scratch.path("marker.log")
        let marker = bin + "/git"
        try writeText(
            """
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(log)'
            case "$*" in *version*) echo 'git version 2.39.5' ;; esac
            exit 0

            """, to: marker)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: marker)

        let trust = trustSnapshot(roots: [root])
        let result = try await HostGitTrust.$override.withValue(trust) {
            try await GitRunner(executable: marker).run(["rev-parse", "--show-toplevel"], in: empty)
        }
        #expect(result.status == 128)
        #expect(result.stderr.contains("fatal: not a git repository (or any of the parent directories): .git"))
        let logged = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        #expect(!logged.contains("rev-parse"))
    }
}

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

/// A repository outside every agent-writable root of a `Layout`: `out/r2`, with its linked worktree `out/w2`.
private struct OutsideRepository {
    let repo: String
    let tree: String

    init(_ layout: Layout) {
        repo = layout.scratch.path("out/r2")
        tree = layout.scratch.path("out/w2")
    }

    var common: String { repo + "/.git" }
    var mainLocation: HostGitLocation {
        HostGitLocation(workTree: repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
    }
    var linkedLocation: HostGitLocation {
        HostGitLocation(workTree: tree, gitDirectory: common + "/worktrees/w2", commonDirectory: common, isLinkedWorktree: true)
    }

    func make() throws {
        try Fixture.repository(at: repo)
        try Fixture.worktree(of: repo, at: tree, branch: "w2")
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
    /// Whether it finds a name in another letter case (APFS and HFS+ by default; not ext4).
    static var temporaryFoldsCase: Bool {
        guard let scratch = try? Scratch() else { return false }
        defer { scratch.remove() }
        return foldsCase(in: scratch)
    }

    static func foldsCase(in scratch: Scratch) -> Bool {
        guard (try? scratch.directory("caseprobe")) != nil else { return false }
        return lstatSucceeds(scratch.path("CASEPROBE"))
    }

    /// Whether it keeps the two Unicode normal forms of a name apart (ext4; not APFS or HFS+), measured (fix round 4).
    static var temporaryKeepsNormalForms: Bool {
        guard let scratch = try? Scratch() else { return false }
        defer { scratch.remove() }
        guard (try? scratch.directory("caf\u{E9}")) != nil else { return false }
        return !lstatSucceeds(scratch.path("cafe\u{301}"))
    }
}

/// By `lstat`: the name exists (a link counts).
private func lstatSucceeds(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

/// The exact bytes `realpath(3)` answers; nil when the path does not resolve.
private func realPathBytes(_ path: String) -> [UInt8]? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map { UInt8(bitPattern: $0) }
}

// MARK: - Suite 4: the DEBUG test prefixes and the D12 check (fix round 6c, G1)

#if DEBUG
@Suite("Host git location resolver, test prefixes and H3-D12")
struct HostGitLocationResolverTestPrefixTests {
    /// G1 (entry E18 of h3-int-3b): the prefix seam stands in for "this common directory is recorded". It must not make a
    /// linked worktree's pointer FILE count as a recorded common directory, which `pointerFile`'s D12 check refuses as an
    /// unsupported layout. Protects the `isRecordedInTrust` call in `pointerFile`.
    @Test func linkedWorktreeBelowATrustedPrefixResolves() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        // Nothing recorded: the prefix alone makes `Q/r/.git` recorded.
        let trust = trustSnapshot(roots: [layout.root])
        HostGitTrust.$testTrustedPrefixes.withValue([layout.root + "/"]) {
            #expect(resolve(layout.worktree, trust) == located(layout.linkedLocation))
            #expect(HostGitLocationResolver.checkWorkTree(layout.worktree, trust: trust) == .success(layout.linkedLocation))
            #expect(resolve(layout.repo, trust) == located(layout.mainLocation))
        }
        // Without the prefix the same worktree is refused (its common directory is not recorded).
        #expect(resolve(layout.worktree, trust) == .failure(.pointerMismatch))
    }

    /// The real D12 case still holds under the seam: a path in the RECORDED set that is a file (the project folder is
    /// itself a linked worktree of a repository outside the roots) is refused as an unsupported layout.
    @Test func recordedPointerFileStaysUnsupportedUnderATrustedPrefix() throws {
        let layout = try Layout()
        defer { layout.scratch.remove() }
        let upstream = layout.scratch.path("out/up")
        try Fixture.repository(at: upstream)
        let project = layout.root + "/proj"
        try Fixture.worktree(of: upstream, at: project, branch: "proj")
        let recordedTrust = trustSnapshot(recorded: [layout.common, project + "/.git"], roots: [layout.root])
        HostGitTrust.$testTrustedPrefixes.withValue([layout.root + "/"]) {
            #expect(resolve(project, recordedTrust) == .failure(.unsupportedLayout))
            #expect(HostGitLocationResolver.checkWorkTree(project, trust: recordedTrust) == .failure(.unsupportedLayout))
            // Not recorded, only below the prefix: no longer a D12 refusal, and still refused, since its common
            // directory lies outside the prefix and is not recorded.
            let unrecorded = trustSnapshot(recorded: [layout.common], roots: [layout.root])
            #expect(resolve(project, unrecorded) == .failure(.pointerMismatch))
        }
    }
}
#endif

// MARK: - Suite 5: a reftable repository inside an agent-writable root (fix round 6c, E20)

@Suite("Host git location resolver, reftable repositories")
struct HostGitLocationResolverReftableTests {
    /// A reftable repository (`git init --ref-format=reftable`, git 2.45 or later) and its linked worktree inside a root;
    /// nil when this git cannot make one.
    private static func reftableLayout(_ scratch: Scratch) throws -> (root: String, repo: String, worktree: String)? {
        let root = try scratch.directory("q")
        let repo = root + "/r"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        do {
            try Git.run(["init", "-q", "-b", "main", "--ref-format=reftable", repo], in: repo)
        } catch {
            return nil
        }
        try Git.run(["commit", "-q", "--allow-empty", "-m", "initial"], in: repo)
        try Fixture.worktree(of: repo, at: root + "/wt/w1", branch: "w1")
        return (root, repo, root + "/wt/w1")
    }

    /// Round 6d (item 1, delta review 6 R6-1): INVERTED. Fix round 6c accepted the reftable shape inside a root; git takes
    /// every line of `reftable/tables.list` as a path and deleted another repository's table through `../`, so a reftable
    /// repository inside an agent-writable root is now refused with its own case (`reftable`, M15), for a main checkout
    /// and a linked worktree, for a plain verb and for one that walks every ref, and no identity is taken for it. Outside
    /// every root (asked first, before any `resolve` inside a root remembers the folder) it resolves as before. Fails on
    /// the code before this round: the inside half expected `located(…)`.
    @Test func reftableRepositoryInsideARootIsRefusedOutsideResolves() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        guard let layout = try Self.reftableLayout(scratch) else { return }   // git older than 2.45
        let common = layout.repo + "/.git"
        let main = HostGitLocation(
            workTree: layout.repo, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        let linked = HostGitLocation(
            workTree: layout.worktree, gitDirectory: common + "/worktrees/w1", commonDirectory: common,
            isLinkedWorktree: true)
        // Outside every root: the user's own reftable repository keeps working.
        let outside = trustSnapshot(recorded: [common], roots: [])
        for (cwd, location) in [(layout.repo, main), (layout.worktree, linked)] {
            #expect(resolve(cwd, outside) == located(location), "outside \(cwd)")
        }
        // Inside a root: refused, whatever the verb.
        let trust = trustSnapshot(recorded: [common], roots: [layout.root])
        for (cwd, location) in [(layout.repo, main), (layout.worktree, linked)] {
            for args in [["status"], ["fetch", "origin"], ["commit", "-m", "x"]] {
                #expect(resolve(cwd, trust, args: args) == .failure(.reftable), "\(cwd) \(args)")
                #expect(HostGitLocationResolver.identity(of: location, forCall: args) == nil, "\(cwd) \(args)")
            }
        }
    }

    /// Round 6d (item 1): INVERTED. A link at `reftable` stays a link (`linkBelowRoot`, checked first, directly inside C);
    /// with the folder in place the stub refuses (`reftable`) whatever `tables.list` holds, the R6-1 line
    /// `../../<other>/.git/reftable/<table>.ref` included. A files repository whose `HEAD` holds the stub is refused as
    /// reftable too (was `linkBelowRoot`: "no reftable shape"). Fails before this round: `reftable` is a new case, and the
    /// planted `tables.list` was accepted.
    @Test func reftableStubRefusesWhateverTheStackHolds() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        guard let layout = try Self.reftableLayout(scratch) else { return }
        let common = layout.repo + "/.git"
        let trust = trustSnapshot(recorded: [common], roots: [layout.root])
        // A link AT `reftable`: a link directly inside C, refused as before.
        let aside = scratch.path("out/reftable")
        try FileManager.default.createDirectory(atPath: scratch.path("out"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: common + "/reftable", toPath: aside)
        try makeLink(common + "/reftable", to: aside)
        #expect(resolve(layout.repo, trust) == .failure(.linkBelowRoot), "link at C/reftable")
        try removeEntry(common + "/reftable")
        try FileManager.default.moveItem(atPath: aside, toPath: common + "/reftable")
        // R6-1's planted stack: a `../` line before the repository's own tables.
        let list = common + "/reftable/tables.list"
        let own = try String(contentsOfFile: list, encoding: .utf8)
        try writeText("../../../other/.git/reftable/0x000000000001-0x000000000002-00000000.ref\n" + own, to: list)
        #expect(resolve(layout.repo, trust) == .failure(.reftable))
        #expect(resolve(layout.worktree, trust) == .failure(.reftable))

        // A files repository with the stub `HEAD`.
        let files = try Layout()
        defer { files.scratch.remove() }
        try writeText(HostGitReftableStub.head + "\n", to: files.common + "/HEAD")
        #expect(resolve(files.repo, files.trust) == .failure(.reftable))
    }
}

/// git's reftable stubs, written out here so the test does not read the product's constants.
private enum HostGitReftableStub {
    static let head = "ref: refs/heads/.invalid"
}
#endif
