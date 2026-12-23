// The player's and the editors' pure rules: which controls fit, the crop frame, the cut, places in a queue.
import Foundation
import Core

enum StageControlChecks {
    static func run(seed: UInt64, cases: Int) {
        fits()
        crop(seed: seed, cases: cases)
        trim(seed: seed &+ 1, cases: cases)
        queues(seed: seed &+ 2, cases: max(500, cases / 20))
        lyrics(seed: seed &+ 3, cases: max(500, cases / 20))
    }

    /// Every picture from the smallest size on holds its controls, and a wider one never loses any.
    static func fits() {
        for resizable in [true, false] {
            for height in [60.0, 79, 104, 140, 156, 188, 400] {
                var last = 0
                for width in stride(from: 140.0, through: 1400, by: 1) {
                    let fit = PaneControls(width: width, height: height, resizable: resizable)
                    for row in [fit.top, fit.bottom] {
                        check(row.reduce(0) { $0 + $1.width } + 2 * fit.margin <= width, "controls fit \(width) × \(height): \(row)")
                        check(row == row.sorted { $0.rawValue < $1.rawValue } && Set(row).count == row.count, "in order \(row)")
                    }
                    let all = fit.top + fit.bottom
                    check(all.contains(.speed) && all.contains(.menu) && (fit.playInMiddle != all.contains(.play)), "speed, menu and play at \(width) × \(height): \(fit)")
                    check(!(fit.timelineRow && all.contains(.timeline)) && all.contains(.back) == all.contains(.forward), "one timeline at \(width) × \(height)")
                    check((fit.bottom.contains(.grip)) == (resizable && height >= 104), "room for the grip")
                    let count = all.count + (fit.playInMiddle ? 1 : 0)
                    check(count + 1 >= last, "a wider picture keeps its controls at \(width) × \(height)")
                    last = max(last, count)
                }
            }
        }
        check(PaneControls(width: 249, height: 140, resizable: true).top == [.close, .sound, .minimize, .expand, .menu], "the smallest film")
        check(PaneControls(width: 249, height: 140, resizable: true).bottom == [.play, .timeline, .speed, .grip], "and its bottom row")
        check(PaneControls(width: 140, height: 249, resizable: true).bottom == [.sound, .speed, .grip], "the smallest upright one")
        var sides = 0
        for width in stride(from: 200.0, through: 1400, by: 1) {
            let fit = PlayerBarFit(width: width)
            check(fit.center + 2 * fit.side <= max(width, fit.center) + 0.001, "bar fits \(width)")
            let count = fit.count([56, 56, 44, 44])
            if width >= 320 { check(count >= 1, "speed always shows at \(width)") }
            sides = max(sides, count)
        }
        check(sides == 4 && PlayerBarFit(width: 1000).ends && !PlayerBarFit(width: 320).ends, "a wide bar shows all")
        check(PlayerBarFit(width: .nan).side == 0 && PaneControls(width: .nan, height: .infinity, resizable: false).top.isEmpty, "odd sizes")
    }

    static func crop(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        func fraction() -> Double { Double(random.int(0...10_000)) / 10_000 }
        func inside(_ frame: CropFrame, _ what: String) {
            check(frame.x >= 0 && frame.y >= 0 && frame.maxX <= 1.0000001 && frame.maxY <= 1.0000001 && frame.width >= CropFrame.least - 1e-9 && frame.height >= CropFrame.least - 1e-9, "\(what): \(frame)")
            var edits = VideoEdits(); frame.write(to: &edits)
            check((try? edits.validate(duration: 10)) != nil, "\(what) is a valid edit: \(edits)")
            let back = CropFrame(edits)
            check(abs(back.x - frame.x) < 0.001 && abs(back.y - frame.y) < 0.001 && abs(back.width - frame.width) < 0.001 && abs(back.height - frame.height) < 0.001, "\(what) survives the edit: \(frame) \(back)")
        }
        for _ in 0..<cases {
            let start = CropFrame(x: fraction(), y: fraction(), width: fraction(), height: fraction())
            inside(start, "frame")
            let dx = fraction() * 3 - 1.5, dy = fraction() * 3 - 1.5
            inside(start.moved(dx: dx, dy: dy), "moved")
            check(abs(start.moved(dx: dx, dy: dy).width - start.width) < 1e-9, "moving keeps the size")
            let handle = random.pick(CropFrame.Handle.allCases)
            let free = start.resized(handle, dx: dx, dy: dy)
            inside(free, "resized \(handle)")
            // What was not touched stays.
            if handle.x >= 0 { check(abs(free.x - start.x) < 1e-9 || handle.x == 0 && abs(free.width - start.width) < 1e-9, "left edge stays \(handle)") }
            if handle.x <= 0 { check(abs(free.maxX - start.maxX) < 1e-9, "right edge stays \(handle)") }
            if handle.y >= 0 { check(abs(free.y - start.y) < 1e-9, "top edge stays \(handle)") }
            if handle.y <= 0 { check(abs(free.maxY - start.maxY) < 1e-9, "bottom edge stays \(handle)") }
            // A shape is kept from any frame that has it, wherever there is room for it.
            let shape = 0.25 + fraction() * 3.5
            let shaped = start.shaped(shape)
            inside(shaped, "shaped")
            check(abs(shaped.width / shaped.height - shape) < 0.001, "shape \(shape): \(shaped)")
            let held = shaped.resized(handle, dx: dx, dy: dy, shape: shape)
            inside(held, "resized with a shape")
            check(abs(held.width / held.height - shape) < 0.01, "shape kept \(handle) \(shape): \(held)")
            let pinched = shaped.pinched(by: 0.1 + fraction() * 4, dx: dx, dy: dy, shape: shape)
            inside(pinched, "pinched")
            check(abs(pinched.width / pinched.height - shape) < 0.01, "pinch keeps the shape: \(pinched)")
            var turned = start
            for _ in 0..<4 { turned = turned.turned; inside(turned, "turned") }
            check(abs(turned.x - start.x) < 1e-9 && abs(turned.y - start.y) < 1e-9 && turned.width == start.width, "four turns come back")
        }
        check(CropFrame(x: 0.1, y: 0.2, width: 0.3, height: 0.4).turned == CropFrame(x: 1 - 0.2 - 0.4, y: 0.1, width: 0.4, height: 0.3), "a quarter turn")
        var edits = VideoEdits(); edits.cropX = 0.1; edits.cropY = 0; edits.cropWidth = 0.5; edits.cropHeight = 0.25
        check(CropFrame(edits).y == 0.75, "the editor counts from the bottom")
        CropFrame(x: 0, y: 0, width: 0.99999, height: 1).write(to: &edits)
        check(edits.visualIdentity, "nearly everything is everything")
        let odd = CropFrame(x: .nan, y: .infinity, width: -.infinity, height: .nan)
        inside(odd, "odd numbers"); inside(odd.resized(.top, dx: .nan, dy: .infinity, shape: .nan), "odd resize"); inside(odd.pinched(by: .nan, dx: .nan, dy: 1), "odd pinch")
    }

    static func trim(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        func time() -> Double { Double(random.int(-20_000...120_000)) / 1_000 }
        for _ in 0..<cases {
            let duration = random.chance(10) ? Double(random.int(0...200)) / 1_000 : abs(time())
            var span = TrimSpan(start: time(), end: time(), duration: duration)
            for _ in 0..<4 {
                let before = span
                switch random.int(0...2) {
                case 0: span = span.startingAt(time()); check(span.end == before.end, "the end stays")
                case 1: span = span.endingAt(time()); check(span.start == before.start, "the start stays")
                default: span = span.moved(by: time()); check(abs(span.length - before.length) < 1e-6, "the length stays: \(before) \(span)")
                }
                check(span.start >= 0 && span.end <= duration && span.length >= min(TrimSpan.least, duration) - 1e-6, "a cut inside \(duration): \(span)")
                check((span.start...span.end).contains(span.holding(time())), "held inside")
            }
            if duration > 0.2 {
                var edits = VideoEdits(); edits.trimStart = span.start; edits.trimEnd = span.end
                check((try? edits.validate(duration: duration)) != nil, "a valid cut of \(duration): \(span)")
            }
        }
        check(TrimSpan(start: 0, end: 0, duration: 10).length >= 0.1 && TrimSpan(start: 0, end: 10, duration: 10).isWhole, "whole")
        check(TrimSpan(start: .nan, end: .infinity, duration: .nan).length == 0, "odd numbers")
    }

    static func queues(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<cases {
            let queue = Array(0..<random.int(0...60)), wanted = random.int(-3...62), hint = random.int(-5...70)
            var looked = 0
            let found = QueuePlace.find(in: queue, near: hint) { looked += 1; return $0 == wanted }
            check(found == queue.firstIndex(of: wanted), "found \(wanted) in \(queue.count) from \(hint)")
            check(looked <= queue.count, "each looked at once")
            if let found { check(looked <= 2 * abs(found - min(max(0, hint), queue.count - 1)) + 2, "near ones first") }
        }
    }

    static func lyrics(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<cases {
            let starts = (0..<random.int(0...40)).map { _ in Double(random.int(0...3_000)) / 10 }.sorted(), time = Double(random.int(-20...3_100)) / 10
            check(LyricsLine.index(at: time, starts: starts) == starts.lastIndex { $0 <= time + 0.05 }, "line at \(time)")
        }
        check(LyricsLine.index(at: .nan, starts: [0]) == nil, "odd time")
    }
}
