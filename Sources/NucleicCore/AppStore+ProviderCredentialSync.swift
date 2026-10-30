import Foundation
import HydrangeaProtocol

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
        return Self.electRefresher(
            me: syncHostID ?? syncHostName,
            connected: connected,
            pairedMacs: Set(pairedDevices.filter { $0.kind == .mac }.map(\.deviceID)),
            holders: credentialManifestAdvertisers(of: .claudeOAuth))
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
