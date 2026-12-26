import Foundation
import FileManagerCore

/// A small launch-time summary; piece URLs stay out of progress checkpoints.
struct DownloadPlanReference: Codable, Equatable, Sendable {
    var revision: UUID
    var manifest: String
    var pieceCount: Int
    var quality: String?
}

/// Publication order: immutable pages, immutable manifest, durable control, then garbage collection.
/// A paused job needs only its control until it actually runs.
actor DownloadPlanJournal {
    struct Owner: Hashable, Sendable { var id: UUID; var session: UUID? }
    private struct Manifest: Codable { var header: StreamPlan; var pages: [[String]]; var counts: [Int] }
    private struct Generation { var ref: DownloadPlanReference; var parts: Set<String> }
    static let maxPieces = 200_000
    private static let perPage = 256, maxBytes = 4 * 1_048_576
    private let root: URL
    private let vault: VaultStore
    private var staged: [Owner: Generation] = [:]
    private var published: [Owner: String] = [:]
    init(root: URL, vault: VaultStore) { self.root = root; self.vault = vault }

    private static func part(_ kind: Character, _ data: Data) -> String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = [kind == "m" ? 109 : 112]; bytes.reserveCapacity(65)
        for byte in Checksum.sha256(data) { bytes.append(digits[Int(byte >> 4)]); bytes.append(digits[Int(byte & 15)]) }
        return String(decoding: bytes, as: UTF8.self)
    }
    private static func valid(_ key: String, kind: UInt8) -> Bool {
        key.utf8.count == 65 && key.utf8.first == kind && key.utf8.dropFirst().allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func folder(_ owner: Owner) -> URL { root.appendingPathComponent(owner.id.uuidString, isDirectory: true) }
    private func put(_ key: String, bytes: Data, owner: Owner, known: Set<String>) async throws {
        guard bytes.count <= Self.maxBytes else { throw FMError.tooLarge }
        guard !known.contains(key) else { return }
        if let session = owner.session { try await vault.saveDownloadPart(owner.id, part: key, data: bytes, session: session); return }
        let dir = folder(owner), file = dir.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Named after its contents: what lies there is right, or damaged and written again.
        if (try? BoundedIO.read(file, limit: Self.maxBytes)) != bytes { try DurableMetadata.write(bytes, to: file) }
    }
    private func get(_ key: String, kind: UInt8, owner: Owner) async throws -> Data {
        guard Self.valid(key, kind: kind) else { throw FMError.invalidData }
        var data = Data()
        for attempt in 1...3 {
            do {
                if let session = owner.session { data = try await vault.readDownloadPart(owner.id, part: key, session: session) }
                else { data = try BoundedIO.read(folder(owner).appendingPathComponent(key), limit: Self.maxBytes) }
                break
            } catch {
                // Something else may hold the file for a moment. What is damaged or locked stays so.
                guard attempt < 3, !(error is CancellationError), (error as? FMError).map({ $0 == .conflict }) ?? true else { throw error }
                try await Task.sleep(for: .milliseconds(200 * attempt))
            }
        }
        guard Self.part(kind == 109 ? "m" : "p", data) == key else { throw FMError.invalidData }
        return data
    }

    func prepare(_ record: DownloadRecord, privately: Bool) async throws -> DownloadRecord {
        guard !privately || record.ownerSession != nil else { throw FMError.locked }
        guard let plan = record.plan else { return record }
        let owner = Owner(id: record.id, session: privately ? record.ownerSession : nil)
        var result = record; result.plan = nil
        if let cached = staged[owner], cached.ref.revision == plan.journalRevision {
            result.planReference = cached.ref; return result
        }
        guard !plan.tracks.isEmpty, plan.tracks.count <= 256 else { throw FMError.invalidData }
        let encoder = RecordCoding.encoder
        let revision = plan.journalRevision ?? UUID()
        var header = plan, keys: [[String]] = [], counts: [Int] = [], total = 0
        var known = staged[owner]?.parts ?? [], keeping = Set<String>()
        for index in plan.tracks.indices {
            let pieces = plan.tracks[index].pieces
            guard pieces.count <= Self.maxPieces - total else { throw FMError.tooLarge }
            total += pieces.count; counts.append(pieces.count); header.tracks[index].pieces = []
            var pageKeys: [String] = []
            for start in stride(from: 0, to: pieces.count, by: Self.perPage) {
                let bytes = try encoder.encode(Array(pieces[start..<min(start + Self.perPage, pieces.count)]))
                let key = Self.part("p", bytes)
                try await put(key, bytes: bytes, owner: owner, known: known)
                known.insert(key); keeping.insert(key); pageKeys.append(key)
            }
            keys.append(pageKeys)
        }
        header.journalRevision = revision
        let bytes = try encoder.encode(Manifest(header: header, pages: keys, counts: counts)), key = Self.part("m", bytes)
        try await put(key, bytes: bytes, owner: owner, known: known); keeping.insert(key)
        let ref = DownloadPlanReference(revision: revision, manifest: key, pieceCount: total, quality: plan.quality)
        staged[owner] = Generation(ref: ref, parts: keeping); result.planReference = ref
        return result
    }

    func load(_ ref: DownloadPlanReference, owner: Owner) async throws -> StreamPlan {
        guard (0...Self.maxPieces).contains(ref.pieceCount) else { throw FMError.invalidData }
        let decoder = RecordCoding.decoder, raw = try await get(ref.manifest, kind: 109, owner: owner)
        let manifest = try decoder.decode(Manifest.self, from: raw)
        var plan = manifest.header
        guard (1...256).contains(plan.tracks.count), plan.journalRevision == ref.revision,
              plan.tracks.count == manifest.pages.count, plan.tracks.count == manifest.counts.count else { throw FMError.invalidData }
        var total = 0, keeping: Set<String> = [ref.manifest]
        for index in plan.tracks.indices {
            let count = manifest.counts[index], pages = manifest.pages[index]
            guard count >= 0, count <= ref.pieceCount - total, plan.tracks[index].pieces.isEmpty,
                  pages.count == (count + Self.perPage - 1) / Self.perPage else { throw FMError.invalidData }
            total += count
            var pieces: [StreamPlanPiece] = []; pieces.reserveCapacity(count)
            for key in pages {
                try Task.checkCancellation()
                let data = try await get(key, kind: 112, owner: owner)
                let page = try decoder.decode([StreamPlanPiece].self, from: data)
                guard page.count == min(Self.perPage, count - pieces.count),
                      page.allSatisfy({ $0.key.map(plan.keys.indices.contains) ?? true }) else { throw FMError.invalidData }
                keeping.insert(key); pieces.append(contentsOf: page)
            }
            plan.tracks[index].pieces = pieces
        }
        guard total == ref.pieceCount else { throw FMError.invalidData }
        staged[owner] = Generation(ref: ref, parts: keeping)
        return plan
    }

    func didCommit(_ record: DownloadRecord, privately: Bool) async {
        let owner = Owner(id: record.id, session: privately ? record.ownerSession : nil)
        guard let ref = record.planReference, let gen = staged[owner], gen.ref == ref, published[owner] != ref.manifest else { return }
        do {
            if let session = owner.session { try await vault.pruneDownloadParts(owner.id, keeping: gen.parts, session: session) }
            else {
                let dir = folder(owner)
                for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
                    where (Self.valid(name, kind: 109) || Self.valid(name, kind: 112)) && !gen.parts.contains(name) {
                    try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                }
            }
            published[owner] = ref.manifest
        } catch { /* best-effort cleanup, never invalidate a successful durable control */ }
    }
    func discard(_ id: UUID, session: UUID?) { let key = Owner(id: id, session: session); staged[key] = nil; published[key] = nil }
    func closePrivate() { staged = staged.filter { $0.key.session == nil }; published = published.filter { $0.key.session == nil } }
}
