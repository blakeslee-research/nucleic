import Foundation
import HydrangeaProtocol

/// Classifies one canonical transcript line without ever failing the whole history (incident S1,
/// D7). A transcript written by a newer build, torn by a crash mid-append, or carrying one damaged
/// line used to throw out of `TranscriptReader.read()`, and every hydrate site turned that into an
/// empty history — which a later revert then wrote back over the file. Every disk reader now goes
/// through this classifier: the valid lines survive, unknown or drifted records are kept
/// losslessly as `raw`, and only bytes that hold no event at all are reported and skipped.
///
/// Disk only. The decoder sets ``AgentEvent/tolerateUnknownKindsKey``; wire decoders never use
/// this type, so a peer still refuses a kind it cannot understand (`EventBatch` stays strict).
public struct TranscriptLineDecoder {
    public enum Line: Sendable, Equatable {
        /// A canonical event.
        case event(AgentEvent)
        /// The envelope decoded but the kind did not (a tag this build predates, or a payload that
        /// drifted): kept as `raw` carrying the whole line, at the line's own seq.
        case unknownKind(AgentEvent)
        /// The line does not decode as a whole, but a complete event was glued onto torn bytes
        /// (the writer appended after a crash cut the previous line short). Canonical lines always
        /// begin `{"at":` (sorted keys), so the event is the suffix starting at the last such
        /// marker that decodes; `discardedPrefix` torn bytes come before it.
        case recovered(AgentEvent, discardedPrefix: Int)
        /// Nothing in the line decodes as an event.
        case corrupt(reason: String)

        /// The event this line contributes to history; nil for a corrupt line.
        public var event: AgentEvent? {
            switch self {
            case .event(let event), .unknownKind(let event), .recovered(let event, _): event
            case .corrupt: nil
            }
        }
    }

    /// The marker every canonical event line starts with (`.sortedKeys`: `at` sorts first).
    static let eventStart = Data(#"{"at":"#.utf8)
    /// Bounds the glued-event search on a pathological line; each attempt is one decode.
    static let maximumRecoveryAttempts = 32

    private let decoder: JSONDecoder
    private let plainDecoder = JSONDecoder()
    private let unknownTag: UnknownTag

    public init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let unknownTag = UnknownTag()
        let note: @Sendable (String) -> Void = { unknownTag.value = $0 }
        decoder.userInfo[AgentEvent.tolerateUnknownKindsKey] = note
        self.decoder = decoder
        self.unknownTag = unknownTag
    }

    /// Line 0. Throws when it does not decode.
    public func decodeHeader(_ line: Data) throws -> SessionHeader {
        try decoder.decode(SessionHeader.self, from: line)
    }

    /// One event line, without its LF (a trailing CR is the caller's to strip).
    public func classify(_ line: Data) -> Line {
        let whole: Line
        switch decode(line) {
        case .success(let line): return line
        case .failure(let error): whole = .corrupt(reason: Self.reason(error))
        }
        var upper = line.endIndex
        var attempts = 0
        while attempts < Self.maximumRecoveryAttempts,
              let marker = line.range(of: Self.eventStart, options: .backwards, in: line.startIndex..<upper),
              marker.lowerBound > line.startIndex
        {
            attempts += 1
            if case .success(let suffix) = decode(Data(line[marker.lowerBound...])),
               let event = suffix.event
            {
                return .recovered(event, discardedPrefix: line.distance(from: line.startIndex, to: marker.lowerBound))
            }
            upper = marker.lowerBound
        }
        return whole
    }

    private func decode(_ bytes: Data) -> Result<Line, Error> {
        unknownTag.value = nil
        do {
            let event = try decoder.decode(AgentEvent.self, from: bytes)
            guard unknownTag.value != nil else { return .success(.event(event)) }
            let native = try plainDecoder.decode(JSONValue.self, from: bytes)
            return .success(.unknownKind(event.replacingKind(.raw(Raw(native: native)))))
        } catch {
            // A known tag whose payload no longer decodes (schema drift, a hand edit) still has a
            // seq and a timestamp: keep the whole line as `raw` rather than dropping a record.
            guard let envelope = try? decoder.decode(Envelope.self, from: bytes),
                  let native = try? plainDecoder.decode(JSONValue.self, from: bytes)
            else { return .failure(error) }
            return .success(.unknownKind(AgentEvent(
                sessionID: envelope.sessionID, seq: envelope.seq, at: envelope.at,
                backend: envelope.backend, nativeType: envelope.nativeType,
                kind: .raw(Raw(native: native)))))
        }
    }

    /// A short, log-safe reason for a decode failure.
    public static func reason(_ error: any Error) -> String {
        let text: String
        switch error as? DecodingError {
        case .dataCorrupted(let context)?:
            text = context.debugDescription
        case .keyNotFound(let key, let context)?:
            text = "missing key \(key.stringValue) at \(path(context))"
        case .typeMismatch(_, let context)?, .valueNotFound(_, let context)?:
            text = "\(context.debugDescription) at \(path(context))"
        default:
            text = String(describing: error)
        }
        return String(text.prefix(200))
    }

    private static func path(_ context: DecodingError.Context) -> String {
        let keys = context.codingPath.map(\.stringValue)
        return keys.isEmpty ? "top level" : keys.joined(separator: ".")
    }

    /// The fields every `AgentEvent` line carries outside its kind (synthesized key names).
    private struct Envelope: Decodable {
        let sessionID: SessionID
        let seq: UInt64
        let at: Date
        let backend: BackendID
        let nativeType: String?
        let kind: JSONValue
    }

    /// Set by `Kind.init(from:)` when it meets an unknown tag; read right after each decode on
    /// the decoding thread, so the box never sees two decodes at once.
    private final class UnknownTag: @unchecked Sendable {
        var value: String?
    }
}
