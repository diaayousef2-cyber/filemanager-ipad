import Foundation

/// How amounts read everywhere in the app. One place, so a size, a count or a wait never appears in two shapes.
enum Format {
    /// "3.2 MB"
    static func bytes(_ count: Int64) -> String { max(0, count).formatted(.byteCount(style: .file)) }
    static func bytes(_ count: Int) -> String { bytes(Int64(count)) }
    /// "1 item", "1,204 items"
    static func count(_ value: Int, _ noun: String) -> String { value == 1 ? "1 " + noun : value.formatted() + " " + noun + "s" }
    /// "5.1 MB/s"
    static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond >= 0, let count = Int64(exactly: bytesPerSecond.rounded(.down)) else { return "—" }
        return bytes(count) + "/s"
    }
    /// "42 s", "3 min", "1 h 20 min": a wait, rounded up.
    /// A number and its unit stay on one line.
    static func interval(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0, let total = Int(exactly: seconds.rounded(.up)) else { return "—" }
        if total < 60 { return "\(max(1, total))\u{00A0}s" }
        if total < 3600 { return "\(total / 60)\u{00A0}min" }
        return "\(total / 3600)\u{00A0}h \((total % 3600) / 60)\u{00A0}min"
    }
    /// "42%"
    static func percent(_ fraction: Double) -> String { (fraction.isFinite ? fraction : 0).formatted(.percent.precision(.fractionLength(0))) }
}
