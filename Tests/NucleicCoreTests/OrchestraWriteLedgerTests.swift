import Foundation
import Testing

@testable import NucleicCore

/// LOCKING §11.8 — the write-scope ledger's rules, with no store, lock manager, or session in the
/// way: who may claim what, when two claims may coexist, and how ownership moves.
@Suite("Orchestra write-scope ledger")
struct OrchestraWriteLedgerTests {
    private let supervisor = SessionID(rawValue: "sup")
    private let a = SessionID(rawValue: "worker-a")
    private let b = SessionID(rawValue: "worker-b")
    private let c = SessionID(rawValue: "worker-c")

    private func ledger(
        _ rows: (SessionID, String, [OrchestraFileScope])...
    ) -> OrchestraWriteLedger {
        var ledger = OrchestraWriteLedger()
        for (worker, task, scope) in rows {
            ledger.claim(worker: worker, supervisor: supervisor, task: task, scope: scope)
        }
        return ledger
    }

    // MARK: Exclusivity

    @Test func anOverlappingClaimIsRefusedAndNamesTheOwner() {
        let table = ledger((a, "parser", [OrchestraFileScope(path: "Sources/Parser.swift")]))
        let clashes = table.conflicts(
            supervisor: supervisor,
            proposing: [OrchestraFileScope(path: "./Sources/Parser.swift", region: "the lexer")])
        #expect(clashes.count == 1)
        #expect(clashes.first?.ownerWorkerID == a)
        #expect(clashes.first?.ownerTask == "parser")

        let message = OrchestraWriteLedger.message(for: clashes)
        #expect(message.contains("worker-a"))
        #expect(message.contains("“parser”"))
        #expect(message.contains("nucleic_scope_ledger"))  // the ways forward are named
    }

    @Test func disjointPathsDoNotConflict() {
        let table = ledger((a, "parser", [OrchestraFileScope(path: "Sources/Parser.swift")]))
        #expect(
            table.conflicts(
                supervisor: supervisor,
                proposing: [OrchestraFileScope(path: "Sources/Lexer.swift")]
            ).isEmpty)
    }

    /// A directory claim covers the files beneath it, in both directions — and, as everywhere in the
    /// lock system, `src` never matches `src2`.
    @Test func directoryClaimsOverlapFilesBeneathThemComponentwise() {
        let table = ledger((a, "area", [OrchestraFileScope(path: "Sources/Core")]))
        #expect(
            !table.conflicts(
                supervisor: supervisor,
                proposing: [OrchestraFileScope(path: "Sources/Core/Store.swift")]
            ).isEmpty)
        #expect(
            table.conflicts(
                supervisor: supervisor,
                proposing: [OrchestraFileScope(path: "Sources/Core2/Store.swift")]
            ).isEmpty)

        let file = ledger((a, "one file", [OrchestraFileScope(path: "Sources/Core/Store.swift")]))
        #expect(
            !file.conflicts(
                supervisor: supervisor, proposing: [OrchestraFileScope(path: "Sources/Core")]
            ).isEmpty)
    }

    @Test func aWorkerNeverConflictsWithItself() {
        let table = ledger((a, "parser", [OrchestraFileScope(path: "a.swift")]))
        #expect(
            table.conflicts(
                supervisor: supervisor, proposing: [OrchestraFileScope(path: "a.swift")],
                excluding: [a]
            ).isEmpty)
    }

    /// Two supervisors' fan-outs contend through the ordinary lock system, not through this table.
    @Test func otherSupervisorsClaimsDoNotCount() {
        var table = ledger((a, "parser", [OrchestraFileScope(path: "a.swift")]))
        table.claim(
            worker: b, supervisor: SessionID(rawValue: "other-sup"), task: "theirs",
            scope: [OrchestraFileScope(path: "b.swift")])
        #expect(
            table.conflicts(
                supervisor: SessionID(rawValue: "other-sup"),
                proposing: [OrchestraFileScope(path: "a.swift")]
            ).isEmpty)
    }

    // MARK: Explicit sharing

    @Test func sharingNeedsBothSidesToOptInAndNameARegion() {
        let table = ledger(
            (a, "header", [OrchestraFileScope(path: "f.swift", region: "the header", shared: true)]))

        // Both opt in, both name a region: coexist.
        #expect(
            table.conflicts(
                supervisor: supervisor,
                proposing: [OrchestraFileScope(path: "f.swift", region: "the footer", shared: true)]
            ).isEmpty)
        // The newcomer didn't opt in: refused, even though the owner did.
        #expect(
            !table.conflicts(
                supervisor: supervisor,
                proposing: [OrchestraFileScope(path: "f.swift", region: "the footer")]
            ).isEmpty)
        // The owner never opted in: a newcomer's opt-in alone changes nothing.
        let exclusive = ledger((a, "all", [OrchestraFileScope(path: "f.swift", region: "x")]))
        #expect(
            !exclusive.conflicts(
                supervisor: supervisor,
                proposing: [OrchestraFileScope(path: "f.swift", region: "y", shared: true)]
            ).isEmpty)
    }

    @Test func sharedWithoutARegionIsAShapeProblem() {
        let bad = [OrchestraFileScope(path: "f.swift", shared: true)]
        #expect(OrchestraWriteLedger.shapeProblem(in: bad)?.contains("f.swift") == true)
        #expect(
            OrchestraWriteLedger.shapeProblem(
                in: [OrchestraFileScope(path: "f.swift", region: "top", shared: true)]) == nil)
        #expect(OrchestraWriteLedger.shapeProblem(in: [OrchestraFileScope(path: "f.swift")]) == nil)
        // A whole-file claim can never be shared, whatever the other side says.
        #expect(
            !OrchestraWriteLedger.canShare(
                OrchestraFileScope(path: "f.swift", shared: true),
                OrchestraFileScope(path: "f.swift", region: "top", shared: true)))
    }

    // MARK: Read-only

    @Test func aRowWithNothingClaimedIsReadOnly() {
        let table = ledger((a, "explore", []))
        #expect(table.entry(for: a)?.isReadOnly == true)
        // A read-only worker holds nothing, so it blocks nobody.
        #expect(
            table.conflicts(
                supervisor: supervisor, proposing: [OrchestraFileScope(path: "anything.swift")]
            ).isEmpty)
    }

    // MARK: Release

    @Test func releaseFreesExactlyTheNamedClaims() throws {
        var table = ledger(
            (a, "two files",
             [OrchestraFileScope(path: "a.swift"), OrchestraFileScope(path: "b.swift")]))
        let released = try table.release(worker: a, paths: ["./a.swift"]).get()
        #expect(released.map(\.path) == ["a.swift"])
        #expect(table.entry(for: a)?.scope.map(\.path) == ["b.swift"])
        // The freed path is now assignable to someone else.
        #expect(
            table.conflicts(
                supervisor: supervisor, proposing: [OrchestraFileScope(path: "a.swift")],
                excluding: [b]
            ).isEmpty)
    }

    @Test func releaseRefusesAPathTheWorkerDoesNotHold() {
        var table = ledger((a, "mine", [OrchestraFileScope(path: "a.swift")]))
        guard case .failure(let failure) = table.release(worker: a, paths: ["zzz.swift"]) else {
            Issue.record("expected a refusal")
            return
        }
        #expect(failure.message.contains("zzz.swift"))
        #expect(table.entry(for: a)?.scope.count == 1)  // nothing changed
    }

    /// A claim moves or frees whole: naming one file of a directory claim must not silently free the
    /// whole directory (or invent a partial claim).
    @Test func releaseRefusesToCarveAPieceOutOfABroaderClaim() {
        var table = ledger((a, "area", [OrchestraFileScope(path: "Sources/Core")]))
        guard case .failure(let failure) = table.release(
            worker: a, paths: ["Sources/Core/Store.swift"])
        else {
            Issue.record("expected a refusal")
            return
        }
        #expect(failure.message.contains("broader"))
        #expect(table.entry(for: a)?.scope.map(\.path) == ["Sources/Core"])
    }

    @Test func releasingADirectoryFreesTheClaimsBeneathIt() throws {
        var table = ledger(
            (a, "files",
             [
                 OrchestraFileScope(path: "Sources/Core/A.swift"),
                 OrchestraFileScope(path: "Sources/Core/B.swift"),
                 OrchestraFileScope(path: "Tests/T.swift"),
             ]))
        let released = try table.release(worker: a, paths: ["Sources/Core"]).get()
        #expect(released.count == 2)
        #expect(table.entry(for: a)?.scope.map(\.path) == ["Tests/T.swift"])
    }

    // MARK: Transfer

    @Test func transferMovesAClaimAndTheOldOwnerLosesIt() throws {
        var table = ledger(
            (a, "giver", [OrchestraFileScope(path: "a.swift", region: "top")]),
            (b, "taker", [OrchestraFileScope(path: "b.swift")]))
        let moved = try table.transfer(paths: ["a.swift"], from: a, to: b).get()
        #expect(moved.map(\.path) == ["a.swift"])
        #expect(table.entry(for: a)?.scope.isEmpty == true)
        #expect(table.entry(for: b)?.scope.map(\.path) == ["b.swift", "a.swift"])
        // The region travelled with it.
        #expect(table.entry(for: b)?.scope.last?.region == "top")
    }

    /// The receiver is checked against everyone EXCEPT the giver (whose claim is leaving), so a
    /// consistent table never blocks a transfer — the giver's claim was already compatible with
    /// every third worker. The check is defensive: handed an INCONSISTENT table (here, `giver`'s
    /// exclusive directory beside `third`'s claim inside it, which `conflicts` would never have
    /// allowed), the transfer must refuse rather than propagate the overlap, and change nothing.
    @Test func transferRefusesAndStaysAtomicOnAnInconsistentTable() {
        var table = ledger(
            (a, "giver", [OrchestraFileScope(path: "Sources/Core")]),
            (b, "taker", []),
            (c, "third", [OrchestraFileScope(path: "Sources/Core/X.swift", region: "x", shared: true)]))
        guard case .failure(let failure) = table.transfer(
            paths: ["Sources/Core"], from: a, to: b)
        else {
            Issue.record("expected the overlap with the third worker to block the transfer")
            return
        }
        #expect(failure.message.contains("worker-c"))
        // Atomic: nothing moved.
        #expect(table.entry(for: a)?.scope.map(\.path) == ["Sources/Core"])
        #expect(table.entry(for: b)?.scope.isEmpty == true)
    }

    @Test func transferNeedsTwoDistinctWorkersOfOneSupervisor() {
        var table = ledger((a, "giver", [OrchestraFileScope(path: "a.swift")]))
        table.claim(
            worker: b, supervisor: SessionID(rawValue: "other-sup"), task: "x",
            scope: [])
        if case .success = table.transfer(paths: ["a.swift"], from: a, to: b) {
            Issue.record("a transfer across supervisors must be refused")
        }
        if case .success = table.transfer(paths: ["a.swift"], from: a, to: a) {
            Issue.record("a transfer to oneself must be refused")
        }
        if case .success = table.transfer(paths: ["a.swift"], from: a, to: c) {
            Issue.record("a transfer to a worker with no row must be refused")
        }
        #expect(table.entry(for: a)?.scope.map(\.path) == ["a.swift"])
    }

    // MARK: Table maintenance

    @Test func entriesListInDispatchOrderAndRekeyKeepsThePlace() {
        var table = ledger(
            (a, "first", [OrchestraFileScope(path: "1")]),
            (SessionID(rawValue: "placeholder"), "second", [OrchestraFileScope(path: "2")]),
            (c, "third", [OrchestraFileScope(path: "3")]))
        table.rekey(from: SessionID(rawValue: "placeholder"), to: b)
        #expect(table.entries(of: supervisor).map(\.workerID) == [a, b, c])
        #expect(table.entry(for: SessionID(rawValue: "placeholder")) == nil)
        #expect(table.entry(for: b)?.task == "second")
    }

    @Test func removeAndRemoveAllDropRows() {
        var table = ledger(
            (a, "first", [OrchestraFileScope(path: "1")]),
            (b, "second", [OrchestraFileScope(path: "2")]))
        table.remove(worker: a)
        #expect(table.entries(of: supervisor).map(\.workerID) == [b])
        table.removeAll(supervisor: supervisor)
        #expect(table.entries(of: supervisor).isEmpty)
    }

    @Test func ownersOfListsEveryOverlappingClaim() {
        let table = ledger(
            (a, "dir", [OrchestraFileScope(path: "Sources")]),
            (b, "file", [OrchestraFileScope(path: "Sources/X.swift", region: "x", shared: true)]))
        let result = table.owners(of: ["Sources/X.swift", "Docs/y.md"], supervisor: supervisor)
        #expect(result[0].owners.map { $0.entry.workerID } == [a, b])
        #expect(result[1].owners.isEmpty)
    }

    // MARK: Wire shape

    @Test func scopeWireJSONCarriesTheSharedFlagOnlyWhenSet() {
        #expect(OrchestraFileScope(path: "a").wireJSON()["shared"] == nil)
        #expect(
            OrchestraFileScope(path: "a", region: "r", shared: true).wireJSON()["shared"]
                == .bool(true))
    }

    @Test func toolArgumentsParseSharedAndReadOnly() {
        let scopes = MCPApprovalServer.parseFileScopes(
            .array([
                .string("plain.swift"),
                .object([
                    "path": .string("f.swift"), "region": .string("top"), "shared": .bool(true),
                ]),
            ]))
        #expect(scopes.count == 2)
        #expect(scopes[0].shared == false)
        #expect(scopes[1].shared && scopes[1].region == "top")

        let plan = MCPApprovalServer.parsePlanCall(
            .object([
                "plan": .string("p"),
                "batches": .array([
                    .object([
                        "name": .string("explore"),
                        "tasks": .array([
                            .object([
                                "task": .string("look"), "prompt": .string("read it"),
                                "read_only": .bool(true),
                            ]),
                            .object(["task": .string("write"), "prompt": .string("edit it")]),
                        ]),
                    ])
                ]),
            ]))
        #expect(plan.batches.first?.tasks.map(\.readOnly) == [true, false])
    }

    @Test func resultWireJSONAlwaysSaysOk() {
        let ok = OrchestraLedgerResult.ok(.object(["workers": .array([])])).wireJSON()
        #expect(ok.contains("\"ok\":true"))
        let denied = OrchestraLedgerResult.denied(message: "no").wireJSON()
        #expect(denied.contains("\"ok\":false") && denied.contains("\"message\":\"no\""))
    }
}
