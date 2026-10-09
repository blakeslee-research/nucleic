import Foundation
import Testing
import HydrangeaMesh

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

    /// A suite pre-loaded with an all-day quiet-hours range, so every assertion below turns
    /// purely on the per-kind selection rather than on the clock.
    private func alwaysQuietSuite() -> (UserDefaults, String) {
        let suiteName = "NotificationDoNotDisturbTests.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        NotificationDoNotDisturb.save([.init(startMinutes: 0, endMinutes: 23 * 60 + 59)], defaults: suite)
        return (suite, suiteName)
    }

    private var noon: Date { date(hour: 12, minute: 0) }

    @Test func remoteAlertsRequireTheSeparateOptIn() {
        let (suite, suiteName) = alwaysQuietSuite()
        defer { suite.removePersistentDomain(forName: suiteName) }

        #expect(!NotificationDoNotDisturb.suppressesRemoteNotifications(
            at: noon, calendar: calendar, defaults: suite))
        suite.set(true, forKey: NotificationDoNotDisturb.remoteNotificationsKey)
        #expect(NotificationDoNotDisturb.suppressesRemoteNotifications(
            at: noon, calendar: calendar, defaults: suite))
    }

    /// With no selection ever written, quiet hours keep their pre-selection meaning: local
    /// sounds and the alarm go quiet, the Dock bounce doesn't, remote follows the old switch.
    @Test func absentSelectionFallsBackToLegacyBehavior() {
        let (suite, suiteName) = alwaysQuietSuite()
        defer { suite.removePersistentDomain(forName: suiteName) }

        #expect(NotificationDoNotDisturb.silencedKinds(defaults: suite) == [.alertSounds, .escalatingAlarm])
        suite.set(true, forKey: NotificationDoNotDisturb.remoteNotificationsKey)
        #expect(NotificationDoNotDisturb.silencedKinds(defaults: suite)
                == [.alertSounds, .escalatingAlarm, .remoteNotifications])
        #expect(!NotificationDoNotDisturb.silences(.dockBounce, at: noon, calendar: calendar, defaults: suite))
    }

    @Test func selectionSilencesOnlyTheChosenKinds() {
        let (suite, suiteName) = alwaysQuietSuite()
        defer { suite.removePersistentDomain(forName: suiteName) }
        // The motivating case: mute the repeating alarm, keep the one-shot cues and paired devices.
        NotificationDoNotDisturb.saveSilencedKinds([.escalatingAlarm], defaults: suite)

        #expect(NotificationDoNotDisturb.silences(.escalatingAlarm, at: noon, calendar: calendar, defaults: suite))
        #expect(!NotificationDoNotDisturb.silences(.alertSounds, at: noon, calendar: calendar, defaults: suite))
        #expect(!NotificationDoNotDisturb.suppressesRemoteNotifications(
            at: noon, calendar: calendar, defaults: suite))
    }

    /// An explicitly empty selection is not the same as never having chosen: it silences nothing
    /// rather than falling back to the legacy set.
    @Test func emptySelectionSilencesNothing() {
        let (suite, suiteName) = alwaysQuietSuite()
        defer { suite.removePersistentDomain(forName: suiteName) }
        NotificationDoNotDisturb.saveSilencedKinds([], defaults: suite)

        #expect(NotificationDoNotDisturb.silencedKinds(defaults: suite).isEmpty)
        for kind in NotificationDoNotDisturb.AlertKind.allCases {
            #expect(!NotificationDoNotDisturb.silences(kind, at: noon, calendar: calendar, defaults: suite))
        }
    }

    /// A selected kind still alerts outside the schedule — the selection narrows quiet hours,
    /// it doesn't mute the alert outright.
    @Test func selectedKindStillAlertsOutsideQuietHours() {
        let suiteName = "NotificationDoNotDisturbTests.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        NotificationDoNotDisturb.save([.init(startMinutes: 22 * 60, endMinutes: 7 * 60)], defaults: suite)
        NotificationDoNotDisturb.saveSilencedKinds(
            Set(NotificationDoNotDisturb.AlertKind.allCases), defaults: suite)

        #expect(NotificationDoNotDisturb.silences(
            .alertSounds, at: date(hour: 23, minute: 0), calendar: calendar, defaults: suite))
        #expect(!NotificationDoNotDisturb.silences(
            .alertSounds, at: noon, calendar: calendar, defaults: suite))
    }

    @Test func unknownStoredKindsAreDropped() {
        let (suite, suiteName) = alwaysQuietSuite()
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.set(["escalatingAlarm", "somethingFromANewerBuild"],
                  forKey: NotificationDoNotDisturb.silencedKindsKey)

        #expect(NotificationDoNotDisturb.silencedKinds(defaults: suite) == [.escalatingAlarm])
    }
}
