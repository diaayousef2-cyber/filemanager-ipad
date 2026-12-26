import Foundation
import Observation
import FileManagerCore

/// Where a download stands, coarsely: the groups of the list.
enum DownloadPhase: Int, CaseIterable, Sendable {
    /// Bytes move, or are about to.
    case running
    /// In line, or waiting for a time.
    case queued
    /// Stopped by the person, or by something that needs them.
    case stopped
    case finished
}

/// One row of the downloads list. Lists read `phase`, `name` and the like, which change rarely; only the row
/// itself reads `item`, so progress of one download never redraws the others.
@MainActor @Observable final class DownloadEntry: Identifiable {
    nonisolated let id: UUID
    nonisolated let isPrivate: Bool
    private(set) var item: DownloadItem
    private(set) var phase: DownloadPhase
    private(set) var needsAttention: Bool
    private(set) var name: String
    private(set) var category: DownloadCategory
    private(set) var order: Double
    /// Where it comes from, for the search.
    private(set) var site: String
    /// Bytes a second, one value for each second (the last three minutes).
    private(set) var graph: [Double] = []
    private(set) var peak = 0.0
    /// Expends one admission in response to Start Now; never changes persisted priority.
    @ObservationIgnored var nextAdmission = false
    @ObservationIgnored private var meter = SpeedMeter()

    init(_ item: DownloadItem) {
        id = item.id; isPrivate = item.isPrivate; self.item = item; phase = Self.phase(item); needsAttention = item.state.needsAttention
        name = item.name; category = item.category; order = item.order; site = Self.site(item)
    }
    /// The page's site rather than that of the file: files often lie on servers with meaningless names.
    static func site(_ item: DownloadItem) -> String { [item.page?.host, item.source?.host].compactMap { $0 }.joined(separator: " ") }

    static func phase(_ item: DownloadItem) -> DownloadPhase {
        if item.state == .completed { return .finished }
        if item.state.active { return .running }
        return item.state == .queued ? .queued : .stopped
    }

    /// Applies a change; returns whether something a list shows or sorts by is different.
    @discardableResult
    func update(_ change: (inout DownloadItem) -> Void) -> Bool {
        var next = item
        change(&next)
        if !next.state.active || next.state == .finishing { next.checking = nil }
        guard next != item else { return false }
        let recategorize = name != next.name || item.stream != next.stream
        let moved = item.page != next.page || item.source != next.source
        item = next
        var structural = false
        let phase = Self.phase(next), attention = next.state.needsAttention
        if self.phase != phase { self.phase = phase; structural = true }
        if needsAttention != attention { needsAttention = attention; structural = true }
        if name != next.name { name = next.name; structural = true }
        if recategorize { let fresh = next.category; if category != fresh { category = fresh; structural = true } }
        if moved { let fresh = Self.site(next); if site != fresh { site = fresh; structural = true } }
        if order != next.order { order = next.order; structural = true }
        return structural
    }

    /// `transferred` is what the running transfer has read so far. Returns the present speed.
    func measure(_ transferred: Int64, at now: Double = RateLimiter.clock()) -> Double {
        meter.add(transferred, at: now)
        if meter.history != graph { graph = meter.history; peak = meter.peak }
        return meter.speed(at: now)
    }
    func speed(at now: Double = RateLimiter.clock()) -> Double { meter.speed(at: now) }
}

/// All downloads of the open library in a few numbers, for the badge.
struct DownloadSummary: Equatable, Sendable {
    /// Running and waiting in line.
    var count = 0
    var running = 0
    /// Need the person.
    var problems = 0
    /// Together, by size where it is known; nil when nothing runs or nothing is known.
    var fraction: Double?
    var speed = 0.0
    var remaining: TimeInterval?
    /// Bytes there, and of how many; nil while a size is not known.
    var received: Int64 = 0
    var total: Int64?

    init(_ items: [DownloadItem] = []) {
        var values = Accumulator()
        for item in items { values.add(item) }
        self = values.result
    }

    /// Fold directly from the active/attention rows, without copying a whole completed history.
    struct Accumulator {
        private var count = 0, running = 0, problems = 0
        private var received: Int64 = 0, totalBytes: Int64 = 0
        private var validating = false
        private var speed = 0.0, weight = 0.0, done = 0.0, left = 0.0, plain = 0.0, known = true, live = false
        mutating func add(_ item: DownloadItem) {
            if item.state.needsAttention { problems += 1 }
            guard item.state.active || item.state == .queued else { return }
            count += 1
            if item.state.active { running += 1; validating = validating || item.checking != nil }
            if item.speed.isFinite { speed += max(0, item.speed) }
            received = DownloadStatistics.addCount(received, item.received)
            guard !item.live else { live = true; return }
            plain += min(1, max(0, item.progress ?? 0))
            if let total = item.total, total > 0 {
                let received = min(total, max(0, item.received))
                totalBytes = DownloadStatistics.addCount(totalBytes, total)
                weight += Double(total); done += Double(received); left += Double(total - received)
            } else { known = false }
        }
        var result: DownloadSummary {
            var out = DownloadSummary(blank: true)
            out.count = count; out.running = running; out.problems = problems; out.speed = speed
            out.received = received
            if known, !live, weight > 0 { out.total = totalBytes }
            if running > 0 {
                if known, weight > 0 { out.fraction = min(1, done / weight) } else if plain > 0 { out.fraction = plain / Double(count) }
                if !validating, known, weight > 0, speed > 1 { let seconds = left / speed; out.remaining = seconds < 30 * 86_400 ? seconds : nil }
            }
            return out
        }
    }
    private init(blank: Bool) {}
}
