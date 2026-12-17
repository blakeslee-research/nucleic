import Foundation

// The allocation probe's INTERFACE, as the scenario code sees it. The probe itself (the code that
// counts allocations) lives in the executable, in main.swift, and is handed over through
// `AllocProbe.backend` before `runWireBenchmark` runs. Nothing in this library defines an allocator
// symbol: on Linux the counting needs `malloc` and `free` hooks, and a library that the package's
// single test binary links must not carry them (the compiler says those names are reserved for the
// runtime and will refuse them in a later release). Linked into the test bundle, the scenarios run
// without a backend: every allocation metric is then left out and the run says so.
//
// What a backend counts: how many allocations, how many bytes, how many of them payload-sized (a
// payload-sized allocation is a copy of the payload), and the peak of live heap bytes, only between
// `begin` and `end`.

public struct AllocStats: Sendable {
    public var count = 0
    public var bytes = 0
    /// Allocations of at least `bigThreshold` bytes, and their total size.
    public var bigCount = 0
    public var bigBytes = 0
    public var reallocCount = 0
    /// Highest live heap bytes above the level at `begin` (frees of older blocks lower the level).
    public var peakLiveBytes = 0

    public init(
        count: Int = 0, bytes: Int = 0, bigCount: Int = 0, bigBytes: Int = 0, reallocCount: Int = 0,
        peakLiveBytes: Int = 0
    ) {
        self.count = count
        self.bytes = bytes
        self.bigCount = bigCount
        self.bigBytes = bigBytes
        self.reallocCount = reallocCount
        self.peakLiveBytes = peakLiveBytes
    }
}

public enum AllocProbe {
    /// What the executable supplies: how to count.
    public struct Backend: @unchecked Sendable {
        public var name: String
        /// Run once before the self-test (Darwin: hooks `malloc_logger`).
        public var install: () -> Void
        public var begin: (_ bigThreshold: Int) -> Void
        public var end: () -> AllocStats

        public init(
            name: String, install: @escaping () -> Void,
            begin: @escaping (Int) -> Void, end: @escaping () -> AllocStats
        ) {
            self.name = name
            self.install = install
            self.begin = begin
            self.end = end
        }
    }

    /// Set by the executable before the run; nil in a test bundle.
    nonisolated(unsafe) public static var backend: Backend?

    /// Set by `install`.
    nonisolated(unsafe) static var supported = false

    static var description: String {
        guard let backend else { return "unavailable (no backend linked)" }
        return supported ? backend.name : "unavailable"
    }

    /// Installs the backend and checks that allocations are seen.
    static func install() {
        guard let backend else { supported = false; return }
        backend.install()
        // Self-test: 64 allocations of a distinctive size must be counted.
        backend.begin(5000)
        var keep: [UnsafeMutableRawPointer] = []
        keep.reserveCapacity(64)
        for _ in 0..<64 { keep.append(malloc(6000)!) }
        let s = backend.end()
        for p in keep { free(p) }
        supported = s.bigCount >= 64
    }

    static func begin(bigThreshold: Int) {
        backend?.begin(bigThreshold)
    }

    static func end() -> AllocStats {
        backend?.end() ?? AllocStats()
    }

    /// Runs `body` and returns what it allocated.
    static func measure(bigThreshold: Int, _ body: () throws -> Void) rethrows -> AllocStats {
        begin(bigThreshold: bigThreshold)
        do { try body() } catch { _ = end(); throw error }
        return end()
    }
}

/// The program, for the executable's `main.swift` (the smoke test calls `runBenchmark` through
/// `@testable import`; an executable in another module cannot).
public func runWireBenchmark(arguments: [String], emit: (String) -> Void) async -> Int32 {
    await runBenchmark(arguments: arguments, emit: emit)
}
