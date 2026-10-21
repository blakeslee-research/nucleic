#if os(Linux)
import Foundation
import Testing
@testable import HydrangeaHostSensing
import HydrangeaProtocol

/// The inotify backend under the shared registry (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md
/// §12): many watches are read by one thread, deliver on the queue they were given, and leave the
/// reader when cancelled.
@Suite(.serialized) struct LinuxInotifySharedReaderTests {
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String: [HydrangeaTreeWatchEvent]] = [:]
        private var offQueue = 0
        func add(_ root: String, _ batch: [HydrangeaTreeWatchEvent], onQueue: Bool) {
            lock.withLock {
                events[root, default: []].append(contentsOf: batch)
                if !onQueue { offQueue += 1 }
            }
        }
        func paths(_ root: String) -> Set<String> { lock.withLock { Set((events[root] ?? []).map(\.path)) } }
        var deliveriesOffQueue: Int { lock.withLock { offQueue } }
    }

    private static func inotifyThreads() -> Int {
        let tasks = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/task")) ?? []
        return tasks.filter {
            let name = (try? String(contentsOfFile: "/proc/self/task/\($0)/comm", encoding: .utf8)) ?? ""
            return name.hasPrefix("hydrangea.inot")
        }.count
    }

    @Test func manyWatchesShareOneReaderThread() async throws {
        let base = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("inotify-shared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(atPath: base) }
        let roots = (0..<6).map { "\(base)/tree\($0)" }
        for root in roots {
            try FileManager.default.createDirectory(
                atPath: root + "/deep", withIntermediateDirectories: true)
        }
        let backend = LinuxInotifyTreeChangeSource()
        let queue = DispatchQueue(label: "test.inotify.shared")
        let key = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: key, value: true)
        let received = Received()
        let before = LinuxInotifyReader.shared.count
        let handles = roots.map { root in
            backend.watch(root: root, on: queue) { batch in
                received.add(root, batch, onQueue: DispatchQueue.getSpecific(key: key) == true)
            }
        }
        for _ in 0..<200 where LinuxInotifyReader.shared.count < before + roots.count {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(LinuxInotifyReader.shared.count == before + roots.count)
        #expect(Self.inotifyThreads() == 1)

        for root in roots {
            try "x\n".write(toFile: root + "/deep/file.txt", atomically: false, encoding: .utf8)
        }
        for _ in 0..<200 where roots.contains(where: { !received.paths($0).contains("deep/file.txt") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        for root in roots { #expect(received.paths(root).contains("deep/file.txt")) }
        #expect(received.deliveriesOffQueue == 0)

        for handle in handles { handle.cancel() }
        for _ in 0..<200 where LinuxInotifyReader.shared.count > before {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(LinuxInotifyReader.shared.count == before)
    }
}
#endif
