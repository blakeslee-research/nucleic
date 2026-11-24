import Foundation
import HydrangeaMesh
import HydrangeaProtocol

// The `org.hydrangea.shared.values` live view (Track S, S2,
// hydrangea/docs/HYDRANGEA_SHARED_STATE_S_PLAN.md §5). Each Mac serves its shared preferences
// records (its own, and the ones it relays of other Macs) to every Mac that opens the view, and
// consumes the same view it opens on a peer, so a pair of Macs exchange records both ways. The
// records are the schema-blind `SharedPreferencesRecord`, one per Mac keyed by device ID; what a
// key means, which are per device and which wait for a confirmation is the host's
// (`HydrangeaConvergenceHostDelegate`).
//
// A snapshot is one `replace` (count and digest) followed by `append` pages whose blob is a JSON
// array of records. The producer re-reads the host's records every `pollInterval` and starts a
// fresh snapshot behind a new `replace` when their digest changed, or when the mux asks for a
// resync. The view never completes: it stays open for the life of the connection.

/// A frame sink the producer writes to. A protocol so the view's tests can run it over a loopback
/// without a connection; `SyncLiveViewSink` conforms.
protocol HydrangeaSharedPreferencesFrameSink: AnyObject, Sendable {
    @discardableResult
    func emit(epoch: String, mode: LiveViewFrameMode, body: JSONValue, blob: Data?) -> UInt64?
    func waitForCredit() async
    var isOpen: Bool { get }
    var path: LiveViewPath { get }
}

extension SyncLiveViewSink: HydrangeaSharedPreferencesFrameSink {}

/// What the view runs on. The node builds it from its convergence delegate and paired devices;
/// tests build it from fakes.
struct HydrangeaSharedPreferencesEnvironment: Sendable {
    /// This Mac's published records.
    var records: @Sendable () async -> [SharedPreferencesRecord]
    /// Records a peer sent, as a page of its snapshot arrived. `deviceID` is the paired Mac the
    /// view is open on, which differs from the writer an entry names when that Mac relays it.
    var apply: @Sendable (_ records: [SharedPreferencesRecord], _ deviceID: String) async -> Void
    /// The paired kind of a device, or nil when it is not paired.
    var peerKind: @Sendable (_ deviceID: String) async -> PeerKind?
    var log: @Sendable (_ line: String) async -> Void = { _ in }
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var pollInterval: Duration = .seconds(2)
}

/// Serves this Mac's records to one opener.
final class HydrangeaSharedPreferencesProducer: SyncLiveViewProducer, @unchecked Sendable {
    private let sink: any HydrangeaSharedPreferencesFrameSink
    private let environment: HydrangeaSharedPreferencesEnvironment
    private let peerID: String
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var round = 0
    private var sentDigest: String?
    private var resyncs = 0

    private init(
        sink: any HydrangeaSharedPreferencesFrameSink, environment: HydrangeaSharedPreferencesEnvironment,
        peerID: String
    ) {
        self.sink = sink
        self.environment = environment
        self.peerID = peerID
    }

    /// `forbidden` unless the opener is a paired Mac (a phone paired at control scope never gets
    /// the view, and a cloud runner receives nothing for these preferences); `error` for params that
    /// do not decode; `unsupported` for another channel version.
    static func open(
        _ request: SyncLiveViewRequest, sink: any HydrangeaSharedPreferencesFrameSink,
        environment: HydrangeaSharedPreferencesEnvironment
    ) async throws -> HydrangeaSharedPreferencesProducer {
        guard await environment.peerKind(request.peer.deviceID) == .mac else {
            throw LiveViewTerminated(reason: .forbidden)
        }
        if request.params != .null {
            let params: SharedPreferencesParams
            do {
                params = try request.params.decoded(as: SharedPreferencesParams.self)
            } catch {
                throw LiveViewTerminated(reason: .error)
            }
            guard params.channelVersion == SharedPreferencesChannel.currentVersion else {
                throw LiveViewTerminated(reason: .unsupported)
            }
        }
        let producer = HydrangeaSharedPreferencesProducer(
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
            let digest = SharedPreferencesCodec.digest(records)
            let (stale, generation) = lock.withLock { (sentDigest != digest, resyncs) }
            if stale {
                if await send(records, digest: digest) {
                    // A resync asked for during the send owes another snapshot.
                    lock.withLock { if resyncs == generation { sentDigest = digest } }
                    await environment.log(
                        "shared-state: shared-values sent peer=\(peerID) records=\(records.count)")
                }
            }
            do { try await environment.sleep(environment.pollInterval) } catch { return }
        }
    }

    /// One snapshot. False when a frame was not queued (the view is gone, or the mux is
    /// discarding appends until the next `replace`); the next pass starts it over.
    private func send(_ records: [SharedPreferencesRecord], digest: String) async -> Bool {
        let epoch = lock.withLock { () -> String in
            round += 1
            return "r\(round)"
        }
        let header = SharedPreferencesHeader(count: records.count, digest: digest)
        guard let body = try? JSONValue(parsing: ProtocolJSON.encode(header)),
            sink.emit(epoch: epoch, mode: .replace, body: body, blob: nil) != nil
        else { return false }
        let pages = SharedPreferencesCodec.pages(
            records,
            maxBytes: SharedPreferencesChannel.pageBytes(relayed: sink.path.pathClass == .relayed))
        for page in pages {
            await sink.waitForCredit()
            guard !Task.isCancelled, sink.isOpen,
                let body = try? JSONValue(
                    parsing: ProtocolJSON.encode(SharedPreferencesPage(offset: page.offset))),
                sink.emit(epoch: epoch, mode: .append, body: body, blob: page.blob) != nil
            else { return false }
        }
        return true
    }
}

/// Reads a peer's snapshots and hands their records to the host.
enum HydrangeaSharedPreferencesConsumer {
    /// Consume `frames` until they end. Each page is applied as it arrives; a page out of order,
    /// a count the header does not bear out, or an append before any header is dropped and
    /// logged, so a cut or hostile stream applies only whole, in-order pages (each page is
    /// idempotent: the host folds it per field). Pages are counted by their raw length, so a
    /// record this build cannot read does not strand the rest of the snapshot. The record bound
    /// (`maxRecords`) applies page by page: a longer snapshot is applied up to it, and the rest
    /// dropped. `deviceID`, the peer the view is open on, reaches the host with every page.
    static func consume<Frames: AsyncSequence>(
        _ frames: Frames, from deviceID: String, environment: HydrangeaSharedPreferencesEnvironment
    ) async where Frames.Element == LiveViewFrame {
        var header: SharedPreferencesHeader?
        // Where the next page starts: the raw length of the pages so far.
        var offset = 0
        var received: [SharedPreferencesRecord] = []
        // Whether this snapshot lost anything on the way in, which makes a digest mismatch
        // expected rather than news.
        var lossy = false
        var loggedTrim = false
        var loggedTruncation = false
        do {
            for try await frame in frames {
                switch frame.mode {
                case .replace:
                    header = try? frame.body.decoded(as: SharedPreferencesHeader.self)
                    offset = 0
                    received = []
                    lossy = false
                case .append:
                    guard let header else {
                        await environment.log(
                            "shared-state: shared-values page dropped peer=\(deviceID)")
                        continue
                    }
                    // Past the bound the snapshot's remaining pages are not even read.
                    if received.count >= SharedPreferencesChannel.maxRecords {
                        if !loggedTruncation {
                            loggedTruncation = true
                            await environment.log(
                                "shared-state: shared-values truncated peer=\(deviceID) "
                                    + "count=\(header.count) "
                                    + "bound=\(SharedPreferencesChannel.maxRecords)")
                        }
                        continue
                    }
                    guard let page = try? frame.body.decoded(as: SharedPreferencesPage.self),
                        page.offset == offset, let blob = frame.blob,
                        let decoded = SharedPreferencesCodec.decodePage(blob),
                        offset + decoded.count <= header.count
                    else {
                        await environment.log(
                            "shared-state: shared-values page dropped peer=\(deviceID)")
                        continue
                    }
                    offset += decoded.count
                    if decoded.unreadable > 0 || decoded.dropped > 0 {
                        lossy = true
                        if !loggedTrim {
                            loggedTrim = true
                            await environment.log(
                                "shared-state: shared-values page trimmed peer=\(deviceID) "
                                    + "unreadable=\(decoded.unreadable) dropped=\(decoded.dropped)")
                        }
                    }
                    let room = SharedPreferencesChannel.maxRecords - received.count
                    let records = Array(decoded.records.prefix(room))
                    if records.count < decoded.records.count {
                        lossy = true
                        if !loggedTruncation {
                            loggedTruncation = true
                            await environment.log(
                                "shared-state: shared-values truncated peer=\(deviceID) "
                                    + "count=\(header.count) "
                                    + "bound=\(SharedPreferencesChannel.maxRecords)")
                        }
                    }
                    if !records.isEmpty {
                        received.append(contentsOf: records)
                        await environment.apply(records, deviceID)
                    }
                    if offset == header.count, !lossy,
                        SharedPreferencesCodec.digest(received) != header.digest
                    {
                        await environment.log(
                            "shared-state: shared-values digest-mismatch peer=\(deviceID)")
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
    func sharedPreferencesEnvironment() -> HydrangeaSharedPreferencesEnvironment? {
        guard let delegate = delegates.convergence else { return nil }
        let log = diagnosticsLog
        let clock = serverDependencies.clock
        return HydrangeaSharedPreferencesEnvironment(
            records: { await delegate.sharedPreferencesRecords() },
            apply: { records, deviceID in
                await delegate.applySharedPreferences(records, from: deviceID)
            },
            // Tenancy plan §7.1.2 table D: a guest pin answers nil whatever kind it declares, so
            // the producer's `.mac` check fails closed for a guest on its own (T3 serves guests
            // no S2 values; the guest-safe keys wait for T4).
            peerKind: { [weak self] deviceID in
                guard let pin = await self?.pairedDevices().first(where: {
                    $0.deviceID == deviceID
                }), !pin.isGuest else { return nil }
                return pin.kind
            },
            log: { line in log.append(subsystem: .server, message: line, at: clock.now()) },
            sleep: { try await clock.sleep($0) })
    }

    /// Serve `org.hydrangea.shared.values` (the SDK routing calls this).
    func openSharedPreferencesView(
        _ request: SyncLiveViewRequest, sink: SyncLiveViewSink
    ) async throws -> any SyncLiveViewProducer {
        guard let environment = sharedPreferencesEnvironment() else {
            throw LiveViewTerminated(reason: .unsupported)
        }
        return try await HydrangeaSharedPreferencesProducer.open(
            request, sink: sink, environment: environment)
    }

    /// Open `org.hydrangea.shared.values` on a paired Mac and fold what it sends into the host,
    /// until the view ends. False when it could not be opened (no client, the peer is not a Mac, its
    /// Welcome did not advertise `canShareState`, or it refused). A caller reopens it when the peer
    /// reconnects.
    @discardableResult
    public func syncSharedPreferences(with deviceID: String) async -> Bool {
        guard let environment = sharedPreferencesEnvironment(), let client = committedClient,
            await environment.peerKind(deviceID) == .mac,
            // A peer that did not advertise the bit answers `unsupported`; asking would only be
            // retried every 30 s. A Welcome not held yet reads the same as a peer without it.
            await client.runtime.peerSharesState(deviceID) == true,
            let params = try? JSONValue(parsing: ProtocolJSON.encode(SharedPreferencesParams()))
        else { return false }
        guard
            let view = try? await openLiveView(
                namespace: SharedPreferencesChannel.namespace, sessionID: nil, params: params,
                resume: nil, paused: false, on: deviceID, generationID: client.generationID)
        else { return false }
        await HydrangeaSharedPreferencesConsumer.consume(
            view.frames, from: deviceID, environment: environment)
        await view.close()
        return true
    }
}
