import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaVault

// The broker's pure checks (credential vault plan §6.2.3 table B: B4's workspace check, B5 to B7; §3.5), the origin
// parser, and the text cleaners for a label shown to the agent (owner decision w) and an operator reason shown to a
// person (§6.2.3 "Operator handoff"). No secret is involved here: the entries carry ordinary placeholder values.

@Suite("Vault fill checks")
struct VaultFillChecksTests {
    static let keys = VaultExecutorKeys()
    static let otherKeys = VaultExecutorKeys()
    static let executorID = "6f1c2d3e-4a5b-4c6d-8e7f-90a1b2c3d4e5"
    static let nonce = Data(repeating: 0x11, count: 16)

    static func record(workspaceID: String? = "ws-1") -> VaultExecutorRecord {
        VaultExecutorRecord(
            executorID: executorID, executorClass: "hydrangea.fake", tier: "B", signingKey: keys.signingPublicKey,
            sealingKey: keys.sealingPublicKey, hostDeviceID: "host-device", workspaceID: workspaceID, version: 1)
    }

    static func request(workspaceID: String = "ws-1") -> VaultAttestRequest {
        VaultAttestRequest(executorID: executorID, nonce: nonce, target: VaultFillTarget(workspaceID: workspaceID))
    }

    static func element(
        role: String = "AXTextField", subrole: String? = "AXSecureTextField", inputType: String? = "password",
        autocomplete: String? = nil, masked: Bool = true, readable: Bool = false
    ) -> VaultAttestation.Element {
        VaultAttestation.Element(
            role: role, subrole: subrole, inputType: inputType, autocomplete: autocomplete, masked: masked,
            valueReadable: readable, length: 0, focused: true, enabled: true, hitTestVisible: true, windowMain: true,
            windowMinimized: false, frame: [1, 2, 3, 4], windowID: 7)
    }

    static func attestation(
        top: String = "https://login.example.com", frame: String? = nil, page: Bool = true,
        element: VaultAttestation.Element? = nil, app: VaultAttestation.App? = nil,
        fillMode: VaultFillMode = .axSet, nonce: Data? = nil, deviceID: String = "host-device",
        workspaceID: String = "ws-1", signedBy signer: VaultExecutorKeys? = nil
    ) throws -> VaultAttestation {
        let unsigned = VaultAttestation(
            executorID: VaultFillChecksTests.executorID, deviceID: deviceID, workspaceID: workspaceID,
            nonce: nonce ?? VaultFillChecksTests.nonce, atMilliseconds: 1,
            app: app ?? VaultAttestation.App(
                bundleID: "com.example.browser", teamID: "TEAM000001", signatureValid: true, pid: 99, frontmost: true),
            page: page ? VaultAttestation.Page(topOrigin: top, frameOrigin: frame ?? top, secureContext: true) : nil,
            element: element ?? VaultFillChecksTests.element(), fillMode: fillMode,
            elementFingerprint: Data(repeating: 0x22, count: 32))
        let keys = signer ?? VaultFillChecksTests.keys
        return try unsigned.signed(with: keys.sign)
    }

    static func entry(
        bindings: [VaultBinding] = [.web(VaultWebBinding(host: "login.example.com"))], sso: [String] = []
    ) -> VaultEntry {
        VaultEntry(
            id: VaultTestData.uuid(7), clock: VaultEntryClock(ms: 1, deviceID: "author"),
            lineage: VaultTestData.lineage, label: "Checks", kind: .webLogin, username: "placeholder-user",
            secret: .password("placeholder"), bindings: bindings, ssoOrigins: sso)
    }

    /// The browser `attestation(...)` names by default: not a shipped browser, so B6 admits it only through this list.
    static let browsers = VaultBrowserAllowlist.production.adding(
        .macOS(bundleID: "com.example.browser", teamID: "TEAM000001"))

    static func session(_ workspaces: Set<String>) -> VaultSessionContext {
        VaultSessionContext(
            sessionID: "session-checks", requesterDeviceID: "broker", leaseToken: "token", workspaceIDs: workspaces)
    }

    // MARK: B4

    // MARK: B5

    @Test("B5: age over 2 s, a clock that ran backwards, and every mismatch are attestationInvalid")
    func attestationRefusals() throws {
        func check(
            _ attestation: VaultAttestation, record: VaultExecutorRecord? = nil, sent: UInt64 = 100,
            received: UInt64 = 200
        ) -> VaultFillRefusal? {
            VaultFillChecks.attestation(
                attestation, request: VaultFillChecksTests.request(),
                record: record ?? VaultFillChecksTests.record(), sentAtNanoseconds: sent,
                receivedAtNanoseconds: received)
        }
        let good = try Self.attestation()
        #expect(check(good, sent: 0, received: 2_000_000_001) == .attestationInvalid, "too old")
        #expect(check(good, sent: 500, received: 400) == .attestationInvalid, "received before sent")
        #expect(check(try Self.attestation(nonce: Data(repeating: 0x33, count: 16))) == .attestationInvalid, "nonce")
        #expect(check(try Self.attestation(deviceID: "another-device")) == .attestationInvalid, "device")
        #expect(check(try Self.attestation(workspaceID: "ws-2")) == .attestationInvalid, "workspace")
        #expect(check(try Self.attestation(signedBy: Self.otherKeys)) == .attestationInvalid, "signature")
        #expect(check(good, record: Self.record(workspaceID: "ws-9")) == .attestationInvalid, "record workspace")
        let noPid = try Self.attestation(
            app: VaultAttestation.App(bundleID: "com.example.browser", signatureValid: true, pid: 0, frontmost: true))
        #expect(check(noPid) == .attestationInvalid, "no process")
        var changed = good
        changed.element.masked = false
        #expect(check(changed) == .attestationInvalid, "a field changed after signing")
        // The executor's own clock is never read: an attestation stamped far off passes when it arrives in time.
        var stamped = VaultAttestation(
            executorID: Self.executorID, deviceID: "host-device", workspaceID: "ws-1", nonce: Self.nonce,
            atMilliseconds: 0, app: good.app, page: good.page, element: good.element, fillMode: .axSet,
            elementFingerprint: good.elementFingerprint)
        stamped.atMilliseconds = UInt64.max / 2
        #expect(check(try stamped.signed(with: Self.keys.sign)) == nil)
    }

    // MARK: B6

    @Test("B6: frame and top must each match a binding; ssoOrigins count for the top only")
    func origins() throws {
        let entry = Self.entry(sso: ["https://accounts.example.org"])
        func origin(top: String, frame: String? = nil) throws -> VaultFillRefusal? {
            VaultFillChecks.origin(try Self.attestation(top: top, frame: frame), entry: entry, browsers: Self.browsers)
        }
        #expect(try origin(top: "https://login.example.com") == nil)
        #expect(try origin(top: "https://LOGIN.example.com./path?x=1#y") == nil, "case, trailing dot, path")
        #expect(try origin(top: "https://accounts.example.org", frame: "https://login.example.com") == nil, "sso top")
        #expect(try origin(top: "https://login.example.com", frame: "https://accounts.example.org") == .originMismatch,
                "sso never for the frame")
        #expect(try origin(top: "https://evil.example.net", frame: "https://login.example.com") == .originMismatch)
        #expect(try origin(top: "https://login.example.com", frame: "https://evil.example.net") == .originMismatch)
        #expect(try origin(top: "http://login.example.com") == .originMismatch, "http without allowInsecure")
        #expect(try origin(top: "https://login.example.com:8443") == .originMismatch, "another port")
        #expect(try origin(top: "https://l\u{00F6}gin.example.com") == .originMismatch, "non-ASCII host")
        #expect(try origin(top: "https://xn--lgin-5qa.example.com") == .originMismatch, "punycode is another host")
        #expect(try origin(top: "https://user@login.example.com") == .originMismatch, "userinfo")
        #expect(try origin(top: "login.example.com") == .originMismatch, "no scheme")

        let insecure = Self.entry(bindings: [.web(VaultWebBinding(scheme: "http", host: "intranet.example.com",
                                                                  allowInsecure: true))])
        #expect(VaultFillChecks.origin(
            try Self.attestation(top: "http://intranet.example.com"), entry: insecure, browsers: Self.browsers) == nil)
        let domain = Self.entry(bindings: [.web(VaultWebBinding(host: "example.com", match: .registrableDomain))])
        #expect(VaultFillChecks.origin(
            try Self.attestation(top: "https://a.b.example.com"), entry: domain, browsers: Self.browsers) == nil)
        #expect(VaultFillChecks.origin(
            try Self.attestation(top: "https://example.co.uk"), entry: domain, browsers: Self.browsers) == .originMismatch)
    }

    @Test("B6: a web fill needs a verified app; an element outside any page needs a matching app binding")
    func apps() throws {
        let web = Self.entry()
        #expect(VaultFillChecks.origin(try Self.attestation(), entry: web, browsers: Self.browsers) == nil)
        let unsigned = VaultAttestation.App(
            bundleID: "com.example.browser", teamID: "TEAM000001", signatureValid: false, pid: 9, frontmost: true)
        #expect(VaultFillChecks.origin(try Self.attestation(app: unsigned), entry: web, browsers: Self.browsers)
            == .appUnverified)
        let anonymous = VaultAttestation.App(signatureValid: true, pid: 9, frontmost: true)
        #expect(VaultFillChecks.origin(try Self.attestation(app: anonymous), entry: web, browsers: Self.browsers)
            == .appUnverified)
        #expect(VaultFillChecks.origin(try Self.attestation(page: false), entry: web) == .originUnattested)

        let mac = Self.entry(bindings: [.appMacOS(bundleID: "com.example.app", teamID: "TEAM000002")])
        let signed = VaultAttestation.App(
            bundleID: "com.example.app", teamID: "TEAM000002", signatureValid: true, pid: 9, frontmost: true)
        #expect(VaultFillChecks.origin(try Self.attestation(page: false, app: signed), entry: mac) == nil)
        var otherTeam = signed
        otherTeam.teamID = "TEAM000003"
        #expect(VaultFillChecks.origin(try Self.attestation(page: false, app: otherTeam), entry: mac) == .appUnverified)
        var invalid = signed
        invalid.signatureValid = false
        #expect(VaultFillChecks.origin(try Self.attestation(page: false, app: invalid), entry: mac) == .appUnverified)

        let linux = Self.entry(bindings: [.appLinux(executable: "/usr/bin/example", atspiName: nil)])
        let process = VaultAttestation.App(executable: "/usr/bin/example", signatureValid: false, pid: 9, frontmost: true)
        #expect(VaultFillChecks.origin(try Self.attestation(page: false, app: process), entry: linux) == nil)
        var elsewhere = process
        elsewhere.executable = "/tmp/example"
        #expect(VaultFillChecks.origin(try Self.attestation(page: false, app: elsewhere), entry: linux) == .appUnverified)
    }

    // MARK: B6, the browsers (Q22)

    static let safariPath = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari"

    @Test("Q22: a page is filled only in a browser on the list; a valid signature alone is not enough")
    func browserAllowlist() throws {
        let web = Self.entry()
        func page(_ app: VaultAttestation.App) throws -> VaultFillRefusal? {
            VaultFillChecks.origin(try Self.attestation(app: app), entry: web)
        }
        func mac(_ bundleID: String, team: String?, executable: String? = nil) -> VaultAttestation.App {
            VaultAttestation.App(
                bundleID: bundleID, executable: executable, teamID: team, signatureValid: true, pid: 9, frontmost: true)
        }
        func linux(_ executable: String) -> VaultAttestation.App {
            VaultAttestation.App(executable: executable, signatureValid: true, pid: 9, frontmost: true)
        }
        // On the production list.
        #expect(try page(mac("com.apple.Safari", team: nil, executable: Self.safariPath)) == nil, "Safari")
        #expect(try page(mac("org.mozilla.firefox", team: "43AQ936H96")) == nil, "Firefox")
        #expect(try page(linux("/usr/lib/firefox-esr/firefox-esr")) == nil, "Firefox ESR on Linux")
        #expect(try page(linux("/usr/lib/chromium/chromium")) == nil, "Chromium on Linux")
        // Not on it.
        #expect(try page(mac("com.example.agentapp", team: "AGENTTEAM1")) == .appUnverified, "any signed app")
        #expect(try page(mac("com.example.agentapp", team: nil, executable: "/Users/agent/App.app/Contents/MacOS/App"))
            == .appUnverified, "an ad-hoc app")
        #expect(try page(mac("org.mozilla.firefox", team: "OTHERTEAM1")) == .appUnverified, "Firefox's ID, another team")
        #expect(try page(mac("org.mozilla.firefox", team: nil)) == .appUnverified, "Firefox's ID, no team")
        #expect(try page(mac("com.google.chrome.for.testing", team: nil)) == .appUnverified, "Chrome for Testing")
        #expect(try page(mac("com.apple.Safari", team: nil)) == .appUnverified, "Safari's ID with no executable")
        #expect(try page(mac("com.apple.Safari", team: nil, executable: "/Applications/Safari.app/Contents/MacOS/Safari"))
            == .appUnverified, "Safari's ID run from a writable place")
        #expect(try page(mac("com.apple.Safari", team: "AGENTTEAM1", executable: Self.safariPath))
            == .appUnverified, "Safari's ID and path with a developer team")
        #expect(try page(linux("/tmp/chromium")) == .appUnverified, "a Linux executable elsewhere")
        var invalid = mac("org.mozilla.firefox", team: "43AQ936H96")
        invalid.signatureValid = false
        #expect(try page(invalid) == .appUnverified, "an invalid signature")
        // The list grows only by `adding`, which production code never calls.
        let added = VaultBrowserAllowlist.production.adding(.macOS(bundleID: "com.example.agentapp", teamID: "AGENTTEAM1"))
        #expect(VaultFillChecks.origin(
            try Self.attestation(app: mac("com.example.agentapp", team: "AGENTTEAM1")), entry: web, browsers: added) == nil)
        #expect(VaultBrowserAllowlist.production.rules.count == 4)
    }

    // MARK: D3 and B9's card

    // MARK: B7

    @Test("B7: secure, masked and foreground, in that order, for each requested field")
    func fields() throws {
        func check(
            _ element: VaultAttestation.Element, _ fields: [VaultFillField], fillMode: VaultFillMode = .axSet,
            recent: Bool = false, frontmost: Bool = true
        ) throws -> VaultFillRefusal? {
            let app = VaultAttestation.App(bundleID: "com.example.browser", signatureValid: true, pid: 9, frontmost: frontmost)
            return VaultFillChecks.fields(
                try Self.attestation(element: element, app: app, fillMode: fillMode), fields: fields,
                recentPasswordFill: recent)
        }
        let secure = Self.element()
        let plain = Self.element(subrole: nil, inputType: "text", masked: false, readable: true)
        let search = Self.element(subrole: "AXSearchField", inputType: "search", masked: false, readable: true)
        let area = Self.element(role: "AXTextArea", subrole: nil, inputType: nil, masked: false, readable: true)
        let otc = Self.element(subrole: nil, inputType: "text", autocomplete: "one-time-code", masked: false, readable: true)
        let linuxSecure = Self.element(role: "password text", subrole: nil, inputType: nil)
        let domPassword = Self.element(subrole: nil, inputType: "password")

        #expect(try check(secure, [.password]) == nil)
        #expect(try check(linuxSecure, [.password]) == nil)
        #expect(try check(domPassword, [.password], fillMode: .dom) == nil, "DOM evidence from a DOM executor")
        #expect(try check(domPassword, [.password]) == .fieldNotSecure, "input type alone is not evidence")
        #expect(try check(plain, [.password]) == .fieldNotSecure)
        #expect(try check(plain, [.username]) == nil)
        #expect(try check(secure, [.username]) == nil)
        #expect(try check(search, [.username]) == .fieldNotSecure)
        #expect(try check(area, [.username]) == .fieldNotSecure)
        #expect(try check(otc, [.totp]) == nil)
        #expect(try check(plain, [.totp]) == .fieldNotSecure)
        #expect(try check(plain, [.totp], recent: true) == nil, "after a password fill on this origin and window")
        #expect(try check(search, [.totp], recent: true) == .fieldNotSecure)
        #expect(try check(secure, []) == .fieldNotSecure)
        #expect(try check(Self.element(masked: false, readable: true), [.password]) == .fieldUnmasked)
        #expect(try check(Self.element(masked: true, readable: true), [.password]) == .fieldUnmasked)
        #expect(try check(secure, [.password], frontmost: false) == .notVisible)
        #expect(try check(plain, [.password], frontmost: false) == .fieldNotSecure, "the field check comes first")
        var minimised = secure
        minimised.windowMinimized = true
        #expect(try check(minimised, [.password]) == .notVisible)
        var unfocused = secure
        unfocused.focused = false
        #expect(try check(unfocused, [.password]) == .notVisible)
    }

    // MARK: Origins

    // MARK: Text shown to the agent and to a person

}
