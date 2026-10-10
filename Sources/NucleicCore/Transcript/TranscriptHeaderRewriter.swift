import Foundation
import HydrangeaProtocol
import HydrangeaCore

/// Rewrites the header (line 0) of an existing transcript file in place, preserving every event
/// line after it. Used by a session-transfer import to point the header at the destination's
/// recomputed worktree / native-transcript paths (mesh P5), and to drop `backendSessionID` when
/// memory-carry falls back to fresh context. The event bytes are copied verbatim so the file's
/// content — apart from line 0 — is byte-identical to what was received.
public enum TranscriptHeaderRewriter {
    /// Replace line 0 of the file at `url` with `header` (re-encoded with the canonical
    /// `TranscriptWriter` config so hashes stay reproducible), keeping all following lines.
    public static func rewrite(at url: URL, to header: SessionHeader) throws {
        let existing = try Data(contentsOf: url)
        // Everything after the first newline is the event body — preserved verbatim.
        let body: Data = existing.firstIndex(of: 0x0A)
            .map { existing.subdata(in: existing.index(after: $0)..<existing.endIndex) } ?? Data()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var out = try encoder.encode(header)
        out.append(0x0A)
        out.append(body)
        try out.write(to: url, options: .atomic)
        // Header length and identity participate in sidecar validation. Removing this derived file
        // is cheap and prevents an equal-size rewrite from accidentally preserving stale metadata.
        try? TranscriptRenderIndex.invalidate(for: url)
    }

    /// Build the destination header from a received one: keep the identity fields (version,
    /// sessionID, backend, model, createdAt, revertEpoch — the new owner must *continue* the
    /// revert counter, not restart it, or every existing mirror would read as diverged), point
    /// `worktree`/`nativeTranscriptPath` at the destination's recomputed paths, and set
    /// `backendSessionID` (nil ⇒ fresh-context fallback).
    public static func destinationHeader(
        from source: SessionHeader, worktree: WorktreePath,
        nativeTranscriptPath: String?, backendSessionID: String?
    ) -> SessionHeader {
        SessionHeader(
            version: source.version,
            sessionID: source.sessionID,
            backend: source.backend,
            backendSessionID: backendSessionID,
            worktree: worktree,
            model: source.model,
            nativeTranscriptPath: nativeTranscriptPath,
            createdAt: source.createdAt,
            revertEpoch: source.revertEpoch)
    }
}
