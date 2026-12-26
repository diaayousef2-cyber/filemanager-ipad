import Foundation

/// How soon a changed document is written.
public enum ChangePace: Equatable, Sendable {
    /// Something the owner did: written when it is complete, that is when the last open batch ends. Without a batch
    /// everything done in one turn of the main thread is one action.
    case action
    /// Comes from outside in small pieces that have no clear end: written when nothing new came for a moment.
    case pieces
    /// Changes all the time and matters little: goes along with the next write of its document, at the latest after
    /// so many seconds.
    case within(Double)
}

/// Which changed documents are due, for a clock that is told. `ChangePool` runs it; the tests ask it directly.
struct ChangeSchedule<Document: Hashable> {
    /// Pieces are complete when nothing new came for so long.
    static var quiet: Double { 1 }
    /// Neither pieces that go on nor a batch that never ends hold a change back longer than this.
    static var longest: Double { 5 }

    private struct Waiting {
        let order: Int
        var latest = Double.infinity
        /// The first change of an action or a piece.
        var first: Double?
        var quiet: Double?
        /// An action that is not complete yet.
        var held = false
        var due: Double { held ? latest : min(latest, quiet ?? .infinity) }
    }
    private var waiting: [Document: Waiting] = [:]
    private var count = 0
    private var open = 0

    /// When something is due next.
    var next: Double? { waiting.values.map(\.due).min() }
    func waits(_ document: Document) -> Bool { waiting[document] != nil }

    mutating func change(_ document: Document, _ pace: ChangePace, at now: Double) {
        var entry = waiting[document] ?? Waiting(order: count)
        count += 1
        switch pace {
        case .action:
            let first = entry.first ?? now
            entry.first = first
            if open > 0 { entry.held = true; entry.latest = min(entry.latest, first + Self.longest) } else { entry.latest = now }
        case .pieces:
            let first = entry.first ?? now
            entry.first = first
            entry.quiet = min(now + Self.quiet, first + Self.longest)
        case .within(let seconds): entry.latest = min(entry.latest, now + max(0, seconds))
        }
        waiting[document] = entry
    }
    mutating func begin() { open += 1 }
    /// Batches may lie inside each other: the outermost one completes the action.
    mutating func end(at now: Double) {
        open = max(0, open - 1)
        guard open == 0 else { return }
        for (document, entry) in waiting where entry.held { waiting[document]?.held = false; waiting[document]?.latest = now }
    }
    /// Takes what is due, in the order it changed.
    mutating func take(at now: Double) -> [Document] { remove { $0.due <= now } }
    mutating func takeAll() -> [Document] { remove { _ in true } }
    mutating func forget(_ document: Document) { waiting[document] = nil }

    private mutating func remove(_ wanted: (Waiting) -> Bool) -> [Document] {
        let found = waiting.filter { wanted($0.value) }.sorted { $0.value.order < $1.value.order }.map(\.key)
        for document in found { waiting[document] = nil }
        return found
    }
}

/// Small changes are collected here in memory, and each changed document is written once, when the action that caused
/// them has ended. The pool knows only that a document changed and how to write it: the document stays its own file, is
/// written completely, and a failed write is its writer's to tell and to hand in again.
///
/// Leaving the app, locking and closing a window do not wait: `flush()`, or the owner of the document writes it itself
/// and says so with `forget`.
@MainActor public final class ChangePool {
    public static let shared = ChangePool()

    public struct Document: Hashable {
        let owner: ObjectIdentifier, name: String
        public init(_ owner: AnyObject, _ name: String) { self.owner = ObjectIdentifier(owner); self.name = name }
    }
    /// An action that goes on over several steps. Ended twice, it counts once.
    @MainActor public final class Batch {
        private var pool: ChangePool?
        fileprivate init(_ pool: ChangePool) { self.pool = pool }
        public func end() { pool?.endBatch(); pool = nil }
    }

    private var schedule = ChangeSchedule<Document>()
    private var writers: [Document: () -> Void] = [:]
    private var timer: Task<Void, Never>?
    private var armed: Double?
    public init() {}

    private var now: Double { ProcessInfo.processInfo.systemUptime }

    public func changed(_ document: Document, _ pace: ChangePace = .action, write: @escaping () -> Void) {
        writers[document] = write
        schedule.change(document, pace, at: now)
        arm()
    }
    public func begin() -> Batch { schedule.begin(); return Batch(self) }
    private func endBatch() { schedule.end(at: now); arm() }

    /// The document has not been written since it changed.
    public func waits(_ document: Document) -> Bool { schedule.waits(document) }
    /// Its owner has just written it, or it is gone.
    public func forget(_ document: Document) { schedule.forget(document); writers[document] = nil; arm() }
    /// Writes everything that waits, now.
    public func flush() { write(schedule.takeAll()) }

    private func write(_ documents: [Document]) {
        // Out of the list first: a writer that fails may hand its document in again.
        let due = documents.compactMap { writers.removeValue(forKey: $0) }
        for write in due { write() }
        arm()
    }
    private func arm() {
        guard let next = schedule.next else { timer?.cancel(); timer = nil; armed = nil; return }
        if let armed, armed <= next { return }
        timer?.cancel()
        armed = next
        let wait = next - now
        // Also without a wait it runs after the present turn, so that all of one action is in it.
        timer = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard let self, !Task.isCancelled else { return }
            self.armed = nil; self.timer = nil
            self.write(self.schedule.take(at: self.now))
        }
    }
}
