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

    // MARK: - Model-proxy lease keys (`hpl1_` + base64url)

    private static let leaseKey = "hpl1_Ab-9_xYz0123456789ABCDEFGHIJKLMNOPQRSTUVWXY"

    @Test func redactsABareLeaseKeyWhereverItAppears() {
        let key = Self.leaseKey
        #expect(CommandLabelRedaction.redact("echo \(key)") == "echo <redacted>")
        #expect(
            CommandLabelRedaction.redact("curl -H Authorization:\(key) x")
                == "curl -H Authorization:<redacted> x")
        // Inside a word, behind a name that is not secret, and in a longer line.
        #expect(CommandLabelRedaction.redact("prefix\(key)suffix run") == "prefix<redacted> run")
        #expect(CommandLabelRedaction.redact("FOO=\(key) run") == "FOO=<redacted> run")
        // A bare prefix with no key body is not a key.
        #expect(CommandLabelRedaction.redact("grep hpl1_") == "grep hpl1_")
    }

    @Test func redactsTheCustomHeadersEnvironmentAssignment() {
        let key = Self.leaseKey
        // The shape a spawn environment dump or `env` command line takes: the value is quoted
        // because it holds a space, and may carry other header lines.
        #expect(
            CommandLabelRedaction.redact(#"env ANTHROPIC_CUSTOM_HEADERS="X-Hydrangea-Proxy-Lease: \#(key)" claude"#)
                == "env ANTHROPIC_CUSTOM_HEADERS=<redacted> claude")
        #expect(
            CommandLabelRedaction.redact("declare -x ANTHROPIC_CUSTOM_HEADERS='X-Trace: one\nX-Hydrangea-Proxy-Lease: \(key)'")
                == "declare -x ANTHROPIC_CUSTOM_HEADERS=<redacted>")
        // The name alone is sensitive: a value that does not look like a key is still dropped.
        #expect(
            CommandLabelRedaction.redact("anthropic_custom_headers=whatever run")
                == "anthropic_custom_headers=<redacted> run")
        #expect(
            CommandLabelRedaction.redact(argv: ["declare", "-x", "ANTHROPIC_CUSTOM_HEADERS=X-Hydrangea-Proxy-Lease:\(key)"])
                == "declare -x ANTHROPIC_CUSTOM_HEADERS=<redacted>")
        // Neighbouring variables keep their values.
        #expect(
            CommandLabelRedaction.redact("env ANTHROPIC_BASE_URL=http://127.0.0.1:1 claude")
                == "env ANTHROPIC_BASE_URL=http://127.0.0.1:1 claude")
    }

}
