import Foundation

/// Encodes any `Encodable` to deterministic CBOR bytes (SYNC_PROTOCOL §5). Mirrors the
/// `JSONEncoder` surface so call sites swap encoders without ceremony. Dates ride through
/// as their `Codable` default (a `Double` seconds-since-reference) — both peers use this
/// codec, so no date-strategy negotiation is needed. `Data` rides as its `Codable` default too
/// (an array of integers) unless `Options.dataAsByteString` is set, which is negotiated per peer.
/// Under that option a `Data` passed through a generic `encode` becomes a byte string; one forwarded
/// with `data.encode(to:)` or `superEncoder` stays an integer array.
///
/// How it writes (OPT-1.1): every item goes straight into ONE growing buffer, in the order the
/// value's `encode(to:)` produces it, with no tree in between. Two things are not known when an item
/// starts, and each is fixed when its container ends, in the buffer: an array's element count (the
/// head is reserved as one byte and, when the count needs a longer head, the body behind it moves by
/// the difference: one `memmove`), and a map's key order (the entries are written in the order the
/// value gave them; at the end, if they are not already in the deterministic order, the map's region
/// is rewritten sorted). A value that uses its containers out of order (writes to an outer container
/// while an inner one is still being filled, keeps a container after its encoder returned, uses
/// `superEncoder`) cannot be written in one pass: that value is written by the tree encoder at the
/// bottom of this file, the implementation before OPT-1.1, which produces the same bytes. None of the
/// package's own types does this.
public struct CBOREncoder: Sendable {
    /// Choices that change the bytes. The empty set, the default, writes exactly the form the
    /// protocol-abi corpus pins.
    public struct Options: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        /// Values typed `Data` that pass through a container's generic `encode` become CBOR byte
        /// strings (major 2) instead of `Data`'s `Codable` form, an array of integers that costs up
        /// to two bytes per byte (1.9× for sealed bytes). A `Data` forwarded with
        /// `data.encode(to:)` or `superEncoder`, and any `[UInt8]`, stays an integer array.
        /// This `CBORDecoder` reads either form, but an older one cannot decode a frame that
        /// carries a byte string where it expects `Data`, so set this only toward a peer that
        /// advertised `WireClientCapabilities.canReceiveByteStrings`.
        public static let dataAsByteString = Options(rawValue: 1 << 0)
    }

    public let wireDialect: HydrangeaWireDialect
    public let options: Options

    /// Defaults to v1 so ordinary encoding and the frozen v1 ABI corpus remain byte-identical.
    /// Network sessions pass their negotiated dialect explicitly.
    public init(wireDialect: HydrangeaWireDialect = .v1, options: Options = []) {
        self.wireDialect = wireDialect
        self.options = options
    }

    /// Throws `EncodingError.invalidValue` for a value whose arrays and maps nest deeper than
    /// `CBORDecoder` accepts (`CBORValue.maximumNestingDepth`, the top-level item being depth 1):
    /// the receiver would refuse the frame, and a secure channel skips a frame it cannot decode,
    /// so the message would vanish without either side knowing. The sender gets the error instead.
    public func encode<T: Encodable>(_ value: T) throws -> Data {
        if let streamed = try encodeStreaming(value) { return streamed }
        return try TreeEncoding.encode(
            value, context: EncodeContext(wireDialect: wireDialect, options: options))
    }

    /// The bytes written in one pass, or nil when `value` uses its containers in a way one pass cannot
    /// write (see the type's documentation) and the tree encoder must write it. The tests use it to
    /// see which route a value takes.
    func encodeStreaming<T: Encodable>(_ value: T) throws -> Data? {
        let context = EncodeContext(wireDialect: wireDialect, options: options)
        // Most messages fit the first buffer, which lives on the stack.
        return try withUnsafeTemporaryAllocation(byteCount: 2048, alignment: 16) { raw in
            let writer = CBORWriter(context: context, initial: raw.baseAddress!, capacity: raw.count)
            do {
                try writer.encodeChild(value, depth: 1, parent: nil, key: nil, basePath: [])
                if writer.violation { throw CBORStreamFallback() }
                if writer.sawTooDeep { throw CBORNestingTooDeep.error(value, codingPath: []) }
                return writer.takeData()
            } catch is CBORStreamFallback {
                return nil
            } catch where writer.violation {
                // The value's `encode(to:)` caught the codec's own error and threw another: the cause is
                // still the out-of-order use, and the tree encoder writes (or fails) as it always did.
                return nil
            }
        }
    }
}

// MARK: - Shared

/// Nesting past `CBORValue.maximumNestingDepth`, the decoder's limit, reported to the caller of
/// `CBOREncoder.encode` as an `EncodingError`.
private struct CBORNestingTooDeep: Error {
    static func error(_ value: Any, codingPath: [CodingKey]) -> EncodingError {
        EncodingError.invalidValue(value, .init(
            codingPath: codingPath,
            debugDescription: "arrays and maps nest deeper than \(CBORValue.maximumNestingDepth) levels, "
                + "which CBORDecoder refuses"))
    }
}

/// What every encoder and container of one `encode` call shares.
private struct EncodeContext {
    let wireDialect: HydrangeaWireDialect
    let options: CBOREncoder.Options
}

/// Thrown inside one encode when the value uses its containers in a way one pass cannot write; the
/// caller starts over with the tree encoder.
private struct CBORStreamFallback: Error {}

private func intNode(_ v: Int64) -> CBORValue {
    v >= 0 ? .unsigned(UInt64(v)) : .negative(UInt64(-1 - v))
}

// MARK: - The writer: one buffer, a stack of open containers

private struct Frame {
    var isMap: Bool
    /// Created by `nestedContainer` / `nestedUnkeyedContainer`: closed on its own when its parent
    /// container is written to again.
    var isNested: Bool
    /// Depth of the collection itself (the top-level item is 1); its items are one deeper.
    var depth: Int
    /// Offset of the one byte reserved for the head.
    var headOffset: Int
    /// Arrays: items so far. Maps: unused (the entries count is in `entries`).
    var count: Int
    var entriesStart: Int
    var id: Int
    /// The number of encoders being filled when it was opened; a container may only be written to
    /// while that is still the number.
    var slotLevel: Int
    /// The parent map's entry for this container (nested containers), whose end is set on close.
    var parentEntry: Int
    var hasNonASCIIKey: Bool
}

/// One entry of a map being written: the key item's bytes are `keyStart..<valueStart`, the value
/// item's `valueStart..<end`.
private struct Entry {
    var keyStart: Int
    var valueStart: Int
    var end: Int
}

private struct Mark {
    var count: Int
    var frames: Int
    var entries: Int
    var sawTooDeep: Bool
    var activeSlots: Int
}

/// A growable array of plain values behind a pointer. A handle, not a value: a `let` of this type
/// can be appended to and changed through, and its fields are not tracked for exclusivity, which the
/// writer's hot path (every item reads and writes several of them) would otherwise pay for.
private struct PodStack<Element> {
    struct Header {
        var base: UnsafeMutablePointer<Element>?
        var count: Int
        var capacity: Int
    }

    private let header: UnsafeMutablePointer<Header>

    init() {
        header = .allocate(capacity: 1)
        header.initialize(to: Header(base: nil, count: 0, capacity: 0))
    }

    func destroy() {
        header.pointee.base?.deallocate()
        header.deallocate()
    }

    var count: Int { @inline(__always) get { header.pointee.count } }

    subscript(index: Int) -> Element {
        @inline(__always) unsafeAddress { UnsafePointer(header.pointee.base! + index) }
        @inline(__always) nonmutating unsafeMutableAddress { header.pointee.base! + index }
    }

    @inline(__always) func append(_ element: Element) {
        if header.pointee.count == header.pointee.capacity { grow() }
        (header.pointee.base! + header.pointee.count).initialize(to: element)
        header.pointee.count &+= 1
    }

    @inline(__always) func removeLast(_ k: Int = 1) { header.pointee.count &-= k }

    @inline(never) private func grow() {
        let capacity = max(8, header.pointee.capacity &* 2)
        let fresh = UnsafeMutablePointer<Element>.allocate(capacity: capacity)
        if let old = header.pointee.base {
            fresh.moveInitialize(from: old, count: header.pointee.count)
            old.deallocate()
        }
        header.pointee.base = fresh
        header.pointee.capacity = capacity
    }
}

/// The writer's scalars, behind one pointer for the same reason.
private struct WriterState {
    var base: UnsafeMutablePointer<UInt8>
    var count = 0
    var capacity: Int
    /// `base` came from `malloc` (it starts as the caller's stack buffer).
    var owned = false
    var nextFrameID = 1
    /// An array or map past `CBORValue.maximumNestingDepth` was opened: the encode fails when it ends.
    var sawTooDeep = false
    /// The value used its containers out of order (see `CBOREncoder`): start over with the tree encoder.
    var violation = false
    var activeSlots = 0
}

private final class CBORWriter {
    let context: EncodeContext
    private let state: UnsafeMutablePointer<WriterState>
    let frames = PodStack<Frame>()
    let entries = PodStack<Entry>()
    private var cachedUserInfo: [CodingUserInfoKey: Any]?

    var base: UnsafeMutablePointer<UInt8> {
        @inline(__always) get { state.pointee.base }
        @inline(__always) set { state.pointee.base = newValue }
    }
    var count: Int {
        @inline(__always) get { state.pointee.count }
        @inline(__always) set { state.pointee.count = newValue }
    }
    var capacity: Int {
        @inline(__always) get { state.pointee.capacity }
        @inline(__always) set { state.pointee.capacity = newValue }
    }
    var nextFrameID: Int {
        @inline(__always) get { state.pointee.nextFrameID }
        @inline(__always) set { state.pointee.nextFrameID = newValue }
    }
    var sawTooDeep: Bool {
        @inline(__always) get { state.pointee.sawTooDeep }
        @inline(__always) set { state.pointee.sawTooDeep = newValue }
    }
    var violation: Bool {
        @inline(__always) get { state.pointee.violation }
        @inline(__always) set { state.pointee.violation = newValue }
    }
    var activeSlots: Int {
        @inline(__always) get { state.pointee.activeSlots }
        @inline(__always) set { state.pointee.activeSlots = newValue }
    }

    var userInfo: [CodingUserInfoKey: Any] {
        if let cachedUserInfo { return cachedUserInfo }
        let info: [CodingUserInfoKey: Any] = [.hydrangeaWireDialect: context.wireDialect]
        cachedUserInfo = info
        return info
    }

    /// `initial` is the caller's buffer, which the writer fills until it outgrows it.
    init(context: EncodeContext, initial: UnsafeMutableRawPointer, capacity: Int) {
        self.context = context
        state = .allocate(capacity: 1)
        state.initialize(to: WriterState(
            base: initial.assumingMemoryBound(to: UInt8.self), capacity: capacity))
    }

    deinit {
        if state.pointee.owned { free(state.pointee.base) }
        state.deallocate()
        frames.destroy()
        entries.destroy()
    }

    // MARK: buffer

    @inline(__always) func reserve(_ extra: Int) {
        if capacity - count < extra { grow(extra) }
    }

    @inline(never) private func grow(_ extra: Int) {
        let (needed, overflow) = count.addingReportingOverflow(extra)
        precondition(!overflow, "CBOR output size overflow")
        // Doubling for small outputs; for a large item (a payload) just what it needs and a little
        // more, so the fields written after it do not make a second, doubled copy of the buffer.
        let target = extra >= 16 * 1024 ? needed &+ needed / 16 &+ 4096 : max(needed, capacity &* 2)
        if state.pointee.owned {
            guard let p = realloc(base, target) else { preconditionFailure("out of memory") }
            base = p.assumingMemoryBound(to: UInt8.self)
        } else {
            // Leaving the caller's buffer.
            guard let p = malloc(target) else { preconditionFailure("out of memory") }
            memcpy(p, base, count)
            base = p.assumingMemoryBound(to: UInt8.self)
            state.pointee.owned = true
        }
        capacity = target
    }

    @inline(__always) func append(_ b: UInt8) {
        reserve(1)
        base[count] = b
        count &+= 1
    }

    /// The head of an item: major type and argument, in the shortest form.
    @inline(__always) func appendHead(major: UInt8, value: UInt64) {
        let high = major << 5
        reserve(9)
        if value < 24 {
            base[count] = high | UInt8(truncatingIfNeeded: value)
            count &+= 1
        } else if value < 0x100 {
            base[count] = high | 24
            base[count &+ 1] = UInt8(truncatingIfNeeded: value)
            count &+= 2
        } else {
            appendWideHead(high: high, value: value)
        }
    }

    @inline(never) private func appendWideHead(high: UInt8, value: UInt64) {
        if value < 0x1_0000 {
            base[count] = high | 25
            base[count &+ 1] = UInt8(truncatingIfNeeded: value >> 8)
            base[count &+ 2] = UInt8(truncatingIfNeeded: value)
            count &+= 3
        } else if value < 0x1_0000_0000 {
            base[count] = high | 26
            for i in 0..<4 { base[count &+ 1 &+ i] = UInt8(truncatingIfNeeded: value >> UInt64(24 - 8 * i)) }
            count &+= 5
        } else {
            base[count] = high | 27
            for i in 0..<8 { base[count &+ 1 &+ i] = UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * i)) }
            count &+= 9
        }
    }

    func putInt(_ v: Int64) {
        if v >= 0 { appendHead(major: 0, value: UInt64(v)) } else { appendHead(major: 1, value: UInt64(-1 - v)) }
    }
    func putUInt(_ v: UInt64) { appendHead(major: 0, value: v) }
    func putBool(_ b: Bool) { append(b ? 0xf5 : 0xf4) }
    func putNull() { append(0xf6) }
    func putDouble(_ d: Double) {
        reserve(9)
        base[count] = 0xfb
        let bits = d.bitPattern
        for i in 0..<8 { base[count &+ 1 &+ i] = UInt8(truncatingIfNeeded: bits >> UInt64(56 - 8 * i)) }
        count &+= 9
    }

    func putText(_ s: String) {
        let n = s.utf8.count
        appendHead(major: 3, value: UInt64(n))
        reserve(n)
        let done: Void? = s.utf8.withContiguousStorageIfAvailable { buf in
            if n > 0 { memcpy(base + count, buf.baseAddress!, n) }
        }
        if done == nil {
            var i = count
            for b in s.utf8 { base[i] = b; i &+= 1 }
        }
        count &+= n
    }

    func putByteString(_ data: Data) {
        appendHead(major: 2, value: UInt64(data.count))
        reserve(data.count)
        data.withUnsafeBytes { raw in
            if let src = raw.baseAddress, raw.count > 0 { memcpy(base + count, src, raw.count) }
        }
        count &+= data.count
    }

    /// `Data` / `[UInt8]` as the array of integers its `Codable` form is, one item per byte.
    func putByteArray(_ raw: UnsafeRawBufferPointer) {
        appendHead(major: 4, value: UInt64(raw.count))
        reserve(raw.count &* 2)
        var out = base + count
        let bytes = raw.bindMemory(to: UInt8.self)
        for b in bytes {
            if b < 24 { out.pointee = b; out += 1 } else { out[0] = 0x18; out[1] = b; out += 2 }
        }
        count = out - base
    }

    /// The bytes as `Data`: the buffer itself when it was outgrown (no copy), a copy when the output
    /// fitted the caller's buffer.
    func takeData() -> Data {
        guard state.pointee.owned else { return Data(bytes: base, count: count) }
        if capacity - count > 64 + count / 4, let p = realloc(base, count) {
            base = p.assumingMemoryBound(to: UInt8.self)
            capacity = count
        }
        state.pointee.owned = false
        return Data(bytesNoCopy: base, count: count, deallocator: .free)
    }

    // MARK: marks

    func mark() -> Mark {
        Mark(count: count, frames: frames.count, entries: entries.count, sawTooDeep: sawTooDeep,
             activeSlots: activeSlots)
    }

    func rollback(_ m: Mark) {
        count = m.count
        if frames.count > m.frames { frames.removeLast(frames.count - m.frames) }
        if entries.count > m.entries { entries.removeLast(entries.count - m.entries) }
        sawTooDeep = m.sawTooDeep
        activeSlots = m.activeSlots
    }

    // MARK: frames

    /// Opens an array or a map at the current end of the buffer; returns its frame index.
    func openFrame(isMap: Bool, nested: Bool, depth: Int, parentEntry: Int) -> Int {
        let head = count
        append(0)
        if depth > CBORValue.maximumNestingDepth { sawTooDeep = true }
        let id = nextFrameID
        nextFrameID &+= 1
        frames.append(Frame(
            isMap: isMap, isNested: nested, depth: depth, headOffset: head, count: 0,
            entriesStart: entries.count, id: id, slotLevel: activeSlots, parentEntry: parentEntry,
            hasNonASCIIKey: false))
        return frames.count - 1
    }

    /// The frame `index` with identity `id` is open, nothing but nested containers sits above it, and
    /// no other encoder is being filled: it is the container to write to. Closes the nested
    /// containers above it (their parent is being written to again). Any other situation is a
    /// violation.
    @inline(__always) func prepare(frame index: Int, id: Int) -> Bool {
        if violation { return false }
        if index >= 0, index == frames.count - 1, frames[index].id == id,
           frames[index].slotLevel == activeSlots
        { return true }
        return prepareSlow(frame: index, id: id)
    }

    @inline(never) private func prepareSlow(frame index: Int, id: Int) -> Bool {
        guard !violation, index >= 0, index < frames.count, frames[index].id == id,
              frames[index].slotLevel == activeSlots
        else { violation = true; return false }
        var i = frames.count - 1
        while i > index {
            guard frames[i].isNested, frames[i].slotLevel == activeSlots else { violation = true; return false }
            i -= 1
        }
        while frames.count - 1 > index {
            do { try closeTopFrame() } catch { violation = true; return false }
        }
        return true
    }

    /// Fixes up the head of the top frame (its count, and a map's order) and removes it.
    func closeTopFrame() throws {
        let frame = frames[frames.count - 1]
        let items = frame.isMap ? try finalizeMap(frame) : frame.count
        setHead(major: frame.isMap ? 5 : 4, value: UInt64(items), at: frame.headOffset)
        entries.removeLast(entries.count - frame.entriesStart)
        frames.removeLast()
        if frame.parentEntry >= 0 { entries[frame.parentEntry].end = count }
    }

    /// Writes the head of an item whose one reserved byte is at `offset` and whose body follows it.
    private func setHead(major: UInt8, value: UInt64, at offset: Int) {
        let high = major << 5
        if value < 24 {
            base[offset] = high | UInt8(truncatingIfNeeded: value)
            return
        }
        let length: Int
        if value < 0x100 { length = 2 }
        else if value < 0x1_0000 { length = 3 }
        else if value < 0x1_0000_0000 { length = 5 }
        else { length = 9 }
        let extra = length - 1
        reserve(extra)
        let bodyStart = offset + 1
        let tail = count - bodyStart
        if tail > 0 { memmove(base + bodyStart + extra, base + bodyStart, tail) }
        count += extra
        switch length {
        case 2:
            base[offset] = high | 24
            base[offset + 1] = UInt8(truncatingIfNeeded: value)
        case 3:
            base[offset] = high | 25
            base[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
            base[offset + 2] = UInt8(truncatingIfNeeded: value)
        case 5:
            base[offset] = high | 26
            for i in 0..<4 { base[offset + 1 + i] = UInt8(truncatingIfNeeded: value >> UInt64(24 - 8 * i)) }
        default:
            base[offset] = high | 27
            for i in 0..<8 { base[offset + 1 + i] = UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * i)) }
        }
    }

    // MARK: maps

    /// `a` before `b` by the encoded key bytes (head, then text), the order the format pins.
    @inline(__always) private func compareKeys(_ a: Entry, _ b: Entry) -> Int {
        let la = a.valueStart - a.keyStart
        let lb = b.valueStart - b.keyStart
        let c = memcmp(base + a.keyStart, base + b.keyStart, min(la, lb))
        if c != 0 { return Int(c) }
        return la - lb
    }

    /// Puts the map's entries in key order, drops the earlier of two entries for one key, and returns
    /// the number of entries left. The common case, entries already in order with distinct keys, only
    /// compares neighbours.
    private func finalizeMap(_ frame: Frame) throws -> Int {
        let n = entries.count - frame.entriesStart
        if n <= 1 { return n }
        var ordered = !frame.hasNonASCIIKey
        if ordered {
            let ents = entries
            var i = frame.entriesStart + 1
            let end = ents.count
            while i < end {
                if compareKeys(ents[i - 1], ents[i]) >= 0 { ordered = false; break }
                i += 1
            }
        }
        if ordered { return n }
        return try rebuildMap(frame)
    }

    /// The usual unsorted map: a few keys, all ASCII, none twice. Sorts the entries by insertion on
    /// the stack and rewrites the region through a stack copy, so that no heap is touched. Returns nil
    /// when a key repeats (the general path decides which value stays).
    private func rebuildSmallMap(first: Int, n: Int) -> Int? {
        let ents = entries
        return withUnsafeTemporaryAllocation(of: Int.self, capacity: n) { order -> Int? in
            for i in 0..<n { order[i] = first + i }
            var i = 1
            while i < n {
                let x = order[i]
                var j = i - 1
                while j >= 0, compareKeys(ents[order[j]], ents[x]) > 0 {
                    order[j + 1] = order[j]
                    j -= 1
                }
                order[j + 1] = x
                i += 1
            }
            i = 1
            while i < n {
                if compareKeys(ents[order[i - 1]], ents[order[i]]) == 0 { return nil }
                i += 1
            }
            let regionStart = ents[first].keyStart
            let regionLength = count - regionStart
            // One entry holding most of the region (a payload): it is moved once, in place, and only
            // the small entries around it go through the scratch copy.
            var big = -1
            var bigCount = 0
            for i in 0..<n where ents[first + i].end - ents[first + i].keyStart >= 4096 {
                big = first + i
                bigCount += 1
            }
            if bigCount == 1 {
                let bigStart = ents[big].keyStart
                let bigLength = ents[big].end - bigStart
                let tailStart = bigStart + bigLength
                let smallLength = regionLength - bigLength
                withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(smallLength, 1)) { scratch in
                    let s = scratch.baseAddress!
                    // The small entries, as they lie: those before the big one, then those after it.
                    memcpy(s, base + regionStart, bigStart - regionStart)
                    memcpy(s + (bigStart - regionStart), base + tailStart, count - tailStart)
                    var before = 0
                    for k in 0..<n {
                        if order[k] == big { break }
                        before += ents[order[k]].end - ents[order[k]].keyStart
                    }
                    memmove(base + regionStart + before, base + bigStart, bigLength)
                    var out = regionStart
                    for k in 0..<n {
                        let e = ents[order[k]]
                        let length = e.end - e.keyStart
                        if order[k] == big {
                            out += length
                            continue
                        }
                        let from = e.keyStart < bigStart
                            ? e.keyStart - regionStart
                            : (bigStart - regionStart) + (e.keyStart - tailStart)
                        memcpy(base + out, s + from, length)
                        out += length
                    }
                }
                return n
            }
            withUnsafeTemporaryAllocation(of: UInt8.self, capacity: max(regionLength, 1)) { scratch in
                memcpy(scratch.baseAddress!, base + regionStart, regionLength)
                var out = regionStart
                for k in 0..<n {
                    let e = ents[order[k]]
                    let length = e.end - e.keyStart
                    memcpy(base + out, scratch.baseAddress! + (e.keyStart - regionStart), length)
                    out += length
                }
                count = out
            }
            return n
        }
    }

    private func rebuildMap(_ frame: Frame) throws -> Int {
        let first = frame.entriesStart
        let n = entries.count - first
        if !frame.hasNonASCIIKey, n <= 48, let kept = rebuildSmallMap(first: first, n: n) { return kept }
        // Items to write: (key entry, value entry), after folding keys that String equality calls the same.
        var keySource: [Int] = []
        var valueSource: [Int] = []
        keySource.reserveCapacity(n)
        valueSource.reserveCapacity(n)
        var dropped = false
        if frame.hasNonASCIIKey {
            // `String` equality is canonical equivalence: two spellings can be one key. The first
            // spelling is the key that is written; the last value wins (a dictionary store).
            var slot: [String: Int] = [:]
            for i in first..<entries.count {
                let key = keyString(entries[i])
                if let at = slot[key] {
                    valueSource[at] = i
                    dropped = true
                } else {
                    slot[key] = keySource.count
                    keySource.append(i)
                    valueSource.append(i)
                }
            }
        } else {
            for i in first..<entries.count { keySource.append(i); valueSource.append(i) }
        }
        let ents = entries
        var order = Array(0..<keySource.count)
        order.sort { x, y in
            let c = compareKeys(ents[keySource[x]], ents[keySource[y]])
            return c != 0 ? c < 0 : x < y
        }
        // Equal keys (ASCII spellings are equal bytes): keep the last stored value.
        var kept: [Int] = []
        kept.reserveCapacity(order.count)
        for k in order {
            if let last = kept.last, compareKeys(ents[keySource[last]], ents[keySource[k]]) == 0 {
                kept[kept.count - 1] = k
                dropped = true
            } else {
                kept.append(k)
            }
        }
        if dropped && sawTooDeep { throw CBORStreamFallback() }
        // Rewrite the region in the new order from a copy of it.
        let regionStart = ents[first].keyStart
        let regionLength = count - regionStart
        let scratch = malloc(max(regionLength, 1))!.assumingMemoryBound(to: UInt8.self)
        defer { free(scratch) }
        memcpy(scratch, base + regionStart, regionLength)
        var out = regionStart
        for k in kept {
            let ke = ents[keySource[k]]
            let ve = ents[valueSource[k]]
            let keyLength = ke.valueStart - ke.keyStart
            memcpy(base + out, scratch + (ke.keyStart - regionStart), keyLength)
            out += keyLength
            let valueLength = ve.end - ve.valueStart
            memcpy(base + out, scratch + (ve.valueStart - regionStart), valueLength)
            out += valueLength
        }
        count = out
        return kept.count
    }

    /// The text of a key item written by `beginEntry`.
    private func keyString(_ e: Entry) -> String {
        var p = e.keyStart
        let info = base[p] & 0x1f
        p += 1
        switch info {
        case 24: p += 1
        case 25: p += 2
        case 26: p += 4
        case 27: p += 8
        default: break
        }
        return String(decoding: UnsafeBufferPointer(start: base + p, count: e.valueStart - p), as: UTF8.self)
    }

    /// Starts a map entry: the key is written; the value follows.
    func beginEntry(_ key: String, frameIndex: Int) -> Int {
        let start = count
        putText(key)
        var j = count - key.utf8.count
        while j < count {
            if base[j] >= 0x80 { frames[frameIndex].hasNonASCIIKey = true; break }
            j &+= 1
        }
        entries.append(Entry(keyStart: start, valueStart: count, end: -1))
        return entries.count - 1
    }

    @inline(__always) func endEntry(_ index: Int) { entries[index].end = count }

    // MARK: children

    /// Writes `value` as the item at the end of the buffer. `depth` is the depth the item takes;
    /// the coding path of an error is `basePath` followed by `key`, if there is one.
    func encodeChild<T: Encodable>(
        _ value: T, depth: Int, parent: StreamEncoder?, key: CodingKey?, basePath: [CodingKey]
    ) throws {
        if try writePrimitive(value, depth: depth) { return }
        guard depth <= CBORValue.maximumNestingDepth + 1 else {
            // The tree encoder boxed a primitive first, even one wrapped in an `Optional`, and only
            // then counted depth: such a leaf is no error.
            if let leaf = TreeEncoding.primitive(value, options: context.options) {
                putTreeLeaf(leaf)
                return
            }
            throw CBORNestingTooDeep.error(
                value,
                codingPath: StreamEncoder.path(parent: parent, basePath: basePath, key: key))
        }
        let slot = StreamEncoder(
            writer: self, depth: depth, parent: parent, basePath: basePath, key: key)
        let m = mark()
        activeSlots += 1
        slot.level = activeSlots
        do {
            try value.encode(to: slot)
            try slot.finish()
        } catch {
            if error is CBORStreamFallback { violation = true }
            rollback(m)
            slot.active = false
            throw error
        }
        slot.active = false
        activeSlots -= 1
    }

    /// A leaf the tree encoder boxed, written.
    private func putTreeLeaf(_ v: CBORValue) {
        switch v {
        case .unsigned(let n): appendHead(major: 0, value: n)
        case .negative(let n): appendHead(major: 1, value: n)
        case .bytes(let b):
            appendHead(major: 2, value: UInt64(b.count))
            reserve(b.count)
            b.withUnsafeBufferPointer { if let s = $0.baseAddress, !$0.isEmpty { memcpy(base + count, s, $0.count) } }
            count += b.count
        case .text(let s): putText(s)
        case .bool(let b): putBool(b)
        case .float(let d): putDouble(d)
        case .null: putNull()
        case .undefined: append(0xf7)
        case .array, .map: preconditionFailure("not a leaf")
        }
    }

    /// Leaves by exact type, `Data` and `[UInt8]` as their integer arrays, and `JSONValue`.
    /// Returns false when `value` is none of those (the caller goes through `encode(to:)`).
    @inline(__always)
    private func writePrimitive<T: Encodable>(_ value: T, depth: Int) throws -> Bool {
        let t: Any.Type = T.self
        if t == String.self { putText(unsafeCast(value, String.self)); return true }
        if t == Int.self { putInt(Int64(unsafeCast(value, Int.self))); return true }
        if t == Bool.self { putBool(unsafeCast(value, Bool.self)); return true }
        if t == Double.self { putDouble(unsafeCast(value, Double.self)); return true }
        if t == UInt8.self { putUInt(UInt64(unsafeCast(value, UInt8.self))); return true }
        if t == Int64.self { putInt(unsafeCast(value, Int64.self)); return true }
        if t == UInt64.self { putUInt(unsafeCast(value, UInt64.self)); return true }
        if t == UInt32.self { putUInt(UInt64(unsafeCast(value, UInt32.self))); return true }
        if t == Int32.self { putInt(Int64(unsafeCast(value, Int32.self))); return true }
        if t == UInt16.self { putUInt(UInt64(unsafeCast(value, UInt16.self))); return true }
        if t == Int16.self { putInt(Int64(unsafeCast(value, Int16.self))); return true }
        if t == Int8.self { putInt(Int64(unsafeCast(value, Int8.self))); return true }
        if t == UInt.self { putUInt(UInt64(unsafeCast(value, UInt.self))); return true }
        if t == Float.self { putDouble(Double(unsafeCast(value, Float.self))); return true }
        if t == CBORByteString.self { putByteString(unsafeCast(value, CBORByteString.self).data); return true }
        if t == Data.self {
            let data = unsafeCast(value, Data.self)
            if context.options.contains(.dataAsByteString) { putByteString(data); return true }
            guard depth <= CBORValue.maximumNestingDepth + 1 else { return false }
            if depth > CBORValue.maximumNestingDepth { sawTooDeep = true }
            data.withUnsafeBytes { putByteArray($0) }
            return true
        }
        if t == [UInt8].self {
            guard depth <= CBORValue.maximumNestingDepth + 1 else { return false }
            let bytes = unsafeCast(value, [UInt8].self)
            if depth > CBORValue.maximumNestingDepth { sawTooDeep = true }
            bytes.withUnsafeBytes { putByteArray($0) }
            return true
        }
        if t == JSONValue.self, depth <= CBORValue.maximumNestingDepth {
            let m = mark()
            do {
                try putJSON(unsafeCast(value, JSONValue.self), depth: depth)
                return true
            } catch is JSONFastPathRefused {
                rollback(m)
                return false
            }
        }
        return false
    }

    // MARK: JSONValue

    private struct JSONFastPathRefused: Error {}

    /// A `JSONValue` the way its `encode(to:)` writes it, without the containers in between. Only a
    /// tree that stays inside the nesting limit takes this path; anything deeper is left to the
    /// general route, whose errors are the ones callers know.
    private func putJSON(_ value: JSONValue, depth: Int) throws {
        switch value {
        case .null: putNull()
        case .bool(let b): putBool(b)
        case .number(let number):
            // The rule of `JSONValue.encode(to:)`.
            if number == number.rounded(), number.magnitude < 1e15 { putInt(Int64(number)) } else { putDouble(number) }
        case .string(let s): putText(s)
        case .array(let items):
            guard depth <= CBORValue.maximumNestingDepth else { throw JSONFastPathRefused() }
            appendHead(major: 4, value: UInt64(items.count))
            for item in items { try putJSON(item, depth: depth + 1) }
        case .object(let object):
            guard depth <= CBORValue.maximumNestingDepth else { throw JSONFastPathRefused() }
            appendHead(major: 5, value: UInt64(object.count))
            if object.isEmpty { return }
            // Keys in encoded order: the shorter first (the head carries the length), then by bytes.
            var pairs: [(n: Int, key: String, value: JSONValue)] = []
            pairs.reserveCapacity(object.count)
            for (k, v) in object { pairs.append((k.utf8.count, k, v)) }
            if pairs.count > 1 {
                pairs.sort { a, b in
                    a.n != b.n ? a.n < b.n : a.key.utf8.lexicographicallyPrecedes(b.key.utf8)
                }
            }
            for pair in pairs {
                putText(pair.key)
                try putJSON(pair.value, depth: depth + 1)
            }
        }
    }
}

@inline(__always)
private func unsafeCast<T, U>(_ value: T, _ type: U.Type) -> U {
    // Only called after `T.self == U.self`.
    withUnsafePointer(to: value) { UnsafeRawPointer($0).load(as: U.self) }
}

// MARK: - Encoders and containers over the writer

private final class StreamEncoder: Encoder {
    let writer: CBORWriter
    let depth: Int
    let parent: StreamEncoder?
    let basePath: [CodingKey]
    let key: CodingKey?
    var level = 0
    var active = true

    enum State { case none, leaf, container(frame: Int, id: Int, isMap: Bool) }
    var state: State = .none

    init(writer: CBORWriter, depth: Int, parent: StreamEncoder?, basePath: [CodingKey], key: CodingKey?) {
        self.writer = writer
        self.depth = depth
        self.parent = parent
        self.basePath = basePath
        self.key = key
    }

    static func path(parent: StreamEncoder?, basePath: [CodingKey], key: CodingKey?) -> [CodingKey] {
        var path = parent?.codingPath ?? basePath
        if let key { path.append(key) }
        return path
    }

    var codingPath: [CodingKey] { Self.path(parent: parent, basePath: basePath, key: key) }
    var userInfo: [CodingUserInfoKey: Any] { writer.userInfo }

    /// The encoder is being filled right now (its `encode(to:)` has not returned, no other encoder is
    /// inside it).
    @inline(__always) var usable: Bool { active && level == writer.activeSlots && !writer.violation }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        guard usable else { return deadKeyed() }
        switch state {
        case .container(let frame, let id, let isMap) where isMap:
            return KeyedEncodingContainer(StreamKeyedContainer<Key>(
                writer: writer, frame: frame, id: id, depth: depth, owner: self, nestedPath: []))
        case .none:
            let frame = writer.openFrame(isMap: true, nested: false, depth: depth, parentEntry: -1)
            let id = writer.frames[frame].id
            state = .container(frame: frame, id: id, isMap: true)
            return KeyedEncodingContainer(StreamKeyedContainer<Key>(
                writer: writer, frame: frame, id: id, depth: depth, owner: self, nestedPath: []))
        default:
            return deadKeyed()
        }
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        guard usable else { return deadUnkeyed() }
        switch state {
        case .container(let frame, let id, let isMap) where !isMap:
            return StreamUnkeyedContainer(
                writer: writer, frame: frame, id: id, depth: depth, owner: self, nestedPath: [])
        case .none:
            let frame = writer.openFrame(isMap: false, nested: false, depth: depth, parentEntry: -1)
            let id = writer.frames[frame].id
            state = .container(frame: frame, id: id, isMap: false)
            return StreamUnkeyedContainer(
                writer: writer, frame: frame, id: id, depth: depth, owner: self, nestedPath: [])
        default:
            return deadUnkeyed()
        }
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        StreamSingleValueContainer(slot: self)
    }

    private func deadKeyed<Key: CodingKey>() -> KeyedEncodingContainer<Key> {
        writer.violation = true
        return KeyedEncodingContainer(StreamKeyedContainer<Key>(
            writer: writer, frame: -1, id: 0, depth: depth, owner: nil, nestedPath: []))
    }

    private func deadUnkeyed() -> UnkeyedEncodingContainer {
        writer.violation = true
        return StreamUnkeyedContainer(
            writer: writer, frame: -1, id: 0, depth: depth, owner: nil, nestedPath: [])
    }

    /// `encode(to:)` returned: close what it opened, or write the null an empty encoder stands for.
    func finish() throws {
        guard active, level == writer.activeSlots, !writer.violation else { throw CBORStreamFallback() }
        switch state {
        case .none:
            writer.putNull()
        case .leaf:
            break
        case .container(let frame, let id, _):
            guard frame < writer.frames.count, writer.frames[frame].id == id else { throw CBORStreamFallback() }
            while writer.frames.count - 1 > frame {
                guard writer.frames[writer.frames.count - 1].isNested else { throw CBORStreamFallback() }
                try writer.closeTopFrame()
            }
            try writer.closeTopFrame()
        }
    }

    /// A leaf written by the single-value container.
    @inline(__always) func putLeaf(_ write: (CBORWriter) -> Void) throws {
        guard usable, case .none = state else {
            writer.violation = true
            throw CBORStreamFallback()
        }
        write(writer)
        state = .leaf
    }

    func putChild<T: Encodable>(_ value: T) throws {
        guard usable, case .none = state else {
            writer.violation = true
            throw CBORStreamFallback()
        }
        try writer.encodeChild(value, depth: depth, parent: parent, key: key, basePath: basePath)
        state = .leaf
    }
}

private struct StreamSingleValueContainer: SingleValueEncodingContainer {
    let slot: StreamEncoder
    var codingPath: [CodingKey] { slot.codingPath }

    mutating func encodeNil() throws { try slot.putLeaf { $0.putNull() } }
    mutating func encode(_ value: Bool) throws { try slot.putLeaf { $0.putBool(value) } }
    mutating func encode(_ value: String) throws { try slot.putLeaf { $0.putText(value) } }
    mutating func encode(_ value: Double) throws { try slot.putLeaf { $0.putDouble(value) } }
    mutating func encode(_ value: Float) throws { try slot.putLeaf { $0.putDouble(Double(value)) } }
    mutating func encode(_ value: Int) throws { try slot.putLeaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int8) throws { try slot.putLeaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int16) throws { try slot.putLeaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int32) throws { try slot.putLeaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int64) throws { try slot.putLeaf { $0.putInt(value) } }
    mutating func encode(_ value: UInt) throws { try slot.putLeaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt8) throws { try slot.putLeaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt16) throws { try slot.putLeaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt32) throws { try slot.putLeaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt64) throws { try slot.putLeaf { $0.putUInt(value) } }

    mutating func encode<T: Encodable>(_ value: T) throws { try slot.putChild(value) }
}

private struct StreamKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let writer: CBORWriter
    let frame: Int
    let id: Int
    /// The map's own depth; its values are one deeper.
    let depth: Int
    /// The encoder this container is the top of, or nil for a nested container.
    let owner: StreamEncoder?
    let nestedPath: [CodingKey]

    var codingPath: [CodingKey] { owner?.codingPath ?? nestedPath }

    @inline(__always) private func begin(_ key: Key) throws -> Int {
        guard writer.prepare(frame: frame, id: id) else { throw CBORStreamFallback() }
        return writer.beginEntry(key.stringValue, frameIndex: frame)
    }

    @inline(__always) private func leaf(_ key: Key, _ write: (CBORWriter) -> Void) throws {
        let e = try begin(key)
        write(writer)
        writer.endEntry(e)
    }

    mutating func encodeNil(forKey key: Key) throws { try leaf(key) { $0.putNull() } }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try leaf(key) { $0.putBool(value) } }
    mutating func encode(_ value: String, forKey key: Key) throws { try leaf(key) { $0.putText(value) } }
    mutating func encode(_ value: Double, forKey key: Key) throws { try leaf(key) { $0.putDouble(value) } }
    mutating func encode(_ value: Float, forKey key: Key) throws { try leaf(key) { $0.putDouble(Double(value)) } }
    mutating func encode(_ value: Int, forKey key: Key) throws { try leaf(key) { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try leaf(key) { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try leaf(key) { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try leaf(key) { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try leaf(key) { $0.putInt(value) } }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try leaf(key) { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try leaf(key) { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try leaf(key) { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try leaf(key) { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try leaf(key) { $0.putUInt(value) } }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        guard writer.prepare(frame: frame, id: id) else { throw CBORStreamFallback() }
        let m = writer.mark()
        let e = writer.beginEntry(key.stringValue, frameIndex: frame)
        do {
            if let owner {
                try writer.encodeChild(value, depth: depth + 1, parent: owner, key: key, basePath: [])
            } else {
                try writer.encodeChild(value, depth: depth + 1, parent: nil, key: key, basePath: nestedPath)
            }
        } catch {
            writer.rollback(m)
            throw error
        }
        writer.endEntry(e)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type, forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        guard writer.prepare(frame: frame, id: id) else {
            return KeyedEncodingContainer(StreamKeyedContainer<NestedKey>(
                writer: writer, frame: -1, id: 0, depth: depth + 1, owner: nil, nestedPath: []))
        }
        let e = writer.beginEntry(key.stringValue, frameIndex: frame)
        let child = writer.openFrame(isMap: true, nested: true, depth: depth + 1, parentEntry: e)
        return KeyedEncodingContainer(StreamKeyedContainer<NestedKey>(
            writer: writer, frame: child, id: writer.frames[child].id, depth: depth + 1, owner: nil,
            nestedPath: codingPath + [key]))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        guard writer.prepare(frame: frame, id: id) else {
            return StreamUnkeyedContainer(
                writer: writer, frame: -1, id: 0, depth: depth + 1, owner: nil, nestedPath: [])
        }
        let e = writer.beginEntry(key.stringValue, frameIndex: frame)
        let child = writer.openFrame(isMap: false, nested: true, depth: depth + 1, parentEntry: e)
        return StreamUnkeyedContainer(
            writer: writer, frame: child, id: writer.frames[child].id, depth: depth + 1, owner: nil,
            nestedPath: codingPath + [key])
    }

    // `superEncoder` returns an encoder that is not attached to the map: what is written to it is
    // dropped. One pass cannot say whether the value meant that, so the tree encoder writes it.
    mutating func superEncoder() -> Encoder {
        writer.violation = true
        return StreamEncoder(writer: writer, depth: depth + 1, parent: nil, basePath: codingPath, key: nil)
    }
    mutating func superEncoder(forKey key: Key) -> Encoder {
        writer.violation = true
        return StreamEncoder(writer: writer, depth: depth + 1, parent: nil, basePath: codingPath, key: key)
    }
}

private struct StreamUnkeyedContainer: UnkeyedEncodingContainer {
    let writer: CBORWriter
    let frame: Int
    let id: Int
    /// The array's own depth; its elements are one deeper.
    let depth: Int
    let owner: StreamEncoder?
    let nestedPath: [CodingKey]

    var codingPath: [CodingKey] { owner?.codingPath ?? nestedPath }

    var count: Int {
        guard frame >= 0, frame < writer.frames.count, writer.frames[frame].id == id else {
            writer.violation = true
            return 0
        }
        return writer.frames[frame].count
    }

    @inline(__always) private func leaf(_ write: (CBORWriter) -> Void) throws {
        guard writer.prepare(frame: frame, id: id) else { throw CBORStreamFallback() }
        write(writer)
        writer.frames[frame].count &+= 1
    }

    mutating func encodeNil() throws { try leaf { $0.putNull() } }
    mutating func encode(_ value: Bool) throws { try leaf { $0.putBool(value) } }
    mutating func encode(_ value: String) throws { try leaf { $0.putText(value) } }
    mutating func encode(_ value: Double) throws { try leaf { $0.putDouble(value) } }
    mutating func encode(_ value: Float) throws { try leaf { $0.putDouble(Double(value)) } }
    mutating func encode(_ value: Int) throws { try leaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int8) throws { try leaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int16) throws { try leaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int32) throws { try leaf { $0.putInt(Int64(value)) } }
    mutating func encode(_ value: Int64) throws { try leaf { $0.putInt(value) } }
    mutating func encode(_ value: UInt) throws { try leaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt8) throws { try leaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt16) throws { try leaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt32) throws { try leaf { $0.putUInt(UInt64(value)) } }
    mutating func encode(_ value: UInt64) throws { try leaf { $0.putUInt(value) } }

    mutating func encode<T: Encodable>(_ value: T) throws {
        guard writer.prepare(frame: frame, id: id) else { throw CBORStreamFallback() }
        let m = writer.mark()
        do {
            if let owner {
                try writer.encodeChild(value, depth: depth + 1, parent: owner, key: nil, basePath: [])
            } else {
                try writer.encodeChild(value, depth: depth + 1, parent: nil, key: nil, basePath: nestedPath)
            }
        } catch {
            writer.rollback(m)
            throw error
        }
        writer.frames[frame].count &+= 1
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        guard writer.prepare(frame: frame, id: id) else {
            return KeyedEncodingContainer(StreamKeyedContainer<NestedKey>(
                writer: writer, frame: -1, id: 0, depth: depth + 1, owner: nil, nestedPath: []))
        }
        writer.frames[frame].count &+= 1
        let child = writer.openFrame(isMap: true, nested: true, depth: depth + 1, parentEntry: -1)
        return KeyedEncodingContainer(StreamKeyedContainer<NestedKey>(
            writer: writer, frame: child, id: writer.frames[child].id, depth: depth + 1, owner: nil,
            nestedPath: codingPath))
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        guard writer.prepare(frame: frame, id: id) else {
            return StreamUnkeyedContainer(
                writer: writer, frame: -1, id: 0, depth: depth + 1, owner: nil, nestedPath: [])
        }
        writer.frames[frame].count &+= 1
        let child = writer.openFrame(isMap: false, nested: true, depth: depth + 1, parentEntry: -1)
        return StreamUnkeyedContainer(
            writer: writer, frame: child, id: writer.frames[child].id, depth: depth + 1, owner: nil,
            nestedPath: codingPath)
    }

    mutating func superEncoder() -> Encoder {
        writer.violation = true
        return StreamEncoder(writer: writer, depth: depth + 1, parent: nil, basePath: codingPath, key: nil)
    }
}

// MARK: - The tree encoder
//
// The encoder as it was before OPT-1.1, unchanged except for names: it builds a tree of nodes, resolves
// it into a `CBORValue` tree and serialises that. It writes the values the one-pass writer above
// refuses (see `CBOREncoder`), and `primitive` is the exact-type test's fallback for a leaf wrapped in
// an `Optional` that sits past the nesting limit. Its output is, by definition, the format.

private enum TreeEncoding {
    static func encode<T: Encodable>(_ value: T, context: EncodeContext) throws -> Data {
        // Through `treeEncodeChild` so a top-level leaf takes the same path as a nested one.
        let root = try treeEncodeChild(
            value, codingPath: [], context: context, depth: 1)
        let resolved: CBORValue
        do {
            resolved = try root.resolve(depth: 1)
        } catch is CBORNestingTooDeep {
            throw CBORNestingTooDeep.error(value, codingPath: [])
        }
        return Data(resolved.serialized())
    }

    static func primitive(_ value: Encodable, options: CBOREncoder.Options) -> CBORValue? {
        treeBoxPrimitive(value, options: options)
    }
}

// MARK: - Building tree (reference-typed so nested containers mutate in place)

private final class TreeArray { var items: [TreeNode] = [] }
private final class TreeMap { var order: [String] = []; var items: [String: TreeNode] = [:] }

private enum TreeNode {
    case value(CBORValue)
    case array(TreeArray)
    case map(TreeMap)

    /// The built value, refusing an array or map deeper than the decoder accepts. `depth` is this
    /// node's own nesting depth, counted the parser's way: the top-level item is 1, and only arrays
    /// and maps are limited (a leaf one level below the deepest allowed collection is fine).
    func resolve(depth: Int) throws -> CBORValue {
        switch self {
        case .value(let v):
            return v
        case .array(let a):
            guard depth <= CBORValue.maximumNestingDepth else { throw CBORNestingTooDeep() }
            return .array(try a.items.map { try $0.resolve(depth: depth + 1) })
        case .map(let m):
            guard depth <= CBORValue.maximumNestingDepth else { throw CBORNestingTooDeep() }
            return .map(try m.order.map { (.text($0), try m.items[$0]!.resolve(depth: depth + 1)) })
        }
    }
}

private final class _TreeEncoder: Encoder {
    var codingPath: [CodingKey]
    let context: EncodeContext
    /// The nesting depth of the item this encoder builds (the top-level item is 1).
    let depth: Int
    var userInfo: [CodingUserInfoKey: Any] { [.hydrangeaWireDialect: context.wireDialect] }
    var root: TreeNode?

    init(codingPath: [CodingKey], context: EncodeContext, depth: Int) {
        self.codingPath = codingPath
        self.context = context
        self.depth = depth
    }

    func finalValue() throws -> CBORValue { try (root ?? .value(.null)).resolve(depth: depth) }

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        let map: TreeMap
        if case .map(let existing) = root { map = existing }
        else { map = TreeMap(); root = .map(map) }
        return KeyedEncodingContainer(TreeKeyedContainer<Key>(
            codingPath: codingPath, map: map, context: context, depth: depth))
    }

    func unkeyedContainer() -> UnkeyedEncodingContainer {
        let arr: TreeArray
        if case .array(let existing) = root { arr = existing }
        else { arr = TreeArray(); root = .array(arr) }
        return TreeUnkeyedContainer(
            codingPath: codingPath, array: arr, context: context, depth: depth)
    }

    func singleValueContainer() -> SingleValueEncodingContainer {
        TreeSingleValueContainer(
            codingPath: codingPath,
            sink: { [weak self] node in self?.root = node },
            context: context, depth: depth)
    }
}

// Encode a nested Encodable into a fresh sub-encoder and return its built node. `depth` is the
// nesting depth of the item it becomes. A child at `maximumNestingDepth + 2` exists only below a
// collection that is already too deep, so it is refused here, which bounds the recursion on a
// value nested without limit; the exact rule is applied in `TreeNode.resolve(depth:)`, which also
// sees containers made with `nestedContainer` and `nestedUnkeyedContainer`.
private func treeEncodeChild(
    _ value: Encodable, codingPath: [CodingKey], context: EncodeContext, depth: Int
) throws -> TreeNode {
    if let json = treeBoxPrimitive(value, options: context.options) { return .value(json) }
    guard depth <= CBORValue.maximumNestingDepth + 1 else {
        throw CBORNestingTooDeep.error(value, codingPath: codingPath)
    }
    let sub = _TreeEncoder(codingPath: codingPath, context: context, depth: depth)
    try value.encode(to: sub)
    return sub.root ?? .value(.null)
}

// Fast-path primitives so we don't spin up a sub-encoder for leaves.
private func treeBoxPrimitive(_ value: Encodable, options: CBOREncoder.Options) -> CBORValue? {
    switch value {
    case let v as String: return .text(v)
    case let v as Bool: return .bool(v)
    case let v as Double: return .float(v)
    case let v as Float: return .float(Double(v))
    case let v as Int: return intNode(Int64(v))
    case let v as Int8: return intNode(Int64(v))
    case let v as Int16: return intNode(Int64(v))
    case let v as Int32: return intNode(Int64(v))
    case let v as Int64: return intNode(v)
    case let v as UInt: return .unsigned(UInt64(v))
    case let v as UInt8: return .unsigned(UInt64(v))
    case let v as UInt16: return .unsigned(UInt64(v))
    case let v as UInt32: return .unsigned(UInt64(v))
    case let v as UInt64: return .unsigned(v)
    case let v as CBORByteString: return .bytes(Array(v.data))
    // Otherwise `Data` encodes itself below: an unkeyed container of `UInt8`, one node per byte.
    case let v as Data where options.contains(.dataAsByteString): return .bytes(Array(v))
    default: return nil
    }
}

// MARK: - Keyed

private struct TreeKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    var codingPath: [CodingKey]
    let map: TreeMap
    let context: EncodeContext
    /// The map's own depth; its values are one deeper.
    let depth: Int

    private func store(_ node: TreeNode, _ key: Key) {
        if map.items[key.stringValue] == nil { map.order.append(key.stringValue) }
        map.items[key.stringValue] = node
    }

    mutating func encodeNil(forKey key: Key) throws { store(.value(.null), key) }
    mutating func encode(_ value: Bool, forKey key: Key) throws { store(.value(.bool(value)), key) }
    mutating func encode(_ value: String, forKey key: Key) throws { store(.value(.text(value)), key) }
    mutating func encode(_ value: Double, forKey key: Key) throws { store(.value(.float(value)), key) }
    mutating func encode(_ value: Float, forKey key: Key) throws { store(.value(.float(Double(value))), key) }
    mutating func encode(_ value: Int, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { store(.value(intNode(Int64(value))), key) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { store(.value(intNode(value)), key) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { store(.value(.unsigned(UInt64(value))), key) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { store(.value(.unsigned(value)), key) }

    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        store(try treeEncodeChild(
            value, codingPath: codingPath + [key], context: context, depth: depth + 1), key)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type, forKey key: Key
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = TreeMap()
        store(.map(child), key)
        return KeyedEncodingContainer(
            TreeKeyedContainer<NestedKey>(
                codingPath: codingPath + [key], map: child, context: context, depth: depth + 1))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> UnkeyedEncodingContainer {
        let child = TreeArray()
        store(.array(child), key)
        return TreeUnkeyedContainer(
            codingPath: codingPath + [key], array: child, context: context, depth: depth + 1)
    }

    mutating func superEncoder() -> Encoder {
        _TreeEncoder(codingPath: codingPath, context: context, depth: depth + 1)
    }
    mutating func superEncoder(forKey key: Key) -> Encoder {
        _TreeEncoder(codingPath: codingPath + [key], context: context, depth: depth + 1)
    }
}

// MARK: - Unkeyed

private struct TreeUnkeyedContainer: UnkeyedEncodingContainer {
    var codingPath: [CodingKey]
    let array: TreeArray
    let context: EncodeContext
    /// The array's own depth; its elements are one deeper.
    let depth: Int
    var count: Int { array.items.count }

    mutating func encodeNil() throws { array.items.append(.value(.null)) }
    mutating func encode(_ value: Bool) throws { array.items.append(.value(.bool(value))) }
    mutating func encode(_ value: String) throws { array.items.append(.value(.text(value))) }
    mutating func encode(_ value: Double) throws { array.items.append(.value(.float(value))) }
    mutating func encode(_ value: Float) throws { array.items.append(.value(.float(Double(value)))) }
    mutating func encode(_ value: Int) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int8) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int16) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int32) throws { array.items.append(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int64) throws { array.items.append(.value(intNode(value))) }
    mutating func encode(_ value: UInt) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt8) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt16) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt32) throws { array.items.append(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt64) throws { array.items.append(.value(.unsigned(value))) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        array.items.append(try treeEncodeChild(
            value, codingPath: codingPath, context: context, depth: depth + 1))
    }

    mutating func nestedContainer<NestedKey: CodingKey>(
        keyedBy keyType: NestedKey.Type
    ) -> KeyedEncodingContainer<NestedKey> {
        let child = TreeMap()
        array.items.append(.map(child))
        return KeyedEncodingContainer(
            TreeKeyedContainer<NestedKey>(
                codingPath: codingPath, map: child, context: context, depth: depth + 1))
    }

    mutating func nestedUnkeyedContainer() -> UnkeyedEncodingContainer {
        let child = TreeArray()
        array.items.append(.array(child))
        return TreeUnkeyedContainer(
            codingPath: codingPath, array: child, context: context, depth: depth + 1)
    }

    mutating func superEncoder() -> Encoder {
        _TreeEncoder(codingPath: codingPath, context: context, depth: depth + 1)
    }
}

// MARK: - Single value

private struct TreeSingleValueContainer: SingleValueEncodingContainer {
    var codingPath: [CodingKey]
    let sink: (TreeNode) -> Void
    let context: EncodeContext
    /// The depth of the item this container replaces: a single value is that item, not a child.
    let depth: Int

    mutating func encodeNil() throws { sink(.value(.null)) }
    mutating func encode(_ value: Bool) throws { sink(.value(.bool(value))) }
    mutating func encode(_ value: String) throws { sink(.value(.text(value))) }
    mutating func encode(_ value: Double) throws { sink(.value(.float(value))) }
    mutating func encode(_ value: Float) throws { sink(.value(.float(Double(value)))) }
    mutating func encode(_ value: Int) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int8) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int16) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int32) throws { sink(.value(intNode(Int64(value)))) }
    mutating func encode(_ value: Int64) throws { sink(.value(intNode(value))) }
    mutating func encode(_ value: UInt) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt8) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt16) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt32) throws { sink(.value(.unsigned(UInt64(value)))) }
    mutating func encode(_ value: UInt64) throws { sink(.value(.unsigned(value))) }

    mutating func encode<T: Encodable>(_ value: T) throws {
        sink(try treeEncodeChild(value, codingPath: codingPath, context: context, depth: depth))
    }
}
