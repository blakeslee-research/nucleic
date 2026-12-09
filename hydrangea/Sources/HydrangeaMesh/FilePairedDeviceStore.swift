import Foundation
import HydrangeaProtocol

public struct FilePairedDeviceDocument: Codable, Sendable, Equatable {
    public var devices: [PairedDevice]
    public var tombstones: [MeshTombstone]

    public init(devices: [PairedDevice], tombstones: [MeshTombstone]) {
        self.devices = devices.sorted { $0.deviceID < $1.deviceID }
        self.tombstones = tombstones.sorted { $0.deviceID < $1.deviceID }
    }
}

public enum FilePairedDeviceStoreStrictError: Error, Sendable, Equatable {
    case unreadable(String)
    case duplicateDevice(String)
    case duplicateTombstone(String)
    case readBackMismatch
}

/// A `PairedDeviceStore` that persists its pins to a JSON file on disk, so paired-device
/// records survive a host restart — including the frequent relaunches a canary build does when
/// it auto-updates.
///
/// Why this matters: the host pins each phone's static key at pairing and checks it on every
/// reconnect. With the old in-memory-only store, every sync-server restart forgot every paired
/// phone, so the phone's next IK reconnect looked up an *unknown* device and was rejected
/// `.unauthorized`. Because that rejection happens *before* the Noise session is established, the
/// host can't seal an error frame to explain it — it just drops the socket, and the phone
/// surfaces a bare "handshake closed" error with no way to recover but re-pair. Persisting the
/// pins keeps reconnects working across launches.
///
/// The dataset is tiny (a handful of devices) and writes are infrequent (pair, the metadata
/// refresh on each reconnect, revoke), so the whole table lives in memory and is rewritten
/// atomically on every change. Nothing secret is stored — only the device's *public* static key,
/// its label, granted scope, and APNs token; the one-time pairing secret never touches disk — so
/// a plain file (not the Keychain) is appropriate. Load failures degrade to an empty set rather
/// than throwing, so a corrupt or unreadable file never blocks the sync server from starting: the
/// user simply re-pairs.
public actor FilePairedDeviceStore: PairedDeviceStore {
    private let url: URL
    private let rollbackURL: URL?
    private let persistenceWillWrite: @Sendable (FilePairedDeviceDocument) async throws -> Void
    private let persistenceDidVerify: @Sendable (FilePairedDeviceDocument) async -> Void
    private let persistenceDidFail: @Sendable (String) async -> Void
    private var devices: [String: PairedDevice]
    private var deadTombstones: [String: MeshTombstone]
    /// One persist at a time. `persist()` suspends at its hooks, and actor reentrancy would let a
    /// second upsert rewrite the files before the first one's verification read them back.
    private var persistInFlight = false
    private var persistWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        url: URL,
        rollbackURL: URL? = nil,
        persistenceWillWrite: @escaping @Sendable (
            FilePairedDeviceDocument
        ) async throws -> Void = { _ in },
        persistenceDidVerify: @escaping @Sendable (FilePairedDeviceDocument) async -> Void = { _ in },
        persistenceDidFail: @escaping @Sendable (String) async -> Void = { _ in }
    ) {
        self.url = url
        self.rollbackURL = rollbackURL
        self.persistenceWillWrite = persistenceWillWrite
        self.persistenceDidVerify = persistenceDidVerify
        self.persistenceDidFail = persistenceDidFail
        let loaded = Self.load(from: url)
        self.devices = loaded.devices
        self.deadTombstones = loaded.tombstones
    }

    public func device(_ id: String) async -> PairedDevice? { devices[id] }
    public func all() async -> [PairedDevice] { Array(devices.values) }

    public func upsert(_ device: PairedDevice) async {
        // A fresh pin (larger `pairedAt`) supersedes an older revocation, but the tombstone is kept
        // and still gossiped (tenancy T3, finding 2), so a member that was offline for the
        // revocation and the re-pairing still learns of it. The file format is unchanged: a
        // device and a tombstone for the same ID were always both representable.
        //
        // OPT-0.1c fix round 1 (1c-1): the other way round, a record that is NOT newer than the
        // revocation is refused (a no-op, the tombstone stays). `tombstone(_:)` applies the same rule
        // from the other side (it keeps a pin only when `pairedAt > revokedAt`), so a roster refresh
        // that read a pin just before a revocation landed (`MeshRosterMerge`'s flush is two actor
        // calls) cannot bring the revoked device back. A genuine re-pairing is dated after the
        // revocation and passes.
        if let dead = deadTombstones[device.deviceID], dead.revokedAt >= device.pairedAt { return }
        devices[device.deviceID] = device
        await persist()
    }

    public func remove(_ id: String) async {
        devices[id] = nil
        await persist()
    }

    // MARK: - Tombstones (mesh "join" group-wide revocation)

    public func tombstones() async -> [MeshTombstone] { Array(deadTombstones.values) }

    public func tombstone(_ t: MeshTombstone) async {
        // A re-pair after the revocation wins — ignore the now-stale death.
        if let dev = devices[t.deviceID], dev.pairedAt > t.revokedAt { return }
        if let existing = deadTombstones[t.deviceID], existing.revokedAt >= t.revokedAt {
            if devices[t.deviceID] != nil { devices[t.deviceID] = nil; await persist() }
            return
        }
        deadTombstones[t.deviceID] = t
        devices[t.deviceID] = nil
        await persist()
    }

    public func removeTombstone(_ id: String) async {
        guard deadTombstones[id] != nil else { return }
        deadTombstones[id] = nil
        await persist()
    }

    public func isTombstoned(_ id: String) async -> Bool { deadTombstones[id] != nil }

    // MARK: - Disk

    /// On-disk shape: an envelope `{devices, tombstones}`. A store written before tombstones
    /// existed is a bare `[PairedDevice]` JSON array — decoded via the fallback as
    /// `{devices, tombstones: []}`, so old pins load unchanged.
    private static func load(
        from url: URL
    ) -> (devices: [String: PairedDevice], tombstones: [String: MeshTombstone]) {
        guard let data = try? Data(contentsOf: url) else { return ([:], [:]) }
        if let env = try? JSONDecoder().decode(FilePairedDeviceDocument.self, from: data) {
            return (
                Dictionary(env.devices.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, b in b }),
                Dictionary(env.tombstones.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, b in b }))
        }
        // Legacy bare array (pre-tombstone store).
        if let list = try? JSONDecoder().decode([PairedDevice].self, from: data) {
            return (Dictionary(list.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, b in b }), [:])
        }
        return ([:], [:])
    }

    /// Strict raw-medium codec used by import and rollback verification. Unlike the live store's
    /// compatibility load, corruption and I/O denial are never converted to an empty roster.
    public static func readDocument(from url: URL) throws -> FilePairedDeviceDocument? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let cocoa = error as NSError
            if cocoa.domain == NSCocoaErrorDomain,
               cocoa.code == CocoaError.fileReadNoSuchFile.rawValue
            {
                return nil
            }
            throw FilePairedDeviceStoreStrictError.unreadable(String(describing: error))
        }
        return try decodeDocument(data)
    }

    public static func decodeDocument(_ data: Data) throws -> FilePairedDeviceDocument {
        do {
            if let envelope = try? JSONDecoder().decode(FilePairedDeviceDocument.self, from: data) {
                return try validated(envelope)
            }
            return try validated(FilePairedDeviceDocument(
                devices: JSONDecoder().decode([PairedDevice].self, from: data),
                tombstones: []))
        } catch let error as FilePairedDeviceStoreStrictError {
            throw error
        } catch {
            throw FilePairedDeviceStoreStrictError.unreadable(String(describing: error))
        }
    }

    public static func canonicalBytes(_ document: FilePairedDeviceDocument) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(validated(document))
    }

    public static func writeDocument(
        _ document: FilePairedDeviceDocument, to url: URL
    ) throws {
        let expected = try validated(document)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try canonicalBytes(expected).write(to: url, options: .atomic)
        guard try readDocument(from: url) == expected else {
            throw FilePairedDeviceStoreStrictError.readBackMismatch
        }
    }

    public static func removeDocument(at url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            let cocoa = error as NSError
            guard cocoa.domain == NSCocoaErrorDomain,
                  cocoa.code == CocoaError.fileNoSuchFile.rawValue
            else { throw error }
        }
        guard try readDocument(from: url) == nil else {
            throw FilePairedDeviceStoreStrictError.readBackMismatch
        }
    }

    private static func validated(
        _ document: FilePairedDeviceDocument
    ) throws -> FilePairedDeviceDocument {
        var deviceIDs: Set<String> = []
        for device in document.devices where !deviceIDs.insert(device.deviceID).inserted {
            throw FilePairedDeviceStoreStrictError.duplicateDevice(device.deviceID)
        }
        var tombstoneIDs: Set<String> = []
        for tombstone in document.tombstones
            where !tombstoneIDs.insert(tombstone.deviceID).inserted
        {
            throw FilePairedDeviceStoreStrictError.duplicateTombstone(tombstone.deviceID)
        }
        return FilePairedDeviceDocument(
            devices: document.devices, tombstones: document.tombstones)
    }

    /// Group commit counters (see `persist()`): how many changes have asked for a write, and the
    /// highest such request a completed write's snapshot included.
    private var persistRequests = 0
    private var persistCovered = 0

    /// Queue behind any persist in progress (FIFO). The turn is handed straight to the next waiter
    /// on release, so `persistInFlight` stays set across the hand-off and nobody can slip in.
    private func acquirePersistTurn() async {
        guard persistInFlight else {
            persistInFlight = true
            return
        }
        await withCheckedContinuation { persistWaiters.append($0) }
    }

    private func releasePersistTurn() {
        if persistWaiters.isEmpty {
            persistInFlight = false
        } else {
            persistWaiters.removeFirst().resume()
        }
    }

    /// Serialized: willWrite → write → verify of one persist completes before the next begins.
    /// The document is snapshotted after the turn is taken, so each write carries the newest state
    /// and the verification reads back exactly what that write put on disk.
    ///
    /// Group commit: every caller has already applied its change in memory when it asks. A caller
    /// whose turn comes after a write whose snapshot already held its change returns without
    /// writing again, so concurrent changes that queue behind one write are covered by ONE
    /// following write. A change is never reported done before a completed, verified write that
    /// includes it; a write that fails covers nobody, so each queued caller then tries for itself.
    private func persist() async {
        persistRequests += 1
        let ticket = persistRequests
        await acquirePersistTurn()
        defer { releasePersistTurn() }
        if persistCovered >= ticket { return }
        // The group's window: changes already waiting in the actor's queue apply (and queue for
        // the turn) before the snapshot below, so this write carries them too.
        await Task.yield()
        let covers = persistRequests
        let document = FilePairedDeviceDocument(
            devices: Array(devices.values), tombstones: Array(deadTombstones.values))
        if let rollbackURL {
            do {
                try await persistenceWillWrite(document)
                try Self.writeDocument(document, to: rollbackURL)
                try Self.writeDocument(document, to: url)
                persistCovered = max(persistCovered, covers)
                await persistenceDidVerify(document)
            } catch {
                await persistenceDidFail(String(describing: error))
            }
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try Self.canonicalBytes(document)
            try data.write(to: url, options: .atomic)
            persistCovered = max(persistCovered, covers)
        } catch {
            // Best-effort: a write failure (disk full, permissions) leaves the in-memory set
            // authoritative for this run; the pin just won't survive the next restart.
        }
    }
}
