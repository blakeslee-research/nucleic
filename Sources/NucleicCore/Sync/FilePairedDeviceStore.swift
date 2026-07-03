import Foundation
import NucleicProtocol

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
    private var devices: [String: PairedDevice]

    public init(url: URL) {
        self.url = url
        self.devices = Self.load(from: url)
    }

    public func device(_ id: String) async -> PairedDevice? { devices[id] }
    public func all() async -> [PairedDevice] { Array(devices.values) }

    public func upsert(_ device: PairedDevice) async {
        devices[device.deviceID] = device
        persist()
    }

    public func remove(_ id: String) async {
        devices[id] = nil
        persist()
    }

    // MARK: - Disk

    private static func load(from url: URL) -> [String: PairedDevice] {
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([PairedDevice].self, from: data)
        else { return [:] }
        return Dictionary(list.map { ($0.deviceID, $0) }, uniquingKeysWith: { _, b in b })
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Array(devices.values))
            try data.write(to: url, options: .atomic)
        } catch {
            // Best-effort: a write failure (disk full, permissions) leaves the in-memory set
            // authoritative for this run; the pin just won't survive the next restart.
        }
    }
}
