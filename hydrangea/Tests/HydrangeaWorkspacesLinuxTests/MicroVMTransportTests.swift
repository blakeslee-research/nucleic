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

    @Test("an absent socket is unreachable, not a hang")
    func unreachable() {
        let api = CloudHypervisorAPIClient(socketPath: "/tmp/no-such-\(UUID().uuidString.prefix(6)).sock")
        #expect {
            try api.ping()
        } throws: { error in
            guard case .unreachable = error as? CloudHypervisorAPIError else { return false }
            return true
        }
    }

    @Test("a chunked response body is reassembled")
    func chunked() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds) == 0)
        defer { close(fds[0]); close(fds[1]) }
        let response = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n7\r\n{\"state\r\nC\r\n\":\"Running\"}\r\n0\r\n\r\n"
        try UnixSocket.writeAll(fds[1], Data(response.utf8))
        let parsed = try HTTPResponseReader.read(fds[0])
        #expect(parsed.status == 200)
        #expect(String(decoding: parsed.body, as: UTF8.self) == #"{"state":"Running"}"#)
    }
}

@Suite("Hybrid vsock: the CONNECT handshake and the <socket>_<port> listeners")
struct HybridVsockTests {
    @Test("dial writes CONNECT <port>, reads OK, and leaves the bytes after the handshake to the caller")
    func dial() async throws {
        let directory = try ScratchDirectory("vsock")
        let device = directory.path + "/v.sock"
        let requests = ReceivedBytes()
        let server = try FakeUnixServer(path: device) { fd in
            var line = Data()
            var byte: UInt8 = 0
            while recv(fd, &byte, 1, 0) == 1, byte != 0x0A { line.append(byte) }
            requests.append(line)
            _ = try? UnixSocket.writeAll(fd, Data("OK 1073741824\nguest-bytes".utf8))
            usleep(100_000)
            close(fd)
        }
        defer { server.stop() }
        let handle = try HybridVsock.dial(device: device, port: 1024)
        defer { try? handle.close() }
        #expect(requests.text == "CONNECT 1024")
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = read(handle.fileDescriptor, &buffer, buffer.count)
        #expect(String(decoding: buffer[0..<max(0, count)], as: UTF8.self) == "guest-bytes")
    }

    @Test("a guest port nobody listens on is refused (socket closed instead of OK)")
    func refused() throws {
        let directory = try ScratchDirectory("vsock")
        let device = directory.path + "/v.sock"
        let server = try FakeUnixServer(path: device) { fd in close(fd) }
        defer { server.stop() }
        #expect(throws: HybridVsock.Failure.self) { try HybridVsock.dial(device: device, port: 2035) }
        #expect(throws: HybridVsock.Failure.self) {
            try HybridVsock.dial(device: directory.path + "/absent.sock", port: 1)
        }
    }

    @Test("listen binds <device>_<port>, yields each guest connection, and finish unlinks it")
    func listen() async throws {
        let directory = try ScratchDirectory("vsock")
        let device = directory.path + "/v.sock"
        let listener = try HybridVsock.listen(device: device, port: 268_435_456)
        let path = HybridVsock.listenerPath(device: device, port: 268_435_456)
        #expect(path == device + "_268435456")
        #expect(FileManager.default.fileExists(atPath: path))
        let guest = try UnixSocket.connect(path, timeout: .seconds(2))
        try UnixSocket.writeAll(guest, Data("stdout".utf8))
        var iterator = listener.makeAsyncIterator()
        let connection = try #require(await iterator.next())
        var buffer = [UInt8](repeating: 0, count: 16)
        let count = read(connection.fileDescriptor, &buffer, buffer.count)
        #expect(String(decoding: buffer[0..<max(0, count)], as: UTF8.self) == "stdout")
        try? connection.close()
        close(guest)
        try listener.finish()
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("vendored patch #23: a public VsockListener a non-VZ instance feeds, closed once finished")
    func vendoredListener() async throws {
        let stopped = ReceivedBytes()
        let listener = VsockListener(port: 7) { port in stopped.append(Data("stop \(port)".utf8)) }
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0, &fds) == 0)
        #expect(listener.accept(FileHandle(fileDescriptor: fds[0], closeOnDealloc: false)))
        var iterator = listener.makeAsyncIterator()
        #expect(await iterator.next()?.fileDescriptor == fds[0])
        try listener.finish()
        #expect(stopped.text == "stop 7")
        #expect(!listener.accept(FileHandle(fileDescriptor: fds[1], closeOnDealloc: false)))
        // accept closed the late connection: its socketpair peer reads EOF. (Probing fds[1] with
        // fcntl races a sibling test reusing the freed descriptor number in this process.)
        var pollFD = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
        #expect(poll(&pollFD, 1, 2_000) == 1)
        var byte: UInt8 = 0
        #expect(read(fds[0], &byte, 1) == 0)
        close(fds[0])
    }
}

@Suite("The artifact cache, keyed by reference")
struct MicroVMArtifactCacheTests {
    @Test("fetched once per reference; a pin bump is a new entry; the digest and reference are recorded")
    func keying() async throws {
        let directory = try ScratchDirectory("cache")
        let fetcher = FakeArtifactFetcher()
        let cache = MicroVMArtifactCache(root: directory.path, fetcher: fetcher)
        #expect(!cache.isCached(.kernel, "ghcr.io/x/kernel:1"))
        let first = try await cache.artifact(.kernel, "ghcr.io/x/kernel:1")
        let again = try await cache.artifact(.kernel, "ghcr.io/x/kernel:1")
        #expect(first == again)
        #expect(fetcher.fetches == ["kernel ghcr.io/x/kernel:1"])
        #expect(cache.isCached(.kernel, "ghcr.io/x/kernel:1"))
        #expect(cache.digest(.kernel, "ghcr.io/x/kernel:1")?.hasPrefix("sha256:") == true)
        #expect(String(decoding: try Data(contentsOf: first), as: UTF8.self) == "kernel:ghcr.io/x/kernel:1")

        let bumped = try await cache.artifact(.kernel, "ghcr.io/x/kernel:2")
        #expect(bumped != first)
        #expect(fetcher.fetches.count == 2)
        // The same reference as a different kind is its own entry.
        _ = try await cache.artifact(.rootfs, "ghcr.io/x/kernel:1")
        #expect(fetcher.fetches.count == 3)
        // References that sanitize alike stay apart.
        #expect(MicroVMArtifactCache.key("a/b:c") != MicroVMArtifactCache.key("a_b_c"))
        await cache.remove(.kernel, "ghcr.io/x/kernel:1")
        #expect(!cache.isCached(.kernel, "ghcr.io/x/kernel:1"))
        _ = try await cache.artifact(.kernel, "ghcr.io/x/kernel:1")
        #expect(fetcher.fetches.count == 4)
    }

    @Test("concurrent requests share one fetch")
    func coalescing() async throws {
        let directory = try ScratchDirectory("cache")
        let fetcher = FakeArtifactFetcher()
        fetcher.delay = .milliseconds(200)
        let cache = MicroVMArtifactCache(root: directory.path, fetcher: fetcher)
        async let a = cache.artifact(.rootfs, "img:1")
        async let b = cache.artifact(.rootfs, "img:1")
        let (x, y) = try await (a, b)
        #expect(x == y)
        #expect(fetcher.fetches == ["rootfs img:1"])
    }

    @Test("a failed fetch leaves neither an entry nor a partial directory")
    func failure() async throws {
        let directory = try ScratchDirectory("cache")
        let fetcher = FakeArtifactFetcher()
        fetcher.failing = ["img:bad"]
        let cache = MicroVMArtifactCache(root: directory.path, fetcher: fetcher)
        await #expect(throws: MicroVMError.self) { try await cache.artifact(.rootfs, "img:bad") }
        #expect(!cache.isCached(.rootfs, "img:bad"))
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: directory.path + "/rootfs")) ?? []
        #expect(leftovers.isEmpty)
    }

    @Test("update status: not installed, up to date, update available, unknown offline")
    func updateStatus() async throws {
        let directory = try ScratchDirectory("cache")
        let fetcher = FakeArtifactFetcher()
        let cache = MicroVMArtifactCache(root: directory.path, fetcher: fetcher)
        #expect(await cache.updateStatus(.rootfs, "img:1") == .notInstalled)
        _ = try await cache.artifact(.rootfs, "img:1")
        let local = try #require(cache.digest(.rootfs, "img:1"))
        guard case .unknown = await cache.updateStatus(.rootfs, "img:1") else {
            Issue.record("offline should be unknown")
            return
        }
        fetcher.remote["img:1"] = local
        #expect(await cache.updateStatus(.rootfs, "img:1") == .upToDate)
        fetcher.remote["img:1"] = "sha256:newer"
        #expect(await cache.updateStatus(.rootfs, "img:1") == .updateAvailable)
    }

    @Test("K2's registry source: the layout is pulled through the cache, then unpacked by K2's code")
    func hostKernelRegistryRootfs() async throws {
        let directory = try ScratchDirectory("cache")
        let fetcher = FakeArtifactFetcher()
        fetcher.layoutFiles = ["etc/os-release": "ID=hydrangeaos\n", "usr/bin/tool": "#!/bin/sh\n"]
        let cache = MicroVMArtifactCache(root: directory.path + "/artifacts", fetcher: fetcher)
        let source = HostKernelRegistryRootfs(artifacts: cache, cacheRoot: directory.path + "/templates")
        #expect(!source.isCached("ghcr.io/x/agent:1"))
        let rootfs = try await source.rootfs(for: "ghcr.io/x/agent:1") { _ in }
        #expect(try String(contentsOfFile: rootfs + "/etc/os-release", encoding: .utf8) == "ID=hydrangeaos\n")
        #expect(FileManager.default.fileExists(atPath: rootfs + "/usr/bin/tool"))
        #expect(source.isCached("ghcr.io/x/agent:1"))
        #expect(try await source.rootfs(for: "ghcr.io/x/agent:1") { _ in } == rootfs)
        #expect(fetcher.fetches == ["layout ghcr.io/x/agent:1"])
        await source.remove("ghcr.io/x/agent:1")
        #expect(!source.isCached("ghcr.io/x/agent:1"))
    }
}

/// Records every command; `failing` names the first argument sequences that fail.
final class FakeCommands: MicroVMCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    var failing: [String: Int32] = ["ip link show hgbr0": 1]
    var log: [String] { lock.withLock { _log } }

    func run(_ binary: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let line = ([binary] + arguments).joined(separator: " ")
        lock.withLock { _log.append(line) }
        if let status = failing.first(where: { line.hasPrefix($0.key) })?.value { return (status, "failed: \(line)") }
        return (0, "")
    }
}

@Suite("The bridge network: TAP devices on one bridge with masquerade")
struct MicroVMNetworkTests {
    @Test("the first attach creates the bridge and NAT once; each container gets a TAP and the next address")
    func attach() async throws {
        let commands = FakeCommands()
        let network = MicroVMBridgeNetwork(configuration: .init(tapOwner: 998), commands: commands)
        let first = try await network.attach("box1")
        #expect(first.hostGateway == "172.31.250.1")
        #expect(first.nameservers == ["172.31.250.1"])
        #expect(first.interface.ipv4Address.description == "172.31.250.2/24")
        #expect(first.interface.netConfig == .init(tap: "hgtap2", mac: "02:68:67:00:00:02"))
        #expect(commands.log == [
            "ip link show hgbr0",
            "ip link add name hgbr0 type bridge",
            "ip addr add 172.31.250.1/24 dev hgbr0",
            "ip link set hgbr0 up",
            "nft delete table ip hydrangea_microvm",
            "nft add table ip hydrangea_microvm",
            "nft add chain ip hydrangea_microvm postrouting { type nat hook postrouting priority 100 ; }",
            "nft add rule ip hydrangea_microvm postrouting ip saddr 172.31.250.0/24 oifname != hgbr0 masquerade",
            "sysctl -w net.ipv4.ip_forward=1",
            "ip tuntap add dev hgtap2 mode tap user 998",
            "ip link set hgtap2 master hgbr0",
            "ip link set hgtap2 up",
        ])
        let second = try await network.attach("box2")
        #expect(second.interface.ipv4Address.description == "172.31.250.3/24")
        #expect(commands.log.filter { $0.contains("type bridge") }.count == 1)
        await network.detach("box1")
        #expect(commands.log.last == "ip link del hgtap2")
        let third = try await network.attach("box3")
        #expect(third.interface.ipv4Address.description == "172.31.250.2/24")
        await network.reset()
        let teardown = Array(commands.log.suffix(4))
        #expect(Set(teardown.prefix(2)) == ["ip link del hgtap2", "ip link del hgtap3"])
        #expect(teardown.suffix(2) == ["nft delete table ip hydrangea_microvm", "ip link del hgbr0"])
    }

    @Test("a TAP that cannot be created is an actionable error and leaves no lease")
    func failure() async throws {
        let commands = FakeCommands()
        commands.failing["ip tuntap add"] = 2
        let network = MicroVMBridgeNetwork(commands: commands)
        await #expect(throws: MicroVMError.self) { try await network.attach("box1") }
        commands.failing["ip tuntap add"] = nil
        let attached = try await network.attach("box1")
        #expect(attached.interface.ipv4Address.description == "172.31.250.2/24")
    }
}

@Suite("Rung 1 on the ladder")
struct MicroVMLadderTests {
    func rung(_ binaries: CloudHypervisorBinaries) async throws -> (MicroVMRung, MicroVMFixture) {
        let fixture = try await MicroVMFixture()
        return (MicroVMRung(engine: fixture.engine, binaries: binaries, kvmDevice: nil), fixture)
    }

    @Test("usable /dev/kvm, an engine in the slot and its binaries installed: rung 1, the engine's offers")
    func microVM() async throws {
        let (rung, _) = try await rung(CloudHypervisorBinaries(cloudHypervisor: "/bin/sh", virtiofsd: "/bin/sh", unshare: "/bin/sh"))
        let probe = LinuxHostProbe(view: FakeLinuxHost.stockHost().withKVM(), microVM: rung)
        let report = probe.report()
        #expect(report.rung == .microVM)
        #expect(report.skipped.isEmpty)
        let profile = await probe.profile()
        #expect(profile.offers.contains { $0.workspaceClass == .sessionContainer && $0.engine == .linuxCloudHypervisor })
    }

    @Test("usable /dev/kvm but no cloud-hypervisor: rung 1 is skipped with the install advice")
    func missingVMM() async throws {
        let (rung, _) = try await rung(CloudHypervisorBinaries(cloudHypervisor: "/nonexistent/cloud-hypervisor", virtiofsd: "/bin/sh"))
        let report = LinuxHostProbe(view: FakeLinuxHost.stockHost().withKVM(), microVM: rung).report()
        #expect(report.rung == .shellOnly)
        #expect(report.skipped[.microVM]?.contains("cloud-hypervisor is not installed") == true)
    }

    @Test("no /dev/kvm: the KVM reason wins, the slot is not consulted")
    func noKVM() async throws {
        let (rung, _) = try await rung(CloudHypervisorBinaries(cloudHypervisor: "/bin/sh", virtiofsd: "/bin/sh", unshare: "/bin/sh"))
        let report = LinuxHostProbe(view: FakeLinuxHost.stockHost(), microVM: rung).report()
        #expect(report.rung == .shellOnly)
        #expect(report.skipped[.microVM] == LinuxKVMStatus.absent.reason)
    }

    @Test("a device that does not answer KVM_GET_API_VERSION is reported by the KVM probe, not the rung")
    func apiVersion() {
        #expect(MicroVMRung.kvmAPIVersion(device: "/dev/null") == nil)
        #expect(MicroVMRung.kvmAPIVersion(device: "/nonexistent/kvm") == nil)
    }
}
#endif
