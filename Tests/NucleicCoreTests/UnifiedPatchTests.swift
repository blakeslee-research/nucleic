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

    @Test func preservesRenameMetadataBeforeTheFirstHunk() {
        let patch = """
        diff --git a/Old.swift b/New.swift
        similarity index 96%
        rename from Old.swift
        rename to New.swift
        @@ -1 +1 @@
        -let oldName = 1
        +let newName = 1
        """

        let parsed = UnifiedPatch.parse(patch)

        #expect(parsed.preamble == [
            "diff --git a/Old.swift b/New.swift",
            "similarity index 96%",
            "rename from Old.swift",
            "rename to New.swift",
        ])
        #expect(parsed.hunks.count == 1)
        #expect(parsed.hunks[0].lines.map(\.text) == ["let oldName = 1", "let newName = 1"])
    }

    @Test func attachesNoNewlineMarkersToTheirPrecedingLines() {
        let patch = """
        @@ -4 +4 @@
        -old ending
        \\ No newline at end of file
        +new ending
        \\ No newline at end of file
        """

        let lines = UnifiedPatch.parse(patch).hunks[0].lines

        #expect(lines.count == 2)
        #expect(lines[0].hasNoNewlineMarker)
        #expect(lines[1].hasNoNewlineMarker)
        #expect(lines[0].oldLineNumber == 4)
        #expect(lines[1].newLineNumber == 4)
    }

    @Test func malformedInputDegradesToRawContentWithoutInventingLineNumbers() {
        let malformedHeader = """
        @@ not-a-range @@ context
        -still present
        +also present
        """
        let entirelyRaw = UnifiedPatch.parse(malformedHeader)
        #expect(entirelyRaw.hunks.isEmpty)
        #expect(entirelyRaw.preamble == [
            "@@ not-a-range @@ context", "-still present", "+also present",
        ])

        let malformedLine = UnifiedPatch.parse("""
        @@ -2 +2 @@
        this line lacks a diff prefix
        +valid addition
        """)
        #expect(malformedLine.hunks.count == 1)
        #expect(malformedLine.hunks[0].lines[0].kind == .raw)
        #expect(malformedLine.hunks[0].lines[0].text == "this line lacks a diff prefix")
        #expect(malformedLine.hunks[0].lines[0].oldLineNumber == nil)
        #expect(malformedLine.hunks[0].lines[1].newLineNumber == 2)
    }

    @Test func computesRepresentativeWordLevelRanges() {
        let first = UnifiedPatch.intralineDiff(
            old: "let total = oldValue + 1",
            new: "let total = newValue + 1")
        #expect(first.oldRanges == [12..<20])
        #expect(first.newRanges == [12..<20])

        let insertion = UnifiedPatch.intralineDiff(old: "color", new: "colour")
        #expect(insertion.oldRanges.isEmpty)
        #expect(insertion.newRanges == [4..<5])

        let identical = UnifiedPatch.intralineDiff(old: "unchanged", new: "unchanged")
        #expect(identical == .init(oldRanges: [], newRanges: []))
    }

    @Test func pairsOnlyEqualLengthDeletionAndAdditionRuns() {
        let paired = UnifiedPatch.parse("""
        @@ -1,2 +1,2 @@
        -let first = old
        -let second = old
        +let first = new
        +let second = new
        """).hunks[0].lines
        #expect(paired[0].intralineHighlights == [12..<15])
        #expect(paired[1].intralineHighlights == [13..<16])
        #expect(paired[2].intralineHighlights == [12..<15])
        #expect(paired[3].intralineHighlights == [13..<16])

        let unpaired = UnifiedPatch.parse("""
        @@ -1,2 +1 @@
        -one
        -two
        +replacement
        """).hunks[0].lines
        #expect(unpaired.allSatisfy { $0.intralineHighlights.isEmpty })
    }

    @Test func flagsWhitespaceOnlyPairs() {
        let lines = UnifiedPatch.parse("""
        @@ -1 +1 @@
        -let value = 1
        +let  value = 1
        """).hunks[0].lines

        #expect(lines[0].isWhitespaceOnlyChange)
        #expect(lines[1].isWhitespaceOnlyChange)
    }

    @Test func nilAndEmptyPatchesProduceAnEmptyModel() {
        #expect(UnifiedPatch.parse(nil).isEmpty)
        #expect(UnifiedPatch.parse("").isEmpty)
        #expect(UnifiedPatch.parse(nil).lineCount == 0)
    }
}
