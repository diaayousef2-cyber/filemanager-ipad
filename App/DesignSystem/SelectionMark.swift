import SwiftUI

/// The round check mark shown on items while selecting.
struct SelectionMark: View {
    let selected: Bool
    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .symbolRenderingMode(.palette)
            .foregroundStyle(selected ? Design.onAccent : Color.secondary, selected ? Design.accent : Color(uiColor: .systemBackground).opacity(0.8))
            .contentTransition(.symbolEffect(.replace))
            .elevation(.raised)
            .accessibilityHidden(true)
    }
}
