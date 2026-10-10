import Foundation
import NucleicLiveViews
import HydrangeaProtocol

#if canImport(SwiftTerm) && os(macOS)
import SwiftTerm
#endif

/// The owner's switch for sharing this Mac's shells (docs/REMOTE_LIVE_VIEWS.md §7): *Settings →
/// Devices → "Let paired devices use this Mac's terminals"*, on by default. A terminal is a
/// personal shell, so off withdraws the panel from every peer's facet and refuses any open.
public enum TerminalSharingSettings {
    public static let allowPairedDevicesKey = "terminal.allowPairedDevices"

    /// Read through `object(forKey:)` so an unset key is the default, on.
    public static func allowsPairedDevices(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: allowPairedDevicesKey) as? Bool ?? true
    }
}

extension AppStore {
    /// Whether this host serves remote terminals: it can run a PTY, and its owner shares them.
    nonisolated var servesTerminalLiveView: Bool {
        #if canImport(SwiftTerm) && os(macOS)
        TerminalSharingSettings.allowsPairedDevices()
        #else
        false
        #endif
    }
}

#if canImport(SwiftTerm) && os(macOS)

/// Owns the chats' shells (docs/REMOTE_LIVE_VIEWS.md §7). A shell used to live inside a Terminal
/// panel's view and die with it; here it outlives every view, so a reopened panel reattaches to
/// the running shell and a paired device types into the very same one the Mac shows. The local
/// panel and each remote view are equal clients of a ``SharedTerminal``.
@MainActor
public final class TerminalHost {
    /// Running shells one chat may hold.
    public static let maxPerSession = 8
    public static let ringCapacity = 256 * 1024

    public enum Failure: Error, Equatable {
        /// The chat already runs ``TerminalHost/maxPerSession`` shells.
        case tooMany
    }

    /// Each chat's terminals, oldest first.
    private var terminals: [SessionID: [SharedTerminal]] = [:]
    private var observers: [SessionID: [UUID: @MainActor () -> Void]] = [:]
    /// The shell each terminal runs, as a login shell.
    let shell: String

    public init(shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh") {
        self.shell = shell
    }

    public func terminals(for sessionID: SessionID) -> [SharedTerminal] {
        terminals[sessionID] ?? []
    }

    public func summaries(for sessionID: SessionID) -> [TerminalSummary] {
        terminals(for: sessionID).map(\.summary)
    }

    /// The terminal a client asked for: `terminalID` when it still exists; otherwise a new shell
    /// when `new` is set; otherwise the chat's most recently used running shell, starting one when
    /// there's none.
    public func attach(
        sessionID: SessionID, workingDirectory: String, terminalID: String? = nil,
        new: Bool = false
    ) throws -> SharedTerminal {
        if let terminalID, let existing = terminals(for: sessionID).first(where: { $0.id == terminalID }) {
            return existing
        }
        if !new,
            let recent = terminals(for: sessionID).filter(\.isRunning).max(by: { $0.lastUsed < $1.lastUsed })
        {
            return recent
        }
        return try start(sessionID: sessionID, workingDirectory: workingDirectory)
    }

    /// Start a login shell in the worktree, as the Terminal panel always has.
    public func start(sessionID: SessionID, workingDirectory: String) throws -> SharedTerminal {
        prune(sessionID)
        let existing = terminals(for: sessionID)
        guard existing.filter(\.isRunning).count < Self.maxPerSession else { throw Failure.tooMany }
        let ordinal = (existing.map(\.ordinal).max() ?? 0) + 1
        let terminal = SharedTerminal(sessionID: sessionID, ordinal: ordinal, host: self)
        terminals[sessionID, default: []].append(terminal)
        terminal.launch(shell: shell, workingDirectory: workingDirectory)
        changed(sessionID)
        return terminal
    }

    /// Hang up every shell a chat holds — the chat is being deleted.
    public func closeAll(_ sessionID: SessionID) {
        let closing = terminals.removeValue(forKey: sessionID) ?? []
        for terminal in closing { terminal.terminate() }
        changed(sessionID)
    }

    /// Hear about a chat's terminals coming, going, retitling, resizing, or exiting.
    public func observe(_ sessionID: SessionID, _ handler: @escaping @MainActor () -> Void) -> UUID {
        let token = UUID()
        observers[sessionID, default: [:]][token] = handler
        return token
    }

    public func removeObserver(_ token: UUID, for sessionID: SessionID) {
        observers[sessionID]?[token] = nil
        if observers[sessionID]?.isEmpty == true { observers[sessionID] = nil }
    }

    func changed(_ sessionID: SessionID) {
        for handler in (observers[sessionID] ?? [:]).values { handler() }
    }

    /// Drop exited shells nobody is looking at any more; an attached client keeps its exited
    /// shell listed so it can still read the last screen and the exit status.
    func prune(_ sessionID: SessionID) {
        guard let list = terminals[sessionID] else { return }
        let kept = list.filter { $0.isRunning || $0.hasClients }
        guard kept.count != list.count else { return }
        terminals[sessionID] = kept.isEmpty ? nil : kept
        changed(sessionID)
    }
}

/// One shell behind a PTY, shared by every client attached to it. It keeps a ring of its recent
/// output so any client can rebuild the screen, and the window title the shell last set. Its size
/// is the most recently active client's, as tmux's `latest` mode picks it: typing into a client
/// makes it active, and a full-screen program redraws for that client's size.
@MainActor
public final class SharedTerminal {
    public struct Client {
        var cols: Int
        var rows: Int
        let onOutput: @MainActor (ArraySlice<UInt8>) -> Void
    }

    public let id: String
    public let sessionID: SessionID
    let ordinal: Int
    public private(set) var title: String
    public private(set) var isRunning = false
    public private(set) var exitCode: Int32?
    public private(set) var cols = 80
    public private(set) var rows = 24
    public private(set) var lastUsed = Date()

    private weak var host: TerminalHost?
    private var process: LocalProcess?
    private var ring = TerminalOutputRing(capacity: TerminalHost.ringCapacity)
    private var scanner = TerminalTitleScanner()
    private var clients: [UUID: Client] = [:]
    private var activeClient: UUID?

    init(sessionID: SessionID, ordinal: Int, host: TerminalHost) {
        self.id = String(UUID().uuidString.prefix(8)).lowercased()
        self.sessionID = sessionID
        self.ordinal = ordinal
        self.title = "Terminal \(ordinal)"
        self.host = host
    }

    public var summary: TerminalSummary {
        TerminalSummary(id: id, title: title, isRunning: isRunning)
    }

    var hasClients: Bool { !clients.isEmpty }

    func launch(shell: String, workingDirectory: String) {
        let process = LocalProcess(delegate: self)
        self.process = process
        // `-l` gives a login shell, so the user's PATH and aliases are there.
        process.startProcess(
            executable: shell, args: ["-l"], environment: nil, execName: nil,
            currentDirectory: workingDirectory)
        isRunning = process.running
        if !isRunning { exitCode = -1 }
    }

    /// RIS and then the recent output: what rebuilds the screen on a clean emulator.
    public func replay() -> Data { ring.replay() }

    /// Attach a client at its size. The first client (or the only one) sets the PTY's size.
    public func connect(
        cols: Int, rows: Int, onOutput: @escaping @MainActor (ArraySlice<UInt8>) -> Void
    ) -> UUID {
        let token = UUID()
        clients[token] = Client(cols: cols, rows: rows, onOutput: onOutput)
        lastUsed = Date()
        if activeClient == nil || clients[activeClient!] == nil {
            activeClient = token
            applySize(cols: cols, rows: rows)
        }
        return token
    }

    public func disconnect(_ client: UUID) {
        clients[client] = nil
        if activeClient == client {
            // Hand the size to whoever is left, most recently connected first is as good as any.
            activeClient = clients.keys.first
            if let next = activeClient.flatMap({ clients[$0] }) {
                applySize(cols: next.cols, rows: next.rows)
            }
        }
        if !isRunning { host?.prune(sessionID) }
    }

    /// Keystrokes from `client`, which becomes the active one.
    public func write(_ bytes: some Collection<UInt8>, from client: UUID) {
        guard isRunning, let process else { return }
        lastUsed = Date()
        if activeClient != client, let size = clients[client] {
            activeClient = client
            applySize(cols: size.cols, rows: size.rows)
        }
        process.send(data: ArraySlice(bytes))
    }

    /// `client`'s emulator answering a query in the output. Every attached emulator answers the
    /// same query, so only the active client's answer reaches the shell.
    public func reply(_ bytes: some Collection<UInt8>, from client: UUID) {
        guard isRunning, let process, activeClient == client else { return }
        process.send(data: ArraySlice(bytes))
    }

    /// Whether `client` is the one whose size the PTY has.
    public func isActive(_ client: UUID) -> Bool { activeClient == client }

    /// `client`'s view is now this size. The PTY follows when that client is the active one.
    public func resize(_ client: UUID, cols: Int, rows: Int) {
        let cols = TerminalViewParams.clampCols(cols)
        let rows = TerminalViewParams.clampRows(rows)
        clients[client]?.cols = cols
        clients[client]?.rows = rows
        if activeClient == client || activeClient == nil {
            activeClient = client
            applySize(cols: cols, rows: rows)
        }
    }

    /// Hang up the shell: closing the PTY's controller sends its process group SIGHUP.
    public func terminate() {
        guard isRunning, let process else { return }
        let pid = process.shellPid
        // SwiftTerm's terminate also cancels its exit monitor, so the delegate never hears of
        // this exit: record it here, and reap the child ourselves.
        process.terminate()
        exited(nil)
        guard pid > 0 else { return }
        Task.detached(priority: .utility) {
            var status: Int32 = 0
            for _ in 0..<50 {
                if waitpid(pid, &status, WNOHANG) != 0 { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Something in the job ignored the hangup.
            kill(pid, SIGKILL)
            waitpid(pid, &status, 0)
        }
    }

    private func applySize(cols: Int, rows: Int) {
        guard cols != self.cols || rows != self.rows else { return }
        self.cols = cols
        self.rows = rows
        if isRunning, let process, process.childfd >= 0 {
            var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
        }
        host?.changed(sessionID)
    }

    fileprivate func received(_ slice: ArraySlice<UInt8>) {
        ring.append(slice)
        if let newTitle = scanner.scan(slice), !newTitle.isEmpty, newTitle != title {
            title = newTitle
            host?.changed(sessionID)
        }
        for client in clients.values { client.onOutput(slice) }
        // With no emulator attached nothing answers a cursor-position query, and some shells
        // (hydrashell) give up and exit when theirs goes unanswered. Answer it for them.
        if clients.isEmpty, isRunning, let process, slice.firstRange(of: Self.cursorQuery) != nil {
            process.send(data: ArraySlice(Self.cursorHome))
        }
    }

    /// DSR 6, "where is the cursor?", and a CPR answer for the top-left cell.
    private static let cursorQuery: [UInt8] = [0x1B, 0x5B, 0x36, 0x6E]
    private static let cursorHome: [UInt8] = [0x1B, 0x5B, 0x31, 0x3B, 0x31, 0x52]

    /// `status` is the raw wait status, or nil when the shell was hung up from here.
    fileprivate func exited(_ status: Int32?) {
        guard isRunning else { return }
        isRunning = false
        // As a shell reports it: the exit status, or 128 plus the signal that killed it.
        exitCode = status.map { $0 & 0x7F == 0 ? ($0 >> 8) & 0xFF : 128 + ($0 & 0x7F) }
        host?.changed(sessionID)
        if clients.isEmpty { host?.prune(sessionID) }
    }
}

// LocalProcess delivers on the main queue (its default), so these run on the main actor.
extension SharedTerminal: @preconcurrency LocalProcessDelegate {
    public func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        exited(exitCode)
    }

    public func dataReceived(slice: ArraySlice<UInt8>) {
        received(slice)
    }

    public func getWindowSize() -> winsize {
        winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
    }
}

#endif
