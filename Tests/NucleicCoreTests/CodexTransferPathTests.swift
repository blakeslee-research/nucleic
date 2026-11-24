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

    /// The review's own input: `sessions/` then three repetitions of `../` U+0301 `q` U+0600 `/..`, each of which the
    /// kernel reads as one level up while `Character` pieces show no `.`, `..` or empty one. Before this round
    /// `isSafeCodexRelativePath` accepted it (five pieces, none empty, `.` or `..`, ending in `.jsonl`).
    @Test func theReviewsClimbingInputIsRefused() {
        let climb = "../\u{301}q\u{600}/.."
        let path = "sessions/" + climb + "/" + climb + "/" + climb + "/escaped.jsonl"
        #expect(!AppStore.isSafeCodexRelativePath(path))
        #expect(CodexRolloutPath.parse(path) == nil)
        #expect(CodexRolloutPath.placement(relativePath: path, codexHome: "/h") == nil)
        // Also in front of an otherwise honest file name.
        #expect(CodexRolloutPath.parse("sessions/" + climb + "/" + climb + "/" + climb + "/\(Self.name)") == nil)
    }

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

    /// An honest rollout is written below `<home>/sessions`: the folders made by descriptor, the file renamed in from a
    /// fresh temporary entry, nothing else left beside it.
    @Test func anHonestRolloutIsWritten() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let parsed = try shape()
        #expect(CodexRolloutFiles.prepareDestination(codexHome: scratch.home, shape: parsed))
        try CodexRolloutFiles.install(contents: Data("line one\n".utf8), codexHome: scratch.home, shape: parsed)
        let written = URL(fileURLWithPath: scratch.home).appendingPathComponent(Self.honest)
        #expect(try Data(contentsOf: written) == Data("line one\n".utf8))
        let folder = written.deletingLastPathComponent().path
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == [Self.name])
        #expect(scratch.outsideEntries().isEmpty)
        // And it is read back through descriptors.
        let read = try CodexRolloutFiles.read(codexHome: scratch.home, shape: parsed, limit: 1024)
        #expect(read == Data("line one\n".utf8))
    }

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

    /// The Codex home itself is the user's own: a link there (a dotfiles manager's) is resolved once and works; the
    /// levels below it never are followed.
    @Test func aLinkedCodexHomeStillWorks() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let real = scratch.base.appendingPathComponent("real-codex", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let linked = scratch.base.appendingPathComponent("linked-codex").path
        try FileManager.default.createSymbolicLink(atPath: linked, withDestinationPath: real.path)
        let parsed = try shape()
        try CodexRolloutFiles.install(contents: Data("a".utf8), codexHome: linked, shape: parsed)
        #expect(FileManager.default.fileExists(atPath: real.appendingPathComponent(Self.honest).path))
    }

    // MARK: an existing file

    /// Decision (d): an honest transfer can land on an existing file only when the session moved away and came back, so
    /// the file there is that session's own earlier copy: it is replaced (by a rename, never written through), but only a
    /// regular file, and only when the file name's thread id is the transfer's session (`sameThread`, which the
    /// destination hook requires of every path it accepts). Another session's id never passes, so its file is never named.
    @Test func anExistingRolloutOfTheSameSessionIsReplacedAndNothingElse() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let parsed = try shape()
        try CodexRolloutFiles.install(contents: Data("old copy\n".utf8), codexHome: scratch.home, shape: parsed)
        // Round 6e (review C-4): replacing is allowed only when the caller says so (this device's own row of the
        // session records the thread); otherwise an existing file refuses.
        #expect(!CodexRolloutFiles.prepareDestination(codexHome: scratch.home, shape: parsed))
        #expect(throws: (any Error).self) {
            try CodexRolloutFiles.install(contents: Data("peer copy\n".utf8), codexHome: scratch.home, shape: parsed)
        }
        #expect(CodexRolloutFiles.prepareDestination(codexHome: scratch.home, shape: parsed, replacingExisting: true))
        try CodexRolloutFiles.install(
            contents: Data("newer copy\n".utf8), codexHome: scratch.home, shape: parsed, replacingExisting: true)
        let written = URL(fileURLWithPath: scratch.home).appendingPathComponent(Self.honest)
        #expect(try Data(contentsOf: written) == Data("newer copy\n".utf8))
        // Another session's rollout in the same folder is untouched and its path is refused for this session.
        let other = "sessions/2026/10/08/rollout-2026-10-08T23-08-21-\(Self.otherThread).jsonl"
        let otherShape = try shape(other)
        try CodexRolloutFiles.install(contents: Data("other\n".utf8), codexHome: scratch.home, shape: otherShape)
        #expect(!CodexRolloutPath.sameThread(otherShape.threadID, Self.thread))
        #expect(try Data(contentsOf: URL(fileURLWithPath: scratch.home).appendingPathComponent(other))
            == Data("other\n".utf8))
    }

    /// Round 6e (review C-4, C-18): who decides that an existing rollout may be replaced. The record's thread id is the
    /// peer's, so it decides nothing: only this device's own row of the arriving session, recording exactly that thread
    /// as its backend session, allows it. Another session's thread, no row, or a row with no backend session never does.
    /// Fails before this round: a thread id equal to the record's (the peer's) replaced the file.
    @Test func onlyTheLocalRowOfTheArrivingSessionAllowsAReplacement() {
        // Round 6f (class T, review RC-1, .orchestra-notes/h3-6f-plan.md): the predicate also takes the row's tombstone
        // and the offering peer; the row here is the tombstone of a session moved to that peer, so these five cases keep
        // their round 6e meaning (the live-row cases are in `CodexTransferPathRoundSixFTests`).
        let peer = "peer-device-a"
        #expect(AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread, localMovedToDeviceID: peer, offeringDeviceID: peer))
        #expect(AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.thread.uppercased(), localMovedToDeviceID: peer,
            offeringDeviceID: peer))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: Self.otherThread, localMovedToDeviceID: peer,
            offeringDeviceID: peer))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: nil, localMovedToDeviceID: peer, offeringDeviceID: peer))
        #expect(!AppStore.mayReplaceCodexRollout(
            threadID: Self.thread, localBackendSessionID: "", localMovedToDeviceID: peer, offeringDeviceID: peer))
    }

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

    /// `stageCodexRollout` reads the local rollout through the same walk: the honest one ships cut to its boundary; a
    /// hostile path, a path of another thread, and a rollout behind a link are refused, and nothing outside is read.
    @Test func stagingTheLocalRolloutReadsOnlyTheHonestFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let parsed = try shape()
        try CodexRolloutFiles.install(
            contents: Data("boundary\ntorn tail".utf8), codexHome: scratch.home, shape: parsed)
        let staging = scratch.base.appendingPathComponent("staging", isDirectory: true)

        let source = try AppStore.stageCodexRollout(
            for: checkpoint(relative: Self.honest), in: staging, codexHome: scratch.home)
        #expect(try Data(contentsOf: source.sourceURL) == Data("boundary\n".utf8))
        let metadata = try JSONDecoder().decode(AppStore.CodexStepRolloutMetadata.self, from: source.metadata)
        #expect(metadata.relativePath == Self.honest)

        let climb = "../\u{301}q\u{600}/.."
        let hostile = "sessions/" + climb + "/" + climb + "/" + climb + "/escaped.jsonl"
        #expect(throws: AppStore.StepHandoffPauseError.self) {
            try AppStore.stageCodexRollout(for: checkpoint(relative: hostile), in: staging, codexHome: scratch.home)
        }
        #expect(throws: AppStore.StepHandoffPauseError.self) {
            try AppStore.stageCodexRollout(
                for: checkpoint(relative: Self.honest, thread: Self.otherThread), in: staging, codexHome: scratch.home)
        }
        // The folder of the rollout replaced by a link to a folder that holds a file of the same name: not read.
        let swapped = try Scratch()
        defer { swapped.remove() }
        let decoyFolder = swapped.outside.appendingPathComponent("2026/10/08", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyFolder, withIntermediateDirectories: true)
        try Data("decoy rollout bytes".utf8).write(to: decoyFolder.appendingPathComponent(Self.name))
        try swapped.link("sessions", to: swapped.outside)
        #expect(throws: AppStore.StepHandoffPauseError.self) {
            try AppStore.stageCodexRollout(for: checkpoint(relative: Self.honest), in: staging, codexHome: swapped.home)
        }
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

    private func claudeCheckpoint(relative: String?) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: SessionID(rawValue: "s"), backend: .claudeCode,
            turn: .init(turnIndex: 1, nativeTurnID: nil), stepIndex: 1,
            native: .init(
                backendSessionID: "native-1", relativePath: relative, byteLength: 10, sha256: nil,
                boundary: .claudeDeferMarker(toolUseID: "t")),
            pendingToolCall: .init(toolCallID: "t", toolName: "Bash", input: .object([:])),
            pendingApprovals: [],
            worktree: .init(path: "/src/wt", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: nil, effort: nil, autoApprove: false, sandbox: nil),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// The Claude resume reads `<config home>/<relativePath>` too: with no local placement known, a peer's path that is
    /// not plain is dropped, a plain one stays (as before), and the local placement still wins when there is one.
    @Test func aPeersClaudeCheckpointCarriesNoHostilePathEither() {
        let climb = "projects/../\u{301}q\u{600}/../x.jsonl"
        #expect(AppStore.localized(claudeCheckpoint(relative: climb), nativeTranscriptPath: nil).native.relativePath == nil)
        #expect(AppStore.localized(claudeCheckpoint(relative: "../../etc/passwd"), nativeTranscriptPath: nil)
            .native.relativePath == nil)
        let plain = claudeCheckpoint(relative: "projects/-src-wt/native-1.jsonl")
        #expect(AppStore.localized(plain, nativeTranscriptPath: nil) == plain)
        #expect(AppStore.localized(plain, nativeTranscriptPath: "/Users/me/.claude/projects/-dst-wt/native-1.jsonl")
            .native.relativePath == "projects/-dst-wt/native-1.jsonl")
    }
}
#endif
