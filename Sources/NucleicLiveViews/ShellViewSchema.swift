import Foundation
import HydrangeaProtocol

// The wire schema of `com.nucleic.view.shell` and `com.nucleic.view.shell-payload`
// (docs/REMOTE_LIVE_VIEWS.md §6.1). NucleicProtocol-only, so the iPhone links exactly what the
// host encodes.
//
// Rows are **positional** CBOR arrays: a 1000-row tail repeats every field name a thousand times
// as a map, and those names were most of a small `exec` row. Every positional decoder tolerates
// fields it doesn't know past the end (a newer host) and treats absent trailing fields as nil (an
// older one), so fields are only ever appended.

/// What a shell view asks for. Rides the view's `params`; an update replaces it whole.
public struct ShellViewParams: Codable, Sendable, Equatable {
    /// The phone's default tail; a Mac asks for the ring's whole capacity.
    public static let phoneTail = 200
    public static let macTail = 1000
    public static let defaultPreviewHead = 160
    /// The most any request gets, whatever it asks for.
    public static let maxTail = 1000
    public static let maxPreviewHead = 4096

    /// Only this emitter's rows — the VM Monitor's embedded shell. The host filters, so a
    /// VM-only view never carries the agent's rows.
    public var environment: ShellViewEnvironmentRef?
    /// Only these kinds (`HydrashellEvent.Kind` raw values). Nil is every kind.
    public var kinds: [String]?
    /// How many of the newest rows a snapshot carries.
    public var tail: Int
    /// How many UTF-8 bytes of each preview ride inline; the rest is fetched on expand.
    public var previewHead: Int
    /// The viewer can inflate deflated blobs *and* wants them ("Optimize remote streaming").
    public var deflate: Bool

    public init(
        environment: ShellViewEnvironmentRef? = nil, kinds: [String]? = nil,
        tail: Int = ShellViewParams.macTail, previewHead: Int = ShellViewParams.defaultPreviewHead,
        deflate: Bool = LiveViewBlobCodec.canDeflate
    ) {
        self.environment = environment
        self.kinds = kinds
        self.tail = tail
        self.previewHead = previewHead
        self.deflate = deflate
    }

    /// Parse and clamp. Malformed params are the defaults rather than a refusal: every field
    /// has a sensible one, and a viewer that can't be understood still deserves rows.
    public init(json: JSONValue) {
        let parsed = (try? LiveViewJSON.decode(Self.self, from: json)) ?? Self()
        self = parsed
        tail = min(max(parsed.tail, 1), Self.maxTail)
        previewHead = min(max(parsed.previewHead, 0), Self.maxPreviewHead)
        deflate = parsed.deflate && LiveViewBlobCodec.canDeflate
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }

    enum CodingKeys: String, CodingKey {
        case environment, kinds, tail, previewHead, deflate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        environment = try c.decodeIfPresent(ShellViewEnvironmentRef.self, forKey: .environment)
        kinds = try c.decodeIfPresent([String].self, forKey: .kinds)
        tail = try c.decodeIfPresent(Int.self, forKey: .tail) ?? Self.macTail
        previewHead = try c.decodeIfPresent(Int.self, forKey: .previewHead)
            ?? Self.defaultPreviewHead
        deflate = try c.decodeIfPresent(Bool.self, forKey: .deflate) ?? false
    }
}

/// Names one emitter in params.
public struct ShellViewEnvironmentRef: Codable, Sendable, Hashable {
    public var kind: String
    public var id: String

    public init(kind: String, id: String) {
        self.kind = kind
        self.id = id
    }
}

/// One emitter, as the snapshot's environment table carries it. Rows name it by index.
public struct ShellViewEnvironment: Codable, Sendable, Hashable {
    public var kind: String
    public var id: String
    public var label: String

    public init(kind: String, id: String, label: String) {
        self.kind = kind
        self.id = id
        self.label = label
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        kind = try c.decode(String.self)
        id = try c.decode(String.self)
        label = try c.decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(kind)
        try c.encode(id)
        try c.encode(label)
    }
}

/// `HydrashellPipelineSlot` on the wire: `[id, index, length]`.
public struct ShellViewPipelineSlot: Codable, Sendable, Hashable {
    public var id: Int
    public var index: Int
    public var length: Int

    public init(id: Int, index: Int, length: Int) {
        self.id = id
        self.index = index
        self.length = length
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        id = try c.decode(Int.self)
        index = try c.decode(Int.self)
        length = try c.decode(Int.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(id)
        try c.encode(index)
        try c.encode(length)
    }
}

/// `HydrashellEvent.Details` on the wire: `[tag, fields…]`. A tag this build doesn't know
/// decodes as ``unknown`` rather than failing the whole frame; the row still has its summary.
public enum ShellViewDetails: Codable, Sendable, Equatable {
    case command(
        argv: [String], cwd: String, exitCode: Int, durationMs: Int?,
        pipeline: ShellViewPipelineSlot?)
    case directory(from: String, to: String)
    case environment(op: String, names: [String])
    case redirect(op: String, fd: Int, target: String?)
    case substitution
    case pipe(pipelineID: Int, fromIndex: Int, toIndex: Int, fromText: String, toText: String)
    case fallback(reason: String, input: String)
    case dropped(count: Int)
    case policy(lever: String, value: String, action: String, note: String)
    case unknown

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        switch try c.decode(Int.self) {
        case 0:
            self = .command(
                argv: try c.decode([String].self), cwd: try c.decode(String.self),
                exitCode: try c.decode(Int.self), durationMs: try c.optional(Int.self),
                pipeline: try c.optional(ShellViewPipelineSlot.self))
        case 1:
            self = .directory(from: try c.decode(String.self), to: try c.decode(String.self))
        case 2:
            self = .environment(op: try c.decode(String.self), names: try c.decode([String].self))
        case 3:
            self = .redirect(
                op: try c.decode(String.self), fd: try c.decode(Int.self),
                target: try c.optional(String.self))
        case 4:
            self = .substitution
        case 5:
            self = .pipe(
                pipelineID: try c.decode(Int.self), fromIndex: try c.decode(Int.self),
                toIndex: try c.decode(Int.self), fromText: try c.decode(String.self),
                toText: try c.decode(String.self))
        case 6:
            self = .fallback(reason: try c.decode(String.self), input: try c.decode(String.self))
        case 7:
            self = .dropped(count: try c.decode(Int.self))
        case 8:
            self = .policy(
                lever: try c.decode(String.self), value: try c.decode(String.self),
                action: try c.decode(String.self), note: try c.decode(String.self))
        default:
            self = .unknown
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        switch self {
        case .command(let argv, let cwd, let exitCode, let durationMs, let pipeline):
            try c.encode(0)
            try c.encode(argv)
            try c.encode(cwd)
            try c.encode(exitCode)
            try c.encodeOptional(durationMs)
            try c.encodeOptional(pipeline)
        case .directory(let from, let to):
            try c.encode(1)
            try c.encode(from)
            try c.encode(to)
        case .environment(let op, let names):
            try c.encode(2)
            try c.encode(op)
            try c.encode(names)
        case .redirect(let op, let fd, let target):
            try c.encode(3)
            try c.encode(op)
            try c.encode(fd)
            try c.encodeOptional(target)
        case .substitution:
            try c.encode(4)
        case .pipe(let pipelineID, let fromIndex, let toIndex, let fromText, let toText):
            try c.encode(5)
            try c.encode(pipelineID)
            try c.encode(fromIndex)
            try c.encode(toIndex)
            try c.encode(fromText)
            try c.encode(toText)
        case .fallback(let reason, let input):
            try c.encode(6)
            try c.encode(reason)
            try c.encode(input)
        case .dropped(let count):
            try c.encode(7)
            try c.encode(count)
        case .policy(let lever, let value, let action, let note):
            try c.encode(8)
            try c.encode(lever)
            try c.encode(value)
            try c.encode(action)
            try c.encode(note)
        case .unknown:
            try c.encode(-1)
        }
    }
}

/// One hydrashell row. `seq` is the owner's row identity for this launch: a later row with the
/// same `seq` replaces the earlier one in place (a running command finishing).
public struct ShellViewRow: Codable, Sendable, Equatable, Identifiable {
    public var seq: UInt64
    /// Milliseconds since 1970.
    public var atMs: Int64
    /// Index into the view's environment table.
    public var environment: Int
    /// Index into the view's shell-ID table.
    public var shell: Int
    /// `HydrashellEvent.Kind` raw value.
    public var kind: String
    public var summary: String
    public var detail: String?
    public var details: ShellViewDetails
    /// The first `previewHead` bytes of the preview, cut on a character boundary.
    public var previewHead: String?
    /// The owner holds more preview than `previewHead`: expanding fetches it.
    public var previewMore: Bool
    public var bytes: Int?
    /// The owner's preview is itself only the head of the payload.
    public var truncated: Bool
    public var hash: String?
    public var isRunning: Bool

    public var id: UInt64 { seq }

    public init(
        seq: UInt64, atMs: Int64, environment: Int, shell: Int, kind: String, summary: String,
        detail: String? = nil, details: ShellViewDetails, previewHead: String? = nil,
        previewMore: Bool = false, bytes: Int? = nil, truncated: Bool = false,
        hash: String? = nil, isRunning: Bool = false
    ) {
        self.seq = seq
        self.atMs = atMs
        self.environment = environment
        self.shell = shell
        self.kind = kind
        self.summary = summary
        self.detail = detail
        self.details = details
        self.previewHead = previewHead
        self.previewMore = previewMore
        self.bytes = bytes
        self.truncated = truncated
        self.hash = hash
        self.isRunning = isRunning
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        seq = try c.decode(UInt64.self)
        atMs = try c.decode(Int64.self)
        environment = try c.decode(Int.self)
        shell = try c.decode(Int.self)
        kind = try c.decode(String.self)
        summary = try c.decode(String.self)
        detail = try c.optional(String.self)
        details = try c.decode(ShellViewDetails.self)
        previewHead = try c.optional(String.self)
        previewMore = try c.optional(Bool.self) ?? false
        bytes = try c.optional(Int.self)
        truncated = try c.optional(Bool.self) ?? false
        hash = try c.optional(String.self)
        isRunning = try c.optional(Bool.self) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(seq)
        try c.encode(atMs)
        try c.encode(environment)
        try c.encode(shell)
        try c.encode(kind)
        try c.encode(summary)
        try c.encodeOptional(detail)
        try c.encode(details)
        try c.encodeOptional(previewHead)
        try c.encode(previewMore)
        try c.encodeOptional(bytes)
        try c.encode(truncated)
        try c.encodeOptional(hash)
        try c.encode(isRunning)
    }

    /// The head of `preview` that fits in `limit` UTF-8 bytes, cut on a character boundary, and
    /// whether anything was cut.
    public static func head(of preview: String?, limit: Int) -> (head: String?, more: Bool) {
        guard let preview, !preview.isEmpty else { return (nil, false) }
        let utf8 = preview.utf8
        guard utf8.count > limit else { return (preview, false) }
        guard limit > 0 else { return (nil, true) }
        var end = utf8.index(utf8.startIndex, offsetBy: limit)
        // Back off to a scalar boundary; `String(_:)` over a mid-scalar slice would repair it
        // with U+FFFD, which a viewer would render as garbage at the cut.
        while end > utf8.startIndex, UTF8.isContinuation(utf8[end]) {
            end = utf8.index(before: end)
        }
        let head = String(preview[..<end])
        return (head.isEmpty ? nil : head, true)
    }
}

/// What hydrashell saw running as one stage of a pipeline:
/// `[shell, pipelineID, index, command, exitCode, length]`. Sent with a snapshot for the pipe
/// rows it holds; a viewer indexes later ones itself from the stage-stamped `exec` rows.
public struct ShellViewStage: Codable, Sendable, Equatable {
    public var shell: Int
    public var pipelineID: Int
    public var index: Int
    public var command: String
    public var exitCode: Int
    public var length: Int

    public init(
        shell: Int, pipelineID: Int, index: Int, command: String, exitCode: Int, length: Int
    ) {
        self.shell = shell
        self.pipelineID = pipelineID
        self.index = index
        self.command = command
        self.exitCode = exitCode
        self.length = length
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        shell = try c.decode(Int.self)
        pipelineID = try c.decode(Int.self)
        index = try c.decode(Int.self)
        command = try c.decode(String.self)
        exitCode = try c.decode(Int.self)
        length = try c.decode(Int.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(shell)
        try c.encode(pipelineID)
        try c.encode(index)
        try c.encode(command)
        try c.encode(exitCode)
        try c.encode(length)
    }
}

/// Rows a coalescing window dropped because the burst outran its cap: `[count, fromSeq, toSeq]`.
/// The viewer shows "‹count› rows skipped while streaming"; a resync fetches the newest tail.
public struct ShellViewGap: Codable, Sendable, Equatable {
    public var count: Int
    public var fromSeq: UInt64
    public var toSeq: UInt64

    public init(count: Int, fromSeq: UInt64, toSeq: UInt64) {
        self.count = count
        self.fromSeq = fromSeq
        self.toSeq = toSeq
    }

    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        count = try c.decode(Int.self)
        fromSeq = try c.decode(UInt64.self)
        toSeq = try c.decode(UInt64.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(count)
        try c.encode(fromSeq)
        try c.encode(toSeq)
    }
}

/// The whole view, sent as a `replace`. Starts both intern tables afresh.
public struct ShellViewSnapshot: Codable, Sendable, Equatable {
    public static let kind = "snapshot"

    public var environments: [ShellViewEnvironment]
    public var shells: [String]
    /// Oldest first.
    public var rows: [ShellViewRow]
    /// Lifetime per-kind counts (`HydrashellEvent.Kind` raw value → count), absolute.
    public var totals: [String: Int]
    public var stages: [ShellViewStage]

    public init(
        environments: [ShellViewEnvironment] = [], shells: [String] = [],
        rows: [ShellViewRow] = [], totals: [String: Int] = [:], stages: [ShellViewStage] = []
    ) {
        self.environments = environments
        self.shells = shells
        self.rows = rows
        self.totals = totals
        self.stages = stages
    }

    enum CodingKeys: String, CodingKey {
        case environments = "e", shells = "s", rows = "r", totals = "t", stages = "p"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        environments = try c.decodeIfPresent([ShellViewEnvironment].self, forKey: .environments) ?? []
        shells = try c.decodeIfPresent([String].self, forKey: .shells) ?? []
        rows = try c.decodeIfPresent([ShellViewRow].self, forKey: .rows) ?? []
        totals = try c.decodeIfPresent([String: Int].self, forKey: .totals) ?? [:]
        stages = try c.decodeIfPresent([ShellViewStage].self, forKey: .stages) ?? []
    }
}

/// What changed since the previous frame, sent as an `append`. Environments and shells a row
/// names for the first time are appended to the tables, so indices only ever grow.
public struct ShellViewDelta: Codable, Sendable, Equatable {
    public static let kind = "delta"

    public var newEnvironments: [ShellViewEnvironment]
    public var newShells: [String]
    /// Rows in the order they landed. A `seq` the viewer already holds replaces that row.
    public var upserts: [ShellViewRow]
    /// Absolute, not increments, so a lost window heals itself. Nil when unchanged.
    public var totals: [String: Int]?
    public var gap: ShellViewGap?

    public init(
        newEnvironments: [ShellViewEnvironment] = [], newShells: [String] = [],
        upserts: [ShellViewRow] = [], totals: [String: Int]? = nil, gap: ShellViewGap? = nil
    ) {
        self.newEnvironments = newEnvironments
        self.newShells = newShells
        self.upserts = upserts
        self.totals = totals
        self.gap = gap
    }

    enum CodingKeys: String, CodingKey {
        case newEnvironments = "e", newShells = "s", upserts = "r", totals = "t", gap = "g"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        newEnvironments = try c.decodeIfPresent([ShellViewEnvironment].self, forKey: .newEnvironments) ?? []
        newShells = try c.decodeIfPresent([String].self, forKey: .newShells) ?? []
        upserts = try c.decodeIfPresent([ShellViewRow].self, forKey: .upserts) ?? []
        totals = try c.decodeIfPresent([String: Int].self, forKey: .totals)
        gap = try c.decodeIfPresent(ShellViewGap.self, forKey: .gap)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        if !newEnvironments.isEmpty { try c.encode(newEnvironments, forKey: .newEnvironments) }
        if !newShells.isEmpty { try c.encode(newShells, forKey: .newShells) }
        if !upserts.isEmpty { try c.encode(upserts, forKey: .upserts) }
        try c.encodeIfPresent(totals, forKey: .totals)
        try c.encodeIfPresent(gap, forKey: .gap)
    }
}

/// Params of a `com.nucleic.view.shell-payload` one-shot: the row, and the shell view's epoch it
/// was numbered under. A stale epoch is `.notFound`, never a different launch's row.
public struct ShellPayloadParams: Codable, Sendable, Equatable {
    public static let kind = "payload"

    public var seq: UInt64
    public var epoch: String
    public var deflate: Bool

    public init(seq: UInt64, epoch: String, deflate: Bool = LiveViewBlobCodec.canDeflate) {
        self.seq = seq
        self.epoch = epoch
        self.deflate = deflate
    }

    public init?(json: JSONValue) {
        guard var parsed = try? LiveViewJSON.decode(Self.self, from: json) else { return nil }
        parsed.deflate = parsed.deflate && LiveViewBlobCodec.canDeflate
        self = parsed
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }
}

extension UnkeyedDecodingContainer {
    /// The next field, or nil when it is null or past the end (a sender older than this schema).
    mutating func optional<T: Decodable>(_ type: T.Type) throws -> T? {
        if isAtEnd { return nil }
        if try decodeNil() { return nil }
        return try decode(type)
    }
}

extension UnkeyedEncodingContainer {
    /// Positional fields keep their slot when absent, so nil is written as null.
    mutating func encodeOptional<T: Encodable>(_ value: T?) throws {
        if let value { try encode(value) } else { try encodeNil() }
    }
}
