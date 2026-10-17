#if os(Linux)
import Containerization
import ContainerizationOCI
import Foundation
import Glibc
import GRPCCore
import GRPCNIOTransportHTTP2
@testable import HydrangeaWorkspacesLinux

// A stand-in for cloud-hypervisor that speaks the subset of its REST API the microVM engine uses
// (HTTP/1.1 on the `--api-socket` Unix socket), backs the VM's hybrid-vsock device socket after
// `vm.boot`, and answers the guest agent's port with a gRPC vminitd stand-in. So the vendored
// LinuxContainer, LinuxProcess, the Vminitd client, the socket relays and the gate RPCs all run for
// real against it, with no KVM.

typealias V3 = Com_Apple_Containerization_Sandbox_V3_SandboxContext

/// A Unix-socket server whose every connection runs `handler` on its own thread; the handler owns
/// the descriptor.
final class FakeUnixServer: @unchecked Sendable {
    let path: String
    private let fd: Int32
    private let lock = NSLock()
    private var stopped = false

    init(path: String, handler: @escaping @Sendable (Int32) -> Void) throws {
        unlink(path)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        var (address, length) = try UnixSocket.address(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard fd >= 0, bound == 0, listen(fd, 64) == 0 else {
            throw MicroVMError.launch("fake server \(path): \(UnixSocket.errnoText())")
        }
        self.path = path
        self.fd = fd
        let thread = Thread { [self] in
            while true {
                let connection = accept(fd, nil, nil)
                if connection < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if lock.withLock({ stopped }) {
                    close(connection)
                    return
                }
                let worker = Thread { handler(connection) }
                worker.start()
            }
        }
        thread.start()
    }

    func stop() {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return }
        shutdown(fd, Int32(SHUT_RDWR))
        close(fd)
        unlink(path)
    }

    deinit { stop() }
}

/// Copy `from` to `to` until EOF, then half-close `to`.
func fakePump(_ from: Int32, _ to: Int32) {
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = read(from, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        if count <= 0 { break }
        var offset = 0
        while offset < count {
            let written = buffer.withUnsafeBytes { send(to, $0.baseAddress! + offset, count - offset, Int32(MSG_NOSIGNAL)) }
            if written <= 0 { return }
            offset += written
        }
    }
    shutdown(to, Int32(SHUT_WR))
}

/// A fake child process (the VMM or virtiofsd) the launcher hands back.
final class FakeChild: MicroVMChildProcess, @unchecked Sendable {
    let pid: Int32
    private let lock = NSLock()
    private var status: Int32?
    private let log: String
    private let onTerminate: @Sendable () -> Void

    init(pid: Int32, log: String = "", exited: Int32? = nil, onTerminate: @escaping @Sendable () -> Void = {}) {
        self.pid = pid
        self.log = log
        self.status = exited
        self.onTerminate = onTerminate
    }

    var exitStatus: Int32? { lock.withLock { status } }
    func logTail() -> String { log }
    func exit(_ code: Int32) { lock.withLock { if status == nil { status = code } } }

    func terminate(grace: Duration) async {
        guard exitStatus == nil else { return }
        onTerminate()
        exit(143)
    }
}

/// The launcher: a fake VMM per `launchVMM`, a fake share daemon per `launchVirtioFS`.
final class FakeCloudHypervisor: CloudHypervisorLauncher, @unchecked Sendable {
    let directory: String
    let vminitd: FakeVminitd
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _configs: [CloudHypervisorVMConfig] = []
    private var _plans: [VirtioFSPlan] = []
    private var _added: [VirtioFSShare] = []
    private var _removed: [VirtioFSShare] = []
    private var servers: [FakeUnixServer] = []
    private var guest: FakeUnixServer?
    private var nextPID: Int32 = 4000
    /// Make the VMM exit at once with cloud-hypervisor v54.0's own no-KVM output.
    var hypervisorUnavailable = false
    /// Make `vm.boot` answer 500 with this body.
    var bootError: String?

    init(directory: String) async throws {
        self.directory = directory
        self.vminitd = try await FakeVminitd(socket: directory + "/agent.sock")
    }

    var calls: [String] { lock.withLock { _calls } }
    var configs: [CloudHypervisorVMConfig] { lock.withLock { _configs } }
    var plans: [VirtioFSPlan] { lock.withLock { _plans } }
    var addedShares: [VirtioFSShare] { lock.withLock { _added } }
    var removedShares: [VirtioFSShare] { lock.withLock { _removed } }

    private func record(_ call: String) { lock.withLock { _calls.append(call) } }

    private func pid() -> Int32 {
        lock.withLock {
            nextPID += 1
            return nextPID
        }
    }

    static let noKVMOutput = """
        cloud-hypervisor:   0.000031s: <main> ERROR:/project/cloud-hypervisor/src/lib.rs:24 -- Fatal error: CreateHypervisor(HypervisorCreate(no supported hypervisor))
        Error: Cloud Hypervisor exited with the following chain of errors:
          0: Failed to open hypervisor interface (is hypervisor interface available?)
          1: Failed to create the hypervisor
          2: no supported hypervisor
        """

    func launchVMM(apiSocket: String, log: String) throws -> any MicroVMChildProcess {
        record("launch vmm")
        if hypervisorUnavailable {
            return FakeChild(pid: pid(), log: Self.noKVMOutput, exited: 1)
        }
        let box = ServerBox()
        let child = FakeChild(pid: pid()) { [self] in
            box.server?.stop()
            stopGuest()
        }
        let server = try FakeUnixServer(path: apiSocket) { [self] fd in
            defer { close(fd) }
            guard let (method, endpoint, body) = Self.readRequest(fd) else { return }
            let (code, response) = handle(method, endpoint, body, child: child)
            if endpoint == "vmm.shutdown" { box.server?.stop() }
            let reason = code < 300 ? "OK" : "Internal Server Error"
            var head = "HTTP/1.1 \(code) \(reason)\r\nServer: Cloud Hypervisor API\r\nConnection: keep-alive\r\n"
            if !response.isEmpty || code == 200 {
                head += "Content-Type: application/json\r\nContent-Length: \(response.utf8.count)\r\n"
            }
            try? UnixSocket.writeAll(fd, Data((head + "\r\n" + response).utf8))
        }
        box.server = server
        lock.withLock { servers.append(server) }
        return child
    }

    final class ServerBox: @unchecked Sendable {
        var server: FakeUnixServer?
    }

    private func handle(_ method: String, _ endpoint: String, _ body: Data, child: FakeChild) -> (Int, String) {
        record("\(method) \(endpoint)")
        switch (method, endpoint) {
        case ("GET", "vmm.ping"):
            return (200, #"{"build_version":"fake","version":"v54.0-fake","pid":\#(child.pid),"features":[]}"#)
        case ("PUT", "vm.create"):
            guard let config = try? JSONDecoder().decode(CloudHypervisorVMConfig.self, from: body) else {
                return (400, "Error: unparseable VmConfig")
            }
            lock.withLock { _configs.append(config) }
            return (204, "")
        case ("PUT", "vm.boot"):
            if let bootError { return (500, bootError) }
            guard let socket = configs.last?.vsock?.socket else { return (500, "Error: no vsock device") }
            do {
                try startGuest(device: socket)
            } catch {
                return (500, "Error: \(error)")
            }
            return (204, "")
        case ("GET", "vm.info"):
            return (200, #"{"state":"\#(guestRunning ? "Running" : "Created")","memory_actual_size":0}"#)
        case ("PUT", "vm.shutdown"), ("PUT", "vm.delete"):
            stopGuest()
            return (204, "")
        case ("PUT", "vmm.shutdown"):
            stopGuest()
            child.exit(0)
            return (204, "")
        case ("PUT", "vm.pause"), ("PUT", "vm.resume"):
            return (204, "")
        default:
            return (404, "")
        }
    }

    private var guestRunning: Bool { lock.withLock { guest != nil } }

    /// The VM's vsock device: `CONNECT 1024` is relayed to the fake vminitd; nothing else listens.
    private func startGuest(device: String) throws {
        vminitd.deviceSocket = device
        let agent = vminitd.socket
        let server = try FakeUnixServer(path: device) { fd in
            var line = Data()
            var byte: UInt8 = 0
            while recv(fd, &byte, 1, 0) == 1, byte != 0x0A { line.append(byte) }
            let request = String(decoding: line, as: UTF8.self)
            guard request == "CONNECT \(Vminitd.port)", let upstream = try? UnixSocket.connect(agent, timeout: .seconds(5))
            else {
                close(fd)
                return
            }
            UnixSocket.clearTimeout(upstream)
            _ = try? UnixSocket.writeAll(fd, Data("OK 1073741824\n".utf8))
            let back = Thread { fakePump(upstream, fd) }
            back.start()
            fakePump(fd, upstream)
            while !back.isFinished { usleep(1000) }
            close(upstream)
            close(fd)
        }
        lock.withLock { guest = server }
    }

    private func stopGuest() {
        let server = lock.withLock {
            defer { guest = nil }
            return guest
        }
        server?.stop()
        vminitd.killAll(signal: SIGKILL)
    }

    func launchVirtioFS(_ plan: VirtioFSPlan) throws -> any MicroVMChildProcess {
        record("launch virtiofsd")
        lock.withLock { _plans.append(plan) }
        _ = FileManager.default.createFile(atPath: plan.socket, contents: nil)
        return FakeChild(pid: pid()) { unlink(plan.socket) }
    }

    func addShare(_ share: VirtioFSShare, to daemon: any MicroVMChildProcess, plan: VirtioFSPlan) -> Bool {
        lock.withLock { _added.append(share) }
        return true
    }

    func removeShare(_ share: VirtioFSShare, from daemon: any MicroVMChildProcess, plan: VirtioFSPlan) {
        lock.withLock { _removed.append(share) }
    }

    /// One HTTP request: method, endpoint under `/api/v1/`, body.
    static func readRequest(_ fd: Int32) -> (String, String, Data)? {
        var buffer = Data()
        var end: Range<Data.Index>?
        while end == nil {
            guard let chunk = try? UnixSocket.readSome(fd), !chunk.isEmpty else { return nil }
            buffer.append(chunk)
            end = buffer.range(of: Data("\r\n\r\n".utf8))
        }
        let head = String(decoding: buffer[..<end!.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = head[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        let length = head.dropFirst().compactMap { line -> Int? in
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespaces))
        }.first ?? 0
        var body = Data(buffer[end!.upperBound...])
        while body.count < length {
            guard let chunk = try? UnixSocket.readSome(fd), !chunk.isEmpty else { break }
            body.append(chunk)
        }
        return (String(start[0]), String(start[1].replacingOccurrences(of: "/api/v1/", with: "")), body)
    }
}

/// A guest process in the fake vminitd: its argv, the stdio connections it dialed back to the host
/// over hybrid vsock, and its exit.
final class FakeGuestProcess: @unchecked Sendable {
    let id: String
    let containerID: String
    let arguments: [String]
    let user: UInt32
    var noNewPrivileges = false
    var effectiveCapabilities: [String] = []
    var mountDestinations: [String] = []
    var stdin: Int32 = -1
    var stdout: Int32 = -1
    var stderr: Int32 = -1
    private let lock = NSLock()
    private var status: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    init(id: String, containerID: String, arguments: [String], user: UInt32) {
        self.id = id
        self.containerID = containerID
        self.arguments = arguments
        self.user = user
    }

    var exitStatus: Int32? { lock.withLock { status } }

    func exit(_ code: Int32) {
        let pending: [CheckedContinuation<Int32, Never>]? = lock.withLock {
            guard status == nil else { return nil }
            status = code
            defer { waiters = [] }
            return waiters
        }
        guard let pending else { return }
        for fd in [stdout, stderr] where fd >= 0 { shutdown(fd, Int32(SHUT_RDWR)) }
        pending.forEach { $0.resume(returning: code) }
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { continuation in
            let done: Int32? = lock.withLock {
                if let status { return status }
                waiters.append(continuation)
                return nil
            }
            if let done { continuation.resume(returning: done) }
        }
    }

    func write(_ text: String, to fd: Int32) {
        guard fd >= 0 else { return }
        _ = try? UnixSocket.writeAll(fd, Data(text.utf8))
    }

    /// The fake userland: `echo`, `cat` (stdin to stdout), `fail <code>` (to stderr), `whoami`;
    /// the container's init (id == container id) runs until killed; anything else exits 0.
    func run() {
        guard id != containerID else { return }
        switch arguments.first {
        case "echo":
            write(arguments.dropFirst().joined(separator: " ") + "\n", to: stdout)
            exit(0)
        case "cat":
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stdin >= 0 {
                let count = read(stdin, &buffer, buffer.count)
                if count <= 0 { break }
                _ = buffer.withUnsafeBytes { send(stdout, $0.baseAddress!, count, Int32(MSG_NOSIGNAL)) }
            }
            exit(0)
        case "fail":
            write("boom\n", to: stderr)
            exit(Int32(arguments.dropFirst().first ?? "1") ?? 1)
        case "whoami":
            write("uid=\(user)\n", to: stdout)
            exit(0)
        default:
            exit(0)
        }
    }
}

/// The guest agent: a gRPC SandboxContext server on a Unix socket, reached through the fake vsock
/// device's port 1024. It records what the host asked for.
final class FakeVminitd: V3.SimpleServiceProtocol, @unchecked Sendable {
    let socket: String
    private let lock = NSLock()
    private var server: GRPCServer<HTTP2ServerTransport.Posix>?
    private var _deviceSocket = ""
    private var processes: [String: FakeGuestProcess] = [:]
    private var _calls: [String] = []
    private var _policies: [V3_SetGatePolicyRequest] = []
    private var _relays: [(port: UInt32, guestPath: String)] = []
    private var nextPID: Int32 = 100
    private var cpuUsec: UInt64 = 1_000_000

    init(socket: String) async throws {
        self.socket = socket
        unlink(socket)
        let server = GRPCServer(
            transport: HTTP2ServerTransport.Posix(
                address: .unixDomainSocket(path: socket), transportSecurity: .plaintext),
            services: [self])
        self.server = server
        Task { try? await server.serve() }
        _ = try await server.listeningAddress
    }

    func shutdown() { server?.beginGracefulShutdown() }

    var deviceSocket: String {
        get { lock.withLock { _deviceSocket } }
        set { lock.withLock { _deviceSocket = newValue } }
    }

    var calls: [String] { lock.withLock { _calls } }
    var policies: [V3_SetGatePolicyRequest] { lock.withLock { _policies } }
    var relays: [(port: UInt32, guestPath: String)] { lock.withLock { _relays } }
    func process(_ id: String) -> FakeGuestProcess? { lock.withLock { processes[id] } }
    var processIDs: [String] { lock.withLock { processes.keys.sorted() } }

    private func record(_ call: String) { lock.withLock { _calls.append(call) } }

    func killAll(signal: Int32) {
        for process in lock.withLock({ Array(processes.values) }) { process.exit(128 + signal) }
    }

    /// A guest connection to host vsock `port`, as the guest kernel makes it under hybrid vsock.
    func dialHost(port: UInt32) -> Int32 {
        (try? UnixSocket.connect(HybridVsock.listenerPath(device: deviceSocket, port: port), timeout: .seconds(3))) ?? -1
    }

    // MARK: Process RPCs

    func createProcess(request: V3_CreateProcessRequest, context: ServerContext) async throws -> V3_CreateProcessResponse {
        record("createProcess \(request.id)")
        let spec = try JSONDecoder().decode(ContainerizationOCI.Spec.self, from: request.configuration)
        let process = FakeGuestProcess(
            id: request.id, containerID: request.containerID, arguments: spec.process?.args ?? [],
            user: spec.process?.user.uid ?? 0)
        process.noNewPrivileges = spec.process?.noNewPrivileges ?? false
        process.effectiveCapabilities = spec.process?.capabilities?.effective ?? []
        process.mountDestinations = spec.mounts.map(\.destination)
        if request.hasStdin { process.stdin = dialHost(port: request.stdin) }
        if request.hasStdout { process.stdout = dialHost(port: request.stdout) }
        if request.hasStderr { process.stderr = dialHost(port: request.stderr) }
        lock.withLock { processes[request.id] = process }
        return .init()
    }

    func startProcess(request: V3_StartProcessRequest, context: ServerContext) async throws -> V3_StartProcessResponse {
        record("startProcess \(request.id)")
        guard let process = process(request.id) else { throw RPCError(code: .notFound, message: request.id) }
        let thread = Thread { process.run() }
        thread.start()
        return .with {
            $0.pid = lock.withLock {
                nextPID += 1
                return nextPID
            }
        }
    }

    func waitProcess(request: V3_WaitProcessRequest, context: ServerContext) async throws -> V3_WaitProcessResponse {
        guard let process = process(request.id) else { throw RPCError(code: .notFound, message: request.id) }
        let code = await process.wait()
        return .with { $0.exitCode = code }
    }

    func killProcess(request: V3_KillProcessRequest, context: ServerContext) async throws -> V3_KillProcessResponse {
        record("killProcess \(request.id) \(request.signal)")
        process(request.id)?.exit(128 + request.signal)
        return .init()
    }

    func kill(request: V3_KillRequest, context: ServerContext) async throws -> V3_KillResponse {
        record("kill \(request.pid) \(request.signal)")
        if request.pid == -1 { killAll(signal: request.signal) }
        return .init()
    }

    func deleteProcess(request: V3_DeleteProcessRequest, context: ServerContext) async throws -> V3_DeleteProcessResponse {
        record("deleteProcess \(request.id)")
        if let process = lock.withLock({ processes.removeValue(forKey: request.id) }) {
            for fd in [process.stdin, process.stdout, process.stderr] where fd >= 0 { close(fd) }
        }
        return .init()
    }

    func closeProcessStdin(request: V3_CloseProcessStdinRequest, context: ServerContext) async throws -> V3_CloseProcessStdinResponse {
        if let process = process(request.id), process.stdin >= 0 { Glibc.shutdown(process.stdin, Int32(SHUT_RDWR)) }
        return .init()
    }

    func containerStatistics(request: V3_ContainerStatisticsRequest, context: ServerContext) async throws -> V3_ContainerStatisticsResponse {
        let usage = lock.withLock {
            cpuUsec += 100_000
            return cpuUsec
        }
        return .with {
            $0.containers = request.containerIds.map { id in
                .with {
                    $0.containerID = id
                    $0.memory = .with {
                        $0.usageBytes = 100 << 20
                        $0.limitBytes = 1 << 30
                    }
                    $0.cpu = .with { $0.usageUsec = usage }
                    $0.memoryEvents = .with { $0.oomKill = 2 }
                }
            }
        }
    }

    // MARK: Relays and gate

    func proxyVsock(request: V3_ProxyVsockRequest, context: ServerContext) async throws -> V3_ProxyVsockResponse {
        record("proxyVsock \(request.vsockPort) \(request.guestPath)")
        lock.withLock { _relays.append((request.vsockPort, request.guestPath)) }
        return .init()
    }

    func stopVsockProxy(request: V3_StopVsockProxyRequest, context: ServerContext) async throws -> V3_StopVsockProxyResponse {
        record("stopVsockProxy")
        return .init()
    }

    func setGatePolicy(request: V3_SetGatePolicyRequest, context: ServerContext) async throws -> V3_SetGatePolicyResponse {
        lock.withLock { _policies.append(request) }
        return .with {
            $0.supported = true
            $0.registeredSubjects = UInt32(Set(request.rules.map(\.subjectID)).count)
            $0.mode = request.hasMode ? request.mode : "observe"
        }
    }

    func gateEvents(request: V3_GateEventsRequest, response: RPCWriter<V3_GateEventsResponse>, context: ServerContext) async throws {
        try await response.write(.with {
            $0.events = [
                .with {
                    $0.seq = 1
                    $0.subjectID = 7
                    $0.cgroupID = 42
                    $0.pid = 300
                    $0.type = .write
                    $0.action = .wouldDeny
                    $0.aux = 3
                    $0.comm = "touch"
                    $0.path = "/etc/forbidden"
                },
            ]
        })
    }

    // MARK: Everything else succeeds

    func mount(request: V3_MountRequest, context: ServerContext) async throws -> V3_MountResponse {
        record("mount \(request.type) \(request.source) \(request.destination)")
        return .init()
    }
    func umount(request: V3_UmountRequest, context: ServerContext) async throws -> V3_UmountResponse { .init() }
    func setenv(request: V3_SetenvRequest, context: ServerContext) async throws -> V3_SetenvResponse { .init() }
    func getenv(request: V3_GetenvRequest, context: ServerContext) async throws -> V3_GetenvResponse { .init() }
    func mkdir(request: V3_MkdirRequest, context: ServerContext) async throws -> V3_MkdirResponse { .init() }
    func sysctl(request: V3_SysctlRequest, context: ServerContext) async throws -> V3_SysctlResponse { .init() }
    func setTime(request: V3_SetTimeRequest, context: ServerContext) async throws -> V3_SetTimeResponse { .init() }
    func setupEmulator(request: V3_SetupEmulatorRequest, context: ServerContext) async throws -> V3_SetupEmulatorResponse { .init() }
    func writeFile(request: V3_WriteFileRequest, context: ServerContext) async throws -> V3_WriteFileResponse { .init() }
    func copy(request: V3_CopyRequest, response: RPCWriter<V3_CopyResponse>, context: ServerContext) async throws {}
    func stat(request: V3_StatRequest, context: ServerContext) async throws -> V3_StatResponse { .init() }
    func filesystemOperation(request: V3_FilesystemOperationRequest, context: ServerContext) async throws -> V3_FilesystemOperationResponse { .init() }
    func resizeProcess(request: V3_ResizeProcessRequest, context: ServerContext) async throws -> V3_ResizeProcessResponse { .init() }
    func ipLinkSet(request: V3_IpLinkSetRequest, context: ServerContext) async throws -> V3_IpLinkSetResponse { .init() }
    func ipAddrAdd(request: V3_IpAddrAddRequest, context: ServerContext) async throws -> V3_IpAddrAddResponse {
        record("ipAddrAdd \(request.interface) \(request.ipv4Address)")
        return .init()
    }
    func ipRouteAddLink(request: V3_IpRouteAddLinkRequest, context: ServerContext) async throws -> V3_IpRouteAddLinkResponse { .init() }
    func ipRouteAddDefault(request: V3_IpRouteAddDefaultRequest, context: ServerContext) async throws -> V3_IpRouteAddDefaultResponse { .init() }
    func configureDns(request: V3_ConfigureDnsRequest, context: ServerContext) async throws -> V3_ConfigureDnsResponse {
        record("configureDns \(request.nameservers.joined(separator: ","))")
        return .init()
    }
    func configureHosts(request: V3_ConfigureHostsRequest, context: ServerContext) async throws -> V3_ConfigureHostsResponse { .init() }
    func sync(request: V3_SyncRequest, context: ServerContext) async throws -> V3_SyncResponse { .init() }
}

// The generated message types, by their short proto names.
typealias V3_CreateProcessRequest = Com_Apple_Containerization_Sandbox_V3_CreateProcessRequest
typealias V3_CreateProcessResponse = Com_Apple_Containerization_Sandbox_V3_CreateProcessResponse
typealias V3_StartProcessRequest = Com_Apple_Containerization_Sandbox_V3_StartProcessRequest
typealias V3_StartProcessResponse = Com_Apple_Containerization_Sandbox_V3_StartProcessResponse
typealias V3_WaitProcessRequest = Com_Apple_Containerization_Sandbox_V3_WaitProcessRequest
typealias V3_WaitProcessResponse = Com_Apple_Containerization_Sandbox_V3_WaitProcessResponse
typealias V3_KillProcessRequest = Com_Apple_Containerization_Sandbox_V3_KillProcessRequest
typealias V3_KillProcessResponse = Com_Apple_Containerization_Sandbox_V3_KillProcessResponse
typealias V3_KillRequest = Com_Apple_Containerization_Sandbox_V3_KillRequest
typealias V3_KillResponse = Com_Apple_Containerization_Sandbox_V3_KillResponse
typealias V3_DeleteProcessRequest = Com_Apple_Containerization_Sandbox_V3_DeleteProcessRequest
typealias V3_DeleteProcessResponse = Com_Apple_Containerization_Sandbox_V3_DeleteProcessResponse
typealias V3_CloseProcessStdinRequest = Com_Apple_Containerization_Sandbox_V3_CloseProcessStdinRequest
typealias V3_CloseProcessStdinResponse = Com_Apple_Containerization_Sandbox_V3_CloseProcessStdinResponse
typealias V3_ContainerStatisticsRequest = Com_Apple_Containerization_Sandbox_V3_ContainerStatisticsRequest
typealias V3_ContainerStatisticsResponse = Com_Apple_Containerization_Sandbox_V3_ContainerStatisticsResponse
typealias V3_ProxyVsockRequest = Com_Apple_Containerization_Sandbox_V3_ProxyVsockRequest
typealias V3_ProxyVsockResponse = Com_Apple_Containerization_Sandbox_V3_ProxyVsockResponse
typealias V3_StopVsockProxyRequest = Com_Apple_Containerization_Sandbox_V3_StopVsockProxyRequest
typealias V3_StopVsockProxyResponse = Com_Apple_Containerization_Sandbox_V3_StopVsockProxyResponse
typealias V3_SetGatePolicyRequest = Com_Apple_Containerization_Sandbox_V3_SetGatePolicyRequest
typealias V3_SetGatePolicyResponse = Com_Apple_Containerization_Sandbox_V3_SetGatePolicyResponse
typealias V3_GateEventsRequest = Com_Apple_Containerization_Sandbox_V3_GateEventsRequest
typealias V3_GateEventsResponse = Com_Apple_Containerization_Sandbox_V3_GateEventsResponse
typealias V3_MountRequest = Com_Apple_Containerization_Sandbox_V3_MountRequest
typealias V3_MountResponse = Com_Apple_Containerization_Sandbox_V3_MountResponse
typealias V3_UmountRequest = Com_Apple_Containerization_Sandbox_V3_UmountRequest
typealias V3_UmountResponse = Com_Apple_Containerization_Sandbox_V3_UmountResponse
typealias V3_SetenvRequest = Com_Apple_Containerization_Sandbox_V3_SetenvRequest
typealias V3_SetenvResponse = Com_Apple_Containerization_Sandbox_V3_SetenvResponse
typealias V3_GetenvRequest = Com_Apple_Containerization_Sandbox_V3_GetenvRequest
typealias V3_GetenvResponse = Com_Apple_Containerization_Sandbox_V3_GetenvResponse
typealias V3_MkdirRequest = Com_Apple_Containerization_Sandbox_V3_MkdirRequest
typealias V3_MkdirResponse = Com_Apple_Containerization_Sandbox_V3_MkdirResponse
typealias V3_SysctlRequest = Com_Apple_Containerization_Sandbox_V3_SysctlRequest
typealias V3_SysctlResponse = Com_Apple_Containerization_Sandbox_V3_SysctlResponse
typealias V3_SetTimeRequest = Com_Apple_Containerization_Sandbox_V3_SetTimeRequest
typealias V3_SetTimeResponse = Com_Apple_Containerization_Sandbox_V3_SetTimeResponse
typealias V3_SetupEmulatorRequest = Com_Apple_Containerization_Sandbox_V3_SetupEmulatorRequest
typealias V3_SetupEmulatorResponse = Com_Apple_Containerization_Sandbox_V3_SetupEmulatorResponse
typealias V3_WriteFileRequest = Com_Apple_Containerization_Sandbox_V3_WriteFileRequest
typealias V3_WriteFileResponse = Com_Apple_Containerization_Sandbox_V3_WriteFileResponse
typealias V3_CopyRequest = Com_Apple_Containerization_Sandbox_V3_CopyRequest
typealias V3_CopyResponse = Com_Apple_Containerization_Sandbox_V3_CopyResponse
typealias V3_StatRequest = Com_Apple_Containerization_Sandbox_V3_StatRequest
typealias V3_StatResponse = Com_Apple_Containerization_Sandbox_V3_StatResponse
typealias V3_FilesystemOperationRequest = Com_Apple_Containerization_Sandbox_V3_FilesystemOperationRequest
typealias V3_FilesystemOperationResponse = Com_Apple_Containerization_Sandbox_V3_FilesystemOperationResponse
typealias V3_ResizeProcessRequest = Com_Apple_Containerization_Sandbox_V3_ResizeProcessRequest
typealias V3_ResizeProcessResponse = Com_Apple_Containerization_Sandbox_V3_ResizeProcessResponse
typealias V3_IpLinkSetRequest = Com_Apple_Containerization_Sandbox_V3_IpLinkSetRequest
typealias V3_IpLinkSetResponse = Com_Apple_Containerization_Sandbox_V3_IpLinkSetResponse
typealias V3_IpAddrAddRequest = Com_Apple_Containerization_Sandbox_V3_IpAddrAddRequest
typealias V3_IpAddrAddResponse = Com_Apple_Containerization_Sandbox_V3_IpAddrAddResponse
typealias V3_IpRouteAddLinkRequest = Com_Apple_Containerization_Sandbox_V3_IpRouteAddLinkRequest
typealias V3_IpRouteAddLinkResponse = Com_Apple_Containerization_Sandbox_V3_IpRouteAddLinkResponse
typealias V3_IpRouteAddDefaultRequest = Com_Apple_Containerization_Sandbox_V3_IpRouteAddDefaultRequest
typealias V3_IpRouteAddDefaultResponse = Com_Apple_Containerization_Sandbox_V3_IpRouteAddDefaultResponse
typealias V3_ConfigureDnsRequest = Com_Apple_Containerization_Sandbox_V3_ConfigureDnsRequest
typealias V3_ConfigureDnsResponse = Com_Apple_Containerization_Sandbox_V3_ConfigureDnsResponse
typealias V3_ConfigureHostsRequest = Com_Apple_Containerization_Sandbox_V3_ConfigureHostsRequest
typealias V3_ConfigureHostsResponse = Com_Apple_Containerization_Sandbox_V3_ConfigureHostsResponse
typealias V3_SyncRequest = Com_Apple_Containerization_Sandbox_V3_SyncRequest
typealias V3_SyncResponse = Com_Apple_Containerization_Sandbox_V3_SyncResponse
#endif
