import Foundation
import Testing
@testable import NucleicCore

@Suite("Forge repository identity")
struct ForgeRepoIDTests {
    @Test("GitHub URL syntaxes retain the established canonical identity")
    func githubRemoteSyntaxes() throws {
        let expected = GitHubRepoID(owner: "Owner", name: "Repo")
        for remote in [
            "https://github.com/Owner/Repo",
            "https://github.com/Owner/Repo.git",
            "https://github.com/Owner/Repo.git/",
            "https://user@github.com/Owner/Repo.git",
            "git@github.com:Owner/Repo",
            "git@github.com:Owner/Repo.git",
            "ssh://git@github.com/Owner/Repo",
            "ssh://git@github.com/Owner/Repo.git",
            "github.com/Owner/Repo.git",
            "  https://www.github.com/Owner/Repo  ",
        ] {
            let id = try #require(ForgeRepoID.from(remoteURL: remote))
            #expect(id == expected, "\(remote)")
            #expect(id.kind == .github, "\(remote)")
            #expect(id.host == "github.com", "\(remote)")
        }
    }

    @Test("Non-GitHub remotes are recognized across syntaxes")
    func nonGitHubRemoteSyntaxes() throws {
        for remote in [
            "https://gitlab.example.com/Owner/Repo",
            "https://gitlab.example.com/Owner/Repo.git",
            "git@gitlab.example.com:Owner/Repo.git",
            "ssh://git@gitlab.example.com/Owner/Repo.git",
            "gitlab.example.com/Owner/Repo",
        ] {
            let id = try #require(ForgeRepoID.from(remoteURL: remote))
            #expect(id.host == "gitlab.example.com", "\(remote)")
            #expect(id.owner == "Owner", "\(remote)")
            #expect(id.name == "Repo", "\(remote)")
            #expect(id.kind == .unknown(host: "gitlab.example.com"), "\(remote)")
        }
    }

    @Test("GitHub API refuses a non-GitHub repo before transport")
    func apiRejectsUnsupportedForge() async throws {
        struct UnexpectedTransport: Error {}

        let id = try #require(ForgeRepoID.from(remoteURL: "git@gitlab.example.com:Owner/Repo.git"))
        let client = GitHubAPIClient(
            tokenProvider: { "token" },
            transport: { _ in throw UnexpectedTransport() })

        await #expect(throws: GitHubAPIError.invalidRepoRemote("gitlab.example.com/Owner/Repo")) {
            _ = try await client.repository(id)
        }

        let tokenlessClient = GitHubAPIClient(
            tokenProvider: { nil },
            transport: { _ in throw UnexpectedTransport() })
        await #expect(throws: GitHubAPIError.invalidRepoRemote("gitlab.example.com/Owner/Repo")) {
            _ = try await tokenlessClient.downloadArtifact(id, artifactID: 1)
        }
    }

    @Test("Malformed remotes still do not produce identities")
    func rejectsMalformedRemotes() {
        for remote in [
            "", "   ", "github.com/Owner", "github.com/Owner/Repo/extra",
            "https://github.com//Repo",
        ] {
            #expect(ForgeRepoID.from(remoteURL: remote) == nil, "\(remote)")
        }
    }
}
