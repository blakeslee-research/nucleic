// What round U1 (OPT-2.6) added when the two descriptor-safe file-open implementations became one: each side gained
// the other side's access mode (`.update` for the app's descriptor opens, `.append` for the package's `FileHandle`
// opens), and a whole-file read with `limit: Int.max` returns the bytes instead of trapping (the app's old read loop
// computed `limit + 1`). These rows have no golden at the base: the first two did not compile there, and the third
// crashed the process. Review 5 (F6) added the package's `createExclusive(..., access: .append)` and `.read`, and
// the app's `.update` on a FIFO (bounded: it must not hang the run) and on a directory.

import Foundation
import Testing

@testable import HydrangeaCore
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

#if !os(Windows)

@Suite("Descriptor file opens: what the union added")
struct DescriptorFileOpenUnionTests {
    /// A fresh folder with one regular file `name` holding `contents`; removed by `remove()`.
    final class Folder {
        let root: String
        let file: String

        init(contents: String) throws {
            var template = Array((FileManager.default.temporaryDirectory.path + "/dfu-XXXXXX").utf8CString)
            guard let made = mkdtemp(&template) else { throw POSIXError(.EIO) }
            root = String(cString: made)
            file = root + "/name"
            guard FileManager.default.createFile(atPath: file, contents: Data(contents.utf8)) else {
                throw POSIXError(.EIO)
            }
        }

        func remove() { try? FileManager.default.removeItem(atPath: root) }
    }

    @Test("the app's openExisting(.update) opens read-write, without following a link at the name")
    func descriptorUpdateOpensReadWrite() throws {
        let folder = try Folder(contents: "abc\n")
        defer { folder.remove() }
        let descriptor = try DescriptorFileOpen.openExisting(folder.file, .update)
        defer { _ = close(descriptor) }
        let flags = fcntl(descriptor, F_GETFL)
        #expect(flags & O_ACCMODE == O_RDWR)
        #expect(flags & O_APPEND == 0)
        #expect(flags & O_NONBLOCK == 0)
        #expect(fcntl(descriptor, F_GETFD) & FD_CLOEXEC != 0)

        let link = folder.root + "/link"
        #expect(symlink(folder.file, link) == 0)
        #expect(throws: DescriptorFileOpen.Failure(code: ELOOP)) {
            _ = try DescriptorFileOpen.openExisting(link, .update)
        }
    }

    @Test("the package's openExisting(url, .append) appends at end-of-file, without following a link at the name")
    func fileHandleAppendAppends() throws {
        let folder = try Folder(contents: "abc\n")
        defer { folder.remove() }
        let handle = try TranscriptFileOpen.openExisting(URL(fileURLWithPath: folder.file), .append)
        let flags = fcntl(handle.fileDescriptor, F_GETFL)
        #expect(flags & O_ACCMODE == O_WRONLY)
        #expect(flags & O_APPEND != 0)
        try handle.write(contentsOf: Data("def\n".utf8))
        try handle.close()
        #expect(FileManager.default.contents(atPath: folder.file) == Data("abc\ndef\n".utf8))

        let link = folder.root + "/link"
        #expect(symlink(folder.file, link) == 0)
        do {
            _ = try TranscriptFileOpen.openExisting(URL(fileURLWithPath: link), .append)
            Issue.record("a link at the name was opened")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteUnknown)
            #expect((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(ELOOP))
        }
    }

    @Test("the package's createExclusive(url, mode:, access: .append) creates a new append-only file and refuses an existing name")
    func exclusiveCreateForAppend() throws {
        let folder = try Folder(contents: "abc\n")
        defer { folder.remove() }
        let fresh = URL(fileURLWithPath: folder.root + "/fresh-append")
        let handle = try TranscriptFileOpen.createExclusive(fresh, mode: 0o600, access: .append)
        let flags = fcntl(handle.fileDescriptor, F_GETFL)
        #expect(flags & O_ACCMODE == O_WRONLY)
        #expect(flags & O_APPEND != 0)
        try handle.write(contentsOf: Data("one\n".utf8))
        try handle.close()
        // A second handle appends after the first write whatever its own offset is.
        let again = try TranscriptFileOpen.openExisting(fresh, .append)
        try again.write(contentsOf: Data("two\n".utf8))
        try again.close()
        #expect(FileManager.default.contents(atPath: fresh.path) == Data("one\ntwo\n".utf8))

        // An existing regular file (two of them) and a dangling link at the name: refused, left alone, the link's
        // target never created.
        let dangling = folder.root + "/dangling"
        #expect(symlink(folder.root + "/nowhere", dangling) == 0)
        for existing in [folder.file, dangling, fresh.path] {
            do {
                _ = try TranscriptFileOpen.createExclusive(URL(fileURLWithPath: existing), mode: 0o600, access: .append)
                Issue.record("an existing entry was opened by an exclusive create: \(existing)")
            } catch let error as CocoaError {
                #expect(error.code == .fileWriteUnknown)
                #expect((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EEXIST))
            }
        }
        #expect(!FileManager.default.fileExists(atPath: folder.root + "/nowhere"))
        #expect(FileManager.default.contents(atPath: folder.file) == Data("abc\n".utf8))
    }

    @Test("the package's createExclusive(url, mode:, access: .read) creates a new read-only file and refuses an existing name")
    func exclusiveCreateForRead() throws {
        let folder = try Folder(contents: "abc\n")
        defer { folder.remove() }
        let fresh = URL(fileURLWithPath: folder.root + "/fresh-read")
        let handle = try TranscriptFileOpen.createExclusive(fresh, mode: 0o600, access: .read)
        defer { try? handle.close() }
        let flags = fcntl(handle.fileDescriptor, F_GETFL)
        #expect(flags & O_ACCMODE == O_RDONLY)
        #expect(flags & O_APPEND == 0)
        #expect(FileManager.default.fileExists(atPath: fresh.path))
        #expect(try handle.readToEnd() ?? Data() == Data())

        do {
            _ = try TranscriptFileOpen.createExclusive(URL(fileURLWithPath: folder.file), mode: 0o600, access: .read)
            Issue.record("an existing file was opened by an exclusive create")
        } catch let error as CocoaError {
            // Opened for reading, so the read family of codes, with the errno underneath.
            #expect(error.code == .fileReadUnknown)
            #expect((error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Int(EEXIST))
        }
        #expect(FileManager.default.contents(atPath: folder.file) == Data("abc\n".utf8))
    }

    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    /// Runs `body` on its own thread (never a cooperative one) and gives up after `seconds`; `release` runs on the
    /// deadline path to free a call that blocked.
    static func boundedRun<T: Sendable>(
        seconds: UInt64, release: @escaping @Sendable () -> Void, _ body: @escaping @Sendable () -> T
    ) async -> T? {
        let once = Once()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let thread = Thread {
                let value = body()
                if once.claim() { continuation.resume(returning: value) }
            }
            thread.start()
            Task {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                if once.claim() {
                    release()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    @Test("the app's openExisting(.update) refuses a FIFO (without blocking) and a directory")
    func descriptorUpdateRefusesSpecialEntries() async throws {
        let folder = try Folder(contents: "abc\n")
        defer { folder.remove() }
        let fifo = folder.root + "/fifo"
        #expect(mkfifo(fifo, 0o600) == 0)
        let directory = folder.root + "/directory"
        #expect(mkdir(directory, 0o700) == 0)

        // A FIFO: opened non-blocking and refused by `fstat` (EINVAL); never read from or written to. A hang is
        // released by opening the other end, and fails the test.
        let fifoResult = await Self.boundedRun(
            seconds: 20,
            release: {
                let other = open(fifo, O_RDONLY | O_NONBLOCK)
                if other >= 0 { _ = close(other) }
            },
            { () -> Int32 in
                do {
                    let descriptor = try DescriptorFileOpen.openExisting(fifo, .update)
                    _ = close(descriptor)
                    return 0
                } catch let failure as DescriptorFileOpen.Failure {
                    return failure.code
                } catch {
                    return -1
                }
            })
        #expect(fifoResult != nil, "openExisting(.update) on a FIFO did not return within the deadline")
        #expect(fifoResult == EINVAL, "FIFO: \(String(describing: fifoResult))")

        #expect(throws: DescriptorFileOpen.Failure(code: EISDIR)) {
            _ = try DescriptorFileOpen.openExisting(directory, .update)
        }
    }

    @Test("a whole-file read with limit Int.max returns the bytes on both sides (it used to trap in the app's)")
    func intMaxLimitDoesNotTrap() throws {
        let folder = try Folder(contents: "regular-contents\n")
        defer { folder.remove() }
        #expect(try DescriptorFileOpen.readRegularFile(folder.file, limit: Int.max) == Data("regular-contents\n".utf8))
        #expect(try DescriptorFileOpen.mapRegularFile(folder.file, limit: Int.max, strategy: .read)
            == Data("regular-contents\n".utf8))
        #expect(try TranscriptFileOpen.readContents(of: URL(fileURLWithPath: folder.file), limit: Int.max)
            == Data("regular-contents\n".utf8))
    }
}

#endif
