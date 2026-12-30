import SwiftUI
import FileManagerCore

/// How long the private library stays open after the app is left: the usual times, or minutes typed by hand.
struct LockTimePicker: View {
    @Binding var time: PrivacyTimeout
    @State private var typing = false
    @State private var minutes = ""

    var body: some View {
        let known = PrivacyTimeout.allCases
        // The last row asks; it is never what is chosen.
        Picker(selection: Binding<PrivacyTimeout?>(get: { time }, set: { if let value = $0 { time = value } else { ask() } })) {
            ForEach(known.contains(time) ? known : known.dropLast() + [time, .never], id: \.self) { Text($0.title).tag(Optional($0)) }
            Text("Other Minutes…").tag(PrivacyTimeout?.none)
        } label: { RowLabel("Lock After Leaving", symbol: "lock.badge.clock.fill") }
        .accessibilityIdentifier("security.lock.time")
        .alert("Lock After Leaving", isPresented: $typing) {
            TextField("Minutes", text: $minutes).keyboardType(.numberPad).accessibilityIdentifier("security.lock.minutes")
            Button("Set") { if let count = typed { time = PrivacyTimeout(minutes: count) } }.disabled(typed == nil)
            Button("Cancel", role: .cancel) {}
        } message: { Text("Minutes, from 1 to \(PrivacyTimeout.mostMinutes.formatted()).") }
    }
    private func ask() {
        minutes = time.rawValue >= 60 ? String(time.rawValue / 60) : ""
        // The menu leaves first.
        Task { try? await Task.sleep(for: .milliseconds(350)); typing = true }
    }
    /// Arabic digits count too.
    private var typed: Int? {
        let digits = minutes.trimmingCharacters(in: .whitespaces).compactMap(\.wholeNumberValue)
        guard !digits.isEmpty, digits.count == minutes.trimmingCharacters(in: .whitespaces).count, digits.count < 6 else { return nil }
        let value = digits.reduce(0) { $0 * 10 + $1 }
        return (1...PrivacyTimeout.mostMinutes).contains(value) ? value : nil
    }
}
