import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@testable import HydrangeaConvergence

// The index round (part A, D-IDX-5 at the follower): a pin whose staged tree is git's empty tree beside a non-empty
// working-files tree and a non-empty tip tree (a root snapshot an older app recorded from an emptied or missing index)
// installs the tip's tree as the root checkout's index, never an empty index. Real git in throwaway repositories
// (`nucleic-tests-idx-<8 hex>`), fixture git started directly with no system or global config, bounded at 60 s.

#if !os(Windows)

@Suite("Hydrangea snapshot (SDK): the index round, follower", .serialized, .localGitTransport)
struct FollowerIndexRoundTests {
    private let writer = "origin-device"

    /// P8. The writer's root checkout has a changed file and an untracked file; its pin carries the empty staged tree.
    /// After `follow`, the holder's files are the writer's working files and its index is the tip's tree (stage nothing
    /// beyond the tip, the branch an unmerged index takes), not the empty tree.
    /// Fails with `ProjectConvergenceFollower.replayRoot`: the predicate test
    /// (`HydrangeaStagedTree.standsForUnavailableIndex(…)`) replaced by `false` (the holder's index is emptied).
    @Test(.timeLimit(.minutes(2))) func aPinWithAnEmptyStagedTreeStagesTheTip() async throws {
        let base = try idxTemporary()
        defer { try? FileManager.default.removeItem(atPath: base) }
        let git = try #require(idxGit())

        let origin = base + "/origin"
        try FileManager.default.createDirectory(atPath: origin, withIntermediateDirectories: true)
        try idxRun(git, ["init", "-q", "-b", "main", origin], in: origin)
        try idxWrite("# origin\n", to: origin + "/README.md")
        try idxWrite("kept\n", to: origin + "/kept.txt")
        try idxRun(git, ["add", "-A"], in: origin)
        try idxRun(git, ["commit", "-q", "-m", "first"], in: origin)

        let holder = base + "/holder"
        try FileManager.default.createDirectory(atPath: holder, withIntermediateDirectories: true)
        try idxRun(git, ["init", "-q", "-b", "main", holder], in: holder)
        try idxRun(git, ["fetch", "--quiet", origin, "main:refs/test/origin-main"], in: holder)
        try idxRun(git, ["reset", "-q", "--hard", "refs/test/origin-main"], in: holder)

        // The writer's working state: a changed file and an untracked one; the trees carried to the holder.
        try idxWrite("# origin, edited\n", to: origin + "/README.md")
        try idxWrite("untracked at the writer\n", to: origin + "/untracked.txt")
        let tip = try idxOutput(git, ["rev-parse", "HEAD"], in: origin, base: base)
        let tipTree = try idxOutput(git, ["rev-parse", "HEAD^{tree}"], in: origin, base: base)
        let scratch = base + "/writer-scratch-index"
        let env = ["GIT_INDEX_FILE": scratch]
        try idxRun(git, ["read-tree", "HEAD"], in: origin, environment: env)
        try idxRun(git, ["add", "-A"], in: origin, environment: env)
        let wtTree = try idxOutput(git, ["write-tree"], in: origin, base: base, environment: env)
        let carrier = try idxOutput(git, ["commit-tree", wtTree, "-p", tip, "-m", "wt"], in: origin, base: base)
        try idxRun(git, ["update-ref", "refs/test/carrier", carrier], in: origin)
        try idxRun(git, ["fetch", "--quiet", origin, "refs/test/carrier:refs/test/carrier"], in: holder)

        let emptyTree = try #require(HydrangeaStagedTree.emptyTree(forObjectIDHexLength: tip.utf8.count))
        let uuid = UUID()
        let history = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .history, writerDeviceID: writer, manifestID: "h",
            ownerGeneration: 1, snapshotSeq: 1)
        let rootCheckout = HydrangeaPinnedHead(
            projectUUID: uuid, stream: .worktreeSnapshot, writerDeviceID: writer,
            manifestID: "r", ownerGeneration: 1, snapshotSeq: 1)
        let pin = HydrangeaMaterializationPin(
            sourceDeviceID: writer, projectUUID: uuid, history: history, rootCheckout: rootCheckout,
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: tip)],
            headBranch: "main", headTipSHA: tip)
        let objects = HydrangeaPinnedCheckoutObjects(
            branchTipSHA: tip, worktreeTreeSHA: wtTree, indexTreeSHA: emptyTree)

        let report = try await ProjectConvergenceFollower().follow(
            pin, objects: objects, repoPath: holder, followRoot: true)
        guard case .replayed = report.root else {
            Issue.record("expected a replay, got \(report.root)")
            return
        }
        #expect(try idxOutput(git, ["write-tree"], in: holder, base: base) == tipTree)
        #expect(try idxOutput(git, ["diff", "--cached", "--name-only"], in: holder, base: base) == "")
        #expect(FileManager.default.contents(atPath: holder + "/README.md") == Data("# origin, edited\n".utf8))
        #expect(FileManager.default.contents(atPath: holder + "/untracked.txt") == Data("untracked at the writer\n".utf8))
    }
}

// MARK: - Helpers (this file only)

private struct IdxFailure: Error {
    let what: String
}

/// A fresh folder under the temporary directory (`nucleic-tests-idx-<8 hex>`), canonical; the caller removes it.
private func idxTemporary() throws -> String {
    let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nucleic-tests-idx-\(suffix)").path
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    return HostGitHardening.canonicalPath(path) ?? path
}

private func idxWrite(_ text: String, to path: String) throws {
    try FileManager.default.createDirectory(
        atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

/// The machine's git for direct runs; nil when there is none.
private func idxGit() -> String? {
    ["/usr/bin/git", "/usr/local/bin/git", "/opt/homebrew/bin/git"].first {
        FileManager.default.isExecutableFile(atPath: $0)
    }
}

/// git started directly (not through the runner), with no system or global config, `HOME` the working folder, a
/// made-up identity and the caller's extra variables; standard output to `stdoutPath` (else discarded); bounded at 60 s
/// (then terminated). Throws on a non-zero exit or the bound.
private func idxRun(
    _ git: String, _ args: [String], in cwd: String, environment extra: [String: String] = [:],
    stdoutPath: String? = nil
) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: git)
    process.arguments = args
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var environment = [
        "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "HOME": cwd, "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid",
        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid", "GIT_TERMINAL_PROMPT": "0",
    ]
    for (name, value) in extra { environment[name] = value }
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    var output: FileHandle?
    if let stdoutPath {
        guard FileManager.default.createFile(atPath: stdoutPath, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        output = try FileHandle(forWritingTo: URL(fileURLWithPath: stdoutPath))
        process.standardOutput = output
    } else {
        process.standardOutput = FileHandle.nullDevice
    }
    defer { try? output?.close() }
    process.standardError = FileHandle.nullDevice
    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()
    if exited.wait(timeout: .now() + 60) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 5)
        throw IdxFailure(what: "git \(args.joined(separator: " ")) ran past its bound")
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        throw IdxFailure(what: "git \(args.joined(separator: " ")) exited \(process.terminationStatus)")
    }
}

/// `idxRun` returning what git printed on standard output, trimmed (through a file under `base`, so no pipe can fill).
private func idxOutput(
    _ git: String, _ args: [String], in cwd: String, base: String, environment: [String: String] = [:]
) throws -> String {
    let path = base + "/output-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try idxRun(git, args, in: cwd, environment: environment, stdoutPath: path)
    return String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

#endif
