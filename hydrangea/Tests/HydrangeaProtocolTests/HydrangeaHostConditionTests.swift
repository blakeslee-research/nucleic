import Foundation
import Testing

@testable import HydrangeaProtocol

/// The host condition (docs/AGENT_EVACUATION.md R2) and the hysteresis built on it (R4, R8).
@Suite struct HydrangeaHostConditionTests {
    private static let date = Date(timeIntervalSinceReferenceDate: 1234.5)

    private static let full = HydrangeaHostCondition(
        power: .battery, batteryPercent: 37, minutesRemaining: 95, lid: .open,
        thermal: .fair, lowPowerMode: true, networkExpensive: true, networkConstrained: true,
        diskCriticallyLow: true,
        pendingTransition: HydrangeaHostTransition(kind: .sleep, deadline: date + 30),
        observedAt: date)

    // MARK: The value

    @Test func theConditionRoundTripsInBothEncodingsAndDialects() throws {
        for condition in [Self.full, .unknown] {
            for wireDialect in HydrangeaWireDialect.allCases {
                let json = try ProtocolJSON.encode(condition, wireDialect: wireDialect)
                let fromJSON = try ProtocolJSON.decode(HydrangeaHostCondition.self, from: json)
                #expect(fromJSON == condition)
                #expect(fromJSON.observedAt == condition.observedAt)
                let cbor = try CBOREncoder(wireDialect: wireDialect).encode(condition)
                let fromCBOR = try CBORDecoder().decode(HydrangeaHostCondition.self, from: cbor)
                #expect(fromCBOR == condition)
                #expect(fromCBOR.observedAt == condition.observedAt)
            }
        }
    }

    @Test func missingFieldsDecodeToTheirUnknownDefaults() throws {
        let condition = try ProtocolJSON.decode(
            HydrangeaHostCondition.self, from: Data("{}".utf8))
        #expect(condition == .unknown)
        #expect(condition.power == .unknown)
        #expect(condition.lid == .none)
        #expect(condition.thermal == .nominal)
        #expect(condition.batteryPercent == nil)
        #expect(condition.pendingTransition == nil)
        #expect(!condition.lowPowerMode && !condition.diskCriticallyLow)
    }

    @Test func unknownRawValuesDecodeAsThemselves() throws {
        let condition = try ProtocolJSON.decode(HydrangeaHostCondition.self, from: Data(#"""
            {"power":"fuelCell","lid":"detached","thermal":"molten",
            "pendingTransition":{"kind":"hibernate","deadline":1264.5}}
            """#.utf8))
        #expect(condition.power.rawValue == "fuelCell")
        #expect(!condition.power.isKnown)
        #expect(condition.lid.rawValue == "detached")
        #expect(condition.thermal.rawValue == "molten")
        #expect(condition.pendingTransition?.kind.rawValue == "hibernate")
        // An unknown thermal state is no strain, and an unknown power source is no battery.
        #expect(condition.strains.isEmpty)
        #expect(!condition.isLowBattery(bucket: .critical))
    }

    @Test func equalityIgnoresWhenTheConditionWasRead() {
        var later = Self.full
        later.observedAt = Self.date + 3600
        #expect(later == Self.full)
        later.batteryPercent = 36
        #expect(later != Self.full)
    }

    // MARK: Hysteresis

    private func battery(
        _ percent: Double?, power: HydrangeaPowerSource = .battery, minutes: Double? = nil
    ) -> HydrangeaHostCondition {
        HydrangeaHostCondition(power: power, batteryPercent: percent, minutesRemaining: minutes)
    }

    @Test func rawBucketBoundaries() {
        let table: [(Double, HydrangeaBatteryBucket)] = [
            (100, .high), (50.5, .high), (50, .medium), (20, .medium), (19.9, .low),
            (10, .low), (9.9, .critical), (0, .critical),
        ]
        for (percent, bucket) in table {
            #expect(HydrangeaBatteryBucket.bucket(percent: percent) == bucket, "\(percent)")
        }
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

    /// The plan's worked example: 21, 20, 19, 20, 21 publishes medium until 19, then low until 25.
    @Test func aWobblingBatteryDoesNotFlap() {
        var bucket: HydrangeaBatteryBucket?
        var seen: [HydrangeaBatteryBucket?] = []
        for percent in [21.0, 20, 19, 20, 21, 24, 25, 24, 20, 19] {
            bucket = HydrangeaBatteryBucket.next(after: bucket, condition: battery(percent))
            seen.append(bucket)
        }
        #expect(seen == [
            .medium, .medium, .low, .low, .low, .low, .medium, .medium, .medium, .low,
        ])
    }

    @Test func lowBatteryNeedsBattery() {
        #expect(battery(15).isLowBattery(bucket: .low))
        #expect(battery(5).isLowBattery(bucket: .critical))
        #expect(!battery(15, power: .ac).isLowBattery(bucket: .low))
        #expect(!battery(30).isLowBattery(bucket: .medium))
        #expect(!battery(nil).isLowBattery(bucket: nil))
    }

    @Test func strainsAreSortedAndOnlyTheKnownOnes() {
        #expect(Self.full.strains == [.diskCriticallyLow, .lowPowerMode])
        #expect(HydrangeaHostCondition(thermal: .serious).strains == [.thermalSerious])
        #expect(HydrangeaHostCondition(thermal: .critical).strains == [.thermalCritical])
        #expect(HydrangeaHostCondition(thermal: .fair).strains.isEmpty)
        #expect(HydrangeaHostCondition.unknown.strains.isEmpty)
    }

    // MARK: Sources

    @Test func thePushedSourceDropsDuplicatesAndYieldsTheCurrentValueFirst() async {
        let source = HydrangeaPushedHostConditionSource(battery(40))
        let stream = source.conditions()
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == battery(40))

        var reread = battery(40)
        reread.observedAt = Self.date
        #expect(!source.update(reread))
        #expect(source.update(battery(39)))
        #expect(!source.update(battery(39)))
        #expect(source.update(battery(38)))
        #expect(await iterator.next() == battery(39))
        #expect(await iterator.next() == battery(38))
        #expect(await source.currentCondition() == battery(38))

        // An independent subscription starts from the latest value.
        var second = source.conditions().makeAsyncIterator()
        #expect(await second.next() == battery(38))
        source.finish()
        #expect(await iterator.next() == nil)
        #expect(await second.next() == nil)
    }

    @Test func theStaticSourceYieldsOnceAndFinishes() async {
        let source = HydrangeaStaticHostConditionSource(.unknown)
        var iterator = source.conditions().makeAsyncIterator()
        #expect(await iterator.next() == .unknown)
        #expect(await iterator.next() == nil)
        #expect(await source.currentCondition() == .unknown)
    }
}
