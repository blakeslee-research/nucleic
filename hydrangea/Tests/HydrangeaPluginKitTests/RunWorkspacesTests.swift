import Foundation
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

/// A workspace port that records the activity notes it receives.
private final class ActivityPort: HydrangeaWorkspaceExecPort, @unchecked Sendable {
    struct Note: Equatable {
        let attachment: WorkspaceRunAttachment
        let kind: ContainerTurnActivityKind
        let at: UInt64?
        let expects: Bool?
    }

    private let lock = NSLock()
    private var _notes: [Note] = []
    var notes: [Note] { lock.withLock { _notes } }

    func prepare(
        _ placement: WorkspacePlacement, session: SessionID, endpoint: ToolEndpointLease?
    ) async throws -> PreparedWorkspace {
        PreparedWorkspace(placement: placement, workdir: "/")
    }
    func launch(_ spec: ProcessSpec, in workspace: PreparedWorkspace, as user: WorkspaceUser?)
        async throws -> any ProcessHandle
    { FakeProcessHandle() }
    func attachRun(_ workspace: PreparedWorkspace, onLost: @escaping @Sendable () async -> Void)
        async -> WorkspaceRunAttachment?
    { nil }
    func release(_ workspace: PreparedWorkspace, attachment: WorkspaceRunAttachment?) async {}
    func diagnoseAbnormalExit(_ workspace: PreparedWorkspace) async -> WorkspaceExitDiagnosis? { nil }
    func noteRunActivity(
        _ attachment: WorkspaceRunAttachment, _ kind: ContainerTurnActivityKind,
        atUptimeNanos: UInt64?, expectsActivity: Bool?
    ) {
        lock.withLock {
            _notes.append(Note(attachment: attachment, kind: kind, at: atUptimeNanos, expects: expectsActivity))
        }
    }
}

/// The host-neutral run-workspace helpers plugins use (A2 P9 prerequisites).
@Suite struct RunWorkspacesTests {
    @Test func aThreadedHostsPortWinsAndTheFallbackIsNotBuilt() {
        let host = FakeRuntimeHost()
        var built = 0
        let resolved = RunWorkspaces.resolved(host: host) {
            built += 1
            return ActivityPort()
        }
        #expect(built == 0)
        #expect((resolved as? FakeWorkspaceExec) === host.workspaceExec)
    }

    @Test func withoutAHostTheFallbackIsThePort() {
        let fallback = ActivityPort()
        let resolved = RunWorkspaces.resolved(host: nil) { fallback }
        #expect((resolved as? ActivityPort) === fallback)
    }

    /// `publish` forwards every milestone to the port with its timestamp and expectation, the same
    /// shape the decode loops called on their own publisher.
    @Test func activityForwardsToThePortsNote() {
        let port = ActivityPort()
        let attachment = WorkspaceRunAttachment(id: "run-1", leaseID: UUID())
        let activity = WorkspaceRunActivity(workspaces: port, attachment: attachment)
        activity.publish(.decodedEvent, at: 10)
        activity.publish(.modelStreamOpen, at: 20, expectsActivity: true)
        activity.publish(.pendingControl, at: 30, expectsActivity: false)
        activity.publish(.rawOutput)
        let notes = port.notes
        #expect(notes.count == 4)
        guard notes.count == 4 else { return }
        #expect(notes[0] == .init(attachment: attachment, kind: .decodedEvent, at: 10, expects: nil))
        #expect(notes[1] == .init(attachment: attachment, kind: .modelStreamOpen, at: 20, expects: true))
        #expect(notes[2] == .init(attachment: attachment, kind: .pendingControl, at: 30, expects: false))
        #expect(notes[3].kind == .rawOutput)
        #expect(notes[3].at != nil)
        #expect(activity.attachment == attachment)
    }
}
