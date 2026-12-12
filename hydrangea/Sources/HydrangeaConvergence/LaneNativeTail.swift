import Foundation
import HydrangeaCore
@_spi(HostSafety) import HydrangeaHostSafety

/// Where a backend keeps the native resume file of one session (B5 §2.2): Claude's JSONL under
/// the CLI's projects directory, Codex's rollout under `CODEX_HOME`. `relativePath` names the
/// lane's copy on a follower (`<lane state>/native/<relativePath>`).
public struct HydrangeaNativeTranscriptLocation: Sendable, Equatable {
    public var url: URL
    public var backendSessionID: String
    public var relativePath: String

    public init(url: URL, backendSessionID: String, relativePath: String) {
        self.url = url
        self.backendSessionID = backendSessionID
        self.relativePath = relativePath
    }
}

/// The owner's view of one native resume file on a session lane (B5 §3.2 `nativeAppend`): what
/// it has streamed so far, and the ops that bring a follower's copy up to the file now.
///
/// - The file only grew: one `nativeAppend` per `maxAppendBytes` of new bytes.
/// - It shrank, its first bytes changed (replaced, rewritten), or the backend session changed:
///   `nativeReset`, then the whole file again.
public struct LaneNativeTail: Sendable, Equatable {
    public static let maxAppendBytes = 1024 * 1024
    static let prefixBytes = 4096

    public private(set) var location: HydrangeaNativeTranscriptLocation?
    public private(set) var offset: UInt64 = 0
    private var prefixDigest: String?

    public init() {}

    /// The largest native file streamed (8 GiB; no honest one reaches it). A larger file streams
    /// nothing, exactly as an unreadable one does. Shared with the node's other native reads.
    package static let nativeByteLimit = 8 << 30

    /// The ops for `location`'s file as it is now. Nil location (the session has no native file
    /// yet) streams nothing.
    ///
    /// `maxBytes` bounds the appended bytes one poll returns (at least one byte goes out), so a
    /// caller pacing a slow link sends a long file in slices: the next poll goes on from where
    /// this one stopped. Only the prefix and the slice are read, never the whole file. Unbounded
    /// by default: everything up to the file's end, as one poll always returned.
    public mutating func poll(
        _ location: HydrangeaNativeTranscriptLocation?, maxBytes: Int = .max
    ) -> [LaneOp] {
        // The native file is in the agent's home: no link is followed at its name and a FIFO
        // never blocks (`TranscriptFileOpen`); such an entry streams nothing, like a missing file.
        guard let location, let handle = try? TranscriptFileOpen.openExisting(location.url, .read)
        else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size <= UInt64(Self.nativeByteLimit),
            (try? handle.seek(toOffset: 0)) != nil
        else { return [] }
        let head = (try? handle.read(upToCount: Self.prefixBytes)) ?? Data()
        var ops: [LaneOp] = []
        let prefix = HydrangeaLaneKey.digest(head.prefix(min(Self.prefixBytes, Int(offset))))
        if let previous = self.location,
            previous.backendSessionID != location.backendSessionID
                || previous.relativePath != location.relativePath
                || size < offset || (offset > 0 && prefix != prefixDigest)
        {
            ops.append(.nativeReset(
                backendSessionID: previous.backendSessionID, relativePath: previous.relativePath))
            offset = 0
        }
        self.location = location
        let budget = UInt64(max(1, maxBytes))
        let stop = size - offset > budget ? offset + budget : size
        var data = Data()
        if stop > offset, (try? handle.seek(toOffset: offset)) != nil {
            data = (try? handle.read(upToCount: Int(stop - offset))) ?? Data()
        }
        var start = 0
        while start < data.count {
            let end = min(start + Self.maxAppendBytes, data.count)
            ops.append(.nativeAppend(
                backendSessionID: location.backendSessionID, relativePath: location.relativePath,
                offset: offset + UInt64(start), bytes: data.subdata(in: start..<end)))
            start = end
        }
        offset += UInt64(data.count)
        prefixDigest = HydrangeaLaneKey.digest(head.prefix(min(Self.prefixBytes, Int(offset))))
        return ops
    }
}
