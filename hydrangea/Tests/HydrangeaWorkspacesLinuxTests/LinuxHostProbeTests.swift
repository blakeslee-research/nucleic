#if os(Linux)
import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import HydrangeaWorkspacesLinux
import Testing

@Suite("KVM and the host kernel's gate")
struct LinuxHostFactsTests {
    @Test func kvmStatusFromAFakeDevice() {
        let stock = FakeLinuxHost.stockHost()
        #expect(LinuxKVMStatus(probing: stock) == .absent)
        #expect(LinuxKVMStatus(probing: stock.withKVM()) == .usable)
        #expect(LinuxKVMStatus(probing: stock.withKVM(.denied)) == .denied)
        #expect(LinuxKVMStatus(probing: stock.withKVM(.failed(19))) == .failed(19))
        var regular = stock
        regular.files["/dev/kvm"] = ""
        #expect(LinuxKVMStatus(probing: regular) == .notADevice)

        // A fresh host: copies share their open log.
        let usable = FakeLinuxHost.stockHost().withKVM()
        _ = LinuxKVMStatus(probing: usable)
        #expect(usable.log.paths == ["/dev/kvm"])
        #expect(usable.log.modes == [.readWrite])
        #expect(LinuxKVMStatus.usable.reason == nil)
        #expect(LinuxKVMStatus.denied.reason?.contains("kvm group") == true)
    }

    @Test func gatePresence() {
        var unmounted = FakeLinuxHost.stockHost()
        unmounted.files["/sys/kernel/security/lsm"] = nil
        let probe = { (host: FakeLinuxHost) in
            LinuxHostGateProbe(view: host).probeGate(kernel: LinuxKernelIdentity(reading: host))
        }
        #expect(probe(unmounted).presence == .securityfsUnavailable)
        #expect(probe(.stockHost()).presence == .absent)
        #expect(probe(.stockHost()).blocker?.contains("install hydrangeaOS") == true)
        #expect(probe(.hydrangeaOSHost()).presence == .present(mode: .observe))
        #expect(probe(.hydrangeaOSHost(mode: "enforce")).mode == .enforce)
        #expect(probe(.hydrangeaOSHost(mode: "garbage")).presence == .present(mode: nil))
    }

    @Test func writerReadyOnlyWhenTheKernelAgrees() {
        let host = FakeLinuxHost.hydrangeaOSHost()
        let status = LinuxHostGateProbe(view: host).probeGate(
            kernel: LinuxKernelIdentity(reading: host))
        #expect(status.writerReady)
        #expect(status.kernelVerdict == .opened)
        #expect(host.log.paths == ["/sys/kernel/security/hydrangeaos_gate/rules"])
        #expect(host.log.modes == [.readOnly])

        var refused = FakeLinuxHost.hydrangeaOSHost()
        refused.openResults["/sys/kernel/security/hydrangeaos_gate/rules"] = .denied
        let refusedStatus = LinuxHostGateProbe(view: refused).probeGate(
            kernel: LinuxKernelIdentity(reading: refused))
        #expect(!refusedStatus.writerReady)
        #expect(refusedStatus.blocker == "the kernel refused this process as the gate's writer")
    }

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

    @Test func aSubCgroupOfTheWriterWithDACOverrideQualifies() {
        var host = FakeLinuxHost.hydrangeaOSHost(
            writer: "/system.slice/hydrangead.service/",
            cgroup: "/system.slice/hydrangead.service/engine")
        host.files["/proc/self/status"] = "Uid:\t998\t998\t998\t998\nCapEff:\t0000000200000002\n"
        let status = LinuxHostGateProbe(view: host).probeGate(
            kernel: LinuxKernelIdentity(reading: host))
        #expect(status.writer == .accepted("/system.slice/hydrangead.service"))
        #expect(status.writerReady)
    }
}

@Suite("The no-KVM ladder and the profile")
struct LinuxHostLadderTests {
    private let microVM = SlotContainerEngine(
        kind: .linuxCloudHypervisor,
        classes: [.sessionContainer, .controlContainer, .scratchContainer])
    private let hostKernel = SlotContainerEngine(
        kind: .linuxHostKernel, classes: [.sessionContainer, .controlContainer, .scratchContainer])

    @Test func stockHostWithoutKVMIsShellOnlyWithThePlansAdvice() async {
        let probe = LinuxHostProbe(view: FakeLinuxHost.stockHost())
        let report = probe.report()
        #expect(report.rung == .shellOnly)
        #expect(report.rung.coverage == .shellOnly)
        #expect(report.containerReason ==
            "no /dev/kvm: enable nested virtualization on this instance, or install hydrangeaOS")

        let profile = await probe.profile(hostInUse: 2)
        #expect(profile.offers.map(\.workspaceClass) == [.host])
        let host = profile.offer(for: .host)
        #expect(host?.engine == .host)
        #expect(host?.nativeArchitectures == ["arm64"])
        #expect(host?.coverage.level == .shellOnly)
        #expect(host?.kernelGate == .notApplicable)
        #expect(host?.inUse == 2)
        #expect(host?.capacity == nil)
        for workspaceClass in [WorkspaceClass.sessionContainer, .controlContainer, .scratchContainer] {
            #expect(profile.unavailable[workspaceClass] == report.containerReason)
        }
        #expect(profile.unavailable[.linuxVM]?.hasPrefix("no /dev/kvm") == true)
        #expect(profile.unavailable[.macOSVM] == "macOS guests need an Apple silicon Mac")
        #expect(profile.unavailable[.host] == nil)
    }

    @Test func usableKVMWithoutAnEngineStaysShellOnlyAndSaysWhy() async {
        let report = LinuxHostProbe(view: FakeLinuxHost.stockHost().withKVM()).report()
        #expect(report.rung == .shellOnly)
        #expect(report.skipped[.microVM]?.contains("no microVM container engine") == true)
        #expect(report.containerReason?.contains("no microVM container engine") == true)
        #expect(report.containerReason?.contains("install hydrangeaOS") == true)
        #expect(report.linuxVMReason == "this build has no Linux VM engine")
    }

    @Test func usableKVMWithTheMicroVMSlotFilledIsRungOne() async {
        let probe = LinuxHostProbe(
            view: FakeLinuxHost.stockHost().withKVM(), engines: LinuxHostEngines(microVM: microVM))
        #expect(probe.report().rung == .microVM)
        #expect(probe.report().skipped.isEmpty)
        let profile = await probe.profile()
        #expect(profile.offers.map(\.workspaceClass) ==
            [.host, .sessionContainer, .controlContainer, .scratchContainer])
        #expect(profile.offer(for: .sessionContainer)?.engine == .linuxCloudHypervisor)
        #expect(profile.offer(for: .sessionContainer)?.coverage.level == .full)
        #expect(profile.unavailable[.sessionContainer] == nil)
        #expect(profile.unavailable[.linuxVM] == "this build has no Linux VM engine")
    }

    @Test func deniedKVMSaysToJoinTheGroup() {
        let report = LinuxHostProbe(
            view: FakeLinuxHost.stockHost().withKVM(.denied),
            engines: LinuxHostEngines(microVM: microVM)
        ).report()
        #expect(report.rung == .shellOnly)
        #expect(report.skipped[.microVM]?.contains("kvm group") == true)
    }

    @Test func hydrangeaOSHostReportsRungTwoUnavailableUntilTheHostKernelSlotIsFilled() async {
        let probe = LinuxHostProbe(view: FakeLinuxHost.hydrangeaOSHost())
        let report = probe.report()
        #expect(report.gate.writerReady)
        #expect(report.rung == .shellOnly)
        #expect(report.skipped[.hostKernel] ==
            "the host kernel's gate accepts this process as its writer, but this build has no "
            + "host-kernel container engine")
        #expect(report.containerReason?.hasPrefix("no /dev/kvm: enable nested virtualization") == true)
        let profile = await probe.profile()
        #expect(profile.unavailable[.sessionContainer]?.contains("no host-kernel container engine") == true)
    }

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

    @Test func microVMWinsOverTheHostKernelAndAnEmptyMicroVMSlotFallsThrough() {
        let both = LinuxHostEngines(microVM: microVM, hostKernel: hostKernel)
        let kvmHost = FakeLinuxHost.hydrangeaOSHost().withKVM()
        #expect(LinuxHostProbe(view: kvmHost, engines: both).report().rung == .microVM)
        let fallThrough = LinuxHostProbe(
            view: kvmHost, engines: LinuxHostEngines(hostKernel: hostKernel)
        ).report()
        #expect(fallThrough.rung == .hostKernel)
        #expect(fallThrough.skipped[.microVM]?.contains("no microVM container engine") == true)
    }

    @Test func theGateProbeSlotIsReplaceable() {
        struct NeverReady: LinuxHostGateProbing {
            func probeGate(kernel: LinuxKernelIdentity) -> LinuxHostGateStatus {
                LinuxHostGateStatus(
                    presence: .absent, writer: .absent,
                    credentials: LinuxProcessCredentials(
                        cgroupPath: nil, effectiveUID: nil, effectiveCapabilities: nil,
                        initialUserNamespace: false),
                    kernelVerdict: nil)
            }
        }
        let host = FakeLinuxHost.hydrangeaOSHost()
        let report = LinuxHostProbe(
            view: host, engines: LinuxHostEngines(hostKernel: hostKernel), gateProbe: NeverReady()
        ).report()
        #expect(report.rung == .shellOnly)
        #expect(host.log.paths.isEmpty)
    }

    @Test func aFilledSlotWhoseEngineOffersNothingStillExplainsTheClass() async {
        let empty = SlotContainerEngine(kind: .linuxCloudHypervisor, classes: [.scratchContainer])
        let profile = await LinuxHostProbe(
            view: FakeLinuxHost.stockHost().withKVM(), engines: LinuxHostEngines(microVM: empty)
        ).profile()
        #expect(profile.offer(for: .scratchContainer) != nil)
        #expect(profile.unavailable[.scratchContainer] == nil)
        #expect(profile.unavailable[.sessionContainer] ==
            "the microVM container engine reported no offer for this class")
    }
}

@Suite("The real host view")
struct LinuxHostFileSystemTests {
    @Test func readsAFileTreeUnderARoot() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("linux-host-probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let proc = root.appendingPathComponent("proc/sys/kernel")
        try FileManager.default.createDirectory(at: proc, withIntermediateDirectories: true)
        try "6.18.15-hydrangeaos26.07\n".write(
            to: proc.appendingPathComponent("osrelease"), atomically: true, encoding: .utf8)

        let view = LinuxHostFileSystem(root: root.path)
        #expect(view.contents(of: "/proc/sys/kernel/osrelease") == "6.18.15-hydrangeaos26.07\n")
        #expect(view.kind(of: "/proc/sys/kernel/osrelease") == .regular)
        #expect(view.kind(of: "/proc") == .directory)
        #expect(view.kind(of: "/dev/kvm") == nil)
        #expect(view.open("/dev/kvm", mode: .readWrite) == .missing)
        #expect(view.open("/proc/sys/kernel/osrelease", mode: .readOnly) == .opened)
        #expect(view.contents(of: "/missing") == nil)

        // A real character device stands in for /dev/kvm: stat and open go through the kernel.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("dev"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("dev/kvm").path, withDestinationPath: "/dev/null")
        #expect(view.kind(of: "/dev/kvm") == .characterDevice)
        #expect(LinuxKVMStatus(probing: view) == .usable)
    }

    /// The real probe on whatever Linux this runs on (a scratch container: no KVM, no gate). It
    /// must produce a coherent report without privileges and never write.
    @Test func probesThisHost() async {
        let probe = LinuxHostProbe()
        let report = probe.report()
        #expect(report.kernel.release?.isEmpty == false)
        #expect(report.kernel.architecture?.isEmpty == false)
        #expect(LinuxHostFileSystem().contents(of: "/proc/self/status")?.contains("CapEff:") == true)
        #expect(report.rung == .shellOnly)
        let profile = await probe.profile()
        #expect(profile.offer(for: .host) != nil)
        #expect(profile.unavailable[.sessionContainer] == report.containerReason)
        print("LinuxHostProbe on this host: rung=\(report.rung) kvm=\(report.kvm) "
            + "gate=\(report.gate.presence) release=\(report.kernel.release ?? "?") "
            + "cgroup=\(report.gate.credentials.cgroupPath ?? "?") "
            + "reason=\(report.containerReason ?? "-")")
    }
}
#endif
