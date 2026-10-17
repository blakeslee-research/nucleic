//===----------------------------------------------------------------------===//
// Copyright © 2025-2026 Apple Inc. and the Containerization project authors.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//   https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//===----------------------------------------------------------------------===//

import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import ContainerizationOS
import Foundation
import GRPCCore
import GRPCNIOTransportCore
import NIOCore
import NIOPosix

/// A remote connection into the vminitd Linux guest agent via a port (vsock).
/// Used to modify the runtime environment of the Linux sandbox.
public struct Vminitd: Sendable {
    // Default vsock port that the agent and client use.
    public static let port: UInt32 = 1024

    let client: Com_Apple_Containerization_Sandbox_V3_SandboxContext.Client<HTTP2ClientTransport.WrappedChannel>
    public let grpcClient: GRPCClient<HTTP2ClientTransport.WrappedChannel>
    private let connectionTask: Task<Void, Error>
    private let deadlinePolicy: DeadlinePolicy

    public init(
        connection: FileHandle,
        group: any EventLoopGroup,
        deadlinePolicy: DeadlinePolicy = .standard
    ) async throws {
        // Configure the gRPC pipeline from inside the channel initializer — before the channel
        // becomes active — so no early server frames (e.g. SETTINGS) are dropped. `configure` is
        // supplied by `wrapping(config:serviceConfig:makeChannel:)` and must be called exactly once.
        let fd = connection.fileDescriptor
        let transport = try await HTTP2ClientTransport.WrappedChannel.wrapping(
            config: .defaults { $0.connection.maxIdleTime = nil }
        ) { configure in
            try await ClientBootstrap(group: group)
                .withConnectedSocket(fd) { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(HTTP2ConnectBufferingHandler())
                    }.flatMap { _ in
                        configure(channel)
                    }
                }
        }
        let grpcClient = GRPCClient(transport: transport)
        self.grpcClient = grpcClient
        self.client = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Client(wrapping: self.grpcClient)
        self.deadlinePolicy = deadlinePolicy
        // Not very structured concurrency friendly, but we'd need to expose a way on the protocol to "run" the
        // agent otherwise, which some agents might not even need.
        self.connectionTask = Task {
            try await grpcClient.runConnections()
        }
    }

    /// Close the connection to the guest agent.
    public func close() async throws {
        self.grpcClient.beginGracefulShutdown()
        let deadline = deadlinePolicy.deadline(for: .agentClose)
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await self.connectionTask.value
                }
                group.addTask {
                    try await ContinuousClock().sleep(until: deadline)
                    throw self.deadlinePolicy.timeoutError(for: .agentClose)
                }

                do {
                    _ = try await group.next()
                    group.cancelAll()
                } catch {
                    // Cancelling the task executing runConnections() is GRPCCore's force-shutdown
                    // API. It cancels in-flight RPCs and closes the underlying transport channel.
                    self.connectionTask.cancel()
                    group.cancelAll()
                    throw error
                }
            }
        } catch let error as ContainerizationError where error.code == .timeout {
            // The transport has already been force-shut down above. A bounded close has fulfilled
            // its cleanup contract even though graceful shutdown did not finish in time.
            return
        }
    }

    private func rpc<Result: Sendable>(
        operation: DeadlinePolicy.Operation,
        deadline: DeadlinePolicy.Deadline,
        _ call: @Sendable (GRPCCore.CallOptions) async throws -> Result
    ) async throws -> Result {
        try await deadlinePolicy.performGRPC(operation: operation, deadline: deadline, call)
    }
}

extension Vminitd: VirtualMachineAgent {
    /// Perform the standard guest setup necessary for vminitd to be able to
    /// run containers.
    public func standardSetup() async throws {
        try await up(name: "lo")

        try await setenv(key: "PATH", value: LinuxProcessConfiguration.defaultPath)

        // Vminitd mounts /proc, /sys, /sys/fs/cgroup and /run automatically.
        let mounts: [ContainerizationOCI.Mount] = [
            .init(type: "tmpfs", source: "tmpfs", destination: "/tmp"),
            .init(type: "devpts", source: "devpts", destination: "/dev/pts", options: ["gid=5", "mode=620", "ptmxmode=666"]),
        ]
        for mount in mounts {
            try await self.mount(mount)
        }
    }

    public func writeFile(path: String, data: Data, flags: WriteFileFlags, mode: UInt32) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_WriteFileRequest.with {
                $0.path = path
                $0.mode = mode
                $0.data = data
                $0.flags = .with {
                    $0.append = flags.append
                    $0.createIfMissing = flags.create
                    $0.createParentDirs = flags.createParentDirectories
                }
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.writeFile(request, options: options)
        }
    }

    /// Get statistics for containers. If `containerIDs` is empty returns stats for all containers
    /// in the guest. If `categories` is empty, all categories are returned.
    public func containerStatistics(containerIDs: [String], categories: StatCategory) async throws -> [ContainerStatistics] {
        let request = Com_Apple_Containerization_Sandbox_V3_ContainerStatisticsRequest.with {
                $0.containerIds = containerIDs
                $0.categories = categories.toProtoCategories()
            }
        let operation = DeadlinePolicy.Operation.statistics
        let response = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.containerStatistics(request, options: options)
        }

        return response.containers.map { protoStats in
            ContainerStatistics(
                id: protoStats.containerID,
                process: categories.contains(.process) && protoStats.hasProcess
                    ? .init(
                        current: protoStats.process.current,
                        limit: protoStats.process.limit
                    ) : nil,
                memory: categories.contains(.memory) && protoStats.hasMemory
                    ? .init(
                        usageBytes: protoStats.memory.usageBytes,
                        limitBytes: protoStats.memory.limitBytes,
                        swapUsageBytes: protoStats.memory.swapUsageBytes,
                        swapLimitBytes: protoStats.memory.swapLimitBytes,
                        cacheBytes: protoStats.memory.cacheBytes,
                        kernelStackBytes: protoStats.memory.kernelStackBytes,
                        slabBytes: protoStats.memory.slabBytes,
                        pageFaults: protoStats.memory.pageFaults,
                        majorPageFaults: protoStats.memory.majorPageFaults,
                        inactiveFile: protoStats.memory.inactiveFile,
                        anon: protoStats.memory.anon,
                        workingsetRefaultAnon: protoStats.memory.workingsetRefaultAnon,
                        workingsetRefaultFile: protoStats.memory.workingsetRefaultFile,
                        pgstealKswapd: protoStats.memory.pgstealKswapd,
                        pgstealDirect: protoStats.memory.pgstealDirect,
                        pgstealKhugepaged: protoStats.memory.pgstealKhugepaged
                    ) : nil,
                cpu: categories.contains(.cpu) && protoStats.hasCpu
                    ? .init(
                        usageUsec: protoStats.cpu.usageUsec,
                        userUsec: protoStats.cpu.userUsec,
                        systemUsec: protoStats.cpu.systemUsec,
                        throttlingPeriods: protoStats.cpu.throttlingPeriods,
                        throttledPeriods: protoStats.cpu.throttledPeriods,
                        throttledTimeUsec: protoStats.cpu.throttledTimeUsec
                    ) : nil,
                blockIO: categories.contains(.blockIO) && protoStats.hasBlockIo
                    ? .init(
                        devices: protoStats.blockIo.devices.map { device in
                            .init(
                                major: device.major,
                                minor: device.minor,
                                readBytes: device.readBytes,
                                writeBytes: device.writeBytes,
                                readOperations: device.readOperations,
                                writeOperations: device.writeOperations
                            )
                        }
                    ) : nil,
                networks: categories.contains(.network)
                    ? protoStats.networks.map { network in
                        ContainerStatistics.NetworkStatistics(
                            interface: network.interface,
                            receivedPackets: network.receivedPackets,
                            transmittedPackets: network.transmittedPackets,
                            receivedBytes: network.receivedBytes,
                            transmittedBytes: network.transmittedBytes,
                            receivedErrors: network.receivedErrors,
                            transmittedErrors: network.transmittedErrors
                        )
                    } : nil,
                memoryEvents: categories.contains(.memoryEvents) && protoStats.hasMemoryEvents
                    ? .init(
                        low: protoStats.memoryEvents.low,
                        high: protoStats.memoryEvents.high,
                        max: protoStats.memoryEvents.max,
                        oom: protoStats.memoryEvents.oom,
                        oomKill: protoStats.memoryEvents.oomKill
                    ) : nil
            )
        }
    }

    /// Mount a filesystem in the sandbox's environment.
    public func mount(_ mount: ContainerizationOCI.Mount) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_MountRequest.with {
                $0.type = mount.type
                $0.source = mount.source
                $0.destination = mount.destination
                $0.options = mount.options
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.mount(request, options: options)
        }
    }

    /// Unmount a filesystem in the sandbox's environment.
    public func umount(path: String, flags: Int32) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_UmountRequest.with {
                $0.path = path
                $0.flags = flags
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.umount(request, options: options)
        }
    }

    /// Create a directory inside the sandbox's environment.
    public func mkdir(path: String, all: Bool, perms: UInt32) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_MkdirRequest.with {
                $0.path = path
                $0.all = all
                $0.perms = perms
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.mkdir(request, options: options)
        }
    }

    /// Perform a filesystem operation on a path inside the sandbox's environment.
    public func filesystemOperation(operation: FilesystemOperation, path: String) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_FilesystemOperationRequest.with {
                $0.operation = operation.toProtoOperation()
                $0.path = path
            }
        let operationClass = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(
            operation: operationClass,
            deadline: deadlinePolicy.deadline(for: operationClass)
        ) { options in
            try await client.filesystemOperation(request, options: options)
        }
    }

    public func createProcess(
        id: String,
        containerID: String?,
        stdinPort: UInt32?,
        stdoutPort: UInt32?,
        stderrPort: UInt32?,
        ociRuntimePath: String?,
        configuration: ContainerizationOCI.Spec,
        options: Data?
    ) async throws {
        let enc = JSONEncoder()
        let request = try Com_Apple_Containerization_Sandbox_V3_CreateProcessRequest.with {
            $0.id = id
            if let stdinPort {
                $0.stdin = stdinPort
            }
            if let stdoutPort {
                $0.stdout = stdoutPort
            }
            if let stderrPort {
                $0.stderr = stderrPort
            }
            if let containerID {
                $0.containerID = containerID
            }
            if let ociRuntimePath {
                $0.ociRuntimePath = ociRuntimePath
            }
            $0.configuration = try enc.encode(configuration)
        }
        let operation = DeadlinePolicy.Operation.createProcess
        do {
            _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
                try await client.createProcess(request, options: options)
            }
        } catch let error as ContainerizationError where error.code == .timeout {
            cleanupTimedOutProcess(id: id, containerID: containerID, signalFirst: false)
            throw error
        }
    }

    @discardableResult
    public func startProcess(id: String, containerID: String?) async throws -> Int32 {
        let request = Com_Apple_Containerization_Sandbox_V3_StartProcessRequest.with {
            $0.id = id
            if let containerID {
                $0.containerID = containerID
            }
        }
        let operation = DeadlinePolicy.Operation.startProcess
        let resp: Com_Apple_Containerization_Sandbox_V3_StartProcessResponse
        do {
            resp = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
                try await client.startProcess(request, options: options)
            }
        } catch let error as ContainerizationError where error.code == .timeout {
            cleanupTimedOutProcess(id: id, containerID: containerID, signalFirst: true)
            throw error
        }
        return resp.pid
    }

    public func signalProcess(id: String, containerID: String?, signal: Int32) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_KillProcessRequest.with {
            $0.id = id
            $0.signal = signal
            if let containerID {
                $0.containerID = containerID
            }
        }
        let operation = DeadlinePolicy.Operation.processControl
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.killProcess(request, options: options)
        }
    }

    public func resizeProcess(id: String, containerID: String?, columns: UInt32, rows: UInt32) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_ResizeProcessRequest.with {
            if let containerID {
                $0.containerID = containerID
            }
            $0.id = id
            $0.columns = columns
            $0.rows = rows
        }
        let operation = DeadlinePolicy.Operation.processControl
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.resizeProcess(request, options: options)
        }
    }

    public func waitProcess(
        id: String,
        containerID: String?,
        timeoutInSeconds: Int64? = nil
    ) async throws -> ExitStatus {
        let request = Com_Apple_Containerization_Sandbox_V3_WaitProcessRequest.with {
            $0.id = id
            if let containerID {
                $0.containerID = containerID
            }
        }

        if let timeoutInSeconds {
            let operation = DeadlinePolicy.Operation.waitProcess
            let deadline = ContinuousClock().now.advanced(by: .seconds(timeoutInSeconds))
            do {
                let resp = try await rpc(operation: operation, deadline: deadline) { options in
                    try await client.waitProcess(request, options: options)
                }
                return ExitStatus(exitCode: resp.exitCode, exitedAt: resp.exitedAt.date)
            } catch let error as ContainerizationError where error.code == .timeout {
                throw ContainerizationError(
                    .timeout,
                    message: "failed to wait for process exit within timeout of \(timeoutInSeconds) seconds",
                    cause: error.cause
                )
            }
        }

        // Phase-2 exception, intentionally greppable: the guest's ManagedProcess.wait() does not
        // remove a stored continuation when an RPC is cancelled. Renewing bounded RPCs here would
        // leak one guest waiter per lease. Preserve the existing unbounded API until the guest gains
        // cancellation-aware waiter removal; explicit caller timeouts above are deadline-routed.
        let resp = try await client.waitProcess(request)
        return ExitStatus(exitCode: resp.exitCode, exitedAt: resp.exitedAt.date)
    }

    public func deleteProcess(id: String, containerID: String?) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_DeleteProcessRequest.with {
            $0.id = id
            if let containerID {
                $0.containerID = containerID
            }
        }
        let operation = DeadlinePolicy.Operation.deleteProcess
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.deleteProcess(request, options: options)
        }
    }

    public func closeProcessStdin(id: String, containerID: String?) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_CloseProcessStdinRequest.with {
            $0.id = id
            if let containerID {
                $0.containerID = containerID
            }
        }
        let operation = DeadlinePolicy.Operation.processControl
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.closeProcessStdin(request, options: options)
        }
    }

    /// The timed-out RPC has already been cancelled by gRPC. Reclaim any guest record which was
    /// committed immediately before cancellation won the race. Cleanup has its own bounded RPCs so
    /// the phase timeout can settle its caller without retaining an immortal cleanup task.
    private func cleanupTimedOutProcess(id: String, containerID: String?, signalFirst: Bool) {
        Task {
            if signalFirst {
                try? await self.signalProcess(id: id, containerID: containerID, signal: SIGKILL)
            }
            try? await self.deleteProcess(id: id, containerID: containerID)
            try? await self.close()
        }
    }

    public func up(name: String, mtu: UInt32? = nil) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_IpLinkSetRequest.with {
            $0.interface = name
            $0.up = true
            if let mtu { $0.mtu = mtu }
        }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.ipLinkSet(request, options: options)
        }
    }

    public func down(name: String) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_IpLinkSetRequest.with {
            $0.interface = name
            $0.up = false
        }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.ipLinkSet(request, options: options)
        }
    }

    /// Get an environment variable from the sandbox's environment.
    public func getenv(key: String) async throws -> String {
        let request = Com_Apple_Containerization_Sandbox_V3_GetenvRequest.with { $0.key = key }
        let operation = DeadlinePolicy.Operation.filesystem
        let response = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.getenv(request, options: options)
        }
        return response.value
    }

    /// Set an environment variable in the sandbox's environment.
    public func setenv(key: String, value: String) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_SetenvRequest.with {
            $0.key = key
            $0.value = value
        }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.setenv(request, options: options)
        }
    }
}

/// Vminitd specific rpcs.
extension Vminitd {
    /// Sets up an emulator in the guest.
    public func setupEmulator(binaryPath: String, configuration: Binfmt.Entry) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_SetupEmulatorRequest.with {
            $0.binaryPath = binaryPath
            $0.name = configuration.name
            $0.type = configuration.type
            $0.offset = configuration.offset
            $0.magic = configuration.magic
            $0.mask = configuration.mask
            $0.flags = configuration.flags
        }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.setupEmulator(request, options: options)
        }
    }

    /// Sets the guest time.
    public func setTime(sec: Int64, usec: Int32) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_SetTimeRequest.with {
            $0.sec = sec
            $0.usec = usec
        }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.setTime(request, options: options)
        }
    }

    /// Set the provided sysctls inside the Sandbox's environment.
    public func sysctl(settings: [String: String]) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_SysctlRequest.with {
            $0.settings = settings
        }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.sysctl(request, options: options)
        }
    }

    /// Add an IP address to the sandbox's network interfaces.
    public func addressAdd(name: String, address: InterfaceAddress) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_IpAddrAddRequest.with {
                $0.interface = name
                $0.ipv4Address = address.ipv4Address.description
                if let ipv6Address = address.ipv6Address {
                    $0.ipv6Address = ipv6Address.description
                }
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.ipAddrAdd(request, options: options)
        }
    }

    /// Add a link-scoped route in the sandbox's environment, used to install an
    /// on-link host route (a /32 for v4, /128 for v6) to a gateway that lives
    /// outside the interface's subnet so the kernel will accept the default route.
    /// `route.ipv4Destination`/`route.ipv6Destination` carry the
    /// gateway address; the wire format is a CIDR string with the per-family host prefix appended.
    public func routeAddLink(name: String, route: LinkRoute) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_IpRouteAddLinkRequest.with {
                $0.interface = name
                if let ipv4Destination = route.ipv4Destination {
                    $0.dstIpv4Addr = "\(ipv4Destination.description)/32"
                }
                if let ipv4Source = route.ipv4Source {
                    $0.srcIpv4Addr = ipv4Source.description
                }
                if let ipv6Destination = route.ipv6Destination {
                    $0.dstIpv6Addr = "\(ipv6Destination.description)/128"
                }
                if let ipv6Source = route.ipv6Source {
                    $0.srcIpv6Addr = ipv6Source.description
                }
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.ipRouteAddLink(request, options: options)
        }
    }

    /// Set the default route in the sandbox's environment.
    public func routeAddDefault(name: String, route: DefaultRoute) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_IpRouteAddDefaultRequest.with {
                $0.interface = name
                $0.ipv4Gateway = route.ipv4Gateway?.description ?? ""
                if let ipv6Gateway = route.ipv6Gateway {
                    $0.ipv6Gateway = ipv6Gateway.description
                }
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.ipRouteAddDefault(request, options: options)
        }
    }

    /// Configure DNS within the sandbox's environment.
    public func configureDNS(config: DNS, location: String) async throws {
        try config.validate()
        let request = Com_Apple_Containerization_Sandbox_V3_ConfigureDnsRequest.with {
                $0.location = location
                $0.nameservers = config.nameservers
                if let domain = config.domain {
                    $0.domain = domain
                }
                $0.searchDomains = config.searchDomains
                $0.options = config.options
                // [Nucleic vendored patch #22] only sent when set, so an older guest sees no change.
                if config.capture { $0.capture = true }
            }
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.configureDns(request, options: options)
        }
    }

    /// Configure /etc/hosts within the sandbox's environment.
    public func configureHosts(config: Hosts, location: String) async throws {
        let operation = DeadlinePolicy.Operation.filesystem
        let request = config.toAgentHostsRequest(location: location)
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.configureHosts(request, options: options)
        }
    }

    /// Perform a sync call.
    public func sync() async throws {
        let operation = DeadlinePolicy.Operation.filesystem
        _ = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.sync(.init(), options: options)
        }
    }

    public func kill(pid: Int32, signal: Int32) async throws -> Int32 {
        let request = Com_Apple_Containerization_Sandbox_V3_KillRequest.with {
            $0.pid = pid
            $0.signal = signal
        }
        let operation = DeadlinePolicy.Operation.processControl
        let response = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.kill(request, options: options)
        }
        return response.result
    }

    // [Nucleic vendored patch #21] hydrangeaos_gate control plane (guest kernel LSM).

    /// Replace the guest kernel gate's policy. Returns `supported == false` (not an
    /// error) when the VM's kernel has no hydrangeaos_gate, so callers can fall back.
    public func setGatePolicy(_ policy: GatePolicy) async throws -> GatePolicyResult {
        let request = policy.toProto()
        let operation = DeadlinePolicy.Operation.processControl
        let response = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.setGatePolicy(request, options: options)
        }
        return GatePolicyResult(
            supported: response.supported,
            registeredSubjects: Int(response.registeredSubjects),
            mode: response.mode)
    }

    /// Stream the gate's activity events until the guest ends the stream (a kernel
    /// without the gate ends it immediately) or the calling task is cancelled.
    /// Deliberately unbounded: this is a subscription, not a request, so it does not
    /// go through the deadline policy.
    public func gateEvents(onBatch: @Sendable @escaping ([GateEvent]) async -> Void) async throws {
        try await client.gateEvents(
            .init(),
            options: .defaults,
            onResponse: { stream in
                for try await response in stream.messages {
                    // [Nucleic vendored patch #22] resolver/binding-only messages are not kernel batches.
                    if response.events.isEmpty && (!response.resolvers.isEmpty || !response.bindings.isEmpty) { continue }
                    await onBatch(response.events.map(GateEvent.init(proto:)))
                }
            })
    }

    /// [Nucleic vendored patch #22] Like `gateEvents(onBatch:)`, but delivers the whole ordered
    /// stream: kernel batches, resolver records and binding records, in the order the guest
    /// produced them. A subscriber is first told about every subject already registered.
    public func gateRecords(onRecord: @Sendable @escaping ([GateStreamRecord]) async -> Void) async throws {
        try await client.gateEvents(
            .init(),
            options: .defaults,
            onResponse: { stream in
                for try await response in stream.messages {
                    let records = GateStreamRecord.records(of: response)
                    if !records.isEmpty { await onRecord(records) }
                }
            })
    }

    /// Metadata received from the guest during a copy operation.
    public struct CopyMetadata: Sendable {
        /// Whether the data on the vsock channel is a tar+gzip archive.
        public let isArchive: Bool
        /// Total size in bytes (0 if unknown, e.g. for archives).
        public let totalSize: UInt64
    }

    /// Stat a path in the guest filesystem and return its metadata.
    public func stat(
        path: URL
    ) async throws -> ContainerizationOS.Stat {
        let request = Com_Apple_Containerization_Sandbox_V3_StatRequest.with {
            $0.path = path.path
        }

        let response: Com_Apple_Containerization_Sandbox_V3_StatResponse
        do {
            let operation = DeadlinePolicy.Operation.filesystem
            response = try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
                try await client.stat(request, options: options)
            }
        } catch let error as RPCError where error.code == .notFound {
            throw ContainerizationError(.notFound, message: "stat: path not found '\(path.path)'", cause: error)
        }
        guard response.error.isEmpty else {
            throw ContainerizationError(.internalError, message: "stat: \(response.error)")
        }

        let s = response.stat
        return ContainerizationOS.Stat(
            dev: s.dev,
            ino: s.ino,
            mode: s.mode,
            nlink: s.nlink,
            uid: s.uid,
            gid: s.gid,
            rdev: s.rdev,
            size: s.size,
            blksize: s.blksize,
            blocks: s.blocks,
            atime: TimeSpec(seconds: s.atime.seconds, nanoseconds: s.atime.nanos),
            mtime: TimeSpec(seconds: s.mtime.seconds, nanoseconds: s.mtime.nanos),
            ctime: TimeSpec(seconds: s.ctime.seconds, nanoseconds: s.ctime.nanos)
        )
    }

    /// Unified copy control plane. Sends a CopyRequest over gRPC and processes
    /// the response stream. Data transfer happens over a separate vsock connection
    /// managed by the caller.
    ///
    /// For COPY_OUT, the `onMetadata` callback is invoked when the guest sends
    /// metadata (is_archive, total_size) before data transfer begins.
    /// For COPY_IN, `onMetadata` is not called.
    public func copy(
        direction: Com_Apple_Containerization_Sandbox_V3_CopyRequest.Direction,
        guestPath: URL,
        vsockPort: UInt32,
        mode: UInt32 = 0,
        createParents: Bool = false,
        isArchive: Bool = false,
        onMetadata: @Sendable @escaping (CopyMetadata) -> Void = { _ in }
    ) async throws {
        let request = Com_Apple_Containerization_Sandbox_V3_CopyRequest.with {
            $0.direction = direction
            $0.path = guestPath.path
            $0.mode = mode
            $0.createParents = createParents
            $0.vsockPort = vsockPort
            $0.isArchive = isArchive
        }

        let operation = DeadlinePolicy.Operation.filesystem
        try await rpc(operation: operation, deadline: deadlinePolicy.deadline(for: operation)) { options in
            try await client.copy(
                request,
                options: options,
                onResponse: { stream in
                for try await response in stream.messages {
                    if !response.error.isEmpty {
                        throw ContainerizationError(.internalError, message: "copy: \(response.error)")
                    }
                    switch response.status {
                    case .metadata:
                        onMetadata(CopyMetadata(isArchive: response.isArchive, totalSize: response.totalSize))
                    case .complete:
                        break
                    case .UNRECOGNIZED(let value):
                        throw ContainerizationError(.internalError, message: "copy: unrecognized response status \(value)")
                    }
                }
            })
        }
    }
}

extension Hosts {
    func toAgentHostsRequest(location: String) -> Com_Apple_Containerization_Sandbox_V3_ConfigureHostsRequest {
        Com_Apple_Containerization_Sandbox_V3_ConfigureHostsRequest.with {
            $0.location = location
            if let comment {
                $0.comment = comment
            }
            $0.entries = entries.map {
                let entry = $0
                return Com_Apple_Containerization_Sandbox_V3_ConfigureHostsRequest.HostsEntry.with {
                    if let comment = entry.comment {
                        $0.comment = comment
                    }
                    $0.ipAddress = entry.ipAddress
                    $0.hostnames = entry.hostnames
                }
            }
        }
    }
}

extension StatCategory {
    /// Convert StatCategory to proto enum values.
    func toProtoCategories() -> [Com_Apple_Containerization_Sandbox_V3_StatCategory] {
        var categories: [Com_Apple_Containerization_Sandbox_V3_StatCategory] = []
        if contains(.process) {
            categories.append(.process)
        }
        if contains(.memory) {
            categories.append(.memory)
        }
        if contains(.cpu) {
            categories.append(.cpu)
        }
        if contains(.blockIO) {
            categories.append(.blockIo)
        }
        if contains(.network) {
            categories.append(.network)
        }
        if contains(.memoryEvents) {
            categories.append(.memoryEvents)
        }
        return categories
    }
}

extension FilesystemOperation {
    /// Convert FilesystemOperation to proto oneof value.
    fileprivate func toProtoOperation() -> Com_Apple_Containerization_Sandbox_V3_FilesystemOperationRequest.OneOf_Operation {
        switch self {
        case .freeze:
            return .freeze(.init())
        case .thaw:
            return .thaw(.init())
        case .trim:
            return .trim(
                .with {
                    $0.oneShot = .init()
                })
        }
    }
}
