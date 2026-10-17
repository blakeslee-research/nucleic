#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

@Suite("The gate's securityfs records, host side")
struct HostKernelGateWireTests {
    @Test func rulesSubjectsAndRootsMatchTheFrozenLayouts() throws {
        let rules = try HostKernelGateWire.encodeRules([
            .lock(path: "/w/a", holder: 7), .report(path: "/h/.token"),
        ])
        // Header: magic "HGGT", version 1, count 2, reserved.
        #expect(Array(rules[0..<16]) == [
            0x48, 0x47, 0x47, 0x54, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0,
        ])
        // subject 7, mask W, enforce, path_len 4, "/w/a".
        #expect(Array(rules[16..<32]) == [
            7, 0, 0, 0, 0, 0, 0, 0, 0x2, 1, 4, 0, 0x2F, 0x77, 0x2F, 0x61,
        ])
        #expect(GateBytes.rules(rules).map(\.3) == ["/w/a", "/h/.token"])
        #expect(GateBytes.rules(rules)[1].0 == 0 && GateBytes.rules(rules)[1].1 == 0x1)

        let subjects = HostKernelGateWire.encodeSubjects([
            .init(op: .add, cgroupID: 0x1122, subjectID: 9), .init(op: .del, cgroupID: 3, subjectID: 4),
        ])
        #expect(Array(subjects[0..<8]) == [0x48, 0x47, 0x53, 0x42, 1, 0, 0, 0])
        #expect(subjects.count == 8 + 2 * 24)
        #expect(GateBytes.subjects(subjects).map(\.0) == [0, 1])
        #expect(GateBytes.subjects(subjects)[0].1 == 0x1122)

        #expect(HostKernelGateWire.encodeRoots(["/a", "rel", "/b"]) == Array("/a\n/b\n".utf8))
        #expect(HostKernelGateWire.encodeRoots([]) == [0x0A])

        #expect(throws: HostKernelGateWire.EncodeError.relativePath("x")) {
            try HostKernelGateWire.encodeRules([.lock(path: "x", holder: 1)])
        }
    }

    /// The guest client's encoder (third_party/containerization/vminitd/Sources/VminitdCore/
    /// HydrangeaGate.swift, compiled standalone on 2026-10-16) printed these bytes for the same
    /// inputs; the host twin must match it byte for byte.
    @Test func bytesEqualTheGuestClientsEncoder() throws {
        func hex(_ bytes: [UInt8]) -> String {
            bytes.map { String($0, radix: 16).leftPadded(to: 2) }.joined()
        }
        let rules = try HostKernelGateWire.encodeRules([
            .lock(path: "/w/a", holder: 7), .report(path: "/h/.token"),
        ])
        #expect(hex(rules) == "484747540100000002000000000000000700000000000000020104002f772f61"
            + "0000000000000000010009002f682f2e746f6b656e")
        let subjects = HostKernelGateWire.encodeSubjects([
            .init(op: .add, cgroupID: 0x1122, subjectID: 9), .init(op: .del, cgroupID: 3, subjectID: 4),
        ])
        #expect(hex(subjects) == "48475342010000000000000000000000221100000000000009000000000000000"
            + "10000000000000003000000000000000400000000000000")
        #expect(hex(HostKernelGateWire.encodeRoots(["/a", "rel", "/b"])) == "2f610a2f620a")
    }

    @Test func eventRecordsRoundTripAndAPartialTailIsIgnored() {
        let event = HydrangeaGateRawEvent(
            seq: 41, subjectID: 9, cgroupID: 77, dropped: 2, pid: 1234, kind: .write,
            action: .wouldDeny, aux: 3, comm: "git", path: "/w/a/file")
        let bytes = HostKernelGateWire.encodeEvent(event)
        #expect(bytes.count == HostKernelGateWire.eventSize)
        #expect(HostKernelGateWire.eventSize == 320)
        #expect(HostKernelGateWire.decodeEvents(bytes + bytes.prefix(100)) == [event])
        let odd = HydrangeaGateRawEvent(
            seq: 1, subjectID: 0, pid: 1, kind: .unknown(9), action: .unknown(8), comm: "x",
            path: "")
        #expect(HostKernelGateWire.decodeEvents(HostKernelGateWire.encodeEvent(odd)) == [odd])
    }
}

@Suite("The host kernel's gate against a fake securityfs")
struct HostKernelGateTests {
    let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")
    let b = SessionID(rawValue: "BBBBBBBB-1111-0000-0000-000000000002")

    func plan(
        _ container: String, execID: String?, session: SessionID, root: String, lock: String
    ) -> HydrangeaGatePlan {
        let subject = HydrangeaGateSubject.id(for: session)
        return HydrangeaGatePlan(
            mode: .observe, roots: [root], rules: [.lock(path: lock, holder: subject)],
            bindings: [.init(containerID: container, execID: execID, subjectID: subject)])
    }

    @Test func noGateDirectoryMeansUnsupportedAndNothingIsWritten() throws {
        let host = try FakeGateHost()
        let gate = HostKernelGate(directory: host.nodes + "-missing", cgroupMount: host.cgroupMount)
        let result = try gate.apply(container: "c1", plan: HydrangeaGatePlan(mode: .observe))
        #expect(result == .init(supported: false, registeredSubjects: 0, mode: "unsupported"))
        #expect(host.text("mode") == "off\n")
    }

    @Test func aBindingIsRegisteredOnceItsCgroupExistsInEitherOrder() throws {
        let host = try FakeGateHost()
        let gate = host.gate()
        let subject = HydrangeaGateSubject.id(for: a)

        // Binding first, cgroup later (the coordinator pushed before the engine made it).
        let first = try gate.apply(
            container: "c1", plan: plan("c1", execID: "exec-1", session: a, root: "/w/a", lock: "/w/a/x"))
        #expect(first == .init(supported: true, registeredSubjects: 0, mode: "observe"))
        #expect(host.text("roots") == "/w/a\n")
        #expect(GateBytes.rules(host.bytes("rules")).map(\.3) == ["/w/a/x"])
        #expect(host.bytes("subjects").isEmpty)
        let id1 = try host.makeCgroup("/ws/c1/exec-1")
        gate.execCgroupCreated(container: "c1", execID: "exec-1", group: "/ws/c1/exec-1")
        let added = GateBytes.subjects(host.bytes("subjects"))
        #expect(added.count == 1)
        #expect(added.first?.0 == 0 && added.first?.1 == id1 && added.first?.2 == subject)

        // Cgroup first, binding later (the engine's order on rung 2).
        let id2 = try host.makeCgroup("/ws/c1/exec-2")
        gate.execCgroupCreated(container: "c1", execID: "exec-2", group: "/ws/c1/exec-2")
        let second = try gate.apply(
            container: "c1",
            plan: HydrangeaGatePlan(
                mode: .observe, roots: ["/w/a"], rules: [],
                bindings: [
                    .init(containerID: "c1", execID: "exec-1", subjectID: subject),
                    .init(containerID: "c1", execID: "exec-2", subjectID: subject),
                ]))
        #expect(second.registeredSubjects == 2)
        #expect(GateBytes.subjects(host.bytes("subjects")).map(\.1) == [id2])
        #expect(gate.registeredSubjects().map(\.cgroupID).sorted() == [id1, id2].sorted())

        // The exec ends: its cgroup goes, and so does its subject.
        gate.execCgroupRemoved(container: "c1", execID: "exec-1")
        #expect(GateBytes.subjects(host.bytes("subjects")).map(\.0) == [1])
        #expect(gate.registeredSubjects().map(\.cgroupID) == [id2])
    }

    @Test func containersShareOneKernelSoTheirPlansAreMerged() throws {
        let host = try FakeGateHost()
        let gate = host.gate()
        try host.makeCgroup("/ws/c1/exec-1")
        try host.makeCgroup("/ws/c2/exec-9")
        gate.execCgroupCreated(container: "c1", execID: "exec-1", group: "/ws/c1/exec-1")
        gate.execCgroupCreated(container: "c2", execID: "exec-9", group: "/ws/c2/exec-9")
        _ = try gate.apply(
            container: "c1", plan: plan("c1", execID: "exec-1", session: a, root: "/w/a", lock: "/w/a/x"))
        let result = try gate.apply(
            container: "c2", plan: plan("c2", execID: "exec-9", session: b, root: "/w/b", lock: "/w/b/x"))
        #expect(result.registeredSubjects == 1)
        #expect(host.text("roots") == "/w/a\n/w/b\n")
        #expect(GateBytes.rules(host.bytes("rules")).map(\.3) == ["/w/a/x", "/w/b/x"])
        #expect(gate.registeredSubjects().count == 2)
        #expect(gate.mergedPlan().bindings.count == 2)

        // c1 stops: its rules, roots and subjects leave; c2's stay.
        gate.containerStopped("c1")
        #expect(host.text("roots") == "/w/b\n")
        #expect(GateBytes.rules(host.bytes("rules")).map(\.3) == ["/w/b/x"])
        #expect(gate.registeredSubjects().map(\.container) == ["c2"])

        // The last one stops: the tables are empty.
        gate.containerStopped("c2")
        #expect(host.text("roots") == "\n")
        #expect(GateBytes.rules(host.bytes("rules")).isEmpty)
        #expect(gate.registeredSubjects().isEmpty)
    }

    @Test func aContainerThatNeverMadeACgroupStillTakesItsPlanAway() throws {
        let host = try FakeGateHost()
        let gate = host.gate()
        _ = try gate.apply(
            container: "c1", plan: plan("c1", execID: "exec-1", session: a, root: "/w/a", lock: "/w/a/x"))
        #expect(GateBytes.rules(host.bytes("rules")).count == 1)
        gate.containerStopped("c1")
        #expect(GateBytes.rules(host.bytes("rules")).isEmpty)
        #expect(gate.mergedPlan().roots.isEmpty)
    }

    @Test func theMergedRootsKeepTheKernelsCap() throws {
        let host = try FakeGateHost()
        let gate = host.gate()
        for index in 0..<2 {
            let roots = (0..<40).map { "/r\(index)/\($0)" }
            _ = try gate.apply(
                container: "c\(index)", plan: HydrangeaGatePlan(mode: .observe, roots: roots))
        }
        let merged = gate.mergedPlan()
        #expect(merged.roots.count == HydrangeaGateProjection.maxRoots)
        #expect(merged.droppedRoots.count == 16)
        #expect(host.text("roots").split(separator: "\n").count == 64)
    }

    @Test func eventsGoToTheContainerWhoseCgroupMatched() async throws {
        let host = try FakeGateHost()
        let gate = host.gate()
        let c1 = try host.makeCgroup("/ws/c1/exec-1")
        let c2 = try host.makeCgroup("/ws/c2/exec-2")
        gate.execCgroupCreated(container: "c1", execID: "exec-1", group: "/ws/c1/exec-1")
        gate.execCgroupCreated(container: "c2", execID: "exec-2", group: "/ws/c2/exec-2")
        _ = try gate.apply(container: "c1", plan: plan("c1", execID: "exec-1", session: a, root: "/w/a", lock: "/w/a/x"))
        _ = try gate.apply(container: "c2", plan: plan("c2", execID: "exec-2", session: b, root: "/w/b", lock: "/w/b/x"))

        let received = EventBox()
        let t1 = Task { try await HostKernelGateTransport(gate: gate, container: "c1", generationID: "c1-1").events { await received.add("c1", $0) } }
        let t2 = Task { try await HostKernelGateTransport(gate: gate, container: "c2", generationID: "c2-1").events { await received.add("c2", $0) } }
        try await Task.sleep(for: .milliseconds(100))
        let event = { (seq: UInt64, cgroup: UInt64) in
            HydrangeaGateRawEvent(
                seq: seq, subjectID: 1, cgroupID: cgroup, pid: 10, kind: .write, action: .observed,
                comm: "sh", path: "/w/x")
        }
        try host.appendEvents([event(1, c1), event(2, c2), event(3, 999), event(4, c1)])
        try await received.wait(count: 3)
        #expect(await received.seqs("c1") == [1, 4])
        #expect(await received.seqs("c2") == [2])
        t1.cancel()
        t2.cancel()
        _ = await t1.result
        _ = await t2.result
    }

    @Test func aFIFOEventsNodeIsReadAsTheKernelRingIs() async throws {
        let host = try FakeGateHost(eventsFIFO: true)
        let gate = host.gate()
        let c1 = try host.makeCgroup("/ws/c1/exec-1")
        gate.execCgroupCreated(container: "c1", execID: "exec-1", group: "/ws/c1/exec-1")
        _ = try gate.apply(container: "c1", plan: plan("c1", execID: "exec-1", session: a, root: "/w/a", lock: "/w/a/x"))
        let received = EventBox()
        let task = Task { try await gate.events(container: "c1") { await received.add("c1", $0) } }
        try await Task.sleep(for: .milliseconds(100))
        // A FIFO opened for write blocks until a reader exists; the pump holds one open.
        let fd = open(host.nodes + "/events", O_WRONLY)
        #expect(fd >= 0)
        let record = HostKernelGateWire.encodeEvent(
            HydrangeaGateRawEvent(
                seq: 5, subjectID: 1, cgroupID: c1, pid: 3, kind: .exec, action: .observed,
                comm: "node", path: "/usr/bin/node"))
        // Split across two writes: the pump must reassemble the record.
        _ = record.withUnsafeBytes { write(fd, $0.baseAddress, 100) }
        try await Task.sleep(for: .milliseconds(50))
        _ = record.withUnsafeBytes { write(fd, $0.baseAddress! + 100, record.count - 100) }
        close(fd)
        try await received.wait(count: 1)
        #expect(await received.seqs("c1") == [5])
        task.cancel()
        _ = await task.result
    }

    @Test func aNonWriterLearnsAtOnceFromTheEventsOpen() async throws {
        let host = try FakeGateHost()
        try FileManager.default.removeItem(atPath: host.nodes + "/events")
        let gate = host.gate()
        await #expect(throws: HostKernelGate.GateError.open(node: "events", errno: ENOENT)) {
            try await gate.events(container: "c1") { _ in }
        }
    }

    @Test func thePortableCoordinatorDrivesTheHostGateUnchanged() async throws {
        let host = try FakeGateHost()
        let gate = host.gate()
        let coordinator = HydrangeaGateCoordinator(
            scratchNamePrefix: "scratch-", lockDebounce: .milliseconds(1), mode: { .observe })
        let worktree = "/w/a"
        await coordinator.install(
            HydrangeaGateProviders(
                lockState: { [b] in [HydrangeaGateLockHold(holder: b, domain: "d", path: "src/main.swift")] },
                session: { [a] id in
                    id == a
                        ? HydrangeaGateSessionInfo(
                            sessionID: a, lockIdentity: a, worktree: worktree, gitDir: "/w/.git",
                            domain: "d")
                        : nil
                },
                scratchOwner: { _ in nil }))
        await coordinator.containerRunning(
            HydrangeaGateContainerDescriptor(
                containerID: "c1", logicalName: "c1", kind: .session, writableMounts: [worktree]),
            transport: HostKernelGateTransport(gate: gate, container: "c1", generationID: "c1-1"))
        // The engine's order: cgroup, then the bind, then the exec.
        let cgroup = try host.makeCgroup("/ws/c1/exec-1")
        gate.execCgroupCreated(container: "c1", execID: "exec-1", group: "/ws/c1/exec-1")
        await coordinator.willStartExec(container: "c1", execID: "exec-1", session: a)

        #expect(gate.registeredSubjects().map(\.cgroupID) == [cgroup])
        #expect(gate.registeredSubjects().map(\.subjectID) == [HydrangeaGateSubject.id(for: a)])
        #expect(host.text("mode") == "observe")
        #expect(host.text("roots") == "/w/.git\n/w/a\n")
        let rules = GateBytes.rules(host.bytes("rules"))
        #expect(rules.map(\.3) == ["/w/a/src/main.swift"])
        #expect(rules.map(\.0) == [HydrangeaGateSubject.id(for: b)])
        #expect(await coordinator.status(container: "c1") == .active(mode: "observe", subjects: 1))

        await coordinator.containerStopped("c1")
        gate.containerStopped("c1")
        #expect(gate.registeredSubjects().isEmpty)
    }
}

extension String {
    func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}

actor EventBox {
    private var events: [String: [HydrangeaGateRawEvent]] = [:]

    func add(_ container: String, _ batch: [HydrangeaGateRawEvent]) {
        events[container, default: []] += batch
    }

    func seqs(_ container: String) -> [UInt64] { events[container, default: []].map(\.seq) }

    func wait(count: Int, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while events.values.map(\.count).reduce(0, +) < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
