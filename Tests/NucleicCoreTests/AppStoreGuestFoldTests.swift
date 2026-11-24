import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy wave T3 (docs plan §7.1.4, part T-D): what the app does with the node's events once a
/// device can be a guest. Every case drives the store's own fold (`foldHydrangeaNode`), never a
/// hand-built `PairedDevice` or `MacPairRequest`: build 1040 shipped a dropped field because tests
/// built the intermediate value by hand and skipped the conversion that lost it.
@MainActor
@Suite(
    "AppStore guest fold", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreGuestFoldTests {
    private static let at = Date(timeIntervalSince1970: 1_800_000_000)

    private static func grant(
        for deviceID: String, revision: UInt64 = 3, grants: [DeviceGrant] = [.meshView],
        projects: [String] = ["project.abc123"]
    ) -> GuestGrant {
        GuestGrant(
            deviceID: deviceID, grants: grants, projects: projects, revision: revision,
            grantedBy: "mac-granter", grantedAtMilliseconds: 1_800_000_000_000)
    }

    private static func pin(
        _ deviceID: String, kind: PeerKind, trust: DeviceTrust? = nil, grant: GuestGrant? = nil
    ) -> HydrangeaPairedDevice {
        HydrangeaPairedDevice(
            deviceID: deviceID, label: "\(deviceID) label",
            staticPublicKey: Data(repeating: 0x2a, count: 32), scope: .control,
            pairedAt: at, kind: kind, capabilities: .hostAndAgents, wireObservation: nil,
            trust: trust, grant: grant)
    }

    private static func request(
        _ id: UUID = UUID(), deviceID: String, kind: PeerKind, grants: [DeviceGrant] = []
    ) -> HydrangeaInboundPairingRequest {
        HydrangeaInboundPairingRequest(
            requestID: id, deviceID: deviceID, label: "\(deviceID) label",
            staticPublicKey: Data(repeating: 0x2a, count: 32), requestedAt: at,
            deadline: at.addingTimeInterval(120), kind: kind, requestedGrants: grants)
    }

    /// Every broadcast the store publishes while `body` runs. The loopback stream has no end, so a
    /// sentinel broadcast marks where `body`'s output stops.
    private func broadcasts(
        of store: AppStore, during body: () async -> Void
    ) async -> [HostBroadcast] {
        let stream = await (store as any SyncHostBridge).broadcasts()
        var iterator = stream.makeAsyncIterator()
        await body()
        _ = store.broadcast(.macPairResolved(deviceID: "sentinel", approved: false))
        var seen: [HostBroadcast] = []
        while let next = await iterator.next() {
            if case .macPairResolved(let id, _) = next, id == "sentinel" { break }
            seen.append(next)
        }
        return seen
    }

    private static func fields(of value: Any) -> [String: String] {
        Dictionary(
            uniqueKeysWithValues: Mirror(reflecting: value).children.compactMap { child in
                child.label.map { ($0, String(reflecting: child.value)) }
            })
    }

    // MARK: - F1: the conversion keeps trust and grant

    /// A node snapshot folded by the store's real fold: the published `pairedDevices` entry carries
    /// the guest's trust, its signed grant and the grant's revision.
    @Test func aGuestPinSurvivesTheFoldWithItsGrant() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let grant = Self.grant(for: "guest-mac")

        await fixture.store.foldHydrangeaNode(event: .pairedDevicesChanged([
            Self.pin("member-mac", kind: .mac),
            Self.pin("guest-mac", kind: .mac, trust: .guest, grant: grant),
            Self.pin("guest-awaiting", kind: .headless, trust: .guest),
        ]))

        let guest = try #require(
            fixture.store.pairedDevices.first { $0.deviceID == "guest-mac" })
        #expect(guest.isGuest)
        #expect(guest.trust == .guest)
        #expect(guest.grant == grant)
        #expect(guest.grant?.revision == 3)
        #expect(guest.kind == .mac)

        let awaiting = try #require(
            fixture.store.pairedDevices.first { $0.deviceID == "guest-awaiting" })
        #expect(awaiting.isGuest)
        #expect(awaiting.grant == nil)

        let member = try #require(
            fixture.store.pairedDevices.first { $0.deviceID == "member-mac" })
        #expect(!member.isGuest)
        #expect(member.trust == nil)
        #expect(member.grant == nil)

        #expect(Set(fixture.store.guestPins.map(\.deviceID)) == ["guest-mac", "guest-awaiting"])
    }

    /// Every stored property of the node's paired device is set to a value that differs from a
    /// bare device's, and each must reach the app's `PairedDevice` under the same name with the
    /// same value. A field added to `HydrangeaPairedDevice` and left out of the conversion fails
    /// here, instead of reading as its default (a member, for `trust`) everywhere in the app.
    @Test func everyPairedDeviceFieldSurvivesTheConversion() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }

        let observation = PeerWireObservation(
            canOpenSealedV2At: Self.at,
            lastAdvertisedCanOpenSealedV2: true,
            canRestoreHydrangeaRetainedRootsV1At: Self.at,
            lastAdvertisedCanRestoreHydrangeaRetainedRootsV1: true,
            maxDecodableWireDialect: 2,
            negotiatedWireDialect: 1,
            channel: .canary,
            observedAt: Self.at)
        let full = HydrangeaPairedDevice(
            deviceID: "mac-atlas", label: "atlas",
            staticPublicKey: Data(repeating: 0x2a, count: 32), scope: .control,
            pushToken: "token", pairedAt: Self.at.addingTimeInterval(-86_400),
            lastSeenAt: Self.at, kind: .mac, capabilities: .hostAndAgents,
            addresses: PeerAddresses(tailnet: "100.64.0.2"),
            relayMembershipToken: "membership", relayURL: "https://relay.example",
            wireObservation: observation, trust: .guest,
            grant: Self.grant(for: "mac-atlas"))
        let bare = HydrangeaPairedDevice(
            // 16 bytes, not 32: `fields(of:)` describes `Data` by its length ("32 bytes"), so a
            // same-length key would read as unchanged.
            deviceID: "bare", label: "bare", staticPublicKey: Data(repeating: 0, count: 16),
            scope: .view, pairedAt: Date(timeIntervalSince1970: 0), kind: .iphone,
            capabilities: .none, wireObservation: nil)

        await fixture.store.foldHydrangeaNode(event: .pairedDevicesChanged([full]))
        let folded = try #require(fixture.store.pairedDevices.first)

        let fullFields = Self.fields(of: full)
        let bareFields = Self.fields(of: bare)
        let foldedFields = Self.fields(of: folded)
        #expect(fullFields.count == bareFields.count)
        #expect(fullFields["trust"] != nil && fullFields["grant"] != nil)
        for (name, value) in fullFields {
            #expect(value != bareFields[name], "set \(name) to a non-default value in this test")
            #expect(
                foldedFields[name] == value,
                "the app's PairedDevice must carry HydrangeaPairedDevice.\(name)")
        }
    }

    // MARK: - The inbound pairing arm

    @Test func aHeadlessJoinerReachesTheSheetWithItsKindAndGrantsButNotThePhones() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(id, deviceID: "daemon-1", kind: .headless, grants: [.meshView])))
        }

        let pending = try #require(fixture.store.pendingMacPairRequest)
        #expect(pending.requestID == id)
        #expect(pending.deviceID == "daemon-1")
        #expect(pending.kind == .headless)
        #expect(pending.requestedGrants == [.meshView])
        #expect(fixture.store.macPairApprovalState == .awaiting(pending))
        #expect(!seen.contains { if case .macPairRequested = $0 { true } else { false } })
    }

    /// Owner decision u (T3-7): an `iphone` joiner is asked about on a Mac, never on the phones.
    @Test func anIPhoneJoinerReachesTheMacSheetAndNotThePhones() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(id, deviceID: "new-phone", kind: .iphone)))
        }

        let pending = try #require(fixture.store.pendingMacPairRequest)
        #expect(pending.requestID == id)
        #expect(pending.kind == .iphone)
        #expect(pending.requestedGrants.isEmpty)
        #expect(!seen.contains { if case .macPairRequested = $0 { true } else { false } })
    }

    @Test func aMacJoinerWithNoGrantsIsStillBroadcastToThePhones() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(id, deviceID: "new-mac", kind: .mac)))
        }

        let pending = try #require(fixture.store.pendingMacPairRequest)
        #expect(pending.kind == .mac)
        #expect(pending.requestedGrants.isEmpty)
        let announced = seen.compactMap { event -> WireMacPairRequest? in
            if case .macPairRequested(let request) = event { request } else { nil }
        }
        #expect(announced.count == 1)
        #expect(announced.first?.requestID == id)
        #expect(announced.first?.deviceID == "new-mac")
    }

    /// A Mac that asks for rights is a guest-capable ask: the Mac's sheet, not the phones.
    @Test func aMacJoinerAskingForGrantsIsNotBroadcastToThePhones() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(deviceID: "new-mac", kind: .mac, grants: [.meshDispatch])))
        }

        let pending = try #require(fixture.store.pendingMacPairRequest)
        #expect(pending.requestedGrants == [.meshDispatch])
        #expect(!seen.contains { if case .macPairRequested = $0 { true } else { false } })
    }

    // MARK: - The close is announced only for a request that was announced

    private static func resolutions(in seen: [HostBroadcast]) -> [(deviceID: String, approved: Bool)] {
        seen.compactMap { event in
            if case .macPairResolved(let id, let approved) = event { (id, approved) } else { nil }
        }
    }

    @Test func aMacJoinerWithNoGrantsIsAnnouncedAndItsCloseIsAnnounced() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(id, deviceID: "new-mac", kind: .mac)))
            await fixture.store.foldHydrangeaNode(event: .inboundPairingClosed(
                requestID: id, reason: .approved))
        }

        #expect(seen.contains { if case .macPairRequested = $0 { true } else { false } })
        let resolved = Self.resolutions(in: seen)
        #expect(resolved.count == 1)
        #expect(resolved.first?.deviceID == "new-mac")
        #expect(resolved.first?.approved == true)
        #expect(fixture.store.pendingMacPairRequest == nil)
        #expect(fixture.store.macPairApprovalState == .closed)
    }

    @Test func aHeadlessJoinerWithGrantsCloseIsNotAnnouncedButTheSheetCloses() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(id, deviceID: "daemon-1", kind: .headless, grants: [.meshView])))
            await fixture.store.foldHydrangeaNode(event: .inboundPairingClosed(
                requestID: id, reason: .approved))
        }

        #expect(!seen.contains { if case .macPairRequested = $0 { true } else { false } })
        #expect(Self.resolutions(in: seen).isEmpty)
        #expect(fixture.store.pendingMacPairRequest == nil)
        #expect(fixture.store.macPairApprovalState == .closed)
    }

    @Test func anIPhoneJoinersCloseIsNotAnnounced() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let id = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(id, deviceID: "new-phone", kind: .iphone)))
            await fixture.store.foldHydrangeaNode(event: .inboundPairingClosed(
                requestID: id, reason: .declined))
        }

        #expect(!seen.contains { if case .macPairRequested = $0 { true } else { false } })
        #expect(Self.resolutions(in: seen).isEmpty)
        #expect(fixture.store.macPairApprovalState == .closed)
    }

    /// The close of a request the sheet never held (an unannounced one the node closed, say) leaves
    /// the announced request that is showing untouched, and that request's own close is announced.
    @Test func theCloseOfAnUnannouncedRequestLeavesAnAnnouncedOneAlone() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let announcedID = UUID()
        let strangerID = UUID()

        let seen = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(announcedID, deviceID: "new-mac", kind: .mac)))
            await fixture.store.foldHydrangeaNode(event: .inboundPairingRequested(
                Self.request(strangerID, deviceID: "daemon-1", kind: .headless, grants: [.meshView])))
            await fixture.store.foldHydrangeaNode(event: .inboundPairingClosed(
                requestID: strangerID, reason: .timedOut))
        }

        #expect(Self.resolutions(in: seen).isEmpty)
        #expect(fixture.store.pendingMacPairRequest?.requestID == announcedID)

        let afterClose = await broadcasts(of: fixture.store) {
            await fixture.store.foldHydrangeaNode(event: .inboundPairingClosed(
                requestID: announcedID, reason: .declined))
        }
        let resolved = Self.resolutions(in: afterClose)
        #expect(resolved.count == 1)
        #expect(resolved.first?.deviceID == "new-mac")
        #expect(resolved.first?.approved == false)
    }

    // MARK: - Sites that read the pin through the fold

    /// Guests, each declaring a kind a site would otherwise accept, are folded in by the real fold;
    /// every list the app builds from `pairedDevices` then leaves them out.
    @Test func guestsAreLeftOutOfTheListsBuiltFromThePins() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store

        await store.foldHydrangeaNode(event: .pairedDevicesChanged([
            Self.pin("member-mac", kind: .mac),
            Self.pin("guest-mac", kind: .mac, trust: .guest, grant: Self.grant(for: "guest-mac")),
            Self.pin("guest-cloud", kind: .cloud, trust: .guest),
        ]))

        // The sidebar's Mac rows.
        #expect(AppStore.pairedMacs(from: store.pairedDevices, excluding: "self-host")
            .map(\.id) == ["member-mac"])

        // Managed Git rows: members and runners only, and no guest whatever its kind.
        #expect(store.managedGitPeerStatuses().map(\.deviceID) == ["member-mac"])

        // The app's live views: members only; a guest and a device with no pin are refused. No
        // server runs here, so the projection is the only copy of the pins.
        let ns = "com.nucleic.view.shell"
        #expect(await store.liveViewPeerMayOpenViews(deviceID: "member-mac", namespace: ns))
        #expect(await !store.liveViewPeerMayOpenViews(deviceID: "guest-mac", namespace: ns))
        #expect(await !store.liveViewPeerMayOpenViews(deviceID: "guest-cloud", namespace: ns))
        #expect(await !store.liveViewPeerMayOpenViews(deviceID: "unknown-device", namespace: ns))
        // A device with no pin is logged as unknown, never as a guest.
        #expect(store.meshDiagnostics.events.contains {
            $0.message == "mesh: unknown sender unknown- refused view \(ns): no pin for the sender"
        })
        #expect(!store.meshDiagnostics.events.contains {
            $0.message.hasPrefix("mesh: guest unknown-")
        })

        #expect(store.pairedGuestDeviceIDs == ["guest-mac", "guest-cloud"])
    }

    /// The standby picker lists a guest never, and a pin that names one falls to the "absent" row
    /// (so it can be cleared) instead of reading as a Mac. Driven through `standbyPickerModel()`,
    /// so the row builder that sets `isGuest` from the folded pins is on the path: a guest that is
    /// a connected peer, and a guest named only by a presence card, both declaring a kind that
    /// could stand by.
    @Test func theStandbyPickerLeavesGuestsOut() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        defer { store.setHydrangeaStandbyDevice(nil) }

        await store.foldHydrangeaNode(event: .pairedDevicesChanged([
            Self.pin("member-mac", kind: .mac),
            Self.pin("guest-mac", kind: .mac, trust: .guest, grant: Self.grant(for: "guest-mac")),
            Self.pin("guest-cloud", kind: .cloud, trust: .guest),
        ]))
        store.setMeshPeersForTesting([
            PeerClient.PeerPresence(
                deviceID: "member-mac", label: "Member", kind: .mac, connected: true,
                transport: .lan),
            PeerClient.PeerPresence(
                deviceID: "guest-mac", label: "Guest", kind: .mac, connected: true,
                transport: .lan),
        ])
        store.runnerPresenceByHost["guest-cloud"] = RunnerPresence(
            hostName: "Guest runner", kind: .cloud, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 4, backends: [], projects: [],
            canCreateProjects: true, updatedAt: Self.at, alwaysOn: true)

        let model = await store.standbyPickerModel()
        #expect(model.rows.map(\.deviceID).contains("member-mac"))
        #expect(!model.rows.contains { $0.deviceID == "guest-mac" })
        #expect(!model.rows.contains { $0.deviceID == "guest-cloud" })

        store.setHydrangeaStandbyDevice("guest-mac")
        let pinned = await store.standbyPickerModel()
        #expect(pinned.rows.filter { $0.deviceID == "guest-mac" }.allSatisfy { $0.absent })
        #expect(!pinned.rows.contains { $0.deviceID == "guest-mac" && $0.qualifies })
    }

    /// A pinned guest that declares `cloud` is never a per-dispatch key recipient, though the same
    /// device pinned as a member (with a learned sealing key) is.
    @Test func aGuestRunnerIsNotAProjectKeyRecipient() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let store = fixture.store
        store.syncHostID = "self-sentinel"

        let projectUUID = UUID(uuidString: "6C3F3B2A-0000-4000-8000-00000000A1B2")!
        func head(_ stream: HydrangeaStreamKind) -> HydrangeaPinnedHead {
            HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: stream, writerDeviceID: "self-sentinel",
                manifestID: "manifest-\(stream.rawValue)", ownerGeneration: 1, snapshotSeq: 7,
                keyGeneration: 1)
        }
        let materializationPin = HydrangeaMaterializationPin(
            sourceDeviceID: "self-sentinel", projectUUID: projectUUID,
            history: head(.history), rootCheckout: head(.worktreeSnapshot),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "tip-sentinel")],
            headBranch: "main", headTipSHA: "tip-sentinel")

        await store.foldHydrangeaNode(event: .pairedDevicesChanged([
            Self.pin("runner-1", kind: .cloud)
        ]))
        store.runnerPresenceByHost["runner-1"] = RunnerPresence(
            hostName: "Runner", kind: .cloud, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 4, backends: [], projects: [],
            canCreateProjects: true, updatedAt: Self.at, canMaterializeProjects: true,
            decryptableProjectKeyGenerations: [])
        await store.receiveCredentialManifest(
            CredentialManifest(sealingPublicKey: Data(repeating: 9, count: 32)),
            from: "runner-1")
        #expect(store.projectKeySharingHostIDs(for: materializationPin, consented: true)
            == ["runner-1"])

        // The same device and key, now pinned as a guest by the node's fold.
        await store.foldHydrangeaNode(event: .pairedDevicesChanged([
            Self.pin("runner-1", kind: .cloud, trust: .guest, grant: Self.grant(for: "runner-1"))
        ]))
        #expect(store.projectKeySharingHostIDs(for: materializationPin, consented: true).isEmpty)
    }
}
