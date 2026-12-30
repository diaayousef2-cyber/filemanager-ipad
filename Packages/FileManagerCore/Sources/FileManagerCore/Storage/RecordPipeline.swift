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
        try withoutActuallyEscaping(produce) { produce in
            try withoutActuallyEscaping(consume) { consume in
                try run(Stages(produce: produce, consume: consume), from: first, count: count)
            }
        }
    }
    private struct Stages: @unchecked Sendable {
        let produce: (Range<UInt64>) throws -> [Data]
        let consume: (UInt64, Data) throws -> Void
        func write(_ records: [Data], from first: UInt64) throws {
            for (offset, record) in records.enumerated() { try consume(first + UInt64(offset), record) }
        }
    }
    private static func run(_ stages: Stages, from first: UInt64, count: UInt64) throws {
        var next = first, ready: [Data] = [], readyAt = first
        while next < count || !ready.isEmpty {
            try Task.checkCancellation()
            let range = next..<max(next, min(count, next + UInt64(width))), batch = ready, start = readyAt
            var made: [Data] = []
            if range.isEmpty { try stages.write(batch, from: start) }
            else if batch.isEmpty { made = try stages.produce(range) }
            else {
                let produced = Handoff<[Data]>(), written = Handoff<Void>()
                DispatchQueue.concurrentPerform(iterations: 2) { part in
                    if part == 0 { produced.fill { try stages.produce(range) } } else { written.fill { try stages.write(batch, from: start) } }
                }
                // The older batch's error comes first: nothing after it may count.
                try written.take()
                made = try produced.take()
            }
            guard made.count == range.count else { throw FMError.invalidData }
            ready = made; readyAt = range.lowerBound; next = range.upperBound
        }
    }
}

/// One result passed between two threads, written before it is read.
private final class Handoff<Value>: @unchecked Sendable {
    private var result: Result<Value, Error>?
    func fill(_ body: () throws -> Value) { result = Result(catching: body) }
    func take() throws -> Value {
        guard let result else { throw FMError.invalidData }
        return try result.get()
    }
}

enum Parallel {
    /// `body` for every index below `count`, on several cores. Throws the error of the lowest index.
    static func map<Output>(_ count: Int, _ body: (Int) throws -> Output) throws -> [Output] {
        guard count > 1 else { return count == 1 ? [try body(0)] : [] }
        let slots = UnsafeMutableBufferPointer<Result<Output, Error>?>.allocate(capacity: count)
        slots.initialize(repeating: nil)
        defer { slots.deinitialize(); slots.deallocate() }
        withoutActuallyEscaping(body) { body in
            let work = Work(slots: slots, body: body)
            DispatchQueue.concurrentPerform(iterations: count) { index in work.run(index) }
        }
        return try slots.map { slot in
            guard let slot else { throw FMError.invalidData }
            return try slot.get()
        }
    }
    /// Each index writes only its own slot, and all of them end before `map` goes on.
    private struct Work<Output>: @unchecked Sendable {
        let slots: UnsafeMutableBufferPointer<Result<Output, Error>?>
        let body: (Int) throws -> Output
        func run(_ index: Int) { slots[index] = Result { try body(index) } }
    }
}
