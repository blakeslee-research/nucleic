import Testing
import HydrangeaTestSupport

@testable import NucleicCore

@Suite struct HostCommandSummaryTests {

    /// A destructive `rm` dominates the headline (highest salience) even amid other ops, and is
    /// flagged on its invocation — exactly what a user must notice before allowing a host command.
    @Test func destructiveRemoveLeads() {
        let summary = HostCommandSummary.summary(for: "swift build && rm -rf .build")
        #expect(summary?.isDestructive == true)
        #expect(summary?.invocations.contains { $0.destructive && $0.program == "rm" } == true)
        #expect(summary?.purpose == "Delete .build on the host")
    }

    /// A `while` loop is a loop too, and a delete inside a `then` body still surfaces as a
    /// destructive step — the keyword can't hide the `rm` from the risk banner.
    @Test func whileLoopAndDeleteInThenBody() {
        let loop = HostCommandSummary.summary(for: "while true; do echo hi; done")
        #expect(loop?.invocations.first?.control?.kind == .loop)

        let cond = HostCommandSummary.summary(for: "if [ -d build ]; then rm -rf build; fi")
        #expect(cond?.isDestructive == true)
        #expect(cond?.invocations.contains { $0.destructive && $0.program == "rm" } == true)
        #expect(cond?.purpose == "Delete build on the host")
    }

}
