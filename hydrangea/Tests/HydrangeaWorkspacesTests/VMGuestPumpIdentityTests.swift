import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

private final class IdentitySink: WorkspaceObservationSink, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [HydrangeaTraceObservation] = []

    func observe(_ observation: HydrangeaTraceObservation) { lock.withLock { items.append(observation) } }

    var environments: [(SessionID, HydrangeaTraceEnvironment)] {
        lock.withLock {
            items.compactMap {
                guard case .environment(let session, let environment, _) = $0 else { return nil }
                return (session, environment)
            }
        }
    }
}

/// OPT-TRACE-IDENTITY item 4: a Linux guest declares its coverage under the id its own shell events
/// and the tool target use (`linux-vm:<name>`, kind `linuxVM`), not under the macOS guest's
/// `mac-vm:` id. (A VM used only through the session's `*_vm_exec` tools reports no exec to the
/// observer and so declares nothing at all: that gap is unchanged and reads `unknown` either way.)
@Suite("VM guest pump identity", .serialized)
struct VMGuestPumpIdentityTests {
    static let linuxVM = "nucleic-lin-1"
    static let macVM = "nucleic-mac-1"
    static let session = SessionID(rawValue: "pump-id-a")
    static let other = SessionID(rawValue: "pump-id-b")
    static let roots: VMGuestEndpointSecurityPump.Roots = { session, _ in
        [.init(path: "/work/\(session.rawValue)", scope: .known(.worktree))]
    }

    private func rig() -> (IdentitySink, VMGuestEndpointSecurityPump, WorkspaceEngineObserver, WorkspaceEngineObserver) {
        let sink = IdentitySink()
        let pump = VMGuestEndpointSecurityPump(
            downstream: sink, source: nil,
            capability: VMGuestEndpointSecurityCapability(expectedExtensionID: "com.example.guest.es"),
            roots: Self.roots, nowMs: { 1_790_000_000_000 })
        let mac = WorkspaceEngineObserver(
            environmentKind: .macVM, namePrefix: "mac-vm:", nowMs: { 1_790_000_000_000 })
        let linux = WorkspaceEngineObserver(
            environmentKind: .linuxVM, namePrefix: "linux-vm:", nowMs: { 1_790_000_000_000 })
        mac.setSink(pump)
        linux.setSink(pump)
        return (sink, pump, mac, linux)
    }

    private func exec(_ observer: WorkspaceEngineObserver, vm: String, session: SessionID) {
        observer.execStarted(
            container: vm, generation: nil, execID: "exec-\(session.rawValue)",
            exec: WorkspaceExec(
                argv: ["/bin/sh"], workdir: "/work",
                attribution: WorkspaceExecAttribution(sessionID: session)),
            pid: nil, kernelReports: false)
    }

    @Test func aLinuxGuestDeclaresUnderTheLinuxIdentityWithShellCoverage() {
        let (sink, _, _, linux) = rig()
        exec(linux, vm: Self.linuxVM, session: Self.session)
        let declared = sink.environments
        #expect(declared.count == 1)
        let environment = declared[0].1
        #expect(declared[0].0 == Self.session)
        #expect(environment.environment == HydrangeaTraceEnvironmentRef(.linuxVM, id: "linux-vm:" + Self.linuxVM))
        #expect(environment.coverage == .shellOnly)
        #expect(environment.gate == "es:absent")
        #expect(environment.roots.map(\.path) == ["/work/pump-id-a"])
        // The shell feed's reference for the same guest.
        #expect(environment.environment.id == "linux-vm:" + Self.linuxVM)
    }

    @Test func aLinuxGuestDeclaresOncePerSessionAndAgainAfterAStop() {
        let (sink, _, _, linux) = rig()
        exec(linux, vm: Self.linuxVM, session: Self.session)
        exec(linux, vm: Self.linuxVM, session: Self.session)
        #expect(sink.environments.count == 1)
        exec(linux, vm: Self.linuxVM, session: Self.other)
        #expect(sink.environments.count == 2)
        linux.containerStopped(container: Self.linuxVM, generation: nil)
        // The stop's own `environment` (coverage none, gate stopped) is forwarded, then a new exec
        // declares the guest again.
        let afterStop = sink.environments.count
        exec(linux, vm: Self.linuxVM, session: Self.session)
        let last = sink.environments.last
        #expect(sink.environments.count == afterStop + 1)
        #expect(last?.1.environment.id == "linux-vm:" + Self.linuxVM)
        #expect(last?.1.coverage == .shellOnly)
    }

    /// The macOS guest is unchanged: declared by the mapper under `mac-vm:`.
    @Test func aMacGuestStillDeclaresUnderTheMacIdentity() {
        let (sink, _, mac, _) = rig()
        exec(mac, vm: Self.macVM, session: Self.session)
        let ids = sink.environments.map(\.1.environment)
        #expect(ids == [HydrangeaTraceEnvironmentRef(.macVM, id: "mac-vm:" + Self.macVM)])
    }

    /// Reverted (a Linux guest reported through the macOS observer, as before): it is declared
    /// under a macOS identity that nothing else uses.
    @Test func aLinuxGuestReportedThroughTheMacObserverIsDeclaredAsAMacVM() {
        let (sink, _, mac, _) = rig()
        exec(mac, vm: Self.linuxVM, session: Self.session)
        #expect(sink.environments.map(\.1.environment.kind) == [.known(.macVM)])
    }
}
