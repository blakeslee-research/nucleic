#if os(Linux)
import Foundation
import Glibc
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

@Suite("The gate's securityfs records, host side")
struct HostKernelGateWireTests {
    @Test func rulesSubjectsAndRootsMatchTheFrozenLayouts() throws {
        let rules = try HostKernelGateWire.encodeRules([
            .lock(path: "/w/a", holder: 7), .report(path: "/h/.token"),
        ])
        // Header: magic "HGGT", version 1, count 2, reserved.
        #expect(Array(rules[0..<16]) == [
            0x48, 0x47, 0x47, 0x54, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0,
        ])
        // subject 7, mask W, enforce, path_len 4, "/w/a".
        #expect(Array(rules[16..<32]) == [
            7, 0, 0, 0, 0, 0, 0, 0, 0x2, 1, 4, 0, 0x2F, 0x77, 0x2F, 0x61,
        ])
        #expect(GateBytes.rules(rules).map(\.3) == ["/w/a", "/h/.token"])
        #expect(GateBytes.rules(rules)[1].0 == 0 && GateBytes.rules(rules)[1].1 == 0x1)

        let subjects = HostKernelGateWire.encodeSubjects([
            .init(op: .add, cgroupID: 0x1122, subjectID: 9), .init(op: .del, cgroupID: 3, subjectID: 4),
        ])
        #expect(Array(subjects[0..<8]) == [0x48, 0x47, 0x53, 0x42, 1, 0, 0, 0])
        #expect(subjects.count == 8 + 2 * 24)
        #expect(GateBytes.subjects(subjects).map(\.0) == [0, 1])
        #expect(GateBytes.subjects(subjects)[0].1 == 0x1122)

        #expect(HostKernelGateWire.encodeRoots(["/a", "rel", "/b"]) == Array("/a\n/b\n".utf8))
        #expect(HostKernelGateWire.encodeRoots([]) == [0x0A])

        #expect(throws: HostKernelGateWire.EncodeError.relativePath("x")) {
            try HostKernelGateWire.encodeRules([.lock(path: "x", holder: 1)])
        }
    }

    /// The guest client's encoder (third_party/containerization/vminitd/Sources/VminitdCore/
    /// HydrangeaGate.swift, compiled standalone on 2026-10-16) printed these bytes for the same
    /// inputs; the host twin must match it byte for byte.
    @Test func bytesEqualTheGuestClientsEncoder() throws {
        func hex(_ bytes: [UInt8]) -> String {
            bytes.map { String($0, radix: 16).leftPadded(to: 2) }.joined()
        }
        let rules = try HostKernelGateWire.encodeRules([
            .lock(path: "/w/a", holder: 7), .report(path: "/h/.token"),
        ])
        #expect(hex(rules) == "484747540100000002000000000000000700000000000000020104002f772f61"
            + "0000000000000000010009002f682f2e746f6b656e")
        let subjects = HostKernelGateWire.encodeSubjects([
            .init(op: .add, cgroupID: 0x1122, subjectID: 9), .init(op: .del, cgroupID: 3, subjectID: 4),
        ])
        #expect(hex(subjects) == "48475342010000000000000000000000221100000000000009000000000000000"
            + "10000000000000003000000000000000400000000000000")
        #expect(hex(HostKernelGateWire.encodeRoots(["/a", "rel", "/b"])) == "2f610a2f620a")
    }

}

extension String {
    func leftPadded(to width: Int) -> String {
        String(repeating: "0", count: max(0, width - count)) + self
    }
}

#endif
