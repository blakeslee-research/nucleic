import Foundation

extension AppStore {
    /// Orchestra capabilities for a controller reconstructed from persisted session metadata.
    ///
    /// Fresh controllers receive the same closures inline in `createSession`. Keeping the restored
    /// path explicit here closes the process-restart seam: without these handlers an Orchestra
    /// supervisor still displayed its saved workers, but its next turn had no way to spawn,
    /// supervise, reply to, or re-bind any of them. A restored worker similarly lost its route back
    /// to the supervisor.
    struct RestoredOrchestraHandlers {
        let worker: OrchestraWorkerSpawner
        let blockingWorker: OrchestraWorkerSpawner
        let plan: OrchestraPlanHandler
        let supervise: OrchestraSuperviseHandler
        let replyToWorker: OrchestraReplyToWorkerHandler
        let archiveSubsession: OrchestraArchiveSubsessionHandler
        let updateWorker: OrchestraUpdateWorkerHandler
        let ledger: OrchestraLedgerHandler
        let askSupervisor: OrchestraAskSupervisorHandler?
    }

    func restoredOrchestraHandlers(
        for session: Session, in project: Project
    ) -> RestoredOrchestraHandlers {
        let worker: OrchestraWorkerSpawner = { [weak self] request in
            guard let self else {
                return .denied(message: "Nucleic is no longer available to spawn a worker.")
            }
            return await self.spawnOrchestraWorker(request, parent: session, project: project)
        }
        let blockingWorker: OrchestraWorkerSpawner = { [weak self] request in
            guard let self else {
                return .denied(message: "Nucleic is no longer available to spawn a worker.")
            }
            return await self.runBlockingWorker(request, parent: session, project: project)
        }
        let plan: OrchestraPlanHandler = { [weak self] request in
            guard let self else {
                return .denied(message: "Nucleic is no longer available to dispatch a plan.")
            }
            return await self.delegateOrchestraPlan(request, parent: session, project: project)
        }
        let supervise: OrchestraSuperviseHandler = { [weak self] batch in
            guard let self else { return OrchestraSuperviseResult(events: [], remainingRunning: 0) }
            return await self.superviseOrchestra(supervisor: session.id, batch: batch)
        }
        let replyToWorker: OrchestraReplyToWorkerHandler = { [weak self] request in
            guard let self else { return .unknown(message: "Nucleic is no longer available.") }
            return await self.replyToOrchestraWorker(supervisor: session.id, request: request)
        }
        let archiveSubsession: OrchestraArchiveSubsessionHandler = { [weak self] workerID in
            guard let self else {
                return .denied(message: "Nucleic is no longer available.")
            }
            return await self.archiveOrchestraSubsession(
                supervisor: session.id, worker: workerID)
        }
        let updateWorker: OrchestraUpdateWorkerHandler = { [weak self] request in
            guard let self else {
                return .denied(message: "Nucleic is no longer available.")
            }
            return await self.updateOrchestraWorker(supervisor: session.id, request: request)
        }
        let ledger: OrchestraLedgerHandler = { [weak self] request in
            guard let self else { return .denied(message: "Nucleic is no longer available.") }
            return await self.orchestraLedgerAction(supervisor: session.id, request: request)
        }
        let askSupervisor: OrchestraAskSupervisorHandler?
        if let supervisorID = session.spawnedBySessionID {
            askSupervisor = { [weak self] question in
                guard let self else {
                    return .unavailable(
                        message: "No supervisor is available; proceed autonomously.")
                }
                return await self.askOrchestraSupervisor(
                    worker: session.id, supervisor: supervisorID, question: question)
            }
        } else {
            askSupervisor = nil
        }
        return RestoredOrchestraHandlers(
            worker: worker, blockingWorker: blockingWorker, plan: plan,
            supervise: supervise, replyToWorker: replyToWorker,
            archiveSubsession: archiveSubsession, updateWorker: updateWorker, ledger: ledger,
            askSupervisor: askSupervisor)
    }
}
