import SwiftUI
import NucleicCore

/// The Knowledge Graph viewer's right-hand pane: one entity in full, and every way to change it.
///
/// This is the whole edit vocabulary — the same nine operations `nucleic_knowledge_edit` exposes,
/// plus the adds from `nucleic_knowledge_add` — put in front of a person. The graph is written
/// almost entirely by agents, and an agent that recorded something wrong a month ago has no reason
/// to revisit it; docs/KNOWLEDGE_GRAPH.md §10 calls that out as the reason the graph needs a review
/// surface rather than only a write path. So: rename, reclassify, correct an observation, retract
/// one, drop a relation or an anchor, merge two entities that turned out to be one, delete an
/// entity outright.
///
/// Every write goes through `KnowledgeGraphViewerModel`, which routes it to the same store method
/// the tool calls — the UI cannot develop its own semantics for what "delete" means.
struct KnowledgeGraphInspector: View {
    let model: KnowledgeGraphViewerModel

    @Environment(AppStore.self) private var store

    /// Drafts are separate from `model.record` on purpose: the record is replaced every two seconds
    /// by the poll, and a text field bound straight to it would be retyped under the cursor. They
    /// reset when the *selection* changes, never on a refresh.
    @State private var nameDraft = ""
    @State private var typeDraft = ""
    @State private var newObservation = ""
    @State private var editingObservation: Int64?
    @State private var observationDraft = ""
    @State private var newAnchorPath = ""
    @State private var newAnchorDetail = ""
    /// The relation type menu's selection: a real type, `unchosen`, or the `custom` sentinel that
    /// reveals `customRelationType`.
    @State private var newRelationType = KnowledgeRelationVocabulary.unchosen
    @State private var customRelationType = ""
    @State private var newRelationNeighbor = ""
    @State private var newRelationIsOutgoing = true
    @State private var confirmingDelete = false
    @State private var merging = false

    var body: some View {
        Group {
            if let record = model.record {
                detail(record)
            } else if model.selection != nil {
                placeholder("Loading…", symbol: nil)
            } else {
                placeholder("Select an entity to see what's recorded about it.", symbol: "sidebar.right")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
        .onChange(of: model.selection) { _, _ in resetDrafts() }
        .onChange(of: model.record?.name) { _, _ in syncIdentityDrafts() }
    }

    // MARK: - Detail

    private func detail(_ record: KnowledgeEntityRecord) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                identity(record)
                observations(record)
                relations(record)
                anchors(record)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            "Delete \(record.name)?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete Entity", role: .destructive) {
                Task { await model.apply([.deleteEntity(name: record.name)], using: store) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This also deletes its \(record.observations.count) observation(s), "
                + "\(record.anchors.count) anchor(s), and all \(record.relations.count) relation(s) "
                + "at either end. The entities on the far side survive.")
        }
        .sheet(isPresented: $merging) {
            KnowledgeGraphMergeSheet(model: model, record: record)
        }
    }

    // MARK: Identity — rename, reclassify, delete

    private func identity(_ record: KnowledgeEntityRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: KnowledgeGraphStyle.symbol(forType: record.type))
                    .foregroundStyle(KnowledgeGraphStyle.color(forType: record.type))
                Text(record.name)
                    .font(.title3.weight(.semibold))
                    .textSelection(.enabled)
                Spacer()
                Button {
                    merging = true
                } label: {
                    Image(systemName: "arrow.triangle.merge")
                }
                .help("Fold this entity into another one — the same thing recorded twice becomes one")
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                }
                .help("Delete this entity and everything hanging off it")
            }

            HStack(spacing: 6) {
                TextField("Name", text: $nameDraft)
                    .textFieldStyle(.roundedBorder)
                Button("Rename") {
                    let target = nameDraft
                    Task { await model.rename(from: record.name, to: target, using: store) }
                }
                .disabled(!canRename(record))
            }
            .help("Renaming keeps observations, relations and anchors")

            HStack(spacing: 6) {
                TextField("Type", text: $typeDraft)
                    .textFieldStyle(.roundedBorder)
                Menu {
                    let options = KnowledgeEntityTypeMenu.options(existing: knownTypes)
                    if !options.used.isEmpty {
                        Section("Used in this graph") {
                            ForEach(options.used, id: \.self) { type in
                                Button(KnowledgeGraphStyle.typeLabel(type)) { typeDraft = type }
                            }
                        }
                    }
                    if !options.suggested.isEmpty {
                        Section("Suggested") {
                            ForEach(options.suggested, id: \.self) { type in
                                Button(KnowledgeGraphStyle.typeLabel(type)) { typeDraft = type }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button("Set Type") {
                    let target = typeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        await model.apply(
                            [.setEntityType(name: record.name, type: target)], using: store)
                    }
                }
                .disabled(typeDraft.trimmingCharacters(in: .whitespacesAndNewlines) == record.type)
            }

            Text("Added \(record.createdAt.formatted(date: .abbreviated, time: .shortened)) · "
                + "updated \(record.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    /// A rename needs a non-empty new name that differs from the current one. Re-spelling the same
    /// name (`mergequeue` → `MergeQueue`) is allowed — the store treats that as a re-spelling, not
    /// a collision — so this only blocks the exact no-op.
    private func canRename(_ record: KnowledgeEntityRecord) -> Bool {
        let trimmed = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != record.name
    }

    private var knownTypes: [String] { model.snapshot.types }

    // MARK: Observations

    private func observations(_ record: KnowledgeEntityRecord) -> some View {
        section("Observations", count: record.observations.count) {
            if record.observations.isEmpty {
                Text("Nothing recorded yet.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(record.observations) { observation in
                if editingObservation == observation.id {
                    VStack(alignment: .leading, spacing: 6) {
                        TextEditor(text: $observationDraft)
                            .font(.body)
                            .frame(minHeight: 66)
                            .overlay(RoundedRectangle(cornerRadius: 5)
                                .strokeBorder(Color.secondary.opacity(0.3)))
                        HStack {
                            Button("Save") {
                                let id = observation.id
                                let text = observationDraft
                                editingObservation = nil
                                Task {
                                    await model.apply(
                                        [.updateObservation(id: id, text: text)], using: store)
                                }
                            }
                            .disabled(observationDraft.trimmingCharacters(
                                in: .whitespacesAndNewlines).isEmpty)
                            Button("Cancel") { editingObservation = nil }
                        }
                    }
                } else {
                    observationRow(observation)
                }
            }
            HStack(spacing: 6) {
                TextField("Add an observation — one atomic fact", text: $newObservation)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { addObservation(to: record) }
                Button("Add") { addObservation(to: record) }
                    .disabled(newObservation.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 2)
        }
    }

    private func observationRow(_ observation: KnowledgeEntityRecord.Observation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 6) {
                Text(observation.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    editingObservation = observation.id
                    observationDraft = observation.text
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Correct this fact in place — it keeps its id and provenance")
                Button(role: .destructive) {
                    Task {
                        await model.apply(
                            [.deleteObservation(id: observation.id)], using: store)
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Retract this fact")
            }
            // The provenance §10 said was stored and never surfaced: who wrote this, and when.
            Text("\(model.sessionLabel(observation.createdBySession)) · "
                + observation.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 3)
    }

    private func addObservation(to record: KnowledgeEntityRecord) {
        let text = newObservation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        newObservation = ""
        Task {
            await model.add(
                KnowledgeAddRequest(entities: [
                    KnowledgeEntityUpsert(name: record.name, observations: [text])
                ]),
                using: store)
        }
    }

    // MARK: Relations

    private func relations(_ record: KnowledgeEntityRecord) -> some View {
        section("Relations", count: record.relations.count) {
            if record.relations.isEmpty {
                Text("Not linked to anything.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(record.relations) { relation in
                relationRow(relation, of: record)
            }
            relationEditor(record)
        }
    }

    /// The add-a-relation form: direction, a type chosen from the graph's own vocabulary, and the
    /// far end searched rather than spelled.
    ///
    /// All three fields exist because a relation is a sentence — *this* entity, *this* verb, *that*
    /// entity — and the caption under the form spells that sentence out before you commit it, since
    /// "which way round does `part_of` go?" is the one thing about an edge that's easy to get
    /// backwards and invisible afterwards.
    private func relationEditor(_ record: KnowledgeEntityRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("", selection: $newRelationIsOutgoing) {
                Text("This → other").tag(true)
                Text("Other → this").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 6) {
                Picker("", selection: $newRelationType) {
                    Text("Relation type…").tag(KnowledgeRelationVocabulary.unchosen)
                    let options = KnowledgeRelationVocabulary.options(existing: model.relationTypes)
                    if !options.used.isEmpty {
                        Section("In this graph") {
                            ForEach(options.used, id: \.self) { type in
                                Text(KnowledgeRelationVocabulary.label(type)).tag(type)
                            }
                        }
                    }
                    if !options.suggested.isEmpty {
                        Section("Common") {
                            ForEach(options.suggested, id: \.self) { type in
                                Text(KnowledgeRelationVocabulary.label(type)).tag(type)
                            }
                        }
                    }
                    Divider()
                    Text("Custom…").tag(KnowledgeRelationVocabulary.custom)
                }
                .pickerStyle(.menu)
                .labelsHidden()
                if newRelationType == KnowledgeRelationVocabulary.custom {
                    TextField("depends_on", text: $customRelationType)
                        .textFieldStyle(.roundedBorder)
                        .help("Stored verbatim — match the spelling the graph already uses")
                }
            }

            KnowledgeEntitySearchField(
                text: $newRelationNeighbor,
                nodes: model.snapshot.nodes,
                placeholder: "other entity",
                excluding: record.name)

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(relationPreview(record))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button("Link") { addRelation(to: record) }
                    .disabled(!canAddRelation)
            }
        }
        .padding(.top, 2)
    }

    /// The edge as a sentence, or the instruction for whatever is still missing.
    private func relationPreview(_ record: KnowledgeEntityRecord) -> String {
        let type = effectiveRelationType
        let other = newRelationNeighbor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !type.isEmpty else { return "Pick a relation type." }
        guard !other.isEmpty else { return "Name the entity on the other end." }
        let verb = KnowledgeRelationVocabulary.label(type)
        let sentence = newRelationIsOutgoing
            ? "\(record.name) \(verb) \(other)"
            : "\(other) \(verb) \(record.name)"
        let exists = KnowledgeEntitySearch.exactMatch(other, in: model.snapshot.nodes) != nil
        return exists ? sentence : sentence + " — creates \(other)"
    }

    private func relationRow(
        _ relation: KnowledgeEntityRecord.Relation, of record: KnowledgeEntityRecord
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: relation.direction == .outgoing
                    ? "arrow.right" : "arrow.left")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(relation.type)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Button(relation.neighborName) {
                    Task { await model.select(relation.neighborName, using: store) }
                }
                .buttonStyle(.link)
                .help("Show \(relation.neighborName)")
                Spacer()
                Button(role: .destructive) {
                    let ends = relation.endpoints(for: record.name)
                    Task {
                        await model.apply(
                            [.deleteRelation(from: ends.from, to: ends.to, type: relation.type)],
                            using: store)
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Remove this link")
            }
            Text("\(model.sessionLabel(relation.createdBySession)) · "
                + relation.createdAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }

    /// The type the menu selection amounts to: a picked one verbatim, or whatever the custom field
    /// holds. Empty means nothing usable is chosen yet.
    private var effectiveRelationType: String {
        switch newRelationType {
        case KnowledgeRelationVocabulary.unchosen: ""
        case KnowledgeRelationVocabulary.custom:
            customRelationType.trimmingCharacters(in: .whitespacesAndNewlines)
        default: newRelationType
        }
    }

    private var canAddRelation: Bool {
        !effectiveRelationType.isEmpty
            && !newRelationNeighbor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func addRelation(to record: KnowledgeEntityRecord) {
        let type = effectiveRelationType
        let other = newRelationNeighbor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !type.isEmpty, !other.isEmpty else { return }
        // Keep the type and direction: linking several entities with the same verb is the common
        // case, and re-picking it every time is the tedious part. Only the far end clears.
        newRelationNeighbor = ""
        let upsert = newRelationIsOutgoing
            ? KnowledgeRelationUpsert(from: record.name, to: other, type: type)
            : KnowledgeRelationUpsert(from: other, to: record.name, type: type)
        Task { await model.add(KnowledgeAddRequest(relations: [upsert]), using: store) }
    }

    // MARK: Anchors

    private func anchors(_ record: KnowledgeEntityRecord) -> some View {
        section("File anchors", count: record.anchors.count) {
            if record.anchors.isEmpty {
                Text("Not anchored to any file.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(record.anchors, id: \.id) { anchor in
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(anchor.path)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                        if let detail = anchor.detail, !detail.isEmpty {
                            Text(detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(role: .destructive) {
                        Task {
                            await model.apply(
                                [.removeAnchor(entity: record.name, path: anchor.path)],
                                using: store)
                        }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .help("Detach this file")
                }
                .padding(.vertical, 2)
            }
            HStack(spacing: 6) {
                TextField("repo-relative path", text: $newAnchorPath)
                    .textFieldStyle(.roundedBorder)
                TextField("what matters there (optional)", text: $newAnchorDetail)
                    .textFieldStyle(.roundedBorder)
                Button("Anchor") { addAnchor(to: record) }
                    .disabled(newAnchorPath.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.top, 2)
        }
    }

    private func addAnchor(to record: KnowledgeEntityRecord) {
        let path = newAnchorPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        let detail = newAnchorDetail.trimmingCharacters(in: .whitespacesAndNewlines)
        newAnchorPath = ""
        newAnchorDetail = ""
        Task {
            await model.apply(
                [.addAnchor(entity: record.name, path: path, detail: detail.isEmpty ? nil : detail)],
                using: store)
        }
    }

    // MARK: - Chrome

    private func section<Content: View>(
        _ title: String, count: Int, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text(title.uppercased())
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("\(count)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func placeholder(_ text: String, symbol: String?) -> some View {
        VStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 22)).foregroundStyle(.secondary)
            }
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Clear everything a draft could carry from one entity onto the next.
    private func resetDrafts() {
        nameDraft = model.selection ?? ""
        typeDraft = model.record?.type ?? ""
        newObservation = ""
        editingObservation = nil
        observationDraft = ""
        newAnchorPath = ""
        newAnchorDetail = ""
        newRelationType = KnowledgeRelationVocabulary.unchosen
        customRelationType = ""
        newRelationNeighbor = ""
        confirmingDelete = false
        merging = false
    }

    /// The record arrives after the selection does (and again after a rename), so the identity
    /// fields seed from it once it lands rather than staying empty.
    private func syncIdentityDrafts() {
        guard let record = model.record else { return }
        nameDraft = record.name
        typeDraft = record.type
    }
}

// MARK: - Merge

/// Folding one entity into another.
///
/// The graph acquires duplicates the ordinary way: two sessions, weeks apart, record the same
/// component under `MergeQueue` and `Merge queue`, and neither knows about the other. Deleting one
/// throws away whatever only it knew, and renaming it onto the other is refused precisely because
/// the store won't quietly discard the loser. Merging is the operation that keeps both halves.
///
/// The sheet is mostly explanation, because the one thing that isn't obvious from a button is which
/// of the two names survives — this one is the *source*, and the entity picked here is what remains.
struct KnowledgeGraphMergeSheet: View {
    let model: KnowledgeGraphViewerModel
    let record: KnowledgeEntityRecord

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var target = ""

    /// The merge only runs against an entity that already exists — creating one to merge into would
    /// be a rename with extra steps.
    private var resolved: KnowledgeGraphSnapshot.Node? {
        guard let node = KnowledgeEntitySearch.exactMatch(target, in: model.snapshot.nodes),
            node.name != record.name
        else { return nil }
        return node
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Merge \(record.name)").font(.headline)

            KnowledgeEntitySearchField(
                text: $target,
                nodes: model.snapshot.nodes,
                placeholder: "merge into…",
                excluding: record.name,
                allowsCreation: false,
                suggestsWhenEmpty: true)

            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Merge") { merge() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(resolved == nil)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private var explanation: String {
        let contents = "\(record.observations.count) observation(s), "
            + "\(record.anchors.count) anchor(s) and \(record.relations.count) relation(s)"
        guard let resolved else {
            return "Moves \(record.name)'s \(contents) onto another entity, then deletes it. "
                + "Pick the entity that should survive."
        }
        return "Moves \(record.name)'s \(contents) onto \(resolved.name), then deletes \(record.name). "
            + "\(resolved.name) keeps its own name and type. Observations keep their ids and the "
            + "session that wrote them; anything \(resolved.name) already has — a duplicate "
            + "observation, the same anchor path, the same link — is dropped rather than doubled, "
            + "along with any relation that ran between the two."
    }

    private func merge() {
        guard let resolved else { return }
        dismiss()
        Task { await model.merge(record.name, into: resolved.name, using: store) }
    }
}

// MARK: - New entity

/// Creating an entity from the viewer. Deliberately the same three things an agent's first
/// `add` supplies — a name, a type, and the fact that prompted it — rather than an empty shell,
/// since an entity with no observations tells the next reader nothing.
struct KnowledgeGraphNewEntitySheet: View {
    let model: KnowledgeGraphViewerModel

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var type = ""
    @State private var observation = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Entity").font(.headline)
            Form {
                TextField("Name", text: $name)
                HStack(spacing: 6) {
                    TextField("Type (feature, component, decision…)", text: $type)
                    Menu {
                        let options = KnowledgeEntityTypeMenu.options(existing: model.snapshot.types)
                        if !options.used.isEmpty {
                            Section("Used in this graph") {
                                ForEach(options.used, id: \.self) { existing in
                                    Button(KnowledgeGraphStyle.typeLabel(existing)) { type = existing }
                                }
                            }
                        }
                        if !options.suggested.isEmpty {
                            Section("Suggested") {
                                ForEach(options.suggested, id: \.self) { suggested in
                                    Button(KnowledgeGraphStyle.typeLabel(suggested)) { type = suggested }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                TextField("First observation (optional)", text: $observation, axis: .vertical)
                    .lineLimit(2...5)
            }
            .formStyle(.grouped)
            Text("Adding an entity that already exists extends it instead of replacing it.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Add") { add() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 460)
    }

    private func add() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        let trimmedType = type.trimmingCharacters(in: .whitespacesAndNewlines)
        let fact = observation.trimmingCharacters(in: .whitespacesAndNewlines)
        let upsert = KnowledgeEntityUpsert(
            name: trimmedName,
            type: trimmedType.isEmpty ? nil : trimmedType,
            observations: fact.isEmpty ? [] : [fact])
        dismiss()
        Task {
            await model.add(
                KnowledgeAddRequest(entities: [upsert]), using: store, select: trimmedName)
        }
    }
}
