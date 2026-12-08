import Foundation
import HydrangeaProtocol
import Testing
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Scheduling contracts of the mesh-wide AFM queue (docs/HYDRANGEA_RUNNER.md §5, item 6):
/// priority→device-class placement, the Apple Silicon power bias, cross-device parallelism,
/// deadlines, disconnect re-dispatch, and result correlation.
@Suite struct MeshIntelligenceQueueTests {
    /// A scripted worker: records what it's handed and, when `reply` is set, answers through
    /// the queue like a real device would.
    private actor Worker {
        private(set) var received: [WireIntelligenceRequest] = []
        private let reply: (@Sendable (WireIntelligenceRequest) -> WireIntelligenceResult?)?
        private let queue: MeshIntelligenceQueue
        private let deviceID: String

        init(
            deviceID: String, queue: MeshIntelligenceQueue,
            reply: (@Sendable (WireIntelligenceRequest) -> WireIntelligenceResult?)? = nil
        ) {
            self.deviceID = deviceID
            self.queue = queue
            self.reply = reply
        }

        func handle(_ request: WireIntelligenceRequest) async {
            received.append(request)
            if let result = reply?(request) {
                await queue.receiveResult(result, from: deviceID)
            }
        }
        func requests() -> [WireIntelligenceRequest] { received }
    }

    private func register(
        _ worker: Worker, as deviceID: String, on queue: MeshIntelligenceQueue,
        connectionID: String = "c1", deviceClass: IntelligenceDeviceClass, chip: String? = nil
    ) async {
        await queue.registerWorker(
            deviceID: deviceID, connectionID: connectionID,
            profile: IntelligenceWorkerProfile(deviceClass: deviceClass, chip: chip),
            send: { request in await worker.handle(request) })
    }

    private func request(
        _ id: String, priority: IntelligencePriority, deadline: Double = 3
    ) -> WireIntelligenceRequest {
        WireIntelligenceRequest(
            id: id, kind: .summarizeBashCommand, inputs: ["swift test"],
            deadlineSeconds: deadline, priority: priority)
    }

    /// An echo reply: answers every request with its own id as the output.
    private static let echo: @Sendable (WireIntelligenceRequest) -> WireIntelligenceResult? = {
        WireIntelligenceResult(id: $0.id, outputs: ["echo:\($0.id)"])
    }

    @Test func workerDisconnectRedispatchesToAnother() async {
        let queue = MeshIntelligenceQueue()
        let flaky = Worker(deviceID: "flaky", queue: queue)  // strongest chip; never answers
        await register(flaky, as: "flaky", on: queue, deviceClass: .desktop, chip: "Apple M4 Ultra")

        async let pending = queue.submit(request("j", priority: .completion, deadline: 3))
        _ = await poll { await flaky.requests() }
        #expect(await flaky.requests().map(\.id) == ["j"])

        // The flaky device drops; a healthy one is (already/newly) around to pick the job up.
        let healthy = Worker(deviceID: "healthy", queue: queue, reply: Self.echo)
        await register(healthy, as: "healthy", on: queue, deviceClass: .desktop, chip: "Apple M1")
        await queue.unregisterWorker(deviceID: "flaky", connectionID: "c1")

        let result = await pending
        #expect(result?.outputs == ["echo:j"])
    }

    @Test func resultsCorrelateAndStaleOnesDrop() async {
        let queue = MeshIntelligenceQueue()
        let mac = Worker(deviceID: "mac", queue: queue)
        await register(mac, as: "mac", on: queue, deviceClass: .desktop, chip: "Apple M3")

        async let pending = queue.submit(request("j", priority: .background, deadline: 3))
        _ = await poll { await mac.requests() }

        // An answer from a device the job wasn't dispatched to is dropped…
        await queue.receiveResult(
            WireIntelligenceResult(id: "j", outputs: ["forged"]), from: "someone-else")
        // …the real worker's answer resolves the submitter.
        await queue.receiveResult(
            WireIntelligenceResult(id: "j", outputs: ["real"]), from: "mac")
        #expect(await pending?.outputs == ["real"])
    }

}
