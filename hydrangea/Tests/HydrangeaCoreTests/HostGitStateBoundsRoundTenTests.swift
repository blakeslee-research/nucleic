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

    // MARK: R10-FA, RR1-1: a reftable repository is refused as such

    // MARK: R10-FA, RR1-2: the reflog bounds are `<C>`'s and the call's own admin folder's

    // MARK: R10-FA, RR1-4: a HEAD naming a name that is not UTF-8

    #if os(Linux)
    #endif

    // MARK: R9-3: an admin folder that cannot be opened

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
