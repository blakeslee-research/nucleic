import Foundation
import HydrangeaConvergence
import HydrangeaProtocol
import HydrangeaWorkspaces

@testable import HydrangeaNode

/// The lease drills (hydrangea/docs/HYDRANGEA_LEASES_C5_PLAN.md §8.15; docs/AGENT_EVACUATION.md
/// R19.4): scenarios of the shared drill format that play on the lease fake mesh, one owner
/// (the borrower), one grantor, the real lane services on both, on the node's virtual clock.
///
/// The scenario model has no lease vocabulary, so the file speaks the model's own words:
/// - **roles**: `owner` and `grantor` are the two hosts, `subject` is the one the faults hit, and
///   the other is listed under `refuges` (the counterpart). Faults name them by these roles.
/// - **workload** (one session, `build`, the leased command): `midTurn` is a 40 s command;
///   `large` a 10 s one that writes `out/result.txt` into the guest's checkout at 8 s; `dirty` a
///   10 s one that also races an owner edit and a guest rewrite of `shared.txt` (6 s, 7 s).
/// - **faults**: `crash` stops a host without goodbye (a grantor's relay entry lingers 30 s, then
///   the presence probe finds its room empty); `processCrash` + `relaunch` on the owner restarts
///   it; `partition` + `heal` cut and restore the lane wire between the two while the lease
///   channel (the relay path) stays up.
/// - **expectations**: the capability `workspaceLeases` marks the runner's own. A liveness
///   expectation carries a lease outcome in the `outcome` (and `reason`) field of an expectation
///   kind that also holds the ownership invariant the lease must not break
///   (`exactlyOneOwner`); `withinSeconds` bounds when the event must have happened, and an
///   `outcome` of `no:<kind>` demands that it never did. Safety expectations are the model's own:
///   `exactlyOneOwner` (a lease never moves ownership) and `intactOnReturn` for the owner (no
///   owner edit overwritten, no half-applied write).
///
/// Events: `lost` (reason is the loss), `execFailed`, `exitDelivered`, `writeBackPending`,
/// `parked` (detail lists the paths), `writeBackLanded`, `orphaned` and `reaped` (the grantor's
/// view), `regranted` (a relaunched owner's new lease), `held` and `exitNeverDelivered` (the end).
enum HydrangeaLeaseDrillRunner {
    static let capability = HydrangeaDrillCapability(rawValue: "workspaceLeases")
    typealias Scenario = HydrangeaDrillScenario
    typealias F = LeaseNodeFixtures

    private static let ownerRole = "owner"
    private static let grantorRole = "grantor"

    struct UnsupportedStep: Error, CustomStringConvertible {
        let description: String
    }

    static func run(_ scenario: Scenario) async throws -> HydrangeaDrillReport {
        let drill = Drill(scenario: scenario)
        defer { Task { await drill.tearDown() } }
        return try await drill.play()
    }

    private final class Drill: @unchecked Sendable {
        let scenario: Scenario
        let drillID = HydrangeaDrillID(rawValue: "drill-lease-" + UUID().uuidString.prefix(8).lowercased())
        var events: [HydrangeaDrillReport.Event] = []
        var mesh: LeaseLaneMesh!
        var lease: MeshWorkspaceLease!
        var handle: (any ProcessHandle)?
        let exit = LeaseBox<Int32?>(nil)
        let losses = LeaseBox<[String]>([])
        let probes = LeaseBox<[(Date, String)]>([])
        var probesReported = 0
        let crashedAt = LeaseBox<Date?>(nil)
        let clockRef = LeaseBox<HydrangeaDrillVirtualClock?>(nil)
        var started: Date!
        var seen: Set<String> = []
        var ownerCrashed = false
        var grantorCrashed = false
        var secondBorrower: HydrangeaLeaseBorrower?
        var secondClientBox: LeaseClientBox?
        var secondLease: MeshWorkspaceLease?
        var lossTask: Task<Void, Never>?
        var commandSeconds = 10.0
        var racesSharedFile = false
        var ownerGeneration: UInt64 = 1

        init(scenario: Scenario) { self.scenario = scenario }

        // MARK: Running

        func play() async throws -> HydrangeaDrillReport {
            let session = scenario.workload.first
            switch session?.kind {
            case .midTurn: commandSeconds = 40
            case .dirty: racesSharedFile = true
            default: break
            }
            let probe: HydrangeaLeaseBorrower.Probe = { [crashedAt, clockRef, probes] _ in
                // A crashed host's room lingers at the relay until its ping timeout (30 s).
                guard let clock = clockRef.value else { return .hostPresent }
                let absent = crashedAt.value.map { clock.now().timeIntervalSince($0) >= 30 } ?? false
                probes.set(probes.value + [(clock.now(), absent ? "hostAbsent" : "hostPresent")])
                return absent ? .hostAbsent : .hostPresent
            }
            mesh = try await LeaseLaneMesh.make(borrowerProbe: probe)
            clockRef.set(mesh.clock)
            try mesh.ownerWrite("shared.txt", "base\n")
            let events = mesh.borrower.events()
            lossTask = Task { [losses] in
                for await event in events {
                    if case .lost(_, let loss) = event { losses.set(losses.value + [Self.describe(loss)]) }
                }
            }
            lease = try await mesh.borrower.offer(mesh.offer(), to: F.grantorID)
            let built = mesh!
            let leaseID = lease.id
            let ready = await built.drive(until: {
                guard await built.ownerLanes.replica(.lease(leaseID: leaseID))?.cursor != nil
                else { return false }
                return await built.guestRead("shared.txt") == "base\n"
            })
            guard ready else { throw UnsupportedStep(description: "the lease never became ready") }
            for _ in 0..<3 { await mesh.advance(0.5) }

            started = mesh.clock.nodeClock.now()
            handle = try await mesh.borrower.exec(F.exec(lease.id))
            let waiting = handle
            Task { [exit] in exit.set(await waiting?.wait()) }
            let serving = built.lease.serving
            _ = await leaseEventually { serving.processes.count == 1 }

            var applied = 0
            let steps = scenario.timeline.sorted { $0.at < $1.at }
            var elapsed = 0.0
            while elapsed < scenario.durationSeconds {
                while applied < steps.count, steps[applied].at <= elapsed {
                    try await apply(steps[applied], at: elapsed)
                    applied += 1
                }
                try await script(at: elapsed)
                await mesh.advance(1)
                elapsed += 1
                await observe(at: elapsed)
            }
            await finish(at: scenario.durationSeconds)
            return await report()
        }

        func tearDown() async {
            lossTask?.cancel()
            await secondBorrower?.stop()
            await mesh?.stop()
        }

        // MARK: The workload

        /// What the leased command and the owner do at scenario second `t`.
        func script(at t: Double) async throws {
            let process = mesh.lease.serving.processes.first
            if t >= 1, t < commandSeconds, Int(t) % 3 == 0 {
                process?.write("step \(Int(t))")
            }
            if t == 8 { try? await mesh.guestWrite("out/result.txt", "built\n") }
            if racesSharedFile {
                if t == 6, !ownerCrashed { try mesh.ownerWrite("shared.txt", "owner edit\n") }
                if t == 7 { try? await mesh.guestWrite("shared.txt", "guest rewrite\n") }
            }
            if t == commandSeconds { process?.finish(0) }
        }

        // MARK: Faults

        func apply(_ step: Scenario.Step, at t: Double) async throws {
            guard case .fault(let fault) = step.action else {
                throw UnsupportedStep(description: "the lease runner plays faults only: \(step.action)")
            }
            note(t, fault.role, fault.kind.rawValue, "scenario step")
            switch (fault.kind, fault.role) {
            case (.crash, ownerRole?), (.processCrash, ownerRole?):
                ownerCrashed = true
                await mesh.borrower.stop()
                await mesh.ownerLanes.stop()
                await mesh.client.disconnect()
                await mesh.link.sever(F.borrowerID, F.grantorID)
            case (.crash, grantorRole?), (.processCrash, grantorRole?):
                grantorCrashed = true
                crashedAt.set(mesh.clock.nodeClock.now())
                await mesh.lease.node.stopWorkspaceLeases()
                await mesh.grantorLanes.stop()
                await mesh.link.sever(F.borrowerID, F.grantorID)
            case (.relaunch, ownerRole?):
                await mesh.link.heal()
                let client = try await mesh.lease.reconnect()
                let box = LeaseClientBox(client)
                let borrower = mesh.lease.borrower(via: box)
                secondClientBox = box
                secondBorrower = borrower
                // The relaunched owner asks again, for a fresh lease (its old one is not its to
                // resume: the process that held it is gone).
                secondLease = try await borrower.offer(F.offer(), to: F.grantorID)
                note(t, ownerRole, "regranted", "a new lease after the relaunch")
            case (.partition, _):
                // The lane wire between the two; the lease channel (the relay path) stays up.
                await mesh.link.sever(F.borrowerID, F.grantorID)
            case (.heal, _):
                await mesh.link.heal()
            default:
                throw UnsupportedStep(description: "unsupported lease fault \(fault.kind.rawValue)")
            }
        }

        // MARK: Observing

        func note(_ at: Double, _ role: String?, _ kind: String, _ detail: String) {
            events.append(HydrangeaDrillReport.Event(
                drillID: drillID, at: at, role: role, kind: kind, detail: detail))
        }

        /// First sighting of a named fact, so each lands once at the second it was seen.
        func first(_ key: String, at t: Double, _ role: String?, _ kind: String, _ detail: String) {
            guard seen.insert(key).inserted else { return }
            note(t, role, kind, detail)
        }

        func observe(at t: Double) async {
            for (index, loss) in losses.value.enumerated() {
                first("lost-\(index)", at: t, ownerRole, "lost", loss)
            }
            let asked = probes.value
            while probesReported < asked.count {
                let (at, answer) = asked[probesReported]
                note(at.timeIntervalSince(started), ownerRole, "probe", answer)
                probesReported += 1
            }
            if let code = exit.value {
                if code == -1, ownerCrashed {
                    first("exitNeverDelivered", at: t, ownerRole, "exitNeverDelivered",
                          "the process waiting for it died")
                } else if code == -1, !losses.value.isEmpty {
                    first("execFailed", at: t, ownerRole, "execFailed", "leaseLost")
                } else {
                    first("exitDelivered", at: t, ownerRole, "exitDelivered", "code \(code)")
                    switch (handle as? any WorkspaceExecCompletionNoting)?.completionNote {
                    case .writeBackPending?:
                        first("writeBackPending", at: t, ownerRole, "writeBackPending", F.grantorID)
                    case .parked(_, let paths, let pending)?:
                        first("parked", at: t, ownerRole, "parked", paths.joined(separator: ","))
                        if pending { first("writeBackPending", at: t, ownerRole, "writeBackPending", F.grantorID) }
                    case nil:
                        break
                    }
                }
            }
            if !grantorCrashed, let grantor = try? await mesh.lease.grantor() {
                switch await grantor.entry(lease.id)?.state {
                case .orphaned?: first("orphaned", at: t, grantorRole, "orphaned", "the owner is silent")
                case nil where seen.contains("orphaned"):
                    first("reaped", at: t, grantorRole, "reaped", "past the orphan grace")
                default: break
                }
            }
            if !ownerCrashed, mesh.ownerRead("out/result.txt") == "built\n" {
                first("landed", at: t, ownerRole, "writeBackLanded", "out/result.txt")
            }
        }

        func finish(at t: Double) async {
            if !ownerCrashed, await mesh.borrower.heldLeases().contains(where: { $0.id == lease.id }) {
                first("held", at: t, ownerRole, "held", "the lease is still held")
            }
            if let second = secondBorrower, await second.heldLeases().contains(where: { $0.id == secondLease?.id }) {
                first("held-second", at: t, ownerRole, "held", "the relaunched owner's lease")
            }
            if exit.value == nil {
                first("exitNeverDelivered", at: t, ownerRole, "exitNeverDelivered", "the command's exit was held")
            }
        }

        static func describe(_ loss: WorkspaceLeaseLoss) -> String {
            switch loss {
            case .revoked(let reason): return "revoked(\(reason.rawValue))"
            case .grantorRestarted: return "grantorRestarted"
            case .grantorUnreachable: return "grantorUnreachable"
            case .forgotten: return "forgotten"
            }
        }

        // MARK: The report

        func report() async -> HydrangeaDrillReport {
            var results: [HydrangeaDrillReport.ExpectationResult] = []
            for expectation in scenario.expectations.safety {
                results.append(.init(
                    set: .safety, expectation: expectation, outcome: await safety(expectation)))
            }
            for expectation in scenario.expectations.liveness {
                results.append(.init(
                    set: .liveness, expectation: expectation, outcome: liveness(expectation)))
            }
            return HydrangeaDrillReport(
                drillID: drillID, scenario: scenario.name, runner: .node, endedBy: .completed,
                capabilities: [HydrangeaLeaseDrillRunner.capability], results: results, events: events)
        }

        func safety(_ expectation: Scenario.Expectation) async -> HydrangeaDrillReport.Outcome {
            switch expectation.kind {
            case .exactlyOneOwner:
                // A lease never moves ownership: the owner's worktree still names its generation.
                let current = await mesh.ownerDelegate.sessionWorktree(F.session)?.ownerGeneration
                return current == ownerGeneration ? .pass : .fail("owner generation is \(String(describing: current))")
            case .intactOnReturn:
                let temp = ((try? FileManager.default.subpathsOfDirectory(atPath: mesh.ownerTree)) ?? [])
                    .filter { $0.contains(".lane-") }
                guard temp.isEmpty else { return .fail("half-applied writes: \(temp)") }
                if racesSharedFile, mesh.ownerRead("shared.txt") != "owner edit\n" {
                    return .fail("the owner's edit was replaced: \(mesh.ownerRead("shared.txt") ?? "nil")")
                }
                return .pass
            default:
                return .fail("the lease runner does not evaluate \(expectation.kind.rawValue)")
            }
        }

        func liveness(_ expectation: Scenario.Expectation) -> HydrangeaDrillReport.Outcome {
            let missing = (expectation.requires ?? []).filter { $0 != HydrangeaLeaseDrillRunner.capability }
            guard missing.isEmpty else { return .pending(missing: missing) }
            guard var wanted = expectation.outcome else { return .fail("no outcome to look for") }
            let forbidden = wanted.hasPrefix("no:")
            if forbidden { wanted.removeFirst(3) }
            let reason = expectation.reason
            let matches = events.filter { event in
                event.kind == wanted && (reason.map { event.detail.contains($0) } ?? true)
            }
            if forbidden {
                return matches.isEmpty ? .pass : .fail("\(wanted) happened at \(matches[0].at)")
            }
            guard let hit = matches.first else { return .fail("\(wanted) never happened") }
            if let within = expectation.withinSeconds, hit.at > within {
                return .fail("\(wanted) at \(hit.at) s, after \(within) s")
            }
            return .pass
        }
    }
}

enum HydrangeaLeaseDrillLibrary {
    static let names = [
        "lease-grantor-power-loss",
        "lease-relay-only-write-back-pending",
        "lease-owner-restart-held-exit",
        "lease-partition-during-parking",
    ]
}
