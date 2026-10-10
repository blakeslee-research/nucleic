// vminitd gate-client suite. Compiled together with
// hydrangea/third_party/containerization/vminitd/Sources/VminitdCore/HydrangeaGate.swift and
// run as PID 1 under QEMU against the locally built kernel (run-qemu.sh). It
// drives HydrangeaGate exactly as vminitd does — apply() for SetGatePolicy, the
// cgroup-created/deleted hooks from ManagedProcess/ManagedContainer, events() for
// GateEvents — and asserts the specified properties.
import Foundation
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

var passes = 0
var fails = 0
func ok(_ cond: Bool, _ name: String) {
    print("\(cond ? "PASS" : "FAIL") \(name)")
    if cond { passes += 1 } else { fails += 1 }
}

let cg = "/sys/fs/cgroup"
let gateDir = "/sys/kernel/security/hydrangeaos_gate"

// /proc and /sys are mounted by shim_init.c before this process image starts.
ok(getpid() == 1, "suite-runs-as-pid1")
_ = mount("cgroup2", cg, "cgroup2", 0, nil)
mkdir("/share", 0o755)
_ = mount("tmpfs", "/share", "tmpfs", 0, nil)
for d in ["/container", "/container/c1", "/container/c1/e1", "/container/c1/e2",
          "/container/c2", "/container/c2/x"] {
    mkdir(cg + d, 0o755)
}

func subjectsCount() -> Int {
    let s = (try? String(contentsOfFile: gateDir + "/subjects", encoding: .utf8)) ?? ""
    return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
}

/// Run gate_child in `cgroup` (relative to the cgroup mount) and return its exit code.
func child(_ cgroup: String, write path: String) -> Int32 {
    var pid: pid_t = 0
    let args = ["/bin/gate_child", cg + cgroup, "write", path]
    let cargs = args.map { strdup($0) } + [nil]
    defer { cargs.forEach { free($0) } }
    guard posix_spawn(&pid, args[0], nil, nil, cargs, nil) == 0 else { return -1 }
    var st: Int32 = 0
    waitpid(pid, &st, 0)
    return (st & 0x7f) == 0 ? (st >> 8) & 0xff : -1
}

// ---- events collector ------------------------------------------------------
final class Collected: @unchecked Sendable {
    let lock = NSLock()
    var events: [HydrangeaGateWire.Event] = []
    func add(_ b: [HydrangeaGateWire.Event]) { lock.withLock { events += b } }
    func take() -> [HydrangeaGateWire.Event] { lock.withLock { defer { events = [] }; return events } }
}
let collected = Collected()

/// Wait (up to `timeout`) for the collected events to satisfy `done`, then return all of them.
func gather(timeout: Double = 2.0, until done: ([HydrangeaGateWire.Event]) -> Bool) async -> [HydrangeaGateWire.Event] {
    var all: [HydrangeaGateWire.Event] = []
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        all += collected.take()
        if done(all) { break }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    // Settle briefly so an unexpected duplicate would be counted too.
    try? await Task.sleep(nanoseconds: 100_000_000)
    return all + collected.take()
}

let gate = HydrangeaGate(log: { print("gate-log: \($0)") })

// ---- unsupported kernel path ------------------------------------------------
let missing = HydrangeaGate(root: "/nonexistent-gate", securityfsMount: "/nonexistent")
let r0 = try missing.apply(mode: "observe", roots: [], rules: [], bindings: [])
ok(!r0.supported, "no-gate-kernel-reports-unsupported")

// ---- encoding guard ---------------------------------------------------------
ok((try? HydrangeaGateWire.encodeRules([.init(subjectID: 1, read: false, write: true, enforce: true, path: "rel")])) == nil,
   "relative-rule-path-rejected")

// ---- subject registration timing --------------------------------------------
let b1 = HydrangeaGate.Binding(containerID: "c1", execID: "e1", subjectID: 101)
let b2 = HydrangeaGate.Binding(containerID: "c1", execID: "e2", subjectID: 102)
let r1 = try gate.apply(mode: "observe", roots: ["/share"], rules: [], bindings: [b1, b2])
ok(r1.supported && r1.registeredSubjects == 0, "binding-before-cgroup-registers-nothing")

gate.execCgroupCreated(containerID: "c1", execID: "e1", group: "/container/c1/e1")
gate.execCgroupCreated(containerID: "c1", execID: "e2", group: "/container/c1/e2")
ok(subjectsCount() == 2, "cgroup-creation-registers-bound-subjects")

// Start the event stream (the GateEvents path).
let stream = gate.events()
let pump = Task { for await batch in stream { collected.add(batch) } }

// ---- observe: a session write is reported and attributed --------------------
ok(child("/container/c1/e1", write: "/share/a.txt") == 0, "observe-write-allowed")
var ev = await gather { $0.contains { $0.path.hasSuffix("/share/a.txt") } }
ok(ev.contains { $0.type == HydrangeaGateWire.EventType.write.rawValue && $0.subjectID == 101
        && $0.path == "/share/a.txt" && $0.action == HydrangeaGateWire.EventAction.observed.rawValue },
   "session-write-reported-with-subject")

// ---- enforce: lock held by e2 ------------------------------------------------
let lock = HydrangeaGateWire.Rule(subjectID: 102, read: false, write: true, enforce: true, path: "/share/locked")
_ = try gate.apply(mode: "enforce", roots: ["/share"], rules: [lock], bindings: [b1, b2])
_ = collected.take()
ok(child("/container/c1/e1", write: "/share/locked") == 13, "nonholder-write-eperm")
ev = await gather { $0.contains { $0.action == HydrangeaGateWire.EventAction.denied.rawValue } }
ok(ev.filter { $0.action == HydrangeaGateWire.EventAction.denied.rawValue && $0.subjectID == 101
        && $0.path == "/share/locked" }.count == 1,
   "denied-write-one-event")
ok(child("/container/c1/e2", write: "/share/locked") == 0, "holder-write-allowed")

// ---- release -----------------------------------------------------------------
_ = try gate.apply(mode: "enforce", roots: ["/share"], rules: [], bindings: [b1, b2])
ok(child("/container/c1/e1", write: "/share/locked") == 0, "write-allowed-after-release")

// ---- whole-container binding (scratch container) ------------------------------
let bc = HydrangeaGate.Binding(containerID: "c2", execID: "", subjectID: 201)
_ = try gate.apply(mode: "observe", roots: ["/share"], rules: [], bindings: [b1, b2, bc])
gate.containerCgroupCreated(containerID: "c2", group: "/container/c2")
ok(subjectsCount() == 3, "container-binding-registered")
_ = collected.take()
ok(child("/container/c2/x", write: "/share/c.txt") == 0, "container-write-allowed")
ev = await gather { $0.contains { $0.path == "/share/c.txt" } }
ok(ev.contains { $0.subjectID == 201 && $0.path == "/share/c.txt" }, "container-descendant-attributed")

// ---- teardown ---------------------------------------------------------------------
gate.execDeleted(containerID: "c1", execID: "e1")
ok(subjectsCount() == 2, "exec-delete-unregisters")
_ = collected.take()
_ = child("/container/c1/e1", write: "/share/b.txt")
ev = await gather(timeout: 0.6) { _ in false }
ok(!ev.contains { $0.path == "/share/b.txt" }, "unregistered-exec-no-events")

_ = try gate.apply(mode: "observe", roots: ["/share"], rules: [], bindings: [])
ok(subjectsCount() == 0, "dropped-bindings-unregister")

pump.cancel()
print("\n=== vminitd gate client: \(passes) passed, \(fails) failed ===")
sync()
_ = reboot(Int32(bitPattern: 0x4321_FEDC))  // RB_POWER_OFF
