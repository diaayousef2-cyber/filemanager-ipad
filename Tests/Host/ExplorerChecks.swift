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
        previewPlanChecks(seed: seed &+ 4, cases: max(2_000, cases / 10))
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
    static func previewPlanChecks(seed: UInt64, cases: Int) {
        let spread = PreviewPlan.times(duration: 100, start: 0, segment: 4, count: 3)
        check(spread.count == 3 && zip(spread, [5.0, 50, 95]).allSatisfy { abs($0 - $1) < 1e-9 }, "spread frames cover the video")
        check(PreviewPlan.times(duration: 100, start: 20, segment: 4, count: 4) == [20, 21, 22, 23], "segment frames are evenly spaced")
        check(PreviewPlan.times(duration: 10, start: 9, segment: 4, count: 2) == [6, 8], "a late segment moves back inside the video")
        check(PreviewPlan.times(duration: .nan, start: 3, segment: 4, count: 8) == [0], "unknown duration gives one frame")
        check(PreviewPlan.posterTime(duration: 600, chosen: 0) == 10 && PreviewPlan.posterTime(duration: 30, chosen: 0) == 3, "poster a moment in")
        check(PreviewPlan.posterTime(duration: 30, chosen: 12) == 12 && PreviewPlan.posterTime(duration: nil, chosen: 0) == 0, "chosen poster kept")
        var random = Random(state: seed)
        for _ in 0..<cases {
            let duration = random.chance(5) ? [Double.nan, .infinity, -1, 0][random.int(0...3)] : Double(random.int(1...100_000)) / 10
            let start = random.chance(30) ? 0 : (random.chance(5) ? -Double(random.int(0...5)) : Double(random.int(0...200_000)) / 10)
            let segment = random.chance(5) ? .nan : Double(random.int(0...600)) / 10
            let count = random.int(-3...40)
            let times = PreviewPlan.times(duration: duration, start: start, segment: segment, count: count)
            check(!times.isEmpty && times.count <= PreviewPlan.maximumFrames, "frame count bounded")
            check(times.allSatisfy { $0.isFinite && $0 >= 0 }, "finite nonnegative times")
            if duration.isFinite, duration > 0 {
                check(times.count == min(max(1, count), PreviewPlan.maximumFrames), "requested frame count")
                check(times.allSatisfy { $0 < duration }, "times inside the video: \(times) / \(duration)")
                check(times == times.sorted(), "times ascend")
            }
            let poster = PreviewPlan.posterTime(duration: duration.isFinite && duration > 0 ? duration : nil, chosen: start)
            check(poster.isFinite && poster >= 0, "poster time valid")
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
                check(RenamePlanner.problem(name) == nil && !name.hasPrefix("."), "accepted names are valid: \(name)")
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
