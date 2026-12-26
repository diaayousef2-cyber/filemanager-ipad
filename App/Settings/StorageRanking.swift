/// The largest few entries, in a bounded heap with the *least* preferred at the root. Once full,
/// an ordinary smaller file costs one comparison; a better entry takes at most log2(limit) swaps.
/// The same strict order decides admission, eviction and presentation, including tied sizes.
struct StorageRanking<Item> {
    private let limit: Int
    private var heap: [Item] = []
    private let before: (Item, Item) -> Bool
    init(limit: Int, before: @escaping (Item, Item) -> Bool) {
        self.limit = max(0, limit); self.before = before
        heap.reserveCapacity(self.limit)
    }
    mutating func offer(_ item: Item) {
        guard limit > 0 else { return }
        if heap.count < limit {
            var child = heap.count
            heap.append(item)
            while child > 0 {
                let parent = (child - 1) / 2
                guard before(heap[parent], heap[child]) else { break }
                heap.swapAt(parent, child); child = parent
            }
            return
        }
        guard before(item, heap[0]) else { return }
        heap[0] = item
        var parent = 0
        while parent < heap.count / 2 {
            var child = 2 * parent + 1
            if child + 1 < heap.count, before(heap[child], heap[child + 1]) { child += 1 }
            guard before(heap[parent], heap[child]) else { break }
            heap.swapAt(parent, child); parent = child
        }
    }
    var sorted: [Item] { heap.sorted(by: before) }
}

enum StorageBytes {
    /// Counts shown to the user never trap or turn negative on damaged metadata.
    static func plus(_ current: Int64, _ amount: Int64) -> Int64 {
        let (value, overflow) = current.addingReportingOverflow(max(0, amount))
        return overflow ? .max : value
    }
}
