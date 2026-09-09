import Testing

/// `#expect(optional == literal)` on an `Optional<UInt64>` crashes SILGen on the pinned swift-6.4
/// (2026-07-14) snapshot while emitting the macro's comparison thunk ("TYPE MISMATCH IN ARGUMENT
/// 0 OF APPLY"). Comparing outside the macro and asserting the Boolean is the shape that compiles;
/// these keep call sites readable until the toolchain moves, at which point they can go.
func expectEqual<T: Equatable>(
    _ actual: T?, _ expected: T?, _ comment: Comment? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let equal = actual == expected
    #expect(equal, comment ?? "expected \(String(describing: expected)), got \(String(describing: actual))",
        sourceLocation: sourceLocation)
}

func expectNotEqual<T: Equatable>(
    _ actual: T?, _ unexpected: T?, _ comment: Comment? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let different = actual != unexpected
    #expect(different, comment ?? "did not expect \(String(describing: unexpected))",
        sourceLocation: sourceLocation)
}
