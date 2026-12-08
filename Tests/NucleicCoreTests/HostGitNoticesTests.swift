import Foundation
import Testing

@testable import NucleicCore

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.10, 3.13, 5.3 C; H3-D18, H3-D118,
// H3-D123): notices, redaction, the repository hash and the log function. The log and notice tests run inside
// `HostGitNotices.$testCapture` (DEBUG), with the capture's own clock and de-duplication state, so they neither sleep nor
// touch the installed sink. The suite reaches part C's own code only.

@Suite("Host git notices and log lines")
struct HostGitNoticesTests {
    @Test func redactionHidesUrlSubsections() {
        let cases: [(String, String)] = [
            ("credential.https://example.invalid.helper", "credential.….helper"),
            ("credential.helper", "credential.helper"),
            ("url.git@example.invalid:.insteadof", "url.….insteadof"),
            ("http.https://example.invalid/.extraheader", "http.….extraheader"),
            ("lfs.https://example.invalid/info/lfs.access", "lfs.….access"),
            ("remote.origin.url", "remote.….url"),
            ("includeif.gitdir:~/work/.path", "includeif.….path"),
            ("Credential.https://example.invalid.Helper", "Credential.….Helper"),
            ("branch.feature/x.remote", "branch.….remote"),
            ("branch.someone@example.merge", "branch.….merge"),
            ("diff.a b.command", "diff.….command"),
            ("filter.crypt.clean", "filter.crypt.clean"),
            ("core.fsmonitor", "core.fsmonitor"),
            ("hook.pre-commit.command", "hook.pre-commit.command"),
        ]
        for (key, expected) in cases {
            #expect(HostGitNotices.redact(key: key) == expected, "\(key)")
        }
        let secret = HostGitNotices.redact(key: "http.https://VALUE-MARKER-1@example.invalid.extraheader")
        #expect(!secret.contains("VALUE-MARKER-1"))
    }

    #if DEBUG

    #endif
}

private func notice(_ kind: HostGitNotice.Kind, _ commonDirectory: String, keys: [String] = []) -> HostGitNotice {
    HostGitNotice(kind: kind, commonDirectory: commonDirectory, workTree: nil, redactedKeys: keys, verb: "status",
                  detail: nil)
}

private func notice(
    _ kind: HostGitNotice.Kind, _ commonDirectory: String?, verb: String, detail: String?, keys: [String] = []
) -> HostGitNotice {
    HostGitNotice(kind: kind, commonDirectory: commonDirectory, workTree: nil, redactedKeys: keys, verb: verb, detail: detail)
}

// Round 6d (`.orchestra-notes/h3-6d-w0.md`): the de-duplication key (delta review 9 S5-2), the once-only kinds (T8, T9,
// H2-3), and the banner and recovery texts this round adds or corrects (`HostGitNoticeTexts`, `HostGitRecoveryTexts`).

