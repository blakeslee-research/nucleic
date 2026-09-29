import Foundation

/// Live views: a host-produced, credit-flow-controlled stream of frames a remote renders as a
/// panel (docs/REMOTE_LIVE_VIEWS.md §4). Hydrangea is schema-blind here exactly as it is for app
/// messages — `namespace` names the producer, and `params`/`body`/`blob` belong to it. The only
/// semantic the mux reads is `LiveViewFrameMode`, which is what lets it coalesce frames under
/// congestion without knowing what they mean.
///
/// Every client verb is sent only to a host whose Welcome advertised
/// `WireCapabilities.canServeLiveViews` (an older host throws on the unknown `ClientMsg` tag), and
/// the host pushes only to a client whose Hello advertised
/// `WireClientCapabilities.canReceiveLiveViews`.
public enum LiveViewLimits {
    /// Open views per connection; the next open is answered `viewClosed(.tooManyViews)`.
    public static let maxViewsPerConnection = 8
    /// The credit window a client may request is clamped into this range.
    public static let windowRange = 1...8
    /// Largest `blob` one frame may carry. A producer that needs more splits the payload.
    public static let maxFrameBlobBytes = 2 * 1024 * 1024
    /// Largest `blob` one input may carry.
    public static let maxInputBlobBytes = 1024 * 1024
    /// Inputs queued but not yet applied per view; the next is rejected `busy`.
    public static let maxPendingInputs = 64
    /// UTF-8 byte ceiling for `epoch` and for `viewID`.
    public static let maxEpochBytes = 64
    public static let maxViewIDBytes = 128
}

/// How a frame relates to the view's earlier frames. Raw-string backed; an unknown mode decodes as
/// `.replace`, the one reading that can never corrupt held state.
public enum LiveViewFrameMode: String, Sendable, Codable, Equatable, CaseIterable {
    /// Supersedes every earlier frame of the view. Queued behind congestion, it drops them.
    case replace
    /// A delta onto held state. Never dropped on its own; overflow discards the pending run and
    /// asks the producer for a fresh `replace`.
    case append
    /// Not view state (a save result, an input rejection). Never coalesced or dropped.
    case event

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = LiveViewFrameMode(rawValue: raw) ?? .replace
    }
}

/// Why the host closed a view. Raw-string backed; an unknown reason decodes as `.error`.
public enum LiveViewCloseReason: String, Sendable, Codable, Equatable, CaseIterable {
    /// A one-shot view delivered its answer.
    case complete
    /// No producer serves the namespace here.
    case unsupported
    /// The peer's scope is below the namespace's floor.
    case forbidden
    /// The addressed session or resource is not on this host.
    case notFound
    /// The owning host tore the producer down.
    case ownerGone
    case tooManyViews
    case budget
    /// A second open reused this `viewID`.
    case replaced
    case error

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = LiveViewCloseReason(rawValue: raw) ?? .error
    }
}

/// The last position a client consumed, carried on a re-open so a producer that still holds the
/// same `epoch` can continue with deltas instead of a fresh snapshot.
public struct LiveViewResume: Sendable, Codable, Equatable {
    public let epoch: String
    public let afterSeq: UInt64

    public init(epoch: String, afterSeq: UInt64) {
        self.epoch = epoch
        self.afterSeq = afterSeq
    }
}

public struct LiveViewOpen: Sendable, Codable, Equatable {
    /// Client-chosen, unique per connection. Reusing a live one replaces that view.
    public let viewID: String
    /// Lower-case reverse-DNS, the same grammar as an app-message namespace.
    public let namespace: String
    /// Routing and authorization hint; nil for a host-wide view.
    public let sessionID: SessionID?
    public let params: JSONValue
    public let resume: LiveViewResume?
    /// Frames the client will hold un-acked. The host clamps it into `LiveViewLimits.windowRange`.
    public let window: Int
    /// Open without sending frames yet (a prefetch). Omitted ⇒ `false`.
    public let paused: Bool

    public init(
        viewID: String, namespace: String, sessionID: SessionID? = nil,
        params: JSONValue = .null, resume: LiveViewResume? = nil, window: Int = 4,
        paused: Bool = false
    ) {
        self.viewID = viewID
        self.namespace = namespace
        self.sessionID = sessionID
        self.params = params
        self.resume = resume
        self.window = window
        self.paused = paused
    }

    private enum CodingKeys: String, CodingKey {
        case viewID, namespace, sessionID, params, resume, window, paused
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.viewID = try c.decode(String.self, forKey: .viewID)
        self.namespace = try c.decode(String.self, forKey: .namespace)
        self.sessionID = try c.decodeIfPresent(SessionID.self, forKey: .sessionID)
        self.params = try c.decodeIfPresent(JSONValue.self, forKey: .params) ?? .null
        self.resume = try c.decodeIfPresent(LiveViewResume.self, forKey: .resume)
        self.window = try c.decode(Int.self, forKey: .window)
        self.paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(viewID, forKey: .viewID)
        try c.encode(namespace, forKey: .namespace)
        try c.encodeIfPresent(sessionID, forKey: .sessionID)
        try c.encode(params, forKey: .params)
        try c.encodeIfPresent(resume, forKey: .resume)
        try c.encode(window, forKey: .window)
        if paused { try c.encode(true, forKey: .paused) }
    }
}

/// Changes a live view's parameters or pause state. A nil field is left unchanged.
public struct LiveViewUpdate: Sendable, Codable, Equatable {
    public let viewID: String
    public let params: JSONValue?
    public let paused: Bool?

    public init(viewID: String, params: JSONValue? = nil, paused: Bool? = nil) {
        self.viewID = viewID
        self.params = params
        self.paused = paused
    }
}

/// Client input into a view (keystrokes, a resize, a save). Control scope. `inputSeq` is per view,
/// client-assigned and monotonic; the host applies inputs in order and ignores a seq it has
/// already applied, so a replay after reconnect is harmless.
public struct LiveViewInput: Sendable, Codable, Equatable {
    public let viewID: String
    public let inputSeq: UInt64
    public let body: JSONValue
    public let blob: Data?

    public init(viewID: String, inputSeq: UInt64, body: JSONValue, blob: Data? = nil) {
        self.viewID = viewID
        self.inputSeq = inputSeq
        self.body = body
        self.blob = blob
    }

    private enum CodingKeys: String, CodingKey { case viewID, inputSeq, body, blob }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        viewID = try c.decode(String.self, forKey: .viewID)
        inputSeq = try c.decode(UInt64.self, forKey: .inputSeq)
        body = try c.decode(JSONValue.self, forKey: .body)
        blob = try c.decodeIfPresent(CBORByteString.self, forKey: .blob)?.data
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(viewID, forKey: .viewID)
        try c.encode(inputSeq, forKey: .inputSeq)
        try c.encode(body, forKey: .body)
        try c.encodeIfPresent(blob.map(CBORByteString.init), forKey: .blob)
    }
}

/// Credit returned to the host: every frame of `viewID` through `throughSeq` has been consumed.
public struct LiveViewAck: Sendable, Codable, Equatable {
    public struct Item: Sendable, Codable, Equatable {
        public let viewID: String
        public let throughSeq: UInt64

        public init(viewID: String, throughSeq: UInt64) {
            self.viewID = viewID
            self.throughSeq = throughSeq
        }
    }

    public let acks: [Item]

    public init(acks: [Item]) { self.acks = acks }
}

public struct LiveViewClose: Sendable, Codable, Equatable {
    public let viewID: String

    public init(viewID: String) { self.viewID = viewID }
}

public struct LiveViewFrame: Sendable, Codable, Equatable {
    public let viewID: String
    /// Per view, host-assigned, strictly increasing for the view's lifetime. Not contiguous: a
    /// frame superseded by a later `replace` before it was sent leaves a gap.
    public let seq: UInt64
    /// Producer-defined continuity token; a change means held state no longer applies.
    public let epoch: String
    public let mode: LiveViewFrameMode
    /// A small namespace-owned header.
    public let body: JSONValue
    /// Bulk bytes. A CBOR byte string on the wire (`CBORByteString`), so no per-byte overhead.
    public let blob: Data?

    public init(
        viewID: String, seq: UInt64, epoch: String, mode: LiveViewFrameMode,
        body: JSONValue = .null, blob: Data? = nil
    ) {
        self.viewID = viewID
        self.seq = seq
        self.epoch = epoch
        self.mode = mode
        self.body = body
        self.blob = blob
    }

    private enum CodingKeys: String, CodingKey { case viewID, seq, epoch, mode, body, blob }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        viewID = try c.decode(String.self, forKey: .viewID)
        seq = try c.decode(UInt64.self, forKey: .seq)
        epoch = try c.decode(String.self, forKey: .epoch)
        mode = try c.decode(LiveViewFrameMode.self, forKey: .mode)
        body = try c.decode(JSONValue.self, forKey: .body)
        blob = try c.decodeIfPresent(CBORByteString.self, forKey: .blob)?.data
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(viewID, forKey: .viewID)
        try c.encode(seq, forKey: .seq)
        try c.encode(epoch, forKey: .epoch)
        try c.encode(mode, forKey: .mode)
        try c.encode(body, forKey: .body)
        try c.encodeIfPresent(blob.map(CBORByteString.init), forKey: .blob)
    }

    /// Wire bytes the frame costs against the byte budget, to a close approximation.
    public var approximateByteCount: Int {
        (blob?.count ?? 0) + viewID.utf8.count + epoch.utf8.count + 48
    }
}

/// Every frame the host had ready at one flush, possibly spanning several views.
public struct LiveViewFrameBatch: Sendable, Codable, Equatable {
    public let frames: [LiveViewFrame]

    public init(frames: [LiveViewFrame]) { self.frames = frames }
}

public struct LiveViewClosed: Sendable, Codable, Equatable {
    public let viewID: String
    public let reason: LiveViewCloseReason

    public init(viewID: String, reason: LiveViewCloseReason) {
        self.viewID = viewID
        self.reason = reason
    }
}

/// The class of path a connection currently rides, handed to producers so they can pick a tier.
/// A relay→direct upgrade raises it mid-view; a failback lowers it again.
public struct LiveViewPath: Sendable, Equatable {
    public enum PathClass: String, Sendable, Equatable {
        /// LAN, tailnet, or an upgraded direct path.
        case local
        /// The Hydrangea Relay: metered and shared, so producers drop to their lowest tier.
        case relayed
    }

    public let pathClass: PathClass
    /// The connection-wide byte budget every view shares; nil is unlimited.
    public let budgetBytesPerSecond: Int?

    public init(pathClass: PathClass, budgetBytesPerSecond: Int?) {
        self.pathClass = pathClass
        self.budgetBytesPerSecond = budgetBytesPerSecond
    }

    public static let lan = LiveViewPath(pathClass: .local, budgetBytesPerSecond: nil)
    public static let wideArea = LiveViewPath(
        pathClass: .local, budgetBytesPerSecond: 8 * 1024 * 1024)
    public static let relayed = LiveViewPath(pathClass: .relayed, budgetBytesPerSecond: 64 * 1024)

    /// The budget for a transport. An unidentified channel (an in-memory test pipe) is unlimited.
    public static func forTransport(_ transport: SyncTransportHint?) -> LiveViewPath {
        switch transport {
        case .lan, nil: .lan
        case .tailnet, .direct: .wideArea
        case .relay: .relayed
        }
    }
}

/// How a live view ended, as seen by a client consuming its frames.
public struct LiveViewTerminated: Error, Sendable, Equatable {
    /// The host's reason; nil when the connection dropped before the host said anything.
    public let reason: LiveViewCloseReason?

    public init(reason: LiveViewCloseReason?) { self.reason = reason }
}
