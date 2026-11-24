import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy plan §7.1.4, part T-C: the pairing sheet's answer path. Each `PairingDecision` is
/// driven through the store's real entry point (`answerPendingPairing`) against a real node whose
/// inbound pairing ask came through the server bridge (`decideInboundPairing`, the path
/// `ConnectionHandler.helloWelcome` takes), and the bridge's answer is what the node made of the
/// `HydrangeaInboundPairingResponse` the store sent: member, a guest grant signed here, or declined.
@MainActor
@Suite(
    "AppStore pairing decision", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStorePairingDecisionTests {
    private struct Harness {
        let runtime: AppHydrangeaNodeRuntime
        let fixture: AppStoreHydrangeaFixture
        let bridge: HydrangeaServerBridgeAdapter
    }

    private func makeHarness() async throws -> Harness {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        let fixture = try await AppStoreHydrangeaFixture()
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        await fixture.store.beginPairing()
        let bridge = try #require(runtime.serverBridge())
        return Harness(runtime: runtime, fixture: fixture, bridge: bridge)
    }

    private func tearDown(_ harness: Harness) async {
        await harness.fixture.store.stopSyncServer()
        AppStore.hydrangeaNodeServerDependenciesOverride = nil
        harness.fixture.cleanup()
    }

    /// Ask the node, through the server bridge, to pair `deviceID`; returns the pending ask's task
    /// and the request the store published for it.
    private func ask(
        _ harness: Harness, deviceID: String, kind: PeerKind,
        requestedGrants: [DeviceGrant] = []
    ) async throws -> (Task<InboundPairingDecision, Never>, MacPairRequest) {
        let bridge = harness.bridge
        let store = harness.fixture.store
        let task = Task {
            await bridge.decideInboundPairing(InboundPairingAsk(
                deviceID: deviceID, label: "Joiner \(deviceID)",
                staticPublicKey: Data(repeating: 0x5a, count: 32), kind: kind,
                requestedGrants: requestedGrants))
        }
        #expect(await hydrangeaEventually {
            await MainActor.run { store.pendingMacPairRequest?.deviceID == deviceID }
        })
        let request = try #require(store.pendingMacPairRequest)
        return (task, request)
    }

    private func waitClosed(_ harness: Harness) async {
        let store = harness.fixture.store
        #expect(await hydrangeaEventually {
            await MainActor.run { store.macPairApprovalState == .closed }
        })
    }

    @Test func memberDecisionPinsAsMember() async throws {
        let harness = try await makeHarness()
        let (task, request) = try await ask(harness, deviceID: "member-joiner", kind: .mac)

        harness.fixture.store.answerPendingPairing(
            requestID: request.requestID, decision: .member)
        #expect(harness.fixture.store.pendingMacPairRequest == nil)
        #expect(harness.fixture.store.macPairApprovalState == .submitting(request, approved: true))
        #expect(await task.value == .member)
        await waitClosed(harness)
        await tearDown(harness)
    }

    @Test func guestDecisionSignsTheGrantHere() async throws {
        let harness = try await makeHarness()
        let (task, request) = try await ask(
            harness, deviceID: "guest-joiner", kind: .headless,
            requestedGrants: [.meshView, .meshDispatch])
        let terms = GuestGrantTerms(grants: [.meshView], projects: ["project.abc"])

        harness.fixture.store.answerPendingPairing(
            requestID: request.requestID, decision: .guest(terms))
        #expect(harness.fixture.store.macPairApprovalState == .submitting(request, approved: true))
        guard case .guest(let grant) = await task.value else {
            Issue.record("expected a guest decision")
            await tearDown(harness)
            return
        }
        // The response carried `trust: .guest` with exactly these terms: the node signed them at
        // revision 1 with this Mac's identity, for the asking device.
        #expect(grant.deviceID == "guest-joiner")
        #expect(grant.terms == terms)
        #expect(grant.revision == 1)
        #expect(grant.grantedBy == harness.runtime.identity.hostID)
        await waitClosed(harness)
        await tearDown(harness)
    }

    @Test func declineDecisionDeclines() async throws {
        let harness = try await makeHarness()
        let (task, request) = try await ask(harness, deviceID: "declined-joiner", kind: .iphone)

        harness.fixture.store.answerPendingPairing(
            requestID: request.requestID, decision: .decline)
        #expect(harness.fixture.store.macPairApprovalState
            == .submitting(request, approved: false))
        #expect(await task.value == .declined)
        await waitClosed(harness)
        await tearDown(harness)
    }

    /// The request ID is the identity: an answer naming any other request changes nothing, and the
    /// real answer still lands afterwards.
    @Test func staleRequestIDIsIgnored() async throws {
        let harness = try await makeHarness()
        let (task, request) = try await ask(harness, deviceID: "stale-joiner", kind: .headless)

        harness.fixture.store.answerPendingPairing(
            requestID: UUID(), decision: .guest(GuestGrantTerms(grants: [.meshView])))
        harness.fixture.store.answerPendingPairing(requestID: UUID(), decision: .member)
        #expect(harness.fixture.store.macPairApprovalState == .awaiting(request))
        #expect(harness.fixture.store.pendingMacPairRequest == request)

        harness.fixture.store.answerPendingPairing(
            requestID: request.requestID, decision: .decline)
        #expect(await task.value == .declined)
        await waitClosed(harness)

        // Once answered, the same request ID is stale too.
        harness.fixture.store.answerPendingPairing(
            requestID: request.requestID, decision: .member)
        #expect(harness.fixture.store.macPairApprovalState == .closed)
        await tearDown(harness)
    }

    /// The kept two-way answer maps onto the decision: approved is `.member`.
    @Test func legacyApprovalAnswersMember() async throws {
        let harness = try await makeHarness()
        let (task, request) = try await ask(harness, deviceID: "legacy-joiner", kind: .mac)

        harness.fixture.store.answerPendingMacPairing(true, requestID: request.requestID)
        #expect(await task.value == .member)
        await waitClosed(harness)
        await tearDown(harness)
    }

    /// The two-way answer is Member only where the sheet would preselect Member: a request that
    /// declares another kind, or asks for rights, is left pending (and logged) for the sheet's own
    /// choice, and a decline still lands.
    @Test func legacyApprovalIsIgnoredForARequestTheSheetPreselectsGuestFor() async throws {
        let harness = try await makeHarness()
        let store = harness.fixture.store
        let (task, request) = try await ask(
            harness, deviceID: "agent-joiner", kind: .headless)
        #expect(!request.preselectsMember)

        store.answerPendingMacPairing(true, requestID: request.requestID)
        #expect(store.macPairApprovalState == .awaiting(request))
        #expect(store.pendingMacPairRequest == request)
        #expect(store.meshDiagnostics.events.contains {
            $0.message == "pairing: member approval for agent-jo ignored: declares headless"
        })

        store.answerPendingMacPairing(false, requestID: request.requestID)
        #expect(await task.value == .declined)
        await waitClosed(harness)
        await tearDown(harness)
    }

    @Test func legacyApprovalIsIgnoredForAMacThatAsksForRights() async throws {
        let harness = try await makeHarness()
        let store = harness.fixture.store
        let (task, request) = try await ask(
            harness, deviceID: "asking-mac", kind: .mac, requestedGrants: [.meshView])

        store.answerPendingMacPairing(true, requestID: request.requestID)
        #expect(store.macPairApprovalState == .awaiting(request))
        #expect(store.meshDiagnostics.events.contains {
            $0.message
                == "pairing: member approval for asking-m ignored: declares mac and requests grants"
        })

        store.answerPendingPairing(requestID: request.requestID, decision: .decline)
        #expect(await task.value == .declined)
        await waitClosed(harness)
        await tearDown(harness)
    }

    /// A construction that forgets the kind preselects Guest, never Member.
    @Test func aRequestBuiltWithoutAKindPreselectsGuest() {
        let key = Data(repeating: 0x5a, count: 32)
        let forgotten = MacPairRequest(
            requestID: UUID(), deviceID: "d", label: "L", staticPublicKey: key)
        #expect(forgotten.kind == .headless)
        #expect(!forgotten.preselectsMember)
        #expect(MacPairRequest(
            requestID: UUID(), deviceID: "d", label: "L", staticPublicKey: key, kind: .mac
        ).preselectsMember)
        #expect(MacPairRequest(
            requestID: UUID(), deviceID: "d", label: "L", staticPublicKey: key, kind: .iphone
        ).preselectsMember)
        #expect(!MacPairRequest(
            requestID: UUID(), deviceID: "d", label: "L", staticPublicKey: key, kind: .mac,
            requestedGrants: [.meshView]
        ).preselectsMember)
    }

    /// If the node's `inboundPairingClosed` is lost, the submitting state is bounded: it returns
    /// to closed (logged, the request retired), and the next request reaches the sheet instead of
    /// being dropped by the fold's `.closed` guard. The loss is real here: the answered request is
    /// one the node never issued, so the node ignores the answer and never closes it.
    @Test func aLostCloseEventReturnsTheSheetToClosed() async throws {
        let harness = try await makeHarness()
        let store = harness.fixture.store
        store.macPairSubmittingTimeout = .milliseconds(100)
        let lost = MacPairRequest(
            requestID: UUID(), deviceID: "lost-mac", label: "Lost",
            staticPublicKey: Data(repeating: 0x33, count: 32), kind: .mac)
        store.macPairApprovalState = .awaiting(lost)
        store.pendingMacPairRequest = lost

        store.answerPendingPairing(requestID: lost.requestID, decision: .member)
        #expect(store.macPairApprovalState == .submitting(lost, approved: true))
        await waitClosed(harness)
        #expect(store.retiredMacPairRequestIDs.contains(lost.requestID))
        #expect(store.meshDiagnostics.events.contains {
            $0.message.hasPrefix("pairing: answer for lost-mac never closed by the node")
        })

        // The next request is not dropped.
        let (task, request) = try await ask(harness, deviceID: "next-phone", kind: .iphone)
        #expect(request.kind == .iphone)
        store.answerPendingPairing(requestID: request.requestID, decision: .decline)
        #expect(await task.value == .declined)
        await waitClosed(harness)
        await tearDown(harness)
    }

    /// A phone's "Add a device" (`requestPairingCode` → `mintPairingCode`) opens a pairing window
    /// with no QR sheet on this Mac; the new device's request is still published as
    /// `pendingMacPairRequest`, which is what the app-wide sheet presents (owner decision u).
    @Test func aPhoneMintedCodePublishesThePendingRequest() async throws {
        let runtime = AppHydrangeaNodeRuntime(lanSucceeds: true)
        runtime.installOverride()
        let fixture = try await AppStoreHydrangeaFixture()
        await fixture.store.startSyncServer(additionalListeners: [AppLifecycleListener()])
        let code = await fixture.store.mintPairingCode()
        #expect(code != nil)
        let harness = Harness(
            runtime: runtime, fixture: fixture, bridge: try #require(runtime.serverBridge()))

        let (task, request) = try await ask(harness, deviceID: "added-phone", kind: .iphone)
        #expect(request.kind == .iphone)
        #expect(request.preselectsMember)
        fixture.store.answerPendingPairing(requestID: request.requestID, decision: .member)
        #expect(await task.value == .member)
        await waitClosed(harness)
        await tearDown(harness)
    }
}
