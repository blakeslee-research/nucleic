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

#if os(macOS)
import Foundation
import ContainerizationError
import ContainerizationExtras
import ContainerizationOCI
import Logging
import NIOCore
import NIOPosix
import Synchronization
@preconcurrency import Virtualization

/// Exactly-once arbitration for Virtualization's callback-only vsock connect API. The API doesn't
/// expose a cancellation token, so a timeout settles the caller immediately and a connection which
/// arrives after that settlement is closed instead of being leaked or adopted.
private final class VZDialAttempt: @unchecked Sendable {
    private enum State {
        case idle
        case pending(CheckedContinuation<VZVirtioSocketConnection, any Error>, Task<Void, Never>?)
        case cancelled
        case finished
    }

    private let state = Mutex<State>(.idle)

    func install(_ continuation: CheckedContinuation<VZVirtioSocketConnection, any Error>) {
        let wasCancelled = state.withLock { state in
            switch state {
            case .idle:
                state = .pending(continuation, nil)
                return false
            case .cancelled:
                state = .finished
                return true
            case .pending, .finished:
                preconditionFailure("VZ dial continuation installed more than once")
            }
        }
        if wasCancelled {
            continuation.resume(throwing: CancellationError())
        }
    }

    func setTimer(_ timer: Task<Void, Never>) {
        let shouldCancel = state.withLock { state in
            guard case .pending(let continuation, nil) = state else {
                return true
            }
            state = .pending(continuation, timer)
            return false
        }
        if shouldCancel {
            timer.cancel()
        }
    }

    var isPending: Bool {
        state.withLock {
            if case .pending = $0 { return true }
            return false
        }
    }

    func succeed(_ connection: VZVirtioSocketConnection) {
        let completion = state.withLock { state -> (CheckedContinuation<VZVirtioSocketConnection, any Error>, Task<Void, Never>?)? in
            guard case .pending(let continuation, let timer) = state else { return nil }
            state = .finished
            return (continuation, timer)
        }
        guard let completion else {
            connection.close()
            return
        }
        completion.1?.cancel()
        // VZ's connection type isn't Sendable, but ownership transfers exactly once to the
        // continuation here and this attempt never touches the successful connection again.
        nonisolated(unsafe) let connection = connection
        completion.0.resume(returning: connection)
    }

    func fail(_ error: any Error) {
        let completion = state.withLock { state -> (CheckedContinuation<VZVirtioSocketConnection, any Error>, Task<Void, Never>?)? in
            guard case .pending(let continuation, let timer) = state else { return nil }
            state = .finished
            return (continuation, timer)
        }
        guard let completion else { return }
        completion.1?.cancel()
        completion.0.resume(throwing: error)
    }

    func cancel() {
        let completion = state.withLock { state -> (CheckedContinuation<VZVirtioSocketConnection, any Error>, Task<Void, Never>?)? in
            switch state {
            case .idle:
                state = .cancelled
                return nil
            case .pending(let continuation, let timer):
                state = .finished
                return (continuation, timer)
            case .cancelled, .finished:
                return nil
            }
        }
        guard let completion else { return }
        completion.1?.cancel()
        completion.0.resume(throwing: CancellationError())
    }
}

/// Deadline arbiter for the whole locked dial operation. `AsyncLock` does not remove cancelled
/// waiters, so the caller is settled at the deadline while the cancelled waiter performs no connect
/// if it is eventually resumed and reaches the cancellation check inside the lock.
private final class VZLockedDialAttempt<Value: Sendable>: @unchecked Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var operation: Task<Void, Never>?
        var timer: Task<Void, Never>?
        var finished = false
    }

    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let wasCancelled = state.withLock { state in
            guard !state.finished else { return true }
            state.continuation = continuation
            return false
        }
        if wasCancelled {
            continuation.resume(throwing: CancellationError())
        }
    }

    func setOperation(_ operation: Task<Void, Never>) {
        let cancel = state.withLock { state in
            guard !state.finished else { return true }
            state.operation = operation
            return false
        }
        if cancel { operation.cancel() }
    }

    func setTimer(_ timer: Task<Void, Never>) {
        let cancel = state.withLock { state in
            guard !state.finished else { return true }
            state.timer = timer
            return false
        }
        if cancel { timer.cancel() }
    }

    func succeed(_ value: Value) {
        finish(.success(value), cancelOperation: false)
    }

    func fail(_ error: any Error, cancelOperation: Bool = false) {
        finish(.failure(error), cancelOperation: cancelOperation)
    }

    func cancel() {
        let completion = state.withLock { state -> (
            CheckedContinuation<Value, any Error>?, Task<Void, Never>?, Task<Void, Never>?
        )? in
            guard !state.finished else { return nil }
            state.finished = true
            let completion = (state.continuation, state.operation, state.timer)
            state.continuation = nil
            state.operation = nil
            state.timer = nil
            return completion
        }
        guard let completion else { return }
        completion.1?.cancel()
        completion.2?.cancel()
        completion.0?.resume(throwing: CancellationError())
    }

    private func finish(_ result: Result<Value, any Error>, cancelOperation: Bool) {
        let completion = state.withLock { state -> (
            CheckedContinuation<Value, any Error>, Task<Void, Never>?, Task<Void, Never>?
        )? in
            guard !state.finished, let continuation = state.continuation else { return nil }
            state.finished = true
            let completion = (continuation, state.operation, state.timer)
            state.continuation = nil
            state.operation = nil
            state.timer = nil
            return completion
        }
        guard let completion else { return }
        completion.2?.cancel()
        if cancelOperation { completion.1?.cancel() }
        completion.0.resume(with: result)
    }
}

public final class VZVirtualMachineInstance: Sendable {
    public typealias Agent = Vminitd

    /// Attached mounts on the virtual machine, organized by metadata ID.
    private let _mounts: Mutex<[String: [AttachedFilesystem]]>
    public var mounts: [String: [AttachedFilesystem]] {
        _mounts.withLock { $0 }
    }

    /// The underlying Virtualization framework virtual machine.
    public var vzVirtualMachine: VZVirtualMachine { vm }

    /// The dispatch queue used for VZ operations.
    public var vmQueue: DispatchQueue { queue }

    /// Capture the independent, once-only stop lane for this exact VM generation.
    public func emergencyStopHandle(generation: UInt64) -> EmergencyVMHandle {
        EmergencyVMHandle(virtualMachine: vm, queue: queue, generation: generation)
    }

    /// Mutate the mount registry.
    public func withMountRegistry<T: Sendable>(_ body: (inout sending [String: [AttachedFilesystem]]) throws -> sending T) rethrows -> T {
        try _mounts.withLock(body)
    }

    /// Serialize VM operations with the instance lock.
    public func withInstanceLock<T: Sendable>(_ body: @Sendable @escaping () async throws -> T) async throws -> T {
        try await lock.withLock { _ in try await body() }
    }

    /// The hotplug provider, if hotplug is enabled for this instance.
    public var hotplugProvider: (any HotplugProvider)? {
        get { _hotplugProvider.withLock { $0 } }
        set { _hotplugProvider.withLock { $0 = newValue } }
    }
    private let _hotplugProvider = Mutex<(any HotplugProvider)?>(nil)

    /// Returns the runtime state of the vm.
    public var state: VirtualMachineInstanceState {
        vzStateToInstanceState()
    }

    /// The virtual machine instance configuration.
    private let config: Configuration
    public struct Configuration: Sendable {
        /// Amount of cpus to allocated.
        public var cpus: Int
        /// Amount of memory in bytes allocated.
        public var memoryInBytes: UInt64
        /// Toggle rosetta's x86_64 emulation support.
        public var rosetta: Bool
        /// Toggle nested virtualization support.
        public var nestedVirtualization: Bool
        /// Mount attachments organized by metadata ID.
        public var mountsByID: [String: [Mount]]
        /// Network interface attachments.
        public var interfaces: [any Interface]
        /// Kernel image.
        public var kernel: Kernel?
        /// The root filesystem.
        public var initialFilesystem: Mount?
        /// Destination for the virtual machine's boot logs.
        public var bootLog: BootLog?
        /// Extension objects that participate in the VM instance lifecycle.
        public var extensions: [any Sendable] = []

        public init() {
            self.cpus = 4
            self.memoryInBytes = 1024.mib()
            self.rosetta = false
            self.nestedVirtualization = false
            self.mountsByID = [:]
            self.interfaces = []
        }
    }

    // `vm` isn't used concurrently.
    private nonisolated(unsafe) let vm: VZVirtualMachine
    private let queue: DispatchQueue
    private let lock: AsyncLock
    private let group: EventLoopGroup
    private let ownsGroup: Bool
    private let timeSyncer: TimeSyncer
    private let logger: Logger?

    public convenience init(
        group: EventLoopGroup? = nil,
        logger: Logger? = nil,
        with: (inout Configuration) throws -> Void
    ) throws {
        var config = Configuration()
        try with(&config)
        try self.init(group: group, config: config, logger: logger)
    }

    init(group: EventLoopGroup?, config: Configuration, logger: Logger?) throws {
        if let group {
            self.ownsGroup = false
            self.group = group
        } else {
            self.ownsGroup = true
            self.group = MultiThreadedEventLoopGroup(numberOfThreads: System.coreCount)
        }

        self.config = config
        self.lock = .init()
        self.queue = DispatchQueue(label: "com.apple.containerization.vzvm.\(UUID().uuidString)")
        self.logger = logger
        self.timeSyncer = .init(logger: logger)

        let allocator = Character.blockDeviceTagAllocator()
        let (mountAttachments, _) = try config.mountAttachments(allocator: allocator)
        self._mounts = Mutex(mountAttachments)

        self.vm = VZVirtualMachine(
            configuration: try config.toVZ(allocator: allocator),
            queue: self.queue
        )

        for ext in config.extensions.compactMap({ $0 as? any VZInstanceExtension }) {
            try ext.didCreate(self)
        }
    }
}

/// Protocol for extensions that participate in VZVirtualMachineInstance lifecycle.
/// Append conforming types to `Configuration.extensions` to hook into VM setup and teardown.
public protocol VZInstanceExtension: Sendable {
    /// Modify the VZ configuration before the VM is created.
    func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>,
        storageDeviceCount: Int,
        mountsByID: [String: [Mount]]
    ) throws

    /// Called after the VZVirtualMachine is created but before start.
    func didCreate(_ instance: VZVirtualMachineInstance) throws

    /// Called during stop before the VM is shut down.
    func willStop(_ instance: VZVirtualMachineInstance) async throws
}

extension VZInstanceExtension {
    public func configureVZ(
        _ config: inout VZVirtualMachineConfiguration,
        allocator: any AddressAllocator<Character>,
        storageDeviceCount: Int,
        mountsByID: [String: [Mount]]
    ) throws {}

    public func didCreate(_ instance: VZVirtualMachineInstance) throws {}

    public func willStop(_ instance: VZVirtualMachineInstance) async throws {}
}

extension VZVirtualMachineInstance: VirtualMachineInstance {
    public func start() async throws {
        try await lock.withLock { _ in
            guard self.state == .stopped else {
                throw ContainerizationError(
                    .invalidState,
                    message: "virtual machine is not stopped \(self.state)"
                )
            }

            // Do any necessary setup needed prior to starting the guest.
            try await self.prestart()

            try await self.vm.start(queue: self.queue)

            let agent = try await Vminitd(
                connection: try await self.vm.waitForAgent(queue: self.queue),
                group: self.group
            )

            do {
                if self.config.rosetta {
                    try await agent.enableRosetta()
                }
            } catch {
                try await agent.close()
                throw error
            }

            // Don't close our remote context as we are providing
            // it to our time sync routine.
            await self.timeSyncer.start(context: agent)
        }
    }

    public func stop() async throws {
        try await lock.withLock { connections in
            // NOTE: We should record HOW the vm stopped eventually. If the vm exited
            // unexpectedly virtualization framework offers you a way to store
            // an error on how it exited. We should report that here instead of the
            // generic vm is not running.
            guard self.state == .running else {
                throw ContainerizationError(.invalidState, message: "vm is not running")
            }

            try await self.timeSyncer.close()

            if self.ownsGroup {
                try await self.group.shutdownGracefully()
            }

            for ext in self.config.extensions.compactMap({ $0 as? any VZInstanceExtension }) {
                try? await ext.willStop(self)
            }

            try await self.vm.stop(queue: self.queue)
        }
    }

    // NOTE: Investigate what is the "right" way to handle already vended vsock
    // connections for pause and resume.

    public func pause() async throws {
        try await lock.withLock { _ in
            await self.timeSyncer.pause()
            try await self.vm.pause(queue: self.queue)
        }
    }

    public func resume() async throws {
        try await lock.withLock { _ in
            try await self.vm.resume(queue: self.queue)
            await self.timeSyncer.resume()
        }
    }

    public func dialAgent() async throws -> Vminitd {
        let deadline = DeadlinePolicy.standard.deadline(for: .dial)
        return try await withLockedDialDeadline(deadline: deadline) {
            do {
                return try await self.lock.withLock { _ in
                    try Task.checkCancellation()
                    let conn = try await self.connect(port: Vminitd.port, deadline: deadline)
                    let handle = try conn.dupHandle()
                    return try await Vminitd(connection: handle, group: self.group)
                }
            } catch {
                if let err = error as? ContainerizationError {
                    throw err
                }
                throw ContainerizationError(
                    .internalError,
                    message: "failed to dial agent",
                    cause: error
                )
            }
        }
    }

    /// Open a brand-new agent/vsock channel without entering the instance lifecycle lock.
    /// Intended for independent health checks whose caller supplies a short deadline policy.
    public func dialFreshAgent(deadlinePolicy: DeadlinePolicy) async throws -> Vminitd {
        do {
            let conn = try await self.connect(
                port: Vminitd.port,
                deadline: deadlinePolicy.deadline(for: .dial),
                deadlinePolicy: deadlinePolicy)
            let handle = try conn.dupHandle()
            return try await Vminitd(
                connection: handle, group: self.group, deadlinePolicy: deadlinePolicy)
        } catch {
            if let err = error as? ContainerizationError {
                throw err
            }
            throw ContainerizationError(
                .internalError,
                message: "failed to dial fresh agent channel",
                cause: error
            )
        }
    }

    public func dial(_ port: UInt32) async throws -> FileHandle {
        let deadline = DeadlinePolicy.standard.deadline(for: .dial)
        return try await withLockedDialDeadline(deadline: deadline) {
            do {
                return try await self.lock.withLock { _ in
                    try Task.checkCancellation()
                    let conn = try await self.connect(port: port, deadline: deadline)
                    return try conn.dupHandle()
                }
            } catch {
                if let err = error as? ContainerizationError {
                    throw err
                }
                throw ContainerizationError(
                    .internalError,
                    message: "failed to dial vsock port",
                    cause: error
                )
            }
        }
    }

    private func withLockedDialDeadline<Value: Sendable>(
        deadline: DeadlinePolicy.Deadline,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let attempt = VZLockedDialAttempt<Value>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                attempt.install(continuation)
                let operationTask = Task {
                    do {
                        attempt.succeed(try await operation())
                    } catch {
                        attempt.fail(error)
                    }
                }
                attempt.setOperation(operationTask)
                let timer = Task {
                    do {
                        try await ContinuousClock().sleep(until: deadline)
                    } catch {
                        return
                    }
                    attempt.fail(
                        DeadlinePolicy.standard.timeoutError(for: .dial),
                        cancelOperation: true)
                }
                attempt.setTimer(timer)
            }
        } onCancel: {
            attempt.cancel()
        }
    }

    private func connect(
        port: UInt32,
        deadline: DeadlinePolicy.Deadline,
        deadlinePolicy: DeadlinePolicy = .standard
    ) async throws -> VZVirtioSocketConnection {
        let attempt = VZDialAttempt()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                attempt.install(continuation)

                let timer = Task {
                    do {
                        try await ContinuousClock().sleep(until: deadline)
                    } catch {
                        return
                    }
                    attempt.fail(deadlinePolicy.timeoutError(for: .dial))
                }
                attempt.setTimer(timer)

                self.queue.async {
                    guard attempt.isPending else { return }
                    guard let vsock = self.vm.socketDevices[0] as? VZVirtioSocketDevice else {
                        attempt.fail(ContainerizationError(.invalidArgument, message: "no vsock device"))
                        return
                    }
                    // [Nucleic vendored patch] #23: Virtualization traps the whole process when it
                    // cannot create the connection's socket pair (file table full); refuse the dial
                    // with a retryable error instead. Fails open if the probe itself can't read.
                    do {
                        try HostFileTableCapacity.checkDialCapacity(logger: self.logger)
                    } catch {
                        self.logger?.warning(
                            "refusing vsock dial: host file table too full",
                            metadata: ["port": "\(port)", "error": "\(error)"]
                        )
                        attempt.fail(error)
                        return
                    }
                    vsock.connect(toPort: port) { result in
                        switch result {
                        case .success(let connection):
                            attempt.succeed(connection)
                        case .failure(let error):
                            attempt.fail(error)
                        }
                    }
                }
            }
        } onCancel: {
            attempt.cancel()
        }
    }

    public func listen(_ port: UInt32) throws -> VsockListener {
        let stream = VsockListener(port: port, stopListen: self.stopListen)
        let listener = VZVirtioSocketListener()
        listener.delegate = stream

        try self.vm.listen(
            queue: queue,
            port: port,
            listener: listener
        )
        return stream
    }

    private func stopListen(_ port: UInt32) throws {
        try self.vm.removeListener(
            queue: queue,
            port: port
        )
    }

    // MARK: - Hotplug

    public func hotplug(_ block: Mount, id: String) async throws -> AttachedFilesystem {
        guard let hotplugProvider else {
            throw ContainerizationError(.unsupported, message: "hotplug not supported")
        }
        return try await hotplugProvider.hotplug(block, id: id)
    }

    public func registerMounts(id: String, rootfs: AttachedFilesystem, additionalMounts: [Mount]) throws {
        guard let hotplugProvider else { return }
        try hotplugProvider.registerMounts(id: id, rootfs: rootfs, additionalMounts: additionalMounts)
    }

    public func releaseHotplug(id: String) async throws {
        guard let hotplugProvider else { return }
        try await hotplugProvider.releaseHotplug(id: id)
    }

    public func hotplugVirtioFS(_ mounts: [Mount], id: String) async throws {
        guard let hotplugProvider else { return }
        try await hotplugProvider.hotplugVirtioFS(mounts, id: id)
    }

    public func releaseVirtioFS(id: String) async throws {
        guard let hotplugProvider else { return }
        try await hotplugProvider.releaseVirtioFS(id: id)
    }
}

extension VZVirtualMachineInstance {
    func vzStateToInstanceState() -> VirtualMachineInstanceState {
        self.queue.sync {
            let state: VirtualMachineInstanceState
            switch self.vm.state {
            case .starting:
                state = .starting
            case .running:
                state = .running
            case .stopping:
                state = .stopping
            case .stopped:
                state = .stopped
            default:
                state = .unknown
            }
            return state
        }
    }

    func prestart() async throws {
        if self.config.rosetta {
            #if arch(arm64)
            if VZLinuxRosettaDirectoryShare.availability == .notInstalled {
                self.logger?.info("installing rosetta")
                try await VZVirtualMachineInstance.Configuration.installRosetta()
            }
            #else
            fatalError("rosetta is only supported on arm64")
            #endif
        }
    }
}

extension VZVirtualMachineInstance.Configuration {
    public static func installRosetta() async throws {
        do {
            #if arch(arm64)
            try await VZLinuxRosettaDirectoryShare.installRosetta()
            #else
            fatalError("rosetta is only supported on arm64")
            #endif
        } catch {
            throw ContainerizationError(
                .internalError,
                message: "failed to install rosetta",
                cause: error
            )
        }
    }

    private func serialPort(destination: BootLog) throws -> [VZVirtioConsoleDeviceSerialPortConfiguration] {
        let c = VZVirtioConsoleDeviceSerialPortConfiguration()
        switch destination.base {
        case .file(let path, let append):
            c.attachment = try VZFileSerialPortAttachment(url: path, append: append)
        case .fileHandle(let fileHandle):
            c.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: nil,
                fileHandleForWriting: fileHandle
            )
        }
        return [c]
    }

    func toVZ(allocator: any AddressAllocator<Character>) throws -> VZVirtualMachineConfiguration {
        var config = VZVirtualMachineConfiguration()

        config.cpuCount = self.cpus
        let mib: UInt64 = 1 << 20
        config.memorySize = (self.memoryInBytes + mib - 1) & ~(mib - 1)
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        if let bootLog = self.bootLog {
            config.serialPorts = try serialPort(destination: bootLog)
        } else {
            // We always supply a serial console. If no explicit path was provided just send em to the void.
            config.serialPorts = try serialPort(destination: .file(path: URL(filePath: "/dev/null")))
        }

        config.networkDevices = try self.interfaces.map {
            guard let vzi = $0 as? VZInterface else {
                throw ContainerizationError(.invalidArgument, message: "interface type not supported by VZ")
            }
            return try vzi.device()
        }

        if self.rosetta {
            #if arch(arm64)
            switch VZLinuxRosettaDirectoryShare.availability {
            case .notSupported:
                throw ContainerizationError(
                    .invalidArgument,
                    message: "rosetta was requested but is not supported on this machine"
                )
            case .notInstalled:
                // NOTE: If rosetta isn't installed, we'll error with a nice error message
                // during .start() of the virtual machine instance.
                fallthrough
            case .installed:
                let share = try VZLinuxRosettaDirectoryShare()
                let device = VZVirtioFileSystemDeviceConfiguration(tag: "rosetta")
                device.share = share
                config.directorySharingDevices.append(device)
            @unknown default:
                throw ContainerizationError(
                    .invalidArgument,
                    message: "unknown rosetta availability encountered: \(VZLinuxRosettaDirectoryShare.availability)"
                )
            }
            #else
            fatalError("rosetta is only supported on arm64")
            #endif
        }

        guard let kernel = self.kernel else {
            throw ContainerizationError(.invalidArgument, message: "kernel cannot be nil")
        }

        guard let initialFilesystem = self.initialFilesystem else {
            throw ContainerizationError(.invalidArgument, message: "rootfs cannot be nil")
        }

        let loader = VZLinuxBootLoader(kernelURL: kernel.path)
        loader.commandLine = kernel.linuxCommandline(initialFilesystem: initialFilesystem)
        config.bootLoader = loader

        try initialFilesystem.configure(config: &config)

        // Track used virtiofs tags to avoid creating duplicate VZ devices.
        // The same source directory mounted to multiple destinations shares one device.
        var usedVirtioFSTags: Set<String> = []
        for (_, mounts) in self.mountsByID {
            for mount in mounts {
                if case .virtiofs = mount.runtimeOptions {
                    let tag = try hashFilePath(path: mount.source)
                    if usedVirtioFSTags.contains(tag) {
                        continue
                    }
                    usedVirtioFSTags.insert(tag)
                }
                try mount.configure(config: &config)
            }
        }

        // Create the unified virtiofs device with VZMultipleDirectoryShare
        // This device hosts all virtiofs shares and supports runtime updates
        var directories: [String: VZSharedDirectory] = [:]
        for (_, mounts) in self.mountsByID {
            for mount in mounts {
                guard case .virtiofs(_) = mount.runtimeOptions else { continue }
                guard FileManager.default.fileExists(atPath: mount.source) else {
                    throw ContainerizationError(.notFound, message: "directory \(mount.source) does not exist")
                }
                let name = try hashFilePath(path: mount.source)
                directories[name] = VZSharedDirectory(
                    url: URL(fileURLWithPath: mount.source),
                    readOnly: mount.options.contains("ro")
                )
            }
        }
        let multiShare = VZMultipleDirectoryShare(directories: directories)
        let virtiofsDevice = VZVirtioFileSystemDeviceConfiguration(tag: "virtiofs")
        virtiofsDevice.share = multiShare
        config.directorySharingDevices.append(virtiofsDevice)

        let storageDeviceCount = config.storageDevices.count

        let platform = VZGenericPlatformConfiguration()
        // We shouldn't silently succeed if the user asked for virt and their hardware does
        // not support it.
        if !VZGenericPlatformConfiguration.isNestedVirtualizationSupported && self.nestedVirtualization {
            throw ContainerizationError(
                .unsupported,
                message: "nested virtualization is not supported on the platform"
            )
        }
        platform.isNestedVirtualizationEnabled = self.nestedVirtualization
        config.platform = platform

        for ext in self.extensions.compactMap({ $0 as? any VZInstanceExtension }) {
            try ext.configureVZ(&config, allocator: allocator, storageDeviceCount: storageDeviceCount, mountsByID: self.mountsByID)
        }

        try config.validate()
        return config
    }

    func mountAttachments(allocator: any AddressAllocator<Character>) throws -> (
        attachments: [String: [AttachedFilesystem]], storageDeviceCount: Int
    ) {
        var storageDeviceCount = 0

        if let initialFilesystem {
            // When the initial filesystem is a blk, allocate the first letter "vd(a)"
            // as that is what this blk will be attached under.
            if initialFilesystem.isBlock {
                _ = try allocator.allocate()
                storageDeviceCount += 1
            }
        }

        var attachmentsByID: [String: [AttachedFilesystem]] = [:]

        for (id, mounts) in self.mountsByID {
            var attachments: [AttachedFilesystem] = []
            for mount in mounts {
                let attached = try AttachedFilesystem(mount: mount, allocator: allocator)
                attachments.append(attached)
                if mount.isBlock {
                    storageDeviceCount += 1
                }
            }
            attachmentsByID[id] = attachments
        }

        return (attachmentsByID, storageDeviceCount)
    }
}

extension Kernel {
    func linuxCommandline(initialFilesystem: Mount) -> String {
        var args = self.commandLine.kernelArgs

        args.append("init=/sbin/vminitd")
        // rootfs is always set as ro.
        args.append("ro")

        switch initialFilesystem.type {
        case "virtiofs":
            args.append(contentsOf: [
                "rootfstype=virtiofs",
                "root=rootfs",
            ])
        case "ext4":
            args.append(contentsOf: [
                "rootfstype=ext4",
                "root=/dev/vda",
            ])
        default:
            fatalError("unsupported initfs filesystem \(initialFilesystem.type)")
        }

        if self.commandLine.initArgs.count > 0 {
            args.append("--")
            args.append(contentsOf: self.commandLine.initArgs)
        }

        return args.joined(separator: " ")
    }
}

public protocol VZInterface {
    func device() throws -> VZVirtioNetworkDeviceConfiguration
}

extension NATInterface: VZInterface {
    public func device() throws -> VZVirtioNetworkDeviceConfiguration {
        let config = VZVirtioNetworkDeviceConfiguration()
        if let macAddress = self.macAddress {
            guard let mac = VZMACAddress(string: macAddress.description) else {
                throw ContainerizationError(.invalidArgument, message: "invalid mac address \(macAddress)")
            }
            config.macAddress = mac
        }
        config.attachment = VZNATNetworkDeviceAttachment()
        return config
    }
}

#endif
