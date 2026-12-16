import SwiftUI
import FileManagerCore

/// The job whose task is running, for progress reports from deep inside stores and helpers.
enum JobContext {
    @TaskLocal static var job: FileJob?
}

/// One file operation: its progress, the items that failed and how it ended. Jobs run side by
/// side; nothing waits for another job except heavy work in the same library (see
/// `OperationCenter.limit`). Memory only: nothing about a job is written to disk.
@MainActor final class FileJob: ObservableObject, Identifiable {
    enum State: Equatable { case waiting, running, finished, failed, cancelled }
    /// Light jobs (renames, new folders, Recently Deleted) start at once; heavy jobs (copies,
    /// imports, archives, exports) queue per library so they do not fight over the disk.
    enum Weight: Sendable { case light, heavy }

    let id = UUID()
    let title: String
    let symbol: String
    let privateLibrary: Bool
    let weight: Weight
    let started = Date()
    @Published fileprivate(set) var state = State.waiting
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    /// The item being worked on, when known.
    @Published private(set) var current: String?
    @Published private(set) var failures: [ItemFailure] = []
    /// A sentence about the result, shown once the job ends.
    @Published var outcome: String?
    /// Runs the job again for the items that failed.
    var retry: (@MainActor () -> Void)?
    fileprivate var task: Task<Void, Never>?
    nonisolated let sink: ProgressSink

    init(title: String, symbol: String, privateLibrary: Bool, weight: Weight) {
        self.title = title; self.symbol = symbol; self.privateLibrary = privateLibrary; self.weight = weight
        sink = ProgressSink()
        sink.target = self
    }
    var active: Bool { state == .waiting || state == .running }
    var fraction: Double? { total > 0 ? min(1, Double(completed) / Double(total)) : nil }
    func cancel() { task?.cancel() }

    /// Progress from any thread. Updates reach the screen at most ten times a second.
    nonisolated func report(_ completed: Int, _ total: Int) { sink.report(completed, total) }
    fileprivate func apply(_ completed: Int, _ total: Int) {
        if self.total != total { self.total = total }
        if self.completed != completed { self.completed = completed }
    }
    /// Notes the item being worked on and counts the ones before it.
    func step(_ name: String?, done: Int, of total: Int) { current = name; apply(done, total) }
    /// One item failed; the job goes on with the rest.
    func fail(_ name: String, _ error: Error) {
        failures.append(ItemFailure(name: name, message: Self.message(error)))
    }
    func fail(_ failure: ItemFailure) { failures.append(failure) }
    nonisolated static func message(_ error: Error) -> String {
        if let error = error as? FMError { return error.errorDescription ?? "The operation failed." }
        return error.localizedDescription
    }
    fileprivate func end(_ state: State) {
        self.state = state; current = nil; task = nil
        if total > 0, state == .finished { completed = total }
    }
}

/// Coalesces progress reports from background threads into one main-actor update per 100 ms.
final class ProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: (Int, Int)?
    private var scheduled = false
    /// Set once, on the main actor, before any report.
    @MainActor weak var target: FileJob?
    func report(_ completed: Int, _ total: Int) {
        let schedule = lock.withLock { () -> Bool in
            latest = (completed, total)
            defer { scheduled = true }
            return !scheduled
        }
        guard schedule else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self else { return }
            let value = self.take()
            if let value { self.target?.apply(value.0, value.1) }
        }
    }
    private func take() -> (Int, Int)? {
        lock.withLock { scheduled = false; return latest }
    }
}

/// Every job of this session, newest first: the running ones and the last few that ended.
@MainActor final class OperationCenter: ObservableObject {
    @Published private(set) var jobs: [FileJob] = []
    /// The operations sheet.
    @Published var shown = false
    /// Heavy jobs at once per library: the public library copies with APFS clones and can
    /// overlap; the private library encrypts and is limited by its single journal.
    static func limit(privateLibrary: Bool) -> Int { privateLibrary ? 1 : 2 }
    private var running: [Bool: Int] = [:]
    private var waiting: [Bool: [(id: UUID, resume: CheckedContinuation<Void, Error>)]] = [:]
    private var backgroundTime = UIBackgroundTaskIdentifier.invalid
    private static let keptFinished = 20

    var active: [FileJob] { jobs.filter(\.active) }
    var hasActive: Bool { jobs.contains(where: \.active) }

    /// Starts `body` as a job. It waits for its turn when heavy, then runs; the result is
    /// recorded on the job. `body` returning normally finishes it; a thrown error fails it.
    func start(_ job: FileJob, body: @escaping @MainActor (FileJob) async throws -> Void, ended: @escaping @MainActor (FileJob, Error?) -> Void) {
        jobs.insert(job, at: 0)
        trim()
        holdBackgroundTime()
        job.task = Task { [weak self] in
            var failure: Error?
            do {
                try await self?.admit(job)
                defer { self?.leave(job) }
                job.state = .running
                try await JobContext.$job.withValue(job) { try await body(job) }
                try Task.checkCancellation()
            } catch { failure = error }
            if failure is CancellationError { job.end(.cancelled) }
            else if failure != nil { job.end(.failed) }
            else { job.end(job.failures.isEmpty ? .finished : .failed) }
            ended(job, failure)
            self?.jobEnded()
        }
    }
    func cancelAll(privateLibrary: Bool) {
        for job in jobs where job.active && job.privateLibrary == privateLibrary { job.cancel() }
        // Jobs still waiting for their turn give up at once.
        for entry in waiting[privateLibrary] ?? [] { entry.resume.resume(throwing: CancellationError()) }
        waiting[privateLibrary] = []
    }
    func remove(_ job: FileJob) { jobs.removeAll { $0 === job } }
    /// Removes private jobs from the list (after a lock) or every finished job.
    func clear(privateLibrary: Bool? = nil) {
        jobs.removeAll { job in
            if let privateLibrary { return job.privateLibrary == privateLibrary && !job.active }
            return !job.active
        }
    }

    // MARK: Turns

    private func admit(_ job: FileJob) async throws {
        try Task.checkCancellation()
        guard job.weight == .heavy else { return }
        let library = job.privateLibrary
        if running[library, default: 0] < Self.limit(privateLibrary: library) { running[library, default: 0] += 1; return }
        let id = job.id
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiting[library, default: []].append((id: id, resume: continuation)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.giveUp(id, library: library) }
        }
    }
    private func giveUp(_ id: UUID, library: Bool) {
        guard let index = waiting[library]?.firstIndex(where: { $0.id == id }) else { return }
        waiting[library]?.remove(at: index).resume.resume(throwing: CancellationError())
    }
    private func leave(_ job: FileJob) {
        guard job.weight == .heavy else { return }
        let library = job.privateLibrary
        if var queue = waiting[library], !queue.isEmpty {
            // The turn passes straight to the next job; the running count stays the same.
            let next = queue.removeFirst(); waiting[library] = queue
            next.resume.resume()
        } else {
            running[library] = max(0, running[library, default: 0] - 1)
        }
    }

    // MARK: Housekeeping

    private func jobEnded() {
        trim()
        if !hasActive { releaseBackgroundTime() }
    }
    private func trim() {
        var finished = 0
        jobs.removeAll { job in
            guard !job.active else { return false }
            finished += 1
            return finished > Self.keptFinished
        }
    }
    /// Jobs keep running for the time iPadOS grants after leaving the app (about 30 seconds
    /// under LiveContainer, where continued-processing tasks are not available).
    private func holdBackgroundTime() {
        guard backgroundTime == .invalid else { return }
        backgroundTime = UIApplication.shared.beginBackgroundTask(withName: "File operations") { [weak self] in
            MainActor.assumeIsolated { self?.releaseBackgroundTime() }
        }
    }
    private func releaseBackgroundTime() {
        guard backgroundTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTime)
        backgroundTime = .invalid
    }
}
