import Foundation
import HydrangeaCore

// The plaintext of a live lane's op stream (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §3.2).
// None of it is a wire DTO: a batch travels only sealed, inside `LaneFrame.sealedOps`, so its
// shape is private to the two ends of one lane and can grow without touching the ABI corpora.

/// One change to a lane's files. `opSeq` is assigned by the owner's op log, dense within an epoch.
public enum LaneOp: Codable, Sendable, Hashable {
    /// A regular file's whole content as an ordered list of chunk IDs; nil chunks mean the file
    /// is over the lane's size limit and is not streamed (the follower marks the path partial).
    case write(path: String, executable: Bool, size: UInt64, digest: String, chunks: [String]?)
    case symlink(path: String, target: String)
    case delete(path: String)
    /// Same content at a new path: emitted only when one capture removes a path and adds another
    /// with the same digest, so no chunk travels.
    case rename(from: String, to: String)
    /// The lane's HEAD moved. History travels through the history lane, not here.
    case base(commit: String)
    /// Session lanes: bytes appended to the backend's native resume file.
    case nativeAppend(backendSessionID: String, relativePath: String, offset: UInt64, bytes: Data)
    /// Session lanes: the native file was replaced or truncated; the follower drops its copy.
    case nativeReset(backendSessionID: String, relativePath: String)

    /// The lane path this op writes or removes, for echo suppression and the undo journal.
    public var paths: [String] {
        switch self {
        case .write(let path, _, _, _, _), .symlink(let path, _), .delete(let path):
            return [path]
        case .rename(let from, let to):
            return [from, to]
        case .base, .nativeAppend, .nativeReset:
            return []
        }
    }

    /// Every chunk this op needs present before it can apply.
    public var chunkIDs: [String] {
        if case .write(_, _, _, _, let chunks?) = self { return chunks }
        return []
    }

    /// The bytes this op carries inline, outside any chunk (a native append's tail).
    public var payloadBytes: Int {
        if case .nativeAppend(_, _, _, let bytes) = self { return bytes.count }
        return 0
    }

    private enum CodingKeys: String, CodingKey {
        case kind, path, executable, size, digest, chunks, target, from, to, commit
        case backendSessionID, relativePath, offset, bytes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "write":
            self = .write(
                path: try c.decode(String.self, forKey: .path),
                executable: try c.decodeIfPresent(Bool.self, forKey: .executable) ?? false,
                size: try c.decode(UInt64.self, forKey: .size),
                digest: try c.decode(String.self, forKey: .digest),
                chunks: try c.decodeIfPresent([String].self, forKey: .chunks))
        case "symlink":
            self = .symlink(
                path: try c.decode(String.self, forKey: .path),
                target: try c.decode(String.self, forKey: .target))
        case "delete":
            self = .delete(path: try c.decode(String.self, forKey: .path))
        case "rename":
            self = .rename(
                from: try c.decode(String.self, forKey: .from),
                to: try c.decode(String.self, forKey: .to))
        case "base":
            self = .base(commit: try c.decode(String.self, forKey: .commit))
        case "nativeAppend":
            self = .nativeAppend(
                backendSessionID: try c.decode(String.self, forKey: .backendSessionID),
                relativePath: try c.decode(String.self, forKey: .relativePath),
                offset: try c.decode(UInt64.self, forKey: .offset),
                bytes: try c.decode(Data.self, forKey: .bytes))
        case "nativeReset":
            self = .nativeReset(
                backendSessionID: try c.decode(String.self, forKey: .backendSessionID),
                relativePath: try c.decode(String.self, forKey: .relativePath))
        case let other:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c, debugDescription: "unknown lane op \(other)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .write(let path, let executable, let size, let digest, let chunks):
            try c.encode("write", forKey: .kind)
            try c.encode(path, forKey: .path)
            if executable { try c.encode(true, forKey: .executable) }
            try c.encode(size, forKey: .size)
            try c.encode(digest, forKey: .digest)
            try c.encodeIfPresent(chunks, forKey: .chunks)
        case .symlink(let path, let target):
            try c.encode("symlink", forKey: .kind)
            try c.encode(path, forKey: .path)
            try c.encode(target, forKey: .target)
        case .delete(let path):
            try c.encode("delete", forKey: .kind)
            try c.encode(path, forKey: .path)
        case .rename(let from, let to):
            try c.encode("rename", forKey: .kind)
            try c.encode(from, forKey: .from)
            try c.encode(to, forKey: .to)
        case .base(let commit):
            try c.encode("base", forKey: .kind)
            try c.encode(commit, forKey: .commit)
        case .nativeAppend(let backendSessionID, let relativePath, let offset, let bytes):
            try c.encode("nativeAppend", forKey: .kind)
            try c.encode(backendSessionID, forKey: .backendSessionID)
            try c.encode(relativePath, forKey: .relativePath)
            try c.encode(offset, forKey: .offset)
            try c.encode(bytes, forKey: .bytes)
        case .nativeReset(let backendSessionID, let relativePath):
            try c.encode("nativeReset", forKey: .kind)
            try c.encode(backendSessionID, forKey: .backendSessionID)
            try c.encode(relativePath, forKey: .relativePath)
        }
    }
}

public struct LaneOpRecord: Codable, Sendable, Hashable {
    public let opSeq: UInt64
    public let op: LaneOp

    public init(opSeq: UInt64, op: LaneOp) {
        self.opSeq = opSeq
        self.op = op
    }
}

/// One path of a lane as both ends describe it: the owner's shadow, a snapshot listing and the
/// follower's index all hold these, and the lane's tree ID is computed from them.
public struct LaneEntry: Codable, Sendable, Hashable {
    public enum Kind: String, Codable, Sendable { case file, symlink }

    public var kind: Kind
    public var executable: Bool
    public var size: UInt64
    /// SHA-256 of the content (a symlink: of its target).
    public var digest: String
    /// Nil for a symlink, or a file over the size limit (a partial path).
    public var chunks: [String]?
    public var target: String?

    public init(
        kind: Kind, executable: Bool = false, size: UInt64, digest: String,
        chunks: [String]? = nil, target: String? = nil
    ) {
        self.kind = kind
        self.executable = executable
        self.size = size
        self.digest = digest
        self.chunks = chunks
        self.target = target
    }

    /// Whether `other` puts the same thing at the path (chunk lists aside: the same digest is the
    /// same bytes however they were cut).
    public func sameContent(as other: LaneEntry) -> Bool {
        kind == other.kind && executable == other.executable && digest == other.digest
            && target == other.target
    }

    /// The op that puts this entry at `path`.
    public func op(at path: String) -> LaneOp {
        switch kind {
        case .symlink: return .symlink(path: path, target: target ?? "")
        case .file:
            return .write(
                path: path, executable: executable, size: size, digest: digest, chunks: chunks)
        }
    }

    /// The identity of a whole listing, equal on both ends exactly when they hold the same
    /// files: SHA-256 over the sorted `path, kind, executable, digest` lines.
    public static func treeID(_ entries: [String: LaneEntry]) -> String {
        var canonical = Data()
        for path in entries.keys.sorted() {
            let entry = entries[path]!
            canonical.append(contentsOf: Array(path.utf8))
            canonical.append(0)
            canonical.append(contentsOf: Array(entry.kind.rawValue.utf8))
            canonical.append(entry.executable ? 0x31 : 0x30)
            canonical.append(contentsOf: Array(entry.digest.utf8))
            canonical.append(0x0A)
        }
        return "lane-tree:" + HydrangeaLaneKey.digest(canonical)
    }
}

/// A reset's listing, possibly split across several frames: the follower applies it once the
/// last part has arrived.
public struct LaneSnapshotPart: Codable, Sendable, Equatable {
    public var entries: [String: LaneEntry]
    public var base: String?
    public var part: Int
    public var last: Bool
    /// The whole listing's tree ID, so the follower can verify what it assembled.
    public var treeID: String

    public init(
        entries: [String: LaneEntry], base: String?, part: Int, last: Bool, treeID: String
    ) {
        self.entries = entries
        self.base = base
        self.part = part
        self.last = last
        self.treeID = treeID
    }
}

/// What one `sealedOps` opens to: ops in `opSeq` order, the chunk bytes they need that the owner
/// believes the follower lacks, and optionally a reset listing part or a fence tree ID.
public struct LaneBatch: Sendable, Equatable {
    public var ops: [LaneOpRecord]
    public var chunks: [String: Data]
    public var snapshot: LaneSnapshotPart?
    /// The owner's tree ID after these ops: set on a step fence, so drift between the owner's
    /// shadow and the follower's lane is caught at every checkpoint, not at promotion (§8).
    public var treeID: String?
    /// B9 W2: chunks the follower asked for, or these ops need, whose bytes another of its lanes
    /// is carrying to it: it takes them from its shared chunk cache once they land, and asks
    /// again only if they do not. Sent only to a follower that said it takes them
    /// (`LaneFollowRequest.chunkRefs`).
    public var chunkRefs: [String]
    /// B9 W2: chunks referenced as `chunkRefs` are, but that the follower's device acked lately
    /// (another lane carried them there): it takes them from its cache, and asks for one at once
    /// when its cache no longer holds it, since nothing more is on the way.
    public var ackedRefs: [String]

    public init(
        ops: [LaneOpRecord] = [], chunks: [String: Data] = [:],
        snapshot: LaneSnapshotPart? = nil, treeID: String? = nil, chunkRefs: [String] = [],
        ackedRefs: [String] = []
    ) {
        self.ops = ops
        self.chunks = chunks
        self.snapshot = snapshot
        self.treeID = treeID
        self.chunkRefs = chunkRefs
        self.ackedRefs = ackedRefs
    }

    public var opSeqRange: ClosedRange<UInt64>? {
        guard let first = ops.first?.opSeq, let last = ops.last?.opSeq else { return nil }
        return first...last
    }

    private struct Header: Codable {
        var ops: [LaneOpRecord]?
        var chunks: [[String]]?
        var snapshot: LaneSnapshotPart?
        var treeID: String?
        /// `chunkRefs`, only when there are any: an older follower ignores the key.
        var refs: [String]?
        /// `ackedRefs`, only when there are any, like `refs`.
        var acked: [String]?
    }

    /// `u32 header length ‖ header JSON ‖ chunk bytes`, the chunks in the header's order, so bulk
    /// bytes are never base64-inflated against the 4 MiB frame cap.
    public func encoded() throws -> Data {
        let order = chunks.keys.sorted()
        let header = Header(
            ops: ops.isEmpty ? nil : ops,
            chunks: order.isEmpty ? nil : order.map { [$0, String(chunks[$0]!.count)] },
            snapshot: snapshot, treeID: treeID, refs: chunkRefs.isEmpty ? nil : chunkRefs,
            acked: ackedRefs.isEmpty ? nil : ackedRefs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let json = try encoder.encode(header)
        var data = Data(capacity: 4 + json.count + order.reduce(0) { $0 + chunks[$1]!.count })
        let length = UInt32(json.count).bigEndian
        withUnsafeBytes(of: length) { data.append(contentsOf: $0) }
        data.append(json)
        for id in order { data.append(chunks[id]!) }
        return data
    }

    public static func decode(_ data: Data) throws -> LaneBatch {
        let bytes = Data(data)
        guard bytes.count >= 4 else { throw LaneBatchError.malformed }
        let length = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard bytes.count >= 4 + length else { throw LaneBatchError.malformed }
        let header = try JSONDecoder().decode(Header.self, from: bytes.subdata(in: 4..<(4 + length)))
        var offset = 4 + length
        var chunks: [String: Data] = [:]
        for entry in header.chunks ?? [] {
            guard entry.count == 2, let count = Int(entry[1]), count >= 0,
                offset + count <= bytes.count
            else { throw LaneBatchError.malformed }
            chunks[entry[0]] = bytes.subdata(in: offset..<(offset + count))
            offset += count
        }
        guard offset == bytes.count else { throw LaneBatchError.malformed }
        return LaneBatch(
            ops: header.ops ?? [], chunks: chunks, snapshot: header.snapshot,
            treeID: header.treeID, chunkRefs: header.refs ?? [], ackedRefs: header.acked ?? [])
    }
}

public enum LaneBatchError: Error, Sendable, Equatable {
    case malformed
    /// The frame was sealed under another key generation than the one this end holds.
    case keyGeneration(frame: UInt64, held: UInt64)
}
