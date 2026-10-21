import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

/// C3 A3: the session's writable roots and report-only credential rules, normalized.
@Suite("Gate projection A3 roots and credential rules")
struct HydrangeaGateProjectionA3Tests {
    private let a = SessionID(rawValue: "AAAAAAAA-0000-0000-0000-000000000001")
    private let shared = HydrangeaGateContainerDescriptor(
        containerID: "phys-1", logicalName: "ws-control", kind: .session,
        writableMounts: ["/ctl", "/sessions"])

    private func plan(
        _ descriptor: HydrangeaGateContainerDescriptor? = nil, mode: WorkspaceGateMode = .observe,
        holds: [HydrangeaGateLockHold] = [], sharedRoots: [String] = [],
        credentialPaths: [String] = []
    ) -> HydrangeaGatePlan {
        HydrangeaGateProjection.plan(
            container: descriptor ?? shared, execBindings: [("e", a)],
            members: [a: .init(
                sessionID: a, lockIdentity: a, worktree: "/ctl/wt/a/", gitDir: "/ctl/repo/./.git",
                domain: "dev")],
            holds: holds, mode: mode, sharedRoots: sharedRoots, credentialPaths: credentialPaths)
    }

    @Test func worktreeGitDirHomeAndExtraMountsAreNormalizedRootsWithoutDuplicates() {
        let p = plan(sharedRoots: [
            "/sessions/s1/claude-home/", "/sessions/s1/../s1/claude-home", "/scratch/./x",
            "relative/path", "/ctl/wt/a/nested",
        ])
        #expect(p.roots == [
            "/ctl/repo/.git", "/ctl/wt/a", "/scratch/x", "/sessions/s1/claude-home",
        ])
        #expect(p.droppedRoots.isEmpty)
    }

    @Test func aScratchBoxRootsAreItsNormalizedMountsAndIgnoreSharedRoots() {
        let scratch = HydrangeaGateContainerDescriptor(
            containerID: "phys-2", logicalName: "ws-scr-aaaaaaaa-box", kind: .scratch(owner: a),
            writableMounts: ["/ctl/wt/a/", "/ctl/repo/.git"])
        let p = plan(scratch, sharedRoots: ["/elsewhere"])
        #expect(p.roots == ["/ctl/repo/.git", "/ctl/wt/a"])
    }

    @Test func credentialRulesAreNormalizedDeduplicatedAndPathOnly() {
        let p = plan(credentialPaths: [
            "/sessions/s1/claude-home/.netrc", "/sessions/s1/x/../claude-home/.netrc",
            "relative/.netrc", "/sessions/s1/claude-home/.aws/credentials",
        ])
        #expect(p.rules == [
            .report(path: "/sessions/s1/claude-home/.aws/credentials"),
            .report(path: "/sessions/s1/claude-home/.netrc"),
        ])
        // A report rule is a read-only rule for any subject; it can never deny.
        #expect(p.rules.allSatisfy { $0.subjectID == 0 && $0.read && !$0.write && !$0.enforce })
    }

    @Test func manyLocksNeverTruncateTheCredentialRules() {
        let holds = (0..<(HydrangeaGateProjection.maxRules + 50)).map {
            HydrangeaGateLockHold(holder: a, domain: "dev", path: "f\($0)")
        }
        let p = plan(holds: holds, credentialPaths: ["/h/.netrc", "/h/.codex/auth.json"])
        #expect(p.rules.count == HydrangeaGateProjection.maxRules)
        #expect(p.rules.filter { !$0.enforce }.map(\.path) == ["/h/.codex/auth.json", "/h/.netrc"])
    }

    @Test func offCarriesNeitherRootsNorCredentialRules() {
        let p = plan(mode: .off, sharedRoots: ["/m"], credentialPaths: ["/h/.netrc"])
        #expect(p.roots.isEmpty && p.rules.isEmpty && p.bindings.isEmpty)
    }
}
