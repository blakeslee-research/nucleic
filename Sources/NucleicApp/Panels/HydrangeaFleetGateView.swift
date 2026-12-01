import SwiftUI
import NucleicCore
import HydrangeaProtocol
import HydrangeaMesh
import HydrangeaNode

/// What the **Fleet gate** section of the Hydrangea Mesh Viewer shows, as plain data: the three
/// gates `HydrangeaFleetGateSummary` aggregates (SDK design §7.4), each fleet-wide and per release
/// channel, with device ids resolved to the names an owner recognises. Kept apart from the view so
/// the verdict, the reasons and the copied text are testable without a window — and so the text on
/// the pasteboard and the rows on screen cannot disagree: both are rendered from this value.
///
/// It reads the summary and nothing else. Every rule (what counts as applicable, confirmed,
/// unattested, regressed) lives in `HydrangeaFleetGateSummary`; restating any of them here is how
/// a readout that governs the Phase 8 cutover starts disagreeing with the gate.
struct HydrangeaFleetGateReadout: Equatable {
    /// One gate over one slice of the fleet (all of it, or a single release channel).
    struct Line: Equatable, Identifiable {
        var id: String { scope }
        /// "All channels" or a channel's raw value.
        let scope: String
        let status: HydrangeaFleetGateSummary.Gate.Status
        let applicable: Int
        let confirmed: Int
        /// Device names, not ids; sorted by the summary's id order so the text is deterministic.
        let unattested: [String]
        let regressed: [String]
        let oldest: Date?
    }

    struct GateReading: Equatable, Identifiable {
        var id: String { title }
        let title: String
        /// Where the gate comes from, for the tooltip and the copied text.
        let reference: String
        let fleet: Line
        let channels: [Line]
    }

    let gates: [GateReading]
    /// Devices whose channel was never observed — the per-channel rows are partial by this many.
    let unknownChannel: Int

    /// Every gate fleet-wide must pass (`Gate.passes`: nonempty applicable fleet, nothing
    /// unattested, nothing regressed). Per-channel rows explain a failure; they do not add to it.
    var passes: Bool { gates.allSatisfy { $0.fleet.status == .passing } }

    /// Why the gate is not passing, one line per failing gate; empty when it passes.
    var reasons: [String] {
        gates.compactMap { gate in
            let line = gate.fleet
            switch line.status {
            case .passing:
                return nil
            case .notApplicable:
                return "\(gate.title): no applicable devices paired — nothing proven"
            case .failing:
                var parts: [String] = []
                if !line.unattested.isEmpty {
                    parts.append("\(line.unattested.count) unattested (\(line.unattested.joined(separator: ", ")))")
                }
                if !line.regressed.isEmpty {
                    parts.append("\(line.regressed.count) regressed (\(line.regressed.joined(separator: ", ")))")
                }
                return "\(gate.title): " + parts.joined(separator: "; ")
            }
        }
    }

    /// `names` maps a device id to its display label; an id with no entry (a device unpaired since
    /// the summary was taken) falls back to the id's prefix so it is still identifiable.
    init(summary: HydrangeaFleetGateSummary, names: [String: String]) {
        func name(_ id: String) -> String {
            if let label = names[id], !label.isEmpty { return "\(label) [\(id.prefix(8))]" }
            return String(id.prefix(8))
        }
        func line(_ scope: String, _ gate: HydrangeaFleetGateSummary.Gate) -> Line {
            Line(
                scope: scope, status: gate.status, applicable: gate.applicable,
                confirmed: gate.confirmed, unattested: gate.unattested.map(name),
                regressed: gate.regressed.map(name), oldest: gate.oldestConfirmation)
        }
        func reading(
            _ title: String, _ reference: String,
            fleet: HydrangeaFleetGateSummary.Gate,
            channel: KeyPath<HydrangeaFleetGateSummary.ChannelGate, HydrangeaFleetGateSummary.Gate>
        ) -> GateReading {
            GateReading(
                title: title, reference: reference, fleet: line("All channels", fleet),
                channels: summary.byChannel.map { line($0.channel.rawValue, $0[keyPath: channel]) })
        }
        self.gates = [
            reading("Decode gate", "§7.4 step 2 — every paired device can decode wire v2",
                fleet: summary.decodeGate, channel: \.decodeGate),
            reading("Crypto floor", "§7.4 step 5 — every shard holder can open a sealed-v2 blob",
                fleet: summary.cryptoFloor, channel: \.cryptoFloor),
            reading("Retained restore roots", "every non-iPhone device can honor a pinned restore root",
                fleet: summary.retainedRestoreRoots, channel: \.retainedRestoreRoots),
        ]
        self.unknownChannel = summary.unknownChannel
    }

    /// The plain-text rendering the owner pastes to the orchestrator. `now` is injected for tests.
    func plainText(host: String, now: Date = Date()) -> String {
        var out: [String] = []
        let stamp = ISO8601DateFormatter().string(from: now)
        out.append("Hydrangea fleet gate — \(stamp) — read on \(host)")
        out.append("Overall: " + (passes ? "PASS" : "FAIL"))
        for reason in reasons { out.append("  - \(reason)") }
        if unknownChannel > 0 {
            out.append("Unknown channel: \(unknownChannel) device(s) never reported a release channel "
                + "(per-channel rows are partial)")
        } else {
            out.append("Unknown channel: 0")
        }
        for gate in gates {
            out.append("")
            out.append("\(gate.title) (\(gate.reference))")
            for line in [gate.fleet] + gate.channels {
                out.append("  " + Self.text(for: line, now: now))
            }
        }
        out.append("")
        out.append("Necessary evidence only: counts cover devices paired to this Mac, not every device "
            + "that could ever connect.")
        return out.joined(separator: "\n")
    }

    private static func text(for line: Line, now: Date) -> String {
        var s = "\(line.scope): \(Self.statusWord(line.status)) \(line.confirmed)/\(line.applicable) confirmed"
        s += "; oldest evidence " + (line.oldest.map { Self.age(of: $0, now: now) } ?? "none")
        s += "; unattested: " + (line.unattested.isEmpty ? "none" : line.unattested.joined(separator: ", "))
        s += "; regressed: " + (line.regressed.isEmpty ? "none" : line.regressed.joined(separator: ", "))
        return s
    }

    static func statusWord(_ status: HydrangeaFleetGateSummary.Gate.Status) -> String {
        switch status {
        case .passing: "pass"
        case .failing: "FAIL"
        case .notApplicable: "n/a"
        }
    }

    /// "2026-10-01 (7d ago)" — the date for an exact reading, the age for a quick one.
    static func age(of date: Date, now: Date) -> String {
        let days = max(0, Int(now.timeIntervalSince(date) / 86_400))
        let day = ISO8601DateFormatter().string(from: date).prefix(10)
        return "\(day) (\(days)d ago)"
    }
}

/// The Mesh Viewer's **Fleet gate** section: overall pass/fail and why, the three gates fleet-wide
/// and per release channel, the unknown-channel count, and a Copy button for the plain-text form.
///
/// Built from `store.pairedDevices` through `HydrangeaFleetGateSummary(rows:)` — the same
/// aggregation `HydrangeaDiagnostics.fleetGateSummary()` runs over the node's paired list, and the
/// one the health strip's Sealed-v2 chip already uses.
struct HydrangeaFleetGateSection: View {
    @Environment(AppStore.self) private var store

    /// The devices the gates count: a guest is left out, whatever kind it declares, matching the
    /// node's own fleet-gate rows (tenancy plan §7.1), so a guest that claims `mac` cannot hold the
    /// crypto floor down or be counted among the controllers.
    private var members: [PairedDevice] {
        store.pairedDevices.filter { !$0.isGuest }
    }

    private var readout: HydrangeaFleetGateReadout {
        HydrangeaFleetGateReadout(
            summary: HydrangeaFleetGateSummary(rows: members.map {
                .init(deviceID: $0.deviceID, kind: $0.kind, observation: $0.wireObservation)
            }),
            names: Dictionary(
                members.map { ($0.deviceID, $0.label) }, uniquingKeysWith: { first, _ in first }))
    }

    var body: some View {
        let readout = readout
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Fleet gate").font(.headline)
                Label(readout.passes ? "Pass" : "Fail",
                    systemImage: readout.passes ? "checkmark.seal" : "xmark.seal")
                    .font(.caption)
                    .foregroundStyle(readout.passes ? Color.green : Color.orange)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background((readout.passes ? Color.green : Color.orange).opacity(0.12), in: Capsule())
                Spacer()
                CopyFleetGateButton(readout: readout, host: store.syncHostName)
            }
            if !readout.reasons.isEmpty {
                ForEach(readout.reasons, id: \.self) { reason in
                    Label(reason, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            if readout.unknownChannel > 0 {
                Text("\(readout.unknownChannel) device(s) never reported a release channel — the "
                    + "per-channel rows are partial.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(readout.gates) { gate in
                FleetGateBlock(gate: gate)
            }
            Text("Necessary evidence, never sufficient: counts cover devices paired to this Mac only.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private struct CopyFleetGateButton: View {
    let readout: HydrangeaFleetGateReadout
    let host: String
    @State private var copied = false

    var body: some View {
        Button {
            Clipboard.copy(readout.plainText(host: host))
            copied = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        } label: {
            Label(copied ? "Copied" : "Copy summary",
                systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .controlSize(.small)
        .help("Copy a plain-text rendering of the fleet gate to the clipboard")
    }
}

private struct FleetGateBlock: View {
    let gate: HydrangeaFleetGateReadout.GateReading

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(gate.title).font(.subheadline.weight(.medium)).help(gate.reference)
            FleetGateLineRow(line: gate.fleet, emphasized: true)
            ForEach(gate.channels) { FleetGateLineRow(line: $0, emphasized: false) }
            Divider()
        }
    }
}

private struct FleetGateLineRow: View {
    let line: HydrangeaFleetGateReadout.Line
    let emphasized: Bool

    private var tint: Color {
        switch line.status {
        case .passing: .green
        case .failing: .orange
        case .notApplicable: .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(tint).frame(width: 7, height: 7)
                Text(line.scope).fontWeight(emphasized ? .semibold : .regular)
                Text("\(line.confirmed)/\(line.applicable) confirmed")
                    .font(.caption.monospacedDigit()).foregroundStyle(tint)
                Spacer()
                if let oldest = line.oldest {
                    Text("oldest evidence \(oldest, style: .relative) ago")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("no evidence").font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            if !line.unattested.isEmpty {
                Text("unattested: " + line.unattested.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.secondary).padding(.leading, 15)
            }
            if !line.regressed.isEmpty {
                Text("regressed: " + line.regressed.joined(separator: ", "))
                    .font(.caption2).foregroundStyle(.orange).padding(.leading, 15)
            }
        }
        .textSelection(.enabled)
    }
}
