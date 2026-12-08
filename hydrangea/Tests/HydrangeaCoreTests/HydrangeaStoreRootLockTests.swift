import Foundation
import Testing

@testable import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// The store-root claim (node tenancy §3.11, T0): one node per store root, a second opener fails
/// closed naming the holder, and a dead holder's lock is freed by the kernel, not by pid guessing.
@Suite("Store-root lock", .serialized)
struct HydrangeaStoreRootLockTests {
    private func freshRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("store-root-lock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func holder(_ program: String = "tests", hostID: String? = nil) -> HydrangeaStoreRootHolder {
        .current(program: program, version: "1.2.3", hostID: hostID)
    }

    @Test func aSecondOpenerInTheSameProcessFailsClosedNamingTheHolder() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder("first"))
        defer { first.release() }
        do {
            _ = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder("second"))
            Issue.record("a second claim on a held root must throw")
        } catch let error as HydrangeaStoreRootLockError {
            guard case .held(let heldRoot, let recorded) = error else {
                Issue.record("expected .held, got \(error)")
                return
            }
            #expect(heldRoot == root.path)
            #expect(recorded?.pid == getpid())
            #expect(recorded?.program == "first")
            #expect(recorded?.version == "1.2.3")
            #expect(error.description.contains("pid \(getpid()) (first 1.2.3)"))
        }
    }

    @Test func aRootLastClaimedByAnotherHostIDIsRefused() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        try first.recordHostID("host-a")
        first.release()

        let same = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        try same.recordHostID("host-a")  // its own root: fine
        same.release()

        let other = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        defer { other.release() }
        #expect(throws: HydrangeaStoreRootLockError.foreignHost(
            root: root.path, recorded: "host-a", expected: "host-b")) {
            try other.recordHostID("host-b")
        }
        // The refusal leaves the record naming the rightful host, so a retry is refused too.
        #expect(HydrangeaStoreRootLock.readHolder(storeRoot: root)?.hostID == "host-a")
        other.release()
        let retry = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        defer { retry.release() }
        #expect(throws: HydrangeaStoreRootLockError.self) { try retry.recordHostID("host-b") }
    }

    // MARK: - Across processes

    // MARK: - Waiting on a child without a run loop

}
