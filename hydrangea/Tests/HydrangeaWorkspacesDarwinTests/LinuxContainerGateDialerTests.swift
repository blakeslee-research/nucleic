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

    @Test("vendored stream records map onto the SDK's records (C3 A5 seam)")
    func records() {
        let event = GateEvent(
            seq: 4, subjectID: 7, cgroupID: 9, dropped: 0, pid: 42, kind: .connect,
            action: .observed, aux: 0, comm: "curl", path: "93.184.215.14:443")
        #expect(LinuxContainerGateDialer.record(.events([event])) == .events([
            LinuxContainerGateDialer.raw(event)
        ]))
        #expect(LinuxContainerGateDialer.record(.resolver(GateResolverRecord(
            afterSeq: 3, qname: "example.com", qtype: 1, cnameChain: ["edge.example.net"],
            addresses: ["93.184.215.14"], ttlSeconds: 60, rcode: 0)))
            == .resolver(HydrangeaGateResolverRecord(
                afterSeq: 3, qname: "example.com", qtype: 1, cnameChain: ["edge.example.net"],
                addresses: ["93.184.215.14"], ttlSeconds: 60, rcode: 0)))
        #expect(LinuxContainerGateDialer.record(.binding(GateBindingRecord(
            containerID: "box", execID: "e1", cgroupID: 9, subjectID: 7)))
            == .binding(HydrangeaGateBindingRecord(
                containerID: "box", execID: "e1", cgroupID: 9, subjectID: 7)))
    }

    @Test("record mapping keeps an init binding's nil exec, a failed answer's rcode, IPv6 and event order (C3 A5)")
    func recordsEdgeShapes() {
        #expect(LinuxContainerGateDialer.record(.binding(GateBindingRecord(
            containerID: "box", execID: nil, cgroupID: 1, subjectID: 0)))
            == .binding(HydrangeaGateBindingRecord(
                containerID: "box", execID: nil, cgroupID: 1, subjectID: 0)))
        #expect(LinuxContainerGateDialer.record(.resolver(GateResolverRecord(
            afterSeq: 0, qname: "nx.example", qtype: 28, cnameChain: [],
            addresses: [], ttlSeconds: 0, rcode: 2)))
            == .resolver(HydrangeaGateResolverRecord(
                afterSeq: 0, qname: "nx.example", qtype: 28, cnameChain: [],
                addresses: [], ttlSeconds: 0, rcode: 2)))
        #expect(LinuxContainerGateDialer.record(.resolver(GateResolverRecord(
            afterSeq: 8, qname: "v6.example", qtype: 28, cnameChain: [],
            addresses: ["2606:4700::1", "2606:4700::2"], ttlSeconds: 300, rcode: 0)))
            == .resolver(HydrangeaGateResolverRecord(
                afterSeq: 8, qname: "v6.example", qtype: 28, cnameChain: [],
                addresses: ["2606:4700::1", "2606:4700::2"], ttlSeconds: 300, rcode: 0)))
        let first = GateEvent(
            seq: 1, subjectID: 1, cgroupID: 2, dropped: 0, pid: 3, kind: .connect,
            action: .observed, aux: 443, comm: "a", path: "tcp4 1.2.3.4:443")
        let second = GateEvent(
            seq: 2, subjectID: 1, cgroupID: 2, dropped: 0, pid: 3, kind: .exec,
            action: .observed, aux: 0, comm: "a", path: "/bin/a")
        #expect(LinuxContainerGateDialer.record(.events([first, second])) == .events([
            LinuxContainerGateDialer.raw(first), LinuxContainerGateDialer.raw(second),
        ]))
    }
}
#endif
