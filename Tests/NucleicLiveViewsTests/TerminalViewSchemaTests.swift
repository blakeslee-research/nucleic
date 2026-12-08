import Foundation
import NucleicLiveViews
import HydrangeaProtocol
import Testing

@Suite("Terminal view schema")
struct TerminalViewSchemaTests {
    @Test("malformed inputs are refused and resizes clamp")
    func inputRejects() {
        #expect(TerminalInput(body: .object(["op": .string("keys")]), blob: nil) == nil)
        #expect(TerminalInput(body: .object(["op": .string("keys")]), blob: Data()) == nil)
        #expect(TerminalInput(body: .object(["op": .string("reply")]), blob: nil) == nil)
        #expect(TerminalInput(body: .object(["op": .string("resize")]), blob: nil) == nil)
        #expect(TerminalInput(body: .object(["op": .string("rm")]), blob: nil) == nil)
        #expect(TerminalInput(body: .null, blob: nil) == nil)
        let resize = TerminalInput(
            body: .object(["op": .string("resize"), "cols": .number(9999), "rows": .number(1)]),
            blob: nil)
        #expect(resize == .resize(
            cols: TerminalViewParams.colsRange.upperBound,
            rows: TerminalViewParams.rowsRange.lowerBound))
    }
}
