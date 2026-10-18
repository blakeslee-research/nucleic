#if os(Linux)
import Containerization
import Foundation
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesLinux

/// The microVM engine's gate is the SDK's shared guest transport over this engine's dialer (C1 X1);
/// only the vendored-type conversion is the engine's.
@Suite("MicroVM gate dialer (C1 X1)")
struct MicroVMGateTransportTests {
    @Test("the wire policy maps field for field onto the vendored GatePolicy")
    func policy() {
        let wire = HydrangeaGateWirePolicy(
            mode: .observe, roots: ["/w"],
            rules: [HydrangeaGateRule(subjectID: 7, read: true, write: false, enforce: false, path: "/w/.env")],
            bindings: [HydrangeaGateBinding(containerID: "box", execID: nil, subjectID: 7)])
        #expect(MicroVMGateDialer.policy(wire) == GatePolicy(
            mode: .observe, roots: ["/w"],
            rules: [GateRule(subjectID: 7, read: true, write: false, enforce: false, path: "/w/.env")],
            bindings: [GateBinding(containerID: "box", execID: nil, subjectID: 7)]))
        for mode in WorkspaceGateMode.allCases {
            let mapped = MicroVMGateDialer.policy(
                HydrangeaGateWirePolicy(mode: mode, roots: [], rules: [], bindings: []))
            #expect(mapped.mode?.rawValue == mode.rawValue)
        }
    }

    @Test("vendored events map onto raw events, unknown codes kept")
    func raw() {
        let event = GateEvent(
            seq: 3, subjectID: 7, cgroupID: 9, dropped: 1, pid: 42, kind: .unknown(99),
            action: .wouldDeny, aux: 2, comm: "sh", path: "/w/a")
        #expect(MicroVMGateDialer.raw(event) == HydrangeaGateRawEvent(
            seq: 3, subjectID: 7, cgroupID: 9, dropped: 1, pid: 42, kind: .unknown(99),
            action: .wouldDeny, aux: 2, comm: "sh", path: "/w/a"))
    }
}
#endif
