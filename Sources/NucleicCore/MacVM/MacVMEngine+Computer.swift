import Foundation

/// Computer-use over the macOS guest: the agent SEES the VM's screen (screenshots) and DRIVES its
/// mouse / keyboard / apps, using the VM as its own Mac development simulator. Everything runs in the
/// guest over the existing SSH channel; the framework has no host-side screen/input API for Mac guests.
///
/// **The one governing fact** (see docs/MACOS_VM.md §computer-use): an SSH command lands in launchd's
/// *Background* domain, but `screencapture`/`cliclick` must run inside the console user's *Aqua* GUI
/// session. So every command here is re-dispatched with `launchctl asuser $(id -u) <abs-path>`, and the
/// base image is provisioned with **auto-login** (so an Aqua session exists) plus pre-granted **Screen
/// Recording** + **Accessibility** TCC (the tools no-op / capture black without them).
///
/// Coordinates: the VZ display is 1920×1200 @ 80 PPI (1×, non-Retina), so screenshot pixels map 1:1 to
/// click coordinates — the agent targets exactly what it sees, no scaling.
extension MacVMEngine {
    // Absolute paths: `launchctl asuser` provides no PATH.
    static let screencapturePath = "/usr/sbin/screencapture"
    static let cliclickPath = "/usr/local/bin/cliclick"
    static let openPath = "/usr/bin/open"

    /// Perform one computer-use action in the named guest and return the post-action screenshot
    /// (base64 JPEG, ready for the MCP image block) plus a short text summary. `screenshot` just
    /// captures; `cursor_position` returns the pointer location as text; `wait` pauses then captures.
    /// Invalid/missing coordinates yield a `denied`-style text with no image (the caller maps it).
    ///
    /// Routing (docs/MACOS_VM_NATIVE_AGENT.md §10): the **native in-guest agent** is preferred when
    /// its vsock `ping` answers — semantic AX actions, ScreenCaptureKit capture, CGEvent input —
    /// and this SSH + screencapture/cliclick path is the transparent fallback, so a base image
    /// without the agent behaves exactly as before. The `ax_*` actions are agent-only (the
    /// accessibility tree has no SSH equivalent); `ref`/`value` are their arguments.
    public func performComputerAction(
        name: String, action: String, x: Int?, y: Int?, text: String?,
        ref: String? = nil, value: String? = nil,
        scrollDirection: String?, scrollAmount: Int?, durationMs: Int?
    ) async throws -> (imageBase64: String?, summary: String) {
        if Self.axActions.contains(action) {
            guard let client = await agentClient(name: name) else {
                return (
                    nil,
                    "The '\(action)' action needs the native in-guest agent, which this VM doesn't "
                        + "have (base image without NucleicVMAgent, or the agent isn't "
                        + "running/authorized). Use screenshot + pixel actions instead."
                )
            }
            return await performAXComputerAction(
                name: name, client: client, action: action, x: x, y: y, text: text,
                ref: ref, value: value)
        }
        if let client = await agentClient(name: name),
            let native = await performAgentComputerAction(
                name: name, client: client, action: action, x: x, y: y, text: text,
                scrollDirection: scrollDirection, scrollAmount: scrollAmount,
                durationMs: durationMs)
        {
            return native
        }
        return try await performSSHComputerAction(
            name: name, action: action, x: x, y: y, text: text,
            scrollDirection: scrollDirection, scrollAmount: scrollAmount, durationMs: durationMs)
    }

    /// Today's SSH + `launchctl asuser` + screencapture/cliclick implementation — the fallback path
    /// (and the only one on a pre-agent base image).
    func performSSHComputerAction(
        name: String, action: String, x: Int?, y: Int?, text: String?,
        scrollDirection: String?, scrollAmount: Int?, durationMs: Int?
    ) async throws -> (imageBase64: String?, summary: String) {
        switch action {
        case "screenshot":
            break  // fall through to the capture below

        case "left_click", "right_click", "double_click", "mouse_move":
            guard let px = x, let py = y else {
                return (nil, "\(action) requires x and y coordinates.")
            }
            _ = try await run(
                name: name, command: Self.pointerCommand(action: action, x: px, y: py), workdir: nil)

        case "left_click_drag":
            guard let tx = x, let ty = y else {
                return (nil, "left_click_drag requires x and y coordinates (the drag target).")
            }
            // Drag from the CURRENT cursor to the target. `cliclick`'s `dd:`/`du:` need explicit
            // coordinates (they don't accept the `.` current-position placeholder), so read the start.
            let pos = try await run(name: name, command: Self.cursorPositionCommand(), workdir: nil)
            let (sx, sy) = Self.parseCursor(pos.stdout) ?? (tx, ty)
            _ = try await run(
                name: name, command: Self.dragCommand(fromX: sx, fromY: sy, toX: tx, toY: ty),
                workdir: nil)

        case "type":
            guard let text, !text.isEmpty else {
                return (nil, "type requires non-empty `text`.")
            }
            _ = try await run(name: name, command: Self.typeCommand(text), workdir: nil)

        case "key":
            guard let chord = text, !chord.isEmpty else {
                return (nil, "key requires a chord in `text` (e.g. \"cmd+s\").")
            }
            _ = try await run(name: name, command: Self.keyCommand(chord: chord), workdir: nil)

        case "scroll":
            let dir = scrollDirection ?? "down"
            let amount = max(1, min(scrollAmount ?? 3, 30))
            _ = try await run(
                name: name, command: Self.scrollCommand(direction: dir, amount: amount), workdir: nil)

        case "launch_app":
            guard let app = text, !app.isEmpty else {
                return (nil, "launch_app requires an app name in `text`.")
            }
            _ = try await run(name: name, command: Self.launchAppCommand(app), workdir: nil)

        case "cursor_position":
            let pos = try await run(name: name, command: Self.cursorPositionCommand(), workdir: nil)
            let trimmed = pos.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return (nil, "Cursor position: \(trimmed.isEmpty ? "unknown" : trimmed)")

        case "wait":
            let ms = max(0, min(durationMs ?? 1000, 30_000))
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)

        default:
            return (nil, "Unknown action '\(action)'.")
        }

        // Every screen-affecting action returns a fresh screenshot so the agent can see the result.
        if let shot = try await captureScreenshotBase64(name: name) {
            return (shot, screenSummary(for: action))
        }
        return (
            nil,
            "The action ran, but no screenshot came back (empty or too large). The guest may be "
                + "missing Screen Recording permission (TCC), the display may not be ready yet, or — on "
                + "a macOS 26/27 guest — the known VZ framebuffer bug may be blanking app windows. On "
                + "such guests use the semantic `ax_dump` + `ax_*` actions instead (they read and drive "
                + "the UI without pixels, via the VM's native agent); a macOS 15 base image is the "
                + "fallback only when that agent isn't installed (see docs/MACOS_VM_NATIVE_AGENT.md).")
    }

    func screenSummary(for action: String) -> String {
        action == "screenshot" ? "Screenshot of the macOS VM screen." : "Did '\(action)'; here's the screen now."
    }

    /// Capture the guest screen and return a pure (whitespace-stripped) base64 JPEG, or `nil` if the
    /// capture was empty or too large. JPEG (not PNG) keeps the per-action payload ~10× smaller so a
    /// screenshot→act loop doesn't blow up the model context; the bounded drain discards a pathological
    /// oversize capture (a truncated base64 would be unusable anyway).
    func captureScreenshotBase64(name: String) async throws -> String? {
        let (raw, truncated) = try await rawStdout(name: name, command: Self.screenshotCommand())
        if truncated { return nil }
        // `base64` wraps at 76 columns; strip all whitespace so the MCP image `data` is clean base64.
        let b64 = raw.filter { !$0.isWhitespace }
        return b64.isEmpty ? nil : b64
    }

    /// Parse `cliclick p` output ("x,y") into a point.
    static func parseCursor(_ s: String) -> (Int, Int)? {
        let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",")
        guard parts.count == 2, let x = Int(parts[0]), let y = Int(parts[1]) else { return nil }
        return (x, y)
    }

    // MARK: - Pure command builders (in-guest shell, Aqua-dispatched). Unit-tested.

    /// Wrap a command so it runs in the console user's Aqua GUI session (required for screen/input).
    static func asuser(_ command: String) -> String { "launchctl asuser $(id -u) \(command)" }

    /// Capture the full screen to a temp JPEG and emit it base64 on stdout, then clean up. JPEG keeps
    /// the payload small enough to return on every action in a loop.
    static func screenshotCommand() -> String {
        let f = "/tmp/nucleic-shot-$$.jpg"
        return asuser("\(screencapturePath) -x -t jpg \(f)")
            + " >/dev/null 2>&1; base64 -i \(f) 2>/dev/null; rm -f \(f)"
    }

    /// `cliclick` pointer command for a click/move action at (x,y).
    static func pointerCommand(action: String, x: Int, y: Int) -> String {
        let verb: String
        switch action {
        case "right_click": verb = "rc:\(x),\(y)"
        case "double_click": verb = "dc:\(x),\(y)"
        case "mouse_move": verb = "m:\(x),\(y)"
        default: verb = "c:\(x),\(y)"  // left_click
        }
        return asuser("\(cliclickPath) \(verb)")
    }

    /// `cliclick` drag from an explicit start to a target (both coordinates required — the `dd:`/`du:`
    /// verbs don't accept the `.` current-position placeholder).
    static func dragCommand(fromX: Int, fromY: Int, toX: Int, toY: Int) -> String {
        asuser("\(cliclickPath) dd:\(fromX),\(fromY) du:\(toX),\(toY)")
    }

    /// Type a literal string (a small inter-keystroke delay improves reliability).
    static func typeCommand(_ text: String) -> String {
        asuser("\(cliclickPath) -w 20 t:\(shQuote(text))")
    }

    /// Translate a chord like `cmd+s`, `return`, `cmd+shift+4`, `tab` into a `cliclick` invocation.
    static func keyCommand(chord: String) -> String {
        let parts = chord.lowercased().split(separator: "+").map(String.init)
        guard let last = parts.last else { return asuser("\(cliclickPath) kp:return") }
        let modTokens = parts.dropLast().compactMap(modifierName)
        let keyTerm = keyTerm(for: last)
        if modTokens.isEmpty {
            return asuser("\(cliclickPath) \(keyTerm)")
        }
        let mods = modTokens.joined(separator: ",")
        return asuser("\(cliclickPath) kd:\(mods) \(keyTerm) ku:\(mods)")
    }

    /// Map a key name to a `cliclick` term: a `kp:` press for a named special key, else `t:` for a
    /// literal character.
    static func keyTerm(for key: String) -> String {
        let specials: [String: String] = [
            "return": "return", "enter": "return", "tab": "tab", "space": "space",
            "esc": "esc", "escape": "esc", "delete": "delete", "backspace": "delete",
            "up": "arrow-up", "down": "arrow-down", "left": "arrow-left", "right": "arrow-right",
            "arrowup": "arrow-up", "arrowdown": "arrow-down", "arrowleft": "arrow-left",
            "arrowright": "arrow-right", "home": "home", "end": "end",
            "pageup": "page-up", "pagedown": "page-down",
        ]
        if let s = specials[key] { return "kp:\(s)" }
        if key.count == 1 { return "t:\(shQuote(key))" }
        if key.hasPrefix("f"), Int(key.dropFirst()) != nil { return "kp:\(key)" }  // f1…f15
        return "t:\(shQuote(key))"
    }

    static func modifierName(_ token: String) -> String? {
        switch token {
        case "cmd", "command", "meta", "super": return "cmd"
        case "ctrl", "control": return "ctrl"
        case "alt", "opt", "option": return "alt"
        case "shift": return "shift"
        case "fn": return "fn"
        default: return nil
        }
    }

    /// Scroll is not a first-class `cliclick` verb, so approximate with repeated arrow/page keys.
    /// Best-effort — documented as an approximation.
    static func scrollCommand(direction: String, amount: Int) -> String {
        let key: String
        switch direction.lowercased() {
        case "up": key = "arrow-up"
        case "left": key = "arrow-left"
        case "right": key = "arrow-right"
        default: key = "arrow-down"
        }
        let presses = Array(repeating: "kp:\(key)", count: amount).joined(separator: " ")
        return asuser("\(cliclickPath) \(presses)")
    }

    static func launchAppCommand(_ app: String) -> String {
        asuser("\(openPath) -a \(shQuote(app))")
    }

    static func cursorPositionCommand() -> String {
        asuser("\(cliclickPath) p")
    }
}
