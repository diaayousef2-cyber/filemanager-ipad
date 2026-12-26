#if DEBUG
import SwiftUI
import UIKit

/// Temporary: what happens, written on the screen for the film.
@MainActor @Observable final class DebugTrail {
    static let shared = DebugTrail()
    var lines: [String] = []
    static func note(_ text: String) {
        let time = String(format: "%.1f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000))
        shared.lines.append(time + " " + text)
        if shared.lines.count > 26 { shared.lines.removeFirst(shared.lines.count - 26) }
    }
    static func hit(_ x: Double, _ y: Double) -> String {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).flatMap(\.windows).filter({ $0.bounds.width > 500 && !$0.isHidden }).min(by: { $0.windowLevel < $1.windowLevel }) else { return "no window" }
        var view = window.hitTest(CGPoint(x: x, y: y), with: nil), names: [String] = []
        while let shown = view, names.count < 3 { names.append(String(String(describing: type(of: shown)).prefix(34))); view = shown.superview }
        return names.joined(separator: " < ")
    }
}
struct DebugTrailView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 1) { ForEach(Array(DebugTrail.shared.lines.enumerated()), id: \.offset) { Text($0.element) } }
            .font(.system(size: 13, weight: .bold, design: .monospaced)).foregroundStyle(.black).padding(4).background(.yellow.opacity(0.85))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).allowsHitTesting(false).accessibilityHidden(true)
    }
}
#endif
