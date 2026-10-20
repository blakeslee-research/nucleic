import Foundation
import Testing
@testable import NucleicCore

/// B6 slice 2's app pieces that need no store: how a Codex chat's rollout is named on its standby
/// lane and where a standby stages it, the CODEX_HOME lookup by thread, and the path checks the
/// staging and the in-place promotion compare with.
@Suite struct PrewarmStandbyStagingTests {
    private let thread = "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b"

    private func home() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("codex-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aCodexRolloutIsNamedOnTheLaneByItsPathUnderCodexHomeAndStagedThere() throws {
        let owner = "/Users/a/.codex/sessions/2026/10/20/rollout-2026-10-20T10-00-00-\(thread).jsonl"
        let relative = try #require(CodexAppServerBackend.laneRolloutRelativePath(owner))
        #expect(relative == "sessions/2026/10/20/rollout-2026-10-20T10-00-00-\(thread).jsonl")
        let staged = try #require(
            CodexAppServerBackend.stagedRolloutPlacement(relativePath: relative, codexHome: "/Users/b/.codex"))
        #expect(staged.url.path == "/Users/b/.codex/\(relative)")
        #expect(staged.threadID == thread)
        // A Claude JSONL under a directory called sessions is not a rollout.
        let claude = "/Users/a/Library/Nucleic/sessions/s1/claude-home/projects/-wt/\(thread).jsonl"
        let named = CodexAppServerBackend.laneRolloutRelativePath(claude)
        #expect(named.flatMap {
            CodexAppServerBackend.stagedRolloutPlacement(relativePath: $0, codexHome: "/h")
        } == nil)
        #expect(CodexAppServerBackend.stagedRolloutPlacement(
            relativePath: "sessions/../rollout-x-\(thread).jsonl", codexHome: "/h") == nil)
    }

    @Test func aThreadsRolloutIsFoundUnderCodexHomeAndAMissIsNotRescannedAtOnce() throws {
        let codexHome = try home()
        defer { try? FileManager.default.removeItem(at: codexHome) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(AppStore.locateCodexRollout(thread: thread, codexHome: codexHome.path, now: now) == nil)
        let rollout = codexHome.appendingPathComponent(
            "sessions/2026/10/20/rollout-2026-10-20T10-00-00-\(thread).jsonl")
        try FileManager.default.createDirectory(
            at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: rollout)
        // Within the retry window the miss stands; after it, the rollout is found and kept.
        #expect(AppStore.locateCodexRollout(
            thread: thread, codexHome: codexHome.path, now: now.addingTimeInterval(5)) == nil)
        let found = AppStore.locateCodexRollout(
            thread: thread.uppercased(), codexHome: codexHome.path, now: now.addingTimeInterval(31))
        #expect(found.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            == rollout.standardizedFileURL.path)
    }

    @Test func stagingPathsArePlainComponentsAndCompareAcrossSpellings() {
        #expect(AppStore.isStagingPathComponent("lane-chat"))
        #expect(!AppStore.isStagingPathComponent(""))
        #expect(!AppStore.isStagingPathComponent(".."))
        #expect(!AppStore.isStagingPathComponent("a/b"))
        #expect(AppStore.samePath("/tmp/x/../y/", "/tmp/y"))
        #expect(!AppStore.samePath("/tmp/y", nil))
        #expect(AppStore.stageAtFinalPathDefaultsKey == "nucleic.resuscitation.stageAtFinalPath")
    }
}
