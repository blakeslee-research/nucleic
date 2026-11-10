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

    @Test func theLockAndItsHolderRecordLiveUnderTheHydrangeaSubtree() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let claim = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        defer { claim.release() }
        #expect(claim.lockURL.path == root.appendingPathComponent("hydrangea/owner.lock").path)
        #expect(claim.holderURL.path == root.appendingPathComponent("hydrangea/owner.json").path)
        #expect(FileManager.default.fileExists(atPath: claim.lockURL.path))
        #expect(claim.isHeld)
        #expect(claim.previousHolder == nil)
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

    @Test func holderInfoIsReadableWhileTheLockIsHeld() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let claim = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder("reader"))
        defer { claim.release() }
        let read = try #require(HydrangeaStoreRootLock.readHolder(storeRoot: root))
        #expect(read == claim.holder)
        try claim.recordHostID("host-a")
        #expect(HydrangeaStoreRootLock.readHolder(storeRoot: root)?.hostID == "host-a")
    }

    @Test func releaseFreesTheRootAndTheNextClaimSeesThePreviousHolder() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder("first"))
        try first.recordHostID("host-a")
        first.release()
        #expect(!first.isHeld)
        first.release()  // idempotent

        let second = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder("second"))
        defer { second.release() }
        #expect(second.previousHolder?.program == "first")
        #expect(second.previousHolder?.hostID == "host-a")
        #expect(HydrangeaStoreRootLock.readHolder(storeRoot: root)?.program == "second")
    }

    @Test func deinitReleasesTheClaim() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let scoped = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
            #expect(scoped.isHeld)
        }
        let again = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        again.release()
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

    @Test func theProcessClaimIsSharedWithinTheProcessAndReleasable() throws {
        let root = try freshRoot()
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: root)
            try? FileManager.default.removeItem(at: root)
        }
        let first = try HydrangeaStoreRootLock.claimForProcess(storeRoot: root, holder: holder())
        let second = try HydrangeaStoreRootLock.claimForProcess(storeRoot: root, holder: holder())
        #expect(first === second)
        #expect(HydrangeaStoreRootLock.processClaim(storeRoot: root) === first)
        // A strict claim (another node in this process) still fails against it.
        #expect(throws: HydrangeaStoreRootLockError.self) {
            _ = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        }
        HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: root)
        #expect(!first.isHeld)
        #expect(HydrangeaStoreRootLock.processClaim(storeRoot: root) == nil)
        let fresh = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        fresh.release()
    }

    @Test func anUnusableRootIsReportedNotHeld() throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // A regular file where the `hydrangea/` directory must go.
        try Data("x".utf8).write(to: root.appendingPathComponent("hydrangea"))
        do {
            _ = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
            Issue.record("a root whose subtree cannot be created must throw")
        } catch let error as HydrangeaStoreRootLockError {
            guard case .unavailable = error else {
                Issue.record("expected .unavailable, got \(error)")
                return
            }
        }
    }

    // MARK: - Across processes

    /// A child that flocks the lock file exclusively, prints `locked`, then sleeps until killed.
    /// Needs python3 or perl (both call flock(2) directly); absent both, the case is skipped.
    private static func lockingChild(path: String) -> (executable: String, arguments: [String])? {
        let fm = FileManager.default
        for python in ["/usr/bin/python3", "/usr/local/bin/python3", "/opt/homebrew/bin/python3"]
        where fm.isExecutableFile(atPath: python) {
            return (python, [
                "-c",
                "import fcntl,sys,time\nf=open(sys.argv[1],'a')\nfcntl.flock(f,fcntl.LOCK_EX)\n"
                    + "print('locked',flush=True)\ntime.sleep(60)\n",
                path,
            ])
        }
        for perl in ["/usr/bin/perl", "/usr/local/bin/perl"] where fm.isExecutableFile(atPath: perl) {
            return (perl, [
                "-e",
                "use Fcntl qw(:flock); $|=1; open(my $f, '>>', $ARGV[0]) or exit 3; "
                    + "flock($f, LOCK_EX) or exit 4; print \"locked\\n\"; sleep 60;",
                path,
            ])
        }
        return nil
    }

    @Test func aRootHeldByAChildProcessFailsClosedAndFreesWhenTheChildDies() async throws {
        let root = try freshRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let lockPath = HydrangeaStoreRootLock.lockDirectory(forStoreRoot: root)
            .appendingPathComponent(HydrangeaStoreRootLock.lockFileName)
        try FileManager.default.createDirectory(
            at: lockPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let child = Self.lockingChild(path: lockPath.path) else {
            print("skipped: neither python3 nor perl is available to hold a lock from a child")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: child.executable)
        process.arguments = child.arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        // Wait for the child to report the lock (bounded).
        let reader = output.fileHandleForReading
        let ready = await Task.detached { () -> Bool in
            var seen = Data()
            while !String(decoding: seen, as: UTF8.self).contains("locked") {
                let chunk = reader.availableData
                if chunk.isEmpty { return false }
                seen.append(chunk)
            }
            return true
        }.value
        try #require(ready, "the child never took the lock")

        do {
            _ = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
            Issue.record("a root another process holds must throw")
        } catch let error as HydrangeaStoreRootLockError {
            guard case .held(_, let recorded) = error else {
                Issue.record("expected .held, got \(error)")
                return
            }
            // The child wrote no owner.json: the refusal says so rather than guessing.
            #expect(recorded == nil)
            #expect(error.description.contains("unknown holder"))
        }

        // The kernel drops a dead holder's lock: no pid probing, no stale-lock cleanup.
        process.terminate()
        process.waitUntilExit()
        let claim = try HydrangeaStoreRootLock.acquire(storeRoot: root, holder: holder())
        #expect(claim.isHeld)
        claim.release()
    }
}
