//===----------------------------------------------------------------------===//
// [Nucleic vendored patch #21] hydrangeaos_gate client.
//
// vminitd is the only process allowed to drive the kernel's hydrangeaos_gate LSM
// (the module accepts control writes and event reads only from init-ns tgid 1).
// This file is the guest side of that contract: it encodes the subjects / rules
// / roots tables, registers each session's per-exec cgroup as a subject the
// moment the cgroup is created (before the exec's first process joins it, so
// nothing the session runs goes unattributed), and pumps the event ring to any
// number of GateEvents stream subscribers.
//
// The wire format is frozen in os/kernel/hydrangeaos_gate/README.md. This file
// deliberately depends only on Foundation + libc so it compiles standalone with
// swiftc for the QEMU suite (os/kernel/test/vminitd-gate/), which runs it as
// PID 1 against the locally built kernel.
//===----------------------------------------------------------------------===//

#if os(Linux)
import Foundation
#if canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

public enum HydrangeaGateWire {
    public static let rulesMagic: UInt32 = 0x5447_4748  // "HGGT"
    public static let subjectsMagic: UInt32 = 0x4253_4748  // "HGSB"
    public static let maxPathBytes = 4095
    public static let eventPathBytes = 256
    /// sizeof(struct hg_event_rec): 4×u64 + u32 + 2×u16 + 2×u32 + comm[16] + path[256].
    public static let eventSize = 8 * 4 + 4 + 2 + 2 + 4 + 4 + 16 + 256

    public struct Rule: Sendable, Equatable {
        public var subjectID: UInt64  // 0 = any (report rules only)
        public var read: Bool
        public var write: Bool
        public var enforce: Bool
        public var path: String

        public init(subjectID: UInt64, read: Bool, write: Bool, enforce: Bool, path: String) {
            self.subjectID = subjectID
            self.read = read
            self.write = write
            self.enforce = enforce
            self.path = path
        }
    }

    public enum SubjectOp: UInt32, Sendable { case add = 0, del = 1, clear = 2 }

    public struct SubjectRecord: Sendable, Equatable {
        public var op: SubjectOp
        public var cgroupID: UInt64
        public var subjectID: UInt64
    }

    public enum EventType: UInt16, Sendable { case exec = 1, write = 2, read = 3, connect = 4, mount = 5 }
    public enum EventAction: UInt16, Sendable { case observed = 0, wouldDeny = 1, denied = 2, reported = 3 }

    public struct Event: Sendable, Equatable {
        public var seq: UInt64
        public var subjectID: UInt64
        public var cgroupID: UInt64
        public var dropped: UInt64
        public var pid: UInt32
        public var type: UInt16
        public var action: UInt16
        public var aux: UInt32
        public var comm: String
        public var path: String
    }

    public enum EncodeError: Error, Equatable {
        case emptyPath
        case pathTooLong(String)
        case relativePath(String)
    }

    private static func put<T: FixedWidthInteger>(_ v: T, _ out: inout [UInt8]) {
        withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) }
    }

    public static func encodeRules(_ rules: [Rule]) throws -> [UInt8] {
        var out: [UInt8] = []
        put(rulesMagic, &out)
        put(UInt32(1), &out)
        put(UInt32(rules.count), &out)
        put(UInt32(0), &out)
        for r in rules {
            let p = Array(r.path.utf8)
            guard !p.isEmpty else { throw EncodeError.emptyPath }
            guard p.first == UInt8(ascii: "/") else { throw EncodeError.relativePath(r.path) }
            guard p.count <= maxPathBytes else { throw EncodeError.pathTooLong(r.path) }
            put(r.subjectID, &out)
            out.append((r.read ? 0x1 : 0) | (r.write ? 0x2 : 0))
            out.append(r.enforce ? 1 : 0)
            put(UInt16(p.count), &out)
            out.append(contentsOf: p)
        }
        return out
    }

    public static func encodeSubjects(_ records: [SubjectRecord]) -> [UInt8] {
        var out: [UInt8] = []
        put(subjectsMagic, &out)
        put(UInt32(1), &out)
        for r in records {
            put(r.op.rawValue, &out)
            put(UInt32(0), &out)
            put(r.cgroupID, &out)
            put(r.subjectID, &out)
        }
        return out
    }

    public static func encodeRoots(_ roots: [String]) -> [UInt8] {
        // Kernel ignores non-absolute lines; an empty write clears the set.
        Array(roots.filter { $0.hasPrefix("/") }.joined(separator: "\n").utf8) + [UInt8(ascii: "\n")]
    }

    private static func get<T: FixedWidthInteger>(_ b: UnsafeRawBufferPointer, _ off: Int, _: T.Type) -> T {
        var v: T = 0
        withUnsafeMutableBytes(of: &v) { $0.copyMemory(from: UnsafeRawBufferPointer(rebasing: b[off..<off + MemoryLayout<T>.size])) }
        return T(littleEndian: v)
    }

    private static func cString(_ b: UnsafeRawBufferPointer, _ off: Int, _ len: Int) -> String {
        let slice = b[off..<off + len]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: b[off..<end], as: UTF8.self)
    }

    /// Decode whole records; a trailing partial record is ignored.
    public static func decodeEvents(_ bytes: [UInt8]) -> [Event] {
        var events: [Event] = []
        bytes.withUnsafeBytes { b in
            var off = 0
            while off + eventSize <= b.count {
                let pathLen = Int(get(b, off + 44, UInt32.self))
                events.append(
                    Event(
                        seq: get(b, off, UInt64.self),
                        subjectID: get(b, off + 8, UInt64.self),
                        cgroupID: get(b, off + 16, UInt64.self),
                        dropped: get(b, off + 24, UInt64.self),
                        pid: get(b, off + 32, UInt32.self),
                        type: get(b, off + 36, UInt16.self),
                        action: get(b, off + 38, UInt16.self),
                        aux: get(b, off + 40, UInt32.self),
                        comm: cString(b, off + 48, 16),
                        path: cString(b, off + 64, min(pathLen, eventPathBytes))))
                off += eventSize
            }
        }
        return events
    }
}

// [Nucleic vendored patch #22] Records that ride the GateEvents stream beside the kernel's.
extension HydrangeaGateWire {
    /// One resolver answer (HydrangeaResolverShim), emitted before its reply is returned.
    public struct ResolverRecord: Sendable, Equatable {
        /// The highest kernel event seq already handed to the stream when this was emitted.
        public var afterSeq: UInt64
        public var qname: String
        public var qtype: UInt16
        public var cnameChain: [String]
        public var addresses: [String]
        public var ttlSeconds: UInt32
        public var rcode: UInt8
    }

    /// A bound cgroup was registered as a subject; emitted before any process joins it.
    public struct BindingRecord: Sendable, Equatable {
        public var containerID: String
        public var execID: String  // "" = the whole container cgroup
        public var cgroupID: UInt64
        public var subjectID: UInt64
    }

    /// The stream's element: a kernel batch, or one of the records above, in production order.
    public enum Record: Sendable, Equatable {
        case events([Event])
        case resolver(ResolverRecord)
        case binding(BindingRecord)
    }
}

/// Guest-side owner of the gate's control plane. One per vminitd (`shared`).
public final class HydrangeaGate: @unchecked Sendable {
    public static let shared = HydrangeaGate()

    public struct Binding: Sendable, Hashable {
        public var containerID: String
        /// Empty = bind the whole container cgroup (a scratch container, where every
        /// exec — and the init — belongs to one session).
        public var execID: String
        public var subjectID: UInt64

        public init(containerID: String, execID: String, subjectID: UInt64) {
            self.containerID = containerID
            self.execID = execID
            self.subjectID = subjectID
        }
    }

    public struct ApplyResult: Sendable, Equatable {
        public var supported: Bool
        public var registeredSubjects: Int
        public var mode: String
    }

    public enum GateError: Error, CustomStringConvertible {
        case write(String, Int32)
        case badMode(String)

        public var description: String {
            switch self {
            case .write(let f, let e): return "hydrangeaos_gate: write \(f) failed: \(String(cString: strerror(e)))"
            case .badMode(let m): return "hydrangeaos_gate: unknown mode \(m)"
            }
        }
    }

    private struct Key: Hashable {
        var containerID: String
        var execID: String
    }

    public let root: String
    private let securityfsMount: String
    private let cgroupMount: String
    private var logSinkStorage: @Sendable (String) -> Void
    private func logSink(_ message: String) {
        let sink = lock.withLock { logSinkStorage }
        sink(message)
    }

    /// Route diagnostics to vminitd's logger (set once at server start).
    public func setLog(_ sink: @escaping @Sendable (String) -> Void) {
        lock.withLock { logSinkStorage = sink }
    }

    private let lock = NSLock()
    private var bindings: [Key: UInt64] = [:]  // desired: key → subject id
    private var cgroups: [Key: String] = [:]  // created cgroups: key → group path (relative to cgroupMount)
    private var registered: [Key: (cgroupID: UInt64, subjectID: UInt64)] = [:]

    // Event pump: one reader thread, many subscribers.
    private var subscribers: [UUID: AsyncStream<[HydrangeaGateWire.Event]>.Continuation] = [:]
    private var pumpStarted = false

    // [Nucleic vendored patch #22] Ordered record stream (kernel batches + resolver + binding
    // records). `emitLock` serializes production so a resolver record's `afterSeq` is exact;
    // lock order is `lock` → `emitLock` → `recordSubsLock`, and the pump never holds `lock`
    // while taking `emitLock`.
    private let emitLock = NSLock()
    private let recordSubsLock = NSLock()
    private var recordSubscribers: [UInt64: AsyncStream<HydrangeaGateWire.Record>.Continuation] = [:]
    private var nextRecordSubscriber: UInt64 = 0  // a counter, not a UUID: a bare initramfs has no entropy
    private var lastKernelSeq: UInt64 = 0

    public init(
        root: String = "/sys/kernel/security/hydrangeaos_gate",
        securityfsMount: String = "/sys/kernel/security",
        cgroupMount: String = "/sys/fs/cgroup",
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.root = root
        self.securityfsMount = securityfsMount
        self.cgroupMount = cgroupMount
        self.logSinkStorage = log
    }

    /// True when the running kernel carries hydrangeaos_gate. Mounts securityfs on
    /// first use (vminitd's boot mounts don't include it).
    public var isSupported: Bool {
        if access(root, F_OK) == 0 { return true }
        _ = mount("securityfs", securityfsMount, "securityfs", 0, nil)
        return access(root, F_OK) == 0
    }

    private func writeFile(_ name: String, _ bytes: [UInt8]) throws {
        let path = root + "/" + name
        let fd = open(path, O_WRONLY | O_CLOEXEC)
        guard fd >= 0 else { throw GateError.write(name, errno) }
        defer { close(fd) }
        // The kernel parses a table from exactly one write(2).
        let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard n == bytes.count else { throw GateError.write(name, n < 0 ? errno : EIO) }
    }

    private func readFile(_ name: String) -> String {
        guard let d = FileManager.default.contents(atPath: root + "/" + name) else { return "" }
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cgroupID(group: String) -> UInt64? {
        var st = stat()
        guard stat(cgroupMount + group, &st) == 0 else { return nil }
        return UInt64(st.st_ino)  // cgroup2 directory inode number == kernel cgroup id
    }

    /// Bring the kernel's subjects table in line with bindings ∩ created cgroups.
    /// Caller holds `lock`.
    private func reconcileLocked() throws {
        var records: [HydrangeaGateWire.SubjectRecord] = []
        var added: [HydrangeaGateWire.BindingRecord] = []  // patch #22
        var next = registered
        for (key, reg) in registered where bindings[key] != reg.subjectID || cgroups[key] == nil {
            records.append(.init(op: .del, cgroupID: reg.cgroupID, subjectID: reg.subjectID))
            next[key] = nil
        }
        for (key, sid) in bindings where next[key] == nil {
            guard let group = cgroups[key], let cid = cgroupID(group: group) else { continue }
            records.append(.init(op: .add, cgroupID: cid, subjectID: sid))
            next[key] = (cid, sid)
            added.append(.init(containerID: key.containerID, execID: key.execID, cgroupID: cid, subjectID: sid))  // patch #22
        }
        guard !records.isEmpty else { return }
        try writeFile("subjects", HydrangeaGateWire.encodeSubjects(records))
        registered = next
        // [Nucleic vendored patch #22] Tell stream subscribers, before any process joins the cgroup.
        added.forEach(emitBinding)
    }

    /// Full replace of the policy pushed by the host (SetGatePolicy). Order:
    /// roots → subjects → rules → mode, so a newly enforcing table never sees a
    /// subject it can't attribute.
    public func apply(
        mode: String?,
        roots: [String],
        rules: [HydrangeaGateWire.Rule],
        bindings newBindings: [Binding]
    ) throws -> ApplyResult {
        if let mode, !["off", "observe", "enforce"].contains(mode) { throw GateError.badMode(mode) }
        guard isSupported else { return .init(supported: false, registeredSubjects: 0, mode: "unsupported") }
        let rulesBytes = try HydrangeaGateWire.encodeRules(rules)

        return try lock.withLock {
            try writeFile("roots", HydrangeaGateWire.encodeRoots(roots))
            bindings = Dictionary(
                newBindings.map { (Key(containerID: $0.containerID, execID: $0.execID), $0.subjectID) },
                uniquingKeysWith: { _, last in last })
            try reconcileLocked()
            try writeFile("rules", rulesBytes)
            if let mode { try writeFile("mode", Array(mode.utf8)) }
            return .init(supported: true, registeredSubjects: registered.count, mode: readFile("mode"))
        }
    }

    /// A container cgroup (whole-container bindings) now exists.
    public func containerCgroupCreated(containerID: String, group: String) {
        cgroupCreated(Key(containerID: containerID, execID: ""), group: group)
    }

    /// An exec's own cgroup now exists. Called BEFORE the exec's process joins it.
    public func execCgroupCreated(containerID: String, execID: String, group: String) {
        cgroupCreated(Key(containerID: containerID, execID: execID), group: group)
    }

    private func cgroupCreated(_ key: Key, group: String) {
        let failure: String? = lock.withLock {
            cgroups[key] = group
            guard bindings[key] != nil, access(root, F_OK) == 0 else { return nil }
            do { try reconcileLocked() } catch { return "subject registration for \(key) failed: \(error)" }
            return nil
        }
        if let failure { logSink(failure) }
    }

    public func execDeleted(containerID: String, execID: String) {
        forget { $0.containerID == containerID && $0.execID == execID }
    }

    public func containerDeleted(containerID: String) {
        forget { $0.containerID == containerID }
    }

    private func forget(_ match: (Key) -> Bool) {
        let failure: String? = lock.withLock {
            let gone = cgroups.keys.filter(match)
            guard !gone.isEmpty else { return nil }
            for k in gone { cgroups[k] = nil }
            guard access(root, F_OK) == 0 else { return nil }
            do { try reconcileLocked() } catch { return "subject removal failed: \(error)" }
            return nil
        }
        if let failure { logSink(failure) }
    }

    // [Nucleic vendored patch #22] ---------------------------------------------------------

    private func yieldRecord(_ record: HydrangeaGateWire.Record) {
        for c in recordSubsLock.withLock({ Array(recordSubscribers.values) }) { c.yield(record) }
    }

    private func emitBinding(_ binding: HydrangeaGateWire.BindingRecord) {
        emitLock.withLock { yieldRecord(.binding(binding)) }
    }

    /// Record a resolver answer. Called by the resolver shim BEFORE it returns the reply, so
    /// every record a subscriber later sees from a connect that used the answer follows this one.
    public func emitResolver(
        qname: String, qtype: UInt16, cnameChain: [String], addresses: [String], ttlSeconds: UInt32, rcode: UInt8
    ) {
        emitLock.withLock {
            yieldRecord(
                .resolver(
                    .init(
                        afterSeq: lastKernelSeq, qname: qname, qtype: qtype, cnameChain: cnameChain,
                        addresses: addresses, ttlSeconds: ttlSeconds, rcode: rcode)))
        }
    }

    /// The ordered stream behind GateEvents: kernel batches, resolver records and binding
    /// records, in the order they were produced. A new subscriber is first told about every
    /// subject already registered, so it never misses a binding made before it subscribed.
    public func records() -> AsyncStream<HydrangeaGateWire.Record> {
        let (stream, cont) = AsyncStream<HydrangeaGateWire.Record>.makeStream(bufferingPolicy: .bufferingNewest(4096))
        var subscriberID: UInt64 = 0
        let start: Bool = lock.withLock {
            emitLock.withLock {
                subscriberID = recordsSubscribe(cont)
                for (key, reg) in registered.sorted(by: { $0.value.cgroupID < $1.value.cgroupID }) {
                    cont.yield(
                        .binding(
                            .init(
                                containerID: key.containerID, execID: key.execID, cgroupID: reg.cgroupID,
                                subjectID: reg.subjectID)))
                }
            }
            defer { pumpStarted = true }
            return !pumpStarted
        }
        let id = subscriberID
        cont.onTermination = { [weak self] _ in self?.recordsUnsubscribe(id) }
        if start { startPump() }
        return stream
    }

    private func recordsSubscribe(_ cont: AsyncStream<HydrangeaGateWire.Record>.Continuation) -> UInt64 {
        recordSubsLock.withLock {
            nextRecordSubscriber += 1
            recordSubscribers[nextRecordSubscriber] = cont
            return nextRecordSubscriber
        }
    }

    private func recordsUnsubscribe(_ id: UInt64) {
        recordSubsLock.withLock { _ = recordSubscribers.removeValue(forKey: id) }
    }

    private func startPump() {
        let t = Thread { [weak self] in self?.pump() }
        t.name = "hydrangeaos-gate-events"
        t.start()
    }

    /// Stream of event batches. Reads of the ring are destructive, so a single
    /// reader thread fans out to every subscriber; it starts on first subscribe
    /// and lives for the VM's lifetime (it is parked in a blocking read).
    public func events() -> AsyncStream<[HydrangeaGateWire.Event]> {
        let id = UUID()
        let (stream, cont) = AsyncStream<[HydrangeaGateWire.Event]>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let start: Bool = lock.withLock {
            subscribers[id] = cont
            defer { pumpStarted = true }
            return !pumpStarted
        }
        cont.onTermination = { [weak self] _ in
            self?.lock.withLock { _ = self?.subscribers.removeValue(forKey: id) }
        }
        if start {
            let t = Thread { [weak self] in self?.pump() }
            t.name = "hydrangeaos-gate-events"
            t.start()
        }
        return stream
    }

    private func pump() {
        guard isSupported else {
            logSink("event pump: kernel has no hydrangeaos_gate")
            lock.withLock {
                for c in subscribers.values { c.finish() }
                subscribers.removeAll()
                pumpStarted = false
            }
            for c in recordSubsLock.withLock({ Array(recordSubscribers.values) }) { c.finish() }  // patch #22
            return
        }
        let fd = open(root + "/events", O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            logSink("event pump: open events failed: \(String(cString: strerror(errno)))")
            lock.withLock { pumpStarted = false }
            return
        }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: HydrangeaGateWire.eventSize * 64)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                logSink("event pump: read failed: \(String(cString: strerror(errno)))")
                lock.withLock { pumpStarted = false }
                return
            }
            let batch = HydrangeaGateWire.decodeEvents(Array(buf[0..<n]))
            guard !batch.isEmpty else { continue }
            let subs = lock.withLock { Array(subscribers.values) }
            emitLock.withLock {  // patch #22: stamp the high-water seq with the batch it covers
                lastKernelSeq = max(lastKernelSeq, batch.map(\.seq).max() ?? 0)
                for c in subs { c.yield(batch) }
                yieldRecord(.events(batch))
            }
        }
    }
}
#endif
