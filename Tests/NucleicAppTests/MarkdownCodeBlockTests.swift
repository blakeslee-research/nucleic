import AppKit
import Testing

@testable import NucleicApp

@Suite("Markdown code blocks")
struct MarkdownCodeBlockTests {
    @Test func fenceIndentIsSyntaxRatherThanCopiedCode() throws {
        let markdown = """
            - Run this:

              ```sh
              first
                intentionally-indented
              ```
            """

        let code = try #require(MarkdownText.codeBlocksForTesting(markdown).first)

        #expect(code == "first\n  intentionally-indented")
    }

    @Test func unindentedFencePreservesCodeIndentation() throws {
        let markdown = """
            ```python
            if ready:
                run()
            ```
            """

        let code = try #require(MarkdownText.codeBlocksForTesting(markdown).first)

        #expect(code == "if ready:\n    run()")
    }

    @Test @MainActor func verticalWheelBelongsToTranscript() {
        #expect(CodeBlockHorizontalScrollView.routesWheelToTranscript(deltaX: 0, deltaY: 12))
        #expect(CodeBlockHorizontalScrollView.routesWheelToTranscript(deltaX: 3, deltaY: 12))
        #expect(!CodeBlockHorizontalScrollView.routesWheelToTranscript(deltaX: 12, deltaY: 3))
        #expect(!CodeBlockHorizontalScrollView.routesWheelToTranscript(deltaX: 12, deltaY: 0))
    }

    /// The collapsed one-line preview on a worker/subagent card renders its Markdown rather
    /// than showing the syntax: the marker goes, the emphasis stays.
    @Test func collapsedPreviewsRenderInlineMarkdownWithoutTheMarkers() {
        #expect(String(MarkdownText.previewAttributed("- **Wrangler** config").characters)
            == "Wrangler config")
        #expect(String(MarkdownText.previewAttributed("## Goal").characters) == "Goal")
        #expect(String(MarkdownText.previewAttributed("2. Ship `it`").characters) == "Ship it")
        #expect(String(MarkdownText.previewAttributed("plain line").characters) == "plain line")
    }

    @Test @MainActor func readOnlySurfaceSizesToEveryLineAndFillsItsViewport() throws {
        let scroll = CodeBlockHorizontalScrollView(frame: NSRect(x: 0, y: 0, width: 480, height: 1))
        scroll.configure(text: "one", fontSize: 15)
        let oneLine = scroll.layOutDocument(minimumWidth: 480)

        scroll.configure(text: "one\ntwo\nthree\nfour", fontSize: 15)
        let fourLines = scroll.layOutDocument(minimumWidth: 480)
        let document = try #require(scroll.documentView)

        #expect(fourLines.height > oneLine.height)
        #expect(document.frame.width >= 480)
        #expect((document as? NSTextView)?.string == "one\ntwo\nthree\nfour")
    }
}
