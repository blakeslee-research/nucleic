import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaCore

// os.Logger on Darwin; HydrangeaCore's stderr stand-in elsewhere.
#if canImport(os)
import os
#endif

/// Settled-checkpoint evidence for the next incident: every mid-turn checkpoint, every backfill
/// and every disabled appender is logged with its size and duration (`log stream --predicate
/// 'subsystem == "com.nucleic" && category == "transcript-settled"'`).
private let settledLog = Logger(subsystem: "com.nucleic", category: "transcript-settled")

/// A rebuildable, payload-light companion to a canonical transcript.
///
/// The canonical JSONL remains the source of truth. This sidecar contains only bounded display
/// metadata plus byte ranges back into that file, so a collapsed transcript tail can be assembled
/// without decoding multi-megabyte tool results or hidden native events. A missing, stale, or
/// corrupt index is never a transcript error: callers fall back to ``TranscriptReader`` and may
/// rebuild this derived file at background QoS.
public enum TranscriptRenderIndex {
  public static let currentSchemaVersion = 1
  public static let currentSettledHistorySchemaVersion = 1
  public static let maximumDisplayLabelBytes = 160
  public static let maximumDisplayDetailBytes = 512
  public static let maximumPlainTextExcerptBytes = 2_048

  /// `transcript.jsonl` -> `transcript.render-index.jsonl`.
  public static func url(for transcriptURL: URL) -> URL {
    transcriptURL.deletingPathExtension().appendingPathExtension("render-index.jsonl")
  }

  /// `transcript.jsonl` -> `transcript.render-settled.jsonl`.
  ///
  /// This second derived stream contains one compact record per completed turn. Keeping it
  /// separate from the per-event render index is important for delta-heavy histories: finding a
  /// checkpoint must be proportional to completed turns/display rows, not to the hundreds of
  /// thousands of obsolete delta records the checkpoint exists to skip.
  public static func settledHistoryURL(for transcriptURL: URL) -> URL {
    transcriptURL.deletingPathExtension().appendingPathExtension("render-settled.jsonl")
  }

  /// Turns the switch off for the current task only. A test that needs the disabled path uses this
  /// instead of flipping `NUCLEIC_TRANSCRIPT_SETTLED_SNAPSHOTS`: the environment is process-wide,
  /// so a test running in parallel that writes a transcript inside that window gets no settled
  /// sidecar (`missing`). A task-local value cannot leak into another test.
  @TaskLocal static var settledHistoryDisabledForTesting = false

  /// Emergency rollout switch. The canonical transcript and ordinary render index remain fully
  /// usable when this is disabled; only settled-prefix seeding is bypassed.
  public static var settledHistoryEnabled: Bool {
    if settledHistoryDisabledForTesting { return false }
    let environment = ProcessInfo.processInfo.environment
    if let value = environment["NUCLEIC_TRANSCRIPT_SETTLED_SNAPSHOTS"]?.lowercased(),
      ["0", "false", "no", "off"].contains(value)
    {
      return false
    }
    return !ProcessInfo.processInfo.arguments.contains("--disable-transcript-settled-snapshots")
  }

  /// Why a settled-prefix seed was or was not supplied to a projection. A chat that logs
  /// `settled_events=0` used to be indistinguishable between "no sidecar", "sidecar rejected",
  /// "feature flag off" and "advanced detail suppressed it"; each now has its own case.
  public enum SettledSeedOutcome: Sendable, Equatable, CustomStringConvertible {
    /// A validated seed was installed. `partial` is nil when the whole sidecar validated exactly;
    /// otherwise it names why only its intact covered prefix was used (the canonical file grew
    /// past the index snapshot, or later settled chunks were newer than the snapshot, ahead of
    /// the in-memory history, still being written, or discontinuous) — the running-chat rule of
    /// ``TranscriptRenderIndex/Reader/readSettledHistory(coveredBy:)``.
    case used(settledEvents: Int, partial: String? = nil)
    /// No sidecar, no settled stream, or no checkpoint to seed from. An ordinary cache miss.
    case missing
    /// The sidecar exists but failed its own validation (corrupt, unsupported schema, or stale
    /// against the canonical file — a shorter file, a revert epoch, a broken seam).
    case invalid(reason: String)
    /// Advanced detail needs the exact canonical stream, so the view withholds the seed.
    case debugSuppressed
    /// The emergency rollout switch is off.
    case flagDisabled
    /// The sidecar is valid but cannot seed *this* in-memory history (it is ahead of it, or its
    /// watermark event is not in it).
    case rejected(reason: String)

    public var description: String {
      switch self {
      case .used(let settledEvents, nil): "used(settledEvents: \(settledEvents))"
      case .used(let settledEvents, let partial?):
        "used(settledEvents: \(settledEvents), partial: \(partial))"
      case .missing: "missing"
      case .invalid(let reason): "invalid(\(reason))"
      case .debugSuppressed: "debugSuppressed"
      case .flagDisabled: "flagDisabled"
      case .rejected(let reason): "rejected(\(reason))"
      }
    }
  }

  /// The two reasons a valid sidecar is refused for a given in-memory history. Named once so the
  /// throwing site and the outcome classifier cannot drift apart.
  static let seedAheadOfMemoryReason = "render index is ahead of the in-memory history"
  static let seedWatermarkMissingReason = "settled watermark is missing from the in-memory history"
  static let seedWatermarkMismatchReason =
    "settled watermark record does not match the in-memory history"

  /// Why a running chat's seed covers less than its sidecar offers (`used(partial:)`). The
  /// covered prefix is still proven intact; these only name what was left for the projector.
  static let partialCanonicalGrewReason = "canonical file grew past the render-index snapshot"
  static let partialChunkInFlightReason = "a settled chunk is still being written"
  static let partialChunkAheadOfIndexReason =
    "a later settled chunk is newer than the render-index snapshot"
  static let partialChunkAheadOfMemoryReason =
    "a later settled chunk is ahead of the in-memory history"
  static let partialChunkDiscontinuousReason =
    "a later settled chunk does not continue the watermark"

  /// A running chat's seed load: the history (nil unless `outcome` is `.used`) and why.
  public struct SettledSeedLoad: Sendable {
    public let history: SettledHistory?
    public let outcome: SettledSeedOutcome
  }

  private static let performanceLog = Logger(
    subsystem: "com.nucleic", category: "transcript-performance")

  /// One `.notice` line per chat and outcome on the transcript-performance logger (`log stream
  /// --predicate 'subsystem == "com.nucleic" && category == "transcript-performance"'`), naming
  /// the outcome. A refresh that lands on the same outcome as the last one logged for that chat
  /// (a sidecar nobody can repair while its controller is live is re-read on every refresh) says
  /// nothing more; a changed outcome logs again. Returns whether a line was written.
  @discardableResult
  public static func logSeedOutcome(
    _ outcome: SettledSeedOutcome, session: String, source: String
  ) -> Bool {
    let description = outcome.description
    guard seedBookkeeping.noteLogged(description, forSession: session) else { return false }
    performanceLog.notice(
      "settled_seed session=\(session, privacy: .public) source=\(source, privacy: .public) outcome=\(description, privacy: .public)")
    return true
  }

  /// Process-lifetime memory behind the seed's rate limiting: the last outcome logged per chat,
  /// and the sidecars a seed load already found unusable, so a refresh neither re-reads nor
  /// re-logs them.
  private final class SeedBookkeeping: @unchecked Sendable {
    /// A bad sidecar as it was found: the settled file's identity, size and modification time and
    /// the render index's identity. A rebuild (new inode), an in-place rewrite (size or mtime) or
    /// a deleted file (no fingerprint) all miss, so the next load re-reads — nothing needs to
    /// remember to clear this.
    struct Known {
      let settled: [String]
      let index: String
      let outcome: SettledSeedOutcome
    }
    private let lock = NSLock()
    private var lastLogged: [String: String] = [:]
    private var known: [String: Known] = [:]

    func noteLogged(_ description: String, forSession session: String) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if lastLogged[session] == description { return false }
      lastLogged[session] = description
      return true
    }

    func knownBad(_ key: String) -> Known? {
      lock.lock()
      defer { lock.unlock() }
      return known[key]
    }

    func remember(_ entry: Known?, for key: String) {
      lock.lock()
      defer { lock.unlock() }
      known[key] = entry
    }
  }

  private static let seedBookkeeping = SeedBookkeeping()

  /// Single-flight for sidecar rebuilds, per transcript path and sidecar kind.
  ///
  /// A rebuild atomically swaps the file it writes. Two rebuilds of one transcript that interleave
  /// (the launch backfill on two preparation lanes, then hydration's repair) swap it under each
  /// other, and the first one's appender hits `ReplacedError` and detaches mid-rebuild. So at most
  /// one rebuild per key runs at a time:
  ///
  /// - a caller whose `signature` (what it is rebuilding from) equals the one in flight awaits it
  ///   and shares its result, success or failure, without rebuilding again;
  /// - a caller with a different signature (a longer history, a revert) waits for the one in
  ///   flight to finish, then runs its own, so a stale rebuild is never taken for its own.
  ///
  /// Callers block their thread while they wait. Main never does (hydration awaits
  /// ``prepareSidecarsForAppenderOffMain(transcriptURL:events:session:)``), but the startup
  /// preparation lanes and `ensureController`'s decode are `Task.detached`, so a rebuild leader
  /// may run on a cooperative thread. That cannot deadlock: a leader runs its body and never
  /// awaits another flight, so every flight finishes without help from the threads parked on it.
  final class RebuildFlights: @unchecked Sendable {
    private final class Flight {
      let signature: String
      var finished = false
      var failure: Error?
      init(signature: String) { self.signature = signature }
    }

    private let condition = NSCondition()
    private var inFlight: [String: Flight] = [:]
    private var waiting: [String: Int] = [:]

    /// Runs `body` unless an identical request is in flight, in which case this awaits it.
    /// Returns whether this call ran `body`.
    @discardableResult
    func run(key: String, signature: String, _ body: () throws -> Void) throws -> Bool {
      condition.lock()
      while let flight = inFlight[key] {
        waiting[key, default: 0] += 1
        while !flight.finished { condition.wait() }
        waiting[key, default: 1] -= 1
        guard flight.signature == signature else { continue }
        // A rebuild its own task cancelled says nothing about this caller's: run it again.
        if flight.failure is CancellationError, !Task.isCancelled { continue }
        let failure = flight.failure
        condition.unlock()
        if let failure { throw failure }
        return false
      }
      let flight = Flight(signature: signature)
      inFlight[key] = flight
      condition.unlock()

      var failure: Error?
      do { try body() } catch { failure = error }

      condition.lock()
      flight.failure = failure
      flight.finished = true
      inFlight[key] = nil
      condition.broadcast()
      condition.unlock()
      if let failure { throw failure }
      return true
    }

    /// Blocks until no flight for `key` is running. For a reader that must not sample a file a
    /// rebuild is still writing: the settled file is swapped in before the rebuild appends to it.
    func waitIdle(key: String) {
      condition.lock()
      while let flight = inFlight[key] {
        while !flight.finished { condition.wait() }
      }
      condition.unlock()
    }

    /// Callers currently blocked on a flight for `key`.
    func waiterCount(forKey key: String) -> Int {
      condition.lock()
      defer { condition.unlock() }
      return waiting[key] ?? 0
    }
  }

  private static func fileFingerprint(_ url: URL) -> [String]? {
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
      return nil
    }
    let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
    let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
    return ["\(inode)", "\(size)", "\(modified)"]
  }

  /// The outcome a previous seed load recorded for this transcript's sidecars, if neither file
  /// has changed since.
  fileprivate static func knownBadSeed(for transcriptURL: URL) -> SettledSeedOutcome? {
    guard let known = seedBookkeeping.knownBad(transcriptURL.path),
      let settled = fileFingerprint(settledHistoryURL(for: transcriptURL)),
      let index = fileFingerprint(url(for: transcriptURL)),
      known.settled == settled, known.index == index[0]
    else { return nil }
    return known.outcome
  }

  fileprivate static func rememberBadSeed(_ outcome: SettledSeedOutcome, for transcriptURL: URL) {
    guard case .invalid(let reason) = outcome, reason != seedCancelledReason,
      let settled = fileFingerprint(settledHistoryURL(for: transcriptURL)),
      let index = fileFingerprint(url(for: transcriptURL))
    else {
      seedBookkeeping.remember(nil, for: transcriptURL.path)
      return
    }
    seedBookkeeping.remember(
      SeedBookkeeping.Known(settled: settled, index: index[0], outcome: outcome),
      for: transcriptURL.path)
  }

  fileprivate static let seedCancelledReason = "cancelled"

  /// What hydrating a session did to its sidecars before any appender opened them.
  public struct SidecarPreparation: Sendable, Equatable {
    /// The seed load's outcome on the files as it found them.
    public let found: SettledSeedOutcome
    /// The outcome after the repair; equal to `found` when nothing was rebuilt.
    public let outcome: SettledSeedOutcome
    public let rebuilt: Bool
  }

  /// Whether a seed outcome names a sidecar that is damaged rather than merely behind: corrupt
  /// or stale against its own render index and canonical file. `missing` (nothing to repair),
  /// `rejected` (valid, but not for this in-memory history), a partial `used` (the covered
  /// prefix is intact; the rest is the live writer's), an unsupported schema (possibly a newer
  /// build's) and a cancelled read are all left alone.
  public static func isDamagedSeed(_ outcome: SettledSeedOutcome) -> Bool {
    guard case .invalid(let reason) = outcome else { return false }
    return reason.hasPrefix("corrupt:") || reason.hasPrefix("stale:")
  }

  /// The one moment a damaged settled sidecar is repaired for a session that is about to have a
  /// live controller: after its canonical history is read and **before** its writer opens the
  /// sidecar appenders.
  ///
  /// Why only here. An appender pins the settled file it opens and extends it; a rebuild is an
  /// atomic swap, so a rebuild under a live appender strands every later chunk (the appender then
  /// detaches and the sidecar stays whatever the swap left). With no appender open yet nothing can
  /// be stranded, and the appender that follows opens the rebuilt file. The appender's own reopen
  /// cannot do this job: its strict read of a damaged settled file just fails, leaves the file
  /// where it is and runs without a settled writer — so a damaged sidecar used to outlive every
  /// refresh until the chat went cold. After this call a running chat's refreshes only *read*
  /// (``Reader/loadSettledSeed(coveredBy:)``), and never rebuild.
  ///
  /// A damaged settled stream is rebuilt from the render index; when the index itself fails the
  /// strict validation the appender needs, the index is rebuilt too (which rebuilds the stream).
  /// A rebuild that fails leaves the unusable sidecar deleted, never in place. Synchronous: the
  /// caller is the writer's construction.
  @discardableResult
  public static func prepareSidecarsForAppender(
    transcriptURL: URL, events: [AgentEvent], session: String
  ) -> SidecarPreparation {
    // Memory attribution (footprint-peak line): the seed load decodes the settled sidecar.
    let seedTask = HydrangeaActiveTasks.shared.begin("settled-seed session=\(session.prefix(8))")
    defer { HydrangeaActiveTasks.shared.end(seedTask) }
    let reader = Reader(transcriptURL: transcriptURL)
    // A pool lane mid-rebuild has swapped the settled file in and is still appending to it, so a
    // load now could read a valid partial prefix, return without joining, and leave the appender
    // opening on a file the lane is still writing. Wait the flight out before sampling.
    rebuildFlights.waitIdle(key: "settled:\(transcriptURL.path)")
    let found = reader.loadSettledSeed(coveredBy: events).outcome
    guard isDamagedSeed(found) else {
      logSeedOutcome(found, session: session, source: "hydrate")
      return SidecarPreparation(found: found, outcome: found, rebuilt: false)
    }
    let started = ContinuousClock.now
    let indexValid =
      (try? reader.validate(expectedLastSequence: events.last?.seq ?? 0)) != nil
    var joined = false
    do {
      if indexValid {
        // Single-flight: when the launch backfill is already rebuilding this transcript, this
        // awaits it (`joined`) rather than swapping the file a second time, and then just reloads.
        joined = !(try rebuildSettledHistoryReportingFlight(
          transcriptURL: transcriptURL, events: events))
      } else {
        try rebuild(transcriptURL: transcriptURL, events: events)
      }
    } catch {
      if indexValid {
        try? invalidateSettledHistory(for: transcriptURL)
      } else {
        try? invalidate(for: transcriptURL)
      }
    }
    let outcome = reader.loadSettledSeed(coveredBy: events).outcome
    let elapsed = milliseconds(since: started)
    let foundDescription = found.description
    let nowDescription = outcome.description
    let indexRebuilt = !indexValid
    // `found` and `now` carry the validator's reason (its `corrupt:`/`stale:` text names the
    // offending event's seq and the chunk's range), so a repair that changes nothing says why.
    settledLog.notice(
      "settled_sidecar_repaired session=\(session, privacy: .public) found=\(foundDescription, privacy: .public) now=\(nowDescription, privacy: .public) index_rebuilt=\(indexRebuilt) joined=\(joined) elapsed_ms=\(elapsed)")
    if isDamagedSeed(outcome) {
      // The rebuild reproduced a sidecar its own validator rejects: the writer and the reader
      // disagree, which no further rebuild can fix.
      settledLog.error(
        "settled_sidecar_still_invalid session=\(session, privacy: .public) now=\(nowDescription, privacy: .public)")
    }
    logSeedOutcome(outcome, session: session, source: "hydrate")
    return SidecarPreparation(found: found, outcome: outcome, rebuilt: true)
  }

  /// ``prepareSidecarsForAppender(transcriptURL:events:session:)`` run on a background queue and
  /// awaited, so the main actor hydrating a session never holds main for the seed load, the
  /// rebuild or a wait on another thread's rebuild (the 50k-event chat held main ~0.76 s).
  /// Same sequencing contract: it returns before the caller opens the writer.
  @discardableResult
  public static func prepareSidecarsForAppenderOffMain(
    transcriptURL: URL, events: [AgentEvent], session: String
  ) async -> SidecarPreparation {
    await withCheckedContinuation { continuation in
      sidecarRepairQueue.async {
        continuation.resume(
          returning: prepareSidecarsForAppender(
            transcriptURL: transcriptURL, events: events, session: session))
      }
    }
  }

  /// Concurrent so repairs of different sessions overlap; each blocks on its own flight, never on
  /// the cooperative pool.
  private static let sidecarRepairQueue = DispatchQueue(
    label: "com.nucleic.settled-sidecar-repair", qos: .userInitiated, attributes: .concurrent)

  public struct Header: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let transcriptID: SessionID
    public let backend: BackendID
    public let revertEpoch: UInt64
    /// Offset of the first canonical event (the complete line-0 byte length, including LF).
    public let canonicalHeaderByteLength: UInt64

    public init(
      schemaVersion: Int = TranscriptRenderIndex.currentSchemaVersion,
      transcriptID: SessionID,
      backend: BackendID,
      revertEpoch: UInt64,
      canonicalHeaderByteLength: UInt64
    ) {
      self.schemaVersion = schemaVersion
      self.transcriptID = transcriptID
      self.backend = backend
      self.revertEpoch = revertEpoch
      self.canonicalHeaderByteLength = canonicalHeaderByteLength
    }
  }

  public enum PayloadKind: String, Sendable, Codable, Equatable {
    case none, null, bool, number, string, array, object
  }

  /// O(1)-to-derive shape information for the event's potentially large display payload.
  public struct PayloadShape: Sendable, Codable, Equatable {
    public let kind: PayloadKind
    /// Array element or object-key count. Nil for scalars and events without a display payload.
    public let topLevelCount: Int?
    /// Complete canonical event-line bytes, including its trailing LF when present.
    public let encodedEventBytes: Int

    public init(kind: PayloadKind, topLevelCount: Int?, encodedEventBytes: Int) {
      self.kind = kind
      self.topLevelCount = topLevelCount
      self.encodedEventBytes = encodedEventBytes
    }
  }

  /// Flags needed to project lifecycle state without hydrating the event body.
  public struct LifecycleFlags: Sendable, Codable, Equatable {
    public let isPartial: Bool
    public let isFinished: Bool
    public let resultPresent: Bool
    public let isError: Bool
    public let hiddenByDefault: Bool

    public init(
      isPartial: Bool = false,
      isFinished: Bool = false,
      resultPresent: Bool = false,
      isError: Bool = false,
      hiddenByDefault: Bool = false
    ) {
      self.isPartial = isPartial
      self.isFinished = isFinished
      self.resultPresent = resultPresent
      self.isError = isError
      self.hiddenByDefault = hiddenByDefault
    }
  }

  public enum CheckpointKind: String, Sendable, Codable, Equatable {
    case settledMessage
    case settledTurn
  }

  public struct Checkpoint: Sendable, Codable, Equatable {
    public let kind: CheckpointKind
    public let messageID: String?

    public init(kind: CheckpointKind, messageID: String? = nil) {
      self.kind = kind
      self.messageID = messageID
    }
  }

  public struct Record: Sendable, Codable, Equatable {
    public let sequence: UInt64
    public let timestamp: Date
    /// ``AgentEvent.Kind/tag``. Kept as a string so a newer writer does not make an older
    /// sidecar decoder fail before the schema/version gate can choose a safe fallback.
    public let kind: String
    public let messageID: String?
    public let toolCallID: String?
    public let parentToolCallID: String?
    public let lifecycle: LifecycleFlags

    /// Exact address of the complete event line in canonical JSONL.
    public let canonicalByteOffset: UInt64
    public let canonicalByteLength: Int

    public let toolName: String?
    public let displayLabel: String?
    public let displayDetail: String?
    public let plainTextExcerpt: String?
    public let payloadShape: PayloadShape
    /// Cheap SwiftUI/presentation invalidation token. Sequences are unique within the header's
    /// revert epoch; a revert replaces the whole index and therefore creates a new namespace.
    public let presentationRevision: UInt64
    public let checkpoint: Checkpoint?
    /// A note's activity-line link (``NoteActivity``), so a preview or settled-history skeleton
    /// still settles a started line to past tense. Optional and absent in older sidecars.
    public let noteActivity: NoteActivity?

    public init(
      sequence: UInt64,
      timestamp: Date,
      kind: String,
      messageID: String? = nil,
      toolCallID: String? = nil,
      parentToolCallID: String? = nil,
      lifecycle: LifecycleFlags,
      canonicalByteOffset: UInt64,
      canonicalByteLength: Int,
      toolName: String? = nil,
      displayLabel: String? = nil,
      displayDetail: String? = nil,
      plainTextExcerpt: String? = nil,
      payloadShape: PayloadShape,
      presentationRevision: UInt64,
      checkpoint: Checkpoint? = nil,
      noteActivity: NoteActivity? = nil
    ) {
      self.sequence = sequence
      self.timestamp = timestamp
      self.kind = kind
      self.messageID = messageID
      self.toolCallID = toolCallID
      self.parentToolCallID = parentToolCallID
      self.lifecycle = lifecycle
      self.canonicalByteOffset = canonicalByteOffset
      self.canonicalByteLength = canonicalByteLength
      self.toolName = toolName
      self.displayLabel = displayLabel
      self.displayDetail = displayDetail
      self.plainTextExcerpt = plainTextExcerpt
      self.payloadShape = payloadShape
      self.presentationRevision = presentationRevision
      self.checkpoint = checkpoint
      self.noteActivity = noteActivity
    }
  }

  public struct Validation: Sendable, Equatable {
    public let header: Header
    public let transcriptHeader: SessionHeader
    public let canonicalFileSize: UInt64
    public let lastSequence: UInt64
    /// End of the last indexed canonical record (the header length for an empty index). Equal to
    /// `canonicalFileSize` except under `validate(allowingCanonicalGrowth: true)`, where the
    /// file may run ahead of the index snapshot.
    public let indexedCanonicalEnd: UInt64

    public init(
      header: Header, transcriptHeader: SessionHeader,
      canonicalFileSize: UInt64, lastSequence: UInt64,
      indexedCanonicalEnd: UInt64? = nil
    ) {
      self.header = header
      self.transcriptHeader = transcriptHeader
      self.canonicalFileSize = canonicalFileSize
      self.lastSequence = lastSequence
      self.indexedCanonicalEnd = indexedCanonicalEnd ?? canonicalFileSize
    }
  }

  public struct ReverseBatch: Sendable, Equatable {
    public let records: [Record]
    /// Byte cursor in the *index* JSONL, not the canonical transcript.
    public let nextByteOffset: Int?

    public init(records: [Record], nextByteOffset: Int?) {
      self.records = records
      self.nextByteOffset = nextByteOffset
    }
  }

  public struct ForwardBatch: Sendable, Equatable {
    public let records: [Record]
    /// Byte cursor immediately after this page in the index JSONL. Nil means EOF.
    public let nextByteOffset: Int?
    /// Index byte offset immediately after each record of `records` (parallel array). A
    /// settled checkpoint addresses its tail by that cursor, so priming a mid-turn checkpoint
    /// across a relaunch needs it per record, not just for the page.
    public let endByteOffsets: [Int]

    public init(records: [Record], nextByteOffset: Int?, endByteOffsets: [Int] = []) {
      self.records = records
      self.nextByteOffset = nextByteOffset
      self.endByteOffsets = endByteOffsets
    }
  }

  /// When a transcript's still-open turn is checkpointed into the settled stream.
  ///
  /// Completed turns checkpoint at their terminal `runFinished`. A turn that never finishes —
  /// an Orchestra supervisor can run for hours across tens of thousands of events — would
  /// otherwise leave the settled stream empty, so every projection of it starts from event 0.
  /// A mid-turn checkpoint is cut only at a seam the incremental projector itself would seal
  /// (`IncrementalTranscriptProjection.stableSealCount`), so seeding it is exactly equivalent
  /// to folding the events it covers. Age is measured on the events' own timestamps.
  public struct SettledCheckpointPolicy: Sendable, Equatable {
    /// An open turn shorter than this many events is never checkpointed.
    public var minimumEvents: Int
    /// An open turn at least this old (first to latest pending event) is checkpointed.
    public var maximumAge: TimeInterval
    /// An open turn this long is checkpointed regardless of age.
    public var maximumEvents: Int
    /// After an attempt that found no seam, wait for this many more events before rescanning, so
    /// a turn pinned by a long-running tool costs one bounded scan per window, not per event.
    public var retryEvents: Int

    public init(
      minimumEvents: Int = 400, maximumAge: TimeInterval = 5 * 60,
      maximumEvents: Int = 4_000, retryEvents: Int = 500
    ) {
      self.minimumEvents = minimumEvents
      self.maximumAge = maximumAge
      self.maximumEvents = maximumEvents
      self.retryEvents = retryEvents
    }

    public static let standard = SettledCheckpointPolicy()
  }

  public struct SettledHistoryHeader: Sendable, Codable, Equatable {
    public let schemaVersion: Int
    public let renderIndexSchemaVersion: Int
    public let transcriptID: SessionID
    public let backend: BackendID
    public let revertEpoch: UInt64
    public let canonicalHeaderByteLength: UInt64

    public init(
      schemaVersion: Int = TranscriptRenderIndex.currentSettledHistorySchemaVersion,
      renderIndexSchemaVersion: Int = TranscriptRenderIndex.currentSchemaVersion,
      transcriptID: SessionID,
      backend: BackendID,
      revertEpoch: UInt64,
      canonicalHeaderByteLength: UInt64
    ) {
      self.schemaVersion = schemaVersion
      self.renderIndexSchemaVersion = renderIndexSchemaVersion
      self.transcriptID = transcriptID
      self.backend = backend
      self.revertEpoch = revertEpoch
      self.canonicalHeaderByteLength = canonicalHeaderByteLength
    }
  }

  /// One independently rebuildable settled turn. `events` is event-shaped projection input:
  /// finalized prose is coalesced to one event per message, tool input/output is represented by
  /// the same bounded skeleton contract as render-index preview, and hidden raw/delta records are
  /// omitted. The canonical sequence/byte ranges remain the authority for every exact consumer.
  public struct SettledTurn: Sendable, Codable, Equatable {
    public let lowerSequence: UInt64
    public let upperSequence: UInt64
    public let canonicalByteEndOffset: UInt64
    /// Offset immediately after the matching terminal record in `render-index.jsonl`.
    public let renderIndexByteEndOffset: Int
    public let events: [AgentEvent]
    /// True for a checkpoint cut inside a turn that has not finished (see
    /// ``SettledCheckpointPolicy``). Such a chunk ends at a projector seal point, not at a
    /// `runFinished`. Absent (never encoded) on an ordinary completed-turn chunk, so existing
    /// sidecars decode unchanged.
    public let midTurn: Bool?

    public init(
      lowerSequence: UInt64,
      upperSequence: UInt64,
      canonicalByteEndOffset: UInt64,
      renderIndexByteEndOffset: Int,
      events: [AgentEvent],
      midTurn: Bool? = nil
    ) {
      self.lowerSequence = lowerSequence
      self.upperSequence = upperSequence
      self.canonicalByteEndOffset = canonicalByteEndOffset
      self.renderIndexByteEndOffset = renderIndexByteEndOffset
      self.events = events
      self.midTurn = midTurn
    }
  }

  /// All valid settled chunks through the latest watermark. The compact event list is suitable
  /// only for ordinary collapsed display; replay/export/search/debug continue to use canonical
  /// events. `renderIndexByteOffset` is the O(1) cursor for reading the live canonical tail.
  public struct SettledHistory: Sendable, Equatable {
    public let events: [AgentEvent]
    public let watermarkSequence: UInt64
    public let canonicalByteOffset: UInt64
    public let renderIndexByteOffset: Int
    public let canonicalToolPayloadsHydrated: Bool

    public init(
      events: [AgentEvent], watermarkSequence: UInt64,
      canonicalByteOffset: UInt64, renderIndexByteOffset: Int,
      canonicalToolPayloadsHydrated: Bool = false
    ) {
      self.events = events
      self.watermarkSequence = watermarkSequence
      self.canonicalByteOffset = canonicalByteOffset
      self.renderIndexByteOffset = renderIndexByteOffset
      self.canonicalToolPayloadsHydrated = canonicalToolPayloadsHydrated
    }

    /// Replace bounded tool skeletons with canonical payloads after controller hydration, without
    /// reintroducing obsolete deltas or re-folding the canonical prefix. This restores ordinary
    /// disclosure/copy behavior while keeping projection proportional to finalized rows.
    public func hydratingToolPayloads(from canonicalEvents: [AgentEvent]) -> SettledHistory {
      var starts: [String: AgentEvent] = [:]
      var completions: [String: AgentEvent] = [:]
      var results: [String: AgentEvent] = [:]
      for event in canonicalEvents {
        if event.seq > watermarkSequence { break }
        switch event.kind {
        case .toolCallStarted(let call): starts[call.toolCallID] = event
        case .toolCallCompleted(let call): completions[call.toolCallID] = event
        case .toolResult(let result): results[result.toolCallID] = event
        default: break
        }
      }
      let hydrated = events.map { compact -> AgentEvent in
        switch compact.kind {
        case .toolCallStarted(let call):
          return starts[call.toolCallID] ?? compact
        case .toolCallCompleted(let call):
          return completions[call.toolCallID] ?? compact
        case .toolResult(let result):
          return results[result.toolCallID] ?? compact
        default:
          return compact
        }
      }
      return SettledHistory(
        events: hydrated, watermarkSequence: watermarkSequence,
        canonicalByteOffset: canonicalByteOffset,
        renderIndexByteOffset: renderIndexByteOffset,
        canonicalToolPayloadsHydrated: true)
    }
  }

  public enum IndexError: Error, Sendable, Equatable, CustomStringConvertible {
    case missing
    case unsupportedSchema(Int)
    case corrupt(String)
    case stale(String)

    public var description: String {
      switch self {
      case .missing: "Transcript render index is missing"
      case .unsupportedSchema(let version): "Unsupported transcript render index schema \(version)"
      case .corrupt(let reason): "Corrupt transcript render index: \(reason)"
      case .stale(let reason): "Stale transcript render index: \(reason)"
      }
    }
  }

  /// Read/validate the sidecar and selectively hydrate canonical events by byte range.
  public struct Reader: Sendable {
    public let transcriptURL: URL
    public let indexURL: URL

    public init(transcriptURL: URL) {
      self.transcriptURL = transcriptURL
      self.indexURL = TranscriptRenderIndex.url(for: transcriptURL)
    }

    /// Validate without decoding any canonical event. Only canonical line 0, file attributes,
    /// and the sidecar's first/last records are visited, so one oversized final tool result does
    /// not become a startup latency barrier.
    ///
    /// `allowingCanonicalGrowth` is the running-chat rule: the writer appends each canonical line
    /// before its index record, so a reader that maps the index and then stats the file may find
    /// the file ahead of that snapshot, never behind it. The covered prefix stays exact because
    /// nothing rewrites bytes inside it without the sidecar observing (see
    /// ``readSettledHistory(coveredBy:)``); a file *shorter* than the index is still stale.
    public func validate(
      expectedLastSequence: UInt64? = nil, allowingCanonicalGrowth: Bool = false
    ) throws -> Validation {
      // A missing file is `.missing`; a link, FIFO, directory or oversized file at the name is
      // refused by the open itself (`mapSideFile`), never read through.
      let data = try TranscriptRenderIndex.mapSideFile(indexURL, what: "render index")
      guard !data.isEmpty, let firstLF = data.firstIndex(of: 0x0A) else {
        throw IndexError.corrupt("missing header line")
      }
      let decoder = Self.decoder()
      let indexHeader: Header
      do {
        indexHeader = try decoder.decode(Header.self, from: Data(data[..<firstLF]))
      } catch {
        throw IndexError.corrupt("invalid header")
      }
      guard indexHeader.schemaVersion == currentSchemaVersion else {
        throw IndexError.unsupportedSchema(indexHeader.schemaVersion)
      }

      let transcriptHeader = try TranscriptReader(url: transcriptURL).readHeader()
      guard indexHeader.transcriptID == transcriptHeader.sessionID,
        indexHeader.backend == transcriptHeader.backend
      else { throw IndexError.stale("transcript identity changed") }
      guard indexHeader.revertEpoch == transcriptHeader.revertEpoch ?? 0 else {
        throw IndexError.stale("revert epoch changed")
      }

      let canonicalSize = try canonicalFileSize()

      var upper = data.endIndex
      while upper > data.startIndex, data[data.index(before: upper)] == 0x0A {
        upper = data.index(before: upper)
      }
      let lastRecord: Record?
      let recordsStart = data.index(after: firstLF)
      if upper <= recordsStart {
        lastRecord = nil
      } else {
        let recordStart =
          data[recordsStart..<upper].lastIndex(of: 0x0A).map {
            data.index(after: $0)
          } ?? recordsStart
        do {
          lastRecord = try decoder.decode(Record.self, from: Data(data[recordStart..<upper]))
        } catch {
          throw IndexError.corrupt("invalid final record")
        }
      }
      let indexedEnd: UInt64
      if let lastRecord {
        guard lastRecord.canonicalByteLength > 0 else {
          throw IndexError.corrupt("invalid final canonical range")
        }
        let byteLength = UInt64(lastRecord.canonicalByteLength)
        guard lastRecord.canonicalByteOffset <= UInt64.max - byteLength else {
          throw IndexError.corrupt("final canonical range overflows")
        }
        indexedEnd = lastRecord.canonicalByteOffset + byteLength
      } else {
        indexedEnd = indexHeader.canonicalHeaderByteLength
      }
      if allowingCanonicalGrowth {
        guard indexedEnd <= canonicalSize else {
          throw IndexError.stale("canonical file is shorter than the render index")
        }
      } else {
        guard indexedEnd == canonicalSize else {
          throw IndexError.stale("canonical file size changed")
        }
      }
      let lastSequence = lastRecord?.sequence ?? 0
      if let expectedLastSequence, lastSequence != expectedLastSequence {
        throw IndexError.stale("last sequence changed")
      }
      return Validation(
        header: indexHeader, transcriptHeader: transcriptHeader,
        canonicalFileSize: canonicalSize, lastSequence: lastSequence,
        indexedCanonicalEnd: indexedEnd)
    }

    /// Read a bounded page of lightweight records from the sidecar tail.
    public func readReverseBatch(
      beforeByteOffset: Int? = nil,
      maximumRecords: Int = 48,
      maximumEncodedBytes: Int = 128 * 1024
    ) throws -> ReverseBatch {
      let recordLimit = max(1, maximumRecords)
      let byteLimit = max(1, maximumEncodedBytes)
      let data = try TranscriptRenderIndex.mapSideFile(indexURL, what: "render index")
      guard let headerLF = data.firstIndex(of: 0x0A) else {
        throw IndexError.corrupt("missing header line")
      }
      let recordsStart = data.index(after: headerLF)
      var upper =
        beforeByteOffset.map {
          data.index(data.startIndex, offsetBy: min(max(0, $0), data.count))
        } ?? data.endIndex
      while upper > recordsStart, data[data.index(before: upper)] == 0x0A {
        upper = data.index(before: upper)
      }

      let decoder = Self.decoder()
      var newestFirst: [Record] = []
      newestFirst.reserveCapacity(recordLimit)
      var encodedBytes = 0
      var exhausted = false
      while upper > recordsStart {
        if Task.isCancelled { throw CancellationError() }
        let newline = data[recordsStart..<upper].lastIndex(of: 0x0A)
        let lower = newline.map { data.index(after: $0) } ?? recordsStart
        var line = data[lower..<upper]
        if line.last == 0x0D { line = line.dropLast() }
        upper = newline ?? recordsStart
        guard !line.isEmpty else { continue }
        do {
          newestFirst.append(try decoder.decode(Record.self, from: Data(line)))
        } catch {
          throw IndexError.corrupt("invalid record")
        }
        encodedBytes += line.count
        if newestFirst.count >= recordLimit || encodedBytes >= byteLimit { break }
      }
      if upper <= recordsStart { exhausted = true }
      let next = exhausted ? nil : data.distance(from: data.startIndex, to: upper)
      return ReverseBatch(records: newestFirst.reversed(), nextByteOffset: next)
    }

    /// Read lightweight records forward from an exact settled-history cursor. This is the
    /// checkpoint counterpart to reverse paging: it visits only the still-live events after the
    /// latest settled turn, never the obsolete deltas before it.
    public func readForwardBatch(
      startingAtByteOffset byteOffset: Int,
      maximumRecords: Int = 96,
      maximumEncodedBytes: Int = 256 * 1024
    ) throws -> ForwardBatch {
      let recordLimit = max(1, maximumRecords)
      let byteLimit = max(1, maximumEncodedBytes)
      let data = try TranscriptRenderIndex.mapSideFile(indexURL, what: "render index")
      guard let headerLF = data.firstIndex(of: 0x0A) else {
        throw IndexError.corrupt("missing header line")
      }
      let recordsStart = data.index(after: headerLF)
      guard byteOffset >= data.distance(from: data.startIndex, to: recordsStart),
        byteOffset <= data.count
      else { throw IndexError.stale("settled render-index cursor is outside the file") }

      var lower = data.index(data.startIndex, offsetBy: byteOffset)
      if lower < data.endIndex, lower > data.startIndex, data[data.index(before: lower)] != 0x0A {
        throw IndexError.stale("settled render-index cursor is not on a record boundary")
      }
      let decoder = Self.decoder()
      var records: [Record] = []
      var endByteOffsets: [Int] = []
      records.reserveCapacity(recordLimit)
      endByteOffsets.reserveCapacity(recordLimit)
      var encodedBytes = 0
      while lower < data.endIndex, records.count < recordLimit, encodedBytes < byteLimit {
        if Task.isCancelled { throw CancellationError() }
        let newline = data[lower...].firstIndex(of: 0x0A)
        let upper = newline ?? data.endIndex
        var line = data[lower..<upper]
        if line.last == 0x0D { line = line.dropLast() }
        lower = newline.map { data.index(after: $0) } ?? data.endIndex
        guard !line.isEmpty else { continue }
        do {
          records.append(try decoder.decode(Record.self, from: Data(line)))
        } catch {
          throw IndexError.corrupt("invalid forward record")
        }
        endByteOffsets.append(data.distance(from: data.startIndex, to: lower))
        encodedBytes += line.count
      }
      let next = lower >= data.endIndex
        ? nil : data.distance(from: data.startIndex, to: lower)
      return ForwardBatch(records: records, nextByteOffset: next, endByteOffsets: endByteOffsets)
    }

    /// Load and validate the compact settled prefix. A missing/invalid companion is an ordinary
    /// cache miss: callers fall back to reverse index paging or canonical decoding.
    ///
    /// Every chunk must validate: this is the exact rule the cold-open preview, the launch
    /// backfill check and a reopening appender rely on (the appender continues from the last
    /// chunk, so it must never adopt a stream it would append discontinuously to).
    public func readSettledHistory(validation: Validation) throws -> SettledHistory? {
      try readSettledChunks(validation: validation, coveredPrefixThrough: nil)?.history
    }

    /// A settled-stream read: the history through the last chunk used, and why a later chunk
    /// was left unused (nil when every chunk was used).
    private struct SettledChunkRead {
      let history: SettledHistory
      let stoppedEarly: String?
    }

    /// The settled-stream reader behind both rules. With `memoryLastSequence` nil every chunk must
    /// validate. With it set (a running chat, ``readSettledHistory(coveredBy:)``) the longest
    /// continuous run of chunks from seq 1 that lies inside the validated index snapshot and the
    /// in-memory history is used, and the first chunk past it — newer than the snapshot, ahead of
    /// memory, an unterminated line the writer is still appending, or a chunk that does not
    /// continue the watermark (a second writer's) — ends the read instead of failing it. A chunk
    /// that claims the expected range but is malformed is still corrupt in both modes.
    private func readSettledChunks(
      validation: Validation, coveredPrefixThrough memoryLastSequence: UInt64?
    ) throws -> SettledChunkRead? {
      guard TranscriptRenderIndex.settledHistoryEnabled else { return nil }
      let settledURL = TranscriptRenderIndex.settledHistoryURL(for: transcriptURL)
      // Absent is an ordinary cache miss (nil); a link, FIFO, directory or oversized file at the
      // name is refused by the open (a thrown `corrupt`, which the callers treat as a damaged
      // seed and repair by rebuilding: the rebuild renames over the entry, never through it).
      let data: Data
      do {
        data = try TranscriptRenderIndex.mapSideFile(settledURL, what: "settled history")
      } catch let error as IndexError where error == .missing {
        return nil
      }
      guard !data.isEmpty, let firstLF = data.firstIndex(of: 0x0A) else {
        throw IndexError.corrupt("settled history is missing its header")
      }
      let decoder = Self.decoder()
      let header: SettledHistoryHeader
      do {
        header = try decoder.decode(SettledHistoryHeader.self, from: Data(data[..<firstLF]))
      } catch {
        throw IndexError.corrupt("invalid settled-history header")
      }
      guard header.schemaVersion == currentSettledHistorySchemaVersion,
        header.renderIndexSchemaVersion == currentSchemaVersion
      else { throw IndexError.unsupportedSchema(header.schemaVersion) }
      guard header.transcriptID == validation.header.transcriptID,
        header.backend == validation.header.backend,
        header.revertEpoch == validation.header.revertEpoch,
        header.canonicalHeaderByteLength == validation.header.canonicalHeaderByteLength
      else { throw IndexError.stale("settled-history identity changed") }

      var compactEvents: [AgentEvent] = []
      var expectedLower: UInt64 = 1
      var latest: SettledTurn?
      var stoppedEarly: String?
      var lineStart = data.index(after: firstLF)
      while lineStart < data.endIndex {
        if Task.isCancelled { throw CancellationError() }
        let newline = data[lineStart...].firstIndex(of: 0x0A)
        let contentEnd = newline ?? data.endIndex
        var content = data[lineStart..<contentEnd]
        if content.last == 0x0D { content = content.dropLast() }
        lineStart = newline.map { data.index(after: $0) } ?? data.endIndex
        guard !content.isEmpty else { continue }
        let chunk: SettledTurn
        do {
          chunk = try decoder.decode(SettledTurn.self, from: Data(content))
        } catch {
          if memoryLastSequence != nil, newline == nil {
            stoppedEarly = TranscriptRenderIndex.partialChunkInFlightReason
            break
          }
          throw IndexError.corrupt("invalid settled turn")
        }
        if let memoryLastSequence {
          if chunk.lowerSequence != expectedLower {
            stoppedEarly = TranscriptRenderIndex.partialChunkDiscontinuousReason
          } else if chunk.upperSequence > validation.lastSequence
            || chunk.canonicalByteEndOffset > validation.indexedCanonicalEnd
          {
            stoppedEarly = TranscriptRenderIndex.partialChunkAheadOfIndexReason
          } else if chunk.upperSequence > memoryLastSequence {
            stoppedEarly = TranscriptRenderIndex.partialChunkAheadOfMemoryReason
          }
          if stoppedEarly != nil { break }
        }
        guard chunk.lowerSequence == expectedLower,
          chunk.upperSequence >= chunk.lowerSequence,
          chunk.upperSequence <= validation.lastSequence,
          chunk.canonicalByteEndOffset <= validation.canonicalFileSize,
          chunk.renderIndexByteEndOffset > 0
        else { throw IndexError.stale("settled-turn sequence or byte range changed") }
        if let prior = latest {
          guard chunk.canonicalByteEndOffset > prior.canonicalByteEndOffset,
            chunk.renderIndexByteEndOffset > prior.renderIndexByteEndOffset
          else { throw IndexError.corrupt("settled-turn watermarks do not advance") }
        }
        if let violation = Self.settledChunkViolation(chunk, header: header) {
          throw IndexError.corrupt(
            "settled event lies outside its canonical sequence range: \(violation)")
        }
        compactEvents.append(contentsOf: chunk.events)
        latest = chunk
        guard chunk.upperSequence < UInt64.max else {
          throw IndexError.corrupt("settled sequence overflows")
        }
        expectedLower = chunk.upperSequence + 1
      }
      guard let latest else {
        // Not even the first chunk is usable. A first chunk still being written is simply no
        // checkpoint yet; one past the in-memory history cannot seed it; anything else is stale.
        switch stoppedEarly {
        case nil, .some(TranscriptRenderIndex.partialChunkInFlightReason): return nil
        case .some(TranscriptRenderIndex.partialChunkAheadOfMemoryReason):
          throw IndexError.stale(TranscriptRenderIndex.seedAheadOfMemoryReason)
        case .some(let reason): throw IndexError.stale(reason)
        }
      }

      // Validate both byte watermarks against the render index. The first tail record must be the
      // canonical successor, or EOF when the transcript is exactly settled. This catches stale
      // snapshots, index rebuild offset drift, truncation, and sequence discontinuity without
      // decoding historical canonical events. (`indexedCanonicalEnd` is the file size under the
      // exact rule; under the covered-prefix rule the file may have grown past it.)
      let tail = try readForwardBatch(
        startingAtByteOffset: latest.renderIndexByteEndOffset,
        maximumRecords: 1, maximumEncodedBytes: 1)
      if let first = tail.records.first {
        guard first.sequence == latest.upperSequence + 1,
          first.canonicalByteOffset == latest.canonicalByteEndOffset
        else { throw IndexError.stale("settled-history tail is discontinuous") }
      } else {
        guard latest.upperSequence == validation.lastSequence,
          latest.canonicalByteEndOffset == validation.indexedCanonicalEnd
        else { throw IndexError.stale("settled-history tail is missing") }
      }
      return SettledChunkRead(
        history: SettledHistory(
          events: compactEvents,
          watermarkSequence: latest.upperSequence,
          canonicalByteOffset: latest.canonicalByteEndOffset,
          renderIndexByteOffset: latest.renderIndexByteEndOffset),
        stoppedEarly: stoppedEarly)
    }

    /// Why a settled chunk's events do not belong to its declared `[lower, upper]` range, or nil
    /// when they do. The first offender wins and the text names it: the reason, the offending
    /// event's seq, and the chunk's range, so a sidecar that fails on a real chat says which
    /// condition failed instead of one catch-all sentence.
    ///
    /// - `foreign_session` / `foreign_backend`: an event written under another identity (a chat
    ///   that was handed over or switched backend).
    /// - `seq_out_of_range`: an event outside the chunk's range (a duplicate or misnumbered seq).
    /// - `missing_terminal_run_finished`: a completed-turn chunk with no `runFinished` at its upper
    ///   seq. A mid-turn chunk ends at a projector seal point instead, whose last event compaction
    ///   may legitimately drop, so it is exempt.
    fileprivate static func settledChunkViolation(
      _ chunk: SettledTurn, header: SettledHistoryHeader
    ) -> String? {
      let range = "chunk=[\(chunk.lowerSequence), \(chunk.upperSequence)]"
      for event in chunk.events {
        if event.sessionID != header.transcriptID {
          return "reason=foreign_session seq=\(event.seq) \(range) "
            + "session=\(event.sessionID.rawValue) expected=\(header.transcriptID.rawValue)"
        }
        if event.backend != header.backend {
          return "reason=foreign_backend seq=\(event.seq) \(range) "
            + "backend=\(event.backend) expected=\(header.backend)"
        }
        if event.seq < chunk.lowerSequence || event.seq > chunk.upperSequence {
          return "reason=seq_out_of_range seq=\(event.seq) \(range)"
        }
      }
      guard chunk.midTurn != true else { return nil }
      let terminated = chunk.events.contains {
        guard $0.seq == chunk.upperSequence else { return false }
        if case .runFinished = $0.kind { return true }
        return false
      }
      if terminated { return nil }
      let last = chunk.events.last.map { String($0.seq) } ?? "none"
      return "reason=missing_terminal_run_finished seq=\(chunk.upperSequence) \(range) "
        + "events=\(chunk.events.count) last_compact_seq=\(last)"
    }

    /// The settled prefix for a transcript whose controller already holds `events` in memory
    /// (a running or recovered chat), as opposed to the cold-open preview path.
    ///
    /// A running chat's writer is always ahead of any snapshot of its sidecars, so this does not
    /// require the sidecar to describe the whole file. It seeds the longest settled prefix that is
    /// still provably intact, and the projector folds only the in-memory events after it:
    ///
    /// - The canonical file may have grown past the index snapshot, never shrunk below it
    ///   (``validate(expectedLastSequence:allowingCanonicalGrowth:)``), and identity and revert
    ///   epoch must match.
    /// - Settled chunks are used from seq 1 for as long as they are continuous and lie inside both
    ///   the index snapshot and `events`; a later chunk past that (or still being written, or a
    ///   second writer's discontinuous chunk) is left to the projector (`used(partial:)`).
    /// - The seam is pinned three ways: the index record after the watermark is its successor at
    ///   the covered end offset (the exact rule's tail check), the index record that ends at the
    ///   watermark is that event at that address, and it matches the in-memory event there. The
    ///   canonical byte before the covered end must still be the LF that ends that record.
    ///
    /// Why the covered bytes cannot have been rewritten: the canonical file is append-only except
    /// for three writers, each observable here. `TranscriptWriter.replace(keepingThroughSeq:)`
    /// (revert) stamps a bumped `revertEpoch` into line 0 — an epoch mismatch — and synchronously
    /// rebuilds or deletes both sidecars before its next append; its retained bytes are a verbatim
    /// prefix anyway. `TranscriptTailRepair` only touches bytes after the file's last LF, outside
    /// every covered range (a record indexed without its LF ends past the file, so no chunk can
    /// cover it), and when it truncates, the reopening writer's exact validation fails and deletes
    /// the sidecars. `TranscriptHeaderRewriter` deletes the sidecars itself.
    ///
    /// The watermark event must be present in `events` so the projector can split exactly there.
    /// Tool payloads are hydrated from `events` so the seed renders like the canonical prefix.
    /// Returns nil when there is no usable checkpoint; any validation failure is an ordinary
    /// cache miss for the caller.
    public func readSettledHistory(coveredBy events: [AgentEvent]) throws -> SettledHistory? {
      try readSettledPrefix(coveredBy: events)?.history
    }

    /// ``readSettledHistory(coveredBy:)`` with why the seed covers less than the sidecar offers.
    private func readSettledPrefix(
      coveredBy events: [AgentEvent]
    ) throws -> (history: SettledHistory, partial: String?)? {
      guard let lastSequence = events.last?.seq else { return nil }
      let validation = try validate(allowingCanonicalGrowth: true)
      guard let read = try readSettledChunks(
        validation: validation, coveredPrefixThrough: lastSequence),
        read.history.watermarkSequence > 0
      else { return nil }
      let settled = read.history
      var lower = 0
      var upper = events.count
      while lower < upper {
        let middle = lower + (upper - lower) / 2
        if events[middle].seq < settled.watermarkSequence { lower = middle + 1 } else { upper = middle }
      }
      guard lower < events.count, events[lower].seq == settled.watermarkSequence else {
        throw IndexError.stale(TranscriptRenderIndex.seedWatermarkMissingReason)
      }
      try verifySeam(of: settled, matches: events[lower])

      var partial: [String] = []
      if validation.canonicalFileSize > validation.indexedCanonicalEnd {
        partial.append(TranscriptRenderIndex.partialCanonicalGrewReason)
      }
      if let stoppedEarly = read.stoppedEarly { partial.append(stoppedEarly) }
      return (
        settled.hydratingToolPayloads(from: events),
        partial.isEmpty ? nil : partial.joined(separator: "; "))
    }

    /// The watermark seam of a covered-prefix seed: the render-index record ending at the settled
    /// cursor is the watermark event at the settled canonical end, its line still ends in LF in
    /// the canonical file, and the in-memory event at that seq is the same event. One bounded
    /// index read and a one-byte canonical read; no canonical event is decoded.
    private func verifySeam(of settled: SettledHistory, matches memory: AgentEvent) throws {
      let seam = try readReverseBatch(
        beforeByteOffset: settled.renderIndexByteOffset, maximumRecords: 1, maximumEncodedBytes: 1)
      guard let record = seam.records.last, record.sequence == settled.watermarkSequence,
        record.canonicalByteLength > 0,
        record.canonicalByteOffset <= UInt64.max - UInt64(record.canonicalByteLength),
        record.canonicalByteOffset + UInt64(record.canonicalByteLength)
          == settled.canonicalByteOffset
      else { throw IndexError.stale("settled watermark does not match its render-index record") }

      let handle = FileHandle(
        fileDescriptor: try SessionFileOpen.openExisting(transcriptURL.path, .read),
        closeOnDealloc: true)
      defer { try? handle.close() }
      try handle.seek(toOffset: settled.canonicalByteOffset - 1)
      guard try handle.read(upToCount: 1)?.first == 0x0A else {
        throw IndexError.stale("canonical file has no line boundary at the settled watermark")
      }

      let expected = Record.make(
        event: memory, canonicalByteOffset: record.canonicalByteOffset,
        canonicalByteLength: record.canonicalByteLength)
      guard record.kind == expected.kind, record.messageID == expected.messageID,
        record.toolCallID == expected.toolCallID,
        record.parentToolCallID == expected.parentToolCallID
      else { throw IndexError.stale(TranscriptRenderIndex.seedWatermarkMismatchReason) }
    }

    /// `readSettledHistory(coveredBy:)` with the failure classified instead of thrown: the same
    /// checks in the same order, so the validation rules are exactly that method's. Never throws;
    /// a cancelled read is reported as `.invalid("cancelled")` (callers drop the result anyway).
    ///
    /// A sidecar this found `invalid` is remembered (by the files' identity, size and
    /// modification time) and answered from memory until either file changes: a running chat
    /// whose damaged sidecar cannot be repaired under its appender asks on every refresh.
    public func loadSettledSeed(coveredBy events: [AgentEvent]) -> SettledSeedLoad {
      guard TranscriptRenderIndex.settledHistoryEnabled else {
        return SettledSeedLoad(history: nil, outcome: .flagDisabled)
      }
      if let known = TranscriptRenderIndex.knownBadSeed(for: transcriptURL) {
        return SettledSeedLoad(history: nil, outcome: known)
      }
      let load = readSettledSeed(coveredBy: events)
      TranscriptRenderIndex.rememberBadSeed(load.outcome, for: transcriptURL)
      return load
    }

    private func readSettledSeed(coveredBy events: [AgentEvent]) -> SettledSeedLoad {
      do {
        guard let read = try readSettledPrefix(coveredBy: events) else {
          return SettledSeedLoad(history: nil, outcome: .missing)
        }
        return SettledSeedLoad(
          history: read.history,
          outcome: .used(settledEvents: read.history.events.count, partial: read.partial))
      } catch let error as IndexError {
        switch error {
        case .missing:
          return SettledSeedLoad(history: nil, outcome: .missing)
        case .stale(let reason)
        where reason == TranscriptRenderIndex.seedAheadOfMemoryReason
          || reason == TranscriptRenderIndex.seedWatermarkMissingReason
          || reason == TranscriptRenderIndex.seedWatermarkMismatchReason:
          return SettledSeedLoad(history: nil, outcome: .rejected(reason: reason))
        case .stale(let reason):
          return SettledSeedLoad(history: nil, outcome: .invalid(reason: "stale: \(reason)"))
        case .corrupt(let reason):
          return SettledSeedLoad(history: nil, outcome: .invalid(reason: "corrupt: \(reason)"))
        case .unsupportedSchema(let version):
          return SettledSeedLoad(
            history: nil, outcome: .invalid(reason: "unsupported schema \(version)"))
        }
      } catch is CancellationError {
        return SettledSeedLoad(
          history: nil, outcome: .invalid(reason: TranscriptRenderIndex.seedCancelledReason))
      } catch {
        return SettledSeedLoad(history: nil, outcome: .invalid(reason: "\(error)"))
      }
    }

    /// Decode one complete canonical event by its indexed range and verify that the address
    /// still names the indexed sequence/kind. This is the primitive used by disclosure, copy,
    /// export, debug detail, and any future controller-demand hydration.
    public func hydrate(_ record: Record) throws -> AgentEvent {
      let handle = FileHandle(
        fileDescriptor: try SessionFileOpen.openExisting(transcriptURL.path, .read),
        closeOnDealloc: true)
      defer { try? handle.close() }
      return try hydrate(
        record, from: handle, canonicalFileSize: try canonicalFileSize(),
        lineDecoder: TranscriptLineDecoder())
    }

    /// Build preview events while preserving the lazy-payload contract: prose is exact, small
    /// structural events are exact, and tool-result/raw bodies remain bounded skeletons even
    /// when their canonical lines are multi-megabyte. The authoritative controller may later
    /// replace these values with complete history.
    public func previewEvents(
      for records: [Record], validation: Validation,
      maximumStructuralEventBytes: Int = 64 * 1024
    ) throws -> [AgentEvent] {
      let handle = FileHandle(
        fileDescriptor: try SessionFileOpen.openExisting(transcriptURL.path, .read),
        closeOnDealloc: true)
      defer { try? handle.close() }
      let lineDecoder = TranscriptLineDecoder()
      var result: [AgentEvent] = []
      result.reserveCapacity(records.count)
      for record in records {
        if Task.isCancelled { throw CancellationError() }
        let alwaysHydrateText =
          record.kind == "userText"
          || record.kind == "assistantText" || record.kind == "thinking"
        let payloadMustStayLazy = record.kind == "toolResult" || record.kind == "raw"
        if !payloadMustStayLazy,
          alwaysHydrateText || record.canonicalByteLength <= maximumStructuralEventBytes
        {
          result.append(
            try hydrate(
              record, from: handle, canonicalFileSize: validation.canonicalFileSize,
              lineDecoder: lineDecoder))
        } else {
          result.append(record.skeletonEvent(header: validation.transcriptHeader))
        }
      }
      return result
    }

    private func hydrate(
      _ record: Record, from handle: FileHandle, canonicalFileSize fileSize: UInt64,
      lineDecoder: TranscriptLineDecoder
    ) throws -> AgentEvent {
      guard record.canonicalByteLength > 0 else {
        throw IndexError.corrupt("empty canonical range")
      }
      let byteLength = UInt64(record.canonicalByteLength)
      guard record.canonicalByteOffset <= fileSize,
        byteLength <= fileSize - record.canonicalByteOffset
      else { throw IndexError.stale("canonical range is outside the file") }
      try handle.seek(toOffset: record.canonicalByteOffset)
      var bytes = Data()
      while bytes.count < record.canonicalByteLength {
        let readCount = min(256 * 1024, record.canonicalByteLength - bytes.count)
        guard let chunk = try handle.read(upToCount: readCount),
          !chunk.isEmpty
        else { throw IndexError.stale("canonical range is truncated") }
        bytes.append(chunk)
      }
      if bytes.last == 0x0A { bytes.removeLast() }
      if bytes.last == 0x0D { bytes.removeLast() }
      // The same classifier as the canonical read, so an unknown kind hydrates as the `raw` the
      // rebuild indexed. A recovered event's range starts at its own `{"at":`, so it decodes whole.
      let event: AgentEvent
      switch lineDecoder.classify(bytes) {
      case .event(let decoded), .unknownKind(let decoded):
        event = decoded
      case .recovered, .corrupt:
        throw IndexError.stale("canonical range no longer decodes")
      }
      guard event.seq == record.sequence, event.kind.tag == record.kind else {
        throw IndexError.stale("canonical range no longer matches record")
      }
      return event
    }

    private func canonicalFileSize() throws -> UInt64 {
      let attributes = try FileManager.default.attributesOfItem(atPath: transcriptURL.path)
      guard let sizeNumber = attributes[.size] as? NSNumber else {
        throw IndexError.corrupt("canonical file size unavailable")
      }
      return sizeNumber.uint64Value
    }

    fileprivate static func decoder() -> JSONDecoder {
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      return decoder
    }
  }

  /// Rebuild the complete sidecar into a temporary file, then atomically install it only if the
  /// canonical byte size is unchanged. Supplying already-decoded events avoids a second recursive
  /// payload decode in the normal startup fallback path.
  ///
  /// Lines are classified exactly as ``TranscriptReader`` does (incident S1, D7): a line that
  /// holds no event gets no record, an unknown kind is indexed as `raw`, and a recovered event's
  /// record starts at its own `{"at":`, so there is one record per event. `knownEvents` must come
  /// with the `report` of the read that produced them (nil means that read was clean). An
  /// unterminated final line that decodes is indexed as the complete line
  /// ``TranscriptTailRepair`` makes it (its LF counted), so the index validates once the writer
  /// has repaired the boundary.
  public static func rebuild(
    transcriptURL: URL, events knownEvents: [AgentEvent]? = nil,
    report: TranscriptReadReport? = nil
  ) throws {
    try rebuildFlights.run(
      key: "index:\(transcriptURL.path)",
      signature: knownEvents.map { "\($0.count):\($0.last?.seq ?? 0)" } ?? "none"
    ) {
      let renderIndexTask = HydrangeaActiveTasks.shared.begin(
        "render-index session=\(transcriptURL.deletingPathExtension().lastPathComponent.prefix(8))")
      defer { HydrangeaActiveTasks.shared.end(renderIndexTask) }
      try runIndexRebuild(transcriptURL: transcriptURL, events: knownEvents, report: report)
    }
  }

  private static func runIndexRebuild(
    transcriptURL: URL, events knownEvents: [AgentEvent]?, report: TranscriptReadReport?
  ) throws {
    // The canonical transcript, mapped where the volume allows (else read), from a descriptor
    // opened without following a link at the final name or blocking on a FIFO (a link, FIFO or
    // directory at the name is refused).
    let canonical = try SessionFileOpen.mapRegularFile(
      transcriptURL.path, limit: maximumCanonicalTranscriptBytes)
    guard let headerLF = canonical.firstIndex(of: 0x0A) else {
      throw IndexError.corrupt("canonical transcript has no header line")
    }
    let lineDecoder = TranscriptLineDecoder()
    let transcriptHeader: SessionHeader
    do {
      var headerLine = canonical[..<headerLF]
      if headerLine.last == 0x0D { headerLine = headerLine.dropLast() }
      transcriptHeader = try lineDecoder.decodeHeader(Data(headerLine))
    } catch {
      throw IndexError.corrupt("canonical transcript header does not decode")
    }
    let canonicalHeaderLength = canonical.distance(
      from: canonical.startIndex, to: canonical.index(after: headerLF))
    let indexHeader = Header(
      transcriptID: transcriptHeader.sessionID,
      backend: transcriptHeader.backend,
      revertEpoch: transcriptHeader.revertEpoch ?? 0,
      canonicalHeaderByteLength: UInt64(canonicalHeaderLength))

    let destination = url(for: transcriptURL)
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    // An exclusive temp file with an unpredictable name next to the destination (never a name a
    // hostile container could have planted a link at), renamed over the final name below.
    let temporary = URL(fileURLWithPath: SessionFileOpen.temporaryPath(besides: destination.path))
    let handle = FileHandle(
      fileDescriptor: try SessionFileOpen.createExclusive(temporary.path, mode: 0o666), closeOnDealloc: true)
    var installed = false
    defer {
      try? handle.close()
      if !installed { try? SessionFileOpen.removeEntry(temporary.path) }
    }

    let encoder = makeEncoder()
    var output = try encoder.encode(indexHeader)
    output.append(0x0A)
    func flushIfNeeded(_ force: Bool = false) throws {
      if force || output.count >= 256 * 1024 {
        try handle.write(contentsOf: output)
        output.removeAll(keepingCapacity: true)
      }
    }

    // Lines the read that produced `knownEvents` found without an event, or with torn bytes in
    // front of one, by line offset.
    let corruptOffsets = Set(report?.corruptRecords.map(\.offset) ?? [])
    let recoveredPrefixes = Dictionary(
      (report?.recovered ?? []).map { ($0.offset, $0.discardedBytes) },
      uniquingKeysWith: { first, _ in first })
    var eventIndex = 0
    var lineStart = canonical.index(after: headerLF)
    while lineStart < canonical.endIndex {
      if eventIndex.isMultiple(of: 256), Task.isCancelled { throw CancellationError() }
      let newline = canonical[lineStart...].firstIndex(of: 0x0A)
      let contentEnd = newline ?? canonical.endIndex
      var content = canonical[lineStart..<contentEnd]
      if content.last == 0x0D { content = content.dropLast() }
      let lineEnd = newline.map { canonical.index(after: $0) } ?? canonical.endIndex
      if !content.isEmpty {
        let lineOffset = canonical.distance(from: canonical.startIndex, to: lineStart)
        var discarded = 0
        let event: AgentEvent?
        if let knownEvents {
          if corruptOffsets.contains(lineOffset) {
            event = nil
          } else if newline == nil,
            (report?.tornTail.map { $0.offset == lineOffset && !$0.decodable } ?? false)
              || eventIndex >= knownEvents.count
          {
            // A torn tail the read skipped.
            event = nil
          } else {
            guard eventIndex < knownEvents.count else {
              throw IndexError.stale("decoded event count does not match canonical file")
            }
            event = knownEvents[eventIndex]
            discarded = recoveredPrefixes[lineOffset] ?? 0
          }
        } else {
          switch lineDecoder.classify(Data(content)) {
          case .event(let decoded), .unknownKind(let decoded):
            event = decoded
          case .recovered(let decoded, let prefix):
            event = decoded
            discarded = prefix
          case .corrupt:
            event = nil
          }
        }
        if let event {
          let byteOffset = lineOffset + discarded
          var byteLength = canonical.distance(from: lineStart, to: lineEnd) - discarded
          if newline == nil { byteLength += 1 }
          let record = Record.make(
            event: event, canonicalByteOffset: UInt64(byteOffset),
            canonicalByteLength: byteLength)
          output.append(try encoder.encode(record))
          output.append(0x0A)
          try flushIfNeeded()
          eventIndex += 1
        }
      }
      lineStart = lineEnd
    }
    if let knownEvents, eventIndex != knownEvents.count {
      throw IndexError.stale("decoded event count does not match canonical file")
    }
    try flushIfNeeded(true)
    try handle.synchronize()
    try handle.close()

    let currentSize =
      (try FileManager.default.attributesOfItem(atPath: transcriptURL.path)[.size]
      as? NSNumber)?.uint64Value
    guard currentSize == UInt64(canonical.count) else {
      throw IndexError.stale("canonical transcript changed during rebuild")
    }
    // A plain `rename`: it replaces whatever entry holds the final name (a link included) without
    // following it, and refuses a directory there (the rebuild then fails and the directory is
    // left alone). `replaceItemAt` / `moveItem` resolve the destination.
    try SessionFileOpen.replaceEntry(from: temporary.path, to: destination.path)
    installed = true
    // Settled checkpoints are optional and must never make a valid render-index rebuild fail.
    // Rebuild them only when the caller already owns canonical events; a no-events rebuild keeps
    // its streaming memory bound and simply leaves P5 as a cache miss until the ordinary
    // preparation path supplies that array.
    try? invalidateSettledHistory(for: transcriptURL)
    if let knownEvents, settledHistoryEnabled {
      try? rebuildSettledHistory(transcriptURL: transcriptURL, events: knownEvents)
    }
  }

  /// Delete only the rebuildable sidecar. Canonical transcript bytes are never touched.
  ///
  /// Each side file is removed as the ENTRY at its name with `unlink` (a link is removed, never
  /// its target; never a recursive removal). A directory at a name is left alone and makes this
  /// throw: that side file is unusable and the callers' `try?` leaves it off. Both files are
  /// attempted; the first failure is the one thrown.
  public static func invalidate(for transcriptURL: URL) throws {
    var failure: (any Error)?
    do {
      try SessionFileOpen.removeEntry(url(for: transcriptURL).path)
    } catch {
      failure = error
    }
    do {
      try invalidateSettledHistory(for: transcriptURL)
    } catch {
      failure = failure ?? error
    }
    if let failure { throw failure }
  }

  public static func invalidateSettledHistory(for transcriptURL: URL) throws {
    try SessionFileOpen.removeEntry(settledHistoryURL(for: transcriptURL).path)
  }

  /// The largest side file (render index or settled history) the app reads. Both are read by
  /// mapping where the volume allows (else read into memory), and a legitimate render index is about a kilobyte per
  /// event at most, so 2 GiB is far beyond any real session; a larger file is refused (the side
  /// file is an optional acceleration: the reader falls back to the canonical transcript).
  static let maximumSideFileBytes = 2 << 30

  /// The largest canonical transcript a rebuild maps. The transcript is the user's own data and
  /// is legitimately large (multi-megabyte tool results), and on a local volume it is mapped, not
  /// read into the heap, so this is only a sanity bound (64 GiB).
  static let maximumCanonicalTranscriptBytes = 64 << 30

  /// Maps the side file at `url`, or reads it where mapping is not safe (see
  /// ``SessionFileOpen/mapRegularFile(_:limit:)``, which also says what exposure remains on a
  /// local volume): opened without following a link at the final name or blocking, `fstat` of the descriptor decides it is a regular file
  /// no larger than ``maximumSideFileBytes``. A missing file is ``IndexError/missing``; a link,
  /// FIFO, directory or oversized file is ``IndexError/corrupt(_:)`` (and logged once per file).
  fileprivate static func mapSideFile(_ url: URL, what: String) throws -> Data {
    do {
      return try SessionFileOpen.mapRegularFile(url.path, limit: maximumSideFileBytes)
    } catch let failure as SessionFileOpen.Failure {
      if failure.isMissing { throw IndexError.missing }
      guard failure.isRefusal else { throw failure }
      logSideFileRefusalOnce(url, operation: "read", failure)
      throw IndexError.corrupt("\(what) is not a readable regular file (\(failure))")
    }
  }

  /// Rebuild only P5's compact settled-turn stream from an already-decoded canonical history and
  /// a valid render index. Used when an older installation has a P1 index but no P5 companion —
  /// the one-time backfill — and it checkpoints a turn that never finished (``SettledCheckpointPolicy``)
  /// exactly as the live writer would, so a long single-turn history is not left uncheckpointed.
  ///
  /// Single-flight per transcript (``RebuildFlights``): a second request for the same events while
  /// one runs awaits it instead of swapping the file again under it, and a request for different
  /// events runs after it. Two interleaved rebuilds are what stranded the first one's appender
  /// (`settled_checkpoint_detached reason=file_replaced`).
  public static func rebuildSettledHistory(
    transcriptURL: URL, events: [AgentEvent],
    policy: SettledCheckpointPolicy = .standard
  ) throws {
    try rebuildSettledHistoryReportingFlight(
      transcriptURL: transcriptURL, events: events, policy: policy)
  }

  /// ``rebuildSettledHistory(transcriptURL:events:policy:)`` that says whether this call did the
  /// rebuild (`true`) or awaited an identical one already in flight (`false`). A failed rebuild
  /// throws to every caller that shared it.
  @discardableResult
  static func rebuildSettledHistoryReportingFlight(
    transcriptURL: URL, events: [AgentEvent],
    policy: SettledCheckpointPolicy = .standard
  ) throws -> Bool {
    try rebuildFlights.run(
      key: "settled:\(transcriptURL.path)",
      signature: "\(events.count):\(events.last?.seq ?? 0):\(policy)"
    ) {
      let backfillTask = HydrangeaActiveTasks.shared.begin(
        "settled-backfill session=\(transcriptURL.deletingPathExtension().lastPathComponent.prefix(8))")
      defer { HydrangeaActiveTasks.shared.end(backfillTask) }
      try runSettledHistoryRebuild(transcriptURL: transcriptURL, events: events, policy: policy)
    }
  }

  /// Rebuild requests in flight, per transcript and sidecar. See ``RebuildFlights``.
  static let rebuildFlights = RebuildFlights()

  private static func runSettledHistoryRebuild(
    transcriptURL: URL, events: [AgentEvent], policy: SettledCheckpointPolicy
  ) throws {
    guard settledHistoryEnabled else {
      try? invalidateSettledHistory(for: transcriptURL)
      return
    }
    let started = ContinuousClock.now
    let reader = Reader(transcriptURL: transcriptURL)
    let validation = try reader.validate(expectedLastSequence: events.last?.seq ?? 0)
    let indexData = try mapSideFile(reader.indexURL, what: "render index")
    guard let headerLF = indexData.firstIndex(of: 0x0A) else {
      throw IndexError.corrupt("missing render-index header")
    }
    let decoder = Reader.decoder()
    let destination = settledHistoryURL(for: transcriptURL)
    let appender = try TranscriptSettledHistoryAppender(
      newHistoryAt: destination,
      transcriptHeader: validation.transcriptHeader,
      canonicalHeaderBytes: Int(validation.header.canonicalHeaderByteLength),
      policy: policy)
    var eventIndex = 0
    var lineStart = indexData.index(after: headerLF)
    do {
      while lineStart < indexData.endIndex {
        if eventIndex.isMultiple(of: 256), Task.isCancelled { throw CancellationError() }
        let newline = indexData[lineStart...].firstIndex(of: 0x0A)
        let contentEnd = newline ?? indexData.endIndex
        var content = indexData[lineStart..<contentEnd]
        if content.last == 0x0D { content = content.dropLast() }
        let lineEnd = newline.map { indexData.index(after: $0) } ?? indexData.endIndex
        if !content.isEmpty {
          guard eventIndex < events.count else {
            throw IndexError.stale("render-index event count exceeds canonical history")
          }
          let record = try decoder.decode(Record.self, from: Data(content))
          let event = events[eventIndex]
          guard record.sequence == event.seq, record.kind == event.kind.tag else {
            throw IndexError.stale("render-index record no longer matches canonical history")
          }
          try appender.consume(
            event: event, record: record,
            renderIndexByteEndOffset: indexData.distance(
              from: indexData.startIndex, to: lineEnd))
          eventIndex += 1
        }
        lineStart = lineEnd
      }
      guard eventIndex == events.count else {
        throw IndexError.stale("render-index event count is shorter than canonical history")
      }
      try appender.sync()
      try appender.close()
      let total = events.count
      let watermark = appender.watermarkSequence
      let elapsed = milliseconds(since: started)
      settledLog.notice(
        "settled_backfill events=\(total) watermark=\(watermark) elapsed_ms=\(elapsed)")
    } catch {
      try? appender.close()
      try? invalidateSettledHistory(for: transcriptURL)
      let total = events.count
      let elapsed = milliseconds(since: started)
      let reason = String(describing: error)
      settledLog.error(
        "settled_backfill_failed events=\(total) elapsed_ms=\(elapsed) error=\(reason, privacy: .public)")
      throw error
    }
  }

  fileprivate static func milliseconds(since start: ContinuousClock.Instant) -> Int {
    let parts = (ContinuousClock.now - start).components
    return Int(parts.seconds) * 1_000 + Int(parts.attoseconds / 1_000_000_000_000_000)
  }

  static func makeEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  /// Collapse one complete canonical turn to the minimum event-shaped input that reproduces its
  /// ordinary projected rows. `flatItems` is deliberately the source of truth for streaming
  /// replacement/append semantics; converting its rows back to events avoids maintaining a
  /// second handwritten delta reducer.
  fileprivate static func compactSettledTurn(
    _ indexed: [(event: AgentEvent, record: Record)], header: SessionHeader
  ) -> [AgentEvent] {
    guard !indexed.isEmpty else { return [] }
    var preview: [AgentEvent] = []
    preview.reserveCapacity(indexed.count)
    for pair in indexed {
      let record = pair.record
      switch pair.event.kind {
      case .raw, .rateLimit, .codexUsage, .toolCallInputDelta:
        continue
      case .userText, .assistantText, .thinking, .sessionStarted, .usage,
        .turnCompleted, .runFinished:
        // Final prose is the point of the checkpoint and must remain exact regardless of size.
        // Terminal/session facts are small in practice and preserve metadata/row semantics.
        preview.append(pair.event)
      case .toolResult:
        preview.append(record.skeletonEvent(header: header))
      default:
        if record.canonicalByteLength <= 64 * 1024 {
          preview.append(pair.event)
        } else {
          preview.append(record.skeletonEvent(header: header))
        }
      }
    }

    var firstMessageEvent: [String: AgentEvent] = [:]
    var firstToolEvent: [String: AgentEvent] = [:]
    var resultEvent: [String: AgentEvent] = [:]
    // Standalone file changes (a Codex write), keyed by the id of the synthetic `Edit` card the
    // projection gives them: those rows have no tool lifecycle to rebuild from, so the compacted
    // turn re-emits the original `fileChange` event and lets the projection re-derive the card.
    var fileChangeEvent: [String: AgentEvent] = [:]
    var latestUsage: AgentEvent?
    for event in preview {
      switch event.kind {
      case .assistantText(let chunk):
        let key = "assistant:\(chunk.messageID)"
        if firstMessageEvent[key] == nil { firstMessageEvent[key] = event }
      case .thinking(let chunk):
        let key = "thinking:\(chunk.messageID)"
        if firstMessageEvent[key] == nil { firstMessageEvent[key] = event }
      case .toolCallStarted(let call), .toolCallCompleted(let call):
        if firstToolEvent[call.toolCallID] == nil { firstToolEvent[call.toolCallID] = event }
      case .toolResult(let result):
        resultEvent[result.toolCallID] = event
      case .fileChange(let change):
        fileChangeEvent[
          TranscriptProjection.fileChangeCall(change, seq: event.seq).toolCallID] = event
      case .usage:
        latestUsage = event
      default:
        break
      }
    }

    var output: [AgentEvent] = []
    output.reserveCapacity(min(preview.count, indexed.count / 2 + 8))
    for item in TranscriptProjection.flatItems(preview) {
      switch item {
      case .assistant(let id, let text, _):
        guard let source = firstMessageEvent["assistant:\(id)"],
          case .assistantText(let original) = source.kind
        else { continue }
        output.append(AgentEvent(
          sessionID: source.sessionID, seq: source.seq, at: source.at,
          backend: source.backend, nativeType: source.nativeType,
          kind: .assistantText(TextChunk(
            messageID: id, text: text, isPartial: false,
            parentToolCallID: original.parentToolCallID, routing: original.routing))))
      case .thinking(let id, let text, _):
        guard let source = firstMessageEvent["thinking:\(id)"],
          case .thinking(let original) = source.kind
        else { continue }
        output.append(AgentEvent(
          sessionID: source.sessionID, seq: source.seq, at: source.at,
          backend: source.backend, nativeType: source.nativeType,
          kind: .thinking(TextChunk(
            messageID: id, text: text, isPartial: false,
            parentToolCallID: original.parentToolCallID, routing: original.routing))))
      case .tool(_, let call, let result, let finished, _):
        // A card synthesized from a standalone `fileChange` replays as that event, not as a tool
        // lifecycle it never had.
        if let source = fileChangeEvent[call.toolCallID] {
          output.append(source)
          continue
        }
        guard let source = firstToolEvent[call.toolCallID] else { continue }
        output.append(AgentEvent(
          sessionID: source.sessionID, seq: source.seq, at: source.at,
          backend: source.backend, nativeType: source.nativeType,
          kind: finished ? .toolCallCompleted(call) : .toolCallStarted(call)))
        if let result {
          let resultSource = resultEvent[call.toolCallID] ?? source
          output.append(AgentEvent(
            sessionID: resultSource.sessionID, seq: resultSource.seq, at: resultSource.at,
            backend: resultSource.backend, nativeType: resultSource.nativeType,
            kind: .toolResult(result)))
        }
      case .event(let event):
        if case .usage = event.kind { continue }
        output.append(event)
      case .toolGroup:
        // `flatItems` never coalesces runs; retained for exhaustiveness if that contract changes.
        continue
      case .thinkingTokens:
        continue
      }
    }
    // A completed turn's chunk is defined by its terminal record: it is what closes the chunk
    // (`consume`) and what the reader requires at the chunk's upper seq. `flatItems` drops a clean
    // `runFinished` that only paused for an armed watch (`isBackgroundWaitEnd`, a turn ending on
    // `nucleic_monitor`), because it draws nothing, so without this every monitor-armed turn was
    // written without its terminal event and then failed validation on read. Replaying it is
    // rendering-neutral: the projection filters it again when the seed is folded.
    if let terminal = indexed.last?.event, case .runFinished = terminal.kind,
      !output.contains(where: { $0.seq == terminal.seq })
    {
      output.append(terminal)
    }
    if let latestUsage {
      // Metadata needs the latest context-window reading, but ordinary projection filters this
      // debug row. One per settled turn is bounded and replaces arbitrary telemetry chatter.
      let insertion = output.lastIndex {
        if case .runFinished = $0.kind { return true }
        return false
      } ?? output.endIndex
      output.insert(latestUsage, at: insertion)
    }
    return output
  }
}

// MARK: - Record derivation and preview skeletons

extension TranscriptRenderIndex.Record {
  fileprivate static func make(
    event: AgentEvent, canonicalByteOffset: UInt64, canonicalByteLength: Int
  ) -> Self {
    var messageID: String?
    var toolCallID: String?
    var parentToolCallID: String?
    var lifecycle = TranscriptRenderIndex.LifecycleFlags()
    var toolName: String?
    var displayLabel: String?
    var displayDetail: String?
    var excerpt: String?
    var payload: JSONValue?
    var checkpoint: TranscriptRenderIndex.Checkpoint?
    var noteActivity: NoteActivity?

    switch event.kind {
    case .sessionStarted:
      lifecycle = .init(isFinished: true)
    case .userText(let chunk), .assistantText(let chunk), .thinking(let chunk):
      messageID = chunk.messageID
      parentToolCallID = chunk.parentToolCallID
      lifecycle = .init(isPartial: chunk.isPartial, isFinished: !chunk.isPartial)
      excerpt = bounded(chunk.text, bytes: TranscriptRenderIndex.maximumPlainTextExcerptBytes)
      payload = .string(chunk.text)
      if !chunk.isPartial {
        checkpoint = .init(kind: .settledMessage, messageID: messageID)
      }
    case .toolCallStarted(let call), .toolCallCompleted(let call):
      toolCallID = call.toolCallID
      parentToolCallID = call.parentToolCallID
      toolName = call.name
      displayLabel = bounded(
        SandboxToolDisplay.label(for: call.name) ?? call.name,
        bytes: TranscriptRenderIndex.maximumDisplayLabelBytes, singleLine: true)
      displayDetail = toolDetail(call).map {
        bounded($0, bytes: TranscriptRenderIndex.maximumDisplayDetailBytes, singleLine: true)
      }
      if case .toolCallCompleted = event.kind {
        lifecycle = .init(isFinished: true)
      }
      payload = call.input
    case .toolCallInputDelta(let delta):
      toolCallID = delta.toolCallID
      lifecycle = .init(isPartial: true)
      excerpt = bounded(
        delta.partialJSON, bytes: TranscriptRenderIndex.maximumPlainTextExcerptBytes)
      payload = .string(delta.partialJSON)
    case .toolResult(let result):
      toolCallID = result.toolCallID
      lifecycle = .init(
        isFinished: true, resultPresent: true, isError: result.isError)
      if let text = result.content.stringValue {
        excerpt = bounded(text, bytes: TranscriptRenderIndex.maximumPlainTextExcerptBytes)
      }
      payload = result.content
    case .fileChange(let change):
      toolCallID = change.toolCallID
      displayLabel = "Edit"
      displayDetail = bounded(
        change.path, bytes: TranscriptRenderIndex.maximumDisplayDetailBytes, singleLine: true)
      lifecycle = .init(isFinished: true)
      payload = .string(change.path)
    case .approvalRequested(let request):
      toolCallID = request.toolCallID
      toolName = request.toolName
      displayLabel = bounded(
        request.title.isEmpty
          ? (SandboxToolDisplay.label(for: request.toolName) ?? request.toolName)
          : request.title,
        bytes: TranscriptRenderIndex.maximumDisplayLabelBytes, singleLine: true)
      displayDetail = toolDetail(
        ToolCall(
          toolCallID: request.toolCallID ?? "approval-\(event.seq)", name: request.toolName,
          input: request.input)
      ).map {
        bounded($0, bytes: TranscriptRenderIndex.maximumDisplayDetailBytes, singleLine: true)
      }
      payload = request.input
    case .approvalResolved:
      lifecycle = .init(isFinished: true)
    case .usage, .rateLimit, .codexUsage:
      lifecycle = .init(isFinished: true, hiddenByDefault: true)
    case .turnCompleted:
      lifecycle = .init(isFinished: true, hiddenByDefault: true)
      checkpoint = .init(kind: .settledTurn)
    case .runFinished(let finished):
      lifecycle = .init(isFinished: true, isError: finished.outcome == .errored)
      excerpt = finished.finalText.map {
        bounded($0, bytes: TranscriptRenderIndex.maximumPlainTextExcerptBytes)
      }
      if let finalText = finished.finalText { payload = .string(finalText) }
      checkpoint = .init(kind: .settledTurn)
    case .error(let error):
      lifecycle = .init(isFinished: true, isError: true)
      excerpt = bounded(error.message, bytes: TranscriptRenderIndex.maximumPlainTextExcerptBytes)
      payload = error.native ?? .string(error.message)
    case .note(let note):
      toolCallID = note.toolCallID
      lifecycle = .init(isFinished: true)
      excerpt = bounded(note.text, bytes: TranscriptRenderIndex.maximumPlainTextExcerptBytes)
      payload = .string(note.text)
      noteActivity = note.activity
    case .raw(let raw):
      lifecycle = .init(isFinished: true, hiddenByDefault: true)
      payload = raw.native
    case .stepStarted, .stepCompleted:
      lifecycle = .init(isFinished: true, hiddenByDefault: true)  // A4 runtime bookkeeping
    }

    return Self(
      sequence: event.seq,
      timestamp: event.at,
      kind: event.kind.tag,
      messageID: messageID,
      toolCallID: toolCallID,
      parentToolCallID: parentToolCallID,
      lifecycle: lifecycle,
      canonicalByteOffset: canonicalByteOffset,
      canonicalByteLength: canonicalByteLength,
      toolName: toolName,
      displayLabel: displayLabel,
      displayDetail: displayDetail,
      plainTextExcerpt: excerpt,
      payloadShape: shape(of: payload, encodedEventBytes: canonicalByteLength),
      presentationRevision: event.seq,
      checkpoint: checkpoint,
      noteActivity: noteActivity)
  }

  fileprivate func skeletonEvent(header: SessionHeader) -> AgentEvent {
    let skeletonKind: AgentEvent.Kind
    switch kind {
    case "userText":
      skeletonKind = .userText(
        TextChunk(
          messageID: messageID ?? "index-\(sequence)",
          text: plainTextExcerpt ?? "", isPartial: lifecycle.isPartial,
          parentToolCallID: parentToolCallID))
    case "assistantText":
      skeletonKind = .assistantText(
        TextChunk(
          messageID: messageID ?? "index-\(sequence)",
          text: plainTextExcerpt ?? "", isPartial: lifecycle.isPartial,
          parentToolCallID: parentToolCallID))
    case "thinking":
      skeletonKind = .thinking(
        TextChunk(
          messageID: messageID ?? "index-\(sequence)",
          text: plainTextExcerpt ?? "", isPartial: lifecycle.isPartial,
          parentToolCallID: parentToolCallID))
    case "toolCallStarted", "toolCallCompleted":
      let call = ToolCall(
        toolCallID: toolCallID ?? "index-\(sequence)",
        name: toolName ?? displayLabel ?? "Tool",
        input: Self.skeletonToolInput(name: toolName, detail: displayDetail),
        parentToolCallID: parentToolCallID)
      skeletonKind = kind == "toolCallCompleted" ? .toolCallCompleted(call) : .toolCallStarted(call)
    case "toolCallInputDelta":
      skeletonKind = .toolCallInputDelta(
        ToolInputDelta(
          toolCallID: toolCallID ?? "index-\(sequence)",
          partialJSON: plainTextExcerpt ?? ""))
    case "toolResult":
      // A nonempty bounded placeholder preserves the collapsed row's has-output affordance.
      skeletonKind = .toolResult(
        ToolResult(
          toolCallID: toolCallID ?? "index-\(sequence)",
          content: .string(plainTextExcerpt ?? "Output available"),
          isError: lifecycle.isError))
    case "error":
      skeletonKind = .error(
        AgentError(
          recoverable: false, message: plainTextExcerpt ?? "Agent error"))
    case "note":
      skeletonKind = .note(
        NoteEvent(
          text: plainTextExcerpt ?? "Activity", toolCallID: toolCallID, activity: noteActivity))
    default:
      // These are normally hidden debug/telemetry events. A raw null preserves ordering and
      // row identity without inventing user-visible semantic fields.
      skeletonKind = .raw(Raw(native: .null))
    }
    return AgentEvent(
      sessionID: header.sessionID, seq: sequence, at: timestamp,
      backend: header.backend, nativeType: nil, kind: skeletonKind)
  }

  fileprivate static func shape(
    of value: JSONValue?, encodedEventBytes: Int
  ) -> TranscriptRenderIndex.PayloadShape {
    let kind: TranscriptRenderIndex.PayloadKind
    let count: Int?
    switch value {
    case nil:
      kind = .none
      count = nil
    case .null:
      kind = .null
      count = nil
    case .bool:
      kind = .bool
      count = nil
    case .number:
      kind = .number
      count = nil
    case .string:
      kind = .string
      count = nil
    case .array(let values):
      kind = .array
      count = values.count
    case .object(let values):
      kind = .object
      count = values.count
    }
    return .init(kind: kind, topLevelCount: count, encodedEventBytes: encodedEventBytes)
  }

  fileprivate static func toolDetail(_ call: ToolCall) -> String? {
    let preferredKeys: [String] =
      switch call.name {
      case "Bash": ["command"]
      case "Read", "Edit", "MultiEdit", "Write": ["file_path"]
      case "NotebookEdit": ["notebook_path"]
      case "Grep", "Glob": ["pattern"]
      case "WebFetch": ["url"]
      case "WebSearch", ToolSearchOutput.toolName: ["query"]
      case "Task", "Agent": ["description", "prompt"]
      case MCPApprovalServer.qualifiedHostExecToolName: ["command"]
      case MCPApprovalServer.qualifiedOrchestraWorkerToolName,
        MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName: ["task", "prompt", "worker_id"]
      case MCPApprovalServer.qualifiedOrchestraPlanToolName: ["plan"]
      case MCPApprovalServer.qualifiedOrchestraSuperviseToolName: ["batch"]
      case MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName: ["reply", "worker_id"]
      case MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName: ["question"]
      case MCPApprovalServer.qualifiedMeshSendMessageToolName: ["topic", "to", "body"]
      case MCPApprovalServer.qualifiedMeshSubscribeTopicToolName: ["topic"]
      case MCPApprovalServer.qualifiedMeshWaitForMessageToolName: ["topic"]
      case MCPApprovalServer.qualifiedMonitorToolName: ["description", "command"]
      default: ["command", "file_path", "path", "query", "pattern", "description", "task"]
      }
    for key in preferredKeys {
      if let summary = scalarSummary(call.input[key]) { return summary }
    }
    return scalarSummary(call.input)
  }

  fileprivate static func scalarSummary(_ value: JSONValue?) -> String? {
    switch value {
    case .string(let string): return string
    case .bool(let bool): return bool ? "true" : "false"
    case .number(let number): return String(number)
    case .null: return "null"
    case .array(let values): return "\(values.count) items"
    case .object(let values): return "\(values.count) fields"
    case nil: return nil
    }
  }

  fileprivate static func skeletonToolInput(name: String?, detail: String?) -> JSONValue {
    guard let detail else { return .object([:]) }
    let key: String =
      switch name {
      case "Bash": "command"
      case "Read", "Edit", "MultiEdit", "Write": "file_path"
      case "NotebookEdit": "notebook_path"
      case "Grep", "Glob": "pattern"
      case "WebFetch": "url"
      case "WebSearch", ToolSearchOutput.toolName: "query"
      case "Task", "Agent": "description"
      case MCPApprovalServer.qualifiedHostExecToolName: "command"
      case MCPApprovalServer.qualifiedOrchestraWorkerToolName,
        MCPApprovalServer.qualifiedLegacyOrchestraWorkerToolName: "task"
      case MCPApprovalServer.qualifiedOrchestraPlanToolName: "plan"
      case MCPApprovalServer.qualifiedOrchestraSuperviseToolName: "batch"
      case MCPApprovalServer.qualifiedOrchestraReplyToWorkerToolName: "reply"
      case MCPApprovalServer.qualifiedOrchestraAskSupervisorToolName: "question"
      case MCPApprovalServer.qualifiedMeshSendMessageToolName: "body"
      case MCPApprovalServer.qualifiedMeshSubscribeTopicToolName,
        MCPApprovalServer.qualifiedMeshWaitForMessageToolName: "topic"
      case MCPApprovalServer.qualifiedMonitorToolName: "description"
      default: "detail"
      }
    return .object([key: .string(detail)])
  }

  fileprivate static func bounded(_ string: String, bytes: Int, singleLine: Bool = false) -> String
  {
    let clipped = String(decoding: string.utf8.prefix(max(0, bytes)), as: UTF8.self)
    guard singleLine else { return clipped }
    return clipped.replacingOccurrences(of: "\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
  }
}

/// The side files a refused open has already been logged for (bounded), so a hostile entry that is
/// read on every page does not write a log line per read.
private final class SideFileRefusalLog: @unchecked Sendable {
  private let lock = NSLock()
  private var logged = Set<String>()

  /// True the first time `key` is seen.
  func firstTime(_ key: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if logged.count >= 512 { logged.removeAll() }
    return logged.insert(key).inserted
  }
}

private let sideFileRefusalLog = SideFileRefusalLog()

/// One log line, once per file, when the app refused to open a side file because the entry at its
/// name is a link, a FIFO, a directory or oversized (see ``SessionFileOpen``). The side file is
/// then not used for that session (the callers treat it as an unopenable optional acceleration);
/// the read paths leave the entry as it is. The appenders may later unlink the entry (never what
/// a link points at) when the side file is invalidated.
private func logSideFileRefusalOnce(
  _ url: URL, operation: String, _ failure: SessionFileOpen.Failure
) {
  guard sideFileRefusalLog.firstTime("\(url.path)|\(operation)") else { return }
  let file = url.lastPathComponent
  let session = String(url.deletingLastPathComponent().lastPathComponent.prefix(8))
  let code = failure.code
  settledLog.error(
    "side_file_refused file=\(file, privacy: .public) session=\(session, privacy: .public) op=\(operation, privacy: .public) errno=\(code)")
}

/// An append-only writer over an *existing* file that holds its descriptor only while it is being
/// written. The derived render-index and settled-history sidecars were each pinning one descriptor
/// per open chat for the life of the session; this lets them release it at their durability point.
///
/// `open` deliberately omits `O_CREAT`: a sidecar that `invalidate`/`invalidateSettledHistory`
/// deleted is never resurrected without its header — the open fails with `ENOENT`, which the
/// callers already treat as "disable the derived file". Creation (with the header) stays with the
/// callers' `SessionFileOpen.writeNewFile` (an exclusive temp file renamed over the name).
/// `O_APPEND` replaces the old `seekToEnd`: nothing else writes these files, so end-of-file is the
/// same position the in-memory offsets track.
///
/// The file's own name is untrusted (a shared container mounts the sessions root read-write), so
/// every open here is ``SessionFileOpen/openExisting(_:_:)``: it does not follow a link at the
/// final name (`O_NOFOLLOW`), does not block on a FIFO and refuses anything but a regular file,
/// so nothing is written through a planted entry at that name (a swapped parent directory is not
/// covered, see ``SessionFileOpen``). This class itself never removes or replaces an entry; its
/// owner (``TranscriptRenderIndexAppender``) invalidates the side file, which unlinks the
/// entry, when an append fails. Every
/// appender is PINNED to the identity (`st_dev`, `st_ino`) of the file it created or adopted, read
/// by `fstat` of a descriptor, and every reopen after a `sync()` compares the reopened
/// descriptor's identity with the pin. An appender with no pin refuses to append at all.
///
/// Owned by a single serial executor (``TranscriptWriter``); not thread-safe.
fileprivate final class AppendOnlyFile {
  let url: URL
  private var descriptor: Int32?
  /// The file this handle was created to extend (see `init(url:pinned:)`, `pin(_:)` and
  /// `pinIdentity()`). Every reopen is checked against it, so a path the sidecar was rebuilt over
  /// (or swapped for another file) is never appended to as if it were the stream the in-memory
  /// offsets describe. Nil only until a pin is recorded: an unpinned file is never appended to.
  private var pinned: Identity?

  /// Device + inode: a rename always lands a new inode while the old one is still linked, so a
  /// replaced file never matches its predecessor.
  typealias Identity = SessionFileOpen.Identity

  /// `append` found a different file at the path than the one pinned (or nothing was pinned).
  struct ReplacedError: Error {}

  init(url: URL, pinned: Identity? = nil) {
    self.url = url
    self.pinned = pinned
  }

  deinit { release() }

  /// Pins the file `writeNewFile` just installed (the identity of the descriptor that wrote it).
  func pin(_ identity: Identity) { pinned = identity }

  /// Adopts the file currently at `url` as the one later appends must extend: opens it read-only
  /// without following a link (`SessionFileOpen.openExisting`) and pins the `fstat` identity of
  /// that descriptor; never a `stat` of the path. A path that is missing, a link, or not a
  /// regular file pins nothing, and an unpinned file refuses every append.
  func pinIdentity() {
    pinned = nil
    guard let descriptor = try? SessionFileOpen.openExisting(url.path, .read) else { return }
    defer { _ = close(descriptor) }
    pinned = SessionFileOpen.identity(ofDescriptor: descriptor)
  }

  /// Appends all of `data`, opening the file first if no descriptor is held.
  func append(_ data: Data) throws {
    let fd = try openIfNeeded()
    try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
      guard var cursor = buffer.baseAddress else { return }
      var remaining = buffer.count
      while remaining > 0 {
        let written = write(fd, cursor, remaining)
        if written < 0 {
          if errno == EINTR { continue }
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        cursor += written
        remaining -= written
      }
    }
  }

  /// `fsync`s the file. fsync acts on the file, not the descriptor, so a fresh descriptor flushes
  /// pages written through an earlier one (Linux and Darwin alike) — the same guarantee as
  /// `FileHandle.synchronize()`, which is a plain `fsync`.
  func sync() throws {
    let fd = try openIfNeeded()
    defer { release() }
    while fsync(fd) < 0 {
      if errno == EINTR { continue }
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
  }

  /// Closes the descriptor if one is held. Idempotent.
  func release() {
    guard let fd = descriptor else { return }
    descriptor = nil
    _ = close(fd)
  }

  private func openIfNeeded() throws -> Int32 {
    if let descriptor { return descriptor }
    // No pin, no write: nothing opens a name this appender did not create or adopt.
    guard let pinned else { throw ReplacedError() }
    let fd: Int32
    do {
      // No link followed, no FIFO blocked on, regular file only (decided by fstat of fd). A
      // refusal is an open failure like the ENOENT of a deleted side file: the caller drops the
      // appender for the session. It is logged once and the entry is left exactly as it is.
      fd = try SessionFileOpen.openExisting(url.path, .append)
    } catch let failure as SessionFileOpen.Failure {
      if failure.isRefusal { logSideFileRefusalOnce(url, operation: "append", failure) }
      throw failure
    }
    // fstat on the descriptor just opened, not a stat of the path: nothing can swap the file
    // between the identity check and the write that follows.
    guard SessionFileOpen.identity(ofDescriptor: fd) == pinned else {
      _ = close(fd)
      throw ReplacedError()
    }
    descriptor = fd
    return fd
  }
}

/// Append-only P5 checkpoint writer. It retains only the current unsettled turn; completed turns
/// are immediately compacted and appended, so memory and disk growth are linear rather than a
/// cumulative-snapshot triangle. A turn that stays open past ``TranscriptRenderIndex/SettledCheckpointPolicy``
/// is checkpointed up to its latest projector seal point and the remainder stays pending.
final class TranscriptSettledHistoryAppender {
  private let url: URL
  /// Opened per write and released straight after: a turn-end chunk is rare, so a descriptor held
  /// open between them would be pure per-chat overhead.
  private let file: AppendOnlyFile
  private let encoder: JSONEncoder
  private let transcriptHeader: SessionHeader
  private let policy: TranscriptRenderIndex.SettledCheckpointPolicy
  private var pending: [(event: AgentEvent, record: TranscriptRenderIndex.Record)] = []
  /// Render-index byte offset immediately after each `pending` record (parallel array): a
  /// mid-turn chunk addresses its tail by the offset after its *last covered* record, not the
  /// newest one.
  private var pendingIndexEnds: [Int] = []
  /// The pending count at which the open turn is next considered for a checkpoint.
  private var nextCheckpointAttemptAt: Int
  private var expectedSequence: UInt64
  private(set) var watermarkSequence: UInt64

  init(
    newHistoryAt url: URL, transcriptHeader: SessionHeader, canonicalHeaderBytes: Int,
    policy: TranscriptRenderIndex.SettledCheckpointPolicy = .standard
  ) throws {
    self.url = url
    self.transcriptHeader = transcriptHeader
    self.policy = policy
    self.nextCheckpointAttemptAt = policy.minimumEvents
    self.encoder = TranscriptRenderIndex.makeEncoder()
    self.expectedSequence = 1
    self.watermarkSequence = 0
    let header = TranscriptRenderIndex.SettledHistoryHeader(
      transcriptID: transcriptHeader.sessionID,
      backend: transcriptHeader.backend,
      revertEpoch: transcriptHeader.revertEpoch ?? 0,
      canonicalHeaderByteLength: UInt64(canonicalHeaderBytes))
    var line = try encoder.encode(header)
    line.append(0x0A)
    // Installed by an exclusive temp file renamed over the name (a link there is replaced, never
    // written through) and pinned to the identity of the descriptor that wrote the header.
    let identity = try SessionFileOpen.writeNewFile(url.path, contents: line, mode: 0o666)
    self.file = AppendOnlyFile(url: url, pinned: identity)
  }

  init?(
    appendingTo transcriptURL: URL,
    validation: TranscriptRenderIndex.Validation,
    initialHistory: [AgentEvent]?,
    policy: TranscriptRenderIndex.SettledCheckpointPolicy = .standard
  ) {
    do {
      let historyURL = TranscriptRenderIndex.settledHistoryURL(for: transcriptURL)
      let reader = TranscriptRenderIndex.Reader(transcriptURL: transcriptURL)
      // Pin the file *before* reading it: a rebuild landing between the read and the pin would
      // otherwise be adopted as the stream this appender extends. Pinned early, the worst case
      // is a false "replaced" that stops checkpointing until the next relaunch.
      let file = AppendOnlyFile(url: historyURL)
      file.pinIdentity()
      let settled = try reader.readSettledHistory(validation: validation)
      self.url = historyURL
      self.file = file
      self.transcriptHeader = validation.transcriptHeader
      self.policy = policy
      self.nextCheckpointAttemptAt = policy.minimumEvents
      self.encoder = TranscriptRenderIndex.makeEncoder()
      self.watermarkSequence = settled?.watermarkSequence ?? 0
      self.expectedSequence = watermarkSequence + 1

      if !FileManager.default.fileExists(atPath: historyURL.path) {
        let header = TranscriptRenderIndex.SettledHistoryHeader(
          transcriptID: validation.header.transcriptID,
          backend: validation.header.backend,
          revertEpoch: validation.header.revertEpoch,
          canonicalHeaderByteLength: validation.header.canonicalHeaderByteLength)
        var line = try encoder.encode(header)
        line.append(0x0A)
        // Exclusive temp file renamed over the name; pinned to the descriptor that wrote it.
        file.pin(try SessionFileOpen.writeNewFile(historyURL.path, contents: line, mode: 0o666))
      }

      // A reconstructed local controller already owns canonical history. Prime the unfinished
      // suffix so its next runFinished can checkpoint across the relaunch boundary. Mirroring
      // callers that do not supply history can continue only when the existing file is exactly
      // settled; otherwise checkpointing safely pauses until a background rebuild.
      if let initialHistory {
        let suffix = initialHistory.filter { $0.seq >= expectedSequence }
        guard suffix.first?.seq == expectedSequence || suffix.isEmpty else {
          throw TranscriptRenderIndex.IndexError.stale(
            "initial settled-history suffix is discontinuous")
        }
        if !suffix.isEmpty {
          let startingOffset: Int
          if let settled {
            startingOffset = settled.renderIndexByteOffset
          } else {
            let indexData = try TranscriptRenderIndex.mapSideFile(
              reader.indexURL, what: "render index")
            guard let headerLF = indexData.firstIndex(of: 0x0A) else {
              throw TranscriptRenderIndex.IndexError.corrupt("missing render-index header")
            }
            startingOffset = indexData.distance(
              from: indexData.startIndex, to: indexData.index(after: headerLF))
          }
          let (records, indexEnds) = try Self.records(
            for: suffix, reader: reader, startingAt: startingOffset)
          self.pending = Array(zip(suffix, records)).map { ($0.0, $0.1) }
          self.pendingIndexEnds = indexEnds
          self.expectedSequence = (suffix.last?.seq ?? watermarkSequence) + 1
        }
      } else if watermarkSequence != validation.lastSequence {
        throw TranscriptRenderIndex.IndexError.stale(
          "uncheckpointed history requires canonical priming")
      }
    } catch {
      return nil
    }
  }

  func consume(
    event: AgentEvent,
    record: TranscriptRenderIndex.Record,
    renderIndexByteEndOffset: Int
  ) throws {
    // Detached: the file was rebuilt under us. Nothing more is appended or retained, and no
    // error is raised — the caller's failure path deletes the sidecar, which here would destroy
    // the rebuilt stream that is the one correct file.
    if detached { return }
    guard event.seq == expectedSequence, record.sequence == event.seq else {
      throw TranscriptRenderIndex.IndexError.stale("settled-history sequence discontinuity")
    }
    pending.append((event, record))
    pendingIndexEnds.append(renderIndexByteEndOffset)
    expectedSequence += 1
    guard case .runFinished = event.kind else {
      try checkpointOpenTurnIfDue()
      return
    }

    let started = ContinuousClock.now
    let turnEvents = pending.count
    let lower = pending.first?.event.seq ?? event.seq
    let canonicalEnd = record.canonicalByteOffset + UInt64(record.canonicalByteLength)
    let compact = TranscriptRenderIndex.compactSettledTurn(
      pending, header: transcriptHeader)
    let chunk = TranscriptRenderIndex.SettledTurn(
      lowerSequence: lower,
      upperSequence: event.seq,
      canonicalByteEndOffset: canonicalEnd,
      renderIndexByteEndOffset: renderIndexByteEndOffset,
      events: compact)
    var line = try encoder.encode(chunk)
    line.append(0x0A)
    guard try appendChunk(line) else { return }
    watermarkSequence = event.seq
    pending.removeAll(keepingCapacity: true)
    pendingIndexEnds.removeAll(keepingCapacity: true)
    nextCheckpointAttemptAt = policy.minimumEvents
    // A long turn that finally closed is the evidence a future incident needs: its size and how
    // long compaction held the writer's executor.
    let elapsed = TranscriptRenderIndex.milliseconds(since: started)
    if turnEvents >= 2_000 || elapsed >= 50 {
      settledLog.notice(
        "settled_checkpoint kind=turn pending=\(turnEvents) covered=\(turnEvents) upper_seq=\(event.seq) bytes=\(line.count) elapsed_ms=\(elapsed)")
    }
  }

  /// Checkpoint the still-open turn when it has run long enough (see
  /// ``TranscriptRenderIndex/SettledCheckpointPolicy``): everything up to the latest point the
  /// incremental projector could seal is compacted into a `midTurn` chunk, and only the
  /// unsealable remainder (open tools, the streaming message, the hold-back at the edge) stays
  /// pending. Both the cheap trigger and the retry spacing keep this off the per-event path.
  private func checkpointOpenTurnIfDue() throws {
    let count = pending.count
    guard count >= nextCheckpointAttemptAt, let first = pending.first, let last = pending.last
    else { return }
    guard count >= policy.maximumEvents
      || last.event.at.timeIntervalSince(first.event.at) >= policy.maximumAge
    else { return }

    let started = ContinuousClock.now
    let seam = IncrementalTranscriptProjection.stableSealCount(of: pending.map(\.event))
    guard seam > 0 else {
      // Pinned (an unfinished tool, a streaming message): scan again after a full window.
      let retryAt = count + policy.retryEvents
      let elapsed = TranscriptRenderIndex.milliseconds(since: started)
      nextCheckpointAttemptAt = retryAt
      settledLog.notice(
        "settled_checkpoint kind=mid_turn_deferred pending=\(count) covered=0 retry_after=\(retryAt) elapsed_ms=\(elapsed)")
      return
    }

    let covered = Array(pending[0..<seam])
    let tailRecord = covered[seam - 1]
    let compact = TranscriptRenderIndex.compactSettledTurn(covered, header: transcriptHeader)
    let chunk = TranscriptRenderIndex.SettledTurn(
      lowerSequence: first.event.seq,
      upperSequence: tailRecord.event.seq,
      canonicalByteEndOffset: tailRecord.record.canonicalByteOffset
        + UInt64(tailRecord.record.canonicalByteLength),
      renderIndexByteEndOffset: pendingIndexEnds[seam - 1],
      events: compact,
      midTurn: true)
    var line = try encoder.encode(chunk)
    line.append(0x0A)
    guard try appendChunk(line) else { return }
    watermarkSequence = tailRecord.event.seq
    pending.removeFirst(seam)
    pendingIndexEnds.removeFirst(seam)
    nextCheckpointAttemptAt = max(policy.minimumEvents, pending.count + policy.retryEvents)
    let upperSequence = chunk.upperSequence
    let compactCount = compact.count
    let bytes = line.count
    let elapsed = TranscriptRenderIndex.milliseconds(since: started)
    settledLog.notice(
      "settled_checkpoint kind=mid_turn pending=\(count) covered=\(seam) upper_seq=\(upperSequence) compact_events=\(compactCount) bytes=\(bytes) elapsed_ms=\(elapsed)")
  }

  func sync() throws {
    if detached { return }
    do {
      try file.sync()
    } catch is AppendOnlyFile.ReplacedError {
      detach()
    }
  }
  func close() throws { file.release() }

  /// True once an append found the settled file replaced since this appender pinned it (a
  /// rebuild atomically swapped it). Chunks written after a rebuilt stream would not continue it,
  /// so the appender stops for the life of the process; the next launch rebuilds as usual.
  private(set) var detached = false

  /// Appends one encoded chunk and releases the descriptor. `false` means the file was replaced:
  /// the appender has detached itself and the chunk was not written.
  private func appendChunk(_ line: Data) throws -> Bool {
    do {
      try file.append(line)
      file.release()
      return true
    } catch is AppendOnlyFile.ReplacedError {
      detach()
      return false
    }
  }

  private func detach() {
    guard !detached else { return }
    detached = true
    file.release()
    pending.removeAll()
    pendingIndexEnds.removeAll()
    let watermark = watermarkSequence
    let expected = expectedSequence
    settledLog.error(
      "settled_checkpoint_detached reason=file_replaced watermark=\(watermark) expected_seq=\(expected)")
  }

  private static func records(
    for events: [AgentEvent], reader: TranscriptRenderIndex.Reader, startingAt offset: Int
  ) throws -> (records: [TranscriptRenderIndex.Record], indexEnds: [Int]) {
    var cursor: Int? = offset
    var records: [TranscriptRenderIndex.Record] = []
    var indexEnds: [Int] = []
    while let current = cursor, records.count < events.count {
      let page = try reader.readForwardBatch(
        startingAtByteOffset: current, maximumRecords: min(256, events.count - records.count),
        maximumEncodedBytes: 512 * 1024)
      records.append(contentsOf: page.records)
      indexEnds.append(contentsOf: page.endByteOffsets)
      cursor = page.nextByteOffset
      if page.records.isEmpty { break }
    }
    guard records.count == events.count, indexEnds.count == records.count else {
      throw TranscriptRenderIndex.IndexError.stale(
        "render-index suffix does not match canonical priming")
    }
    for (event, record) in zip(events, records) {
      guard event.seq == record.sequence, event.kind.tag == record.kind else {
        throw TranscriptRenderIndex.IndexError.stale(
          "render-index suffix is discontinuous")
      }
    }
    return (records, indexEnds)
  }
}

/// Append-only sidecar handle owned exclusively by ``TranscriptWriter``'s serial actor executor.
/// Failures disable/delete the derived index but never turn a successful canonical append into an
/// application error.
final class TranscriptRenderIndexAppender {
  private let transcriptURL: URL
  private let indexURL: URL
  /// Opened by the first `append` after a release and released at `sync()`/`close()`: the
  /// durability point every idle or approval-blocked chat has already passed, so an idle chat
  /// holds no render-index descriptor. Per-event opens would add two syscalls to the hot path.
  private let indexFile: AppendOnlyFile
  private let encoder: JSONEncoder
  private(set) var canonicalOffset: UInt64
  private var indexOffset: Int
  private var settledAppender: TranscriptSettledHistoryAppender?

  init(newTranscriptAt transcriptURL: URL, header: SessionHeader, canonicalHeaderBytes: Int) throws
  {
    self.transcriptURL = transcriptURL
    self.indexURL = TranscriptRenderIndex.url(for: transcriptURL)
    self.encoder = TranscriptRenderIndex.makeEncoder()
    self.canonicalOffset = UInt64(canonicalHeaderBytes)
    self.indexOffset = 0
    self.settledAppender = nil
    let indexHeader = TranscriptRenderIndex.Header(
      transcriptID: header.sessionID, backend: header.backend,
      revertEpoch: header.revertEpoch ?? 0,
      canonicalHeaderByteLength: UInt64(canonicalHeaderBytes))
    var line = try encoder.encode(indexHeader)
    line.append(0x0A)
    // Installed by an exclusive temp file renamed over the name (a link there is replaced, never
    // written through) and pinned to the identity of the descriptor that wrote the header.
    let identity = try SessionFileOpen.writeNewFile(indexURL.path, contents: line, mode: 0o666)
    self.indexOffset = line.count
    self.indexFile = AppendOnlyFile(url: indexURL, pinned: identity)
    if TranscriptRenderIndex.settledHistoryEnabled {
      self.settledAppender = try? TranscriptSettledHistoryAppender(
        newHistoryAt: TranscriptRenderIndex.settledHistoryURL(for: transcriptURL),
        transcriptHeader: header, canonicalHeaderBytes: canonicalHeaderBytes)
    }
  }

  init?(
    appendingTo transcriptURL: URL, expectedLastSequence: UInt64,
    initialHistory: [AgentEvent]? = nil
  ) {
    do {
      let reader = TranscriptRenderIndex.Reader(transcriptURL: transcriptURL)
      let validation = try reader.validate(expectedLastSequence: expectedLastSequence)
      self.transcriptURL = transcriptURL
      self.indexURL = reader.indexURL
      self.encoder = TranscriptRenderIndex.makeEncoder()
      self.canonicalOffset = validation.canonicalFileSize
      // Size and identity from one fstat of one no-follow descriptor (a link, FIFO, directory
      // or oversized file at the name fails the init, which invalidates and leaves the index
      // off); the appender is pinned to that identity.
      let adopted = try SessionFileOpen.inspectRegularFile(reader.indexURL.path)
      guard adopted.size <= UInt64(TranscriptRenderIndex.maximumSideFileBytes) else {
        throw SessionFileOpen.Failure(code: EFBIG)
      }
      self.indexOffset = Int(adopted.size)
      self.settledAppender = nil
      self.indexFile = AppendOnlyFile(url: reader.indexURL, pinned: adopted.identity)
      if TranscriptRenderIndex.settledHistoryEnabled {
        self.settledAppender = TranscriptSettledHistoryAppender(
          appendingTo: transcriptURL, validation: validation,
          initialHistory: initialHistory)
      }
    } catch {
      try? TranscriptRenderIndex.invalidate(for: transcriptURL)
      return nil
    }
  }

  func append(_ event: AgentEvent, canonicalByteLength: Int) throws {
    let record = TranscriptRenderIndex.Record.make(
      event: event, canonicalByteOffset: canonicalOffset,
      canonicalByteLength: canonicalByteLength)
    var line = try encoder.encode(record)
    line.append(0x0A)
    try indexFile.append(line)
    indexOffset += line.count
    if let settledAppender {
      do {
        try settledAppender.consume(
          event: event, record: record, renderIndexByteEndOffset: indexOffset)
      } catch {
        try? settledAppender.close()
        self.settledAppender = nil
        try? TranscriptRenderIndex.invalidateSettledHistory(for: transcriptURL)
        // Never silent: a disabled appender means no checkpoint for the rest of this process,
        // which is exactly how a long session ends up re-projected from event 0.
        let seq = event.seq
        let reason = String(describing: error)
        settledLog.error(
          "settled_checkpoint_disabled seq=\(seq) error=\(reason, privacy: .public)")
      }
    }
    canonicalOffset += UInt64(canonicalByteLength)
  }

  func sync() throws {
    // fsync, then release: the next append reopens lazily.
    try indexFile.sync()
    do {
      try settledAppender?.sync()
    } catch {
      try? settledAppender?.close()
      settledAppender = nil
      try? TranscriptRenderIndex.invalidateSettledHistory(for: transcriptURL)
      let reason = String(describing: error)
      settledLog.error("settled_checkpoint_disabled sync error=\(reason, privacy: .public)")
    }
  }
  func close() throws {
    try? settledAppender?.close()
    settledAppender = nil
    indexFile.release()
  }
}
