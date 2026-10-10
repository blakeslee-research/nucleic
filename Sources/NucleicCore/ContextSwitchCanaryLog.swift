import Foundation
import HydrangeaProtocol

/// One privacy-bounded record that Context Switch would have surfaced while its global toggle was
/// off. Prompt/reply text is intentionally absent; the canary needs only the resolved situation and
/// classifier provenance to judge false-offer rates.
public struct ContextSwitchCanaryEvent: Identifiable, Sendable, Codable, Equatable {
    public enum Trigger: String, Sendable, Codable { case draft, turnEnd }

    public let id: UUID
    public let at: Date
    public let sessionID: String
    public let trigger: Trigger
    public let fromPurpose: String
    public let toPurpose: String
    public let level: Int
    public let model: String
    public let effort: String
    public let confidence: String
    public let source: String
    public let reason: String

    public init(offer: ContextSwitchOffer, at: Date = Date()) {
        id = UUID()
        self.at = at
        sessionID = offer.sessionID.rawValue
        trigger = switch offer.trigger {
        case .draft: .draft
        case .turnEnd: .turnEnd
        }
        fromPurpose = offer.fromPurpose.rawValue
        toPurpose = offer.toPurpose.rawValue
        level = offer.level.rawValue
        model = offer.resolution.model
        effort = offer.resolution.effort
        confidence = offer.verdict.confidence.rawValue
        source = offer.verdict.source.rawValue
        reason = offer.verdict.reason
    }
}

/// Rolling JSON-lines canary log under Nucleic's local logs directory. Writes are serialized away
/// from the main actor and failures are non-fatal; detection must never affect chat execution.
public enum ContextSwitchCanaryLog {
    public static var logFileURL: URL {
        NucleicPaths.logsDirectory.appendingPathComponent("ContextSwitchCanary.jsonl")
    }

    private static let queue = DispatchQueue(
        label: "com.nucleic.context-switch-canary", qos: .utility)
    private static let rotateBytes = 1_000_000

    public static func append(_ event: ContextSwitchCanaryEvent) {
        queue.async { write(event) }
    }

    /// Load the newest well-formed records for the Settings review surface. A partial final write
    /// or older malformed line is skipped independently rather than hiding the rest of the log.
    public static func recentEvents(limit: Int = 50) -> [ContextSwitchCanaryEvent] {
        queue.sync {
            guard limit > 0, let data = try? Data(contentsOf: logFileURL), !data.isEmpty else {
                return []
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return String(decoding: data, as: UTF8.self)
                .split(separator: "\n")
                .suffix(limit)
                .compactMap { try? decoder.decode(
                    ContextSwitchCanaryEvent.self, from: Data($0.utf8)) }
        }
    }

    private static func write(_ event: ContextSwitchCanaryEvent) {
        let fm = FileManager.default
        let directory = NucleicPaths.logsDirectory
        let url = logFileURL
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size]) as? Int,
           size > rotateBytes
        {
            let previous = directory.appendingPathComponent("ContextSwitchCanary.previous.jsonl")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: url, to: previous)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(event) else { return }
        data.append(0x0A)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}
