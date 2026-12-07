import Foundation
import Testing

@testable import NucleicCore

/// The host's half of the Antigravity sign-in. Antigravity's terms forbid using its OAuth token
/// outside its runtime, so these pin the guarantees: Nucleic opens only a Google OAuth URL whose
/// callback is loopback, mounts the store only into Antigravity containers (which never share a box
/// with other agents), and links a session's token entry to the store without ever reading it.
@Suite struct AntigravitySignInTests {
    private static func temporaryDirectory() throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agy-signin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath().path
    }

    private static func authorizationURL(redirect: String, host: String = "accounts.google.com") -> URL {
        var components = URLComponents(string: "https://\(host)/o/oauth2/auth")!
        components.queryItems = [
            .init(name: "access_type", value: "offline"),
            .init(name: "client_id", value: "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"),
            .init(name: "code_challenge", value: "challenge"),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "state", value: "state"),
        ]
        return components.url!
    }

    // MARK: URL check

    @Test func theLoopbackCallbackPortIsReadFromAGoogleAuthorizationURL() {
        // The shape agy 1.5.25 asked to open with DISPLAY set.
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: Self.authorizationURL(redirect: "http://localhost:33147/auth/callback"))
                == 33147)
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: Self.authorizationURL(redirect: "http://127.0.0.1:40001/auth/callback"))
                == 40001)
    }

    @Test func anythingElseIsNeitherOpenedNorRelayed() {
        // Not Google.
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: Self.authorizationURL(
                    redirect: "http://localhost:33147/auth/callback", host: "accounts.example.com")) == nil)
        // The hosted copy-code page (agy's terminal sign-in): nothing to relay.
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: Self.authorizationURL(redirect: "https://antigravity.google/oauth-callback"))
                == nil)
        // A non-loopback callback host.
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: Self.authorizationURL(redirect: "http://evil.example:33147/auth/callback"))
                == nil)
        // A privileged port.
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: Self.authorizationURL(redirect: "http://localhost:80/auth/callback")) == nil)
        // Plain http to Google.
        #expect(
            AntigravitySignInURL.callbackPort(
                forAuthorizationURL: URL(string: "http://accounts.google.com/o/oauth2/auth?redirect_uri=http%3A%2F%2Flocalhost%3A33147%2F")!)
                == nil)
    }

    // MARK: Store

    @Test func theStoreIsOwnerOnlyAndSignedInOnlyWhenAgyWroteItsTokenFile() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let store = AntigravitySignInStore(root: (root as NSString).appendingPathComponent("antigravity"))
        try store.prepare()
        for dir in [store.root, store.home, store.tokenDirectory, store.binDirectory, store.openRequestDirectory] {
            let mode = try #require(FileManager.default.attributesOfItem(atPath: dir)[.posixPermissions] as? Int)
            #expect(mode == 0o700, "\(dir)")
        }
        let opener = (store.binDirectory as NSString).appendingPathComponent("xdg-open")
        #expect(FileManager.default.isExecutableFile(atPath: opener))
        #expect(try String(contentsOfFile: opener, encoding: .utf8).contains(store.openRequestPath))
        #expect(store.tokenPath.hasSuffix("/home/.gemini/antigravity-cli/antigravity-oauth-token"))

        #expect(!store.isSignedIn)
        // A link at the token name is not a sign-in.
        try FileManager.default.createSymbolicLink(atPath: store.tokenPath, withDestinationPath: "/etc/hosts")
        #expect(!store.isSignedIn)
        try FileManager.default.removeItem(atPath: store.tokenPath)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: store.tokenPath))
        #expect(store.isSignedIn)
        try store.prepare()  // idempotent, and leaves agy's files alone
        #expect(store.isSignedIn)
    }

    // MARK: Session link

    @Test func aSessionsTokenEntryBecomesALinkToTheStore() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = (root as NSString).appendingPathComponent("home")
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let target = "/store/home/.gemini/antigravity-cli/antigravity-oauth-token"
        let entry = (home as NSString).appendingPathComponent(AntigravitySignInStore.tokenRelativePath)

        #expect(AntigravitySessionLink.link(inHome: home, storeTokenPath: target) == .linked)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: entry) == target)
        #expect(AntigravitySessionLink.link(inHome: home, storeTokenPath: target) == .alreadyLinked)

        // A copy agy rewrote in the session's home is replaced (unlinked unread), so a sign-out in
        // Settings reaches the session.
        try FileManager.default.removeItem(atPath: entry)
        try Data("stale".utf8).write(to: URL(fileURLWithPath: entry))
        #expect(AntigravitySessionLink.link(inHome: home, storeTokenPath: target) == .linked)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: entry) == target)
    }

    @Test func aLinkOnTheWayToTheEntryRefusesTheTurn() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let home = (root as NSString).appendingPathComponent("home")
        let elsewhere = (root as NSString).appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        // The container can write the home: `.gemini` swapped for a link must not steer the link.
        try FileManager.default.createSymbolicLink(
            atPath: (home as NSString).appendingPathComponent(".gemini"), withDestinationPath: elsewhere)
        #expect(AntigravitySessionLink.link(inHome: home, storeTokenPath: "/store/token") == .refused)
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }

    @Test func aDirectoryAtTheEntryIsRefusedNotRemoved() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let entry = (root as NSString).appendingPathComponent(AntigravitySignInStore.tokenRelativePath)
        try FileManager.default.createDirectory(atPath: entry, withIntermediateDirectories: true)
        #expect(AntigravitySessionLink.link(inHome: root, storeTokenPath: "/store/token") == .refused)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: entry, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    // MARK: Containers

    @Test func antigravityAlwaysGetsItsOwnControlContainer() {
        #expect(SessionController.splitsSharedControl(for: .antigravity, splitSetting: false))
        #expect(SessionController.splitsSharedControl(for: .antigravity, splitSetting: true))
        #expect(!SessionController.splitsSharedControl(for: .claudeCode, splitSetting: false))
        #expect(SessionController.splitsSharedControl(for: .claudeCode, splitSetting: true))
        #expect(
            ContainerManager.sharedContainerName(
                for: .antigravity, split: SessionController.splitsSharedControl(for: .antigravity, splitSetting: false))
                == ContainerManager.googleControlContainerName)
    }

    @Test func onlyAntigravityContainersMountTheStoresTokenDirectory() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let store = AntigravitySignInStore(root: (root as NSString).appendingPathComponent("antigravity"))
        let mounts = SessionController.antigravityStoreMounts(backend: .antigravity, store: store)
        #expect(mounts == [.init(host: store.tokenDirectory, container: store.tokenDirectory, readOnly: false)])
        for backend: BackendID in [.claudeCode, .codex, .codexExec, .grok, .opencode, .openclaw, .hermes, .cursorAgent, .acp] {
            #expect(SessionController.antigravityStoreMounts(backend: backend, store: store).isEmpty, "\(backend)")
        }
    }

    #if canImport(Network)
    @Test func theLoginContainerMountsOnlyTheStoreAndOffersAgyABrowser() throws {
        let root = try Self.temporaryDirectory()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let store = AntigravitySignInStore(root: (root as NSString).appendingPathComponent("antigravity"))
        let env = AntigravityLoginCoordinator.agentEnvironment(store: store)
        #expect(env["HOME"] == store.home)
        #expect(env["DISPLAY"] != nil)
        #expect(env["BROWSER"] == (store.binDirectory as NSString).appendingPathComponent("xdg-open"))
        #expect(env["PATH"]?.hasPrefix(store.binDirectory + ":") == true)
        // No provider credential rides into the login box.
        #expect(Set(env.keys).isDisjoint(with: NucleicCredentialPort.credentialVariableNames))
        #expect(
            AntigravityLoginCoordinator.initializeParams["clientInfo"]?["name"]?.stringValue == "Nucleic")
    }
    #endif

    // MARK: Bridge

    @Test func theBridgeConnectsToAgysLoopbackPortWithNode() {
        let argv = AntigravityCallbackBridge.argv(port: 33147)
        #expect(argv.first == "node")
        #expect(argv.last == "33147")
        #expect(AntigravityCallbackBridge.script.contains("'127.0.0.1'"))
    }
}
