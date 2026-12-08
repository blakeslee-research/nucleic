import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the second fix round of the origin pin (rulings A2 to A5, B1 to B5): the tests that fit no earlier OriginPin
// file. A1 (the repository's `extensions.partialclone` value) is tested with the real git in `OriginPinFixStoreTests` and
// `OriginPinProfileTests`. Real git in throwaway repositories under the redirected control base (`PinFixture`), no network,
// no real home. Each test names, in its comment, the one edit that makes it fail (the proof rows of
// `h3-pin-proof-rows-fix2.tsv`). A password or token in a fixture is the marker below; leaks are tested with a precomputed
// Boolean, so a failure prints a Boolean and never a value.

#if DEBUG && !os(Windows)

private let secondMarker = "PIN-FIXTURE-NOT-A-SECRET"
private let secondNow = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - The pure rules

@Suite("Origin pin (second fix round): the rules and the texts", .serialized)
struct OriginPinSecondFixRulesTests {
    /// A3. What a repository's own configuration may be given: the address WITHOUT any secret (an scp-like address included,
    /// whatever else is wrong with it), and only when it then has no problem at all. An scp-like address with a password-like
    /// userinfo and a non-ASCII byte is written nowhere, and its secret is gone from `withoutSecrets` all the same. Fails with
    /// `withoutSecrets` going through `withoutPassword`'s validity check again, or `writableAddress` not asking for no problem
    /// (proof row A3).
    @Test(.timeLimit(.minutes(2))) func anAddressWithAnyOtherProblemIsNotWritable() {
        let table: [(String, String?)] = [
            ("https://u:\(secondMarker)@example.invalid/o/r.git", "https://u@example.invalid/o/r.git"),
            ("HTTPS://ghp_x@example.invalid/o/r.git", "https://example.invalid/o/r.git"),
            ("u:\(secondMarker)@example.invalid:o/r.git", "u@example.invalid:o/r.git"),
            ("ssh://git@example.invalid/o/r.git", "ssh://git@example.invalid/o/r.git"),
            ("u:\(secondMarker)@example.invalid:p\u{00E4}th/r.git", nil),
            ("git://u:\(secondMarker)@example.invalid/o/r.git", nil),
            ("ext::https://u:\(secondMarker)@example.invalid/o/r", nil),
            ("/a/folder", nil), ("file:///a/folder", nil),
            ("https://example.invalid/o/r.git?x=1", nil),
            ("https://github.com%2eevil.invalid/o/r.git", nil),
        ]
        for (input, expected) in table {
            let actual = HostGitOriginPinRules.writableAddress(input)
            #expect(actual == expected, "wrong result for an address expected \(expected ?? "not writable")")
            let leaked = (actual ?? "").contains(secondMarker)
            #expect(!leaked)
        }
        let scp = HostGitOriginPinRules.withoutSecrets("u:\(secondMarker)@example.invalid:p\u{00E4}th/r.git")
        let kept = scp.contains(secondMarker)
        #expect(!kept, "the scp-like address kept its password because it had a second problem")
        #expect(scp == "u@example.invalid:p\u{00E4}th/r.git")
    }

}

// MARK: - The store and the call sites

@MainActor
@Suite("Origin pin (second fix round): the store and the call sites", .serialized, .hostGitTestTrust, .localGitTransport, .isolatedContainerSettings)
struct OriginPinSecondFixStoreTests {
    init() {
        TestProcessGuards.install()
    }

    private func makeStore(worktrees: any WorktreeManaging = GitWorktreeManager(now: { secondNow })) throws
        -> (store: AppStore, database: GRDBMetadataStore)
    {
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: worktrees,
            transcriptsDir: URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-second-sessions", isDirectory: true),
            githubService: nil, now: { secondNow }
        ) { _ in ScriptedBackend { _, _ in } }
        return (store, database)
    }

    private func lfsConfig(_ f: PinFixture, _ text: String?) throws {
        let path = f.repo.root + "/.lfsconfig"
        if let text { try f.repo.write(".lfsconfig", text) } else { try? FileManager.default.removeItem(atPath: path) }
    }

    // MARK: A2

    /// A2, the reviewer's scenario. An agent in project A writes B's address as its `origin`; a seed (a runner) or a paired
    /// device asks for B. A is MATCHED (a retry never clones a second copy) but is not given B's address as its pin: its folder
    /// name does not fit the address that was sent, and an agent cannot rename the folder it lives in. Fails with the folder
    /// gate removed from `adoptSentAddressAsPin` (proof row A2c).
    @Test(.timeLimit(.minutes(2))) func anAgentWrittenOriginIsNotAdoptedWhenTheFolderNameDoesNotFit() async throws {
        let a = try await PinFixture.make()
        try a.agentSets("remote.origin.url", "https://github.com/acme/widgets.git")
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let project = try #require(await store.addProject(name: "A", rootPath: a.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let capture = HostGitLogCapture()
        let first = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: "https://github.com/acme/widgets.git")
        }
        #expect(first?.id == project.id, "the request did not find the project that already points at the address")
        #expect(try await database.remotePins(projectID: project.id).isEmpty, "an agent-written origin became a pin")
        #expect(store.originPin(for: project) == nil)
        let skipLine = capture.lines.map(\.line).first { $0.hasPrefix("hostgit.pin.adopt-skipped") }
        #expect(skipLine?.contains("why=folder-name") == true, "no line says the adoption was skipped and why")
        let leaked = capture.lines.contains { $0.line.contains("github.com") || $0.line.contains("acme") }
        #expect(!leaked, "a log line names the address")
        #expect(store.projects.count == 1, "a second project was cloned")
        // A paired device's request: the same.
        let created = try await store.createProject(
            WireCreateProjectRequest(gitURL: "https://github.com/acme/widgets.git", requestID: "r1"), senderDeviceID: "device-b")
        #expect(created.projectID == project.id)
        #expect(try await database.remotePins(projectID: project.id).isEmpty)
    }

    // MARK: A5

    // MARK: B1

    // MARK: B2

    // MARK: B3

    // MARK: B5

    // MARK: Which project is the one that was asked for, and the name family

    /// A project of the fixture: its `origin` written as an agent would, and its folder renamed to `folder` (the folder a clone
    /// of `acme/<folder>` gets), then registered under `name`.
    private func addProject(
        _ store: AppStore, _ f: PinFixture, name: String, origin: String?, folder: String? = nil
    ) async throws -> Project {
        if let origin { try f.agentSets("remote.origin.url", origin) }
        var root = f.repo.root
        if let folder {
            root = f.repo.container + "/" + folder
            try FileManager.default.moveItem(atPath: f.repo.root, toPath: root)
        }
        return try #require(await store.addProject(name: name, rootPath: root, defaultBranch: "main"))
    }

    private func adoptionLines(_ capture: HostGitLogCapture) -> [String] {
        capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.pin.adopt") }
    }

    /// R3-1, the accepted cost. A runner that honestly holds `widgets` and `widgets-2`, cloned from two different repositories
    /// of one name before this update (both unpinned): neither gets its address now, whether the seed list names both or a
    /// device asks. Each stays matched and without a pin; the operator sees one `adopt-skipped … why=same-name-family` line per
    /// project (no address); the pins are asked for or the projects are re-seeded; and the projects' pushes are held back
    /// (`requiredPin` refuses). Fails with the family check removed (proof row R3-1d).
    @Test(.timeLimit(.minutes(2))) func twoSameNamedClonesOnARunnerAreBothSkipped() async throws {
        let mine = "https://github.com/me/widgets.git"
        let theirs = "https://github.com/other/widgets.git"
        let a = try await PinFixture.make()
        let b = try await PinFixture.make()
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let first = try await addProject(store, a, name: "First", origin: mine, folder: "widgets")
        let second = try await addProject(store, b, name: "Second", origin: theirs, folder: "widgets-2")
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: first.id)
            HostGitOriginPinRegistry.shared.remove(projectID: second.id)
        }
        let capture = HostGitLogCapture()
        // The seed list [me, other]: each seed sees the other's folder.
        let one = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: mine, otherSeedFolders: ["widgets"])
        }
        let two = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: theirs, otherSeedFolders: ["widgets"])
        }
        // A device asks for one of them.
        let asked = try await HostGitNotices.$testCapture.withValue(capture) {
            try await store.createProject(WireCreateProjectRequest(gitURL: mine, requestID: "r4"), senderDeviceID: "device-b")
        }
        #expect(one?.id == first.id && two?.id == second.id && asked.projectID == first.id, "a project was not matched")
        #expect(store.projects.count == 2, "a project was cloned")
        for project in [first, second] {
            #expect(try await database.remotePins(projectID: project.id).isEmpty, "a pin was adopted")
            #expect(store.originPin(for: project) == nil)
            #expect(throws: HostGitOriginPinRequired.self, "a push of a project without a pin was not held back") {
                _ = try HostGitOriginPinRules.requiredPin(for: project, action: .push)
            }
        }
        let skipped = adoptionLines(capture).filter { $0.contains("why=same-name-family") }
        #expect(skipped.count == 3, "the operator did not see one line for each request")
        #expect(skipped.contains { $0.contains(AppStore.pinLogID(first.id)) } && skipped.contains { $0.contains(AppStore.pinLogID(second.id)) })
        let leaked = capture.lines.contains {
            $0.line.contains("github.com") || $0.line.contains("widgets") || $0.line.contains("other/")
        }
        #expect(!leaked, "a log line names an address or a folder")
        f_keepAlive(a, b)
    }

    /// The fixtures remove their folders when they leave scope: keep them alive to the end of the test body.
    private func f_keepAlive(_ fixtures: PinFixture...) { withExtendedLifetime(fixtures) {} }
}

#endif
