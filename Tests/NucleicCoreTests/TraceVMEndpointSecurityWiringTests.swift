#if os(macOS)
import Foundation
import HydrangeaCore
import HydrangeaNode
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import NucleicCore

/// The app's half of the macOS guest's Endpoint Security slice (C4 Brief E,
/// hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6): the macOS VM engine reports through
/// `VMGuestEndpointSecurityPump`, so a session's first exec in a VM declares a truthful shell-only
/// `environment` (gate `es:absent`) in the node's trace, and a leased VM's goes to the lease's
/// owner instead. These pumps are built without a source, so every VM reads `es:absent`; the gated
/// source the app installs is covered by `TraceVMEndpointSecurityGatedSourceTests`.
@MainActor
@Suite("TraceIngest VM Endpoint Security wiring", .serialized)
struct TraceVMEndpointSecurityWiringTests {
    private let session = SessionID(rawValue: "trace-vm-es")
    private let vm = "dev-mac"
    private let nowMs: UInt64 = 1_790_000_000_000

    private func makeTrace(enabled: Bool) throws -> HydrangeaNodeTrace {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trace-vm-es-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("hydrangea", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 5, count: 32))
        let project = UUID()
        let sessionID = session
        return HydrangeaNodeTrace(
            configuration: .init(enabled: enabled, durabilityStoreRoot: root),
            store: HydrangeaTraceStore(shardStoreRoot: root, keyProvider: { _ in key }),
            keyring: HydrangeaTraceKeyring(provider: { _ in key }),
            dependencies: .init(
                resolveSession: { id in
                    id == sessionID
                        ? .init(sessionID: id, projectUUID: project, generation: 1, worktree: "/wt")
                        : nil
                },
                ownerDeviceID: { "this-mac" },
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }))
    }

    /// The macOS VM engine's observer, reporting through the app's pump over `sink`.
    private func engine(
        over sink: WorkspaceTraceSink, leaseTap: LeaseGuestTraceTap? = nil
    ) -> (WorkspaceEngineObserver, VMGuestEndpointSecurityPump) {
        // Direct roots: the app's lookup is not answered on the main thread these tests run on.
        let pump = NucleicVMEndpointSecurity.makePump(
            downstream: sink, roots: { _, _ in [.init(path: "/wt", scope: .known(.worktree))] },
            leaseTap: leaseTap)
        let now = nowMs
        let observer = WorkspaceEngineObserver(
            environmentKind: .macVM, namePrefix: VMGuestEndpointSecurityMapper.environmentPrefix,
            nowMs: { now })
        observer.setSink(pump)
        return (observer, pump)
    }

    private func exec(_ observer: WorkspaceEngineObserver, id: String = "exec-1") {
        observer.execStarted(
            container: vm, generation: nil, execID: id,
            exec: WorkspaceExec(
                argv: ["/usr/bin/make"], workdir: "/wt",
                attribution: WorkspaceExecAttribution(sessionID: session)),
            pid: 77, kernelReports: false)
    }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        for _ in 0..<500 {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return try await condition()
    }

    private func environments(_ trace: HydrangeaNodeTrace) async throws -> [HydrangeaTraceEnvironment] {
        try await trace.storedEvents(sessionID: session).compactMap {
            guard case .environment(let environment) = $0.body else { return nil }
            return environment
        }
    }

    @Test func aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace() async throws {
        let trace = try makeTrace(enabled: true)
        let sink = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        let delivered = LeaseEventLog()
        let now = nowMs
        let tap = LeaseGuestTraceTap(host: { "this-mac" }, nowMs: { now }) { _, events in
            delivered.add(events)
            return true
        }
        let owner = SessionID(rawValue: "lease-owner")
        tap.host(guest: vm, as: LeaseHostedWorkspace(
            leaseID: UUID(), owner: owner, workspaceClass: .macOSVM, guestWorktree: "/guest/wt"))
        let (observer, _) = engine(over: sink, leaseTap: tap)
        exec(observer)

        #expect(await eventually {
            delivered.environments.contains { $0.gate == "es:absent" }
        })
        let reported = try #require(delivered.environments.last { $0.gate == "es:absent" })
        #expect(reported.coverage == .shellOnly)
        // The lease owner's trace is where it belongs; the local trace never saw the environment.
        #expect(try await environments(trace).isEmpty)
    }
}

/// What a lease tap's sink was handed, in order.
private final class LeaseEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [HydrangeaTraceEvent] = []

    func add(_ new: [HydrangeaTraceEvent]) { lock.withLock { events += new } }

    var environments: [HydrangeaTraceEnvironment] {
        lock.withLock {
            events.compactMap {
                guard case .environment(let environment) = $0.body else { return nil }
                return environment
            }
        }
    }
}
#endif
