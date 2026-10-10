import Foundation
import HydrangeaCore

/// The app's live render index, adapting the internal `TranscriptRenderIndexAppender` /
/// `TranscriptRenderIndex` to the portable port ``TranscriptRenderIndexPort``. The port exists so
/// the transcript codec can live in `HydrangeaCore` (HYDRANGEA_SDK_DESIGN §5.5) while the derived
/// index — offsets, settled history, checkpoints — stays app-side. This file is monorepo-only and
/// has no package twin.
struct LiveTranscriptRenderIndexPort: TranscriptRenderIndexPort {
    func makeAppender(
        forNewTranscriptAt url: URL, header: SessionHeader, canonicalHeaderBytes: Int
    ) -> (any TranscriptRenderIndexAppending)? {
        try? TranscriptRenderIndexAppender(
            newTranscriptAt: url, header: header, canonicalHeaderBytes: canonicalHeaderBytes)
    }

    func makeAppender(
        appendingTo url: URL, expectedLastSequence: UInt64, initialHistory: [AgentEvent]?
    ) -> (any TranscriptRenderIndexAppending)? {
        TranscriptRenderIndexAppender(
            appendingTo: url, expectedLastSequence: expectedLastSequence,
            initialHistory: initialHistory)
    }

    func invalidate(for url: URL) throws {
        try TranscriptRenderIndex.invalidate(for: url)
    }

    func rebuild(transcriptURL: URL, events: [AgentEvent]) throws {
        try TranscriptRenderIndex.rebuild(transcriptURL: transcriptURL, events: events)
    }
}

extension TranscriptRenderIndexAppender: TranscriptRenderIndexAppending {}

extension TranscriptWriter {
    /// App construction of an owned transcript — always wires the derived render index.
    /// Mirror writes deliberately do NOT use this (a mirror has no render index), which is why
    /// the plain initializers stay public.
    public static func appOwned(url: URL, header: SessionHeader) throws -> TranscriptWriter {
        try TranscriptWriter(
            url: url, header: header, renderIndex: LiveTranscriptRenderIndexPort())
    }

    /// App reopen of an owned transcript — see ``appOwned(url:header:)``.
    public static func appOwned(
        appendingTo url: URL, lastSeq: UInt64, initialHistory: [AgentEvent]? = nil
    ) throws -> TranscriptWriter {
        try TranscriptWriter(
            appendingTo: url, lastSeq: lastSeq, initialHistory: initialHistory,
            renderIndex: LiveTranscriptRenderIndexPort())
    }
}
