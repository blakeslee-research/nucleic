import Foundation

public enum MCPBridgeLocator {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var bridge: (any MCPBridgeProviding)?

    public static var current: (any MCPBridgeProviding)? {
        lock.lock()
        defer { lock.unlock() }
        return bridge
    }

    public static func install(_ bridge: any MCPBridgeProviding) {
        lock.lock()
        self.bridge = bridge
        lock.unlock()
    }

    /// Drop the installed bridge. Process-wide mutable state outlives the test that set it, so a
    /// test that installs a stub needs a way to put the locator back the way it found it rather
    /// than leaving its double in place for whatever runs next.
    public static func uninstall() {
        lock.lock()
        bridge = nil
        lock.unlock()
    }
}
