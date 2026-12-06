import Foundation
import Testing

@testable import HydrangeaProtocol

/// The bridged-direct wire (HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3, B1): the eight envelope kinds,
/// their forward-compatibility rules, and the `canBridge` capability bit.
struct BridgeMessagesTests {
    private let token = Data(repeating: 0x42, count: BridgeLimits.tokenLength)

    /// Key order from a plain `JSONEncoder` is not stable; compare with sorted keys.
    private func canonical<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    private func roundTrip(_ msg: ClientMsg) throws -> ClientMsg {
        try JSONDecoder().decode(ClientMsg.self, from: JSONEncoder().encode(msg))
    }

    private func roundTrip(_ msg: HostMsg) throws -> HostMsg {
        try JSONDecoder().decode(HostMsg.self, from: JSONEncoder().encode(msg))
    }

    @Test func clientVerbsRoundTrip() throws {
        let messages: [ClientMsg] = [
            .bridgeOffer(BridgeOffer(bridgeDeviceID: "mac-a", token: token)),
            .bridgeOpen(BridgeOpen(streamID: 9, targetDeviceID: "mac-b", token: token)),
            .bridgeOpen(BridgeOpen(
                streamID: 9, targetDeviceID: "mac-b", token: token, originDeviceID: "phone")),
            .bridgeData(BridgeData(streamID: 9, bytes: Data(repeating: 7, count: 300))),
            .bridgeClose(BridgeClose(streamID: 9, reason: .unreachable)),
        ]
        for msg in messages {
            let decoded = try roundTrip(msg)
            #expect(ProtocolJSON.tag(of: decoded) == ProtocolJSON.tag(of: msg))
            #expect(try canonical(decoded) == canonical(msg))
        }
    }

    @Test func hostRepliesRoundTrip() throws {
        let messages: [HostMsg] = [
            .bridgeOfferReply(BridgeOfferReply(token: token, accepted: true)),
            .bridgeOpened(BridgeOpened(streamID: 4)),
            .bridgeData(BridgeData(streamID: 4, bytes: Data([1, 2]))),
            .bridgeClosed(BridgeClose(streamID: 4, reason: .peerGone)),
        ]
        for msg in messages {
            let decoded = try roundTrip(msg)
            #expect(ProtocolJSON.tag(of: decoded) == ProtocolJSON.tag(of: msg))
            #expect(try canonical(decoded) == canonical(msg))
        }
    }

    @Test func anOpenWithoutAnOriginOmitsTheKey() throws {
        let json = try JSONEncoder().encode(
            ClientMsg.bridgeOpen(BridgeOpen(streamID: 1, targetDeviceID: "mac-b", token: token)))
        #expect(!String(decoding: json, as: UTF8.self).contains("originDeviceID"))
    }

    @Test func anUnknownCloseReasonReadsAsError() throws {
        let json = Data(#"{"t":"bridgeClosed","bridge":{"streamID":2,"reason":"someFutureReason"}}"#.utf8)
        let decoded = try JSONDecoder().decode(HostMsg.self, from: json)
        guard case .bridgeClosed(let close) = decoded else {
            Issue.record("expected bridgeClosed, got \(decoded)")
            return
        }
        #expect(close == BridgeClose(streamID: 2, reason: .error))
    }

    @Test func anOfferReplyReasonIsBounded() {
        let reply = BridgeOfferReply(token: token, accepted: false, reason: String(repeating: "r", count: 999))
        #expect(reply.reason?.count == BridgeLimits.maxReasonLength)
    }

    @Test func canBridgeIsEncodedOnlyWhenTrue() throws {
        let off = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [])
        let on = WireCapabilities(canModifyToolInput: false, allowAlwaysScopes: [], canBridge: true)
        #expect(!String(decoding: try JSONEncoder().encode(off), as: UTF8.self).contains("canBridge"))
        let decoded = try JSONDecoder().decode(
            WireCapabilities.self, from: JSONEncoder().encode(on))
        #expect(decoded.canBridge)
        #expect(try JSONDecoder().decode(
            WireCapabilities.self, from: JSONEncoder().encode(off)).canBridge == false)
    }

    @Test func bridgedOutcomesNameTheBridge() {
        let ok = DirectAttemptOutcome(
            role: .client, attempt: 1, elapsedSeconds: 0.4, bridgeDeviceID: "abcdef0123456789",
            result: .bridged)
        #expect(ok.succeeded)
        #expect(ok.summary == "Bridged via abcdef01")
        #expect(ok.summary(bridgeName: "Studio") == "Bridged via Studio")
        #expect(ok.logFields.contains("result=bridged"))
        #expect(ok.logFields.contains("via=abcdef01"))
        let failed = DirectAttemptOutcome(
            role: .client, attempt: 2, elapsedSeconds: 10, bridgeDeviceID: "abcdef0123456789",
            result: .failed(.noGo))
        #expect(failed.summary(bridgeName: "Studio")
            == "Bridge via Studio failed: the peer never confirmed the switch")
    }
}
