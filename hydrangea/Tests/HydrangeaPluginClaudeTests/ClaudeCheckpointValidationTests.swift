import Foundation
import Testing

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginClaude

/// OPT-0.9: what the Claude plugin does with a checkpoint's transcript path, length and digest, all of which can come
/// from a peer. Each test builds its own scratch config home under the temporary directory (never the real one).
@Suite struct ClaudeCheckpointValidationTests {
    private static let session = SessionID(rawValue: "claude-validation-session")
    private static let backendSession = "385cdff3-d1af-47b6-8863-dea9039258a4"
    private static let toolUseID = "toolu_019aVfmJ2XHwBM4TV2DsoTw1"
    private static let relative = "projects/-tmp-work/385cdff3-d1af-47b6-8863-dea9039258a4.jsonl"

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func checkpoint(
        relativePath: String? = relative, byteLength: UInt64?, sha256: String?
    ) -> AgentStepCheckpoint {
        AgentStepCheckpoint(
            sessionID: session, backend: .claudeCode,
            turn: .init(turnIndex: nil, nativeTurnID: nil), stepIndex: 1,
            native: .init(
                backendSessionID: backendSession, relativePath: relativePath,
                byteLength: byteLength, sha256: sha256,
                boundary: .claudeDeferMarker(toolUseID: toolUseID)),
            pendingToolCall: AgentStepCheckpoint.PendingToolCall(
                toolCallID: toolUseID, toolName: "Write",
                input: .object(["file_path": .string("/tmp/work/b.txt")])),
            pendingApprovals: [],
            worktree: .init(path: "/tmp/work", branch: nil, headCommit: nil, uncommittedDigest: nil),
            resume: .init(model: "claude-haiku-5-5", effort: nil, autoApprove: true, sandbox: nil),
            createdAt: Date(timeIntervalSinceReferenceDate: 813_000_000))
    }

    private static func spec() -> ResumeSpec {
        ResumeSpec(
            sessionID: session, backendSessionID: backendSession, worktree: "/tmp/work",
            prompt: nil, model: "claude-haiku-5-5", autoApprove: true, fork: false,
            extensions: RunExtensions())
    }

    private static let markerLine =
        #"{"type":"attachment","attachment":{"type":"hook_deferred_tool","toolUseID":"\#(toolUseID)"}}"#

    private static func transcript(_ lines: [String]) -> Data {
        Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Writes `data` as the transcript under a scratch config home; returns its path.
    private static func shipped(_ data: Data) throws -> String {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-home-\(UUID().uuidString)", isDirectory: true)
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url.path
    }

    /// Removes the whole scratch home a `shipped` (or `scratchHome`) path lies in (OPT-0.9 fix round 1, 9-5).
    private static func remove(_ path: String) {
        guard path.hasSuffix("/" + relative) else { return }
        try? FileManager.default.removeItem(atPath: String(path.dropLast(relative.count + 1)))
    }

    /// A scratch home with its `projects/-tmp-work` folder made, and its path to the transcript (the file not made).
    private static func scratchHome() throws -> String {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-home-\(UUID().uuidString)", isDirectory: true)
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url.path
    }

    private static func plan(_ checkpoint: AgentStepCheckpoint, path: String?) throws {
        _ = try ClaudeStepBoundary.resumePlan(
            checkpoint: checkpoint, spec: spec(), transcriptPath: path)
    }

    @Test func traversalPathIsRefused() {
        let environment = ["CLAUDE_CONFIG_DIR": "/cfg"]
        func local(_ path: String?) -> String? {
            ClaudeStepBoundary.localTranscriptPath(
                checkpoint: Self.checkpoint(relativePath: path, byteLength: nil, sha256: nil),
                spec: Self.spec(), environment: environment)
        }
        // A path Claude writes is joined to the home, as before.
        #expect(local(Self.relative) == "/cfg/" + Self.relative)
        #expect(local(nil) == nil)
        for refused in [
            "projects/../../.ssh/id_ed25519",
            "/abs/projects/x/y.jsonl",
            "/etc/passwd",
            "projects//x/y.jsonl",
            "projects/x//y.jsonl",
            "projects/x/y.jsonl/",
            "projects/./x/y.jsonl",
            "projects/x/../y.jsonl",
            "projects/x/y\u{0}.jsonl",
            "projects/x\\y.jsonl",
            "projects\\x\\y.jsonl",
            "other/x/y.jsonl",  // not under projects
            "projects",  // fewer than the three components `projects/<dir>/<file>`
            "projects/x",
            "",
            // A `/` that Swift's Character view merges with the next code point is still a separator.
            "projects/..\u{301}/../../.ssh/id_ed25519",
            "projects/x\u{600}/../../../../etc/passwd",
            "projects/" + String(repeating: "a/", count: 40) + "y.jsonl",  // too many components
        ] {
            #expect(local(refused) == nil, "accepted \(refused.debugDescription)")
        }
    }

    @Test func truncatedTranscriptFailsResumePlan() throws {
        let full = Self.transcript(["{\"type\":\"user\"}", Self.markerLine])
        let checkpoint = Self.checkpoint(
            byteLength: UInt64(full.count), sha256: Self.sha256Hex(full))
        // The same file, cut before its end: shorter than the recorded length.
        let path = try Self.shipped(Data(full.prefix(full.count - 10)))
        defer { Self.remove(path) }
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) {
            try Self.plan(checkpoint, path: path)
        }
        // Length alone (no digest recorded) is enough to refuse it.
        let lengthOnly = Self.checkpoint(byteLength: UInt64(full.count), sha256: nil)
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) {
            try Self.plan(lengthOnly, path: path)
        }
        // The whole file passes.
        let whole = try Self.shipped(full)
        defer { Self.remove(whole) }
        #expect(throws: Never.self) { try Self.plan(checkpoint, path: whole) }
    }

    @Test func tamperedTranscriptFailsResumePlan() throws {
        let full = Self.transcript(["{\"type\":\"user\",\"text\":\"alpha\"}", Self.markerLine])
        let checkpoint = Self.checkpoint(
            byteLength: UInt64(full.count), sha256: Self.sha256Hex(full))
        // Same length, one byte of the first line changed.
        var changed = full
        changed[20] ^= 0x01
        #expect(changed.count == full.count)
        let path = try Self.shipped(changed)
        defer { Self.remove(path) }
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) {
            try Self.plan(checkpoint, path: path)
        }
        // The text names the file neutrally: it never says Codex.
        let message = StepResumeError.rolloutMismatch(path: path).errorDescription ?? ""
        #expect(message.contains(path) && !message.contains("Codex"))
    }

    @Test func longerTranscriptWithMatchingPrefixPasses() throws {
        let recorded = Self.transcript(["{\"type\":\"user\"}", Self.markerLine])
        let checkpoint = Self.checkpoint(
            byteLength: UInt64(recorded.count), sha256: Self.sha256Hex(recorded))
        // The CLI appended lines after the checkpoint was cut (a cost line): the prefix still matches.
        var longer = recorded
        longer.append(Data("{\"type\":\"cost-state\",\"totalCostUSD\":0.0008}\n".utf8))
        let path = try Self.shipped(longer)
        defer { Self.remove(path) }
        #expect(throws: Never.self) { try Self.plan(checkpoint, path: path) }
    }

    @Test func aSpoofedResultSubstringDoesNotHideTheMarker() throws {
        let id = Self.toolUseID
        // Not results: a `tool_use_id` key on a block that is not a `tool_result`, a text block that QUOTES a result,
        // a line that is not JSON at all but holds the same characters, and a result for another call.
        let spoofs = [
            #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"x"}]},"meta":{"tool_use_id":"\#(id)"}}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"{\"tool_use_id\":\"\#(id)\",\"type\":\"tool_result\"}"}]}}"#,
            #"not json: "tool_use_id":"\#(id)" "#,
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_other"}]}}"#,
        ]
        let recorded = Self.transcript([Self.markerLine])
        let checkpoint = Self.checkpoint(
            byteLength: UInt64(recorded.count), sha256: Self.sha256Hex(recorded))
        let spoofedPath = try Self.shipped(Self.transcript([Self.markerLine] + spoofs))
        defer { Self.remove(spoofedPath) }
        #expect(ClaudeStepBoundary.hasDeferMarker(transcriptPath: spoofedPath, toolUseID: id))
        #expect(throws: Never.self) { try Self.plan(checkpoint, path: spoofedPath) }

        // A real result for the call after the marker still hides it (the call already ran).
        let real =
            #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"\#(id)","type":"tool_result","content":"ok"}]}}"#
        let ran = try Self.shipped(Self.transcript([Self.markerLine] + spoofs + [real]))
        defer { Self.remove(ran) }
        #expect(!ClaudeStepBoundary.hasDeferMarker(transcriptPath: ran, toolUseID: id))
        #expect(throws: StepResumeError.markerMissing(toolUseID: id, transcript: ran)) {
            try Self.plan(checkpoint, path: ran)
        }
    }

    // MARK: - OPT-0.9 fix round 1 (9-1, 9-2, 9-4)

    /// A whole, matching transcript with a live marker, and the checkpoint that records it: what a link to it must NOT
    /// make the resume accept.
    private static func goodTranscript() -> (data: Data, checkpoint: AgentStepCheckpoint) {
        let data = transcript(["{\"type\":\"user\"}", markerLine])
        return (data, checkpoint(byteLength: UInt64(data.count), sha256: sha256Hex(data)))
    }

    @Test func aLinkAsTheTranscriptIsRefusedNotFollowed() throws {
        let path = try Self.scratchHome()
        defer { Self.remove(path) }
        let good = Self.goodTranscript()
        // A file outside the home that would pass every check; the transcript's name is a link to it.
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-outside-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: outside) }
        try good.data.write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: outside.path)
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) { try Self.plan(good.checkpoint, path: path) }
        #expect(!ClaudeStepBoundary.hasDeferMarker(transcriptPath: path, toolUseID: Self.toolUseID))
    }

    @Test func aLinkInAParentFolderPointingOutsideTheHomeIsRefused() throws {
        let path = try Self.scratchHome()
        defer { Self.remove(path) }
        let good = Self.goodTranscript()
        // projects/-tmp-work is replaced by a link to a folder outside the home that holds the same file name.
        let outside = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-outside-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try good.data.write(to: outside.appendingPathComponent("385cdff3-d1af-47b6-8863-dea9039258a4.jsonl"))
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try FileManager.default.removeItem(atPath: folder)
        try FileManager.default.createSymbolicLink(atPath: folder, withDestinationPath: outside.path)
        #expect(FileManager.default.fileExists(atPath: path))  // the plain path would have read it
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) { try Self.plan(good.checkpoint, path: path) }
    }

    @Test func aDirectoryAtTheTranscriptNameIsRefusedNotSkipped() throws {
        // Before the package an unreadable transcript made the resume throw; the package skipped every check.
        let path = try Self.scratchHome()
        defer { Self.remove(path) }
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let good = Self.goodTranscript()
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) { try Self.plan(good.checkpoint, path: path) }
    }

    @Test func aTranscriptNotThereIsStillSkipped() throws {
        let path = try Self.scratchHome()
        defer { Self.remove(path) }
        #expect(throws: Never.self) { try Self.plan(Self.goodTranscript().checkpoint, path: path) }
    }

    @Test func aTranscriptPathNotEndingInTheRelativePathIsRefused() throws {
        // OPT-0.9 fix round 2 (P2-4): a good file, a good checkpoint, but the checkpoint names another layout than
        // the path ends in: the home is unknown, so the file is refused rather than read without containment.
        let path = try Self.scratchHome()
        defer { Self.remove(path) }
        let good = Self.goodTranscript()
        try good.data.write(to: URL(fileURLWithPath: path))
        #expect(throws: Never.self) { try Self.plan(good.checkpoint, path: path) }
        let other = Self.checkpoint(
            relativePath: "projects/-tmp-work/other.jsonl", byteLength: UInt64(good.data.count),
            sha256: Self.sha256Hex(good.data))
        #expect(throws: StepResumeError.rolloutMismatch(path: path)) { try Self.plan(other, path: path) }
    }

    @Test func theTextOfAMismatchDoesNotAccuseAnUnreadableFile() {
        // OPT-0.9 fix round 2 (P2-6): the same case also answers a file that could not be read safely.
        let text = StepResumeError.rolloutMismatch(path: "/x/y.jsonl").errorDescription ?? ""
        #expect(text.contains("/x/y.jsonl") && text.contains("could not be read safely"))
    }

    @Test func aControlCharacterInAPathNeverReachesTheErrorText() throws {
        // The relative path is refused outright; a home (the CLI's own setting) can still hold one, and a mismatch
        // there names the file with the bytes escaped.
        #expect(
            ClaudeStepBoundary.localTranscriptPath(
                checkpoint: Self.checkpoint(
                    relativePath: "projects/x\n-forged/y.jsonl", byteLength: nil, sha256: nil),
                spec: Self.spec(), environment: ["CLAUDE_CONFIG_DIR": "/cfg"]) == nil)
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-home-\(UUID().uuidString)\u{1B}[2J\nforged line", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent(Self.relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let good = Self.goodTranscript()
        try good.data.prefix(good.data.count - 5).write(to: url)  // shorter than recorded
        do {
            try Self.plan(good.checkpoint, path: url.path)
            Issue.record("a short transcript was accepted")
        } catch let error as StepResumeError {
            let text = error.errorDescription ?? ""
            #expect(text.contains("\\u{1B}") && text.contains("\\u{A}"))
            #expect(!text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F })
        }
    }
}
