import Foundation
import HydrangeaMesh
import HydrangeaProtocol

// The `org.hydrangea.project.settings` live view (Track S, S3,
// hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §6). Each Mac serves its shared project settings
// records to every Mac that opens the view, and consumes the same view it opens on a peer, so a
// pair of Macs exchange records both ways. The records are the schema-blind
// `SharedProjectSettingsRecord`; what a field means, which are executable and which project they
// reach is the host's (`HydrangeaConvergenceHostDelegate`).
//
// A snapshot is one `replace` (count and digest) followed by `append` pages whose blob is a JSON
// array of records. The producer re-reads the host's records every `pollInterval` and starts a
// fresh snapshot behind a new `replace` when their digest changed, or when the mux asks for a
// resync. The view never completes: it stays open for the life of the connection.

/// A frame sink the producer writes to. A protocol so the view's tests can run it over a loopback
/// without a connection; `SyncLiveViewSink` conforms.
protocol HydrangeaProjectSettingsFrameSink: AnyObject, Sendable {
    @discardableResult
    func emit(epoch: String, mode: LiveViewFrameMode, body: JSONValue, blob: Data?) -> UInt64?
    func waitForCredit() async
    var isOpen: Bool { get }
    var path: LiveViewPath { get }
}

extension SyncLiveViewSink: HydrangeaProjectSettingsFrameSink {}

/// What the view runs on. The node builds it from its convergence delegate and paired devices;
/// tests build it from fakes.
struct HydrangeaProjectSettingsEnvironment: Sendable {
    /// This Mac's published records.
    var records: @Sendable () async -> [SharedProjectSettingsRecord]
    /// Records a peer sent, as a page of its snapshot arrived. `deviceID` is the paired Mac the
    /// view is open on, which differs from the writer an entry names when that Mac relays it.
    var apply: @Sendable (_ records: [SharedProjectSettingsRecord], _ deviceID: String) async -> Void
    /// The paired kind of a device, or nil when it is not paired.
    var peerKind: @Sendable (_ deviceID: String) async -> PeerKind?
    var log: @Sendable (_ line: String) async -> Void = { _ in }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var pollInterval: Duration = .seconds(2)
    /// Whether the peer's last Welcome advertised `canShareState`; nil when none is held (which
    /// reads the same as a peer without the bit). The node supplies the real check; the default
    /// admits everyone so a fixture that does not care need not say.
    var peerSharesState: @Sendable (_ deviceID: String) async -> Bool? = { _ in true }
    /// Peers already named in a skip notice, so each is logged once until it advertises the bit.
    let skipNotices = HydrangeaProjectSettingsSkipNotices()

    /// The `canShareState` gate, applied to both directions: a peer that does not advertise the
    /// bit is neither served this view nor has its records applied. Logs once per peer.
    func admitsPeer(_ deviceID: String) async -> Bool {
        if await peerSharesState(deviceID) == true {
            skipNotices.forget(deviceID)
            return true
        }
        if skipNotices.firstSkip(deviceID) {
            await log(
                "project settings: peer \(deviceID.prefix(8)) does not advertise canShareState; "
                    + "not syncing")
        }
        return false
    }
}

final class HydrangeaProjectSettingsSkipNotices: @unchecked Sendable {
    private let lock = NSLock()
    private var named: Set<String> = []
    func firstSkip(_ deviceID: String) -> Bool { lock.withLock { named.insert(deviceID).inserted } }
    func forget(_ deviceID: String) { lock.withLock { _ = named.remove(deviceID) } }
}

/// Serves this Mac's records to one opener.
final class HydrangeaProjectSettingsProducer: SyncLiveViewProducer, @unchecked Sendable {
    private let sink: any HydrangeaProjectSettingsFrameSink
    private let environment: HydrangeaProjectSettingsEnvironment
    private let peerID: String
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var round = 0
    private var sentDigest: String?
    private var resyncs = 0

    private init(
        sink: any HydrangeaProjectSettingsFrameSink, environment: HydrangeaProjectSettingsEnvironment,
        peerID: String
    ) {
        self.sink = sink
        self.environment = environment
        self.peerID = peerID
    }

    /// `forbidden` unless the opener is a paired Mac (a phone paired at control scope never gets
    /// the view, and a cloud runner receives nothing for these settings); `error` for params that
    /// do not decode; `unsupported` for another channel version.
    static func open(
        _ request: SyncLiveViewRequest, sink: any HydrangeaProjectSettingsFrameSink,
        environment: HydrangeaProjectSettingsEnvironment
    ) async throws -> HydrangeaProjectSettingsProducer {
        guard await environment.peerKind(request.peer.deviceID) == .mac else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        // A peer without `canShareState` is sent nothing (a 1031 peer reads `unsupported` and
        // retries on its own schedule).
        guard await environment.admitsPeer(request.peer.deviceID) else {
            throw LiveViewTerminated(reason: .unsupported)
        }
        if request.params != .null {
            let params: SharedProjectSettingsParams
            do {
                params = try request.params.decoded(as: SharedProjectSettingsParams.self)
            } catch {
                throw LiveViewTerminated(reason: .error)
            }
            guard params.channelVersion == SharedProjectSettingsChannel.currentVersion else {
                throw LiveViewTerminated(reason: .unsupported)
            }
        }
        let producer = HydrangeaProjectSettingsProducer(
            sink: sink, environment: environment, peerID: request.peer.deviceID)
        producer.start()
        return producer
    }

    func resync() async {
        lock.withLock {
            sentDigest = nil
            resyncs += 1
        }
    }

    func cancel() async {
        lock.withLock {
            task?.cancel()
            task = nil
        }
    }

    private func start() {
        lock.withLock {
            task = Task { [weak self] in await self?.run() }
        }
    }

    private func run() async {
        while !Task.isCancelled, sink.isOpen {
            let records = await environment.records()
            let digest = SharedProjectSettingsCodec.digest(records)
            let (stale, generation) = lock.withLock { (sentDigest != digest, resyncs) }
            if stale {
                if await send(records, digest: digest) {
                    // A resync asked for during the send owes another snapshot.
                    lock.withLock { if resyncs == generation { sentDigest = digest } }
                    await environment.log(
                        "shared-state: project-settings sent peer=\(peerID) records=\(records.count)")
                }
            }
            do { try await environment.sleep(environment.pollInterval) } catch { return }
        }
    }

    /// One snapshot. False when a frame was not queued (the view is gone, or the mux is
    /// discarding appends until the next `replace`); the next pass starts it over.
    private func send(_ records: [SharedProjectSettingsRecord], digest: String) async -> Bool {
        let epoch = lock.withLock { () -> String in
            round += 1
            return "r\(round)"
        }
        let header = SharedProjectSettingsHeader(count: records.count, digest: digest)
        guard let body = try? JSONValue(parsing: ProtocolJSON.encode(header)),
            sink.emit(epoch: epoch, mode: .replace, body: body, blob: nil) != nil
        else { return false }
        let pages = SharedProjectSettingsCodec.pages(
            records,
            maxBytes: SharedProjectSettingsChannel.pageBytes(relayed: sink.path.pathClass == .relayed))
        for page in pages {
            await sink.waitForCredit()
            guard !Task.isCancelled, sink.isOpen,
                let body = try? JSONValue(
                    parsing: ProtocolJSON.encode(SharedProjectSettingsPage(offset: page.offset))),
                sink.emit(epoch: epoch, mode: .append, body: body, blob: page.blob) != nil
            else { return false }
        }
        return true
    }
}

/// Reads a peer's snapshots and hands their records to the host.
enum HydrangeaProjectSettingsConsumer {
    /// Consume `frames` until they end. Each page is applied as it arrives; a page out of order,
    /// a count the header does not bear out, or an append before any header is dropped and
    /// logged, so a cut or hostile stream applies only whole, in-order pages (each page is
    /// idempotent: the host folds it per field). Pages are counted by their raw length, so a
    /// record this build cannot read does not strand the rest of the snapshot. The record bound
    /// (`maxRecords`) applies page by page: a longer snapshot is applied up to it, and the rest
    /// dropped. `deviceID`, the peer the view is open on, reaches the host with every page.
    static func consume<Frames: AsyncSequence>(
        _ frames: Frames, from deviceID: String, environment: HydrangeaProjectSettingsEnvironment
    ) async where Frames.Element == LiveViewFrame {
        // Records from a peer that does not advertise `canShareState` are never applied.
        guard await environment.admitsPeer(deviceID) else { return }
        var header: SharedProjectSettingsHeader?
        // Where the next page starts: the raw length of the pages so far.
        var offset = 0
        var received: [SharedProjectSettingsRecord] = []
        // Whether this snapshot lost anything on the way in, which makes a digest mismatch
        // expected rather than news.
        var lossy = false
        var loggedTrim = false
        var loggedTruncation = false
        do {
            for try await frame in frames {
                switch frame.mode {
                case .replace:
                    header = try? frame.body.decoded(as: SharedProjectSettingsHeader.self)
                    offset = 0
                    received = []
                    lossy = false
                case .append:
                    guard let header else {
                        await environment.log(
                            "shared-state: project-settings page dropped peer=\(deviceID)")
                        continue
                    }
                    // Past the bound the snapshot's remaining pages are not even read.
                    if received.count >= SharedProjectSettingsChannel.maxRecords {
                        if !loggedTruncation {
                            loggedTruncation = true
                            await environment.log(
                                "shared-state: project-settings truncated peer=\(deviceID) "
                                    + "count=\(header.count) "
                                    + "bound=\(SharedProjectSettingsChannel.maxRecords)")
                        }
                        continue
                    }
                    guard let page = try? frame.body.decoded(as: SharedProjectSettingsPage.self),
                        page.offset == offset, let blob = frame.blob,
                        let decoded = SharedProjectSettingsCodec.decodePage(blob),
                        offset + decoded.count <= header.count
                    else {
                        await environment.log(
                            "shared-state: project-settings page dropped peer=\(deviceID)")
                        continue
                    }
                    offset += decoded.count
                    if decoded.unreadable > 0 || decoded.dropped > 0 {
                        lossy = true
                        if !loggedTrim {
                            loggedTrim = true
                            await environment.log(
                                "shared-state: project-settings page trimmed peer=\(deviceID) "
                                    + "unreadable=\(decoded.unreadable) dropped=\(decoded.dropped)")
                        }
                    }
                    let room = SharedProjectSettingsChannel.maxRecords - received.count
                    let records = Array(decoded.records.prefix(room))
                    if records.count < decoded.records.count {
                        lossy = true
                        if !loggedTruncation {
                            loggedTruncation = true
                            await environment.log(
                                "shared-state: project-settings truncated peer=\(deviceID) "
                                    + "count=\(header.count) "
                                    + "bound=\(SharedProjectSettingsChannel.maxRecords)")
                        }
                    }
                    if !records.isEmpty {
                        received.append(contentsOf: records)
                        await environment.apply(records, deviceID)
                    }
                    if offset == header.count, !lossy,
                        SharedProjectSettingsCodec.digest(received) != header.digest
                    {
                        await environment.log(
                            "shared-state: project-settings digest-mismatch peer=\(deviceID)")
                    }
                case .event:
                    continue
                }
            }
        } catch {
            return
        }
    }
}

// MARK: - Node

extension HydrangeaNode {
    /// The environment the view runs on, or nil when the host supplies no convergence delegate
    /// (`hydrangead`, the iOS host): such a node neither serves nor consumes the view.
    func projectSettingsEnvironment() -> HydrangeaProjectSettingsEnvironment? {
        guard let delegate = delegates.convergence else { return nil }
        let log = diagnosticsLog
        let clock = serverDependencies.clock
        return HydrangeaProjectSettingsEnvironment(
            records: { await delegate.sharedProjectSettingsRecords() },
            apply: { records, deviceID in
                await delegate.applySharedProjectSettings(records, from: deviceID)
            },
            // Tenancy plan §7.1.2 table D: a guest pin answers nil whatever kind it declares, so
            // the producer's `.mac` check fails closed for a guest on its own (T3 serves guests
            // no S3 records; the read-only records wait for T4).
            peerKind: { [weak self] deviceID in
                guard let pin = await self?.pairedDevices().first(where: {
                    $0.deviceID == deviceID
                }), !pin.isGuest else { return nil }
                return pin.kind
            },
            log: { line in log.append(subsystem: .server, message: line, at: clock.now()) },
            sleep: { try await clock.sleep($0) },
            peerSharesState: { [weak self] deviceID in
                await self?.committedClient?.runtime.peerSharesState(deviceID)
            })
    }

    /// Serve `org.hydrangea.project.settings` (the SDK routing calls this).
    func openProjectSettingsView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        guard let environment = projectSettingsEnvironment() else {
            throw LiveViewTerminated(reason: .unsupported)
        }
        return try await HydrangeaProjectSettingsProducer.open(
            request, sink: sink, environment: environment)
    }

    /// Open `org.hydrangea.project.settings` on a paired Mac and fold what it sends into the host,
    /// until the view ends. False when it could not be opened (no client, the peer is not a Mac, its
    /// Welcome did not advertise `canShareState`, or it refused). A caller reopens it when the peer
    /// reconnects.
    @discardableResult
    public func syncProjectSettings(with deviceID: String) async -> Bool {
        guard let environment = projectSettingsEnvironment(), let client = committedClient,
            await environment.peerKind(deviceID) == .mac,
            // A peer that did not advertise the bit is not asked (and its records never applied);
            // a Welcome not held yet reads the same as a peer without it. Retried every 30 s.
            await environment.admitsPeer(deviceID),
            let params = try? JSONValue(parsing: ProtocolJSON.encode(SharedProjectSettingsParams()))
        else { return false }
        guard
            let view = try? await openLiveView(
                namespace: SharedProjectSettingsChannel.namespace, sessionID: nil, params: params,
                resume: nil, paused: false, on: deviceID, generationID: client.generationID)
        else { return false }
        await HydrangeaProjectSettingsConsumer.consume(
            view.frames, from: deviceID, environment: environment)
        await view.close()
        return true
    }
}
