import Foundation
import HydrangeaProtocol

/// Settings ▸ Hydrangea ▸ Standby Mac (platform plan B6, hydrangea/docs/HYDRANGEA_WARM_STANDBY_B6_PLAN.md
/// "Standby Mac picker"): which peer stands by for this Mac's chats. By default nobody is chosen
/// for it. The owner elects a standby per chat from the peers that qualify; the picker's one
/// override is a *pin*, the existing `Configuration.standbyDeviceID`, which the election honours
/// whenever the pinned Mac passes the same hard filters.
///
/// Everything here is pure and Sendable. `StandbyPeerFacts` is one peer as the election's hard
/// filters see it (`HydrangeaStandbyElection.misses`), built from the peer's connection and its
/// presence card; `StandbyPickerModel` turns the facts, this Mac's projects and the pin into rows
/// and sentences. The view only draws it.
public struct StandbyPickerProject: Sendable, Equatable, Identifiable {
    public var id: ProjectID
    public var name: String
    /// The project's repo identity, for matching what a peer holds.
    public var descriptor: ProjectDescriptor
    /// The project is left out of resuscitation (`Project.resuscitationOptOut`): its chats get no
    /// standby at all.
    public var optedOut: Bool

    public init(id: ProjectID, name: String, descriptor: ProjectDescriptor, optedOut: Bool) {
        self.id = id
        self.name = name
        self.descriptor = descriptor
        self.optedOut = optedOut
    }
}

/// One peer as the picker needs it: the election's session-independent hard filters, plus which
/// of this Mac's projects the peer holds.
public struct StandbyPeerFacts: Sendable, Equatable, Identifiable {
    public var id: String { deviceID }
    public var deviceID: String
    public var label: String
    /// Connected over a direct path now. Standby lanes never ride the relay (B5 §8).
    public var directPath: Bool
    /// Connected, but only through the relay.
    public var relayOnly: Bool
    /// A Mac or runner that can run agents, not a phone.
    public var canOwnSessions: Bool
    /// The peer's presence card has arrived. Without it the election cannot judge the peer.
    public var hasStatus: Bool
    public var departing: Bool
    public var alwaysOn: Bool
    public var onAC: Bool
    /// Low Power Mode, serious heat or a critically low disk.
    public var strained: Bool
    /// The local projects the peer holds (matched by repo identity).
    public var heldProjectIDs: Set<ProjectID>
    /// The peer is pinned here as a guest (tenancy plan §7.1): never a standby, whatever kind it
    /// declares, so the picker does not list it.
    public var isGuest: Bool

    public init(
        deviceID: String, label: String, directPath: Bool, relayOnly: Bool = false,
        canOwnSessions: Bool = true, hasStatus: Bool = true, departing: Bool = false,
        alwaysOn: Bool = false, onAC: Bool = false, strained: Bool = false,
        heldProjectIDs: Set<ProjectID> = [], isGuest: Bool = false
    ) {
        self.isGuest = isGuest
        self.deviceID = deviceID
        self.label = label
        self.directPath = directPath
        self.relayOnly = relayOnly
        self.canOwnSessions = canOwnSessions
        self.hasStatus = hasStatus
        self.departing = departing
        self.alwaysOn = alwaysOn
        self.onAC = onAC
        self.strained = strained
        self.heldProjectIDs = heldProjectIDs
    }

    public var steadyPower: Bool { alwaysOn || onAC }

    /// A peer from its connection and its last presence card (nil until the card arrives).
    public static func make(
        deviceID: String, label: String, kind: PeerKind, connected: Bool,
        transport: SyncTransportHint?, presence: RunnerPresence?, projects: [StandbyPickerProject],
        isGuest: Bool = false
    ) -> StandbyPeerFacts {
        let relay = connected && transport == .relay
        guard let presence else {
            return StandbyPeerFacts(
                deviceID: deviceID, label: label, directPath: connected && !relay, relayOnly: relay,
                canOwnSessions: kind.canOwnSessions, hasStatus: false, isGuest: isGuest)
        }
        let held = Set(projects.filter { project in
            presence.projects.contains { project.descriptor.matches($0) }
        }.map(\.id))
        return StandbyPeerFacts(
            deviceID: deviceID, label: label, directPath: connected && !relay, relayOnly: relay,
            canOwnSessions: presence.canRunAgents && presence.kind.canOwnSessions,
            hasStatus: true, departing: presence.departing != nil,
            alwaysOn: presence.alwaysOn, onAC: presence.powerSource == .ac,
            strained: presence.isStrained, heldProjectIDs: held, isGuest: isGuest)
    }
}

/// Why a peer is not a standby right now (the election's hard filters, as sentences).
public enum StandbyPickerMiss: String, Sendable, Equatable, CaseIterable {
    case notConnected, relayOnly, noStatus, cannotOwnSessions, departing, notOnSteadyPower
    case strained, holdsNoProject

    public var text: String {
        switch self {
        case .notConnected: "not connected"
        case .relayOnly: "only reachable through the relay"
        case .noStatus: "hasn't reported its status yet"
        case .cannotOwnSessions: "can't run chats"
        case .departing: "is leaving the mesh"
        case .notOnSteadyPower: "is on battery"
        case .strained: "is low on power, hot or short on disk"
        case .holdsNoProject: "holds none of your projects"
        }
    }
}

/// The chats this Mac owns that the election left with no standby for the same reasons, and why
/// each peer is not one (B9 W0): the Mesh Viewer's "Standby: none" row and the picker's list.
/// Chats whose reasons are identical share one row, so it does not grow with the chat count.
public struct StandbyNoneRow: Sendable, Equatable, Identifiable {
    public struct Chat: Sendable, Equatable, Identifiable {
        public var id: String { sessionID }
        public var sessionID: String
        public var title: String

        public init(sessionID: String, title: String) {
            self.sessionID = sessionID
            self.title = title
        }
    }

    public struct Peer: Sendable, Equatable, Identifiable {
        public var id: String { deviceID }
        public var deviceID: String
        public var label: String
        public var reasons: [String]

        public init(deviceID: String, label: String, reasons: [String]) {
            self.deviceID = deviceID
            self.label = label
            self.reasons = reasons
        }
    }

    /// The most chat titles a row names before "+k more".
    public static let titleLimit = 3

    public var id: String { chats.first?.sessionID ?? "none" }
    /// Sorted by title, then ID; never empty.
    public var chats: [Chat]
    public var peers: [Peer]
    /// A reason that holds for the chats themselves, not for any peer ("no controller"); it
    /// replaces the per-peer reasons.
    public var note: String?

    public init(chats: [Chat], peers: [Peer], note: String? = nil) {
        self.chats = chats
        self.peers = peers
        self.note = note
    }

    /// The chat's title, or "3 chats: Fix login, Add search, Refactor, +2 more".
    public var heading: String {
        guard chats.count > 1 else { return chats.first?.title ?? "" }
        var named = chats.prefix(Self.titleLimit).map(\.title)
        if chats.count > Self.titleLimit { named.append("+\(chats.count - Self.titleLimit) more") }
        return "\(chats.count) chats: " + named.joined(separator: ", ")
    }

    /// "atlas: doesn't hold this project's key; iPhone: can't run chats", the note, or the
    /// reason there is nothing to list.
    public var why: String {
        if let note { return note }
        guard !peers.isEmpty else { return "no other Mac is connected" }
        return peers.map { "\($0.label): " + $0.reasons.joined(separator: ", ") }.joined(separator: "; ")
    }
}

public struct StandbyPickerModel: Sendable, Equatable {
    public struct Row: Sendable, Equatable, Identifiable {
        public var id: String { deviceID }
        public var deviceID: String
        public var label: String
        public var isPinned: Bool
        /// The peer passes every hard filter for at least one project this Mac gives a standby.
        public var qualifies: Bool
        public var misses: [StandbyPickerMiss]
        /// Not in the list of current peers: only the pin names it.
        public var absent: Bool
        public var alwaysOn: Bool
        /// Projects (that get a standby) the peer holds, and how many there are.
        public var heldProjects: Int
        public var totalProjects: Int
        /// The peer's names of those projects it lacks, for the detail line.
        public var missingProjectNames: [String]
        /// Chats it stands by for now.
        public var standingByChats: Int

        /// One line under the name: what it is good for, or why it is not.
        public var detail: String {
            if absent { return "Not connected" }
            if !misses.isEmpty {
                return "Not eligible now: " + StandbyPickerModel.join(misses.map(\.text))
            }
            var parts: [String] = [alwaysOn ? "Always on" : "On AC power"]
            if totalProjects > 0 {
                parts.append(heldProjects == totalProjects
                    ? (totalProjects == 1 ? "holds the project" : "holds all \(totalProjects) projects")
                    : "holds \(heldProjects) of \(totalProjects) projects")
            }
            if standingByChats > 0 {
                parts.append("standing by for \(standingByChats) chat\(standingByChats == 1 ? "" : "s")")
            }
            return parts.joined(separator: " · ")
        }
    }

    /// Eligible peers first (always-on before AC, then by name), then the ones that are not
    /// eligible right now; a pinned Mac that is not a current peer comes last.
    public var rows: [Row]
    /// The Standby Mac pin, or nil for Automatic.
    public var pin: String?
    /// Projects left out of resuscitation, so their chats get no standby.
    public var optedOutProjects: [StandbyPickerProject]
    /// Projects that do get a standby.
    public var coveredProjects: [StandbyPickerProject]

    /// The `Picker` selection: the pinned device, or "" for Automatic.
    public var selection: String { pin ?? "" }

    public static let automaticTitle = "Automatic"

    public var automaticCaption: String {
        let qualifying = rows.filter(\.qualifies)
        if coveredProjects.isEmpty {
            return "Every project is left out of resuscitation, so no chat gets a standby."
        }
        guard let first = qualifying.first else {
            return "No Mac qualifies right now, so chats have no standby until one connects on AC "
                + "power with your projects."
        }
        let active = qualifying.filter { $0.standingByChats > 0 }
        if active.isEmpty {
            return "Nucleic picks a Mac for each chat. \(first.label) is next in line."
        }
        let names = StandbyPickerModel.join(active.map {
            "\($0.label) (\($0.standingByChats))"
        })
        return "Nucleic picks a Mac for each chat. Standing by now: \(names)."
    }

    /// What the pin means right now; nil under Automatic.
    public var pinNote: String? {
        guard let pin, let row = rows.first(where: { $0.deviceID == pin }) else { return nil }
        if row.absent {
            return "\(row.label) isn't connected. Until it is, Nucleic picks a Mac for each chat."
        }
        if !row.misses.isEmpty {
            return "\(row.label) is pinned but doesn't qualify right now (\(StandbyPickerModel.join(row.misses.map(\.text)))). "
                + "Until it does, Nucleic picks a Mac for each chat."
        }
        if row.heldProjects < row.totalProjects {
            return "\(row.label) stands by for the chats in the projects it holds; Nucleic picks "
                + "a Mac for the others."
        }
        return "\(row.label) stands by for every chat whenever it qualifies."
    }

    public var optedOutCaption: String? {
        guard !optedOutProjects.isEmpty else { return nil }
        let names = Self.join(optedOutProjects.map(\.name))
        return optedOutProjects.count == 1
            ? "\(names) is left out of resuscitation, so its chats get no standby."
            : "\(names) are left out of resuscitation, so their chats get no standby."
    }

    /// - Parameters:
    ///   - standingBy: chats each device stands by for now (the node's election).
    ///   - knownLabels: names for devices that are not current peers, so the pin can still be read.
    public static func make(
        peers: [StandbyPeerFacts], projects: [StandbyPickerProject], pin: String?,
        standingBy: [String: Int] = [:], knownLabels: [String: String] = [:]
    ) -> StandbyPickerModel {
        let covered = projects.filter { !$0.optedOut }
        let optedOut = projects.filter(\.optedOut)
        let pin = pin.flatMap { $0.isEmpty ? nil : $0 }
        // T3 (tenancy plan §7.1.2 table F, G11): a guest is never listed, whatever kind it
        // declares. A pin that names one falls to the "absent" row below, so it can still be cleared.
        var rows = peers.filter { !$0.isGuest && ($0.canOwnSessions || $0.deviceID == pin) }.map { peer -> Row in
            var misses: [StandbyPickerMiss] = []
            if !peer.canOwnSessions { misses.append(.cannotOwnSessions) }
            if peer.relayOnly { misses.append(.relayOnly)
            } else if !peer.directPath { misses.append(.notConnected) }
            if !peer.hasStatus { misses.append(.noStatus) }
            if peer.departing { misses.append(.departing) }
            if peer.hasStatus && !peer.steadyPower { misses.append(.notOnSteadyPower) }
            if peer.strained { misses.append(.strained) }
            let held = covered.filter { peer.heldProjectIDs.contains($0.id) }
            if peer.hasStatus && !covered.isEmpty && held.isEmpty { misses.append(.holdsNoProject) }
            return Row(
                deviceID: peer.deviceID, label: peer.label, isPinned: peer.deviceID == pin,
                qualifies: misses.isEmpty, misses: misses, absent: false, alwaysOn: peer.alwaysOn,
                heldProjects: held.count, totalProjects: covered.count,
                missingProjectNames: covered.filter { !peer.heldProjectIDs.contains($0.id) }.map(\.name),
                standingByChats: standingBy[peer.deviceID] ?? 0)
        }
        rows.sort { a, b in
            if a.qualifies != b.qualifies { return a.qualifies }
            if a.qualifies, a.alwaysOn != b.alwaysOn { return a.alwaysOn }
            let order = a.label.localizedCaseInsensitiveCompare(b.label)
            return order == .orderedSame ? a.deviceID < b.deviceID : order == .orderedAscending
        }
        // A pin that names no current peer stays visible, so it can be read and cleared.
        if let pin, !rows.contains(where: { $0.deviceID == pin }) {
            rows.append(Row(
                deviceID: pin, label: knownLabels[pin] ?? String(pin.prefix(8)), isPinned: true,
                qualifies: false, misses: [.notConnected], absent: true, alwaysOn: false,
                heldProjects: 0, totalProjects: covered.count, missingProjectNames: [],
                standingByChats: standingBy[pin] ?? 0))
        }
        return StandbyPickerModel(
            rows: rows, pin: pin, optedOutProjects: optedOut, coveredProjects: covered)
    }

    static func join(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }
}
