import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore

@testable import HydrangeaTransfer

@Suite(.localGitTransport) struct TransferRepositoryTests {
    struct Fixture {
        let root: URL
        let sourceRepository: URL
        let sourceWorktree: URL
        let destinationRepository: URL
        let branch: String
        let baseSHA: String
        let tipSHA: String

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeFixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-transfer-repository-\(UUID().uuidString)")
        let source = root.appendingPathComponent("source")
        let worktree = root.appendingPathComponent("source-worktree")
        let destination = root.appendingPathComponent("destination")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // h3-sdk-fix-4-p2 decision 10: the runner's `init` needs an existing target folder.
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let git = GitRunner()
        _ = try await git.checked(["init", "-b", "main", source.path], in: root.path)
        _ = try await git.checked(["config", "user.email", "tests@example.invalid"], in: source.path)
        _ = try await git.checked(["config", "user.name", "Hydrangea Tests"], in: source.path)
        try Data("base\n".utf8).write(to: source.appendingPathComponent("base.txt"))
        _ = try await git.checked(["add", "-A"], in: source.path)
        _ = try await git.checked(["commit", "--allow-empty", "-m", "base"], in: source.path)
        let base = try await git.checked(["rev-parse", "HEAD"], in: source.path)
        let branch = "nucleic/portable-transfer"
        _ = try await git.checked(
            ["worktree", "add", "-b", branch, worktree.path, "main"], in: source.path)
        _ = try await git.checked(["config", "user.email", "tests@example.invalid"], in: worktree.path)
        _ = try await git.checked(["config", "user.name", "Hydrangea Tests"], in: worktree.path)
        try Data("payload\n".utf8).write(to: worktree.appendingPathComponent("payload.txt"))
        _ = try await git.checked(["add", "-A"], in: worktree.path)
        _ = try await git.checked(["commit", "--allow-empty", "-m", "payload"], in: worktree.path)
        let tip = try await git.checked(["rev-parse", "HEAD"], in: worktree.path)
        _ = try await git.checked(["clone", source.path, destination.path], in: root.path)
        return Fixture(
            root: root, sourceRepository: source, sourceWorktree: worktree,
            destinationRepository: destination, branch: branch,
            baseSHA: base, tipSHA: tip)
    }

    @Test func portableRepositoryBundlesStagesAndDiscardsARealWorktree() async throws {
        let fixture = try await makeFixture(); defer { fixture.cleanup() }
        let repository = GitHydrangeaTransferRepository()
        let bundle = fixture.root.appendingPathComponent("transfer.bundle")
        _ = try await repository.createBundle(TransferBundleRequest(
            transferID: "repo", projectRoot: fixture.sourceRepository,
            worktree: fixture.sourceWorktree, branch: fixture.branch,
            haveSHAs: [fixture.baseSHA], destinationURL: bundle))
        #expect(FileManager.default.fileExists(atPath: bundle.path))

        let stagedURL = fixture.root.appendingPathComponent("destination-worktree")
        let staged = try await repository.stageWorktree(TransferStageWorktreeRequest(
            transferID: "repo", sessionID: SessionID(rawValue: "s"),
            projectRoot: fixture.destinationRepository, bundleURL: bundle,
            branch: fixture.branch, baseSHA: fixture.baseSHA, destinationURL: stagedURL))
        #expect(staged.branch == fixture.branch)
        #expect(try String(contentsOf: stagedURL.appendingPathComponent("payload.txt"),
                           encoding: .utf8) == "payload\n")

        try await repository.discardWorktree(TransferDiscardWorktreeRequest(
            transferID: "repo", sessionID: SessionID(rawValue: "s"),
            projectRoot: fixture.destinationRepository, worktree: staged))
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    @Test func destinationFactsAreCanonicalAndDetectTheTransferredBranch() async throws {
        let fixture = try await makeFixture(); defer { fixture.cleanup() }
        let repository = GitHydrangeaTransferRepository()
        let facts = await repository.destinationFacts(TransferDestinationRepositoryRequest(
            projectRoot: fixture.sourceRepository, branch: fixture.branch,
            availableBaseSHAs: [fixture.tipSHA, "missing", fixture.baseSHA, fixture.tipSHA]))
        #expect(facts.branchExists)
        #expect(facts.presentSHAs == [fixture.baseSHA, fixture.tipSHA].sorted())
    }

    @Test func bundleFallsBackWhenDestinationAdvertisesAnInvalidPrerequisite() async throws {
        let fixture = try await makeFixture(); defer { fixture.cleanup() }
        let repository = GitHydrangeaTransferRepository()
        let bundle = fixture.root.appendingPathComponent("full.bundle")
        _ = try await repository.createBundle(TransferBundleRequest(
            transferID: "fallback", projectRoot: fixture.sourceRepository,
            worktree: fixture.sourceWorktree, branch: fixture.branch,
            haveSHAs: [String(repeating: "f", count: 40)], destinationURL: bundle))
        #expect(FileManager.default.fileExists(atPath: bundle.path))
        _ = try await GitRunner().checked(
            ["bundle", "verify", bundle.path], in: fixture.sourceRepository.path)
    }

    @Test func safeIdentifierRules() {
        #expect(SessionTransferImporter.isSafePathComponent("s-abc123_DEF"))
        #expect(SessionTransferImporter.isSafeOpaqueItemID("payload_1"))
        #expect(!SessionTransferImporter.isSafePathComponent("../x"))
        #expect(!SessionTransferImporter.isSafeOpaqueItemID(String(repeating: "a", count: 129)))
        #expect(SessionTransferImporter.isSafeBranch("nucleic/feature-1"))
        #expect(!SessionTransferImporter.isSafeBranch("main"))
    }
}
