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
    /// [Nucleic vendored patch] Bounded failure counters and latency histograms (A2).
    package let telemetry = UnixSocketRelayTelemetry()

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
        let connectionID = String(UUID().uuidString.prefix(8))
        let dialStarted = UnixSocketRelayTelemetry.nowNanos()
        do {
            let guestConn: FileHandle
            do {
                guestConn = try await vm.dial(port)
            } catch {
                noteFailure(
                    "dial-failure", phase: "dial", connection: connectionID, error: error,
                    since: dialStarted, log: log)
                throw error
            }
            telemetry.connectSucceeded(ms: UnixSocketRelayTelemetry.elapsedMs(since: dialStarted))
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
        let connectionID = String(UUID().uuidString.prefix(8))
        let setupStarted = UnixSocketRelayTelemetry.nowNanos()
        let hostSocket: Socket
        do {
            let socketType = try UnixType(path: hostPath)
            hostSocket = try Socket(
                type: socketType,
                closeOnDeinit: false
            )
        } catch {
            noteFailure(
                "socket-create-failure", phase: "socket-create", connection: connectionID,
                error: error, since: setupStarted, log: log)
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
        let connectStarted = UnixSocketRelayTelemetry.nowNanos()
        do {
            try hostSocket.connect()
            telemetry.connectSucceeded(
                ms: UnixSocketRelayTelemetry.elapsedMs(since: connectStarted))
        } catch {
            // The errno travels in the error (captured by the socket layer at the failing connect);
            // ENOENT / ECONNREFUSED name a host listener that is gone or rebinding, EMFILE this
            // process out of descriptors.
            noteFailure(
                "connect-failure", phase: "connect", connection: connectionID, error: error,
                since: connectStarted, log: log)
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

        let relayStarted = UnixSocketRelayTelemetry.nowNanos()
        do {
            try relay.start()
        } catch {
            let active = state.withLock { s -> Int in
                s.activeRelays[relayID] = nil
                return s.activeRelays.count
            }
            noteFailure(
                "relay-start-failure", phase: "relay-start", connection: String(relayID.prefix(8)),
                error: error, since: relayStarted, log: log, active: active)
            throw error
        }
        telemetry.relayStarted(active: state.withLock { $0.activeRelays.count })

        Task {
            await relay.waitForCompletion()
            let active = state.withLock { s -> Int in
                s.activeRelays[relayID] = nil
                return s.activeRelays.count
            }
            telemetry.relayCompleted(
                active: active, lifetimeMs: UnixSocketRelayTelemetry.elapsedMs(since: relayStarted))
        }
    }

    /// [Nucleic vendored patch] Counts a failure and logs it (rate limited per kind) with the
    /// phase, connection, errno, elapsed time and the relays active at that moment.
    private func noteFailure(
        _ kind: String, phase: String, connection: String, error: Error, since: UInt64,
        log: Logger?, active: Int? = nil
    ) {
        let count = active ?? state.withLock { $0.activeRelays.count }
        if let line = telemetry.failure(
            kind: kind, phase: phase, connection: connection, port: port, error: error,
            elapsedMs: UnixSocketRelayTelemetry.elapsedMs(since: since), activeRelays: count)
        {
            log?.warning("\(line)")
        }
    }
}

// MARK: - [Nucleic vendored patch] Pressure telemetry (A2)
//
// Observation only: nothing here changes what the relay accepts, dials or retries. The relay is the
// host half of the guest -> host control and token-proxy path, so a connect that fails here is the
// "Unix connect failure" the app-side admission counters never see. Everything is bounded: counters
// are keyed by a closed set of kinds, errno values by a table capped at `errnoCapacity`, latencies
// by a fixed histogram, and failure log lines by a per-kind window.

package struct UnixSocketRelayTelemetrySnapshot: Sendable, Equatable {
    package var started: UInt64 = 0
    package var completed: UInt64 = 0
    package var activeRelays: Int = 0
    package var peakActiveRelays: Int = 0
    /// kind -> count, e.g. "connect-failure", "dial-failure", "socket-create-failure", "relay-start-failure".
    package var failures: [String: UInt64] = [:]
    /// "kind:errno" -> count, at most `UnixSocketRelayTelemetry.errnoCapacity` keys plus "overflow".
    package var errnos: [String: UInt64] = [:]
    /// Connect latency bucket counts, bounds in `UnixSocketRelayTelemetry.boundsMs` plus overflow.
    package var connectLatency: [UInt64] = []
    /// Relay lifetime bucket counts, same bounds.
    package var relayLifetime: [UInt64] = []
}

package final class UnixSocketRelayTelemetry: Sendable {
    package static let errnoCapacity = 16
    package static let boundsMs: [Double] = [1, 5, 10, 50, 100, 500, 1_000, 5_000, 30_000, 300_000]
    private static let logBurst = 5
    private static let logWindowSeconds: UInt64 = 60

    private struct State {
        var snapshot = UnixSocketRelayTelemetrySnapshot(
            connectLatency: Array(repeating: 0, count: UnixSocketRelayTelemetry.boundsMs.count + 1),
            relayLifetime: Array(repeating: 0, count: UnixSocketRelayTelemetry.boundsMs.count + 1))
        var logWindows: [String: (start: UInt64, emitted: Int, suppressed: Int)] = [:]
    }

    private let state = Mutex<State>(.init())

    package init() {}

    package static func nowNanos() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    package static func elapsedMs(since start: UInt64) -> Double {
        let end = nowNanos()
        return end >= start ? Double(end - start) / 1_000_000 : 0
    }

    /// The errno an error carries, when it carries one. Taken from the error value (the socket
    /// layer reads `errno` at the failing call), never from the thread's `errno` here.
    package static func errno(of error: Error) -> Int32? {
        if let socket = error as? SocketError, case .withErrno(_, let code) = socket { return code }
        if let posix = error as? POSIXError { return posix.code.rawValue }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain ? Int32(truncatingIfNeeded: ns.code) : nil
    }

    private static func bucket(_ ms: Double) -> Int {
        for (i, bound) in boundsMs.enumerated() where ms <= bound { return i }
        return boundsMs.count
    }

    package func relayStarted(active: Int) {
        state.withLock {
            $0.snapshot.started += 1
            $0.snapshot.activeRelays = active
            $0.snapshot.peakActiveRelays = max($0.snapshot.peakActiveRelays, active)
        }
    }

    package func relayCompleted(active: Int, lifetimeMs: Double) {
        state.withLock {
            $0.snapshot.completed += 1
            $0.snapshot.activeRelays = active
            $0.snapshot.relayLifetime[Self.bucket(lifetimeMs)] += 1
        }
    }

    package func connectSucceeded(ms: Double) {
        state.withLock { $0.snapshot.connectLatency[Self.bucket(ms)] += 1 }
    }

    package func snapshot() -> UnixSocketRelayTelemetrySnapshot { state.withLock { $0.snapshot } }

    /// Counts a failure and returns the line to log (nil when this kind's window is spent).
    package func failure(
        kind: String, phase: String, connection: String, port: UInt32, error: Error,
        elapsedMs: Double, activeRelays: Int
    ) -> String? {
        let code = Self.errno(of: error)
        let now = Self.nowNanos() / 1_000_000_000
        return state.withLock { s -> String? in
            s.snapshot.failures[kind, default: 0] += 1
            let key = "\(kind):\(code.map(String.init) ?? "none")"
            if s.snapshot.errnos[key] != nil || s.snapshot.errnos.count < Self.errnoCapacity {
                s.snapshot.errnos[key, default: 0] += 1
            } else {
                s.snapshot.errnos["overflow", default: 0] += 1
            }
            var window = s.logWindows[kind] ?? (start: now, emitted: 0, suppressed: 0)
            var swallowed = 0
            if now &- window.start >= Self.logWindowSeconds {
                swallowed = window.suppressed
                window = (start: now, emitted: 0, suppressed: 0)
            }
            guard window.emitted < Self.logBurst else {
                window.suppressed += 1
                s.logWindows[kind] = window
                return nil
            }
            window.emitted += 1
            s.logWindows[kind] = window
            let domain = (error as NSError).domain
            var line =
                "relay-telemetry kind=\(kind) phase=\(phase) conn=\(connection) vport=\(port)"
                + " error_domain=\(domain) errno=\(code.map(String.init) ?? "none")"
                + " elapsed_ms=\(Int(elapsedMs.rounded())) active_relays=\(activeRelays)"
            if swallowed > 0 { line += " suppressed_before=\(swallowed)" }
            return line
        }
    }
}
