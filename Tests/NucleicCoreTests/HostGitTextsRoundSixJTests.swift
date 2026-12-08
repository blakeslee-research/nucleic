import Foundation
import Testing

@testable import NucleicCore

// Round 6j, writer 6j-W0 (plan `h3-6j-plan.md`, sections 3.2, 3.3 and 6 "6j-W0" (g); reviews T6i-1, T6i-2, T6i-6, T6i-7;
// decisions H3-D189, H3-D202): the text rules of the round, over round 6i's corpus (`HostGitTextsRoundSixITests.corpus()`,
// which this round widens), and the pins of the texts the round adds or rewrites that no older test owns.
// Pure functions; no folder is created.

@Suite("Host git texts, round 6j", .hostGitTestTrust)
struct HostGitTextsRoundSixJTests {

    // MARK: The rules

    /// H3-D189 (T6i-1): no text outside the agent route speaks of the agent acting "in its sandbox". The corpus is
    /// round 6i's (every refusal, banner, recovery text and store static, plus this round's additions); a sample is a ROUTE
    /// text when it holds the agent lead, M67 or M68 (the withheld form says how to turn the sandbox on). The Settings
    /// and sheet captions are not texts of this corpus; M65' says "sandboxed chat" and is checked on its own below.
    /// Revert that fails it (row j-sandbox-words): HostGitNotices.swift, M73: `undo what the rebase left.` → `undo what
    /// the rebase left, in its sandbox.` (any one of the 19 sites of plan 3.3 back, or one of the four this round adds).
    /// Round 6k (class T, RJ5-8, RJ5-1): the clause "sandboxed chats" is checked too, and the route key's own text M96

    /// T6i-2 (H3-D202): `boundedData` shows control, format (bidirectional overrides, zero-width marks), private-use and
    /// unassigned code points, a backslash and the curly quotation marks as `\u{XXXX}`, flattens newlines and tabs, and keeps
    /// its contract of `limit` code points in all. Also through the texts that show agent-written data.
    /// Revert that fails it (row j-bounded-escape): HostWriteSafety.swift (the `HostWriteTexts` region), `boundedData`'s old
    /// body: `guard flat.count > limit else { return flat }; return String(flat.prefix(limit - 1)) + "\u{2026}"`.
    @Test func boundedDataEscapesControlAndBidiCharacters() {
        let shown = HostWriteTexts.boundedData("make a\u{202E}b\u{1B}", limit: 160)
        #expect(shown == "make a\\u{202E}b\\u{1B}")
        #expect(!shown.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x1B })
        for hostile in ["\u{200B}", "\u{2066}", "\u{E000}", "\u{7F}"] {
            let text = HostWriteTexts.boundedData("x" + hostile + "y", limit: 160)
            #expect(!text.unicodeScalars.contains { $0 == hostile.unicodeScalars.first! }, "\(text)")
            #expect(text.contains("\\u{"), "\(text)")
        }
        // A backslash and the curly quotes that frame a label are escapes too; newlines and tabs are one space.
        #expect(HostWriteTexts.boundedData("\u{201C}q\u{201D}\\", limit: 160) == "\\u{201C}q\\u{201D}\\u{5C}")
        #expect(HostWriteTexts.boundedData("a\nb\tc\r\nd", limit: 160) == "a b c d")
        // `limit` code points in all, with the cut marked.
        let long = HostWriteTexts.boundedData(String(repeating: "x", count: 300), limit: 160)
        #expect(long.unicodeScalars.count == 160 && long.hasSuffix("\u{2026}"))
        #expect(HostWriteTexts.boundedData("", limit: 160) == "" && HostWriteTexts.boundedData("abc", limit: 0) == "")
        // Through the texts of agent-written data: the End Rebase title, the Build/Run warning, the artifact card.
        let title = HostGitRecoveryTexts.endRebaseConfirmTitle(chat: "make a\u{202E}b\u{1B}")
        #expect(title == "End the stopped rebase in the chat \u{201C}make a\\u{202E}b\\u{1B}\u{201D}?")
        let warning = HostWriteTexts.buildRunWarningText(commandLabel: "make a\u{202E}b\u{1B}")
        #expect(warning.hasSuffix("Command (from the folder's own files): make a\\u{202E}b\\u{1B}"))
        #expect(!warning.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0x1B })
        #expect(HostWriteTexts.copyArtifactCardTitle(name: "r\u{202E}pdf") == "Copy artifact: r\\u{202E}pdf")
    }

    // MARK: The four texts H3-D189 reaches beyond plan 3.3 (supervisor's decision), word for word

    // MARK: Pins of the texts of this round that no older test owns

}
