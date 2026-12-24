import Foundation

struct ThumbnailOwner: Hashable, Sendable {
    let space: String; let item: String; let variant: String
    struct Item: Hashable { let space: String; let item: String }
    var identity: Item { Item(space: space, item: item) }
}

/// Work shared by everyone who asks for the same key: the work starts once and is cancelled
/// when its last requester leaves (a cell scrolled away, a prefetch cancelled). Work started for
/// a prefetch is promoted when a cell on screen starts waiting for it.
@MainActor final class SharedJobs<Value: Sendable> {
    private final class Job {
        var task: Task<Value?, Never>?
        var requesters: Set<UUID> = []
        let owner: ThumbnailOwner?
        var urgent: Bool
        var promote: (@MainActor () -> Void)?
        init(owner: ThumbnailOwner?, urgent: Bool, promote: (@MainActor () -> Void)?) { self.owner = owner; self.urgent = urgent; self.promote = promote }
    }
    private var jobs: [String: Job] = [:]

    /// Joins (or starts) the job for `key` and waits for it.
    func value(_ key: String, owner: ThumbnailOwner? = nil, urgent: Bool = true, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Value?) async -> Value? {
        guard !Task.isCancelled else { return nil }
        let requester = UUID()
        guard let task = attach(key, requester: requester, owner: owner, urgent: urgent, promote: promote, work: work) else { return nil }
        let value = await withTaskCancellationHandler { await task.value } onCancel: {
            Task { @MainActor in self.detach(key, requester: requester) }
        }
        detach(key, requester: requester)
        return Task.isCancelled ? nil : value
    }
    /// Starts (or joins) the job without waiting. Pass the returned requester to `detach`.
    func start(_ key: String, owner: ThumbnailOwner? = nil, urgent: Bool = false, promote: (@MainActor () -> Void)? = nil, work: @escaping @MainActor () async -> Value?) -> UUID? {
        let requester = UUID()
        return attach(key, requester: requester, owner: owner, urgent: urgent, promote: promote, work: work) == nil ? nil : requester
    }
    func detach(_ key: String, requester: UUID) {
        guard let job = jobs[key], job.requesters.remove(requester) != nil, job.requesters.isEmpty else { return }
        job.task?.cancel()
        jobs[key] = nil
    }
    func cancelAll() {
        for job in jobs.values { job.task?.cancel() }
        jobs.removeAll()
    }
    func cancel(where matches: (ThumbnailOwner) -> Bool) {
        for (key, job) in jobs where job.owner.map(matches) == true {
            jobs.removeValue(forKey: key); job.task?.cancel()
        }
    }
    private func attach(_ key: String, requester: UUID, owner: ThumbnailOwner?, urgent: Bool, promote: (@MainActor () -> Void)?, work: @escaping @MainActor () async -> Value?) -> Task<Value?, Never>? {
        if let job = jobs[key] {
            job.requesters.insert(requester)
            if urgent, !job.urgent { job.urgent = true; job.promote?() }
            return job.task
        }
        let job = Job(owner: owner, urgent: urgent, promote: promote)
        job.requesters.insert(requester)
        jobs[key] = job
        job.task = Task { @MainActor in
            defer { if self.jobs[key] === job { self.jobs[key] = nil } }
            guard !Task.isCancelled else { return nil }
            let result = await work()
            return Task.isCancelled ? nil : result
        }
        return job.task
    }
}
