#if canImport(IOKit)
import Foundation
import HydrangeaProtocol
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import Network

// The macOS source (B1 plan §1.3). IOKit, Foundation and Network only, never AppKit, so a headless
// host links it too.
//
//   power, battery, minutes left   IOPSNotificationCreateRunLoopSource pushes each change; the
//                                  source then re-reads IOPSCopyPowerSourcesInfo.
//   lid                            IOPMrootDomain's AppleClamshellState, re-read on every
//                                  general-interest message rather than decoding its bits.
//   sleep                          IORegisterForSystemPower; will-sleep sets `pendingTransition`
//                                  and is acknowledged at once (holding it back is B3's bridge).
//   thermal, Low Power Mode        ProcessInfo, refreshed on its two notifications.
//   network cost                   NWPathMonitor.
//   disk                           HostDiskProbe every 60 s on the injected clock.
//
// Every IOKit callback runs on one private thread that owns a CFRunLoop. The callbacks carry no
// payload that matters: each one triggers a full re-read, so a missed message costs latency only.
//
// Shutdown, restart and logout are AppKit notices; the app feeds them through a pushed source
// (B3).

public final class DarwinHostConditionSource: HydrangeaRereadableHostConditionSource,
    @unchecked Sendable
{
    private let core: DarwinHostConditionCore

    public init(dataRoot: URL, clock: HydrangeaHostSensingClock = .continuous) {
        core = DarwinHostConditionCore(dataRoot: dataRoot, clock: clock)
        core.start()
    }

    deinit { core.stop() }

    /// Re-reads now and tells subscribers if anything changed.
    @discardableResult
    public func refresh() -> HydrangeaHostCondition { core.recompute() }

    /// The reading without publishing it: what `PowerSource`-style callers want.
    public static func currentReading(
        dataRoot: URL, clock: HydrangeaHostSensingClock = .continuous
    ) -> HydrangeaHostCondition {
        DarwinHostConditionCore.readOnce(dataRoot: dataRoot, clock: clock)
    }

    public func currentCondition() async -> HydrangeaHostCondition { core.recompute() }

    public func conditions() -> AsyncStream<HydrangeaHostCondition> { core.pushed.conditions() }
}

/// `IOAllowPowerChange` needs the root power domain's connection, which only exists once the
/// registration returns, hence the lock.
private final class RootPortAcknowledger: DarwinPowerChangeAcknowledger, @unchecked Sendable {
    private let lock = NSLock()
    private var port: io_connect_t = 0

    func set(_ port: io_connect_t) { lock.withLock { self.port = port } }

    func allowPowerChange(notificationID: Int) {
        let port = lock.withLock { self.port }
        guard port != 0 else { return }
        IOAllowPowerChange(port, notificationID)
    }
}

final class DarwinHostConditionCore: @unchecked Sendable {
    let pushed = HydrangeaPushedHostConditionSource(.unknown)

    private let dataRoot: URL
    private let clock: HydrangeaHostSensingClock
    private let acknowledger = RootPortAcknowledger()
    private let sleepHandler: DarwinSystemPowerHandler
    /// Serializes reads and publication across the IOKit thread, notification queues and the
    /// disk timer.
    private let lock = NSLock()
    private var pathExpensive = false
    private var pathConstrained = false
    private var diskLow = false

    private var runLoop: CFRunLoop?
    private var threadFinished: DispatchSemaphore?
    private var observers: [any NSObjectProtocol] = []
    private var pathMonitor: NWPathMonitor?
    private var diskTask: Task<Void, Never>?
    private static let diskInterval: Duration = .seconds(60)

    init(dataRoot: URL, clock: HydrangeaHostSensingClock) {
        self.dataRoot = dataRoot
        self.clock = clock
        sleepHandler = DarwinSystemPowerHandler(acknowledger: acknowledger, now: clock.now)
    }

    func start() {
        diskLow = HostDiskProbe.isCriticallyLow(at: dataRoot)
        startNotificationObservers()
        startPathMonitor()
        startIOKitThread()
        startDiskTimer()
        recompute()
    }

    func stop() {
        let loop = lock.withLock { () -> CFRunLoop? in
            diskTask?.cancel()
            diskTask = nil
            pathMonitor?.cancel()
            pathMonitor = nil
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            defer { runLoop = nil }
            return runLoop
        }
        if let loop, let finished = threadFinished {
            // A stop that lands before the thread enters `CFRunLoopRun` is a no-op, so repeat it
            // until the thread says it has left.
            repeat { CFRunLoopStop(loop) } while finished.wait(timeout: .now() + 0.05) == .timedOut
        }
        pushed.finish()
    }

    // MARK: Reading

    @discardableResult
    func recompute() -> HydrangeaHostCondition {
        lock.withLock {
            let condition = read()
            pushed.update(condition)
            return condition
        }
    }

    private func read() -> HydrangeaHostCondition {
        Self.condition(
            reading: Self.readPowerSources(), clamshellClosed: Self.readClamshell(),
            networkExpensive: pathExpensive, networkConstrained: pathConstrained,
            diskCriticallyLow: diskLow, pendingTransition: sleepHandler.pendingTransition,
            observedAt: clock.now())
    }

    /// A one-off reading with no IOKit thread: power, lid, thermal and Low Power Mode, and the
    /// disk. No network cost and no sleep notice, which need a running monitor.
    static func readOnce(dataRoot: URL, clock: HydrangeaHostSensingClock) -> HydrangeaHostCondition
    {
        condition(
            reading: readPowerSources(), clamshellClosed: readClamshell(),
            networkExpensive: false, networkConstrained: false,
            diskCriticallyLow: HostDiskProbe.isCriticallyLow(at: dataRoot),
            pendingTransition: nil, observedAt: clock.now())
    }

    static func condition(
        reading: DarwinPowerReading, clamshellClosed: Bool?, networkExpensive: Bool,
        networkConstrained: Bool, diskCriticallyLow: Bool,
        pendingTransition: HydrangeaHostTransition?, observedAt: Date
    ) -> HydrangeaHostCondition {
        let info = ProcessInfo.processInfo
        return HydrangeaHostCondition(
            power: DarwinPowerParsing.power(of: reading),
            batteryPercent: DarwinPowerParsing.batteryPercent(of: reading),
            minutesRemaining: DarwinPowerParsing.minutesRemaining(of: reading),
            lid: DarwinPowerParsing.lid(clamshellClosed: clamshellClosed),
            thermal: thermal(info.thermalState), lowPowerMode: info.isLowPowerModeEnabled,
            networkExpensive: networkExpensive, networkConstrained: networkConstrained,
            diskCriticallyLow: diskCriticallyLow, pendingTransition: pendingTransition,
            observedAt: observedAt)
    }

    static func thermal(_ state: ProcessInfo.ThermalState) -> HydrangeaThermalState {
        switch state {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .nominal
        }
    }

    /// The providing source, every source's description and the time estimate. "Copy" results are
    /// owned (retained); the "Get" lookups are not.
    static func readPowerSources() -> DarwinPowerReading {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return DarwinPowerReading(providing: nil, sources: [], timeRemainingSeconds: nil)
        }
        let providing = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String?
        let list =
            IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] ?? []
        let sources: [[String: AnyHashable]] = list.compactMap {
            guard
                let description = IOPSGetPowerSourceDescription(snapshot, $0)?
                    .takeUnretainedValue() as? [String: Any]
            else { return nil }
            return description.compactMapValues { $0 as? AnyHashable }
        }
        return DarwinPowerReading(
            providing: providing, sources: sources,
            timeRemainingSeconds: IOPSGetTimeRemainingEstimate())
    }

    /// `AppleClamshellState` on the root power domain; nil when the property is absent (a desktop).
    static func readClamshell() -> Bool? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard
            let property = IORegistryEntryCreateCFProperty(
                service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue(),
            CFGetTypeID(property) == CFBooleanGetTypeID()
        else { return nil }
        // swiftlint:disable:next force_cast
        return CFBooleanGetValue((property as! CFBoolean))
    }

    // MARK: Observers

    private func startNotificationObservers() {
        let center = NotificationCenter.default
        let refresh: @Sendable (Notification) -> Void = { [weak self] _ in self?.recompute() }
        observers = [
            center.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil,
                using: refresh),
            center.addObserver(
                forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: nil,
                using: refresh),
        ]
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            lock.withLock {
                pathExpensive = path.isExpensive
                pathConstrained = path.isConstrained
            }
            recompute()
        }
        monitor.start(queue: DispatchQueue(label: "HydrangeaHostSensing.path"))
        pathMonitor = monitor
    }

    private func startDiskTimer() {
        let clock = clock
        let dataRoot = dataRoot
        diskTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await clock.sleep(Self.diskInterval) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let low = HostDiskProbe.isCriticallyLow(at: dataRoot)
                lock.withLock { diskLow = low }
                recompute()
            }
        }
    }

    // MARK: The IOKit thread

    /// Starts the thread and waits until its sources are installed, so a power change right after
    /// `init` is not missed.
    private func startIOKitThread() {
        let ready = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        threadFinished = finished
        let thread = Thread { [self] in
            runIOKitLoop(ready: ready)
            finished.signal()
        }
        thread.name = "HydrangeaHostSensing.IOKit"
        thread.start()
        ready.wait()
    }

    private func runIOKitLoop(ready: DispatchSemaphore) {
        let loop = CFRunLoopGetCurrent()!
        let context = Unmanaged.passUnretained(self).toOpaque()

        // Power-source changes.
        let powerSource = IOPSNotificationCreateRunLoopSource(
            { context in
                guard let context else { return }
                Unmanaged<DarwinHostConditionCore>.fromOpaque(context).takeUnretainedValue()
                    .recompute()
            }, context)?.takeRetainedValue()
        if let powerSource { CFRunLoopAddSource(loop, powerSource, .defaultMode) }

        // Sleep and wake.
        var systemPowerPort: IONotificationPortRef?
        var systemPowerNotifier: io_object_t = 0
        let rootPort = IORegisterForSystemPower(
            context, &systemPowerPort,
            { refcon, _, message, argument in
                guard let refcon else { return }
                Unmanaged<DarwinHostConditionCore>.fromOpaque(refcon).takeUnretainedValue()
                    .systemPower(message: message, notificationID: Int(bitPattern: argument))
            }, &systemPowerNotifier)
        acknowledger.set(rootPort)
        if let systemPowerPort, let source = IONotificationPortGetRunLoopSource(systemPowerPort)
        {
            CFRunLoopAddSource(loop, source.takeUnretainedValue(), .defaultMode)
        }

        // The lid, through the root power domain's general-interest messages.
        let clamshellPort = IONotificationPortCreate(kIOMainPortDefault)
        let rootDomain = IOServiceGetMatchingService(
            kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        var clamshellNotifier: io_object_t = 0
        if let clamshellPort, rootDomain != 0 {
            IOServiceAddInterestNotification(
                clamshellPort, rootDomain, kIOGeneralInterest,
                { refcon, _, _, _ in
                    guard let refcon else { return }
                    Unmanaged<DarwinHostConditionCore>.fromOpaque(refcon).takeUnretainedValue()
                        .recompute()
                }, context, &clamshellNotifier)
            if let source = IONotificationPortGetRunLoopSource(clamshellPort) {
                CFRunLoopAddSource(loop, source.takeUnretainedValue(), .defaultMode)
            }
        }

        lock.withLock { runLoop = loop }
        ready.signal()
        CFRunLoopRun()

        // Teardown, on the thread that installed everything.
        if let powerSource { CFRunLoopRemoveSource(loop, powerSource, .defaultMode) }
        if clamshellNotifier != 0 { IOObjectRelease(clamshellNotifier) }
        if rootDomain != 0 { IOObjectRelease(rootDomain) }
        if let clamshellPort { IONotificationPortDestroy(clamshellPort) }
        if rootPort != 0 {
            IODeregisterForSystemPower(&systemPowerNotifier)
            acknowledger.set(0)
            IOServiceClose(rootPort)
        }
        if let systemPowerPort { IONotificationPortDestroy(systemPowerPort) }
    }

    func systemPower(message: UInt32, notificationID: Int) {
        sleepHandler.handle(message: message, notificationID: notificationID)
        recompute()
    }
}
#endif
