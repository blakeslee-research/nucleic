import Foundation
import HydrangeaProtocol

// MARK: - Wire helpers

/// Canonical rendering shared by every Obsidian tool reply.
public enum ObsidianWire {
    /// Agent-facing tool results are deliberately bounded even when Obsidian returns an enormous
    /// note or search result. The replacement remains valid JSON and makes the clipping explicit.
    public static let agentResultByteLimit = 64 * 1024
    public static let truncationMarker = "\n… [truncated by Nucleic]"

    public static func denied(_ message: String) -> String {
        JSONValue.object(["denied": .bool(true), "message": .string(message)]).canonicalString()
    }

    public static func failed(_ message: String) -> String {
        JSONValue.object(["failed": .bool(true), "message": .string(message)]).canonicalString()
    }

    public static func success(_ data: JSONValue) -> String {
        JSONValue.object(["ok": .bool(true), "data": bounded(data)]).canonicalString()
    }

    /// Preserve valid JSON when clipping: an oversized value becomes a preview envelope rather
    /// than a byte-truncated (and therefore unparsable) document.
    public static func bounded(_ value: JSONValue, limit: Int = agentResultByteLimit) -> JSONValue {
        let rendered = value.canonicalString()
        guard rendered.utf8.count > limit else { return value }
        let markerBytes = truncationMarker.utf8.count
        let budget = max(0, limit - markerBytes - 128)
        var bytes = Array(rendered.utf8.prefix(budget))
        while !bytes.isEmpty, String(bytes: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        let preview = String(bytes: bytes, encoding: .utf8) ?? ""
        return .object([
            "truncated": .bool(true),
            "original_bytes": .number(Double(rendered.utf8.count)),
            "preview": .string(preview + truncationMarker),
        ])
    }
}

// MARK: - Shared domain values

public enum ObsidianCapabilityTier: String, Codable, Sendable, Equatable, CaseIterable {
    case bridge
    case builtinCLI
    case fileAccess
    case none
}

public enum ObsidianConnectionState: Sendable, Equatable {
    case unconfigured
    case connecting
    case connected(
        tier: ObsidianCapabilityTier, bridgeVersion: String?, obsidianVersion: String?)
    case obsidianNotRunning
    case cliUnavailable
    case restricted
    case incompatibleBridge(min: String, found: String)

    public var capabilityTier: ObsidianCapabilityTier {
        switch self {
        case .connected(let tier, _, _): tier
        default: .none
        }
    }

    public func jsonValue() -> JSONValue {
        switch self {
        case .unconfigured: return .object(["state": .string("unconfigured")])
        case .connecting: return .object(["state": .string("connecting")])
        case .obsidianNotRunning: return .object(["state": .string("obsidian_not_running")])
        case .cliUnavailable: return .object(["state": .string("cli_unavailable")])
        case .restricted: return .object(["state": .string("restricted")])
        case .incompatibleBridge(let min, let found):
            return .object([
                "state": .string("incompatible_bridge"), "minimum": .string(min),
                "found": .string(found),
            ])
        case .connected(let tier, let bridgeVersion, let obsidianVersion):
            return .object([
                "state": .string("connected"), "tier": .string(tier.rawValue),
                "bridge_version": bridgeVersion.map(JSONValue.string) ?? .null,
                "obsidian_version": obsidianVersion.map(JSONValue.string) ?? .null,
            ])
        }
    }
}

public struct ObsidianVaultDescriptor: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let path: String
    public let open: Bool

    public init(id: String, name: String, path: String, open: Bool) {
        self.id = id
        self.name = name
        self.path = path
        self.open = open
    }

    public func jsonValue() -> JSONValue {
        .object([
            "id": .string(id), "name": .string(name), "path": .string(path),
            "open": .bool(open),
        ])
    }
}

/// One ordered event emitted by the bridge hub, or the synthetic signal that tells consumers a
/// boot boundary made incremental replay impossible.
public enum ObsidianVaultEvent: Sendable, Equatable {
    case event(Envelope)
    case resyncRequired(previousBootID: String?, currentBootID: String)

    public struct Envelope: Codable, Sendable, Equatable {
        public let seq: Int64
        public let ts: String
        public let type: String
        public let path: String
        public let oldPath: String?
        public let etag: String?
        public let origin: Origin

        public enum Origin: String, Codable, Sendable, Equatable { case user, bridge }

        public init(
            seq: Int64, ts: String, type: String, path: String, oldPath: String? = nil,
            etag: String? = nil, origin: Origin
        ) {
            self.seq = seq
            self.ts = ts
            self.type = type
            self.path = path
            self.oldPath = oldPath
            self.etag = etag
            self.origin = origin
        }

        /// The bridge stamps `ts` with `Date.now()` — epoch milliseconds — while the host models it
        /// as an ISO-8601 string. Accepting both is what keeps the socket alive: a strict string
        /// decode fails on *every* frame the bridge sends, which reads as a dead connection rather
        /// than as a type mismatch.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            seq = try container.decode(Int64.self, forKey: .seq)
            if let text = try? container.decode(String.self, forKey: .ts) {
                ts = text
            } else {
                ts = Self.isoTimestamp(
                    millisecondsSinceEpoch: try container.decode(Double.self, forKey: .ts))
            }
            type = try container.decode(String.self, forKey: .type)
            path = try container.decode(String.self, forKey: .path)
            oldPath = try container.decodeIfPresent(String.self, forKey: .oldPath)
            etag = try container.decodeIfPresent(String.self, forKey: .etag)
            origin = try container.decode(Origin.self, forKey: .origin)
        }

        static func isoTimestamp(millisecondsSinceEpoch: Double) -> String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter.string(
                from: Date(timeIntervalSince1970: millisecondsSinceEpoch / 1_000))
        }

        public func jsonValue() -> JSONValue {
            .object([
                "seq": .number(Double(seq)), "ts": .string(ts), "type": .string(type),
                "path": .string(path), "oldPath": oldPath.map(JSONValue.string) ?? .null,
                "etag": etag.map(JSONValue.string) ?? .null, "origin": .string(origin.rawValue),
            ])
        }
    }

    public func jsonValue() -> JSONValue {
        switch self {
        case .event(let envelope): return envelope.jsonValue()
        case .resyncRequired(let previous, let current):
            return .object([
                "type": .string("resyncRequired"),
                "previous_boot_id": previous.map(JSONValue.string) ?? .null,
                "boot_id": .string(current),
            ])
        }
    }
}

public enum ObsidianBridgeErrorCode: String, Codable, Sendable, Equatable {
    case notFound = "NOT_FOUND"
    case conflict = "CONFLICT"
    case restricted = "RESTRICTED"
    case unsupported = "UNSUPPORTED"
    case invalidArguments = "INVALID_ARGS"
    case `internal` = "INTERNAL"
}

public enum ObsidianError: LocalizedError, Sendable, Equatable {
    case binaryMissing(String)
    case timedOut(seconds: Double)
    case nonzeroExit(status: Int32, stderr: String)
    case nonJSONOutput(String)
    case outputTruncated(limit: Int)
    case bridge(code: ObsidianBridgeErrorCode, message: String, details: JSONValue?)
    case invalidVaultConfiguration(String)
    case vaultNotFound(String)
    case pathEscapesVault(String)
    case protectedPath(String)
    case conflict(expected: String, found: String)
    case unsupported(String)
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .binaryMissing(let path): "Obsidian CLI is unavailable (tried \(path))."
        case .timedOut(let seconds): "Obsidian CLI timed out after \(seconds) seconds."
        case .nonzeroExit(let status, let stderr):
            "Obsidian CLI exited with status \(status)\(stderr.isEmpty ? "" : ": \(stderr)")"
        case .nonJSONOutput(let output): "Obsidian bridge returned non-JSON output: \(output)"
        case .outputTruncated(let limit):
            "Obsidian CLI output exceeded the \(limit)-byte safety limit."
        case .bridge(_, let message, _): message
        case .invalidVaultConfiguration(let message): message
        case .vaultNotFound(let id): "No Obsidian vault has id \(id)."
        case .pathEscapesVault(let path): "Path escapes the Obsidian vault: \(path)"
        case .protectedPath(let path): "Direct access to protected Obsidian path is forbidden: \(path)"
        case .conflict(let expected, let found):
            "The note changed (expected etag \(expected), found \(found))."
        case .unsupported(let message): message
        case .transport(let message): message
        }
    }
}

// MARK: - Requests

public struct ObsidianStatusRequest: Sendable, Equatable {
    public let vaultID: String?
    public init(vaultID: String? = nil) { self.vaultID = vaultID }
}

public enum ObsidianListKind: String, Codable, Sendable, Equatable, CaseIterable {
    case notes, folders, canvas, plugins, commands, templates, vaults
}

public struct ObsidianListRequest: Sendable, Equatable {
    public let vaultID: String?
    public let kind: ObsidianListKind
    public let path: String?
    public let recursive: Bool
    public init(
        vaultID: String? = nil, kind: ObsidianListKind, path: String? = nil,
        recursive: Bool = true
    ) {
        self.vaultID = vaultID; self.kind = kind; self.path = path; self.recursive = recursive
    }
}

public struct ObsidianReadRequest: Sendable, Equatable {
    public let vaultID: String?
    public let path: String
    public init(vaultID: String? = nil, path: String) { self.vaultID = vaultID; self.path = path }
}

/// What `query` is matched against. `tag` and `property` are metadata-cache lookups the bridge
/// answers; only `text` has a meaningful off-bridge equivalent.
public enum ObsidianSearchMode: String, Codable, Sendable, Equatable, CaseIterable {
    case text, tag, property
}

public struct ObsidianSearchRequest: Sendable, Equatable {
    public let vaultID: String?
    public let query: String
    public let mode: ObsidianSearchMode
    public let path: String?
    public let limit: Int
    public init(
        vaultID: String? = nil, query: String, mode: ObsidianSearchMode = .text,
        path: String? = nil, limit: Int = 50
    ) {
        self.vaultID = vaultID; self.query = query; self.mode = mode; self.path = path
        // Clamped to the bridge's own declared ceiling. Clamping higher here only produced a
        // `limit` the bridge rejected as out of range once the request reached it.
        self.limit = min(max(limit, 1), 100)
    }
}

public enum ObsidianGraphKind: String, Codable, Sendable, Equatable {
    case graph, backlinks, links, unresolved, orphans, outline, tags
}

public struct ObsidianGraphRequest: Sendable, Equatable {
    public let vaultID: String?
    public let kind: ObsidianGraphKind
    public let path: String?
    public init(vaultID: String? = nil, kind: ObsidianGraphKind = .graph, path: String? = nil) {
        self.vaultID = vaultID; self.kind = kind; self.path = path
    }
}

public enum ObsidianWatchAction: String, Codable, Sendable, Equatable { case subscribe, unsubscribe }

public struct ObsidianWatchRequest: Sendable, Equatable {
    public let action: ObsidianWatchAction
    public let vaultID: String?
    public let subscriptionID: String?
    public let pathPrefix: String?
    public let eventTypes: Set<String>
    public init(
        action: ObsidianWatchAction, vaultID: String? = nil, subscriptionID: String? = nil,
        pathPrefix: String? = nil, eventTypes: Set<String> = []
    ) {
        self.action = action; self.vaultID = vaultID; self.subscriptionID = subscriptionID
        self.pathPrefix = pathPrefix; self.eventTypes = eventTypes
    }
}

public enum ObsidianWriteMode: String, Codable, Sendable, Equatable {
    case create, overwrite, append, prepend
}

public struct ObsidianWriteRequest: Sendable, Equatable {
    public let vaultID: String?
    public let path: String
    public let content: String
    public let mode: ObsidianWriteMode
    public let ifMatch: String?
    public let createDirs: Bool
    public let daily: Bool
    public let template: String?
    public init(
        vaultID: String? = nil, path: String, content: String, mode: ObsidianWriteMode,
        ifMatch: String? = nil, createDirs: Bool = false, daily: Bool = false,
        template: String? = nil
    ) {
        self.vaultID = vaultID; self.path = path; self.content = content; self.mode = mode
        self.ifMatch = ifMatch; self.createDirs = createDirs; self.daily = daily
        self.template = template
    }
}

/// The operations `nucleic:note:patch` accepts. The tool takes the patch as one opaque value, so
/// this is what ``ObsidianManager`` validates it against before exploding it into bridge flags.
public enum ObsidianPatchOperation: String, Codable, Sendable, Equatable, CaseIterable {
    case replace, append, prepend, delete
}

public struct ObsidianPatchRequest: Sendable, Equatable {
    public let vaultID: String?
    public let path: String
    public let patch: JSONValue
    public let ifMatch: String?
    public init(vaultID: String? = nil, path: String, patch: JSONValue, ifMatch: String? = nil) {
        self.vaultID = vaultID; self.path = path; self.patch = patch; self.ifMatch = ifMatch
    }
}

public struct ObsidianMoveRequest: Sendable, Equatable {
    public let vaultID: String?
    public let from: String
    public let to: String
    public let ifMatch: String?
    public let createDirs: Bool
    public init(
        vaultID: String? = nil, from: String, to: String, ifMatch: String? = nil,
        createDirs: Bool = false
    ) {
        self.vaultID = vaultID; self.from = from; self.to = to; self.ifMatch = ifMatch
        self.createDirs = createDirs
    }
}

public struct ObsidianDeleteRequest: Sendable, Equatable {
    public let vaultID: String?
    public let path: String
    public let permanent: Bool
    public let ifMatch: String?
    public init(
        vaultID: String? = nil, path: String, permanent: Bool = false, ifMatch: String? = nil
    ) {
        self.vaultID = vaultID; self.path = path; self.permanent = permanent; self.ifMatch = ifMatch
    }
}

public struct ObsidianOpenRequest: Sendable, Equatable {
    public let vaultID: String?
    public let path: String?
    public let newLeaf: Bool
    public init(vaultID: String? = nil, path: String? = nil, newLeaf: Bool = false) {
        self.vaultID = vaultID; self.path = path; self.newLeaf = newLeaf
    }
}

public enum ObsidianCommandAction: String, Codable, Sendable, Equatable { case list, execute }

public struct ObsidianCommandRequest: Sendable, Equatable {
    public let vaultID: String?
    public let action: ObsidianCommandAction
    public let id: String?
    public init(vaultID: String? = nil, action: ObsidianCommandAction, id: String? = nil) {
        self.vaultID = vaultID; self.action = action; self.id = id
    }
}

public enum ObsidianPluginsAction: String, Codable, Sendable, Equatable {
    case list, enable, disable, install, uninstall, reload, restrict, settingsGet, settingsSet
}

public struct ObsidianPluginsRequest: Sendable, Equatable {
    public let vaultID: String?
    public let action: ObsidianPluginsAction
    public let id: String?
    public let version: String?
    public let restricted: Bool?
    public let setting: String?
    public let value: JSONValue?
    public init(
        vaultID: String? = nil, action: ObsidianPluginsAction, id: String? = nil,
        version: String? = nil, restricted: Bool? = nil, setting: String? = nil,
        value: JSONValue? = nil
    ) {
        self.vaultID = vaultID; self.action = action; self.id = id; self.version = version
        self.restricted = restricted; self.setting = setting; self.value = value
    }
}

// MARK: - Replies

public struct ObsidianStatusResult: Sendable, Equatable {
    public let state: ObsidianConnectionState
    public let vaults: [ObsidianVaultDescriptor]
    public let selectedVaultID: String?
    public init(
        state: ObsidianConnectionState, vaults: [ObsidianVaultDescriptor],
        selectedVaultID: String?
    ) {
        self.state = state; self.vaults = vaults; self.selectedVaultID = selectedVaultID
    }
    public func jsonValue() -> JSONValue {
        .object([
            "connection": state.jsonValue(), "vaults": .array(vaults.map { $0.jsonValue() }),
            "selected_vault_id": selectedVaultID.map(JSONValue.string) ?? .null,
        ])
    }
}

private func obsidianReplyJSON(_ reply: ObsidianReplyStorage) -> String {
    switch reply {
    case .denied(let message): ObsidianWire.denied(message)
    case .failed(let message): ObsidianWire.failed(message)
    case .success(let value): ObsidianWire.success(value)
    }
}

private enum ObsidianReplyStorage { case denied(String), failed(String), success(JSONValue) }

public enum ObsidianStatusReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), result(ObsidianStatusResult)
    public func wireJSON() -> String {
        switch self {
        case .denied(let m): obsidianReplyJSON(.denied(m))
        case .failed(let m): obsidianReplyJSON(.failed(m))
        case .result(let r): obsidianReplyJSON(.success(r.jsonValue()))
        }
    }
}

public enum ObsidianListReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), result(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage {
        switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .result(let v): .success(v) }
    }
}
public enum ObsidianReadReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), result(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .result(let v): .success(v) } }
}
public enum ObsidianSearchReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), result(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .result(let v): .success(v) } }
}
public enum ObsidianGraphReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), result(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .result(let v): .success(v) } }
}
public enum ObsidianWatchReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), result(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .result(let v): .success(v) } }
}

public enum ObsidianWriteReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}
public enum ObsidianPatchReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}
public enum ObsidianMoveReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}
public enum ObsidianDeleteReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}
public enum ObsidianOpenReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}
public enum ObsidianCommandReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}
public enum ObsidianPluginsReply: Sendable, Equatable {
    case denied(message: String), failed(message: String), ran(JSONValue)
    public func wireJSON() -> String { storage.wireJSON }
    private var storage: ObsidianReplyStorage { switch self { case .denied(let m): .denied(m); case .failed(let m): .failed(m); case .ran(let v): .success(v) } }
}

private extension ObsidianReplyStorage { var wireJSON: String { obsidianReplyJSON(self) } }

// MARK: - Handler bundle

/// Parsed, no-throw tool closures threaded from the app to the MCP server. Approval policy belongs
/// outside this bundle; each closure only performs the already-authorized operation.
public struct ObsidianToolHandlers: Sendable {
    public let status: @Sendable (ObsidianStatusRequest) async -> ObsidianStatusReply
    public let list: @Sendable (ObsidianListRequest) async -> ObsidianListReply
    public let read: @Sendable (ObsidianReadRequest) async -> ObsidianReadReply
    public let search: @Sendable (ObsidianSearchRequest) async -> ObsidianSearchReply
    public let graph: @Sendable (ObsidianGraphRequest) async -> ObsidianGraphReply
    public let watch: @Sendable (ObsidianWatchRequest) async -> ObsidianWatchReply
    public let write: @Sendable (ObsidianWriteRequest) async -> ObsidianWriteReply
    public let patch: @Sendable (ObsidianPatchRequest) async -> ObsidianPatchReply
    public let move: @Sendable (ObsidianMoveRequest) async -> ObsidianMoveReply
    public let delete: @Sendable (ObsidianDeleteRequest) async -> ObsidianDeleteReply
    public let open: @Sendable (ObsidianOpenRequest) async -> ObsidianOpenReply
    public let command: @Sendable (ObsidianCommandRequest) async -> ObsidianCommandReply
    public let plugins: @Sendable (ObsidianPluginsRequest) async -> ObsidianPluginsReply

    public init(
        status: @escaping @Sendable (ObsidianStatusRequest) async -> ObsidianStatusReply,
        list: @escaping @Sendable (ObsidianListRequest) async -> ObsidianListReply,
        read: @escaping @Sendable (ObsidianReadRequest) async -> ObsidianReadReply,
        search: @escaping @Sendable (ObsidianSearchRequest) async -> ObsidianSearchReply,
        graph: @escaping @Sendable (ObsidianGraphRequest) async -> ObsidianGraphReply,
        watch: @escaping @Sendable (ObsidianWatchRequest) async -> ObsidianWatchReply,
        write: @escaping @Sendable (ObsidianWriteRequest) async -> ObsidianWriteReply,
        patch: @escaping @Sendable (ObsidianPatchRequest) async -> ObsidianPatchReply,
        move: @escaping @Sendable (ObsidianMoveRequest) async -> ObsidianMoveReply,
        delete: @escaping @Sendable (ObsidianDeleteRequest) async -> ObsidianDeleteReply,
        open: @escaping @Sendable (ObsidianOpenRequest) async -> ObsidianOpenReply,
        command: @escaping @Sendable (ObsidianCommandRequest) async -> ObsidianCommandReply,
        plugins: @escaping @Sendable (ObsidianPluginsRequest) async -> ObsidianPluginsReply
    ) {
        self.status = status; self.list = list; self.read = read; self.search = search
        self.graph = graph; self.watch = watch; self.write = write; self.patch = patch
        self.move = move; self.delete = delete; self.open = open; self.command = command
        self.plugins = plugins
    }
}
