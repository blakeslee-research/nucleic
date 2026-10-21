import Foundation
import Testing
import HydrangeaCore

@testable import NucleicCore

/// Kernel gate G3: the app's side of the lock table → per-container gate policy projection
/// (docs/HYDRANGEAOS_KERNEL_GATE.md). The pure projection, event decoding and their golden moved to
/// the SDK with the gate core in C1 W3 (hydrangea/Tests/HydrangeaWorkspacesTests/Gate/); what stays
/// here is what needs the app: its lock manager, its mode setting and names, and its trace feed.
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

    /// A grant/grant/release sequence on the app's real lock manager, projected after each step.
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

    /// The app's scratch-box names classify with the app's naming.
    @Test func scratchOwnerShortParsesTheAppScratchName() {
        let prefix = ContainerManager.agentContainerNamePrefix
        #expect(prefix == "nucleic-scr-")
        #expect(prefix == WorkspaceNaming.nucleic.scratchNamePrefix)
        #expect(HydrangeaGateContainerDescriptor.scratchOwnerShort(
            logicalName: "nucleic-scr-abcd1234-scratch2-beta", scratchPrefix: prefix) == "abcd1234")
        #expect(HydrangeaGateContainerDescriptor.scratchOwnerShort(
            logicalName: "nucleic-control", scratchPrefix: prefix) == nil)
    }

    /// The setting keeps its key, values and observe default, and reaches the policy the
    /// coordinator reads at every push.
    @Test func modeFlagDefaultsToObserve() async {
        let suite = "hydrangea-gate-mode-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        await ContainerServiceSettings.withDefaults(store) {
            #expect(ContainerServiceSettings.kernelGateModeKey == "nucleic.container.kernelGateMode")
            #expect(ContainerServiceSettings.kernelGateMode == .observe)
            #expect(ContainerServiceSettings.workspacePolicy().gate.mode == .observe)
            #expect(NucleicWorkspaceHost.policy().gate.mode == .observe)
            store.set("enforce", forKey: ContainerServiceSettings.kernelGateModeKey)
            #expect(ContainerServiceSettings.kernelGateMode == .enforce)
            #expect(NucleicWorkspaceHost.policy().gate.mode == .enforce)
            store.set("off", forKey: ContainerServiceSettings.kernelGateModeKey)
            #expect(NucleicWorkspaceHost.policy().gate.mode == .off)
            store.set("bogus", forKey: ContainerServiceSettings.kernelGateModeKey)
            #expect(ContainerServiceSettings.kernelGateMode == .observe)
            #expect(NucleicWorkspaceHost.policy().gate.mode == .observe)
        }
        // The app's name is the SDK's mode, so stored strings read back unchanged.
        #expect(HydrangeaGateMode.self == WorkspaceGateMode.self)
        #expect(HydrangeaGateMode.allCases.map(\.rawValue) == ["off", "observe", "enforce"])
    }
}

/// C3 A3: the trace evidence the app derives from the gate's environment.
@Suite struct HydrangeaGateEvidenceProjectionTests {
    private let a = SessionID(rawValue: "AAAAAAAA-0000-0000-0000-000000000001")

    private func members() -> [SessionID: HydrangeaGateSessionInfo] {
        [a: .init(sessionID: a, lockIdentity: a, worktree: "/ctl/wt/a", gitDir: "/ctl/repo/.git", domain: "dev")]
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

    @Test func credentialPathsAreNormalizedAbsoluteAndUnique() {
        let paths = AppStore.hydrangeaGateCredentialPaths(home: "/sessions/s1/claude-home")
        #expect(Set(paths).count == paths.count)
        #expect(paths.allSatisfy { HydrangeaGateProjection.normalizedAbsolute($0) == $0 })
        // Fed through the projection they become report-only rules and nothing else.
        let plan = HydrangeaGateProjection.plan(
            container: .init(containerID: "p", logicalName: "c", kind: .session,
                             writableMounts: ["/sessions"]),
            execBindings: [("e", a)], members: members(), holds: [], mode: .enforce,
            sharedRoots: ["/sessions/s1/claude-home"], credentialPaths: paths)
        #expect(plan.rules.count == paths.count && plan.rules.allSatisfy { !$0.enforce && !$0.write })
        #expect(plan.roots.contains("/sessions/s1/claude-home"))
    }
}
