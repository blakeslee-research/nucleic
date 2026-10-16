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

    private func expectSpawnFailure(
        _ expected: String, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            Issue.record("expected spawnFailed(\(expected))")
        } catch let error as BackendError {
            guard case .spawnFailed(let message) = error else {
                Issue.record("expected spawnFailed, got \(error)")
                return
            }
            #expect(message == expected)
        } catch {
            Issue.record("expected BackendError, got \(error)")
        }
    }

    @Test func thePortIsTheSDKAdapter() {
        let port = NucleicWorkspaceExec(containerManager: nil, endpoint: nil)
        #expect(port.adapter.heldLeaseCount == 0)
    }

    @Test func missingServicesFailWithTheOldWording() async {
        let port = NucleicWorkspaceExec(containerManager: nil, endpoint: nil)
        let container = ContainerSpec(
            name: "box", image: "i", mounts: [], workdir: "/w", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
        await expectSpawnFailure("no sandbox container service on this host") {
            _ = try await port.prepare(.container(container), session: session, endpoint: nil)
        }
        await expectSpawnFailure("no Linux VM service on this host") {
            _ = try await port.prepare(.vm(Self.vm), session: session, endpoint: nil)
        }
        let orphan = PreparedWorkspace(placement: .container(container), workdir: "/w")
        await expectSpawnFailure("no sandbox container service on this host") {
            _ = try await port.launch(
                ProcessSpec(executable: "true", args: [], cwd: "/"), in: orphan, as: nil)
        }
        #expect(await port.attachRun(orphan, onLost: {}) == nil)
        await port.release(orphan, attachment: nil)
        #expect(await port.diagnoseAbnormalExit(orphan) == nil)
    }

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
    /// The approval server behind the binder protocol binds and listens exactly as the control
    /// plane's direct calls did.
    @Test func approvalServerBinderBindsAUnixSocket() async throws {
        let path = "/tmp/wea-\(UUID().uuidString.prefix(8)).sock"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let server = MCPApprovalServer()
        let binder = ApprovalServerBinder(server: server)
        #expect(!(await binder.isListening(ApprovalServerBinder.endpoint, on: .unixSocket(hostPath: path))))
        let bound = try await binder.bind(ApprovalServerBinder.endpoint, to: .unixSocket(hostPath: path))
        #expect(bound == .unixSocket(hostPath: path))
        #expect(await binder.isListening(ApprovalServerBinder.endpoint, on: bound))
        await server.stop()
    }
    #endif

    #if !os(Linux)
    private func spec(name: String, uid: Int? = 501, gid: Int? = 20) -> ContainerSpec {
        ContainerSpec(
            name: name, image: "i", mounts: [], workdir: "/wt", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h", runAsUID: uid, runAsGID: gid,
            role: .sessionContainer)
    }

    /// Prepare is the manager's start under a lease; launch carries the lease owner as typed
    /// attribution and turns the spawn-attempt env key into the exec's attempt id; release is
    /// `finished(name:)`, once.
    @Test func containerRunsGoThroughTheManagerUnderALease() async throws {
        let engine = RecordingContainerEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
        let workspace = try await port.prepare(
            .container(spec(name: "nucleic-adapter-test")), session: session, endpoint: nil)
        #expect(workspace.containerName == "nucleic-adapter-test")
        #expect(workspace.hostShellSocketPath == nil)
        let lease = try #require(port.adapter.lease(for: workspace))
        #expect(workspace.leaseID == lease.id)
        #expect(lease.owner == session)
        #expect(lease.workspace == WorkspaceID(name: "nucleic-adapter-test", workspaceClass: .sessionContainer))
        #expect(lease.physicalName == "nucleic-adapter-test")

        let attempt = UUID().uuidString
        _ = try await port.launch(
            ProcessSpec(
                executable: "claude", args: ["-p"], cwd: "/ignored",
                env: [
                    ContainerSpawnPhaseHooks.environmentKey: attempt, "KEEP": "1",
                    NucleicExecConventions.sessionIDKey: session.rawValue,
                ]),
            in: workspace, as: nil)
        let (name, exec) = try #require(await engine.execs.first)
        #expect(name == "nucleic-adapter-test")
        #expect(exec.argv == ["claude", "-p"])
        #expect(exec.workdir == "/wt")
        #expect(exec.env == ["KEEP": "1", NucleicExecConventions.sessionIDKey: session.rawValue])
        #expect(exec.user == WorkspaceUser(uid: 501, gid: 20))
        #expect(exec.attribution == WorkspaceExecAttribution(sessionID: session, spawnAttemptID: attempt))
        #expect(exec.onPhaseReport != nil)

        #expect(await port.diagnoseAbnormalExit(workspace)?.oomKills == 3)
        await port.release(workspace, attachment: nil)
        await port.release(workspace, attachment: nil)
        #expect(port.adapter.heldLeaseCount == 0)
        #expect(await port.diagnoseAbnormalExit(workspace)?.oomKills == 3)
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

    /// A run's spawn observer travels through the port (A2 P9 prep): the exec carries the attempt
    /// on its lease-owner attribution, no env key reaches the child, and the engine's phase reports
    /// reach the observer. The recording engine has no emergency lane, so on macOS the manager
    /// registers no attached run: the attach is nil and no `.reserving` stamp precedes the engine's
    /// reports (the stamp needs a retained generation, as the backend's own did).
    @Test func theObservedLaunchCarriesTheSpawnObserver() async throws {
        let engine = RecordingContainerEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
        let workspace = try await port.prepare(
            .container(spec(name: "nucleic-adapter-observed")), session: session, endpoint: nil)
        #if os(macOS)
        let attachment = await port.attachRun(workspace) { _ in }
        #expect(attachment == nil)
        #endif
        let reports = PhaseReports()
        let attempt = UUID().uuidString
        _ = try await port.launch(
            ProcessSpec(executable: "claude", args: ["-p"], cwd: "/", env: ["KEEP": "1"]),
            in: workspace, as: nil,
            observing: WorkspaceSpawnObservation(attemptID: attempt) { reports.append($0) })
        let (_, exec) = try #require(await engine.execs.first)
        #expect(exec.env == ["KEEP": "1"])
        #expect(exec.attribution == WorkspaceExecAttribution(sessionID: session, spawnAttemptID: attempt))
        #if os(macOS)
        #expect(reports.all.isEmpty)
        #endif
        let before = reports.all.count
        exec.report(.dialing, generation: 7)
        #expect(reports.all.count == before + 1)
        #expect(reports.all.last == WorkspaceExecPhaseReport(phase: .dialing, generation: 7))
        #if os(macOS)
        if let attachment { await port.release(workspace, attachment: attachment) }
        #endif
        await port.release(workspace, attachment: nil)
    }

    /// The capability query and the post-mortem the backends now read through the port: a port
    /// serves containers exactly when a manager is wired; the control-plane probe is the engine's,
    /// by name, after release too; the kill diagnosis rebuilt from the port's DTO equals the
    /// manager's own, so the backends' kill messages are byte-identical.
    @Test func capabilityProbeAndPostMortemGoThroughThePort() async throws {
        #expect(!NucleicWorkspaceExec(containerManager: nil, endpoint: nil).servesContainers)
        let engine = RecordingContainerEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
        #expect(port.servesContainers)
        let workspace = try await port.prepare(
            .container(spec(name: "nucleic-adapter-probe")), session: session, endpoint: nil)
        #expect(await port.probeControlPlane(workspace) == .responsive)
        let diagnosis = try #require(await port.diagnoseAbnormalExit(workspace))
        #expect(
            ContainerKillDiagnosis(diagnosis)
                == (await manager.diagnoseContainerKill(name: "nucleic-adapter-probe")))
        await port.release(workspace, attachment: nil)
        #expect(await port.probeControlPlane(workspace) == .responsive)
        let host = try await port.prepare(.host, session: session, endpoint: nil)
        #expect(await port.probeControlPlane(host) == nil)
        await port.requestRecovery(host, .controlPlane)
    }

    /// The port's exec is the app-shaped exec the backends made before A2 P6, field for field: for
    /// the same env, argv and user the engine receives the same `WorkspaceExec` either way, except
    /// the attribution, which is now always the lease owner's (owner decision 2026-10-16) where the
    /// app-shaped exec bound only an env carrying a non-empty session key.
    @Test func thePortsExecEqualsTheAppShapedExec() async throws {
        let attempt = UUID().uuidString
        let envs: [[String: String]] = [
            [:],
            ["A": "1"],
            [NucleicExecConventions.sessionIDKey: session.rawValue, "A": "1"],
            [ContainerSpawnPhaseHooks.environmentKey: attempt],
            [
                ContainerSpawnPhaseHooks.environmentKey: attempt,
                NucleicExecConventions.sessionIDKey: session.rawValue,
            ],
            [NucleicExecConventions.sessionIDKey: ""],
        ]
        let users: [(Int?, Int?)] = [(nil, nil), (501, 20), (7, nil), (nil, 9), (0, 0)]
        for env in envs {
            for (uid, gid) in users {
                let engine = RecordingContainerEngine()
                let manager = NucleicWorkspaceHost().containerManager(engine: engine)
                let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
                let container = spec(name: "nucleic-adapter-parity", uid: uid, gid: gid)
                let workspace = try await port.prepare(
                    .container(container), session: session, endpoint: nil)
                _ = try await port.launch(
                    ProcessSpec(
                        executable: "agent", args: ["--x", "y"], cwd: "/ignored", env: env,
                        stdinMode: .pipe),
                    in: workspace, as: nil)
                _ = try await manager.exec(
                    name: container.name, workdir: container.workdir, env: env,
                    argv: ["agent", "--x", "y"], uid: uid, gid: gid)
                let execs = await engine.execs
                #expect(execs.count == 2)
                guard execs.count == 2 else { continue }
                let (viaPort, viaManager) = (execs[0], execs[1])
                #expect(viaPort.0 == viaManager.0)
                #expect(viaPort.1.argv == viaManager.1.argv)
                #expect(viaPort.1.env == viaManager.1.env)
                #expect(viaPort.1.workdir == viaManager.1.workdir)
                #expect(viaPort.1.user == viaManager.1.user)
                #expect(viaPort.1.stdin == viaManager.1.stdin)
                #expect(viaPort.1.memoryLimitBytes == viaManager.1.memoryLimitBytes)
                #expect(
                    viaPort.1.attribution
                        == WorkspaceExecAttribution(
                            sessionID: session,
                            spawnAttemptID: env[ContainerSpawnPhaseHooks.environmentKey]))
                // Where the app-shaped exec was bound, both bind identically.
                if viaManager.1.attribution != nil {
                    #expect(viaPort.1.attribution == viaManager.1.attribution)
                }
                #expect((viaPort.1.onPhaseReport == nil) == (viaManager.1.onPhaseReport == nil))
                await port.release(workspace, attachment: nil)
            }
        }
    }

    /// Detach and the activity note are safe on an attachment the provider never made (a stale or
    /// foreign one), and a host workspace has nothing to attach.
    @Test func supervisionCallsOnUnknownAttachmentsAreNoOps() async throws {
        let engine = RecordingContainerEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
        let workspace = try await port.prepare(
            .container(spec(name: "nucleic-adapter-stale")), session: session, endpoint: nil)
        let stale = WorkspaceRunAttachment(id: UUID().uuidString, leaseID: workspace.leaseID)
        port.noteRunActivity(stale, .decodedEvent, atUptimeNanos: nil, expectsActivity: nil)
        await port.detachRun(workspace, attachment: stale)
        await port.release(workspace, attachment: stale)
        #expect(port.adapter.heldLeaseCount == 0)
        let host = try await port.prepare(.host, session: session, endpoint: nil)
        #expect(await port.attachRun(host) { _ in } == nil)
    }
    #endif
}

/// Phase reports an observer received, in order.
final class PhaseReports: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [WorkspaceExecPhaseReport] = []
    func append(_ report: WorkspaceExecPhaseReport) { lock.withLock { reports.append(report) } }
    var all: [WorkspaceExecPhaseReport] { lock.withLock { reports } }
}
