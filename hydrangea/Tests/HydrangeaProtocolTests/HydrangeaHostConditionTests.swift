import Foundation
import Testing

@testable import HydrangeaProtocol

/// The host condition (docs/AGENT_EVACUATION.md R2) and the hysteresis built on it (R4, R8).
@Suite struct HydrangeaHostConditionTests {

    // MARK: The value

    // MARK: Hysteresis

    private func battery(
        _ percent: Double?, power: HydrangeaPowerSource = .battery, minutes: Double? = nil
    ) -> HydrangeaHostCondition {
        HydrangeaHostCondition(power: power, batteryPercent: percent, minutesRemaining: minutes)
    }

    /// The truth table: previous bucket, reading, expected bucket.
    @Test func hysteresisTruthTable() {
        typealias Bucket = HydrangeaBatteryBucket
        let table: [(Bucket?, HydrangeaHostCondition, Bucket?, String)] = [
            // No battery.
            (nil, battery(nil, power: .ac), nil, "a desktop has no bucket"),
            (.medium, battery(nil), nil, "a battery that stops reporting has no bucket"),
            // First reading: no hysteresis to apply.
            (nil, battery(15), .low, "first reading"),
            (nil, battery(55), .high, "first reading"),
            // Falling: drops as soon as the boundary is passed.
            (.medium, battery(19), .low, "falls through 20"),
            (.high, battery(50), .medium, "falls through 50"),
            (.low, battery(9), .critical, "falls through 10"),
            (.high, battery(5), .critical, "falls several buckets at once"),
            // Rising: only at the boundary plus five.
            (.low, battery(20), .low, "20 is not enough to leave low"),
            (.low, battery(24), .low, "24 is not enough either"),
            (.low, battery(25), .medium, "25 rises to medium"),
            (.medium, battery(55), .medium, "55 does not rise past 50 + 5"),
            (.medium, battery(56), .high, "56 rises to high"),
            (.critical, battery(14), .critical, "14 stays critical"),
            (.critical, battery(15), .low, "15 rises to low"),
            (.critical, battery(40), .medium, "rises as far as the margin allows"),
            // AC power returns: low and critical lift at once to the raw bucket.
            (.low, battery(21, power: .ac), .medium, "AC lifts low at once"),
            (.critical, battery(12, power: .ac), .low, "AC lifts critical at once"),
            (.medium, battery(52, power: .ac), .medium, "AC does not lift medium early"),
            // Ten minutes or fewer left on battery is critical.
            (.high, battery(60, minutes: 10), .critical, "ten minutes left"),
            (nil, battery(80, minutes: 3), .critical, "three minutes left"),
            (.high, battery(60, minutes: 11), .high, "eleven minutes left"),
            (.high, battery(60, power: .ac, minutes: 5), .high, "minutes count only on battery"),
            (.critical, battery(60, minutes: 90), .high, "minutes recover; percent rules again"),
            // A bucket from a newer build is no information to start from.
            (Bucket(rawValue: "nearlyEmpty"), battery(30), .medium, "unknown prior"),
        ]
        for (previous, condition, expected, note) in table {
            #expect(
                HydrangeaBatteryBucket.next(after: previous, condition: condition) == expected,
                "\(note)")
        }
    }

    // MARK: Sources

}
