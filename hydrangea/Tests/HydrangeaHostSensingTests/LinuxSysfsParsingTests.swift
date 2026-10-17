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

    @Test func anOnlineMainsSupplyIsAC() throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        try fs.supply(
            "BAT0",
            ["type": "Battery", "status": "Charging", "capacity": "64", "scope": "System"])
        let condition = fs.reader().read(at: Self.date)
        #expect(condition.power == .ac)
        #expect(condition.batteryPercent == 64)
        // Minutes left are set only while discharging.
        #expect(condition.minutesRemaining == nil)
        #expect(condition.observedAt == Self.date)
    }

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

    @Test func minutesFallBackToEnergyOverPowerThenChargeOverCurrent() throws {
        let fs = try FakeSysfs()
        try fs.supply(
            "BAT0",
            [
                "type": "Battery", "status": "Discharging", "energy_now": "30000000",
                "energy_full": "60000000", "power_now": "15000000",
            ])
        var condition = fs.reader().read(at: Self.date)
        #expect(condition.power == .battery)
        // No `capacity`: the percentage is energy_now over energy_full.
        #expect(condition.batteryPercent == 50)
        // 30 Wh at 15 W is 2 h.
        #expect(condition.minutesRemaining == 120)

        let charge = try FakeSysfs()
        try charge.supply(
            "BAT0",
            [
                "type": "Battery", "status": "Discharging", "charge_now": "2000000",
                "charge_full": "4000000", "current_now": "1000000",
            ])
        condition = charge.reader().read(at: Self.date)
        #expect(condition.batteryPercent == 50)
        #expect(condition.minutesRemaining == 120)
    }

    @Test func aDischargingUPSIsUPS() throws {
        let fs = try FakeSysfs()
        try fs.supply("ups0", ["type": "UPS", "status": "Discharging", "online": "1"])
        #expect(fs.reader().read(at: Self.date).power == .ups)
    }

    @Test func mainsOutranksABatteryThatIsFullOrIdle() throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        try fs.supply("ups0", ["type": "UPS", "status": "Unknown", "online": "1"])
        try fs.supply("BAT0", ["type": "Battery", "status": "Full", "capacity": "100"])
        #expect(fs.reader().read(at: Self.date).power == .ac)
    }

    @Test func aUSBChargerCountsAsExternalPower() throws {
        let fs = try FakeSysfs()
        try fs.supply("ucsi-source-psy-USBC000:001", ["type": "USB", "online": "1"])
        try fs.supply("BAT0", ["type": "Battery", "status": "Not charging", "capacity": "80"])
        #expect(fs.reader().read(at: Self.date).power == .ac)
    }

    @Test func aChargingBatteryWithNoSupplyThatSaysSoIsStillOnTheWall() throws {
        let fs = try FakeSysfs()
        try fs.supply("BAT0", ["type": "Battery", "status": "Charging", "capacity": "12"])
        #expect(fs.reader().read(at: Self.date).power == .ac)
    }

    @Test func aPeripheralBatteryIsNotTheHostsBattery() throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        try fs.supply(
            "hid-mouse",
            ["type": "Battery", "status": "Discharging", "capacity": "7", "scope": "Device"])
        let condition = fs.reader().read(at: Self.date)
        #expect(condition.power == .ac)
        #expect(condition.batteryPercent == nil)
    }

    @Test func twoBatteriesAverageToAWholePoint() throws {
        let fs = try FakeSysfs()
        try fs.supply("BAT0", ["type": "Battery", "status": "Discharging", "capacity": "50"])
        try fs.supply("BAT1", ["type": "Battery", "status": "Discharging", "capacity": "31"])
        // 40.5 rounds to 41.
        #expect(fs.reader().read(at: Self.date).batteryPercent == 41)
    }

    // MARK: Lid

    @Test func theLidReadsOpenAndClosed() throws {
        let open = try FakeSysfs()
        try open.lid("open")
        #expect(open.reader().read(at: Self.date).lid == .open)
        let closed = try FakeSysfs()
        try closed.lid("closed")
        #expect(closed.reader().read(at: Self.date).lid == .closed)
    }

    @Test func aGarbledLidFileIsNoLid() {
        #expect(LinuxHostConditionReader.lidState(from: "state: ajar") == .none)
        #expect(LinuxHostConditionReader.lidState(from: "") == .none)
    }

    // MARK: Thermal

    @Test func reachingACriticalTripIsCritical() throws {
        let fs = try FakeSysfs()
        try fs.zone(
            "thermal_zone0", temp: 100_000,
            trips: [("passive", 90_000), ("hot", 95_000), ("critical", 100_000)])
        #expect(fs.reader().read(at: Self.date).thermal == .critical)
    }

    @Test func reachingAHotOrPassiveTripIsSerious() throws {
        let hot = try FakeSysfs()
        try hot.zone(
            "thermal_zone0", temp: 96_000, trips: [("hot", 95_000), ("critical", 110_000)])
        #expect(hot.reader().read(at: Self.date).thermal == .serious)
        let passive = try FakeSysfs()
        try passive.zone(
            "thermal_zone0", temp: 91_000, trips: [("passive", 90_000), ("critical", 110_000)])
        #expect(passive.reader().read(at: Self.date).thermal == .serious)
    }

    @Test func belowEveryTripIsNominalAndTheWorstZoneWins() throws {
        let fs = try FakeSysfs()
        try fs.zone(
            "thermal_zone0", temp: 45_000, trips: [("passive", 90_000), ("critical", 110_000)])
        #expect(fs.reader().read(at: Self.date).thermal == .nominal)
        try fs.zone("thermal_zone1", temp: 111_000, trips: [("critical", 110_000)])
        #expect(fs.reader().read(at: Self.date).thermal == .critical)
    }

    @Test func anActiveTripIsNotAStrain() throws {
        let fs = try FakeSysfs()
        try fs.zone("thermal_zone0", temp: 70_000, trips: [("active", 60_000)])
        #expect(fs.reader().read(at: Self.date).thermal == .nominal)
    }

    @Test func aZoneWithNoTripsOrNoTemperatureSaysNothing() throws {
        let fs = try FakeSysfs()
        try fs.write("sys/class/thermal/thermal_zone0/temp", "120000")
        try fs.write("sys/class/thermal/thermal_zone1/type", "x86_pkg_temp")
        try fs.write("sys/class/thermal/cooling_device0/type", "Processor")
        #expect(fs.reader().read(at: Self.date).thermal == .nominal)
    }

    // MARK: A host with none of these

    @Test func aContainerWithNoSysfsReportsUnknownNoneNominal() throws {
        let fs = try FakeSysfs()
        let condition = fs.reader().read(at: Self.date)
        #expect(condition.power == .unknown)
        #expect(condition.batteryPercent == nil)
        #expect(condition.minutesRemaining == nil)
        #expect(condition.lid == .none)
        #expect(condition.thermal == .nominal)
        #expect(!condition.lowPowerMode)
        #expect(!condition.networkExpensive)
        #expect(condition.pendingTransition == nil)
        #expect(condition == .unknown || condition.diskCriticallyLow)
    }

    @Test func aServerOnMainsOnlyIsACWithNoBattery() throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        let condition = fs.reader().read(at: Self.date)
        #expect(condition.power == .ac)
        #expect(condition.batteryPercent == nil)
        #expect(condition.lid == .none)
    }
}

@Suite struct LinuxHostConditionSourceTests {
    @Test func theFirstValueIsARealReadingAndRefreshPublishesAChange() async throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        try fs.supply("BAT0", ["type": "Battery", "status": "Charging", "capacity": "80"])
        let source = LinuxHostConditionSource(root: fs.root, dataRoot: fs.root)
        defer { source.stop() }

        var iterator = source.conditions().makeAsyncIterator()
        let first = await iterator.next()
        #expect(first?.power == .ac)
        #expect(first?.batteryPercent == 80)

        // The charger is pulled.
        try fs.supply("AC", ["type": "Mains", "online": "0"])
        try fs.supply("BAT0", ["type": "Battery", "status": "Discharging", "capacity": "80"])
        source.refresh()
        let second = await iterator.next()
        #expect(second?.power == .battery)
    }

    @Test func anUnchangedReadingIsNotRepublished() async throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        let source = LinuxHostConditionSource(root: fs.root, dataRoot: fs.root)
        defer { source.stop() }
        let stream = source.conditions()
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        source.refresh()
        source.refresh()
        try fs.supply("AC", ["type": "Mains", "online": "0"])
        source.refresh()
        // The next value after the first is the change, not a repeat.
        #expect(await iterator.next()?.power != .ac)
    }

    @Test func thePollRunsOnTheInjectedClock() async throws {
        let fs = try FakeSysfs()
        try fs.supply("AC", ["type": "Mains", "online": "1"])
        let gate = SleepGate()
        let clock = HydrangeaHostSensingClock(
            now: { Date(timeIntervalSinceReferenceDate: 5) }, sleep: { _ in await gate.wait() })
        let source = LinuxHostConditionSource(
            root: fs.root, dataRoot: fs.root, clock: clock, interval: .seconds(30))
        defer { source.stop() }
        var iterator = source.conditions().makeAsyncIterator()
        #expect(await iterator.next()?.power == .ac)

        try fs.supply("AC", ["type": "Mains", "online": "0"])
        try fs.supply("BAT0", ["type": "Battery", "status": "Discharging", "capacity": "50"])
        await gate.open()
        #expect(await iterator.next()?.power == .battery)
    }
}

/// A sleep the test releases by hand, standing in for the node clock's 30 s.
actor SleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var opened = 0

    func wait() async {
        if opened > 0 {
            opened -= 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        if waiters.isEmpty { opened += 1 } else { waiters.removeFirst().resume() }
    }
}
