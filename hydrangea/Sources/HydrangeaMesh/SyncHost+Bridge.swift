import Foundation
import HydrangeaProtocol
// The portable `Logger` stand-in on platforms without `os`.
import HydrangeaCore

#if canImport(os)
import os
#endif

/// What a bridge needs from its own outbound mesh client: one stream to `targetDeviceID` over
/// a live non-relay, non-bridged session, opened on behalf of `originDeviceID`. Nil when there is
/// no such session or the target does not advertise `canBridge`. `PeerClient` provides it.
public protocol BridgeUplink: Sendable {
    func openBridgeStream(
        to targetDeviceID: String, token: Data, originDeviceID: String
    ) async -> BridgedFrameChannel?
}

/// One bridge stream, keyed by the connection it arrived on and the opener's stream id.
struct BridgeStreamKey: Hashable, Sendable {
    let handlerID: UUID
    let streamID: UInt64
}

/// An offer this node accepted for one of its relay sessions.
struct BridgeOfferEntry: Sendable {
    let handlerID: UUID
    let originDeviceID: String
    let bridgeDeviceID: String
    let expires: ContinuousClock.Instant
}

/// A leg this node attached to one of its relay sessions (it is the target).
struct BridgeTargetStream: Sendable {
    let channel: BridgedFrameChannel
    let outbox: BridgeOutbox
}

/// A stream this node forwards (it is the bridge): the client's connection on one side, the
/// onward uplink stream on the other, and the task pumping the uplink's bytes to the client.
struct BridgeForward: Sendable {
    let uplink: BridgedFrameChannel
    let pump: Task<Void, Never>
}

/// The most offers one connection may have waiting at once.
private let maximumOffersPerConnection = 4

/// Bridged direct, host side (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3.3–3.4). This node plays one of
/// two parts per stream:
/// - **target** (B): it accepted a `bridgeOffer` on a relay session; the bridge's `bridgeOpen`
///   carrying the offer's token becomes a leg of that session's mux.
/// - **bridge** (A): a client asks it to reach another Mac; it opens the onward stream on its own
///   non-relay session (`bridgeUplink`) and copies bytes both ways without reading them.
extension SyncHost {
    func handleBridgeOffer(
        _ offer: BridgeOffer, from handler: ConnectionHandler, deviceID: String
    ) async {
        func refuse(_ reason: String) async {
            await handler.deliverBridge(.bridgeOfferReply(BridgeOfferReply(
                token: offer.token, accepted: false, reason: reason)))
        }
        guard bridgingEnabled else { return await refuse("bridging is off on this host") }
        guard offer.token.count == BridgeLimits.tokenLength else {
            return await refuse("malformed offer")
        }
        guard let mux = handler.muxChannel, mux.canAttachDirect else {
            return await refuse("this session cannot take a bridged leg now")
        }
        let now = ContinuousClock.now
        bridgeOffers = bridgeOffers.filter { $0.value.expires > now }
        let waiting = bridgeOffers.values.filter { $0.handlerID == handler.id }.count
        guard waiting < maximumOffersPerConnection else { return await refuse("too many offers") }
        bridgeOffers[offer.token] = BridgeOfferEntry(
            handlerID: handler.id, originDeviceID: deviceID,
            bridgeDeviceID: offer.bridgeDeviceID, expires: now + BridgeLimits.offerLifetime)
        await handler.deliverBridge(.bridgeOfferReply(BridgeOfferReply(token: offer.token, accepted: true)))
    }

    func handleBridgeOpen(
        _ open: BridgeOpen, from handler: ConnectionHandler, deviceID: String
    ) async {
        let key = BridgeStreamKey(handlerID: handler.id, streamID: open.streamID)
        func refuse(_ reason: BridgeCloseReason, _ why: String) async {
            meshDirectLog.notice("bridge open refused from=\(String(deviceID.prefix(8)), privacy: .public) target=\(String(open.targetDeviceID.prefix(8)), privacy: .public) reason=\(reason.rawValue, privacy: .public) why=\(why, privacy: .public)")
            await handler.deliverBridge(.bridgeClosed(BridgeClose(streamID: open.streamID, reason: reason)))
        }
        guard bridgingEnabled else { return await refuse(.refused, "bridging off") }
        guard bridgeTargetStreams[key] == nil, bridgeForwards[key] == nil else {
            return await refuse(.refused, "stream id in use")
        }
        let streamsOnConnection = bridgeTargetStreams.keys.filter { $0.handlerID == handler.id }.count
            + bridgeForwards.keys.filter { $0.handlerID == handler.id }.count
        guard streamsOnConnection < BridgeLimits.maxStreamsPerConnection else {
            return await refuse(.refused, "too many streams")
        }
        if open.targetDeviceID == bridgeSelfDeviceID {
            await attachTargetStream(open, key: key, from: handler, bridgeDeviceID: deviceID)
        } else {
            await startForward(open, key: key, from: handler, clientDeviceID: deviceID)
        }
    }

    /// Target: the bridge opened the stream an offer of ours is waiting for.
    private func attachTargetStream(
        _ open: BridgeOpen, key: BridgeStreamKey, from bridge: ConnectionHandler,
        bridgeDeviceID: String
    ) async {
        let now = ContinuousClock.now
        guard let origin = open.originDeviceID,
              let offer = bridgeOffers[open.token], offer.expires > now,
              offer.originDeviceID == origin, offer.bridgeDeviceID == bridgeDeviceID,
              let session = registeredHandler(id: offer.handlerID),
              let mux = session.muxChannel, mux.canAttachDirect
        else {
            meshDirectLog.notice("bridge target refused via=\(String(bridgeDeviceID.prefix(8)), privacy: .public): no matching offer or the session cannot take a leg")
            await bridge.deliverBridge(.bridgeClosed(BridgeClose(streamID: open.streamID, reason: .refused)))
            return
        }
        bridgeOffers.removeValue(forKey: open.token)
        let streamID = open.streamID
        let outbox = BridgeOutbox { [weak bridge] chunk in
            await bridge?.deliverBridge(.bridgeData(BridgeData(streamID: streamID, bytes: chunk)))
        }
        let channel = BridgedFrameChannel(
            streamID: streamID, bridgeDeviceID: bridgeDeviceID,
            send: { outbox.enqueue($0) },
            close: { [weak self] in Task { await self?.targetStreamClosedLocally(key) } },
            backlog: { [weak bridge] in outbox.queuedBytes + (bridge?.bridgeBacklogBytes ?? 0) })
        bridgeTargetStreams[key] = BridgeTargetStream(channel: channel, outbox: outbox)
        // `bridgeOpened` is on the wire before any byte the mux sends on the leg.
        await bridge.deliverBridge(.bridgeOpened(BridgeOpened(streamID: streamID)))
        mux.attachDirect(channel)
        // The client verifies the leg, measures it against the relay and decides (§3.5); this
        // side answers its probes and moves its own outbound when the client's SWITCH arrives.
        mux.followPeerSwitch()
        meshDirectLog.notice("bridge leg attached peer=\(String(origin.prefix(8)), privacy: .public) via=\(String(bridgeDeviceID.prefix(8)), privacy: .public) stream=\(streamID, privacy: .public)")
    }

    /// Bridge: open the onward stream on our own session and copy bytes both ways.
    private func startForward(
        _ open: BridgeOpen, key: BridgeStreamKey, from client: ConnectionHandler,
        clientDeviceID: String
    ) async {
        // The client's own link to this bridge must not ride the relay (that would only carry
        // the bytes through the relay twice) or be a bridged leg itself (one bridge, never two).
        if client.transport == .relay {
            guard let mux = client.muxChannel, mux.activePath == .direct,
                  mux.directLegBridgeDeviceID == nil
            else {
                meshDirectLog.notice("bridge forward refused from=\(String(clientDeviceID.prefix(8)), privacy: .public): the client's link here rides the relay or a bridge")
                await client.deliverBridge(.bridgeClosed(BridgeClose(streamID: open.streamID, reason: .refused)))
                return
            }
        }
        guard open.originDeviceID == nil, open.targetDeviceID != clientDeviceID,
              let uplink = bridgeUplink,
              let onward = await uplink.openBridgeStream(
                to: open.targetDeviceID, token: open.token, originDeviceID: clientDeviceID)
        else {
            meshDirectLog.notice("bridge forward unreachable from=\(String(clientDeviceID.prefix(8)), privacy: .public) target=\(String(open.targetDeviceID.prefix(8)), privacy: .public)")
            await client.deliverBridge(.bridgeClosed(BridgeClose(streamID: open.streamID, reason: .unreachable)))
            return
        }
        guard registeredHandler(id: client.id) != nil else {
            onward.close()
            return
        }
        let streamID = open.streamID
        // `bridgeOpened` goes to the client before the pump starts sending it bytes.
        await client.deliverBridge(.bridgeOpened(BridgeOpened(streamID: streamID)))
        let frames = onward.frames()
        let pump = Task { [weak self, weak client] in
            for await chunk in frames {
                guard let client else { break }
                if client.bridgeBacklogBytes > BridgeLimits.maxBufferedBytes {
                    await self?.endForward(key, reason: .overflow)
                    return
                }
                await client.deliverBridge(.bridgeData(BridgeData(streamID: streamID, bytes: chunk)))
            }
            // The target closed the stream, or our session to it ended.
            await self?.endForward(key, reason: .peerGone, closeUplink: false)
        }
        bridgeForwards[key] = BridgeForward(uplink: onward, pump: pump)
        meshDirectLog.notice("bridge forwarding from=\(String(clientDeviceID.prefix(8)), privacy: .public) to=\(String(open.targetDeviceID.prefix(8)), privacy: .public) stream=\(streamID, privacy: .public)")
    }

    func handleBridgeData(_ data: BridgeData, from handler: ConnectionHandler) async {
        let key = BridgeStreamKey(handlerID: handler.id, streamID: data.streamID)
        if let forward = bridgeForwards[key] {
            guard data.bytes.count <= BridgeLimits.maxDataBytes,
                  (forward.uplink.outboundBacklogBytes ?? 0) <= BridgeLimits.maxBufferedBytes
            else {
                await endForward(key, reason: .overflow)
                return
            }
            forward.uplink.send(data.bytes)
        } else if let target = bridgeTargetStreams[key] {
            target.channel.deliver(data.bytes)
        }
    }

    func handleBridgeClose(_ close: BridgeClose, from handler: ConnectionHandler) async {
        let key = BridgeStreamKey(handlerID: handler.id, streamID: close.streamID)
        if let forward = bridgeForwards.removeValue(forKey: key) {
            forward.pump.cancel()
            forward.uplink.close()
        } else if let target = bridgeTargetStreams.removeValue(forKey: key) {
            target.outbox.cancel()
            target.channel.remoteClosed()
        }
    }

    /// End a forwarded stream from the bridge's side and tell the client why.
    func endForward(_ key: BridgeStreamKey, reason: BridgeCloseReason, closeUplink: Bool = true) async {
        guard let forward = bridgeForwards.removeValue(forKey: key) else { return }
        forward.pump.cancel()
        if closeUplink { forward.uplink.close() }
        meshDirectLog.notice("bridge stream ended stream=\(key.streamID, privacy: .public) reason=\(reason.rawValue, privacy: .public)")
        await registeredHandler(id: key.handlerID)?.deliverBridge(
            .bridgeClosed(BridgeClose(streamID: key.streamID, reason: reason)))
    }

    /// Target: the mux let go of the leg (failed verification, failback, close).
    private func targetStreamClosedLocally(_ key: BridgeStreamKey) async {
        guard let target = bridgeTargetStreams.removeValue(forKey: key) else { return }
        target.outbox.finish()
        await registeredHandler(id: key.handlerID)?.deliverBridge(
            .bridgeClosed(BridgeClose(streamID: key.streamID, reason: .complete)))
    }

    /// A connection went away: its offers lapse, streams it was the bridge side of end (the mux
    /// fails back), and streams it opened through us end on the onward side.
    func bridgeConnectionEnded(_ handler: ConnectionHandler) {
        bridgeOffers = bridgeOffers.filter { $0.value.handlerID != handler.id }
        for (key, target) in bridgeTargetStreams where key.handlerID == handler.id {
            bridgeTargetStreams.removeValue(forKey: key)
            target.outbox.cancel()
            target.channel.remoteClosed()
        }
        for (key, forward) in bridgeForwards where key.handlerID == handler.id {
            bridgeForwards.removeValue(forKey: key)
            forward.pump.cancel()
            forward.uplink.close()
        }
    }

    /// Install (or clear) the outbound client this node bridges through.
    public func setBridgeUplink(_ uplink: (any BridgeUplink)?) {
        bridgeUplink = uplink
    }

    /// Test seam: force bridging on or off regardless of the settings.
    public func setBridgingEnabledForTesting(_ enabled: Bool?) {
        bridgingEnabledOverride = enabled
    }
}
