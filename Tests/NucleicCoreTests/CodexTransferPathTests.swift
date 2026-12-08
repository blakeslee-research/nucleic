// H3 fix round 6d, W5b item 1 (byte review 10, S1-1): the path of a Codex rollout that a peer (or the agent's app-server)
// names is exactly the one Codex writes, decided on its bytes; the folders and the file are reached through descriptors
// that follow no link; an existing file is replaced only when it is the same session's. Temporary folders only: every
// "Codex home" here is a fresh folder under the temporary directory, never `~/.codex`.
#if !os(Windows)
import Foundation
import HydrangeaProtocol
import HydrangeaTransfer
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Codex rollout path: byte whitelist, descriptor walk, same-session replacement")
struct CodexTransferPathTests {
    private static let thread = "01a11dc6-5adf-7b42-be22-7ed16e3e3521"
    private static let otherThread = "9f8e7d6c-5b4a-4392-8170-0a1b2c3d4e5f"
    private static let name = "rollout-2026-10-08T23-08-21-\(thread).jsonl"
    private static let honest = "sessions/2026/10/08/\(name)"

    /// A fresh `<tmp>/<uuid>/` holding `home` (a stand-in for `~/.codex`) and `outside` (what a link must never reach).
    private struct Scratch {
        let base: URL
        var home: String { base.appendingPathComponent("home/.codex").path }
        var outside: URL { base.appendingPathComponent("outside", isDirectory: true) }

        init() throws {
            base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("codex-path-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
        func outsideEntries() -> [String] {
            ((try? FileManager.default.subpathsOfDirectory(atPath: outside.path)) ?? []).sorted()
        }
        func link(_ relative: String, to target: URL) throws {
            let at = URL(fileURLWithPath: home, isDirectory: true).appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: at.path, withDestinationPath: target.path)
        }
    }

    private func shape(_ path: String = honest) throws -> CodexRolloutPath.Shape {
        try #require(CodexRolloutPath.parse(path))
    }

    // MARK: the whitelist

    /// Every form of a slash that a `Character` operation does not see, in every position of an honest path, and the
    /// plain traversal spellings, are refused: by bytes nothing outside the whitelist survives.
    @Test func everyFormOfHiddenSlashIsRefused() {
        let hidden = [
            "/\u{301}", "/\u{300}", "/\u{FE0F}", "/\u{1F3FB}", "/\u{200D}", "/\u{93F}", "/\u{36F}", "/\u{345}",
            "\u{600}/", "\u{6DD}/", "\u{D4E}/", "\u{110BD}/", "\u{111C2}/", "\u{200D}/",
        ]
        let pieces = ["sessions", "2026", "10", "08", Self.name]
        for separator in hidden {
            for index in 1...4 {
                // The slash before piece `index` replaced with the hidden form.
                var rebuilt = pieces[0]
                for position in 1..<pieces.count { rebuilt += (position == index ? separator : "/") + pieces[position] }
                #expect(CodexRolloutPath.parse(rebuilt) == nil, "\(rebuilt.unicodeScalars.map(\.value)) at \(index)")
            }
        }
        let plain = [
            "sessions/../2026/10/08/\(Self.name)", "sessions/2026/../08/10/\(Self.name)", "sessions/./2026/10/08/\(Self.name)",
            "sessions//10/08/\(Self.name)", "/sessions/2026/10/08/\(Self.name)", "sessions/2026/10/08/\(Self.name)/",
            "sessions/2026/10/08/../\(Self.name)", "sessions/2026/10/08/\(Self.name)\0", "../sessions/2026/10/08/\(Self.name)",
            "sessions/2026/10/08/sub/\(Self.name)", "sessions/2026/10/\(Self.name)", "Sessions/2026/10/08/\(Self.name)",
            "sessions/2026/10/08/rollout-a.jsonl", "sessions/2026/10/08/rollout-thread-1.jsonl", "auth.json", "",
            "sessions/2026/10/08/\(Self.name)x", "sessions/2026/10/08/\(Self.name.replacingOccurrences(of: "rollout", with: "Rollout"))",
        ]
        for path in plain { #expect(CodexRolloutPath.parse(path) == nil, "\(path.debugDescription)") }
    }

    /// An honest rollout path is accepted, in the shape Codex writes it, with its pieces and thread id read out.
    @Test func anHonestRolloutPathIsAccepted() throws {
        let parsed = try shape()
        #expect(parsed.directories == ["sessions", "2026", "10", "08"])
        #expect(parsed.fileName == Self.name)
        #expect(parsed.threadID == Self.thread)
        #expect(parsed.relativePath == Self.honest)
        #expect(AppStore.isSafeCodexRelativePath(Self.honest))
        let placed = try #require(CodexRolloutPath.placement(relativePath: Self.honest, codexHome: "/Users/x/.codex"))
        #expect(placed.threadID == Self.thread)
        #expect(placed.url.path == "/Users/x/.codex/" + Self.honest)
        // Upper-case hexadecimal is still a thread id; the comparison with a session's id folds ASCII case.
        let upper = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(Self.thread.uppercased()).jsonl"
        #expect(CodexRolloutPath.parse(upper)?.threadID == Self.thread.uppercased())
        #expect(CodexRolloutPath.sameThread(Self.thread.uppercased(), Self.thread))
        #expect(!CodexRolloutPath.sameThread(Self.thread, Self.otherThread))
        #expect(!CodexRolloutPath.sameThread(Self.thread, ""))
    }

    // MARK: the descriptor walk

    /// A link planted as any directory component inside the sessions folder is not followed: the walk refuses where the
    /// link stands, the write fails, and nothing appears at the link's target. Without the descriptor walk (the path the
    /// importer wrote by) `createDirectory` and the rename followed such a link.
    @Test func aLinkAsADirectoryComponentIsNotFollowed() throws {
        let levels = ["sessions", "sessions/2026", "sessions/2026/10", "sessions/2026/10/08"]
        for level in levels {
            let scratch = try Scratch()
            defer { scratch.remove() }
            try scratch.link(level, to: scratch.outside)
            let parsed = try shape()
            #expect(!CodexRolloutFiles.prepareDestination(codexHome: scratch.home, shape: parsed), "\(level)")
            #expect(throws: (any Error).self) {
                try CodexRolloutFiles.install(contents: Data("x".utf8), codexHome: scratch.home, shape: parsed)
            }
            #expect(throws: (any Error).self) {
                _ = try CodexRolloutFiles.read(codexHome: scratch.home, shape: parsed, limit: 1024)
            }
            #expect(scratch.outsideEntries().isEmpty, "\(level): \(scratch.outsideEntries())")
        }
    }

    /// A link (or a folder) at the file's own name is refused too, and what the link names is neither read nor replaced.
    @Test func aLinkOrFolderAtTheFileNameIsRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let parsed = try shape()
        let target = scratch.outside.appendingPathComponent("victim.jsonl")
        try Data("victim".utf8).write(to: target)
        try scratch.link(Self.honest, to: target)
        #expect(!CodexRolloutFiles.prepareDestination(codexHome: scratch.home, shape: parsed))
        #expect(throws: (any Error).self) {
            try CodexRolloutFiles.install(contents: Data("x".utf8), codexHome: scratch.home, shape: parsed)
        }
        #expect(throws: (any Error).self) {
            _ = try CodexRolloutFiles.read(codexHome: scratch.home, shape: parsed, limit: 1024)
        }
        #expect(try Data(contentsOf: target) == Data("victim".utf8))
        #expect(scratch.outsideEntries() == ["victim.jsonl"])

        let folderHome = try Scratch()
        defer { folderHome.remove() }
        try FileManager.default.createDirectory(
            atPath: folderHome.home + "/" + Self.honest, withIntermediateDirectories: true)
        #expect(!CodexRolloutFiles.prepareDestination(codexHome: folderHome.home, shape: parsed))
    }

    // MARK: an existing file

    /// Round 6e (review C-14): a peer's checkpoint keeps a whitelisted rollout path only when it names the same thread
    /// as the checkpoint's own backend session and, when known, the arriving session's. Fails before this round: a
    /// whitelisted path of another thread was kept, and the resume read another session's transcript.
    @Test func aPeersCheckpointKeepsOnlyARolloutPathOfItsOwnThread() {
        let other = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(Self.otherThread).jsonl"
        #expect(AppStore.localized(checkpoint(relative: other), nativeTranscriptPath: nil).native.relativePath == nil)
        let honest = checkpoint(relative: Self.honest)
        #expect(AppStore.localized(honest, nativeTranscriptPath: nil, arrivingBackendSessionID: Self.thread) == honest)
        #expect(AppStore.localized(
            honest, nativeTranscriptPath: nil, arrivingBackendSessionID: Self.otherThread).native.relativePath == nil)
    }

    // MARK: the standby lane's Claude branch (the same flaw, `isStagingPathComponent`)

    /// The id taken from a lane's `projects/<dir>/<id>.jsonl` must be one plain component by bytes: a slash that a
    /// combining mark follows (`x/U+0301 y`: the kernel reads folder `x`) and one that a prepended-class code point
    /// precedes (`a U+0600 /..`) used to pass `contains("/")`. Ordinary ids are unchanged.
    @Test func aStagedLaneIdIsOnePlainComponentByBytes() {
        for refused in ["x/\u{301}y", "a\u{600}/..", "a\u{600}/", "/\u{301}y", "", ".", "..", "a/b", "a\0b", "../\u{301}q\u{600}/.."] {
            #expect(!AppStore.isStagingPathComponent(refused), "\(refused.unicodeScalars.map(\.value))")
        }
        for accepted in ["lane-chat", "01a11dc6-5adf-7b42-be22-7ed16e3e3521", "caf\u{E9}", ".\u{301}x", "a.b"] {
            #expect(AppStore.isStagingPathComponent(accepted), "\(accepted)")
        }
    }

    // MARK: the source side and the checkpoint

    private func checkpoint(relative: String?, thread: String = thread, length: UInt64? = 9) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "s"), backend: .codex,
            turn: .init(turnIndex: 1, nativeTurnID: "turn-1"), stepIndex: 1,
            native: .init(
                backendSessionID: thread, relativePath: relative, byteLength: length, sha256: nil,
                boundary: .codexFunctionCallOutput(callID: "call_1")),
            pendingToolCall: nil, pendingApprovals: [],
            worktree: .init(path: "/wt", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// A Codex checkpoint that arrives from a peer carries a rollout path the resume reads (`localRolloutPath`): a path
    /// that is not the shape Codex writes is dropped, an honest one is kept as it is; a Claude checkpoint is unchanged by it.
    @Test func aPeersCodexCheckpointCarriesNoHostilePath() {
        let climb = "../\u{301}q\u{600}/.."
        let hostile = "sessions/" + climb + "/" + climb + "/escaped.jsonl"
        #expect(AppStore.localized(checkpoint(relative: hostile), nativeTranscriptPath: nil).native.relativePath == nil)
        #expect(AppStore.localized(checkpoint(relative: "../../etc/passwd"), nativeTranscriptPath: nil)
            .native.relativePath == nil)
        let honest = checkpoint(relative: Self.honest)
        // Round 6f (class T, review RC-8): an honest path is kept only for the thread this transfer placed (given here);
        // with none given it is dropped now (`CodexTransferPathRoundSixFTests`).
        #expect(AppStore.localized(honest, nativeTranscriptPath: nil, arrivingBackendSessionID: Self.thread) == honest)
        let none = checkpoint(relative: nil)
        #expect(AppStore.localized(none, nativeTranscriptPath: nil) == none)
    }

}
#endif
