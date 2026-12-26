// The media stage (core folder Stage/): the window state machine under random operation
// sequences, layout of docks and floating pictures, throwing, resizing, pinching and arranging.
import Foundation
import Core

enum StageChecks {
    static func run(seed: UInt64, cases: Int) {
        examples()
        stateFuzz(seed: seed, cases: max(200, cases / 10))
        geometryFuzz(seed: seed &+ 1, cases: cases)
        groupFuzz(seed: seed &+ 2, cases: max(500, cases / 20))
        StageControlChecks.run(seed: seed &+ 3, cases: cases)
    }

    /// Picture groups: random groups opened on random stages (adding or replacing) keep the stage
    /// valid, and any chain of moves and deletions leaves only valid, non-empty groups whose covers
    /// and syncs name their own members.
    static func groupFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let paths = ["Projects/a.mp4", "Projects/Nested/b.mov", "Pictures/c.png", "Downloads/d.mp3", "Projects-2/e.mp4", "f.gif"]
        let folders = ["Projects", "Projects/Nested", "Pictures", "Downloads", "Projects-2", "Archive", "f.gif"]
        for run in 0..<cases {
            var groups: [PictureGroup] = []
            for _ in 0..<random.int(1...4) {
                var members: [PictureGroupMember] = []
                for _ in 0..<random.int(1...6) {
                    let placement: StagePlacement = random.chance(50) ? .floating : .docked(random.pick(StageDockSide.allCases))
                    var playback = PictureGroupPlayback()
                    playback.seconds = Double(random.int(0...600)); playback.rate = random.pick([0.5, 1, 2])
                    if random.chance(30) { playback.loop = ABLoop(start: 1, end: random.chance(50) ? 3 : nil) }
                    let path = random.pick(paths)
                    members.append(PictureGroupMember(source: PlaylistReference(path: path), name: (path as NSString).lastPathComponent, kind: random.pick(["video", "audio", "image"]),
                                                      placement: placement, minimized: random.chance(25), frame: randomRect(&random), opacity: Double(random.int(0...150)) / 100,
                                                      playback: playback, queue: (0..<random.int(0...3)).map { _ in PlaylistReference(path: random.pick(paths)) }))
                }
                let cover: PictureGroupCover = random.chance(30) ? .mosaic : (random.chance(50) ? .frame(member: random.pick(members).id, seconds: 2) : .live(member: random.pick(members).id))
                groups.append(PictureGroups.sanitized(PictureGroup(name: "G\(groups.count)", members: members, cover: cover, synced: random.chance(50) ? members.prefix(2).map(\.id) : [])))
            }
            check((try? PictureGroups.validate(groups, privateMode: false)) != nil, "generated groups are valid (run \(run))")
            // Recapturing the same windows (even in another order or with duplicate paths)
            // must preserve their individual cover/thumbnail slots and sync membership.
            for group in groups {
                let captured = random.chance(50) ? Array(group.members.reversed()) : group.members
                let updated = PictureGroups.updating(group, members: captured, docks: group.docks, synced: group.synced)
                check(updated.members == captured && updated.cover == group.cover, "stable group recapture (run \(run))")
                let expectedSync = group.synced.count >= 2 ? group.synced : []
                check(updated.synced == expectedSync, "stable group syncs (run \(run))")
                let unique = PictureGroups.references(in: group, includingQueues: true)
                let expectedFiles = Set(group.members.flatMap { [$0.source] + $0.queue })
                check(unique.count == expectedFiles.count && Set(unique) == expectedFiles, "deduplicated queue resolution (run \(run))")
            }
            // Opening on a random stage.
            var state = StageState()
            for n in 0..<random.int(0...5) {
                if random.chance(20) { state.openMain(UUID()) } else { state.openPicture(UUID()) }
                if n % 2 == 0, let last = state.windows.last, last.mode != .main { state.dock(last.id, side: random.pick(StageDockSide.allCases)) }
            }
            let group = random.pick(groups), replacing = random.chance(50)
            let before = state.windows.count, ids = group.members.map { _ in UUID() }
            let result = state.openGroup(PictureGroups.windows(group, ids: ids), docks: group.docks, replacing: replacing)
            check(result.opened == Set(ids), "every member opens (run \(run))")
            check(state.windows.count == before - result.removed.count + ids.count, "nothing else changes (run \(run))")
            if replacing { check(state.windows.filter { $0.mode != .main && !ids.contains($0.id) }.isEmpty, "replacing leaves only the group's pictures (run \(run))") }
            for (member, id) in zip(group.members, ids) {
                check(state.window(id)?.mode.minimized == member.minimized && state.window(id)?.mode.placement == member.placement, "each where it was (run \(run))")
            }
            invariants(state, "group run \(run)")
            // Moves and deletions.
            for _ in 0..<random.int(1...5) {
                let source = random.pick(folders + paths), destination: String? = random.chance(40) ? nil : random.pick(["Documents", "Documents/Moved", "Archive/Old"])
                // Nothing moves into itself.
                if let destination, destination.hasPrefix(source + "/") { continue }
                guard let next = PictureGroups.relocated(groups, from: source, to: destination) else {
                    let touched = groups.contains { $0.members.contains { member in ([member.source] + member.queue).contains { $0.path == source || $0.path?.hasPrefix(source + "/") == true } } }
                    check(!touched, "nil only when nothing referred to it (run \(run))")
                    continue
                }
                groups = next
                check((try? PictureGroups.validate(groups, privateMode: false)) != nil, "relocated groups stay valid (run \(run))")
                for group in groups {
                    check(!group.members.isEmpty, "no empty group (run \(run))")
                    let ids = Set(group.members.map(\.id))
                    if let member = group.cover.member { check(ids.contains(member), "cover names a member (run \(run))") }
                    check(group.synced.allSatisfy(ids.contains) && group.synced.count != 1, "syncs name members (run \(run))")
                    for member in group.members { check(member.source.path.map { $0 != source && !$0.hasPrefix(source + "/") } ?? false, "nothing points at the old place (run \(run))") }
                }
            }
        }
        print("STAGE_GROUP_FUZZ cases=\(cases)")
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
        check(state.pictureCount == 6, "six pictures")
        state.openMain(id(9))
        check(state.main?.id == id(9) && state.pictureCount == 6, "a main opens beside six pictures")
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
        check(layout.frames[id(2)] == StageRect(x: 0, y: 0, width: 500, height: 399) && layout.frames[id(3)] == StageRect(x: 0, y: 401, width: 500, height: 399), "16:9 pictures stack in a tall dock")
        check(layout.order == [id(1), id(2), id(3)], "order main then docked")
        layoutState.place(id(3), at: .dock(.leading, 0))
        check(StageLayout.make(layoutState, bounds: bounds).frames[id(3)]?.y == 0, "moved within the dock")
        layoutState.bringToFront(id(2))
        check(layoutState.docked(.leading).map(\.id) == [id(3), id(2)], "a tap on a docked picture moves nothing")
        // Swapping docked pictures, a floating one pushing in, and the drop target under a finger.
        layoutState.openPicture(id(4)); layoutState.dock(id(4), side: .trailing)
        check(layoutState.place(id(4), at: .swap(id(2))) && layoutState.window(id(4))?.mode == .shown(.docked(.leading)) && layoutState.window(id(2))?.mode == .shown(.docked(.trailing)), "docked pictures swap sides")
        check(layoutState.docked(.leading).map(\.id) == [id(3), id(4)], "and places")
        layoutState.openPicture(id(5))
        let before = StageLayout.make(layoutState, bounds: bounds)
        let over = before.frames[id(3)] ?? .zero
        check(StageLayout.target(x: over.midX, y: over.midY, dragging: id(5), state: layoutState, layout: before, bounds: bounds, edge: 36) == nil, "a floating picture over a docked one floats over it")
        check(StageLayout.target(x: 5, y: over.midY, dragging: id(5), state: layoutState, layout: before, bounds: bounds, edge: 36) != nil, "at that side's edge it docks")
        check(StageLayout.target(x: over.midX, y: over.midY, dragging: id(4), state: layoutState, layout: before, bounds: bounds, edge: 36) == .swap(id(3)), "a docked one swaps")
        check(StageLayout.target(x: 990, y: 400, dragging: id(5), state: layoutState, layout: before, bounds: bounds, edge: 36) != nil, "the edge zone docks")
        check(StageLayout.target(x: 550, y: 400, dragging: id(5), state: layoutState, layout: before, bounds: bounds, edge: 36) == nil, "nowhere in the middle")
        layoutState.place(id(5), at: .dock(.leading, 0))
        check(layoutState.docked(.leading).map(\.id) == [id(5), id(3), id(4)], "pushed in front")

        // Tiles: wide media in a tall area stack; side by side when the area is wide.
        let tall = StageLayout.tiles([16.0 / 9, 16.0 / 9], in: StageRect(x: 0, y: 0, width: 400, height: 800))
        check(tall.count == 2 && tall[0].width == 400 && tall[1].y > tall[0].y, "stacked \(tall)")
        let wide = StageLayout.tiles([9.0 / 16, 9.0 / 16, 9.0 / 16], in: StageRect(x: 0, y: 0, width: 1200, height: 600))
        check(wide.count == 3 && wide[1].x > wide[0].x && wide[1].y == wide[0].y, "side by side \(wide)")
        let four = StageLayout.tiles([16.0 / 9, 16.0 / 9, 16.0 / 9, 16.0 / 9], in: StageRect(x: 0, y: 0, width: 800, height: 450))
        check(four[1].x > four[0].x && four[2].y > four[0].y, "a 2 × 2 grid \(four)")

        // No limit on pictures or docked pictures; pushing the divider away puts the dock away.
        var many = StageState()
        for n in 1...30 { check(many.openPicture(id(n)), "picture \(n) of many") }
        for n in 1...9 { check(many.dock(id(n), side: .leading), "nine share a side") }
        check(many.dock(id(10), side: .trailing), "another side")
        check(many.minimizeDock(.leading) && many.docked(.leading).isEmpty && many.minimized.count == 9, "the dock goes to the shelf")
        check(many.restore(id(2)) && many.window(id(2))?.mode == .shown(.docked(.leading)), "back to its dock")
        // Another library opening takes windows away; they come back as they were.
        var library = many
        let away = library.take(Set([id(2), id(10), id(11)]))
        check(away.count == 3 && library.window(id(2)) == nil, "taken away")
        check(library.adopt(away).count == 3 && library.window(id(2))?.mode == .shown(.docked(.leading)) && library.window(id(10))?.mode == .shown(.docked(.trailing)), "back in their places")
        // Arranging tiles the floating pictures without overlap.
        var tiled = StageState()
        for n in 1...7 { tiled.openPicture(id(n)) }
        tiled.dock(id(7), side: .trailing)
        var tileAspects: [UUID: Double] = [:]
        for n in 1...6 { tileAspects[id(n)] = 16.0 / 9 }
        check(tiled.arrange(size: bounds, aspects: tileAspects), "arranged")
        let tiles = (1...6).compactMap { tiled.window(id($0))?.frame }
        for (a, first) in tiles.enumerated() {
            check(first.x >= 0 && first.y >= 0 && first.maxX <= 1.000001 && first.maxY <= 1.000001, "tile inside \(first)")
            check(abs(first.width * 1000 / (first.height * 800) - 16.0 / 9) < 0.001, "tile keeps the shape")
            for second in tiles[(a + 1)...] { check(first.maxX <= second.x + 0.000001 || second.maxX <= first.x + 0.000001 || first.maxY <= second.y + 0.000001 || second.maxY <= first.y + 0.000001, "tiles apart") }
        }
        check(tiled.window(id(7))?.mode == .shown(.docked(.trailing)), "docked pictures stay")
        check(tiled.minimizeAll() && tiled.minimized.count == 7 && tiled.window(id(7))?.mode == .minimized(.docked(.trailing)), "all to the shelf")
        let twoDocks = StageLayout.make(many, bounds: bounds)
        check(twoDocks.frames[id(2)]?.height == 800 && twoDocks.content.width < 1000, "one picture fills its dock")
        // A pulled player shrinks around the finger, which it follows.
        let pulledFrame = StageSnap.pulled(bounds, anchorX: 0.5, anchorY: 0.25, dx: 30, dy: 220)
        let scale = StageSnap.pullScale(dy: 220, height: 800)
        check(abs(pulledFrame.x + 0.5 * pulledFrame.width - (500 + 30)) < 0.001 && abs(pulledFrame.y + 0.25 * pulledFrame.height - (200 + 220)) < 0.001 && abs(pulledFrame.width - 1000 * scale) < 0.001, "the finger's point stays under it \(pulledFrame)")
        check(StageSnap.pullScale(dy: -50, height: 800) == 1 && StageSnap.pullScale(dy: 1e6, height: 800) == 0.3, "pull scale bounds")
        let fit = StageSnap.fitted(StageRect(x: 0, y: 0, width: 400, height: 400), aspect: 2)
        check(fit == StageRect(x: 0, y: 100, width: 400, height: 200), "fitted \(fit)")
        // Resistance past a limit: less and less, never more than the dimension.
        check(MediaGeometry.rubber(0, dimension: 100) == 0 && MediaGeometry.rubber(50, dimension: 100) < 50 && MediaGeometry.rubber(1e9, dimension: 100) <= 100 && MediaGeometry.rubber(-50, dimension: 100) < 0, "rubber band")
        var wanted = MediaViewport(); wanted.zoom = 0.5; wanted.x = 0.3
        let stretch = MediaGeometry.stretch(wanted: wanted, allowed: MediaViewport(), width: 1000, height: 800)
        check(stretch.zoom < 1 && stretch.zoom > 0.5 && stretch.x > 0 && stretch.x < 300, "stretch \(stretch)")

        // Floating pictures may hang off an edge, never entirely.
        let off = StageSnap.keepVisible(StageRect(x: -900, y: 900, width: 300, height: 200), bounds, keep: 60)
        check(off.maxX == 60 && off.y == 740 && off.width == 300, "kept on the stage \(off)")
        let up = StageSnap.keepVisible(StageRect(x: 800, y: -500, width: 300, height: 200), bounds, keep: 60)
        check(up.x == 800 && up.maxY == 60, "hangs off the top \(up)")
        let pinched = StageSnap.pinch(StageRect(x: 100, y: 100, width: 320, height: 180), by: 2, dx: 50, dy: 20, aspect: 16.0 / 9, area: bounds, minimum: 120, keep: 60)
        check(abs(pinched.width - 640) < 0.001 && abs(pinched.midX - 310) < 0.001 && abs(pinched.midY - 210) < 0.001, "pinch scales and moves \(pinched)")
        let grown = StageSnap.resizeFree(StageRect(x: 800, y: 600, width: 160, height: 90), corner: .bottomTrailing, dx: 320, dy: 0, aspect: 16.0 / 9, area: bounds, minimum: 120, keep: 60)
        check(abs(grown.width - 480) < 0.001 && grown.x == 800 && grown.y == 600, "a corner picture still grows \(grown)")
        check(StageSnap.dockZone(x: 10, y: 400, bounds: bounds, edge: 40) == .leading, "leading zone")
        check(StageSnap.dockZone(x: 500, y: 790, bounds: bounds, edge: 40) == .bottom, "bottom zone")
        check(StageSnap.dockZone(x: 500, y: 400, bounds: bounds, edge: 40) == nil, "no zone in the middle")
        check(StageSnap.thrownAway(StageRect(x: 300, y: 300, width: 180, height: 100), velocityX: 400, velocityY: 3000, bounds: bounds), "a quick flick down puts it away")
        check(!StageSnap.thrownAway(StageRect(x: 800, y: 300, width: 180, height: 100), velocityX: 6000, velocityY: 0, bounds: bounds), "a throw to the side never puts it away")
        check(!StageSnap.thrownAway(StageRect(x: 300, y: 300, width: 180, height: 100), velocityX: 0, velocityY: -6000, bounds: bounds), "nor a throw up")
        check(!StageSnap.thrownAway(StageRect(x: 300, y: 300, width: 180, height: 100), velocityX: 0, velocityY: 1200, bounds: bounds), "a slow one down stays")
        check(!StageSnap.thrownAway(StageRect(x: 300, y: 300, width: 180, height: 100), velocityX: 3000, velocityY: 3000, bounds: bounds), "a diagonal one stays")
        glideExamples(bounds)
        liftExamples()
        dropExamples()
        editExamples()
        let resized = StageSnap.resize(StageRect(x: 100, y: 100, width: 320, height: 180), corner: .bottomTrailing, dx: 160, dy: 0, aspect: 16.0 / 9, bounds: bounds, minimum: 120)
        check(abs(resized.width - 480) < 0.001 && abs(resized.height - 270) < 0.001 && resized.x == 100 && resized.y == 100, "corner resize \(resized)")
        let fromTop = StageSnap.resize(StageRect(x: 300, y: 300, width: 320, height: 180), corner: .topLeading, dx: -160, dy: 0, aspect: 16.0 / 9, bounds: bounds, minimum: 120)
        check(abs(fromTop.maxX - 620) < 0.001 && abs(fromTop.maxY - 480) < 0.001, "opposite corner fixed \(fromTop)")
    }

    /// Throws: friction, the edge's overshoot and return, diagonals, flights that end.
    static func glideExamples(_ bounds: StageRect) {
        func fly(_ frame: StageRect, _ vx: Double, _ vy: Double) -> (glide: StageGlide, minX: Double, maxX: Double, minY: Double, maxY: Double, time: Double) {
            var glide = StageGlide(frame: frame, velocityX: vx, velocityY: vy, bounds: bounds)
            var minX = frame.x, maxX = frame.x, minY = frame.y, maxY = frame.y
            while !glide.step(1.0 / 120) { minX = min(minX, glide.frame.x); maxX = max(maxX, glide.frame.x); minY = min(minY, glide.frame.y); maxY = max(maxY, glide.frame.y) }
            return (glide, minX, maxX, minY, maxY, glide.elapsed)
        }
        let open = fly(StageRect(x: 300, y: 300, width: 180, height: 100), 1000, 0)
        check(abs(open.glide.frame.x - (300 + 1000 * StageGlide.friction)) < 5 && open.glide.frame.y == 300, "a throw on open ground travels speed × friction \(open.glide.frame)")
        check(open.time < 1.2, "and stops soon \(open.time)")
        let side = fly(StageRect(x: 700, y: 300, width: 180, height: 100), 3000, 0)
        check(side.maxX > bounds.maxX - 180 + 20, "thrown at the side it runs past the edge \(side.maxX)")
        check(side.maxX <= bounds.maxX - 180 + 90 + 0.5, "but at most half the picture \(side.maxX)")
        check(abs(side.glide.frame.maxX - bounds.maxX) < 0.001, "and comes back to rest whole, against it \(side.glide.frame)")
        let diagonal = fly(StageRect(x: 300, y: 300, width: 160, height: 90), 600, 600)
        check(abs((diagonal.glide.frame.x - 300) - (diagonal.glide.frame.y - 300)) < 0.5 && diagonal.glide.frame.x > 340, "a diagonal stays diagonal \(diagonal.glide.frame)")
        let corner = fly(StageRect(x: 600, y: 500, width: 200, height: 120), 4000, 4000)
        check(abs(corner.glide.frame.maxX - bounds.maxX) < 0.001 && abs(corner.glide.frame.maxY - bounds.maxY) < 0.001, "into a corner it rests in it \(corner.glide.frame)")
        let off = fly(StageRect(x: -150, y: 300, width: 200, height: 120), 0, 0)
        check(off.glide.frame.x == bounds.minX && off.time < 1.5, "hanging off an edge, a throw brings it whole \(off.glide.frame)")
        let huge = fly(StageRect(x: 0, y: 0, width: 2000, height: 100), -500, 0)
        check(abs(huge.glide.frame.midX - bounds.midX) < 0.001, "larger than the bounds it centers \(huge.glide.frame)")
        // A gentle release past an edge stays tucked away (enough of it left to pull back).
        var tucked = StageGlide(frame: StageRect(x: -120, y: 300, width: 200, height: 120), velocityX: -300, velocityY: 0, bounds: bounds, keep: 60)
        while !tucked.step(1.0 / 120) {}
        check(tucked.frame.maxX == bounds.minX + 60 && tucked.elapsed < 1.5, "a gentle release hangs off the edge \(tucked.frame)")
        var stays = StageGlide(frame: StageRect(x: -100, y: 300, width: 200, height: 120), velocityX: 0, velocityY: 200, bounds: bounds, keep: 60)
        while !stays.step(1.0 / 120) {}
        check(stays.frame.x == -100 && stays.frame.y > 300, "one already hanging keeps hanging \(stays.frame)")
        var broken = StageGlide(frame: StageRect(x: .nan, y: 0, width: 10, height: 10), velocityX: 1, velocityY: 1, bounds: bounds)
        check(broken.step(0.01), "a broken frame never flies")
    }

    /// Swiping the player up lifts it; moving back down sets it down; small moves change nothing.
    static func liftExamples() {
        var lift = PullLift()
        check(!lift.update(dy: -10) && !lift.lifted, "a little up is nothing")
        check(lift.update(dy: -40) && lift.lifted, "up lifts")
        check(!lift.update(dy: -200) && lift.lifted, "further up stays lifted")
        check(!lift.update(dy: -160) && lift.lifted, "a little back down stays lifted")
        check(lift.update(dy: -140) && !lift.lifted, "back down sets it down")
        check(!lift.update(dy: -150) && !lift.lifted, "a wobble does not lift again")
        check(lift.update(dy: -180) && lift.lifted, "up again lifts again")
        var down = PullLift()
        check(!down.update(dy: 200) && !down.update(dy: 10) && !down.lifted, "pulling down and back to the start is no lift")
        check(down.update(dy: -30) && down.lifted, "above the start it is")
        check(!down.update(dy: .nan), "nan ignored")
        let scale = StageSnap.liftScale(width: 1000, height: 800, aspect: 16.0 / 9, target: 250)
        check(abs(scale - 0.25) < 0.0001, "lift scale \(scale)")
        check(StageSnap.liftScale(width: 1000, height: 800, aspect: nil, target: 5000) == 1 && StageSnap.liftScale(width: 0, height: 800, aspect: nil, target: 10) == 1, "lift scale bounds")
        let lifted = StageSnap.pulled(StageRect(x: 0, y: 0, width: 1000, height: 800), anchorX: 0.5, anchorY: 0.5, dx: 0, dy: -100, scale: 0.25)
        check(lifted.width == 250 && abs(lifted.midY - 300) < 0.001, "lifted frame \(lifted)")
    }

    static func dropExamples() {
        var state = StageState()
        let ids = (0..<3).map { _ in UUID() }
        for id in ids { state.openPicture(id); state.dock(id, side: .trailing) }
        let bounds = StageRect(x: 0, y: 0, width: 1000, height: 900)
        let layout = StageLayout.make(state, bounds: bounds)
        let frames = ids.compactMap { layout.frames[$0] }
        check(frames.count == 3, "three docked")
        check(StageLayout.dropPosition(x: frames[1].midX, y: frames[1].minY + 5, side: .trailing, state: state, layout: layout) == 1, "upper half: before")
        check(StageLayout.dropPosition(x: frames[1].midX, y: frames[1].maxY - 5, side: .trailing, state: state, layout: layout) == 2, "lower half: after")
        check(StageLayout.dropPosition(x: 999, y: 899, side: .trailing, state: state, layout: layout) == 3, "past the last: the end")
        check(StageLayout.dropPosition(x: 10, y: 10, side: .leading, state: state, layout: layout) == nil, "an empty side has no place")
        check(StageLayout.dropPosition(x: .nan, y: 10, side: .trailing, state: state, layout: layout) == nil, "nan")
        // The answer depends on the point alone: the same point always gives the same place.
        var random = Random(state: 7)
        for _ in 0..<2000 {
            let x = Double(random.int(0...1000)), y = Double(random.int(0...900))
            let first = StageLayout.dropPosition(x: x, y: y, side: .trailing, state: state, layout: layout)
            check(first == StageLayout.dropPosition(x: x, y: y, side: .trailing, state: state, layout: layout) && (first ?? -1) >= 0 && (first ?? 9) <= 3, "stable drop place")
        }
    }

    static func editExamples() {
        func piece(_ s: Double, _ d: Double, _ t: Double, _ td: Double, empty: Bool = false) -> TrackSegmentTimes {
            TrackSegmentTimes(sourceStart: s, sourceDuration: d, targetStart: t, targetDuration: td, empty: empty)
        }
        check(EditedRecording.plain([]) && EditedRecording.plain([piece(0, 10, 0, 10)]) && EditedRecording.plain([piece(0.1, 10, 0, 10)]), "plain recordings")
        check(!EditedRecording.plain([piece(4, 6, 0, 6)]), "trimmed")
        check(!EditedRecording.plain([piece(0, 2, 0, 2), piece(2, 2, 2, 8), piece(4, 2, 10, 2)]), "slow motion")
        check(!EditedRecording.plain([piece(0, 0, 0, 1, empty: true)]) && !EditedRecording.plain([piece(.nan, 1, 0, 1)]), "empty or broken")
    }

    static func invariants(_ state: StageState, _ context: String) {
        check(state.windows.filter { $0.mode == .main }.count <= 1, "one main: " + context)
        check(state.windows.filter { $0.mode.expanded }.count <= 1, "one full-screen picture: " + context)
        check(Set(state.windows.map(\.id)).count == state.windows.count, "unique windows: " + context)
        for window in state.windows {
            let keep = StageState.visibleFraction - 0.000001
            check(window.frame.finite && window.frame.maxX >= keep && window.frame.x <= 1 - keep && window.frame.maxY >= keep && window.frame.y <= 1 - keep, "frame on the stage: " + context)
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
                switch random.int(0...18) {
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
                case 14:
                    let target: StageDockTarget = random.chance(50) ? .dock(random.pick(StageDockSide.allCases), random.int(-2...8)) : .swap(random.pick(ids.isEmpty ? [fresh] : ids))
                    let count = state.windows.count
                    state.place(known, at: target)
                    check(state.windows.count == count, "placing keeps every window")
                case 16 where random.chance(30):
                    let before = state.windows.map(\.id)
                    if random.chance(50) {
                        var aspects: [UUID: Double] = [:]
                        for window in state.windows where random.chance(70) { aspects[window.id] = random.chance(10) ? .nan : Double(random.int(1...400)) / 100 }
                        state.arrange(size: StageRect(x: 0, y: 0, width: Double(random.int(1...3000)), height: Double(random.int(1...3000))), aspects: aspects)
                    } else {
                        state.minimizeAll()
                        check(!state.windows.contains { if case .shown = $0.mode { return true }; return false }, "nothing left on screen")
                    }
                    check(state.windows.map(\.id) == before, "arranging and putting away keep every window in its order")
                case 15:
                    let side = random.pick(StageDockSide.allCases), members = state.docked(side).map(\.id)
                    state.minimizeDock(side)
                    check(state.docked(side).isEmpty && members.allSatisfy { state.window($0)?.mode == .minimized(.docked(side)) }, "the dock goes to the shelf")
                case 17:
                    // A library switch: windows taken away come back; JSON (the sealed form) round-trips.
                    let before = state
                    let taken = state.take(Set(state.windows.filter { _ in random.chance(50) }.map(\.id)))
                    state.adopt(taken)
                    check(Set(state.windows.map(\.id)) == Set(before.windows.map(\.id)), "every window comes back")
                    if let data = try? JSONEncoder().encode(state), let decoded = try? JSONDecoder().decode(StageState.self, from: data) { check(decoded == state, "codable round trip") }
                    else { check(false, "state encodes") }
                default:
                    check(state.sanitized(keeping: Set(state.windows.map(\.id))) == state, "a valid state survives sanitizing")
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
                check(frame.finite && frame.width > 0 && frame.height > 0 && frame.maxY > 0 && frame.maxX > 0 && frame.minX < width && frame.minY < height,
                      "floating on the stage \(frame) in \(width)x\(height): " + context)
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
            let frame = points()
            let keep = Double(random.int(0...120))
            func visible(_ rect: StageRect) -> Bool {
                let needX = min(keep, rect.width, bounds.width) - 0.001, needY = min(keep, rect.height, bounds.height) - 0.001
                return rect.finite && min(rect.maxX, bounds.maxX) - max(rect.minX, bounds.minX) >= needX && min(rect.maxY, bounds.maxY) - max(rect.minY, bounds.minY) >= needY
            }
            if frame.finite {
                let kept = StageSnap.keepVisible(frame, bounds, keep: keep)
                check(visible(kept) && kept.width == frame.width && kept.height == frame.height, "kept visible \(kept) \(bounds)")
            }
            let vx = Double(random.int(-9000...9000)), vy = random.chance(5) ? .nan : Double(random.int(-9000...9000))
            // A throw from anywhere, at any speed, lands whole inside the bounds (centered when larger).
            let hang: Double? = random.chance(30) ? keep : nil
            var glide = StageGlide(frame: frame, velocityX: vx, velocityY: vy, bounds: bounds, keep: hang)
            var steps = 0
            while !glide.step(1.0 / 120) { steps += 1; if steps > 2000 { break } }
            if frame.finite, hang != nil {
                check(glide.settled && visible(glide.frame), "a gentle release rests with enough on the stage \(glide.frame) \(bounds)")
            } else if frame.finite {
                let landed = glide.frame
                check(glide.settled && landed.width == frame.width && landed.height == frame.height, "glide lands \(landed)")
                let fitsX = frame.width <= bounds.width, fitsY = frame.height <= bounds.height
                check(!fitsX || (landed.minX >= bounds.minX - 0.001 && landed.maxX <= bounds.maxX + 0.001), "glide whole on x \(landed) \(bounds)")
                check(!fitsY || (landed.minY >= bounds.minY - 0.001 && landed.maxY <= bounds.maxY + 0.001), "glide whole on y \(landed) \(bounds)")
            }
            _ = StageSnap.thrownAway(frame, velocityX: vx, velocityY: vy, bounds: bounds)
            let aspect: Double? = random.chance(30) ? nil : (random.chance(5) ? .infinity : Double(random.int(1...500)) / 100)
            let minimum = Double(random.int(0...400))
            if frame.finite, frame.width > 0, frame.height > 0 {
                let start = StageSnap.inside(frame, bounds)
                let resized = StageSnap.resize(start, corner: random.pick(StageSnap.Corner.allCases), dx: Double(random.int(-4000...4000)), dy: random.chance(5) ? .nan : Double(random.int(-4000...4000)), aspect: aspect, bounds: bounds, minimum: minimum)
                check(resized.finite && resized.width > 0 && resized.height > 0, "resize finite \(resized)")
                check(resized.minX >= bounds.minX - 0.001 && resized.maxX <= bounds.maxX + 0.001 && resized.minY >= bounds.minY - 0.001 && resized.maxY <= bounds.maxY + 0.001, "resize inside \(resized) \(bounds)")
                let pinchScale = random.chance(5) ? Double.nan : Double(random.int(1...400)) / 100
                let scaled = StageSnap.pinch(start, by: pinchScale, dx: 0, dy: 0, aspect: aspect, area: bounds, minimum: minimum, keep: keep)
                if let aspect, aspect > 0.05, aspect < 20, scaled.width < bounds.width - 0.01, scaled.height < bounds.height - 0.01, scaled.width >= min(minimum, bounds.width, bounds.height), scaled.height >= min(minimum, bounds.width, bounds.height) {
                    check(abs(scaled.width / scaled.height - aspect) < 0.01 * aspect, "pinch keeps the shape \(scaled) aspect \(aspect) bounds \(bounds) minimum \(minimum)")
                }
                let pinched = StageSnap.pinch(start, by: random.chance(5) ? .nan : Double(random.int(1...400)) / 100, dx: Double(random.int(-3000...3000)), dy: Double(random.int(-3000...3000)), aspect: aspect, area: bounds, minimum: minimum, keep: keep)
                check(visible(pinched) && pinched.width <= bounds.width + 0.001 && pinched.height <= bounds.height + 0.001, "pinch on the stage \(pinched)")
                let free = StageSnap.resizeFree(start, corner: random.pick(StageSnap.Corner.allCases), dx: Double(random.int(-4000...4000)), dy: Double(random.int(-4000...4000)), aspect: aspect, area: bounds, minimum: minimum, keep: keep)
                check(visible(free) && free.width > 0 && free.width <= bounds.width + 0.001 && free.height <= bounds.height + 0.001, "free resize on the stage \(free)")
                let floating = StageLayout.floating(frame, aspect: aspect, area: bounds, minimum: minimum)
                check(floating.finite && floating.minX >= bounds.minX - 0.001 && floating.maxX <= bounds.maxX + 0.001 && floating.minY >= bounds.minY - 0.001 && floating.maxY <= bounds.maxY + 0.001, "floating inside")
            }
            // Tiles fill their area without overlapping, whatever the shapes.
            let tileArea = StageRect(x: Double(random.int(-50...50)), y: Double(random.int(-50...50)), width: Double(random.int(1...2000)), height: Double(random.int(1...2000)))
            let shapes: [Double?] = (0..<random.int(1...14)).map { _ in random.chance(15) ? nil : (random.chance(5) ? .nan : Double(random.int(1...500)) / 100) }
            let cells = StageLayout.tiles(shapes, in: tileArea)
            check(cells.count == shapes.count, "a cell each")
            for (n, cell) in cells.enumerated() {
                check(cell.finite && cell.minX >= tileArea.minX - 0.001 && cell.maxX <= tileArea.maxX + 0.001 && cell.minY >= tileArea.minY - 0.001 && cell.maxY <= tileArea.maxY + 0.001, "cell inside \(cell) \(tileArea)")
                for other in cells[(n + 1)...] where cell.width > 0.01 && other.width > 0.01 && cell.height > 0.01 && other.height > 0.01 {
                    check(min(cell.maxX, other.maxX) - max(cell.minX, other.minX) <= 0.001 || min(cell.maxY, other.maxY) - max(cell.minY, other.minY) <= 0.001, "cells apart")
                }
            }
            var wanted = MediaViewport(); wanted.zoom = Double(random.int(-10...2000)) / 100; wanted.x = Double(random.int(-500...500)) / 100; wanted.y = random.chance(5) ? .nan : Double(random.int(-500...500)) / 100
            let stretched = MediaGeometry.stretch(wanted: wanted, allowed: wanted.bounded, width: Double(random.int(0...3000)), height: Double(random.int(1...3000)))
            check(stretched.zoom.isFinite && stretched.zoom > 0.5 && stretched.zoom < 1.31 && stretched.x.isFinite && stretched.y.isFinite, "stretch bounded \(stretched)")
            if let side = StageSnap.dockZone(x: Double(random.int(-100...3100)), y: Double(random.int(-100...3100)), bounds: bounds, edge: Double(random.int(1...80))) {
                check(StageDockSide.allCases.contains(side), "dock side")
            }
        }
    }
}

extension StageState {
    var pictureCount: Int { windows.filter { $0.mode != .main }.count }
}
