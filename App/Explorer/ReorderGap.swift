import Foundation
import FileManagerCore

/// Where the rows of one section stand while some of them are dragged between the others: the dragged ones together
/// at `slot`, the rest closed up around them. Lookups are independent of the total number of row cells
/// and logarithmic in the number of lifted rows.
struct ReorderGap: Equatable {
    let section: Int
    /// The dragged rows' own places, ascending.
    let lifted: [Int]
    /// Rows of the section.
    let count: Int
    /// The place of the first dragged row.
    let slot: Int

    init?(section: Int, lifted: [Int], count: Int, over place: Int) {
        guard !lifted.isEmpty, lifted.count <= count else { return nil }
        self.section = section; self.lifted = lifted; self.count = count
        slot = min(max(0, place), count - lifted.count)
    }
    /// The dragged rows beside row `item`, as it is asked for by its edges.
    init?(section: Int, lifted: [Int], count: Int, beside item: Int, after: Bool) {
        self.init(section: section, lifted: lifted, count: count, over: DropAim.slot(beside: item, after: after, lifted: lifted))
    }
    /// Everything stands where it was.
    var still: Bool { lifted.first == slot && lifted.last == slot + lifted.count - 1 }
    /// The place row `item` shows at.
    func place(of item: Int) -> Int {
        // How many dragged rows stand before it.
        var low = 0, high = lifted.count
        while low < high { let middle = (low + high) / 2; if lifted[middle] < item { low = middle + 1 } else { high = middle } }
        if low < lifted.count, lifted[low] == item { return slot + low }
        let rank = item - low
        return rank < slot ? rank : rank + lifted.count
    }
    /// The row that shows at a place; nil in the gap.
    func item(at place: Int) -> Int? {
        guard place >= 0, place < count, !(slot..<(slot + lifted.count)).contains(place) else { return nil }
        return rest(place < slot ? place : place - lifted.count)
    }
    /// The row the dragged ones would stand before; nil at the end of the section.
    var before: Int? { slot < count - lifted.count ? rest(slot) : nil }
    /// The row at `rank` among those that are not dragged.
    private func rest(_ rank: Int) -> Int {
        // lifted[i] - i counts ordinary rows before that lifted row. The upper bound
        // is exactly how many lifted rows precede the requested ordinary row.
        var low = 0, high = lifted.count
        while low < high {
            let mid = low + (high - low) / 2
            if lifted[mid] - mid <= rank { low = mid + 1 } else { high = mid }
        }
        return rank + low
    }
}
