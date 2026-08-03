import Testing

@testable import NucleicApp

/// Covers what a sent-message bubble hands to the typesetter in each state. The invariant that
/// matters is a ceiling: no state may ever pass CoreText an unbounded message, because that is
/// what froze the transcript's layout pass. The line accounting is the user-facing half — a
/// capped expansion has to say, truthfully, how much it left out.
struct UserMessageDisplayTests {
    private static func lines(_ count: Int, _ body: String = "line") -> String {
        (0..<count).map { "\(body) \($0)" }.joined(separator: "\n")
    }

    @Test func shortMessageIsNeitherLongNorCapped() {
        let display = UserMessageDisplay.resolve("just a quick question")
        #expect(display.isLong == false)
        #expect(display.certainlyLong == false)
        #expect(display.collapsedText == "just a quick question")
        #expect(display.expandedText == "just a quick question")
        #expect(display.omittedLineCount() == 0)
    }

    @Test func manyShortLinesCountAsLongWithoutTrippingTheProbeSkip() {
        // Well under every byte threshold, so only the newline count can make it long.
        let text = Self.lines(20, "x")
        let display = UserMessageDisplay.resolve(text)
        #expect(display.isLong)
        #expect(display.certainlyLong == false)
        #expect(display.expandedText == text)
    }

    @Test func certainlyLongMessageCollapsesToABoundedPrefix() {
        let text = String(repeating: "a", count: 10_000)
        let display = UserMessageDisplay.resolve(text)
        #expect(display.certainlyLong)
        #expect(display.isLong)
        #expect(display.collapsedText.count == UserMessageDisplay.certainlyLongCharacterCount)
        // Under the expansion ceiling, so expanding still reveals everything.
        #expect(display.expandedText == text)
        #expect(display.omittedLineCount() == 0)
    }

    @Test func hugeMessageCapsItsExpansionAndReportsTheRemainder() {
        let text = Self.lines(20_000)
        let display = UserMessageDisplay.resolve(text)

        #expect(display.certainlyLong)
        #expect(display.expandedText.utf8.count
            <= UserMessageDisplay.expandedCharacterCount + 1)
        #expect(display.expandedText.count < text.count)
        // Cut on a line boundary, so the reveal never stops mid-line.
        #expect(display.expandedText.hasSuffix("\n"))
        #expect(text.hasPrefix(display.expandedText))
        // Every line is accounted for: what is shown plus what is reported equals the message.
        let shown = display.expandedText.split(separator: "\n", omittingEmptySubsequences: false)
            .count - 1
        #expect(shown + display.omittedLineCount() == 20_000)
    }

    @Test func singleUnbrokenLineFallsBackToAFlatPrefix() {
        // No newline to cut on anywhere in the budget.
        let text = String(repeating: "z", count: 60_000)
        let display = UserMessageDisplay.resolve(text)
        #expect(display.expandedText.count == UserMessageDisplay.expandedCharacterCount)
        // The unterminated remainder still counts as a line, so the note never claims zero
        // while visibly hiding something.
        #expect(display.omittedLineCount() == 1)
    }

    @Test func expansionCapIsNeverExceededByAnyState() {
        for text in [
            Self.lines(100_000),
            String(repeating: "word ", count: 200_000),
            String(repeating: "é", count: 50_000),
        ] {
            let display = UserMessageDisplay.resolve(text)
            #expect(display.collapsedText.count
                <= UserMessageDisplay.certainlyLongCharacterCount)
            #expect(display.expandedText.count
                <= UserMessageDisplay.expandedCharacterCount)
            #expect(display.omittedLineCount() > 0)
        }
    }

    @Test func newlineCountStopsAtItsLimit() {
        let text = Self.lines(5_000)
        #expect(UserMessageDisplay.newlineCount(in: text, upTo: 10) == 10)
        #expect(UserMessageDisplay.newlineCount(in: text, upTo: .max) == 4_999)
    }

    @Test func carriageReturnLineFeedCountsOnce() {
        let display = UserMessageDisplay.resolve("a\r\nb\r\nc")
        #expect(UserMessageDisplay.newlineCount(in: "a\r\nb\r\nc", upTo: .max) == 2)
        #expect(display.expandedText == "a\r\nb\r\nc")
    }
}
