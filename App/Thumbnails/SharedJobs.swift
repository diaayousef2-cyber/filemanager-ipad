import Foundation
import FileManagerCore

struct ThumbnailOwner: Hashable, Sendable {
    let space: String; let item: String; let variant: String
    struct Item: Hashable { let space: String; let item: String }
    var identity: Item { Item(space: space, item: item) }
}

/// Work shared by everyone who asks for the same key: the work starts once and is cancelled
/// when its last requester leaves (a cell scrolled away, a prefetch cancelled). Work started for
/// a prefetch is promoted when a cell on screen starts waiting for it. Who waits for what is `SharedWork`'s.
@MainActor final class SharedJobs<Value: Sendable> {
    typealias Answer = WorkAnswer<Value>
    private final class Running {
        var task: Task<Answer, Never>?
        let promote: (@MainActor () -> Void)?
        var retired = false
        init(promote: (@MainActor () -> Void)?) { self.promote = promote }
    }
    private var work = SharedWork<String, ThumbnailOwner?>()
    private var running: [Int: Running] = [:]

    /// Joins (or starts) the job for `key` and waits for it.
    func value(_ key: String, owner: ThumbnailOwner? = nil, urgent: Bool = true, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Value?) async -> Value? {
        await answer(key, owner: owner, urgent: urgent, promote: promote) { await work().map { .made($0) } ?? .failed }.value
    }
    /// The same, and why there is no value. Nobody else's cancellation looks like a failure here.
    func answer(_ key: String, owner: ThumbnailOwner? = nil, urgent: Bool = true, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Answer) async -> Answer {
        guard !Task.isCancelled else { return .dropped }
        let requester = UUID()
        guard let task = attach(key, requester: requester, owner: owner, urgent: urgent, promote: promote, work: work) else { return .dropped }
        let answer = await withTaskCancellationHandler { await task.value } onCancel: {
            Task { @MainActor in self.detach(key, requester: requester) }
        }
        detach(key, requester: requester)
        return Task.isCancelled ? .dropped : answer
    }
    /// Starts (or joins) the job without waiting. Pass the returned requester to `detach`.
    func start(_ key: String, owner: ThumbnailOwner? = nil, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Answer) -> UUID? {
        let requester = UUID()
        return attach(key, requester: requester, owner: owner, urgent: false, promote: promote, work: work) == nil ? nil : requester
    }
    func detach(_ key: String, requester: UUID) {
        if let job = work.leave(key, requester: requester) { stop(job) }
    }
    /// The job this requester asked for has not ended.
    func waits(_ key: String, requester: UUID) -> Bool { work.waits(key, requester: requester) }
    func cancelAll() { cancel(where: { _ in true }, retiring: false) }
    /// `retiring`: what these owners name is gone or changed, so those who wait are not to ask for it again.
    func cancel(retiring: Bool = false, where matches: (ThumbnailOwner) -> Bool) {
        cancel(where: { $0.map(matches) == true }, retiring: retiring)
    }
    private func cancel(where matches: (ThumbnailOwner?) -> Bool, retiring: Bool) {
        for job in work.drop(where: matches) { running[job]?.retired = retiring; stop(job) }
    }
    private func stop(_ job: Int) { running.removeValue(forKey: job)?.task?.cancel() }

    private func attach(_ key: String, requester: UUID, owner: ThumbnailOwner?, urgent: Bool, promote: (@MainActor () -> Void)?, work make: @escaping @MainActor () async -> Answer) -> Task<Answer, Never>? {
        switch work.join(key, requester: requester, owner: owner, urgent: urgent) {
        case .joined(let job, let raised):
            if raised { running[job]?.promote?() }
            return running[job]?.task
        case .started(let job):
            let entry = Running(promote: promote)
            running[job] = entry
            let task = Task { @MainActor () -> Answer in
                defer { self.work.end(key, job: job); self.running[job] = nil }
                guard !Task.isCancelled else { return entry.retired ? .retired : .dropped }
                let answer = await make()
                return Task.isCancelled ? (entry.retired ? .retired : .dropped) : answer
            }
            entry.task = task
            return task
        }
    }
}
