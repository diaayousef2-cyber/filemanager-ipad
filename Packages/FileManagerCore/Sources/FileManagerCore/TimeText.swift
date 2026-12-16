import Foundation

/// Times typed and shown as text, such as a video's thumbnail frame: "75", "75.5", "1:15", "1:01:15".
public enum TimeText {
    /// Longest accepted time, about 115 days.
    public static let limit = 1e7
    /// Reads seconds, "m:ss" or "h:mm:ss". A comma works as the decimal separator.
    /// Minutes and seconds after a colon stay below 60, and only the last part has a fraction.
    public static func parse(_ text: String) -> Double? {
        let cleaned = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty, cleaned.utf8.count <= 32 else { return nil }
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var total = 0.0
        for (index, part) in parts.enumerated() {
            // Only plain decimal digits: no signs, exponents, "inf" or "nan".
            guard !part.isEmpty, part.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == ".") }),
                  part.filter({ $0 == "." }).count <= 1, part != ".", let value = Double(part) else { return nil }
            let last = index == parts.count - 1
            if !last, part.contains(".") { return nil }
            if index > 0, value >= 60 { return nil }
            total = total * 60 + value
        }
        return total.isFinite && total <= limit ? total : nil
    }
    /// The inverse of `parse`, to a tenth of a second: 65.5 → "1:05.5".
    public static func format(_ value: Double) -> String {
        guard value.isFinite, value > 0, value <= limit else { return "0" }
        let tenths = Int((value * 10).rounded())
        let whole = tenths / 10, decimal = tenths % 10
        var seconds = whole >= 60 && whole % 60 < 10 ? "0" + String(whole % 60) : String(whole % 60)
        if decimal > 0 { seconds += "." + String(decimal) }
        guard whole >= 60 else { return seconds }
        let minutes = whole / 60 % 60, hours = whole / 3600
        if hours == 0 { return String(whole / 60) + ":" + seconds }
        return String(hours) + ":" + (minutes < 10 ? "0" : "") + String(minutes) + ":" + seconds
    }
}
