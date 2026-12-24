import Foundation

/// Where the rows of one section stand while some of them are dragged between the others: the dragged ones together
/// at `slot`, the rest closed up around them. Only arithmetic on places, so it costs the same in a list of ten rows
/// and in one of a hundred thousand.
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
    /// Everything stands where it was.
    var still: Bool { lifted.enumerated().allSatisfy { slot + $0.offset == $0.element } }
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
        var item = rank
        for index in lifted { if index <= item { item += 1 } else { break } }
        return item
    }
}
