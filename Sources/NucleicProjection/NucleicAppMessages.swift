import Foundation
import HydrangeaProtocol

public enum NucleicCommandDestination: Sendable, Equatable, Hashable {
    case host(hostID: String)
    case project(NucleicProjectionProjectKey)
    case session(NucleicProjectionSessionKey)

    public var hostID: String {
        switch self {
        case .host(let hostID): hostID
        case .project(let key): key.hostID
        case .session(let key): key.hostID
        }
    }
}

public enum NucleicBuildRunKind: String, Sendable, Codable, Equatable {
    case build
    case run
}

public enum NucleicAutoshipPRSuggestionAction: String, Sendable, Codable, Equatable {
    case openPullRequest
    case dismiss
    case doNotSuggestAgain
}

public enum NucleicContextSwitchAction: String, Sendable, Codable, Equatable {
    case accept
    case dismiss
    case doNotSuggestAgain
    /// Retry a failed handover with the local digest. Needs
    /// ``NucleicCommandsFacet/contextSwitchControls``.
    case useDigest
    /// Stop a handover that is still preparing. Needs
    /// ``NucleicCommandsFacet/contextSwitchControls``.
    case cancel
}

public enum NucleicProjectMisrouteAction: String, Sendable, Codable, Equatable {
    case restartInSuggestedProject
    case dismiss
    case doNotSuggestAgain
}

/// What the Open Pull Request sheet collected, carried to the owner so a PR opened from another
/// device is the one its user wrote rather than the owner's defaults. Needs
/// ``NucleicCommandsFacet/pullRequestDraft``.
public struct NucleicPullRequestDraft: Sendable, Codable, Equatable {
    public let title: String
    public let body: String
    /// Nil means the owner's own default base for the chat.
    public let base: String?
    public let draft: Bool

    public init(title: String, body: String, base: String? = nil, draft: Bool = false) {
        self.title = title
        self.body = body
        self.base = base
        self.draft = draft
    }

    /// Blank fields mean "the owner's default", the same as the Mac's own sheet passing nil.
    public var titleOrNil: String? { Self.trimmedNonBlank(title) }
    /// The body keeps its own whitespace — only an all-blank body falls back.
    public var bodyOrNil: String? { Self.trimmedNonBlank(body) == nil ? nil : body }
    public var baseOrNil: String? { base.flatMap(Self.trimmedNonBlank) }

    private static func trimmedNonBlank(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The completion message an owner answers a successful pull-request open with — human-readable
/// on a phone, and parseable by a Mac's sheet so it can offer the opened PR.
public enum NucleicPullRequestOpened {
    private static let prefix = "Opened "

    public static func message(for url: URL) -> String { prefix + url.absoluteString }

    /// The pull request's URL, when `message` is an owner's open confirmation.
    public static func url(from message: String?) -> URL? {
        guard let message, message.hasPrefix(prefix) else { return nil }
        let rest = message.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rest), url.scheme != nil else { return nil }
        return url
    }

    /// The PR number from a `…/pull/<number>` URL.
    public static func number(from url: URL) -> Int? {
        let parts = url.pathComponents
        guard let index = parts.lastIndex(of: "pull"), index + 1 < parts.count else { return nil }
        return Int(parts[index + 1])
    }
}

public enum NucleicAppCommand: Sendable, Codable, Equatable {
    case acknowledgeAutoShipAlarm(session: NucleicProjectionSessionKey)
    case promoteTrunk(project: NucleicProjectionProjectKey)
    case promoteSession(session: NucleicProjectionSessionKey)
    case openPullRequest(
        session: NucleicProjectionSessionKey, pullRequest: NucleicPullRequestDraft? = nil)
    case buildRun(project: NucleicProjectionProjectKey, kind: NucleicBuildRunKind)
    case autoshipPRSuggestion(
        session: NucleicProjectionSessionKey,
        suggestionID: String,
        action: NucleicAutoshipPRSuggestionAction,
        pullRequest: NucleicPullRequestDraft? = nil)
    /// `pendingDraft` is the asking device's composer text, carried on `accept` and `useDigest`
    /// so it becomes the new engine's first message exactly as it would on the owner.
    case contextSwitch(
        session: NucleicProjectionSessionKey,
        offerID: String,
        action: NucleicContextSwitchAction,
        pendingDraft: String? = nil)
    /// `carryChanges` nil keeps the owner's default (carry whenever there is something to carry).
    case projectMisroute(
        session: NucleicProjectionSessionKey,
        alertID: String,
        action: NucleicProjectMisrouteAction,
        carryChanges: Bool? = nil)
    case note(session: NucleicProjectionSessionKey, text: String, icon: String?)
    case export(session: NucleicProjectionSessionKey)
    case diagnosticReport(session: NucleicProjectionSessionKey)
    /// Hand-mark an awaiting-input chat Done. Needs ``NucleicCommandsFacet/markSessionDone``.
    case markSessionDone(session: NucleicProjectionSessionKey)
    /// Turn a chat's fast mode on or off from its next turn. Needs ``NucleicCommandsFacet/fastMode``.
    case setFastMode(session: NucleicProjectionSessionKey, enabled: Bool)

    public var destination: NucleicCommandDestination {
        switch self {
        case .promoteTrunk(let project), .buildRun(let project, _): .project(project)
        case .acknowledgeAutoShipAlarm(let session),
             .promoteSession(let session),
             .openPullRequest(let session, _),
             .autoshipPRSuggestion(let session, _, _, _),
             .contextSwitch(let session, _, _, _),
             .projectMisroute(let session, _, _, _),
             .note(let session, _, _),
             .export(let session),
             .diagnosticReport(let session),
             .markSessionDone(let session),
             .setFastMode(let session, _):
            .session(session)
        }
    }

    private enum CodingKeys: String, CodingKey { case type, payload }
    private enum PayloadKeys: String, CodingKey {
        case session, project, kind, action, text, icon, suggestionID, offerID, alertID
        case pullRequest, pendingDraft, carryChanges, enabled
    }
    private enum Tag: String, Codable {
        case acknowledgeAutoShipAlarm
        case promoteTrunk
        case promoteSession
        case openPullRequest
        case buildRun
        case autoshipPRSuggestion
        case contextSwitch
        case projectMisroute
        case note
        case export
        case diagnosticReport
        case markSessionDone
        case setFastMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tag = try container.decode(Tag.self, forKey: .type)
        let payload = try container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        switch tag {
        case .acknowledgeAutoShipAlarm:
            self = .acknowledgeAutoShipAlarm(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session))
        case .promoteTrunk:
            self = .promoteTrunk(
                project: try payload.decode(NucleicProjectionProjectKey.self, forKey: .project))
        case .promoteSession:
            self = .promoteSession(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session))
        case .openPullRequest:
            self = .openPullRequest(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                pullRequest: try payload.decodeIfPresent(
                    NucleicPullRequestDraft.self, forKey: .pullRequest))
        case .buildRun:
            self = .buildRun(
                project: try payload.decode(NucleicProjectionProjectKey.self, forKey: .project),
                kind: try payload.decode(NucleicBuildRunKind.self, forKey: .kind))
        case .autoshipPRSuggestion:
            self = .autoshipPRSuggestion(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                suggestionID: try payload.decode(String.self, forKey: .suggestionID),
                action: try payload.decode(
                    NucleicAutoshipPRSuggestionAction.self, forKey: .action),
                pullRequest: try payload.decodeIfPresent(
                    NucleicPullRequestDraft.self, forKey: .pullRequest))
        case .contextSwitch:
            self = .contextSwitch(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                offerID: try payload.decode(String.self, forKey: .offerID),
                action: try payload.decode(NucleicContextSwitchAction.self, forKey: .action),
                pendingDraft: try payload.decodeIfPresent(String.self, forKey: .pendingDraft))
        case .projectMisroute:
            self = .projectMisroute(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                alertID: try payload.decode(String.self, forKey: .alertID),
                action: try payload.decode(NucleicProjectMisrouteAction.self, forKey: .action),
                carryChanges: try payload.decodeIfPresent(Bool.self, forKey: .carryChanges))
        case .note:
            self = .note(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                text: try payload.decode(String.self, forKey: .text),
                icon: try payload.decodeIfPresent(String.self, forKey: .icon))
        case .export:
            self = .export(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session))
        case .diagnosticReport:
            self = .diagnosticReport(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session))
        case .markSessionDone:
            self = .markSessionDone(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session))
        case .setFastMode:
            self = .setFastMode(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                enabled: try payload.decode(Bool.self, forKey: .enabled))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let tag: Tag
        switch self {
        case .acknowledgeAutoShipAlarm: tag = .acknowledgeAutoShipAlarm
        case .promoteTrunk: tag = .promoteTrunk
        case .promoteSession: tag = .promoteSession
        case .openPullRequest: tag = .openPullRequest
        case .buildRun: tag = .buildRun
        case .autoshipPRSuggestion: tag = .autoshipPRSuggestion
        case .contextSwitch: tag = .contextSwitch
        case .projectMisroute: tag = .projectMisroute
        case .note: tag = .note
        case .export: tag = .export
        case .diagnosticReport: tag = .diagnosticReport
        case .markSessionDone: tag = .markSessionDone
        case .setFastMode: tag = .setFastMode
        }
        try container.encode(tag, forKey: .type)
        var payload = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        switch self {
        case .acknowledgeAutoShipAlarm(let session),
             .promoteSession(let session),
             .export(let session),
             .diagnosticReport(let session),
             .markSessionDone(let session):
            try payload.encode(session, forKey: .session)
        case .setFastMode(let session, let enabled):
            try payload.encode(session, forKey: .session)
            try payload.encode(enabled, forKey: .enabled)
        case .openPullRequest(let session, let pullRequest):
            try payload.encode(session, forKey: .session)
            try payload.encodeIfPresent(pullRequest, forKey: .pullRequest)
        case .promoteTrunk(let project):
            try payload.encode(project, forKey: .project)
        case .buildRun(let project, let kind):
            try payload.encode(project, forKey: .project)
            try payload.encode(kind, forKey: .kind)
        case .autoshipPRSuggestion(let session, let suggestionID, let action, let pullRequest):
            try payload.encode(session, forKey: .session)
            try payload.encode(suggestionID, forKey: .suggestionID)
            try payload.encode(action, forKey: .action)
            try payload.encodeIfPresent(pullRequest, forKey: .pullRequest)
        case .contextSwitch(let session, let offerID, let action, let pendingDraft):
            try payload.encode(session, forKey: .session)
            try payload.encode(offerID, forKey: .offerID)
            try payload.encode(action, forKey: .action)
            try payload.encodeIfPresent(pendingDraft, forKey: .pendingDraft)
        case .projectMisroute(let session, let alertID, let action, let carryChanges):
            try payload.encode(session, forKey: .session)
            try payload.encode(alertID, forKey: .alertID)
            try payload.encode(action, forKey: .action)
            try payload.encodeIfPresent(carryChanges, forKey: .carryChanges)
        case .note(let session, let text, let icon):
            try payload.encode(session, forKey: .session)
            try payload.encode(text, forKey: .text)
            try payload.encodeIfPresent(icon, forKey: .icon)
        }
    }
}

public struct NucleicAppRequest: Sendable, Codable, Equatable {
    public let version: Int
    public let requestID: String
    public let command: NucleicAppCommand

    public init(version: Int = 1, requestID: String, command: NucleicAppCommand) {
        self.version = version
        self.requestID = requestID
        self.command = command
    }

    public init(jsonValue: JSONValue) throws {
        self = try ProtocolJSON.makeDecoder().decode(Self.self, from: jsonValue.encodedData())
    }

    public func jsonValue() throws -> JSONValue {
        try JSONValue(parsing: ProtocolJSON.makeEncoder().encode(self))
    }
}

public struct NucleicAppArtifact: Sendable, Codable, Equatable {
    public let artifactID: String
    public let name: String
    public let kind: String
    public let byteCount: Int64?
    public let expiresAt: Date?

    public init(
        artifactID: String,
        name: String,
        kind: String,
        byteCount: Int64? = nil,
        expiresAt: Date? = nil
    ) {
        self.artifactID = artifactID
        self.name = name
        self.kind = kind
        self.byteCount = byteCount
        self.expiresAt = expiresAt
    }
}

public enum NucleicAppEventKind: Sendable, Codable, Equatable {
    case accepted
    case completed(message: String?, artifact: NucleicAppArtifact?)
    case failed(message: String)
    case projectionInvalidated
    /// Advisory and uncorrelated: how far the sending host is through reproducing `projectID` (the
    /// *asking* Mac's ID for it) so a dispatched chat can start. `fraction` is 0...1. A viewer that
    /// predates this case fails to decode it and drops it, which leaves its bar indeterminate.
    case materializationProgress(projectID: ProjectID, fraction: Double)

    private enum CodingKeys: String, CodingKey { case type, payload }
    private enum PayloadKeys: String, CodingKey { case message, artifact, projectID, fraction }
    private enum Tag: String, Codable {
        case accepted, completed, failed, projectionInvalidated, materializationProgress
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Tag.self, forKey: .type) {
        case .accepted:
            self = .accepted
        case .completed:
            let payload = try container.nestedContainer(
                keyedBy: PayloadKeys.self, forKey: .payload)
            self = .completed(
                message: try payload.decodeIfPresent(String.self, forKey: .message),
                artifact: try payload.decodeIfPresent(NucleicAppArtifact.self, forKey: .artifact))
        case .failed:
            let payload = try container.nestedContainer(
                keyedBy: PayloadKeys.self, forKey: .payload)
            self = .failed(message: try payload.decode(String.self, forKey: .message))
        case .projectionInvalidated:
            self = .projectionInvalidated
        case .materializationProgress:
            let payload = try container.nestedContainer(
                keyedBy: PayloadKeys.self, forKey: .payload)
            self = .materializationProgress(
                projectID: try payload.decode(ProjectID.self, forKey: .projectID),
                fraction: try payload.decode(Double.self, forKey: .fraction))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .accepted:
            try container.encode(Tag.accepted, forKey: .type)
            _ = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        case .completed(let message, let artifact):
            try container.encode(Tag.completed, forKey: .type)
            var payload = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try payload.encodeIfPresent(message, forKey: .message)
            try payload.encodeIfPresent(artifact, forKey: .artifact)
        case .failed(let message):
            try container.encode(Tag.failed, forKey: .type)
            var payload = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try payload.encode(message, forKey: .message)
        case .projectionInvalidated:
            try container.encode(Tag.projectionInvalidated, forKey: .type)
            _ = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        case .materializationProgress(let projectID, let fraction):
            try container.encode(Tag.materializationProgress, forKey: .type)
            var payload = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try payload.encode(projectID, forKey: .projectID)
            try payload.encode(fraction, forKey: .fraction)
        }
    }
}

public struct NucleicAppEvent: Sendable, Codable, Equatable {
    public let version: Int
    public let requestID: String?
    public let event: NucleicAppEventKind

    public init(version: Int = 1, requestID: String? = nil, event: NucleicAppEventKind) {
        self.version = version
        self.requestID = requestID
        self.event = event
    }

    public init(jsonValue: JSONValue) throws {
        self = try ProtocolJSON.makeDecoder().decode(Self.self, from: jsonValue.encodedData())
    }

    public func jsonValue() throws -> JSONValue {
        try JSONValue(parsing: ProtocolJSON.makeEncoder().encode(self))
    }
}
