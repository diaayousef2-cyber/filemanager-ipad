import SwiftUI
import FileManagerCore

/// The job whose task is running, for progress reports from deep inside stores and helpers.
enum JobContext {
    @TaskLocal static var job: FileJob?
}

/// One file operation: its progress, the items that failed and how it ended. Jobs run side by
/// side; nothing waits for another job except heavy work in the same library (see
/// `OperationCenter.limit`). Memory only: nothing about a job is written to disk, except for
/// transfers between the public area and the private library, which keep a journal in the
/// private library (`VaultCrossing.swift`) so they can pause and survive a restart.
@MainActor final class FileJob: ObservableObject, Identifiable {
    enum State: Equatable { case waiting, running, paused, finished, failed, cancelled }
    /// Light jobs (renames, new folders, Recently Deleted) start at once; heavy jobs (copies,
    /// imports, archives, exports) queue per library so they do not fight over the disk.
    enum Weight: Sendable { case light, heavy }

    let id = UUID()
    let title: String
    let symbol: String
    let privateLibrary: Bool
    /// The library that accepted this command, before a queued public worker can change windows or realms.
    let origin: FileInteractionSession?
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
    /// The journaled transfer this job runs, if any: it can pause and resume.
    @Published var crossingID: UUID?
    /// The outside items a journaled import reads, for as long as it may go on.
    var imported: ImportedSources?
    /// Holds and measures a copy that has no journal: it can pause, but only while the app runs.
    @Published var monitor: CopyMonitor?
    /// It shows bytes and speed, and can pause.
    var transfers: Bool { crossingID != nil || monitor != nil }
    /// Only journaled transfers, including imports into the vault, persist across app launches.
    var pausedRecoveryHint: String? {
        guard state == .paused, !discardingCrossing else { return nil }
        return crossingID == nil ? "Resume before closing File Manager." : "Progress is saved for the next launch. Keep the source available."
    }
    fileprivate weak var center: OperationCenter?
    /// Stopped while it ran here, not found unfinished: it stays in sight.
    var pausedHere = false
    /// Set by Pause: the job stops at its next step and keeps its journal.
    private(set) var pauseRequested = false
    /// Continues a paused transfer, and gives it up (keeping what already arrived).
    var resumeAction: (@MainActor () -> Void)?
    var discardAction: (@MainActor () -> Void)?
    @Published private(set) var discardingCrossing = false
    /// Bytes of a transfer, its recent speed (bytes per second) and when bytes last moved.
    @Published private(set) var bytesDone: Int64 = 0
    @Published private(set) var bytesTotal: Int64 = 0
    @Published private(set) var speed: Double = 0
    @Published private(set) var lastMoved = Date()
    private var sample: (time: ContinuousClock.Instant, bytes: Int64)?
    static let stallInterval: TimeInterval = 15
    fileprivate var task: Task<Void, Never>?
    nonisolated let sink: ProgressSink

    init(title: String, symbol: String, privateLibrary: Bool, weight: Weight, origin: FileInteractionSession? = nil) {
        self.origin = origin
        self.title = title; self.symbol = symbol; self.privateLibrary = privateLibrary; self.weight = weight
        sink = ProgressSink()
        sink.target = self
    }
    var active: Bool { state == .waiting || state == .running }
    var fraction: Double? {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        return total > 0 ? min(1, Double(completed) / Double(total)) : nil
    }
    /// Seconds left at the recent speed.
    var remaining: TimeInterval? { speed > 1 && bytesTotal > bytesDone ? Double(bytesTotal - bytesDone) / speed : nil }
    /// No bytes moved for a while although the transfer runs.
    func stalled(at now: Date) -> Bool { state == .running && transfers && bytesTotal > bytesDone && now.timeIntervalSince(lastMoved) >= Self.stallInterval }
    func cancel() {
        if state == .paused {
            guard let monitor else { discardAction?(); return }
            task?.cancel(); monitor.hold(false); state = .running
            return
        }
        task?.cancel()
    }
    /// Returns when it has ended, however it did.
    func finished() async { await task?.value }
    /// Stops a transfer where it is; Resume continues from there.
    func pause() {
        if let monitor {
            guard state == .running else { return }
            monitor.hold(true); sink.flush()
            state = .paused; speed = 0; sample = nil; pausedHere = true
            resumeAction = { [weak self] in
                guard let self, self.state == .paused else { return }
                self.state = .running; self.lastMoved = Date(); self.pausedHere = false
                monitor.hold(false); self.center?.pauseChanged()
            }
            center?.pauseChanged()
            return
        }
        guard crossingID != nil, active else { return }
        pauseRequested = true; pausedHere = true; task?.cancel()
    }
    /// Starts from a transfer journal's progress (a resumed or recovered transfer).
    func restore(_ progress: CrossingProgress) { applyCrossing(progress); speed = 0; sample = nil }
    nonisolated func report(_ progress: CrossingProgress) { sink.report(progress) }
    fileprivate func applyCrossing(_ progress: CrossingProgress) {
        // A bad journal or a late/reordered sample must never produce a negative
        // progress bar or overflow UI rate/remaining calculations.
        let total = max(0, progress.bytesTotal), done = min(total, max(0, progress.bytesDone))
        let items = max(0, progress.itemsTotal), finished = min(items, max(0, progress.itemsDone))
        let instant = ContinuousClock.now
        if done != bytesDone || finished != completed || current != progress.current || bytesTotal == 0 { lastMoved = Date() }
        if let sample {
            let duration = sample.time.duration(to: instant).components
            let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
            if elapsed >= 0.5 {
                let rate = Double(max(0, done - sample.bytes)) / elapsed
                speed = speed == 0 ? rate : speed * 0.7 + rate * 0.3
                self.sample = (instant, done)
            }
        } else { sample = (instant, done) }
        if bytesDone != done { bytesDone = done }
        if bytesTotal != total { bytesTotal = total }
        if current != progress.current { current = progress.current }
        apply(finished, items)
    }
    /// A paused transfer listed after a restart (or a lock), waiting for Resume or Cancel.
    func markPaused() { sink.flush(closing: true); state = .paused; current = nil; speed = 0 }

    /// Claim the journal before the main actor yields. Keep the row out of finished-history
    /// trimming while teardown runs; if it fails the same row can be resumed or retried.
    func beginCrossingDiscard() -> Bool {
        guard crossingID != nil, !discardingCrossing, state == .paused || state == .cancelled else { return false }
        if state != .paused { markPaused() }
        discardingCrossing = true
        return true
    }
    func endCrossingDiscard() { discardingCrossing = false }

    /// A quick operation can finish before the first display tick. Summaries must use its
    /// reported numbers, not the previous screen update.
    func flushProgress() { sink.flush() }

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
        sink.flush(closing: true)
        self.state = state; current = nil; task = nil; speed = 0
        if total > 0, state == .finished { completed = total }
        if state == .finished, bytesTotal > 0 { bytesDone = bytesTotal }
    }
}

/// Coalesces progress reports from background threads into one main-actor update per 100 ms.
final class ProgressSink: @unchecked Sendable {
    private enum Update { case counts(Int, Int), crossing(CrossingProgress) }
    private let lock = NSLock()
    private var latest: Update?
    private var scheduled = false, closed = false
    /// Set once, on the main actor, before any report.
    @MainActor weak var target: FileJob?
    func report(_ completed: Int, _ total: Int) { schedule(.counts(completed, total)) }
    func report(_ progress: CrossingProgress) { schedule(.crossing(progress)) }
    private func schedule(_ update: Update) {
        let start = lock.withLock { () -> Bool in
            guard !closed else { return false }
            latest = update
            defer { scheduled = true }
            return !scheduled
        }
        guard start else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            self?.flush(timerFired: true)
        }
    }
    /// Only the display timer relinquishes the pending timer slot. An explicit flush
    /// won't schedule a duplicate wake. Closing atomically fences late worker callbacks.
    @MainActor fileprivate func flush(closing: Bool = false, timerFired: Bool = false) {
        let next: Update? = lock.withLock {
            if timerFired { scheduled = false }
            if closing { closed = true }
            defer { latest = nil }
            return latest
        }
        switch next {
        case .counts(let done, let total): target?.apply(done, total)
        case .crossing(let progress): target?.applyCrossing(progress)
        case nil: break
        }
    }
}

/// Every job of this session, newest first: the running ones and the last few that ended.
@MainActor final class OperationCenter: ObservableObject {
    @Published private(set) var jobs: [FileJob] = []
    /// Heavy jobs at once per library: the public library copies with APFS clones and can
    /// overlap; the private library encrypts and is limited by its single journal.
    static func limit(privateLibrary: Bool) -> Int { privateLibrary ? 1 : 2 }
    /// Separate from visible history: a cancelled private worker may still be draining
    /// native IO after a lock. Keep its background/restore barrier, never its row.
    private var inFlight: [UUID: FileJob] = [:]
    private var running: [Bool: Int] = [:]
    private var waiting: [Bool: [(id: UUID, resume: CheckedContinuation<Void, Error>)]] = [:]
    private var backgroundTime = UIBackgroundTaskIdentifier.invalid
    private static let keptFinished = 20

    var active: [FileJob] { jobs.filter(\.active) }
    var hasActive: Bool { !inFlight.isEmpty }

    /// Starts `body` as a job. It waits for its turn when heavy, then runs; the result is
    /// recorded on the job. `body` returning normally finishes it; a thrown error fails it.
    func start(_ job: FileJob, body: @escaping @MainActor (FileJob) async throws -> Void, ended: @escaping @MainActor (FileJob, Error?) -> Void) {
        inFlight[job.id] = job
        job.center = self
        jobs.insert(job, at: 0)
        trim()
        holdBackgroundTime()
        ScreenAwake.set(.files, true)
        job.task = Task { [weak self] in
            guard let self else { job.end(.cancelled); ended(job, CancellationError()); return }
            var failure: Error?
            do {
                try await self.admit(job)
                defer { self.leave(job) }
                // A queued admission can be cancelled between resuming its continuation
                // and actually running on the main actor. Pass the turn on without starting it.
                try Task.checkCancellation()
                job.state = .running
                // Work that came to its end is done, also when Cancel arrived just then.
                try await JobContext.$job.withValue(job) { try await body(job) }
            } catch { failure = error }
            if failure is CancellationError { job.end(job.pauseRequested ? .paused : .cancelled) }
            else if failure != nil { job.end(.failed) }
            else { job.end(job.failures.isEmpty ? .finished : .failed) }
            ended(job, failure)
            self.jobEnded(job)
        }
    }
    func cancelAll(privateLibrary: Bool) {
        for job in inFlight.values where job.privateLibrary == privateLibrary { job.cancel() }
        // Jobs still waiting for their turn give up at once.
        for entry in waiting[privateLibrary] ?? [] { entry.resume.resume(throwing: CancellationError()) }
        waiting[privateLibrary] = []
    }
    func remove(_ job: FileJob) { jobs.removeAll { $0 === job }; job.imported?.finish() }
    /// Lists a job that is not running (a transfer waiting to be resumed).
    func list(_ job: FileJob) { jobs.insert(job, at: 0); trim() }
    var paused: [FileJob] { jobs.filter { $0.state == .paused } }
    /// Removes private jobs from the list (after a lock) or every finished job.
    func clear(privateLibrary: Bool? = nil) {
        jobs.removeAll { job in
            guard privateLibrary.map({ job.privateLibrary == $0 }) ?? (!job.active && job.state != .paused) else { return false }
            // A running one lets go of its sources when it ends.
            if job.state == .paused { job.imported?.finish() }
            return true
        }
    }

    /// Finished jobs leave the list; a public window clears only what it shows.
    func clearFinished(privately: Bool) { jobs.removeAll { !$0.active && $0.state != .paused && (privately || !$0.privateLibrary) } }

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

    /// A copy that is held needs neither the screen nor time in the background.
    fileprivate func pauseChanged() {
        objectWillChange.send()
        if working { holdBackgroundTime(); ScreenAwake.set(.files, true) } else { releaseBackgroundTime(); ScreenAwake.set(.files, false) }
    }
    private var working: Bool { inFlight.values.contains { $0.state != .paused } }
    private func jobEnded(_ job: FileJob) {
        inFlight[job.id] = nil
        trim()
        if !working { releaseBackgroundTime(); ScreenAwake.set(.files, false) }
    }
    private func trim() {
        var finished = 0
        jobs.removeAll { job in
            guard !job.active, job.state != .paused else { return false }
            finished += 1
            return finished > Self.keptFinished
        }
    }
    /// Jobs go on after the app is left, as long as `BackgroundKeeper` finds a way; the half minute iPadOS
    /// always gives is held as well. Beyond it a job stands still and goes on when the app returns.
    private func holdBackgroundTime() {
        BackgroundKeeper.shared.begin(.files) { [weak self] in
            guard let self, !inFlight.isEmpty else { return nil }
            let jobs = Array(inFlight.values), known = jobs.compactMap(\.fraction)
            // How far it is, always: the system ends work that shows no progress, and calls it failed.
            let fraction = known.isEmpty ? nil : known.reduce(0, +) / Double(jobs.count)
            // The system's panel is public: only public work is described.
            guard !jobs.contains(where: \.privateLibrary) else { return .neutral(fraction) }
            return .init(title: jobs.count == 1 ? jobs[0].title : "Working on \(jobs.count) tasks", detail: "File Manager", fraction: fraction)
        } lost: {}
        guard backgroundTime == .invalid else { return }
        backgroundTime = UIApplication.shared.beginBackgroundTask(withName: "File operations") { [weak self] in
            MainActor.assumeIsolated { self?.releaseBackgroundTime() }
        }
    }
    private func releaseBackgroundTime() {
        if !working { BackgroundKeeper.shared.end(.files) }
        guard backgroundTime != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTime)
        backgroundTime = .invalid
    }
}
