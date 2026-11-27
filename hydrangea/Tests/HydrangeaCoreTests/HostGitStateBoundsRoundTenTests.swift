import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-10, writer WA2 (the state files git reads whole): step 5a of every located call bounds, in the main git
// directory `<C>` and in every admin folder `<C>/worktrees/<id>`, the table of state files (`boundedStateFiles`) and the
// loose ref each `HEAD` names (R9-2, TW-Y6i-1, TW-D219, TW-RK2-2, TW-RK2-3, TW-6lWA-*), and refuses an admin folder that
// cannot be opened (R9-3). Repositories are made by hand (no git); sizes are sparse (`ftruncate`, no disk is written);
// a FIFO is only ever created and looked at by `lstat`, never opened for reading. Every test has a time limit.

#if !os(Windows)
@Suite("Host git (SDK): round ten, the state files git reads whole", .serialized)
struct StateBoundsRoundTenTests {
    // MARK: R9-2: the loose ref HEAD names

    /// Protects the `HEAD`-ref check of step 5a (`checkFilesReadWhole`'s `mainHeadRefusal`, `adminEntriesHold`'s read of
    /// the admin `HEAD`, `namedRefHolds`): a sparse `refs/heads/main` of `adminFileLimit + 1` bytes, the branch
    /// `<C>/HEAD` names, refuses the location `.repositoryStateTooLarge`, at `adminFileLimit` it resolves; so does its
    /// reflog `logs/refs/heads/main` past `stateListLimit`. `HEAD` = `ref: refs/heads/../x` (and a name with an empty
    /// component, a `.lock` component, a backslash, outside `refs/`) refuses `.linkBelowRoot`; a detached `HEAD`
    /// resolves whatever `refs/heads/main` holds; `ref:` without a space is read as git reads it. A linked worktree whose
    /// admin `HEAD` names an oversized `refs/heads/w2` refuses, asked from the linked worktree and from the main one;
    /// an admin `HEAD` with a bad name refuses `.linkBelowRoot`. Fails with the call of the `HEAD`-ref check in
    /// `checkFilesReadWhole` deleted (`if let refusal = mainHeadRefusal() { return refusal }`: the `<C>` rows resolve);
    /// the admin rows fail with `adminEntriesHold`'s `namedRefHolds` call in the closure (and in the Windows branch)
    /// returning nil.
    @Test(.timeLimit(.minutes(2))) func aLooseRefHeadNamesIsSizeChecked() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let limit = HostGitHardening.adminFileLimit

        let main = try r10Repository(at: root + "/main")
        for (size, refused) in [(limit, false), (limit + 1, true)] {
            try r10Sized(main.common + "/refs/heads/main", bytes: size)
            let found = r10Locate(main.workTree)
            if refused {
                #expect(found.r10Failure == .repositoryStateTooLarge, "loose ref at \(size)")
            } else {
                #expect(found.r10Success != nil, "loose ref at \(size): \(String(describing: found.r10Failure))")
            }
        }
        try FileManager.default.removeItem(atPath: main.common + "/refs/heads/main")
        for (size, refused) in [(HostGitHardening.stateListLimit, false), (HostGitHardening.stateListLimit + 1, true)] {
            try FileManager.default.createDirectory(
                atPath: main.common + "/logs/refs/heads", withIntermediateDirectories: true)
            try r10Sized(main.common + "/logs/refs/heads/main", bytes: size)
            let found = r10Locate(main.workTree)
            if refused {
                #expect(found.r10Failure == .repositoryStateTooLarge, "reflog at \(size)")
            } else {
                #expect(found.r10Success != nil, "reflog at \(size): \(String(describing: found.r10Failure))")
            }
        }
        try FileManager.default.removeItem(atPath: main.common + "/logs/refs/heads/main")

        // A detached HEAD names no ref: an oversized `refs/heads/main` is not looked at.
        try r10Sized(main.common + "/refs/heads/main", bytes: limit + 1)
        try r10Write(String(repeating: "0123456789", count: 4) + "\n", to: main.common + "/HEAD")
        #expect(r10Locate(main.workTree).r10Success != nil, "a detached HEAD was refused")
        // `ref:` with no space after the colon names the same ref for git.
        try r10Write("ref:refs/heads/main\n", to: main.common + "/HEAD")
        #expect(r10Locate(main.workTree).r10Failure == .repositoryStateTooLarge, "no space after the colon")
        try r10Write("ref:   \trefs/heads/main  \r\n", to: main.common + "/HEAD")
        #expect(r10Locate(main.workTree).r10Failure == .repositoryStateTooLarge, "spaces around the name")
        try FileManager.default.removeItem(atPath: main.common + "/refs/heads/main")

        for name in [
            "refs/heads/../x", "refs/heads//x", "refs/heads/x.lock", "refs/heads/.x", "refs/heads/a\\b", "heads/main",
            "refs/", "refs", "", "/refs/heads/main",
        ] {
            try r10Write("ref: \(name)\n", to: main.common + "/HEAD")
            #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "HEAD naming '\(name)'")
        }
        // A name past 4096 bytes.
        try r10Write("ref: refs/heads/" + String(repeating: "a", count: 4100) + "\n", to: main.common + "/HEAD")
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a name of 4100 bytes")
        // A ref name that is a folder (git would call this HEAD broken): another kind, refused.
        try r10Write("ref: refs/heads/main\n", to: main.common + "/HEAD")
        try FileManager.default.createDirectory(
            atPath: main.common + "/refs/heads/main", withIntermediateDirectories: true)
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a ref that is a folder")
        try FileManager.default.removeItem(atPath: main.common + "/refs/heads/main")
        #expect(r10Locate(main.workTree).r10Success != nil, "an unborn branch was refused")

        // The same from a linked worktree whose admin `HEAD` names an oversized `refs/heads/w2`.
        let linked = try r10Linked(main, id: "w2")
        for (size, refused) in [(limit, false), (limit + 1, true)] {
            try r10Sized(main.common + "/refs/heads/w2", bytes: size)
            for cwd in [linked.workTree, main.workTree] {
                let found = r10Locate(cwd)
                if refused {
                    #expect(found.r10Failure == .repositoryStateTooLarge, "admin HEAD's ref at \(size) from \(cwd)")
                } else {
                    #expect(
                        found.r10Success != nil,
                        "admin HEAD's ref at \(size) from \(cwd): \(String(describing: found.r10Failure))")
                }
            }
        }
        try FileManager.default.removeItem(atPath: main.common + "/refs/heads/w2")
        try FileManager.default.createDirectory(
            atPath: main.common + "/logs/refs/heads", withIntermediateDirectories: true)
        try r10Sized(main.common + "/logs/refs/heads/w2", bytes: HostGitHardening.stateListLimit + 1)
        #expect(r10Locate(linked.workTree).r10Failure == .repositoryStateTooLarge, "the admin HEAD's reflog")
        try FileManager.default.removeItem(atPath: main.common + "/logs/refs/heads/w2")
        try r10Write("ref: refs/heads/../w2\n", to: linked.admin + "/HEAD")
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "an admin HEAD with a bad name")
        try r10Write("ref: refs/heads/w2\n", to: linked.admin + "/HEAD")
        #expect(r10Locate(linked.workTree).r10Success != nil, "an honest linked worktree was refused")
    }

    // MARK: R9-2: the table of state files

    /// Protects the table `boundedStateFiles` in `<C>` (`checkFilesReadWhole`'s new loop) and in an admin folder
    /// (`adminStateFilesHold`): one row per entry, a sparse file at its bound resolves and one byte more refuses
    /// `.repositoryStateTooLarge`, in `<C>` (asked from the main work tree) and in `worktrees/w2/` (asked from the linked
    /// work tree); the three `mainOnly` entries (`info/grafts`, `logs/refs/stash`, `refs/stash`) are not looked at in an
    /// admin folder. The rows `logs/HEAD` (own admin folder, asked from its own work tree) and the `<C>` rows bound the
    /// reflogs; a sibling's reflogs are `aSiblingsReflogsAreNotBounded`'s. Fails with the new loop of
    /// `checkFilesReadWhole` made to `continue` (`if size > file.limit { return refuse(name) }` becomes
    /// `if size > file.limit { continue }`): the `<C>` rows resolve; with the same edit in `adminStateFilesHold`
    /// (`if Int(info.st_size) > file.limit, boundReflogs || !isReflogRow(file.path) {...}` made `if false`) the admin
    /// rows resolve. Fails, row `<C>/refs/stash` (RR1-3, r10fa-3), with the table row
    /// `(["refs", "stash"], adminFileLimit, true)` of `boundedStateFiles` deleted.
    @Test(.timeLimit(.minutes(5))) func theStateFilesGitReadsWholeAreSizeChecked() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        for row in r10Rows {
            for (base, cwd, inAdmin) in [(main.common, main.workTree, false), (linked.admin, linked.workTree, true)] {
                let full = base + "/" + row.path
                try FileManager.default.createDirectory(
                    atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                for size in [row.limit, row.limit + 1] {
                    try r10Sized(full, bytes: size)
                    let found = r10Locate(cwd)
                    let refused = size > row.limit && !(inAdmin && row.mainOnly)
                    let place = inAdmin ? "worktrees/w2/" : "<C>/"
                    if refused {
                        #expect(found.r10Failure == .repositoryStateTooLarge, "\(place)\(row.path) at \(size)")
                    } else {
                        #expect(
                            found.r10Success != nil,
                            "\(place)\(row.path) at \(size): \(String(describing: found.r10Failure))")
                    }
                }
                try FileManager.default.removeItem(atPath: full)
            }
        }
        #expect(r10Locate(main.workTree).r10Success != nil)
        #expect(r10Locate(linked.workTree).r10Success != nil)
    }

    /// Protects the honest side of the table: a repository (and a linked worktree) in the middle of a rebase, a
    /// cherry-pick and a merge, with every file of the table small and `rebase-apply` holding a patch file, resolves,
    /// asked from the main and from the linked work tree. Fails with a table entry whose bound is below its honest
    /// content (e.g. `adminFileLimit` of `boundedStateFiles` set to 4): the matching row is refused.
    @Test(.timeLimit(.minutes(2))) func anHonestRepositoryInTheMiddleOfAnOperationResolves() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        let object = String(repeating: "0123456789", count: 4) + "\n"
        for base in [main.common, linked.admin] {
            for row in r10Rows where !(base == linked.admin && row.mainOnly) {
                let full = base + "/" + row.path
                try FileManager.default.createDirectory(
                    atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                let isList = row.path.hasSuffix("todo") || row.path.hasSuffix("done")
                try r10Write(isList ? "pick " + object : object, to: full)
            }
            try FileManager.default.createDirectory(atPath: base + "/rebase-apply", withIntermediateDirectories: true)
            try r10Write("From: made up\n\n---\n", to: base + "/rebase-apply/0001")
        }
        let fromMain = r10Locate(main.workTree)
        #expect(fromMain.r10Success != nil, "\(String(describing: fromMain.r10Failure))")
        let fromLinked = r10Locate(linked.workTree)
        #expect(fromLinked.r10Success != nil, "\(String(describing: fromLinked.r10Failure))")
    }

    /// Protects the kind rule of the table (a FIFO, a device-like entry or a folder never reads as a file): a FIFO
    /// (`mkfifo`; never opened) at `rebase-merge/onto` in the admin folder `worktrees/w2/`, at `rebase-merge/onto` and
    /// `CHERRY_PICK_HEAD` in `<C>`, refuses `.linkBelowRoot` and the call returns at once; a folder where a file is
    /// expected (`ORIG_HEAD`) refuses `.linkBelowRoot`; a link (to an empty file) at `FETCH_HEAD` refuses
    /// `.linkBelowRoot`. A FIFO as the admin folder's `HEAD` refuses too. Fails with the kind guard of the new loop
    /// dropped (`case .other: return .linkBelowRoot` becomes `case .other: continue` in `checkFilesReadWhole`'s new
    /// loop: the `<C>` rows resolve; in `adminStateFilesHold`'s `hold` the `guard ... S_IFREG` returning nil: the admin
    /// row resolves).
    @Test(.timeLimit(.minutes(1))) func aStateFileOfAnotherKindRefusesAtOnce() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        let started = ContinuousClock.now

        try FileManager.default.createDirectory(
            atPath: linked.admin + "/rebase-merge", withIntermediateDirectories: true)
        #expect(mkfifo(linked.admin + "/rebase-merge/onto", 0o600) == 0)
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "a FIFO in the admin folder")
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a FIFO in the admin folder, from the main tree")
        try FileManager.default.removeItem(atPath: linked.admin + "/rebase-merge/onto")

        try FileManager.default.createDirectory(atPath: main.common + "/rebase-merge", withIntermediateDirectories: true)
        #expect(mkfifo(main.common + "/rebase-merge/onto", 0o600) == 0)
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a FIFO in <C>/rebase-merge")
        #expect(
            r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "a FIFO in <C>/rebase-merge, from the linked tree")
        try FileManager.default.removeItem(atPath: main.common + "/rebase-merge/onto")

        #expect(mkfifo(main.common + "/CHERRY_PICK_HEAD", 0o600) == 0)
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a FIFO as CHERRY_PICK_HEAD")
        try FileManager.default.removeItem(atPath: main.common + "/CHERRY_PICK_HEAD")

        try FileManager.default.createDirectory(atPath: main.common + "/ORIG_HEAD", withIntermediateDirectories: true)
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a folder as ORIG_HEAD")
        try FileManager.default.removeItem(atPath: main.common + "/ORIG_HEAD")
        try FileManager.default.createDirectory(atPath: linked.admin + "/ORIG_HEAD", withIntermediateDirectories: true)
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "a folder as the admin folder's ORIG_HEAD")
        try FileManager.default.removeItem(atPath: linked.admin + "/ORIG_HEAD")

        try r10Write("", to: root + "/empty")
        #expect(symlink(root + "/empty", main.common + "/FETCH_HEAD") == 0)
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a link as FETCH_HEAD")
        try FileManager.default.removeItem(atPath: main.common + "/FETCH_HEAD")

        try FileManager.default.removeItem(atPath: linked.admin + "/HEAD")
        #expect(mkfifo(linked.admin + "/HEAD", 0o600) == 0)
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "a FIFO as the admin folder's HEAD")
        try FileManager.default.removeItem(atPath: linked.admin + "/HEAD")
        try r10Write("ref: refs/heads/w2\n", to: linked.admin + "/HEAD")

        #expect(r10Locate(main.workTree).r10Success != nil)
        #expect(ContinuousClock.now - started < .seconds(30), "a call held on a FIFO")
    }

    /// Protects the folder rule: `rebase-merge`, `rebase-apply`, `sequencer`, `logs` and `info` are each absent or a
    /// real directory, in `<C>` and in an admin folder (`checkFilesReadWhole`'s folder look, `adminStateFilesHold`'s
    /// `openat(O_DIRECTORY | O_NOFOLLOW)`): a link to an empty folder, or a regular file, in their place refuses
    /// `.linkBelowRoot`, and the call returns at once. Fails with the folder look of `checkFilesReadWhole` removed
    /// (`guard kind == .missing || kind == .directory else { return .linkBelowRoot }` deleted: the `<C>` link rows resolve)
    /// or with `adminStateFilesHold`'s `guard inside >= 0 else {...}` returning `continue` for every errno (the admin rows
    /// resolve). The `<C>/info` and `<C>/logs` link rows at the end are refused by round 9's first loop of
    /// `checkCommonDirectoryChildren` (`for name in ["objects", "refs", "logs", ..., "info"]`), not by the folder look
    /// of this round: they prove nothing about the new check and do not bite the folder-look revert above (RR1-5; kept
    /// as pins of the round-9 rule).
    @Test(.timeLimit(.minutes(1))) func aStateFolderOfAnotherKindRefuses() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        let started = ContinuousClock.now
        try FileManager.default.createDirectory(atPath: root + "/empty-folder", withIntermediateDirectories: true)
        let places = [(main.common, main.workTree, "<C>/"), (linked.admin, linked.workTree, "worktrees/w2/")]
        for folder in ["rebase-merge", "rebase-apply", "sequencer"] {
            for (base, cwd, place) in places {
                let path = base + "/" + folder
                #expect(symlink(root + "/empty-folder", path) == 0)
                #expect(r10Locate(cwd).r10Failure == .linkBelowRoot, "\(place)\(folder) as a link")
                try FileManager.default.removeItem(atPath: path)
                try r10Write("not a folder\n", to: path)
                #expect(r10Locate(cwd).r10Failure == .linkBelowRoot, "\(place)\(folder) as a file")
                try FileManager.default.removeItem(atPath: path)
                #expect(r10Locate(cwd).r10Success != nil, "\(place)\(folder) removed")
            }
        }
        // `logs` of an admin folder (each linked worktree has its own `logs/HEAD`), and `info` / `logs` of `<C>`.
        let logs = linked.admin + "/logs"
        #expect(symlink(root + "/empty-folder", logs) == 0)
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "worktrees/w2/logs as a link")
        try FileManager.default.removeItem(atPath: logs)
        for folder in ["info", "logs"] {
            let path = main.common + "/" + folder
            #expect(symlink(root + "/empty-folder", path) == 0)
            #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "<C>/\(folder) as a link")
            try FileManager.default.removeItem(atPath: path)
        }
        #expect(r10Locate(main.workTree).r10Success != nil)
        #expect(ContinuousClock.now - started < .seconds(30))
    }

    /// Protects the main worktree's side (TW-6lWA-main, TW-RK2-2, TW-RK2-3): an oversized `<C>/rebase-merge/orig-head`
    /// (the main worktree's own rebase state) is refused when the location is asked from a LINKED worktree's folder, at
    /// `adminFileLimit + 1` but not at `adminFileLimit`; so is a sibling's `worktrees/w3/rebase-merge/update-refs` of
    /// 1 MiB + 1 bytes, asked from `w2`'s work tree (and not at 1 MiB). Fails with the table checked in the admin folders
    /// or in `<C>` only: with `checkFilesReadWhole`'s new loop deleted the first row resolves, with `adminEntriesHold`'s
    /// `adminStateFilesHold` call deleted the second does.
    @Test(.timeLimit(.minutes(1))) func theMainWorktreesRebaseStateIsCheckedFromALinkedWorktree() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        let sibling = try r10Linked(main, id: "w3")
        try FileManager.default.createDirectory(atPath: main.common + "/rebase-merge", withIntermediateDirectories: true)
        for (size, refused) in [(HostGitHardening.adminFileLimit, false), (HostGitHardening.adminFileLimit + 1, true)] {
            try r10Sized(main.common + "/rebase-merge/orig-head", bytes: size)
            let found = r10Locate(linked.workTree)
            if refused {
                #expect(found.r10Failure == .repositoryStateTooLarge, "<C>/rebase-merge/orig-head at \(size)")
            } else {
                #expect(found.r10Success != nil, "at \(size): \(String(describing: found.r10Failure))")
            }
        }
        try FileManager.default.removeItem(atPath: main.common + "/rebase-merge/orig-head")
        try FileManager.default.createDirectory(
            atPath: sibling.admin + "/rebase-merge", withIntermediateDirectories: true)
        let configLimit = HostGitHardening.repositoryConfigLimit
        for (size, refused) in [(configLimit, false), (configLimit + 1, true)] {
            try r10Sized(sibling.admin + "/rebase-merge/update-refs", bytes: size)
            let found = r10Locate(linked.workTree)
            if refused {
                #expect(found.r10Failure == .repositoryStateTooLarge, "a sibling's update-refs at \(size)")
            } else {
                #expect(found.r10Success != nil, "at \(size): \(String(describing: found.r10Failure))")
            }
        }
    }

    /// Pins the stated limit: `rebase-apply`'s per-commit patch files are not bounded (an honest rebase of a large
    /// commit): a sparse 128 MiB `rebase-apply/0001` in `<C>` and in `worktrees/w2/` resolves, asked from the main and
    /// from the linked work tree. Fails with a blanket bound on the folder (a `rebase-apply/0001` row in
    /// `boundedStateFiles`): both resolve no more.
    @Test(.timeLimit(.minutes(1))) func aLargeRebaseApplyPatchFileIsNotRefused() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        for base in [main.common, linked.admin] {
            try FileManager.default.createDirectory(atPath: base + "/rebase-apply", withIntermediateDirectories: true)
            try r10Sized(base + "/rebase-apply/0001", bytes: 128 << 20)
        }
        for cwd in [main.workTree, linked.workTree] {
            let found = r10Locate(cwd)
            #expect(found.r10Success != nil, "from \(cwd): \(String(describing: found.r10Failure))")
        }
    }

    /// Protects that the refusal comes before any spawn, through the runner: a `status` in a repository whose
    /// `rebase-merge/onto` is 8 KiB + 1 bytes is refused `.repositoryStateTooLarge` and the stand-in `git` (which would
    /// record a marker for anything but `version`) never ran. Fails with the check removed
    /// (`checkCommonDirectoryChildren` returning nil instead of `checkFilesReadWhole(common)`): the stand-in runs and
    /// nothing is thrown.
    @Test(.timeLimit(.minutes(1))) func aCallOverAnOversizedStateFileIsNeverSpawned() async throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let marker = root + "/spawned"
        let standIn = try r10StandIn(in: root, marker: marker)
        try FileManager.default.createDirectory(atPath: main.common + "/rebase-merge", withIntermediateDirectories: true)
        try r10Sized(main.common + "/rebase-merge/onto", bytes: HostGitHardening.adminFileLimit + 1)
        let runner = GitRunner(executable: standIn)
        await #expect(throws: HostGitSDKRefusal.repositoryStateTooLarge) {
            _ = try await runner.run(["status"], in: main.workTree, timeout: 30)
        }
        #expect(!FileManager.default.fileExists(atPath: marker), "the stand-in was spawned")
    }

    // MARK: R10-FA, RR1-1: a reftable repository is refused as such

    /// Protects the reftable rule of `checkFilesReadWhole` (RR1-1): git writes the stub `HEAD` `ref: refs/heads/.invalid`
    /// in a reftable repository, which the ref-name rule would refuse as a bad name (`.linkBelowRoot`, hiding the older
    /// and right refusal). By hand: the stub `HEAD` with a `reftable/` folder (the shape git makes), the stub alone
    /// (with `\n`, with `\r\n`, with no line end), and a `reftable/` folder beside an honest `HEAD`, each refuses
    /// `.reftable`, asked from the main work tree and from a linked one (a linked worktree of a reftable repository
    /// has the stub `HEAD` and a `reftable/` folder in its admin folder too, and `<C>` holds the same, so `<C>` refuses
    /// it before any admin folder is read). A `HEAD` that only starts like the stub (`.invalid2`) is a bad name,
    /// `.linkBelowRoot`. Fails with the stub line of `checkFilesReadWhole` deleted
    /// (`if case .bytes(let head) = mainHead, isReftableStub(head) { return .reftable }`: the stub-alone rows give
    /// `.linkBelowRoot`) and, separately, with the `reftable` entry line deleted
    /// (`if entryKind(joined(common, "reftable"), followingLinks: false) != .missing { return .reftable }`: the
    /// folder-alone rows resolve); with `isReftableStub`'s body made a prefix match (`head.starts(with:
    /// reftableHeadStub.utf8)`) the `.invalid2` row gives `.reftable`. The existing
    /// `HostGitHardeningTests.reftableRepositoryRefused` (a real git 2.45 or later; its repository holds both the stub
    /// and the folder) fails only with both lines deleted.
    @Test(.timeLimit(.minutes(1))) func aReftableRepositoryIsRefusedAsReftable() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let manager = FileManager.default
        let stub = "ref: refs/heads/.invalid\n"
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")

        // The shape git makes, in `<C>` and in the admin folder.
        for base in [main.common, linked.admin] {
            try r10Write(stub, to: base + "/HEAD")
            try manager.createDirectory(atPath: base + "/reftable", withIntermediateDirectories: true)
            try r10Write("", to: base + "/reftable/tables.list")
        }
        #expect(r10Locate(main.workTree).r10Failure == .reftable, "the shape git makes, from the main tree")
        #expect(r10Locate(linked.workTree).r10Failure == .reftable, "the shape git makes, from a linked tree")

        // The stub alone in `<C>`, in three spellings of its line end.
        try manager.removeItem(atPath: main.common + "/reftable")
        try manager.removeItem(atPath: linked.admin + "/reftable")
        for text in [stub, "ref: refs/heads/.invalid\r\n", "ref: refs/heads/.invalid"] {
            try r10Write(text, to: main.common + "/HEAD")
            #expect(r10Locate(main.workTree).r10Failure == .reftable, "stub \(Array(text.utf8).suffix(2)), main tree")
            #expect(r10Locate(linked.workTree).r10Failure == .reftable, "stub \(Array(text.utf8).suffix(2)), linked tree")
        }

        // A `reftable/` folder beside an honest `HEAD` (a planted stack).
        try r10Write("ref: refs/heads/main\n", to: main.common + "/HEAD")
        try r10Write("ref: refs/heads/w2\n", to: linked.admin + "/HEAD")
        try manager.createDirectory(atPath: main.common + "/reftable", withIntermediateDirectories: true)
        #expect(r10Locate(main.workTree).r10Failure == .reftable, "a reftable folder alone, main tree")
        #expect(r10Locate(linked.workTree).r10Failure == .reftable, "a reftable folder alone, linked tree")
        try manager.removeItem(atPath: main.common + "/reftable")

        // Only a prefix of the stub: a bad ref name, not a reftable repository.
        try r10Write("ref: refs/heads/.invalid2\n", to: main.common + "/HEAD")
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "a HEAD that only starts like the stub")
        try r10Write("ref: refs/heads/main\n", to: main.common + "/HEAD")
        #expect(r10Locate(main.workTree).r10Success != nil, "an honest repository was refused")
        #expect(r10Locate(linked.workTree).r10Success != nil, "an honest linked worktree was refused")
    }

    // MARK: R10-FA, RR1-2: the reflog bounds are `<C>`'s and the call's own admin folder's

    /// Protects the ruling of RR1-2 (`checkFilesReadWhole`'s `ownAdmin`, `adminEntriesHold`'s `isOwn`): the two reflog
    /// bounds (`logs/HEAD` at `headReflogLimit`, the reflog of the ref `HEAD` names at `stateListLimit`) apply in `<C>`
    /// and in the admin folder of the CALL'S OWN worktree, not in a sibling's. A sibling `worktrees/w3` whose
    /// `logs/HEAD` is 16 MiB + 1 and whose `HEAD`'s reflog `<C>/logs/refs/heads/w3` is 64 MiB + 1 resolves, asked from
    /// `w2`'s work tree and from the main one. The call's own admin folder over the bound refuses, from its own work
    /// tree (and resolves from the main one and from `w3`, where it is a sibling); so does `<C>/logs/HEAD` and the
    /// reflog of the ref `<C>/HEAD` names, from every work tree. A sibling's reflog keeps the kind rule (a FIFO,
    /// never opened, refuses `.linkBelowRoot`) and every other row of the table still bounds a sibling (an `ORIG_HEAD`
    /// of 8 KiB + 1). A sibling worktree's reflogs are not bounded; git was not seen to read them for the verbs
    /// measured. Fails with `adminEntriesHold`'s `isOwn` made to return true (the sibling rows refuse), or with
    /// `checkCommonDirectoryChildren`'s last line passing no `ownAdmin` (`checkFilesReadWhole(common)`: the own-folder
    /// rows resolve from `w2`).
    @Test(.timeLimit(.minutes(5))) func aSiblingsReflogsAreNotBounded() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let manager = FileManager.default
        let main = try r10Repository(at: root + "/main")
        let own = try r10Linked(main, id: "w2")
        let sibling = try r10Linked(main, id: "w3")
        let reflog = HostGitHardening.headReflogLimit
        let branchReflog = HostGitHardening.stateListLimit
        try manager.createDirectory(atPath: sibling.admin + "/logs", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: own.admin + "/logs", withIntermediateDirectories: true)
        try manager.createDirectory(atPath: main.common + "/logs/refs/heads", withIntermediateDirectories: true)
        let fromOwn = own.workTree
        let fromMain = main.workTree
        let fromSibling = sibling.workTree

        // A sibling's reflogs over the bound: not refused, from the other worktree or from the main one.
        try r10Sized(sibling.admin + "/logs/HEAD", bytes: reflog + 1)
        for (cwd, place) in [(fromOwn, "w2"), (fromMain, "main")] {
            let found = r10Locate(cwd)
            #expect(found.r10Success != nil, "a sibling's logs/HEAD at 16 MiB + 1 from \(place): \(String(describing: found.r10Failure))")
        }
        try r10Sized(main.common + "/logs/refs/heads/w3", bytes: branchReflog + 1)
        for (cwd, place) in [(fromOwn, "w2"), (fromMain, "main")] {
            let found = r10Locate(cwd)
            #expect(found.r10Success != nil, "a sibling HEAD's reflog at 64 MiB + 1 from \(place): \(String(describing: found.r10Failure))")
        }
        // ... and the same two files are the call's own from `w3`: refused.
        #expect(r10Locate(fromSibling).r10Failure == .repositoryStateTooLarge, "w3's own logs/HEAD and HEAD reflog")
        try manager.removeItem(atPath: sibling.admin + "/logs/HEAD")
        #expect(r10Locate(fromSibling).r10Failure == .repositoryStateTooLarge, "w3's own HEAD reflog")
        try manager.removeItem(atPath: main.common + "/logs/refs/heads/w3")
        #expect(r10Locate(fromSibling).r10Success != nil)

        // The call's own admin folder over the bound: refused from its own work tree only.
        try r10Sized(own.admin + "/logs/HEAD", bytes: reflog)
        #expect(r10Locate(fromOwn).r10Success != nil, "the own logs/HEAD at the bound")
        try r10Sized(own.admin + "/logs/HEAD", bytes: reflog + 1)
        #expect(r10Locate(fromOwn).r10Failure == .repositoryStateTooLarge, "the own logs/HEAD at 16 MiB + 1")
        #expect(r10Locate(fromMain).r10Success != nil, "w2's logs/HEAD from the main tree")
        #expect(r10Locate(fromSibling).r10Success != nil, "w2's logs/HEAD from w3")
        try manager.removeItem(atPath: own.admin + "/logs/HEAD")
        try r10Sized(main.common + "/logs/refs/heads/w2", bytes: branchReflog + 1)
        #expect(r10Locate(fromOwn).r10Failure == .repositoryStateTooLarge, "the own HEAD's reflog at 64 MiB + 1")
        #expect(r10Locate(fromMain).r10Success != nil, "w2's HEAD reflog from the main tree")
        #expect(r10Locate(fromSibling).r10Success != nil, "w2's HEAD reflog from w3")
        try manager.removeItem(atPath: main.common + "/logs/refs/heads/w2")

        // `<C>`'s own reflogs: refused from every work tree.
        try r10Sized(main.common + "/logs/HEAD", bytes: reflog)
        for (cwd, place) in [(fromOwn, "w2"), (fromMain, "main"), (fromSibling, "w3")] {
            #expect(r10Locate(cwd).r10Success != nil, "<C>/logs/HEAD at the bound from \(place)")
        }
        try r10Sized(main.common + "/logs/HEAD", bytes: reflog + 1)
        for (cwd, place) in [(fromOwn, "w2"), (fromMain, "main"), (fromSibling, "w3")] {
            #expect(r10Locate(cwd).r10Failure == .repositoryStateTooLarge, "<C>/logs/HEAD at 16 MiB + 1 from \(place)")
        }
        try manager.removeItem(atPath: main.common + "/logs/HEAD")
        try r10Sized(main.common + "/logs/refs/heads/main", bytes: branchReflog + 1)
        for (cwd, place) in [(fromOwn, "w2"), (fromMain, "main"), (fromSibling, "w3")] {
            #expect(r10Locate(cwd).r10Failure == .repositoryStateTooLarge, "<C> HEAD's reflog at 64 MiB + 1 from \(place)")
        }
        try manager.removeItem(atPath: main.common + "/logs/refs/heads/main")

        // A sibling's reflog keeps the kind rule; its other state files keep their bounds.
        #expect(mkfifo(sibling.admin + "/logs/HEAD", 0o600) == 0)
        #expect(r10Locate(fromOwn).r10Failure == .linkBelowRoot, "a FIFO as a sibling's logs/HEAD")
        #expect(r10Locate(fromMain).r10Failure == .linkBelowRoot, "a FIFO as a sibling's logs/HEAD, from the main tree")
        try manager.removeItem(atPath: sibling.admin + "/logs/HEAD")
        try r10Sized(sibling.admin + "/ORIG_HEAD", bytes: HostGitHardening.adminFileLimit + 1)
        #expect(r10Locate(fromOwn).r10Failure == .repositoryStateTooLarge, "a sibling's ORIG_HEAD over its bound")
        try manager.removeItem(atPath: sibling.admin + "/ORIG_HEAD")
        #expect(r10Locate(fromOwn).r10Success != nil)
        #expect(r10Locate(fromMain).r10Success != nil)
    }

    /// Protects the stricter side of the own-folder match (`adminEntriesHold`'s `isOwn` compares names with
    /// `HydrangeaPathBytes.sameFolded`): an admin folder `worktrees/W2` beside the call's own `worktrees/w2` (one folder
    /// on a folding volume, two on ext4) whose `logs/HEAD` is 16 MiB + 1 refuses the call made from `w2`'s work tree,
    /// since it may be the own folder. Fails (on a case-sensitive volume; on a folding one the two names are one
    /// folder and the row cannot tell) with `sameFolded` replaced by `same` in `isOwn`: the call resolves.
    @Test(.timeLimit(.minutes(1))) func anEntryThatMayBeTheOwnFolderIsBounded() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let own = try r10Linked(main, id: "w2")
        let lookalike = main.common + "/worktrees/W2"
        try FileManager.default.createDirectory(atPath: lookalike + "/logs", withIntermediateDirectories: true)
        try r10Sized(lookalike + "/logs/HEAD", bytes: HostGitHardening.headReflogLimit + 1)
        #expect(r10Locate(own.workTree).r10Failure == .repositoryStateTooLarge)
        #expect(r10Locate(main.workTree).r10Success != nil, "from the main tree it is a sibling")
    }

    // MARK: R10-FA, RR1-4: a HEAD naming a name that is not UTF-8

    #if os(Linux)
    /// Pins the UTF-8 clause of the ref-name rule (`refNamed(by:)`, RR1-4, no code change): a `HEAD` naming
    /// `refs/heads/` and the byte `0xFF` (a name Linux can hold and Swift cannot make a path of) refuses every located
    /// call `.linkBelowRoot`, for `<C>/HEAD` and for an admin folder's `HEAD`, asked from the main and from a linked
    /// work tree. Linux only: the row writes a name that APFS could not store as a ref file. Fails with the `guard let
    /// text = HydrangeaPathBytes.string(name) else { return .invalid }` of `refNamed` replaced by
    /// `let text = String(decoding: name, as: UTF8.self)`: the call resolves (the name is read as U+FFFD and absent).
    @Test(.timeLimit(.minutes(1))) func aHeadNamingANameThatIsNotUTF8Refuses() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let linked = try r10Linked(main, id: "w2")
        let bad = Data("ref: refs/heads/".utf8) + Data([0xFF, 0x0A])
        try bad.write(to: URL(fileURLWithPath: main.common + "/HEAD"))
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "<C>/HEAD naming a non-UTF-8 name, main tree")
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "<C>/HEAD naming a non-UTF-8 name, linked tree")
        try r10Write("ref: refs/heads/main\n", to: main.common + "/HEAD")
        try bad.write(to: URL(fileURLWithPath: linked.admin + "/HEAD"))
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot, "an admin HEAD naming a non-UTF-8 name, main tree")
        #expect(r10Locate(linked.workTree).r10Failure == .linkBelowRoot, "an admin HEAD naming a non-UTF-8 name")
        try r10Write("ref: refs/heads/w2\n", to: linked.admin + "/HEAD")
        #expect(r10Locate(main.workTree).r10Success != nil)
    }
    #endif

    // MARK: R9-3: an admin folder that cannot be opened

    /// Protects `adminEntriesHold`'s `guard child >= 0 else { return errno == ENOENT ? nil : .wrongKind }` (R9-3): an
    /// admin folder without the read bit (`chmod 0311`) that holds an oversized `gitdir` refuses `.linkBelowRoot`
    /// instead of being skipped. Not run as root (root opens it). Fails with `return nil` put back in that guard: the
    /// location resolves.
    @Test(.enabled(if: geteuid() != 0), .timeLimit(.minutes(1))) func anUnreadableAdminFolderRefuses() throws {
        let root = try r10Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let main = try r10Repository(at: root + "/main")
        let folder = main.common + "/worktrees/x"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try r10Sized(folder + "/gitdir", bytes: HostGitHardening.adminFileLimit + 1)
        defer { _ = chmod(folder, 0o755) }
        #expect(chmod(folder, 0o311) == 0)
        #expect(r10Locate(main.workTree).r10Failure == .linkBelowRoot)
        #expect(chmod(folder, 0o755) == 0)
        #expect(
            r10Locate(main.workTree).r10Failure == .repositoryStateTooLarge, "readable again, the file is the finding")
    }
}

// MARK: - Helpers (this file only)

/// The table of state files as the plan states it (path below a `<G>`, bound, `mainOnly`): the bounds are spelled out
/// here, so a change of a constant shows as a failing row.
private let r10Rows: [(path: String, limit: Int, mainOnly: Bool)] = {
    let line = 8 << 10
    let list = 64 << 20
    let reflog = 16 << 20
    let config = 1 << 20
    var rows: [(String, Int, Bool)] = []
    for name in ["CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "ORIG_HEAD", "AUTO_MERGE", "BISECT_START"] {
        rows.append((name, line, false))
    }
    rows.append(("MERGE_HEAD", list, false))
    rows.append(("FETCH_HEAD", list, false))
    rows.append(("logs/HEAD", reflog, false))
    rows.append(("logs/refs/stash", reflog, true))
    rows.append(("refs/stash", line, true))
    rows.append(("sequencer/todo", list, false))
    rows.append(("rebase-merge/git-rebase-todo", list, false))
    rows.append(("rebase-merge/done", list, false))
    rows.append(("rebase-merge/update-refs", config, false))
    for name in [
        "head-name", "onto", "head", "orig-head", "autostash", "strategy", "strategy_opts", "allow_rerere_autoupdate",
        "gpg_sign_opt",
    ] {
        rows.append(("rebase-merge/" + name, line, false))
    }
    for name in ["head-name", "onto", "orig-head", "autostash"] {
        rows.append(("rebase-apply/" + name, line, false))
    }
    rows.append(("info/grafts", config, true))
    return rows.map { (path: $0.0, limit: $0.1, mainOnly: $0.2) }
}()

private struct R10Repository {
    let workTree: String
    let common: String
}

private struct R10Linked {
    let workTree: String
    let admin: String
}

/// A fresh folder under the temporary directory named `nucleic-tests-r10-<8 hex>`, by its resolved path.
private func r10Temporary() throws -> String {
    let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-r10-" + suffix).path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r10Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A regular file of `bytes` bytes made by truncation (sparse: no disk is written).
private func r10Sized(_ path: String, bytes: Int) throws {
    if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
    guard FileManager.default.createFile(atPath: path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(bytes))
}

/// A main checkout made by hand (no git): `<repo>/.git` with `HEAD` on `main`, `objects`, `refs/heads`.
private func r10Repository(at repo: String) throws -> R10Repository {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r10Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return R10Repository(workTree: repo, common: repo + "/.git")
}

/// A linked worktree made by hand beside the main checkout: the work tree `<root>/wt-<id>` with a `.git` file naming the
/// admin folder `<C>/worktrees/<id>`, which holds `gitdir`, `commondir` and a `HEAD` on `refs/heads/<id>`.
private func r10Linked(_ main: R10Repository, id: String) throws -> R10Linked {
    let workTree = (main.workTree as NSString).deletingLastPathComponent + "/wt-" + id
    let admin = main.common + "/worktrees/" + id
    try FileManager.default.createDirectory(atPath: workTree, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: admin, withIntermediateDirectories: true)
    try r10Write("gitdir: \(admin)\n", to: workTree + "/.git")
    try r10Write("\(workTree)/.git\n", to: admin + "/gitdir")
    try r10Write("../..\n", to: admin + "/commondir")
    try r10Write("ref: refs/heads/\(id)\n", to: admin + "/HEAD")
    return R10Linked(workTree: workTree, admin: admin)
}

private func r10Locate(_ cwd: String)
    -> Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?, HostGitSDKRefusal>
{
    HostGitHardening.location(cwd: cwd, args: ["worktree", "list", "--porcelain"])
}

/// A stand-in named `git` in `<root>/bin` (POSIX `sh`): `version` answers a made-up version; anything else writes
/// `marker` and exits 0. Returns its path.
private func r10StandIn(in root: String, marker: String) throws -> String {
    let bin = root + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let standIn = bin + "/git"
    try r10Write(
        """
        #!/bin/sh
        if [ "$1" = version ]; then echo "git version 2.47.3"; exit 0; fi
        : > '\(marker)'
        exit 0

        """, to: standIn)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
    return standIn
}

extension Result {
    fileprivate var r10Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r10Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
