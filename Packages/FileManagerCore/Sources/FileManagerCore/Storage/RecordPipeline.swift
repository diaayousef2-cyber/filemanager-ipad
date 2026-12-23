import Foundation

/// Works through the one MiB records of a large file a few at a time: one batch is read and sealed
/// (or opened) on several cores while the batch before it is written. Memory stays at two batches
/// whatever the size of the file, and the records reach `consume` strictly in order.
enum RecordPipeline {
    static let width = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 1))

    /// `produce` returns the records of a range of indices; `consume` receives each one in order.
    /// The two may run at the same moment, on different threads, never on the same record.
    static func run(from first: UInt64 = 0, count: UInt64,
                    produce: (Range<UInt64>) throws -> [Data], consume: (UInt64, Data) throws -> Void) throws {
        var next = first, ready: [Data] = [], readyAt = first
        func drain() throws { for (offset, record) in ready.enumerated() { try consume(readyAt + UInt64(offset), record) } }
        while next < count || !ready.isEmpty {
            try Task.checkCancellation()
            let range = next..<max(next, min(count, next + UInt64(width)))
            var made: [Data] = []
            if range.isEmpty { try drain() }
            else if ready.isEmpty { made = try produce(range) }
            else {
                var produced: Result<[Data], Error> = .success([]), consumed: Result<Void, Error> = .success(())
                // The older batch's error comes first: nothing after it may count.
                withUnsafeMutablePointer(to: &produced) { produced in
                    withUnsafeMutablePointer(to: &consumed) { consumed in
                        nonisolated(unsafe) let made = produced, drained = consumed
                        DispatchQueue.concurrentPerform(iterations: 2) { part in
                            if part == 0 { made.pointee = Result { try produce(range) } } else { drained.pointee = Result { try drain() } }
                        }
                    }
                }
                try consumed.get()
                made = try produced.get()
            }
            guard made.count == range.count else { throw FMError.invalidData }
            ready = made; readyAt = range.lowerBound; next = range.upperBound
        }
    }

    /// `body` for every index below `count`, on several cores. Throws the error of the lowest index.
    static func map<Output>(_ count: Int, _ body: (Int) throws -> Output) throws -> [Output] {
        guard count > 1 else { return count == 1 ? [try body(0)] : [] }
        nonisolated(unsafe) let slots = UnsafeMutableBufferPointer<Result<Output, Error>?>.allocate(capacity: count)
        slots.initialize(repeating: nil)
        defer { slots.deinitialize(); slots.deallocate() }
        DispatchQueue.concurrentPerform(iterations: count) { index in slots[index] = Result { try body(index) } }
        return try slots.map { slot in
            guard let slot else { throw FMError.invalidData }
            return try slot.get()
        }
    }
}
