import Foundation
import Testing

@testable import NucleicCore

@Suite struct NotificationDoNotDisturbTests {
    private let calendar = Calendar(identifier: .gregorian)

    private func date(hour: Int, minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 8, day: 18, hour: hour, minute: minute))!
    }

    @Test func daytimeRangeIncludesStartAndExcludesEnd() {
        let range = NotificationDoNotDisturb.TimeRange(startMinutes: 9 * 60, endMinutes: 17 * 60)
        #expect(NotificationDoNotDisturb.isActive(at: date(hour: 9, minute: 0), calendar: calendar, ranges: [range]))
        #expect(NotificationDoNotDisturb.isActive(at: date(hour: 16, minute: 59), calendar: calendar, ranges: [range]))
        #expect(!NotificationDoNotDisturb.isActive(at: date(hour: 17, minute: 0), calendar: calendar, ranges: [range]))
    }

    @Test func overnightRangeCrossesMidnight() {
        let range = NotificationDoNotDisturb.TimeRange(startMinutes: 22 * 60, endMinutes: 7 * 60)
        #expect(NotificationDoNotDisturb.isActive(at: date(hour: 23, minute: 0), calendar: calendar, ranges: [range]))
        #expect(NotificationDoNotDisturb.isActive(at: date(hour: 6, minute: 59), calendar: calendar, ranges: [range]))
        #expect(!NotificationDoNotDisturb.isActive(at: date(hour: 12, minute: 0), calendar: calendar, ranges: [range]))
    }

    @Test func remoteAlertsRequireTheSeparateOptIn() {
        let suiteName = "NotificationDoNotDisturbTests.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        NotificationDoNotDisturb.save([.init(startMinutes: 0, endMinutes: 23 * 60 + 59)], defaults: suite)

        #expect(!NotificationDoNotDisturb.suppressesRemoteNotifications(
            at: date(hour: 12, minute: 0), calendar: calendar, defaults: suite))
        suite.set(true, forKey: NotificationDoNotDisturb.remoteNotificationsKey)
        #expect(NotificationDoNotDisturb.suppressesRemoteNotifications(
            at: date(hour: 12, minute: 0), calendar: calendar, defaults: suite))
    }
}
