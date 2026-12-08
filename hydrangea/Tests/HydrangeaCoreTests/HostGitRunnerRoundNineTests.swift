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

// h3-sdk-fix-9, writer W1 (the runner and hardening): every capture of the runner has a limit (S8-1), so does the
// redirected output file (S8-9); the files git reads whole are size-checked before a located call (S8-2); a child on
// musl inherits no stray descriptor (S8-5); the staging forms the shared list missed are counted (S8-12). One test (or
// more) per item; the report (`h3-sdk-fix-9-w1.md`) names for each the one edit that makes it fail. Stand-ins are POSIX
// `sh` scripts whose output is bounded (128 KiB, twice a lowered DEBUG limit of 64 KiB); real git runs only in throwaway
// folders with made-up values, an empty global file and no system file. Every child has a bound.

#if !os(Windows)
@Suite("Host git (SDK): round nine, the runner and hardening", .serialized)
struct HostGitRunnerRoundNineTests {
    // MARK: S8-1: every capture is limited

    // MARK: S8-9: the redirected output file is limited

    // MARK: S8-2: what git reads whole is size-checked first

    /// Protects `HostGitHardening.checkFilesReadWhole` (step 5a, every located call): in a hand-made repository each of
    /// these refuses the location `.repositoryStateTooLarge` one byte past its bound, and is accepted at its bound:
    /// `<C>/config` and `<C>/config.worktree` (1 MiB, the app's bound), `<C>/HEAD` (8 KiB), and in `<C>/worktrees/x`
    /// `gitdir`, `commondir`, `HEAD` (8 KiB), `locked` (64 KiB), `config.worktree` (1 MiB); more than 4096 entries in
    /// `<C>/worktrees` refuses too. A FIFO for `gitdir` and a link for an admin folder refuse `.linkBelowRoot`. An honest
    /// admin folder is accepted. Sizes are made sparse (no disk). Fails with the check removed
    /// (`checkCommonDirectoryChildren` returning nil instead of `checkFilesReadWhole(common)`): every row resolves.
    /// Both platforms.
    @Test(.timeLimit(.minutes(2))) func aFileGitReadsWholeIsSizeCheckedFirst() throws {
        let root = try r9Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        func locate(_ repo: String) -> Result<(workTree: String?, gitDirectory: String, commonDirectory: String)?,
            HostGitSDKRefusal>
        {
            HostGitHardening.location(cwd: repo, args: ["worktree", "list", "--porcelain"])
        }
        var number = 0
        func fresh() throws -> (repo: String, common: String) {
            number += 1
            let repo = root + "/repo\(number)"
            return (repo, try r9HandmadeRepository(at: repo))
        }
        func adminFolder(_ common: String) throws -> String {
            let folder = common + "/worktrees/x"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try r9Write("/w/x/.git\n", to: folder + "/gitdir")
            try r9Write("../..\n", to: folder + "/commondir")
            try r9Write("ref: refs/heads/x\n", to: folder + "/HEAD")
            return folder
        }
        let rows: [(relative: String, limit: Int, admin: Bool)] = [
            ("config", 1 << 20, false), ("config.worktree", 1 << 20, false), ("HEAD", 8 << 10, false),
            ("gitdir", 8 << 10, true), ("commondir", 8 << 10, true), ("HEAD", 8 << 10, true),
            ("locked", 64 << 10, true), ("config.worktree", 1 << 20, true),
        ]
        for row in rows {
            for (size, refused) in [(row.limit, false), (row.limit + 1, true)] {
                let (repo, common) = try fresh()
                let folder = try row.admin ? adminFolder(common) : common
                try r9Sized(folder + "/" + row.relative, bytes: size)
                let found = locate(repo)
                if refused {
                    #expect(found.r9Failure == .repositoryStateTooLarge, "\(row) at \(size)")
                } else {
                    #expect(found.r9Success != nil, "\(row) at \(size): \(String(describing: found.r9Failure))")
                }
            }
        }

        let (honest, honestCommon) = try fresh()
        let honestFolder = try adminFolder(honestCommon)
        try r9Write("lane\n", to: honestFolder + "/locked")
        #expect(locate(honest).r9Success != nil, "an honest admin folder was refused")

        let (fifo, fifoCommon) = try fresh()
        let fifoFolder = fifoCommon + "/worktrees/x"
        try FileManager.default.createDirectory(atPath: fifoFolder, withIntermediateDirectories: true)
        #expect(mkfifo(fifoFolder + "/gitdir", 0o600) == 0)
        #expect(locate(fifo).r9Failure == .linkBelowRoot)

        let (linked, linkedCommon) = try fresh()
        try FileManager.default.createDirectory(atPath: root + "/elsewhere", withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: linkedCommon + "/worktrees", withIntermediateDirectories: false)
        #expect(symlink(root + "/elsewhere", linkedCommon + "/worktrees/y") == 0)
        #expect(locate(linked).r9Failure == .linkBelowRoot)

        let (crowded, crowdedCommon) = try fresh()
        try FileManager.default.createDirectory(atPath: crowdedCommon + "/worktrees", withIntermediateDirectories: false)
        for index in 0..<4097 {
            #expect(FileManager.default.createFile(atPath: crowdedCommon + "/worktrees/e\(index)", contents: nil))
        }
        #expect(locate(crowded).r9Failure == .repositoryStateTooLarge)
        try FileManager.default.removeItem(atPath: crowdedCommon + "/worktrees/e0")
        #expect(locate(crowded).r9Success != nil, "4096 entries were refused")
    }

    // MARK: S8-5: no stray descriptor in a child on musl

    #if os(Linux)
    #endif

    #if canImport(Musl)
    #endif

    // MARK: S8-1: the restore's object walk goes through a file

    // MARK: S8-12: the staging forms the shared list missed

}

// MARK: - Helpers (this file only)

/// A fresh folder under the temporary directory, by its resolved path.
private func r9Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r9-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r9Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A regular file of `bytes` bytes made by truncation (sparse: no disk is written).
private func r9Sized(_ path: String, bytes: Int) throws {
    if FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(atPath: path) }
    guard FileManager.default.createFile(atPath: path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? handle.close() }
    try handle.truncate(atOffset: UInt64(bytes))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r9HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r9Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

#if DEBUG
#endif

extension Result {
    fileprivate var r9Success: Success? {
        if case .success(let value) = self { return value }
        return nil
    }

    fileprivate var r9Failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
#endif
