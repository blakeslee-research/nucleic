import Foundation
import HydrangeaProtocol

// The scripted page the fake executor reads (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §6.2.4 P4).
//
// A page is what a real executor would find on a surface: the app, the page and origin chain, the one element, and how
// a set behaves. The fake attests exactly what its page says, true or not, so a test can show the broker refusing each
// thing an executor's answer can cause (table B, B5 to B7 and the receipt outcomes). That is all a page here is: a
// script. It is not a model of a browser. V0's eleven page cases (Safari's save sheet, a background target, a minimised
// window, Firefox's element replacement, a CSS look-alike, an event-less set, the reveal toggle, a dead
// `SetTextContents`, an address bar, a cross-origin frame, a TOTP field without `one-time-code`) need a real executor
// on a real page and are V5's and V6's. `package` in V3: the public shape of a page is fixed in V5 with the first real
// page cases, and V6 is then bound to it (plan §6.2.8).

package struct VaultConformancePage: Sendable, Equatable {
    package var app: VaultAttestation.App
    package var page: VaultAttestation.Page?
    package var element: VaultAttestation.Element
    package var fillMode: VaultFillMode
    /// What happens when the fake sets the value: one of `OnSet`'s cases.
    package var onSet: String

    package init(
        app: VaultAttestation.App, page: VaultAttestation.Page?, element: VaultAttestation.Element,
        fillMode: VaultFillMode, onSet: String
    ) {
        self.app = app
        self.page = page
        self.element = element
        self.fillMode = fillMode
        self.onSet = onSet
    }

    /// The spellings of `onSet`, and the receipt each produces in the fake:
    /// - `accept`: the value is set; outcome `filled`, watch `running`.
    /// - `ignore`: the set reports success and the page keeps nothing (V0: read-back cannot tell); outcome `filled`
    ///   with the page unchanged. It models the measured weakness: nothing in an executor's answer shows it.
    /// - `replaceElement`: the page replaces the element during the set; outcome `elementChanged`, watch `tripped`,
    ///   nothing kept.
    /// - `unmask`: the field flips to readable (the show-password control); outcome `watchTripped`, watch `tripped`,
    ///   nothing kept.
    /// - `loseFocus`: the element is no longer in the foreground at the after-check; outcome `notVisible`, nothing kept.
    package enum OnSet {
        package static let accept = "accept"
        package static let ignore = "ignore"
        package static let replaceElement = "replaceElement"
        package static let unmask = "unmask"
        package static let loseFocus = "loseFocus"
        package static let all = [accept, ignore, replaceElement, unmask, loseFocus]
    }

    /// The element reference the fake resolves: an attest request whose `target.ref` is nil (the focused element) or
    /// this. Any other reference is an error.
    package static let elementRef = "element-1"

    package static let topOrigin = "https://login.example.com"
}

// MARK: - Scripted pages

extension VaultConformancePage {
    /// A password field in a verified, frontmost browser on https://login.example.com: everything a broker wants to
    /// see. Fill mode `axSet`.
    package static var secureLogin: VaultConformancePage {
        VaultConformancePage(
            app: VaultAttestation.App(
                bundleID: "com.example.fakebrowser", executable: nil, teamID: "FAKETEAM01",
                signatureValid: true, pid: 4242, frontmost: true),
            page: VaultAttestation.Page(
                topOrigin: topOrigin, frameOrigin: topOrigin, secureContext: true, originKey: nil),
            element: VaultAttestation.Element(
                role: "AXTextField", subrole: "AXSecureTextField", inputType: "password",
                autocomplete: nil, masked: true, valueReadable: false, length: 0, focused: true,
                enabled: true, hitTestVisible: true, windowMain: true, windowMinimized: false,
                frame: [100, 200, 240, 32], windowID: 7),
            fillMode: .axSet, onSet: OnSet.accept)
    }

    /// The same page where the set behaves as `onSet` says.
    package func setting(_ onSet: String) -> VaultConformancePage {
        var copy = self
        copy.onSet = onSet
        return copy
    }

    /// A field that is not a secure one: a plain text field (a CSS look-alike reads this way). A broker refuses
    /// `fieldNotSecure`.
    package static var plainField: VaultConformancePage {
        var page = secureLogin
        page.element.subrole = nil
        page.element.inputType = "text"
        page.element.masked = false
        page.element.valueReadable = true
        return page
    }

    /// A secure field that is already readable (shown): `fieldUnmasked`.
    package static var shownField: VaultConformancePage {
        var page = secureLogin
        page.element.masked = false
        page.element.valueReadable = true
        return page
    }

    /// The browser is behind another app: `notVisible`.
    package static var backgroundApp: VaultConformancePage {
        var page = secureLogin
        page.app.frontmost = false
        page.element.focused = false
        return page
    }

    /// The window is minimised: `notVisible`.
    package static var minimizedWindow: VaultConformancePage {
        var page = secureLogin
        page.element.windowMain = false
        page.element.windowMinimized = true
        return page
    }

    /// The browser's code signature does not verify: `appUnverified`.
    package static var unverifiedApp: VaultConformancePage {
        var page = secureLogin
        page.app.signatureValid = false
        return page
    }

    /// A page on another origin (the frame's, the top's, or both): `originMismatch` when the entry is bound to
    /// https://login.example.com.
    package static func otherOrigin(top: String, frame: String) -> VaultConformancePage {
        var page = secureLogin
        page.page?.topOrigin = top
        page.page?.frameOrigin = frame
        return page
    }

    /// A field with no web-area ancestor (an address bar): no page, `originUnattested`.
    package static var noWebArea: VaultConformancePage {
        var page = secureLogin
        page.page = nil
        return page
    }
}
