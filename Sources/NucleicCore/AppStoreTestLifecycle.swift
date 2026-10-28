import Foundation

/// **Test-only.** Collects every ``AppStore`` built inside a scope and stops them all when the
/// scope ends, so a test can't leak its controllers' transcript descriptors, observer tasks or
/// cached knowledge stores into the long-lived test process (see `DarwinTestEMFILECascade`).
///
/// The scope is task-local, like `ContainerServiceSettings.withDefaults`: it flows into child
/// tasks and `Task {}`s created inside it and is invisible to concurrently running tests.
/// `Task.detached` does not inherit it, so a store built there is not registered. Production never
/// binds a scope, so ``current`` is nil and `AppStore.init` registers with nothing.
///
/// `AppStore` has no `deinit` and its own tasks keep it alive, so teardown has to be driven from
/// here rather than by the store going away.
final class AppStoreTestScope: @unchecked Sendable {
    @TaskLocal static var current: AppStoreTestScope?

    /// How long ``drain(timeout:)`` waits for one store before abandoning it.
    static let defaultDrainTimeout: Duration = .seconds(30)

    private let lock = NSLock()
    private var stores: [AppStore] = []

    /// Called from `AppStore.init`. Strong references: the scope is short-lived, and holding the
    /// store is what lets ``drain(timeout:)`` stop it even after the test dropped its own handle.
    func register(_ store: AppStore) {
        lock.lock()
        stores.append(store)
        lock.unlock()
    }

    /// Stores registered and not yet drained.
    var registeredCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return stores.count
    }

    /// Stops every registered store, in registration order. `stopForTesting()` is idempotent, so
    /// stores a fixture already stopped cost nothing. Each stop is bounded by `timeout`: a
    /// controller whose backend never finishes shutting down is logged and abandoned rather than
    /// wedging the rest of the suite.
    @MainActor
    func drain(timeout: Duration = AppStoreTestScope.defaultDrainTimeout) async {
        let pending = lock.withLock {
            let taken = stores
            stores.removeAll()
            return taken
        }
        for store in pending {
            let finished = await Self.stop(store, within: timeout)
            if !finished {
                let projects = store.projects.map(\.id.rawValue)
                FileHandle.standardError.write(Data(
                    "AppStoreTestScope: stopForTesting did not finish within \(timeout) for store with projects \(projects); abandoning it\n"
                        .utf8))
            }
        }
    }

    /// Binds a fresh scope around `operation`, then drains it — on the error path too — before
    /// returning or rethrowing.
    nonisolated(nonsending) static func withScope<R>(
        drainTimeout: Duration = AppStoreTestScope.defaultDrainTimeout,
        operation: nonisolated(nonsending) () async throws -> R
    ) async rethrows -> R {
        let scope = AppStoreTestScope()
        let result: R
        do {
            result = try await $current.withValue(scope, operation: operation)
        } catch {
            await scope.drain(timeout: drainTimeout)
            throw error
        }
        await scope.drain(timeout: drainTimeout)
        return result
    }

    /// Runs `store.stopForTesting()` and returns whether it finished before `timeout`. The stop
    /// runs in an unstructured task so that, on timeout, a hung shutdown is left behind instead
    /// of blocking the caller (a task group would wait for it).
    @MainActor
    private static func stop(_ store: AppStore, within timeout: Duration) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = OnceResume(continuation)
            Task { @MainActor in
                await store.stopForTesting()
                once.resume(true)
            }
            once.timer = Task {
                try? await Task.sleep(for: timeout)
                once.resume(false)
            }
        }
    }
}

/// Resumes a continuation exactly once, from whichever of two racing tasks gets there first, and
/// cancels the timeout task when the stop wins.
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var pendingTimer: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }

    /// Write-only: the timeout task, handed over after it is started. If the race already
    /// resolved, it is cancelled at once.
    var timer: Task<Void, Never>? {
        get { nil }
        set {
            lock.lock()
            let alreadyResolved = continuation == nil
            if !alreadyResolved { pendingTimer = newValue }
            lock.unlock()
            if alreadyResolved { newValue?.cancel() }
        }
    }

    func resume(_ value: Bool) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        let timer = pendingTimer
        pendingTimer = nil
        lock.unlock()
        timer?.cancel()
        continuation.resume(returning: value)
    }
}
