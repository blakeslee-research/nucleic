#if os(Linux)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

@Suite("KVM and the host kernel's gate")
struct LinuxHostFactsTests {
    @Test func everyStaticBlockerIsReportedWithoutAskingTheKernel() {
        func blocker(_ host: FakeLinuxHost) -> String? {
            let status = LinuxHostGateProbe(view: host).probeGate(
                kernel: LinuxKernelIdentity(reading: host))
            #expect(status.kernelVerdict == nil)
            #expect(host.log.paths.isEmpty)
            return status.blocker
        }
        #expect(blocker(.hydrangeaOSHost(writer: nil))?.contains("accepts only PID 1") == true)
        #expect(blocker(.hydrangeaOSHost(writer: "/")) ==
            "the kernel ignored hydrangeaos_gate.writer=/: it must be an absolute cgroup path below /")
        #expect(blocker(.hydrangeaOSHost(cgroup: "/../exec-1"))?.contains("cgroup namespace") == true)
        #expect(blocker(.hydrangeaOSHost(cgroup: "/system.slice/other.service")) ==
            "this process's cgroup /system.slice/other.service is not "
            + "/system.slice/hydrangead.service or below it")

        var noCgroup = FakeLinuxHost.hydrangeaOSHost()
        noCgroup.files["/proc/self/cgroup"] = "1:name=systemd:/\n"
        #expect(blocker(noCgroup)?.contains("cgroup v2 path is unknown") == true)

        var userns = FakeLinuxHost.hydrangeaOSHost()
        userns.files["/proc/self/uid_map"] = "0 100000 65536\n"
        #expect(blocker(userns)?.contains("user namespace") == true)

        var noCap = FakeLinuxHost.hydrangeaOSHost()
        noCap.files["/proc/self/status"] = "Uid:\t0\t0\t0\t0\nCapEff:\t000000fdffffffff\n"
        #expect(blocker(noCap) == "this process lacks CAP_MAC_ADMIN")

        var noDAC = FakeLinuxHost.hydrangeaOSHost()
        noDAC.files["/proc/self/status"] = "Uid:\t998\t998\t998\t998\nCapEff:\t0000000200000000\n"
        #expect(blocker(noDAC)?.contains("root-only") == true)
    }

}

@Suite("The no-KVM ladder and the profile")
struct LinuxHostLadderTests {
    private let microVM = SlotContainerEngine(
        kind: .linuxCloudHypervisor,
        classes: [.sessionContainer, .controlContainer, .scratchContainer])
    private let hostKernel = SlotContainerEngine(
        kind: .linuxHostKernel, classes: [.sessionContainer, .controlContainer, .scratchContainer])

    @Test func hydrangeaOSHostWithTheHostKernelSlotFilledIsRungTwo() async {
        let probe = LinuxHostProbe(
            view: FakeLinuxHost.hydrangeaOSHost(),
            engines: LinuxHostEngines(hostKernel: hostKernel))
        let report = probe.report()
        #expect(report.rung == .hostKernel)
        #expect(report.skipped[.microVM]?.hasPrefix("no /dev/kvm") == true)
        #expect(report.containerReason == nil)
        let profile = await probe.profile()
        #expect(profile.offer(for: .scratchContainer)?.engine == .linuxHostKernel)
        #expect(profile.unavailable[.linuxVM]?.hasPrefix("no /dev/kvm") == true)
    }

}
#endif
