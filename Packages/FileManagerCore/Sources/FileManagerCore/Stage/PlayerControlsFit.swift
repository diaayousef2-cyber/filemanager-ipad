import Foundation

/// Which controls a picture of this size shows, always in the same order; what does not fit is in its menu.
/// A one-target pane uses its menu itself to show the current speed. Sizes in points.
public struct PaneControls: Equatable, Sendable {
    public enum Control: Int, CaseIterable, Sendable {
        case close, sound, play, back, forward, timeline, time, speed, minimize, expand, menu, grip
        public var width: Double {
            switch self { case .speed: return PaneControls.speed; case .timeline: return PaneControls.leastTimeline; case .time: return 48; case .grip: return 36; default: return PaneControls.button }
        }
    }
    public static let button = 44.0, speed = 52.0, leastTimeline = 64.0
    /// Around the rows.
    public let margin: Double
    public let top: [Control]
    public let bottom: [Control]
    /// Number of 44-point photo controls that actually fit after reserving the grip.
    public let photoSlots: Int
    public var compactSpeed: Bool { top.contains(.menu) && !top.contains(.speed) && !bottom.contains(.speed) }
    /// Play stands in the middle of a narrow picture; in a wide one it leads the bottom row and the picture stays free.
    public let playInMiddle: Bool
    /// A narrow picture's timeline has a row of its own, where the height allows one.
    public let timelineRow: Bool

    /// `resizable`: the bottom corner is kept for the resize grip.
    public init(width: Double, height: Double, resizable: Bool) {
        let height = height.isFinite ? height : 0
        let width = width.isFinite ? max(0, width) : 0
        margin = height < 104 || width < Self.button + 8 ? 0 : 4
        let room = width - 2 * margin
        // The important ones first, shown in the order of the cases.
        func fitting(_ wanted: [Control], _ start: [Control] = []) -> [Control] {
            var chosen = start, left = room - start.reduce(0) { $0 + $1.width }
            for control in wanted where control.width <= left { chosen.append(control); left -= control.width }
            return chosen.sorted { $0.rawValue < $1.rawValue }
        }
        guard height >= Self.button, room >= Self.button else {
            top = []; bottom = []; photoSlots = 0; playInMiddle = false; timelineRow = false
            return
        }
        guard height >= 104 else {
            // Even a single target must reach the rest of the player.
            top = fitting([.menu, .play, .speed, .close, .expand, .timeline, .sound]); bottom = []; photoSlots = 0
            playInMiddle = false; timelineRow = false
            return
        }
        let grip: [Control] = resizable ? [.grip] : []
        let photoRoom = max(0, room - (resizable ? Control.grip.width : 0))
        photoSlots = Int(min(3, photoRoom / Self.button))
        top = fitting([.menu, .close, .expand, .sound, .minimize])
        let wide = room >= (grip + [.play, .speed, .timeline]).reduce(0) { $0 + $1.width }
        playInMiddle = !wide && height >= 156
        timelineRow = !wide && height >= 188
        if wide {
            var row = fitting([.play, .speed, .timeline, .time], grip)
            // Ten seconds back and forward come together, and leave the timeline some length.
            if room - row.reduce(0, { $0 + $1.width }) >= 2 * Self.button + 60 { row = fitting([.back, .forward], row) }
            bottom = row
        } else {
            bottom = fitting(playInMiddle ? [.speed] + (top.contains(.sound) ? [] : [.sound]) : [.speed, .play], grip)
        }
    }
}

/// The full-screen player's bar: the transport stays in the middle, and each side takes as many controls as
/// fit, the important ones first.
public struct PlayerBarFit: Equatable, Sendable {
    public let center: Double
    public let side: Double
    /// Previous and Next stand beside the transport.
    public let ends: Bool

    public init(width: Double, button: Double = 44, play: Double = 56, gap: Double = 6) {
        let width = width.isFinite ? max(0, width) : 0
        let short = 2 * button + play + 2 * gap, long = short + 2 * (button + gap)
        // Two controls on each side come before Previous and Next.
        ends = (width - long) / 2 >= 2 * button + 20
        center = ends ? long : short
        side = max(0, (width - center) / 2)
    }
    /// How many of these controls (their widths, the important ones first) a side holds.
    public func count(_ widths: [Double]) -> Int {
        var left = side, count = 0
        for width in widths { guard width.isFinite, width <= left else { break }; left -= width; count += 1 }
        return count
    }
}
