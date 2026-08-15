import Foundation
import HydrangeaProtocol

public protocol HydrangeaTransferPersistence: Sendable {
    func beginTransfer(_ lock: SessionTransferLock) async throws
    func updateTransferState(transferID: String, to state: SessionTransferState, at: Date) async throws
    func tombstoneSource(_ request: TransferSourceTombstoneRequest) async throws
    func activateDestination(_ activation: TransferDestinationActivation) async throws
    func clearTransfer(transferID: String) async throws
    func transfer(transferID: String) async throws -> SessionTransferLock?
    func activeTransfer(sessionID: SessionID) async throws -> SessionTransferLock?
    func allActiveTransfers() async throws -> [SessionTransferLock]
    func sourceRecoveryFacts(transferID: String) async throws -> TransferSourceRecoveryFacts?
}

public struct TransferSourceTombstoneRequest: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let tombstonedAt: Date
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, destinationDeviceID, tombstonedAt
    }
    public init(
        transferID: String, sessionID: SessionID, destinationDeviceID: String,
        tombstonedAt: Date
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID; self.tombstonedAt = tombstonedAt
    }
}

public struct TransferSourceRecoveryFinalize: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let originProjectID: ProjectID
    public let tombstonedAt: Date
    public let confirmedAt: Date
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, destinationDeviceID, originProjectID, tombstonedAt, confirmedAt
    }
    public init(
        transferID: String, sessionID: SessionID, destinationDeviceID: String,
        originProjectID: ProjectID, tombstonedAt: Date, confirmedAt: Date
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID; self.originProjectID = originProjectID
        self.tombstonedAt = tombstonedAt; self.confirmedAt = confirmedAt
    }
}

/// The exact persisted app facts needed to finish a source after a crash. No live app model or
/// controller identity crosses the transfer boundary.
public struct TransferSourceRecoveryFacts: Codable, Sendable, Equatable {
    public let transferID: String
    public let sessionID: SessionID
    public let destinationDeviceID: String
    public let originProjectID: ProjectID
    public let projectRoot: URL
    public let worktree: TransferStagedWorktree
    public let tombstonedAt: Date
    private enum CodingKeys: String, CodingKey {
        case transferID, sessionID, destinationDeviceID, originProjectID, projectRoot, worktree
        case tombstonedAt
    }
    public init(
        transferID: String, sessionID: SessionID, destinationDeviceID: String,
        originProjectID: ProjectID, projectRoot: URL, worktree: TransferStagedWorktree,
        tombstonedAt: Date
    ) {
        self.transferID = transferID; self.sessionID = sessionID
        self.destinationDeviceID = destinationDeviceID; self.originProjectID = originProjectID
        self.projectRoot = projectRoot; self.worktree = worktree; self.tombstonedAt = tombstonedAt
    }

    public var discardRequest: TransferDiscardWorktreeRequest {
        TransferDiscardWorktreeRequest(
            transferID: transferID, sessionID: sessionID,
            projectRoot: projectRoot, worktree: worktree)
    }

    public func finalization(confirmedAt: Date) -> TransferSourceRecoveryFinalize {
        TransferSourceRecoveryFinalize(
            transferID: transferID, sessionID: sessionID,
            destinationDeviceID: destinationDeviceID, originProjectID: originProjectID,
            tombstonedAt: tombstonedAt, confirmedAt: confirmedAt)
    }
}
