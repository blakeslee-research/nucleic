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
    /// An in-memory SDK container engine that records the execs it receives.
    private actor RecordingEngine: ContainerWorkspaceEngine {
        nonisolated let kind: WorkspaceEngineKind = "test.recording"
        private var running: Set<String> = []
        private(set) var execs: [(String, WorkspaceExec)] = []

        func probe() async -> WorkspaceHostProfile { WorkspaceHostProfile(offers: []) }
        func reconcileDisk(keep: WorkspaceKeepSet) async {}
        func reclaimMemoryNow() async {}
        func stopAllForRelocation() async {}
        func ensureRunning(_ spec: ContainerSpec) async throws -> WorkspaceStarted {
            running.insert(spec.name)
            return WorkspaceStarted(name: spec.name, hostGateway: "192.168.64.1", generation: 1)
        }
        func exec(_ name: String, _ exec: WorkspaceExec) async throws -> any ProcessHandle {
            execs.append((name, exec))
            return InertProcessHandle()
        }
        func runCapturing(name: String, argv: [String], env: [String: String], user: WorkspaceUser)
            async -> (exitCode: Int32, output: String)?
        { running.contains(name) ? (0, "") : nil }
        func stop(name: String) async { running.remove(name) }
        func restart(name: String) async -> Bool { running.contains(name) }
        func remove(name: String) async -> Bool { running.remove(name) != nil }
        func isRunning(_ name: String) async -> Bool { running.contains(name) }
        func containerExists(_ name: String) async -> Bool { running.contains(name) }
        func list() async -> [String] { running.sorted() }
        func sampleResourceUsage(name: String) async -> WorkspaceUsageSample? { nil }
        func currentDownloadProgress() async -> WorkspaceDownloadProgress? { nil }
        func probeControlPlane(name: String) async -> WorkspaceControlPlaneProbe { .responsive }
        func resetNetwork() async {}
        func diagnoseKill(name: String) async -> WorkspaceExitDiagnosis {
            WorkspaceExitDiagnosis(running: running.contains(name), oomKills: 3, sample: nil)
        }
        func removeDefaultRootfs() async {}
        func prefetchDefaultImage() async {}
        func checkDefaultImageUpdate() async -> WorkspaceImageUpdateStatus { .upToDate }
    }

    private struct InertProcessHandle: ProcessHandle {
        var stdoutLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var stderrLines: AsyncThrowingStream<Data, Error> { AsyncThrowingStream { $0.finish() } }
        var processID: Int32 { 1 }
        func writeLine(_ data: Data) throws {}
        func closeStdin() {}
        func sendSignal(_ sig: Int32) {}
        func wait() async -> Int32 { 0 }
    }

    /// Prepare is the manager's start under a lease; launch carries the lease owner as typed
    /// attribution and turns the spawn-attempt env key into the exec's attempt id; release is
    /// `finished(name:)`, once.
    @Test func containerRunsGoThroughTheManagerUnderALease() async throws {
        let engine = RecordingEngine()
        let manager = NucleicWorkspaceHost().containerManager(engine: engine)
        let port = NucleicWorkspaceExec(containerManager: manager, endpoint: nil)
        let spec = ContainerSpec(
            name: "nucleic-adapter-test", image: "i", mounts: [], workdir: "/wt", env: [:],
            idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/h", runAsUID: 501,
            runAsGID: 20, role: .sessionContainer)
        let workspace = try await port.prepare(.container(spec), session: session, endpoint: nil)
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
                env: [ContainerSpawnPhaseHooks.environmentKey: attempt, "KEEP": "1"]),
            in: workspace, as: nil)
        let (name, exec) = try #require(await engine.execs.first)
        #expect(name == "nucleic-adapter-test")
        #expect(exec.argv == ["claude", "-p"])
        #expect(exec.workdir == "/wt")
        #expect(exec.env == ["KEEP": "1"])
        #expect(exec.user == WorkspaceUser(uid: 501, gid: 20))
        #expect(exec.attribution == WorkspaceExecAttribution(sessionID: session, spawnAttemptID: attempt))

        #expect(await port.diagnoseAbnormalExit(workspace)?.oomKills == 3)
        await port.release(workspace, attachment: nil)
        await port.release(workspace, attachment: nil)
        #expect(port.adapter.heldLeaseCount == 0)
        #expect(await port.diagnoseAbnormalExit(workspace)?.oomKills == 3)
    }
    #endif
}
