import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaNode

@testable import NucleicCore

/// Live project convergence moved into the node (B5 wave 1): the app only answers the node's
/// `HydrangeaConvergenceHostDelegate`, and the "Standby Mac" setting flows to the node.
@Suite("Project convergence delegate", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct AppStoreProjectConvergenceDelegateTests {
    @Test("a bound copy follows its origin's root; an origin follows refs only")
    func projectsCarryTheirBindings() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let project = try #require(await store.addProject(
            name: "converge", rootPath: fixture.repo.root, defaultBranch: "main"))
        let origin = try #require(await store.convergenceProjects().first { $0.projectID == project.id.rawValue })
        #expect(origin.rootPath == fixture.repo.root)
        #expect(origin.sourceNamespaces.isEmpty)
        #expect(origin.rootSourceDeviceID == nil)
        #expect(origin.namespaces == [origin.projectUUID])

        let source = UUID()
        try await fixture.database.upsertHydrangeaNamespaceBinding(
            HydrangeaMaterializedNamespaceBinding(
                localProjectID: project.id, sourceProjectUUID: source,
                sourceDeviceID: "origin-mac", createdAt: Date()))
        let bound = try #require(await store.convergenceProjects().first { $0.projectID == project.id.rawValue })
        #expect(bound.sourceNamespaces == [source])
        #expect(bound.rootSourceDeviceID == "origin-mac")
        #expect(bound.namespaces == [bound.projectUUID, source])
    }

    @Test("the node runs the follow and an integration with nothing to follow proceeds")
    func integrationConvergesThroughTheNode() async throws {
        // Fake the node's dependencies by installing the seam with the live dependencies passed
        // through unchanged: the override is set, which is what `treeChangeSource()` reads as
        // "watch no real tree".
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let project = try #require(await store.addProject(
            name: "converge", rootPath: fixture.repo.root, defaultBranch: "main"))
        // No producing runtime in the fixture: no pins, so nothing holds the merge.
        let pins = await node.convergeProjectNow(
            store.convergenceProject(project, bindings: []))
        #expect(pins.isEmpty)
        try await node.convergeBeforeIntegration(
            store.convergenceProject(project, bindings: []), branch: "main", timeout: 1)
        // Tests that fake the node's dependencies watch no real tree.
        #expect(await store.treeChangeSource() == nil)
    }

    @Test("the Standby Mac setting defaults to none and reaches the node")
    func standbySettingFlowsToTheNode() async throws {
        let key = AppStore.hydrangeaStandbyDeviceDefaultsKey
        let saved = UserDefaults.standard.string(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        #expect(store.hydrangeaStandbyDeviceID == nil)
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.configuration.standbyDeviceID == nil)

        store.setHydrangeaStandbyDevice("standby-mac")
        #expect(store.hydrangeaStandbyDeviceID == "standby-mac")
        #expect(await hydrangeaEventually {
            await node.configuration.standbyDeviceID == "standby-mac"
        })
        store.setHydrangeaStandbyDevice(nil)
        #expect(store.hydrangeaStandbyDeviceID == nil)
        #expect(await hydrangeaEventually { await node.configuration.standbyDeviceID == nil })
    }
}
