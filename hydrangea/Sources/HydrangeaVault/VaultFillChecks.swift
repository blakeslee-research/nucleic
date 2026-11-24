import Foundation
import HydrangeaProtocol

// The broker's checks that read only an attestation, the session and the effective entry
// (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.4 "The broker's decision", §3.5, §6.2.3 table B: B4's workspace
// check and B5 to B7; §6.2.5 P3). Pure functions: no clock (the caller passes the monotonic instants), no store, no
// state. The broker runs them in table B's order, and runs B4's workspace check and B6 and B7 again on the re-read
// entry directly before sealing.
//
// Also here: the origin parser the checks and the site digest share, the two text cleaners for strings a hostile
// author or agent wrote that a model or a person will read (a label shown to the agent, owner decision w; an operator
// `reason` shown to a person, §6.2.3 "Operator handoff"), the approval card's title, and the browsers a web fill may go
// into (`VaultBrowserAllowlist`, owner decision Q22: fills go only into browsers identified by code signature).
//
// Nothing here reads a secret: the entry's secret, TOTP seed and history are never touched (only whether a value is
// present, for the fields an entry can provide).

package enum VaultFillChecks {
    /// B5's bound on an attestation's age: from the broker's send of `attest` to its receipt of the answer, on the
    /// broker's monotonic clock.
    package static let maximumAttestationAgeNanoseconds: UInt64 = 2_000_000_000
    /// §3.5 "TOTP": a password fill for the same entry on the same origin and window this recently lets a TOTP fill a
    /// plain (unmasked) field.
    package static let totpAfterPasswordMilliseconds: Int64 = 300_000
    /// Owner decision w: a label shown to the agent is at most this many characters.
    package static let maximumLabelCharacters = 64
    /// §6.2.3 "Operator handoff": the agent's reason is at most this many UTF-8 bytes.
    package static let maximumReasonBytes = 160

    // MARK: B4 (first half)

    /// B4's first check: the target's workspace is one this session may fill into (`VaultSessionContext.workspaceIDs`,
    /// from the host's session resolver). The agent chooses the target, so a workspace outside the session, or one it
    /// made up, is `workspaceNotAllowed`, a misfill. An empty set refuses everything.
    package static func workspace(_ target: VaultFillTarget, session: VaultSessionContext) -> VaultFillRefusal? {
        session.workspaceIDs.contains(target.workspaceID) ? nil : .workspaceNotAllowed
    }

    // MARK: B5

    /// B5: the attestation verifies under the executor's signing key; it names this request's nonce, executor and
    /// workspace and the executor's host as its device; it arrived at most 2 s after the broker sent the request
    /// (`receivedAt - sentAt` on the broker's monotonic clock; `atMilliseconds`, the executor host's clock, is never
    /// read); and its element is in its app (a real process: `pid > 0`). Any failure is `attestationInvalid`. Single
    /// use of the nonce is the broker's state, not this function's.
    package static func attestation(
        _ attestation: VaultAttestation, request: VaultAttestRequest, record: VaultExecutorRecord,
        sentAtNanoseconds: UInt64, receivedAtNanoseconds: UInt64
    ) -> VaultFillRefusal? {
        guard receivedAtNanoseconds >= sentAtNanoseconds,
            receivedAtNanoseconds - sentAtNanoseconds <= maximumAttestationAgeNanoseconds
        else { return .attestationInvalid }
        guard attestation.verify(executorSigningKey: record.signingKey),
            attestation.nonce == request.nonce,
            attestation.executorID == request.executorID, attestation.executorID == record.executorID,
            attestation.deviceID == record.hostDeviceID,
            attestation.workspaceID == request.target.workspaceID,
            record.workspaceID == nil || record.workspaceID == attestation.workspaceID,
            attestation.app.pid > 0
        else { return .attestationInvalid }
        return nil
    }

    // MARK: B6

    /// B6, for a web page (`attestation.page` present): the frame origin satisfies one of the entry's web bindings, and
    /// the top origin satisfies one of them or is one of the entry's `ssoOrigins` (the top only), each by
    /// `VaultOriginMatcher` (https, or http only where a binding allows it; registrable domains from the bundled public
    /// suffix list). An origin that does not parse, or an entry with no web binding, is `originMismatch`. Then the app:
    /// it must be one of `browsers` (owner decision Q22: a browser identified by its code signature, macOS by bundle ID
    /// and team ID or as an Apple platform binary by path, Linux by executable path; see `VaultBrowserAllowlist`), whose
    /// signature the executor found valid (`signatureValid`, which an ad-hoc signature also passes; on Linux the
    /// executor reports it for an allowlisted executable), else `appUnverified`. The broker does not rely on
    /// `signatureValid` alone for identity: V0 found that an ad-hoc signed app passes the validity check, so an app the
    /// agent built and launched, showing a web area with the right URL and a secure field, would otherwise receive the
    /// secret. Identity is the allowlist: a bundle ID with its team ID, or an Apple platform binary by its path.
    ///
    /// `browsers` defaults to `.production`; only a test passes another list (the fake executor's page is a browser
    /// nobody ships).
    ///
    /// For an element with no web area (`page` nil): an entry with app bindings needs one to match (macOS: the bundle
    /// ID, a valid signature and the team ID the binding names, or, for a binding that names no team, an Apple platform
    /// binary; Linux: the executable path), else `appUnverified`; an entry with no app binding is `originUnattested`
    /// (an address bar, or a field outside any page).
    package static func origin(
        _ attestation: VaultAttestation, entry: VaultEntry, browsers: VaultBrowserAllowlist = .production
    ) -> VaultFillRefusal? {
        guard let page = attestation.page else {
            let appBindings = entry.bindings.filter {
                if case .web = $0 { return false }
                return true
            }
            guard !appBindings.isEmpty else { return .originUnattested }
            return appBindings.contains { appBindingMatches($0, app: attestation.app) } ? nil : .appUnverified
        }
        guard let frame = parseOrigin(page.frameOrigin), let top = parseOrigin(page.topOrigin),
            VaultOriginMatcher.matchesAny(bindings: entry.bindings, origin: frame),
            VaultOriginMatcher.matchesAny(bindings: entry.bindings, origin: top)
                || VaultOriginMatcher.matchesTop(ssoOrigins: entry.ssoOrigins, topOrigin: top)
        else { return .originMismatch }
        let app = attestation.app
        guard app.signatureValid, app.bundleID?.isEmpty == false || app.executable?.isEmpty == false,
            browsers.admits(app)
        else { return .appUnverified }
        return nil
    }

    // MARK: D3, the second look

    /// Owner decision of 2026-11-14 (a second look after a slow approval): whether `second`, an attestation taken after
    /// the person answered, shows the same page and field as `first`, the one the person was asked about: the same
    /// element fingerprint, the same page (top and frame origins), the same app (bundle ID, executable, team ID, process)
    /// and the same fill mode and window. The broker refuses `elementChanged` when it does not (not counted as a misfill:
    /// a page may simply have timed out while the person decided), and runs the full re-check (B0 to B4, B6 to B8 on
    /// the entry read again) on `second` when it does.
    package static func samePageAndField(_ first: VaultAttestation, _ second: VaultAttestation) -> Bool {
        first.elementFingerprint == second.elementFingerprint
            && first.page?.topOrigin == second.page?.topOrigin
            && first.page?.frameOrigin == second.page?.frameOrigin
            && first.app.bundleID == second.app.bundleID && first.app.executable == second.app.executable
            && first.app.teamID == second.app.teamID && first.app.pid == second.app.pid
            && first.fillMode == second.fillMode && first.element.windowID == second.element.windowID
    }

    // MARK: B9, the approval card

    /// B9's card title (review finding F12): it leads with what the broker attested, the site's origin in normal form
    /// and the app (its bundle ID, or the file name of its executable), so the author's label cannot pass for the site:
    /// `https://bank.example in com.apple.Safari: fill "Bank" in workspace-1`. With no web area it leads with the app.
    /// The label is the author's text, so it is cleaned (`cleanedForAgent`), cut to 64 characters, stripped of quotation
    /// marks so it cannot close its own quotes, and shown in quotes; a label that cleans to nothing reads `a login`.
    package static func approvalTitle(label: String, attestation: VaultAttestation, workspaceID: String) -> String {
        let app = appName(attestation.app)
        var lead = app
        if let page = attestation.page, let top = parseOrigin(page.topOrigin) {
            lead = normalizedOrigin(top) + " in " + app
        }
        let unquoted = String(label.unicodeScalars.filter { !quotationMarks.contains($0) }.map(Character.init))
        let shown = cleanedForAgent(unquoted).map { "\"" + $0 + "\"" } ?? "a login"
        let workspace = cleanedForAgent(workspaceID, maximumCharacters: 128) ?? "a workspace"
        return lead + ": fill " + shown + " in " + workspace
    }

    /// The app as the card names it: its bundle ID, else the file name of its executable, cleaned; `an unknown app`
    /// when it names neither.
    package static func appName(_ app: VaultAttestation.App) -> String {
        if let bundleID = app.bundleID, let cleaned = cleanedForAgent(bundleID, maximumCharacters: 128) {
            return cleaned
        }
        if let executable = app.executable {
            let name = executable.split(separator: "/").last.map(String.init) ?? executable
            if let cleaned = cleanedForAgent(name, maximumCharacters: 128) { return cleaned }
        }
        return "an unknown app"
    }

    // MARK: B7

    /// B7, the §3.5 field checks as attested, for every requested field, in this order:
    /// 1. the field may take it (`fieldNotSecure`): a password needs a secure field (macOS subrole
    ///    `AXSecureTextField`, Linux role `password text`, or `input type=password` from a DOM-capable executor) and
    ///    never a plain field; a username may also go into a plain text field (`AXTextField` with no subrole, Linux
    ///    `entry` or `text`, `input type=text|email`), never a search field, text area or combo box; a TOTP code needs
    ///    a secure field, or a plain one that declares `autocomplete=one-time-code` or follows a password fill of the
    ///    same entry on the same origin and window within 5 minutes (`recentPasswordFill`), never a search field;
    /// 2. a secret going into a secure field is masked now (`fieldUnmasked`): masked and not readable;
    /// 3. the element is in the foreground (`notVisible`): the app frontmost, the element focused, enabled and
    ///    hit-test visible, its window main (when known) and not minimised.
    /// An empty `fields` is `fieldNotSecure` (nothing the element can take).
    package static func fields(
        _ attestation: VaultAttestation, fields: [VaultFillField], recentPasswordFill: Bool
    ) -> VaultFillRefusal? {
        let element = attestation.element
        let secure = isSecureField(element, fillMode: attestation.fillMode)
        let plain = isPlainTextField(element)
        let oneTimeCode = element.autocomplete?.lowercased() == "one-time-code"
        guard !fields.isEmpty else { return .fieldNotSecure }
        var secretIntoSecureField = false
        for field in fields {
            switch field {
            case .password:
                guard secure else { return .fieldNotSecure }
                secretIntoSecureField = true
            case .username:
                guard secure || plain else { return .fieldNotSecure }
            case .totp:
                if secure {
                    secretIntoSecureField = true
                } else {
                    guard plain, oneTimeCode || recentPasswordFill else { return .fieldNotSecure }
                }
            default:
                return .fieldNotSecure
            }
        }
        if secretIntoSecureField {
            guard element.masked, !element.valueReadable else { return .fieldUnmasked }
        }
        let visible = attestation.app.frontmost && element.focused && element.enabled && element.hitTestVisible
            && element.windowMain != false && element.windowMinimized != true
        return visible ? nil : .notVisible
    }

    /// The fields to fill when the agent named none (§3.4: "what the attested element calls for"), among those the
    /// entry can provide: a secure field takes the password, or the TOTP code for an entry with no password; a plain
    /// field declaring `one-time-code` takes the TOTP code; another plain field takes the username. Empty when the
    /// element calls for nothing the entry has (B7 then refuses `fieldNotSecure`).
    package static func defaultFields(
        for attestation: VaultAttestation, provides: Set<VaultFillField>
    ) -> [VaultFillField] {
        let element = attestation.element
        if isSecureField(element, fillMode: attestation.fillMode) {
            if provides.contains(.password) { return [.password] }
            if provides.contains(.totp) { return [.totp] }
            return []
        }
        if isPlainTextField(element) {
            if element.autocomplete?.lowercased() == "one-time-code" {
                return provides.contains(.totp) ? [.totp] : []
            }
            return provides.contains(.username) ? [.username] : []
        }
        return []
    }

    /// The fields an entry can fill: `password` when its secret is a non-empty password, `username` when it has a
    /// non-empty username, `totp` when it has a TOTP. Reads presence only, never a value into anything.
    package static func provides(_ entry: VaultEntry) -> Set<VaultFillField> {
        var fields: Set<VaultFillField> = []
        if entry.secret.field == .password, !entry.secret.value.isEmpty { fields.insert(.password) }
        if let username = entry.username, !username.isEmpty { fields.insert(.username) }
        if entry.totp != nil { fields.insert(.totp) }
        return fields
    }

    // MARK: Origins

    /// An attested origin or URL (`scheme://host[:port][/path][?query][#fragment]`) as a `VaultOrigin`: the scheme
    /// lowercased, the host as written (the matcher normalises and refuses a non-ASCII one), the path without query or
    /// fragment. nil for anything else: no `://`, an empty host, userinfo (`@`), a port that is not 1 to 65535.
    package static func parseOrigin(_ text: String) -> VaultOrigin? {
        guard text.utf8.count <= 2048, let schemeEnd = text.range(of: "://") else { return nil }
        let scheme = text[text.startIndex..<schemeEnd.lowerBound].lowercased()
        guard !scheme.isEmpty, scheme.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic) })
        else { return nil }
        var rest = Substring(text[schemeEnd.upperBound...])
        if let cut = rest.firstIndex(where: { $0 == "?" || $0 == "#" }) { rest = rest[rest.startIndex..<cut] }
        let authority: Substring
        var path: String?
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[rest.startIndex..<slash]
            path = String(rest[slash...])
        } else {
            authority = rest
        }
        guard !authority.isEmpty, !authority.contains("@"), !authority.contains("[") else { return nil }
        var host = authority
        var port: Int?
        if let colon = authority.lastIndex(of: ":") {
            host = authority[authority.startIndex..<colon]
            let digits = authority[authority.index(after: colon)...]
            guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
                let value = Int(digits), (1...65535).contains(value)
            else { return nil }
            port = value
        }
        guard !host.isEmpty else { return nil }
        if path == "" { path = nil }
        return VaultOrigin(scheme: scheme, host: String(host), port: port, path: path)
    }

    /// The origin in the normal form the site digest hashes (`VaultFillAuditFields.site(origin:entryID:)`):
    /// `scheme://host[:port]`, the host lowercased (ASCII only) with one trailing dot removed, the port only when it
    /// is not the scheme's default (443 for https, 80 for http), no path.
    package static func normalizedOrigin(_ origin: VaultOrigin) -> String {
        var host = String(decoding: origin.host.utf8.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }, as: UTF8.self)
        if host.hasSuffix(".") { host.removeLast() }
        let defaultPort = origin.scheme == "http" ? 80 : 443
        if let port = origin.port, port != defaultPort { return "\(origin.scheme)://\(host):\(port)" }
        return "\(origin.scheme)://\(host)"
    }

    /// The origins an entry's bindings name, for the list and the operator prompt: a web binding as
    /// `scheme://host[:port][path]` (a registrable-domain binding with `*.` before its host), an app binding as
    /// `app:<bundle ID>` or `app:<executable>`. The bindings are an author's text, so each part an author wrote (the
    /// scheme, host and path, the bundle ID, the executable) goes through `cleanedForAgent`; a binding whose host or
    /// identity cleans to nothing is left out.
    package static func bindingOrigins(_ bindings: [VaultBinding]) -> [String] {
        bindings.compactMap { binding -> String? in
            switch binding {
            case .web(let web):
                guard let scheme = cleanedForAgent(web.scheme, maximumCharacters: 16),
                    let host = cleanedForAgent(web.host, maximumCharacters: 256)
                else { return nil }
                let defaultPort = scheme == "http" ? 80 : 443
                var origin = scheme + "://" + (web.match == .registrableDomain ? "*." : "") + host
                if let port = web.port, port != defaultPort { origin += ":\(port)" }
                if let path = web.path, let cleaned = cleanedForAgent(path, maximumCharacters: 256) { origin += cleaned }
                return origin
            case .appMacOS(let bundleID, _):
                return cleanedForAgent(bundleID, maximumCharacters: 256).map { "app:" + $0 }
            case .appLinux(let executable, _):
                return cleanedForAgent(executable, maximumCharacters: 256).map { "app:" + $0 }
            }
        }
    }

    // MARK: Text shown to a model or a person

    /// Owner decision w: a string an author wrote, cleaned before an agent reads it. Control characters and the
    /// bidirectional and zero-width format characters are removed, as are the markup characters `<`, `>`, `` ` ``,
    /// `[`, `]`, `{`, `}`, `|`, `#` and `*`; runs of whitespace become one space; the result is trimmed and cut to
    /// `maximumCharacters` characters. nil when nothing is left.
    package static func cleanedForAgent(_ text: String, maximumCharacters: Int = maximumLabelCharacters) -> String? {
        let cleaned = folded(text, removing: Set("<>`[]{}|#*".unicodeScalars))
        guard !cleaned.isEmpty else { return nil }
        let cut = String(cleaned.prefix(maximumCharacters)).trimmingCharacters(in: .whitespaces)
        return cut.isEmpty ? nil : cut
    }

    /// §6.2.3 "Operator handoff": the agent's `reason`, cleaned before a person reads it. Control characters and the
    /// bidirectional and zero-width format characters are removed, as are `<`, `>`, `` ` ``, `[`, `]` and `|`; runs of
    /// whitespace become one space; the result is trimmed and cut to 160 UTF-8 bytes on a character boundary. nil
    /// when nothing is left (the prompt then leaves it out).
    package static func cleanedReason(_ text: String) -> String? {
        let cleaned = folded(text, removing: Set("<>`[]|".unicodeScalars))
        var result = ""
        var used = 0
        for character in cleaned {
            let size = String(character).utf8.count
            guard used + size <= maximumReasonBytes else { break }
            result.append(character)
            used += size
        }
        let trimmed = result.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The username hint the list shows (§3.2): the username itself when the entry reveals it, otherwise its first
    /// character, `***`, and, for an address, `@` and the domain (`a***@example.com`). Cleaned like a label.
    ///
    /// Kept as built (owner decision of 2026-11-14, D4): the hint is not a secrecy boundary. A username may be filled
    /// into a plain text field (B7), where the page, and so the agent driving it, can read it back in full; masking
    /// more of it here would protect nothing more.
    package static func usernameHint(_ username: String?, reveal: Bool) -> String? {
        guard let username, let first = username.first else { return nil }
        if reveal { return cleanedForAgent(username, maximumCharacters: 128) }
        // The parts taken from the username are cleaned on their own, before the mask is added: cleaning the whole
        // hint would strip the mask's own `*` (a markup character under decision w).
        var hint = (cleanedForAgent(String(first), maximumCharacters: 1) ?? "") + "***"
        if let at = username.lastIndex(of: "@") {
            let domain = String(username[username.index(after: at)...])
            if let domain = cleanedForAgent(domain, maximumCharacters: 120) { hint += "@" + domain }
        }
        return hint
    }

    // MARK: Private

    private static func isSecureField(_ element: VaultAttestation.Element, fillMode: VaultFillMode) -> Bool {
        if element.subrole == "AXSecureTextField" { return true }
        if element.role == "password text" { return true }
        // `input type=password` is evidence only from an executor that reads the DOM (§3.5).
        if fillMode == .dom, element.inputType?.lowercased() == "password" { return true }
        return false
    }

    /// A plain single-line text field that is not a search field, a text area or a combo box.
    private static func isPlainTextField(_ element: VaultAttestation.Element) -> Bool {
        let inputType = element.inputType?.lowercased()
        if let inputType, inputType != "text", inputType != "email" { return false }
        switch element.role {
        case "AXTextField":
            return element.subrole == nil
        case "entry", "text":
            return element.subrole == nil
        default:
            return false
        }
    }

    /// Quotation marks a label loses on the approval card (it is shown inside straight double quotes).
    private static let quotationMarks: Set<Unicode.Scalar> = [
        "\"", "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{00AB}", "\u{00BB}", "\u{2033}", "\u{FF02}",
    ]

    /// A macOS app binding that names a team needs that team; one that names none matches only an Apple platform
    /// binary (`VaultBrowserAllowlist.isApplePlatformBinary`): any developer, and any ad-hoc signature, can claim a
    /// bundle ID, so a bundle ID with a valid signature and no team proves nothing.
    private static func appBindingMatches(_ binding: VaultBinding, app: VaultAttestation.App) -> Bool {
        switch binding {
        case .web:
            return false
        case .appMacOS(let bundleID, let teamID):
            guard app.signatureValid, app.bundleID == bundleID else { return false }
            if let teamID, !teamID.isEmpty { return app.teamID == teamID }
            return VaultBrowserAllowlist.isApplePlatformBinary(app)
        case .appLinux(let executable, _):
            return app.executable == executable
        }
    }

    /// Removes control (Cc) and format (Cf: the bidirectional controls and isolates, zero-width spaces and joiners)
    /// characters and `removing`, turns every other whitespace or line separator into a space, and folds runs of
    /// spaces into one.
    private static func folded(_ text: String, removing: Set<Unicode.Scalar>) -> String {
        var output = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in text.unicodeScalars {
            let category = scalar.properties.generalCategory
            if scalar.properties.isWhitespace || category == .lineSeparator || category == .paragraphSeparator
                || scalar == "\t" || scalar == "\n" || scalar == "\r"
            {
                if !lastWasSpace { output.append(" ") }
                lastWasSpace = true
                continue
            }
            if category == .control || category == .format || removing.contains(scalar) { continue }
            output.append(scalar)
            lastWasSpace = false
        }
        var result = String(output)
        while result.hasSuffix(" ") { result.removeLast() }
        return result
    }
}

// MARK: - The browsers a web fill may go into

/// Owner decision Q22 (§10): a fill into a web page goes only into a browser identified by its code signature. B6
/// (`VaultFillChecks.origin`) refuses `appUnverified` for a page shown by any app this list does not admit.
///
/// The list is data, kept here and nowhere else. It grows by an owner decision per browser: add one `Rule` with what was
/// recorded on a real install of that browser (macOS: its bundle ID and the team ID of its signature, or, for an Apple
/// platform binary, its bundle ID and the executable path it runs from; Linux: its main executable's path), and a test.
/// What is here was recorded by the V0 spike (docs/spikes/VAULT_V0_RESULTS.md, items 6 and the browser table):
/// - Safari, an Apple platform binary with no team ID, run from the App cryptex;
/// - Firefox, team `43AQ936H96`;
/// - Linux: `/usr/lib/firefox-esr/firefox-esr` and `/usr/lib/chromium/chromium`.
/// Not here: Google Chrome (not recorded on a real install yet: its team ID is to be read there, then added by the owner)
/// and Chrome for Testing (no team ID: refused, as V0 concluded).
///
/// `.production` is the only list a caller gets without saying otherwise. A test that drives the fake executor passes
/// `.production.adding(_:)` with the fake's browser explicitly; nothing in production code names it.
package struct VaultBrowserAllowlist: Sendable, Equatable {
    package enum Rule: Sendable, Equatable, Hashable {
        /// macOS: a browser signed by a developer team: this bundle ID with this team ID.
        case macOS(bundleID: String, teamID: String)
        /// macOS: an Apple platform binary (no team ID) with this bundle ID, run from one of `executables` (absolute
        /// paths on the sealed system volume or in a system cryptex, where nothing but an OS update can write).
        case macOSApplePlatform(bundleID: String, executables: Set<String>)
        /// Linux: the browser's main executable, by absolute path (there is no code signature on Linux; this is weaker
        /// than macOS, §3.5 "Real app").
        case linux(executable: String)
    }

    package private(set) var rules: [Rule]

    private init(rules: [Rule]) {
        self.rules = rules
    }

    /// The browsers production admits (see the type's documentation for how this grows).
    package static let production = VaultBrowserAllowlist(rules: [
        .macOSApplePlatform(
            bundleID: "com.apple.Safari",
            executables: ["/System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/Safari"]),
        .macOS(bundleID: "org.mozilla.firefox", teamID: "43AQ936H96"),
        .linux(executable: "/usr/lib/firefox-esr/firefox-esr"),
        .linux(executable: "/usr/lib/chromium/chromium"),
    ])

    /// This list with `rule` added: for tests that drive an executor showing a browser nobody ships.
    package func adding(_ rule: Rule) -> VaultBrowserAllowlist {
        VaultBrowserAllowlist(rules: rules + [rule])
    }

    /// Whether `app`, as attested, is a browser on this list. Every rule also needs `signatureValid`.
    package func admits(_ app: VaultAttestation.App) -> Bool {
        guard app.signatureValid else { return false }
        return rules.contains { rule in
            switch rule {
            case .macOS(let bundleID, let teamID):
                return !bundleID.isEmpty && !teamID.isEmpty && app.bundleID == bundleID && app.teamID == teamID
            case .macOSApplePlatform(let bundleID, let executables):
                guard app.bundleID == bundleID, let executable = app.executable, executables.contains(executable)
                else { return false }
                return Self.isApplePlatformBinary(app)
            case .linux(let executable):
                return app.bundleID == nil && app.executable == executable
            }
        }
    }

    /// Where an Apple platform binary runs from: directories on the sealed system volume or in a system cryptex, which
    /// nothing but an OS update can write. Named one by one, so a directory nobody listed is not trusted:
    /// `/System/Applications` and, under `/System/Library`, only `CoreServices`, `Frameworks` and `PrivateFrameworks`;
    /// the `App` and `OS` cryptexes, under `/System/Cryptexes` (symlinks into the Preboot volume) and under
    /// `/System/Volumes/Preboot/Cryptexes` (where they are mounted, and where the App cryptex that holds Safari is);
    /// `/usr/bin`, `/usr/sbin`, `/usr/libexec`, `/bin` and `/sbin`. Not `/System/Volumes/Data` (the writable data
    /// volume), not `/Applications`, not `/usr/local`.
    ///
    /// Not the cryptex directories as a whole: read on macOS 27.2 (build 26B5101f) on 2026-11-14,
    /// `/System/Volumes/Preboot/Cryptexes` is mode 0777 and holds `Incoming` (also 0777) beside the mounted cryptexes
    /// `App`, `OS`, `Rosetta` and `ExclaveOS`, and `/System/Cryptexes` holds a symlink for each of the four. Only `App`
    /// and `OS` hold the sealed Apple content a browser or a system app runs from; `Incoming`, which anyone can write,
    /// and the other two are not roots. Every root is a real directory on the sealed volume or a cryptex (none is a
    /// symlink or a firmlink: `/bin`, `/sbin` and `/usr/...` are not reached through `/private`, which is itself a
    /// firmlink to the data volume).
    package static let applePlatformRoots = [
        "/System/Applications/", "/System/Library/CoreServices/", "/System/Library/Frameworks/",
        "/System/Library/PrivateFrameworks/",
        "/System/Cryptexes/App/", "/System/Cryptexes/OS/",
        "/System/Volumes/Preboot/Cryptexes/App/", "/System/Volumes/Preboot/Cryptexes/OS/",
        "/usr/bin/", "/usr/sbin/", "/usr/libexec/", "/bin/", "/sbin/",
    ]

    /// Subtrees that look as if they lie under a root but are links to the WRITABLE data volume, so root in a guest can
    /// place a bundle there. Never an Apple platform binary, even if a root above came to cover them. Compared without
    /// regard to case: the default volume format is case-insensitive, and the executable path comes from the executor
    /// (which is why the rule refuses any path with a byte outside printable ASCII: `lowercased()` does not fold
    /// everything the volume folds, for example U+017F to `s`).
    ///
    /// The firmlinks of the system volume, read from `/usr/share/firmlinks` on macOS 27.2 (build 26B5101f) on
    /// 2026-11-14, that lie under a root above are `/usr/libexec/cups` and
    /// `/System/Library/CoreServices/CoreTypes.bundle/Contents/Library`; the rest (`/AppleInternal`, `/Applications`, `/Library`, `/Users`, `/Volumes`, `/cores`,
    /// `/opt`, `/pkg`, `/private`, `/usr/local`, `/usr/share/snmp`) do not lie under any root. Also listed, though
    /// directly under `/System/Library` and so under no root: `Caches`, `Assets`, `AssetsV2`, `Speech`,
    /// `PreinstalledAssets` and `PreinstalledAssetsV2`, as a backstop if a root ever widened. An entry stays when a
    /// later macOS stops listing it. The list must be read again (`cat /usr/share/firmlinks`) and compared with this one
    /// each time a new macOS version is supported.
    package static let applePlatformLinkedSubtrees = [
        "/usr/libexec/cups",
        "/System/Library/CoreServices/CoreTypes.bundle/Contents/Library",
        "/System/Library/Caches", "/System/Library/Assets", "/System/Library/AssetsV2", "/System/Library/Speech",
        "/System/Library/PreinstalledAssets", "/System/Library/PreinstalledAssetsV2",
    ]

    /// An Apple platform binary as an executor attests it: a valid signature (which an ad-hoc signature also has: it is
    /// required, never enough), no team ID, a `com.apple.` bundle ID, and an executable path of printable ASCII only
    /// (0x20 to 0x7E) under one of `applePlatformRoots`, outside `applePlatformLinkedSubtrees`, with no `.`, `..` or
    /// empty component. An ad-hoc signed app that claims an Apple bundle ID is not one: it cannot be written to a root,
    /// and a path that climbs out of one or runs through a link to the data volume is refused. Identity is the bundle ID
    /// with this path (or the bundle ID with a team ID), never the signature alone.
    package static func isApplePlatformBinary(_ app: VaultAttestation.App) -> Bool {
        guard app.signatureValid, app.teamID?.isEmpty ?? true, let bundleID = app.bundleID,
            bundleID.hasPrefix("com.apple."), let executable = app.executable,
            executable.utf8.allSatisfy({ (0x20...0x7E).contains($0) }),
            applePlatformRoots.contains(where: { executable.hasPrefix($0) })
        else { return false }
        let components = executable.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return false }
        let lowered = executable.lowercased()
        return !applePlatformLinkedSubtrees.contains { subtree in
            let subtree = subtree.lowercased()
            return lowered == subtree || lowered.hasPrefix(subtree + "/")
        }
    }
}
