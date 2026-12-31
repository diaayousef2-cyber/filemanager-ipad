import Foundation

/// Finds an item in a long queue, starting from where it (or its neighbour) was last. Next and Previous in a
/// folder of 200,000 files are found at once, without an index of all their names.
public enum QueuePlace {
    public static func find<Queue: RandomAccessCollection>(in queue: Queue, near hint: Int = 0, _ matches: (Queue.Element) -> Bool) -> Int? where Queue.Index == Int {
        guard !queue.isEmpty else { return nil }
        let first = queue.startIndex, last = queue.endIndex - 1
        var after = min(last, max(first, hint)), before = after - 1
        while after <= last || before >= first {
            if after <= last { if matches(queue[after]) { return after }; after += 1 }
            if before >= first { if matches(queue[before]) { return before }; before -= 1 }
        }
        return nil
    }
}
