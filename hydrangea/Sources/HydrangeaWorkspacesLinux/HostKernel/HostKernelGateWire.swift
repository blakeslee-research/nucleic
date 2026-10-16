#if os(Linux)
import Foundation
import HydrangeaWorkspaces

/// The gate's securityfs record layouts, host side (C1 plan §4.3.1, K2). The contract is frozen in
/// `hydrangea/os/kernel/hydrangeaos_gate/README.md`; the guest's client encodes the same bytes, and
/// this twin exists because the host-kernel engine drives the host's own gate rather than a guest's
/// (no shared module: the guest client compiles standalone for its QEMU suite). Little-endian
/// throughout.
public enum HostKernelGateWire {
    public static let rulesMagic: UInt32 = 0x5447_4748  // "HGGT"
    public static let subjectsMagic: UInt32 = 0x4253_4748  // "HGSB"
    public static let version: UInt32 = 1
    public static let maxPathBytes = HydrangeaGateProjection.maxPathBytes
    public static let eventPathBytes = 256
    /// `sizeof(struct hg_event_rec)`: 4×u64 + u32 + 2×u16 + 2×u32 + comm[16] + path[256].
    public static let eventSize = 8 * 4 + 4 + 2 + 2 + 4 + 4 + 16 + 256

    public enum SubjectOp: UInt32, Sendable { case add = 0, del = 1, clear = 2 }

    public struct SubjectRecord: Sendable, Equatable {
        public var op: SubjectOp
        public var cgroupID: UInt64
        public var subjectID: UInt64

        public init(op: SubjectOp, cgroupID: UInt64, subjectID: UInt64) {
            self.op = op
            self.cgroupID = cgroupID
            self.subjectID = subjectID
        }
    }

    public enum EncodeError: Error, Equatable {
        case emptyPath
        case pathTooLong(String)
        case relativePath(String)
    }

    private static func put<T: FixedWidthInteger>(_ value: T, _ out: inout [UInt8]) {
        withUnsafeBytes(of: value.littleEndian) { out.append(contentsOf: $0) }
    }

    /// The `rules` table, one full replace. A row the kernel would reject fails the whole write, so
    /// it fails here first.
    public static func encodeRules(_ rules: [HydrangeaGateRule]) throws -> [UInt8] {
        var out: [UInt8] = []
        put(rulesMagic, &out)
        put(version, &out)
        put(UInt32(rules.count), &out)
        put(UInt32(0), &out)
        for rule in rules {
            let path = Array(rule.path.utf8)
            guard !path.isEmpty else { throw EncodeError.emptyPath }
            guard path.first == UInt8(ascii: "/") else { throw EncodeError.relativePath(rule.path) }
            guard path.count <= maxPathBytes else { throw EncodeError.pathTooLong(rule.path) }
            put(rule.subjectID, &out)
            out.append((rule.read ? 0x1 : 0) | (rule.write ? 0x2 : 0))
            out.append(rule.enforce ? 1 : 0)
            put(UInt16(path.count), &out)
            out.append(contentsOf: path)
        }
        return out
    }

    /// An incremental `subjects` write.
    public static func encodeSubjects(_ records: [SubjectRecord]) -> [UInt8] {
        var out: [UInt8] = []
        put(subjectsMagic, &out)
        put(version, &out)
        for record in records {
            put(record.op.rawValue, &out)
            put(UInt32(0), &out)
            put(record.cgroupID, &out)
            put(record.subjectID, &out)
        }
        return out
    }

    /// The `roots` table: newline-separated absolute paths; the kernel ignores any other line, and
    /// a blank write clears the set.
    public static func encodeRoots(_ roots: [String]) -> [UInt8] {
        Array(roots.filter { $0.hasPrefix("/") }.joined(separator: "\n").utf8) + [UInt8(ascii: "\n")]
    }

    private static func get<T: FixedWidthInteger>(
        _ bytes: UnsafeRawBufferPointer, _ offset: Int, _: T.Type
    ) -> T {
        var value: T = 0
        withUnsafeMutableBytes(of: &value) {
            $0.copyMemory(
                from: UnsafeRawBufferPointer(
                    rebasing: bytes[offset..<offset + MemoryLayout<T>.size]))
        }
        return T(littleEndian: value)
    }

    private static func cString(_ bytes: UnsafeRawBufferPointer, _ offset: Int, _ length: Int)
        -> String
    {
        let slice = bytes[offset..<offset + length]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: bytes[offset..<end], as: UTF8.self)
    }

    /// Whole `events` records; a trailing partial record is ignored.
    public static func decodeEvents(_ data: [UInt8]) -> [HydrangeaGateRawEvent] {
        var events: [HydrangeaGateRawEvent] = []
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset + eventSize <= bytes.count {
                let pathLength = Int(get(bytes, offset + 44, UInt32.self))
                let type = Int(get(bytes, offset + 36, UInt16.self))
                let action = Int(get(bytes, offset + 38, UInt16.self))
                events.append(
                    HydrangeaGateRawEvent(
                        seq: get(bytes, offset, UInt64.self),
                        subjectID: get(bytes, offset + 8, UInt64.self),
                        cgroupID: get(bytes, offset + 16, UInt64.self),
                        dropped: get(bytes, offset + 24, UInt64.self),
                        pid: get(bytes, offset + 32, UInt32.self),
                        kind: kind(type), action: self.action(action),
                        aux: get(bytes, offset + 40, UInt32.self),
                        comm: cString(bytes, offset + 48, 16),
                        path: cString(bytes, offset + 64, min(pathLength, eventPathBytes))))
                offset += eventSize
            }
        }
        return events
    }

    /// One `events` record, for fakes and tests: the inverse of ``decodeEvents(_:)``.
    public static func encodeEvent(_ event: HydrangeaGateRawEvent) -> [UInt8] {
        var out: [UInt8] = []
        put(event.seq, &out)
        put(event.subjectID, &out)
        put(event.cgroupID, &out)
        put(event.dropped, &out)
        put(event.pid, &out)
        put(UInt16(truncatingIfNeeded: rawValue(of: event.kind)), &out)
        put(UInt16(truncatingIfNeeded: rawValue(of: event.action)), &out)
        put(event.aux, &out)
        let path = Array(event.path.utf8.prefix(eventPathBytes - 1))
        put(UInt32(path.count), &out)
        let comm = Array(event.comm.utf8.prefix(15))
        out.append(contentsOf: comm + [UInt8](repeating: 0, count: 16 - comm.count))
        out.append(contentsOf: path + [UInt8](repeating: 0, count: eventPathBytes - path.count))
        return out
    }

    static func kind(_ raw: Int) -> HydrangeaGateRawEvent.Kind {
        switch raw {
        case 1: return .exec
        case 2: return .write
        case 3: return .read
        case 4: return .connect
        case 5: return .mount
        default: return .unknown(raw)
        }
    }

    static func action(_ raw: Int) -> HydrangeaGateRawEvent.Action {
        switch raw {
        case 0: return .observed
        case 1: return .wouldDeny
        case 2: return .denied
        case 3: return .reported
        default: return .unknown(raw)
        }
    }

    static func rawValue(of kind: HydrangeaGateRawEvent.Kind) -> Int {
        switch kind {
        case .exec: return 1
        case .write: return 2
        case .read: return 3
        case .connect: return 4
        case .mount: return 5
        case .unknown(let value): return value
        }
    }

    static func rawValue(of action: HydrangeaGateRawEvent.Action) -> Int {
        switch action {
        case .observed: return 0
        case .wouldDeny: return 1
        case .denied: return 2
        case .reported: return 3
        case .unknown(let value): return value
        }
    }
}
#endif
