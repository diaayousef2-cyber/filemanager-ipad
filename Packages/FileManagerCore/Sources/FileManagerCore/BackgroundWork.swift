import Foundation

/// Runs blocking file and codec work on a detached task and forwards cancellation. Actors await
/// it without staying busy, so a long encryption or copy never holds up listing or other jobs.
public enum BackgroundWork {
    public static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) { try operation() }
        return try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation(); return value
        } onCancel: { worker.cancel() }
    }
}
