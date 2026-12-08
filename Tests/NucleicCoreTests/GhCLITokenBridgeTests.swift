import Foundation
import Testing

@testable import NucleicCore

@Suite("gh CLI token bridge")
struct GhCLITokenBridgeTests {
    private final class CallCount: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0

        func increment() { lock.withLock { value += 1 } }
        var current: Int { lock.withLock { value } }
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_700_000_000)

        func now() -> Date { lock.withLock { value } }
        func advance(_ interval: TimeInterval) {
            lock.withLock { value = value.addingTimeInterval(interval) }
        }
    }

    private static func result(status: Int32 = 0, stdout: String) -> GitCommandResult {
        GitCommandResult(status: status, stdout: stdout, stderr: "")
    }

    @Test func storedTokenTakesPrecedenceWithoutConsultingGh() async {
        let calls = CallCount()
        let bridge = GhCLITokenBridge(
            runner: { _, _ in
                calls.increment()
                return Self.result(stdout: "gho_cli-token")
            },
            locator: { "/usr/local/bin/gh" })

        let resolved = await GitHubCredentialStore.resolveToken(
            storedToken: { "gho_stored-token" }, ghCLI: bridge)

        #expect(resolved.token == "gho_stored-token")
        #expect(resolved.source == .stored)
        #expect(calls.current == 0)
    }

    @Test func authenticatedGhIsTheFallback() async {
        let bridge = GhCLITokenBridge(
            runner: { executable, arguments in
                #expect(executable == "/opt/homebrew/bin/gh")
                #expect(arguments == ["auth", "token", "--hostname", "github.com"])
                return Self.result(stdout: "  gho_cli-token\n")
            },
            locator: { "/opt/homebrew/bin/gh" })

        let resolved = await GitHubCredentialStore.resolveToken(
            storedToken: { nil }, ghCLI: bridge)

        #expect(resolved.token == "gho_cli-token")
        #expect(resolved.source == .ghCLI)
    }

    @Test func absentGhReturnsNilWithoutRunning() async {
        let calls = CallCount()
        let bridge = GhCLITokenBridge(
            runner: { _, _ in
                calls.increment()
                return Self.result(stdout: "gho_should-not-run")
            },
            locator: { nil })

        #expect(await bridge.token() == nil)
        #expect(calls.current == 0)
    }

}
