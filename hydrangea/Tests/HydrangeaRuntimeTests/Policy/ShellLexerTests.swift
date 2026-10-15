import Testing

import HydrangeaProtocol

@testable import HydrangeaRuntime

/// The shared lexer behind every command summary. Its failures are silent: a `<<` mistaken for
/// a heredoc swallows the rest of the pipeline, so ops simply vanish from the approval card
/// rather than showing up wrong.
@Suite struct ShellLexerTests {
    // MARK: - Heredocs

    @Test func heredocBodyIsCaptured() {
        let command = """
            git commit -F - <<'EOF'
            Subject line

            Body paragraph.
            EOF
            """
        let (flattened, bodies) = ShellLexer.stripHeredocs(command)
        #expect(bodies == ["Subject line\n\nBody paragraph."])
        #expect(!flattened.contains("EOF"))
        #expect(flattened.contains("git commit -F -"))
    }

    /// The `<<-` form's closing delimiter may be indented.
    @Test func dashIndentedHeredoc() {
        let command = "cat <<-END\n\tindented\n\tEND\necho after"
        let (flattened, bodies) = ShellLexer.stripHeredocs(command)
        #expect(bodies == ["\tindented"])
        #expect(flattened.contains("echo after"))
    }

    /// A `<<<` herestring carries its input in the word itself — there is no body and no
    /// closing delimiter. Reading it as a heredoc consumed every following line looking for a
    /// delimiter that never comes, so the `rm` below it disappeared from the step list.
    @Test func herestringOpensNoHeredoc() {
        let command = "grep -f - list.txt <<<'pattern'\nrm -rf /tmp/scratch"
        let (flattened, bodies) = ShellLexer.stripHeredocs(command)
        #expect(bodies.isEmpty)
        #expect(flattened == command)
        #expect(ShellCommandSummary.summary(for: command) == "Delete /tmp/scratch (recursive, forced)")
    }

    /// A `<<` inside a quoted string is text, not an operator — same swallowing bug.
    @Test func quotedRedirectionOpensNoHeredoc() {
        let command = #"grep -n "a << EOF b" notes.txt"# + "\nrm -rf build"
        let (flattened, bodies) = ShellLexer.stripHeredocs(command)
        #expect(bodies.isEmpty)
        #expect(flattened == command)
    }

    /// `$((1 << 2))` is a left shift. A delimiter is a word, so a digit rules the heredoc out.
    @Test func arithmeticShiftOpensNoHeredoc() {
        let (_, bodies) = ShellLexer.stripHeredocs("echo $((1 << 2))\nrm -rf x")
        #expect(bodies.isEmpty)
    }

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

    /// An escaped separator is literal text: `find … -exec rm {} \;` is one command, not two.
    @Test func escapedSeparatorsDoNotSplit() {
        #expect(
            ShellLexer.splitSegments(#"find . -exec rm {} \; && echo done"#)
                == [#"find . -exec rm {} \;"#, "echo done"])
    }

    /// A trailing backslash continues the line rather than ending the command.
    @Test func lineContinuationJoinsSegments() {
        #expect(
            ShellLexer.splitSegments("git add -A \\\n  && git commit -m x")
                == ["git add -A", "git commit -m x"])
    }

    @Test func separatorsInsideQuotesAreLiteral() {
        #expect(ShellLexer.splitSegments(#"echo "a && b" | cat"#) == [#"echo "a && b""#, "cat"])
    }

    // MARK: - Tokens

    /// An escaped space joins a token: `-m Fix\ the\ crash` is one message, not three words.
    @Test func backslashEscapesJoinTokens() {
        #expect(
            ShellLexer.tokenize(#"git commit -m Fix\ the\ crash"#)
                == ["git", "commit", "-m", "Fix the crash"])
        #expect(GitCommandSummary.summary(for: #"git commit -m Fix\ the\ crash"#) == "Commit: Fix the crash")
    }

    /// Inside double quotes a backslash escapes only the characters that are special there, so
    /// a Windows-style path keeps its separators — as bash does.
    @Test func backslashInsideQuotes() {
        #expect(ShellLexer.tokenize(#""C:\path\to""#) == [#"C:\path\to"#])
        #expect(ShellLexer.tokenize(#""say \"hi\"""#) == [#"say "hi""#])
        #expect(ShellLexer.tokenize(#"'lit\eral'"#) == [#"lit\eral"#])
    }

    @Test func emptyQuotedTokenSurvives() {
        #expect(ShellLexer.tokenize(#"git commit -m """#) == ["git", "commit", "-m", ""])
    }

    // MARK: - Expansions

    @Test func whollyCommandSubstitution() {
        #expect(ShellLexer.isWhollyCommandSubstitution("$(cat file)"))
        #expect(ShellLexer.isWhollyCommandSubstitution("  $(date)  "))
        #expect(ShellLexer.isWhollyCommandSubstitution("$(cat \n)"))
        #expect(ShellLexer.isWhollyCommandSubstitution("`cat file`"))
        // Text around the substitution is worth showing, so these are not "wholly" one.
        #expect(!ShellLexer.isWhollyCommandSubstitution("Release $(cat VERSION)"))
        #expect(!ShellLexer.isWhollyCommandSubstitution("$(a) $(b)"))
        #expect(!ShellLexer.isWhollyCommandSubstitution("$(a) tail"))
        #expect(!ShellLexer.isWhollyCommandSubstitution("plain text"))
        #expect(!ShellLexer.isWhollyCommandSubstitution("`"))
    }
}
