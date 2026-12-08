import Testing
@testable import NucleicCore

@Suite("Unified patch parser")
struct UnifiedPatchTests {
    @Test func parsesMultipleHunksAndAdvancesBothLineNumbers() {
        let patch = """
        @@ -1,3 +1,4 @@ func first()
         context one
        -old value
        +new value
         context two
        +new tail
        @@ -10 +11,2 @@ func second()
        -old second
        +new second
        +another line
        """

        let parsed = UnifiedPatch.parse(patch)

        #expect(parsed.preamble.isEmpty)
        #expect(parsed.hunks.count == 2)
        #expect(parsed.hunks[0].oldRange == .init(start: 1, count: 3))
        #expect(parsed.hunks[0].newRange == .init(start: 1, count: 4))
        #expect(parsed.hunks[0].context == "func first()")
        #expect(parsed.hunks[0].lines.map(\.kind) == [
            .context, .deletion, .addition, .context, .addition,
        ])
        #expect(parsed.hunks[0].lines.map(\.oldLineNumber) == [1, 2, nil, 3, nil])
        #expect(parsed.hunks[0].lines.map(\.newLineNumber) == [1, nil, 2, 3, 4])

        #expect(parsed.hunks[1].oldRange == .init(start: 10, count: 1))
        #expect(parsed.hunks[1].newRange == .init(start: 11, count: 2))
        #expect(parsed.hunks[1].lines.map(\.oldLineNumber) == [10, nil, nil])
        #expect(parsed.hunks[1].lines.map(\.newLineNumber) == [nil, 11, 12])
    }

}
