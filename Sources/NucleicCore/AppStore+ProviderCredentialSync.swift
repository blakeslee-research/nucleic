import Foundation
import HydrangeaProtocol
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
import HydrangeaCore
#if canImport(os)
import os
#endif

// Provider logins converging across the user's Macs over the credential mesh.
//
// The transport is the existing Managed Git one: `managedCredentialKinds(.mac)` and the Mac branch
// of `credentialNeed()` name the provider kinds, `syncManagedCredentialsToPeers` seals them to
// each connected Mac, and `CredentialProvider.landUpdate` lands them by sign-in lineage first
// (`CredentialLineageStore`) and token freshness second. This file owns the triggers around that:
// a deliberate sign-in, a landing, and a periodic sweep for changes nothing announced (a CLI that
// rotated its own token, a login made outside Nucleic). It also elects the single Mac that may
// rotate the shared Claude refresh token, because two Macs rotating one token revoke each other.
extension AppStore {
    /// How often the sweep looks for unannounced changes and lets the elected refresher rotate.
    static let providerCredentialSweepInterval: TimeInterval = 60

    /// The user deliberately established a provider credential on this Mac: signed in (here or
    /// from a phone through this Mac) or saved an API key. That is the newest sign-in in the mesh,
    /// so mint its lineage and send it to every connected Mac.
    public func providerCredentialEstablished(_ kind: CredentialKind) {
        CredentialLineageStore().markEstablished(kind)
        scheduleProviderCredentialPush()
        Task { [weak self] in await self?.refreshConnectedProviders() }
    }

    /// A peer's provider login landed here. Routing sees the provider at once, and the login is
    /// passed on to any Mac connected here but not to the sender. Landing is idempotent, so the
    /// push back to the sender lands nothing and the exchange stops.
    func providerCredentialsLanded(_ kinds: [CredentialKind]) async {
        guard kinds.contains(where: CredentialLineageStore.macSyncedKinds.contains) else { return }
        // A newer Claude credential from the refresher supersedes a rejected refresh token, and
        // with it any "sign in" a failed session start reported.
        if kinds.contains(.claudeOAuth), let broker = claudeCredentialBroker {
            _ = await broker.refreshLatchActive()
            await broker.noteLoginState(nil)
            await refreshClaudeLoginNeeded()
        }
        await refreshConnectedProviders()
        scheduleProviderCredentialPush()
    }

    /// Coalesce bursts (a sign-in followed by its first refresh, several kinds landing at once)
    /// into one sealed push per peer.
    func scheduleProviderCredentialPush() {
        providerCredentialPushTask?.cancel()
        providerCredentialPushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            await self?.syncManagedCredentialsToPeers()
        }
    }

    /// Start the sweep and install the Claude refresh policy (idempotent — the app calls it once at
    /// launch, next to `startStatusPolling`).
    public func startProviderCredentialSync() {
        guard providerCredentialSweepTask == nil else { return }
        let broker = claudeCredentialBroker
        Task { [weak self] in
            await broker?.setLocalRefreshPolicy { [weak self] in
                await self?.mayRefreshClaudeLocally() ?? true
            }
            // The broker nudges on a latch set or released and on a session start reporting
            // sign-in; the store re-asks it, so the nudge itself carries no (possibly stale) state.
            await broker?.setLoginNeedObserver { [weak self] in
                Task { await self?.refreshClaudeLoginNeeded() }
            }
        }
        providerCredentialSweepTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sweepProviderCredentials()
                try? await Task.sleep(for: .seconds(Self.providerCredentialSweepInterval))
            }
        }
    }

    /// One sweep: push anything that changed since the last one, then, on the elected refresher
    /// only, rotate the Claude token if it is near expiry so the other Macs receive a fresh one
    /// before theirs runs out (they never rotate it themselves while the refresher is reachable).
    func sweepProviderCredentials() async {
        let deviceID = syncHostID ?? syncHostName
        // Keychain and file reads stay off the main actor.
        let digests = await Task.detached(priority: .utility) { () -> [CredentialKind: Int] in
            let provider = CredentialProvider(deviceID: deviceID)
            var digests: [CredentialKind: Int] = [:]
            for kind in CredentialLineageStore.macSyncedKinds {
                if let bytes = provider.plaintext(for: kind) { digests[kind] = bytes.hashValue }
            }
            return digests
        }.value
        let previous = providerCredentialDigests
        providerCredentialDigests = digests
        if let previous, previous != digests {
            await refreshConnectedProviders()
            scheduleProviderCredentialPush()
        }
        logManagedGitPeerChanges()
        // A latched credential's access token expiring is not an event, so look again while one is
        // latched (or a sign-in is showing, to clear it once a newer credential has landed).
        if await claudeCredentialNeedsSeal() || claudeLoginNeeded != nil {
            await refreshClaudeLoginNeeded()
        }
        if await claudeRefreshHolder() == deviceID, let broker = claudeCredentialBroker {
            // A refresh token the endpoint already rejected is latched by the broker (logged once
            // there) and is not retried until a newer credential — mirrored from the refresher or
            // signed in — replaces it; asking re-reads the store, so that arrival clears the latch
            // and the very same sweep refreshes the new generation.
            if await !broker.refreshLatchActive() {
                // Rotates only inside the broker's leeway; otherwise returns the current token.
                _ = await broker.freshAccessToken()
            }
        }
    }

    /// Whether this Mac's Claude credential is one the refresher must seal afresh: the broker has
    /// latched its refresh token as rejected (`invalid_grant`) and the store still holds that
    /// generation, so nothing here can repair it. This is the "needs login" the mesh sees. The need
    /// this Mac advertises (`credentialNeed()`, on every connect) always names `.claudeOAuth` and
    /// the peer's manifest handling re-seals it here; a newer generation lands by lineage, which
    /// releases the latch (`providerCredentialsLanded`), while an identical copy lands as
    /// unchanged and so cannot clear it.
    func claudeCredentialNeedsSeal() async -> Bool {
        await claudeCredentialBroker?.refreshLatchActive() ?? false
    }

    /// The one Mac allowed to rotate the shared Claude refresh token: the lowest device ID among
    /// this Mac and the connected Macs that hold the login. Every Mac on a fully connected mesh
    /// computes the same answer from its own view, with no extra gossip; a Mac that drops off
    /// simply stops being a candidate.
    func claudeRefreshHolder() async -> String {
        var connected = Set(meshPeers.filter(\.connected).map(\.deviceID))
        if let syncHost { connected.formUnion(await syncHost.connectedDeviceIDs()) }
        // T3 (tenancy plan §7.1.2 table F): a guest that declares `mac` is never elected. It is left
        // out of the paired Macs and, belt and braces, out of the holders as well, so a manifest
        // it advertised cannot make it a candidate.
        let guestIDs = Set(pairedDevices.filter(\.isGuest).map(\.deviceID))
        return Self.electRefresher(
            me: syncHostID ?? syncHostName,
            connected: connected,
            pairedMacs: Set(
                pairedDevices.filter { $0.kind == .mac && !$0.isGuest }.map(\.deviceID)),
            holders: credentialManifestAdvertisers(of: .claudeOAuth).subtracting(guestIDs))
    }

    /// The election rule on its own: this device and every connected paired Mac that holds the
    /// login are candidates, and the lowest device ID wins. A runner or phone never rotates it.
    static func electRefresher(
        me: String, connected: Set<String>, pairedMacs: Set<String>, holders: Set<String>
    ) -> String {
        connected.intersection(pairedMacs).intersection(holders).union([me]).min() ?? me
    }

    /// The broker's refresh policy. A non-holder still rotates once its token has actually
    /// expired: the holder is then evidently not keeping the mesh fresh (an older build, a Mac
    /// that never received the login), and a dead token helps nobody.
    func mayRefreshClaudeLocally() async -> Bool {
        if await claudeRefreshHolder() == (syncHostID ?? syncHostName) { return true }
        return await Task.detached(priority: .utility) { () -> Bool in
            guard let raw = ClaudeLoginKeychain.read(),
                  let expiresAtMs = ClaudeLoginKeychain.expiresAt(raw)
            else { return true }
            return expiresAtMs <= Date().timeIntervalSince1970 * 1_000
        }.value
    }
}

// MARK: - Managed Git bundle diagnostics (S5)
//
// Read-only: which peers advertise a `git-credential-bundle`, at what revision, whether this Mac
// can seal to them, and when it last did. An inactive Mac publishes no bundle at all (its manifest
// carries only kinds it holds), so "active=no" is the signature of the stuck-divergence case the
// adoption rule in `GitCredentialBundle.adoptionDecision` fixes.

/// What happened the last time this Mac tried to push its Managed Git bundle to a peer.
public enum ManagedGitSealResult: String, Sendable, Equatable {
    /// Sealed and handed to the connection.
    case delivered
    /// Sealed, but the peer was not connected (or the send failed).
    case undelivered
    /// Not sealed: the peer has not shared a sealing key with this Mac yet.
    case noSealingKey
}

/// One peer's Managed Git row (Mesh Viewer ▸ Managed Git).
public struct ManagedGitPeerStatus: Sendable, Equatable, Identifiable {
    public var id: String { deviceID }
    public var deviceID: String
    public var label: String
    public var connected: Bool
    /// The peer's manifest lists `git-credential-bundle`: it is active and publishes a bundle.
    public var advertisesBundle: Bool
    /// The bundle revision the peer advertised.
    public var bundleUpdatedAt: Date?
    /// This Mac has learned the peer's sealing key (a push skips a peer without one).
    public var sealingKeyKnown: Bool
    /// When this Mac last sealed a bundle to the peer, and the latest attempt's outcome.
    public var lastSealAt: Date?
    public var lastSealResult: ManagedGitSealResult?

    /// `managed-git: peer=<id16> active=<yes|no> rev=<iso|none> sealingKey=<yes|no> lastSeal=<iso|never>`
    public var logLine: String {
        "managed-git: peer=\(deviceID.prefix(16)) active=\(advertisesBundle ? "yes" : "no") "
            + "rev=\(bundleUpdatedAt.map(Self.iso) ?? "none") sealingKey=\(sealingKeyKnown ? "yes" : "no") "
            + "lastSeal=\(lastSealAt.map(Self.iso) ?? "never")"
    }

    /// What decides whether `logLine` is written again: the logged fields without the `lastSeal`
    /// timestamp (it moves on every seal, so it would re-log each sweep), plus the latest seal
    /// outcome, which is a real change when it flips.
    var logStateKey: String {
        "active=\(advertisesBundle) rev=\(bundleUpdatedAt.map(Self.iso) ?? "none") "
            + "sealingKey=\(sealingKeyKnown) seal=\(String(describing: lastSealResult))"
    }

    static func iso(_ date: Date) -> String { date.formatted(.iso8601) }
}

/// This Mac plus its peers, as the Mesh Viewer renders them.
public struct ManagedGitDiagnostics: Sendable, Equatable {
    public var local: GitHubCredentialSettings.ManagedGitStatus
    public var peers: [ManagedGitPeerStatus]
}

/// Per-peer seal history and the last logged state, process-wide (an extension cannot add stored
/// properties to `AppStore`) and keyed by device ID.
final class ManagedGitDiagnosticsLedger: @unchecked Sendable {
    static let shared = ManagedGitDiagnosticsLedger()

    private let lock = NSLock()
    private var seals: [String: (at: Date?, result: ManagedGitSealResult)] = [:]
    private var loggedStates: [String: String] = [:]

    func record(_ result: ManagedGitSealResult, for deviceID: String, at now: Date) {
        lock.lock()
        defer { lock.unlock() }
        // A skipped push is not a seal: keep the time of the last real one.
        let previous = seals[deviceID]?.at
        seals[deviceID] = (result == .noSealingKey ? previous : now, result)
    }

    func lastSeal(for deviceID: String) -> (at: Date?, result: ManagedGitSealResult)? {
        lock.lock()
        defer { lock.unlock() }
        return seals[deviceID]
    }

    /// Drop history for devices that are no longer paired.
    func prune(keeping deviceIDs: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        seals = seals.filter { deviceIDs.contains($0.key) }
        loggedStates = loggedStates.filter { deviceIDs.contains($0.key) }
    }

    /// Whether `stateKey` differs from the one last logged for `deviceID`; remembers it if so.
    func claimIfChanged(stateKey: String, for deviceID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard loggedStates[deviceID] != stateKey else { return false }
        loggedStates[deviceID] = stateKey
        return true
    }
}

private let managedGitSyncLog = Logger(subsystem: "com.nucleic", category: "credential-sync")

extension AppStore {
    /// Called from `syncManagedCredentialsToPeers` for each peer it tried to seal the bundle to.
    func recordManagedGitSeal(to deviceID: String, result: ManagedGitSealResult) {
        // An inactive Mac has no bundle to seal, so a missing peer key is not a Managed Git fault.
        if result == .noSealingKey, GitHubCredentialSettings.authMode == .none { return }
        ManagedGitDiagnosticsLedger.shared.record(result, for: deviceID, at: Date())
    }

    /// Every paired Mac and runner (the bundle's recipients; phones get none) with what this Mac
    /// knows about its Managed Git bundle.
    func managedGitPeerStatuses() -> [ManagedGitPeerStatus] {
        let advertisers = credentialManifestAdvertisers(of: .gitCredentialBundle)
        let connected = Set(meshPeers.filter(\.connected).map(\.deviceID))
        // No unpair hook lives in this file; the sweep forgets devices that are no longer paired.
        ManagedGitDiagnosticsLedger.shared.prune(keeping: Set(pairedDevices.map(\.deviceID)))
        // T3 (tenancy plan §7.1.2 table F): a guest is sent no bundle, so it has no row, whatever
        // kind it declares.
        return pairedDevices.filter { $0.kind.canOwnSessions && !$0.isGuest }.map { device in
            let seal = ManagedGitDiagnosticsLedger.shared.lastSeal(for: device.deviceID)
            return ManagedGitPeerStatus(
                deviceID: device.deviceID, label: device.label,
                connected: connected.contains(device.deviceID),
                advertisesBundle: advertisers.contains(device.deviceID),
                bundleUpdatedAt: credentialManifestStamp(of: .gitCredentialBundle, for: device.deviceID),
                sealingKeyKnown: !(learnedCredentialSealingKey(for: device.deviceID) ?? Data()).isEmpty,
                lastSealAt: seal?.at, lastSealResult: seal?.result)
        }
        .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// This Mac's Managed Git state plus the per-peer rows. The local half reads the secret store
    /// (presence of the managed key), so it runs off the main actor.
    public func managedGitDiagnostics() async -> ManagedGitDiagnostics {
        let local = await Task.detached(priority: .utility) {
            GitHubCredentialSettings.managedGitStatus()
        }.value
        return ManagedGitDiagnostics(local: local, peers: managedGitPeerStatuses())
    }

    /// Log a peer's `managed-git:` line when its state changes (checked each sweep; the line is
    /// written only when `logStateKey` differs from what was last logged for that peer).
    func logManagedGitPeerChanges() {
        for peer in managedGitPeerStatuses()
        where ManagedGitDiagnosticsLedger.shared.claimIfChanged(stateKey: peer.logStateKey, for: peer.deviceID) {
            managedGitSyncLog.notice("\(peer.logLine, privacy: .public)")
        }
    }
}
