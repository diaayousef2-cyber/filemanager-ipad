import SwiftUI

/// The round check mark shown on items while selecting.
struct SelectionMark: View {
    let selected: Bool
    /// On a picture, light or dark: a white ring on a soft shade, as in Photos.
    var onPicture = false
    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title2)
            .symbolRenderingMode(.palette)
            .foregroundStyle(selected ? Design.onAccent : onPicture ? Color.white : Color.secondary, selected ? Design.accent : Color(uiColor: .systemBackground).opacity(0.8))
            .background { if onPicture, !selected { Circle().fill(.black.opacity(0.3)).padding(1) } }
            .contentTransition(.symbolEffect(.replace))
            .elevation(.raised)
            .accessibilityHidden(true)
    }
}
