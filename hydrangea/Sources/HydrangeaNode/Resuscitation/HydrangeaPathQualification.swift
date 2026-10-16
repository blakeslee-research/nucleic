import Foundation
import HydrangeaMesh
import HydrangeaProtocol

/// Thresholds for the low-latency detection tier (platform plan B4). The numbers are
/// proposals, not measurements: the owner's F4 LAN runs replace them. Omitted from the node
/// configuration while they equal these defaults, so existing configuration bytes hold.
public struct HydrangeaSubSecondParameters: Codable, Sendable, Equatable {
    /// Heartbeat period on a qualified direct path.
    public var heartbeatMilliseconds: Int
    /// Consecutive unanswered heartbeat slots that mark the owner suspect.
    public var missTolerance: Int
    /// A path qualifies while the p99 round trip over the window stays at or under this. A lost
    /// heartbeat counts as an infinite round trip, so more than 1% loss fails it too.
    public var maxP99RTTMilliseconds: Double
    /// Mean absolute difference between consecutive round trips, over the window.
    public var maxJitterMilliseconds: Double
    /// Sustained measurement a path needs before it qualifies.
    public var qualificationWindowSeconds: Double
    /// B6's second-path confirmation: how long after the owner turns suspect the winner asks the
    /// relay whether the owner still holds its room. An absence inside it promotes at once; with
    /// none, the session waits out the general tier's debounce on the silent path instead.
    public var confirmationWindowMilliseconds: Int
    /// How often the winner asks the relay inside that window.
    public var relayConfirmationIntervalMilliseconds: Int

    public init(
        heartbeatMilliseconds: Int = 100, missTolerance: Int = 3,
        maxP99RTTMilliseconds: Double = 5, maxJitterMilliseconds: Double = 1,
        qualificationWindowSeconds: Double = 60,
        confirmationWindowMilliseconds: Int = 1000,
        relayConfirmationIntervalMilliseconds: Int = 250
    ) {
        self.heartbeatMilliseconds = max(heartbeatMilliseconds, 1)
        self.missTolerance = max(missTolerance, 1)
        self.maxP99RTTMilliseconds = maxP99RTTMilliseconds
        self.maxJitterMilliseconds = maxJitterMilliseconds
        self.qualificationWindowSeconds = qualificationWindowSeconds
        self.confirmationWindowMilliseconds = max(confirmationWindowMilliseconds, 0)
        self.relayConfirmationIntervalMilliseconds = max(relayConfirmationIntervalMilliseconds, 1)
    }

    private enum CodingKeys: String, CodingKey {
        case heartbeatMilliseconds, missTolerance, maxP99RTTMilliseconds
        case maxJitterMilliseconds, qualificationWindowSeconds
        case confirmationWindowMilliseconds, relayConfirmationIntervalMilliseconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HydrangeaSubSecondParameters()
        self.init(
            heartbeatMilliseconds: try c.decodeIfPresent(Int.self, forKey: .heartbeatMilliseconds)
                ?? d.heartbeatMilliseconds,
            missTolerance: try c.decodeIfPresent(Int.self, forKey: .missTolerance) ?? d.missTolerance,
            maxP99RTTMilliseconds: try c.decodeIfPresent(Double.self, forKey: .maxP99RTTMilliseconds)
                ?? d.maxP99RTTMilliseconds,
            maxJitterMilliseconds: try c.decodeIfPresent(Double.self, forKey: .maxJitterMilliseconds)
                ?? d.maxJitterMilliseconds,
            qualificationWindowSeconds: try c.decodeIfPresent(
                Double.self, forKey: .qualificationWindowSeconds) ?? d.qualificationWindowSeconds,
            confirmationWindowMilliseconds: try c.decodeIfPresent(
                Int.self, forKey: .confirmationWindowMilliseconds)
                ?? d.confirmationWindowMilliseconds,
            relayConfirmationIntervalMilliseconds: try c.decodeIfPresent(
                Int.self, forKey: .relayConfirmationIntervalMilliseconds)
                ?? d.relayConfirmationIntervalMilliseconds)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let d = HydrangeaSubSecondParameters()
        if heartbeatMilliseconds != d.heartbeatMilliseconds {
            try c.encode(heartbeatMilliseconds, forKey: .heartbeatMilliseconds)
        }
        if missTolerance != d.missTolerance { try c.encode(missTolerance, forKey: .missTolerance) }
        if maxP99RTTMilliseconds != d.maxP99RTTMilliseconds {
            try c.encode(maxP99RTTMilliseconds, forKey: .maxP99RTTMilliseconds)
        }
        if maxJitterMilliseconds != d.maxJitterMilliseconds {
            try c.encode(maxJitterMilliseconds, forKey: .maxJitterMilliseconds)
        }
        if qualificationWindowSeconds != d.qualificationWindowSeconds {
            try c.encode(qualificationWindowSeconds, forKey: .qualificationWindowSeconds)
        }
        if confirmationWindowMilliseconds != d.confirmationWindowMilliseconds {
            try c.encode(confirmationWindowMilliseconds, forKey: .confirmationWindowMilliseconds)
        }
        if relayConfirmationIntervalMilliseconds != d.relayConfirmationIntervalMilliseconds {
            try c.encode(
                relayConfirmationIntervalMilliseconds,
                forKey: .relayConfirmationIntervalMilliseconds)
        }
    }

    var interval: TimeInterval { Double(heartbeatMilliseconds) / 1000 }
    /// Silence that equals `missTolerance` heartbeat slots without an answer.
    var silenceBudget: TimeInterval { interval * Double(missTolerance) }
    var confirmationWindow: TimeInterval { Double(confirmationWindowMilliseconds) / 1000 }
    var relayConfirmationInterval: TimeInterval {
        Double(relayConfirmationIntervalMilliseconds) / 1000
    }
}

/// One heartbeat slot on a direct path, stamped on the node clock.
public struct HydrangeaHeartbeatSample: Sendable, Equatable {
    public var at: Date
    /// Nil: the slot passed with no answer.
    public var rttMilliseconds: Double?

    public init(at: Date, rttMilliseconds: Double?) {
        self.at = at
        self.rttMilliseconds = rttMilliseconds
    }
}

/// What the heartbeat sampler knows about one direct (LAN or wired) path to a peer. A relay or
/// tailnet path is never reported; a path that stops being direct is reported with `direct: false`.
public struct HydrangeaPathEvidence: Sendable, Equatable {
    public var peerDeviceID: String
    /// Samples recorded since the previous drain, oldest first. May be empty.
    public var samples: [HydrangeaHeartbeatSample]
    public var direct: Bool
    /// `powerSource` from the two ends' B1 presence. Absent or unknown means not qualified.
    public var localPower: HydrangeaPowerSource?
    public var peerPower: HydrangeaPowerSource?

    public init(
        peerDeviceID: String, samples: [HydrangeaHeartbeatSample] = [], direct: Bool = true,
        localPower: HydrangeaPowerSource?, peerPower: HydrangeaPowerSource?
    ) {
        self.peerDeviceID = peerDeviceID
        self.samples = samples
        self.direct = direct
        self.localPower = localPower
        self.peerPower = peerPower
    }
}

/// Port between the mesh's heartbeat sampler and the monitor. The drill runner injects simulated
/// samples; production reads live pong timing.
public protocol HydrangeaPathSampleSource: Sendable {
    /// One entry per direct path currently or recently probed.
    func drain() async -> [HydrangeaPathEvidence]
}

/// Qualification for one path, on timestamps carried by the samples (the node clock).
///
/// A path qualifies after a sustained window with p99 RTT and jitter under the thresholds and
/// both ends on AC. It stays qualified through ordinary noise: it is disqualified only when the
/// window's p99 or jitter exceeds twice the threshold (a loss rate above 1% does that, since a
/// lost slot counts as infinite), when either end leaves AC (immediately, and the window is
/// discarded), or when the path stops being direct. Requalifying then needs a full clean window.
public struct HydrangeaPathQualifier: Sendable, Equatable {
    public enum Status: Sendable, Equatable {
        case unqualified
        case qualified
    }

    public let parameters: HydrangeaSubSecondParameters
    public private(set) var status: Status = .unqualified
    /// Of the last answered heartbeat: was the path qualified then?
    public private(set) var qualifiedAtLastReply = false
    public private(set) var lastReplyAt: Date?
    public private(set) var consecutiveMisses = 0
    private var window: [HydrangeaHeartbeatSample] = []
    private var observedSince: Date?
    private var lastSampleAt: Date?

    static let clockSlack: TimeInterval = 0.001

    public init(parameters: HydrangeaSubSecondParameters) { self.parameters = parameters }

    public var isQualified: Bool { status == .qualified }

    /// The median answered round trip over the window, or nil with no answers in it. B6's standby
    /// election ranks a closer peer first.
    public var medianRTTMilliseconds: Double? {
        let answered = window.compactMap(\.rttMilliseconds).sorted()
        guard !answered.isEmpty else { return nil }
        return answered[answered.count / 2]
    }

    /// The owner is suspect when a path that was qualified at its last answer has gone
    /// `missTolerance` heartbeat slots without one. Judged on silence, not on counted misses,
    /// so a sampler that stopped with its connection (a crashed peer) still raises it.
    public func isSuspect(at now: Date) -> Bool {
        guard qualifiedAtLastReply, let lastReplyAt else { return false }
        // `Date` carries about a tenth of a microsecond of noise at today's epoch; a millisecond
        // of slack keeps "exactly three slots" from flickering on arithmetic.
        return now.timeIntervalSince(lastReplyAt) >= parameters.silenceBudget - Self.clockSlack
    }

    public mutating func ingest(_ evidence: HydrangeaPathEvidence) {
        guard evidence.direct, evidence.localPower == .ac, evidence.peerPower == .ac else {
            discardWindow()
            qualifiedAtLastReply = false
            return
        }
        for sample in evidence.samples { ingest(sample) }
    }

    private mutating func discardWindow() {
        window.removeAll()
        observedSince = nil
        lastSampleAt = nil
        consecutiveMisses = 0
        status = .unqualified
    }

    private mutating func ingest(_ sample: HydrangeaHeartbeatSample) {
        // A gap in the stream (sampler stopped, connection replaced) breaks continuity.
        if let last = lastSampleAt,
           sample.at.timeIntervalSince(last) > max(1, parameters.interval * 5) {
            discardWindow()
        }
        lastSampleAt = sample.at
        if observedSince == nil { observedSince = sample.at }
        window.append(sample)
        let cutoff = sample.at.addingTimeInterval(-parameters.qualificationWindowSeconds)
        if let firstKept = window.firstIndex(where: { $0.at >= cutoff }), firstKept > 0 {
            window.removeFirst(firstKept)
        }
        if sample.rttMilliseconds == nil {
            consecutiveMisses += 1
        } else {
            consecutiveMisses = 0
        }
        status = evaluate(at: sample.at)
        if sample.rttMilliseconds != nil {
            lastReplyAt = sample.at
            qualifiedAtLastReply = status == .qualified
        }
    }

    private func evaluate(at now: Date) -> Status {
        let p99 = Self.p99(window)
        let jitter = Self.jitter(window)
        if status == .qualified {
            let broken = p99 > parameters.maxP99RTTMilliseconds * 2
                || jitter > parameters.maxJitterMilliseconds * 2
            return broken ? .unqualified : .qualified
        }
        guard let observedSince,
              now.timeIntervalSince(observedSince) >= parameters.qualificationWindowSeconds - Self.clockSlack
        else { return .unqualified }
        // The heartbeat must actually have run: a window that is mostly empty proves nothing.
        let expected = parameters.qualificationWindowSeconds / parameters.interval
        guard Double(window.count) >= expected * 0.9 else { return .unqualified }
        let ok = p99 <= parameters.maxP99RTTMilliseconds && jitter <= parameters.maxJitterMilliseconds
        return ok ? .qualified : .unqualified
    }

    /// 99th percentile over every slot; an unanswered slot ranks above every answer.
    static func p99(_ samples: [HydrangeaHeartbeatSample]) -> Double {
        guard !samples.isEmpty else { return .infinity }
        let answered = samples.compactMap(\.rttMilliseconds).sorted()
        let rank = Int((Double(samples.count) * 0.99).rounded(.up)) - 1
        return rank < answered.count ? answered[max(rank, 0)] : .infinity
    }

    static func jitter(_ samples: [HydrangeaHeartbeatSample]) -> Double {
        let answered = samples.compactMap(\.rttMilliseconds)
        guard answered.count > 1 else { return 0 }
        var total = 0.0
        for index in 1..<answered.count { total += abs(answered[index] - answered[index - 1]) }
        return total / Double(answered.count - 1)
    }
}

/// How a promotion was reached and how long the handoff took. Handoff is measured from the last
/// sign of the owner to the activated claim; first output from the new owner is a separate,
/// later figure (platform plan B6).
public struct HydrangeaResuscitationHandoff: Sendable, Equatable {
    public enum Tier: String, Sendable, Equatable { case general, subSecond }
    /// How the low-latency tier made sure a silent owner was gone before promoting (B6): the relay
    /// reported it absent inside the confirmation window, or nothing did and the silence outlasted
    /// the general tier's debounce. Nil for the general tier, whose relay check is its own.
    public enum Confirmation: String, Sendable, Equatable { case relayAbsent, debounce }
    public var tier: Tier
    public var confirmation: Confirmation?
    public var ownerLastSeenAt: Date?
    public var detectedAt: Date
    public var promotedAt: Date

    public init(
        tier: Tier, confirmation: Confirmation? = nil, ownerLastSeenAt: Date?, detectedAt: Date,
        promotedAt: Date
    ) {
        self.tier = tier
        self.confirmation = confirmation
        self.ownerLastSeenAt = ownerLastSeenAt
        self.detectedAt = detectedAt
        self.promotedAt = promotedAt
    }

    public var detection: TimeInterval? { ownerLastSeenAt.map { detectedAt.timeIntervalSince($0) } }
    public var handoff: TimeInterval? { ownerLastSeenAt.map { promotedAt.timeIntervalSince($0) } }
    public var reconstruction: TimeInterval { promotedAt.timeIntervalSince(detectedAt) }
}

public extension HydrangeaPathEvidence {
    /// Turns the mesh's buffered heartbeat samples into per-path evidence.
    static func drain(
        _ hub: PathHeartbeatHub, localPower: HydrangeaPowerSource?,
        peerPower: (String) -> HydrangeaPowerSource?
    ) -> [HydrangeaPathEvidence] {
        build(hub.drain(), localPower: localPower, peerPower: peerPower)
    }

    fileprivate static func build(
        _ drained: (samples: [PathHeartbeatSample], direct: [String: Bool]),
        localPower: HydrangeaPowerSource?, peerPower: (String) -> HydrangeaPowerSource?
    ) -> [HydrangeaPathEvidence] {
        let grouped = Dictionary(grouping: drained.samples, by: \.deviceID)
        return drained.direct.keys.sorted().map { deviceID in
            HydrangeaPathEvidence(
                peerDeviceID: deviceID,
                samples: (grouped[deviceID] ?? []).map {
                    HydrangeaHeartbeatSample(at: $0.at, rttMilliseconds: $0.rttMilliseconds)
                },
                direct: drained.direct[deviceID] ?? false,
                localPower: localPower, peerPower: peerPower(deviceID))
        }
    }
}

/// The production sample source: live pong timing from `PeerClient` (via the transport manager's
/// hub) plus the two ends' presence power. The power closures read the B1 presence fields, so a
/// card without `powerSource` yields nil and the path cannot qualify.
public struct HydrangeaMeshPathSampleSource: HydrangeaPathSampleSource {
    private let hub: PathHeartbeatHub
    private let localPower: @Sendable () async -> HydrangeaPowerSource?
    private let peerPower: @Sendable (String) async -> HydrangeaPowerSource?

    public init(
        hub: PathHeartbeatHub,
        localPower: @escaping @Sendable () async -> HydrangeaPowerSource?,
        peerPower: @escaping @Sendable (String) async -> HydrangeaPowerSource?
    ) {
        self.hub = hub
        self.localPower = localPower
        self.peerPower = peerPower
    }

    public func drain() async -> [HydrangeaPathEvidence] {
        let local = await localPower()
        let drained = hub.drain()
        var peers: [String: HydrangeaPowerSource] = [:]
        for deviceID in drained.direct.keys {
            if let power = await peerPower(deviceID) { peers[deviceID] = power }
        }
        return HydrangeaPathEvidence.build(drained, localPower: local, peerPower: { peers[$0] })
    }
}

/// The node's live sample source. The hub belongs to the committed transport generation, so it is
/// resolved at each drain: a restarted server swaps hubs without reinstalling the monitor.
struct HydrangeaNodePathSampleSource: HydrangeaPathSampleSource {
    let node: HydrangeaNode

    func drain() async -> [HydrangeaPathEvidence] {
        guard let source = await node.livePathSampleSource() else { return [] }
        return await source.drain()
    }
}

extension HydrangeaNode {
    /// `HydrangeaMeshPathSampleSource` over the committed transport manager's hub and the two
    /// ends' presence `powerSource`; nil while no server is committed.
    func livePathSampleSource() -> HydrangeaMeshPathSampleSource? {
        guard let server = currentCommittedServer() else { return nil }
        let local = serverDependencies.ownerDeviceIDProvider.value()
            .flatMap { runnerPresenceByHost[$0]?.powerSource }
        let peers = runnerPresenceByHost.compactMapValues(\.powerSource)
        return HydrangeaMeshPathSampleSource(
            hub: server.transports.pathHeartbeats,
            localPower: { local }, peerPower: { peers[$0] })
    }
}
