import Foundation
import HydrangeaProtocol

// The wire schema of `com.nucleic.view.terminal` (docs/REMOTE_LIVE_VIEWS.md §7): one of a session's
// shared shells, attached. NucleicProtocol-only, so the Mac and the phone share it and it tests
// everywhere; the PTYs live in the host's `TerminalHost`.
//
// Frames:
// - A `replace` is the whole screen as the host can rebuild it: RIS (`ESC c`) and then the
//   terminal's output ring, packed with ``LiveViewBlobCodec`` under ``TerminalViewParams/screenKind``,
//   with ``TerminalState`` under `meta`. Sent on attach, on a switch to another terminal, on a
//   resync, and when a viewer fell so far behind that replaying the ring is cheaper than the
//   backlog.
// - An `append` is the raw output since the last frame, packed under ``TerminalViewParams/outputKind``.
// - An `event` is a new ``TerminalState``: the session's terminals, a title, the PTY's size, or
//   the shell exiting.
//
// Input (`viewInput`, control scope): ``TerminalInput``.

/// What a terminal view attaches to. Rides the view's `params`.
public struct TerminalViewParams: Codable, Sendable, Equatable {
    public static let screenKind = "screen"
    public static let outputKind = "out"
    public static let colsRange = 10...500
    public static let rowsRange = 2...300

    /// A running terminal to attach to. With neither this nor ``new``, the host attaches to the
    /// session's most recently used terminal, or starts one.
    public var terminalID: String?
    /// Start another shell (up to the host's per-session cap).
    public var new: Bool?
    /// The viewer's size, which becomes the PTY's once this viewer types.
    public var cols: Int
    public var rows: Int
    public var deflate: Bool

    public init(
        terminalID: String? = nil, new: Bool? = nil, cols: Int = 80, rows: Int = 24,
        deflate: Bool = LiveViewBlobCodec.canDeflate
    ) {
        self.terminalID = terminalID
        self.new = new
        self.cols = cols
        self.rows = rows
        self.deflate = deflate
    }

    /// Parse and clamp; nil when malformed.
    public init?(json: JSONValue) {
        guard var parsed = try? LiveViewJSON.decode(Self.self, from: json) else { return nil }
        parsed.deflate = parsed.deflate && LiveViewBlobCodec.canDeflate
        parsed.cols = Self.clampCols(parsed.cols)
        parsed.rows = Self.clampRows(parsed.rows)
        self = parsed
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }

    public static func clampCols(_ cols: Int) -> Int {
        min(max(cols, colsRange.lowerBound), colsRange.upperBound)
    }

    public static func clampRows(_ rows: Int) -> Int {
        min(max(rows, rowsRange.lowerBound), rowsRange.upperBound)
    }
}

/// One of a session's terminals, as a switcher lists it.
public struct TerminalSummary: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var isRunning: Bool

    public init(id: String, title: String, isRunning: Bool) {
        self.id = id
        self.title = title
        self.isRunning = isRunning
    }
}

/// The attached terminal and its siblings: a screen frame's `meta`, and every `event`.
public struct TerminalState: Codable, Sendable, Equatable {
    public static let op = "state"

    public var op: String
    /// The session's terminals, oldest first.
    public var terminals: [TerminalSummary]
    /// The one this view is attached to.
    public var terminalID: String
    /// The PTY's size — the most recently active client's.
    public var cols: Int
    public var rows: Int
    /// Set once the shell has exited.
    public var exitCode: Int32?
    /// Whether this viewer may type (control scope, and the owner allows it).
    public var writable: Bool

    public init(
        terminals: [TerminalSummary], terminalID: String, cols: Int, rows: Int,
        exitCode: Int32? = nil, writable: Bool
    ) {
        self.op = Self.op
        self.terminals = terminals
        self.terminalID = terminalID
        self.cols = cols
        self.rows = rows
        self.exitCode = exitCode
        self.writable = writable
    }

    public var attached: TerminalSummary? { terminals.first { $0.id == terminalID } }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }
}

/// What a viewer sends on a terminal view.
public enum TerminalInput: Sendable, Equatable {
    /// Bytes the viewer's emulator produced, written verbatim to the PTY.
    case keys(Data)
    /// The viewer's emulator answering a query in the output (a device-attributes or cursor
    /// report). Every attached emulator answers, so the host writes only the active client's.
    case reply(Data)
    /// The viewer's size. It becomes the PTY's when this viewer is the most recently active.
    case resize(cols: Int, rows: Int)
    /// Hang up the shell.
    case terminate

    public var encoded: (body: JSONValue, blob: Data?) {
        switch self {
        case .keys(let bytes):
            return (.object(["op": .string("keys")]), bytes)
        case .reply(let bytes):
            return (.object(["op": .string("reply")]), bytes)
        case .resize(let cols, let rows):
            return (
                .object([
                    "op": .string("resize"), "cols": .number(Double(cols)),
                    "rows": .number(Double(rows)),
                ]), nil)
        case .terminate:
            return (.object(["op": .string("terminate")]), nil)
        }
    }

    /// Parse an input; nil for anything malformed.
    public init?(body: JSONValue, blob: Data?) {
        guard let object = body.objectValue, let op = object["op"]?.stringValue else { return nil }
        switch op {
        case "keys":
            guard let blob, !blob.isEmpty else { return nil }
            self = .keys(blob)
        case "reply":
            guard let blob, !blob.isEmpty else { return nil }
            self = .reply(blob)
        case "resize":
            guard let cols = object["cols"]?.intValue, let rows = object["rows"]?.intValue else {
                return nil
            }
            self = .resize(
                cols: TerminalViewParams.clampCols(cols), rows: TerminalViewParams.clampRows(rows))
        case "terminate":
            self = .terminate
        default:
            return nil
        }
    }
}

/// One terminal-view frame, decoded for a viewer.
public enum TerminalViewFrame: Sendable, Equatable {
    /// Reset the emulator and feed these bytes (they begin with RIS).
    case screen(TerminalState, Data)
    case output(Data)
    case state(TerminalState)
    case inputRejected(inputSeq: UInt64, reason: String)
    case unknown

    public init(_ frame: LiveViewFrame) {
        let object = frame.body.objectValue ?? [:]
        if frame.mode == .event {
            if let seq = object["inputRejected"]?.intValue {
                self = .inputRejected(
                    inputSeq: UInt64(max(seq, 0)),
                    reason: object["reason"]?.stringValue ?? "failed")
            } else if object["op"]?.stringValue == TerminalState.op,
                let state = try? LiveViewJSON.decode(TerminalState.self, from: frame.body)
            {
                self = .state(state)
            } else {
                self = .unknown
            }
            return
        }
        guard let unpacked = try? LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob)
        else { self = .unknown; return }
        switch unpacked.kind {
        case TerminalViewParams.screenKind:
            if let meta = object["meta"],
                let state = try? LiveViewJSON.decode(TerminalState.self, from: meta)
            {
                self = .screen(state, unpacked.blob)
            } else {
                self = .unknown
            }
        case TerminalViewParams.outputKind:
            self = .output(unpacked.blob)
        default:
            self = .unknown
        }
    }

    /// A screen frame's body: the blob header with ``TerminalState`` under `meta`.
    public static func screenBody(packed: JSONValue, state: TerminalState) -> JSONValue {
        var body = packed.objectValue ?? [:]
        body["meta"] = try? LiveViewJSON.encode(state)
        return .object(body)
    }
}

/// A terminal's recent output, kept so any client can rebuild the screen by replaying it.
public struct TerminalOutputRing: Sendable {
    public static let reset: [UInt8] = [0x1B, 0x63]  // ESC c (RIS)

    public let capacity: Int
    private var storage: [UInt8] = []
    /// Where the next byte lands once full; the oldest byte is here too.
    private var head = 0
    public private(set) var wrapped = false

    public init(capacity: Int = 256 * 1024) {
        self.capacity = max(capacity, 1)
        storage.reserveCapacity(min(self.capacity, 64 * 1024))
    }

    public var count: Int { storage.count }

    public mutating func append<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        var slice = bytes[...]
        if slice.count >= capacity {
            storage = Array(slice.suffix(capacity))
            head = 0
            wrapped = true
            return
        }
        while !slice.isEmpty {
            if storage.count < capacity {
                let take = min(capacity - storage.count, slice.count)
                storage.append(contentsOf: slice.prefix(take))
                slice = slice.dropFirst(take)
                if storage.count == capacity { head = 0 }
                continue
            }
            wrapped = true
            let take = min(capacity - head, slice.count)
            storage.replaceSubrange(head..<(head + take), with: slice.prefix(take))
            slice = slice.dropFirst(take)
            head = (head + take) % capacity
        }
    }

    /// RIS and then the ring, oldest first. Once the ring has wrapped its oldest bytes may begin
    /// mid-sequence, so replay starts at the first line break (within 4 KiB), or failing that past
    /// any partial UTF-8 character.
    public func replay() -> Data {
        var bytes: [UInt8]
        if storage.count < capacity || head == 0 {
            bytes = storage
        } else {
            bytes = Array(storage[head...]) + storage[..<head]
        }
        if wrapped {
            if let newline = bytes.prefix(4096).firstIndex(of: 0x0A) {
                bytes.removeSubrange(..<(newline + 1))
            } else {
                let continuation = bytes.prefix(4).prefix { $0 & 0xC0 == 0x80 }.count
                bytes.removeFirst(continuation)
            }
        }
        return Data(Self.reset + bytes)
    }
}

/// Picks the window title out of a terminal's output: OSC 0 and OSC 2, terminated by BEL or ST.
/// It keeps its place across chunks, since a PTY read can split a sequence anywhere.
public struct TerminalTitleScanner: Sendable {
    private enum State: Sendable { case ground, escape, oscNumber, oscText, oscTextEscape, oscIgnore, oscIgnoreEscape }

    public static let maxTitleBytes = 256

    private var state: State = .ground
    private var number = 0
    private var text: [UInt8] = []

    public init() {}

    /// Scan `bytes`; the newest complete title in them, if any.
    public mutating func scan<Bytes: Sequence>(_ bytes: Bytes) -> String? where Bytes.Element == UInt8 {
        var found: String?
        for byte in bytes {
            switch state {
            case .ground:
                if byte == 0x1B { state = .escape }
            case .escape:
                if byte == 0x5D {  // ]
                    state = .oscNumber
                    number = 0
                } else {
                    state = byte == 0x1B ? .escape : .ground
                }
            case .oscNumber:
                if byte >= 0x30, byte <= 0x39, number < 10_000 {
                    number = number * 10 + Int(byte - 0x30)
                } else if byte == 0x3B {  // ;
                    if number == 0 || number == 2 {
                        text.removeAll(keepingCapacity: true)
                        state = .oscText
                    } else {
                        state = .oscIgnore
                    }
                } else if byte == 0x07 {
                    state = .ground
                } else {
                    state = byte == 0x1B ? .oscIgnoreEscape : .oscIgnore
                }
            case .oscText:
                if byte == 0x07 {
                    found = String(decoding: text, as: UTF8.self)
                    state = .ground
                } else if byte == 0x1B {
                    state = .oscTextEscape
                } else if text.count < Self.maxTitleBytes {
                    text.append(byte)
                }
            case .oscTextEscape:
                if byte == 0x5C {  // ST
                    found = String(decoding: text, as: UTF8.self)
                }
                state = byte == 0x1B ? .escape : .ground
            case .oscIgnore:
                if byte == 0x07 { state = .ground } else if byte == 0x1B { state = .oscIgnoreEscape }
            case .oscIgnoreEscape:
                state = byte == 0x1B ? .escape : .ground
            }
        }
        return found
    }
}
