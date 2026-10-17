import Foundation

// Guarded so the same file also compiles inside a single-module capture harness.
#if canImport(HydrangeaWorkspaces)
import HydrangeaProtocol
@testable import HydrangeaWorkspaces
#endif

// The kernel gate's golden scenarios (C1 W3). Every plan the projection and the coordinator produce
// for these scenarios is rendered to text; `GateGoldenTests` pins that text. The text was captured
// from the pre-move gate code (compiled from the embedding app's files at the W3 base, with a stub
// session id, logger and settings) before the move, so an identical render proves the move changed
// no plan byte. The file names only gate vocabulary, so it compiles against either side of the move;
// the harness supplies `GoldenGateMode` and the coordinator factory.

/// What a harness supplies: how to build a coordinator over a mode provider and a scratch prefix.
typealias GoldenCoordinatorFactory = @Sendable (
    _ scratchPrefix: String, _ mode: @escaping @Sendable () -> GoldenGateMode
) -> HydrangeaGateCoordinator

enum GateGolden {
    static let scratchPrefix = "ws-scr-"

    static let a = SessionID(rawValue: "AAAAAAAA-0000-0000-0000-000000000001")
    static let b = SessionID(rawValue: "BBBBBBBB-0000-0000-0000-000000000002")
    static let worker = SessionID(rawValue: "CCCCCCCC-0000-0000-0000-000000000003")
    static let other = SessionID(rawValue: "DDDDDDDD-0000-0000-0000-000000000004")
    static let stranger = SessionID(rawValue: "EEEEEEEE-0000-0000-0000-000000000005")

    // MARK: Rendering

    static func hex(_ v: UInt64) -> String {
        let s = String(v, radix: 16)
        return String(repeating: "0", count: max(0, 16 - s.count)) + s
    }

    static func fnv(_ text: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            h ^= UInt64(byte)
            h = h &* 0x0000_0100_0000_01b3
        }
        return hex(h)
    }

    static func render(_ plan: HydrangeaGatePlan) -> String {
        var body: [String] = []
        for root in plan.roots { body.append("  root \(root)") }
        for r in plan.rules {
            body.append(
                "  rule s=\(hex(r.subjectID)) r=\(r.read ? 1 : 0) w=\(r.write ? 1 : 0) e=\(r.enforce ? 1 : 0) \(r.path)")
        }
        for x in plan.bindings {
            body.append("  bind c=\(x.containerID) e=\(x.execID ?? "*") s=\(hex(x.subjectID))")
        }
        for d in plan.droppedRoots { body.append("  drop \(d)") }
        let head = "plan mode=\(plan.mode.rawValue) roots=\(plan.roots.count) rules=\(plan.rules.count) bindings=\(plan.bindings.count) dropped=\(plan.droppedRoots.count)"
        if body.count > 48 {
            let first = body.prefix(3).joined(separator: "\n")
            let last = body.suffix(3).joined(separator: "\n")
            return head + " digest=\(fnv(body.joined(separator: "\n")))\n\(first)\n  ...\n\(last)"
        }
        return ([head] + body).joined(separator: "\n")
    }

    static func render(_ e: HydrangeaGateEvent) -> String {
        "event c=\(e.containerID) s=\(e.sessionID?.rawValue ?? "-") kind=\(e.kind.rawValue) verdict=\(e.verdict.rawValue) target=\(e.target) t=\(e.timestamp.timeIntervalSince1970) seq=\(e.seq) pid=\(e.pid) comm=\(e.command) op=\(e.writeOperation.map { "\($0.rawValue)" } ?? "-") port=\(e.port.map { "\($0)" } ?? "-") subj=\(hex(e.subjectID)) cg=\(e.cgroupID.map { "\($0)" } ?? "-") gen=\(e.generationID) dropped=\(e.guestDropped) id=\(e.id)"
    }

    static func render(_ c: HydrangeaGateEnvironmentChange) -> String {
        "env \(c.logicalName) status=\(c.status.description) mode=\(c.mode ?? "-") scratch=\(c.isScratch) roots=\(c.roots) dropped=\(c.droppedRoots) creds=\(c.credentialRules) members=\(c.members.map { "\($0.sessionID.rawValue.prefix(8))/\($0.lockIdentity.rawValue.prefix(8))" })"
    }

    // MARK: Projection scenarios

    static func members() -> [SessionID: HydrangeaGateSessionInfo] {
        [
            a: .init(sessionID: a, lockIdentity: a, worktree: "/ctl/wt/a", gitDir: "/ctl/repo/.git", domain: "dev"),
            b: .init(sessionID: b, lockIdentity: b, worktree: "/ctl/wt/b/", gitDir: "/ctl/repo/.git", domain: "dev"),
            worker: .init(sessionID: worker, lockIdentity: a, worktree: "/ctl/wt/a", gitDir: "/ctl/repo/.git", domain: "dev"),
            other: .init(sessionID: other, lockIdentity: other, worktree: "/ctl/wt/o", gitDir: nil, domain: "main"),
        ]
    }

    static let sharedControl = HydrangeaGateContainerDescriptor(
        containerID: "phys-1", logicalName: "ws-control", kind: .session,
        writableMounts: ["/ctl", "/sessions"])

    static func projectionScenarios() -> [(String, HydrangeaGatePlan)] {
        var out: [(String, HydrangeaGatePlan)] = []
        func add(_ name: String, _ plan: HydrangeaGatePlan) { out.append((name, plan)) }
        let m = members()
        let execs: [(execID: String, session: SessionID)] = [("exec-a", a), ("exec-b", b), ("exec-o", other)]

        // A grant/grant/release sequence, as a lock table would report it after each step.
        let aX = HydrangeaGateLockHold(holder: a, domain: "dev", path: "Sources/x.swift")
        let bDocs = HydrangeaGateLockHold(holder: b, domain: "dev", path: "docs")
        add("lock-seq-0", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: execs, members: m, holds: [], mode: .observe))
        add("lock-seq-1", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: execs, members: m, holds: [aX], mode: .observe))
        add("lock-seq-2", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: execs, members: m, holds: [bDocs, aX], mode: .enforce))
        add("lock-seq-3", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: execs, members: m, holds: [bDocs], mode: .observe))

        add("worker-shares-identity", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: [("exec-w", worker)], members: m,
            holds: [.init(holder: a, domain: "dev", path: "f.swift")], mode: .enforce))

        let scratch = HydrangeaGateContainerDescriptor(
            containerID: "ws-scr-bbbbbbbb-scratch1", logicalName: "ws-scr-bbbbbbbb-scratch1",
            kind: .scratch(owner: b), writableMounts: ["/ctl/wt/b", "/ctl/repo/.git"])
        add("scratch-binds-owner", HydrangeaGateProjection.plan(
            container: scratch, execBindings: [("ignored", a)], members: m,
            holds: [.init(holder: a, domain: "dev", path: "Sources/x.swift"),
                    .init(holder: b, domain: "dev", path: "README.md"),
                    .init(holder: a, domain: "main", path: "other.swift")],
            mode: .observe))
        add("scratch-shared-roots-ignored", HydrangeaGateProjection.plan(
            container: scratch, execBindings: [], members: m, holds: [], mode: .enforce,
            sharedRoots: ["/sessions/x"], credentialPaths: ["/ctl/wt/b/.env", "/elsewhere/.netrc"]))
        let scratchWide = HydrangeaGateContainerDescriptor(
            containerID: "phys-s", logicalName: "ws-scr-aaaaaaaa-wide", kind: .scratch(owner: worker),
            writableMounts: ["/", "relative", "/ctl/wt/a/"])
        add("scratch-wide-mounts", HydrangeaGateProjection.plan(
            container: scratchWide, execBindings: [], members: m,
            holds: [.init(holder: b, domain: "dev", path: "z"), .init(holder: a, domain: "dev", path: "y/")],
            mode: .observe, credentialPaths: ["/anything/.netrc"]))

        add("off", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: [("exec-a", a)], members: m,
            holds: [.init(holder: a, domain: "dev", path: "x")], mode: .off,
            sharedRoots: ["/sessions"], credentialPaths: ["/x/.netrc"]))

        // Evidence (roots and credential report rules).
        let one: [(execID: String, session: SessionID)] = [("e", a)]
        add("evidence-none", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: one, members: m, holds: [], mode: .observe))
        add("evidence-shared-roots", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: one, members: m, holds: [], mode: .observe,
            sharedRoots: ["/sessions/s1/claude-home", "/ctl/wt/a/sub", "/ctl/repo/.git", "rel", "/sessions/s1/claude-home/"]))
        add("evidence-over-cap", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: one, members: m, holds: [], mode: .observe,
            sharedRoots: (0..<70).map { "/m/deep/\($0)" } + ["/m"]))
        for mode in [GoldenGateMode.observe, .enforce, .off] {
            add("evidence-credentials-\(mode.rawValue)", HydrangeaGateProjection.plan(
                container: sharedControl, execBindings: one, members: m,
                holds: [.init(holder: b, domain: "dev", path: "k")], mode: mode,
                credentialPaths: ["/sessions/s1/claude-home/.netrc", "/sessions/s1/claude-home/.netrc",
                                  "/a/./b/../c/.npmrc", "not/absolute"]))
        }

        // Duplicate exec ids, a session the host does not know, sessions with no domain or worktree.
        var sparse = m
        sparse[stranger] = .init(sessionID: stranger, lockIdentity: stranger, worktree: nil, gitDir: "/g", domain: "dev")
        add("dup-and-unknown", HydrangeaGateProjection.plan(
            container: sharedControl,
            execBindings: [("e1", a), ("e1", b), ("e2", SessionID(rawValue: "unknown")), ("e3", stranger), ("e4", a)],
            members: sparse,
            holds: [.init(holder: b, domain: "dev", path: "p"), .init(holder: stranger, domain: "dev", path: "q")],
            mode: .enforce))

        // Malformed and edge lock paths.
        add("malformed-holds", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: [("e", a)], members: m,
            holds: ["../x", "/abs", "", ".", "a/./b", "a//b/", "a/../b", String(repeating: "x", count: 5000), "ok"]
                .map { HydrangeaGateLockHold(holder: b, domain: "dev", path: $0) },
            mode: .observe))
        let rootTree: [SessionID: HydrangeaGateSessionInfo] = [
            a: .init(sessionID: a, lockIdentity: a, worktree: "/", gitDir: "/./g/../git", domain: "dev"),
        ]
        add("root-worktree", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: [("e", a)], members: rootTree,
            holds: [.init(holder: b, domain: "dev", path: "etc/x")], mode: .observe))

        // Members' own roots past the cap, then shared roots on top.
        var many: [SessionID: HydrangeaGateSessionInfo] = [:]
        var manyExecs: [(execID: String, session: SessionID)] = []
        for i in 0..<70 {
            let sid = SessionID(rawValue: "S\(i)")
            many[sid] = .init(sessionID: sid, lockIdentity: sid, worktree: "/w/\(i)", gitDir: nil, domain: "dev")
            manyExecs.append(("x\(i)", sid))
        }
        add("member-roots-over-cap", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: manyExecs, members: many, holds: [], mode: .observe,
            sharedRoots: ["/extra/one", "/w/3/inside"]))

        // The rule cap, with report rules kept and lock rules truncated.
        let bigHolds = (0..<4100).map { HydrangeaGateLockHold(holder: b, domain: "dev", path: "f\($0)") }
        add("rules-over-cap", HydrangeaGateProjection.plan(
            container: sharedControl, execBindings: [("e", a)], members: m, holds: bigHolds, mode: .enforce,
            credentialPaths: (0..<5).map { "/creds/\($0)" }))
        return out
    }

    static func helperLines() -> [String] {
        var lines: [String] = []
        let joins: [(String, String)] = [
            ("/w", "a/./b"), ("/w/", "a//b/"), ("/w", "../escape"), ("/w", "/abs"), ("/w", ""),
            ("relative", "x"), ("/", "x"), ("/w/../v", "y"), ("/w", String(repeating: "x", count: 5000)),
        ]
        for (base, rel) in joins {
            lines.append("join \(base) \(rel.count > 64 ? "<\(rel.count)>" : rel) -> \(HydrangeaGateProjection.join(base, rel) ?? "nil")")
        }
        for p in ["/", "/a/b/", "/a/./b/../c", "a", "//a//b", "/..", "/a/" + String(repeating: "y", count: 4100)] {
            let shown = p.count > 64 ? "<\(p.count)>" : p
            lines.append("norm \(shown) -> \(HydrangeaGateProjection.normalizedAbsolute(p) ?? "nil")")
        }
        for (r, p) in [("/", "/x"), ("/a", "/a"), ("/a", "/ab"), ("/a/", "/a/b"), ("rel", "/rel/x"), ("/a/b", "/a")] {
            lines.append("covers \(r) \(p) -> \(HydrangeaGateProjection.covers(r, p))")
        }
        for sid in [a, b, worker, SessionID(rawValue: ""), SessionID(rawValue: "x")] {
            lines.append("subject \(sid.rawValue) -> \(hex(HydrangeaGateSubject.id(for: sid)))")
        }
        for name in ["ws-scr-abcd1234-scratch2-beta", "ws-control", "ws-scr-", "ws-scr--x", "ws-scr-zz"] {
            lines.append("scratch-short \(name) -> \(HydrangeaGateContainerDescriptor.scratchOwnerShort(logicalName: name, scratchPrefix: scratchPrefix) ?? "nil")")
        }
        lines.append("rule-lock \(render(HydrangeaGatePlan(mode: .observe, rules: [.lock(path: "/p", holder: 7)])))")
        lines.append("rule-report \(render(HydrangeaGatePlan(mode: .observe, rules: [.report(path: "/p")])))")
        return lines
    }

    static func eventLines() -> [String] {
        let at = Date(timeIntervalSince1970: 1_000)
        let kinds: [HydrangeaGateRawEvent.Kind] = [.exec, .write, .read, .connect, .mount, .unknown(99)]
        let actions: [HydrangeaGateRawEvent.Action] = [.observed, .wouldDeny, .denied, .reported, .unknown(7)]
        var lines: [String] = []
        var seq: UInt64 = 0
        for kind in kinds {
            for action in actions {
                for aux: UInt32 in [0, 1, 8, 9, 443] {
                    seq += 1
                    let raw = HydrangeaGateRawEvent(
                        seq: seq, subjectID: seq % 3 == 0 ? 0 : HydrangeaGateSubject.id(for: a),
                        cgroupID: seq % 2 == 0 ? 0 : 4242, dropped: seq / 4, pid: UInt32(seq),
                        kind: kind, action: action, aux: aux, comm: "comm\(seq % 5)", path: "/t/\(seq)")
                    let event = HydrangeaGateEvent(
                        raw: raw, containerID: "ws-control", session: seq % 4 == 0 ? nil : a, at: at,
                        generationID: seq % 5 == 0 ? "" : "gen-1")
                    lines.append(render(event))
                }
            }
        }
        return lines
    }

    // MARK: Coordinator scenarios

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ line: String) { lock.withLock { items.append(line) } }
        var lines: [String] { lock.withLock { items } }
    }

    final class ModeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: GoldenGateMode
        init(_ mode: GoldenGateMode) { stored = mode }
        var mode: GoldenGateMode {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    actor Holds {
        var holds: [HydrangeaGateLockHold] = []
        func set(_ h: [HydrangeaGateLockHold]) { holds = h }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    final class FakeTransport: HydrangeaGateTransport, @unchecked Sendable {
        let generationID: String
        let tag: String
        let recorder: Recorder
        private let lock = NSLock()
        private var result: Result<HydrangeaGateApplyResult, Error>
        private var subscribed = 0
        private let batches: AsyncStream<[HydrangeaGateRawEvent]>
        let feed: AsyncStream<[HydrangeaGateRawEvent]>.Continuation

        init(tag: String, generation: String = "g1", recorder: Recorder,
             result: Result<HydrangeaGateApplyResult, Error> = .success(.init(supported: true, registeredSubjects: 2, mode: "observe")))
        {
            self.tag = tag
            self.generationID = generation
            self.recorder = recorder
            self.result = result
            (batches, feed) = AsyncStream<[HydrangeaGateRawEvent]>.makeStream()
        }

        var subscriptions: Int { lock.withLock { subscribed } }

        func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
            recorder.add("push \(tag)/\(generationID)\n" + render(plan))
            return try lock.withLock { result }.get()
        }

        func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {
            lock.withLock { subscribed += 1 }
            for await batch in batches { await onBatch(batch) }
        }
    }

    static func providers(
        _ holds: Holds, _ recorder: Recorder, credentials: Bool = true
    ) -> HydrangeaGateProviders {
        let m = members()
        return HydrangeaGateProviders(
            lockState: { await holds.holds },
            session: { sid in m[sid] },
            scratchOwner: { short in [a, b, worker, other].first { $0.short.lowercased() == short } },
            credentialPaths: { sid in credentials ? ["/home/\(sid.short)/.netrc", "/home/\(sid.short)/.npmrc"] : [] },
            sharedRoots: { descriptor in descriptor.writableMounts },
            environmentChanged: { change in recorder.add(render(change)) })
    }

    static func status(_ gate: HydrangeaGateCoordinator, _ name: String, _ recorder: Recorder) async {
        recorder.add("status \(name) \(await gate.status(container: name)?.description ?? "nil")")
    }

    static func coordinatorLines(_ make: GoldenCoordinatorFactory) async -> [String] {
        let recorder = Recorder()
        let holds = Holds()
        let modeBox = ModeBox(.observe)

        // C1: a shared control container through start, execs, lock changes and a mode cycle.
        do {
            recorder.add("# C1")
            let gate = make(scratchPrefix) { modeBox.mode }
            await gate.install(providers(holds, recorder))
            let t = FakeTransport(tag: "ctl", recorder: recorder)
            await gate.containerRunning(sharedControl, transport: t)
            await gate.containerRunning(sharedControl, transport: t)
            await gate.willStartExec(container: "phys-1", execID: "exec-a", session: a)
            await gate.willStartExec(container: "phys-1", execID: "exec-w", session: worker)
            await gate.willStartExec(container: "phys-1", execID: "exec-b", session: b)
            await gate.willStartExec(container: "phys-1", execID: "exec-s", session: stranger)
            await holds.set([.init(holder: a, domain: "dev", path: "x.swift"), .init(holder: b, domain: "dev", path: "docs")])
            await gate.repushAll()
            await gate.repushAll()
            modeBox.mode = .enforce
            await gate.repushAll()
            modeBox.mode = .off
            await gate.repushAll()
            await gate.willStartExec(container: "phys-1", execID: "exec-off", session: a)
            modeBox.mode = .observe
            await gate.repushAll()
            await status(gate, "phys-1", recorder)
            recorder.add("by-logical \(await gate.statusByLogicalName().sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
            await gate.containerStopped("phys-1")
            await status(gate, "phys-1", recorder)
        }

        // C2: a session-kind start whose name is a scratch box's becomes a scratch subject.
        do {
            recorder.add("# C2")
            let gate = make(scratchPrefix) { .observe }
            await gate.install(providers(holds, recorder))
            let t = FakeTransport(tag: "scr", recorder: recorder)
            await gate.containerRunning(
                .init(containerID: "phys-scr", logicalName: "ws-scr-bbbbbbbb-box", kind: .session,
                      writableMounts: ["/ctl/wt/b", "/ctl/repo/.git"]),
                transport: t)
            await gate.willStartExec(container: "phys-scr", execID: "ignored", session: a)
            await gate.repushAll()
            let unknown = FakeTransport(tag: "scr-unknown", recorder: recorder)
            await gate.containerRunning(
                .init(containerID: "phys-scr2", logicalName: "ws-scr-ffffffff-box", kind: .session,
                      writableMounts: ["/ctl/wt/b"]),
                transport: unknown)
        }

        // C3: before the host installs its inputs nothing is pushed unless the mode is off.
        do {
            recorder.add("# C3")
            let gate = make(scratchPrefix) { .observe }
            let t = FakeTransport(tag: "early", recorder: recorder)
            await gate.containerRunning(sharedControl, transport: t)
            await gate.willStartExec(container: "phys-1", execID: "exec-a", session: a)
            await status(gate, "phys-1", recorder)
            await gate.install(providers(holds, recorder, credentials: false))
            await gate.repushAll()
            await status(gate, "phys-1", recorder)

            let offGate = make(scratchPrefix) { .off }
            let off = FakeTransport(
                tag: "off", recorder: recorder,
                result: .success(.init(supported: true, registeredSubjects: 0, mode: "off")))
            await offGate.containerRunning(sharedControl, transport: off)
            await status(offGate, "phys-1", recorder)
        }

        // C4: guests that cannot gate, and a push that fails.
        do {
            recorder.add("# C4")
            let gate = make(scratchPrefix) { .observe }
            await gate.install(providers(holds, recorder))
            let stock = FakeTransport(
                tag: "stock", recorder: recorder,
                result: .success(.init(supported: false, registeredSubjects: 0, mode: "unsupported")))
            await gate.containerRunning(.init(containerID: "stock", logicalName: "ws-stock", kind: .session, writableMounts: []), transport: stock)
            let old = FakeTransport(
                tag: "old", recorder: recorder,
                result: .failure(Failure(description: "RPCError: unimplemented: Method not found: SetGatePolicy")))
            await gate.containerRunning(.init(containerID: "old", logicalName: "ws-old", kind: .session, writableMounts: []), transport: old)
            let failing = FakeTransport(
                tag: "failing", recorder: recorder, result: .failure(Failure(description: "deadline exceeded")))
            await gate.containerRunning(.init(containerID: "failing", logicalName: "ws-failing", kind: .session, writableMounts: []), transport: failing)
            await gate.willStartExec(container: "old", execID: "e", session: a)
            await gate.willStartExec(container: "failing", execID: "e", session: a)
            await gate.repushAll()
            for name in ["stock", "old", "failing"] { await status(gate, name, recorder) }
            recorder.add("subscriptions stock=\(stock.subscriptions) old=\(old.subscriptions)")
        }

        // C5: the exec-binding window keeps the newest 256.
        do {
            recorder.add("# C5")
            let gate = make(scratchPrefix) { .observe }
            await gate.install(providers(holds, recorder, credentials: false))
            let t = FakeTransport(tag: "window", recorder: Recorder())
            await gate.containerRunning(sharedControl, transport: t)
            for i in 0..<300 {
                await gate.willStartExec(container: "phys-1", execID: "e\(i)", session: i % 2 == 0 ? a : b)
            }
            if let last = await gate.lastPushedPlan(container: "phys-1") { recorder.add(render(last)) }
        }

        // C6: guest events are attributed and typed; a new generation starts over.
        do {
            recorder.add("# C6")
            let gate = make(scratchPrefix) { .observe }
            await gate.install(providers(holds, recorder, credentials: false))
            let first = FakeTransport(tag: "ev", generation: "g1", recorder: recorder)
            await gate.containerRunning(sharedControl, transport: first)
            await gate.willStartExec(container: "phys-1", execID: "exec-a", session: a)
            var spins = 0
            while first.subscriptions == 0 && spins < 400 {
                try? await Task.sleep(for: .milliseconds(5))
                spins += 1
            }
            var iterator = gate.sink.stream.makeAsyncIterator()
            first.feed.yield([
                .init(seq: 1, subjectID: HydrangeaGateSubject.id(for: a), cgroupID: 77, dropped: 3, pid: 10,
                      kind: .write, action: .wouldDeny, aux: 1, comm: "python3", path: "/ctl/wt/a/x.swift"),
                .init(seq: 2, subjectID: 12345, pid: 11, kind: .exec, action: .observed, comm: "sh", path: "/bin/sh"),
                .init(seq: 3, subjectID: 0, dropped: 2, pid: 12, kind: .connect, action: .observed, aux: 443,
                      comm: "curl", path: "tcp4 1.2.3.4:443"),
            ])
            if let batch = await iterator.next() {
                for e in batch {
                    // The receive time is the host clock; the rest is pinned.
                    let fixed = HydrangeaGateEvent(
                        containerID: e.containerID, sessionID: e.sessionID, kind: e.kind, target: e.target,
                        verdict: e.verdict, timestamp: Date(timeIntervalSince1970: 0), seq: e.seq, pid: e.pid,
                        command: e.command, writeOperation: e.writeOperation, port: e.port,
                        subjectID: e.subjectID, cgroupID: e.cgroupID, generationID: e.generationID,
                        guestDropped: e.guestDropped)
                    recorder.add(render(fixed))
                }
            }
            recorder.add("guest-dropped \(await gate.guestDroppedEvents(container: "phys-1"))")
            let second = FakeTransport(tag: "ev", generation: "g2", recorder: recorder)
            await gate.containerRunning(sharedControl, transport: second)
            recorder.add("guest-dropped-after-replace \(await gate.guestDroppedEvents(container: "phys-1"))")
            first.feed.finish()
            second.feed.finish()
        }
        return recorder.lines
    }

    /// The whole golden text: every projection scenario, the helpers, event decoding and the
    /// coordinator flows.
    static func text(_ make: GoldenCoordinatorFactory) async -> String {
        var lines: [String] = []
        for (name, plan) in projectionScenarios() {
            lines.append("## \(name)")
            lines.append(render(plan))
        }
        lines.append("## helpers")
        lines += helperLines()
        lines.append("## events")
        lines += eventLines()
        lines.append("## coordinator")
        lines += await coordinatorLines(make)
        return lines.joined(separator: "\n") + "\n"
    }
}
