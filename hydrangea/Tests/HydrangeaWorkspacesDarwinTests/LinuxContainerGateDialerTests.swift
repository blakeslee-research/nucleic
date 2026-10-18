// The Apple-containerization engine's gate is the SDK's shared guest transport over this engine's
// dialer (C1 X1); only the vendored-type conversion is the engine's.
#if os(macOS)
import Containerization
import Foundation
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesDarwin

@Suite("Containerization gate dialer (C1 X1)")
struct LinuxContainerGateDialerTests {
    @Test("the wire policy maps field for field onto the vendored GatePolicy")
    func policy() {
        let wire = HydrangeaGateWirePolicy(
            mode: .enforce, roots: ["/w"],
            rules: [HydrangeaGateRule(subjectID: 7, read: false, write: true, enforce: true, path: "/w/a")],
            bindings: [HydrangeaGateBinding(containerID: "box", execID: "e1", subjectID: 7)])
        #expect(LinuxContainerGateDialer.policy(wire) == GatePolicy(
            mode: .enforce, roots: ["/w"],
            rules: [GateRule(subjectID: 7, read: false, write: true, enforce: true, path: "/w/a")],
            bindings: [GateBinding(containerID: "box", execID: "e1", subjectID: 7)]))
        for mode in WorkspaceGateMode.allCases {
            let mapped = LinuxContainerGateDialer.policy(
                HydrangeaGateWirePolicy(mode: mode, roots: [], rules: [], bindings: []))
            #expect(mapped.mode?.rawValue == mode.rawValue)
        }
    }

    @Test("vendored events map onto raw events, unknown codes kept")
    func raw() {
        let event = GateEvent(
            seq: 3, subjectID: 7, cgroupID: 9, dropped: 1, pid: 42, kind: .write,
            action: .unknown(12), aux: 2, comm: "sh", path: "/w/a")
        #expect(LinuxContainerGateDialer.raw(event) == HydrangeaGateRawEvent(
            seq: 3, subjectID: 7, cgroupID: 9, dropped: 1, pid: 42, kind: .write,
            action: .unknown(12), aux: 2, comm: "sh", path: "/w/a"))
    }
}
#endif
