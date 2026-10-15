import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaNode

@testable import NucleicCore

/// B6 in the app: the summary's standby comes from the node's per-session election (the
/// "Standby Mac" pinning it), and a resuscitation's `.lane` code source goes through
/// `restoreResuscitatedLane`, with the shards behind it.
@Suite("Hydrangea warm standby (B6)", .serialized, .serializedHydrangeaNodeOverride)
@MainActor
struct HydrangeaResuscitationTests {
    @Test("the published standby is the elected one, never this Mac, a moved chat or an opted-out project")
    func publishedStandbyRule() {
        typealias Store = AppStore
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: false) == "standby-mac")
        #expect(Store.publishedStandbyDeviceID(
            elected: nil, localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "", localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "this-mac", localDeviceID: "this-mac", movedAway: false) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: true) == nil)
        #expect(Store.publishedStandbyDeviceID(
            elected: "standby-mac", localDeviceID: "this-mac", movedAway: false,
            optedOut: true) == nil)
    }

    @Test("before the election runs for a chat, the node answers the Standby Mac pin")
    func theNodeAnswersThePinForAChatNotYetElected() async throws {
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let chat = SessionID(rawValue: "not-elected")
        #expect(node.electedStandby(for: chat) == nil)
        store.setHydrangeaStandbyDevice("standby-mac")
        #expect(await hydrangeaEventually { node.electedStandby(for: chat) == "standby-mac" })
        store.setHydrangeaStandbyDevice(nil)
        #expect(await hydrangeaEventually { node.electedStandby(for: chat) == nil })
        // This Mac owns no live chat in the fixture: the election has nothing to stand by for.
        #expect(await store.standbySessions().isEmpty)
    }

    @Test("with no standby lane held here, the .lane code source answers nil and the shards restore")
    func noLaneMeansTheShards() async throws {
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        let node = store.hydrangeaNodeForStart(additionalListeners: [])
        let worktree = URL(fileURLWithPath: fixture.repo.root)
            .appendingPathComponent(".nucleic/worktrees/lane-chat", isDirectory: true)
        let restored = await store.restoreResuscitatedLane(
            node: node,
            request: HydrangeaLaneRestoreRequest(
                projectRoot: URL(fileURLWithPath: fixture.repo.root),
                sessionID: SessionID(rawValue: "lane-chat"), worktree: worktree,
                branch: "nucleic/lane-chat", ownerGeneration: 1, rollBackToCheckpoint: true,
                nativePlacement: nil))
        #expect(restored == nil)
        #expect(!FileManager.default.fileExists(atPath: worktree.path))
    }
}
