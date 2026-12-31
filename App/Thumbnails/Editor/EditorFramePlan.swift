import CoreGraphics
import FileManagerCore

/// The editor uses the persisted choice's normalized timestamps and interval; only pixel
/// resolution differs between a working preview and a small saved tile. Nil duration is
/// the VLC-only extractor's policy (native asset decoding knows the media's finite tail).
struct EditorFramePlan: Equatable {
    let start: Double
    let end: Double
    let count: Int
    let duration: Double?
    var wantsLeadingFrame = false

    var times: [Double] { LiveFramePlan.times(start: start, end: end, count: count, duration: duration) }
    var interval: Double { LiveFramePlan.interval(start: start, end: end, count: count) }

    /// Native tile extraction fills a missing slot with its nearest preceding success,
    /// or the first later success at the very beginning. VLC needs an initial success.
    /// Never collapse missing slots: doing so changes both the frames and loop duration.
    func frames(_ shots: [CGImage?]) -> FrameSet? {
        guard shots.count == count, (LiveFramePlan.minimumFrames...LiveFramePlan.maximumFrames).contains(count),
              let first = shots.lazy.compactMap({ $0 }).first, !wantsLeadingFrame || shots[0] != nil else { return nil }
        var last = first
        let pictures = shots.map { shot in if let shot { last = shot }; return last }
        return FrameSet(frames: pictures, interval: interval)
    }

    /// Like the saved tile's two-pass decoder: native partial success uses only native
    /// neighbours. Only a complete native miss retries the whole plan through VLC,
    /// with the fallback's timestamps. Cancellation must never start another decoder.
    @MainActor func resolved(_ first: [CGImage?], fallback: (Self) async -> [CGImage?]) async -> (plan: Self, set: FrameSet)? {
        guard !Task.isCancelled else { return nil }
        if let ready = frames(first) { return (self, ready) }
        guard !wantsLeadingFrame, first.count == count, first.allSatisfy({ $0 == nil }) else { return nil }
        let other = Self(start: start, end: end, count: count, duration: nil, wantsLeadingFrame: true)
        let decoded = await fallback(other)
        guard !Task.isCancelled, let ready = other.frames(decoded) else { return nil }
        return (other, ready)
    }

    /// At high speeds the tile omits frames evenly. If a user selected a skipped
    /// frame, begin at its closest displayed neighbour; break ties toward the start.
    static func place(for index: Int, previous: Int, timing: LiveTiming) -> Int {
        if (0..<timing.shown).contains(previous), timing.frame(at: previous) == index { return previous }
        return (0..<timing.shown).min { abs(timing.frame(at: $0) - index) < abs(timing.frame(at: $1) - index) } ?? 0
    }
}
