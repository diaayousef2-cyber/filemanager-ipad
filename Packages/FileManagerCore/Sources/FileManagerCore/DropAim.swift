import Foundation

/// What a finger with dragged rows means to one row of the list: beside it, which makes room between the rows, or the
/// row itself. The edges mean "beside", the middle means the row. Going to the middle of a row never moves that row:
/// coming from its left, its left edge asks for the room that is there already, and so from every other side.
public enum DropAim: Equatable, Sendable {
    case before, onto, after
    /// Nothing new: the room stays where it is.
    case keep

    /// What the row can do with what is dragged.
    public enum Taker: Sendable, CaseIterable {
        /// A folder or an album that takes it.
        case container
        /// A file it could share a new folder with. Its edges are wider, because most drags across files only arrange.
        case partner
        case none
    }
    public enum Flow: Equatable, Sendable {
        case lines
        case tiles(rightToLeft: Bool)
    }
    /// Between two lines of tiles a finger this far from a tile is still on its way to it.
    static let lane = 24.0

    /// - Parameters:
    ///   - frame: where the row is drawn now.
    ///   - arranges: rows can be put between these rows. Otherwise the whole row counts.
    ///   - last: the last answer for the same row. It holds on a little, so that a trembling finger changes nothing.
    public static func read(x: Double, y: Double, in frame: StageRect, flow: Flow, taker: Taker, arranges: Bool, last: DropAim? = nil) -> DropAim {
        guard x.isFinite, y.isFinite, frame.finite, frame.width > 0, frame.height > 0 else { return .keep }
        let inside = frame.contains(x: x, y: y)
        guard arranges else { return inside && taker != .none ? .onto : .keep }
        let along: Double, length: Double
        switch flow {
        case .lines: along = y - frame.minY; length = frame.height
        case .tiles(let rightToLeft):
            if x >= frame.minX, x <= frame.maxX, !inside {
                let away = y < frame.minY ? frame.minY - y : y - frame.maxY
                return away <= lane ? .keep : y < frame.minY ? .before : .after
            }
            along = rightToLeft ? frame.maxX - x : x - frame.minX; length = frame.width
        }
        if along < 0 { return .before }
        if along > length { return .after }
        let slack = min(8, length * 0.08)
        guard taker != .none else {
            let middle = length / 2 + (last == .before ? slack : last == .after ? -slack : 0)
            return along < middle ? .before : .after
        }
        let edge = (taker == .container ? min(44, length * 0.22) : length * 0.3) + (last == .onto ? -slack : last == .before || last == .after ? slack : 0)
        return along < edge ? .before : along > length - edge ? .after : .onto
    }

    /// The first place the dragged rows take beside row `item`; `lifted` are their own places, ascending.
    public static func slot(beside item: Int, after: Bool, lifted: [Int]) -> Int {
        var low = 0, high = lifted.count
        while low < high { let middle = (low + high) / 2; if lifted[middle] < item { low = middle + 1 } else { high = middle } }
        return item - low + (after ? 1 : 0)
    }
}

/// Where dragged folders cannot go: into themselves and into what lies in them.
public enum DropReach {
    /// - Parameter chain: a place and everything it lies in.
    public static func closed<Place: Hashable>(_ chain: [Place], to dragged: Set<Place>) -> Bool { !dragged.isEmpty && chain.contains(where: dragged.contains) }
    /// A public folder and those it lies in, without the top level.
    public static func chain(ofPublic path: String) -> [String] {
        var chain: [String] = [], parts = path.split(separator: "/", omittingEmptySubsequences: true)
        while !parts.isEmpty { chain.append(parts.joined(separator: "/")); parts.removeLast() }
        return chain
    }
}
