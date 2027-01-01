import Foundation

/// Widths kept free at a bar's ends.
struct CornerRoom: Equatable {
    var leading: CGFloat = 0
    var trailing: CGFloat = 0

    /// Geometry only, so it can be checked: `leading` and `trailing` are the buttons' middles from the window's
    /// edges (nil when that corner is empty), `middle` their height.
    static func of(bar: CGRect, window: CGSize, leading: CGFloat?, trailing: CGFloat?, middle: CGFloat, size: CGFloat = 44, gap: CGFloat = 8) -> CornerRoom {
        guard bar.minY < middle + size / 2, bar.maxY > middle - size / 2, bar.width > 0 else { return CornerRoom() }
        var room = CornerRoom()
        if let leading { room.leading = min(bar.width / 2, max(0, leading + size / 2 + gap - bar.minX)) }
        if let trailing { room.trailing = min(bar.width / 2, max(0, bar.maxX - (window.width - trailing - size / 2 - gap))) }
        return room
    }
}
