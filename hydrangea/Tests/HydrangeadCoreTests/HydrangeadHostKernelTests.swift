import Foundation
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime
import HydrangeaWorkspaces
import HydrangeadControl
import Testing

@testable import HydrangeadCore

extension HydrangeadConfigurationError {
    /// The value an `invalid` error carries.
    var invalidValue: String? {
        if case .invalid(_, let value) = self { return value }
        return nil
    }
}

#if os(Linux)
import Glibc
import HydrangeaWorkspacesLinux

/// A directory tree standing in for the host's procfs, sysfs and securityfs, read through
/// `workspaces.hostRoot`: the probe's rung-2 path with the facts a hydrangeaOS host reports.
struct FakeHostRoot {
    let root: String

    static let service = "/system.slice/hydrangead.service"
    /// `CapEff` with every capability through 40.
    static let allCapabilities = "000001ffffffffff"
    /// The same with `CAP_MAC_ADMIN` (33) cleared.
    static let withoutMACAdmin = "000001fdffffffff"

    init(
        writer: String? = FakeHostRoot.service, cgroup: String = FakeHostRoot.service, uid: Int = 0,
        capabilities: String = FakeHostRoot.allCapabilities, gate: Bool = true
    ) throws {
        root = "/tmp/hydroot-\(UUID().uuidString.prefix(8).lowercased())"
        func write(_ path: String, _ text: String) throws {
            let full = root + path
            try FileManager.default.createDirectory(
                atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try text.write(toFile: full, atomically: false, encoding: .utf8)
        }
        try write("/proc/sys/kernel/osrelease", "6.18.15-hydrangeaos26.07\n")
        try write(
            "/proc/cmdline",
            "console=ttyS0 lockdown=integrity root=/dev/vda ro"
                + (writer.map { " hydrangeaos_gate.writer=\($0)" } ?? "") + "\n")
        try write("/proc/self/cgroup", "0::\(cgroup)\n")
        try write("/proc/self/status", "Name:\thydrangead\nUid:\t\(uid)\t\(uid)\t\(uid)\t\(uid)\nCapEff:\t\(capabilities)\n")
        try write("/proc/self/uid_map", "         0          0 4294967295\n")
        try write("/sys/kernel/security/lsm", "lockdown,capability" + (gate ? ",hydrangeaos_gate" : ""))
        if gate {
            try write("/sys/kernel/security/hydrangeaos_gate/mode", "observe\n")
            for node in ["rules", "subjects", "roots", "events"] {
                try write("/sys/kernel/security/hydrangeaos_gate/\(node)", "")
            }
        }
    }

    func remove() { try? FileManager.default.removeItem(atPath: root) }

    /// A configuration for the daemon reading this tree, with `/bin/sh` as the "runtime" so the
    /// probe's presence check needs no crun on the machine running the tests.
    func configuration(
        under base: String, writerCgroup: String? = FakeHostRoot.service,
        cgroupParent: String = "/hydd-workspaces", runtime: String = "/bin/sh"
    ) -> HydrangeadConfiguration {
        var configuration = HydrangeadConfiguration(
            hostName: "test-host", stateDirectory: base + "/state", runtimeDirectory: base + "/run",
            naming: .init(prefix: "hydtest"))
        configuration.workspaces.hostRoot = root
        configuration.workspaces.writerCgroup = writerCgroup
        configuration.workspaces.cgroupParent = cgroupParent
        configuration.workspaces.runtime = runtime
        return configuration
    }
}

@Suite(.serialized) struct HydrangeadHostKernelRungTests {
    static func probe(
        _ host: FakeHostRoot, _ configure: (inout HydrangeadConfiguration) -> Void = { _ in }
    ) async -> HydrangeadCheckReport {
        var configuration = host.configuration(under: "/tmp/hyd-unused")
        configure(&configuration)
        return await HydrangeadCheckReport.probe(configuration: configuration, path: nil)
    }

    @Test("each way the host or the configuration fails to line up is named, and the daemon stays shell-only")
    func blockers() async throws {
        struct Case {
            let label: String
            let host: FakeHostRoot
            var configure: (inout HydrangeadConfiguration) -> Void = { _ in }
            let expected: [String]
        }
        let cases: [Case] = [
            Case(
                label: "no writer parameter", host: try FakeHostRoot(writer: nil),
                expected: ["the host kernel's gate accepts only PID 1", "hydrangeaos_gate.writer="]),
            Case(
                label: "no gate in the kernel", host: try FakeHostRoot(gate: false),
                expected: ["the host kernel has no hydrangeaOS gate"]),
            Case(
                label: "configured writer differs",
                host: try FakeHostRoot(writer: "/system.slice/hydrangead.service/"),
                configure: { $0.workspaces.writerCgroup = "/other.slice/hydrangead.service" },
                expected: [
                    "the kernel's hydrangeaos_gate.writer is /system.slice/hydrangead.service "
                        + "(as trimmed at boot), but this daemon is configured for /other.slice/hydrangead.service"
                ]),
            Case(
                label: "a trailing slash is not a difference", host: try FakeHostRoot(writer: "/system.slice/hydrangead.service/"),
                expected: []),
            Case(
                label: "workspace cgroups inside the writer", host: try FakeHostRoot(),
                configure: { $0.workspaces.cgroupParent = "/system.slice/hydrangead.service/ws" },
                expected: ["the workspace cgroups (/system.slice/hydrangead.service/ws) are inside the writer cgroup"]),
            Case(
                label: "daemon outside the writer cgroup",
                host: try FakeHostRoot(cgroup: "/user.slice/session-1.scope"),
                expected: ["this process's cgroup /user.slice/session-1.scope is not /system.slice/hydrangead.service or below it"]),
            Case(
                label: "no CAP_MAC_ADMIN",
                host: try FakeHostRoot(capabilities: FakeHostRoot.withoutMACAdmin),
                expected: ["this process lacks CAP_MAC_ADMIN"]),
            Case(
                label: "capabilities but not uid 0", host: try FakeHostRoot(uid: 1000),
                expected: ["run hydrangead as uid 0 (this process is uid 1000)"]),
            Case(
                label: "the OCI runtime is missing", host: try FakeHostRoot(),
                configure: { $0.workspaces.runtime = "no-such-oci-runtime-d1s3" },
                expected: ["the OCI runtime no-such-oci-runtime-d1s3 is not installed: install the crun package"]),
        ]
        for testCase in cases {
            defer { testCase.host.remove() }
            let report = await Self.probe(testCase.host, testCase.configure)
            if testCase.expected.isEmpty {
                #expect(report.ladder.chosen == "hostKernel", Comment(rawValue: testCase.label))
                continue
            }
            #expect(report.ladder.chosen == "shellOnly", Comment(rawValue: testCase.label))
            let blocker = report.hostKernelBlocker ?? ""
            for fragment in testCase.expected {
                #expect(blocker.contains(fragment), Comment(rawValue: "\(testCase.label): \(blocker)"))
            }
            // --check shows the same reason on its gate line, its rung line and the rung section.
            let text = report.rendered()
            #expect(text.contains("rung 2 hostKernel: skipped: \(blocker)"), Comment(rawValue: testCase.label))
            #expect(text.contains("not in use: \(blocker)"), Comment(rawValue: testCase.label))
            #expect(text.contains("launchers: host\n"), Comment(rawValue: testCase.label))
            #expect(report.profile.offers.map(\.workspaceClass) == [.host], Comment(rawValue: testCase.label))
        }
    }

}
#endif
