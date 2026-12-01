import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy wave T3 (plan §7.1.3, part T-D): the data behind the pairing sheet's project picker, and
/// the `SyncHostBridge.guestProjectKeys()` the mesh filters a guest's view with. A grant names a
/// project by its repo identity (`SharedProjectIdentity.key`), so a project that states none cannot
/// be named and a project-scoped guest never sees it.
@MainActor
@Suite("Guest project keys", .serialized, .isolatedContainerSettings)
struct GuestProjectKeysTests {
    private func descriptor(
        _ project: Project, rootCommitSHA: String?, normalizedRemote: String?
    ) -> ProjectDescriptor {
        ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: rootCommitSHA,
            normalizedRemote: normalizedRemote, defaultBranch: project.defaultBranch.value)
    }

    @Test func oneEntryPerProjectThatStatesARepoIdentity() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let second = try await GitTestRepo()
        defer { second.cleanup() }
        let third = try await GitTestRepo()
        defer { third.cleanup() }
        let store = fixture.store

        let rooted = try #require(await store.addProject(
            name: "Rooted", rootPath: fixture.repo.root, defaultBranch: "main"))
        let remoteOnly = try #require(await store.addProject(
            name: "Remote only", rootPath: second.root, defaultBranch: "main"))
        let anonymous = try #require(await store.addProject(
            name: "Anonymous", rootPath: third.root, defaultBranch: "main"))

        // Seed the identity cache so the answer does not depend on what a git probe of the
        // temporary repositories returns: the picker reads the same cache the mesh does.
        store.projectDescriptorCache[rooted.id] = descriptor(
            rooted, rootCommitSHA: "abc123", normalizedRemote: "github.com/acme/rooted")
        store.projectDescriptorCache[remoteOnly.id] = descriptor(
            remoteOnly, rootCommitSHA: nil, normalizedRemote: "github.com/acme/widgets")
        store.projectDescriptorCache[anonymous.id] = descriptor(
            anonymous, rootCommitSHA: nil, normalizedRemote: nil)

        let keys = await store.guestProjectKeys()

        // The root commit wins over the remote, as in `SharedProjectIdentity.key`; a repo that
        // states neither is left out; the order is by name.
        #expect(keys == [
            GuestProjectKey(
                key: "project.remote:github.com/acme/widgets", projectID: remoteOnly.id.rawValue,
                name: "Remote only"),
            GuestProjectKey(
                key: "project.abc123", projectID: rooted.id.rawValue, name: "Rooted"),
        ])
        #expect(!keys.contains { $0.projectID == anonymous.id.rawValue })
        // The key is the string a `GuestGrant.projects` entry holds, exactly.
        #expect(keys.map(\.key) == [
            SharedProjectIdentity(rootCommitSHA: nil, normalizedRemote: "github.com/acme/widgets").key,
            SharedProjectIdentity(rootCommitSHA: "abc123", normalizedRemote: nil).key,
        ].compactMap { $0 })
    }

    @Test func aRenamedProjectShowsItsCurrentNameAndAnEmptyStoreOffersNone() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        #expect(await store.guestProjectKeys().isEmpty)

        let project = try #require(await store.addProject(
            name: "Old name", rootPath: fixture.repo.root, defaultBranch: "main"))
        var renamed = project
        renamed.name = "New name"
        await store.updateProject(renamed)
        // The cached descriptor still carries the name from before the rename (seeded last, so
        // the update cannot have replaced it).
        store.projectDescriptorCache[project.id] = descriptor(
            project, rootCommitSHA: "def456", normalizedRemote: nil)

        let keys = await store.guestProjectKeys()
        #expect(keys.map(\.name) == ["New name"])
        #expect(keys.map(\.projectID) == [project.id.rawValue])
    }
}
