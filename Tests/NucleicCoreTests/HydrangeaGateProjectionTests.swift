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

}

