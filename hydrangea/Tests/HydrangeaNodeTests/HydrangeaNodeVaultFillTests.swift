import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaVault
import HydrangeaVaultExecutorConformance

@testable import HydrangeaMesh
@testable import HydrangeaNode

/// Credential vault plan §6.2.5 P6, §6.2.7: the node's half of the fill broker, on both platforms. A started node with
/// the vault on (the routing suite's `VaultNodeEndpoint`, an idle listener) serves the fill view through the production
/// path a connection uses: a `LiveViewMux` whose opener is the node's real `HydrangeaServerBridgeAdapter`, exactly as
/// `ConnectionHandler` wires it. The executor is the fake of the conformance target, registered through
/// `registerVaultExecutor`, so a record is signed by the node's identity and a fill goes through the registry.
///
/// Secrets never appear: every test that touches a secret uses the sentinels below, and no test prints, logs or names a
/// secret. A failed check names a count or a line, never a value.
@Suite("Vault fill: the node's registry, bit and fill view", .serialized)
struct HydrangeaNodeVaultFillTests {
    // MARK: The bit

    @Test("The executor bit follows the vault: on with the vault, off without it, off on a build without the view")
    func bitFollowsTheVault() async throws {
        let on = try await VaultFillFixture.start()
        #expect(await on.node.advertisesCanHostVaultExecutors)
        // Advertised with no executor registered: the bit is a fact about the build, not about a registration.
        let server = try #require(await on.node.currentCommittedServer())
        #expect(await server.bridge.capabilities.canHostVaultExecutors)
        #expect(await server.bridge.capabilities.canHoldVaultEntries)
        await on.finish()

        let off = try await VaultFillFixture.start(vaultOn: false)
        #expect(await !off.node.advertisesCanHostVaultExecutors)
        let offServer = try #require(await off.node.currentCommittedServer())
        #expect(await !offServer.bridge.capabilities.canHostVaultExecutors)
        await off.finish()

        let noView = try await VaultFillFixture.start(servesView: false)
        #expect(await noView.node.advertisesCanHoldVaultEntries)
        #expect(await !noView.node.advertisesCanHostVaultExecutors)
        let noViewServer = try #require(await noView.node.currentCommittedServer())
        #expect(await !noViewServer.bridge.capabilities.canHostVaultExecutors)
        await noView.finish()
    }

    @Test("The bit is carried by both capability helpers the adapter's getter uses, and absent by default")
    func bitIsCarriedByBothBranches() {
        let base = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [])
        // The getter's first branch.
        #expect(base.replacingTransferEnabled(true, canHoldVaultEntries: true, canHostVaultExecutors: true)
            .canHostVaultExecutors)
        #expect(!base.replacingTransferEnabled(true, canHoldVaultEntries: true).canHostVaultExecutors)
        // The second branch.
        #expect(base.replacingNodeCapabilities(
            directPathEnabled: false, transferEnabled: true, canHoldVaultEntries: true,
            canHostVaultExecutors: true).canHostVaultExecutors)
        #expect(!base.replacingNodeCapabilities(
            directPathEnabled: false, transferEnabled: true, canHoldVaultEntries: true).canHostVaultExecutors)
        // Nothing before this build changes: the other vault bit is carried exactly as it was.
        #expect(base.replacingTransferEnabled(true, canHoldVaultEntries: true).canHoldVaultEntries)
    }

    // MARK: Admission (table V)

    @Test("Admission, row by row: member with the bit is served; guest, below control, unknown and no bit are refused")
    func admissionRows() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()

        #expect(await fixture.node.vaultFillAdmission(of: fixture.peer(pins.memberControl)) == nil)
        // V1: a guest, even at control scope.
        #expect(await fixture.node.vaultFillAdmission(of: fixture.peer(pins.guestControl)) == .forbidden)
        // V2: a member below control.
        #expect(await fixture.node.vaultFillAdmission(of: fixture.peer(pins.memberApprove)) == .forbidden)
        // A device with no pin here.
        let stranger = SyncAppMessagePeer(deviceID: "stranger-0000-fill", deviceName: "x", grantedScope: .control)
        #expect(await fixture.node.vaultFillAdmission(of: stranger) == .forbidden)
        // A member whose connection did not advertise canHoldVaultEntries.
        await fixture.node.setVaultFillOpenerHoldsEntriesForTesting { _ in false }
        #expect(await fixture.node.vaultFillAdmission(of: fixture.peer(pins.memberControl)) == .forbidden)
        await fixture.node.setVaultFillOpenerHoldsEntriesForTesting { _ in true }
        // The connection's granted scope counts as well as the pin's.
        let lowered = SyncAppMessagePeer(
            deviceID: pins.memberControl.deviceID, deviceName: "x", grantedScope: .approve)
        #expect(await fixture.node.vaultFillAdmission(of: lowered) == .forbidden)
        await fixture.finish()

        // V4: a node that does not host executors answers `.unsupported` to an admitted member, and still `.forbidden` to
        // everyone else, so a refused caller cannot tell whether it hosts any.
        for options in [(vaultOn: false, servesView: true), (vaultOn: true, servesView: false)] {
            let plain = try await VaultFillFixture.start(vaultOn: options.vaultOn, servesView: options.servesView)
            let plainPins = try await plain.pins()
            #expect(await plain.node.vaultFillAdmission(of: plain.peer(plainPins.memberControl)) == .unsupported)
            #expect(await plain.node.vaultFillAdmission(of: plain.peer(plainPins.guestControl)) == .forbidden)
            #expect(await plain.node.vaultFillAdmission(of: plain.peer(plainPins.memberApprove)) == .forbidden)
            await plain.finish()
        }
    }

    @Test("Through the production routing: served to a member at control; forbidden to a guest and below control; each logged")
    func admissionThroughTheRouter() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let adapter = try await fixture.adapter()
        let member8 = String(pins.memberControl.deviceID.prefix(8))

        let member = VaultFillMuxSession(adapter: adapter, pin: pins.memberControl)
        member.open()
        #expect(await fixture.eventuallyLogs("vault fill view: opened by \(member8)"))
        #expect(await member.closeReason() == nil)
        member.shutdown()

        let guest = VaultFillMuxSession(adapter: adapter, pin: pins.guestControl)
        guest.open()
        #expect(await guest.eventuallyClosed() == .forbidden)
        #expect(await fixture.eventuallyLogs(
            "mesh: guest \(pins.guestControl.deviceID.prefix(8)) refused view \(VaultFillChannel.namespace): "
                + "no live view is served to guests on this build"))
        guest.shutdown()

        let below = VaultFillMuxSession(adapter: adapter, pin: pins.memberApprove)
        below.open()
        #expect(await below.eventuallyClosed() == .forbidden)
        below.shutdown()

        // A member whose connection did not advertise the vault bit: refused by the view's own rule, with its line.
        await fixture.node.setVaultFillOpenerHoldsEntriesForTesting { _ in false }
        let noBit = VaultFillMuxSession(adapter: adapter, pin: pins.memberControl)
        noBit.open()
        #expect(await noBit.eventuallyClosed() == .forbidden)
        #expect(await fixture.eventuallyLogs("vault fill view: refused \(member8) reason forbidden"))
        noBit.shutdown()

        // None of the refused three was ever served.
        let served = await fixture.endpoint.log().filter { $0.hasPrefix("vault fill view: opened by") }
        #expect(served.count == 1)
        await fixture.finish()

        // A node that does not host executors: `.unsupported`, with its line.
        let plain = try await VaultFillFixture.start(servesView: false)
        let plainPins = try await plain.pins()
        let unsupported = VaultFillMuxSession(adapter: try await plain.adapter(), pin: plainPins.memberControl)
        unsupported.open()
        #expect(await unsupported.eventuallyClosed() == .unsupported)
        #expect(await plain.eventuallyLogs(
            "vault fill view: refused \(plainPins.memberControl.deviceID.prefix(8)) reason unsupported"))
        unsupported.shutdown()
        await plain.finish()
    }

    @Test("A pin that becomes a guest while its view is open is refused on its next message and the view is closed")
    func admissionIsRepeatedPerMessage() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let session = VaultFillMuxSession(adapter: try await fixture.adapter(), pin: pins.memberControl)
        session.open()
        let first = try session.send(.listExecutors(workspaceID: nil))
        #expect(await session.eventuallyAnswer(first) == .executors([]))

        // The same device is re-pinned as a guest.
        let server = try #require(await fixture.node.currentCommittedServer())
        await server.store.upsert(VaultFillFixture.guestPin(id: pins.memberControl.deviceID, scope: .control))
        _ = try session.send(.listExecutors(workspaceID: nil))
        #expect(await session.eventuallyClosed() == .forbidden)
        #expect(await fixture.eventuallyLogs(
            "vault fill view: refused \(pins.memberControl.deviceID.prefix(8)) reason forbidden"))
        session.shutdown()
        await fixture.finish()
    }

    /// The fill view makes a node advertise `canServeLiveViews` even with no live-view delegate and no leases (a daemon
    /// that hosts executors). Every other view kind must be refused as it is on a node that serves live views without a
    /// delegate: through `openSDKLiveView` for `org.hydrangea.*` (each producer's own refusal, `.unsupported` without its
    /// environment, `.error` for the retained-roots view without params) and, for any other namespace, through
    /// `HydrangeaServerBridgeAdapter.openLiveView` to the host bridge, whose default (and the delegate bridge's, with no
    /// `HydrangeaLiveViewDelegate`) throws `.unsupported`. A guest is refused first by `GuestServingPolicy.admitsLiveView`.
    @Test("A node that serves live views only for the fill view refuses every other view kind exactly as before")
    func otherViewKindsStayRefused() async throws {
        let namespaces = [
            WorkspaceLeaseChannel.namespace, HydrangeaRetentionRootsChannel.namespace,
            SharedProjectSettingsChannel.namespace, SharedPreferencesChannel.namespace,
            "org.hydrangea.not-a-view", "com.example.app.view",
        ]
        let expectedForMember: [LiveViewCloseReason?] =
            [.unsupported, .error, .unsupported, .unsupported, .unsupported, .unsupported]
        for vaultOn in [true, false] {
            let fixture = try await VaultFillFixture.start(vaultOn: vaultOn)
            let adapter = try await fixture.adapter()
            // With the vault on this node serves live views for the fill view alone; with it off, it serves none.
            #expect(await adapter.capabilities.canServeLiveViews == vaultOn)
            let pins = try await fixture.pins()
            for (pin, expected) in [
                (pins.memberControl, expectedForMember),
                (pins.guestControl, [LiveViewCloseReason?](repeating: .forbidden, count: namespaces.count)),
            ] {
                var reasons: [LiveViewCloseReason?] = []
                for namespace in namespaces {
                    let session = VaultFillMuxSession(adapter: adapter, pin: pin)
                    session.open(namespace: namespace)
                    reasons.append(await session.eventuallyClosed())
                    session.shutdown()
                }
                #expect(reasons == expected, "vault \(vaultOn ? "on" : "off")")
            }
            // Nothing was served to anybody.
            let served = await fixture.endpoint.log().filter { $0.hasPrefix("vault fill view: opened by") }
            #expect(served.isEmpty)
            await fixture.finish()
        }
    }

    // MARK: Malformed and oversized messages

    @Test("A malformed, oversized, empty or unknown message is answered with a refusal; the view stays open")
    func malformedMessages() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let session = VaultFillMuxSession(adapter: try await fixture.adapter(), pin: pins.memberControl)
        session.open()

        // No bytes at all, and bytes that are not a message: refused without a nonce, nothing guessed.
        let empty = session.sendRaw(nil)
        #expect(await session.eventuallyAnswer(empty) == .refused(nonce: nil, reason: "malformed"))
        let garbage = session.sendRaw(Data([0xFF, 0x00, 0x01, 0x02]))
        #expect(await session.eventuallyAnswer(garbage) == .refused(nonce: nil, reason: "unsupported"))
        // Over the message cap (the mux itself allows far more).
        let oversized = session.sendRaw(Data(repeating: 0, count: VaultFillChannel.maximumMessageBytes + 1))
        #expect(await session.eventuallyAnswer(oversized) == .refused(nonce: nil, reason: "malformed"))
        // A message of a size well under the cap that is still not a message.
        let zeros = session.sendRaw(Data(repeating: 0, count: 1_024))
        #expect(await session.eventuallyAnswer(zeros) == .refused(nonce: nil, reason: "unsupported"))

        // The view is still open and still serves a good message.
        #expect(await session.closeReason() == nil)
        let good = try session.send(.listExecutors(workspaceID: nil))
        #expect(await session.eventuallyAnswer(good) == .executors([]))
        session.shutdown()
        await fixture.finish()
    }

    // MARK: listExecutors

    @Test("listExecutors answers an empty list with no executor, the signed record with one, and none for another workspace")
    func listExecutors() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let session = VaultFillMuxSession(adapter: try await fixture.adapter(), pin: pins.memberControl)
        session.open()

        // None registered: the view answers an empty list (the bit is advertised all the same).
        let none = try session.send(.listExecutors(workspaceID: nil))
        #expect(await session.eventuallyAnswer(none) == .executors([]))

        let fake = VaultFakeExecutor(hostDeviceID: fixture.selfID, workspaceID: VaultFillFixture.workspace)
        let record = try await fixture.node.registerVaultExecutor(fake)
        #expect(record.hostDeviceID == fixture.selfID)
        #expect(record.executorClass == VaultExecutorRegistry.fakeClass)
        // Signed by this node's identity (X1).
        #expect(record.verify(hostSigningPublicKey: fixture.endpoint.identity.signingPublicKey))

        let some = try session.send(.listExecutors(workspaceID: nil))
        #expect(await session.eventuallyAnswer(some) == .executors([record]))
        let bound = try session.send(.listExecutors(workspaceID: VaultFillFixture.workspace))
        #expect(await session.eventuallyAnswer(bound) == .executors([record]))
        let other = try session.send(.listExecutors(workspaceID: "workspace-elsewhere"))
        #expect(await session.eventuallyAnswer(other) == .executors([]))

        // Unregistering removes it from the list again.
        await fixture.node.unregisterVaultExecutor(record.executorID)
        let gone = try session.send(.listExecutors(workspaceID: nil))
        #expect(await session.eventuallyAnswer(gone) == .executors([]))
        #expect(await fixture.eventuallyLogs(
            "vault: executor \(record.executorID.prefix(8)) registered class hydrangea.fake tier B"))
        #expect(await fixture.eventuallyLogs("vault: executor \(record.executorID.prefix(8)) unregistered"))
        session.shutdown()
        await fixture.finish()
    }

    @Test("Registering needs a vault: a node with the vault off refuses it")
    func registeringNeedsTheVault() async throws {
        let fixture = try await VaultFillFixture.start(vaultOn: false)
        let fake = VaultFakeExecutor(hostDeviceID: fixture.selfID, workspaceID: VaultFillFixture.workspace)
        await #expect(throws: HydrangeaVaultFillError.vaultOff) {
            _ = try await fixture.node.registerVaultExecutor(fake)
        }
        await #expect(throws: HydrangeaVaultFillError.vaultOff) {
            _ = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        }
        #expect(await fixture.node.vaultBroker() == nil)
        await fixture.finish()
    }

    // MARK: A fill through the registry

    @Test("A fill is routed to a local executor through the registry and refused for a workspace outside the session")
    func fillRoutedToALocalExecutor() async throws {
        let fixture = try await VaultFillFixture.start()
        let selfID = fixture.selfID
        let fake = VaultFakeExecutor(hostDeviceID: selfID, workspaceID: VaultFillFixture.workspace)
        let record = try await fixture.node.registerVaultExecutor(fake)
        let resolved = VaultFillCounter()
        await fixture.node.setVaultFillHostResolver { _ in
            resolved.increment()
            return selfID
        }
        let broker = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        // One broker per committed identity: the accessor returns it, and a second build is refused (N1).
        #expect(await fixture.node.vaultBroker() === broker)
        await #expect(throws: HydrangeaVaultFillError.brokerExists) {
            _ = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        }
        #expect(await fixture.node.vaultBroker() === broker)

        let entry = try await fixture.author(grantHost: selfID)
        let session = fixture.session(workspaces: [VaultFillFixture.workspace])
        let handle = try #require(await broker.list(origin: nil, in: session).first?.handle)

        // A target in a workspace outside the session: refused first, a misfill, and nothing was asked of the resolver
        // or the executor.
        let before = resolved.count
        let outside = await broker.fill(
            handle: handle, target: VaultFillTarget(workspaceID: "workspace-not-mine", ref: nil),
            fields: [.password], submit: false, in: session)
        guard case .refused(let refusal, _) = outside else {
            Issue.record("a fill outside the session was not refused")
            return
        }
        #expect(refusal == .workspaceNotAllowed)
        #expect(resolved.count == before)
        #expect(await fake.fieldsSetCount() == 0)

        // The session's own workspace: filled, through the registry, into the executor's page.
        let target = VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil)
        let filled = await broker.fill(
            handle: handle, target: target, fields: [.password], submit: false, in: session)
        guard case .filled(let fields, _) = filled else {
            Issue.record("a fill in the session's workspace was not filled")
            return
        }
        #expect(fields == [.password])
        #expect(await fake.holds(VaultFillSentinel.password, in: .password))
        #expect(await fake.fieldsSetCount() == 1)
        #expect(resolved.count > before)

        // The golden lines of the broker and the registry, with their 8-character prefixes.
        let id8 = String(entry.id.uuidString.lowercased().prefix(8))
        let sess8 = String(session.sessionID.prefix(8))
        let exec8 = String(record.executorID.prefix(8))
        let log = await fixture.endpoint.log()
        #expect(log.contains("vault: refused entry \(id8) session \(sess8) reason workspaceNotAllowed"))
        #expect(log.contains {
            $0.hasPrefix("vault: filled entry \(id8) session \(sess8) executor \(exec8) fields password")
        })

        // Nothing secret in any log line, or in what the outcome and the record print.
        #expect(VaultFillSentinel.leakCount(in: log) == 0, "a log line carried a sentinel")
        #expect(VaultFillSentinel.leakCount(in: [String(describing: filled), String(describing: outside)]) == 0)
        #expect(VaultFillSentinel.leakCount(in: [String(describing: record), String(describing: fake)]) == 0)
        var dumped = ""
        dump(record, to: &dumped)
        dump(fake, to: &dumped)
        #expect(VaultFillSentinel.leakCount(in: [dumped]) == 0)
        await fixture.finish()
    }

    @Test("A host this node is not a client of is unreachable: no view, no loopback, and nothing sealed leaves")
    func executorsOnTheOtherSideAreUnreachable() async throws {
        let fixture = try await VaultFillFixture.start()
        let stranger = "otherhost-0000-fill"
        await fixture.node.setVaultFillHostResolver { _ in stranger }
        let broker = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        let transport = try #require(await fixture.node.vaultFillTransport())

        // Nothing to list, nothing to send: the host is not one this node dialed (live views open client to host only).
        #expect(await transport.executors(on: stranger, workspaceID: nil).isEmpty)
        let attest = VaultAttestRequest(
            executorID: UUID().uuidString.lowercased(), nonce: Data(repeating: 7, count: 16),
            target: VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil))
        #expect(await transport.send(.attest(attest), to: stranger) == nil)
        #expect(await fixture.eventuallyLogs("vault fill: host \(stranger.prefix(8)) unreachable reason noBit"))

        // The broker reports it as `executorUnreachable`.
        _ = try await fixture.author(grantHost: stranger)
        let session = fixture.session(workspaces: [VaultFillFixture.workspace])
        let handle = try #require(await broker.list(origin: nil, in: session).first?.handle)
        let outcome = await broker.fill(
            handle: handle, target: VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil),
            fields: [.password], submit: false, in: session)
        guard case .refused(let refusal, _) = outcome else {
            Issue.record("a fill to an unreachable host was not refused")
            return
        }
        #expect(refusal == .executorUnreachable)
        let lines = await fixture.endpoint.log()
        #expect(VaultFillSentinel.leakCount(in: lines) == 0, "a log line carried a sentinel")
        await fixture.finish()
    }

    @Test("The workspace resolver is the host's: with none, only a local executor bound to exactly that workspace resolves")
    func hostForDoesNotWiden() async throws {
        let fixture = try await VaultFillFixture.start()
        let selfID = fixture.selfID
        // No resolver and no executor: nothing resolves.
        #expect(await fixture.node.vaultFillHost(for: VaultFillFixture.workspace) == nil)

        let bound = VaultFakeExecutor(hostDeviceID: selfID, workspaceID: VaultFillFixture.workspace)
        _ = try await fixture.node.registerVaultExecutor(bound)
        #expect(await fixture.node.vaultFillHost(for: VaultFillFixture.workspace) == selfID)
        #expect(await fixture.node.vaultFillHost(for: "workspace-elsewhere") == nil)

        // An executor bound to no workspace serves any workspace on its host, but that does not make this node the host
        // of every workspace a session names.
        let unbound = VaultFakeExecutor(hostDeviceID: selfID, workspaceID: nil)
        _ = try await fixture.node.registerVaultExecutor(unbound)
        #expect(await fixture.node.vaultFillHost(for: "workspace-elsewhere") == nil)

        // The resolver wins, and answering nil falls back to the same narrow rule.
        await fixture.node.setVaultFillHostResolver { workspace in workspace == "workspace-elsewhere" ? "device-else" : nil }
        #expect(await fixture.node.vaultFillHost(for: "workspace-elsewhere") == "device-else")
        #expect(await fixture.node.vaultFillHost(for: VaultFillFixture.workspace) == selfID)
        await fixture.finish()
    }

    // MARK: N1: the broker's ports are never kept silently

    @Test("A second build of the broker fails loudly with its own ports unused; the first broker keeps its ports")
    func secondBuildIsRefused() async throws {
        let fixture = try await VaultFillFixture.start()
        let selfID = fixture.selfID
        let fake = VaultFakeExecutor(hostDeviceID: selfID, workspaceID: VaultFillFixture.workspace)
        _ = try await fixture.node.registerVaultExecutor(fake)
        await fixture.node.setVaultFillHostResolver { _ in selfID }
        #expect(await fixture.node.vaultBroker() == nil)

        let firstPort = VaultFillPortCounter()
        let secondPort = VaultFillPortCounter()
        let broker = try await fixture.node.buildVaultBroker(
            approvals: { request in await firstPort.answer(request) }, operatorHandoff: nil)
        #expect(await fixture.node.vaultBroker() === broker)

        // The second caller is refused, with a line and an error: never handed the first caller's broker as if its
        // ports were in use.
        await #expect(throws: HydrangeaVaultFillError.brokerExists) {
            _ = try await fixture.node.buildVaultBroker(
                approvals: { request in await secondPort.answer(request) }, operatorHandoff: nil)
        }
        #expect(await fixture.eventuallyLogs("vault fill: broker refused reason exists"))
        #expect(await fixture.node.vaultBroker() === broker)

        // A per-use fill asks the first port, never the second.
        try await fixture.author(grantHost: selfID, mode: .perUse)
        let session = fixture.session(workspaces: [VaultFillFixture.workspace])
        let handle = try #require(await broker.list(origin: nil, in: session).first?.handle)
        let target = VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil)
        let outcome = await broker.fill(handle: handle, target: target, fields: [.password], submit: false, in: session)
        guard case .filled = outcome else {
            Issue.record("a per-use fill through the first broker's port was not filled")
            return
        }
        #expect(await firstPort.count == 1)
        #expect(await secondPort.count == 0)

        // Stopping the fill service drops the broker; the next build is the next caller's, with its own ports.
        await fixture.node.stopVaultFill()
        #expect(await fixture.node.vaultBroker() == nil)
        await fixture.node.startVaultFill()
        let rebuilt = try await fixture.node.buildVaultBroker(
            approvals: { request in await secondPort.answer(request) }, operatorHandoff: nil)
        #expect(rebuilt !== broker)
        #expect(await fixture.node.vaultBroker() === rebuilt)
        await fixture.finish()
    }

    @Test("Two builds at once: exactly one broker is built and the other caller is refused")
    func concurrentBuildsAreRefused() async throws {
        let fixture = try await VaultFillFixture.start()
        let node = fixture.node
        let built = await withTaskGroup(of: Bool.self) { group -> Int in
            for _ in 0..<2 {
                group.addTask { (try? await node.buildVaultBroker(approvals: nil, operatorHandoff: nil)) != nil }
            }
            var count = 0
            for await succeeded in group where succeeded { count += 1 }
            return count
        }
        #expect(built == 1)
        #expect(await fixture.node.vaultBroker() != nil)
        await fixture.finish()
    }

    // MARK: N2: the host records who asked

    @Test("The host logs one line per attest and fill it serves and per message it declines, and none carries a value")
    func hostLogsWhatItServes() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let fake = VaultFakeExecutor(hostDeviceID: fixture.selfID, workspaceID: VaultFillFixture.workspace)
        let record = try await fixture.node.registerVaultExecutor(fake)
        let session = VaultFillMuxSession(adapter: try await fixture.adapter(), pin: pins.memberControl)
        session.open()
        let member8 = String(pins.memberControl.deviceID.prefix(8))
        let exec8 = String(record.executorID.prefix(8))
        let target = VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil)
        let nonce = Data(repeating: 0x11, count: 16)

        let attested = try session.send(.attest(
            VaultAttestRequest(executorID: record.executorID, nonce: nonce, target: target)))
        guard case .attestation(let attestation)? = await session.eventuallyAnswer(attested) else {
            Issue.record("the attest was not answered with an attestation")
            return
        }
        let fill = try VaultFillWire.sealedFill(record: record, attestation: attestation, nonce: nonce)
        let filled = try session.send(.fill(fill))
        guard case .receipt(let receipt)? = await session.eventuallyAnswer(filled) else {
            Issue.record("the fill was not answered with a receipt")
            return
        }
        #expect(receipt.outcome == "filled")

        // Declined: an executor this host does not have, a message that is not one, and no bytes at all.
        let unknown = UUID().uuidString.lowercased()
        let unknown8 = String(unknown.prefix(8))
        let unknownNonce = Data(repeating: 0x22, count: 16)
        let missing = try session.send(.attest(
            VaultAttestRequest(executorID: unknown, nonce: unknownNonce, target: target)))
        #expect(await session.eventuallyAnswer(missing) == .refused(nonce: unknownNonce, reason: "unknownExecutor"))
        let garbage = session.sendRaw(Data([0xFF, 0x00, 0x01, 0x02]))
        #expect(await session.eventuallyAnswer(garbage) == .refused(nonce: nil, reason: "unsupported"))
        let empty = session.sendRaw(nil)
        #expect(await session.eventuallyAnswer(empty) == .refused(nonce: nil, reason: "malformed"))

        let workspace = VaultFillFixture.workspace
        #expect(await fixture.eventuallyLogs("vault fill view: attest \(member8) executor \(exec8) workspace \(workspace)"))
        #expect(await fixture.eventuallyLogs("vault fill view: fill \(member8) executor \(exec8) workspace \(workspace)"))
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(member8) attest executor \(unknown8) workspace \(workspace) "
                + "reason unknownExecutor"))
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(member8) message executor - workspace - reason unsupported"))
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(member8) message executor - workspace - reason malformed"))

        // Exactly one line for each served message, and nothing carries a value, an origin, a nonce or a key.
        let lines = await fixture.endpoint.log()
        #expect(lines.filter { $0.hasPrefix("vault fill view: attest \(member8) executor \(exec8)") }.count == 1)
        #expect(lines.filter { $0.hasPrefix("vault fill view: fill \(member8) executor \(exec8)") }.count == 1)
        #expect(VaultFillSentinel.leakCount(in: lines) == 0, "a log line carried a sentinel")
        let secrets = [
            VaultFillWire.hex(nonce), VaultFillWire.hex(unknownNonce), VaultFillWire.hex(record.sealingKey),
            VaultFillWire.hex(record.signingKey), VaultFillWire.hex(record.signature), "login.example.com",
        ]
        #expect(lines.filter { line in secrets.contains { line.contains($0) } }.isEmpty, "a log line carried a nonce, key or origin")
        session.shutdown()
        await fixture.finish()
    }

    @Test("A caller-supplied executor id cannot put a control character or a long text into the host's log")
    func hostLogsAreBounded() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let session = VaultFillMuxSession(adapter: try await fixture.adapter(), pin: pins.memberControl)
        session.open()
        let member8 = String(pins.memberControl.deviceID.prefix(8))
        // The workspace is free text on the wire: this host serves no workspace of that name, so none of it, neither its
        // control characters nor its text, reaches the line (`-`).
        let unknownExecutor = "0b5e3c2a-7d41-4f6e-9a10-0000000000ee"
        let hostileWorkspace = "ws\r\nx\u{0007}" + String(repeating: "z", count: 200)
        let seq = try session.send(.attest(VaultAttestRequest(
            executorID: unknownExecutor, nonce: Data(repeating: 0x33, count: 16),
            target: VaultFillTarget(workspaceID: hostileWorkspace, ref: nil))))
        #expect(await session.eventuallyAnswer(seq) != nil)
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(member8) attest executor 0b5e3c2a workspace - reason unknownExecutor"))
        // An executor id must be a lowercase UUID on every message, so the encoder refuses a hostile one; spliced into
        // the bytes of a valid message (same length), it is refused when decoded and named nowhere.
        let hostileID = "ab\nforged line\u{0007}" + String(repeating: "z", count: 21)
        #expect(hostileID.utf8.count == unknownExecutor.utf8.count)
        let valid = try VaultFillInput.attest(VaultAttestRequest(
            executorID: unknownExecutor, nonce: Data(repeating: 0x34, count: 16),
            target: VaultFillTarget(workspaceID: "ws", ref: nil))).encodedMessage()
        let idRange = try #require(valid.range(of: Data(unknownExecutor.utf8)))
        var spliced = valid
        spliced.replaceSubrange(idRange, with: Data(hostileID.utf8))
        let rawSeq = session.sendRaw(spliced)
        #expect(await session.eventuallyAnswer(rawSeq) != nil)
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(member8) message executor - workspace - reason unsupported"))
        let lines = await fixture.endpoint.log()
        #expect(lines.allSatisfy { !$0.contains("\n") && !$0.contains("\r") && !$0.contains("\u{0007}") })
        #expect(!lines.contains { $0.contains("forged") })
        // The caller's workspace text appears in no line at all, not even cleaned.
        #expect(!lines.contains { $0.contains("wsx") || $0.contains("zzzz") })
        session.shutdown()
        await fixture.finish()
    }

    @Test("The executor in a host log line is its first 8 hex digits, else `-`: none of a caller's characters")
    func hostLogsPrintOnlyHexExecutorIDs() {
        // A real id (lowercase UUID) still prints its first 8 digits.
        #expect(HydrangeaNode.vaultFillLogExecutor("0b5e3c2a-7d41-4f6e-9a10-0000000000ee") == "0b5e3c2a")
        #expect(HydrangeaNode.vaultFillLogExecutor("0123456789abcdef") == "01234567")
        // Not hex, too short, uppercase, a control character, or absent: `-`, and none of the text.
        #expect(HydrangeaNode.vaultFillLogExecutor("ab\nforged line") == "-")
        #expect(HydrangeaNode.vaultFillLogExecutor("forged-id-with-text") == "-")
        #expect(HydrangeaNode.vaultFillLogExecutor("0B5E3C2A-7d41") == "-")
        #expect(HydrangeaNode.vaultFillLogExecutor("0b5e3c2") == "-")
        #expect(HydrangeaNode.vaultFillLogExecutor("0b5e\u{0007}zz") == "-")
        #expect(HydrangeaNode.vaultFillLogExecutor("") == "-")
        #expect(HydrangeaNode.vaultFillLogExecutor(nil) == "-")
    }

    @Test("The host's lines are rate-limited per opener: a burst, then a count, and the count opens the next window")
    func hostLogsAreRateLimited() async throws {
        let fixture = try await VaultFillFixture.start()
        let clock = VaultFillTestClock()
        await fixture.node.setVaultFillLogClockForTesting { clock.date }
        let pins = try await fixture.pins()
        let second = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .control)
        let server = try #require(await fixture.node.currentCommittedServer())
        await server.store.upsert(second)
        let adapter = try await fixture.adapter()
        let looping = VaultFillMuxSession(adapter: adapter, pin: pins.memberControl)
        let quiet = VaultFillMuxSession(adapter: adapter, pin: second)
        looping.open()
        quiet.open()
        let loopingID = pins.memberControl.deviceID
        let member8 = String(loopingID.prefix(8))
        let second8 = String(second.deviceID.prefix(8))
        let burst = HydrangeaVaultFillLimits.logBurst
        let sent = burst + 5

        // A cancel of a nonce nobody started is declined and has no answer: one line per message, nothing to wait on.
        func strayCancel() -> VaultFillInput {
            .cancel(
                executorID: UUID().uuidString.lowercased(),
                nonce: Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
        }
        for _ in 0..<sent { try looping.send(strayCancel()) }
        // The window held `burst` lines, the open view's among them; every other event is counted.
        let node = fixture.node
        #expect(await nodeTestEventually(timeout: .seconds(10)) {
            await node.vaultFillState.logWindows[loopingID]?.suppressed == sent + 1 - burst
        })
        var lines = await fixture.endpoint.log()
        #expect(lines.filter { $0.hasPrefix("vault fill view: declined \(member8) cancel") }.count == burst - 1)

        // Another opener has a window of its own.
        try quiet.send(strayCancel())
        let quietExecutor = await lastDeclinedExecutor(fixture, second8)
        #expect(!quietExecutor.isEmpty)
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(second8) cancel executor \(quietExecutor) workspace - reason notYours"))

        // The next window starts with the count of what was dropped, then writes again.
        clock.advance(milliseconds: 61_000)
        try looping.send(strayCancel())
        #expect(await fixture.eventuallyLogs("vault fill view: \(member8) suppressed \(sent + 1 - burst) lines"))
        #expect(await nodeTestEventually(timeout: .seconds(10)) {
            await node.vaultFillState.logWindows[loopingID]?.logged == 1
        })
        lines = await fixture.endpoint.log()
        let declined = lines.filter { $0.hasPrefix("vault fill view: declined \(member8) cancel") }
        #expect(declined.count == burst)
        let summary = lines.firstIndex { $0 == "vault fill view: \(member8) suppressed \(sent + 1 - burst) lines" }
        let lastDeclined = lines.lastIndex { $0.hasPrefix("vault fill view: declined \(member8) cancel") }
        #expect(summary != nil && lastDeclined != nil && summary! < lastDeclined!)
        looping.shutdown()
        quiet.shutdown()
        await fixture.finish()
    }

    /// The executor text of the last declined-cancel line of `opener8` (the id is random, so the test reads it back).
    private func lastDeclinedExecutor(_ fixture: VaultFillFixture, _ opener8: String) async -> String {
        let prefix = "vault fill view: declined \(opener8) cancel executor "
        _ = await nodeTestEventually(timeout: .seconds(10)) {
            await fixture.endpoint.log().contains { $0.hasPrefix(prefix) }
        }
        guard let line = await fixture.endpoint.log().last(where: { $0.hasPrefix(prefix) }) else { return "" }
        return String(line.dropFirst(prefix.count).prefix(8))
    }

    // MARK: N3: what an admitted caller cannot do

    @Test("A cancel is honoured only for a nonce that opener's own attest started; another opener's is ignored and logged")
    func cancelIsPerOpener() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let second = VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .control)
        let server = try #require(await fixture.node.currentCommittedServer())
        await server.store.upsert(second)
        let fake = VaultFakeExecutor(hostDeviceID: fixture.selfID, workspaceID: VaultFillFixture.workspace)
        let record = try await fixture.node.registerVaultExecutor(fake)
        let adapter = try await fixture.adapter()
        let owner = VaultFillMuxSession(adapter: adapter, pin: pins.memberControl)
        let other = VaultFillMuxSession(adapter: adapter, pin: second)
        owner.open()
        other.open()
        let owner8 = String(pins.memberControl.deviceID.prefix(8))
        let other8 = String(second.deviceID.prefix(8))
        let exec8 = String(record.executorID.prefix(8))
        let target = VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil)

        // The owner attests; another admitted member cancels that nonce: ignored, logged, the executor is not told.
        let nonce = Data(repeating: 0x44, count: 16)
        let first = try owner.send(.attest(VaultAttestRequest(executorID: record.executorID, nonce: nonce, target: target)))
        guard case .attestation(let attestation)? = await owner.eventuallyAnswer(first) else {
            Issue.record("the attest was not answered with an attestation")
            return
        }
        try other.send(.cancel(executorID: record.executorID, nonce: nonce))
        #expect(await fixture.eventuallyLogs(
            "vault fill view: declined \(other8) cancel executor \(exec8) workspace - reason notYours"))
        let fill = try VaultFillWire.sealedFill(record: record, attestation: attestation, nonce: nonce)
        let filled = try owner.send(.fill(fill))
        guard case .receipt(let receipt)? = await owner.eventuallyAnswer(filled) else {
            Issue.record("the owner's fill was not answered with a receipt")
            return
        }
        #expect(receipt.outcome == "filled")
        #expect(await fake.fieldsSetCount() == 1)

        // The owner's own cancel of its own nonce is honoured: the fill that follows sets nothing more.
        let ownNonce = Data(repeating: 0x55, count: 16)
        let again = try owner.send(.attest(VaultAttestRequest(executorID: record.executorID, nonce: ownNonce, target: target)))
        guard case .attestation(let secondAttestation)? = await owner.eventuallyAnswer(again) else {
            Issue.record("the second attest was not answered with an attestation")
            return
        }
        try owner.send(.cancel(executorID: record.executorID, nonce: ownNonce))
        let cancelledFill = try VaultFillWire.sealedFill(record: record, attestation: secondAttestation, nonce: ownNonce)
        let refused = try owner.send(.fill(cancelledFill))
        guard case .receipt(let cancelledReceipt)? = await owner.eventuallyAnswer(refused) else {
            Issue.record("the cancelled fill was not answered with a receipt")
            return
        }
        #expect(cancelledReceipt.outcome != "filled")
        #expect(await fake.fieldsSetCount() == 1)
        let lines = await fixture.endpoint.log()
        #expect(!lines.contains { $0.hasPrefix("vault fill view: declined \(owner8) cancel") })
        owner.shutdown()
        other.shutdown()
        await fixture.finish()
    }

    @Test("listExecutors for a named workspace answers that workspace's executors and the unbound ones, nobody else's")
    func listIsFilteredByWorkspace() async throws {
        let fixture = try await VaultFillFixture.start()
        let pins = try await fixture.pins()
        let selfID = fixture.selfID
        let here = try await fixture.node.registerVaultExecutor(
            VaultFakeExecutor(hostDeviceID: selfID, workspaceID: VaultFillFixture.workspace))
        let there = try await fixture.node.registerVaultExecutor(
            VaultFakeExecutor(hostDeviceID: selfID, workspaceID: "workspace-other"))
        // An executor bound to no workspace serves any workspace on this host (registry rule), so it is listed for each.
        let unbound = try await fixture.node.registerVaultExecutor(
            VaultFakeExecutor(hostDeviceID: selfID, workspaceID: nil))
        let session = VaultFillMuxSession(adapter: try await fixture.adapter(), pin: pins.memberControl)
        session.open()

        func listed(_ workspaceID: String?) async throws -> Set<String> {
            let seq = try session.send(.listExecutors(workspaceID: workspaceID))
            guard case .executors(let records)? = await session.eventuallyAnswer(seq) else { return ["no answer"] }
            return Set(records.map(\.executorID))
        }
        #expect(try await listed(VaultFillFixture.workspace) == [here.executorID, unbound.executorID])
        #expect(try await listed("workspace-other") == [there.executorID, unbound.executorID])
        #expect(try await listed("workspace-nobody") == [unbound.executorID])
        #expect(try await listed(nil) == [here.executorID, there.executorID, unbound.executorID])
        session.shutdown()
        await fixture.finish()
    }

    // MARK: N4: the attestation bound, asserted without racing real time

    @Test("An attestation older than 2 s on the broker's clock is refused, one just inside it is not; no real waiting")
    func attestationAgeOnAnInjectedClock() async throws {
        let fixture = try await VaultFillFixture.start()
        let selfID = fixture.selfID
        let clock = VaultFillTestClock()
        // The broker's monotonic clock is the test's, and stands still unless the executor's answer moves it.
        await fixture.node.setVaultMonotonicClockForTesting { clock.nanoseconds }
        let inner = VaultFakeExecutor(hostDeviceID: selfID, workspaceID: VaultFillFixture.workspace)
        let slow = VaultClockAdvancingExecutor(inner: inner, clock: clock)
        _ = try await fixture.node.registerVaultExecutor(slow)
        await fixture.node.setVaultFillHostResolver { _ in selfID }
        let broker = try await fixture.node.buildVaultBroker(approvals: nil, operatorHandoff: nil)
        try await fixture.author(grantHost: selfID)
        let session = fixture.session(workspaces: [VaultFillFixture.workspace])
        let handle = try #require(await broker.list(origin: nil, in: session).first?.handle)
        let target = VaultFillTarget(workspaceID: VaultFillFixture.workspace, ref: nil)

        // Answered 2.5 s after the send: refused, nothing released. Not a misfill (a late attestation proves nothing).
        slow.setDelay(milliseconds: 2_500)
        let late = await broker.fill(handle: handle, target: target, fields: [.password], submit: false, in: session)
        guard case .refused(let refusal, _) = late else {
            Issue.record("a fill whose attestation came 2.5 s late was not refused")
            return
        }
        #expect(refusal == .attestationInvalid)
        #expect(await inner.fieldsSetCount() == 0)

        // Answered 1.9 s after the send, which is inside the bound: filled.
        slow.setDelay(milliseconds: 1_900)
        let inside = await broker.fill(handle: handle, target: target, fields: [.password], submit: false, in: session)
        guard case .filled = inside else {
            Issue.record("a fill whose attestation came 1.9 s after the send was not filled")
            return
        }
        #expect(await inner.fieldsSetCount() == 1)
        await fixture.finish()
    }
}

// MARK: - Shared with the two-node suite

/// A recognisable fake secret, a username and a label. Nothing may carry one outside the entry's own record, the
/// executor's page and the sealed box.
enum VaultFillSentinel {
    static let password = "SENTINEL-PASSWORD-7f3a"
    static let username = "sentinel-user-7f3a@example.com"
    static let label = "SENTINEL-LABEL-7f3a"

    /// The three values in the forms a careless writer could leave behind: as they are, in hex, and in base64.
    static var needles: [String] {
        [password, username, label].flatMap { value -> [String] in
            let bytes = Data(value.utf8)
            return [value, bytes.map { String(format: "%02x", $0) }.joined(), bytes.base64EncodedString()]
        }
    }

    /// How many of `texts` carry a sentinel in any form. A count, never the text, so a failure shows no value.
    static func leakCount(in texts: [String]) -> Int {
        let needles = needles
        return texts.filter { text in needles.contains { text.contains($0) } }.count
    }

    /// How many of `blobs` carry a sentinel's bytes, as they are or as their hex or base64 text.
    static func leakCount(inBytes blobs: [Data]) -> Int {
        let needles = needles.map { Data($0.utf8) }
        return blobs.filter { blob in needles.contains { blob.range(of: $0) != nil } }.count
    }
}

/// A started node with the vault on and an idle listener, with the pins the admission rows need.
struct VaultFillFixture: Sendable {
    static let workspace = "workspace-fake"

    let endpoint: VaultNodeEndpoint
    let node: HydrangeaNode

    var selfID: String { endpoint.identity.hostID }

    struct Pins: Sendable {
        let memberControl: PairedDevice
        let memberApprove: PairedDevice
        let guestControl: PairedDevice
    }

    static func start(
        kind: PeerKind = .mac, vaultOn: Bool = true, servesView: Bool = true, openerHoldsEntries: Bool = true,
        allowsFake: Bool = true
    ) async throws -> VaultFillFixture {
        let endpoint = VaultNodeEndpoint(name: "Fill Mac", kind: kind, listener: .idle)
        let node = endpoint.makeNode()
        if !vaultOn { await node.setAdvertisesCanHoldVaultEntriesForTesting(false) }
        await node.setServesVaultFillViewForTesting(servesView)
        await node.setAllowsFakeVaultExecutorForTesting(allowsFake)
        if allowsFake {
            // B6 (Q22): the fake's page is in a browser production does not allow; the broker's harness adds it the same way.
            await node.setVaultBrowsersForTesting(
                VaultBrowserAllowlist.production.adding(
                    .macOS(bundleID: "com.example.fakebrowser", teamID: "FAKETEAM01")))
        }
        await node.setVaultFillOpenerHoldsEntriesForTesting { _ in openerHoldsEntries }
        await node.start()
        let ready = await nodeTestEventually(timeout: .seconds(10)) {
            let hasServer = await node.currentCommittedServer() != nil
            let hasClient = await node.currentCommittedClient() != nil
            return hasServer && hasClient
        }
        #expect(ready, "the node did not commit a server and a client")
        return VaultFillFixture(endpoint: endpoint, node: node)
    }

    func finish() async {
        await node.stop()
        endpoint.removePersistenceRoot()
    }

    func adapter() async throws -> HydrangeaServerBridgeAdapter {
        let server = try #require(await node.currentCommittedServer())
        return server.bridge
    }

    /// Pins a member at control, a member below it and a guest at control in the committed store.
    func pins() async throws -> Pins {
        let server = try #require(await node.currentCommittedServer())
        let pins = Pins(
            memberControl: VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .mac, scope: .control),
            memberApprove: VaultNodeEndpoint.memberPin(DeviceIdentity(), kind: .iphone, scope: .approve),
            guestControl: Self.guestPin(id: "guestpin-0000-fill", scope: .control))
        for pin in [pins.memberControl, pins.memberApprove, pins.guestControl] { await server.store.upsert(pin) }
        return pins
    }

    static func guestPin(id: String, scope: DeviceScope) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: id, staticPublicKey: Data(repeating: 9, count: 32), scope: scope,
            pairedAt: Date(timeIntervalSince1970: 1_704_164_645), kind: .headless, capabilities: .hostAndAgents,
            trust: .guest)
    }

    func peer(_ pin: PairedDevice) -> SyncAppMessagePeer {
        SyncAppMessagePeer(deviceID: pin.deviceID, deviceName: pin.label, grantedScope: pin.scope)
    }

    func eventuallyLogs(_ line: String) async -> Bool {
        let endpoint = self.endpoint
        return await nodeTestEventually(timeout: .seconds(10)) { await endpoint.log().contains(line) }
    }

    /// Authors an entry on this node (active here, delivered here) whose grant admits the fake executor on `grantHost`.
    @discardableResult
    func author(
        grantHost: String, mode: VaultGrant.Mode = .standing, limits: VaultLimits = VaultLimits()
    ) async throws -> VaultEntry {
        let authoring = try #require(await node.vaultAuthoring())
        let replicator = try #require(await node.vaultReplicator())
        let entry = try authoring.create(VaultFillEntries.draft(
            selfID: selfID, grantHost: grantHost, mode: mode, limits: limits))
        try await replicator.commitAuthored(entry)
        return entry
    }

    func session(workspaces: Set<String>, id: String = UUID().uuidString.lowercased()) -> VaultSessionContext {
        VaultSessionContext(
            sessionID: id, requesterDeviceID: selfID, product: nil, leaseToken: "lease-" + id,
            workspaceIDs: workspaces)
    }
}

enum VaultFillEntries {
    /// An unsigned draft whose sentinel secret fills into the fake executor (class `hydrangea.fake`, tier B) hosted by
    /// `grantHost`, on https://login.example.com (the fake's default page).
    static func draft(
        selfID: String, grantHost: String, mode: VaultGrant.Mode, limits: VaultLimits, id: UUID = UUID()
    ) -> VaultEntry {
        VaultEntry(
            id: id,
            clock: VaultEntryClock(ms: 0, deviceID: "draft"),
            lineage: Date(timeIntervalSince1970: 0),
            label: VaultFillSentinel.label,
            kind: .webLogin,
            username: VaultFillSentinel.username,
            secret: .password(VaultFillSentinel.password),
            bindings: [.web(VaultWebBinding(host: "login.example.com"))],
            delivery: [VaultDelivery(deviceID: selfID)],
            grant: VaultGrant(mode: mode, devices: [grantHost], executors: [VaultExecutorRegistry.fakeClass], minTier: .B),
            limits: limits,
            // Renewed by another member device: a lease only the broker's own device renewed is `grantLeaseExpired`
            // (V1's evaluator, step 3; §3.3: the requesting broker never renews its own grant).
            grantLease: VaultGrantLease(
                expiresAt: Date().addingTimeInterval(7 * 86_400), renewedBy: "lease-renewer-fill-mac"))
    }
}

final class VaultFillCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

enum VaultFillTestError: Error { case noAnswer }

/// A clock the test moves: it stands still until `advance`, so a rule about elapsed time is asserted by moving the clock
/// by the amount in question, never by waiting. `nanoseconds` stands for the broker's monotonic clock (B5's age) and
/// `date` for a wall clock (the log windows).
final class VaultFillTestClock: @unchecked Sendable {
    private static let base: UInt64 = 10_000_000_000
    private let lock = NSLock()
    private let origin = Date()
    private var elapsedNanoseconds: UInt64 = 0

    var date: Date { lock.withLock { origin.addingTimeInterval(Double(elapsedNanoseconds) / 1_000_000_000) } }
    var nanoseconds: UInt64 { lock.withLock { Self.base + elapsedNanoseconds } }

    func advance(milliseconds: Int) {
        lock.withLock { elapsedNanoseconds += UInt64(max(0, milliseconds)) * 1_000_000 }
    }
}

/// An executor that answers an `attest` as the fake does, and moves the test clock by `delay` as it answers: the broker
/// sees an attestation that arrived that long after its send, with no real waiting.
final class VaultClockAdvancingExecutor: HydrangeaVaultExecutor, @unchecked Sendable {
    private let inner: VaultFakeExecutor
    private let clock: VaultFillTestClock
    private let lock = NSLock()
    private var delayMilliseconds = 0

    init(inner: VaultFakeExecutor, clock: VaultFillTestClock) {
        self.inner = inner
        self.clock = clock
    }

    func setDelay(milliseconds: Int) { lock.withLock { delayMilliseconds = milliseconds } }

    var record: VaultExecutorRecord { get async { await inner.record } }

    func attest(_ request: VaultAttestRequest) async -> Result<VaultAttestation, VaultExecutorError> {
        let result = await inner.attest(request)
        clock.advance(milliseconds: lock.withLock { delayMilliseconds })
        return result
    }

    func fill(_ request: VaultFillRequest) async -> VaultFillReceipt { await inner.fill(request) }
    func cancel(nonce: Data) async { await inner.cancel(nonce: nonce) }
}

/// A port that counts its calls and allows each: which port a per-use fill reached.
actor VaultFillPortCounter {
    private(set) var count = 0

    func answer(_ request: ApprovalRequest) -> Decision {
        count += 1
        return .allow(updatedInput: nil)
    }
}

enum VaultFillWire {
    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// A fill request a broker could have sent for `attestation`: the sentinel password sealed to the executor's
    /// sealing key under the §3.4 associated data. A test sends it by hand, as only the broker otherwise does.
    static func sealedFill(
        record: VaultExecutorRecord, attestation: VaultAttestation, nonce: Data,
        fields: [VaultFillField] = [.password], submit: Bool = false
    ) throws -> VaultFillRequest {
        let digest = try attestation.digest()
        let entryID = UUID()
        let aad = VaultFillRequest.additionalData(
            nonce: nonce, attestationDigest: digest, entryID: entryID, version: 1, fields: fields, submit: submit)
        let plaintext = try VaultFillPayloadCoding.plaintext(of: VaultFillPayload(password: VaultFillSentinel.password))
        let box = try SealedCredentialBox.seal(plaintext, to: record.sealingKey, additionalData: aad)
        return VaultFillRequest(
            executorID: record.executorID, nonce: nonce, attestationDigest: digest,
            entryID: entryID.uuidString.lowercased(), entryVersion: 1, fields: fields, box: box, submit: submit)
    }
}

/// One view on a node, opened through a `LiveViewMux` whose opener is the node's real server adapter, as a connection
/// opens it. Inputs are `VaultFillInput` messages (or raw bytes), and answers are the `re`-tagged event frames the view
/// emits.
final class VaultFillMuxSession: @unchecked Sendable {
    private let mux: LiveViewMux
    private let replies: VaultFillReplies
    private let viewID = "view-" + UUID().uuidString.prefix(8).lowercased()
    private let lock = NSLock()
    private var inputSeq: UInt64 = 0

    init(adapter: HydrangeaServerBridgeAdapter, pin: PairedDevice) {
        let replies = VaultFillReplies()
        self.replies = replies
        self.mux = LiveViewMux(
            peer: SyncAppMessagePeer(deviceID: pin.deviceID, deviceName: pin.label, grantedScope: pin.scope),
            transport: { nil },
            opener: { request, sink in try await adapter.openLiveView(request, sink: sink) },
            send: { message in await replies.record(message) })
    }

    func open(namespace: String = VaultFillChannel.namespace) {
        mux.open(LiveViewOpen(viewID: viewID, namespace: namespace))
    }

    @discardableResult
    func send(_ input: VaultFillInput) throws -> UInt64 {
        sendRaw(try input.encodedMessage())
    }

    /// An input whose bytes are whatever the test says (nil: no blob at all).
    @discardableResult
    func sendRaw(_ blob: Data?) -> UInt64 {
        let seq = lock.withLock { () -> UInt64 in
            inputSeq += 1
            return inputSeq
        }
        mux.input(LiveViewInput(viewID: viewID, inputSeq: seq, body: .null, blob: blob))
        return seq
    }

    func closeReason() async -> LiveViewCloseReason? {
        await replies.closeReason(viewID)
    }

    /// The close reason, once the view has closed; nil when it stayed open for ten seconds.
    func eventuallyClosed() async -> LiveViewCloseReason? {
        let replies = self.replies
        let viewID = self.viewID
        _ = await nodeTestEventually(timeout: .seconds(10)) { await replies.closeReason(viewID) != nil }
        return await replies.closeReason(viewID)
    }

    /// The answer to input `seq`, or nil when none came in ten seconds.
    func eventuallyAnswer(_ seq: UInt64) async -> VaultFillOutput? {
        let replies = self.replies
        let viewID = self.viewID
        _ = await nodeTestEventually(timeout: .seconds(10)) { await replies.output(re: seq, viewID: viewID) != nil }
        return await replies.output(re: seq, viewID: viewID)
    }

    func shutdown() { mux.shutdown() }
}

actor VaultFillReplies {
    private var messages: [HostMsg] = []

    func record(_ message: HostMsg) { messages.append(message) }

    func closeReason(_ viewID: String) -> LiveViewCloseReason? {
        for message in messages {
            if case .viewClosed(let closed) = message, closed.viewID == viewID { return closed.reason }
        }
        return nil
    }

    func output(re seq: UInt64, viewID: String) -> VaultFillOutput? {
        for message in messages {
            guard case .viewFrames(let batch) = message else { continue }
            for frame in batch.frames where frame.viewID == viewID {
                guard case .object(let body) = frame.body, case .number(let number)? = body["re"],
                      UInt64(number) == seq, let blob = frame.blob
                else { continue }
                return VaultFillOutput.decode(message: blob)
            }
        }
        return nil
    }
}
