import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaTestSupport
import Testing

/// The shared port contract (`RuntimePortContract`) against `FakeRuntimeHost`'s concerns: the same
/// checks the app's real adapters run in `NucleicRuntimeHostContractTests`.
@Suite struct RuntimeFakeContractTests {
    @Test func credentialsMeetTheContract() async {
        let failures = await RuntimePortContract.checkCredentials { seed in
            FakeRuntimeHost(
                credentials: FakeCredentialPort(
                    tokens: seed.claudeToken.map { [.claudeOAuth: $0] } ?? [:],
                    plans: seed.codexPlan.map { [.codexAuth: $0] } ?? [:])
            ).credentials
        }
        #expect(failures == [])
    }

    @Test func workspaceExecMeetsTheContract() async {
        let failures = await RuntimePortContract.checkWorkspaceExec(
            { FakeWorkspaceExec() }, runsRealProcesses: false)
        #expect(failures == [])
    }

    @Test func toolEndpointMeetsTheContract() async {
        #expect(await RuntimePortContract.checkToolEndpoint { FakeToolEndpoint() } == [])
    }

    @Test func processSupervisionMeetsTheContract() async {
        let fake = FakeProcessSupervision()
        let failures = await RuntimePortContract.checkProcessSupervision(
            { fake }, deliversSignals: false,
            stallDriver: { token in _ = await fake.reportStall(token, idleNanos: 9_000_000_000) })
        #expect(failures == [])
    }

    @Test func editGateMeetsTheContract() async {
        let failures = await RuntimePortContract.checkEditGate { scenario in
            FakeEditGate(
                contendedFiles: Set(scenario.heldFiles), outOfScope: Set(scenario.outOfScope))
        }
        #expect(failures == [])
    }

    @Test func composedHostMeetsTheContract() async {
        let host = FakeRuntimeHost(gate: FakeEditGate())
        #expect(await RuntimePortContract.checkRuntimeHost(host) == [])
    }
}
