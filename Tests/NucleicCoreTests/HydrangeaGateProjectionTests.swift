import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

/// Kernel gate G3: the lock table → per-container gate policy projection
/// (docs/HYDRANGEAOS_KERNEL_GATE.md). Pure; no Containerization.
@Suite struct HydrangeaGateProjectionTests {
    private let a = SessionID(rawValue: "AAAAAAAA-0000-0000-0000-000000000001")
    private let b = SessionID(rawValue: "BBBBBBBB-0000-0000-0000-000000000002")
    private let worker = SessionID(rawValue: "CCCCCCCC-0000-0000-0000-000000000003")
    private let other = SessionID(rawValue: "DDDDDDDD-0000-0000-0000-000000000004")

    private let shared = HydrangeaGateContainerDescriptor(
        containerID: "phys-1", logicalName: "nucleic-control", kind: .session,
        writableMounts: ["/ctl", "/sessions"])

    private func members() -> [SessionID: HydrangeaGateSessionInfo] {
        [
            a: .init(sessionID: a, lockIdentity: a, worktree: "/ctl/wt/a", gitDir: "/ctl/repo/.git", domain: "dev"),
            b: .init(sessionID: b, lockIdentity: b, worktree: "/ctl/wt/b/", gitDir: "/ctl/repo/.git", domain: "dev"),
            // An Orchestra worker shares its supervisor's checkout and lock identity.
            worker: .init(sessionID: worker, lockIdentity: a, worktree: "/ctl/wt/a", gitDir: "/ctl/repo/.git", domain: "dev"),
            other: .init(sessionID: other, lockIdentity: other, worktree: "/ctl/wt/o", gitDir: nil, domain: "main"),
        ]
    }

    private func subject(_ s: SessionID) -> UInt64 { HydrangeaGateSubject.id(for: s) }

    private func holds(_ lm: LockManager) async -> [HydrangeaGateLockHold] {
        await lm.rawState().holds.map {
            HydrangeaGateLockHold(holder: $0.session, domain: $0.domain.ref, path: $0.path)
        }
    }

    /// A grant/grant/release sequence on a real lock manager, projected after each step.
    @Test func projectsLockSequenceIntoRules() async {
        let lm = LockManager()
        let execs: [(execID: String, session: SessionID)] = [("exec-a", a), ("exec-b", b), ("exec-o", other)]

        // Nothing held: bindings and roots only.
        var plan = HydrangeaGateProjection.plan(
            container: shared, execBindings: execs, members: members(), holds: await holds(lm), mode: .observe)
        #expect(plan.mode == .observe)
        #expect(plan.rules.isEmpty)
        #expect(plan.bindings == [
            .init(containerID: "phys-1", execID: "exec-a", subjectID: subject(a)),
            .init(containerID: "phys-1", execID: "exec-b", subjectID: subject(b)),
            .init(containerID: "phys-1", execID: "exec-o", subjectID: subject(other)),
        ])
        #expect(plan.roots == ["/ctl/repo/.git", "/ctl/wt/a", "/ctl/wt/b", "/ctl/wt/o"])

        // A takes Sources/x.swift in dev: bound to A in A's tree; the non-holder rule in B's tree;
        // nothing for `other`, whose domain differs.
        #expect(await lm.acquire(a, domain: LockDomain("dev"), files: ["Sources/x.swift"]) == .granted)
        plan = HydrangeaGateProjection.plan(
            container: shared, execBindings: execs, members: members(), holds: await holds(lm), mode: .observe)
        #expect(plan.rules == [
            .lock(path: "/ctl/wt/a/Sources/x.swift", holder: subject(a)),
            .lock(path: "/ctl/wt/b/Sources/x.swift", holder: subject(a)),
        ])

        // B takes docs/ (a directory prefix) too.
        #expect(await lm.acquire(b, domain: LockDomain("dev"), files: ["docs"]) == .granted)
        plan = HydrangeaGateProjection.plan(
            container: shared, execBindings: execs, members: members(), holds: await holds(lm), mode: .enforce)
        #expect(plan.mode == .enforce)
        #expect(plan.rules == [
            .lock(path: "/ctl/wt/a/Sources/x.swift", holder: subject(a)),
            .lock(path: "/ctl/wt/a/docs", holder: subject(b)),
            .lock(path: "/ctl/wt/b/Sources/x.swift", holder: subject(a)),
            .lock(path: "/ctl/wt/b/docs", holder: subject(b)),
        ])
        #expect(plan.rules.allSatisfy { $0.enforce && $0.write && !$0.read })

        // A releases: only B's rows remain.
        await lm.releaseAll(a)
        plan = HydrangeaGateProjection.plan(
            container: shared, execBindings: execs, members: members(), holds: await holds(lm), mode: .observe)
        #expect(plan.rules == [
            .lock(path: "/ctl/wt/a/docs", holder: subject(b)),
            .lock(path: "/ctl/wt/b/docs", holder: subject(b)),
        ])
    }

    /// Orchestra: a worker's exec binds to its supervisor's subject, so the supervisor's lock is
    /// the worker's own rule (allowed) rather than a non-holder rule (denied).
    @Test func orchestraWorkerSharesSupervisorSubject() {
        let plan = HydrangeaGateProjection.plan(
            container: shared, execBindings: [("exec-w", worker)], members: members(),
            holds: [.init(holder: a, domain: "dev", path: "f.swift")], mode: .enforce)
        #expect(plan.bindings == [.init(containerID: "phys-1", execID: "exec-w", subjectID: subject(a))])
        #expect(plan.rules == [.lock(path: "/ctl/wt/a/f.swift", holder: subject(a))])
    }

    /// A scratch box: one whole-container binding to its owner; roots are its writable mounts; rules
    /// only for paths under those mounts.
    @Test func scratchContainerBindsWholeContainerToOwner() {
        let scratch = HydrangeaGateContainerDescriptor(
            containerID: "nucleic-scr-bbbbbbbb-scratch1", logicalName: "nucleic-scr-bbbbbbbb-scratch1",
            kind: .scratch(owner: b), writableMounts: ["/ctl/wt/b", "/ctl/repo/.git"])
        let plan = HydrangeaGateProjection.plan(
            container: scratch, execBindings: [("ignored", a)], members: members(),
            holds: [.init(holder: a, domain: "dev", path: "Sources/x.swift"),
                    .init(holder: b, domain: "dev", path: "README.md")],
            mode: .observe)
        #expect(plan.bindings == [
            .init(containerID: "nucleic-scr-bbbbbbbb-scratch1", execID: nil, subjectID: subject(b)),
        ])
        #expect(plan.roots == ["/ctl/repo/.git", "/ctl/wt/b"])
        #expect(plan.rules == [
            .lock(path: "/ctl/wt/b/README.md", holder: subject(b)),
            .lock(path: "/ctl/wt/b/Sources/x.swift", holder: subject(a)),
        ])
    }

    @Test func offProjectsAnEmptyTable() {
        let plan = HydrangeaGateProjection.plan(
            container: shared, execBindings: [("exec-a", a)], members: members(),
            holds: [.init(holder: a, domain: "dev", path: "x")], mode: .off)
        #expect(plan == HydrangeaGatePlan(mode: .off))
    }

    @Test func malformedLockPathsNeverReachTheKernel() {
        #expect(HydrangeaGateProjection.join("/w", "a/./b") == "/w/a/b")
        #expect(HydrangeaGateProjection.join("/w/", "a//b/") == "/w/a/b")
        #expect(HydrangeaGateProjection.join("/w", "../escape") == nil)
        #expect(HydrangeaGateProjection.join("/w", "/abs") == nil)
        #expect(HydrangeaGateProjection.join("/w", "") == nil)
        #expect(HydrangeaGateProjection.join("relative", "x") == nil)
        #expect(HydrangeaGateProjection.join("/w", String(repeating: "x", count: 5000)) == nil)
    }

    @Test func subjectsAreStableAndNeverAny() {
        #expect(subject(a) == subject(SessionID(rawValue: a.rawValue)))
        #expect(subject(a) != subject(b))
        #expect(subject(a) != 0)
    }

    @Test func scratchOwnerShortParsesTheScratchName() {
        let prefix = "nucleic-scr-"
        #expect(HydrangeaGateContainerDescriptor.scratchOwnerShort(
            logicalName: "nucleic-scr-abcd1234-scratch2-beta", scratchPrefix: prefix) == "abcd1234")
        #expect(HydrangeaGateContainerDescriptor.scratchOwnerShort(
            logicalName: "nucleic-control", scratchPrefix: prefix) == nil)
    }

    @Test func modeFlagDefaultsToObserve() async {
        let suite = "hydrangea-gate-mode-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        await ContainerServiceSettings.withDefaults(store) {
            #expect(ContainerServiceSettings.kernelGateMode == .observe)
            store.set("enforce", forKey: ContainerServiceSettings.kernelGateModeKey)
            #expect(ContainerServiceSettings.kernelGateMode == .enforce)
            store.set("bogus", forKey: ContainerServiceSettings.kernelGateModeKey)
            #expect(ContainerServiceSettings.kernelGateMode == .observe)
        }
    }

    /// Raw guest events decode into the typed app event.
    @Test func decodesRawEvents() {
        let at = Date(timeIntervalSince1970: 1_000)
        let write = HydrangeaGateEvent(
            raw: .init(seq: 7, subjectID: subject(a), pid: 42, kind: .write, action: .wouldDeny,
                       aux: 8, comm: "python3", path: "/ctl/wt/b/x"),
            containerID: "nucleic-control", session: a, at: at)
        #expect(write.kind == .write)
        #expect(write.verdict == .wouldDeny)
        #expect(write.writeOperation == .rename)
        #expect(write.port == nil)
        #expect(write.sessionID == a)
        #expect(write.target == "/ctl/wt/b/x")
        #expect(write.timestamp == at)
        #expect(write.id == "nucleic-control#7")

        let connect = HydrangeaGateEvent(
            raw: .init(seq: 8, subjectID: 0, pid: 1, kind: .connect, action: .observed, aux: 443,
                       comm: "curl", path: "tcp4 1.2.3.4:443"),
            containerID: "c", session: nil, at: at)
        #expect(connect.kind == .connect && connect.port == 443 && connect.writeOperation == nil)

        let cred = HydrangeaGateEvent(
            raw: .init(seq: 9, subjectID: 0, pid: 1, kind: .read, action: .reported, comm: "cat", path: "/x/.env"),
            containerID: "c", session: nil, at: at)
        #expect(cred.kind == .credentialRead && cred.verdict == .observed)

        let denied = HydrangeaGateEvent(
            raw: .init(seq: 10, subjectID: 0, pid: 1, kind: .unknown(99), action: .denied, comm: "x", path: "/p"),
            containerID: "c", session: nil, at: at)
        #expect(denied.kind == .unknown && denied.verdict == .denied)
    }
}

/// C3 A3: the roots and credential report rules the trace's evidence needs.
@Suite struct HydrangeaGateEvidenceProjectionTests {
    private let a = SessionID(rawValue: "AAAAAAAA-0000-0000-0000-000000000001")
    private let shared = HydrangeaGateContainerDescriptor(
        containerID: "phys-1", logicalName: "nucleic-control", kind: .session,
        writableMounts: ["/ctl", "/sessions"])

    private func members() -> [SessionID: HydrangeaGateSessionInfo] {
        [a: .init(sessionID: a, lockIdentity: a, worktree: "/ctl/wt/a", gitDir: "/ctl/repo/.git", domain: "dev")]
    }

    private func plan(
        _ descriptor: HydrangeaGateContainerDescriptor? = nil, mode: HydrangeaGateMode = .observe,
        sharedRoots: [String] = [], credentialPaths: [String] = []
    ) -> HydrangeaGatePlan {
        HydrangeaGateProjection.plan(
            container: descriptor ?? shared, execBindings: [("e", a)], members: members(), holds: [],
            mode: mode, sharedRoots: sharedRoots, credentialPaths: credentialPaths)
    }

    @Test func noExtrasLeavesTheSessionPlanUnchanged() {
        let p = plan()
        #expect(p.roots == ["/ctl/repo/.git", "/ctl/wt/a"])
        #expect(p.rules.isEmpty && p.droppedRoots.isEmpty)
    }

    @Test func sharedMountsBecomeRootsUnlessAlreadyCovered() {
        let p = plan(sharedRoots: ["/sessions/s1/claude-home", "/ctl/wt/a/sub", "/ctl/repo/.git"])
        #expect(p.roots == ["/ctl/repo/.git", "/ctl/wt/a", "/sessions/s1/claude-home"])
        #expect(p.droppedRoots.isEmpty)
    }

    @Test func overTheCapTheBroadestMountsAreDroppedAndNamed() {
        let mounts = (0..<70).map { "/m/deep/\($0)" } + ["/m"]
        let p = plan(sharedRoots: mounts)
        #expect(p.roots.count == 64)
        #expect(p.roots.contains("/ctl/wt/a") && p.roots.contains("/ctl/repo/.git"))
        #expect(!p.roots.contains("/m"))
        #expect(p.droppedRoots.contains("/m"))
        #expect(p.roots.count + p.droppedRoots.count == 2 + 71)
    }

    @Test func credentialPathsAreReportOnlyReadRulesEvenInEnforceMode() {
        for mode in [HydrangeaGateMode.observe, .enforce] {
            let p = plan(mode: mode, credentialPaths: ["/sessions/s1/claude-home/.netrc"])
            let rule = p.rules.first { $0.path == "/sessions/s1/claude-home/.netrc" }
            #expect(rule == HydrangeaGateRule.report(path: "/sessions/s1/claude-home/.netrc"))
            #expect(rule?.read == true && rule?.write == false && rule?.enforce == false)
            #expect(rule?.subjectID == 0)
        }
        #expect(plan(mode: .off, credentialPaths: ["/x/.netrc"]).rules.isEmpty)
    }

    @Test func aScratchBoxKeepsOnlyCredentialPathsUnderItsMounts() {
        let scratch = HydrangeaGateContainerDescriptor(
            containerID: "phys-2", logicalName: "nucleic-agent-aaaaaaaa-box", kind: .scratch(owner: a),
            writableMounts: ["/ctl/wt/a"])
        let p = plan(scratch, credentialPaths: ["/ctl/wt/a/.env", "/sessions/s1/claude-home/.netrc"])
        #expect(p.rules.map(\.path) == ["/ctl/wt/a/.env"])
    }

    @Test func environmentChangeBecomesPerMemberCoverageAndRoots() {
        let change = HydrangeaGateEnvironmentChange(
            logicalName: "nucleic-control", status: .active(mode: "observe", subjects: 2),
            mode: "observe", isScratch: false,
            roots: ["/ctl/repo/.git", "/ctl/wt/a", "/sessions/s1/claude-home"], droppedRoots: [],
            credentialRules: 3, members: [members()[a]!])
        let env = AppStore.hydrangeaTraceEnvironment(change, member: members()[a]!, agentPid: 9)
        #expect(env.agentPid == 9 && env.gate == "gate: observe")
        #expect(env.coverage.has(.credentialReads) && env.coverage.has(.fileWrites))
        #expect(env.roots.map(\.scope.known) == [.gitDir, .worktree, .sharedMount])

        let capped = HydrangeaGateEnvironmentChange(
            logicalName: "nucleic-control", status: .active(mode: "observe", subjects: 1),
            mode: "observe", isScratch: false, roots: [], droppedRoots: ["/m"], credentialRules: 0,
            members: [members()[a]!])
        let cappedEnv = AppStore.hydrangeaTraceEnvironment(capped, member: members()[a]!, agentPid: nil)
        #expect(!cappedEnv.coverage.has(.fileWrites) && !cappedEnv.coverage.has(.credentialReads))

        let down = HydrangeaGateEnvironmentChange(
            logicalName: "nucleic-control", status: .unavailable("stock"), mode: nil, isScratch: false,
            roots: [], droppedRoots: [], credentialRules: 0, members: [])
        #expect(AppStore.hydrangeaTraceEnvironment(down, member: members()[a]!, agentPid: nil)
            .coverage == .shellOnly)
    }

    @Test func credentialPathsAreRootedInTheAgentHome() {
        let paths = AppStore.hydrangeaGateCredentialPaths(home: "/sessions/s1/claude-home")
        #expect(paths.contains("/sessions/s1/claude-home/.codex/auth.json"))
        #expect(paths.contains("/sessions/s1/claude-home/.nucleic-git-credentials"))
        #expect(!paths.contains { $0.hasSuffix("/.ssh") || $0.hasSuffix(".ssh/config") })
    }
}
