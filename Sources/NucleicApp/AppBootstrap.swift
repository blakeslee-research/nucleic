import AppKit
import NucleicCore
import Observation
import os

/// Launch hydration and the app-lifetime hooks around it, run once per process.
///
/// This used to be the main window's `.task` and `.onReceive`/`.onChange` modifiers, which tied
/// the Hydrangea node's startup — and its wake/sleep handling — to a window existing. Background
/// mode (`BackgroundService`) runs with no window at all, so all of it now lives here. `start` is
/// idempotent: the first window's `.task`, the app delegate, and its no-window fallback all call it.
@MainActor
enum AppBootstrap {
    private static var started = false
    private static var observers: [NSObjectProtocol] = []

    static func start(store: AppStore) {
        guard !started else { return }
        started = true
        installAppLifetimeHooks(store: store)
        // launchd gives a GUI app 256 soft descriptors; open sessions, knowledge stores and watchers hold thousands.
        // Logger with `.public`: NSLog("%@", …) is redacted to `<private>` in the unified log.
        FileDescriptorLimit.raiseSoftLimit(log: { line in
            Logger(subsystem: "com.nucleic", category: "fd-limit").notice("\(line, privacy: .public)")
        })
        CPURunawayReporter.shared.start(
            watcherCounts: { AppStore.treeWatchDiagnosticsLine() },
            meshIdle: { ProcessFootprintReporter.shared.meshIsIdle })
        MainThreadSaturationReporter.shared.start()
        UIUpdateCounters.start { store.uiCounterPublishState }
        ProcessFootprintReporter.shared.start(queues: { await store.hydrangeaQueueDiagnostics() })
        Task { await hydrate(store: store) }
    }

    private static func hydrate(store: AppStore) async {
        StartupSignposts.begin(.hydration)
        // Re-arm Smart Sleep's always-on Dark Wake baseline after relaunch.
        SleepBlocker.shared.applyStoredSetting()
        // Wire the host-side computer-use surface (VZVirtualMachineView framebuffer capture
        // + HID) so macOS-VM computer use runs SIP-free through the guest's virtual display
        // (docs/MACOS_VM.md §12). Lives in the app layer because it needs AppKit.
        // Deliberately BEFORE the deferred maintenance kicks off below: the stale-base
        // re-provision it spawns needs the surface host to drive a macOS guest.
        #if arch(arm64)
        await store.setMacVMSurfaceHost(MacVMComputerSurface())
        #endif
        await store.activateConflictArbitration()
        // Ordered hydration (plan item 6: project/session install stays first —
        // everything downstream keys off the loaded projects + installed
        // controllers). loadProjects() also reconciles the container-service lock:
        // it pins the service on when a Control project exists and, on a fresh
        // install, adopts any leftover controlled repos under ~/.nucleic/control/.
        await store.loadProjects()
        await store.startObsidian()
        // Deferring mode splits the old inline maintenance tail off the launch path:
        // lock/nvrsion reconciliation starts on its own task (commands gate on it —
        // no turn can run against unreconciled lock state), and the orphan/GC
        // maintenance waits for runDeferredStartupMaintenanceOnce() below.
        await store.loadSessions(deferringStartupMaintenance: true)
        // Start the unified projection deterministically, right after the sessions it
        // folds are installed — rather than leaving it to whichever view happens to
        // read it first. Idempotent, so the lazy start behind every accessor stays a
        // safety net instead of the thing that decides when the pipeline begins.
        store.startUnifiedProjection()
        // Warm the Systems sidebar before it is opened and retain its VM, container,
        // and Hydrangea snapshots on AppStore across sidebar-mode switches.
        store.startSystemsPolling()
        // Noncritical hydration, CONCURRENT once sessions are installed (plan item
        // 6): the three are mutually independent — the activity feed reads the
        // durable cast table, todos their own table, and the provider probe shells
        // out to each agent CLI — so they no longer serially extend the
        // time-to-settled-UI (the probe alone could dominate it).
        async let activityFeedSeeded: Void =
            // Seed the fleet activity feed from the durable cast table (mesh casting)
            // — items published while the app was closed render immediately.
            store.seedActivityFeed()
        async let todosLoaded: Void = store.loadTodos()
        async let defaultModelReconciled: Void = reconcileDefaultModel(store: store)
        // Start Hydrangea remote access here, beside that hydration rather than behind it: it is
        // mandatory and always-on, the sync server's running state is in-memory only, so it must
        // start on every launch (an update relaunches the process) for paired devices to
        // reconnect. Nothing below it needs the provider probe, which the comment above says can
        // dominate; behind it the mesh waited on the slowest of the three (canary 1032: install at
        // +6 s, mesh at +29 s). Off the startup path — a tailnet start can block on a browser
        // login for minutes.
        Task { await store.resumeRemoteAccess() }
        _ = await (activityFeedSeeded, todosLoaded, defaultModelReconciled)
        StartupSignposts.end(.hydration)
        store.startQuotaPolling()
        store.startStatusPolling()
        // Provider logins converge across the user's Macs: push on change, and elect the one Mac
        // that rotates the shared Claude refresh token.
        store.startProviderCredentialSync()
        // Per-project GitHub state (PRs, checks, reviews, Actions runs) on a 60s
        // cadence. Starts after `loadProjects()` above, so the first pass already has
        // the project list to fan out over.
        store.startGitHubPolling()
        store.startAutoArchivePolling()
        // Anonymous, opt-out, once-a-day DAI heartbeat (docs/CLOUD_INFRA.md §4).
        Task { await HeartbeatReporter.reportIfDue() }
        // Deferred startup maintenance (plan item 6), now that the first paint and
        // hydration are behind us: mesh-transfer crash recovery, orphaned
        // Orchestra-worker + scratch-dir cleanup, concurrent container/VM-disk GC,
        // the keyword backfill, and the stale-base re-provision check (formerly all
        // inline on the launch path). Runs exactly once, on a store-owned task — and after
        // the mesh is up, or 30 s after hydration, whichever comes first: it reads every
        // session and the database the mesh start's own reads queue behind, so it must not
        // contend with them (canary 1032: node start +29 s on the Mac with the most data).
        Task {
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !store.syncRunning, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            store.runDeferredStartupMaintenanceOnce()
        }
        // Task.sleep does not itself wake a sleeping Mac. When Dark Wake gives this
        // process CPU time, the overdue timer resumes and pulls every durable mesh gap.
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard SleepBlocker.isEnabled else { continue }
                await store.reconcileMeshDuringDarkWake()
            }
        }
    }

    /// Settle the new-chat default on a model the user can actually run. `init` seeds the stored
    /// choice (else Opus) synchronously so the picker shows instantly; once the async provider
    /// probes resolve, if that seed's backend isn't connected (installed + authenticated) we swap
    /// to the highest-priority *connected* provider's default — Claude → Codex → Grok — and persist
    /// it so Settings and new chats stay in step. (Status-driven failover still layers on top later.)
    private static func reconcileDefaultModel(store: AppStore) async {
        // Probe through the store so the composer's Intelligence router shares the result.
        await store.refreshConnectedProviders()
        let connected = store.connectedProviders
        let resolved = ModelCatalog.resolvedDefault(
            connected: connected, codexPro: store.isCodexPro)
        guard resolved.model != store.defaultModel || resolved.effort != store.defaultEffort
        else { return }
        store.defaultModel = resolved.model
        store.defaultEffort = resolved.effort
        // Settled on this Mac's own providers, so not an edit to share with the others (Track S).
        store.suppressSharedPreferencePublishing {
            UserDefaults.standard.set(resolved.model, forKey: ModelCatalog.defaultModelKey)
            UserDefaults.standard.set(resolved.effort, forKey: ModelCatalog.defaultEffortKey)
        }
    }

    private static func installAppLifetimeHooks(store: AppStore) {
        trackLocalTurns(store: store)
        trackCodexPlan(store: store)
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { await store.reconcileMeshAfterWake() }
        })
        // Re-check the Smart Sleep helper whenever the app comes forward. The reconcile loop
        // stops retrying once the helper needs approval (rather than hammering smd), so this is
        // what picks the lease back up after the user approves the login item and returns.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { SleepBlocker.shared.recheckHelperApproval() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            // The MCP shutdown and the usage flush normally already ran from the delegate's
            // `applicationShouldTerminate` (`.terminateLater`), which can wait for them; this
            // handler cannot — the process exits when it returns, and a nested run loop does not
            // drain the main queue when quit began inside a main-queue block. Only a terminate
            // that skipped the delegate still needs the bridge shut down here.
            guard !NucleicAppDelegate.terminationFlushStarted else { return }
            Task { await store.mcpShutdownBridge() }
        })
        NucleicAppDelegate.terminationFlush = {
            Task { await store.mcpShutdownBridge() }
            return await store.flushHydrangeaUsageAccounts(timeout: .seconds(2))
        }
        observeObsidianRunState(store: store)
    }

    /// Re-probe Obsidian's capability tier when Obsidian itself launches or quits.
    ///
    /// The tier used to be resolved once, during `startObsidian()` above, and never revisited: a
    /// user who opened Obsidian after Nucleic stayed pinned to the `.fileAccess` tier — Settings
    /// kept reporting "Connected via vault file access" and the bridge-only tools
    /// (`obsidian_patch`, `obsidian_move`, `obsidian_watch`) stayed denied — until some unrelated
    /// settings change happened to force a full reconnect. Quitting Obsidian had the mirror
    /// problem: the manager kept claiming the bridge and its event loop kept reconnecting to a
    /// plugin that was gone.
    ///
    /// Notification-driven rather than polled: the two transitions that can change the tier are
    /// exactly the two the workspace already reports, so there is nothing to poll for.
    private static func observeObsidianRunState(store: AppStore) {
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { notification in
            guard isObsidian(notification) else { return }
            Task { await settleObsidianTierAfterLaunch(store: store) }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { notification in
            guard isObsidian(notification) else { return }
            Task { await store.refreshObsidianTier() }
        })
    }

    /// `didLaunch` fires when Obsidian's process comes up, which is well before it has opened the
    /// vault and loaded the bridge plugin — so a single probe at that moment resolves to the file
    /// or built-in tier and latches the same stale answer this hook exists to prevent. Probe on a
    /// ladder instead, stopping as soon as the bridge answers.
    ///
    /// Giving up after the last delay is correct rather than a timeout to lengthen: a vault with no
    /// bridge installed, or one in restricted mode, will never reach `.bridge`, and the tier the
    /// ladder settled on is the right one to report. The user-driven refresh in Settings remains
    /// the escape hatch for a launch slower than this window.
    private static func settleObsidianTierAfterLaunch(store: AppStore) async {
        for delay in [2, 3, 5, 10] {
            try? await Task.sleep(for: .seconds(delay))
            await store.refreshObsidianTier()
            let tier = store.obsidianConnectionState.capabilityTier
            // Settled, or the integration is off and there is nothing to settle.
            if tier == .bridge || !ObsidianSettings().enabled { return }
        }
    }

    /// `nonisolated` so the workspace's notification callback can run it without sending the
    /// non-`Sendable` `Notification` across an actor boundary.
    private nonisolated static func isObsidian(_ notification: Notification) -> Bool {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        return app?.bundleIdentifier == obsidianBundleID
    }

    private nonisolated static let obsidianBundleID = "md.obsidian"

    /// Feed Smart Sleep the live local-turn count, now and on every change — windows or not.
    private static func trackLocalTurns(store: AppStore) {
        let count = withObservationTracking {
            store.localTurnInFlightCount
        } onChange: {
            Task { @MainActor in trackLocalTurns(store: store) }
        }
        SleepBlocker.shared.updateLocalTurnCount(count)
    }

    /// Login or a Codex token rotation can change the plan while the app runs. Keep the catalog
    /// served to newly connecting phones in lockstep.
    private static func trackCodexPlan(store: AppStore, initial: Bool = true) {
        _ = withObservationTracking {
            store.codexSubscriptionPlan
        } onChange: {
            Task { @MainActor in trackCodexPlan(store: store, initial: false) }
        }
        if !initial {
            store.setSyncModelCatalog(ModelCatalog.wireCatalog(codexPro: store.isCodexPro))
        }
    }
}
