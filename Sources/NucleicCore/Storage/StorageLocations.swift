import Foundation

// MARK: - The document

/// A storage relocation that started but hasn't been confirmed finished.
///
/// This is the crash journal, and it is what makes an interrupted move recoverable. It's written
/// *before* the first byte is copied and cleared only after the source has been retired, so the
/// two phases below are the only states a crash can leave behind — and each has exactly one safe
/// resolution (see ``StorageLocationPreflight/replayPendingMove(store:fileManager:)``).
public struct PendingStorageMove: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable {
        /// Bytes are in flight. The destination is partial and must be discarded; the source is
        /// still the whole truth and is still the recorded location.
        case copying
        /// The copy verified and the location was switched. Only retiring the source is left, so
        /// the destination is the truth and the source is safe to delete.
        case committed
    }

    /// How the bytes were moved. Recorded because it changes what an interrupted move *means*:
    /// a rename is atomic, so a missing source proves it succeeded, whereas under ``copy`` a
    /// missing source only means the drive holding it isn't mounted.
    public enum Strategy: String, Codable, Sendable {
        /// Cross-volume: copy, verify, then delete the original.
        case copy
        /// Same volume: a single atomic `rename(2)`, with no original left to delete.
        case rename
    }

    /// The raw ``StorageDomain`` value. Kept as a string so a journal written by a newer channel
    /// naming a domain this build doesn't know decodes rather than failing the whole document.
    public var domain: String
    public var source: String
    public var destination: String
    public var phase: Phase
    public var strategy: Strategy
    public var startedAt: Date

    public init(
        domain: String,
        source: String,
        destination: String,
        phase: Phase,
        strategy: Strategy = .copy,
        startedAt: Date
    ) {
        self.domain = domain
        self.source = source
        self.destination = destination
        self.phase = phase
        self.strategy = strategy
        self.startedAt = startedAt
    }

    // Hand-written so a journal without `strategy` decodes as `.copy` — the conservative reading,
    // which never concludes a move finished on the strength of a source that merely isn't mounted.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        domain = try container.decode(String.self, forKey: .domain)
        source = try container.decode(String.self, forKey: .source)
        destination = try container.decode(String.self, forKey: .destination)
        phase = try container.decode(Phase.self, forKey: .phase)
        strategy = try container.decodeIfPresent(Strategy.self, forKey: .strategy) ?? .copy
        startedAt = try container.decode(Date.self, forKey: .startedAt)
    }
}

/// The on-disk shape of `storage-locations.json`.
///
/// `locations` is a raw `[String: String]` rather than `[StorageDomain: URL]` on purpose: a
/// channel that knows more domains than this build must be able to write one here without this
/// build dropping it on the next save. Unknown keys ride through untouched.
public struct StorageLocationsDocument: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version: Int
    /// Raw ``StorageDomain`` value → absolute directory path.
    public var locations: [String: String]
    public var pendingMove: PendingStorageMove?

    public init(
        version: Int = StorageLocationsDocument.currentVersion,
        locations: [String: String] = [:],
        pendingMove: PendingStorageMove? = nil
    ) {
        self.version = version
        self.locations = locations
        self.pendingMove = pendingMove
    }

    public subscript(domain: StorageDomain) -> URL? {
        get {
            guard let path = locations[domain.rawValue], !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            if let newValue {
                locations[domain.rawValue] = newValue.standardizedFileURL.path
            } else {
                locations.removeValue(forKey: domain.rawValue)
            }
        }
    }
}

// MARK: - The store

/// Reads and writes `storage-locations.json`.
///
/// The file lives at the canonical ``NucleicPaths/dataRoot`` and is itself never relocatable —
/// the record of where everything went can't be one of the things that went somewhere. That makes
/// it the one path in Nucleic that is always in the same place, which is exactly what a launch
/// preflight needs.
public struct StorageLocationStore: Sendable {
    public enum StoreError: Error, LocalizedError, Equatable {
        /// The file exists but doesn't decode. Deliberately fatal rather than "treat as empty":
        /// silently falling back to the defaults would open a fresh empty store at the canonical
        /// root and leave the user's real data stranded on a drive nobody is looking at.
        case unreadable(String)
        case notWritable(String)

        public var errorDescription: String? {
            switch self {
            case .unreadable(let detail):
                "Nucleic couldn't read its storage-location settings: \(detail)"
            case .notWritable(let detail):
                "Nucleic couldn't save its storage-location settings: \(detail)"
            }
        }
    }

    public static let fileName = "storage-locations.json"

    public let fileURL: URL
    /// `nonisolated(unsafe)`: `FileManager` isn't `Sendable`, but every method used here goes
    /// through the documented thread-safe surface of `.default`, and the injected instance exists
    /// only so tests can point at a scratch directory.
    private nonisolated(unsafe) let fileManager: FileManager

    public init(
        fileURL: URL = NucleicPaths.canonicalDataRoot
            .appendingPathComponent(StorageLocationStore.fileName),
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    /// The recorded document. A missing file is the ordinary first-run case and yields an empty
    /// document; a *corrupt* one throws.
    public func load() throws -> StorageLocationsDocument {
        guard fileManager.fileExists(atPath: fileURL.path) else { return StorageLocationsDocument() }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw StoreError.unreadable(error.localizedDescription)
        }
        // An empty file is what a truncated write leaves behind; treat it as first-run rather
        // than as corruption, since there is nothing in it to strand.
        guard !data.isEmpty else { return StorageLocationsDocument() }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(StorageLocationsDocument.self, from: data)
        } catch {
            throw StoreError.unreadable(String(describing: error))
        }
    }

    public func save(_ document: StorageLocationsDocument) throws {
        do {
            try fileManager.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            var copy = document
            copy.version = StorageLocationsDocument.currentVersion
            try encoder.encode(copy).write(to: fileURL, options: .atomic)
        } catch {
            throw StoreError.notWritable(error.localizedDescription)
        }
    }

    /// Read, mutate, write — the shape every journal transition uses, so no caller can drop an
    /// unknown key by round-tripping through a narrower type.
    public func update(_ body: (inout StorageLocationsDocument) -> Void) throws {
        var document = try load()
        body(&document)
        try save(document)
    }
}

// MARK: - Resolution

/// Where each relocatable root actually is, resolved once and then treated as fixed.
///
/// Resolved once per process, at launch, before anything opens a store — and never re-resolved,
/// because a path that changes underneath a live `AppStore` is how you get half a session written
/// to the old root and half to the new one. Changing a location relaunches the app instead.
public struct ResolvedStorageLocations: Sendable, Equatable {
    /// The canonical `<Application Support>/Nucleic` (or `NUCLEIC_DATA_DIR`) root. Everything
    /// *not* relocatable still hangs off this.
    public let dataRoot: URL
    private let roots: [StorageDomain: URL]
    private let overridden: Set<StorageDomain>
    /// The launch-time classification after following the Hydrangea root's symlinks. This can be
    /// true without a settings-document override when the nominal default path redirects to
    /// external storage.
    let hydrangeaStoreIsEffectivelyOverridden: Bool
    /// Transient launch proof for an effectively overridden Hydrangea root, including Linux mount provenance.
    /// It deliberately lives on this value rather than in a process-global path map, so
    /// independently constructed AppStores cannot inherit one another's observation and it can
    /// never survive a relaunch or volume replacement.
    let hydrangeaVolumeResolution: StorageVolumeIdentity.Resolution?
    /// The root-incarnation identifier read or created during launch preflight. Its boot-volume
    /// root key and UUID are only an observation; the root-keyed boot-volume binding (including
    /// epoch and active/retired state) remains the durable authority.
    let hydrangeaStoreAuthorityCanonicalRoot: String?
    let hydrangeaStoreAuthorityID: UUID?

    init(
        dataRoot: URL, roots: [StorageDomain: URL], overridden: Set<StorageDomain>,
        hydrangeaStoreIsEffectivelyOverridden: Bool? = nil,
        hydrangeaVolumeResolution: StorageVolumeIdentity.Resolution? = nil,
        hydrangeaStoreAuthorityCanonicalRoot: String? = nil,
        hydrangeaStoreAuthorityID: UUID? = nil
    ) {
        self.dataRoot = dataRoot
        self.roots = roots
        self.overridden = overridden
        self.hydrangeaStoreIsEffectivelyOverridden = hydrangeaStoreIsEffectivelyOverridden
            ?? overridden.contains(.hydrangeaStore)
        self.hydrangeaVolumeResolution = hydrangeaVolumeResolution
        self.hydrangeaStoreAuthorityCanonicalRoot = hydrangeaStoreAuthorityCanonicalRoot
        self.hydrangeaStoreAuthorityID = hydrangeaStoreAuthorityID
    }

    func recordingHydrangeaPreflightProof(
        resolvedRoot: URL,
        effectivelyOverridden: Bool,
        volumeResolution: StorageVolumeIdentity.Resolution?,
        canonicalAuthorityRoot: String?,
        storeAuthorityID: UUID?
    ) -> ResolvedStorageLocations {
        var resolvedRoots = roots
        resolvedRoots[.hydrangeaStore] = resolvedRoot
        return ResolvedStorageLocations(
            dataRoot: dataRoot, roots: resolvedRoots, overridden: overridden,
            hydrangeaStoreIsEffectivelyOverridden: effectivelyOverridden,
            hydrangeaVolumeResolution: volumeResolution,
            hydrangeaStoreAuthorityCanonicalRoot: canonicalAuthorityRoot,
            hydrangeaStoreAuthorityID: storeAuthorityID)
    }

    public subscript(domain: StorageDomain) -> URL {
        // Every domain is populated by `resolve`; the fallback keeps this total rather than
        // trapping on a path lookup during launch.
        roots[domain] ?? domain.defaultRoot(dataRoot: dataRoot)
    }

    public var hydrangeaStore: URL { self[.hydrangeaStore] }
    public var sessions: URL { self[.sessions] }
    public var containers: URL { self[.containers] }
    public var virtualMachines: URL { self[.virtualMachines] }
    public var projects: URL { self[.projects] }

    /// Whether the user has moved this root off its default.
    public func isOverridden(_ domain: StorageDomain) -> Bool { overridden.contains(domain) }

    public var overriddenDomains: Set<StorageDomain> { overridden }

    /// Resolve every domain: the recorded override if there is one, else the default.
    public static func resolve(
        document: StorageLocationsDocument,
        dataRoot: URL = NucleicPaths.canonicalDataRoot,
        fileManager: FileManager = .default
    ) -> ResolvedStorageLocations {
        var roots: [StorageDomain: URL] = [:]
        var overridden: Set<StorageDomain> = []
        for domain in StorageDomain.allCases {
            if let override = document[domain] {
                roots[domain] = override
                overridden.insert(domain)
            } else {
                roots[domain] = domain.defaultRoot(dataRoot: dataRoot, fileManager: fileManager)
            }
        }
        return ResolvedStorageLocations(dataRoot: dataRoot, roots: roots, overridden: overridden)
    }

    /// Every domain at its default location — the answer for a process with no settings file, and
    /// the fallback a test or a headless caller gets without touching disk twice.
    public static func defaults(
        dataRoot: URL = NucleicPaths.canonicalDataRoot,
        fileManager: FileManager = .default
    ) -> ResolvedStorageLocations {
        resolve(document: StorageLocationsDocument(), dataRoot: dataRoot, fileManager: fileManager)
    }

    /// Load and resolve in one step, falling back to the defaults when the settings file can't be
    /// read. Only for callers that have already surfaced the read failure some other way — the
    /// app's launch preflight reports it instead of swallowing it.
    public static func resolveOrDefaults(
        store: StorageLocationStore = StorageLocationStore(),
        dataRoot: URL = NucleicPaths.canonicalDataRoot,
        fileManager: FileManager = .default
    ) -> ResolvedStorageLocations {
        let document = (try? store.load()) ?? StorageLocationsDocument()
        return resolve(document: document, dataRoot: dataRoot, fileManager: fileManager)
    }
}
