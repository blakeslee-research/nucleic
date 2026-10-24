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
/// owner instead. The guest has no `es-events` source yet, so every VM reads `es:absent`.
@MainActor
@Suite("TraceIngest VM Endpoint Security wiring", .serialized)
struct TraceVMEndpointSecurityWiringTests {
    private let session = SessionID(rawValue: "trace-vm-es")
    private let vm = "dev-mac"
    private let environmentID = "mac-vm:dev-mac"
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

    @Test func theExtensionIDIsTheOneTheGuestShips() {
        #expect(NucleicVMEndpointSecurity.extensionID == "xyz.blakeslee.hydrangea.vmagent.es")
    }

    @Test func aMacVMExecRecordsShellOnlyWithGateEsAbsentInTheNodesTrace() async throws {
        let trace = try makeTrace(enabled: true)
        let sink = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        let (observer, pump) = engine(over: sink)
        exec(observer)
        exec(observer)

        #expect(try await eventually { try await environments(trace).count >= 1 })
        let declared = try await environments(trace)
        #expect(declared.count == 1)
        let environment = try #require(declared.first)
        #expect(environment.environment == HydrangeaTraceEnvironmentRef(.macVM, id: environmentID))
        #expect(environment.coverage == .shellOnly)
        #expect(environment.gate == "es:absent")
        #expect(environment.roots == [.init(path: "/wt", scope: .known(.worktree))])
        // No source: nothing polls, and the sink saw the pump's environment and the exec.
        #expect(!pump.isPolling(vm: vm))
        #expect(pump.vmNames == [vm])
        let coverage = try await trace.coverage(sessionID: session)
        #expect(coverage.first(where: { $0.environment.id == environmentID })?.coverage == .shellOnly)
    }

    @Test func withTheTraceOffNothingReachesTheNode() async throws {
        let trace = try makeTrace(enabled: false)
        let sink = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        let (observer, _) = engine(over: sink)
        exec(observer)

        #expect(await eventually { sink.readout.ignoredWhileDisabled >= 2 })
        #expect(sink.status == .disabled)
        #expect(sink.readout.delivered == 0)
        #expect(await trace.diagnostics.processedBatches == 0)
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

    @Test func replacingTheEngineSinkClosesThePumpOverTheOldOne() async throws {
        let trace = try makeTrace(enabled: true)
        let sink = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        let (observer, pump) = engine(over: sink)
        #expect(NucleicVMEndpointSecurity.currentPump === pump)
        exec(observer)
        #expect(pump.vmNames == [vm])

        _ = AppStore.replaceHydrangeaTraceEngineSink(over: trace)
        #expect(NucleicVMEndpointSecurity.currentPump == nil)
        #expect(pump.vmNames.isEmpty)
        // An engine still holding the old pump hands the closed sink nothing the node would see.
        exec(observer, id: "exec-2")
        #expect(sink.readout.rejectedAfterClose >= 1)
        #expect(pump.vmNames.isEmpty)
    }

    @Test func theRootsLookupAnswersOffTheMainThreadAndNeverWaitsOnItself() async {
        let known = session
        let roots = NucleicVMEndpointSecurity.Roots { id in id == known ? "/wt" : nil }
        // Called from the main actor, the lookup is skipped rather than waited on.
        #expect(roots.roots(for: session, vm: vm).isEmpty)
        let found = await Task.detached { [session, vm] in roots.roots(for: session, vm: vm) }.value
        #expect(found == [.init(path: "/wt", scope: .known(.worktree))])
        let unknown = await Task.detached { [vm] in
            roots.roots(for: SessionID(rawValue: "other"), vm: vm)
        }.value
        #expect(unknown.isEmpty)
        // A relative path is not a checkout the guest can mount at the host's path.
        let relative = NucleicVMEndpointSecurity.Roots { _ in "wt" }
        let rejected = await Task.detached { [session, vm] in relative.roots(for: session, vm: vm) }.value
        #expect(rejected.isEmpty)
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
