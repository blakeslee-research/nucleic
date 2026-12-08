import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import Testing

/// Host launches are not under test here.
private struct NoLauncher: WorkspaceProcessLauncher {
    func launch(_ spec: ProcessSpec) async throws -> any ProcessHandle { FakeProcessHandle() }
}

/// A container provider that supervises its attached runs: records the activity it is fed and the
/// attach/detach order, and can report a loss for the live attachment.
private final class SupervisingProvider: WorkspaceRunSupervisingProvider, @unchecked Sendable {
    struct Activity: Equatable {
        let attachment: String
        let kind: ContainerTurnActivityKind
        let at: UInt64?
        let expects: Bool?
    }

    private let lock = NSLock()
    private var _calls: [String] = []
    private var _activity: [Activity] = []
    private var lossHandlers: [String: @Sendable (WorkspaceRunLoss) async -> Void] = [:]
    private var current: Set<String> = []

    var calls: [String] { lock.withLock { _calls } }
    var activity: [Activity] { lock.withLock { _activity } }

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        lock.withLock { _calls.append("acquire") }
        return WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: "phys", generation: 1, owner: owner, ownerGeneration: ownerGeneration,
            kind: kind, acquiredAt: Date())
    }

    func release(_ lease: WorkspaceLease) async { lock.withLock { _calls.append("release") } }

    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        await attach(lease) { _ in await onLost() }
    }

    func attach(
        _ lease: WorkspaceLease, onLoss: @escaping @Sendable (WorkspaceRunLoss) async -> Void
    ) async -> WorkspaceRunAttachment? {
        lock.withLock {
            _calls.append("attach")
            lossHandlers["run-7"] = onLoss
            current.insert("run-7")
        }
        // No lease id: the adapter fills it in.
        return WorkspaceRunAttachment(id: "run-7")
    }

    func detach(_ attachment: WorkspaceRunAttachment) async {
        lock.withLock {
            guard current.remove(attachment.id) != nil else { return }
            _calls.append("detach \(attachment.id)")
            lossHandlers[attachment.id] = nil
        }
    }

    func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        lock.withLock {
            _activity.append(
                Activity(attachment: attachment.id, kind: kind, at: atUptimeNanos, expects: expectsActivity))
        }
    }

    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        FakeProcessHandle()
    }

    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }

    /// Report a loss for the live run; `isCurrent` follows whether it is still attached.
    func lose(message: String) async {
        let handler = lock.withLock { lossHandlers["run-7"] }
        await handler?(
            WorkspaceRunLoss(
                attachment: WorkspaceRunAttachment(id: "run-7"), message: message,
                isCurrent: { [weak self] in self?.isAttached("run-7") == true }))
    }

    private func isAttached(_ id: String) -> Bool { lock.withLock { current.contains(id) } }
}

/// A provider with only the D5 attach (no loss reason, no activity record).
private actor PlainProvider: WorkspaceExecProvider {
    private var onLost: (@Sendable () async -> Void)?

    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease {
        WorkspaceLease(
            workspace: WorkspaceID(name: spec.logicalName ?? "host", workspaceClass: spec.workspaceClass),
            physicalName: "phys", generation: 1, owner: owner, ownerGeneration: ownerGeneration,
            kind: kind, acquiredAt: Date())
    }
    func release(_ lease: WorkspaceLease) async {}
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
    {
        self.onLost = onLost
        return WorkspaceRunAttachment(id: "plain-1")
    }
    func exec(_ exec: WorkspaceExec, in lease: WorkspaceLease) async throws -> any ProcessHandle {
        FakeProcessHandle()
    }
    func diagnoseExit(of workspace: WorkspaceID) async -> WorkspaceExitDiagnosis? { nil }
    func lose() async { await onLost?() }
}

/// What a loss callback saw.
private final class Losses: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [(WorkspaceRunAttachment, String, Bool)] = []
    func record(_ loss: WorkspaceRunLoss) {
        let current = loss.isCurrent()
        lock.withLock { seen.append((loss.attachment, loss.message, current)) }
    }
    var all: [(WorkspaceRunAttachment, String, Bool)] { lock.withLock { seen } }
}

/// A2 P6: the attachment owns the run's supervision. A supervising provider reports why it lost a run
/// and keeps the run's activity record; the adapter names the loss by the attachment it returned
/// and routes activity by the attachment's lease; `detachRun` ends supervision ahead of `release`.
@Suite("Workspace run supervision (A2 P6)")
struct WorkspaceRunSupervisionTests {
    private let session = SessionID(rawValue: "a2p6-supervision")

    private func container() -> ContainerSpec {
        ContainerSpec(
            name: "box", image: "img", mounts: [], workdir: "/wt", env: [:], idleTimeout: 60,
            agentHomeStaging: "/s", agentHomeWritable: "/h")
    }

    @Test("a supervising provider's loss names the normalized attachment and its reason")
    func supervisedLoss() async throws {
        let provider = SupervisingProvider()
        let adapter = WorkspaceExecAdapter(
            launcher: NoLauncher(), providers: WorkspaceExecAdapter.Providers(containers: provider))
        let workspace = try await adapter.prepare(.container(container()), session: session, endpoint: nil)
        let losses = Losses()
        let attachment = try #require(await adapter.attachRun(workspace) { losses.record($0) })
        #expect(attachment == WorkspaceRunAttachment(id: "run-7", leaseID: workspace.leaseID))

        await provider.lose(message: "replaced under the run")
        let seen = losses.all
        #expect(seen.count == 1)
        #expect(seen.first?.0 == attachment)
        #expect(seen.first?.1 == "replaced under the run")
        #expect(seen.first?.2 == true)
    }

}
