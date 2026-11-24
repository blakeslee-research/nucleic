import Foundation
#if canImport(os)
import os
#endif

/// The launch repair for session rows stranded by a Chat Storage move (or a restore onto another
/// user name): see ``SessionTranscriptPathRepair``. `loadSessions` runs it before it reads the rows
/// it hydrates, so every reader after it — hydration, the integrity scan, transfer, export — sees
/// the path where the files are. It runs at every launch and is idempotent (a repaired row is under
/// the registered root, which the store's candidate query leaves out), so the mid-run `loadSessions`
/// calls (revert, undo) re-run it harmlessly.
///
/// Launch cost: the store returns only the rows outside the registered root (none on an ordinary
/// launch, which then does nothing else: no file check, no log line). The file checks for those
/// rows run off the main actor and are raced against ``sessionPathRepairPlanningDeadline``: a hung
/// network mount cannot hold the sidebar back, and a plan that arrives late is dropped unapplied.
///
/// Every rebase is first appended to ``sessionPathRepairJournalName`` in the data root (old and new
/// paths, so a wrong rebase can be undone by hand), synced, and only then written to the database;
/// no journal, no rebase.
extension AppStore {
    #if canImport(os)
    nonisolated private static let sessionPathRepairLog = Logger(
        subsystem: "com.nucleic", category: "session-storage")
    #endif

    nonisolated static func noteSessionTranscriptPathRepair(_ line: String) {
        #if canImport(os)
        sessionPathRepairLog.notice("\(line, privacy: .public)")
        #else
        NSLog("%@", line)
        #endif
    }

    /// How long launch waits for the planner's file checks before it goes on without a repair
    /// (the next launch tries again).
    nonisolated static let sessionPathRepairPlanningDeadline: Duration = .seconds(2)

    /// The record of every rebase, one JSON object per line, in the data root (which no container
    /// can write, unlike the sessions root).
    nonisolated static let sessionPathRepairJournalName = "session-path-repair.jsonl"

    /// One line of the journal. Field names are the on-disk keys.
    struct SessionPathRepairJournalEntry: Codable, Sendable, Equatable {
        var sessionID: String
        var oldTranscriptPath: String
        var newTranscriptPath: String
        var oldNativeTranscriptPath: String?
        var newNativeTranscriptPath: String?
        var at: Date
    }

    /// What one repair pass did, as counts only (nothing here may identify a chat).
    struct SessionTranscriptPathRepairOutcome: Sendable, Equatable {
        /// Rows the store returned as lying outside the registered root.
        var candidates = 0
        var plan = SessionTranscriptPathRepair.Plan()
        /// Rows the compare-and-set actually changed (fewer than planned if a row moved on).
        var rebased = 0
        /// The file checks did not finish before the deadline: nothing was written.
        var timedOut = false
        /// Set when the rows could not be loaded, the journal or the write failed: the error's
        /// type only.
        var failure: String?

        /// Whether anything lay outside the registered root that is worth a line. False on the
        /// ordinary launch, which then logs nothing.
        var examinedAnything: Bool {
            !plan.rebases.isEmpty || plan.currentRootMissing || failure != nil || timedOut
                || plan.leftAlone.contains { entry in
                    entry.value > 0 && entry.key != .underCurrentRoot && entry.key != .tombstone
                        && entry.key != .placeholder
                }
        }

        var logLine: String {
            if timedOut {
                return "Session storage path repair: skipped, the file checks for \(candidates) "
                    + "chat\(candidates == 1 ? "" : "s") outside the registered root did not finish "
                    + "within the deadline; nothing written, the next launch tries again"
            }
            if let failure, plan.rebases.isEmpty {
                return "Session storage path repair: skipped (\(failure))"
            }
            if let failure {
                return "Session storage path repair: skipped, \(plan.rebases.count) planned "
                    + "rebase\(plan.rebases.count == 1 ? "" : "s") not written (\(failure))"
            }
            var line = "Session storage path repair: \(rebased) of \(plan.rebases.count) planned "
                + "chat\(plan.rebases.count == 1 ? "" : "s") rebased onto the registered root "
                + "(\(plan.nativeRebased) native transcript path\(plan.nativeRebased == 1 ? "" : "s"))"
            if plan.currentRootMissing { line += "; the registered root is absent" }
            let skipped = plan.leftAlone.filter { $0.value > 0 }.sorted { $0.key < $1.key }
                .map { "\($0.value) \($0.key.rawValue)" }
            if !skipped.isEmpty { line += "; left alone: " + skipped.joined(separator: ", ") }
            return line
        }
    }

    /// Rebase rows that name a moved-away sessions root onto `storageLocations.sessions`. Skipped
    /// entirely in a read-only data root (an older or newer build's root must not be written).
    func repairRelocatedSessionTranscriptPaths() async {
        guard !dataRootVerdict.isReadOnly else { return }
        let outcome = await Self.repairSessionTranscriptPaths(
            in: database, sessionsRoot: storageLocations.sessions,
            dataRoot: storageLocations.dataRoot)
        if outcome.examinedAnything { Self.noteSessionTranscriptPathRepair(outcome.logLine) }
    }

    /// The pass itself, free of `AppStore` state so tests can drive it over a real store and tree.
    /// `exists`, `deadline` and `journal` are injected for tests; `deadline` returns when the
    /// planner's time is up (it is cancelled once the plan is in).
    nonisolated static func repairSessionTranscriptPaths(
        in database: any SessionMetadataStore, sessionsRoot: URL, dataRoot: URL,
        exists: @escaping @Sendable (String) -> Bool = {
            SessionTranscriptPathRepair.entryExists(atPath: $0)
        },
        deadline: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: AppStore.sessionPathRepairPlanningDeadline)
        },
        journal: @Sendable ([SessionTranscriptPathRepair.Rebase], URL) throws -> Void = {
            try AppStore.appendSessionPathRepairJournal($0, to: $1, at: Date())
        }
    ) async -> SessionTranscriptPathRepairOutcome {
        var outcome = SessionTranscriptPathRepairOutcome()
        let rows: [SessionTranscriptPathRepair.Row]
        do {
            rows = try await database.loadSessionTranscriptPathRepairCandidates(outside: sessionsRoot)
        } catch {
            outcome.failure = "could not load sessions: \(type(of: error))"
            return outcome
        }
        guard !rows.isEmpty else { return outcome }
        outcome.candidates = rows.count

        switch await planWithinDeadline(
            rows, sessionsRoot: sessionsRoot, exists: exists, deadline: deadline)
        {
        case .timedOut:
            outcome.timedOut = true
            return outcome
        case .planned(let plan):
            outcome.plan = plan
        }
        guard !outcome.plan.rebases.isEmpty else { return outcome }

        do {
            try journal(
                outcome.plan.rebases,
                dataRoot.appendingPathComponent(sessionPathRepairJournalName, isDirectory: false))
        } catch {
            outcome.failure = "could not write the repair journal: \(type(of: error))"
            return outcome
        }
        do {
            outcome.rebased = try await database.rebaseSessionTranscriptPaths(outcome.plan.rebases)
        } catch {
            outcome.failure = "could not write: \(type(of: error))"
        }
        return outcome
    }

    enum SessionPathRepairPlanning: Sendable, Equatable {
        case planned(SessionTranscriptPathRepair.Plan)
        case timedOut
    }

    /// Runs the planner on a global dispatch queue (a blocked `lstat` must hold neither the main
    /// actor nor a cooperative-pool thread) and races it against `deadline`. The first to finish
    /// settles the race; the other's answer is ignored, so a plan that arrives after the deadline
    /// is never applied. The planner itself cannot be interrupted: on a hung mount its thread
    /// stays blocked until the file system answers, and its result is then dropped.
    nonisolated static func planWithinDeadline(
        _ rows: [SessionTranscriptPathRepair.Row], sessionsRoot: URL,
        exists: @escaping @Sendable (String) -> Bool,
        deadline: @escaping @Sendable () async -> Void
    ) async -> SessionPathRepairPlanning {
        let race = SessionPathRepairRace()
        DispatchQueue.global(qos: .userInitiated).async {
            race.settle(.planned(
                SessionTranscriptPathRepair.plan(rows, sessionsRoot: sessionsRoot, exists: exists)))
        }
        let timer = Task.detached(priority: .userInitiated) {
            await deadline()
            race.settle(.timedOut)
        }
        let result = await race.value()
        timer.cancel()
        return result
    }

    /// Append one line per rebase to `url`, created owner-only (0600), and sync it before
    /// returning, so the old values are on disk before any row changes. A torn last line from an
    /// earlier pass is closed first, so each record starts on its own line.
    nonisolated static func appendSessionPathRepairJournal(
        _ rebases: [SessionTranscriptPathRepair.Rebase], to url: URL, at date: Date
    ) throws {
        guard !rebases.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for rebase in rebases {
            data.append(try encoder.encode(SessionPathRepairJournalEntry(
                sessionID: rebase.sessionID.rawValue,
                oldTranscriptPath: rebase.storedTranscriptPath,
                newTranscriptPath: rebase.transcriptPath,
                oldNativeTranscriptPath: rebase.storedNativeTranscriptPath,
                newNativeTranscriptPath: rebase.nativeTranscriptPath, at: date)))
            data.append(0x0A)
        }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(
                atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            else { throw CocoaError(.fileWriteUnknown) }
        }
        let handle = try FileHandle(forUpdating: url)
        do {
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([0x0A]) { data.insert(0x0A, at: 0) }
                _ = try handle.seekToEnd()
            }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }
}

/// A one-shot rendezvous for ``AppStore/planWithinDeadline(_:sessionsRoot:exists:deadline:)``:
/// the first `settle` wins, whether it comes before or after the waiter arrives; later ones are
/// dropped.
private final class SessionPathRepairRace: @unchecked Sendable {
    private let lock = NSLock()
    private var settled: AppStore.SessionPathRepairPlanning?
    private var waiter: CheckedContinuation<AppStore.SessionPathRepairPlanning, Never>?

    func settle(_ result: AppStore.SessionPathRepairPlanning) {
        let resume: CheckedContinuation<AppStore.SessionPathRepairPlanning, Never>? =
            lock.withLock {
                guard settled == nil else { return nil }
                settled = result
                defer { waiter = nil }
                return waiter
            }
        resume?.resume(returning: result)
    }

    func value() async -> AppStore.SessionPathRepairPlanning {
        await withCheckedContinuation { continuation in
            let already: AppStore.SessionPathRepairPlanning? = lock.withLock {
                if let settled { return settled }
                waiter = continuation
                return nil
            }
            if let already { continuation.resume(returning: already) }
        }
    }
}
