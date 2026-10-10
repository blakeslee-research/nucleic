import Foundation
import HydrangeaProtocol

// The wire schema of `com.nucleic.view.files` (docs/REMOTE_LIVE_VIEWS.md §8): a worktree
// directory listing (one-shot) or one file's content (one-shot, or live), and the save a
// control-scope viewer sends on a content view. NucleicProtocol-only, so the Mac and the phone
// share it and it tests everywhere; confinement and the disk work live in the host's producer.
//
// Frames:
// - A listing is one `replace` whose CBOR blob is a ``FilesListing``; the view then completes.
// - A content view's every version is a `replace` whose blob is the file's bytes and whose body
//   carries ``FileContentHeader`` under `meta`. A live view stays open and sends a new `replace`
//   when the file changes; the mux drops superseded ones behind congestion, so an agent
//   rewriting a file sends only its latest version.
// - A save's answer is an `event` (``FileSaveResult``), never coalesced away.

/// What a files view asks for. Rides the view's `params`.
public struct FilesViewParams: Codable, Sendable, Equatable {
    public enum Op: String, Codable, Sendable { case list, read }

    public static let listingKind = "listing"
    public static let contentKind = "content"
    /// The default content cap: enough for any source file a phone would read.
    public static let defaultMaxBytes = 512 * 1024
    /// The ceiling a viewer may ask for — the Mac editor's own editable cap.
    public static let maxBytesCeiling = 2 * 1024 * 1024
    /// Entries past this are cut and the listing marked `truncated`.
    public static let maxListingEntries = 2000

    public var op: Op
    /// Worktree-relative, `/`-separated. Empty is the worktree root.
    public var path: String
    public var maxBytes: Int?
    /// Keep a content view open and resend the file when it changes.
    public var live: Bool?
    public var deflate: Bool

    public init(
        op: Op, path: String, maxBytes: Int? = nil, live: Bool? = nil,
        deflate: Bool = LiveViewBlobCodec.canDeflate
    ) {
        self.op = op
        self.path = path
        self.maxBytes = maxBytes
        self.live = live
        self.deflate = deflate
    }

    /// Parse and clamp; nil when malformed, which the host answers `.notFound`.
    public init?(json: JSONValue) {
        guard var parsed = try? LiveViewJSON.decode(Self.self, from: json) else { return nil }
        parsed.deflate = parsed.deflate && LiveViewBlobCodec.canDeflate
        if let maxBytes = parsed.maxBytes {
            parsed.maxBytes = min(max(maxBytes, 0), Self.maxBytesCeiling)
        }
        self = parsed
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }

    public var effectiveMaxBytes: Int { maxBytes ?? Self.defaultMaxBytes }
}

/// One directory's children, sorted as the Mac's Files panel sorts them: directories first, then
/// case-insensitive by name.
public struct FilesListing: Codable, Sendable, Equatable {
    public var entries: [FilesListingEntry]
    public var truncated: Bool

    public init(entries: [FilesListingEntry], truncated: Bool = false) {
        self.entries = entries
        self.truncated = truncated
    }

    /// `entries` in panel order, cut to ``FilesViewParams/maxListingEntries``.
    public static func sorted(_ entries: [FilesListingEntry]) -> FilesListing {
        let sorted = entries.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
        let cap = FilesViewParams.maxListingEntries
        return FilesListing(entries: Array(sorted.prefix(cap)), truncated: sorted.count > cap)
    }
}

public struct FilesListingEntry: Codable, Sendable, Equatable, Hashable {
    public var name: String
    public var isDir: Bool
    public var size: Int64?
    public var mtimeMs: Int64?

    public init(name: String, isDir: Bool, size: Int64? = nil, mtimeMs: Int64? = nil) {
        self.name = name
        self.isDir = isDir
        self.size = size
        self.mtimeMs = mtimeMs
    }
}

/// What a content frame says about the file beside its bytes.
public struct FileContentHeader: Codable, Sendable, Equatable {
    /// The file's size on disk, which may exceed the bytes sent.
    public var size: Int64
    /// Only the first `maxBytes` were sent. A truncated file is never editable.
    public var truncated: Bool
    public var isBinary: Bool
    public var mtimeMs: Int64?
    /// SHA-256 hex of the whole file on disk — what a save names as its base.
    public var sha256: String?
    /// Whether this viewer may save: control scope, and a whole UTF-8 text file.
    public var writable: Bool
    /// The file doesn't exist (yet, or any more). A live view keeps watching for it.
    public var missing: Bool?

    public init(
        size: Int64, truncated: Bool, isBinary: Bool, mtimeMs: Int64? = nil,
        sha256: String? = nil, writable: Bool, missing: Bool? = nil
    ) {
        self.size = size
        self.truncated = truncated
        self.isBinary = isBinary
        self.mtimeMs = mtimeMs
        self.sha256 = sha256
        self.writable = writable
        self.missing = missing
    }
}

/// A save sent as `viewInput` on a content view: the whole new content in the blob, packed with
/// ``LiveViewBlobCodec`` under ``FilesViewParams/contentKind``.
public struct FileSaveRequest: Sendable, Equatable {
    public static let op = "save"

    /// The `sha256` of the version the edit started from. Nil saves a file that didn't exist.
    public var baseSHA256: String?
    /// Write even when the file changed underneath (the editor's Overwrite).
    public var force: Bool
    public var content: Data

    public init(baseSHA256: String?, force: Bool = false, content: Data) {
        self.baseSHA256 = baseSHA256
        self.force = force
        self.content = content
    }

    /// The input's body and blob. Deflated when `deflate` is set and it pays; deflated anyway when
    /// that's the only way under the input blob cap.
    public func encoded(deflate: Bool) -> (body: JSONValue, blob: Data) {
        let mustDeflate = content.count > LiveViewLimits.maxInputBlobBytes
        let packed = LiveViewBlobCodec.pack(
            bytes: content, kind: FilesViewParams.contentKind,
            deflate: (deflate || mustDeflate) && LiveViewBlobCodec.canDeflate)
        var body = packed.body.objectValue ?? [:]
        body["op"] = .string(Self.op)
        body["force"] = .bool(force)
        if let baseSHA256 { body["baseSHA256"] = .string(baseSHA256) }
        return (.object(body), packed.blob)
    }

    /// Parse an input; nil for anything that isn't a well-formed save.
    public init?(body: JSONValue, blob: Data?) {
        guard let object = body.objectValue, object["op"]?.stringValue == Self.op,
            let unpacked = try? LiveViewBlobCodec.unpack(body: body, blob: blob),
            unpacked.kind == FilesViewParams.contentKind
        else { return nil }
        self.init(
            baseSHA256: object["baseSHA256"]?.stringValue,
            force: object["force"]?.boolValue ?? false, content: unpacked.blob)
    }
}

/// The host's answer to one save, an `event` frame naming the input it answers.
public struct FileSaveResult: Codable, Sendable, Equatable {
    public enum Result: String, Codable, Sendable {
        case ok
        /// The file changed since the save's base; nothing was written.
        case conflict
        case failed
    }

    public var op: String
    public var inputSeq: UInt64
    public var result: Result
    /// The file's hash after a successful save, or the one on disk after a conflict.
    public var sha256: String?
    public var mtimeMs: Int64?
    public var message: String?

    public init(
        inputSeq: UInt64, result: Result, sha256: String? = nil, mtimeMs: Int64? = nil,
        message: String? = nil
    ) {
        self.op = FileSaveRequest.op
        self.inputSeq = inputSeq
        self.result = result
        self.sha256 = sha256
        self.mtimeMs = mtimeMs
        self.message = message
    }

    public var json: JSONValue { (try? LiveViewJSON.encode(self)) ?? .null }
}

/// One files-view frame, decoded for a viewer.
public enum FilesViewFrame: Sendable, Equatable {
    case listing(FilesListing)
    case content(FileContentHeader, Data)
    case saveResult(FileSaveResult)
    /// The node refused an input — below control scope, or the producer threw.
    case inputRejected(inputSeq: UInt64, reason: String)
    case unknown

    public init(_ frame: LiveViewFrame) {
        let object = frame.body.objectValue ?? [:]
        if frame.mode == .event {
            if let seq = object["inputRejected"]?.intValue {
                self = .inputRejected(
                    inputSeq: UInt64(max(seq, 0)),
                    reason: object["reason"]?.stringValue ?? "failed")
            } else if object["op"]?.stringValue == FileSaveRequest.op,
                let result = try? LiveViewJSON.decode(FileSaveResult.self, from: frame.body)
            {
                self = .saveResult(result)
            } else {
                self = .unknown
            }
            return
        }
        guard let unpacked = try? LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob)
        else { self = .unknown; return }
        switch unpacked.kind {
        case FilesViewParams.listingKind:
            if let listing = try? LiveViewBlobCodec.decode(FilesListing.self, from: unpacked) {
                self = .listing(listing)
            } else {
                self = .unknown
            }
        case FilesViewParams.contentKind:
            if let meta = object["meta"],
                let header = try? LiveViewJSON.decode(FileContentHeader.self, from: meta)
            {
                self = .content(header, unpacked.blob)
            } else {
                self = .unknown
            }
        default:
            self = .unknown
        }
    }

    /// A content frame's body: the blob header with ``FileContentHeader`` under `meta`.
    public static func contentBody(packed: JSONValue, header: FileContentHeader) -> JSONValue {
        var body = packed.objectValue ?? [:]
        body["meta"] = try? LiveViewJSON.encode(header)
        return .object(body)
    }
}

/// Worktree-relative path helpers both ends agree on.
public enum WorktreeRelativePath {
    /// `child` inside `directory`, `/`-joined; the root is the empty path.
    public static func join(_ directory: String, _ child: String) -> String {
        directory.isEmpty ? child : directory + "/" + child
    }

    /// The last component, or the empty string for the root.
    public static func name(of path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? ""
    }
}
