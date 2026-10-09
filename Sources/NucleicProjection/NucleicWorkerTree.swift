import Foundation
import HydrangeaProjectionStore
import HydrangeaProtocol

/// A worker's projected lifecycle. Per design §10.3, the owner must stamp
/// `SessionStatus.queued` into every prepared or parked worker's published summary.
public enum NucleicWorkerRunState: String, Sendable, Codable, Equatable, CaseIterable {
    case queued
    case running
    case monitoring
    case blocked
    case done
    case failed

    public var label: String {
        switch self {
        case .queued: "Waiting"
        case .running: "Working"
        case .monitoring: "Monitoring"
        case .blocked: "Needs You"
        case .done: "Done"
        case .failed: "Failed"
        }
    }

    public var isActive: Bool {
        switch self {
        case .queued, .running, .monitoring, .blocked: true
        case .done, .failed: false
        }
    }

    public var isSettled: Bool { self == .done || self == .failed }

    public init(row: NucleicSessionRow) {
        if row.status == .queued { self = .queued; return }
        switch row.status {
        case .error, .interrupted:
            self = .failed
        case .finished, .awaitingInput:
            self = row.disposition == .waitingBackground ? .monitoring : .done
        case .awaitingApproval:
            self = .blocked
        default:
            self = row.pendingApprovalCount > 0 || row.workerApprovalCount > 0
                || row.workerAttentionCount > 0
                || row.autoShipFailed == true || row.autoShipConflict == true
                ? .blocked : .running
        }
    }
}

public struct NucleicWorkerNode: Identifiable, Sendable, Equatable {
    public var id: NucleicProjectionSessionKey { row.id }
    public let row: NucleicSessionRow
    public let parentSessionID: SessionID?
    public let depth: Int
    public let runState: NucleicWorkerRunState
    public let waitingOn: String?

    public var statusLabel: String {
        guard runState == .blocked else { return runState.label }
        if let count = row.pendingQuestionCount {
            return count > 1 ? "Questions Asked" : "Question Asked"
        }
        if row.pendingApprovalCount > 0 || row.status == .awaitingApproval {
            return "Needs Approval"
        }
        return "Needs You"
    }
}

public enum NucleicWorkerGroup: Identifiable, Sendable, Equatable {
    case worker(NucleicWorkerNode)
    case batch(id: String, name: String, purpose: String?, workers: [NucleicWorkerNode])
    case sequence(id: String, name: String, purpose: String?, workers: [NucleicWorkerNode])

    public var id: String {
        switch self {
        case .worker(let worker): "worker-\(worker.id.sessionID.rawValue)"
        case .batch(let id, _, _, _): "batch-\(id)"
        case .sequence(let id, _, _, _): "sequence-\(id)"
        }
    }

    public var workers: [NucleicWorkerNode] {
        switch self {
        case .worker(let worker): [worker]
        case .batch(_, _, _, let workers), .sequence(_, _, _, let workers): workers
        }
    }

    /// The WorkerPanelGroup arrangement: scan creation order, giving sequence placement priority
    /// over batch placement on each worker and emitting each durable placement id once.
    public static func arrange(_ workers: [NucleicWorkerNode]) -> [NucleicWorkerGroup] {
        var sequenceMembers: [String: [NucleicWorkerNode]] = [:]
        var batchMembers: [String: [NucleicWorkerNode]] = [:]
        for worker in workers {
            if let id = worker.row.orchestraSequence?.id {
                sequenceMembers[id, default: []].append(worker)
            }
            if let id = worker.row.orchestraBatch?.id {
                batchMembers[id, default: []].append(worker)
            }
        }
        for id in Array(sequenceMembers.keys) {
            sequenceMembers[id]?.sort {
                let left = $0.row.orchestraSequence?.step ?? .max
                let right = $1.row.orchestraSequence?.step ?? .max
                if left != right { return left < right }
                if $0.row.createdAt != $1.row.createdAt {
                    return $0.row.createdAt < $1.row.createdAt
                }
                return $0.id.sessionID.rawValue < $1.id.sessionID.rawValue
            }
        }
        for id in Array(batchMembers.keys) { batchMembers[id]?.sort(by: nodeCreationOrder) }

        var seenSequences: Set<String> = []
        var seenBatches: Set<String> = []
        var result: [NucleicWorkerGroup] = []
        for worker in workers {
            if let placement = worker.row.orchestraSequence {
                guard seenSequences.insert(placement.id).inserted else { continue }
                result.append(
                    .sequence(
                        id: placement.id, name: placement.name, purpose: placement.purpose,
                        workers: sequenceMembers[placement.id] ?? []))
                continue
            }
            if let placement = worker.row.orchestraBatch {
                guard seenBatches.insert(placement.id).inserted else { continue }
                result.append(
                    .batch(
                        id: placement.id, name: placement.name, purpose: placement.purpose,
                        workers: batchMembers[placement.id] ?? []))
                continue
            }
            result.append(.worker(worker))
        }
        return result
    }
}

public struct NucleicWorkerProgress: Sendable, Equatable {
    public let running: Int
    public let queued: Int
    public let monitoring: Int
    public let done: Int
    public let failed: Int
    /// A subset of `running`, matching the current Mac WorkerProgress contract.
    public let blocked: Int

    public var waiting: Int { queued }
    public var total: Int { running + queued + monitoring + done + failed }
    public var settled: Int { done + failed }
    public var isActive: Bool { running > 0 || queued > 0 || monitoring > 0 }
    public var fraction: Double? {
        total == 0 ? nil : Double(settled) / Double(total)
    }
    public var summary: String {
        var parts: [String] = []
        if running > 0 { parts.append("\(running) working") }
        if queued > 0 { parts.append("\(queued) waiting") }
        if monitoring > 0 { parts.append("\(monitoring) monitoring") }
        if done > 0 { parts.append("\(done) done") }
        if failed > 0 { parts.append("\(failed) failed") }
        return parts.isEmpty ? "no subagents" : parts.joined(separator: " · ")
    }

    public init(workers: [NucleicWorkerNode]) {
        var running = 0
        var queued = 0
        var monitoring = 0
        var done = 0
        var failed = 0
        var blocked = 0
        for worker in workers {
            switch worker.runState {
            case .queued: queued += 1
            case .running: running += 1
            case .monitoring: monitoring += 1
            case .blocked:
                running += 1
                blocked += 1
            case .done: done += 1
            case .failed: failed += 1
            }
        }
        self.running = running
        self.queued = queued
        self.monitoring = monitoring
        self.done = done
        self.failed = failed
        self.blocked = blocked
    }

    /// The composer's active wave: the trailing temporally-connected run that contains live work.
    public static func currentWave(_ workers: [NucleicWorkerNode]) -> NucleicWorkerProgress {
        let sorted = workers.sorted(by: nodeCreationOrder)
        guard sorted.contains(where: { $0.runState.isActive }) else {
            return NucleicWorkerProgress(workers: [])
        }
        let grace: TimeInterval = 60
        var waveStart = sorted.startIndex
        var waveEnd = sorted[waveStart].row.updatedAt
        for index in sorted.indices.dropFirst() {
            let worker = sorted[index]
            if worker.row.createdAt > waveEnd.addingTimeInterval(grace) {
                waveStart = index
                waveEnd = worker.row.updatedAt
            } else {
                waveEnd = max(waveEnd, worker.row.updatedAt)
            }
        }
        return NucleicWorkerProgress(workers: Array(sorted[waveStart...]))
    }
}

public struct NucleicWorkerTokenRollup: Sendable, Equatable {
    public let workers: Int
    public let tokens: Int

    public init(workers: Int, tokens: Int) {
        self.workers = workers
        self.tokens = tokens
    }
}

public struct NucleicWorkerTree: Sendable, Equatable {
    public let requestedSession: NucleicProjectionSessionKey
    public let anchorSession: NucleicProjectionSessionKey
    public let workers: [NucleicWorkerNode]
    public let groups: [NucleicWorkerGroup]
    public let progress: NucleicWorkerProgress
    public let currentWaveProgress: NucleicWorkerProgress
    public let tokenRollup: NucleicWorkerTokenRollup?

    public var hasWorkers: Bool { !workers.isEmpty }
}

/// Design-document spelling retained for Phase 3 consumers.
public typealias NucleicWorkerTreeProjection = NucleicWorkerTree

public struct NucleicSupervisorRollup: Sendable, Equatable {
    public let workerCount: Int
    public let workerApprovalCount: Int
    public let workerQuestionCount: Int?
    public let workerAttentionCount: Int
    public let progress: NucleicWorkerProgress
    public let currentWaveProgress: NucleicWorkerProgress
    public let tokens: NucleicWorkerTokenRollup?

    public init(
        workerCount: Int,
        workerApprovalCount: Int,
        workerQuestionCount: Int?,
        workerAttentionCount: Int,
        progress: NucleicWorkerProgress,
        currentWaveProgress: NucleicWorkerProgress,
        tokens: NucleicWorkerTokenRollup?
    ) {
        self.workerCount = workerCount
        self.workerApprovalCount = workerApprovalCount
        self.workerQuestionCount = workerQuestionCount
        self.workerAttentionCount = workerAttentionCount
        self.progress = progress
        self.currentWaveProgress = currentWaveProgress
        self.tokens = tokens
    }
}

private func nodeCreationOrder(_ lhs: NucleicWorkerNode, _ rhs: NucleicWorkerNode) -> Bool {
    if lhs.row.createdAt != rhs.row.createdAt { return lhs.row.createdAt < rhs.row.createdAt }
    return lhs.id.sessionID.rawValue < rhs.id.sessionID.rawValue
}
