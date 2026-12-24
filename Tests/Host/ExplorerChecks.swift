// Host checks for the explorer arrangement (ExplorerArrangement.swift): kind order editing,
// natural name order, search filters, and seeded fuzzing of the complete filter → sort → group
// pipeline against independent reference rules, plus a 100,000-item timing; and the batch
// rename planner (RenamePlanner.swift) fuzzed against its rules.
import Foundation
import Core

struct ArrangeItem: ArrangeableItem {
    var id: String
    var name: String
    var kind: FileKind
    var size: Int64
    var modified: Date
    var deleted: Date?
    var anchor: Bool
    var childCount: Int?
    var added: Date?
    var created: Date?
    var duration: Double?
}

extension Random: RandomNumberGenerator {}

enum ExplorerChecks {
    static func run(seed: UInt64, cases: Int) {
        kindOrderChecks(seed: seed, cases: max(2_000, cases / 10))
        naturalKeyChecks(seed: seed &+ 1, cases: cases)
        renamePlannerFuzz(seed: seed &+ 2, cases: max(3_000, cases / 10))
        arrangeFuzz(seed: seed &+ 3, cases: max(300, cases / 100))
        cancellationCheck()
        thumbnailChecks(seed: seed &+ 4, cases: max(2_000, cases / 10))
        timing()
    }

    // MARK: Kind order

    static func kindOrderChecks(seed: UInt64, cases: Int) {
        let standard = KindOrder()
        check(standard.kinds == KindOrder.standard, "standard order")
        check(Set(standard.kinds) == Set(FileKind.allCases) && standard.kinds.count == FileKind.allCases.count, "every kind once")
        check(KindOrder(serialized: standard.serialized) == standard, "serialized round trip")
        check(KindOrder(serialized: nil) == standard, "nil gives the standard order")
        let custom = KindOrder(serialized: "video, image,bogus,video,,text")
        check(Array(custom.kinds.prefix(3)) == [.video, .image, .text], "saved order leads, unknown and repeated names ignored")
        check(custom.kinds.count == FileKind.allCases.count, "missing kinds are appended")
        check(custom.rank(.video) == 0 && custom.rank(.text) == 2, "ranks follow the order")
        var random = Random(state: seed)
        for _ in 0..<cases {
            var order = KindOrder(KindOrder.standard.shuffled(using: &random))
            let before = order.kinds
            var offsets = IndexSet()
            for _ in 0..<random.int(1...4) { offsets.insert(random.int(0...before.count - 1)) }
            let destination = random.int(0...before.count)
            order.move(fromOffsets: offsets, toOffset: destination)
            // Reference: positions as numbers; moved items sit just before `destination`.
            var keyed: [(Double, FileKind)] = []
            var moved = 0
            for (index, kind) in before.enumerated() {
                if offsets.contains(index) { keyed.append((Double(destination) - 0.5 + Double(moved) * 1e-6, kind)); moved += 1 }
                else { keyed.append((Double(index), kind)) }
            }
            let expected = keyed.sorted { $0.0 < $1.0 }.map(\.1)
            check(order.kinds == expected, "move \(Array(offsets)) to \(destination): \(order.kinds) vs \(expected)")
            check(KindOrder(serialized: order.serialized) == order, "moved order round trip")
        }
    }

    // MARK: Natural names

    static func naturalKeyChecks(seed: UInt64, cases: Int) {
        func compare(_ a: String, _ b: String) -> Int { NaturalKey.compare(NaturalKey(a), NaturalKey(b)) }
        check(compare("File 2", "File 10") < 0, "numbers compare by value")
        check(compare("File 10", "File 2") > 0, "numbers compare by value, reversed")
        check(compare("readme", "README") == 0, "case is ignored")
        check(compare("Résumé", "resume") == 0, "diacritics are ignored")
        check(compare("File 2", "File 02") < 0, "fewer leading zeros first")
        check(compare("File 007", "File 7") > 0, "leading zeros are not larger values")
        check(compare("a", "ab") < 0, "prefix first")
        check(compare("", "a") < 0, "empty first")
        check(compare("x9", "x10") < 0 && compare("x99999999999999999999", "x100000000000000000000") < 0, "long digit runs compare without overflow")
        check(compare("Photo 1.png", "Photo 1.jpg") > 0, "extension decides when the number ties")
        var random = Random(state: seed)
        let alphabet = ["a", "B", "c", "é", "0", "1", "2", "9", " ", ".", "-", "_", "Z", "ß", "日", "😀"]
        func name() -> String { (0..<random.int(0...9)).map { _ in random.pick(alphabet) }.joined() }
        for _ in 0..<cases {
            let a = name(), b = name(), c = name()
            let ab = compare(a, b), ba = compare(b, a)
            check(ab == -ba, "antisymmetric: \(a) \(b)")
            check(compare(a, a) == 0, "reflexive: \(a)")
            if ab <= 0 && compare(b, c) <= 0 { check(compare(a, c) <= 0, "transitive: \(a) \(b) \(c)") }
        }
    }

    // MARK: Pipeline fuzz

    static func randomItems(_ random: inout Random, count: Int, now: Date) -> [ArrangeItem] {
        var items: [ArrangeItem] = []
        let stems = ["Photo", "photo", "Report", "Clip", "notes", "Été", "File 2", "File 10", "file 02", "a", "Z"]
        let extensions = ["png", "jpg", "mp4", "mov", "mp3", "pdf", "txt", "md", "html", "zip", "docx", "bin", ""]
        var anchorsLeft = FolderSequence.anchors.shuffled(using: &random)
        for index in 0..<count {
            let folder = random.chance(15)
            var name = random.pick(stems) + (random.chance(50) ? " \(random.int(0...30))" : "")
            if !folder { let ext = random.pick(extensions); if !ext.isEmpty { name += "." + ext } }
            var anchor = false
            if folder, random.chance(20), let next = anchorsLeft.popLast() { name = next; anchor = true }
            let modified = now.addingTimeInterval(-Double(random.int(0...50 * 86_400)) + (random.chance(3) ? 86_400 * 2 : 0))
            // Imports arrive in bursts (batches a few seconds apart) or alone, some without a date.
            let added: Date? = random.chance(10) ? nil : now.addingTimeInterval(-Double(random.int(0...6)) * 600 - Double(random.int(0...8)))
            let created: Date? = random.chance(20) ? nil : modified.addingTimeInterval(-Double(random.int(0...10_000)))
            let kind = folder ? FileKind.folder : FileKind(extension: ExplorerArrangement.pathExtension(name))
            let duration: Double? = (kind == .video || kind == .audio) && random.chance(70) ? Double(random.int(0...600)) / 2 : nil
            items.append(ArrangeItem(id: "id-\(index)-\(random.int(0...999))", name: name,
                                     kind: folder ? .folder : FileKind(extension: ExplorerArrangement.pathExtension(name)),
                                     size: folder ? 0 : Int64(random.int(0...2_000_000)), modified: modified,
                                     deleted: random.chance(5) ? modified.addingTimeInterval(60) : nil, anchor: anchor,
                                     childCount: folder ? random.int(0...40) : nil, added: added, created: created, duration: duration))
        }
        return items
    }

    static func arrangeFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        for _ in 0..<cases {
            let items = randomItems(&random, count: random.int(0...160), now: now)
            var query = ItemQuery()
            if random.chance(30) { query.text = random.pick(["photo", "FILE", "é", "2", "zzz"]) }
            if random.chance(25) { query.kinds = Set((0..<random.int(1...3)).map { _ in random.pick(FileKind.allCases) }) }
            if random.chance(15) { query.minimumSize = Int64(random.int(0...1_500_000)) }
            if random.chance(15) { query.modifiedAfter = now.addingTimeInterval(-Double(random.int(0...30)) * 86_400) }
            let options = ExplorerArrangement.Options(sort: random.pick(SortKey.allCases), ascending: random.chance(50),
                                                      grouping: random.pick(ExplorerGrouping.allCases),
                                                      order: KindOrder(KindOrder.standard.shuffled(using: &random)))
            var manual: [String: Int] = [:]
            if options.sort == .manual { for item in items where random.chance(60) { manual[item.id] = random.int(0...50) } }
            guard let result = try? ExplorerArrangement.arrange(items, query: query, options: options, manual: manual) else {
                check(false, "arrange threw without a throwing checkpoint"); continue
            }
            let expected = items.filter { query.matches($0) }
            check(result.items.map(\.id).sorted() == expected.map(\.id).sorted(), "result is exactly the matching items")
            // Shuffled input gives the same order: the comparator is total.
            if let again = try? ExplorerArrangement.arrange(items.shuffled(using: &random), query: query, options: options, manual: manual) {
                check(again.items.map(\.id) == result.items.map(\.id), "order does not depend on input order")
            }
            // Sections partition the items, in order, with unique identifiers.
            var cursor = 0
            for section in result.sections {
                check(section.range.lowerBound == cursor && !section.range.isEmpty, "sections are contiguous and nonempty")
                cursor = section.range.upperBound
            }
            check(cursor == result.items.count, "sections cover every item")
            check(Set(result.sections.map(\.id)).count == result.sections.count, "section identifiers are unique")
            switch options.grouping {
            case .none:
                check(result.items.isEmpty ? result.sections.isEmpty : result.sections.count == 1, "one run without grouping")
                if let firstFile = result.items.firstIndex(where: { $0.kind != .folder }) {
                    check(!result.items[firstFile...].contains { $0.kind == .folder }, "folders come first")
                }
            case .kind:
                let ranks = result.sections.compactMap { $0.kind.map(options.order.rank) }
                check(ranks == ranks.sorted() && ranks.count == result.sections.count, "kind sections follow the chosen order")
                for section in result.sections { check(result.items[section.range].allSatisfy { $0.kind == section.kind }, "items sit in their kind section") }
            }
            // Within a section: anchors lead in their fixed order, then the sort key holds.
            for section in result.sections {
                let run = Array(result.items[section.range])
                let anchors = run.prefix { $0.anchor }
                check(!run.dropFirst(anchors.count).contains { $0.anchor }, "standard folders lead their section")
                let anchorOrder = anchors.map { FolderSequence.anchors.firstIndex(of: $0.name) ?? 99 }
                check(anchorOrder == anchorOrder.sorted(), "standard folders keep their fixed order")
                let rest = Array(run.dropFirst(anchors.count))
                guard rest.count > 1 else { continue }
                let batches = referenceBatches(expected)
                for index in 1..<rest.count {
                    let a = rest[index - 1], b = rest[index]
                    if options.grouping == .none, a.kind == .folder, b.kind != .folder { continue }
                    if options.grouping == .none, a.kind != .folder, b.kind == .folder { check(false, "file before folder"); continue }
                    var key = 0
                    switch options.sort {
                    case .name: key = NaturalKey.compare(NaturalKey(a.name), NaturalKey(b.name))
                    case .date:
                        let x = (a.deleted ?? a.modified), y = (b.deleted ?? b.modified)
                        key = x == y ? 0 : (x < y ? -1 : 1)
                    case .size:
                        let x = a.kind == .folder ? Int64(a.childCount ?? 0) : a.size, y = b.kind == .folder ? Int64(b.childCount ?? 0) : b.size
                        key = x == y ? 0 : (x < y ? -1 : 1)
                    case .kind: key = a.kind.rank == b.kind.rank ? 0 : (a.kind.rank < b.kind.rank ? -1 : 1)
                    case .created: key = order((a.created ?? a.modified), (b.created ?? b.modified))
                    case .imported:
                        key = order(batches[a.id] ?? 0, batches[b.id] ?? 0)
                        if key == 0 { key = order(a.modified, b.modified) }
                    case .length:
                        if (a.duration == nil) != (b.duration == nil) { check(a.duration != nil, "unknown lengths come last"); continue }
                        key = order(a.duration ?? 0, b.duration ?? 0)
                    case .manual:
                        let x = manual[a.id] ?? Int.max, y = manual[b.id] ?? Int.max
                        if x != y { check(x < y, "manual places in order"); continue }
                        key = order(batches[a.id] ?? 0, batches[b.id] ?? 0)
                        if key == 0 { key = order(a.modified, b.modified) }
                        check(key <= 0, "manual leftovers in import order"); continue
                    }
                    check(options.ascending ? key <= 0 : key >= 0, "sorted by \(options.sort) \(options.ascending ? "ascending" : "descending"): \(a.name) / \(b.name)")
                }
            }
        }
    }

    static func order<V: Comparable>(_ x: V, _ y: V) -> Int { x == y ? 0 : (x < y ? -1 : 1) }
    /// Independent batch reference: every arrival joins the batch of the previous arrival when
    /// it is at most the gap later; a batch is named by its first arrival.
    static func referenceBatches(_ items: [ArrangeItem]) -> [String: Double] {
        let arrivals = items.map { ($0.id, ($0.added ?? $0.created ?? $0.modified).timeIntervalSinceReferenceDate) }.sorted { $0.1 < $1.1 }
        var result: [String: Double] = [:]
        var start = 0.0, previous = -Double.infinity
        for (id, time) in arrivals {
            if time - previous > SortKey.importBatchGap { start = time }
            result[id] = start; previous = time
        }
        return result
    }

    static func cancellationCheck() {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var random = Random(state: 7)
        let items = randomItems(&random, count: 5_000, now: now)
        struct Stop: Error {}
        var calls = 0
        do {
            _ = try ExplorerArrangement.arrange(items, query: ItemQuery(), options: .init()) {
                calls += 1
                if calls == 3 { throw Stop() }
            }
            check(false, "a throwing checkpoint stops the arrangement")
        } catch { check(error is Stop && calls == 3, "the checkpoint's error ends the work") }
    }

    static func timing() {
        let now = Date()
        var random = Random(state: 11)
        let items = randomItems(&random, count: 100_000, now: now)
        for (label, options) in [("name", ExplorerArrangement.Options()), ("kind groups by date", .init(sort: .date, ascending: false, grouping: .kind))] {
            let start = Date()
            let result = try? ExplorerArrangement.arrange(items, query: ItemQuery(), options: options)
            let elapsed = Date().timeIntervalSince(start)
            check(result?.items.count == items.count, "100,000 items arranged")
            print("EXPLORER arrange 100,000 items (\(label)): \(Int(elapsed * 1000)) ms")
            check(elapsed < 10, "100,000 items arrange within 10 s on the host (took \(elapsed) s)")
        }
    }
}

extension ExplorerChecks {
    /// Live frame times, crop placement and the stored choice: the spec's examples, then random
    /// inputs that must never leave the video, the frame or the valid encodings.
    static func thumbnailChecks(seed: UInt64, cases: Int) {
        check(LiveFramePlan.times(start: 0, end: 4, count: 5, duration: 60) == [0, 1, 2, 3, 4], "4 s with 5 frames: one per second, both ends included")
        check(LiveFramePlan.times(start: 10, end: 12, count: 2, duration: nil) == [10, 12], "two frames are the two ends")
        check(LiveFramePlan.times(start: 3, end: 9, count: 1, duration: 60) == [3, 9], "fewer than two frames become two")
        check(LiveFramePlan.times(start: 8, end: 10, count: 3, duration: 10).last == 10 - LiveFramePlan.tail, "the last frame stays inside the video")
        check(LiveFramePlan.interval(start: 0, end: 4, count: 5) == 1, "frames show at their real spacing")
        check(LiveFramePlan.interval(start: 0, end: 600, count: 3) == 1 && LiveFramePlan.interval(start: 0, end: 0.1, count: 60) == 1.0 / 30, "spacing kept between 1/30 s and 1 s")
        let late = LiveFramePlan.segment(start: 9.95, end: 9.95, duration: 10)
        check(abs(late.start - 9.9) < 1e-9 && abs(late.end - 10) < 1e-9, "a segment keeps its minimum length inside the video")
        check(ThumbnailPlan.defaultStillTime(duration: 600) == 10 && ThumbnailPlan.defaultStillTime(duration: 30) == 3 && ThumbnailPlan.defaultStillTime(duration: nil) == 0, "automatic still a moment in")
        check(ThumbnailPlan.bucket(pixels: 88) == 128 && ThumbnailPlan.bucket(pixels: 360) == 384 && ThumbnailPlan.bucket(pixels: 5000) == 1024, "render sizes cover the cell")
        func near(_ a: ThumbnailCrop, _ b: ThumbnailCrop) -> Bool { abs(a.x - b.x) + abs(a.y - b.y) + abs(a.width - b.width) + abs(a.height - b.height) < 1e-9 }
        check(near(ThumbnailCrop.centered(aspect: 16.0 / 9), ThumbnailCrop(x: (1 - 9.0 / 16) / 2, y: 0, width: 9.0 / 16, height: 1)), "wide frames crop their middle")
        check(near(CropPlacement().crop(aspect: 16.0 / 9), ThumbnailCrop.centered(aspect: 16.0 / 9)), "the first placement is the middle square")
        let still = ThumbnailChoice.still(at: 2.5)
        check(ThumbnailChoice(encoded: still.encoded()) == still && still.encoded().count == 37, "a still round-trips")
        check(ThumbnailChoice(encoded: Data([1, 2, 0]) + Data(count: 34)) == nil, "a live choice with no frames is refused")
        var random = Random(state: seed)
        func value(_ range: ClosedRange<Int>, _ scale: Double) -> Double { random.chance(3) ? [Double.nan, .infinity, -1][random.int(0...2)] : Double(random.int(range)) / scale }
        for _ in 0..<cases {
            // Frame times.
            let duration: Double? = random.chance(10) ? nil : value(1...100_000, 10)
            let start = value(0...200_000, 10), end = value(0...200_000, 10), count = random.int(-3...340)
            let times = LiveFramePlan.times(start: start, end: end, count: count, duration: duration)
            check(times.count == LiveFramePlan.clampedCount(count), "frame count clamped to 2...300")
            check(times.allSatisfy { $0.isFinite && $0 >= 0 } && times == times.sorted(), "finite ascending times: \(times)")
            if let duration, duration.isFinite, duration > 0 { check(times.allSatisfy { $0 < duration }, "times inside the video: \(times) / \(duration)") }
            if start.isFinite, end.isFinite, start >= 0, end >= start, duration == nil {
                check(abs(times[0] - start) < 1e-9 && abs(times[times.count - 1] - end) < 1e-9, "first and last frames are the segment's ends")
                let step = (end - start) / Double(times.count - 1)
                check(zip(times, times.dropFirst()).allSatisfy { abs(($1 - $0) - step) < 1e-6 }, "evenly spaced")
            }
            let interval = LiveFramePlan.interval(start: start, end: end, count: count)
            check(interval >= 1.0 / 30 - 1e-12 && interval <= 1, "display interval bounded")
            if let duration, duration.isFinite, duration > 0 {
                let segment = LiveFramePlan.segment(start: start, end: end, duration: duration)
                check(segment.start >= 0 && segment.end <= duration + 1e-9 && segment.end - segment.start >= min(duration, LiveFramePlan.minimumLength) - 1e-9, "segment inside the video")
            }
            // The long axis still spans the box; only the short axis may be padded.
            let aspect = random.chance(3) ? [Double.nan, 0, -2][random.int(0...2)] : Double(random.int(1...4000)) / 1000
            let placement = CropPlacement(zoom: value(-100...2000, 100), offsetX: value(-5000...5000, 100), offsetY: value(-5000...5000, 100)).clamped(aspect: aspect)
            let crop = placement.crop(aspect: aspect, matte: random.chance(50) ? .black : .adaptive)
            check(min(crop.width, crop.height) <= 1 + 1e-8, "at least one axis fills the square")
            check(crop.valid, "crop or letterbox inside its pan bounds: \(crop)")
            if aspect.isFinite, aspect > 0 {
                check(abs(crop.width * aspect - crop.height) < 1e-6, "crop square in pixels: \(crop) at \(aspect)")
                let back = CropPlacement(crop: crop, aspect: aspect).crop(aspect: aspect)
                check(abs(back.x - crop.x) < 1e-6 && abs(back.y - crop.y) < 1e-6 && abs(back.width - crop.width) < 1e-6, "placement round-trips its crop")
            }
            // Stored choices: valid ones round-trip, random bytes never decode to an invalid one.
            let live = random.chance(50)
            let choice = ThumbnailChoice(mode: live ? .live : .still, start: value(0...100_000, 10), end: value(0...200_000, 10), frames: random.int(0...310),
                                         crop: random.chance(50) ? nil : crop, motion: LiveMotion(backAndForth: random.chance(50), speed: random.pick(LiveMotion.Speed.allCases)))
            if choice.valid { check(ThumbnailChoice(encoded: choice.encoded()) == choice, "choice round-trips") }
            var bytes = choice.encoded()
            if !bytes.isEmpty { bytes[random.int(0...bytes.count - 1)] ^= UInt8(random.int(1...255)) }
            if let decoded = ThumbnailChoice(encoded: random.chance(10) ? bytes.prefix(random.int(0...bytes.count)) : bytes) { check(decoded.valid, "decoded choices are valid") }
        }
    }
}

// MARK: Batch rename

extension ExplorerChecks {
    /// Random names, folders and rules: the plan only ever allows valid, distinct names that do
    /// not meet a kept name, keeps extensions when asked, changes nothing for identity rules, and
    /// never traps on any pattern.
    static func renamePlannerFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let stems = ["IMG_0001", "img_0001", "Report", "report", "Été", "ÉTÉ", "a", " spaced  name ", "trail.", "Clip (2)", "صورة", "x".padding(toLength: 250, withPad: "y", startingAt: 0), ""]
        let extensions = ["jpg", "JPG", "mp4", "tar.gz", "", "a.b"]
        let patterns = [#"\d+"#, #"(IMG)_(\d+)"#, "(", "[", "img", "É", #"^\s+|\s+$"#, ".", "*", "(a|b)*c", "x"]
        for _ in 0..<cases {
            var items: [RenameInput] = []
            for _ in 0..<random.int(0...14) {
                let folder = random.chance(20)
                var name = random.pick(stems)
                if !folder, random.chance(80) { let ext = random.pick(extensions); if !ext.isEmpty { name += "." + ext } }
                if name.isEmpty { name = "n" }
                items.append(RenameInput(name: name, folder: folder, parent: random.pick(["p", "q"])))
            }
            let operation: RenameRule.Operation
            switch random.int(0...4) {
            case 0: operation = .replace(find: random.pick(patterns), with: random.pick(["", "Photo $1", "-", "/", "."]), regex: random.chance(50), ignoreCase: random.chance(50))
            case 1: operation = .add(text: random.pick(["", " old", "new ", ".", "/", "2024 "]), atEnd: random.chance(50))
            case 2: operation = .number(text: random.pick(["", "Trip", " "]), start: random.int(-5...99_999), digits: random.int(0...12), placement: random.pick(RenameRule.Placement.allCases))
            case 3: operation = .changeCase(random.pick(RenameRule.CaseStyle.allCases))
            default: operation = .trim
            }
            let rule = RenameRule(operation, keepExtension: random.chance(70))
            var taken: [String: Set<String>] = [:]
            for parent in ["p", "q"] where random.chance(50) { taken[parent] = [FileNaming.key(random.pick(["Report", "Trip 01", "photo 1.jpg", "IMG_0001.jpg"]))] }
            let plan = RenamePlanner.plan(items, rule: rule, taken: taken)
            check(plan.names.count == items.count && plan.problems.count == items.count, "one name and one verdict per item")
            check(plan == RenamePlanner.plan(items, rule: rule, taken: taken), "planning is deterministic")
            var seen: [String: Set<String>] = [:]
            for (index, item) in items.enumerated() where plan.problems[index] == nil {
                let name = plan.names[index]
                check(RenamePlanner.problem(name, from: item.name) == nil && (!name.hasPrefix(".") || item.name.hasPrefix(".")), "accepted names are valid: \(name)")
                let key = FileNaming.key(name)
                check(seen[item.parent, default: []].insert(key).inserted, "accepted names are distinct per folder")
                check(taken[item.parent]?.contains(key) != true, "accepted names do not meet a kept item")
                let parts = FileNaming.split(item.name, folder: item.folder)
                if rule.keepExtension, !parts.ext.isEmpty { check(name.hasSuffix("." + parts.ext), "the extension is kept: \(item.name) → \(name)") }
            }
            if plan.canApply { check(plan.problems.allSatisfy { $0 == nil } && plan.changed > 0, "apply only when every name works") }
            check(plan.changed == zip(items, plan.names).filter { $0.0.name != $0.1 }.count, "changed counts real changes")
            // Identity rules change nothing.
            let identity = RenamePlanner.plan(items, rule: RenameRule(.add(text: "", atEnd: random.chance(50)), keepExtension: rule.keepExtension), taken: taken)
            check(identity.names == items.map(\.name) && identity.changed == 0 && !identity.canApply, "an empty addition changes nothing")
            // Case changes are idempotent.
            if case .changeCase(let style) = operation, style != .title {
                for (index, item) in items.enumerated() {
                    let once = plan.names[index]
                    check(RenamePlanner.rename(once, folder: item.folder, index: index, rule: rule) == once, "case change applied twice is applied once")
                }
            }
        }
    }
}
