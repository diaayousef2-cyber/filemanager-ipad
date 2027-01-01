import Foundation

/// The line that shows how far a page has loaded. It begins at once, never goes back, waits just before its end until
/// the page is there, and then runs out.
public struct LoadingProgress: Equatable, Sendable {
    public private(set) var value = 0.0
    public private(set) var shown = false
    public init() {}
    public mutating func begin() { value = 0; shown = true }
    /// False when there is nothing to draw: too small a step, or one back.
    public mutating func advance(to progress: Double) -> Bool {
        guard shown, value < 1, progress.isFinite else { return false }
        let next = min(0.97, progress)
        guard next > value + 0.004 else { return false }
        value = next
        return true
    }
    public mutating func finish() { if shown { value = 1 } }
    public mutating func hide() { shown = false }
}
