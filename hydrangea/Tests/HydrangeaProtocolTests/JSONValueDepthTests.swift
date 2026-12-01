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

    @Test func ordinaryContentIsReturnedAsItIsAfterMeasuringOnly() {
        let ordinary: [JSONValue] = [
            .null, true, 3, 0.25, "text", [], [:],
            ["command": "ls -la", "timeout": 120, "flags": ["-a", "-l"]],
            [["a": [1, 2, ["b": [nil, false]]]], "tail"],
            Self.nested(Self.limit, .mixed),
        ]
        for value in ordinary {
            let (bounded, replaced) = value.boundingNestingDepthCountingReplacements()
            #expect(replaced == 0, "\(value)")
            #expect(bounded == value)
            #expect(value.boundingNestingDepth() == value)
            #expect(!value.nestingDepthExceeds(Self.limit))
            // Not copied: an array comes back on its own storage.
            if case .array(let before) = value, !before.isEmpty, case .array(let after) = bounded {
                #expect(Self.storage(before) == Self.storage(after))
            }
        }
    }

    @Test func depthIsCountedTheWayTheParserCountsIt() {
        #expect(Self.depthIs("leaf", 0))
        #expect(Self.depthIs([], 1))
        #expect(Self.depthIs([1, "two"], 1))
        #expect(Self.depthIs(["k": [1]], 2))
        #expect(Self.depthIs([1, [2, [3]], ["k": "v"]], 3))
        // Measured exactly up to the wire's own limit (the most `nestingDepthExceeds` is asked about).
        let wire = CBORValue.maximumNestingDepth
        for shape in Shape.allCases { #expect(Self.depthIs(Self.nested(wire, shape), wire), "\(shape)") }
        // The limit is clamped to what means anything on the wire.
        #expect(Self.nested(70, .arrays).nestingDepthExceeds(.max))
        #expect(([1] as JSONValue).nestingDepthExceeds(-3))
    }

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

    @Test func aReplacedSubtreeIsValidJSONOfThatSubtree() throws {
        let leaf: JSONValue = [
            "quote\"backslash\\": "line\nbreak\ttab\u{1}é😀/slash",
            "numbers": [7, -2, 0.5, 1e20, 123_456_789_012],
            "flags": [true, false, nil],
            "empty": [[], [:]],
        ]
        for shape in Shape.allCases {
            let value = Self.nested(Self.limit + 4, shape, leaf: leaf)
            let bounded = value.boundingNestingDepth()
            guard case .string(let text)? = Self.descend(bounded, levels: Self.limit) else {
                Issue.record("\(shape): no text at level \(Self.limit + 1)"); continue
            }
            #expect(!text.hasSuffix(JSONValue.truncationMarker))
            #expect(try JSONValue(parsing: text) == Self.descend(value, levels: Self.limit), "\(shape)")
        }
    }

    @Test func compactTextIsTheCanonicalFormWithoutWhitespace() {
        let value: JSONValue = [
            "neg": -2, "n": 3, "f": 0.5, "big": 1e20, "inf": .number(.infinity), "s": "a\"b\\c\n\u{1}/é",
            "list": [nil, true, [:], []],
        ]
        let (text, truncated) = JSONValue.compactJSONText(of: value, limit: 1024)
        #expect(!truncated)
        #expect(text == #"{"big":1e+20,"f":0.5,"inf":null,"list":[null,true,{},[]],"n":3,"neg":-2,"s":"a\"b\\c\n\u0001/é"}"#)
    }

    @Test func textPastItsLimitIsCutOnACharacterBoundaryAndMarked() {
        // `"` then two-byte characters: byte 10 is the second half of the fifth `é`, so four are kept.
        let (text, truncated) = JSONValue.compactJSONText(of: .string(String(repeating: "é", count: 100)), limit: 10)
        #expect(truncated)
        #expect(text == "\"" + String(repeating: "é", count: 4) + JSONValue.truncationMarker)

        let (deepText, deepTruncated) = JSONValue.compactJSONText(of: Self.nested(300, .objects), limit: 100)
        #expect(deepTruncated)
        #expect(deepText == String(Self.opening(from: 1, count: 20, .objects).prefix(100)) + JSONValue.truncationMarker)
    }

    @Test func shallowNeighboursOfADeepBranchAreKeptAndShared() {
        let neighbour: [JSONValue] = [1, 2, ["x": "y"]]
        let value: JSONValue = [
            "stdout": .array(neighbour),
            "tree": Self.nested(Self.limit + 3, .objects),
            "exitCode": 0,
        ]
        let (bounded, replaced) = value.boundingNestingDepthCountingReplacements()
        #expect(replaced == 1)
        #expect(bounded["exitCode"] == 0)
        guard case .array(let kept)? = bounded["stdout"] else { Issue.record("stdout lost"); return }
        #expect(Self.storage(kept) == Self.storage(neighbour))
        // "tree" sits at level 2, so it keeps `limit - 1` of its levels.
        guard let tree = bounded["tree"] else { Issue.record("tree lost"); return }
        #expect(Self.descend(tree, levels: Self.limit - 1) == .string(Self.opening(from: 1, count: 4, .objects) + "\"leaf\"}}}}"))
    }

    @Test func manyDeepBranchesShareOneTextBudget() {
        let wide = JSONValue.string(String(repeating: "x", count: 20_000))
        let branches = (0..<6).map { _ in Self.nested(Self.limit, .arrays, leaf: [wide]) }
        let (bounded, replaced) = JSONValue.array(branches).boundingNestingDepthCountingReplacements()
        #expect(replaced == 6)
        guard case .array(let out) = bounded else { Issue.record("not an array"); return }
        let texts = out.compactMap { Self.descend($0, levels: Self.limit - 1)?.stringValue }
        #expect(texts.count == 6)
        let perSubtree = JSONValue.replacedSubtreeTextLimit
        let funded = JSONValue.replacedTextBudget / perSubtree
        for (index, text) in texts.enumerated() {
            if index < funded {
                #expect(text.utf8.count == perSubtree + JSONValue.truncationMarker.utf8.count, "branch \(index)")
                #expect(text.hasPrefix("[[\"xxxx"), "branch \(index)")
                #expect(text.hasSuffix(JSONValue.truncationMarker), "branch \(index)")
            } else {
                #expect(text == JSONValue.truncationMarker, "branch \(index)")
            }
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

    static func deepestMeshMessage(_ updatedInput: JSONValue) -> HostMsg {
        let session = SessionID(rawValue: "session")
        let at = Date(timeIntervalSinceReferenceDate: 0)
        let event = AgentEvent(
            sessionID: session, seq: 1, at: at, backend: .claudeCode, nativeType: nil,
            kind: .approvalResolved(ApprovalResolved(
                id: ApprovalID(rawValue: "approval"), decision: .allow(updatedInput: updatedInput),
                decidedBy: "phone", decidedAt: at)))
        return .transcriptChunk(TranscriptChunk(
            requestID: "request", sessionID: session, batchIndex: 0, events: [event]))
    }

    /// The deepest mesh message that carries free-form content puts its top level at level 7, so depth 58 is the
    /// most that encodes there. If this moves, `JSONValue.displayNestingLimit`'s margin has to be measured again.
    @Test func theDeepestMeshCarrierHasTheMeasuredRoom() throws {
        #expect(throws: Never.self) { try CBOREncoder().encode(Self.deepestMeshMessage(Self.nested(58, .objects))) }
        #expect(throws: EncodingError.self) {
            try CBOREncoder().encode(Self.deepestMeshMessage(Self.nested(59, .objects)))
        }
        #expect(Self.limit <= 58 - 9)

        // Bounded, 200 levels go out and come back with the deep part as text.
        let bounded = Self.nested(200, .objects).boundingNestingDepth()
        let message = Self.deepestMeshMessage(bounded)
        let decoded = try CBORDecoder().decode(HostMsg.self, from: CBOREncoder().encode(message))
        #expect(decoded == message)
    }
}
