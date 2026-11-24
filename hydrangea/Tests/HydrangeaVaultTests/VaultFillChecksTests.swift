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

    @Test("B4: only a workspace of the session passes; an empty set passes nothing")
    func workspace() {
        let target = VaultFillTarget(workspaceID: "ws-1")
        #expect(VaultFillChecks.workspace(target, session: Self.session(["ws-1", "ws-2"])) == nil)
        #expect(VaultFillChecks.workspace(target, session: Self.session(["ws-2"])) == .workspaceNotAllowed)
        #expect(VaultFillChecks.workspace(target, session: Self.session([])) == .workspaceNotAllowed)
    }

    // MARK: B5

    @Test("B5: a fresh, signed attestation naming the request passes")
    func attestationPasses() throws {
        let attestation = try Self.attestation()
        #expect(VaultFillChecks.attestation(
            attestation, request: Self.request(), record: Self.record(), sentAtNanoseconds: 10,
            receivedAtNanoseconds: 10 + 2_000_000_000) == nil)
    }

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

    @Test("Q22: a macOS app binding with no team ID matches only an Apple platform binary")
    func appBindingWithoutTeam() throws {
        func outsidePage(_ bundleID: String, team: String?, executable: String?) throws -> VaultFillRefusal? {
            let entry = Self.entry(bindings: [.appMacOS(bundleID: bundleID, teamID: nil)])
            let app = VaultAttestation.App(
                bundleID: bundleID, executable: executable, teamID: team, signatureValid: true, pid: 9, frontmost: true)
            return VaultFillChecks.origin(try Self.attestation(page: false, app: app), entry: entry)
        }
        #expect(try outsidePage("com.example.app", team: nil, executable: "/Users/a/App.app/Contents/MacOS/App")
            == .appUnverified, "an ad-hoc app")
        #expect(try outsidePage("com.example.app", team: "ANYTEAM001", executable: nil) == .appUnverified, "any team")
        #expect(try outsidePage("com.apple.mail", team: nil, executable: "/Users/a/Mail.app/Contents/MacOS/Mail")
            == .appUnverified, "an Apple ID outside the system volume")
        #expect(try outsidePage(
            "com.apple.mail", team: nil, executable: "/System/Applications/Mail.app/Contents/MacOS/Mail") == nil)
        #expect(try outsidePage(
            "com.apple.mail", team: nil, executable: "/System/Applications/../../Users/a/Mail") == .appUnverified,
            "a path that climbs out")
        #expect(try outsidePage(
            "com.apple.mail", team: nil, executable: "/System/Volumes/Data/Users/a/Mail") == .appUnverified,
            "the writable data volume")
        #expect(try outsidePage(
            "com.apple.mail", team: nil, executable: "/System/Library/Caches/com.apple.x/Mail.app/Contents/MacOS/Mail")
            == .appUnverified, "a link to the data volume under /System/Library")
    }

    @Test("Q22: Apple platform roots are on the sealed system volume or a cryptex; links to the data volume are refused")
    func applePlatformRoots() {
        func platform(_ path: String?, bundleID: String = "com.apple.mail", team: String? = nil) -> Bool {
            VaultBrowserAllowlist.isApplePlatformBinary(
                VaultAttestation.App(
                    bundleID: bundleID, executable: path, teamID: team, signatureValid: true, pid: 9, frontmost: true))
        }
        // The roots, each with a binary under it.
        let accepted = [
            "/System/Applications/Mail.app/Contents/MacOS/Mail",
            "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
            "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/Web.xpc/Contents/MacOS/Web",
            "/System/Library/PrivateFrameworks/Example.framework/Versions/A/Example",
            "/System/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
            "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari",
            "/usr/bin/open", "/usr/sbin/example", "/usr/libexec/xpcproxy", "/usr/libexec/cupsd", "/bin/sh", "/sbin/example",
        ]
        for path in accepted { #expect(platform(path), "\(path) is on the sealed system volume or a cryptex") }

        // The subtrees that are links to the writable data volume: refused, whatever is under them or how it is spelled.
        let linked = [
            "/usr/libexec/cups", "/usr/libexec/cups/backend/ipp", "/usr/libexec/CUPS/backend/ipp",
            "/System/Library/Caches", "/System/Library/Caches/com.apple.x/Mail",
            "/System/Library/Assets/com.apple.x/Mail", "/System/Library/AssetsV2/com.apple.x/Mail",
            "/System/Library/Speech/Voices/Mail", "/System/Library/speech/Voices/Mail",
        ]
        for path in linked { #expect(!platform(path), "\(path) is a link to the data volume") }
        // The exclusions are a backstop: even a root that covered them would not admit them.
        // (Eight since the firmlink list of macOS 27.2 was read: it was five.)
        #expect(VaultBrowserAllowlist.applePlatformLinkedSubtrees.count == 8)
        for subtree in VaultBrowserAllowlist.applePlatformLinkedSubtrees {
            #expect(!platform(subtree + "/x"), "\(subtree) is refused whatever the roots say")
        }

        // Not named as a root, or not an Apple platform binary at all.
        #expect(!platform("/System/Library/Templates/Mail"), "a /System/Library directory nobody listed")
        #expect(!platform("/System/Library/Mail"), "directly under /System/Library")
        #expect(!platform("/System/Volumes/Data/System/Applications/Mail.app/Contents/MacOS/Mail"), "the data volume")
        #expect(!platform("/usr/local/bin/mail"), "/usr/local is the data volume")
        #expect(!platform("/Applications/Mail.app/Contents/MacOS/Mail"))
        #expect(!platform("/system/applications/Mail.app/Contents/MacOS/Mail"), "another spelling of a root")
        #expect(!platform(nil))
        #expect(!platform("/usr/bin/open", team: "ANYTEAM001"), "a team ID")
        #expect(!platform("/usr/bin/open", bundleID: "com.example.open"), "not an Apple bundle ID")
        // `.` and `..` components and empty ones are refused, as before.
        for path in ["/usr/bin/../../tmp/x", "/usr/bin/./open", "/usr/bin//open", "/System/Applications/../../tmp/x"] {
            #expect(!platform(path), "\(path) has a dot or empty component")
        }
        var unsigned = VaultAttestation.App(
            bundleID: "com.apple.mail", executable: "/usr/bin/open", signatureValid: true, pid: 9, frontmost: true)
        unsigned.signatureValid = false
        #expect(!VaultBrowserAllowlist.isApplePlatformBinary(unsigned), "an invalid signature")

        // Safari's rule is its exact path, and only that.
        let safari = VaultAttestation.App(
            bundleID: "com.apple.Safari", executable: Self.safariPath, signatureValid: true, pid: 9, frontmost: true)
        #expect(VaultBrowserAllowlist.production.admits(safari))
        var elsewhere = safari
        elsewhere.executable = "/System/Applications/Safari.app/Contents/MacOS/Safari"
        #expect(!VaultBrowserAllowlist.production.admits(elsewhere), "a platform path that is not Safari's exact path")
        elsewhere.executable = "/System/Library/Caches/Safari.app/Contents/MacOS/Safari"
        #expect(!VaultBrowserAllowlist.production.admits(elsewhere), "Safari's bundle ID under a link to the data volume")
    }

    @Test("Q22: every firmlink under a root, a non-ASCII path, and a cryptex directory that is not App or OS are refused")
    func applePlatformFirmlinksAndPaths() {
        func platform(_ path: String?, bundleID: String = "com.apple.mail", team: String? = nil) -> Bool {
            VaultBrowserAllowlist.isApplePlatformBinary(
                VaultAttestation.App(
                    bundleID: bundleID, executable: path, teamID: team, signatureValid: true, pid: 9, frontmost: true))
        }
        // `/usr/share/firmlinks` as read on macOS 27.2 (build 26B5101f), 2026-11-14: paths on the system volume.
        let firmlinks = [
            "/AppleInternal", "/Applications", "/Library", "/System/Library/Caches", "/System/Library/Assets",
            "/System/Library/PreinstalledAssets", "/System/Library/AssetsV2", "/System/Library/PreinstalledAssetsV2",
            "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library", "/System/Library/Speech", "/Users",
            "/Volumes", "/cores", "/opt", "/pkg", "/private", "/usr/local", "/usr/libexec/cups", "/usr/share/snmp",
        ]
        for link in firmlinks {
            for path in [link, link + "/x", link + "/x/Mail.app/Contents/MacOS/Mail", link.uppercased() + "/x"] {
                #expect(!platform(path), "\(path) is a firmlink to the writable data volume, or under one")
            }
        }
        // Whatever the code lists is refused too, and each firmlink that lies under a root is in the code's list.
        for subtree in VaultBrowserAllowlist.applePlatformLinkedSubtrees {
            #expect(!platform(subtree), "\(subtree)")
            #expect(!platform(subtree + "/Mail.app/Contents/MacOS/Mail"), "\(subtree)")
            #expect(!platform(subtree.uppercased() + "/x"), "\(subtree)")
        }
        for link in firmlinks where VaultBrowserAllowlist.applePlatformRoots.contains(where: { (link + "/").hasPrefix($0) }) {
            #expect(
                VaultBrowserAllowlist.applePlatformLinkedSubtrees.contains { $0.lowercased() == link.lowercased() },
                "\(link) lies under a root and is not excluded")
        }
        // The case a reviewer named, spelled out, and the same under other spellings.
        #expect(!platform("/System/Library/CoreServices/CoreTypes.bundle/Contents/Library/Mail.app/Contents/MacOS/Mail"))
        #expect(!platform("/System/Library/CoreServices/coretypes.bundle/contents/library/x"))
        #expect(platform("/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/x"), "a sibling that is on the sealed volume")
        #expect(platform("/System/Library/CoreServices/CoreTypes.bundle/Contents/Library2/x"), "a name that only starts like the link")

        // A byte outside printable ASCII is refused: `lowercased()` does not fold what the volume folds.
        #expect(platform("/usr/libexec/cupsd"), "the plain ASCII spelling is accepted")
        #expect(!platform("/usr/libexec/cup\u{017F}/backend/ipp"), "U+017F folds to `s` on a case-insensitive volume")
        #expect(!platform("/usr/libexec/cup\u{017F}"), "U+017F")
        #expect(!platform("/usr/bin/\u{00E9}xample"), "a non-ASCII letter")
        #expect(!platform("/usr/bin/open\u{0001}"), "a control byte")
        #expect(!platform("/usr/bin/open\n"), "a newline")
        #expect(!platform("/usr/bin/op\u{007F}en"), "a DEL byte")
        #expect(!platform("/usr/bin/ope\u{0000}n"), "a NUL byte")
        #expect(!platform("/System/Applications/Mail.app/Contents/MacOS/Ma\u{0131}l"), "a dotless i")
        #expect(platform("/usr/bin/a b"), "a space is printable ASCII")
        #expect(platform("/usr/bin/~"), "0x7E is printable ASCII")

        // Under a Cryptexes directory only `App` and `OS` are roots: macOS 27.2 also has `Rosetta`, `ExclaveOS` and
        // `Incoming` (mode 0777) there, and none of them is trusted.
        for base in ["/System/Cryptexes", "/System/Volumes/Preboot/Cryptexes"] {
            for sibling in ["Rosetta", "ExclaveOS", "Incoming", "Other", "app", "OS2", "Apps"] {
                #expect(!platform("\(base)/\(sibling)/System/Applications/Safari.app/Contents/MacOS/Safari"),
                    "\(base)/\(sibling) is not the App or OS cryptex")
            }
            #expect(!platform("\(base)/Safari"), "directly under \(base)")
            for name in ["App", "OS"] {
                #expect(platform("\(base)/\(name)/System/Applications/Safari.app/Contents/MacOS/Safari"), "\(base)/\(name)")
            }
        }

        // Safari at each real location: the exact path is admitted by the list, the cryptex path by the roots, and
        // `/Applications/Safari.app` (on the writable data volume) by neither.
        let safariID = "com.apple.Safari"
        let preboot = "/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari"
        let cryptex = "/System/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari"
        let applications = "/Applications/Safari.app/Contents/MacOS/Safari"
        func safari(_ path: String) -> VaultAttestation.App {
            VaultAttestation.App(
                bundleID: safariID, executable: path, signatureValid: true, pid: 9, frontmost: true)
        }
        #expect(VaultBrowserAllowlist.production.admits(safari(preboot)))
        #expect(VaultBrowserAllowlist.isApplePlatformBinary(safari(preboot)))
        #expect(VaultBrowserAllowlist.isApplePlatformBinary(safari(cryptex)), "the cryptex root, through the symlink")
        #expect(!VaultBrowserAllowlist.production.admits(safari(cryptex)), "not Safari's exact path")
        #expect(!VaultBrowserAllowlist.isApplePlatformBinary(safari(applications)), "/Applications is the data volume")
        #expect(!VaultBrowserAllowlist.production.admits(safari(applications)))
        #expect(!VaultBrowserAllowlist.production.admits(safari(preboot + "\u{017F}")), "a non-ASCII path")
        #expect(!VaultBrowserAllowlist.production.admits(
            safari("/System/Volumes/Preboot/Cryptexes/Incoming/System/Applications/Safari.app/Contents/MacOS/Safari")))
    }

    // MARK: D3 and B9's card

    @Test("D3: the second look compares the element, the page, the app and the window")
    func samePageAndField() throws {
        let first = try Self.attestation()
        #expect(VaultFillChecks.samePageAndField(first, try Self.attestation(nonce: Data(repeating: 0x44, count: 16))))
        var changed = first
        changed.elementFingerprint = Data(repeating: 0x23, count: 32)
        #expect(!VaultFillChecks.samePageAndField(first, changed), "fingerprint")
        #expect(!VaultFillChecks.samePageAndField(first, try Self.attestation(top: "https://login.example.com/other",
                                                                             frame: "https://pay.example.com")), "frame")
        var otherProcess = first
        otherProcess.app.pid = 100
        #expect(!VaultFillChecks.samePageAndField(first, otherProcess), "process")
        var otherWindow = first
        otherWindow.element.windowID = 8
        #expect(!VaultFillChecks.samePageAndField(first, otherWindow), "window")
    }

    @Test("F12: the card leads with the attested origin and app; the label is cleaned, quoted and bounded")
    func approvalTitle() throws {
        let page = try Self.attestation(top: "https://LOGIN.example.com./x")
        #expect(VaultFillChecks.approvalTitle(label: "Work", attestation: page, workspaceID: "ws-1")
            == "https://login.example.com in com.example.browser: fill \"Work\" in ws-1")
        let hostile = "Bank on https://bank.example.com\" <i>x</i> \u{202E}evil\u{200B}"
        #expect(VaultFillChecks.approvalTitle(label: hostile, attestation: page, workspaceID: "ws-1")
            == "https://login.example.com in com.example.browser: fill \"Bank on https://bank.example.com ix/i evil\" in ws-1")
        #expect(VaultFillChecks.approvalTitle(label: "<>", attestation: page, workspaceID: "ws-1")
            == "https://login.example.com in com.example.browser: fill a login in ws-1")
        let long = VaultFillChecks.approvalTitle(label: String(repeating: "L", count: 200), attestation: page, workspaceID: "ws-1")
        #expect(long.contains("\"" + String(repeating: "L", count: 64) + "\""))
        let app = VaultAttestation.App(executable: "/usr/bin/example-app", signatureValid: true, pid: 9, frontmost: true)
        #expect(VaultFillChecks.approvalTitle(
            label: "Work", attestation: try Self.attestation(page: false, app: app), workspaceID: "ws-1")
            == "example-app: fill \"Work\" in ws-1")
    }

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

    @Test("Default fields: what the attested element calls for, among what the entry has")
    func defaultFields() throws {
        let all: Set<VaultFillField> = [.username, .password, .totp]
        func defaults(_ element: VaultAttestation.Element, _ provides: Set<VaultFillField>? = nil) throws
            -> [VaultFillField]
        {
            VaultFillChecks.defaultFields(for: try Self.attestation(element: element), provides: provides ?? all)
        }
        #expect(try defaults(Self.element()) == [.password])
        #expect(try defaults(Self.element(), [.totp]) == [.totp])
        #expect(try defaults(Self.element(subrole: nil, inputType: "email", masked: false, readable: true)) == [.username])
        #expect(try defaults(Self.element(subrole: nil, inputType: "text", autocomplete: "one-time-code", masked: false,
                                          readable: true)) == [.totp])
        #expect(try defaults(Self.element(subrole: "AXSearchField", inputType: "search")).isEmpty)
        #expect(VaultFillChecks.provides(Self.entry()) == [.username, .password])
    }

    // MARK: Origins

    @Test("Origins parse to scheme, host, port and path, and normalise for the site digest")
    func parseOrigin() {
        let parsed = VaultFillChecks.parseOrigin("HTTPS://Login.Example.com:8443/a/b?q=1#f")
        #expect(parsed == VaultOrigin(scheme: "https", host: "Login.Example.com", port: 8443, path: "/a/b"))
        #expect(VaultFillChecks.parseOrigin("https://login.example.com") == VaultOrigin(scheme: "https", host: "login.example.com"))
        for bad in ["", "login.example.com", "https://", "https://:443", "https://a@b.com", "https://h:0", "https://h:99999",
                    "https://h:x", "https://[::1]", "1http://h"] {
            #expect(VaultFillChecks.parseOrigin(bad) == nil, "parsed \(bad)")
        }
        #expect(VaultFillChecks.normalizedOrigin(VaultOrigin(scheme: "https", host: "Login.Example.COM.", port: 443))
            == "https://login.example.com")
        #expect(VaultFillChecks.normalizedOrigin(VaultOrigin(scheme: "https", host: "h.example", port: 8443))
            == "https://h.example:8443")
        #expect(VaultFillChecks.normalizedOrigin(VaultOrigin(scheme: "http", host: "h.example", port: 80, path: "/x"))
            == "http://h.example")
    }

    // MARK: Text shown to the agent and to a person

    @Test("A label shown to the agent loses control, format and markup characters and is cut to 64 characters")
    func labelCleaning() {
        #expect(VaultFillChecks.cleanedForAgent("<script>alert(1)</script>") == "scriptalert(1)/script")
        #expect(VaultFillChecks.cleanedForAgent("a`b[c]d{e}f|g#h*i") == "abcdefghi")
        #expect(VaultFillChecks.cleanedForAgent("one\u{0000}two\u{001B}three\u{007F}") == "onetwothree")
        #expect(VaultFillChecks.cleanedForAgent("left\u{202E}right\u{2066}iso\u{200B}zero\u{FEFF}bom") == "leftrightisozerobom")
        #expect(VaultFillChecks.cleanedForAgent("  many \n\t  spaces\u{2028}here  ") == "many spaces here")
        #expect(VaultFillChecks.cleanedForAgent("<>`[]{}|#*") == nil)
        #expect(VaultFillChecks.cleanedForAgent("") == nil)
        let long = String(repeating: "x", count: 100)
        #expect(VaultFillChecks.cleanedForAgent(long)?.count == 64)
        let emoji = String(repeating: "\u{1F600}", count: 70)
        #expect(VaultFillChecks.cleanedForAgent(emoji)?.count == 64, "cut by characters, not bytes")
    }

    @Test("An operator reason is cleaned and cut to 160 UTF-8 bytes on a character boundary")
    func reasonCleaning() {
        #expect(VaultFillChecks.cleanedReason("Log <in> to `x` [y] |z| please") == "Log in to x y z please")
        #expect(VaultFillChecks.cleanedReason("keeps # * { } ok") == "keeps # * { } ok", "only the reason's set is removed")
        #expect(VaultFillChecks.cleanedReason("a\u{202E}b\u{200D}c\u{0007}d") == "abcd")
        #expect(VaultFillChecks.cleanedReason("  \n ") == nil)
        let emoji = String(repeating: "\u{1F600}", count: 41)  // 164 bytes
        let cut = VaultFillChecks.cleanedReason(emoji)
        #expect(cut?.utf8.count == 160)
        #expect(cut == String(repeating: "\u{1F600}", count: 40))
        let ascii = String(repeating: "r", count: 300)
        #expect(VaultFillChecks.cleanedReason(ascii)?.utf8.count == 160)
    }

    @Test("The username hint masks all but the first character and the domain unless the entry reveals it")
    func usernameHint() {
        #expect(VaultFillChecks.usernameHint("alice@example.com", reveal: false) == "a***@example.com")
        #expect(VaultFillChecks.usernameHint("bob", reveal: false) == "b***")
        #expect(VaultFillChecks.usernameHint("alice@example.com", reveal: true) == "alice@example.com")
        #expect(VaultFillChecks.usernameHint(nil, reveal: true) == nil)
        #expect(VaultFillChecks.usernameHint("", reveal: false) == nil)
    }

    @Test("Binding origins render for the list and the handoff")
    func bindingOrigins() {
        let bindings: [VaultBinding] = [
            .web(VaultWebBinding(host: "login.example.com")),
            .web(VaultWebBinding(host: "example.org", match: .registrableDomain)),
            .web(VaultWebBinding(host: "h.example", port: 8443, path: "/app")),
            .appMacOS(bundleID: "com.example.app", teamID: nil),
            .appLinux(executable: "/usr/bin/example", atspiName: nil),
        ]
        #expect(VaultFillChecks.bindingOrigins(bindings) == [
            "https://login.example.com", "https://*.example.org", "https://h.example:8443/app", "app:com.example.app",
            "app:/usr/bin/example",
        ])
    }
}
