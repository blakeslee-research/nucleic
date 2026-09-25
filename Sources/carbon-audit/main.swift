// Temporary, read-only diagnostic: attributes a Hydrangea project store's shard bytes to the
// heads and retention roots that keep them. Never writes to the store. Not shipped.
import Foundation
import NucleicCore

struct M {
    let stream: String
    let session: String?
    let parent: String?
    let shards: [(id: String, bytes: UInt64)]
    let tip: String?
    let idx: String?
    let wt: String?
    let seq: UInt64
    let createdAtMs: UInt64
    let kind: String
    let owner: String
    let gen: UInt64
}

func run() throws {
    let args = CommandLine.arguments
    guard args.count >= 4 else {
        FileHandle.standardError.write(
            Data("usage: carbon-audit <projectDir> <keyFile> <outDir> [session...]\n".utf8))
        exit(2)
    }
    let projectDir = URL(fileURLWithPath: args[1])
    let keyData = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    let outDir = URL(fileURLWithPath: args[3])
    let targets = Set(args.dropFirst(4))
    let crypto = HydrangeaCrypto(projectKey: try HydrangeaCrypto.ProjectKey(bytes: keyData))
    let fm = FileManager.default
    try fm.createDirectory(at: outDir, withIntermediateDirectories: true)

    func files(_ sub: String) -> [(id: String, size: UInt64, mtime: Date)] {
        let dir = projectDir.appendingPathComponent(sub)
        var out: [(String, UInt64, Date)] = []
        for fan in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
            let fanDir = dir.appendingPathComponent(fan)
            for name in (try? fm.contentsOfDirectory(atPath: fanDir.path)) ?? [] {
                let attrs = try? fm.attributesOfItem(atPath: fanDir.appendingPathComponent(name).path)
                out.append((name, (attrs?[.size] as? NSNumber)?.uint64Value ?? 0,
                    attrs?[.modificationDate] as? Date ?? .distantPast))
            }
        }
        return out
    }

    let manifestFiles = files("manifests")
    let objectFiles = files("objects")
    var objectSize: [String: UInt64] = [:]
    var objectMtime: [String: Date] = [:]
    for o in objectFiles { objectSize[o.id] = o.size; objectMtime[o.id] = o.mtime }
    var manifestMtime: [String: Date] = [:]
    for f in manifestFiles { manifestMtime[f.id] = f.mtime }
    print("manifest files \(manifestFiles.count), object files \(objectFiles.count)")

    var manifests: [String: M] = [:]
    var undecryptable: [String] = []
    let manifestsDir = projectDir.appendingPathComponent("manifests")
    for (i, f) in manifestFiles.enumerated() {
        let url = manifestsDir.appendingPathComponent(String(f.id.prefix(2)))
            .appendingPathComponent(f.id)
        guard let blob = try? Data(contentsOf: url),
            let m = try? HydrangeaManifest.open(blob, with: crypto)
        else { undecryptable.append(f.id); continue }
        manifests[f.id] = M(
            stream: m.stream.rawValue, session: m.sessionID, parent: m.parentManifest,
            shards: m.shards.map { ($0.id, $0.byteCount) }, tip: m.branchTipSHA,
            idx: m.idxCommitSHA, wt: m.wtCommitSHA, seq: m.snapshotSeq,
            createdAtMs: m.createdAtMs, kind: "\(m.payloadKind)",
            owner: String(m.ownerDeviceID.prefix(8)), gen: m.ownerGeneration)
        if i % 20000 == 0 { print("decrypted \(i)") }
    }
    print("decrypted \(manifests.count), undecryptable \(undecryptable.count)")

    func json(_ name: String) -> Any? {
        guard let d = try? Data(contentsOf: projectDir.appendingPathComponent(name)) else {
            return nil
        }
        return try? JSONSerialization.jsonObject(with: d)
    }
    var heads: [(id: String, stream: String, session: String?, raw: String)] = []
    for h in (json("heads.json") as? [[String: Any]]) ?? [] {
        let key = h["key"] as? [String: Any] ?? [:]
        var extra = h
        extra["key"] = nil
        extra["manifestID"] = nil
        let raw = (try? JSONSerialization.data(withJSONObject: extra, options: [.sortedKeys]))
            .map { String(decoding: $0, as: UTF8.self) } ?? "-"
        heads.append((h["manifestID"] as? String ?? "", key["stream"] as? String ?? "?",
            key["sessionID"] as? String, raw))
    }
    var retentionRoots: [(id: String, session: String?)] = []
    for s in ((json("retention-roots.json") as? [String: Any])?["streams"] as? [[String: Any]])
        ?? []
    {
        let key = s["key"] as? [String: Any] ?? [:]
        for rec in (s["ledger"] as? [[String: Any]]) ?? []
        where (rec["state"] as? String) != "retired" {
            if let id = (rec["root"] as? [String: Any])?["manifestID"] as? String {
                retentionRoots.append((id, key["sessionID"] as? String))
            }
        }
    }
    // The collector also marks the holding ledger's roots; collect every manifest-id-shaped
    // string under a key naming roots so the shape of that file does not matter.
    var ledgerRoots = Set<String>()
    func scan(_ v: Any, rootish: Bool) {
        if let d = v as? [String: Any] {
            for (k, x) in d { scan(x, rootish: rootish || k.lowercased().contains("root")) }
        } else if let a = v as? [Any] {
            for x in a { scan(x, rootish: rootish) }
        } else if rootish, let s = v as? String, manifests[s] != nil || s.count == 64 {
            ledgerRoots.insert(s)
        }
    }
    if let ledger = json("holding-ledger.json") { scan(ledger, rootish: false) }
    print("heads \(heads.count), retention roots \(retentionRoots.count), ledger roots \(ledgerRoots.count)")

    func closure(_ start: String) -> (ids: [String], missing: String?) {
        var ids: [String] = []
        var seen = Set<String>()
        var cursor: String? = start
        while let id = cursor, !seen.contains(id) {
            seen.insert(id)
            guard let m = manifests[id] else { return (ids, id) }
            ids.append(id)
            cursor = m.parent
        }
        return (ids, nil)
    }
    func bytes(_ shards: Set<String>) -> UInt64 { shards.reduce(0) { $0 + (objectSize[$1] ?? 0) } }
    let gib = { (b: UInt64) in String(format: "%.2f GiB", Double(b) / 1_073_741_824) }

    // Collector-blocking conditions over every marked closure.
    var blockers: [String] = []
    var marked = Set<String>()
    let starts = heads.map { ("head \($0.stream) \($0.session ?? "-")", $0.id) }
        + retentionRoots.map { ("retention \($0.session ?? "-")", $0.id) }
        + ledgerRoots.map { ("ledger", $0) }
    for (label, start) in starts {
        let c = closure(start)
        if let missing = c.missing {
            blockers.append("\(label): manifest \(missing) missing/undecryptable (start \(start))")
        }
        for id in c.ids {
            marked.insert(id)
            for s in manifests[id]!.shards {
                if let size = objectSize[s.id] {
                    if size != s.bytes {
                        blockers.append("\(label): shard \(s.id) size \(size) != \(s.bytes)")
                    }
                } else {
                    blockers.append("\(label): shard \(s.id) missing (manifest \(id))")
                }
            }
        }
    }
    var markedShards = Set<String>()
    for id in marked { markedShards.formUnion(manifests[id]!.shards.map(\.id)) }
    let allShards = Set(objectSize.keys)
    let unmarked = allShards.subtracting(markedShards)
    let now = Date()
    let old = unmarked.filter { (objectMtime[$0] ?? .distantPast) < now.addingTimeInterval(-48 * 3600) }
    let unmarkedManifests = Set(manifests.keys).subtracting(marked)

    var report = """
        total object bytes: \(gib(bytes(allShards))) in \(allShards.count) files
        marked (heads+retention+ledger) shards: \(gib(bytes(markedShards))) (\(markedShards.count))
        unmarked shards: \(gib(bytes(unmarked))) (\(unmarked.count)); older than 48h: \(gib(bytes(old))) (\(old.count))
        manifests: \(manifests.count) decrypted, \(undecryptable.count) undecryptable, \(marked.count) marked, \(unmarkedManifests.count) unmarked
        blockers: \(blockers.count)

        """
    for b in blockers.prefix(40) { report += "  \(b)\n" }
    // Age histogram of unmarked bytes.
    var ageBuckets: [Int: UInt64] = [:]
    for s in unmarked {
        let hours = Int(now.timeIntervalSince(objectMtime[s] ?? .distantPast) / 3600)
        let bucket = hours < 6 ? 0 : hours < 24 ? 6 : hours < 48 ? 24 : hours < 168 ? 48 : 168
        ageBuckets[bucket, default: 0] += objectSize[s] ?? 0
    }
    report += "unmarked bytes by age (hours >=):\n"
    for (k, v) in ageBuckets.sorted(by: { $0.key < $1.key }) { report += "  \(k)h: \(gib(v))\n" }

    // Per-target session: every history manifest and its reachability.
    var rows = ["session\tid\tstream\tseq\tparent\ttip\tidx\tbytes\tcreatedAt\tmtime\tmarked\towner\tgen"]
    let iso = ISO8601DateFormatter()
    for (id, m) in manifests where m.session.map(targets.contains) == true {
        rows.append([
            m.session ?? "-", id, m.stream, "\(m.seq)", m.parent ?? "-", m.tip ?? "-",
            m.idx ?? "-", "\(m.shards.reduce(0) { $0 + $1.bytes })",
            iso.string(from: Date(timeIntervalSince1970: Double(m.createdAtMs) / 1000)),
            iso.string(from: manifestMtime[id] ?? .distantPast),
            marked.contains(id) ? "marked" : "-", m.owner, "\(m.gen)",
        ].joined(separator: "\t"))
    }
    try rows.joined(separator: "\n").write(
        to: outDir.appendingPathComponent("sessions.tsv"), atomically: true, encoding: .utf8)

    // Per head: its closure's bytes and the tips it ships, plus bytes per stream (a shard reached
    // from several streams counts under the first).
    var headRows = ["stream\tsession\thead\tbytes\tdepth\tparentless\tcreatedAt\ttips"]
    var streamShards: [String: Set<String>] = [:]
    for h in heads {
        let c = closure(h.id)
        var shards = Set<String>()
        var tips: [String] = []
        for id in c.ids {
            let m = manifests[id]!
            shards.formUnion(m.shards.map(\.id))
            if let t = m.tip, !tips.contains(t) { tips.append(t) }
        }
        streamShards[h.stream, default: []].formUnion(shards)
        let hm = manifests[h.id]
        headRows.append([
            h.stream, h.session ?? "-", h.id, "\(bytes(shards))", "\(c.ids.count)",
            hm?.parent == nil ? "yes" : "no",
            iso.string(from: Date(timeIntervalSince1970: Double(hm?.createdAtMs ?? 0) / 1000)),
            tips.joined(separator: ","), hm?.owner ?? "-", "\(hm?.gen ?? 0)", h.raw,
        ].joined(separator: "\t"))
    }
    try headRows.joined(separator: "\n").write(
        to: outDir.appendingPathComponent("heads.tsv"), atomically: true, encoding: .utf8)
    var counted = Set<String>()
    report += "head-reachable bytes by stream:\n"
    for (s, sh) in streamShards.sorted(by: { bytes($0.value) > bytes($1.value) }) {
        let own = sh.subtracting(counted)
        counted.formUnion(sh)
        report += "  \(s): \(gib(bytes(sh))) (\(gib(bytes(own))) not already counted)\n"
    }
    // Bytes held exclusively by each class of chat (active / archived / deleted), from
    // AUDIT_CLASSES ("SESSIONID class" lines); sessions it does not name count as deleted.
    if let path = ProcessInfo.processInfo.environment["AUDIT_CLASSES"],
        let text = try? String(contentsOfFile: path, encoding: .utf8)
    {
        var classOf: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 2 { classOf[String(parts[0])] = String(parts[1]) }
        }
        var classShards: [String: Set<String>] = [:]
        var classStreamShards: [String: Set<String>] = [:]
        for h in heads {
            let cls = h.session.map { classOf[$0.uppercased()] ?? "deleted" } ?? "project"
            var shards = Set<String>()
            for id in closure(h.id).ids { shards.formUnion(manifests[id]!.shards.map(\.id)) }
            classShards[cls, default: []].formUnion(shards)
            classStreamShards["\(cls)/\(h.stream)", default: []].formUnion(shards)
        }
        for r in retentionRoots {
            let cls = r.session.map { classOf[$0.uppercased()] ?? "deleted" } ?? "project"
            for id in closure(r.id).ids {
                classShards[cls, default: []].formUnion(manifests[id]!.shards.map(\.id))
                classStreamShards["\(cls)/retention", default: []].formUnion(manifests[id]!.shards.map(\.id))
            }
        }
        report += "bytes by chat class (all / exclusive to the class):\n"
        for (cls, sh) in classShards.sorted(by: { $0.key < $1.key }) {
            var others = Set<String>()
            for (c, s) in classShards where c != cls { others.formUnion(s) }
            report += "  \(cls): \(gib(bytes(sh))) / \(gib(bytes(sh.subtracting(others))))\n"
        }
        var keep = (classShards["active"] ?? []).union(classShards["project"] ?? [])
        report += "  archived+deleted exclusive: \(gib(bytes((classShards["archived"] ?? []).union(classShards["deleted"] ?? []).subtracting(keep))))\n"
        keep.formUnion(classShards["archived"] ?? [])
        report += "  deleted exclusive of active+project+archived: \(gib(bytes((classShards["deleted"] ?? []).subtracting(keep))))\n"
        for (k, sh) in classStreamShards.sorted(by: { $0.key < $1.key }) {
            report += "  \(k): \(gib(bytes(sh)))\n"
        }
    }
    var retentionOnlyShards = Set<String>()
    for r in retentionRoots { for id in closure(r.id).ids { retentionOnlyShards.formUnion(manifests[id]!.shards.map(\.id)) } }
    retentionOnlyShards.subtract(counted)
    report += "retention-root-only: \(gib(bytes(retentionOnlyShards)))\n"

    // Dump every link of each target's history chain, oldest first.
    for h in heads where h.stream == "history" && h.session.map(targets.contains) == true {
        let dir = outDir.appendingPathComponent(h.session!)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        var lines: [String] = []
        for (n, id) in closure(h.id).ids.reversed().enumerated() {
            let m = manifests[id]!
            var payload = Data()
            for s in m.shards {
                let url = projectDir.appendingPathComponent("objects")
                    .appendingPathComponent(String(s.id.prefix(2))).appendingPathComponent(s.id)
                payload.append(try crypto.open(try Data(contentsOf: url)))
            }
            let name = String(format: "%04d", n) + ".pack"
            try payload.write(to: dir.appendingPathComponent(name))
            lines.append("\(name)\t\(m.seq)\t\(id)\t\(m.tip ?? "-")\t\(m.kind)\t\(m.stream)\t\(m.session ?? "-")\t\(payload.count)")
        }
        try lines.joined(separator: "\n").write(
            to: dir.appendingPathComponent("chain.tsv"), atomically: true, encoding: .utf8)
        report += "dumped \(h.session!) chain of \(lines.count)\n"
    }
    try report.write(
        to: outDir.appendingPathComponent("summary.txt"), atomically: true, encoding: .utf8)
    print(report)
}

do { try run() } catch { print("ERROR \(error)"); exit(1) }
