#if os(Linux)
import Containerization
import Foundation
import Glibc
@testable import HydrangeaWorkspacesLinux
import Testing

/// What runs for real without KVM: the installed cloud-hypervisor's version and its no-KVM exit,
/// and virtiofsd started in its private mount namespace with the share binds, plus a hotplug bind.
enum RealHost {
    static let binaries = CloudHypervisorBinaries()
    static var hasCloudHypervisor: Bool { (try? HostKernelCommand.resolve(binaries.cloudHypervisor)) != nil }
    static var hasVirtiofsd: Bool {
        (try? HostKernelCommand.resolve(binaries.virtiofsd)) != nil
            && (try? HostKernelCommand.resolve(binaries.unshare)) != nil
            && (try? HostKernelCommand.resolve(binaries.nsenter)) != nil
    }
    static var isRoot: Bool { geteuid() == 0 }
    static var hasKVM: Bool { access("/dev/kvm", F_OK) == 0 }
}

@Suite("The real cloud-hypervisor and virtiofsd, without KVM", .serialized)
struct MicroVMRealBinaryTests {
    @Test("cloud-hypervisor --version", .enabled(if: RealHost.hasCloudHypervisor))
    func version() throws {
        let version = try #require(RealHost.binaries.cloudHypervisorVersion())
        #expect(version.hasPrefix("cloud-hypervisor v"))
    }

    @Test(
        "with no /dev/kvm the real VMM exits before its API socket exists, as hypervisorUnavailable",
        .enabled(if: RealHost.hasCloudHypervisor && RealHost.hasVirtiofsd && RealHost.isRoot && !RealHost.hasKVM))
    func noKVM() async throws {
        let directory = try ScratchDirectory("real")
        let share = try ScratchDirectory("share")
        let initfs = directory.path + "/initfs.ext4"
        _ = FileManager.default.createFile(atPath: initfs, contents: Data(count: 4096))
        let manager = CloudHypervisorVirtualMachineManager(
            configuration: .init(
                kernel: Kernel(path: URL(fileURLWithPath: directory.path + "/vmlinux"), platform: MicroVMRegistryFetcher.hostPlatform),
                initialFilesystem: .block(format: "ext4", source: initfs, destination: "/", options: ["ro"]),
                runRoot: directory.path + "/run", virtioFSSandbox: .privileged, startTimeout: .seconds(5)))
        var vm = VMConfiguration(cpus: 1, memoryInBytes: 256 << 20)
        vm.mountsByID = ["box": [.share(source: share.path, destination: share.path)]]
        let instance = try await manager.create(config: StandardVMConfig(configuration: vm))
        do {
            try await instance.start()
            Issue.record("start should fail without KVM")
        } catch let error as MicroVMError {
            guard case .hypervisorUnavailable(let log) = error else {
                Issue.record("expected hypervisorUnavailable, got \(error)")
                return
            }
            #expect(log.contains("no supported hypervisor"))
        }
        #expect(instance.state == .stopped)
        let cloud = try #require(instance as? CloudHypervisorInstance)
        // The virtiofsd that started first was stopped with the VM.
        #expect(!FileManager.default.fileExists(atPath: cloud.virtioFSSocket))
    }

    @Test(
        "virtiofsd serves the staging directory with each share bound in its own namespace; hotplug binds one more",
        .enabled(if: RealHost.hasVirtiofsd && RealHost.isRoot))
    func virtiofsd() async throws {
        let directory = try ScratchDirectory("vfs")
        let first = try ScratchDirectory("src1")
        let second = try ScratchDirectory("src2")
        try Data("one".utf8).write(to: URL(fileURLWithPath: first.path + "/file"))
        try Data("two".utf8).write(to: URL(fileURLWithPath: second.path + "/file"))
        let shareOne = try VirtioFSShare(.share(source: first.path, destination: first.path))
        let shareTwo = try VirtioFSShare(.share(source: second.path, destination: second.path, options: ["ro"]))
        let plan = VirtioFSPlan(
            socket: directory.path + "/fs.sock", stagingDirectory: directory.path + "/share",
            log: directory.path + "/virtiofsd.log", shares: [shareOne], sandbox: .privileged)
        try FileManager.default.createDirectory(atPath: plan.stagingDirectory, withIntermediateDirectories: true)
        let launcher = CloudHypervisorProcessLauncher()
        let daemon = try launcher.launchVirtioFS(plan)
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: plan.socket), daemon.exitStatus == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(daemon.exitStatus == nil, "virtiofsd exited: \(daemon.logTail())")
        #expect(FileManager.default.fileExists(atPath: plan.socket))
        // Inside the daemon's namespace the share is bound under its name; the host sees an empty
        // directory.
        let inside = "/proc/\(daemon.pid)/root" + plan.stagingDirectory
        #expect(try String(contentsOfFile: inside + "/\(shareOne.name)/file", encoding: .utf8) == "one")
        #expect(try FileManager.default.contentsOfDirectory(atPath: plan.stagingDirectory + "/\(shareOne.name)").isEmpty)

        #expect(launcher.addShare(shareTwo, to: daemon, plan: plan))
        #expect(try String(contentsOfFile: inside + "/\(shareTwo.name)/file", encoding: .utf8) == "two")
        // The read-only share refuses writes even to root.
        #expect(open(inside + "/\(shareTwo.name)/new", O_CREAT | O_WRONLY, 0o644) == -1)
        launcher.removeShare(shareTwo, from: daemon, plan: plan)
        #expect(!FileManager.default.fileExists(atPath: inside + "/\(shareTwo.name)/file"))
        await daemon.terminate(grace: .seconds(2))
        #expect(daemon.exitStatus != nil)
    }
}
#endif
