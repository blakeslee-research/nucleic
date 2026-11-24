import Foundation
import Testing

@testable import NucleicCore

// The `.localGitTransport` and `.hostGitTestTrust` traits (Support.swift) each bind one task-local, in DEBUG builds only
// (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.7 and 5.3, seam T1). These tests read the task-locals
// directly: `HostGitSpawnPolicy.effective` and `HostGitTrust.current` belong to other parts of the landing.
#if DEBUG
@Suite("Host git test traits: traitsSetOnlyTheirTaskLocals")
struct HostGitTestTraitsTests {
    @Test("localGitTransport sets only the spawn-policy override", .localGitTransport)
    func localGitTransportSetsOnlyItsTaskLocal() {
        #expect(HostGitSpawnPolicy.testOverride == .allowingLocalClone)
        #expect(HostGitTrust.testTrustedPrefixes.isEmpty)
    }

    @Test("hostGitTestTrust sets only the trusted prefixes", .hostGitTestTrust)
    func hostGitTestTrustSetsOnlyItsTaskLocal() {
        let expected = TestProcessGuards.trustedControlPrefix
        #expect(HostGitTrust.testTrustedPrefixes == [expected])
        #expect(HostGitSpawnPolicy.testOverride == nil)
    }

    @Test("with neither trait nothing is set")
    func neitherTraitSetsNothing() {
        #expect(HostGitSpawnPolicy.testOverride == nil)
        #expect(HostGitTrust.testTrustedPrefixes.isEmpty)
    }
}
#endif

#if DEBUG && !os(Windows)
/// Integration round 5a (assigned item a): the process default of the two seams through which the app's runner reads the
/// user's own git settings. A suite that binds neither reads an empty home (no `XDG_CONFIG_HOME`) and a global file that
/// holds only the fixed test identity, never the developer's: two tests of the 4b full run failed intermittently on the
/// developer's global `core.autocrlf` (h3-6d-w3 item 2), and since round 6d the profile also names the developer's
/// excludes and attributes files and posts a notice for a global `core.hooksPath`.
@Suite("Host git test process: no developer git settings")
struct HostGitTestProcessGitSettingsTests {
    @Test func theProcessDefaultIsAnEmptyHomeAndATestIdentity() throws {
        TestProcessGuards.install()
        let global = try #require(GitRunner.HostGitTestHooks.userGlobalConfigProcessDefault)
        #expect(global == TestProcessGuards.userGitSettingsFolder.appendingPathComponent("gitconfig").path)
        #expect(try String(contentsOfFile: global, encoding: .utf8)
            == "[user]\n\tname = Nucleic Tests\n\temail = nucleic-tests@example.invalid\n")
        let environment = HostGitReadRepository.userFileEnvironment
        let home = try #require(environment["HOME"])
        #expect(environment.count == 1, "only HOME: no XDG_CONFIG_HOME, nothing of the process environment")
        #expect(home == TestProcessGuards.userGitSettingsFolder.appendingPathComponent("home").path)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home).isEmpty)
        // A task's own binding still wins over the process default.
        HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": "/nonexistent-h5a"]) {
            #expect(HostGitReadRepository.userFileEnvironment == ["HOME": "/nonexistent-h5a"])
        }
    }

    /// End to end: in a repository with no identity of its own, the identity the app's runner answers through the
    /// app-owned profile (whose global file is rendered from the probe's listing of the user's configuration) is the test
    /// identity, not the developer's.
    @Test(.hostGitTestTrust) func theRunnersProfileCarriesTheTestIdentity() async throws {
        TestProcessGuards.install()
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("h5a-identity-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: raw) }
        let repo = PlumbingGit.canonical(raw)
        try PlumbingGit.plain(["init", "-q", "-b", "main"], in: repo)
        let trust = HostGitTrustSnapshot(
            recordedCommonDirectories: [repo + "/.git"], agentWritableRoots: [], exemptCommonDirectories: [])
        let (name, email) = try await HostGitTrust.$override.withValue(trust) {
            let git = GitRunner()
            let name = try await git.run(["config", "--get", "user.name"], in: repo)
            let email = try await git.run(["config", "--get", "user.email"], in: repo)
            return (name.stdout.trimmingCharacters(in: .whitespacesAndNewlines),
                    email.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        #expect(name == TestProcessGuards.testGitIdentity.name)
        #expect(email == TestProcessGuards.testGitIdentity.email)
    }
}
#endif
