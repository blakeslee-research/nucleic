import Foundation

#if canImport(Network)
import Network

/// A single-shot localhost HTTP listener that catches an OAuth redirect during a browser sign-in.
///
/// Nucleic advertises `http://localhost:<port><path>` as the `redirect_uri`, opens the consent
/// page, and the browser is redirected here with `?code=…&state=…` the moment the user approves.
/// This is what makes sign-in feel Nucleic-mediated: no code to copy, no terminal. It answers
/// exactly one request with a tiny "you can close this tab" page, then tears down.
///
/// Claude binds an *ephemeral* loopback port (`start()`); Codex requires a *fixed* one — its public
/// OAuth client only allows `http://localhost:1455/auth/callback` — so `start(port:path:)` takes the
/// concrete port. A failed bind returns nil, and the caller reports it rather than hanging.
final class OAuthLoopback: @unchecked Sendable {
    /// The captured redirect parameters.
    struct Callback: Sendable {
        let code: String
        let state: String
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "xyz.blakeslee.nucleic.oauth.loopback")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Callback, Error>?
    private var pending: Callback?
    private var finished = false

    /// The loopback URL to hand the provider as `redirect_uri`.
    let redirectURI: String
    /// The port actually bound — the caller's `redirect_uri` must name it, and for an ephemeral
    /// bind only the listener knows it. Grok's client registers `127.0.0.1:<any>`, so its broker
    /// builds its own redirect from this rather than using `redirectURI`'s `localhost` spelling.
    let port: UInt16

    enum LoopbackError: Error { case cancelled, timedOut }

    private init(listener: NWListener, port: UInt16, path: String) {
        self.listener = listener
        self.port = port
        self.redirectURI = "http://localhost:\(port)\(path)"
    }

    /// Bind a loopback port and begin listening. Pass `port` to require a specific one (Codex's
    /// fixed 1455); omit it for an ephemeral port (Claude). `path` is the redirect path advertised
    /// in `redirectURI` — the request path itself isn't matched, only its `code`/`state` query. The
    /// connection handler is wired before `start`, so a redirect that races ahead of
    /// ``waitForCallback`` is buffered rather than lost. Returns nil when the OS won't grant the port
    /// (e.g. 1455 already held by a running `codex login`).
    static func start(port desiredPort: UInt16? = nil, path: String = "/callback") -> OAuthLoopback? {
        let params = NWParameters.tcp
        // Bind loopback only — this port must never be reachable off-box.
        let endpointPort: NWEndpoint.Port = desiredPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: endpointPort)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params) else { return nil }

        let ready = DispatchSemaphore(value: 0)
        let box = PortBox()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                box.set(listener.port?.rawValue)
                ready.signal()
            case .failed, .cancelled:
                ready.signal()
            default:
                break
            }
        }

        // Hold the connection handler in a box so it can reference the instance created after the
        // port is known; connections can't arrive until the browser is redirected, well after start.
        let handlerBox = ConnectionHandlerBox()
        listener.newConnectionHandler = { connection in handlerBox.handle(connection) }

        let queue = DispatchQueue(label: "xyz.blakeslee.nucleic.oauth.loopback")
        listener.start(queue: queue)
        // A loopback bind is immediate; cap the wait so a wedged listener can't hang sign-in.
        guard ready.wait(timeout: .now() + 2) == .success, let port = box.value else {
            listener.cancel()
            return nil
        }
        let loopback = OAuthLoopback(listener: listener, port: port, path: path)
        handlerBox.owner = loopback
        return loopback
    }

    /// Await the redirect (or `timeout` seconds, whichever comes first). Resolves exactly once.
    func waitForCallback(timeout: TimeInterval) async throws -> Callback {
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.fail(.timedOut)
        }
        defer { timeoutTask.cancel() }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume(throwing: LoopbackError.cancelled)
                return
            }
            if let pending {
                self.pending = nil
                finished = true
                lock.unlock()
                continuation.resume(returning: pending)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }
    }

    /// Tear the listener down; safe to call more than once.
    func stop() {
        fail(.cancelled)
        listener.cancel()
    }

    // MARK: - Connection handling

    fileprivate func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self] data, _, _, _ in
            guard let self else { connection.cancel(); return }
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let callback = Self.parseCallback(fromRequestLine: request)
            let response = Self.httpResponse(success: callback != nil)
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
            if let callback { self.deliver(callback) }
        }
    }

    /// Extract `code`/`state` from the first line of an HTTP request
    /// (`GET /callback?code=…&state=… HTTP/1.1`). Returns nil for the favicon probe or any request
    /// without both parameters, so a browser's incidental hits don't resolve the wait early.
    static func parseCallback(fromRequestLine request: String) -> Callback? {
        guard let firstLine = request.split(whereSeparator: \.isNewline).first else { return nil }
        let fields = firstLine.split(separator: " ")
        guard fields.count >= 2 else { return nil }
        let target = String(fields[1])
        guard let components = URLComponents(string: "http://localhost\(target)"),
              let items = components.queryItems
        else { return nil }
        let code = items.first { $0.name == "code" }?.value
        let state = items.first { $0.name == "state" }?.value
        guard let code, !code.isEmpty, let state, !state.isEmpty else { return nil }
        return Callback(code: code, state: state)
    }

    private static func httpResponse(success: Bool) -> Data {
        let title = success ? "You're in." : "Sign-in error"
        let message = success
            ? "Nucleic captured your sign-in. You can close this tab and return to Nucleic."
            : "Nucleic could not read the sign-in response. Return to Nucleic and try again."
        let kicker = success ? "Signed in" : "Something went sideways"
        let html = pageTemplate
            .replacingOccurrences(of: "{{TITLE}}", with: title)
            .replacingOccurrences(of: "{{KICKER}}", with: kicker)
            .replacingOccurrences(of: "{{MESSAGE}}", with: message)
            .replacingOccurrences(of: "{{STATE}}", with: success ? "ok" : "err")
            .replacingOccurrences(of: "{{ICON}}", with: success ? "M5 12.5l4.5 4.5L19 7.5" : "M12 6v7M12 18v.01")
            .replacingOccurrences(of: "{{FINE}}", with: success ? "Your agents are already orbiting." : "")
        let body = Data(html.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    /// Self-contained landing page (no network fetches — it is served from a loopback socket). The
    /// atom is the website's brand mark (three orbits of agents round one nucleus), blown up and
    /// anchored so it runs off the right edge. Placeholders are filled by `httpResponse`.
    private static let pageTemplate = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>{{TITLE}}</title>
    <style>
    :root{--blue:#5e9bd8;--pink:#db5f97;--rust:#c47e69;--green:#5fa775;--amber:#d7a23f}
    *{box-sizing:border-box}
    html,body{height:100%;margin:0;overflow:hidden}
    body{font:16px/1.5 -apple-system,BlinkMacSystemFont,system-ui,sans-serif;color:#f1ece6;
      background:radial-gradient(90% 90% at 78% 50%,#1a1726 0%,#0b0b0d 62%);
      display:flex;align-items:center}
    .atom{position:fixed;top:50%;right:-24vmin;width:128vmin;height:128vmin;overflow:visible;
      transform:translateY(-50%);z-index:0;pointer-events:none;
      animation:atom-in 1.1s cubic-bezier(.2,.8,.2,1) both}
    .sys{transform-origin:200px 200px;animation:spin 90s linear infinite}
    .ring{fill:none;stroke-width:3.2;opacity:.9}
    .node{filter:drop-shadow(0 0 6px rgba(255,255,255,.35))}
    .nucleus{fill:#f6f0e8;transform-origin:200px 200px;animation:pulse 2.8s ease-in-out infinite}
    .halo{fill:none;stroke:#f6f0e8;stroke-width:1.2;opacity:.3;transform-origin:200px 200px;
      animation:ping 2.8s ease-out infinite}
    .err .nucleus{fill:var(--amber)}.err .halo{stroke:var(--amber)}
    .card{position:relative;z-index:1;max-width:30rem;margin-left:clamp(1.5rem,9vw,8rem);
      padding:1rem 0;text-shadow:0 1px 18px rgba(11,11,13,.9);animation:rise .8s .15s ease-out both}
    .kicker{display:inline-flex;align-items:center;gap:.55rem;font:600 12px/1 ui-monospace,SFMono-Regular,Menlo,monospace;
      letter-spacing:.14em;text-transform:uppercase;color:var(--green)}
    .err .kicker{color:var(--amber)}
    .badge{width:22px;height:22px;border-radius:50%;background:currentColor;display:grid;place-items:center}
    .badge svg{width:13px;height:13px;stroke:#0b0b0d;stroke-width:3;fill:none;stroke-linecap:round;stroke-linejoin:round}
    .badge path{stroke-dasharray:24;stroke-dashoffset:24;animation:draw .5s .7s ease-out forwards}
    h1{font-size:clamp(2.6rem,7vw,4.4rem);line-height:1.02;letter-spacing:-.03em;margin:1rem 0 .9rem;font-weight:700}
    p{margin:0;font-size:1.08rem;color:#cfc8c0;max-width:26rem}
    .fine{margin-top:1.6rem;font-size:.85rem;color:#8d8780}
    @keyframes spin{to{transform:rotate(360deg)}}
    @keyframes pulse{50%{transform:scale(1.35)}}
    @keyframes ping{0%{transform:scale(1);opacity:.45}100%{transform:scale(4.2);opacity:0}}
    @keyframes atom-in{from{opacity:0;transform:translateY(-50%) scale(.82) rotate(-12deg)}}
    @keyframes rise{from{opacity:0;transform:translateY(14px)}}
    @keyframes draw{to{stroke-dashoffset:0}}
    @media (max-width:700px){
      .atom{right:-52vmin;width:150vmin;height:150vmin;opacity:.55}
      .card{margin:0 1.5rem}
    }
    @media (prefers-reduced-motion:reduce){
      *{animation:none!important}.badge path{stroke-dashoffset:0}.dot,.halo{display:none}
    }
    </style></head>
    <body class="{{STATE}}">
    <svg class="atom" viewBox="0 0 400 400" xmlns="http://www.w3.org/2000/svg"
      xmlns:xlink="http://www.w3.org/1999/xlink" aria-hidden="true">
      <defs>
        <path id="oA" d="M 0,0 a 140,58 0 1,0 280,0 a 140,58 0 1,0 -280,0"/>
        <path id="oB" d="M 0,0 a 140,58 0 1,0 280,0 a 140,58 0 1,0 -280,0"/>
        <path id="oC" d="M 0,0 a 140,58 0 1,0 280,0 a 140,58 0 1,0 -280,0"/>
      </defs>
      <g class="sys">
        <g transform="rotate(80 200 200)">
          <ellipse class="ring" cx="200" cy="200" rx="140" ry="58" stroke="#5e9bd8"/>
          <circle class="node dot" cx="60" cy="200" r="7" fill="#5e9bd8">
            <animateMotion dur="6s" repeatCount="indefinite"><mpath xlink:href="#oA" href="#oA"/></animateMotion>
          </circle>
        </g>
        <g transform="rotate(20 200 200)">
          <ellipse class="ring" cx="200" cy="200" rx="140" ry="58" stroke="#db5f97"/>
          <circle class="node dot" cx="60" cy="200" r="7" fill="#db5f97">
            <animateMotion dur="8s" begin="-3s" repeatCount="indefinite"><mpath xlink:href="#oB" href="#oB"/></animateMotion>
          </circle>
        </g>
        <g transform="rotate(140 200 200)">
          <ellipse class="ring" cx="200" cy="200" rx="140" ry="58" stroke="#c47e69"/>
          <circle class="node dot" cx="60" cy="200" r="7" fill="#c47e69">
            <animateMotion dur="10s" begin="-1.5s" repeatCount="indefinite"><mpath xlink:href="#oC" href="#oC"/></animateMotion>
          </circle>
        </g>
      </g>
      <circle class="halo" cx="200" cy="200" r="9"/>
      <circle class="nucleus" cx="200" cy="200" r="9"/>
    </svg>
    <main class="card">
      <div class="kicker"><span class="badge"><svg viewBox="0 0 24 24"><path d="{{ICON}}"/></svg></span>{{KICKER}}</div>
      <h1>{{TITLE}}</h1>
      <p>{{MESSAGE}}</p>
      <div class="fine">{{FINE}}</div>
    </main>
    </body></html>
    """

    // MARK: - One-shot resolution

    private func deliver(_ callback: Callback) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        if let continuation = self.continuation {
            finished = true
            self.continuation = nil
            lock.unlock()
            continuation.resume(returning: callback)
        } else {
            // Arrived before waitForCallback — buffer it.
            pending = callback
            lock.unlock()
        }
    }

    private func fail(_ error: LoopbackError) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(throwing: error)
    }
}

/// Bridges the listener's `newConnectionHandler` (set before the instance exists) to the instance
/// once its port is known.
private final class ConnectionHandlerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _owner: OAuthLoopback?
    var owner: OAuthLoopback? {
        get { lock.lock(); defer { lock.unlock() }; return _owner }
        set { lock.lock(); _owner = newValue; lock.unlock() }
    }
    func handle(_ connection: NWConnection) {
        if let owner { owner.handle(connection) } else { connection.cancel() }
    }
}

/// Tiny lock-guarded box so the `stateUpdateHandler` (dispatch queue) can hand the resolved port
/// back to `start()` (which is waiting on a semaphore).
private final class PortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: UInt16?
    var value: UInt16? { lock.lock(); defer { lock.unlock() }; return _value }
    func set(_ v: UInt16?) { lock.lock(); _value = v; lock.unlock() }
}
#endif
