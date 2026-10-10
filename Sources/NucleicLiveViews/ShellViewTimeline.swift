import Foundation
import HydrangeaProtocol

/// A decoded `com.nucleic.view.shell` frame.
public enum ShellViewFrame: Sendable, Equatable {
    case snapshot(ShellViewSnapshot)
    case delta(ShellViewDelta)
    /// A kind this build doesn't read, or a frame that didn't decode. Skipped, not fatal.
    case ignored

    /// Unpack and decode `frame`. Pure, so a viewer runs it off the main actor.
    public init(_ frame: LiveViewFrame) {
        guard let unpacked = try? LiveViewBlobCodec.unpack(body: frame.body, blob: frame.blob)
        else {
            self = .ignored
            return
        }
        switch unpacked.kind {
        case ShellViewSnapshot.kind:
            self = (try? LiveViewBlobCodec.decode(ShellViewSnapshot.self, from: unpacked))
                .map(Self.snapshot) ?? .ignored
        case ShellViewDelta.kind:
            self = (try? LiveViewBlobCodec.decode(ShellViewDelta.self, from: unpacked))
                .map(Self.delta) ?? .ignored
        default:
            self = .ignored
        }
    }
}

/// A viewer's copy of one shell view, folded from its frames in wire types
/// (docs/REMOTE_LIVE_VIEWS.md §6.1). The iPhone renders straight from this; the Mac maps rows into
/// its own `HydrashellEvent`s instead so the local panel reads either source unchanged.
public struct ShellViewTimeline: Sendable, Equatable {
    /// Rows the viewer keeps: the tail it asked for.
    public let capacity: Int
    public private(set) var environments: [ShellViewEnvironment] = []
    public private(set) var shells: [String] = []
    /// Oldest first, at most `capacity`.
    public private(set) var rows: [ShellViewRow] = []
    /// Lifetime per-kind counts on the owner, absolute.
    public private(set) var totals: [String: Int] = [:]
    /// The epoch the rows are numbered under; nil before the first snapshot.
    public private(set) var epoch: String?
    /// Rows the owner skipped while this viewer was streaming, since the last snapshot.
    public private(set) var skipped = 0
    /// Rows at or below this seq are hidden (Clear). The owner's log is the owner's to clear.
    public private(set) var clearedThrough: UInt64?

    private var indexBySeq: [UInt64: Int] = [:]

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    /// Rows Clear hasn't hidden, oldest first.
    public var visibleRows: [ShellViewRow] {
        guard let clearedThrough else { return rows }
        return rows.filter { $0.seq > clearedThrough }
    }

    public var total: Int { totals.values.reduce(0, +) }

    public func environment(of row: ShellViewRow) -> ShellViewEnvironment? {
        environments.indices.contains(row.environment) ? environments[row.environment] : nil
    }

    public func shell(of row: ShellViewRow) -> String {
        shells.indices.contains(row.shell) ? shells[row.shell] : ""
    }

    public func row(seq: UInt64) -> ShellViewRow? {
        indexBySeq[seq].map { rows[$0] }
    }

    /// Fold one frame. Returns whether anything changed; a delta from another epoch is dropped
    /// (the snapshot that renumbers the rows is always sent first).
    @discardableResult
    public mutating func apply(_ frame: ShellViewFrame, epoch: String) -> Bool {
        switch frame {
        case .snapshot(let snapshot):
            if self.epoch != epoch { clearedThrough = nil }
            self.epoch = epoch
            environments = snapshot.environments
            shells = snapshot.shells
            totals = snapshot.totals
            skipped = 0
            rows = Array(snapshot.rows.suffix(capacity))
            reindex()
            return true
        case .delta(let delta):
            guard self.epoch == epoch else { return false }
            environments += delta.newEnvironments
            shells += delta.newShells
            if let newTotals = delta.totals { totals = newTotals }
            if let gap = delta.gap { skipped += gap.count }
            var appended = false
            for row in delta.upserts {
                if let index = indexBySeq[row.seq] {
                    rows[index] = row
                } else {
                    rows.append(row)
                    indexBySeq[row.seq] = rows.count - 1
                    appended = true
                }
            }
            if appended, rows.count > capacity {
                rows.removeFirst(rows.count - capacity)
                reindex()
            }
            return true
        case .ignored:
            return false
        }
    }

    /// Hide every row seen so far.
    public mutating func clear() {
        if let newest = rows.last?.seq { clearedThrough = newest }
    }

    /// Put a fetched whole preview on `seq`, if it is still the same launch's row.
    public mutating func setPreview(_ preview: String, seq: UInt64, epoch: String) {
        guard epoch == self.epoch, let index = indexBySeq[seq] else { return }
        rows[index].previewHead = preview
        rows[index].previewMore = false
    }

    private mutating func reindex() {
        indexBySeq = Dictionary(
            rows.enumerated().map { ($0.element.seq, $0.offset) }, uniquingKeysWith: { $1 })
    }
}
