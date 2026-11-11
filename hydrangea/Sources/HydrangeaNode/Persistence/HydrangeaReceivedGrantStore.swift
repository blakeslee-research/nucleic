import Foundation
import HydrangeaProtocol

/// The grants this node has *received* as a guest, keyed by the device ID of the host that signed
/// each one (tenancy plan §4: "so the guest knows its rights").
///
/// Local only: the file never leaves the device and no wire message carries it. It is a record of
/// what hosts said, not an authority; the hosts enforce their own pins. Only a grant that
/// `PeerClient` already verified (it names this device, was issued by the sending host and verifies
/// against that host's pinned signing key) reaches `record(_:from:)`.
///
/// **File.** `<persistenceRoot>/received-grants.json`, UTF-8 JSON with sorted keys:
/// `{"version": 1, "grants": {"<host device ID>": <GuestGrant>}}`. `GuestGrant` uses its own
/// `Codable` form (byte fields as base64). The file is replaced atomically (a 0600 temporary file
/// in the same directory is renamed over it), so a reader sees the old or the new document, and
/// only the owner can read it. A missing file reads as empty; an unreadable or undecodable file
/// reads as empty too, with one log line, and is overwritten by the next `record`.
///
/// With no URL (a node that has no persistence root) the store keeps grants in memory only.
public actor HydrangeaReceivedGrantStore {
    /// File name under the node's persistence root.
    public static let fileName = "received-grants.json"
    static let formatVersion = 1

    private struct Document: Codable {
        var version: Int
        var grants: [String: GuestGrant]
    }

    private let url: URL?
    private let log: @Sendable (String) -> Void
    private var loaded = false
    private var grants: [String: GuestGrant] = [:]

    /// `url` nil keeps the store in memory. `log` receives one line when the file is corrupt or a
    /// write fails.
    public init(url: URL?, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.url = url
        self.log = log
    }

    /// The store for a node rooted at `persistenceRoot`; in memory when that is nil.
    public static func store(
        persistenceRoot: URL?, log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> HydrangeaReceivedGrantStore {
        HydrangeaReceivedGrantStore(
            url: persistenceRoot?.appendingPathComponent(fileName), log: log)
    }

    /// Every grant held, sorted by host device ID.
    public func all() -> [GuestGrant] {
        load()
        return grants.keys.sorted().compactMap { grants[$0] }
    }

    /// The grant `hostID` issued to this device, if any.
    public func grant(from hostID: String) -> GuestGrant? {
        load()
        return grants[hostID]
    }

    /// Keeps `grant` when nothing is held for `hostID`, or when it strictly supersedes what is
    /// held (same guest, higher revision). Returns whether the store changed.
    @discardableResult
    public func record(_ grant: GuestGrant, from hostID: String) -> Bool {
        load()
        if let held = grants[hostID], !grant.supersedes(held) { return false }
        grants[hostID] = grant
        persist()
        return true
    }

    /// Forgets the grant `hostID` issued, for a revocation or an unpaired host.
    @discardableResult
    public func remove(hostID: String) -> Bool {
        load()
        guard grants.removeValue(forKey: hostID) != nil else { return false }
        persist()
        return true
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let url else { return }
        let bytes: Data
        do { bytes = try Data(contentsOf: url) }
        catch {
            let nsError = error as NSError
            let missing = (nsError.domain == NSCocoaErrorDomain
                && (nsError.code == CocoaError.fileReadNoSuchFile.rawValue
                    || nsError.code == CocoaError.fileNoSuchFile.rawValue))
                || (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
            if !missing {
                log("received grants: unreadable (\(error.localizedDescription)); starting empty")
            }
            return
        }
        do {
            let document = try JSONDecoder().decode(Document.self, from: bytes)
            guard document.version == Self.formatVersion else {
                log("received grants: unsupported version \(document.version); starting empty")
                return
            }
            grants = document.grants
        } catch {
            log("received grants: corrupt file; starting empty")
        }
    }

    private func persist() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let bytes = try encoder.encode(Document(version: Self.formatVersion, grants: grants))
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let temporary = directory.appendingPathComponent(
                ".\(Self.fileName).\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(
                atPath: temporary.path, contents: bytes,
                attributes: [.posixPermissions: 0o600])
            else {
                log("received grants: could not write \(temporary.lastPathComponent)")
                return
            }
            guard rename(temporary.path, url.path) == 0 else {
                let reason = String(cString: strerror(errno))
                try? FileManager.default.removeItem(at: temporary)
                log("received grants: could not replace file (\(reason))")
                return
            }
        } catch {
            log("received grants: write failed (\(error.localizedDescription))")
        }
    }
}
