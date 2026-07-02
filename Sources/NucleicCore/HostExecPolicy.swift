import Foundation

/// Programmatic resistance for `host_exec` — the code-enforced companion to the system-prompt
/// steering in ``SessionController/sandboxBuildGuidance(allowHostExec:)``. A prompt only *asks*
/// the agent to keep work in the container; this classifier *decides*, deterministically, from
/// the command string alone.
///
/// `host_exec` escapes the Linux sandbox onto the shared macOS host and exists only for the
/// macOS-only toolchain the container genuinely cannot run (Swift/Xcode). Every other use is
/// either better done in the container or worth a fresh human look. The gate (in
/// `ClaudeCodeBackend.handleHostExecCall`) uses this to sort a command into three buckets:
///
///   - ``Decision/hostOnly``            — a genuine macOS-only tool is in the pipeline; proceed
///                                         through the normal approval (and "Allow for session"
///                                         may blanket it).
///   - ``Decision/containerRunnable``   — a program that definitely runs in the container; **deny**
///                                         with guidance to run it there, before any approval.
///   - ``Decision/ambiguous``           — nothing proves it needs the host (`make`, `bash -c "…"`,
///                                         a bare script path); **force a fresh approval prompt**
///                                         every time, so "Allow for session" can never wave it
///                                         through unseen.
///
/// The classification reuses ``HostCommandSummary`` (the same tested parser the approval UI uses)
/// so it sees the *real* programs a pipeline runs — heredoc-, `sudo`-, and `cd`-aware — not a
/// naive first token.
public enum HostExecPolicy {
    public enum Decision: Equatable, Sendable {
        /// A macOS-only toolchain command — the one legitimate reason to escape the sandbox.
        case hostOnly
        /// A command that definitely runs inside the container; the named program is the offender.
        case containerRunnable(program: String)
        /// Can't be shown to need the host — force a fresh human decision rather than block or allow.
        case ambiguous
    }

    /// The macOS-only toolchain: Swift compilation, Xcode build/sign/package, the simulator. These
    /// are absent from the Linux container (see containers/nucleic-sandbox/Dockerfile), so they are
    /// the genuine reason `host_exec` exists.
    static let hostOnlyPrograms: Set<String> = [
        "swift", "swiftc", "xcodebuild", "xcrun", "xcode-select", "xcodegen", "tuist",
        "codesign", "notarytool", "altool", "stapler", "spctl", "actool", "ibtool",
        "momc", "mapc", "swiftformat", "swiftlint", "instruments", "simctl",
        "xcresulttool", "dsymutil", "lipo", "otool", "install_name_tool",
        "pkgbuild", "productbuild", "agvtool",
    ]

    /// Programs that plainly run inside the sandbox: the container's own toolchains (Node, Python,
    /// Ruby, Go, Rust) and ordinary text/file utilities. There is no reason to run these on the host,
    /// so a command whose only recognized program is one of these is denied with a pointer back to
    /// the container. `git`/`gh` are here for a consistent message; they are already hard-blocked by
    /// the `block-host-shims.mjs` PreToolUse shield before they reach this gate.
    static let containerRunnablePrograms: Set<String> = [
        "node", "nodejs", "npm", "npx", "pnpm", "yarn", "bun", "deno",
        "python", "python2", "python3", "pip", "pip3", "pipx", "poetry", "pytest", "tox",
        "ruby", "gem", "bundle", "rake", "php", "composer",
        "go", "cargo", "rustc", "rustup",
        "ls", "cat", "grep", "rg", "egrep", "fgrep", "sed", "awk", "gawk", "find",
        "head", "tail", "wc", "sort", "uniq", "cut", "tr", "echo", "printf",
        "jq", "yq", "tree", "diff", "stat",
        "git", "gh",
    ]

    /// Classify a `host_exec` command from its text alone.
    public static func classify(_ command: String) -> Decision {
        guard let summary = HostCommandSummary.summary(for: command) else { return .ambiguous }
        let programs = summary.invocations.map { $0.program.lowercased() }
        guard !programs.isEmpty else { return .ambiguous }

        // A genuine host-only tool anywhere in the pipeline justifies the host: an incidental
        // `| grep`, `| head`, or `| tee` after `xcrun`/`xcodebuild` doesn't demote a real build.
        if programs.contains(where: hostOnlyPrograms.contains) { return .hostOnly }

        // No host-only tool at all, but a program we know runs in the container → deny with guidance.
        if let offender = programs.first(where: containerRunnablePrograms.contains) {
            return .containerRunnable(program: offender)
        }

        // Nothing recognized either way — `make` (might invoke swift, might not), `bash -c "…"`,
        // a bare `./script.sh`. Can't prove it needs the host, so force a fresh human decision.
        return .ambiguous
    }

    /// The denial returned when a clearly-container-runnable command is attempted on the host.
    public static func containerRunnableDenial(program: String) -> String {
        "Blocked host_exec: `\(program)` runs inside the sandbox container — run it there, not on "
            + "the host. host_exec is a last-resort escape hatch reserved for the macOS-only "
            + "toolchain (Swift/Xcode: swift, xcodebuild, xcrun, codesign, …) that the container "
            + "genuinely cannot run. If only part of this command needs the host, split that part out."
    }

    /// Whether the agent's justification is substantive enough to accept. Empty, whitespace, a few
    /// obvious placeholders, or anything too short is rejected — the field exists to make the agent
    /// state a real reason the container can't do the work, not to be rubber-stamped. Kept lenient
    /// (a short genuine reason passes) because a rejected call self-corrects: the agent simply
    /// retries with a better reason, guided by ``missingReasonMessage()``.
    public static func isAcceptableReason(_ reason: String) -> Bool {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 10 { return false }
        let placeholders: Set<String> = [
            "n/a", "na", "none", "null", "test", "testing", "reason", "because",
            "host exec", "host_exec", "needed", "required", "build it",
        ]
        return !placeholders.contains(trimmed.lowercased())
    }

    /// The denial returned when `reason` is missing or too vague.
    public static func missingReasonMessage() -> String {
        "host_exec requires a `reason` argument stating specifically why this command cannot run "
            + "inside the sandbox container (e.g. \"builds a SwiftUI app that only compiles with "
            + "Xcode on macOS\"). The reason given was empty or too vague. host_exec is a last resort "
            + "for the macOS-only toolchain; if the work can run in the container, run it there."
    }
}
