import Foundation
import HydrangeaProtocol
import HydrangeaCore

public struct TransferBundleRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let projectRoot: URL
    public let worktree: URL
    public let branch: String
    public let haveSHAs: [String]
    public let destinationURL: URL
    private enum CodingKeys: String, CodingKey {
        case transferID, projectRoot, worktree, branch, haveSHAs, destinationURL
    }
    public init(
        transferID: String, projectRoot: URL, worktree: URL, branch: String,
        haveSHAs: [String], destinationURL: URL
    ) {
        self.transferID = transferID; self.projectRoot = projectRoot; self.worktree = worktree
        self.branch = branch; self.haveSHAs = Array(Set(haveSHAs)).sorted()
        self.destinationURL = destinationURL
    }
}

public struct TransferDestinationRepositoryRequest: Codable, Sendable, Equatable {
    public let projectRoot: URL
    public let branch: String
    public let availableBaseSHAs: [String]
    private enum CodingKeys: String, CodingKey { case projectRoot, branch, availableBaseSHAs }
    public init(projectRoot: URL, branch: String, availableBaseSHAs: [String]) {
        self.projectRoot = projectRoot; self.branch = branch
        self.availableBaseSHAs = Array(Set(availableBaseSHAs)).sorted()
    }
}

public struct TransferDestinationRepositoryFacts: Codable, Sendable, Equatable {
    public let branchExists: Bool
    public let presentSHAs: [String]
    private enum CodingKeys: String, CodingKey { case branchExists, presentSHAs }
    public init(branchExists: Bool, presentSHAs: [String]) {
        self.branchExists = branchExists; self.presentSHAs = Array(Set(presentSHAs)).sorted()
    }
}

public struct TransferStageWorktreeRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let projectRoot: URL
    public let bundleURL: URL
    public let branch: String
    public let baseSHA: String
    public let destinationURL: URL
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, projectRoot, bundleURL, branch, baseSHA, destinationURL
    }
    public init(
        transferID: String, sessionID: SessionID, projectRoot: URL, bundleURL: URL,
        branch: String, baseSHA: String, destinationURL: URL
    ) {
        self.transferID = transferID; self.sessionID = sessionID; self.projectRoot = projectRoot
        self.bundleURL = bundleURL; self.branch = branch; self.baseSHA = baseSHA
        self.destinationURL = destinationURL
    }
}

public struct TransferDiscardWorktreeRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let projectRoot: URL
    public let worktree: TransferStagedWorktree
    private enum CodingKeys: String, CodingKey { case transferID, sessionID, projectRoot, worktree }
    public init(
        transferID: String, sessionID: SessionID, projectRoot: URL,
        worktree: TransferStagedWorktree
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.projectRoot = projectRoot; self.worktree = worktree
    }
}

public protocol HydrangeaTransferRepository: Sendable {
    func createBundle(_ request: TransferBundleRequest) async throws -> URL
    func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts
    func stageWorktree(_ request: TransferStageWorktreeRequest) async throws -> TransferStagedWorktree
    func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws
}

/// Portable, structurally serialized git implementation used by the standalone SDK and its
/// loopback tests. The monorepo app continues to inject its adapter over the single live
/// app worktree actor.
public actor GitHydrangeaTransferRepository: HydrangeaTransferRepository {
    private let git: GitRunner

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    public func createBundle(_ request: TransferBundleRequest) async throws -> URL {
        try FileManager.default.createDirectory(
            at: request.destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        // The rev list goes in on **stdin**, not argv: one `^sha` per already-present base commit
        // is a set sized by the destination's history, and past the argv ceiling `NSTask` aborts
        // the process instead of failing the call (``maxSpawnArguments``). Unlike a pathspec list
        // this can't be batched — the whole negative set defines the ONE bundle's contents — and
        // `bundle create` forwards its rev arguments to `rev-list`, which reads `--stdin`.
        let revList = ([request.branch] + request.haveSHAs.map { "^\($0)" })
            .joined(separator: "\n") + "\n"
        let revFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("nucleic-bundle-revs-\(UUID().uuidString)")
        try Data(revList.utf8).write(to: revFile)
        defer { try? FileManager.default.removeItem(at: revFile) }
        let first = try await git.runRedirected(
            ["bundle", "create", request.destinationURL.path, "--stdin"],
            in: request.projectRoot.path, stdinFile: revFile)
        if !first.ok, !request.haveSHAs.isEmpty {
            try? FileManager.default.removeItem(at: request.destinationURL)
            _ = try await git.checked(
                ["bundle", "create", request.destinationURL.path, request.branch],
                in: request.projectRoot.path)
        } else if !first.ok {
            throw GitError.commandFailed(
                command: "git bundle create \(request.branch)",
                status: first.status, stderr: first.stderr)
        }
        return request.destinationURL
    }

    public func destinationFacts(
        _ request: TransferDestinationRepositoryRequest
    ) async -> TransferDestinationRepositoryFacts {
        let root = request.projectRoot.path
        let branch = (try? await git.run(
            ["show-ref", "--verify", "--quiet", "refs/heads/\(request.branch)"], in: root))?.ok
            ?? false
        var present: [String] = []
        for sha in request.availableBaseSHAs.sorted() {
            if (try? await git.run(["cat-file", "-e", "\(sha)^{commit}"], in: root))?.ok == true {
                present.append(sha)
            }
        }
        return TransferDestinationRepositoryFacts(branchExists: branch, presentSHAs: present)
    }

    public func stageWorktree(
        _ request: TransferStageWorktreeRequest
    ) async throws -> TransferStagedWorktree {
        let root = request.projectRoot.path
        _ = try await git.checked(["bundle", "verify", request.bundleURL.path], in: root)
        _ = try await git.checked([
            "fetch", request.bundleURL.path,
            "refs/heads/\(request.branch):refs/heads/\(request.branch)",
        ], in: root)
        try FileManager.default.createDirectory(
            at: request.destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        _ = try await git.checked([
            "worktree", "add", request.destinationURL.path, request.branch,
        ], in: root)
        return TransferStagedWorktree(
            path: request.destinationURL, branch: request.branch, baseSHA: request.baseSHA)
    }

    public func discardWorktree(_ request: TransferDiscardWorktreeRequest) async throws {
        let root = request.projectRoot.path
        let result = try await git.run(
            ["worktree", "remove", "--force", request.worktree.path.path], in: root)
        if !result.ok, FileManager.default.fileExists(atPath: request.worktree.path.path) {
            throw GitError.commandFailed(
                command: "git worktree remove", status: result.status, stderr: result.stderr)
        }
        try? FileManager.default.removeItem(at: request.worktree.path)
    }
}

/// Stage-R adapters keep the app's existing transactional/serialized implementations behind the
/// DTO ports. They disappear when the ports move to the standalone package in Stage P.
