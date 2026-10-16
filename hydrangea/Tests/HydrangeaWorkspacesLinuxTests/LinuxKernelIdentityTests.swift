#if os(Linux)
import Foundation
import HydrangeaWorkspacesLinux
import Testing

@Suite("Kernel command line and the gate writer parameter")
struct LinuxKernelIdentityTests {
    @Test func splitsLikeTheKernelIncludingQuotesAndTheInitSeparator() {
        let line = LinuxKernelCommandLine(
            #"ro console=hvc0 "quoted=a b" name="x y" empty= -- init=/bin/sh"#)
        #expect(line.parameters.map(\.key) == ["ro", "console", "quoted", "name", "empty"])
        #expect(line.parameters[0].value == nil)
        #expect(line.values(for: "quoted") == ["a b"])
        #expect(line.values(for: "name") == ["x y"])
        #expect(line.values(for: "empty") == [""])
        #expect(line.values(for: "init").isEmpty)
    }

    @Test func writerValidationMirrorsTheKernel() {
        let accepted = LinuxGateWriterParameter.acceptedPath
        #expect(accepted("/system.slice/hydrangead.service") == "/system.slice/hydrangead.service")
        #expect(accepted("/hgw/") == "/hgw")
        #expect(accepted("/hgw///") == "/hgw")
        #expect(accepted("/") == nil)
        #expect(accepted("//") == nil)
        #expect(accepted("") == nil)
        #expect(accepted("hgw") == nil)
        #expect(accepted("/a//b") == nil)
        #expect(accepted("/a/./b") == nil)
        #expect(accepted("/a/../b") == nil)
        #expect(accepted("/..") == nil)
        #expect(accepted("/.hidden") == "/.hidden")
        let longest = "/" + String(repeating: "a", count: 254)
        #expect(accepted(longest) == longest)
        #expect(accepted(longest + "a") == nil)
    }

    @Test func lastAcceptedWriterWinsAndInvalidOnesAreIgnored() {
        func writer(_ line: String) -> LinuxGateWriterParameter {
            LinuxKernelCommandLine(line).gateWriter
        }
        #expect(writer("ro quiet") == .absent)
        #expect(writer("hydrangeaos_gate.writer=") == .rejected(""))
        #expect(writer("hydrangeaos_gate.writer=/") == .rejected("/"))
        #expect(writer("hydrangeaos_gate.writer=/a hydrangeaos_gate.writer=/b") == .accepted("/b"))
        #expect(writer("hydrangeaos_gate.writer=/a hydrangeaos_gate.writer=/../x") == .accepted("/a"))
        #expect(writer("hydrangeaos_gate.writer=bad hydrangeaos_gate.writer=/a/") == .accepted("/a"))
        #expect(writer("x -- hydrangeaos_gate.writer=/a") == .absent)
    }

    @Test func cgroupMatchIsComponentwise() {
        let under = LinuxGateWriterParameter.cgroup(_:isUnder:)
        #expect(under("/hgw", "/hgw"))
        #expect(under("/hgw/sub", "/hgw"))
        #expect(under("/hgw/sub/deeper", "/hgw"))
        #expect(!under("/hgwx", "/hgw"))
        #expect(!under("/hg", "/hgw"))
        #expect(!under("/", "/hgw"))
    }

    @Test func identityReadsOsreleaseNotUname() {
        var host = FakeLinuxHost.stockHost()
        host.files["/proc/sys/kernel/osrelease"] = "6.12.28\n"
        host.machine = "aarch64"
        let identity = LinuxKernelIdentity(reading: host)
        #expect(identity.release == "6.12.28")
        #expect(identity.architecture == "arm64")
        #expect(!identity.isHydrangeaOSBuild)
        #expect(LinuxKernelIdentity.normalizedArchitecture("x86_64") == "x86_64")
        #expect(LinuxKernelIdentity.normalizedArchitecture("riscv64") == "riscv64")
        #expect(LinuxKernelIdentity(reading: FakeLinuxHost.hydrangeaOSHost()).isHydrangeaOSBuild)
    }
}
#endif
