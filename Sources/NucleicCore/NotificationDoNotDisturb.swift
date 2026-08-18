import Foundation

/// The user's recurring quiet-hours schedule for attention-seeking notifications. Times are
/// stored as local wall-clock minutes rather than dates, so a range such as 22:00–07:00 keeps
/// its intended meaning through daylight-saving changes and on every day of the week.
public enum NotificationDoNotDisturb {
    public static let scheduleKey = "nucleic.notifications.doNotDisturb.ranges"
    public static let remoteNotificationsKey = "nucleic.notifications.doNotDisturb.remote"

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

    /// Whether an APNs alert should also honor quiet hours. Silent maintenance pushes remain
    /// allowed: they keep remote state and Live Activities current without playing an alert.
    public static func suppressesRemoteNotifications(
        at date: Date = .now,
        calendar: Calendar = .current,
        defaults: UserDefaults = .standard
    ) -> Bool {
        (defaults.object(forKey: remoteNotificationsKey) as? Bool ?? false)
            && isActive(at: date, calendar: calendar, defaults: defaults)
    }
}
