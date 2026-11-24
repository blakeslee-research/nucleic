import Foundation
import Testing

@testable import NucleicCore

/// `GitDirResolver` keeps only the pure parsing of a `.git` file's `gitdir:` pointer; the scratch
/// mounts it used to compute are `ScratchContainerMounts`' (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md,
/// section 3.8), tested in `ScratchContainerMountsTests`.
@Suite("GitDirResolver — gitdir pointer parsing")
struct GitDirResolverTests {
    @Test func parsesAbsoluteGitdirPointer() {
        let parsed = GitDirResolver.parseGitdirPointer(
            "gitdir: /repo/.git/worktrees/w\n", relativeTo: "/anything")
        #expect(parsed == "/repo/.git/worktrees/w")
    }

    @Test func resolvesRelativeGitdirPointerAgainstBase() {
        let parsed = GitDirResolver.parseGitdirPointer(
            "gitdir: ../../.git/worktrees/w", relativeTo: "/a/b/wt")
        #expect(parsed == "/a/.git/worktrees/w")
    }

    @Test func ignoresGarbagePointer() {
        #expect(GitDirResolver.parseGitdirPointer("not a pointer", relativeTo: "/x") == nil)
        #expect(GitDirResolver.parseGitdirPointer("gitdir:   ", relativeTo: "/x") == nil)
    }
}
