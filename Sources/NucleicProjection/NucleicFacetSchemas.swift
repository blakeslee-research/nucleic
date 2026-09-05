import Foundation
import NucleicProtocol

/// Reverse-DNS namespaces owned or reserved by Nucleic's projection layer.
public enum NucleicFacetNamespace {
    public static let session = "com.nucleic.session"
    public static let project = "com.nucleic.project"
    public static let peer = "com.nucleic.peer"
    public static let projection = "com.nucleic.projection"
    public static let command = "com.nucleic.command"
}

public struct NucleicOrchestraBatchFacet: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String?

    public init(id: String, name: String, purpose: String? = nil) {
        self.id = id
        self.name = name
        self.purpose = purpose
    }

    private enum CodingKeys: String, CodingKey { case id, name, purpose }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        purpose = container.decodeLenient(String.self, forKey: .purpose)
    }
}

public struct NucleicOrchestraSequenceFacet: Sendable, Codable, Equatable {
    public let id: String
    public let name: String
    public let purpose: String?
    public let step: Int
    public let count: Int
    public let dependsOnWorkerID: SessionID?

    public init(
        id: String,
        name: String,
        purpose: String? = nil,
        step: Int,
        count: Int,
        dependsOnWorkerID: SessionID? = nil
    ) {
        self.id = id
        self.name = name
        self.purpose = purpose
        self.step = step
        self.count = count
        self.dependsOnWorkerID = dependsOnWorkerID
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, purpose, step, count, dependsOnWorkerID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        purpose = container.decodeLenient(String.self, forKey: .purpose)
        step = try container.decode(Int.self, forKey: .step)
        count = try container.decode(Int.self, forKey: .count)
        dependsOnWorkerID = container.decodeLenient(SessionID.self, forKey: .dependsOnWorkerID)
    }
}

public struct NucleicContextSwitchOfferFacet: Sendable, Codable, Equatable {
    public let offerID: String
    public let suggestedProjectID: ProjectID?
    public let suggestedProjectName: String?
    public let rationale: String?

    public init(
        offerID: String,
        suggestedProjectID: ProjectID? = nil,
        suggestedProjectName: String? = nil,
        rationale: String? = nil
    ) {
        self.offerID = offerID
        self.suggestedProjectID = suggestedProjectID
        self.suggestedProjectName = suggestedProjectName
        self.rationale = rationale
    }

    private enum CodingKeys: String, CodingKey {
        case offerID, suggestedProjectID, suggestedProjectName, rationale
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        offerID = try container.decode(String.self, forKey: .offerID)
        suggestedProjectID = container.decodeLenient(ProjectID.self, forKey: .suggestedProjectID)
        suggestedProjectName = container.decodeLenient(String.self, forKey: .suggestedProjectName)
        rationale = container.decodeLenient(String.self, forKey: .rationale)
    }
}

public struct NucleicProjectMisrouteFacet: Sendable, Codable, Equatable {
    public let alertID: String
    public let suggestedProjectID: ProjectID?
    public let suggestedProjectName: String?
    public let rationale: String?

    public init(
        alertID: String,
        suggestedProjectID: ProjectID? = nil,
        suggestedProjectName: String? = nil,
        rationale: String? = nil
    ) {
        self.alertID = alertID
        self.suggestedProjectID = suggestedProjectID
        self.suggestedProjectName = suggestedProjectName
        self.rationale = rationale
    }

    private enum CodingKeys: String, CodingKey {
        case alertID, suggestedProjectID, suggestedProjectName, rationale
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        alertID = try container.decode(String.self, forKey: .alertID)
        suggestedProjectID = container.decodeLenient(ProjectID.self, forKey: .suggestedProjectID)
        suggestedProjectName = container.decodeLenient(String.self, forKey: .suggestedProjectName)
        rationale = container.decodeLenient(String.self, forKey: .rationale)
    }
}

public struct NucleicAutoshipPRSuggestionFacet: Sendable, Codable, Equatable {
    public let suggestionID: String
    public let branch: String?
    public let title: String?

    public init(suggestionID: String, branch: String? = nil, title: String? = nil) {
        self.suggestionID = suggestionID
        self.branch = branch
        self.title = title
    }

    private enum CodingKeys: String, CodingKey { case suggestionID, branch, title }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        suggestionID = try container.decode(String.self, forKey: .suggestionID)
        branch = container.decodeLenient(String.self, forKey: .branch)
        title = container.decodeLenient(String.self, forKey: .title)
    }
}

public struct NucleicSessionFacet: Sendable, Codable, Equatable {
    public let version: Int
    public let orchestra: Bool?
    public let orchestraBatch: NucleicOrchestraBatchFacet?
    public let orchestraSequence: NucleicOrchestraSequenceFacet?
    public let autoShip: Bool?
    public let routedLevel: Int?
    public let routedPurpose: String?
    public let autoShipFailed: Bool?
    public let autoShipConflict: Bool?
    public let lastEventWasAutoship: Bool?
    public let contextSwitchOffer: NucleicContextSwitchOfferFacet?
    public let projectMisroute: NucleicProjectMisrouteFacet?
    public let autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet?

    public init(
        version: Int = 1,
        orchestra: Bool? = nil,
        orchestraBatch: NucleicOrchestraBatchFacet? = nil,
        orchestraSequence: NucleicOrchestraSequenceFacet? = nil,
        autoShip: Bool? = nil,
        routedLevel: Int? = nil,
        routedPurpose: String? = nil,
        autoShipFailed: Bool? = nil,
        autoShipConflict: Bool? = nil,
        lastEventWasAutoship: Bool? = nil,
        contextSwitchOffer: NucleicContextSwitchOfferFacet? = nil,
        projectMisroute: NucleicProjectMisrouteFacet? = nil,
        autoshipPRSuggestion: NucleicAutoshipPRSuggestionFacet? = nil
    ) {
        self.version = version
        self.orchestra = orchestra
        self.orchestraBatch = orchestraBatch
        self.orchestraSequence = orchestraSequence
        self.autoShip = autoShip
        self.routedLevel = routedLevel
        self.routedPurpose = routedPurpose
        self.autoShipFailed = autoShipFailed
        self.autoShipConflict = autoShipConflict
        self.lastEventWasAutoship = lastEventWasAutoship
        self.contextSwitchOffer = contextSwitchOffer
        self.projectMisroute = projectMisroute
        self.autoshipPRSuggestion = autoshipPRSuggestion
    }

    private enum CodingKeys: String, CodingKey {
        case version, orchestra, orchestraBatch, orchestraSequence, autoShip
        case routedLevel, routedPurpose, autoShipFailed, autoShipConflict, lastEventWasAutoship
        case contextSwitchOffer, projectMisroute, autoshipPRSuggestion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        orchestra = container.decodeLenient(Bool.self, forKey: .orchestra)
        orchestraBatch = container.decodeLenient(
            NucleicOrchestraBatchFacet.self, forKey: .orchestraBatch)
        orchestraSequence = container.decodeLenient(
            NucleicOrchestraSequenceFacet.self, forKey: .orchestraSequence)
        autoShip = container.decodeLenient(Bool.self, forKey: .autoShip)
        routedLevel = container.decodeLenient(Int.self, forKey: .routedLevel)
        routedPurpose = container.decodeLenient(String.self, forKey: .routedPurpose)
        autoShipFailed = container.decodeLenient(Bool.self, forKey: .autoShipFailed)
        autoShipConflict = container.decodeLenient(Bool.self, forKey: .autoShipConflict)
        lastEventWasAutoship = container.decodeLenient(Bool.self, forKey: .lastEventWasAutoship)
        contextSwitchOffer = container.decodeLenient(
            NucleicContextSwitchOfferFacet.self, forKey: .contextSwitchOffer)
        projectMisroute = container.decodeLenient(
            NucleicProjectMisrouteFacet.self, forKey: .projectMisroute)
        autoshipPRSuggestion = container.decodeLenient(
            NucleicAutoshipPRSuggestionFacet.self, forKey: .autoshipPRSuggestion)
    }
}

public struct NucleicNvrsionTrunkFacet: Sendable, Codable, Equatable {
    public let branch: String
    public let baseBranch: String
    public let hasPendingChanges: Bool
    public let integrationFailure: String?

    public init(
        branch: String,
        baseBranch: String,
        hasPendingChanges: Bool,
        integrationFailure: String? = nil
    ) {
        self.branch = branch
        self.baseBranch = baseBranch
        self.hasPendingChanges = hasPendingChanges
        self.integrationFailure = integrationFailure
    }

    private enum CodingKeys: String, CodingKey {
        case branch, baseBranch, hasPendingChanges, integrationFailure
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        branch = try container.decode(String.self, forKey: .branch)
        baseBranch = try container.decode(String.self, forKey: .baseBranch)
        hasPendingChanges = try container.decode(Bool.self, forKey: .hasPendingChanges)
        integrationFailure = container.decodeLenient(String.self, forKey: .integrationFailure)
    }
}

public struct NucleicBuildRunFacet: Sendable, Codable, Equatable {
    public let buildAvailable: Bool?
    public let runAvailable: Bool?

    public init(buildAvailable: Bool? = nil, runAvailable: Bool? = nil) {
        self.buildAvailable = buildAvailable
        self.runAvailable = runAvailable
    }

    private enum CodingKeys: String, CodingKey {
        case buildAvailable, runAvailable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        buildAvailable = container.decodeLenient(Bool.self, forKey: .buildAvailable)
        runAvailable = container.decodeLenient(Bool.self, forKey: .runAvailable)
    }
}

public struct NucleicProjectFacet: Sendable, Codable, Equatable {
    public let version: Int
    public let isNucleicControlled: Bool?
    public let nvrsionActive: Bool?
    public let nvrsionTrunk: NucleicNvrsionTrunkFacet?
    public let knowledgeGraphAvailable: Bool?
    public let buildRun: NucleicBuildRunFacet?
    public let autoShipBranch: String?

    public init(
        version: Int = 1,
        isNucleicControlled: Bool? = nil,
        nvrsionActive: Bool? = nil,
        nvrsionTrunk: NucleicNvrsionTrunkFacet? = nil,
        knowledgeGraphAvailable: Bool? = nil,
        buildRun: NucleicBuildRunFacet? = nil,
        autoShipBranch: String? = nil
    ) {
        self.version = version
        self.isNucleicControlled = isNucleicControlled
        self.nvrsionActive = nvrsionActive
        self.nvrsionTrunk = nvrsionTrunk
        self.knowledgeGraphAvailable = knowledgeGraphAvailable
        self.buildRun = buildRun
        self.autoShipBranch = autoShipBranch
    }

    private enum CodingKeys: String, CodingKey {
        case version, isNucleicControlled, nvrsionActive, nvrsionTrunk
        case knowledgeGraphAvailable, buildRun, autoShipBranch
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        isNucleicControlled = container.decodeLenient(Bool.self, forKey: .isNucleicControlled)
        nvrsionActive = container.decodeLenient(Bool.self, forKey: .nvrsionActive)
        nvrsionTrunk = container.decodeLenient(NucleicNvrsionTrunkFacet.self, forKey: .nvrsionTrunk)
        knowledgeGraphAvailable = container.decodeLenient(
            Bool.self, forKey: .knowledgeGraphAvailable)
        buildRun = container.decodeLenient(NucleicBuildRunFacet.self, forKey: .buildRun)
        autoShipBranch = container.decodeLenient(String.self, forKey: .autoShipBranch)
    }
}

extension KeyedDecodingContainer {
    fileprivate func decodeLenient<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }
}
