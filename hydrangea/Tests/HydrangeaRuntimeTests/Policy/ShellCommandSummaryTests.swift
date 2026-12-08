import Testing

import HydrangeaProtocol

@testable import HydrangeaRuntime

@Suite struct ShellCommandSummaryTests {
    /// The one-liner leads with the scariest op — a recursive/forced delete outranks the git
    /// ops around it.
    @Test func summaryLeadsWithDestructiveRm() {
        let command = """
            cd "/repo" && rm -rf "$WT" && git worktree add --detach "$WT" HEAD \
            && git switch -c work/x && git rev-parse HEAD
            """
        #expect(ShellCommandSummary.summary(for: command) == "Delete $WT (recursive, forced)")
    }

}
