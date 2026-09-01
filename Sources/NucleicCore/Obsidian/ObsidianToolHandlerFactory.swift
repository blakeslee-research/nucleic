import Foundation

/// Builds the parsed, no-throw handler bundle installed on an agent run. Approval wrapping remains
/// an MCP-server concern; this factory is intentionally only routing.
public enum ObsidianWiring {
    public static func handlers(
        manager: ObsidianManager, eventSink: MonitorEventSink? = nil
    ) -> ObsidianToolHandlers {
        let watches = ObsidianWatchDelivery(manager: manager, eventSink: eventSink)
        return ObsidianToolHandlers(
            status: { await manager.status($0) },
            list: { await manager.list($0) },
            read: { await manager.read($0) },
            search: { await manager.search($0) },
            graph: { await manager.graph($0) },
            watch: { await watches.handle($0) },
            write: { await manager.write($0) },
            patch: { await manager.patch($0) },
            move: { await manager.move($0) },
            delete: { await manager.delete($0) },
            open: { await manager.open($0) },
            command: { await manager.command($0) },
            plugins: { await manager.plugins($0) })
    }
}

/// Owns the event-forwarding tasks behind one session's handler bundle. The backend explicitly
/// unsubscribes every recorded id during session teardown; deinit is a final fail-safe for a bundle
/// that is discarded before the backend gets that far.
private actor ObsidianWatchDelivery {
    private static let maximumSubscriptions = 5

    private let manager: ObsidianManager
    private let eventSink: MonitorEventSink?
    private var tasks: [String: Task<Void, Never>] = [:]
    private var pendingSubscriptions = 0

    init(manager: ObsidianManager, eventSink: MonitorEventSink?) {
        self.manager = manager
        self.eventSink = eventSink
    }

    deinit {
        for task in tasks.values { task.cancel() }
    }

    func handle(_ request: ObsidianWatchRequest) async -> ObsidianWatchReply {
        guard let eventSink else {
            return .denied(
                message: "Obsidian watch delivery is unavailable because this session has no event sink.")
        }
        switch request.action {
        case .subscribe:
            guard tasks.count + pendingSubscriptions < Self.maximumSubscriptions else {
                return .denied(
                    message: "Too many Obsidian watch subscriptions are active (max \(Self.maximumSubscriptions)).")
            }
            pendingSubscriptions += 1
            defer { pendingSubscriptions -= 1 }
            let reply = await manager.watch(request)
            guard case .result(let value) = reply,
                  let subscriptionID = value["subscription_id"]?.stringValue
            else { return reply }

            let events = await manager.events(
                pathPrefix: request.pathPrefix, eventTypes: request.eventTypes)
            let description = Self.description(for: request)
            tasks[subscriptionID] = Task {
                for await event in events {
                    if Task.isCancelled { break }
                    await eventSink(description, event.jsonValue().canonicalString())
                }
            }
            return reply

        case .unsubscribe:
            let reply = await manager.watch(request)
            if case .result = reply, let subscriptionID = request.subscriptionID {
                tasks.removeValue(forKey: subscriptionID)?.cancel()
            }
            return reply
        }
    }

    private static func description(for request: ObsidianWatchRequest) -> String {
        let path = request.pathPrefix?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathLabel = (path?.isEmpty == false) ? path! : "all paths"
        let eventLabel = request.eventTypes.isEmpty
            ? "all events" : request.eventTypes.sorted().joined(separator: ",")
        return "[Obsidian watch: \(pathLabel); \(eventLabel)]"
    }
}
