import Foundation

/// Bridged direct (hydrangea/docs/HYDRANGEA_BRIDGED_DIRECT_PLAN.md §3): a client C that reaches
/// Mac A over a non-relay path carries another leg of its relay session with Mac B through A.
/// A copies opaque bytes (C↔B Noise ciphertext in the multipath mux's direct-leg framing); it
/// never reads them. The leg plugs into B's `MultipathFrameChannel` like a punched one, so the
/// mux's authenticated probe, SWITCH and lossless RESYNC fallback to the relay all apply.
///
/// Flow (every message inside an existing Noise session):
/// 1. C → B, on the C↔B relay session: `ClientMsg.bridgeOffer` naming the bridge and a token.
///    B answers `HostMsg.bridgeOfferReply`.
/// 2. C → A: `ClientMsg.bridgeOpen` (stream id, target B, token).
/// 3. A → B, on A's own non-relay session to B: `ClientMsg.bridgeOpen` with `originDeviceID` C.
///    B matches the token to C's session and attaches the stream; `HostMsg.bridgeOpened` comes
///    back to A, which relays it to C.
/// 4. Bytes: `ClientMsg.bridgeData` upstream, `HostMsg.bridgeData` downstream, per stream.
/// 5. `bridgeClose` / `bridgeClosed` from any party ends the stream; the mux fails back.
///
/// Every verb is sent only to a host whose Welcome advertised `WireCapabilities.canBridge`.
public enum BridgeLimits {
    /// The token's length: 16 random bytes, like a punch token.
    public static let tokenLength = 16
    /// Bridge streams one connection may hold open at once (as opener or as bridge).
    public static let maxStreamsPerConnection = 16
    /// Bytes a bridge may hold queued toward either side of one stream before it closes the
    /// stream with `.overflow` (the mux then fails back to the relay without losing anything).
    public static let maxBufferedBytes = 8 * 1024 * 1024
    /// Largest `bytes` one `bridgeData` may carry.
    public static let maxDataBytes = 4 * 1024 * 1024
    /// How long a target keeps an accepted offer waiting for the bridge's `bridgeOpen`.
    public static let offerLifetime: Duration = .seconds(30)
    /// The longest close reason kept.
    public static let maxReasonLength = 120
}

/// The bridging switch: on by default; `NUCLEIC_BRIDGE=off` (env) or `nucleic.sync.bridge =
/// "off"` (defaults) turns bridging off on its own. The direct-path kill switch
/// (`DirectPathSetting`) turns it off too, since a bridged leg rides the same mux.
public enum BridgePathSetting {
    public static let envKey = "NUCLEIC_BRIDGE"
    public static let defaultsKey = "nucleic.sync.bridge"

    public static func enabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard DirectPathSetting.enabled(environment: environment, defaults: defaults) else {
            return false
        }
        let raw = environment[envKey] ?? defaults.string(forKey: defaultsKey)
        switch raw?.lowercased() {
        case "off", "0", "false", "no": return false
        default: return true
        }
    }
}

/// C → B: "I will try to reach you through `bridgeDeviceID`; match the stream that arrives
/// carrying `token` to this session."
public struct BridgeOffer: Sendable, Codable, Equatable {
    public let bridgeDeviceID: String
    public let token: Data

    public init(bridgeDeviceID: String, token: Data) {
        self.bridgeDeviceID = bridgeDeviceID
        self.token = token
    }
}

/// B → C: whether the offer was accepted. A refusal carries a short reason.
public struct BridgeOfferReply: Sendable, Codable, Equatable {
    public let token: Data
    public let accepted: Bool
    public let reason: String?

    public init(token: Data, accepted: Bool, reason: String? = nil) {
        self.token = token
        self.accepted = accepted
        self.reason = reason.map { String($0.prefix(BridgeLimits.maxReasonLength)) }
    }
}

/// Open one bridge stream. From C to A, `targetDeviceID` names B and `originDeviceID` is
/// absent (A knows who C is). From A to B, A fills `originDeviceID` with C's device id; B
/// checks it against the session that registered `token`. The token is routing, not
/// authentication: the mux's probe under the C↔B binding key is what proves the path.
public struct BridgeOpen: Sendable, Codable, Equatable {
    /// Chosen by the opener, unique among its open streams on this connection.
    public let streamID: UInt64
    public let targetDeviceID: String
    public let token: Data
    public let originDeviceID: String?

    public init(streamID: UInt64, targetDeviceID: String, token: Data, originDeviceID: String? = nil) {
        self.streamID = streamID
        self.targetDeviceID = targetDeviceID
        self.token = token
        self.originDeviceID = originDeviceID
    }
}

/// The far end accepted the stream: bytes may flow.
public struct BridgeOpened: Sendable, Codable, Equatable {
    public let streamID: UInt64

    public init(streamID: UInt64) {
        self.streamID = streamID
    }
}

/// One chunk of a bridge stream, in order. Upstream it is a `ClientMsg`, downstream a `HostMsg`.
public struct BridgeData: Sendable, Codable, Equatable {
    public let streamID: UInt64
    public let bytes: Data

    public init(streamID: UInt64, bytes: Data) {
        self.streamID = streamID
        self.bytes = bytes
    }
}

/// Why a bridge stream ended. Raw-string backed; an unknown reason decodes as `.error`.
public enum BridgeCloseReason: String, Sendable, Codable, Equatable, CaseIterable {
    /// The opener is done with it.
    case complete
    /// The bridge or target refused it (bridging off, guest, too many streams, no such offer).
    case refused
    /// The bridge has no usable non-relay link to the target.
    case unreachable
    /// The bridge's per-stream buffer filled.
    case overflow
    /// The connection on the other side of the bridge went away.
    case peerGone
    case error

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = BridgeCloseReason(rawValue: raw) ?? .error
    }
}

/// Close one bridge stream (either direction).
public struct BridgeClose: Sendable, Codable, Equatable {
    public let streamID: UInt64
    public let reason: BridgeCloseReason

    public init(streamID: UInt64, reason: BridgeCloseReason) {
        self.streamID = streamID
        self.reason = reason
    }
}

/// What a client's connection receives about bridges, delivered through
/// `SyncClient.setBridgeSink` rather than the general event stream (like lane frames: only the
/// bridge machinery reads them, and every exhaustive `Event` switch would otherwise grow).
public enum BridgeClientEvent: Sendable, Equatable {
    case offerReply(BridgeOfferReply)
    case opened(BridgeOpened)
    case data(BridgeData)
    case closed(BridgeClose)
}
