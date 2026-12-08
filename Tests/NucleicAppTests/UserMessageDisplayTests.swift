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

}
