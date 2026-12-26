import Foundation

/// Times as the player shows them: 1:05, 1:02:03.
enum PlayerTime {
    static func text(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e9 else { return "–:––" }
        let seconds = Int(value); return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    /// To a tenth of a second, for loop edges and cuts: 1:05.3.
    static func precise(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e9 else { return "–:––" }
        let tenths = Int((value * 10).rounded(.down)) % 10
        return text(value) + "." + String(tenths)
    }
    /// A signed difference: +0:30, −1:05.
    static func delta(_ value: Double) -> String { (value >= 0 ? "+" : "−") + text(abs(value)) }
    /// Spoken: "1 minute, 5 seconds".
    static func spoken(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < 1e9 else { return "unknown" }
        return Duration.seconds(value.rounded(.down)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }
}
