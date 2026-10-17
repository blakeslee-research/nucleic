import Foundation
import HydrangeaCore

/// The app's kernel-gate delegate (C1 W3): what the SDK's gate coordinator projects, answered from
/// `AppStore`. The lock table comes straight from the store's lock manager; session facts, the
/// scratch-box owners, the credential paths and shared roots the trace wants, and the trace's
/// `environment` feed go through the store (AppStore+HydrangeaGate.swift), held weakly so the
/// workspace host's app-lifetime coordinator never keeps a store alive. Installed by
/// `AppStore.activateHydrangeaGate()` into the coordinator its container manager's engine binds
/// execs through (C1 D6); until then the coordinator pushes nothing but `off`.
final class NucleicGateDelegate: HydrangeaGateDelegate, @unchecked Sendable {
    // Written once in `init` and only read after; a weak load is safe from any thread.
    private weak var store: AppStore?
    private let lockManager: LockManager

    @MainActor
    init(store: AppStore) {
        self.store = store
        self.lockManager = store.lockManager
    }

    func lockState() async -> [HydrangeaGateLockHold] {
        await lockManager.rawState().holds.map {
            HydrangeaGateLockHold(holder: $0.session, domain: $0.domain.ref, path: $0.path)
        }
    }

    func session(_ id: SessionID) async -> HydrangeaGateSessionInfo? {
        await store?.hydrangeaGateSessionInfo(id)
    }

    func scratchOwner(short: String) async -> SessionID? {
        await store?.hydrangeaGateScratchOwner(short: short)
    }

    func credentialPaths(for session: SessionID) async -> [String] {
        await store?.hydrangeaGateCredentialPaths(session) ?? []
    }

    func sharedRoots(of container: HydrangeaGateContainerDescriptor) async -> [String] {
        await store?.hydrangeaGateSharedRoots(container) ?? []
    }

    func environmentChanged(_ change: HydrangeaGateEnvironmentChange) async {
        await store?.feedHydrangeaTrace(environmentChange: change)
    }
}
