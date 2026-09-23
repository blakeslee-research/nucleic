import Foundation

public struct MCPContainerServerReport: Sendable, Equatable {
    public var name: String
    /// The registry id of the server this report is about. Optional because a report can be
    /// produced from a bare name (a harness-side observation), in which case the board synthesizes
    /// a `name:`-prefixed id so the value still reads as a server identity rather than a name.
    public var serverID: String?
    public var state: MCPServerStatus.State
    public var error: String?

    public init(
        name: String,
        serverID: String? = nil,
        state: MCPServerStatus.State,
        error: String? = nil
    ) {
        self.name = name
        self.serverID = serverID
        self.state = state
        self.error = error
    }
}

public actor MCPContainerStatusBoard {
    public static let shared = MCPContainerStatusBoard()

    private struct Key: Hashable {
        var sessionID: UUID
        var name: String
    }

    private struct Entry {
        var sessionID: UUID
        var containerName: String?
        var report: MCPContainerServerReport
    }

    private var entries: [Key: Entry] = [:]

    public init() {}

    public func report(
        sessionID: UUID,
        containerName: String?,
        servers: [MCPContainerServerReport]
    ) {
        for server in servers {
            entries[Key(sessionID: sessionID, name: server.name)] = Entry(
                sessionID: sessionID, containerName: containerName, report: server)
        }
    }

    /// The `serverID` a report contributes to its status row: the registry id when the reporter
    /// knew it, otherwise a synthetic `name:<name>` so callers never mistake a bare display name
    /// for a registry id (Settings keys its rows by `serverID`, and a raw name would collide with
    /// a genuinely-named server).
    public static func serverID(for report: MCPContainerServerReport) -> String {
        report.serverID ?? "name:\(report.name)"
    }

    public func statuses() async -> [MCPServerStatus] {
        entries.values.map { entry in
            MCPServerStatus(
                // Unique per (sessionID, name): one container-placed server has one row per
                // session that attached it.
                id: "\(entry.report.name)#\(entry.sessionID.uuidString)",
                serverID: Self.serverID(for: entry.report),
                name: entry.report.name,
                placement: .container,
                state: entry.report.state,
                lastError: entry.report.error,
                attachedSessionIDs: [entry.sessionID],
                containerName: entry.containerName)
        }.sorted {
            ($0.name, $0.attachedSessionIDs[0].uuidString)
                < ($1.name, $1.attachedSessionIDs[0].uuidString)
        }
    }

    public func clear(sessionID: UUID) {
        entries = entries.filter { $0.key.sessionID != sessionID }
    }
}
