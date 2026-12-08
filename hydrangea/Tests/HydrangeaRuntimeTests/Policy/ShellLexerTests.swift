import Testing

import HydrangeaProtocol

@testable import HydrangeaRuntime

/// The shared lexer behind every command summary. Its failures are silent: a `<<` mistaken for
/// a heredoc swallows the rest of the pipeline, so ops simply vanish from the approval card
/// rather than showing up wrong.
@Suite struct ShellLexerTests {
    // MARK: - Heredocs

    /// The form agents actually emit: the heredoc operator sits inside a `$(…)` that is itself
    /// inside a double-quoted argument. Shell syntax resumes inside the substitution, so this
    /// really does open a heredoc — the quote must not hide it.
    @Test func heredocInsideQuotedSubstitution() {
        let command = """
            git commit -m "$(cat <<'EOF'
            Subject line
            EOF
            )"
            """
        let (flattened, bodies) = ShellLexer.stripHeredocs(command)
        #expect(bodies == ["Subject line"])
        #expect(!flattened.contains("EOF"))
    }

    // MARK: - Segments

    // MARK: - Tokens

    // MARK: - Expansions
}
