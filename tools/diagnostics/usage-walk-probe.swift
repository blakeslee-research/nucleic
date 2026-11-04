// Read-only probe of the shard store's usage walk (`measureUsage` in HydrangeaShardStore.swift).
// Walks a project directory with several enumeration strategies and prints, per strategy, the
// file/dir/byte totals, elapsed time and phys_footprint growth, to separate enumeration cost from
// autorelease-pool retention and from resource-value fetching. Writes nothing.
//
//   swift tools/diagnostics/usage-walk-probe.swift <project directory> [variant...]
//
// Variants (default: all, in this order):
//   contents          contentsOfDirectory(at:includingPropertiesForKeys:) per directory, one pool each
//   enumerator        FileManager.enumerator (skipsSubdirectoryDescendants), no pool
//   enumeratorPooled  the same with an autoreleasepool every 2,048 entries (the store's current shape)
//   enumeratorNoKeys  enumerator without prefetched keys, then resourceValues per URL
//   posix             opendir/readdir + fstatat relative to a directory fd, no Foundation URLs

#if os(macOS)
import Foundation
import Darwin

func physFootprint() -> UInt64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return status == KERN_SUCCESS ? info.phys_footprint : nil
}

let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
let keySet = Set(keys)
let poolBatch = 2_048
let sampleInterval = 65_536

/// Totals and footprint sampling shared by every variant, counted identically.
final class Tally {
    var files = 0, dirs = 0, bytes: UInt64 = 0, entries = 0
    let start = physFootprint() ?? 0
    var peak: UInt64
    init() { peak = start }
    func sample() { if let now = physFootprint() { peak = max(peak, now) } }
    func entry() {
        entries += 1
        if entries % sampleInterval == 0 { sample() }
    }
    func classify(isDirectory: Bool, isRegular: Bool, size: Int?) -> Bool {
        if isDirectory { dirs += 1; return true }
        if isRegular, let size, size >= 0 { files += 1; bytes += UInt64(size) }
        return false
    }
}

func entryValues(_ url: URL, _ tally: Tally) -> Bool {
    let v = try? url.resourceValues(forKeys: keySet)
    return tally.classify(isDirectory: v?.isDirectory == true, isRegular: v?.isRegularFile == true, size: v?.fileSize)
}

func walkContents(_ dir: URL, _ tally: Tally) throws {
    var subdirs: [URL] = []
    try autoreleasepool {
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) {
            tally.entry()
            if entryValues(url, tally) { subdirs.append(url) }
        }
    }
    if tally.dirs % 64 == 0 { tally.sample() }
    for sub in subdirs { try walkContents(sub, tally) }
}

func walkEnumerator(_ dir: URL, _ tally: Tally, pooled: Bool, prefetch: Bool) throws {
    var failure: Error?
    guard let enumerator = FileManager.default.enumerator(
        at: dir, includingPropertiesForKeys: prefetch ? keys : nil,
        options: [.skipsSubdirectoryDescendants], errorHandler: { _, error in failure = error; return false })
    else { throw CocoaError(.fileReadUnknown) }
    var subdirs: [URL] = []
    var finished = false
    while !finished {
        let batch = {
            var n = 0
            while n < (pooled ? poolBatch : Int.max) {
                guard let url = enumerator.nextObject() as? URL else { finished = true; return }
                n += 1
                tally.entry()
                if entryValues(url, tally) { subdirs.append(url) }
            }
        }
        if pooled { autoreleasepool(invoking: batch) } else { batch() }
    }
    if let failure { throw failure }
    if tally.dirs % 64 == 0 { tally.sample() }
    for sub in subdirs { try walkEnumerator(sub, tally, pooled: pooled, prefetch: prefetch) }
}

func walkPosix(dirFD: Int32, _ tally: Tally) throws {
    guard let stream = fdopendir(dirFD) else { close(dirFD); throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { closedir(stream) }
    var subdirs: [String] = []
    let fd = dirfd(stream)
    while let ent = readdir(stream) {
        let name = withUnsafePointer(to: &ent.pointee.d_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) { String(cString: $0) }
        }
        if name == "." || name == ".." { continue }
        tally.entry()
        var st = stat()
        guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
        let mode = st.st_mode & S_IFMT
        if tally.classify(isDirectory: mode == S_IFDIR, isRegular: mode == S_IFREG, size: Int(st.st_size)) {
            subdirs.append(name)
        }
    }
    if tally.dirs % 64 == 0 { tally.sample() }
    for name in subdirs {
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        if child >= 0 { try walkPosix(dirFD: child, tally) }
    }
}

let variants = ["contents", "enumerator", "enumeratorPooled", "enumeratorNoKeys", "posix"]

func run(_ variant: String, _ path: String) throws {
    let root = URL(fileURLWithPath: path, isDirectory: true)
    let tally = Tally()
    let clock = ContinuousClock()
    let began = clock.now
    switch variant {
    case "contents": try walkContents(root, tally)
    case "enumerator": try walkEnumerator(root, tally, pooled: false, prefetch: true)
    case "enumeratorPooled": try walkEnumerator(root, tally, pooled: true, prefetch: true)
    case "enumeratorNoKeys": try walkEnumerator(root, tally, pooled: true, prefetch: false)
    case "posix":
        let fd = open(path, O_RDONLY | O_DIRECTORY)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        try walkPosix(dirFD: fd, tally)
    default: throw CocoaError(.fileReadUnknown)
    }
    let elapsed = began.duration(to: clock.now)
    let ms = Int(elapsed.components.seconds) * 1_000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    tally.sample()
    let end = physFootprint() ?? tally.start
    func delta(_ value: UInt64) -> Int64 { Int64(bitPattern: value &- tally.start) }
    print("variant=\(variant) files=\(tally.files) dirs=\(tally.dirs) bytes=\(tally.bytes) elapsedMs=\(ms) "
        + "peakDeltaBytes=\(delta(tally.peak)) endDeltaBytes=\(delta(end))")
}

let args = Array(CommandLine.arguments.dropFirst())
guard let path = args.first else {
    FileHandle.standardError.write(Data("usage: usage-walk-probe.swift <project directory> [variant...]\n".utf8))
    exit(2)
}
let chosen = args.dropFirst().isEmpty ? variants : Array(args.dropFirst())
for (index, variant) in chosen.enumerated() {
    if index > 0 {
        sleep(2)
        _ = malloc_zone_pressure_relief(nil, 0)
        print("footprint between variants: \(physFootprint() ?? 0) bytes")
    }
    do { try run(variant, path) } catch { print("variant=\(variant) error=\(error)") }
}
#else
import Foundation
FileHandle.standardError.write(Data("usage-walk-probe: requires macOS (task_info TASK_VM_INFO)\n".utf8))
exit(1)
#endif
