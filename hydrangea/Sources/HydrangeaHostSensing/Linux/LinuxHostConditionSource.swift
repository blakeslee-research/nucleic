import Foundation
import HydrangeaProtocol

// The Linux source (B1 plan §1.3): sysfs and procfs only, polled. UPower and logind over D-Bus are
// B3's, because only sleep and shutdown notices need them.
//
// The reading code takes its filesystem root as a parameter and does plain file reads, so it
// compiles on every platform and a test points it at a fixture tree. Only `makeDefaultSource`
// chooses it by platform.

/// One entry of `/sys/class/power_supply`, as the kernel exposes it. Every field is optional: a
/// supply exposes only what its driver knows.
struct LinuxPowerSupply: Equatable {
    var name: String
    /// `Mains`, `Battery`, `UPS`, `USB`, `USB_C`, `USB_PD`, `Wireless`, …
    var type: String
    var online: Bool?
    /// `Charging`, `Discharging`, `Not charging`, `Full`, `Unknown`.
    var status: String?
    /// `System` (a laptop's own battery) or `Device` (a mouse, a pair of earbuds).
    var scope: String?
    var capacityPercent: Double?
    /// Seconds.
    var timeToEmptyNow: Double?
    /// µWh and µW, or µAh and µA on a driver that reports charge instead of energy.
    var energyNow: Double?
    var energyFull: Double?
    var powerNow: Double?
    var chargeNow: Double?
    var chargeFull: Double?
    var currentNow: Double?

    var isBattery: Bool { type.caseInsensitiveCompare("Battery") == .orderedSame }
    var isUPS: Bool { type.caseInsensitiveCompare("UPS") == .orderedSame }
    var isDischarging: Bool { status?.caseInsensitiveCompare("Discharging") == .orderedSame }

    /// Mains, a USB charger and wireless charging are all power from the wall.
    var isExternalPower: Bool {
        let type = type.lowercased()
        return type == "mains" || type.hasPrefix("usb") || type == "wireless"
    }
}

struct LinuxThermalZone: Equatable {
    var name: String
    /// Millidegrees Celsius.
    var temperature: Double?
    var trips: [Trip]

    struct Trip: Equatable {
        /// `critical`, `hot`, `passive` or `active`.
        var type: String
        var temperature: Double
    }
}

/// Reads the Linux condition from a (possibly fake) filesystem root.
struct LinuxHostConditionReader: Sendable {
    var root: URL
    var dataRoot: URL

    init(root: URL = URL(fileURLWithPath: "/"), dataRoot: URL) {
        self.root = root
        self.dataRoot = dataRoot
    }

    func read(at date: Date) -> HydrangeaHostCondition {
        let supplies = powerSupplies()
        let power = Self.powerSource(of: supplies)
        let batteries = supplies.filter { $0.isBattery && $0.scope?.lowercased() != "device" }
        let percent = Self.batteryPercent(of: batteries)
        let minutes =
            power == .battery || power == .ups ? Self.minutesRemaining(of: batteries) : nil
        return HydrangeaHostCondition(
            power: power, batteryPercent: percent, minutesRemaining: minutes, lid: lid(),
            thermal: Self.thermalState(of: thermalZones()), lowPowerMode: false,
            networkExpensive: false, networkConstrained: false,
            diskCriticallyLow: HostDiskProbe.isCriticallyLow(at: dataRoot),
            pendingTransition: nil, observedAt: date)
    }

    // MARK: Filesystem

    func powerSupplies() -> [LinuxPowerSupply] {
        let directory = path("sys/class/power_supply")
        return entries(of: directory).compactMap { name in
            let base = directory + "/" + name
            guard let type = text(base + "/type") else { return nil }
            return LinuxPowerSupply(
                name: name, type: type,
                online: number(base + "/online").map { $0 != 0 },
                status: text(base + "/status"), scope: text(base + "/scope"),
                capacityPercent: number(base + "/capacity"),
                timeToEmptyNow: number(base + "/time_to_empty_now"),
                energyNow: number(base + "/energy_now"), energyFull: number(base + "/energy_full"),
                powerNow: number(base + "/power_now"), chargeNow: number(base + "/charge_now"),
                chargeFull: number(base + "/charge_full"),
                currentNow: number(base + "/current_now"))
        }
    }

    /// `/proc/acpi/button/lid/*/state`; `.none` when no lid button exists (a desktop, a server, a
    /// container).
    func lid() -> HydrangeaLidState {
        let directory = path("proc/acpi/button/lid")
        for name in entries(of: directory) {
            if let state = text(directory + "/" + name + "/state") {
                return Self.lidState(from: state)
            }
        }
        return .none
    }

    func thermalZones() -> [LinuxThermalZone] {
        let directory = path("sys/class/thermal")
        return entries(of: directory).filter { $0.hasPrefix("thermal_zone") }.map { name in
            let base = directory + "/" + name
            var trips: [LinuxThermalZone.Trip] = []
            for index in 0..<32 {
                guard let temperature = number(base + "/trip_point_\(index)_temp"),
                    let type = text(base + "/trip_point_\(index)_type")
                else {
                    // Trip points are numbered from 0 without gaps in practice; one missing
                    // index ends the list.
                    break
                }
                trips.append(.init(type: type.lowercased(), temperature: temperature))
            }
            return LinuxThermalZone(name: name, temperature: number(base + "/temp"), trips: trips)
        }
    }

    // MARK: Pure parsing

    /// `state:      open` / `state:      closed`.
    static func lidState(from contents: String) -> HydrangeaLidState {
        let value = contents.split(separator: ":").last.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        switch value {
        case "open": return .open
        case "closed": return .closed
        default: return .none
        }
    }

    /// - an online mains (or USB or wireless) supply is `ac`;
    /// - otherwise a discharging `UPS` supply is `ups`;
    /// - otherwise a discharging battery is `battery`;
    /// - a battery that is charging or full is on external power even when no supply says so;
    /// - no supplies, or none that say anything, is `unknown`.
    static func powerSource(of supplies: [LinuxPowerSupply]) -> HydrangeaPowerSource {
        if supplies.contains(where: { $0.isExternalPower && $0.online == true }) { return .ac }
        if supplies.contains(where: { $0.isUPS && $0.isDischarging }) { return .ups }
        let batteries = supplies.filter { $0.isBattery && $0.scope?.lowercased() != "device" }
        if batteries.contains(where: \.isDischarging) { return .battery }
        let onWall = batteries.contains {
            guard let status = $0.status?.lowercased() else { return false }
            return status == "charging" || status == "full" || status == "not charging"
        }
        return onWall ? .ac : .unknown
    }

    /// The mean charge across the host's own batteries, rounded to a whole point (real sources
    /// round, so a 0.01 % wobble is never a new condition). Nil with no battery.
    static func batteryPercent(of batteries: [LinuxPowerSupply]) -> Double? {
        let readings = batteries.compactMap(percent(of:))
        guard !readings.isEmpty else { return nil }
        return (readings.reduce(0, +) / Double(readings.count)).rounded().clamped(to: 0...100)
    }

    private static func percent(of battery: LinuxPowerSupply) -> Double? {
        if let capacity = battery.capacityPercent { return capacity }
        if let now = battery.energyNow, let full = battery.energyFull, full > 0 {
            return now / full * 100
        }
        if let now = battery.chargeNow, let full = battery.chargeFull, full > 0 {
            return now / full * 100
        }
        return nil
    }

    /// Whole minutes left on the discharging batteries: the driver's own `time_to_empty_now`, else
    /// remaining energy over the present draw (or charge over current).
    static func minutesRemaining(of batteries: [LinuxPowerSupply]) -> Double? {
        let discharging = batteries.filter(\.isDischarging)
        guard !discharging.isEmpty else { return nil }
        let reported = discharging.compactMap(\.timeToEmptyNow).filter { $0 > 0 }
        if reported.count == discharging.count, let seconds = reported.max() {
            return (seconds / 60).rounded()
        }
        let energy = discharging.compactMap(\.energyNow).reduce(0, +)
        let power = discharging.compactMap(\.powerNow).reduce(0, +)
        if energy > 0, power > 0 { return (energy / power * 60).rounded() }
        let charge = discharging.compactMap(\.chargeNow).reduce(0, +)
        let current = discharging.compactMap(\.currentNow).reduce(0, +)
        if charge > 0, current > 0 { return (charge / current * 60).rounded() }
        return nil
    }

    /// Reaching a `critical` trip is `critical`; reaching a `hot` or `passive` trip is `serious`;
    /// otherwise `nominal`. A zone with no temperature or no trips says nothing.
    static func thermalState(of zones: [LinuxThermalZone]) -> HydrangeaThermalState {
        var state = HydrangeaThermalState.nominal
        for zone in zones {
            guard let temperature = zone.temperature else { continue }
            for trip in zone.trips where temperature >= trip.temperature {
                switch trip.type {
                case "critical": return .critical
                case "hot", "passive": state = .serious
                default: break
                }
            }
        }
        return state
    }

    // MARK: File helpers

    private func path(_ relative: String) -> String {
        root.appendingPathComponent(relative).path
    }

    private func entries(of directory: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? []).sorted()
    }

    private func text(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path),
            let string = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func number(_ path: String) -> Double? {
        text(path).flatMap { Double($0) }
    }
}

extension Double {
    fileprivate func clamped(to range: ClosedRange<Double>) -> Double {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

/// Polls sysfs and procfs every `HydrangeaHostSensing.pollInterval` on the injected clock. A
/// container with none of these files reports `power .unknown`, `lid .none` and `thermal .nominal`.
///
/// The plan also has `SIGUSR1` force a read for tests. A library that installs a process-wide
/// signal handler collides with the host's own (`nucleicd` owns SIGTERM and friends), so the test
/// hook is `refresh()` instead.
public final class LinuxHostConditionSource: HydrangeaRereadableHostConditionSource,
    @unchecked Sendable
{
    private let polled: HydrangeaPolledHostConditionSource

    /// - Parameters:
    ///   - root: the filesystem root to read; `/` in production, a fixture tree in a test.
    ///   - dataRoot: the node's data volume, for `diskCriticallyLow`.
    public init(
        root: URL = URL(fileURLWithPath: "/"), dataRoot: URL,
        clock: HydrangeaHostSensingClock = .continuous,
        interval: Duration = HydrangeaHostSensing.pollInterval
    ) {
        let reader = LinuxHostConditionReader(root: root, dataRoot: dataRoot)
        polled = HydrangeaPolledHostConditionSource(
            interval: interval, clock: clock, read: { reader.read(at: $0) })
    }

    /// Reads now and tells subscribers if anything changed.
    @discardableResult
    public func refresh() -> HydrangeaHostCondition { polled.refresh() }

    public func stop() { polled.stop() }

    public func currentCondition() async -> HydrangeaHostCondition {
        await polled.currentCondition()
    }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> { polled.conditions() }
}
