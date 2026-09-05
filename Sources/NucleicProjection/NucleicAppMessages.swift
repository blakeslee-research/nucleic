import Foundation
import NucleicProtocol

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
}

public enum NucleicProjectMisrouteAction: String, Sendable, Codable, Equatable {
    case restartInSuggestedProject
    case dismiss
    case doNotSuggestAgain
}

public enum NucleicAppCommand: Sendable, Codable, Equatable {
    case acknowledgeAutoShipAlarm(session: NucleicProjectionSessionKey)
    case promoteTrunk(project: NucleicProjectionProjectKey)
    case promoteSession(session: NucleicProjectionSessionKey)
    case openPullRequest(session: NucleicProjectionSessionKey)
    case buildRun(project: NucleicProjectionProjectKey, kind: NucleicBuildRunKind)
    case autoshipPRSuggestion(
        session: NucleicProjectionSessionKey,
        suggestionID: String,
        action: NucleicAutoshipPRSuggestionAction)
    case contextSwitch(
        session: NucleicProjectionSessionKey,
        offerID: String,
        action: NucleicContextSwitchAction)
    case projectMisroute(
        session: NucleicProjectionSessionKey,
        alertID: String,
        action: NucleicProjectMisrouteAction)
    case note(session: NucleicProjectionSessionKey, text: String, icon: String?)
    case export(session: NucleicProjectionSessionKey)
    case diagnosticReport(session: NucleicProjectionSessionKey)

    public var destination: NucleicCommandDestination {
        switch self {
        case .promoteTrunk(let project), .buildRun(let project, _): .project(project)
        case .acknowledgeAutoShipAlarm(let session),
             .promoteSession(let session),
             .openPullRequest(let session),
             .autoshipPRSuggestion(let session, _, _),
             .contextSwitch(let session, _, _),
             .projectMisroute(let session, _, _),
             .note(let session, _, _),
             .export(let session),
             .diagnosticReport(let session):
            .session(session)
        }
    }

    private enum CodingKeys: String, CodingKey { case type, payload }
    private enum PayloadKeys: String, CodingKey {
        case session, project, kind, action, text, icon, suggestionID, offerID, alertID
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
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session))
        case .buildRun:
            self = .buildRun(
                project: try payload.decode(NucleicProjectionProjectKey.self, forKey: .project),
                kind: try payload.decode(NucleicBuildRunKind.self, forKey: .kind))
        case .autoshipPRSuggestion:
            self = .autoshipPRSuggestion(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                suggestionID: try payload.decode(String.self, forKey: .suggestionID),
                action: try payload.decode(
                    NucleicAutoshipPRSuggestionAction.self, forKey: .action))
        case .contextSwitch:
            self = .contextSwitch(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                offerID: try payload.decode(String.self, forKey: .offerID),
                action: try payload.decode(NucleicContextSwitchAction.self, forKey: .action))
        case .projectMisroute:
            self = .projectMisroute(
                session: try payload.decode(NucleicProjectionSessionKey.self, forKey: .session),
                alertID: try payload.decode(String.self, forKey: .alertID),
                action: try payload.decode(NucleicProjectMisrouteAction.self, forKey: .action))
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
        }
        try container.encode(tag, forKey: .type)
        var payload = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        switch self {
        case .acknowledgeAutoShipAlarm(let session),
             .promoteSession(let session),
             .openPullRequest(let session),
             .export(let session),
             .diagnosticReport(let session):
            try payload.encode(session, forKey: .session)
        case .promoteTrunk(let project):
            try payload.encode(project, forKey: .project)
        case .buildRun(let project, let kind):
            try payload.encode(project, forKey: .project)
            try payload.encode(kind, forKey: .kind)
        case .autoshipPRSuggestion(let session, let suggestionID, let action):
            try payload.encode(session, forKey: .session)
            try payload.encode(suggestionID, forKey: .suggestionID)
            try payload.encode(action, forKey: .action)
        case .contextSwitch(let session, let offerID, let action):
            try payload.encode(session, forKey: .session)
            try payload.encode(offerID, forKey: .offerID)
            try payload.encode(action, forKey: .action)
        case .projectMisroute(let session, let alertID, let action):
            try payload.encode(session, forKey: .session)
            try payload.encode(alertID, forKey: .alertID)
            try payload.encode(action, forKey: .action)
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

    private enum CodingKeys: String, CodingKey { case type, payload }
    private enum PayloadKeys: String, CodingKey { case message, artifact }
    private enum Tag: String, Codable { case accepted, completed, failed, projectionInvalidated }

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
