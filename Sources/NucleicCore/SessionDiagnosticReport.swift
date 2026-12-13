import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaProtocol
import HydrangeaCore

/// A point-in-time, agent-consumable capture of one session. Unlike ``ConversationExport``,
/// this is a versioned data model rather than a rendered view: receiving automation can decode
/// every event and state field without scraping Markdown, while the exact transcript artifacts
/// remain available for corruption/provider forensics.
public struct SessionDiagnosticReport: Sendable, Codable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let capturedAt: Date
    public let session: Session
    public let project: Project?
    public let application: ApplicationState
    public let controller: ControllerState
    public let transcript: TranscriptState
    public let workingTree: WorkingTreeState
    public let captureIssues: [CaptureIssue]

    public init(
        schemaVersion: Int = currentSchemaVersion,
        capturedAt: Date,
        session: Session,
        project: Project?,
        application: ApplicationState,
        controller: ControllerState,
        transcript: TranscriptState,
        workingTree: WorkingTreeState,
        captureIssues: [CaptureIssue] = []
    ) {
        self.schemaVersion = schemaVersion
        self.capturedAt = capturedAt
        self.session = session
        self.project = project
        self.application = application
        self.controller = controller
        self.transcript = transcript
        self.workingTree = workingTree
        self.captureIssues = captureIssues
    }
}

extension SessionDiagnosticReport {
    /// Relevant app-wide state that does not live in the transcript. Deliberately excludes the
    /// anonymous heartbeat install ID, device/mesh identity, credentials, preferences, and data
    /// belonging to other sessions.
    public struct ApplicationState: Sendable, Codable, Equatable {
        public let lastError: String?
        public let lastErrorBelongsToSession: Bool
        public let lastErrorIsBenign: Bool
        public let sessionOwnedLocally: Bool

        public init(
            lastError: String?,
            lastErrorBelongsToSession: Bool,
            lastErrorIsBenign: Bool,
            sessionOwnedLocally: Bool
        ) {
            self.lastError = lastError
            self.lastErrorBelongsToSession = lastErrorBelongsToSession
            self.lastErrorIsBenign = lastErrorIsBenign
            self.sessionOwnedLocally = sessionOwnedLocally
        }
    }

    /// Transient actor state is important for failures that do not yet have a terminal event.
    public struct ControllerState: Sendable, Codable, Equatable {
        public let pendingApprovals: [ApprovalRequest]
        public let activeProcessStalls: [ProcessStallNote]
        public let isBetweenTurns: Bool
        public let userTurnCount: UInt64

        public init(
            pendingApprovals: [ApprovalRequest],
            activeProcessStalls: [ProcessStallNote],
            isBetweenTurns: Bool,
            userTurnCount: UInt64
        ) {
            self.pendingApprovals = pendingApprovals
            self.activeProcessStalls = activeProcessStalls
            self.isBetweenTurns = isBetweenTurns
            self.userTurnCount = userTurnCount
        }
    }

    public struct TranscriptState: Sendable, Codable, Equatable {
        /// Parsed line-zero header, when the canonical file was readable.
        public let header: SessionHeader?
        /// The controller's complete normalized event history, including events hidden or folded
        /// by the visible transcript UI.
        public let normalizedEvents: [AgentEvent]
        /// Exact canonical JSONL bytes decoded as UTF-8. This duplicates normalized events on
        /// purpose: it preserves the on-disk framing/header for diagnosing persistence damage.
        public let canonicalJSONL: TextArtifact?
        /// Exact provider-owned transcript (currently Claude JSONL), drawn only from the same
        /// narrow allowlist used by session transfer. Backend homes, auth, and caches are excluded.
        public let providerNativeJSONL: TextArtifact?

        public init(
            header: SessionHeader?,
            normalizedEvents: [AgentEvent],
            canonicalJSONL: TextArtifact?,
            providerNativeJSONL: TextArtifact?
        ) {
            self.header = header
            self.normalizedEvents = normalizedEvents
            self.canonicalJSONL = canonicalJSONL
            self.providerNativeJSONL = providerNativeJSONL
        }
    }

    public struct TextArtifact: Sendable, Codable, Equatable {
        public let path: String
        public let mediaType: String
        public let byteCount: Int
        public let modifiedAt: Date?
        public let contents: String

        public init(
            path: String,
            mediaType: String = "application/x-ndjson",
            byteCount: Int,
            modifiedAt: Date?,
            contents: String
        ) {
            self.path = path
            self.mediaType = mediaType
            self.byteCount = byteCount
            self.modifiedAt = modifiedAt
            self.contents = contents
        }

        /// The largest transcript a report will carry.
        public static let maximumBytes = 1 << 30

        /// JSONL is required to be UTF-8. Refusing an invalid file keeps replacement characters
        /// from masquerading as exact forensic bytes; the caller records the failure explicitly.
        ///
        /// A session's transcript sits in a directory an agent's container can write, so the read
        /// opens the file without following a link or blocking on a FIFO, accepts only a regular
        /// file, and refuses one over ``maximumBytes``: a refusal throws a `CocoaError` the caller
        /// records as an issue, exactly as for a missing file.
        public static func read(from url: URL) throws -> Self {
            let data: Data
            do {
                data = try SessionFileOpen.mapRegularFile(url.path, limit: maximumBytes)
            } catch let failure as SessionFileOpen.Failure {
                let code: CocoaError.Code =
                    failure.isMissing
                    ? .fileReadNoSuchFile
                    : failure.isTooLarge ? .fileReadTooLarge : .fileReadUnknown
                throw CocoaError(
                    code,
                    userInfo: [
                        NSFilePathErrorKey: url.path,
                        NSUnderlyingErrorKey: NSError(
                            domain: NSPOSIXErrorDomain, code: Int(failure.code)),
                    ])
            }
            guard let contents = String(data: data, encoding: .utf8) else {
                throw CocoaError(
                    .fileReadInapplicableStringEncoding,
                    userInfo: [NSFilePathErrorKey: url.path])
            }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            return Self(
                path: url.path,
                byteCount: data.count,
                modifiedAt: values?.contentModificationDate,
                contents: contents)
        }
    }

    public struct WorkingTreeState: Sendable, Codable, Equatable {
        public enum CaptureStatus: String, Sendable, Codable {
            case captured
            case notApplicable
            case failed
        }

        public let status: CaptureStatus
        public let stat: DiffStat?
        public let files: [FileDiff]
        /// Complete unified patch, including synthesized additions for untracked text files.
        public let patch: String?
        public let unavailableReason: String?

        public init(
            status: CaptureStatus,
            stat: DiffStat? = nil,
            files: [FileDiff] = [],
            patch: String? = nil,
            unavailableReason: String? = nil
        ) {
            self.status = status
            self.stat = stat
            self.files = files
            self.patch = patch
            self.unavailableReason = unavailableReason
        }

        public init(diff: Diff) {
            self.init(status: .captured, stat: diff.stat, files: diff.files, patch: diff.patch)
        }
    }

    /// Failures are data, not omissions: the receiving agent can tell which context was absent
    /// and why, and avoid treating an empty component as evidence that nothing happened.
    public struct CaptureIssue: Sendable, Codable, Equatable {
        public let component: String
        public let message: String

        public init(component: String, message: String) {
            self.component = component
            self.message = message
        }
    }
}
