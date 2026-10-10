import Foundation
import HydrangeaProtocol

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public protocol ObsidianKnowledgeGraphAccess: Sendable {
    func graphSnapshot(limit: Int) async throws -> KnowledgeGraphSnapshot
    func entityRecord(name: String) async throws -> KnowledgeEntityRecord?
    func add(_ request: KnowledgeAddRequest, sessionID: String?) async throws -> KnowledgeAddResult
    func edit(_ request: KnowledgeEditRequest, sessionID: String?) async throws -> KnowledgeEditResult
}

public struct KnowledgeStoreGraphAccess: ObsidianKnowledgeGraphAccess {
    public let projectID: ProjectID

    public init(projectID: ProjectID) { self.projectID = projectID }

    public func graphSnapshot(limit: Int) async throws -> KnowledgeGraphSnapshot {
        let store = try await KnowledgeStoreManager.shared.store(for: projectID)
        return try await store.graphSnapshot(limit: limit)
    }

    public func entityRecord(name: String) async throws -> KnowledgeEntityRecord? {
        let store = try await KnowledgeStoreManager.shared.store(for: projectID)
        return try await store.entityRecord(name: name)
    }

    public func add(
        _ request: KnowledgeAddRequest, sessionID: String?
    ) async throws -> KnowledgeAddResult {
        let store = try await KnowledgeStoreManager.shared.store(for: projectID)
        return try await store.add(request, sessionID: sessionID)
    }

    public func edit(
        _ request: KnowledgeEditRequest, sessionID: String?
    ) async throws -> KnowledgeEditResult {
        let store = try await KnowledgeStoreManager.shared.store(for: projectID)
        return try await store.edit(request, sessionID: sessionID)
    }
}

/// Named for the module, not the concept: NucleicCore already owns `Conflict.swift`, whose
/// vocabulary is file locks and edit arbitration. A bare `Conflict` here would read as that.
public struct ObsidianSyncConflict: Sendable, Equatable, Codable {
    public let entity: String
    public let resolution: String

    public init(entity: String, resolution: String) {
        self.entity = entity
        self.resolution = resolution
    }
}

public struct ObsidianSyncReport: Sendable, Equatable {
    public let entitiesExported: Int
    public let entitiesImported: Int
    public let observationChanges: Int
    public let conflicts: [ObsidianSyncConflict]
    public let errors: [String]

    public init(
        entitiesExported: Int = 0, entitiesImported: Int = 0,
        observationChanges: Int = 0, conflicts: [ObsidianSyncConflict] = [], errors: [String] = []
    ) {
        self.entitiesExported = entitiesExported
        self.entitiesImported = entitiesImported
        self.observationChanges = observationChanges
        self.conflicts = conflicts
        self.errors = errors
    }
}

public actor ObsidianKnowledgeSyncService {
    private struct BaseSnapshot: Codable {
        var version = 1
        var entities: [BaseEntity] = []
    }

    private struct BaseEntity: Codable {
        let uid: UUID
        let name: String
        let sanitizedFile: String
        let contentHash: String
        let graphCreatedAt: Date?
        let graphUpdatedAt: Date
        let noteMtime: Date
        let observationIDs: [Int64]
        let exported: Bool
    }

    private struct VaultNote {
        let path: String
        let filename: String
        let content: String
        let contentHash: String
        let mtime: Date
        let note: ObsidianKnowledgeNote
    }

    private struct MutableReport {
        var entitiesExported = 0
        var entitiesImported = 0
        var observationChanges = 0
        var conflicts: [ObsidianSyncConflict] = []
        var errors: [String] = []
        /// Entities whose note could not be read, parsed, or safely rendered this run. They are
        /// left entirely alone: not compared, not exported, and not advanced in the base snapshot.
        var skippedUIDs: Set<UUID> = []

        var value: ObsidianSyncReport {
            ObsidianSyncReport(
                entitiesExported: entitiesExported, entitiesImported: entitiesImported,
                observationChanges: observationChanges, conflicts: conflicts, errors: errors)
        }
    }

    private struct ImportResult {
        var entityChanged = false
        var observationChanges = 0
        var resultingName: String
        var affectedNeighborNames: Set<String> = []
    }

    private let manager: ObsidianManager
    private let graph: any ObsidianKnowledgeGraphAccess
    private let stateDirectory: URL
    private let vaultID: String?
    private let folder: String
    private let stateURL: URL

    private var eventTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var activeSync: Task<ObsidianSyncReport, Never>?
    private var ownWrites: [String: Date] = [:]
    private var running = false
    private var completedSyncCount = 0
    /// Frontmatter written by the user or another plugin, kept per note so an export puts it back.
    private var preservedFrontmatter: [UUID: [String]] = [:]
    /// Filename → uid from the last loaded base, so a note that cannot even be read can still be
    /// identified well enough to protect its base row.
    private var baseFileToUID: [String: UUID] = [:]
    /// Per-entity conflict-copy history, so a stuck conflict cannot grow the vault without bound.
    private var conflictHistory: [String: [(hash: String, at: Date)]] = [:]

    private static let conflictWindow: TimeInterval = 3_600
    private static let conflictLimit = 5

    public init(
        manager: ObsidianManager, graph: any ObsidianKnowledgeGraphAccess,
        stateDirectory: URL, vaultID: String?, folder: String
    ) {
        self.manager = manager
        self.graph = graph
        self.stateDirectory = stateDirectory
        self.vaultID = vaultID
        self.folder = Self.cleanFolder(folder)
        let identity = "\(vaultID ?? "default")\u{1}\(Self.cleanFolder(folder))"
        self.stateURL = stateDirectory.appendingPathComponent(
            "obsidian-knowledge-\(String(ObsidianContentHash.etag(Data(identity.utf8)).prefix(16))).json")
    }

    public func start() async {
        guard !running else { return }
        running = true
        await manager.start()
        let stream = await manager.events(pathPrefix: folder)
        eventTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                await self?.receive(event)
            }
        }
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120))
                guard !Task.isCancelled else { break }
                _ = await self?.syncNow()
            }
        }
        _ = await syncNow()
    }

    public func stop() async {
        running = false
        eventTask?.cancel(); eventTask = nil
        timerTask?.cancel(); timerTask = nil
        debounceTask?.cancel(); debounceTask = nil
        // Cancelling only the schedulers leaves an in-flight sync writing notes after stop; the
        // vault writers check for cancellation, so the sync unwinds at its next write.
        if let sync = activeSync {
            sync.cancel()
            _ = await sync.value
        }
        activeSync = nil
    }

    public func syncNow() async -> ObsidianSyncReport {
        if let activeSync { return await activeSync.value }
        let task = Task { [weak self] in
            guard let self else { return ObsidianSyncReport(errors: ["Sync service was released."]) }
            return await self.performSync()
        }
        activeSync = task
        let report = await task.value
        activeSync = nil
        completedSyncCount += 1
        return report
    }

    func processEventForTesting(_ event: ObsidianVaultEvent) { receive(event) }
    func syncCountForTesting() -> Int { completedSyncCount }

    private func receive(_ event: ObsidianVaultEvent) {
        let now = Date()
        ownWrites = ownWrites.filter { now.timeIntervalSince($0.value) < 8 }
        if case .event(let envelope) = event {
            if envelope.origin == .bridge { return }
            if let stamp = ownWrites[envelope.path], now.timeIntervalSince(stamp) < 8 { return }
            if let old = envelope.oldPath, let stamp = ownWrites[old], now.timeIntervalSince(stamp) < 8 {
                return
            }
        }
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            _ = await self?.syncNow()
        }
    }

    private func performSync() async -> ObsidianSyncReport {
        var report = MutableReport()
        do {
            let base = try loadBase()
            let baseByUID = Dictionary(uniqueKeysWithValues: base.entities.map { ($0.uid, $0) })
            baseFileToUID = Dictionary(
                base.entities.map { (Self.fileKey($0.sanitizedFile), $0.uid) },
                uniquingKeysWith: { first, _ in first })
            var records = try await loadGraph()
            var vaultNotes = try await loadVault(report: &report)
            var exportedUIDs = Set(base.entities.filter(\.exported).map(\.uid))
            var deferredNeighborExports: Set<String> = []

            // Brand-new Obsidian notes need entity shells first. This makes relation target
            // validation independent of note enumeration order without ever invoking auto-create.
            var precreatedUIDs: Set<UUID> = []
            for vault in vaultNotes.values where baseByUID[vault.note.uid] == nil {
                let key = Self.nameKey(vault.note.name)
                guard records[key] == nil else { continue }
                let add = try await graph.add(KnowledgeAddRequest(entities: [
                    KnowledgeEntityUpsert(name: vault.note.name, type: vault.note.type),
                ]), sessionID: nil)
                if add.createdEntities.isEmpty && add.existingEntities.isEmpty {
                    report.errors.append("Could not create entity for Obsidian note \(vault.path).")
                } else {
                    precreatedUIDs.insert(vault.note.uid)
                }
            }
            if !precreatedUIDs.isEmpty { records = try await loadGraph() }

            var uidForGraphKey = matchGraphIdentities(records: records, base: base)
            for vault in vaultNotes.values where uidForGraphKey[Self.nameKey(vault.note.name)] == nil {
                if baseByUID[vault.note.uid] == nil || precreatedUIDs.contains(vault.note.uid) {
                    uidForGraphKey[Self.nameKey(vault.note.name)] = vault.note.uid
                }
            }
            for key in records.keys where uidForGraphKey[key] == nil {
                uidForGraphKey[key] = UUID()
            }

            var allNames = records.values.map(\.name) + vaultNotes.values.map { $0.note.name }
            allNames = Array(Set(allNames))
            let preferred = Dictionary(uniqueKeysWithValues: base.entities.map {
                ($0.name, $0.sanitizedFile)
            })
            var filenames = ObsidianKnowledgeMarkdown.filenames(for: allNames, preserving: preferred)
            var targetNames = targetNameMap(
                records: records, vaultNotes: vaultNotes, filenames: filenames)

            let allUIDs = Set(baseByUID.keys)
                .union(vaultNotes.keys)
                .union(uidForGraphKey.values)
            for uid in allUIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                // A note that could not be read or parsed carries no intent. It is absent from
                // `vaultNotes`, so without this it would look exactly like a user deletion and the
                // graph entity would be deleted outright.
                if report.skippedUIDs.contains(uid) { continue }
                let baseEntity = baseByUID[uid]
                let graphPair = records.first { uidForGraphKey[$0.key] == uid }
                let record = graphPair?.value
                let graphKey = graphPair?.key
                let vault = vaultNotes[uid]

                if baseEntity != nil, record == nil, let vault {
                    try await archiveDeleted(vault, report: &report)
                    report.conflicts.append(ObsidianSyncConflict(
                        entity: baseEntity!.name,
                        resolution: "Nucleic deletion preserved the Obsidian note under Conflicts/Deleted"))
                    vaultNotes.removeValue(forKey: uid)
                    continue
                }
                if let baseEntity, let record, vault == nil {
                    let graphUnchanged = Self.sameDate(record.updatedAt, baseEntity.graphUpdatedAt)
                        && record.name == baseEntity.name
                    if baseEntity.exported && graphUnchanged {
                        let edit = try await graph.edit(KnowledgeEditRequest(operations: [
                            .deleteEntity(name: record.name),
                        ]), sessionID: nil)
                        if consumeEdit(edit, context: "delete entity \(record.name)", report: &report) {
                            deferredNeighborExports.formUnion(record.relations.map(\.neighborName))
                            report.entitiesImported += 1
                            records.removeValue(forKey: graphKey!)
                        }
                    } else {
                        report.errors.append(
                            "Obsidian deletion of \(record.name) was ambiguous; Nucleic data was re-exported.")
                        try await export(
                            record, uid: uid, oldPath: nil, records: records,
                            filenames: filenames, report: &report)
                        exportedUIDs.insert(uid)
                    }
                    continue
                }
                guard var currentRecord = record else { continue }
                guard let currentGraphKey = graphKey else { continue }

                if precreatedUIDs.contains(uid) {
                    guard let vault else { continue }
                    report.entitiesImported += 1
                    let imported = try await importNote(
                        vault.note, into: currentRecord, records: records,
                        targetNames: targetNames, report: &report)
                    deferredNeighborExports.formUnion(imported.affectedNeighborNames)
                    report.observationChanges += imported.observationChanges
                    currentRecord = try await requireRecord(imported.resultingName)
                    records.removeValue(forKey: currentGraphKey)
                    let newKey = Self.nameKey(currentRecord.name)
                    records[newKey] = currentRecord
                    uidForGraphKey.removeValue(forKey: currentGraphKey)
                    uidForGraphKey[newKey] = uid
                    filenames = ObsidianKnowledgeMarkdown.filenames(
                        for: records.values.map(\.name), preserving: preferred)
                    targetNames = targetNameMap(records: records, vaultNotes: vaultNotes, filenames: filenames)
                    try await export(
                        currentRecord, uid: uid, oldPath: vault.path, records: records,
                        filenames: filenames, report: &report)
                    exportedUIDs.insert(uid)
                    continue
                }

                guard let vault else {
                    try await export(
                        currentRecord, uid: uid, oldPath: nil, records: records,
                        filenames: filenames, report: &report)
                    exportedUIDs.insert(uid)
                    continue
                }

                let graphChanged = baseEntity.map {
                    !Self.sameDate(currentRecord.updatedAt, $0.graphUpdatedAt)
                        || currentRecord.name != $0.name
                } ?? !semanticMatch(vault.note, record: currentRecord, targetNames: targetNames)
                let vaultChanged = baseEntity.map {
                    vault.contentHash != $0.contentHash
                        || vault.filename != $0.sanitizedFile
                } ?? !semanticMatch(vault.note, record: currentRecord, targetNames: targetNames)

                // The prior run may have applied both sides and crashed before the atomic base
                // rename. Stable ids make that state recognizable: accept the already-converged
                // semantics instead of manufacturing a conflict or duplicating an add.
                let alreadyConverged = graphChanged && vaultChanged
                    && semanticMatch(vault.note, record: currentRecord, targetNames: targetNames)
                if alreadyConverged {
                    continue
                } else if graphChanged && vaultChanged {
                    if vault.mtime > currentRecord.updatedAt {
                        let loser = render(currentRecord, uid: uid, records: records, filenames: filenames)
                        try await writeConflict(name: currentRecord.name, content: loser, report: &report)
                        let imported = try await importNote(
                            vault.note, into: currentRecord, records: records,
                            targetNames: targetNames, report: &report)
                        deferredNeighborExports.formUnion(imported.affectedNeighborNames)
                        if imported.entityChanged { report.entitiesImported += 1 }
                        report.observationChanges += imported.observationChanges
                        currentRecord = try await requireRecord(imported.resultingName)
                        records.removeValue(forKey: currentGraphKey)
                        let newKey = Self.nameKey(currentRecord.name)
                        records[newKey] = currentRecord
                        uidForGraphKey.removeValue(forKey: currentGraphKey)
                        uidForGraphKey[newKey] = uid
                        filenames = ObsidianKnowledgeMarkdown.filenames(
                            for: records.values.map(\.name), preserving: preferred)
                        try await export(
                            currentRecord, uid: uid, oldPath: vault.path, records: records,
                            filenames: filenames, report: &report)
                        exportedUIDs.insert(uid)
                        report.conflicts.append(ObsidianSyncConflict(
                            entity: currentRecord.name, resolution: "Obsidian won (newer note mtime)"))
                    } else {
                        try await writeConflict(
                            name: currentRecord.name, content: vault.content, report: &report)
                        try await export(
                            currentRecord, uid: uid, oldPath: vault.path, records: records,
                            filenames: filenames, report: &report)
                        exportedUIDs.insert(uid)
                        report.conflicts.append(ObsidianSyncConflict(
                            entity: currentRecord.name, resolution: "Nucleic won (newer entity update)"))
                    }
                } else if vaultChanged {
                    let imported = try await importNote(
                        vault.note, into: currentRecord, records: records,
                        targetNames: targetNames, report: &report)
                    deferredNeighborExports.formUnion(imported.affectedNeighborNames)
                    if imported.entityChanged { report.entitiesImported += 1 }
                    report.observationChanges += imported.observationChanges
                    currentRecord = try await requireRecord(imported.resultingName)
                    records.removeValue(forKey: currentGraphKey)
                    let newKey = Self.nameKey(currentRecord.name)
                    records[newKey] = currentRecord
                    uidForGraphKey.removeValue(forKey: currentGraphKey)
                    uidForGraphKey[newKey] = uid
                    filenames = ObsidianKnowledgeMarkdown.filenames(
                        for: records.values.map(\.name), preserving: preferred)
                    try await export(
                        currentRecord, uid: uid, oldPath: vault.path, records: records,
                        filenames: filenames, report: &report)
                    exportedUIDs.insert(uid)
                } else if graphChanged {
                    try await export(
                        currentRecord, uid: uid, oldPath: vault.path, records: records,
                        filenames: filenames, report: &report)
                    exportedUIDs.insert(uid)
                }
            }

            records = try await loadGraph()
            // Preserve identity changes made above, then infer any identities introduced by edits.
            for key in records.keys where uidForGraphKey[key] == nil {
                uidForGraphKey[key] = vaultNotes.values.first(where: {
                    Self.nameKey($0.note.name) == key
                })?.note.uid ?? UUID()
            }
            filenames = ObsidianKnowledgeMarkdown.filenames(
                for: records.values.map(\.name), preserving: preferred)

            // A rename changes wikilink filenames in every adjacent note even when that neighbor's
            // own graph timestamp did not move. Imported relation edits can likewise touch a note
            // already visited earlier in this UID-ordered pass, so close those dependency edges
            // after all mutations have settled.
            for record in records.values {
                let mappingChanged = record.relations.contains { relation in
                    let neighborKey = Self.nameKey(relation.neighborName)
                    guard let neighborUID = uidForGraphKey[neighborKey],
                          let prior = baseByUID[neighborUID],
                          let current = records[neighborKey],
                          let currentFile = filenames[current.name]
                    else { return false }
                    return prior.sanitizedFile != currentFile
                }
                if mappingChanged { deferredNeighborExports.insert(record.name) }
            }
            if !deferredNeighborExports.isEmpty {
                let settledVault = try await loadVault(report: &report)
                for name in deferredNeighborExports.sorted(by: {
                    Self.nameKey($0) < Self.nameKey($1)
                }) {
                    guard let record = records[Self.nameKey(name)],
                          let uid = uidForGraphKey[Self.nameKey(record.name)],
                          !report.skippedUIDs.contains(uid)
                    else { continue }
                    let desired = render(record, uid: uid, records: records, filenames: filenames)
                    let desiredHash = ObsidianContentHash.etag(Data(desired.utf8))
                    let existing = settledVault[uid]
                    guard existing?.contentHash != desiredHash else { continue }
                    try await export(
                        record, uid: uid, oldPath: existing?.path, records: records,
                        filenames: filenames, report: &report)
                    exportedUIDs.insert(uid)
                }
            }
            try await writeIndex(records: records, filenames: filenames, report: &report)

            // The base advances for every entity that synced cleanly. Gating the whole snapshot on
            // an empty error list let a single malformed note freeze it for the entire vault:
            // every entity then compared as changed on both sides, forever, writing a fresh
            // conflict copy each pass. Entities that failed are held back individually instead.
            let finalVault = try await loadVault(report: &report)
            let finalBase = makeBase(
                records: records, uidForGraphKey: uidForGraphKey,
                filenames: filenames, vaultNotes: finalVault,
                exportedUIDs: exportedUIDs, skipped: report.skippedUIDs, previous: baseByUID)
            try saveBase(finalBase)
        } catch {
            report.errors.append(error.localizedDescription)
        }
        return report.value
    }

    private func loadGraph() async throws -> [String: KnowledgeEntityRecord] {
        let snapshot = try await graph.graphSnapshot(limit: Int.max)
        var records: [String: KnowledgeEntityRecord] = [:]
        for node in snapshot.nodes {
            guard let record = try await graph.entityRecord(name: node.name) else {
                throw SyncError("Graph snapshot entity disappeared during sync: \(node.name)")
            }
            records[Self.nameKey(record.name)] = record
        }
        return records
    }

    private func loadVault(report: inout MutableReport) async throws -> [UUID: VaultNote] {
        let reply = await manager.list(ObsidianListRequest(
            vaultID: vaultID, kind: .notes, path: folder, recursive: true))
        let value: JSONValue
        switch reply {
        case .result(let result): value = result
        case .failed(let message) where message.localizedCaseInsensitiveContains("not found")
            || message.localizedCaseInsensitiveContains("no vault item")
            || message.localizedCaseInsensitiveContains("not a folder"):
            return [:]
        case .failed(let message), .denied(let message): throw SyncError(message)
        }
        let entries = value.arrayValue ?? value["entries"]?.arrayValue ?? []
        var notes: [UUID: VaultNote] = [:]
        for entry in entries {
            guard let path = entry["path"]?.stringValue, path.lowercased().hasSuffix(".md"),
                  !isExcluded(path), path != Self.join(folder, "_Index.md")
            else { continue }
            let readReply = await manager.read(ObsidianReadRequest(vaultID: vaultID, path: path))
            let read: JSONValue
            switch readReply {
            case .result(let result): read = result
            case .failed(let message), .denied(let message):
                report.errors.append("Read \(path): \(message)")
                skip(path: path, content: nil, report: &report); continue
            }
            guard let content = read["content"]?.stringValue else {
                report.errors.append("Read \(path): response omitted UTF-8 content.")
                skip(path: path, content: nil, report: &report); continue
            }
            guard content.contains("nucleic_uid:") else { continue }
            do {
                let parsed = try ObsidianKnowledgeMarkdown.parse(content)
                let rawMtime = read["mtime"]?.numberValue ?? entry["mtime"]?.numberValue
                guard let rawMtime else {
                    report.errors.append("Read \(path): response omitted mtime.")
                    skip(path: path, content: content, report: &report); continue
                }
                let mtime = Date(timeIntervalSince1970: rawMtime / 1_000)
                let filename = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                let vault = VaultNote(
                    path: path, filename: filename, content: content,
                    contentHash: ObsidianContentHash.etag(Data(content.utf8)), mtime: mtime,
                    note: parsed)
                if notes[parsed.uid] != nil {
                    // Two notes claim one identity; neither can be trusted to represent it.
                    report.errors.append("Duplicate nucleic_uid \(parsed.uid) in \(path).")
                    report.skippedUIDs.insert(parsed.uid)
                } else {
                    notes[parsed.uid] = vault
                    if parsed.extraFrontmatter.isEmpty {
                        preservedFrontmatter.removeValue(forKey: parsed.uid)
                    } else {
                        preservedFrontmatter[parsed.uid] = parsed.extraFrontmatter
                    }
                }
            } catch {
                report.errors.append("Parse \(path): \(error.localizedDescription)")
                skip(path: path, content: content, report: &report)
            }
        }
        // A note that is gone should not leave its frontmatter behind to be resurrected onto a
        // later note that happens to reuse the uid.
        preservedFrontmatter = preservedFrontmatter.filter { notes[$0.key] != nil }
        return notes
    }

    /// Marks the entity behind an unusable note as untouchable for this run. The uid comes from the
    /// note itself when it could be read at all, and otherwise from the base snapshot's filename
    /// mapping, so even an unreadable file protects the entity it belongs to.
    private func skip(path: String, content: String?, report: inout MutableReport) {
        if let content, let range = content.range(
            of: #"(?m)^nucleic_uid:[ \t]*([0-9a-fA-F-]{36})"#, options: .regularExpression),
           let uuidRange = content[range].range(
            of: #"[0-9a-fA-F-]{36}"#, options: .regularExpression),
           let uid = UUID(uuidString: String(content[range][uuidRange]))
        {
            report.skippedUIDs.insert(uid)
            return
        }
        let filename = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        if let uid = baseFileToUID[Self.fileKey(filename)] { report.skippedUIDs.insert(uid) }
    }

    private func matchGraphIdentities(
        records: [String: KnowledgeEntityRecord], base: BaseSnapshot
    ) -> [String: UUID] {
        var result: [String: UUID] = [:]
        var unmatchedBase = base.entities
        for (key, record) in records {
            if let index = unmatchedBase.firstIndex(where: { Self.nameKey($0.name) == key }) {
                result[key] = unmatchedBase.remove(at: index).uid
            } else {
                _ = record
            }
        }
        for (key, record) in records where result[key] == nil {
            let ids = Set(record.observations.map(\.id))
            let candidates = unmatchedBase.filter { !ids.isDisjoint(with: $0.observationIDs) }
            if candidates.count == 1, let candidate = candidates.first {
                result[key] = candidate.uid
                unmatchedBase.removeAll { $0.uid == candidate.uid }
                continue
            }
            let created = unmatchedBase.filter {
                guard let date = $0.graphCreatedAt else { return false }
                return Self.sameDate(date, record.createdAt)
            }
            if created.count == 1, let candidate = created.first {
                result[key] = candidate.uid
                unmatchedBase.removeAll { $0.uid == candidate.uid }
            }
        }
        return result
    }

    private func importNote(
        _ note: ObsidianKnowledgeNote, into original: KnowledgeEntityRecord,
        records: [String: KnowledgeEntityRecord], targetNames: [String: String],
        report: inout MutableReport
    ) async throws -> ImportResult {
        var result = ImportResult(resultingName: original.name)
        var record = original
        if note.name != record.name {
            result.affectedNeighborNames.formUnion(record.relations.map(\.neighborName))
            let edit = try await graph.edit(KnowledgeEditRequest(operations: [
                .renameEntity(name: record.name, newName: note.name),
            ]), sessionID: nil)
            guard consumeEdit(edit, context: "rename \(record.name)", report: &report) else {
                return result
            }
            result.entityChanged = true
            result.resultingName = note.name
            record = try await requireRecord(note.name)
        }

        var operations: [KnowledgeEditOperation] = []
        if note.type != record.type { operations.append(.setEntityType(name: record.name, type: note.type)) }

        let existingObservations = Dictionary(uniqueKeysWithValues: record.observations.map { ($0.id, $0) })
        var seenIDs: Set<Int64> = []
        var newObservationTexts: [String] = []
        for observation in note.observations {
            guard let id = observation.id else {
                newObservationTexts.append(observation.text)
                continue
            }
            guard seenIDs.insert(id).inserted else {
                report.errors.append("Entity \(note.name) repeats observation id \(id).")
                continue
            }
            guard let existing = existingObservations[id] else {
                report.errors.append("Entity \(note.name) references unknown observation id \(id).")
                continue
            }
            if ObsidianKnowledgeMarkdown.flatten(existing.text) != observation.text {
                operations.append(.updateObservation(id: id, text: observation.text))
            }
        }
        for observation in record.observations where !seenIDs.contains(observation.id) {
            operations.append(.deleteObservation(id: observation.id))
        }

        // Edges compare on the *rendered* type, because that is the only form a note can carry
        // back; the raw graph type rides along so a deletion names the edge the graph holds.
        let outgoing = record.relations.filter { $0.direction == .outgoing }.map {
            (key: RelationKey(
                type: ObsidianKnowledgeMarkdown.relationType($0.type),
                target: Self.nameKey($0.neighborName)), rawType: $0.type)
        }
        let outgoingKeys = Set(outgoing.map(\.key))
        var desiredRelations: Set<RelationKey> = []
        var unresolvedTarget = false
        for relation in note.relations {
            guard let target = targetNames[Self.fileKey(relation.targetFile)],
                  records[Self.nameKey(target)] != nil || Self.nameKey(target) == Self.nameKey(note.name)
            else {
                // Refused as an addition — and it also disqualifies the deletion sweep below,
                // because a note Nucleic could not fully resolve is not a complete statement of
                // this entity's edges, and an edge missing from it is not evidence of removal.
                report.errors.append(
                    "Entity \(note.name) relation target [[\(relation.targetFile)]] is unresolved; refused.")
                unresolvedTarget = true
                continue
            }
            desiredRelations.insert(RelationKey(
                type: ObsidianKnowledgeMarkdown.relationType(relation.type),
                target: Self.nameKey(target)))
        }
        if unresolvedTarget {
            report.errors.append(
                "Entity \(note.name) kept its existing relations: the note has unresolved targets.")
        } else {
            for current in outgoing where !desiredRelations.contains(current.key) {
                guard !current.key.type.isEmpty else {
                    // The type renders to nothing, so `parseRelation` refuses the line and
                    // `export`'s round-trip guard refuses to write the note at all: this edge can
                    // never appear in *any* note. Its absence is a limit of the note format, not a
                    // statement of user intent, so reading it as a deletion destroys a live edge
                    // silently — the same reasoning that keeps edges with unresolved targets.
                    let neighbor = records[current.key.target]?.name ?? current.key.target
                    report.errors.append(
                        "Entity \(note.name) kept its relation to \(neighbor): "
                            + "relation type is not representable in a note; kept.")
                    continue
                }
                guard let target = records[current.key.target]?.name else {
                    // The edge is in the graph but its neighbor is not in this snapshot, so
                    // "absent from the note" cannot be told apart from "never rendered".
                    report.errors.append(
                        "Entity \(note.name) kept its relation to \(current.key.target): neighbor not loaded.")
                    continue
                }
                result.affectedNeighborNames.insert(target)
                operations.append(.deleteRelation(from: record.name, to: target, type: current.rawType))
            }
        }

        let existingAnchors = Set(record.anchors.map {
            ObsidianKnowledgeAnchor(path: $0.path, detail: $0.detail)
        })
        let desiredAnchors = Set(note.anchors)
        for anchor in existingAnchors.subtracting(desiredAnchors) {
            operations.append(.removeAnchor(entity: record.name, path: anchor.path))
        }
        // Detail changes require remove + add because addAnchor is path-idempotent.
        for anchor in desiredAnchors.subtracting(existingAnchors) {
            if record.anchors.contains(where: { $0.path == anchor.path }) {
                operations.append(.removeAnchor(entity: record.name, path: anchor.path))
            }
            operations.append(.addAnchor(entity: record.name, path: anchor.path, detail: anchor.detail))
        }

        if !operations.isEmpty {
            let edit = try await graph.edit(KnowledgeEditRequest(operations: operations), sessionID: nil)
            let applied = consumeEdits(edit, operations: operations, entity: note.name, report: &report)
            result.entityChanged = result.entityChanged || applied.changed
            result.observationChanges += applied.observationChanges
        }
        if !newObservationTexts.isEmpty {
            let add = try await graph.add(KnowledgeAddRequest(entities: [
                KnowledgeEntityUpsert(name: result.resultingName, observations: newObservationTexts),
            ]), sessionID: nil)
            result.entityChanged = true
            result.observationChanges += add.addedObservations
        }

        let additions = desiredRelations.subtracting(outgoingKeys)
        if !additions.isEmpty {
            let latest = try await loadGraph()
            var upserts: [KnowledgeRelationUpsert] = []
            for relation in additions {
                guard let target = latest[relation.target]?.name else {
                    report.errors.append("Entity \(note.name) relation target disappeared; refused.")
                    continue
                }
                upserts.append(KnowledgeRelationUpsert(
                    from: result.resultingName, to: target, type: relation.type))
                result.affectedNeighborNames.insert(target)
            }
            if !upserts.isEmpty {
                let add = try await graph.add(KnowledgeAddRequest(relations: upserts), sessionID: nil)
                if !add.autoCreatedEntities.isEmpty {
                    report.errors.append(
                        "Relation import unexpectedly auto-created: \(add.autoCreatedEntities.joined(separator: ", ")).")
                }
                result.entityChanged = true
            }
        }
        return result
    }

    private struct RelationKey: Hashable { let type: String; let target: String }

    private func semanticMatch(
        _ note: ObsidianKnowledgeNote, record: KnowledgeEntityRecord,
        targetNames: [String: String]
    ) -> Bool {
        guard note.name == record.name, note.type == record.type else { return false }
        let existing = Dictionary(uniqueKeysWithValues: record.observations.map { ($0.id, $0) })
        guard note.observations.allSatisfy({ observation in
            guard let id = observation.id, let old = existing[id] else { return false }
            return ObsidianKnowledgeMarkdown.flatten(old.text) == observation.text
        }), Set(note.observations.compactMap(\.id)) == Set(existing.keys) else { return false }
        // An unresolved wikilink used to `compactMap` away, so a note whose target Nucleic could
        // not resolve looked *equal* to a graph that still held the edge. Bail instead: the
        // entity is then compared the long way, which keeps rather than deletes the edge.
        var noteRelations: Set<RelationKey> = []
        for relation in note.relations {
            guard let target = targetNames[Self.fileKey(relation.targetFile)] else { return false }
            noteRelations.insert(RelationKey(
                type: ObsidianKnowledgeMarkdown.relationType(relation.type),
                target: Self.nameKey(target)))
        }
        let graphRelations = Set(record.relations.filter { $0.direction == .outgoing }.map {
            RelationKey(
                type: ObsidianKnowledgeMarkdown.relationType($0.type),
                target: Self.nameKey($0.neighborName))
        })
        let graphAnchors = Set(record.anchors.map {
            ObsidianKnowledgeAnchor(path: $0.path, detail: $0.detail)
        })
        return noteRelations == graphRelations && Set(note.anchors) == graphAnchors
    }

    /// Builds an entity's note. A relation whose neighbor has no allocated filename falls back to
    /// the sanitized neighbor name — which `targetNameMap` also resolves — instead of being
    /// dropped: an edge silently missing from a note is read back as a user deletion and removed
    /// from the graph, so a partially loaded neighbour must never cost the graph an edge.
    private func noteFor(
        _ record: KnowledgeEntityRecord, uid: UUID, filenames: [String: String]
    ) -> (note: ObsidianKnowledgeNote, incoming: [ObsidianKnowledgeRelation]) {
        func targetFile(_ neighbor: String) -> String {
            filenames[neighbor] ?? ObsidianKnowledgeMarkdown.sanitize(neighbor)
        }
        let outgoing = record.relations.filter { $0.direction == .outgoing }.map {
            ObsidianKnowledgeRelation(type: $0.type, targetFile: targetFile($0.neighborName))
        }
        let incoming = record.relations.filter { $0.direction == .incoming }.map {
            ObsidianKnowledgeRelation(type: $0.type, targetFile: targetFile($0.neighborName))
        }
        let note = ObsidianKnowledgeNote(
            uid: uid, name: record.name, type: record.type, createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            observations: record.observations.map {
                ObsidianKnowledgeObservation(id: $0.id, text: $0.text)
            },
            relations: outgoing,
            anchors: record.anchors.map {
                ObsidianKnowledgeAnchor(path: $0.path, detail: $0.detail)
            },
            extraFrontmatter: preservedFrontmatter[uid] ?? [])
        return (note, incoming)
    }

    private func render(
        _ record: KnowledgeEntityRecord, uid: UUID,
        records: [String: KnowledgeEntityRecord], filenames: [String: String]
    ) -> String {
        _ = records
        let built = noteFor(record, uid: uid, filenames: filenames)
        return ObsidianKnowledgeMarkdown.render(built.note, incoming: built.incoming)
    }

    private func export(
        _ record: KnowledgeEntityRecord, uid: UUID, oldPath: String?,
        records: [String: KnowledgeEntityRecord], filenames: [String: String],
        report: inout MutableReport
    ) async throws {
        guard let filename = filenames[record.name] else {
            throw SyncError("No filename allocated for \(record.name).")
        }
        _ = records
        let path = Self.join(folder, "\(filename).md")
        let built = noteFor(record, uid: uid, filenames: filenames)
        let content = ObsidianKnowledgeMarkdown.render(built.note, incoming: built.incoming)
        // Writing a note the parser cannot read back would strand this entity: the next run finds
        // no note for it, reads that as a user deletion, and can remove it from the graph. Refuse
        // instead, and mark it skipped so the base snapshot keeps its last good row.
        guard ObsidianKnowledgeMarkdown.roundTrips(built.note, rendered: content) else {
            report.errors.append(
                "Entity \(record.name) does not survive a note round-trip; not exported.")
            report.skippedUIDs.insert(uid)
            return
        }
        // A write that cannot land — `ENAMETOOLONG` from an over-long name, a full disk, a
        // read-only vault — used to unwind `performSync` before it reached `saveBase`, which meant
        // one un-writable entity froze the base snapshot for the *whole* vault on every run. Hold
        // back just this entity, exactly as an unreadable note is held back, so the rest advances.
        do {
            try await writeVault(path: path, content: content)
            report.entitiesExported += 1
            if let oldPath, oldPath != path {
                try await deleteVault(path: oldPath)
            }
        } catch {
            // Cancellation is not an entity-level failure: `stop()` wants the sync to unwind.
            if Task.isCancelled { throw error }
            report.errors.append(
                "Entity \(record.name) could not be written to the vault: \(error.localizedDescription)")
            report.skippedUIDs.insert(uid)
        }
    }

    private func archiveDeleted(_ vault: VaultNote, report: inout MutableReport) async throws {
        let destination = Self.join(
            folder, "Conflicts/Deleted/\(vault.filename) \(Self.fileTimestamp()).md")
        if await moveVault(from: vault.path, to: destination) { return }
        try await writeVault(path: destination, content: vault.content)
        try await deleteVault(path: vault.path)
        _ = report
    }

    /// Archives a losing revision. Conflict copies are capped per entity per hour, and identical
    /// content is never archived twice: a conflict that repeats every cycle is a symptom of a
    /// stuck comparison, and unbounded copies would grow the vault without end while burying the
    /// one copy the user actually needs to look at.
    private func writeConflict(
        name: String, content: String, report: inout MutableReport
    ) async throws {
        let key = Self.nameKey(name)
        let hash = ObsidianContentHash.etag(Data(content.utf8))
        let now = Date()
        var history = (conflictHistory[key] ?? []).filter {
            now.timeIntervalSince($0.at) < Self.conflictWindow
        }
        if history.contains(where: { $0.hash == hash }) {
            conflictHistory[key] = history
            return
        }
        guard history.count < Self.conflictLimit else {
            conflictHistory[key] = history
            report.errors.append(
                "Entity \(name) hit the conflict-copy limit (\(Self.conflictLimit)/hour); revision not archived.")
            return
        }
        let filename = "\(ObsidianKnowledgeMarkdown.sanitize(name)) \(Self.fileTimestamp()) \(UUID().uuidString.prefix(8)).md"
        try await writeVault(path: Self.join(folder, "Conflicts/\(filename)"), content: content)
        history.append((hash: hash, at: now))
        conflictHistory[key] = history
    }

    private func writeIndex(
        records: [String: KnowledgeEntityRecord], filenames: [String: String],
        report: inout MutableReport
    ) async throws {
        let entries = records.values.compactMap { record -> (String, String, String)? in
            guard let filename = filenames[record.name] else { return nil }
            return (record.name, filename, record.type)
        }
        let content = ObsidianKnowledgeMarkdown.renderIndex(entries.map {
            (name: $0.0, filename: $0.1, type: $0.2)
        })
        do { try await writeVault(path: Self.join(folder, "_Index.md"), content: content) }
        catch { report.errors.append("Write index: \(error.localizedDescription)") }
    }

    /// `stop()` cancels an in-flight sync, but cancellation is cooperative: without this the sync
    /// would keep writing notes after the vault was disconnected.
    private func checkNotCancelled() throws {
        guard !Task.isCancelled else { throw SyncError("Sync cancelled.") }
    }

    private func writeVault(path: String, content: String) async throws {
        try checkNotCancelled()
        ownWrites[path] = Date()
        let reply = await manager.write(ObsidianWriteRequest(
            vaultID: vaultID, path: path, content: content, mode: .overwrite,
            createDirs: true))
        switch reply {
        case .ran: return
        case .failed(let message), .denied(let message): throw SyncError("Write \(path): \(message)")
        }
    }

    private func deleteVault(path: String) async throws {
        try checkNotCancelled()
        ownWrites[path] = Date()
        let reply = await manager.delete(ObsidianDeleteRequest(
            vaultID: vaultID, path: path, permanent: false))
        switch reply {
        case .ran: return
        case .failed(let message), .denied(let message): throw SyncError("Delete \(path): \(message)")
        }
    }

    private func moveVault(from: String, to: String) async -> Bool {
        guard !Task.isCancelled else { return false }
        ownWrites[from] = Date(); ownWrites[to] = Date()
        let reply = await manager.move(ObsidianMoveRequest(
            vaultID: vaultID, from: from, to: to))
        if case .ran = reply { return true }
        return false
    }

    private func targetNameMap(
        records: [String: KnowledgeEntityRecord], vaultNotes: [UUID: VaultNote],
        filenames: [String: String]
    ) -> [String: String] {
        var result: [String: String] = [:]
        // The fallback filename `noteFor` uses when a neighbour has no allocation must resolve, or
        // the edge it renders would come back unresolved on the next import. Sorting by name and
        // refusing to clobber keeps the mapping deterministic and lets a real allocation win.
        for record in records.values.sorted(by: { Self.nameKey($0.name) < Self.nameKey($1.name) }) {
            let fallback = Self.fileKey(ObsidianKnowledgeMarkdown.sanitize(record.name))
            if result[fallback] == nil { result[fallback] = record.name }
        }
        for record in records.values {
            if let filename = filenames[record.name] { result[Self.fileKey(filename)] = record.name }
        }
        for vault in vaultNotes.values {
            result[Self.fileKey(vault.filename)] = vault.note.name
        }
        return result
    }

    private func consumeEdit(
        _ edit: KnowledgeEditResult, context: String, report: inout MutableReport
    ) -> Bool {
        guard edit.outcomes.count == 1 else {
            report.errors.append("\(context): graph returned \(edit.outcomes.count) outcomes.")
            return false
        }
        switch edit.outcomes[0] {
        case .applied: return true
        case .failed(let reason): report.errors.append("\(context): \(reason)"); return false
        }
    }

    private func consumeEdits(
        _ edit: KnowledgeEditResult, operations: [KnowledgeEditOperation], entity: String,
        report: inout MutableReport
    ) -> (changed: Bool, observationChanges: Int) {
        if edit.outcomes.count != operations.count {
            report.errors.append(
                "Edit \(entity): requested \(operations.count) operations, received \(edit.outcomes.count) outcomes.")
        }
        var changed = false, observationChanges = 0
        for (index, operation) in operations.enumerated() {
            guard edit.outcomes.indices.contains(index) else { continue }
            switch edit.outcomes[index] {
            case .applied:
                changed = true
                switch operation {
                case .updateObservation, .deleteObservation: observationChanges += 1
                default: break
                }
            case .failed(let reason):
                report.errors.append("Edit \(entity) operation \(index + 1): \(reason)")
            }
        }
        return (changed, observationChanges)
    }

    private func requireRecord(_ name: String) async throws -> KnowledgeEntityRecord {
        guard let record = try await graph.entityRecord(name: name) else {
            throw SyncError("Entity disappeared after import: \(name)")
        }
        return record
    }

    /// Builds the snapshot the next run compares against. `skipped` entities were not synced this
    /// run — their note was unreadable, unparseable or unrenderable — so their previous row is
    /// carried forward verbatim: advancing it would record a state that never happened, and
    /// dropping it would make the entity look newly created (or newly deleted) on the next pass.
    private func makeBase(
        records: [String: KnowledgeEntityRecord], uidForGraphKey: [String: UUID],
        filenames: [String: String], vaultNotes: [UUID: VaultNote],
        exportedUIDs: Set<UUID>, skipped: Set<UUID>, previous: [UUID: BaseEntity]
    ) -> BaseSnapshot {
        var entities = records.compactMap { key, record -> BaseEntity? in
            guard let uid = uidForGraphKey[key], !skipped.contains(uid),
                  let filename = filenames[record.name], let vault = vaultNotes[uid]
            else { return nil }
            return BaseEntity(
                uid: uid, name: record.name, sanitizedFile: filename,
                contentHash: vault.contentHash, graphCreatedAt: record.createdAt,
                graphUpdatedAt: record.updatedAt, noteMtime: vault.mtime,
                observationIDs: record.observations.map(\.id),
                exported: exportedUIDs.contains(uid))
        }
        for uid in skipped {
            if let carried = previous[uid] { entities.append(carried) }
        }
        entities.sort { Self.nameKey($0.name) < Self.nameKey($1.name) }
        return BaseSnapshot(entities: entities)
    }

    private func loadBase() throws -> BaseSnapshot {
        guard FileManager.default.fileExists(atPath: stateURL.path) else { return BaseSnapshot() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(BaseSnapshot.self, from: Data(contentsOf: stateURL))
    }

    private func saveBase(_ snapshot: BaseSnapshot) throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let data = try encoder.encode(snapshot)
        let temporary = stateDirectory.appendingPathComponent(".\(stateURL.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        guard rename(temporary.path, stateURL.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func isExcluded(_ path: String) -> Bool {
        let prefix = Self.join(folder, "Conflicts")
        return path == prefix || path.hasPrefix(prefix + "/")
    }

    private static func cleanFolder(_ folder: String) -> String {
        folder.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/").filter { $0 != "." && $0 != ".." }
            .joined(separator: "/")
    }

    private static func join(_ lhs: String, _ rhs: String) -> String {
        lhs.isEmpty ? rhs : "\(lhs)/\(rhs)"
    }

    private static func nameKey(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.folding(
            options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func fileKey(_ value: String) -> String {
        var filename = URL(fileURLWithPath: value).lastPathComponent
        if filename.lowercased().hasSuffix(".md") { filename = String(filename.dropLast(3)) }
        return nameKey(filename)
    }

    private static func sameDate(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) < 0.001
    }

    private static func fileTimestamp(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date).replacingOccurrences(of: ":", with: "-")
    }

    private struct SyncError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
