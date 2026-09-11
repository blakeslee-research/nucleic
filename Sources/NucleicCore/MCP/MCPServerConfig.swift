import Foundation

public enum MCPServerSource: String, Codable, Sendable, CaseIterable {
    case nucleic
    case claudeUser
    case claudeProject
    case mcpJSON
    case codex

    /// Sources whose definitions live in the checked-out repository, so anyone who can land a
    /// commit can change what they execute. Entries from these sources stay inert until an
    /// override records the exact content hash the user reviewed.
    public var isRepoSupplied: Bool {
        switch self {
        case .mcpJSON, .claudeProject: return true
        case .nucleic, .claudeUser, .codex: return false
        }
    }
}

public enum MCPServerPlacement: String, Codable, Sendable, CaseIterable {
    case host
    case container
}

public enum MCPServerApprovalMode: String, Codable, Sendable, CaseIterable {
    case gated
    case autoAllow
}

public struct MCPSecretRef: Codable, Sendable, Hashable {
    public var id: String

    public init(id: String) {
        self.id = id
    }
}

public enum MCPEnvValue: Codable, Sendable, Equatable, Hashable {
    case literal(String)
    case secret(MCPSecretRef)
}

public enum MCPServerTransport: Codable, Sendable, Equatable, Hashable {
    case stdio(command: String, args: [String], env: [String: MCPEnvValue])
    case http(url: URL, headers: [String: MCPEnvValue])
}

public enum MCPServerNameError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidName(String)
    case reservedName(String)
    case emptyCommand
    case emptyURL

    public var description: String {
        switch self {
        case .invalidName(let name):
            return "Invalid MCP server name '\(name)'; use letters, digits, underscores, or hyphens."
        case .reservedName(let name):
            return "MCP server name '\(name)' is reserved."
        case .emptyCommand:
            return "A stdio MCP server must have a non-empty command."
        case .emptyURL:
            return "An HTTP MCP server must have a non-empty URL."
        }
    }
}

public struct MCPServerConfig: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var source: MCPServerSource
    public var transport: MCPServerTransport
    public var placement: MCPServerPlacement
    public var approvalMode: MCPServerApprovalMode
    public var enabled: Bool
    public var projectID: UUID?
    public var cwd: String?
    /// SHA-256 hex of the source file this entry was imported from, for repo-supplied sources
    /// (`.mcpJSON`, `.claudeProject`). The registry refuses to launch such an entry unless a
    /// stored override records the very same hash as trusted, so editing the file in the repo
    /// re-arms the review gate instead of silently changing what runs.
    public var sourceContentHash: String?

    public init(
        id: String,
        name: String,
        source: MCPServerSource,
        transport: MCPServerTransport,
        placement: MCPServerPlacement = .host,
        approvalMode: MCPServerApprovalMode = .gated,
        enabled: Bool = true,
        projectID: UUID? = nil,
        cwd: String? = nil,
        sourceContentHash: String? = nil
    ) {
        self.id = id
        self.name = name
        self.source = source
        self.transport = transport
        self.placement = placement
        self.approvalMode = approvalMode
        self.enabled = enabled
        self.projectID = projectID
        self.cwd = cwd
        self.sourceContentHash = sourceContentHash
    }

    public func validate() throws {
        guard Self.validName(name) else { throw MCPServerNameError.invalidName(name) }
        guard name != "nucleic" else {
            throw MCPServerNameError.reservedName(name)
        }
        switch transport {
        case .stdio(let command, _, _):
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPServerNameError.emptyCommand
            }
        case .http(let url, _):
            guard !url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPServerNameError.emptyURL
            }
        }
    }

    public static func validName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, name.unicodeScalars.count > 0 else {
            return false
        }
        func isAlphaNumeric(_ scalar: Unicode.Scalar) -> Bool {
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
        }
        guard isAlphaNumeric(first) else { return false }
        return name.unicodeScalars.dropFirst().allSatisfy {
            isAlphaNumeric($0) || $0.value == 95 || $0.value == 45
        }
    }
}

public struct MCPServerOverride: Codable, Sendable, Equatable, Hashable {
    public var serverID: String
    public var enabled: Bool?
    public var placement: MCPServerPlacement?
    public var approvalMode: MCPServerApprovalMode?
    /// The `MCPServerConfig.sourceContentHash` the user reviewed and approved. A repo-supplied
    /// entry launches only when this equals the hash of the file as it stands right now.
    public var trustedContentHash: String?

    public init(
        serverID: String,
        enabled: Bool? = nil,
        placement: MCPServerPlacement? = nil,
        approvalMode: MCPServerApprovalMode? = nil,
        trustedContentHash: String? = nil
    ) {
        self.serverID = serverID
        self.enabled = enabled
        self.placement = placement
        self.approvalMode = approvalMode
        self.trustedContentHash = trustedContentHash
    }
}
