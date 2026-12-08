import Foundation
import HydrangeaWorkspaceRuntime
import Testing

@testable import NucleicCore

/// The app's workspace-exec port on top of the SDK's `WorkspaceExecAdapter` (C1 D5): the container
/// manager as the container provider (a lease is `ensureRunning`, its release `finished(name:)`),
/// the tool endpoint as the control-socket binder, the session as typed exec attribution, and the
/// SDK's errors as the spawn failures the backends always saw.
@Suite("Workspace exec adapter (app, C1 D5)", .serialized)
struct WorkspaceExecAdapterAppTests {
    private let session = SessionID(rawValue: "11111111-2222-3333-4444-555555555555")

    private static let vm = VMSpec(
        name: "guest", guestOS: .linux, cpus: 2, memoryGiB: 4, idleTimeout: 60, guestUser: "agent")

    /// The tool endpoint serves only the tokens it leased; a released or foreign token brings the
    /// workspace up with no control plane, as an unregistered server always did.
    @Test func endpointBinderServesOnlyLeasedTokens() async throws {
        let endpoint = NucleicToolEndpoint(registry: ApprovalServerRegistry())
        let binder = NucleicEndpointBinder(endpoint: endpoint)
        #expect(!(await binder.serves(WorkspaceEndpointRef(token: "unknown"))))
        #expect(!(await binder.isListening(
            WorkspaceEndpointRef(token: "unknown"), on: .unixSocket(hostPath: "/nonexistent"))))
        await binder.noteHostShellSocket(WorkspaceEndpointRef(token: "unknown"), path: nil)
        do {
            _ = try await binder.bind(
                WorkspaceEndpointRef(token: "unknown"), to: .unixSocket(hostPath: "/nonexistent"))
            Issue.record("binding an unleased token should throw")
        } catch {}
    }

    #if os(macOS)
    #endif

    #if !os(Linux)
    private func spec(name: String, uid: Int? = 501, gid: Int? = 20) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "i", mounts: [], workdir: "/wt", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h", runAsUID: uid, runAsGID: gid,
            role: .sessionContainer)
    }

    /// Owner decision 2026-10-16 (reverses A2 P6's env-key rule): every session exec is attributed to
    /// the lease owner and so bound to its kernel-gate subject, whether or not the run's
    /// instrumentation put the session key in its env. An env-carried spawn attempt still becomes
    /// the attempt id and its phase observer.
    @Test func everyExecIsAttributedToTheLeaseOwner() async throws {
        let engine = RecordingContainerEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
        let workspace = try await port.prepare(
            .container(spec(name: "nucleic-adapter-unbound")), session: session, endpoint: nil)
        let attempt = UUID().uuidString
        _ = try await port.launch(
            ProcessSpec(
                executable: "codex", args: ["exec"], cwd: "/",
                env: [ContainerSpawnPhaseHooks.environmentKey: attempt, "KEEP": "1"]),
            in: workspace, as: nil)
        _ = try await port.launch(
            ProcessSpec(
                executable: "codex", args: ["exec"], cwd: "/",
                env: [NucleicExecConventions.sessionIDKey: ""]),
            in: workspace, as: nil)
        _ = try await port.launch(
            ProcessSpec(executable: "codex", args: ["exec"], cwd: "/", env: [:]),
            in: workspace, as: nil)
        let execs = await engine.execs.map(\.1)
        #expect(execs.count == 3)
        guard execs.count == 3 else { return }
        #expect(execs[0].attribution == WorkspaceExecAttribution(sessionID: session, spawnAttemptID: attempt))
        #expect(execs[0].env == ["KEEP": "1"])
        #expect(execs[0].onPhaseReport != nil)
        #expect(execs[1].attribution == WorkspaceExecAttribution(sessionID: session))
        #expect(execs[1].env == [NucleicExecConventions.sessionIDKey: ""])
        #expect(execs[1].onPhaseReport == nil)
        #expect(execs[2].attribution == WorkspaceExecAttribution(sessionID: session))
        #expect(execs[2].onPhaseReport == nil)
        await port.release(workspace, attachment: nil)
    }

    #endif
}
