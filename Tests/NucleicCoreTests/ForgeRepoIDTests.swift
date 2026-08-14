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

    @Test("Owner and repo case are preserved while the host is normalized")
    func preservesPathCase() throws {
        let id = try #require(ForgeRepoID.from(
            remoteURL: "ssh://git@Git.Example.COM:2222/Blakeslee-Research/Nucleic.git"))

        #expect(id.host == "git.example.com")
        #expect(id.port == 2222)
        #expect(id.owner == "Blakeslee-Research")
        #expect(id.name == "Nucleic")
        #expect(id.fullName == "Blakeslee-Research/Nucleic")
        #expect(id.kind == .unknown(host: "git.example.com"))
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

    @Test("HTML URLs derive from the parsed host and explicit port")
    func htmlURLUsesParsedHost() throws {
        let github = try #require(ForgeRepoID.from(remoteURL: "git@github.com:Owner/Repo.git"))
        #expect(github.htmlURL?.absoluteString == "https://github.com/Owner/Repo")

        let selfHosted = try #require(ForgeRepoID.from(
            remoteURL: "https://forge.example.com:8443/Owner/Repo.git"))
        #expect(selfHosted.htmlURL?.absoluteString == "https://forge.example.com:8443/Owner/Repo")
    }

    @Test("Nucleic's Gitea-style origin is a recognized unsupported forge")
    func giteaStyleOrigin() async throws {
        let remote = "git@ssh.version.blakeslee.xyz:blakeslee-research/nucleic.git"
        let expected = GitHubRepoID(
            owner: "blakeslee-research", name: "nucleic", host: "ssh.version.blakeslee.xyz")
        let id = try #require(ForgeRepoID.from(remoteURL: remote))

        #expect(id == expected)
        #expect(id.kind == .unknown(host: "ssh.version.blakeslee.xyz"))
        #expect(id.htmlURL?.absoluteString
            == "https://ssh.version.blakeslee.xyz/blakeslee-research/nucleic")

        let service = GitHubService(remoteResolver: { _ in remote })
        #expect(await service.forgeRepoID(root: "/repo") == expected)
        #expect(await service.forgeAvailability(root: "/repo") == .unsupported(expected))
        #expect(await service.repoID(root: "/repo") == nil)
        #expect(await service.hasGitHubOrigin(root: "/repo") == false)
    }

    @Test("A missing origin differs from a recognized unsupported forge")
    func missingOriginClassification() async {
        let service = GitHubService(remoteResolver: { _ in nil })
        #expect(await service.forgeRepoID(root: "/repo") == nil)
        #expect(await service.forgeAvailability(root: "/repo") == .noOrigin)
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
