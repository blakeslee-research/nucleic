#if arch(arm64)
import AppKit
import NucleicCore
import Virtualization

/// The **host-side computer-use surface** (docs/MACOS_VM.md §12): the app-layer implementation of
/// `MacVMSurfaceHost`. For each computer-use VM it owns a `VZVirtualMachineView` bound to the
/// (main-queue) guest and drives it entirely host-side — capturing the guest **framebuffer** via
/// `cacheDisplay` and injecting **keyboard/mouse HID** via synthesized `NSEvent`s delivered to the
/// view. The guest grants nothing (no in-guest agent, no TCC, no SIP); these are ordinary virtual
/// hardware. Proven end-to-end by `macvm-spike`'s host-IO mode.
///
/// The view lives in an **off-screen** borderless window so it renders (the WindowServer composites
/// ordered-in windows regardless of position) without showing a VM window to the user. Everything runs
/// on the main actor, as `VZVirtualMachineView` requires.
@MainActor
final class MacVMComputerSurface: MacVMSurfaceHost {
    /// Guest framebuffer size (matches `MacVMEngine.makeGraphics` — 1920×1200 @ 1×). Screenshots are
    /// normalized to this so image pixels == input coordinates == guest pixels, all 1:1.
    static let fbWidth = 1920
    static let fbHeight = 1200

    private struct Entry {
        let window: NSWindow
        let view: VZVirtualMachineView
        /// Host-tracked pointer position in guest space (top-left origin), since we synthesize moves.
        var cursor: CGPoint
    }
    private var entries: [String: Entry] = [:]

    init() {}

    // MARK: - MacVMSurfaceHost

    func attach(name: String, virtualMachine box: UncheckedSendableBox<AnyObject>) async {
        guard let vm = box.value as? VZVirtualMachine else { return }
        let frame = NSRect(x: 0, y: 0, width: Self.fbWidth, height: Self.fbHeight)
        let view = VZVirtualMachineView(frame: frame)
        view.virtualMachine = vm
        view.capturesSystemKeys = true
        // Scale with the window so the diagnostic monitor can present at a smaller size (the view
        // letterboxes the guest to fit); off-screen it stays at native 1920×1200 for capture/HID.
        view.autoresizingMask = [.width, .height]

        // Off-screen host window: ordered-in (so the view's Metal layer renders) but positioned far
        // off any display, and not made key by default (so it never steals focus). It CAN become key
        // on demand (`KeyableWindow` overrides `canBecomeKey`) — the base-build bootstrap needs that,
        // because VZVirtualMachineView only forwards keyboard to the guest from a key window, and a
        // plain `.borderless` window can never become key. If a future macOS ever refuses to render an
        // off-screen window, host this view in the VM monitor instead.
        let window = KeyableWindow(
            contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
        window.orderFrontRegardless()
        window.makeFirstResponder(view)

        entries[name] = Entry(
            window: window, view: view,
            cursor: CGPoint(x: Self.fbWidth / 2, y: Self.fbHeight / 2))
    }

    func detach(name: String) async {
        guard let e = entries.removeValue(forKey: name) else { return }
        if e.window.isKeyWindow { e.window.resignKey() }
        e.view.virtualMachine = nil
        e.window.orderOut(nil)
    }

    func setKeyboardFocus(name: String, focused: Bool) async {
        guard let e = entries[name] else { return }
        if focused {
            // VZVirtualMachineView forwards keys to the guest only from a KEY window. A window can't
            // become key unless its app is active, so activate first — otherwise makeKey silently
            // no-ops and our synthesized keys get routed to whatever window really is key (e.g. the
            // Settings window), which quietly swallows them. Then take key + make the VM view first
            // responder so keyDowns route into it.
            NSApp.activate(ignoringOtherApps: true)
            e.window.makeKeyAndOrderFront(nil)
            e.window.makeFirstResponder(e.view)
        } else if e.window.isKeyWindow {
            // Hand key back to the app's active window so the user regains the keyboard once we're done
            // typing (the long toolchain install that follows needs no more input).
            e.window.resignKey()
            NSApp.mainWindow?.makeKey()
        }
    }

    func setObserverVisible(name: String, visible: Bool) async {
        guard let e = entries[name] else { return }
        let w = e.window
        if visible {
            // Give the (normally off-screen, borderless) HID window real chrome and bring it on-screen
            // so the operator can watch — and click into — a base build that's stuck. The VM view
            // scales to fit (autoresizing), so a 1280×800 window shows the whole 1920×1200 guest.
            w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
            w.title = "Nucleic base VM — diagnostic monitor"
            w.setContentSize(NSSize(width: 1280, height: 800))
            w.center()
            w.makeFirstResponder(e.view)
            w.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
        } else {
            // Back to the invisible, native-size, borderless HID/capture window.
            if w.isKeyWindow { w.resignKey() }
            w.orderOut(nil)
            w.styleMask = [.borderless]
            w.setContentSize(NSSize(width: Self.fbWidth, height: Self.fbHeight))
            w.setFrameOrigin(NSPoint(x: -30_000, y: -30_000))
            w.orderFrontRegardless()
        }
    }

    func cursorPosition(name: String) async -> Point? {
        guard let e = entries[name] else { return nil }
        return Point(x: Int(e.cursor.x), y: Int(e.cursor.y))
    }

    /// Capture the framebuffer and normalize to a 1920×1200 JPEG (`cacheDisplay` returns the view's
    /// backing-scale bitmap; downscaling keeps the 1:1 coordinate contract).
    func capture(name: String) async -> Data? {
        guard let e = entries[name] else { return nil }
        let view = e.view
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)

        let target = NSSize(width: CGFloat(Self.fbWidth), height: CGFloat(Self.fbHeight))
        guard let out = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Self.fbWidth, pixelsHigh: Self.fbHeight,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        out.size = target
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        NSGraphicsContext.current?.imageInterpolation = .high
        let img = NSImage(size: target)
        img.addRepresentation(rep)
        img.draw(in: NSRect(origin: .zero, size: target))
        NSGraphicsContext.restoreGraphicsState()

        return out.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    func send(name: String, _ input: MacVMSurfaceInput) async {
        guard var e = entries[name] else { return }
        let view = e.view, window = e.window
        switch input {
        case let .move(x, y):
            postMouse(.mouseMoved, at: guestPoint(x, y), window: window, view: view)
            e.cursor = CGPoint(x: x, y: y)

        case let .click(x, y, button, count):
            let p = guestPoint(x, y)
            postMouse(.mouseMoved, at: p, window: window, view: view)
            let (down, up): (NSEvent.EventType, NSEvent.EventType) =
                button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
            postMouse(down, at: p, window: window, view: view, clickCount: count)
            postMouse(up, at: p, window: window, view: view, clickCount: count)
            e.cursor = CGPoint(x: x, y: y)

        case let .drag(fromX, fromY, toX, toY):
            let from = guestPoint(fromX, fromY), to = guestPoint(toX, toY)
            postMouse(.leftMouseDown, at: from, window: window, view: view)
            postMouse(.leftMouseDragged, at: to, window: window, view: view)
            postMouse(.leftMouseUp, at: to, window: window, view: view)
            e.cursor = CGPoint(x: toX, y: toY)

        case let .scroll(_, _, dx, dy):
            postScroll(dx: dx, dy: dy, view: view)

        case let .key(chord):
            logHID(name, e, "key chord=\(chord) stroke=\(MacVMKeyMap.stroke(forChord: chord) != nil)")
            if let s = MacVMKeyMap.stroke(forChord: chord) { postStroke(s, view: view) }

        case let .text(text):
            logHID(name, e, "text \"\(text.prefix(40))\"")
            for ch in text {
                if let s = MacVMKeyMap.stroke(forCharacter: ch) { postStroke(s, view: view) }
            }
        }
        entries[name] = e
    }

    // MARK: - NSEvent synthesis (delivered to the view; no system event posting ⇒ no permissions)

    /// Guest (top-left origin) → window/view point (AppKit bottom-left origin).
    private func guestPoint(_ x: Int, _ y: Int) -> NSPoint {
        NSPoint(x: CGFloat(x), y: CGFloat(Self.fbHeight - y))
    }

    private func postMouse(
        _ type: NSEvent.EventType, at p: NSPoint, window: NSWindow, view: NSView, clickCount: Int = 1
    ) {
        guard let e = NSEvent.mouseEvent(
            with: type, location: p, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: clickCount, pressure: type.isMouseDown ? 1 : 0)
        else { return }
        window.sendEvent(e)
    }

    private func postScroll(dx: Int, dy: Int, view: NSView) {
        // NSEvent has no scroll constructor; build a line-unit scroll CGEvent and wrap it (we deliver
        // it to the view directly, never posting it to the system, so no accessibility grant needed).
        guard let cg = CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
            wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0),
            let e = NSEvent(cgEvent: cg)
        else { return }
        view.scrollWheel(with: e)
    }

    /// Append the keyboard-injection preconditions for the base-build VM to a host-readable log, so a
    /// stuck provisioning run can be diagnosed without eyes on the guest: is the VM window key, is the
    /// VZ view first responder, is the app active? Provisioning-only (keyed off the base surface name)
    /// and best-effort — never throws into the input path.
    private func logHID(_ name: String, _ e: Entry, _ detail: String) {
        guard name == MacVMEngine.baseProvisionSurfaceName else { return }
        let keyWin = e.window.isKeyWindow
        let vzFirstResponder = (e.window.firstResponder === e.view)
        let line = "\(Date()) \(detail) | keyWindow=\(keyWin) vzFirstResponder=\(vzFirstResponder) "
            + "appActive=\(NSApp.isActive) onScreen=\(e.window.isOnActiveSpace && e.window.isVisible)\n"
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nucleic-hid-diag.log")
        guard let data = line.data(using: .utf8) else { return }
        if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            fh.seekToEndOfFile()
            fh.write(data)
        } else {
            try? data.write(to: url)
        }
    }

    private func postStroke(_ s: MacVMKeyStroke, view: NSView) {
        // Deliver keystrokes to the guest in the BACKGROUND, exactly like the mouse path — hand the
        // events straight to the VZVirtualMachineView's responder (`keyDown`/`keyUp`) instead of
        // routing them through `NSApp`/key-window dispatch. That routing is what forced the app to
        // activate and steal focus (AppKit sends key events only to the *key* window); calling the
        // view's methods directly bypasses it, so the surface window never needs to be key or on-screen.
        //
        // CGEvent backing is still required: VZVirtualMachineView derives the guest HID scancode from
        // the event's underlying CGEvent (a hand-built `NSEvent.keyEvent` has none and types nothing).
        // Modifiers ride on `CGEvent.flags`.
        var cgFlags: CGEventFlags = []
        if s.command { cgFlags.insert(.maskCommand) }
        if s.shift { cgFlags.insert(.maskShift) }
        if s.option { cgFlags.insert(.maskAlternate) }
        if s.control { cgFlags.insert(.maskControl) }
        if s.function { cgFlags.insert(.maskSecondaryFn) }
        for down in [true, false] {
            guard let cg = CGEvent(keyboardEventSource: nil, virtualKey: s.keyCode, keyDown: down)
            else { continue }
            if !cgFlags.isEmpty { cg.flags = cgFlags }
            guard let e = NSEvent(cgEvent: cg) else { continue }
            if down { view.keyDown(with: e) } else { view.keyUp(with: e) }
        }
    }
}

extension NSEvent.EventType {
    fileprivate var isMouseDown: Bool { self == .leftMouseDown || self == .rightMouseDown }
}

/// A borderless window that can still become key/main on demand. Plain `.borderless` windows return
/// `false` for both, which stops `VZVirtualMachineView` from ever receiving keyboard focus — and thus
/// from forwarding synthesized keystrokes to the guest. The base-build HID bootstrap makes this window
/// key only while typing its launch command, then hands key back (`setKeyboardFocus`).
private final class KeyableWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
#endif
