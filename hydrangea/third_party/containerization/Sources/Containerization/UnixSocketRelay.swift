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
import ContainerizationIO
import ContainerizationOS
import Foundation
import Logging
import Synchronization

package final class UnixSocketRelay: Sendable {
    private let port: UInt32
    private let configuration: UnixSocketConfiguration
    private let vm: any VirtualMachineInstance
    private let log: Logger?
    private let state: Mutex<State>

    private struct State {
        var activeRelays: [String: BidirectionalRelay] = [:]
        var t: Task<(), Never>? = nil
        var listener: VsockListener? = nil
    }

    init(
        port: UInt32,
        socket: UnixSocketConfiguration,
        vm: any VirtualMachineInstance,
        log: Logger? = nil
    ) throws {
        self.port = port
        self.configuration = socket
        self.vm = vm
        self.log = log
        self.state = Mutex<State>(.init())
    }

    deinit {
        state.withLock { $0.t?.cancel() }
    }
}

extension UnixSocketRelay {
    func start() async throws {
        switch configuration.direction {
        case .outOf:
            try await setupHostVsockDial()
        case .into:
            try setupHostVsockListener()
        }
    }

    func stop() throws {
        try state.withLock {
            guard let t = $0.t else {
                throw ContainerizationError(
                    .invalidState,
                    message: "failed to stop socket relay: relay has not been started"
                )
            }
            t.cancel()
            $0.t = nil
            for (_, relay) in $0.activeRelays {
                relay.stop()
            }
            $0.activeRelays.removeAll()

            switch configuration.direction {
            case .outOf:
                // If we created the host conn, lets unlink it also. It's possible it was
                // already unlinked if the relay failed earlier.
                try? FileManager.default.removeItem(at: self.configuration.destination)
            case .into:
                try $0.listener?.finish()
            }
        }
    }

    private func setupHostVsockDial() async throws {
        let hostConn = configuration.destination

        let socketType = try UnixType(
            path: hostConn.path,
            unlinkExisting: true
        )
        let hostSocket = try Socket(type: socketType)
        try hostSocket.listen()

        log?.info(
            "listening on host UDS",
            metadata: [
                "path": "\(hostConn.path)",
                "vport": "\(port)",
            ])
        let connectionStream = try hostSocket.acceptStream(closeOnDeinit: false)
        state.withLock {
            $0.t = Task {
                do {
                    for try await connection in connectionStream {
                        // [Nucleic vendored patch] Contain per-connection failures. A thrown dial
                        // (guest listener briefly absent, transient vsock error) used to propagate
                        // out of the loop and end the relay for the CONTAINER'S LIFETIME — every
                        // later client of this socket then failed, unrecoverably. One bad
                        // connection must only fail that connection. Handled on its own task so a
                        // slow dial can't head-of-line-block later connections either.
                        Task {
                            do {
                                try await self.handleHostUnixConn(
                                    hostConn: connection,
                                    port: self.port,
                                    vm: self.vm,
                                    log: self.log
                                )
                            } catch {
                                self.log?.error("failed to relay host unix connection: \(error)")
                            }
                        }
                    }
                } catch {
                    log?.error("failed in unix socket relay loop: \(error)")
                }
                try? FileManager.default.removeItem(at: hostConn)
            }
        }
    }

    private func setupHostVsockListener() throws {
        let hostPath = configuration.source

        let listener = try vm.listen(port)
        log?.info(
            "listening on guest vsock",
            metadata: [
                "path": "\(hostPath)",
                "vport": "\(port)",
            ])

        state.withLock {
            $0.listener = listener
            $0.t = Task {
                defer { try? listener.finish() }
                for await connection in listener {
                    // [Nucleic vendored patch] Contain per-connection failures. This loop is the
                    // host half of a container's relayed control socket: a single thrown connect
                    // (host server rebinding, listen backlog momentarily full → ECONNREFUSED, fd
                    // pressure) used to propagate out of the loop, whose defer then tore down the
                    // vsock listener — permanently severing EVERY session in the container from the
                    // host control plane until the container was recreated (an app restart). One
                    // bad connection must only fail that connection; the client retries. Handled on
                    // its own task so a slow host connect can't head-of-line-block later guest
                    // connections.
                    Task {
                        do {
                            try await self.handleGuestVsockConn(
                                vsockConn: connection,
                                hostConnectionPath: hostPath,
                                port: self.port,
                                log: self.log
                            )
                        } catch {
                            self.log?.error(
                                "failed to relay between vsock \(self.port) and \(hostPath.path): \(error)")
                        }
                    }
                }
            }
        }
    }

    private func handleHostUnixConn(
        hostConn: ContainerizationOS.Socket,
        port: UInt32,
        vm: any VirtualMachineInstance,
        log: Logger?
    ) async throws {
        do {
            let guestConn = try await vm.dial(port)
            log?.debug(
                "initiating connection from host to guest",
                metadata: [
                    "vport": "\(port)",
                    "hostFd": "\(guestConn.fileDescriptor)",
                    "guestFd": "\(hostConn.fileDescriptor)",
                ])
            try await self.relay(
                hostConn: hostConn,
                guestFd: guestConn.fileDescriptor
            )
        } catch {
            log?.error("failed to relay between vsock \(port) and \(hostConn)")
            // [Nucleic vendored patch] Close the accepted client connection on failure so the peer
            // sees a prompt EOF (fail fast, retryable) instead of a half-open socket, and its fd
            // isn't leaked (acceptStream vends closeOnDeinit: false).
            try? hostConn.close()
            throw error
        }
    }

    private func handleGuestVsockConn(
        vsockConn: FileHandle,
        hostConnectionPath: URL,
        port: UInt32,
        log: Logger?
    ) async throws {
        // [Nucleic vendored patch] Any failure before the relay owns the fds must close BOTH ends:
        // the guest connection so the in-guest client sees a prompt EOF (fail fast, retryable — not
        // a half-open socket it waits on forever), and the freshly-made host socket so its fd isn't
        // leaked (closeOnDeinit is false).
        let hostPath = hostConnectionPath.path
        let hostSocket: Socket
        do {
            let socketType = try UnixType(path: hostPath)
            hostSocket = try Socket(
                type: socketType,
                closeOnDeinit: false
            )
        } catch {
            try? vsockConn.close()
            throw error
        }
        log?.debug(
            "initiating connection from guest to host",
            metadata: [
                "vport": "\(port)",
                "hostFd": "\(hostSocket.fileDescriptor)",
                "guestFd": "\(vsockConn.fileDescriptor)",
            ])
        do {
            try hostSocket.connect()
        } catch {
            try? hostSocket.close()
            try? vsockConn.close()
            throw error
        }

        do {
            try await self.relay(
                hostConn: hostSocket,
                guestFd: vsockConn.fileDescriptor
            )
        } catch {
            log?.error("failed to relay between vsock \(port) and \(hostPath)")
            try? hostSocket.close()
            try? vsockConn.close()
        }
    }

    private func relay(
        hostConn: Socket,
        guestFd: Int32
    ) async throws {
        let hostFd = hostConn.fileDescriptor

        let relayID = UUID().uuidString
        let relay = BidirectionalRelay(
            fd1: hostFd,
            fd2: guestFd,
            log: log
        )

        state.withLock {
            $0.activeRelays[relayID] = relay
        }

        do {
            try relay.start()
        } catch {
            state.withLock { $0.activeRelays[relayID] = nil }
            throw error
        }

        Task {
            await relay.waitForCompletion()
            state.withLock { $0.activeRelays[relayID] = nil }
        }
    }
}
