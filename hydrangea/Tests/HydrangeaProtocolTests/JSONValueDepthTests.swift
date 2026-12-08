import Foundation
import Testing

@testable import HydrangeaProtocol

/// `JSONValue.boundingNestingDepth(to:)`: content shown to the user that nests past the wire's limit
/// is sent with its too-deep subtrees as JSON text, instead of making its whole message unencodable.
@Suite struct JSONValueDepthTests {
    enum Shape: CaseIterable { case arrays, objects, mixed }

    static let limit = JSONValue.displayNestingLimit

    /// Whether level `level` (the outermost being 1) of a `shape` chain is an array.
    static func isArray(_ level: Int, _ shape: Shape) -> Bool {
        switch shape {
        case .arrays: true
        case .objects: false
        case .mixed: level % 2 == 1
        }
    }

    /// `levels` arrays/objects, each holding the next (objects under the key "k"), around `leaf`:
    /// depth `levels` when `leaf` is a scalar. Built iteratively.
    static func nested(_ levels: Int, _ shape: Shape, leaf: JSONValue = "leaf") -> JSONValue {
        var value = leaf
        for level in stride(from: levels, through: 1, by: -1) {
            value = isArray(level, shape) ? .array([value]) : .object(["k": value])
        }
        return value
    }

    /// The compact text that opens levels `from..<from + count` of a `shape` chain.
    static func opening(from: Int, count: Int, _ shape: Shape) -> String {
        (from..<from + count).map { isArray($0, shape) ? "[" : "{\"k\":" }.joined()
    }

    /// The member `levels` levels below `value` along a chain built by `nested`. Iterative.
    static func descend(_ value: JSONValue, levels: Int) -> JSONValue? {
        var current = value
        for _ in 0..<levels {
            switch current {
            case .array(let items): guard let first = items.first else { return nil }; current = first
            case .object(let members): guard let member = members["k"] else { return nil }; current = member
            default: return nil
            }
        }
        return current
    }

    static func depthIs(_ value: JSONValue, _ depth: Int) -> Bool {
        !value.nestingDepthExceeds(depth) && (depth == 0 || value.nestingDepthExceeds(depth - 1))
    }

    static func storage(_ array: [JSONValue]) -> UnsafeRawPointer? {
        array.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
    }

    // MARK: Ordinary content

    // MARK: At, past and far past the limit

    @Test func atTheLimitNothingChangesAndOneDeeperOnlyTheDeepestLevelBecomesText() throws {
        for shape in Shape.allCases {
            let atLimit = Self.nested(Self.limit, shape)
            #expect(atLimit.boundingNestingDepthCountingReplacements().replacedSubtrees == 0, "\(shape)")

            let pastLimit = Self.nested(Self.limit + 1, shape)
            let (bounded, replaced) = pastLimit.boundingNestingDepthCountingReplacements()
            #expect(replaced == 1, "\(shape)")
            #expect(Self.depthIs(bounded, Self.limit), "\(shape)")
            // Every level up to the limit is kept as it was; the one past it is its own JSON text.
            let deepest = Self.isArray(Self.limit + 1, shape) ? "[\"leaf\"]" : "{\"k\":\"leaf\"}"
            #expect(Self.descend(bounded, levels: Self.limit) == .string(deepest), "\(shape)")
            #expect(bounded == Self.nested(Self.limit, shape, leaf: .string(deepest)), "\(shape)")
        }
    }

    // MARK: Far past the limit, on a small stack

    final class Holder<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value?
        init(_ value: Value? = nil) { stored = value }
        var value: Value? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// Runs `body` on a fresh thread with `stackKiB` of stack and waits for it.
    static func onThread(stackKiB: Int, _ body: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            body()
            done.signal()
        }
        thread.stackSize = stackKiB * 1024
        thread.start()
        done.wait()
    }

    /// 10,000 levels, bounded on a 512 KiB thread (a Darwin secondary or cooperative-pool thread): the helper must
    /// return, not overflow. The value is built and released on a 64 MiB thread, because releasing it recurses once
    /// per level wherever its last reference goes; the small thread reads it through a holder that outlives it, so
    /// it never drops the last reference.
    @Test func aValueTenThousandLevelsDeepIsBoundedOnA512KiBStack() {
        for shape in Shape.allCases {
            let outcome = Holder<(exceeds: Bool, bounded: JSONValue, replaced: Int)>()
            Self.onThread(stackKiB: 64 * 1024) {
                let deep = Holder(Self.nested(10_000, shape))
                Self.onThread(stackKiB: 512) {
                    guard let value = deep.value else { return }
                    let exceeds = value.nestingDepthExceeds(Self.limit)
                    let (bounded, replaced) = value.boundingNestingDepthCountingReplacements()
                    outcome.value = (exceeds, bounded, replaced)
                }
                deep.value = nil
            }
            guard let result = outcome.value else { Issue.record("\(shape): no outcome"); continue }
            let (exceeds, bounded, replaced) = (result.exceeds, result.bounded, result.replaced)
            #expect(exceeds, "\(shape)")
            #expect(replaced == 1, "\(shape)")
            #expect(Self.depthIs(bounded, Self.limit), "\(shape)")
            guard case .string(let text)? = Self.descend(bounded, levels: Self.limit) else {
                Issue.record("\(shape): no text at level \(Self.limit + 1)"); continue
            }
            #expect(text.hasSuffix(JSONValue.truncationMarker), "\(shape)")
            #expect(text.utf8.count <= JSONValue.replacedSubtreeTextLimit + JSONValue.truncationMarker.utf8.count)
            #expect(text.hasPrefix(Self.opening(from: Self.limit + 1, count: 200, shape)), "\(shape)")
        }
    }

    // MARK: The envelopes the limit was chosen for

}
