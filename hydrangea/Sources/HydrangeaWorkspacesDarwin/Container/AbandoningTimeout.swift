#if os(macOS)
import Foundation
import HydrangeaRuntime

func withTimeout<T: Sendable>(
    _ seconds: TimeInterval, _ operation: @escaping @Sendable () async -> T?
) async -> T? {
    await HydrangeaRuntime.withTimeout(seconds, operation)
}
#endif
