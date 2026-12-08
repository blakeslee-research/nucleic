import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// h3-sdk-fix-8, writer W1 (the runner and hardening): the limit on what a read without the profile and a probe child may
// print (S7-2), no stray descriptor in a child on glibc (S7-3), trace2 off for reads without the profile (S7-4), options
// as git abbreviates them (S7-5) and no streamed read without the profile (S7-7). One test (or more) per item; the
// report (`h3-sdk-fix-8-w1.md`) names for each the one edit that makes it fail. Stand-ins are POSIX `sh` scripts whose
// output is bounded (a little above the lowered limit, never more than 128 KiB); real git runs only in throwaway
// folders with made-up values, an empty or test-made global file and no system file. Every child has a bound.

#if !os(Windows)
@Suite("Host git (SDK): round eight, the runner and hardening", .serialized)
struct HostGitRunnerRoundEightTests {
    // MARK: S7-2: the output of a read without the profile is limited

    /// Protects `GitRunner.capturedOutputLimit` and the counting reader in `run`: in a repository (made by hand), a
    /// stand-in `git` answers `config --get-regexp` with 128 KiB on standard output and `worktree list` with 128 KiB on
    /// standard error, each from a background job, then sleeps 120 s as the group's leader. With the limit lowered to
    /// 64 KiB (DEBUG, task-local) both reads are refused `.readOutputTooLarge` within a few seconds: the reader stopped at
    /// the limit and the child's whole group was killed (the sleeping leader too). A short answer (`rev-parse`) is
    /// returned whole. Fails with the limit off (`capturedOutputLimit` returning nil): both reads end at the call's 60 s
    /// bound with no refusal. (Class T, Linux pass 4: the stand-in slept 20 s against a 15-s bound, which a whole Core
    /// target run on 5 CPUs overran at 16.9 s with the product correct; the bound is now 45 s against 60 s.) Both
    /// platforms.
    @Test(.timeLimit(.minutes(5))) func aReadWithoutTheProfileThatPrintsTooMuchIsRefused() async throws {
        #if DEBUG
        let root = try r8Temporary()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let repo = root + "/repo"
        _ = try r8HandmadeRepository(at: repo)
        let runner = GitRunner(executable: try r8FloodingStandIn(in: root))
        // The read's own time cap (30 s unless set) is raised past the call's 60 s, so that without the group's kill the
        // call ends at 60 s and not at the cap, which the 45-s bound below would not tell from a kill under load.
        try await HostGitHardening.$testUnprofiledReadTimeout.withValue(100) {
            try await HostGitHardening.$testCapturedOutputLimit.withValue(64 << 10) {
                for args in [["config", "--get-regexp", "x"], ["worktree", "list", "--porcelain"]] {
                    let started = ContinuousClock.now
                    await #expect(throws: HostGitSDKRefusal.readOutputTooLarge, "\(args)") {
                        _ = try await runner.run(args, in: repo, timeout: 60)
                    }
                    #expect(ContinuousClock.now - started < .seconds(45), "\(args): the group was not killed at the limit")
                }
                let short = try await runner.run(["rev-parse", "--show-toplevel"], in: repo, timeout: 60)
                #expect(short.ok && short.stdout == r8Line + "\n", "\(short.stderr)")
            }
        }
        #endif
    }

    // MARK: S7-7: a read without the profile is never streamed

    // MARK: S7-3: no stray descriptor in a child on glibc

    #if canImport(Glibc)
    #endif

    // MARK: S7-4: trace2 off for reads without the profile

    // MARK: S7-5: options as git abbreviates them

}

// MARK: - Helpers (this file only)

/// A fresh folder under the temporary directory, by its resolved path.
private func r8Temporary() throws -> String {
    let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("hostgit-r8-\(UUID().uuidString)")
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func r8Write(_ text: String, to path: String) throws {
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// A main checkout's `.git` made by hand (no git): `HEAD` on `main`, `objects`, `refs/heads`. Returns `<repo>/.git`.
private func r8HandmadeRepository(at repo: String) throws -> String {
    let manager = FileManager.default
    try manager.createDirectory(atPath: repo + "/.git/objects", withIntermediateDirectories: true)
    try manager.createDirectory(atPath: repo + "/.git/refs/heads", withIntermediateDirectories: true)
    try r8Write("ref: refs/heads/main\n", to: repo + "/.git/HEAD")
    return repo + "/.git"
}

/// One line of the floods: 63 bytes and a newline.
private let r8Line = String(String(repeating: "0123456789abcdef", count: 4).dropLast())

/// POSIX `sh`: print `r8Line` 2048 times (128 KiB) and end; no external program.
private let r8FloodScript =
    "i=0; while [ \"$i\" -lt 2048 ]; do printf '%s\\n' '\(r8Line)'; i=$((i + 1)); done"

/// A stand-in named `git` in `<root>/bin` (POSIX `sh`): `version` answers a made-up version; a call holding the word
/// `config` prints the flood on standard output from a background job and sleeps 120 s as the group's leader; `worktree`
/// does the same on standard error; `rev-parse` prints one line and exits 0; anything else exits 1. Returns its path.
private func r8FloodingStandIn(in root: String) throws -> String {
    let bin = root + "/bin"
    try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
    let standIn = bin + "/git"
    try r8Write("""
        #!/bin/sh
        if [ "$1" = version ]; then echo "git version 2.47.3"; exit 0; fi
        flood() { \(r8FloodScript); }
        for argument in "$@"; do
          case "$argument" in
            config) flood & exec sleep 120 ;;
            worktree) flood >&2 & exec sleep 120 ;;
            rev-parse) printf '%s\\n' '\(r8Line)'; exit 0 ;;
          esac
        done
        exit 1

        """, to: standIn)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standIn)
    return standIn
}

extension Result {

}
#endif
