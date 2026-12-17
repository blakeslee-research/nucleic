#if os(macOS)
import Foundation
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesDarwin

/// Lease stdin flow control, stage 1: the Darwin container handle's stdin source (`StreamReader`) paces a writer by the
/// framework's relay, which asks for element k+1 only after it wrote element k into the guest
/// (`LinuxProcess.startStdinRelay`). The relay is played here by a task that "writes" each element
/// only when the test grants it.
@Suite("Containerized stdin: paced writes (lease stdin flow control, stage 1)", .serialized, .timeLimit(.minutes(2)))
struct ContainerizedStdinPacingTests {
    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        private var error: (any Error)?
        private var items: [Data] = []
        func set(_ error: (any Error)? = nil) {
            lock.withLock {
                value = true
                self.error = error
            }
        }
        func add(_ data: Data) { lock.withLock { items.append(data) } }
        var isSet: Bool { lock.withLock { value } }
        var thrown: (any Error)? { lock.withLock { error } }
        var got: [Data] { lock.withLock { items } }
    }

    private func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Never settles: the process has not exited.
    static let running: @Sendable () async -> Void = {
        try? await Task.sleep(for: .seconds(3600))
    }

    /// The framework's relay: takes an element, then writes it once the test grants a permit, then
    /// asks for the next. Returns when the stream ends.
    private func relay(_ stream: AsyncStream<Data>, _ permits: AsyncStream<Void>, _ log: Flag) -> Task<Void, Never> {
        Task {
            var granted = permits.makeAsyncIterator()
            for await data in stream {
                log.add(data)
                _ = await granted.next()
            }
        }
    }

    @Test("A paced write returns once the relay wrote it and asked for the next element")
    func aPacedWriteWaitsForTheRelay() async throws {
        let stdin = StreamReader()
        let (permits, grant) = AsyncStream<Void>.makeStream()
        let log = Flag()
        let relay = relay(stdin.stream(), permits, log)
        let done = Flag()
        let writer = Task {
            do {
                try await stdin.writePaced(Data("one".utf8), exit: Self.running)
                done.set()
            } catch {
                done.set(error)
            }
        }
        #expect(await eventually { log.got == [Data("one".utf8)] })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!done.isSet, "handed to the relay, not yet written")
        grant.yield()
        #expect(await eventually { done.isSet })
        #expect(done.thrown == nil)
        stdin.finish()
        await relay.value
        grant.finish()
        writer.cancel()
    }

    @Test("Unpaced writes keep their order and framing, and a paced one follows them")
    func orderAndFraming() async throws {
        let stdin = StreamReader()
        let stream = stdin.stream()
        stdin.send(Data("line".utf8))
        stdin.write(Data("raw".utf8))
        stdin.write(Data())
        #expect(stdin.queuedCount == 2, "an empty write is not an element")
        let paced = Task { try await stdin.writePaced(Data("paced".utf8), exit: Self.running) }
        #expect(await eventually { stdin.queuedCount == 3 })
        stdin.finish()
        var got: [Data] = []
        for await data in stream { got.append(data) }
        #expect(got == [Data("line\n".utf8), Data("raw".utf8), Data("paced".utf8)])
        // The relay asked once more after "paced" (and got the end): it was written.
        try await paced.value
    }

    @Test("The process ends while a paced write waits (the relay stopped after a failed write): it throws; later ones fail at once")
    func aPacedWriteFailsWhenTheProcessEnds() async throws {
        let stdin = StreamReader()
        let (permits, grant) = AsyncStream<Void>.makeStream()
        let log = Flag()
        let relay = relay(stdin.stream(), permits, log)
        let (exited, exit) = AsyncStream<Void>.makeStream()
        let exitWait: @Sendable () async -> Void = { for await _ in exited { return } }
        let done = Flag()
        let writer = Task {
            do {
                try await stdin.writePaced(Data("lost".utf8), exit: exitWait)
                done.set()
            } catch {
                done.set(error)
            }
        }
        #expect(await eventually { log.got.count == 1 })
        // The relay's write failed: it never asks again. The process exits.
        exit.yield()
        #expect(await eventually { done.isSet })
        #expect(done.thrown as? ProcessStdinPacingError == .ended)
        await #expect(throws: ProcessStdinPacingError.self) {
            try await stdin.writePaced(Data("after".utf8), exit: exitWait)
        }
        grant.finish()
        await relay.value
        writer.cancel()
    }

    @Test("A paced write after the end of stdin throws closed")
    func aPacedWriteAfterFinishThrows() async throws {
        let stdin = StreamReader()
        _ = stdin.stream()
        stdin.finish()
        await #expect(throws: ProcessStdinPacingError.closed) {
            try await stdin.writePaced(Data("late".utf8), exit: Self.running)
        }
    }

    @Test("The relay's task cancelled while it waits for an element: the stream ends, nothing hangs")
    func aCancelledRelayEnds() async throws {
        let stdin = StreamReader()
        let stream = stdin.stream()
        let relay = Task {
            var count = 0
            for await _ in stream { count += 1 }
            return count
        }
        try? await Task.sleep(for: .milliseconds(50))
        relay.cancel()
        #expect(await relay.value == 0)
    }
}
#endif
