// vminitd resolver-shim + binding-record suite (patch #22). Compiled together with
// hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/{HydrangeaGate,
// HydrangeaResolverShim}.swift and run as PID 1 under QEMU against the locally built kernel
// (run-resolver-qemu.sh). It drives the shim and the gate's record stream exactly as vminitd
// does, with a fake upstream nameserver on 127.0.0.1:5353 and a helper (resolver_child) that
// does what `getent hosts` does from inside a registered cgroup.
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if canImport(Musl)
let sockDgram: Int32 = SOCK_DGRAM
let sockStream: Int32 = SOCK_STREAM
#else
let sockDgram = Int32(SOCK_DGRAM.rawValue)
let sockStream = Int32(SOCK_STREAM.rawValue)
#endif

var passes = 0
var fails = 0
func ok(_ cond: Bool, _ name: String) {
    print("\(cond ? "PASS" : "FAIL") \(name)")
    if cond { passes += 1 } else { fails += 1 }
}

let cg = "/sys/fs/cgroup"

// ---- DNS message building (fake upstream + parser fixtures) ---------------------------------
func encodeName(_ n: String) -> [UInt8] {
    var out: [UInt8] = []
    for label in n.split(separator: ".") {
        out.append(UInt8(label.utf8.count))
        out += Array(label.utf8)
    }
    return out + [0]
}

struct RR {
    var name: [UInt8]  // encoded, or a [0xC0, 0x0C] pointer to the question
    var type: UInt16
    var ttl: UInt32
    var rdata: [UInt8]
}

func u16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }
func u32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }

func dnsReply(
    id: [UInt8], qname: String, qtype: UInt16 = 1, rcode: UInt8 = 0, truncated: Bool = false, answers: [RR] = []
) -> [UInt8] {
    var flags: UInt16 = 0x8180 | UInt16(rcode)
    if truncated { flags |= 0x0200 }
    var out = id + u16(flags) + u16(1) + u16(UInt16(answers.count)) + u16(0) + u16(0)
    out += encodeName(qname) + u16(qtype) + u16(1)
    for a in answers {
        out += a.name + u16(a.type) + u16(1) + u32(a.ttl) + u16(UInt16(a.rdata.count)) + a.rdata
    }
    return out
}

let ptrToQuestion: [UInt8] = [0xC0, 0x0C]

// ---- the fake upstream ---------------------------------------------------------------------
/// nil = say nothing (the shim must answer SERVFAIL itself).
func upstreamReply(_ query: [UInt8], tcp: Bool) -> [UInt8]? {
    guard query.count > 12, let q = HydrangeaDNSWire.readName(query, 12) else { return nil }
    let id = Array(query[0..<2])
    switch q.name {
    case "www.example.test":
        return dnsReply(
            id: id, qname: q.name,
            answers: [
                RR(name: ptrToQuestion, type: 5, ttl: 300, rdata: encodeName("edge.example.test")),
                RR(name: encodeName("edge.example.test"), type: 1, ttl: 120, rdata: [192, 0, 2, 10]),
            ])
    case "big.test":
        if !tcp { return dnsReply(id: id, qname: q.name, truncated: true) }
        return dnsReply(id: id, qname: q.name, answers: [RR(name: ptrToQuestion, type: 1, ttl: 30, rdata: [192, 0, 2, 20])])
    case "nx.test":
        return dnsReply(id: id, qname: q.name, rcode: 3)
    default:
        return nil  // slow.test and anything else
    }
}

func startFakeUpstream(port: UInt16) {
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr)
    let udp = socket(AF_INET, sockDgram, 0)
    let tcp = socket(AF_INET, sockStream, 0)
    var one: Int32 = 1
    setsockopt(tcp, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
    _ = withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
            _ = bind(udp, p, socklen_t(MemoryLayout<sockaddr_in>.size))
            _ = bind(tcp, p, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    listen(tcp, 8)
    Thread {
        var buf = [UInt8](repeating: 0, count: 2048)
        while true {
            var from = sockaddr_storage()
            var fl = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                    buf.withUnsafeMutableBytes { recvfrom(udp, $0.baseAddress, $0.count, 0, p, &fl) }
                }
            }
            guard n > 0, let r = upstreamReply(Array(buf[0..<n]), tcp: false) else { continue }
            _ = withUnsafePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
                    r.withUnsafeBytes { sendto(udp, $0.baseAddress, $0.count, 0, p, fl) }
                }
            }
        }
    }.start()
    Thread {
        while true {
            let c = accept(tcp, nil, nil)
            guard c >= 0 else { continue }
            var hdr = [UInt8](repeating: 0, count: 2)
            guard read(c, &hdr, 2) == 2 else { close(c); continue }
            let len = Int(hdr[0]) << 8 | Int(hdr[1])
            var q = [UInt8](repeating: 0, count: len)
            var got = 0
            while got < len {
                let n = q.withUnsafeMutableBytes { read(c, $0.baseAddress! + got, len - got) }
                if n <= 0 { break }
                got += n
            }
            if got == len, let r = upstreamReply(q, tcp: true) {
                let framed = u16(UInt16(r.count)) + r
                _ = framed.withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
            }
            close(c)
        }
    }.start()
}

// ---- helpers ---------------------------------------------------------------------------------
func spawn(_ args: [String]) -> Int32 {
    var pid: pid_t = 0
    let cargs = args.map { strdup($0) } + [nil]
    defer { cargs.forEach { free($0) } }
    guard posix_spawn(&pid, args[0], nil, nil, cargs, nil) == 0 else { return -1 }
    var st: Int32 = 0
    waitpid(pid, &st, 0)
    return (st & 0x7f) == 0 ? (st >> 8) & 0xff : -1
}

enum Rec: Equatable {
    case kernel(HydrangeaGateWire.Event)
    case resolver(HydrangeaGateWire.ResolverRecord)
    case binding(HydrangeaGateWire.BindingRecord)
}

final class Collected: @unchecked Sendable {
    let lock = NSLock()
    var recs: [Rec] = []
    func add(_ r: HydrangeaGateWire.Record) {
        lock.withLock {
            switch r {
            case .events(let batch): recs += batch.map(Rec.kernel)
            case .resolver(let x): recs.append(.resolver(x))
            case .binding(let x): recs.append(.binding(x))
            }
        }
    }
    func snapshot() -> [Rec] { lock.withLock { recs } }
}

func wait(_ c: Collected, timeout: Double = 4.0, until done: ([Rec]) -> Bool) async -> [Rec] {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if done(c.snapshot()) { break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    try? await Task.sleep(nanoseconds: 150_000_000)  // settle: an unexpected duplicate would show
    return c.snapshot()
}

func connectEvent(_ r: Rec, to address: String, subject: UInt64) -> HydrangeaGateWire.Event? {
    if case .kernel(let e) = r, e.type == HydrangeaGateWire.EventType.connect.rawValue, e.subjectID == subject,
        e.path.contains(address)
    {
        return e
    }
    return nil
}

func resolverRecord(_ r: Rec, _ name: String) -> HydrangeaGateWire.ResolverRecord? {
    if case .resolver(let x) = r, x.qname == name { return x }
    return nil
}

// ---- DNS wire parser (pure) ---------------------------------------------------------------
ok(getpid() == 1, "suite-runs-as-pid1")

let parsed = HydrangeaDNSWire.parseResponse(
    dnsReply(
        id: [1, 2], qname: "WWW.Example.Test",
        answers: [
            RR(name: ptrToQuestion, type: 5, ttl: 300, rdata: encodeName("edge.example.test")),
            RR(name: encodeName("edge.example.test"), type: 1, ttl: 120, rdata: [192, 0, 2, 10]),
            RR(name: encodeName("edge.example.test"), type: 1, ttl: 90, rdata: [192, 0, 2, 11]),
        ]))
ok(parsed?.qname == "www.example.test" && parsed?.qtype == 1 && parsed?.rcode == 0, "parse-question-lowercased")
ok(parsed?.cnameChain == ["edge.example.test"] && parsed?.addresses == ["192.0.2.10", "192.0.2.11"], "parse-cname-and-a-answers")
ok(parsed?.ttlSeconds == 90, "parse-min-ttl")

let v6 = HydrangeaDNSWire.parseResponse(
    dnsReply(
        id: [1, 2], qname: "v6.test", qtype: 28,
        answers: [
            RR(name: ptrToQuestion, type: 28, ttl: 60,
               rdata: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        ]))
ok(v6?.addresses == ["2001:db8::1"] && v6?.qtype == 28, "parse-aaaa")

let cutOff = dnsReply(
    id: [1, 2], qname: "cut.test",
    answers: [
        RR(name: ptrToQuestion, type: 1, ttl: 10, rdata: [10, 0, 0, 1]),
        RR(name: ptrToQuestion, type: 1, ttl: 10, rdata: [10, 0, 0, 2]),
    ])
let cut = HydrangeaDNSWire.parseResponse(Array(cutOff.dropLast(6)))
ok(cut?.addresses == ["10.0.0.1"], "parse-cut-off-keeps-what-was-read")

var loop = dnsReply(id: [1, 2], qname: "loop.test", answers: [RR(name: [0xC0, 0x0C], type: 5, ttl: 1, rdata: [0xC0, 0x0C])])
loop[12] = 0xC0; loop[13] = 0x0C  // the question's own name now points at itself
ok(HydrangeaDNSWire.parseResponse(loop) == nil, "parse-pointer-loop-rejected")
ok(HydrangeaDNSWire.parseResponse([0x00, 0x01, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0] + encodeName("q.test") + [0, 1, 0, 1]) == nil,
   "parse-query-is-not-a-response")
let sf = HydrangeaDNSWire.servfail(for: [0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0] + encodeName("q.test") + [0, 1, 0, 1])
let sfParsed = sf.flatMap(HydrangeaDNSWire.parseResponse)
ok(sfParsed?.rcode == 2 && sfParsed?.qname == "q.test" && sf?[0] == 0x12 && sf?[1] == 0x34, "servfail-echoes-id-and-question")

// ---- capture off: nothing listens, nothing changes -------------------------------------------
func canBindUDP53() -> Bool {
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(53).bigEndian
    inet_pton(AF_INET, "127.0.0.53", &a.sin_addr)
    let fd = socket(AF_INET, sockDgram, 0)
    defer { close(fd) }
    return withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    } == 0
}

// /proc and /sys are mounted by shim_init.c before this process image starts.
_ = mount("cgroup2", cg, "cgroup2", 0, nil)
ok(spawn(["/bin/resolver_child", "lo-up"]) == 0, "loopback-up")
for d in ["/container", "/container/c1", "/container/c1/e1"] { mkdir(cg + d, 0o755) }

ok(canBindUDP53(), "capture-off-nothing-listens-on-127.0.0.53")

let gate = HydrangeaGate(log: { print("gate-log: \($0)") })
let shim = HydrangeaResolverShim(
    port: 53, upstreamPort: 5353, timeoutMs: 400,
    emit: {
        gate.emitResolver(
            qname: $0.qname, qtype: $0.qtype, cnameChain: $0.cnameChain, addresses: $0.addresses,
            ttlSeconds: $0.ttlSeconds, rcode: $0.rcode)
    })
shim.setLog { print("shim-log: \($0)") }
ok(!shim.isRunning, "shim-not-running-before-start")
var refused = false
do { try shim.start(upstreams: ["127.0.0.53"]) } catch { refused = true }
var refusedEmpty = false
do { try shim.start(upstreams: []) } catch { refusedEmpty = true }
ok(refused && refusedEmpty && !shim.isRunning, "shim-refuses-its-own-address-and-no-upstreams")
ok(canBindUDP53(), "refused-start-binds-nothing")

// ---- stream: binding record, then resolver + connect ------------------------------------------
startFakeUpstream(port: 5353)
let b1 = HydrangeaGate.Binding(containerID: "c1", execID: "e1", subjectID: 101)
let r1 = try gate.apply(mode: "observe", roots: [], rules: [], bindings: [b1])
ok(r1.supported, "gate-supported")

let collected = Collected()
let stream = gate.records()
let pump = Task { for await r in stream { collected.add(r) } }

try shim.start(upstreams: ["127.0.0.1"])
ok(shim.isRunning, "shim-running-after-capture-start")
ok(!canBindUDP53(), "shim-owns-127.0.0.53-udp-53")

gate.execCgroupCreated(containerID: "c1", execID: "e1", group: "/container/c1/e1")
var st = stat()
stat(cg + "/container/c1/e1", &st)
let cgroupID = UInt64(st.st_ino)
var recs = await wait(collected) { $0.contains { if case .binding = $0 { return true } else { return false } } }
let bindings = recs.compactMap { r -> HydrangeaGateWire.BindingRecord? in if case .binding(let b) = r { return b } else { return nil } }
ok(bindings == [.init(containerID: "c1", execID: "e1", cgroupID: cgroupID, subjectID: 101)], "binding-record-emitted-at-registration")

// A late subscriber is told about subjects registered before it subscribed.
let late = Collected()
let lateStream = gate.records()
let latePump = Task { for await r in lateStream { late.add(r) } }
let lateRecs = await wait(late, timeout: 2.0) { !$0.isEmpty }
ok(lateRecs.first == .binding(.init(containerID: "c1", execID: "e1", cgroupID: cgroupID, subjectID: 101)),
   "late-subscriber-replayed-existing-binding")
latePump.cancel()

let sc = "/sys/fs/cgroup/container/c1/e1"

// The CNAME-chain lookup: answer before connect, on one stream.
ok(spawn(["/bin/resolver_child", sc, "lookup", "www.example.test", "443"]) == 0, "lookup-www.example.test-resolves")
recs = await wait(collected) { $0.contains { connectEvent($0, to: "192.0.2.10", subject: 101) != nil } }
let ri = recs.firstIndex { resolverRecord($0, "www.example.test") != nil }
let ci = recs.firstIndex { connectEvent($0, to: "192.0.2.10", subject: 101) != nil }
ok(ri != nil && ci != nil && ri! < ci!, "answer-emitted-before-its-connect-on-one-stream")
if let ri, let r = resolverRecord(recs[ri], "www.example.test"), let ci, let c = connectEvent(recs[ci], to: "192.0.2.10", subject: 101) {
    ok(r.afterSeq < c.seq, "answer-afterSeq-below-the-connect-seq")
    ok(r.qtype == 1 && r.rcode == 0 && r.cnameChain == ["edge.example.test"] && r.addresses == ["192.0.2.10"] && r.ttlSeconds == 120,
       "answer-fields-cname-chain-addresses-min-ttl")
} else {
    ok(false, "answer-afterSeq-below-the-connect-seq")
    ok(false, "answer-fields-cname-chain-addresses-min-ttl")
}
let firstKernel = recs.firstIndex { if case .kernel(let e) = $0 { return e.subjectID == 101 } else { return false } }
let bi = recs.firstIndex { if case .binding = $0 { return true } else { return false } }
ok(bi != nil && firstKernel != nil && bi! < firstKernel!, "binding-record-precedes-the-execs-first-event")

// TCP fallback: the UDP reply is truncated and carries no answer, so the client retries over TCP.
ok(spawn(["/bin/resolver_child", sc, "lookup", "big.test", "8443"]) == 0, "lookup-big.test-resolves-through-tcp-fallback")
recs = await wait(collected) { $0.contains { connectEvent($0, to: "192.0.2.20", subject: 101) != nil } }
let bigs = recs.compactMap { resolverRecord($0, "big.test") }
ok(bigs.count == 1 && bigs[0].addresses == ["192.0.2.20"] && bigs[0].ttlSeconds == 30,
   "tcp-answer-recorded-once-truncated-udp-reply-skipped")
let bi2 = recs.firstIndex { resolverRecord($0, "big.test") != nil }
let ci2 = recs.firstIndex { connectEvent($0, to: "192.0.2.20", subject: 101) != nil }
ok(bi2 != nil && ci2 != nil && bi2! < ci2!, "tcp-answer-emitted-before-its-connect")

// NXDOMAIN is recorded (a lookup can itself be the side effect).
ok(spawn(["/bin/resolver_child", sc, "lookup", "nx.test", "443"]) == 20, "lookup-nx.test-has-no-answer")
recs = await wait(collected) { $0.contains { resolverRecord($0, "nx.test") != nil } }
let nx = recs.compactMap { resolverRecord($0, "nx.test") }
ok(nx.count == 1 && nx[0].rcode == 3 && nx[0].addresses.isEmpty, "nxdomain-recorded")

// A dead upstream: the shim answers SERVFAIL and still records the lookup.
ok(spawn(["/bin/resolver_child", sc, "lookup", "slow.test", "443"]) == 20, "lookup-slow.test-gets-servfail")
recs = await wait(collected) { $0.contains { resolverRecord($0, "slow.test") != nil } }
let slow = recs.compactMap { resolverRecord($0, "slow.test") }
ok(slow.count == 1 && slow[0].rcode == 2, "servfail-recorded")

if fails > 0 {  // what the stream carried, for the log
    for r in collected.snapshot() {
        switch r {
        case .kernel(let e): print("gate-log: kernel seq=\(e.seq) subject=\(e.subjectID) type=\(e.type) path=\(e.path)")
        case .resolver(let x): print("gate-log: resolver after=\(x.afterSeq) \(x.qname) \(x.addresses) rcode=\(x.rcode)")
        case .binding(let b): print("gate-log: binding \(b)")
        }
    }
}

// ---- upstream swap: a second start only replaces the upstreams -------------------------------
do { try shim.start(upstreams: ["127.0.0.1"]) } catch { print("FAIL second-start-threw: \(error)"); fails += 1 }
ok(shim.isRunning, "second-start-keeps-the-shim-running")

pump.cancel()
shim.stop()
print("\n=== vminitd resolver shim: \(passes) passed, \(fails) failed ===")
