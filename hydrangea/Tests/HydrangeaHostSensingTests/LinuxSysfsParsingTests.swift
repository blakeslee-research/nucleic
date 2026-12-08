import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaHostSensing

/// A fake root filesystem: `sys/class/power_supply`, `sys/class/thermal` and
/// `proc/acpi/button/lid` laid out as the kernel does.
final class FakeSysfs {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sensing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func write(_ relative: String, _ contents: String) throws {
        let url = root.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (contents + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    func supply(_ name: String, _ attributes: [String: String]) throws {
        for (key, value) in attributes {
            try write("sys/class/power_supply/\(name)/\(key)", value)
        }
    }

    func zone(_ name: String, temp: Int, trips: [(type: String, temp: Int)]) throws {
        try write("sys/class/thermal/\(name)/temp", String(temp))
        for (index, trip) in trips.enumerated() {
            try write("sys/class/thermal/\(name)/trip_point_\(index)_type", trip.type)
            try write("sys/class/thermal/\(name)/trip_point_\(index)_temp", String(trip.temp))
        }
    }

    func lid(_ state: String) throws {
        try write("proc/acpi/button/lid/LID0/state", "state:      \(state)")
    }

    func reader() -> LinuxHostConditionReader {
        LinuxHostConditionReader(root: root, dataRoot: root)
    }
}

@Suite struct LinuxSysfsParsingTests {
    private static let date = Date(timeIntervalSinceReferenceDate: 100)

    // MARK: Power

    @Test func aDischargingBatteryIsBatteryWithMinutesFromTheDriver() throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "0"])
        try fs.supply(
            "BAT0",
            [
                "type": "Battery", "status": "Discharging", "capacity": "41",
                "time_to_empty_now": "5430",
            ])
        let condition = fs.reader().read(at: Self.date)
        #expect(condition.power == .battery)
        #expect(condition.batteryPercent == 41)
        // 5430 s is 90.5 min, rounded to a whole minute.
        #expect(condition.minutesRemaining == 91)
    }

    // MARK: Lid

    // MARK: Thermal

    @Test func reachingACriticalTripIsCritical() throws {
        let fs = try FakeSysfs()
        try fs.zone(
            "thermal_zone0", temp: 100_000,
            trips: [("passive", 90_000), ("hot", 95_000), ("critical", 100_000)])
        #expect(fs.reader().read(at: Self.date).thermal == .critical)
    }

    // MARK: A host with none of these

}
