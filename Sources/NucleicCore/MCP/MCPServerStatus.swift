import Foundation

public struct MCPServerStatus: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable {
        case idle
        case starting
        case running
        case failed
        case stopped
        case missingRuntime
    }

    public var id: String
    public var serverID: String
    public var name: String
    public var placement: MCPServerPlacement
    public var state: State
    public var pid: Int32?
    public var startedAt: Date?
    public var lastError: String?
    public var toolCount: Int?
    public var attachedSessionIDs: [UUID]
    public var containerName: String?
    /// The restart budget for this server has been spent, so it will not be brought back up
    /// automatically until something explicitly restarts it.
    public var restartsExhausted: Bool

    public init(
        id: String,
        serverID: String,
        name: String,
        placement: MCPServerPlacement,
        state: State = .idle,
        pid: Int32? = nil,
        startedAt: Date? = nil,
        lastError: String? = nil,
        toolCount: Int? = nil,
        attachedSessionIDs: [UUID] = [],
        containerName: String? = nil,
        restartsExhausted: Bool = false
    ) {
        self.id = id
        self.serverID = serverID
        self.name = name
        self.placement = placement
        self.state = state
        self.pid = pid
        self.startedAt = startedAt
        self.lastError = lastError
        self.toolCount = toolCount
        self.attachedSessionIDs = attachedSessionIDs
        self.containerName = containerName
        self.restartsExhausted = restartsExhausted
    }

    // Decoded by hand only so a status encoded before `restartsExhausted` existed — by an older
    // peer on the mesh, or from a stored control-panel snapshot — still decodes.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        serverID = try container.decode(String.self, forKey: .serverID)
        name = try container.decode(String.self, forKey: .name)
        placement = try container.decode(MCPServerPlacement.self, forKey: .placement)
        state = try container.decode(State.self, forKey: .state)
        pid = try container.decodeIfPresent(Int32.self, forKey: .pid)
        startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        toolCount = try container.decodeIfPresent(Int.self, forKey: .toolCount)
        attachedSessionIDs = try container.decodeIfPresent(
            [UUID].self, forKey: .attachedSessionIDs) ?? []
        containerName = try container.decodeIfPresent(String.self, forKey: .containerName)
        restartsExhausted = try container.decodeIfPresent(
            Bool.self, forKey: .restartsExhausted) ?? false
    }
}
