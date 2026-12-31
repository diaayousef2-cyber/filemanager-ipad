import Foundation

/// Threads of their own for work that blocks: file calls and system codecs. Swift's shared threads
/// are as few as the processor has cores; a decoder that waits would hold them and stop the whole app.
public final class BlockingThreads: TaskExecutor {
    private let queue = OperationQueue()
    private static let urgent = BlockingThreads(.userInitiated), quiet = BlockingThreads(.utility), idle = BlockingThreads(.background)

    private init(_ quality: QualityOfService) {
        queue.qualityOfService = quality
        queue.maxConcurrentOperationCount = max(4, ProcessInfo.processInfo.activeProcessorCount)
    }
    public static func at(_ priority: TaskPriority) -> BlockingThreads {
        priority >= .medium ? urgent : priority >= .utility ? quiet : idle
    }
    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.addOperation { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Runs blocking file and codec work on a detached task and forwards cancellation. Actors await
/// it without staying busy, so a long encryption or copy never holds up listing or other jobs.
public enum BackgroundWork {
    public static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await run(priority: .userInitiated, operation)
    }
    /// Expensive speculative work must not accidentally run as user-initiated.
    public static func run<Value: Sendable>(priority: TaskPriority, _ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(executorPreference: BlockingThreads.at(priority), priority: priority) { try operation() }
        return try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation(); return value
        } onCancel: { worker.cancel() }
    }
    /// Runs `count` blocking jobs outside the caller, a few side by side, and stops at the first error.
    /// Many small files spend most of their time waiting for the storage, so this is several times
    /// faster than one after the other.
    public static func each(_ count: Int, width: Int = 4, _ job: @escaping @Sendable (Int) throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            let threads = BlockingThreads.at(Task.currentPriority)
            while next < min(count, max(1, width)) {
                let index = next; next += 1
                group.addTask(executorPreference: threads) { try Task.checkCancellation(); try job(index) }
            }
            while try await group.next() != nil {
                guard next < count else { continue }
                let index = next; next += 1
                group.addTask(executorPreference: threads) { try Task.checkCancellation(); try job(index) }
            }
        }
        try Task.checkCancellation()
    }
}
