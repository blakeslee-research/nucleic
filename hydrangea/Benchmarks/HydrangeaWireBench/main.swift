import Foundation
import HydrangeaWireBenchScenarios
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// hydrangea-wire-bench: the wire-path benchmark of OPT-1.1 (zero-copy CBOR, single-copy Noise,
// priority mesh). The program is `runWireBenchmark` in the HydrangeaWireBenchScenarios library;
// see Harness.swift there for the options and the output format.
//
//   swift build -c release --product hydrangea-wire-bench
//   .build/release/hydrangea-wire-bench                 # everything, text lines
//   .build/release/hydrangea-wire-bench --json          # one JSON document
//   .build/release/hydrangea-wire-bench --filter noise  # one scenario group
//   .build/release/hydrangea-wire-bench --quick         # smoke run (what the test runs)
//
// This is a tool: it adds no product code and no public declaration.
//
// THE ALLOCATION PROBE lives here and only here (it used to be in the scenarios' AllocProbe.swift):
// on Linux it defines `malloc`, `calloc`, `realloc`, `free`, `posix_memalign`, `aligned_alloc` and
// `memalign`, names the compiler reserves for the runtime, and a library that the package's one test
// binary links must not define them. The linker exports the hooks because libc and the Swift
// runtime reference them, so every allocation in the process (the runtime's included) comes through
// here; they call glibc's own `__libc_*` entry points. Counting is off except between `begin` and
// `end`, so the timing scenarios pay one relaxed load per allocation. Darwin: `malloc_logger`, the
// hook libsystem_malloc calls for every allocation and free when it is set (what MallocStackLogging
// uses); live bytes come from `malloc_size`. The scenarios reach the probe through
// `AllocProbe.backend`, set below. A test bundle links the scenarios without this file, so it has
// no probe: its allocation metrics are left out.

// All counters are plain Atomics at global scope: no allocation, no lazy initialiser that could
// re-enter the hooks.
private let enabledFlag = Atomic<Int>(0)
private let bigThresholdValue = Atomic<Int>(Int.max)
private let allocCount = Atomic<Int>(0)
private let allocBytes = Atomic<Int>(0)
private let bigCount = Atomic<Int>(0)
private let bigBytes = Atomic<Int>(0)
private let reallocCount = Atomic<Int>(0)
private let liveBytes = Atomic<Int>(0)
private let peakLive = Atomic<Int>(0)

@inline(__always) private func recordAlloc(requested: Int, usable: Int) {
    allocCount.wrappingAdd(1, ordering: .relaxed)
    allocBytes.wrappingAdd(requested, ordering: .relaxed)
    if requested >= bigThresholdValue.load(ordering: .relaxed) {
        bigCount.wrappingAdd(1, ordering: .relaxed)
        bigBytes.wrappingAdd(requested, ordering: .relaxed)
    }
    let now = liveBytes.wrappingAdd(usable, ordering: .relaxed).newValue
    var seen = peakLive.load(ordering: .relaxed)
    while now > seen {
        let r = peakLive.compareExchange(expected: seen, desired: now, ordering: .relaxed)
        if r.exchanged { break }
        seen = r.original
    }
}

@inline(__always) private func recordFree(usable: Int) {
    liveBytes.wrappingSubtract(usable, ordering: .relaxed)
}

// MARK: - The backend handed to the scenarios

private func probeBegin(_ bigThreshold: Int) {
    enabledFlag.store(0, ordering: .sequentiallyConsistent)
    allocCount.store(0, ordering: .relaxed)
    allocBytes.store(0, ordering: .relaxed)
    bigCount.store(0, ordering: .relaxed)
    bigBytes.store(0, ordering: .relaxed)
    reallocCount.store(0, ordering: .relaxed)
    liveBytes.store(0, ordering: .relaxed)
    peakLive.store(0, ordering: .relaxed)
    bigThresholdValue.store(bigThreshold, ordering: .relaxed)
    enabledFlag.store(1, ordering: .sequentiallyConsistent)
}

private func probeEnd() -> AllocStats {
    enabledFlag.store(0, ordering: .sequentiallyConsistent)
    return AllocStats(
        count: allocCount.load(ordering: .relaxed),
        bytes: allocBytes.load(ordering: .relaxed),
        bigCount: bigCount.load(ordering: .relaxed),
        bigBytes: bigBytes.load(ordering: .relaxed),
        reallocCount: reallocCount.load(ordering: .relaxed),
        peakLiveBytes: peakLive.load(ordering: .relaxed))
}

private func makeBackend() -> AllocProbe.Backend {
    #if os(Linux)
    let name = "interposed malloc (glibc __libc_*)"
    #elseif canImport(Darwin)
    let name = "malloc_logger"
    #else
    let name = "unavailable"
    #endif
    return AllocProbe.Backend(
        name: name,
        install: {
            #if canImport(Darwin)
            installDarwinLogger()
            #endif
        },
        begin: probeBegin, end: probeEnd)
}

// MARK: - Linux: interposed allocator entry points

#if os(Linux)

@_silgen_name("malloc_usable_size") private func malloc_usable_size(_ pointer: UnsafeMutableRawPointer) -> Int
@_silgen_name("__libc_malloc") private func libcMalloc(_ size: Int) -> UnsafeMutableRawPointer?
@_silgen_name("__libc_free") private func libcFree(_ pointer: UnsafeMutableRawPointer?)
@_silgen_name("__libc_calloc") private func libcCalloc(_ n: Int, _ size: Int) -> UnsafeMutableRawPointer?
@_silgen_name("__libc_realloc")
private func libcRealloc(_ pointer: UnsafeMutableRawPointer?, _ size: Int) -> UnsafeMutableRawPointer?
@_silgen_name("__libc_memalign")
private func libcMemalign(_ alignment: Int, _ size: Int) -> UnsafeMutableRawPointer?

@_cdecl("malloc")
public func hydrangeaBenchMalloc(_ size: Int) -> UnsafeMutableRawPointer? {
    let p = libcMalloc(size)
    if enabledFlag.load(ordering: .relaxed) != 0, let p {
        recordAlloc(requested: size, usable: malloc_usable_size(p))
    }
    return p
}

@_cdecl("calloc")
public func hydrangeaBenchCalloc(_ n: Int, _ size: Int) -> UnsafeMutableRawPointer? {
    let p = libcCalloc(n, size)
    if enabledFlag.load(ordering: .relaxed) != 0, let p {
        recordAlloc(requested: n &* size, usable: malloc_usable_size(p))
    }
    return p
}

@_cdecl("realloc")
public func hydrangeaBenchRealloc(
    _ pointer: UnsafeMutableRawPointer?, _ size: Int
) -> UnsafeMutableRawPointer? {
    if enabledFlag.load(ordering: .relaxed) == 0 { return libcRealloc(pointer, size) }
    let old = pointer.map { malloc_usable_size($0) } ?? 0
    let p = libcRealloc(pointer, size)
    if let p {
        reallocCount.wrappingAdd(1, ordering: .relaxed)
        if pointer != nil { recordFree(usable: old) }
        recordAlloc(requested: size, usable: malloc_usable_size(p))
    }
    return p
}

@_cdecl("free")
public func hydrangeaBenchFree(_ pointer: UnsafeMutableRawPointer?) {
    if enabledFlag.load(ordering: .relaxed) != 0, let pointer {
        recordFree(usable: malloc_usable_size(pointer))
    }
    libcFree(pointer)
}

@_cdecl("memalign")
public func hydrangeaBenchMemalign(_ alignment: Int, _ size: Int) -> UnsafeMutableRawPointer? {
    let p = libcMemalign(alignment, size)
    if enabledFlag.load(ordering: .relaxed) != 0, let p {
        recordAlloc(requested: size, usable: malloc_usable_size(p))
    }
    return p
}

@_cdecl("aligned_alloc")
public func hydrangeaBenchAlignedAlloc(_ alignment: Int, _ size: Int) -> UnsafeMutableRawPointer? {
    hydrangeaBenchMemalign(alignment, size)
}

@_cdecl("posix_memalign")
public func hydrangeaBenchPosixMemalign(
    _ out: UnsafeMutablePointer<UnsafeMutableRawPointer?>, _ alignment: Int, _ size: Int
) -> Int32 {
    guard let p = hydrangeaBenchMemalign(alignment, size) else { return ENOMEM }
    out.pointee = p
    return 0
}

#endif

// MARK: - Darwin: malloc_logger

#if canImport(Darwin)

private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

private func darwinLog(
    _ type: UInt32, _ arg1: UInt, _ arg2: UInt, _ arg3: UInt, _ result: UInt, _ skip: UInt32
) {
    guard enabledFlag.load(ordering: .relaxed) != 0 else { return }
    let allocate = type & 2 != 0
    let deallocate = type & 4 != 0
    // free:            type 4|8,   arg1 zone, arg2 pointer
    // malloc/calloc:   type 2|8,   arg1 zone, arg2 size, result pointer
    // realloc:         type 2|4|8, arg1 zone, arg2 old pointer, arg3 new size, result new pointer
    if deallocate {
        let old = arg2
        if old != 0, let p = UnsafeRawPointer(bitPattern: old) { recordFree(usable: malloc_size(p)) }
    }
    if allocate {
        let size = deallocate ? Int(arg3) : Int(arg2)
        if deallocate { reallocCount.wrappingAdd(1, ordering: .relaxed) }
        if result != 0, let p = UnsafeRawPointer(bitPattern: result) {
            recordAlloc(requested: size, usable: malloc_size(p))
        }
    }
}

private func installDarwinLogger() {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return }
    let slot = symbol.assumingMemoryBound(to: MallocLogger?.self)
    slot.pointee = { type, a1, a2, a3, result, skip in darwinLog(type, a1, a2, a3, result, skip) }
}

#endif

// MARK: - Run

AllocProbe.backend = makeBackend()
let exitCode = await runWireBenchmark(
    arguments: Array(CommandLine.arguments.dropFirst()),
    emit: { print($0); fflush(stdout) })
exit(exitCode)
