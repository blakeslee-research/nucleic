import Foundation
import Testing

@testable import NucleicCore

/// `HostExecProvenance` decides, from the files themselves, whether what a `host_exec` command
/// would execute is the agent's own code. These tests use a real git repository for the worktree
/// half and real files for the rest (temporary folders, change dates, build-product markers).
@Suite("host_exec agent code: provenance", .serialized, .hostGitTestTrust)
struct HostExecProvenanceTests {
    private func script(_ path: String, directory: String? = nil) -> HostExecAgentCode.Finding {
        HostExecAgentCode.Finding(kind: .script, program: "swift", path: path, directory: directory)
    }

    private func binary(_ path: String) -> HostExecAgentCode.Finding {
        HostExecAgentCode.Finding(kind: .binary, program: (path as NSString).lastPathComponent, path: path)
    }

    private func context(_ repo: GitTestRepo, watchStart: Date = Date().addingTimeInterval(-3600))
        -> HostExecProvenanceContext
    {
        HostExecProvenanceContext(workdir: repo.root, worktreeRoot: repo.root, watchStart: watchStart)
    }

    private func why(
        _ finding: HostExecAgentCode.Finding, _ context: HostExecProvenanceContext
    ) async -> String? {
        await HostExecProvenance.live().agentCode(in: [finding], context: context).first?.why
    }

    // MARK: - Inside the worktree: git decides

    @Test func onlyATrackedUnchangedFileIsProjectCode() async throws {
        let repo = try await GitTestRepo()
        try repo.write("Scripts/build.sh", "echo build\n")
        try repo.write("Scripts/changed.sh", "echo old\n")
        try repo.write(".gitignore", "scratch/\n")
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "scripts"], in: repo.root)
        try repo.write("Scripts/changed.sh", "echo new\n")
        try repo.write("probe.swift", "print(1)\n")
        try repo.write("scratch/probe.swift", "print(1)\n")
        let ctx = context(repo)

        #expect(await why(script("Scripts/build.sh"), ctx) == nil)
        #expect(await why(script("Scripts/changed.sh"), ctx)?.contains("changed since the last commit") == true)
        #expect(await why(script("probe.swift"), ctx)?.contains("untracked") == true)
        #expect(await why(script("scratch/probe.swift"), ctx)?.contains("ignored") == true)
        // The same file reached through a cd, an absolute path, or `$PWD`.
        #expect(await why(script("probe.swift", directory: "."), ctx)?.contains("untracked") == true)
        #expect(await why(script(repo.root + "/probe.swift"), ctx)?.contains("untracked") == true)
        #expect(await why(script("$PWD/probe.swift"), ctx)?.contains("untracked") == true)
        #expect(await why(script("build.sh", directory: "Scripts"), ctx) == nil)
    }

    @Test func aTrackedSymlinkToAnUntrackedFileIsTheUntrackedFile() async throws {
        let repo = try await GitTestRepo()
        try repo.write("real/probe.sh", "echo hi\n")
        try FileManager.default.createSymbolicLink(
            atPath: repo.root + "/run.sh", withDestinationPath: "real/probe.sh")
        try await repo.git.checked(["add", "run.sh"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "link"], in: repo.root)
        #expect(await why(script("run.sh"), context(repo))?.contains("untracked") == true)
    }

    @Test func aModifiedMakefileIsStillTheProjectsButANewOneIsNot() async throws {
        let repo = try await GitTestRepo()
        try repo.write("Makefile", "all:\n\techo a\n")
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "make"], in: repo.root)
        try repo.write("Makefile", "all:\n\techo b\n")
        let recipe = HostExecAgentCode.Finding(
            kind: .buildRecipe, program: "make", path: "GNUmakefile", alternatives: ["makefile", "Makefile"])
        #expect(await why(recipe, context(repo)) == nil)

        try repo.write("tools/Makefile", "all:\n\t./probe\n")
        let fresh = HostExecAgentCode.Finding(
            kind: .buildRecipe, program: "make", path: "GNUmakefile", alternatives: ["makefile", "Makefile"],
            directory: "tools")
        #expect(await why(fresh, context(repo))?.contains("untracked") == true)
        // No Makefile at all: make runs nothing of the agent's.
        let none = HostExecAgentCode.Finding(
            kind: .buildRecipe, program: "make", path: "GNUmakefile", directory: "empty")
        #expect(await why(none, context(repo)) == nil)
    }

    @Test func aBinaryInDotBuildNeedsThePackagesProductMarker() async throws {
        let repo = try await GitTestRepo()
        try repo.write(".gitignore", ".build/\n")
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "ignore"], in: repo.root)
        try repo.write(".build/debug/Tool", "bin")
        try repo.write(".build/debug/probe", "bin")
        try FileManager.default.createDirectory(
            atPath: repo.root + "/.build/debug/Tool.product", withIntermediateDirectories: true)
        let ctx = context(repo)
        #expect(await why(binary(".build/debug/Tool"), ctx) == nil)
        #expect(await why(binary(".build/debug/probe"), ctx)?.contains("ignored") == true)
    }

    /// Swift Build's layout: `.build/debug` links to `out/Products/Debug`, and each product keeps
    /// its intermediates under `out/Intermediates.noindex/<Package>.build/Debug/<Name>-p.build`.
    @Test func aSwiftBuildProductHasItsIntermediatesAProbeDoesNot() async throws {
        let repo = try await GitTestRepo()
        try repo.write(".gitignore", ".build/\n")
        try await repo.git.checked(["add", "-A"], in: repo.root)
        try await repo.git.checked(["commit", "-m", "ignore"], in: repo.root)
        try repo.write(".build/out/Products/Debug/tool", "bin")
        try repo.write(".build/out/Products/Debug/probe", "bin")
        try FileManager.default.createDirectory(
            atPath: repo.root + "/.build/out/Intermediates.noindex/Pkg.build/Debug/tool-p.build",
            withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: repo.root + "/.build/debug", withDestinationPath: "out/Products/Debug")
        let ctx = context(repo)
        #expect(await why(binary(".build/debug/tool"), ctx) == nil)
        #expect(await why(binary(".build/debug/probe"), ctx)?.contains("ignored") == true)
    }

    // MARK: - Outside the worktree

    @Test func temporaryFoldersAndRecentFilesAreTheAgents() async throws {
        let repo = try await GitTestRepo()
        // A non-temporary place outside the worktree: this checkout's own .build folder.
        let outside = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/host-exec-provenance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        let file = outside.appendingPathComponent("probe").path
        try Data("x".utf8).write(to: URL(fileURLWithPath: file))

        // Written after the chat's tools came up: the agent's.
        #expect(await why(binary(file), context(repo, watchStart: Date().addingTimeInterval(-3600)))
            == "it was changed during this chat")
        // Older than the chat: someone else's program.
        #expect(await why(binary(file), context(repo, watchStart: Date().addingTimeInterval(3600))) == nil)

        let tmp = "/tmp/nucleic-provenance-\(UUID().uuidString)"
        try Data("x".utf8).write(to: URL(fileURLWithPath: tmp))
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        #expect(await why(binary(tmp), context(repo, watchStart: Date().addingTimeInterval(3600)))
            == "it is in a temporary folder")

        // The OS's own programs are never the agent's.
        #expect(await why(binary("/usr/bin/true"), context(repo)) == nil)
    }

    @Test func missingFilesAndUnresolvablePathsFailClosed() async throws {
        let repo = try await GitTestRepo()
        let ctx = context(repo)
        #expect(await why(script("not-there.swift"), ctx)?.contains("doesn't exist yet") == true)
        #expect(await why(script("$PROBE"), ctx)?.contains("can't be resolved") == true)
        #expect(await why(script("~someone/x.sh"), ctx)?.contains("can't be resolved") == true)
        // `swift <word>` with no such file is a swift subcommand.
        let word = HostExecAgentCode.Finding(
            kind: .script, program: "swift", path: "format", missingMeansSubcommand: true)
        #expect(await why(word, ctx) == nil)
    }

    @Test func inlineProducedAndUnverifiableNeedNoFile() async throws {
        let repo = try await GitTestRepo()
        let ctx = context(repo)
        #expect(await why(.init(kind: .inline, program: "swift"), ctx) != nil)
        #expect(await why(.init(kind: .unverifiable, program: "$X"), ctx) != nil)
        // Produced by the same command, even if a tracked file sits there now.
        #expect(await why(.init(kind: .script, program: "sh", path: "README.md", producedInCommand: true), ctx)
            == "this same command writes it")
    }
}
