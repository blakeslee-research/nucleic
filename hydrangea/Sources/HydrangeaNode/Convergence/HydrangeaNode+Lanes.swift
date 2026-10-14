import Foundation
import HydrangeaCore
import HydrangeaMesh
import HydrangeaProtocol

/// The node facade's live lanes (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md, wave 2):
/// `HydrangeaNodeLanes` wired to the node's key custody, client runtime and configuration.
public extension HydrangeaNode {
    /// A durable step (or, with no checkpoint and no cut, a turn boundary) on a session this host
    /// owns: its lane's pending changes go out, then a step fence to every follower (B5 §3.5).
    func noteStepCheckpoint(
        _ sessionID: SessionID, stepIndex: Int?, transcriptSeq: UInt64? = nil,
        checkpoint: AgentStepCheckpoint? = nil, nativeCut: NativeCut? = nil
    ) async {
        await laneService?.noteStepCheckpoint(
            sessionID, stepIndex: stepIndex, transcriptSeq: transcriptSeq,
            checkpoint: checkpoint, nativeCut: nativeCut)
    }
}

extension HydrangeaNode {
    /// Whether this node serves and follows lanes: it does whenever the host supplied a
    /// convergence delegate. It is the `canFollowLanes` the node's Welcome advertises.
    var servesLanes: Bool { delegates.convergence != nil }

    func startLanes() async {
        guard let service = ensureLaneService() else { return }
        await service.start()
    }

    @discardableResult
    func ensureLaneService() -> HydrangeaNodeLanes? {
        if let laneService { return laneService }
        guard let delegate = delegates.convergence else { return nil }
        let service = HydrangeaNodeLanes(environment: makeLanesEnvironment(delegate))
        laneService = service
        return service
    }

    /// `ClientMsg.laneFollow`, from the server bridge.
    func serveLaneFollow(
        _ request: LaneFollowRequest, from peer: SyncLanePeer,
        sink: @escaping @Sendable (LaneFrame) async -> Bool
    ) async {
        guard let service = ensureLaneService() else {
            if !request.stop {
                _ = await sink(LaneFrame(
                    subject: request.subject, epoch: 0, frameSeq: 0,
                    end: LaneEnd(reason: .notDesignated)))
            }
            return
        }
        await service.serve(request, from: peer, sink: sink)
    }

    /// `ClientMsg.laneAck`, from the server bridge.
    func receiveLaneAck(_ ack: LaneAck, from peer: SyncLanePeer) async {
        await laneService?.receiveAck(ack, from: peer)
    }

    /// Installs the lane frame handler on the committed client runtime once per client
    /// generation, so a reconnect never stacks a second one. Returns the generation installed.
    func installLaneFrameHandler(ifNot installed: UInt64?) async -> UInt64? {
        guard let client = committedClient else { return nil }
        guard client.generationID != installed else { return installed }
        await client.runtime.setLaneFrameHandler { [weak self] frame, deviceID in
            await self?.laneService?.receive(frame, from: deviceID)
        }
        return client.generationID
    }

    func sendLaneFollow(_ request: LaneFollowRequest, to deviceID: String) async -> Bool {
        guard let client = committedClient else { return false }
        return await client.runtime.sendLaneFollow(request, to: deviceID)
    }

    func sendLaneAck(_ ack: LaneAck, to deviceID: String) async -> Bool {
        guard let client = committedClient else { return false }
        return await client.runtime.sendLaneAck(ack, to: deviceID)
    }

    private func makeLanesEnvironment(
        _ delegate: any HydrangeaConvergenceHostDelegate
    ) -> HydrangeaNodeLanesEnvironment {
        let runtimeBox = durabilityRuntimeBox
        let clock = serverDependencies.clock
        let owner = serverDependencies.ownerDeviceIDProvider
        let log = diagnosticsLog
        return HydrangeaNodeLanesEnvironment(
            clock: clock,
            delegate: delegate,
            localDeviceID: { owner.value() },
            standbyDeviceID: { [weak self] in await self?.configuration.standbyDeviceID },
            laneKey: { projectUUID in
                // Generation 1, as every capture seals today; a rotated generation joins with
                // the key-rotation work, and a follower without the key simply cannot follow.
                let key = await runtimeBox.withRuntime { runtime in
                    await runtime.hydrangeaService?.custody.key(for: projectUUID)
                } ?? nil
                return key.map { HydrangeaLaneKey(projectKey: $0, generation: 1) }
            },
            root: configuration.durabilityStoreRoot.appendingPathComponent(
                "convergence", isDirectory: true),
            connectedPeerIDs: { [weak self] in await self?.connectedPeerIDs() ?? [] },
            sendFollow: { [weak self] request, deviceID in
                await self?.sendLaneFollow(request, to: deviceID) ?? false
            },
            sendAck: { [weak self] ack, deviceID in
                await self?.sendLaneAck(ack, to: deviceID) ?? false
            },
            installFrameHandler: { [weak self] installed in
                await self?.installLaneFrameHandler(ifNot: installed)
            },
            log: { line in
                log.append(subsystem: .durability, message: line, at: clock.now())
                await delegate.convergenceDidLog(line)
            })
    }
}
