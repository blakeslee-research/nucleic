import Foundation

// Sub-second heartbeats on direct paths (platform plan B4, low-latency tier).
//
// There is no new wire frame. The sync wire already has a payload-free `.ping`, answered with
// `.pong` straight from the host's message loop, and `SyncClient.sendHeartbeatPing()` /
// `setPongObserver(_:)` expose its round trip. This file only schedules those pings at the
// heartbeat period and turns the answers (and the silences) into samples. Only LAN connections
// are ever probed: a relay or tailnet path has neither the latency nor the meaning.

/// One heartbeat slot. `rttMilliseconds == nil` means the slot passed unanswered.
public struct PathHeartbeatSample: Sendable, Equatable {
    public let deviceID: String
    public let at: Date
    public let rttMilliseconds: Double?

    public init(deviceID: String, at: Date, rttMilliseconds: Double?) {
        self.deviceID = deviceID
        self.at = at
        self.rttMilliseconds = rttMilliseconds
    }
}

/// Buffers samples between the monitor's drains and remembers which peers were last reached over
/// a direct path. The buffer is bounded; a consumer that stops draining loses the oldest slots.
public final class PathHeartbeatHub: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: [PathHeartbeatSample] = []
    private var direct: [String: Bool] = [:]
    private let capacity: Int

    public init(capacity: Int = 4096) { self.capacity = max(capacity, 1) }

    public func record(_ sample: PathHeartbeatSample) {
        lock.lock(); defer { lock.unlock() }
        buffer.append(sample)
        if buffer.count > capacity { buffer.removeFirst(buffer.count - capacity) }
        if direct[sample.deviceID] == nil { direct[sample.deviceID] = true }
    }

    /// Set whenever a connection to the peer becomes ready. Left alone when it drops: a peer
    /// that vanished from a LAN path is silent on a direct path, not on a different one.
    public func setDirect(_ deviceID: String, _ isDirect: Bool) {
        lock.lock(); defer { lock.unlock() }
        direct[deviceID] = isDirect
    }

    public func forget(_ deviceID: String) {
        lock.lock(); defer { lock.unlock() }
        direct[deviceID] = nil
        buffer.removeAll { $0.deviceID == deviceID }
    }

    /// Everything recorded since the last drain, oldest first, and each known peer's path kind.
    public func drain() -> (samples: [PathHeartbeatSample], direct: [String: Bool]) {
        lock.lock(); defer { lock.unlock() }
        defer { buffer.removeAll(keepingCapacity: true) }
        return (buffer, direct)
    }
}

/// Probes one live connection. Slot accounting: each tick first marks every ping still
/// unanswered as a miss, then sends the next. A late answer to a slot already counted as a miss
/// is dropped, not double counted. The channel is ordered, so answers pair with pings in order.
public final class PathHeartbeatSampler: @unchecked Sendable {
    private let deviceID: String
    private let interval: Duration
    private let hub: PathHeartbeatHub
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async throws -> Void
    private let sendPing: @Sendable () async -> Void
    private let lock = NSLock()
    /// One entry per ping in flight, oldest first; true once the slot was counted as a miss.
    private var inFlight: [Bool] = []
    private var task: Task<Void, Never>?

    public init(
        deviceID: String, interval: Duration = .milliseconds(100), hub: PathHeartbeatHub,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        sendPing: @escaping @Sendable () async -> Void
    ) {
        self.deviceID = deviceID
        self.interval = interval
        self.hub = hub
        self.now = now
        self.sleep = sleep
        self.sendPing = sendPing
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await self.sleep(self.interval)
            }
        }
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        task?.cancel()
        task = nil
    }

    /// One heartbeat slot: count the previous silence, then ping.
    func tick() async {
        let missed = beginSlot()
        let at = now()
        for _ in 0..<missed { hub.record(PathHeartbeatSample(deviceID: deviceID, at: at, rttMilliseconds: nil)) }
        await sendPing()
    }

    private func beginSlot() -> Int {
        lock.lock(); defer { lock.unlock() }
        let missed = inFlight.indices.filter { !inFlight[$0] }
        for index in missed { inFlight[index] = true }
        inFlight.append(false)
        if inFlight.count > 64 { inFlight.removeFirst(inFlight.count - 64) }
        return missed.count
    }

    private func takeOldest() -> Bool? {
        lock.lock(); defer { lock.unlock() }
        return inFlight.isEmpty ? nil : inFlight.removeFirst()
    }

    /// The connection answered the oldest ping in flight.
    public func pong(rtt: Duration) {
        guard let alreadyMissed = takeOldest(), !alreadyMissed else { return }
        let parts = rtt.components
        let milliseconds = Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
        hub.record(PathHeartbeatSample(deviceID: deviceID, at: now(), rttMilliseconds: milliseconds))
    }
}
