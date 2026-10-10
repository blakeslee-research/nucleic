import Foundation
import Testing

@testable import HydrangeaProtocol

/// `SandboxMode` is persisted and, through the step checkpoint's resume context, will travel on the
/// transfer wire; its raw values are its encoding and must not move.
@Suite struct SandboxModeCodableTests {
    @Test func rawValuesArePinned() {
        #expect(SandboxMode.readOnly.rawValue == "read-only")
        #expect(SandboxMode.workspaceWrite.rawValue == "workspace-write")
        #expect(SandboxMode.fullAccess.rawValue == "danger-full-access")
    }

    @Test func encodesAsItsRawValueString() throws {
        let data = try JSONEncoder().encode([SandboxMode.readOnly, .workspaceWrite, .fullAccess])
        #expect(String(decoding: data, as: UTF8.self)
            == #"["read-only","workspace-write","danger-full-access"]"#)
    }

    @Test func decodesKnownValuesAndRejectsUnknownOnes() throws {
        let decoded = try JSONDecoder().decode(
            SandboxMode.self, from: Data(#""danger-full-access""#.utf8))
        #expect(decoded == .fullAccess)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SandboxMode.self, from: Data(#""yolo""#.utf8))
        }
    }
}
