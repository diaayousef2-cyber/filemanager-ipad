import Foundation

/// Fingers that pass over rows in select mode. Begun on a row that is chosen they let rows go, else they choose them, as in
/// Files and Photos; going back over the way undoes it, and every row is again what it was before.
public struct SelectionSweep: Equatable, Sendable {
    public let removes: Bool
    private let before: Set<String>

    /// - Parameter first: the row under the finger when it began.
    public init(from first: String?, chosen: Set<String>) { removes = first.map(chosen.contains) ?? false; before = chosen }

    public func pass(_ row: String, in chosen: inout Set<String>) { if removes { chosen.remove(row) } else { chosen.insert(row) } }
    public func leave(_ row: String, in chosen: inout Set<String>) { if before.contains(row) { chosen.insert(row) } else { chosen.remove(row) } }
}
