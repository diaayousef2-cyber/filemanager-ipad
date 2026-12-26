import Foundation
import Core

/// Albums (undo, copies, order names) and the thumbnail editor's snapping.
enum AlbumChecks {
    static func run(seed: UInt64) {
        do { try undo(seed); try copies(); try appearance(); smart(seed &+ 2); snapping(seed &+ 1) } catch { check(false, "albums: \(error)") }
    }
    private struct Seeded: RandomNumberGenerator { var random: Random; mutating func next() -> UInt64 { random.next() } }

    private static func ref(_ path: String) -> PlaylistReference { PlaylistReference(path: path) }

    private static func undo(_ seed: UInt64) throws {
        let outer = FileAlbum(name: "Outer", entries: [ref("a"), ref("b"), ref("c")])
        let inner = FileAlbum(name: "Inner", parentID: outer.id, entries: [ref("a")])
        let old = [outer, inner]
        // Removing an item, then other changes, then taking the removal back.
        var next = old; next[0].remove([ref("b")])
        let removal = AlbumEdit.between(old, next)
        check(removal.count == 1 && AlbumEdit.undoing(removal, in: next) == old, "an edit is taken back")
        var later = next; later[0].name = "Renamed"; var look = later[0].display; look.tileSize = 240; later[0].appearance = look
        let back = AlbumEdit.undoing(removal, in: later)
        check(back?[0].entries == outer.entries && back?[0].name == "Renamed" && back?[0].display.tileSize == 240, "newer changes to other things stay")
        later[0].add([ref("d")])
        check(AlbumEdit.undoing(removal, in: later) == nil, "the same thing changed again wins")
        // Deleting an album with what is in it.
        let deletion = AlbumEdit.between(old, [])
        let restored = AlbumEdit.undoing(deletion, in: [])
        check(Set(restored?.map(\.id) ?? []) == [outer.id, inner.id], "deleted albums come back")
        check(AlbumEdit.undoing(AlbumEdit.between(old, [outer]), in: []) == nil, "an album whose place is gone stays gone")
        check(AlbumEdit.undoing(deletion, in: old) == nil, "nothing comes back twice")
        // A new album.
        let made = FileAlbum(name: "New"), creation = AlbumEdit.between(old, old + [made])
        check(AlbumEdit.undoing(creation, in: old + [made]) == old, "a new album goes")
        var filled = made; filled.add([ref("x")])
        check(AlbumEdit.undoing(creation, in: old + [filled]) == nil, "not once something was put into it")
        let child = FileAlbum(name: "Child", parentID: made.id)
        check(AlbumEdit.undoing(creation, in: old + [made, child]) == nil, "nor while another album lies in it")
        // Moving into a circle.
        var moved = old; moved[1].parentID = nil
        let out = AlbumEdit.between(old, moved)
        var circle = moved; circle[0].parentID = inner.id
        check(AlbumEdit.undoing(out, in: circle) == nil, "never a circle")
        // Undo, then redo, for random changes.
        var random = Seeded(random: Random(state: seed))
        for _ in 0..<2_000 {
            var albums = (0..<Int.random(in: 1...6, using: &random)).map { FileAlbum(name: "A\($0)", entries: (0..<Int.random(in: 0...5, using: &random)).map { ref("f\($0)") }) }
            for index in albums.indices.dropFirst() where Bool.random(using: &random) { albums[index].parentID = albums[Int.random(in: 0..<index, using: &random)].id }
            var changed = albums
            for _ in 0..<Int.random(in: 1...3, using: &random) where !changed.isEmpty {
                let index = Int.random(in: changed.indices, using: &random)
                switch Int.random(in: 0...4, using: &random) {
                case 0: changed[index].name += "!"
                case 1: changed[index].entries.shuffle(using: &random)
                case 2: let gone = FileAlbum.descendants(of: changed[index].id, in: changed); changed.removeAll { gone.contains($0.id) }
                case 3: changed.append(FileAlbum(name: "N", parentID: changed[index].id))
                default: changed[index].mode = PlaylistMode.allCases.randomElement(using: &random)!
                }
            }
            let edits = AlbumEdit.between(albums, changed)
            guard let undone = AlbumEdit.undoing(edits, in: changed) else { check(false, "a fresh change can be undone"); continue }
            check(sorted(undone) == sorted(albums), "undo leads back")
            check(AlbumEdit.undoing(edits.map(\.reversed), in: undone).map(sorted) == sorted(changed), "redo leads there again")
        }
    }
    private static func sorted(_ albums: [FileAlbum]) -> [FileAlbum] { albums.sorted { $0.id.uuidString < $1.id.uuidString } }

    private static func copies() throws {
        let outer = FileAlbum(name: "Trip", entries: [ref("a")]), inner = FileAlbum(name: "Day 1", parentID: outer.id), deep = FileAlbum(name: "Noon", parentID: inner.id, entries: [ref("b")])
        let all = [outer, inner, deep], copy = try FileAlbum.copies(of: outer.id, to: nil, in: all)
        check(copy.count == 3 && Set(copy.map(\.id)).isDisjoint(with: all.map(\.id)), "everything nested is copied under new identifiers")
        check(copy.first { $0.parentID == nil }?.name == "Trip (1)", "the copy gets a free name")
        check(FileAlbum.chain(to: copy[2].id, in: all + copy).map(\.name) == ["Trip (1)", "Day 1", "Noon"], "nested as before")
        check(AlbumEdit.connected(all + copy), "all of it hangs together")
        let inside = try FileAlbum.copies(of: outer.id, to: deep.id, in: all)
        check(AlbumEdit.connected(all + inside) && inside.count == 3, "an album can be copied into itself once")
        let gone = try FileAlbum.copies(of: UUID(), to: nil, in: all)
        check(gone.isEmpty, "nothing for an album that is gone")
        try FileAlbum.validate(all + copy, privateMode: false)
    }

    /// A smart album sorted by name has the order a folder has.
    private static func smart(_ seed: UInt64) {
        var random = Seeded(random: Random(state: seed)), rules = SmartRules(); rules.sort = .name
        for round in 0..<200 {
            let files = (0..<Int.random(in: 0...80, using: &random)).map { index in
                SmartCandidate(name: ["File ", "file ", "Tríp ", "Trip ", "a", "B"][index % 6] + String(Int.random(in: 0...120, using: &random)), kind: "text", ancestors: [], modified: .distantPast, size: 1)
            }
            rules.limit = round % 3 == 0 ? nil : 1 + round % 20
            let expected = files.indices.sorted { a, b in
                let order = NaturalKey.compare(NaturalKey(files[a].name), NaturalKey(files[b].name))
                return order == 0 ? a < b : order < 0
            }
            check(SmartPlaylistEngine.evaluate(rules, candidates: files, now: Date(), entropy: 1) == Array(expected.prefix(rules.limit ?? .max)), "smart album by name")
        }
        let many = (0..<100_000).map { SmartCandidate(name: "Picture \($0 &* 7_919 % 100_000).jpg", kind: "image", ancestors: [], modified: .distantPast, size: 1) }
        rules.limit = nil
        let start = Date(), sorted = SmartPlaylistEngine.evaluate(rules, candidates: many, now: Date(), entropy: 1)
        print("ALBUMS smart album of 100,000 files by name: \(Int(Date().timeIntervalSince(start) * 1000)) ms"); check(sorted.count == many.count, "all of them")
    }

    private static func appearance() throws {
        // Albums saved before these fields existed.
        let saved = Data(#"{"layout":"list","order":"modified","ascending":false,"tileSize":200,"hideNames":true,"showExtensions":false,"liveThumbnails":true}"#.utf8)
        var look = try JSONDecoder().decode(AlbumAppearance.self, from: saved)
        check(look.order == .modified && look.order.key == .date && look.grouped == nil && look.tint == nil, "old albums open")
        look.grouped = true; look.order = .length
        let again = try JSONDecoder().decode(AlbumAppearance.self, from: JSONEncoder().encode(look))
        check(again == look, "the new choices are kept")
        check(SortKey.allCases.allSatisfy { AlbumAppearance.Order($0).key == $0 }, "every sort of a folder has its name in an album")
    }

    private static func snapping(_ seed: UInt64) {
        func drag(_ places: [Double], from start: Double = 100, step: Double = 1.0 / 60, limit: Double = 500) -> ([Double], CenterSnap) {
            var snap = CenterSnap(at: start), out: [Double] = []
            for (index, place) in places.enumerated() { out.append(snap.moved(to: place, at: Double(index) * step, limit: limit)) }
            return (out, snap)
        }
        // Slowly across: held in the middle, then free again without a jump.
        let slow = stride(from: 40.0, through: -40.0, by: -1).map { $0 }
        let (places, _) = drag(slow)
        check(places.contains(0) && places.filter { $0 == 0 }.count >= 15, "a slow move is held in the middle")
        check(zip(places, places.dropFirst()).allSatisfy { abs($0 - $1) <= CenterSnap.reach + 1.001 }, "no jump but the small one into the middle")
        check(places.last! < -20, "and comes free")
        // Every place next to the middle can be had.
        for wanted in stride(from: -9.0, through: 9.0, by: 0.5) where wanted != 0 {
            var snap = CenterSnap(at: 60), shown = 60.0, finger = 60.0, time = 0.0
            func move(_ by: Double) { finger += by; time += 1.0 / 60; shown = snap.moved(to: finger, at: time, limit: 500) }
            var steps = 0
            while abs(shown - wanted) > 0.26, steps < 4_000 { move(shown > wanted ? -0.25 : 0.25); steps += 1 }
            check(abs(shown - wanted) <= 0.26, "\(wanted) points beside the middle can be chosen")
        }
        // Fast across, and from the middle.
        let fast = stride(from: 200.0, through: -200.0, by: -12).map { $0 }
        check(drag(fast).0 == fast, "a quick move is never caught")
        let away = stride(from: 0.0, through: 30.0, by: 0.5).map { $0 }
        check(drag(away, from: 0).0 == away, "leaving the middle does not stick")
        // From just beside the middle, away: free. Across it: caught.
        check(drag([4.5, 5, 6, 7, 8], from: 4).0 == [4.5, 5, 6, 7, 8], "nudging away from beside the middle is free")
        check(drag([3, 2, 1, 0.2], from: 4).1.held, "nudging into the middle is held")
        check(drag(slow, limit: 6).0 == slow, "nothing to hold where there is no room")
        var random = Seeded(random: Random(state: seed))
        for _ in 0..<3_000 {
            let start = Double.random(in: -60...60, using: &random)
            var snap = CenterSnap(at: start), finger = start, time = 0.0, before = start
            for _ in 0..<80 {
                let step = Double.random(in: -14...14, using: &random)
                finger += step; time += Double.random(in: 0.004...0.05, using: &random)
                let shown = snap.moved(to: finger, at: time, limit: 400)
                check(shown.isFinite && abs(shown - before) <= abs(step) + CenterSnap.reach + CenterSnap.release + 1e-9, "it stays with the finger")
                check(!snap.held || shown == 0, "held means the middle")
                before = shown
            }
        }
    }
}
