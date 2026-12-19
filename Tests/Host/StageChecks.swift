// The media stage (MediaStagePolicy.swift): the window state machine under random operation
// sequences, layout of docks and floating pictures, snapping, throwing, resizing and decoding.
import Foundation
import Core

enum StageChecks {
    static func run(seed: UInt64, cases: Int) {
        examples()
        stateFuzz(seed: seed, cases: max(200, cases / 10))
        geometryFuzz(seed: seed &+ 1, cases: cases)
        decodeFuzz(seed: seed &+ 2, cases: max(200, cases / 20))
    }

    static func id(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))! }

    static func examples() {
        var state = StageState()
        check(state.openMain(id(1)) == nil, "first main replaces nothing")
        check(state.openMain(id(2)) == id(1), "a second main replaces the first")
        check(state.windows.count == 1 && state.main?.id == id(2), "one main")
        check(state.toPicture(id(2)), "main becomes a picture")
        check(state.main == nil && state.window(id(2))?.mode == .shown(.floating), "picture floats")
        for n in 3...7 { check(state.openPicture(id(n)), "picture \(n) opens") }
        check(state.pictureCount == 6 && !state.openPicture(id(8)), "six pictures at most")
        state.openMain(id(9))
        check(state.main?.id == id(9) && state.pictureCount == 6, "a main opens beside six pictures")
        check(!state.toPicture(id(9)), "a seventh picture is refused")
        check(state.dock(id(3), side: .leading) && state.dock(id(4), side: .leading), "docking")
        check(state.minimize(id(5)), "minimize")
        check(state.expand(id(6)), "expand")
        check(state.expanded?.id == id(6), "expanded")
        check(state.window(id(3))?.mode == .minimized(.docked(.leading)) && state.window(id(3))?.parked == true, "docked picture parked")
        check(state.window(id(5))?.parked == false, "a picture minimized by hand is not parked")
        check(state.restore(id(7)), "restore while full screen")
        check(state.window(id(7))?.mode == .shown(.floating), "restored over the full-screen picture")
        check(state.collapse(), "collapse")
        check(state.window(id(3))?.mode == .shown(.docked(.leading)) && state.window(id(4))?.mode == .shown(.docked(.leading)), "parked pictures come back to their dock")
        check(state.window(id(5))?.mode == .minimized(.floating), "a picture minimized by hand stays on the shelf")
        check(state.expand(id(4)) && state.close(id(4)), "closing the full-screen picture")
        check(state.window(id(3))?.mode == .shown(.docked(.leading)), "closing it brings the parked ones back")
        check(!state.minimize(id(9)), "the main window does not minimize")

        // Layout: a leading dock of two, a main window beside it.
        var layoutState = StageState()
        layoutState.openMain(id(1)); layoutState.openPicture(id(2)); layoutState.openPicture(id(3))
        layoutState.dock(id(2), side: .leading); layoutState.dock(id(3), side: .leading); layoutState.setDock(.leading, size: 0.5)
        let bounds = StageRect(x: 0, y: 0, width: 1000, height: 800)
        let layout = StageLayout.make(layoutState, bounds: bounds)
        check(layout.content == StageRect(x: 500, y: 0, width: 500, height: 800), "content beside the dock: \(layout.content)")
        check(layout.frames[id(1)] == layout.content, "main fills the content")
        check(layout.frames[id(2)] == StageRect(x: 0, y: 0, width: 500, height: 399) && layout.frames[id(3)] == StageRect(x: 0, y: 401, width: 500, height: 399), "dock splits evenly")
        check(layout.order == [id(1), id(2), id(3)], "order main then docked")
        layoutState.reorder(id(3), to: 0)
        check(StageLayout.make(layoutState, bounds: bounds).frames[id(3)]?.y == 0, "reordered dock")

        // Snapping to a stage edge and to a neighbour.
        let snapped = StageSnap.snap(StageRect(x: 9, y: 300, width: 200, height: 100), bounds: bounds, others: [StageRect(x: 400, y: 0, width: 100, height: 100)], threshold: 12)
        check(snapped.frame.x == 0 && snapped.guides.contains(StageGuideCheck.vertical(0)), "edge snap \(snapped.frame)")
        let neighbour = StageSnap.snap(StageRect(x: 505, y: 30, width: 200, height: 100), bounds: bounds, others: [StageRect(x: 400, y: 0, width: 100, height: 100)], threshold: 12)
        check(neighbour.frame.x == 500, "neighbour snap \(neighbour.frame)")
        check(StageSnap.dockZone(x: 10, y: 400, bounds: bounds, edge: 40) == .leading, "leading zone")
        check(StageSnap.dockZone(x: 500, y: 790, bounds: bounds, edge: 40) == .bottom, "bottom zone")
        check(StageSnap.dockZone(x: 500, y: 400, bounds: bounds, edge: 40) == nil, "no zone in the middle")
        check(StageSnap.thrownAway(StageRect(x: 800, y: 300, width: 180, height: 100), velocityX: 4000, velocityY: 0, bounds: bounds), "throw away")
        check(!StageSnap.thrownAway(StageRect(x: 300, y: 300, width: 180, height: 100), velocityX: 900, velocityY: 0, bounds: bounds), "slow move stays")
        let resized = StageSnap.resize(StageRect(x: 100, y: 100, width: 320, height: 180), corner: .bottomTrailing, dx: 160, dy: 0, aspect: 16.0 / 9, bounds: bounds, minimum: 120)
        check(abs(resized.width - 480) < 0.001 && abs(resized.height - 270) < 0.001 && resized.x == 100 && resized.y == 100, "corner resize \(resized)")
        let fromTop = StageSnap.resize(StageRect(x: 300, y: 300, width: 320, height: 180), corner: .topLeading, dx: -160, dy: 0, aspect: 16.0 / 9, bounds: bounds, minimum: 120)
        check(abs(fromTop.maxX - 620) < 0.001 && abs(fromTop.maxY - 480) < 0.001, "opposite corner fixed \(fromTop)")
    }

    enum StageGuideCheck { static func vertical(_ x: Double) -> StageSnap.Guide { StageSnap.Guide(vertical: true, position: x) } }

    static func invariants(_ state: StageState, _ context: String) {
        check(state.windows.filter { $0.mode == .main }.count <= 1, "one main: " + context)
        check(state.windows.filter { $0.mode.expanded }.count <= 1, "one full-screen picture: " + context)
        check(state.pictureCount <= StageState.pictureLimit, "picture limit: " + context)
        check(Set(state.windows.map(\.id)).count == state.windows.count, "unique windows: " + context)
        for window in state.windows {
            check(window.frame.finite && window.frame.x >= 0 && window.frame.y >= 0 && window.frame.maxX <= 1.000001 && window.frame.maxY <= 1.000001, "frame inside: " + context)
            check(StageState.opacityRange.contains(window.opacity), "opacity: " + context)
            if window.parked { check(window.mode.minimized && state.expanded != nil, "parked only behind a full-screen picture: " + context) }
            if window.mode == .main { check(!window.passThrough, "main takes touches: " + context) }
        }
    }

    static func randomRect(_ random: inout Random) -> StageRect {
        func value() -> Double {
            switch random.int(0...14) {
            case 0: return .nan
            case 1: return .infinity
            case 2: return -.infinity
            case 3: return -Double(random.int(0...100)) / 10
            default: return Double(random.int(0...1200)) / 1000
            }
        }
        return StageRect(x: value(), y: value(), width: value(), height: value())
    }

    static func stateFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for run in 0..<cases {
            var state = StageState()
            var ids: [UUID] = []
            for step in 0..<random.int(1...60) {
                let known = ids.isEmpty ? id(0) : random.pick(ids)
                let fresh = id(random.int(1...40))
                switch random.int(0...16) {
                case 0: if let replaced = state.openMain(fresh) { check(!state.windows.contains { $0.id == replaced }, "replaced main removed") }
                case 1: state.openPicture(fresh, frame: random.chance(50) ? randomRect(&random) : nil)
                case 2: state.toPicture(known, frame: random.chance(30) ? randomRect(&random) : nil)
                case 3:
                    let before = state.pictureCount
                    if state.expand(known) { check(state.expanded?.id == known && state.pictureCount == before, "expand keeps the count") }
                case 4: state.collapse(); check(state.expanded == nil, "collapse ends full screen")
                case 5: state.minimize(known)
                case 6: if state.restore(known) { check(state.windows.last?.id == known, "restored in front") }
                case 7: state.close(known); check(state.window(known) == nil, "closed")
                case 8: state.dock(known, side: random.pick(StageDockSide.allCases))
                case 9: state.float(known, frame: randomRect(&random))
                case 10: state.bringToFront(known)
                case 11: state.setOpacity(known, randomRect(&random).x)
                case 12: state.setPassThrough(known, random.chance(50))
                case 13: state.setDock(random.pick(StageDockSide.allCases), size: randomRect(&random).width)
                case 14: state.reorder(known, to: random.int(-2...8))
                case 16 where random.chance(30):
                    var other = StageState(); other.openMain(id(random.int(41...45))); other.openPicture(id(random.int(46...50))); other.openPicture(fresh)
                    if random.chance(50) { other.expand(id(random.int(46...50))) }
                    let before = state.pictureCount
                    let adopted = state.adopt(other.windows)
                    check(adopted.allSatisfy { state.window($0) != nil }, "adopted windows exist")
                    check(state.pictureCount >= min(before, StageState.pictureLimit), "adopting keeps open pictures")
                case 15:
                    // A round trip through JSON changes nothing.
                    if let data = try? JSONEncoder().encode(state), let decoded = try? JSONDecoder().decode(StageState.self, from: data) { check(decoded == state, "codable round trip") }
                    else { check(false, "state encodes") }
                default:
                    let kept = Set(state.windows.map(\.id))
                    check(state.sanitized(keeping: kept) == state, "a valid state survives sanitizing (run \(run) step \(step))")
                }
                ids = state.windows.map(\.id) + (random.chance(20) ? [fresh] : [])
                invariants(state, "run \(run) step \(step)")
                layoutChecks(state, random: &random, context: "run \(run) step \(step)")
            }
        }
    }

    static func layoutChecks(_ state: StageState, random: inout Random, context: String) {
        let width = Double(random.int(1...2800)), height = Double(random.int(1...2800))
        let bounds = StageRect(x: 0, y: 0, width: width, height: height)
        let safe = random.chance(70) ? StageRect(x: Double(random.int(0...40)), y: Double(random.int(0...60)), width: width - 80, height: height - 100) : nil
        var aspects: [UUID: Double] = [:]
        for window in state.windows where random.chance(60) { aspects[window.id] = random.chance(10) ? .nan : Double(random.int(1...400)) / 100 }
        let layout = StageLayout.make(state, bounds: bounds, safe: safe, aspects: aspects, minimum: Double(random.int(0...300)))
        let tolerance = 0.0001
        func inside(_ rect: StageRect) -> Bool { rect.finite && rect.minX >= -tolerance && rect.minY >= -tolerance && rect.maxX <= width + tolerance && rect.maxY <= height + tolerance }
        check(inside(layout.content), "content inside: " + context)
        check(layout.content.width >= width * 0.2 - tolerance && layout.content.height >= height * 0.2 - tolerance, "content keeps a fifth: " + context)
        check(Set(layout.order).count == layout.order.count && Set(layout.order) == Set(layout.frames.keys), "order matches frames: " + context)
        for window in state.windows {
            let frame = layout.frames[window.id]
            switch window.mode {
            case .minimized: check(frame == nil, "minimized not laid out: " + context)
            case .main: check(state.expanded != nil ? frame == nil : frame == layout.content, "main fills content: " + context)
            case .expanded: check(frame == bounds, "full screen fills the stage: " + context)
            case .shown(.floating):
                guard let frame else { check(false, "floating laid out: " + context); continue }
                check(inside(frame) && frame.width > 0 && frame.height > 0, "floating inside \(frame) in \(width)x\(height): " + context)
            case let .shown(.docked(side)):
                guard let frame, let dock = layout.docks[side] else { check(false, "docked laid out: " + context); continue }
                check(frame.minX >= dock.minX - tolerance && frame.maxX <= dock.maxX + tolerance && frame.minY >= dock.minY - tolerance && frame.maxY <= dock.maxY + tolerance, "docked inside its dock: " + context)
                let overlapX = min(frame.maxX, layout.content.maxX) - max(frame.minX, layout.content.minX)
                let overlapY = min(frame.maxY, layout.content.maxY) - max(frame.minY, layout.content.minY)
                check(overlapX <= 0.001 || overlapY <= 0.001, "dock beside the content \(frame) \(layout.content): " + context)
            }
        }
    }

    static func geometryFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        for _ in 0..<cases {
            let bounds = StageRect(x: Double(random.int(-50...50)), y: Double(random.int(-50...50)), width: Double(random.int(1...3000)), height: Double(random.int(1...3000)))
            func points() -> StageRect {
                let rect = randomRect(&random)
                return StageRect(x: rect.x * 3000 - 300, y: rect.y * 3000 - 300, width: rect.width * 2000, height: rect.height * 2000)
            }
            let frame = points(), others = (0..<random.int(0...6)).map { _ in points() }
            let threshold = Double(random.int(0...40))
            let snapped = StageSnap.snap(frame, bounds: bounds, others: others, threshold: threshold)
            if frame.finite {
                let fits = frame.width <= bounds.width && frame.height <= bounds.height
                check(snapped.frame.finite, "snap finite")
                if fits {
                    check(snapped.frame.minX >= bounds.minX - 0.001 && snapped.frame.maxX <= bounds.maxX + 0.001 && snapped.frame.minY >= bounds.minY - 0.001 && snapped.frame.maxY <= bounds.maxY + 0.001, "snap inside")
                    check(snapped.frame.width == frame.width && snapped.frame.height == frame.height, "snap keeps the size")
                    let clamped = StageSnap.inside(frame, bounds)
                    check(abs(snapped.frame.x - clamped.x) <= threshold + 0.001 && abs(snapped.frame.y - clamped.y) <= threshold + 0.001, "snap moves at most the threshold")
                }
            }
            let vx = Double(random.int(-9000...9000)), vy = random.chance(5) ? .nan : Double(random.int(-9000...9000))
            let settled = StageSnap.settle(frame, velocityX: vx, velocityY: vy, bounds: bounds, others: others)
            if frame.finite { check(settled.finite, "settle finite") }
            _ = StageSnap.thrownAway(frame, velocityX: vx, velocityY: vy, bounds: bounds)
            let aspect: Double? = random.chance(30) ? nil : (random.chance(5) ? .infinity : Double(random.int(1...500)) / 100)
            let minimum = Double(random.int(0...400))
            if frame.finite, frame.width > 0, frame.height > 0 {
                let start = StageSnap.inside(frame, bounds)
                let resized = StageSnap.resize(start, corner: random.pick(StageSnap.Corner.allCases), dx: Double(random.int(-4000...4000)), dy: random.chance(5) ? .nan : Double(random.int(-4000...4000)), aspect: aspect, bounds: bounds, minimum: minimum)
                check(resized.finite && resized.width > 0 && resized.height > 0, "resize finite \(resized)")
                check(resized.minX >= bounds.minX - 0.001 && resized.maxX <= bounds.maxX + 0.001 && resized.minY >= bounds.minY - 0.001 && resized.maxY <= bounds.maxY + 0.001, "resize inside \(resized) \(bounds)")
                let scaled = StageSnap.scale(start, by: random.chance(5) ? .nan : Double(random.int(1...400)) / 100, aspect: aspect, bounds: bounds, minimum: minimum)
                check(scaled.finite && scaled.minX >= bounds.minX - 0.001 && scaled.maxX <= bounds.maxX + 0.001 && scaled.minY >= bounds.minY - 0.001 && scaled.maxY <= bounds.maxY + 0.001, "scale inside \(scaled)")
                if let aspect, aspect > 0.05, aspect < 20, scaled.width < bounds.width - 0.01, scaled.height < bounds.height - 0.01, scaled.width >= min(minimum, bounds.width, bounds.height), scaled.height >= min(minimum, bounds.width, bounds.height) {
                    check(abs(scaled.width / scaled.height - aspect) < 0.01 * aspect, "scale keeps the shape \(scaled) aspect \(aspect) bounds \(bounds) minimum \(minimum)")
                }
                let floating = StageLayout.floating(frame, aspect: aspect, area: bounds, minimum: minimum)
                check(floating.finite && floating.minX >= bounds.minX - 0.001 && floating.maxX <= bounds.maxX + 0.001 && floating.minY >= bounds.minY - 0.001 && floating.maxY <= bounds.maxY + 0.001, "floating inside")
            }
            if let side = StageSnap.dockZone(x: Double(random.int(-100...3100)), y: Double(random.int(-100...3100)), bounds: bounds, edge: Double(random.int(1...80))) {
                check(StageDockSide.allCases.contains(side), "dock side")
            }
        }
    }

    /// Damaged or hostile snapshots decode to a consistent state or not at all.
    static func decodeFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let modes = ["{\"main\":{}}", "{\"shown\":{\"_0\":{\"floating\":{}}}}", "{\"shown\":{\"_0\":{\"docked\":{\"_0\":\"leading\"}}}}",
                     "{\"minimized\":{\"_0\":{\"floating\":{}}}}", "{\"expanded\":{\"_0\":{\"docked\":{\"_0\":\"top\"}}}}", "{\"expanded\":{\"_0\":{\"floating\":{}}}}", "{\"bogus\":{}}"]
        for _ in 0..<cases {
            var windows: [String] = []
            for _ in 0..<random.int(0...12) {
                let rect = randomRect(&random)
                func number(_ value: Double) -> String { value.isFinite ? String(value) : "1e999" }
                windows.append("{\"id\":\"\(id(random.int(0...9)).uuidString)\",\"mode\":\(random.pick(modes)),\"frame\":{\"x\":\(number(rect.x)),\"y\":\(number(rect.y)),\"width\":\(number(rect.width)),\"height\":\(number(rect.height))},\"opacity\":\(number(randomRect(&random).x)),\"passThrough\":\(random.chance(50)),\"parked\":\(random.chance(50))}")
            }
            let json = "{\"windows\":[" + windows.joined(separator: ",") + "],\"docks\":{\"leading\":\(Double(random.int(-10...20)) / 10),\"trailing\":0.4,\"top\":0.4,\"bottom\":0.4}}"
            guard let decoded = try? JSONDecoder().decode(StageState.self, from: Data(json.utf8)) else { continue }
            let kept = Set((0...9).filter { _ in random.chance(80) }.map(id))
            let clean = decoded.sanitized(keeping: kept)
            invariants(clean, "decoded")
            check(clean.windows.allSatisfy { kept.contains($0.id) }, "only kept windows")
            check(clean.sanitized(keeping: kept) == clean, "sanitizing is stable")
            var layoutRandom = random
            layoutChecks(clean, random: &layoutRandom, context: "decoded")
        }
    }
}
