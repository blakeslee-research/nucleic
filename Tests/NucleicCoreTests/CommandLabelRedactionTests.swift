import Testing

@testable import NucleicCore

/// `CommandLabelRedaction` scrubs secret values out of command labels and argv before they reach a
/// public log field. The unified log is what Console and `log stream` read, so a token that slips
/// through here is a token written to disk.
@Suite struct CommandLabelRedactionTests {
    @Test func redactsDeclareAndExportAssignments() {
        #expect(
            CommandLabelRedaction.redact("declare -x GITHUB_TOKEN=ghp_abcdefghijklmnop")
                == "declare -x GITHUB_TOKEN=<redacted>")
        #expect(
            CommandLabelRedaction.redact("export GH_TOKEN=abc123")
                == "export GH_TOKEN=<redacted>")
        // The shape CommandSummary's fallback label produces: a first operand clipped to 32 characters.
        #expect(
            CommandLabelRedaction.redact("Run declare GITHUB_TOKEN=ghp_abcdefgh…")
                == "Run declare GITHUB_TOKEN=<redacted>")
    }

    @Test func redactsPlainSecretAssignmentsAndFlags() {
        #expect(
            CommandLabelRedaction.redact("env GH_TOKEN=abc gh api user")
                == "env GH_TOKEN=<redacted> gh api user")
        #expect(
            CommandLabelRedaction.redact("npm_config_password=hunter2 npm publish")
                == "npm_config_password=<redacted> npm publish")
        #expect(
            CommandLabelRedaction.redact("tool --api-key=sekret run")
                == "tool --api-key=<redacted> run")
        #expect(
            CommandLabelRedaction.redact("make test; TOKEN=abc make deploy")
                == "make test; TOKEN=<redacted> make deploy")
        #expect(
            CommandLabelRedaction.redact("TOKEN=abc;make")
                == "TOKEN=<redacted>;make")
    }

    @Test func redactsQuotedSecretValuesWholeEvenWithSpaces() {
        #expect(
            CommandLabelRedaction.redact(#"env DB_PASSWORD="two words" run"#)
                == #"env DB_PASSWORD=<redacted> run"#)
        #expect(
            CommandLabelRedaction.redact("SESSION_COOKIE='a b c' x")
                == "SESSION_COOKIE=<redacted> x")
    }

    @Test func matchesSecretNamesCaseInsensitively() {
        #expect(
            CommandLabelRedaction.redact("github_token=abc run")
                == "github_token=<redacted> run")
        #expect(
            CommandLabelRedaction.redact("Client_Secret=abc run")
                == "Client_Secret=<redacted> run")
    }

    @Test func redactsCredentialShapedTokensUnderAnyName() {
        #expect(CommandLabelRedaction.redact("curl -H ghp_abc123XYZ") == "curl -H <redacted>")
        #expect(CommandLabelRedaction.redact("echo github_pat_11ABCDEF_xyz") == "echo <redacted>")
        #expect(CommandLabelRedaction.redact("gh auth gho_abc123") == "gh auth <redacted>")
        #expect(CommandLabelRedaction.redact("slack xoxb-1234-5678-abcd") == "slack <redacted>")
        #expect(CommandLabelRedaction.redact("aws AKIAIOSFODNN7EXAMPLE") == "aws <redacted>")
        #expect(CommandLabelRedaction.redact("MYVAR=sk-proj-abc123") == "MYVAR=<redacted>")
        #expect(
            CommandLabelRedaction.redact("git push https://x-access-token:gho_abc123@host")
                == "git push https://x-access-token:<redacted>@host")
    }

    @Test func leavesOrdinaryAssignmentsAlone() {
        #expect(CommandLabelRedaction.redact("FOO=1 make build") == "FOO=1 make build")
        #expect(CommandLabelRedaction.redact("declare -x PATH=/usr/bin:/bin") == "declare -x PATH=/usr/bin:/bin")
        #expect(CommandLabelRedaction.redact("export LANG=en_US.UTF-8") == "export LANG=en_US.UTF-8")
        #expect(CommandLabelRedaction.redact("NODE_ENV=production npm test") == "NODE_ENV=production npm test")
        #expect(CommandLabelRedaction.redact("env FOO=1 BAR=2 run") == "env FOO=1 BAR=2 run")
    }

    @Test func leavesOrdinaryWordsThatContainPrefixesAlone() {
        // `sk-` and `AKIA` inside a longer word are not credentials.
        #expect(CommandLabelRedaction.redact("ls task-sk-notes") == "ls task-sk-notes")
        #expect(CommandLabelRedaction.redact("ls PAKIAN") == "ls PAKIAN")
        // A bare prefix with no body is not a credential either.
        #expect(CommandLabelRedaction.redact("grep sk-") == "grep sk-")
    }

    @Test func redactsMixedLabelsAndKeepsTheRest() {
        #expect(
            CommandLabelRedaction.redact("env FOO=1 GITHUB_TOKEN=ghp_abc123 BAR=2 gh api")
                == "env FOO=1 GITHUB_TOKEN=<redacted> BAR=2 gh api")
    }

    @Test func argvFormUsesTheSameRules() {
        #expect(
            CommandLabelRedaction.redact(argv: ["declare", "-x", "GH_TOKEN=ghp_abc"])
                == "declare -x GH_TOKEN=<redacted>")
        #expect(CommandLabelRedaction.redact(argv: ["ls", "-la"]) == "ls -la")
        #expect(CommandLabelRedaction.redact(argv: []) == "")
    }

    @Test func emptyInputIsStableAndRedactionIsIdempotent() {
        #expect(CommandLabelRedaction.redact("") == "")
        let once = CommandLabelRedaction.redact("env GH_TOKEN=ghp_abc run sk-xyz")
        #expect(CommandLabelRedaction.redact(once) == once)
    }

    @Test func redactsCommandNameLoggedAsCmd() throws {
        // The CMDTRACE `cmd=` field logs `CommandSummary`'s `command`: the basename of argv[0]. A path
        // prefix keeps an assignment or a credential-shaped word out of the env-assignment strip, so the
        // name reaches the log as-is and needs the same scrub as the label.
        let assignment = try #require(CommandSummary.classify(argv: ["./GITHUB_TOKEN=ghp_abc123"]))
        #expect(assignment.command == "GITHUB_TOKEN=ghp_abc123")
        #expect(CommandLabelRedaction.redact(assignment.command) == "GITHUB_TOKEN=<redacted>")
        let token = try #require(CommandSummary.classify(argv: ["/tmp/ghp_abc123XYZ"]))
        #expect(CommandLabelRedaction.redact(token.command) == "<redacted>")
        let plain = try #require(CommandSummary.classify(argv: ["/usr/bin/grep", "x"]))
        #expect(CommandLabelRedaction.redact(plain.command) == "grep")
    }
}
