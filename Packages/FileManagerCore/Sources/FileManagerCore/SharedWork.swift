import Foundation

/// How shared work ended for one who asked for it.
public enum WorkAnswer<Value> {
    case made(Value)
    /// It was really tried and there is nothing to show.
    case failed
    /// It was stopped for a reason of its own (memory, a library that closed, a cleared cache). That says nothing
    /// about what was asked for: whoever still needs it asks again.
    case dropped
    /// What was asked for is gone, or is another thing by now.
    case retired

    public var value: Value? { if case .made(let value) = self { value } else { nil } }
    public func asksAgain(stillWanted: Bool) -> Bool { if case .dropped = self { stillWanted } else { false } }
}
extension WorkAnswer: Sendable where Value: Sendable {}

/// Who waits for which running job. One job runs for a key, whoever asks; it is given up when the last of them leaves.
/// A job that was given up is never joined again, and one requester who leaves takes nothing from the others.
public struct SharedWork<Key: Hashable, Owner> {
    public enum Joined: Equatable { case started(Int), joined(Int, raised: Bool) }
    private struct Job { let id: Int; let owner: Owner; var requesters: Set<UUID>; var urgent: Bool }
    private var jobs: [Key: Job] = [:]
    private var last = 0
    public init() {}
    public var isEmpty: Bool { jobs.isEmpty }

    /// `raised`: a job begun ahead of time is now waited for on screen.
    public mutating func join(_ key: Key, requester: UUID, owner: Owner, urgent: Bool) -> Joined {
        if var job = jobs[key] {
            let raised = urgent && !job.urgent
            job.requesters.insert(requester)
            if raised { job.urgent = true }
            jobs[key] = job
            return .joined(job.id, raised: raised)
        }
        last += 1
        jobs[key] = Job(id: last, owner: owner, requesters: [requester], urgent: urgent)
        return .started(last)
    }
    /// The job to stop, when nobody waits for it any more.
    public mutating func leave(_ key: Key, requester: UUID) -> Int? {
        guard jobs[key]?.requesters.remove(requester) != nil, let job = jobs[key], job.requesters.isEmpty else { return nil }
        jobs[key] = nil
        return job.id
    }
    /// The job is over. A newer one of the same key stays.
    public mutating func end(_ key: Key, job: Int) { if jobs[key]?.id == job { jobs[key] = nil } }
    /// Takes away the jobs of these owners, whoever waits; returns them to be stopped.
    public mutating func drop(where matches: (Owner) -> Bool) -> [Int] {
        let gone = jobs.filter { matches($0.value.owner) }
        for key in gone.keys { jobs[key] = nil }
        return gone.values.map(\.id)
    }
    public func waits(_ key: Key, requester: UUID) -> Bool { jobs[key]?.requesters.contains(requester) == true }
}

/// Things that could not be made, left alone for a while. The first failure may be a decoder that was busy, so it is
/// tried again soon; one that keeps failing is tried ever more rarely.
public struct FailureMemory<Key: Hashable> {
    public static var patience: [TimeInterval] { [10, 60, 300] }
    private var notes: [Key: (count: Int, at: TimeInterval)] = [:]
    private let limit: Int
    public init(limit: Int = 4_096) { self.limit = max(1, limit) }

    public mutating func note(_ key: Key, now: TimeInterval) {
        if notes.count >= limit, notes[key] == nil { notes.removeAll() }
        notes[key] = ((notes[key]?.count ?? 0) + 1, now)
    }
    public func holds(_ key: Key, now: TimeInterval) -> Bool {
        guard let note = notes[key] else { return false }
        return now - note.at < Self.patience[min(note.count, Self.patience.count) - 1]
    }
    /// How long what still waits for it should wait before it asks again; nil when it did not fail, or so often that it is left alone.
    public func pause(_ key: Key, now: TimeInterval) -> TimeInterval? {
        guard let note = notes[key], note.count < Self.patience.count else { return nil }
        return max(0, note.at + Self.patience[note.count - 1] - now)
    }
    public mutating func clear(_ key: Key) { if !notes.isEmpty { notes[key] = nil } }
    public mutating func removeAll() { notes.removeAll() }
}
