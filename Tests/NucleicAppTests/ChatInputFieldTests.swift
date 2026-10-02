import AppKit
import Testing

@testable import NucleicApp

@MainActor
struct ChatInputFieldTests {
    @Test func externalReplacementPreservesActiveSelection() {
        let textView = ComposerTextView()
        textView.string = "one two three"
        textView.setSelectedRange(NSRange(location: 4, length: 3))

        textView.replaceString("one two three!", preservingSelection: true)

        #expect(textView.selectedRange() == NSRange(location: 4, length: 3))
    }

    @Test func externalReplacementClampsSelectionToShorterDraft() {
        let textView = ComposerTextView()
        textView.string = "one two three"
        textView.setSelectedRange(NSRange(location: 8, length: 5))

        textView.replaceString("short", preservingSelection: true)

        #expect(textView.selectedRange() == NSRange(location: 5, length: 0))
    }

    @Test func inactiveReplacementKeepsAppKitEndSelection() {
        let textView = ComposerTextView()
        textView.string = "old"
        textView.setSelectedRange(NSRange(location: 1, length: 0))

        textView.replaceString("replacement", preservingSelection: false)

        #expect(textView.selectedRange() == NSRange(location: 11, length: 0))
    }

    @Test func recognizedOverrideIsStyledAsDistinctChunkAndCanBeCleared() {
        let textView = ComposerTextView()
        textView.string = "/override:gpt-6.1-sol-high fix this"
        let range = NSRange(location: 0, length: 26)

        textView.applyModelOverrideStyle(range: range)

        let styledFont = textView.textStorage?.attribute(
            .font, at: 0, effectiveRange: nil) as? NSFont
        let background = textView.textStorage?.attribute(
            .backgroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(styledFont?.isFixedPitch == true)
        #expect(background != nil && background != .clear)

        textView.applyModelOverrideStyle(range: nil)
        let clearedBackground = textView.textStorage?.attribute(
            .backgroundColor, at: 0, effectiveRange: nil) as? NSColor
        #expect(clearedBackground == .clear)
    }
}
