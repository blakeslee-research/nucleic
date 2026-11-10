// Vault V0 spike (macOS half): accessibility probe for browser login fields. Throwaway measurement code,
// not product code. Build in the guest:  swiftc -O -o /tmp/axprobe axprobe.swift
//
//   axprobe apps                                  running regular apps: pid, bundle id, frontmost, signature
//   axprobe fields <pid> [--chain]                every text-entry element under the app: role, subrole, value,
//                                                 settable, focused, frame, DOM id/classes, web-area URL chain
//   axprobe set <pid> <match> <value>              AXUIElementSetAttributeValue(kAXValue) then read back
//   axprobe focus <pid> <match>                    AXFocused = true, report focus before/after (+ 0.5 s)
//   axprobe type <pid> <match> <text> [--nofocus]  focus, verify, CGEventPostToPid each char, verify, time it
//   axprobe press <pid> <match>                    AXPress on an element whose title/description matches
//   axprobe watch <pid> <match> <seconds>          poll role/subrole/value-readability/hash/frame every 250 ms
//   axprobe texts <pid> <prefix>                   static texts starting with <prefix> (the page indicators)
//   axprobe trusted                                AXIsProcessTrusted / CGPreflightPostEventAccess / ListenEvent
//   axprobe listen <seconds>                       listen-only session event tap: what a same-user keylogger sees
//   axprobe secureinput                            IsSecureEventInputEnabled()
//   axprobe pbcount                                NSPasteboard change count (before/after a fill)
//   axprobe pref <domain> <key>...                 CFPreferencesCopyAppValue + CFPreferencesAppValueIsForced
//
// <match> is compared against AXTitle, AXDescription, AXPlaceholderValue, AXDOMIdentifier and the title of the
// element's AXTitleUIElement (the <label>), case-insensitively, and only text-entry roles are matched.
// Values are printed with code points escaped so bullets (U+2022 / U+25CF) are visible.
import AppKit
import ApplicationServices
import Carbon
import Foundation
import Security

setvbuf(stdout, nil, _IOLBF, 0)

func attr(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ name: String) -> String? {
    guard let v = attr(e, name) else { return nil }
    if let s = v as? String { return s }
    if let u = v as? URL { return u.absoluteString }
    if CFGetTypeID(v) == CFURLGetTypeID() { return (v as! CFURL as URL).absoluteString }
    if let n = v as? NSNumber { return n.stringValue }
    if let a = v as? [Any] { return a.map { "\($0)" }.joined(separator: ",") }
    return nil
}
func bool(_ e: AXUIElement, _ name: String) -> Bool? { (attr(e, name) as? NSNumber)?.boolValue }
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func parent(_ e: AXUIElement) -> AXUIElement? {
    guard let v = attr(e, kAXParentAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}
func frame(_ e: AXUIElement) -> String {
    var p = CGPoint.zero, s = CGSize.zero
    guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute),
          AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return "-" }
    return "\(Int(p.x)),\(Int(p.y)) \(Int(s.width))x\(Int(s.height))"
}
func center(_ e: AXUIElement) -> CGPoint? {
    var p = CGPoint.zero, s = CGSize.zero
    guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute),
          AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
    return CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
}
func esc(_ s: String?) -> String {
    guard let s else { return "<none>" }
    if s.isEmpty { return "\"\"" }
    var out = ""
    for u in s.unicodeScalars {
        if u.value >= 0x20 && u.value < 0x7f { out.unicodeScalars.append(u) } else { out += String(format: "\\u%04X", u.value) }
    }
    return "\"\(out)\" (len \(s.count))"
}
func readability(_ s: String?) -> String {
    guard let s else { return "unreadable" }
    if s.isEmpty { return "empty" }
    if s.unicodeScalars.allSatisfy({ $0.value == 0x2022 || $0.value == 0x25CF }) { return "bullets(\(s.count))" }
    return "PLAINTEXT(\(s.count))"
}
func settable(_ e: AXUIElement, _ name: String) -> Bool {
    var b = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(e, name as CFString, &b) == .success && b.boolValue
}
func errName(_ r: AXError) -> String {
    switch r {
    case .success: return "success"
    case .attributeUnsupported: return "attributeUnsupported"
    case .cannotComplete: return "cannotComplete"
    case .illegalArgument: return "illegalArgument"
    case .invalidUIElement: return "invalidUIElement"
    case .notImplemented: return "notImplemented"
    case .apiDisabled: return "apiDisabled"
    case .noValue: return "noValue"
    case .actionUnsupported: return "actionUnsupported"
    default: return "AXError(\(r.rawValue))"
    }
}
let entryRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXSecureTextField"]
func labelText(_ e: AXUIElement) -> String? {
    guard let v = attr(e, "AXTitleUIElement"), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    let l = v as! AXUIElement
    return str(l, kAXTitleAttribute) ?? str(l, kAXValueAttribute) ?? str(l, kAXDescriptionAttribute)
}
func names(_ e: AXUIElement) -> [String] {
    [str(e, kAXTitleAttribute), str(e, kAXDescriptionAttribute), str(e, kAXPlaceholderValueAttribute),
     str(e, "AXDOMIdentifier"), labelText(e)].compactMap { $0 }.filter { !$0.isEmpty }
}

/// Depth-first walk with a node budget; calls `visit` with the element and its ancestor chain.
func walk(_ root: AXUIElement, budget: Int = 6000, _ visit: (AXUIElement, [AXUIElement]) -> Void) {
    var left = budget
    func go(_ e: AXUIElement, _ chain: [AXUIElement], _ depth: Int) {
        left -= 1
        if left <= 0 || depth > 60 { return }
        visit(e, chain)
        for c in children(e) { go(c, chain + [e], depth + 1) }
    }
    go(root, [], 0)
}
func appElement(_ pid: pid_t) -> AXUIElement {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 3)
    // Chrome and Firefox only build their web content tree once an AT announces itself.
    AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    return app
}
func isEntry(_ e: AXUIElement) -> Bool {
    let role = str(e, kAXRoleAttribute) ?? ""
    let sub = str(e, kAXSubroleAttribute) ?? ""
    return entryRoles.contains(role) || sub == "AXSecureTextField"
}
func find(_ pid: pid_t, _ match: String, entryOnly: Bool = true) -> (AXUIElement, [AXUIElement])? {
    var hit: (AXUIElement, [AXUIElement])?
    walk(appElement(pid)) { e, chain in
        if hit != nil { return }
        if entryOnly && !isEntry(e) { return }
        if names(e).contains(where: { $0.lowercased() == match.lowercased() }) { hit = (e, chain) }
    }
    return hit
}
func webChain(_ chain: [AXUIElement]) -> String {
    let areas = chain.filter { str($0, kAXRoleAttribute) == "AXWebArea" }
    if areas.isEmpty { return "no AXWebArea ancestor" }
    return areas.map { "AXWebArea{AXURL=\(str($0, "AXURL") ?? "<none>")}" }.joined(separator: " > ")
}
func windowOf(_ chain: [AXUIElement]) -> AXUIElement? { chain.first { str($0, kAXRoleAttribute) == "AXWindow" } }
func describeField(_ e: AXUIElement, _ chain: [AXUIElement]) -> String {
    let v = str(e, kAXValueAttribute)
    var parts = [
        "role=\(str(e, kAXRoleAttribute) ?? "-")", "subrole=\(str(e, kAXSubroleAttribute) ?? "-")",
        "names=\(names(e))", "value=\(esc(v))", "readability=\(readability(v))",
        "numChars=\(str(e, kAXNumberOfCharactersAttribute) ?? "-")",
        "valueSettable=\(settable(e, kAXValueAttribute))", "focusedSettable=\(settable(e, kAXFocusedAttribute))",
        "focused=\(bool(e, kAXFocusedAttribute).map { "\($0)" } ?? "-")",
        "enabled=\(bool(e, kAXEnabledAttribute).map { "\($0)" } ?? "-")",
        "frame=\(frame(e))", "hash=\(CFHash(e))",
        "DOMId=\(str(e, "AXDOMIdentifier") ?? "-")", "DOMClass=\(str(e, "AXDOMClassList") ?? "-")",
        "inputType=\(str(e, "AXInputType") ?? str(e, "AXDOMInputType") ?? "-")",
        "autocomplete=\(str(e, "AXAutocompleteValue") ?? "-")",
        "web=\(webChain(chain))",
    ]
    if let w = windowOf(chain) {
        parts.append("window{title=\(esc(str(w, kAXTitleAttribute))) main=\(bool(w, kAXMainAttribute).map { "\($0)" } ?? "-") focused=\(bool(w, kAXFocusedAttribute).map { "\($0)" } ?? "-") minimized=\(bool(w, kAXMinimizedAttribute).map { "\($0)" } ?? "-")}")
    }
    return parts.joined(separator: " ")
}
func appLine(_ pid: pid_t) -> String {
    let app = NSRunningApplication(processIdentifier: pid)
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    var sig = "-"
    var code: SecCode?
    let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
    if SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code {
        let valid = SecCodeCheckValidity(code, [], nil)
        var info: CFDictionary?
        var staticCode: SecStaticCode?
        SecCodeCopyStaticCode(code, [], &staticCode)
        if let staticCode { SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) }
        let d = info as? [String: Any]
        sig = "valid=\(valid == errSecSuccess) team=\(d?[kSecCodeInfoTeamIdentifier as String] ?? "-") id=\(d?[kSecCodeInfoIdentifier as String] ?? "-")"
    }
    let axApp = AXUIElementCreateApplication(pid)
    let axFront = bool(axApp, kAXFrontmostAttribute).map { "\($0)" } ?? "-"
    return "pid=\(pid) bundle=\(app?.bundleIdentifier ?? "-") name=\(app?.localizedName ?? "-") nsFrontmost=\(front) axFrontmost=\(axFront) active=\(app?.isActive ?? false) hidden=\(app?.isHidden ?? false) exe=\(app?.executableURL?.path ?? "-") sig{\(sig)}"
}
func focusState(_ e: AXUIElement, _ pid: pid_t) -> String {
    let app = appElement(pid)
    var fe = "-"
    if let v = attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() {
        fe = CFEqual(v, e) ? "self" : "other(\(str(v as! AXUIElement, kAXRoleAttribute) ?? "?"))"
    }
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    var hit = "-"
    if let c = center(e) {
        var h: AXUIElement?
        let sw = AXUIElementCreateSystemWide()
        if AXUIElementCopyElementAtPosition(sw, Float(c.x), Float(c.y), &h) == .success, let h {
            var hp: pid_t = 0
            AXUIElementGetPid(h, &hp)
            hit = CFEqual(h, e) ? "self" : "other(pid=\(hp) role=\(str(h, kAXRoleAttribute) ?? "?"))"
        }
    }
    return "AXFocused=\(bool(e, kAXFocusedAttribute).map { "\($0)" } ?? "-") appFocusedElement=\(fe) frontmost=\(front) hitTest=\(hit)"
}

// US-ANSI virtual key codes for the characters a test secret uses.
let keyCodes: [Character: (CGKeyCode, Bool)] = {
    var m: [Character: (CGKeyCode, Bool)] = [:]
    let lower: [(Character, CGKeyCode)] = [("a", 0x00), ("s", 0x01), ("d", 0x02), ("f", 0x03), ("h", 0x04), ("g", 0x05), ("z", 0x06),
        ("x", 0x07), ("c", 0x08), ("v", 0x09), ("b", 0x0B), ("q", 0x0C), ("w", 0x0D), ("e", 0x0E), ("r", 0x0F), ("y", 0x10),
        ("t", 0x11), ("o", 0x1F), ("u", 0x20), ("i", 0x22), ("p", 0x23), ("l", 0x25), ("j", 0x26), ("k", 0x28), ("n", 0x2D), ("m", 0x2E)]
    for (c, k) in lower { m[c] = (k, false); m[Character(c.uppercased())] = (k, true) }
    let digits: [(Character, CGKeyCode)] = [("1", 0x12), ("2", 0x13), ("3", 0x14), ("4", 0x15), ("6", 0x16), ("5", 0x17), ("9", 0x19),
        ("7", 0x1A), ("8", 0x1C), ("0", 0x1D)]
    for (c, k) in digits { m[c] = (k, false) }
    return m
}()
func post(_ pid: pid_t, _ text: String, delayMicros: UInt32 = 8000) -> Int {
    let src = CGEventSource(stateID: .privateState)
    var posted = 0
    for ch in text {
        guard let (code, shift) = keyCodes[ch] else { print("skip unsupported char"); continue }
        for down in [true, false] {
            guard let ev = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            ev.flags = shift ? .maskShift : []
            var u = Array(String(ch).utf16)
            ev.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
            ev.postToPid(pid)
            usleep(delayMicros)
        }
        posted += 1
    }
    return posted
}

let args = CommandLine.arguments
func pidArg(_ i: Int) -> pid_t { pid_t(Int32(args[i])!) }
switch args.count > 1 ? args[1] : "" {
case "trusted":
    print("AXIsProcessTrusted=\(AXIsProcessTrusted()) CGPreflightPostEventAccess=\(CGPreflightPostEventAccess()) CGPreflightListenEventAccess=\(CGPreflightListenEventAccess()) uid=\(getuid()) ppid=\(getppid())")
case "apps":
    for a in NSWorkspace.shared.runningApplications where a.activationPolicy == .regular { print(appLine(a.processIdentifier)) }
case "fields":
    let pid = pidArg(2)
    print(appLine(pid))
    walk(appElement(pid)) { e, chain in
        if isEntry(e) { print(describeField(e, chain)) }
        if args.contains("--chain"), str(e, kAXRoleAttribute) == "AXWebArea" {
            print("webarea AXURL=\(str(e, "AXURL") ?? "<none>") depth=\(chain.count) DOMId=\(str(e, "AXDOMIdentifier") ?? "-")")
        }
    }
case "set":
    let pid = pidArg(2)
    guard let (e, chain) = find(pid, args[3]) else { print("NOT FOUND"); exit(2) }
    print("before: " + describeField(e, chain))
    let r = AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, args[4] as CFString)
    print("set result=\(errName(r))")
    usleep(400_000)
    print("after:  " + describeField(e, chain))
case "focus":
    let pid = pidArg(2)
    guard let (e, _) = find(pid, args[3]) else { print("NOT FOUND"); exit(2) }
    print("before: " + focusState(e, pid))
    let r = AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    print("focus result=\(errName(r))")
    print("t+0:    " + focusState(e, pid))
    usleep(500_000)
    print("t+0.5s: " + focusState(e, pid))
case "type":
    let pid = pidArg(2)
    guard let (e, chain) = find(pid, args[3]) else { print("NOT FOUND"); exit(2) }
    if !args.contains("--nofocus") {
        let r = AXUIElementSetAttributeValue(e, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        print("focus result=\(errName(r))")
        usleep(300_000)
    }
    print("pre:  " + focusState(e, pid))
    let t0 = Date()
    let n = post(pid, args[4])
    let dt = Date().timeIntervalSince(t0)
    print(String(format: "posted %d chars in %.3f s", n, dt))
    usleep(400_000)
    print("post: " + focusState(e, pid))
    print("field: " + describeField(e, chain))
case "press":
    let pid = pidArg(2)
    guard let (e, _) = find(pid, args[3], entryOnly: false) else { print("NOT FOUND"); exit(2) }
    print("pressing role=\(str(e, kAXRoleAttribute) ?? "-") names=\(names(e))")
    print("result=\(errName(AXUIElementPerformAction(e, kAXPressAction as CFString)))")
case "watch":
    let pid = pidArg(2)
    guard let (e0, _) = find(pid, args[3]) else { print("NOT FOUND"); exit(2) }
    let end = Date().addingTimeInterval(Double(args[4])!)
    var lastLine = ""
    while Date() < end {
        // Re-resolve each tick by name too, to see whether the toggle replaces the element.
        let again = find(pid, args[3])
        let same = again.map { CFEqual($0.0, e0) } ?? false
        let v = str(e0, kAXValueAttribute)
        let line = "orig{role=\(str(e0, kAXRoleAttribute) ?? "GONE") subrole=\(str(e0, kAXSubroleAttribute) ?? "-") read=\(readability(v)) hash=\(CFHash(e0)) frame=\(frame(e0))} refind{found=\(again != nil) sameElement=\(same) subrole=\(again.flatMap { str($0.0, kAXSubroleAttribute) } ?? "-") read=\(readability(again.flatMap { str($0.0, kAXValueAttribute) })) hash=\(again.map { "\(CFHash($0.0))" } ?? "-") DOMId=\(again.flatMap { str($0.0, "AXDOMIdentifier") } ?? "-")}"
        if line != lastLine { print(String(format: "%.2f ", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)) + line); lastLine = line }
        usleep(250_000)
    }
case "texts":
    let pid = pidArg(2)
    walk(appElement(pid)) { e, _ in
        if str(e, kAXRoleAttribute) == "AXStaticText", let v = str(e, kAXValueAttribute), v.hasPrefix(args[3]) { print(v) }
    }
case "listen":
    // Same-user keystroke listener: a listen-only session event tap (needs Input Monitoring / ListenEvent).
    var seen = 0
    var chars = ""
    let cb: CGEventTapCallBack = { _, _, ev, refcon in
        let box = refcon!.assumingMemoryBound(to: (Int, String).self)
        var len = 0
        var buf = [UniChar](repeating: 0, count: 4)
        ev.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &len, unicodeString: &buf)
        box.pointee.0 += 1
        box.pointee.1 += String(utf16CodeUnits: buf, count: len)
        return Unmanaged.passUnretained(ev)
    }
    var state: (Int, String) = (0, "")
    let tap = withUnsafeMutablePointer(to: &state) { ptr in
        CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                          eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue), callback: cb, userInfo: ptr)
    }
    guard let tap else { print("tapCreate failed"); exit(1) }
    let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    CFRunLoopRunInMode(.defaultMode, Double(args[2])!, false)
    seen = state.0; chars = state.1
    print("listener saw \(seen) keyDown events; chars=\(esc(chars))")
case "secureinput":
    print("IsSecureEventInputEnabled=\(IsSecureEventInputEnabled())")
case "pbcount":
    print("NSPasteboard.general.changeCount=\(NSPasteboard.general.changeCount) types=\(NSPasteboard.general.types?.map { $0.rawValue } ?? [])")
case "pref":
    // pref <domain> <key>...: value as the app would read it, and whether a managed (forced) value wins.
    let domain = args[2] as CFString
    for key in args.dropFirst(3) {
        let v = CFPreferencesCopyAppValue(key as CFString, domain)
        print("\(args[2]) \(key) = \(v.map { "\($0)" } ?? "<unset>") forced=\(CFPreferencesAppValueIsForced(key as CFString, domain))")
    }
default:
    print("usage: see header")
}
