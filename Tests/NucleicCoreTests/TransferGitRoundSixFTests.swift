// H3 landing 1, round 6f, W5 (.orchestra-notes/h3-6f-w5.md), finding D-1: the app's `TransferGitProbe` normalises a remote
// as the package does since h3-sdk-fix-6-r2 (review sdk-3 F-1): host and path only, cut on bytes, nil for anything that
// cannot be taken apart without the risk of keeping a secret. Every "token" below is an obviously made-up placeholder.
// Real git only in a throwaway repository under the temporary folder (`GitTestRepo`), never the user's.
import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

@Suite("H3 round 6f (W5): the normalised remote keeps host and path only", .localGitTransport)
struct TransferGitRoundSixFTests {
    /// `repoIdentity` reads the origin through the same function: a placeholder token in the origin's query never reaches
    /// the identity a manifest sends to peers, and an origin that cannot be taken apart safely gives no remote at all.
    /// Fails before this round: the identity was `forge.test/o/r.git?private_token=madeup123`.
    @Test func theIdentityNeverCarriesAQueryToken() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        try await repo.run(["remote", "add", "origin", "https://forge.test/o/r.git?private_token=MADEUP123"])
        let identity = try await TransferGitProbe().repoIdentity(rootPath: repo.root)
        #expect(identity.normalizedRemote == "forge.test/o/r")

        try await repo.run(["remote", "set-url", "origin", "https://user:pass/word@forge.test/o/r"])
        let unsafe = try await TransferGitProbe().repoIdentity(rootPath: repo.root)
        #expect(unsafe.normalizedRemote == nil)
        #expect(unsafe.rootCommitSHA == (try await repo.revParse("HEAD")))
    }
}
