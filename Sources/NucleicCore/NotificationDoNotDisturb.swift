import Foundation

/// The user's recurring quiet-hours schedule for attention-seeking notifications, and which
/// kinds of alert those hours actually silence. Times are stored as local wall-clock minutes
/// rather than dates, so a range such as 22:00–07:00 keeps its intended meaning through
/// daylight-saving changes and on every day of the week.
public enum NotificationDoNotDisturb {
    public static let scheduleKey = "nucleic.notifications.doNotDisturb.ranges"
    /// The legacy single "also silence alerts on paired devices" switch. Superseded by
    /// `silencedKindsKey`, and now read only to seed the per-kind selection for a user
    /// upgrading from that switch — see `legacySilencedKinds`.
    public static let remoteNotificationsKey = "nucleic.notifications.doNotDisturb.remote"
    public static let silencedKindsKey = "nucleic.notifications.doNotDisturb.silenced"

    /// A class of attention-seeking alert that quiet hours can silence. Each is opted in
    /// separately, so a nightly range can mute the repeating alarm while normal cues still
    /// sound — or mute this Mac while paired devices keep alerting.
    public enum AlertKind: String, CaseIterable, Codable, Identifiable, Sendable {
        /// The one-shot cues for a chat that finished or now needs you.
        case alertSounds
        /// The sound that repeats until you return to the chat that needs you.
        case escalatingAlarm
        /// Bouncing the Dock icon for a chat that has been waiting on you a while.
        case dockBounce
        /// Alerting pushes to paired devices. Silent maintenance pushes are never affected:
        /// they keep remote state and Live Activities current without playing an alert.
        case remoteNotifications

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .alertSounds: "Alert sounds"
            case .escalatingAlarm: "Escalating alarm"
            case .dockBounce: "Dock bouncing"
            case .remoteNotifications: "Remote notifications"
            }
        }

        public var caption: String {
            switch self {
            case .alertSounds: "The one-shot cues when a chat finishes or needs you."
            case .escalatingAlarm: "The sound that repeats until you return to the chat."
            case .dockBounce: "The Dock icon bounce for a chat that has waited a while."
            case .remoteNotifications:
                "Alerting notifications sent to paired devices. Background updates continue."
            }
        }
    }

    public struct TimeRange: Codable, Equatable, Identifiable, Sendable {
        /// Minutes since local midnight, in `0...1,439`.
        public var startMinutes: Int
        /// Minutes since local midnight, in `0...1,439`.
        public var endMinutes: Int

        public var id: String { "\(startMinutes)-\(endMinutes)" }

        public init(startMinutes: Int, endMinutes: Int) {
            self.startMinutes = Self.clamp(startMinutes)
            self.endMinutes = Self.clamp(endMinutes)
        }

        /// A same-time range is ignored rather than unexpectedly becoming an all-day mute.
        public func contains(_ minute: Int) -> Bool {
            guard startMinutes != endMinutes else { return false }
            if startMinutes < endMinutes {
                return minute >= startMinutes && minute < endMinutes
            }
            // A range that crosses midnight, e.g. 22:00–07:00.
            return minute >= startMinutes || minute < endMinutes
        }

        private static func clamp(_ minute: Int) -> Int { min(max(minute, 0), 1_439) }
    }

    public static func ranges(defaults: UserDefaults = .standard) -> [TimeRange] {
        guard let data = defaults.data(forKey: scheduleKey),
              let decoded = try? JSONDecoder().decode([TimeRange].self, from: data)
        else { return [] }
        return decoded
    }

    public static func save(_ ranges: [TimeRange], defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(ranges) else { return }
        defaults.set(data, forKey: scheduleKey)
    }

    public static func isActive(
        at date: Date = .now,
        calendar: Calendar = .current,
        ranges: [TimeRange]
    ) -> Bool {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        return ranges.contains { $0.contains(minute) }
    }

    public static func isActive(
        at date: Date = .now,
        calendar: Calendar = .current,
        defaults: UserDefaults = .standard
    ) -> Bool {
        isActive(at: date, calendar: calendar, ranges: ranges(defaults: defaults))
    }

    /// The alert kinds the user has chosen to silence during quiet hours. Unknown raw values
    /// are dropped rather than failing the whole read, so a selection written by a newer build
    /// degrades to the kinds this one understands.
    public static func silencedKinds(defaults: UserDefaults = .standard) -> Set<AlertKind> {
        // An explicit empty selection persists as an empty array, which is distinguishable from
        // the key never having been written — only the latter falls back to the legacy meaning.
        guard let stored = defaults.array(forKey: silencedKindsKey) as? [String] else {
            return legacySilencedKinds(defaults: defaults)
        }
        return Set(stored.compactMap(AlertKind.init(rawValue:)))
    }

    public static func saveSilencedKinds(_ kinds: Set<AlertKind>, defaults: UserDefaults = .standard) {
        // Written in `allCases` order so the stored array is stable across saves of the same set.
        defaults.set(AlertKind.allCases.filter(kinds.contains).map(\.rawValue), forKey: silencedKindsKey)
    }

    /// What quiet hours meant before the selection existed: local sounds and the alarm always
    /// went quiet, the Dock bounce never did, and paired devices followed the separate switch.
    private static func legacySilencedKinds(defaults: UserDefaults) -> Set<AlertKind> {
        var kinds: Set<AlertKind> = [.alertSounds, .escalatingAlarm]
        if defaults.object(forKey: remoteNotificationsKey) as? Bool ?? false {
            kinds.insert(.remoteNotifications)
        }
        return kinds
    }

    /// Whether this kind of alert should stay quiet right now — it is both one the user chose
    /// to silence and inside a scheduled range. Kinds left unselected alert as usual, so quiet
    /// hours with an empty selection silence nothing.
    public static func silences(
        _ kind: AlertKind,
        at date: Date = .now,
        calendar: Calendar = .current,
        defaults: UserDefaults = .standard
    ) -> Bool {
        silencedKinds(defaults: defaults).contains(kind)
            && isActive(at: date, calendar: calendar, defaults: defaults)
    }

    /// Whether an APNs alert should honor quiet hours. Silent maintenance pushes remain allowed:
    /// they keep remote state and Live Activities current without playing an alert.
    public static func suppressesRemoteNotifications(
        at date: Date = .now,
        calendar: Calendar = .current,
        defaults: UserDefaults = .standard
    ) -> Bool {
        silences(.remoteNotifications, at: date, calendar: calendar, defaults: defaults)
    }
}
