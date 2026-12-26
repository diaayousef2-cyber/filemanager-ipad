import Foundation

/// Interpret the entire typed value, never a concatenation of whatever digits happened to be in it.
/// The field displays values without grouping: accept ungrouped decimal digits, including Arabic
/// numerals, a single decimal point/comma/Arabic decimal separator, and an optional leading sign.
enum SliderNumberInput {
    static func parse(_ input: String, whole: Bool) -> Double? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 96 else { return nil }
        var ascii = "", hasDigit = false, hasPoint = false
        ascii.reserveCapacity(text.utf8.count)
        for character in text {
            if let scalar = character.unicodeScalars.first, character.unicodeScalars.count == 1,
               scalar.properties.generalCategory == .decimalNumber, let digit = character.wholeNumberValue {
                if whole && hasPoint && digit != 0 { return nil }
                ascii.append(String(digit)); hasDigit = true
            } else if character == "." || character == "," || character == "\u{066b}" {
                guard !hasPoint else { return nil }
                ascii.append("."); hasPoint = true
            } else if (character == "-" || character == "\u{2212}" || character == "+") && ascii.isEmpty {
                ascii.append(character == "+" ? "+" : "-")
            } else { return nil }
        }
        guard hasDigit, let value = Double(ascii), value.isFinite, !whole || value == value.rounded() else { return nil }
        return value
    }
}
