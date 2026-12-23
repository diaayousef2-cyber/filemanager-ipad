import Foundation

/// Rules for the numeric passcode that opens a private library. The passcode is the
/// only secret: it opens the library on any device, from a backup and in the Windows
/// recovery tool. Guessing through the app is slowed by `UnlockAttempts`.
public enum Passcode {
    /// What opens a library. New passcodes have 4 to 6 digits; one made with version 2.3 may be longer.
    public static let lengths = 4...16
    public static let newLengths = 4...6
    /// The digits of a valid passcode, or nil. Only ASCII digits are accepted, so the
    /// same passcode always produces the same bytes (full-width or Arabic-Indic digits
    /// would look identical on screen and derive a different key).
    public static func normalize(_ text: String) -> String? {
        let scalars = text.unicodeScalars
        guard lengths.contains(scalars.count), scalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else { return nil }
        return String(String.UnicodeScalarView(scalars))
    }
    /// The digits of a passcode that may be set now.
    static func new(_ text: String) throws -> String {
        guard let digits = normalize(text), newLengths.contains(digits.count) else { throw FMError.unsupported("Use a passcode of 4 to 6 digits.") }
        return digits
    }
    /// Passcodes that people commonly choose. They are allowed, with a warning.
    public static func isEasyToGuess(_ digits: String) -> Bool {
        let values = digits.unicodeScalars.map { Int($0.value) - 48 }
        guard values.count >= 2, values.allSatisfy({ (0...9).contains($0) }) else { return false }
        if Set(values).count == 1 { return true }
        let steps = zip(values.dropFirst(), values).map { $0 - $1 }
        if steps.allSatisfy({ $0 == 1 }) || steps.allSatisfy({ $0 == -1 }) { return true }
        // Repeating pairs such as 1212 or 696969.
        if values.count % 2 == 0, values.count >= 4, (2..<values.count).allSatisfy({ values[$0] == values[$0 % 2] }) { return true }
        // Repeating halves such as 123123.
        if values.count == 6, Array(values[0..<3]) == Array(values[3..<6]) { return true }
        return common.contains(digits)
    }
    private static let common: Set<String> = [
        "2580", "0852", "1004", "2000", "1122", "1313", "4321", "2001", "1010", "7777", "6969", "1001", "5683",
        "112233", "123321", "159753", "147258", "102030", "654321", "121212", "131313", "000000", "520520", "222333"
    ]
}

/// Failed passcode entries, persisted so restarts do not reset the delay.
///
/// Wall-clock deadlines can be skipped by moving the clock forward; an in-process
/// monotonic deadline covers the running app, and the remaining delay is capped at the
/// full delay so moving the clock backward never creates an endless lock.
public struct UnlockAttempts: Codable, Equatable, Sendable {
    public var failures = 0
    /// Seconds since 1970 until which entries are refused.
    public var lockedUntil: Double = 0
    /// Seconds since 1970 of the latest failure, for the notice after the next unlock.
    public var lastFailure: Double?
    public init(failures: Int = 0, lockedUntil: Double = 0) { self.failures = failures; self.lockedUntil = lockedUntil }
    public static let freeAttempts = 5
    /// Attempts 1–5 are free; then 1 min, 5 min, 15 min, and 1 hour for each later one.
    public static func delay(afterFailures count: Int) -> TimeInterval {
        switch max(0, min(count, 1_000)) - freeAttempts {
        case ...0: return 0
        case 1: return 60
        case 2: return 300
        case 3: return 900
        default: return 3600
        }
    }
    public func remaining(now: Double) -> TimeInterval {
        guard now.isFinite, lockedUntil.isFinite else { return Self.delay(afterFailures: failures) }
        return min(max(0, lockedUntil - now), Self.delay(afterFailures: failures))
    }
    public mutating func recordFailure(now: Double) {
        failures = min(max(0, min(failures, 1_000)) + 1, 1_000)
        if now.isFinite { lastFailure = now }
        lockedUntil = now.isFinite ? now + Self.delay(afterFailures: failures) : 0
    }
}
