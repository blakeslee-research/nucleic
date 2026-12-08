#if os(Linux)
import Containerization
import Foundation
import Glibc
@testable import HydrangeaWorkspacesLinux
import Testing

@Suite("cloud-hypervisor's REST API over its Unix socket")
struct CloudHypervisorAPITests {
    @Test("the vm.create body is cloud-hypervisor's snake_case VmConfig, sorted, nils left out")
    func payloadBytes() throws {
        let config = CloudHypervisorVMConfig(
            cpus: .init(bootVCPUs: 3, maxVCPUs: 3), memory: .init(size: 1 << 30, shared: true),
            payload: .init(kernel: "/k/vmlinux", cmdline: "console=hvc0 root=/dev/vda"),
            disks: [.init(path: "/a/initfs.ext4", readonly: true, id: "initfs")],
            fs: [.init(tag: "virtiofs", socket: "/r/fs.sock", id: "virtiofs")],
            net: [.init(tap: "hgtap2", mac: "02:68:67:00:00:02", id: "net0")],
            vsock: .init(cid: 3, socket: "/r/vsock.sock", id: "vsock"), balloon: .init(size: 0),
            serial: .off, console: .file("/r/console.log"), rng: .init())
        let text = String(decoding: try config.encoded(), as: UTF8.self)
        #expect(text == #"{"balloon":{"deflate_on_oom":true,"free_page_reporting":true,"size":0},"console":{"file":"/r/console.log","mode":"File"},"cpus":{"boot_vcpus":3,"max_vcpus":3},"disks":[{"id":"initfs","path":"/a/initfs.ext4","readonly":true}],"fs":[{"id":"virtiofs","num_queues":1,"queue_size":1024,"socket":"/r/fs.sock","tag":"virtiofs"}],"memory":{"shared":true,"size":1073741824},"net":[{"id":"net0","mac":"02:68:67:00:00:02","tap":"hgtap2"}],"payload":{"cmdline":"console=hvc0 root=/dev/vda","kernel":"/k/vmlinux"},"rng":{"src":"/dev/urandom"},"serial":{"mode":"Off"},"vsock":{"cid":3,"id":"vsock","socket":"/r/vsock.sock"}}"#)
        #expect(try JSONDecoder().decode(CloudHypervisorVMConfig.self, from: config.encoded()) == config)
    }

    @Test("ping, create, boot, info, shutdown against the fake VMM; errors carry the VMM's body")
    func client() async throws {
        let directory = try ScratchDirectory("api")
        let fake = try await FakeCloudHypervisor(directory: directory.path)
        let child = try fake.launchVMM(apiSocket: directory.path + "/api.sock", log: "")
        let api = CloudHypervisorAPIClient(socketPath: directory.path + "/api.sock")
        #expect(try api.ping().version == "v54.0-fake")
        #expect(try api.ping().pid == child.pid)
        let config = CloudHypervisorVMConfig(
            cpus: .init(bootVCPUs: 1, maxVCPUs: 1), memory: .init(size: 1 << 28, shared: true),
            payload: .init(kernel: "/k", cmdline: ""), vsock: .init(cid: 3, socket: directory.path + "/v.sock"))
        try api.create(config)
        #expect(fake.configs == [config])
        #expect(try api.info().state == "Created")
        try api.boot()
        #expect(try api.info().state == "Running")
        fake.bootError = "Error booting VM: InvalidPayload"
        #expect(throws: CloudHypervisorAPIError.status(code: 500, endpoint: "vm.boot", body: "Error booting VM: InvalidPayload")) {
            try api.boot()
        }
        try api.shutdown()
        try api.shutdownVMM()
        #expect(child.exitStatus == 0)
        await child.terminate(grace: .milliseconds(10))
        #expect(throws: CloudHypervisorAPIError.self) { try api.ping() }
    }

}
#endif
