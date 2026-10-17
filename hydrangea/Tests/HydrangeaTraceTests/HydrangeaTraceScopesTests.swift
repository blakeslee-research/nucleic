import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// Every row of §3.6's two scope tables.
@Suite struct HydrangeaTraceScopesTests {
    private let container = HydrangeaTraceLayout(
        environmentKind: .container, worktree: "/work/wt", gitDir: "/repo/.git",
        sharedMounts: ["/home/agent", "/mnt/extra"],
        hostServices: ["192.168.64.1:7777", "[fd00::1]:9000"],
        privateSubnets: ["198.51.100.0/24"])

    @Test(arguments: [
        ("/work/wt/src/a.swift", HydrangeaTraceFileWrite.Scope.worktree),
        ("/work/wt", .worktree),
        ("/work/wtx/a", .containerLocal),
        ("/repo/.git/refs/heads/main", .gitDir),
        ("/home/agent/.config/x", .sharedMount),
        ("/mnt/extra/f", .sharedMount),
        ("/tmp/scratch", .containerLocal),
        ("relative/path", .unknown),
    ])
    func fileScopes(path: String, scope: HydrangeaTraceFileWrite.Scope) {
        #expect(HydrangeaTraceScopes.fileScope(path: path, layout: container) == scope)
    }

    @Test func theMostSpecificRootWinsSoANestedGitDirIsGitDir() {
        let root = HydrangeaTraceLayout(
            environmentKind: .container, worktree: "/proj", gitDir: "/proj/.git")
        #expect(HydrangeaTraceScopes.fileScope(path: "/proj/.git/HEAD", layout: root) == .gitDir)
        #expect(HydrangeaTraceScopes.fileScope(path: "/proj/README", layout: root) == .worktree)
    }

    @Test func hostSidePathsAreHostAndNoLayoutIsUnknown() {
        let host = HydrangeaTraceLayout(environmentKind: .host, worktree: "/Users/dev/proj")
        #expect(HydrangeaTraceScopes.fileScope(path: "/Users/dev/other", layout: host) == .host)
        #expect(HydrangeaTraceScopes.fileScope(path: "/Users/dev/proj/a", layout: host) == .worktree)
        #expect(HydrangeaTraceScopes.fileScope(path: "/any", layout: nil) == .unknown)
    }

    @Test(arguments: [
        ("unix", HydrangeaTraceNetworkConnect.Scope.unix),
        ("unix /run/approvals.sock", .unix),
        ("tcp4 127.0.0.1:8080", .loopback),
        ("tcp6 [::1]:8080", .loopback),
        ("tcp4 192.168.64.1:7777", .hostService),
        ("tcp6 [fd00::1]:9000", .hostService),
        ("tcp4 192.168.64.1:22", .privateNetwork),
        ("tcp4 10.1.2.3:443", .privateNetwork),
        ("tcp4 172.20.0.1:443", .privateNetwork),
        ("tcp4 169.254.1.1:80", .privateNetwork),
        ("tcp4 198.51.100.7:80", .privateNetwork),
        ("tcp6 [fd12:3456::1]:443", .privateNetwork),
        ("tcp6 [fe80::1]:443", .privateNetwork),
        ("tcp4 93.184.216.34:443", .internet),
        ("tcp6 [2606:2800:220:1::1]:443", .internet),
        ("tcp6 [::ffff:10.0.0.1]:443", .privateNetwork),
        ("tcp4 not-an-ip:443", .unknown),
        ("af=17", .unknown),
    ])
    func networkScopes(text: String, scope: HydrangeaTraceNetworkConnect.Scope) {
        let parsed = HydrangeaTraceScopes.parseConnect(text)
        #expect(
            HydrangeaTraceScopes.networkScope(
                family: parsed.family, address: parsed.address, port: parsed.port,
                layout: container) == scope)
    }

    @Test func connectTextParses() {
        let v4 = HydrangeaTraceScopes.parseConnect("tcp4 1.2.3.4:443")
        #expect(v4.family == .tcp4 && v4.address == "1.2.3.4" && v4.port == 443)
        let v6 = HydrangeaTraceScopes.parseConnect("tcp6 [2001:db8::1]:8443")
        #expect(v6.family == .tcp6 && v6.address == "2001:db8::1" && v6.port == 8443)
        #expect(HydrangeaTraceScopes.parseConnect("af=17").family == .other)
    }
}
