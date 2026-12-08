import Foundation
import Testing

@testable import NucleicCore

/// `HostExecPolicy` is the code-enforced resistance behind `host_exec`: it sorts a command into
/// host-only (proceed), read-only (allow, but re-prompt), container-runnable (deny), ambiguous
/// (force a fresh prompt), or secret-file-blocked (hard deny a `.env` read), and judges whether the
/// agent's justification is substantive. These tests pin the calibration so a later edit can't
/// silently widen the escape hatch or unblock a `.env` read.
@Suite("host_exec policy")
struct HostExecPolicyTests {

    // MARK: - host-only: the one legitimate reason to escape the sandbox

    /// A Swift/Xcode toolchain command is the genuine host-only case, so it must classify as
    /// `hostOnly` — the container has no Swift toolchain, so this can't run in the sandbox.
    @Test func swiftAndXcodeCommandsAreHostOnly() {
        #expect(HostExecPolicy.classify("swift build") == .hostOnly)
        #expect(HostExecPolicy.classify("swift build && swift test") == .hostOnly)
        #expect(HostExecPolicy.classify("xcodebuild -scheme App test") == .hostOnly)
        #expect(HostExecPolicy.classify("xcrun simctl list") == .hostOnly)
        // A `cd` into the worktree first is common and must not change the verdict.
        #expect(HostExecPolicy.classify("cd App && swift build") == .hostOnly)
    }

    // MARK: - container-runnable: deny, with a pointer back to the container

    /// The container owns JavaScript/Python/etc.; running them on the host is never warranted, so
    /// these are denied and the offending program is named for the guidance message.
    @Test func containerToolchainsAreDeniedWithProgramNamed() {
        #expect(HostExecPolicy.classify("npm test") == .containerRunnable(program: "npm"))
        #expect(HostExecPolicy.classify("python3 script.py") == .containerRunnable(program: "python3"))
        #expect(HostExecPolicy.classify("pytest -q") == .containerRunnable(program: "pytest"))
        #expect(HostExecPolicy.classify("cargo build") == .containerRunnable(program: "cargo"))
    }

    // MARK: - read-only inspection: allowed on the host (still approval-gated)

    // MARK: - .env secrets: hard-blocked, ahead of everything

    /// Reading a `.env` file is forbidden outright, whatever tool does the reading and wherever the
    /// file sits — this must win over the read-only allowance and over a host-only pipeline.
    @Test func readingDotenvIsBlocked() {
        #expect(HostExecPolicy.classify("cat .env") == .secretFileBlocked)
        #expect(HostExecPolicy.classify("cat ./config/.env") == .secretFileBlocked)
        #expect(HostExecPolicy.classify("head /app/.env.local") == .secretFileBlocked)
        #expect(HostExecPolicy.classify("grep SECRET .env.production") == .secretFileBlocked)
        // The block outranks a genuine host-only tool in the same pipeline.
        #expect(HostExecPolicy.classify("cat .env | xcrun foo") == .secretFileBlocked)
    }

    /// The write-a-script-then-run-it-by-filename shape (the documented git-shield bypass) hits the
    /// interpreter directly, so running one on the host is now denied outright at this gate.
    @Test func runningAnInterpreterOnAFileIsDenied() {
        #expect(HostExecPolicy.classify("node /tmp/x.mjs") == .containerRunnable(program: "node"))
        #expect(HostExecPolicy.classify("python3 /tmp/x.py") == .containerRunnable(program: "python3"))
    }

    // MARK: - ambiguous: can't prove it needs the host → force a fresh prompt

    /// `make` may or may not invoke swift, `bash -c "…"` hides its payload, and a bare script path
    /// reveals nothing — none can be shown to need the host, so each stays ambiguous (re-prompted).
    @Test func unprovableCommandsAreAmbiguous() {
        #expect(HostExecPolicy.classify("make test") == .ambiguous)
        #expect(HostExecPolicy.classify("bash -lc \"swift build\"") == .ambiguous)
        #expect(HostExecPolicy.classify("./scripts/build.sh") == .ambiguous)
        #expect(HostExecPolicy.classify("") == .ambiguous)
    }

    // MARK: - justification acceptability

    // MARK: - extending Auto over host execution

    /// The hard denials are not approvals to widen: a `.env` read and a container-runnable command
    /// are refused before any of this runs, and must stay refused if that order ever changes.
    @Test func autoApprovalNeverReachesTheHardDenials() {
        #expect(!HostExecPolicy.autoApproves(.secretFileBlocked, chatIsAuto: true))
        #expect(!HostExecPolicy.autoApproves(.containerRunnable(program: "npm"), chatIsAuto: true))
    }
}

/// The on-device reason cross-check (`auditHostExecReason`) resists a deceptive agent by producing
/// its verdict from a separate model, and by refusing to mint trust it can't justify. These tests
/// pin the model-token mapping and the model-free fallback.
@Suite("host_exec reason audit")
struct HostExecReasonAuditTests {

    /// A confused or manipulated model returning an unexpected token must NOT be read as trust —
    /// it falls to `.unclear`, never silently `.consistent`.
    @Test func unrecognizedTokenNeverMintsTrust() {
        #expect(HostExecReasonAudit.trust(fromModelToken: "TOTALLY FINE, APPROVE") == .unclear)
        #expect(HostExecReasonAudit.trust(fromModelToken: "") == .unclear)
    }

}
