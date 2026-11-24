// The lane's native tail streams the agent's native transcript to standbys, and the agent can
// replace that file's name (it lives in the agent's own home) with a link to a user's file or a
// FIFO. These tests pin that the tail never reads through a link (nothing of the user's file goes
// out, the file is unchanged), creates nothing at a dangling link's target, returns promptly on a
// FIFO, and still streams a regular file as before. POSIX only: Windows keeps the Foundation
// behaviour.
#if !os(Windows)
import Foundation
import Testing
import HydrangeaCore
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import HydrangeaConvergence

@Suite("Lane native tail — no symbolic link, no blocking", .timeLimit(.minutes(1)))
struct LaneNativeTailNoFollowTests {
    private struct Scratch {
        let root: URL
        var native: URL { root.appendingPathComponent("home/native.jsonl") }
        var sentinel: URL { root.appendingPathComponent("outside/user-file") }
        var danglingTarget: URL { root.appendingPathComponent("outside/never-created") }
        var location: HydrangeaNativeTranscriptLocation {
            HydrangeaNativeTranscriptLocation(
                url: native, backendSessionID: "b", relativePath: "r.jsonl")
        }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("native-tail-nofollow-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: native.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: sentinel.deletingLastPathComponent(), withIntermediateDirectories: true)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private static func appendedBytes(_ ops: [LaneOp]) -> Data {
        var bytes = Data()
        for op in ops {
            if case .nativeAppend(_, _, _, let chunk) = op { bytes.append(chunk) }
        }
        return bytes
    }

    @Test func aRegularNativeFileStillStreamsItsBytes() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let bytes = Data(#"{"type":"user"}"#.utf8)
        try bytes.write(to: scratch.native)
        var tail = LaneNativeTail()
        #expect(tail.poll(scratch.location) == [.nativeAppend(
            backendSessionID: "b", relativePath: "r.jsonl", offset: 0, bytes: bytes)])
    }

    @Test func aLinkAtTheNativeNameStreamsNothingAndLeavesTheTargetAlone() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let secret = Data("USER-SECRET-\(UUID().uuidString)".utf8)
        try secret.write(to: scratch.sentinel)
        let modified = Date(timeIntervalSince1970: 1_500_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: modified], ofItemAtPath: scratch.sentinel.path)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.native.path, withDestinationPath: scratch.sentinel.path)

        var tail = LaneNativeTail()
        let ops = tail.poll(scratch.location)
        #expect(ops.isEmpty)
        #expect(Self.appendedBytes(ops).range(of: secret) == nil)
        #expect(tail.offset == 0)
        #expect(try Data(contentsOf: scratch.sentinel) == secret)
        let attributes = try FileManager.default.attributesOfItem(atPath: scratch.sentinel.path)
        #expect(attributes[.modificationDate] as? Date == modified)
        #expect((attributes[.size] as? NSNumber)?.intValue == secret.count)
    }

    @Test func aLinkSwappedInAfterStreamingStartedSendsNothingOfTheTarget() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try Data("abc".utf8).write(to: scratch.native)
        var tail = LaneNativeTail()
        _ = tail.poll(scratch.location)
        let secret = Data("abcUSER-SECRET".utf8)  // shares the streamed prefix: an append if read
        try secret.write(to: scratch.sentinel)
        try FileManager.default.removeItem(at: scratch.native)
        try FileManager.default.createSymbolicLink(
            atPath: scratch.native.path, withDestinationPath: scratch.sentinel.path)
        let ops = tail.poll(scratch.location)
        #expect(ops.isEmpty)
        #expect(try Data(contentsOf: scratch.sentinel) == secret)
    }

    @Test func aDanglingLinkAtTheNativeNameStreamsNothingAndCreatesNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.createSymbolicLink(
            atPath: scratch.native.path, withDestinationPath: scratch.danglingTarget.path)
        var tail = LaneNativeTail()
        #expect(tail.poll(scratch.location).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: scratch.danglingTarget.path))
    }

    @Test func aFIFOAtTheNativeNameReturnsPromptly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(mkfifo(scratch.native.path, 0o600) == 0)
        let location = scratch.location
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var ops: [LaneOp]?
            func set(_ value: [LaneOp]) { lock.lock(); ops = value; lock.unlock() }
            func get() -> [LaneOp]? { lock.lock(); defer { lock.unlock() }; return ops }
        }
        let result = Box()
        DispatchQueue.global().async {
            var tail = LaneNativeTail()
            result.set(tail.poll(location))
            done.signal()
        }
        let timedOut = done.wait(timeout: .now() + 10) == .timedOut
        if timedOut {
            // Release a blocked open so no thread stays parked, then fail.
            let released = open(scratch.native.path, O_RDWR | O_NONBLOCK)
            _ = done.wait(timeout: .now() + 5)
            if released >= 0 { _ = close(released) }
        }
        #expect(!timedOut)
        #expect(result.get()?.isEmpty == true)
    }
}
#endif
