import Foundation
import HydrangeaCore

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

    /// The ops for `location`'s file as it is now. Nil location (the session has no native file
    /// yet) streams nothing.
    public mutating func poll(_ location: HydrangeaNativeTranscriptLocation?) -> [LaneOp] {
        guard let location, let data = FileManager.default.contents(atPath: location.url.path)
        else { return [] }
        var ops: [LaneOp] = []
        let prefix = HydrangeaLaneKey.digest(data.prefix(min(Self.prefixBytes, Int(offset))))
        if let previous = self.location,
            previous.backendSessionID != location.backendSessionID
                || previous.relativePath != location.relativePath
                || UInt64(data.count) < offset || (offset > 0 && prefix != prefixDigest)
        {
            ops.append(.nativeReset(
                backendSessionID: previous.backendSessionID, relativePath: previous.relativePath))
            offset = 0
        }
        self.location = location
        var start = Int(offset)
        while start < data.count {
            let end = min(start + Self.maxAppendBytes, data.count)
            ops.append(.nativeAppend(
                backendSessionID: location.backendSessionID, relativePath: location.relativePath,
                offset: UInt64(start), bytes: data.subdata(in: start..<end)))
            start = end
        }
        offset = UInt64(data.count)
        prefixDigest = HydrangeaLaneKey.digest(data.prefix(min(Self.prefixBytes, data.count)))
        return ops
    }
}
