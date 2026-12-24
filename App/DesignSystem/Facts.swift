import SwiftUI

/// A fact in a few letters: "Unlocked", "12 items", "4 GB free". Tinted, never tapped (that is `Chip`).
struct FactChip: View {
    let text: String
    var symbol: String?
    var tint: Color
    /// Rolls the digits when the fact is a number.
    var value: Double
    init(_ text: String, symbol: String? = nil, tint: Color = Design.accent, value: Double = 0) { self.text = text; self.symbol = symbol; self.tint = tint; self.value = value }
    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).imageScale(.small).contentTransition(.symbolEffect(.replace)).accessibilityHidden(true) }
            Text(text).monospacedDigit().contentTransition(.numericText(value: value)).lineLimit(1)
        }
        .font(.footnote.weight(.semibold))
        // A little toward the text color: readable on its own wash in light and dark.
        .foregroundStyle(tint.mix(with: .primary, by: 0.28))
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(tint.opacity(0.16), in: Capsule())
        .motion(Design.Motion.quick, value: text)
        .accessibilityElement(children: .combine)
    }
}

/// A light that says something is connected, working or waiting; it breathes while `live`.
struct StatusDot: View {
    var tint = Design.success
    var live = false
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Circle().fill(tint).frame(width: size, height: size)
            .background {
                if live, !reduceMotion, !EndlessMotion.still {
                    Circle().fill(tint).phaseAnimator([false, true]) { dot, wide in
                        dot.scaleEffect(wide ? 2.6 : 1).opacity(wide ? 0 : 0.5)
                    } animation: { wide in wide ? .easeOut(duration: 1.2) : .linear(duration: 0.01) }
                }
            }
            .accessibilityHidden(true)
    }
}

/// Wraps its children like words: chips.
struct FlowLayout: Layout {
    var spacing: CGFloat = Design.Space.s

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity, lines = arrange(width, subviews)
        let height = lines.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: lines.map(\.width).max() ?? 0, height: height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for line in arrange(bounds.width, subviews) {
            var x = bounds.minX
            for index in line.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + line.y + (line.height - size.height) / 2),
                                      proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
                x += size.width + spacing
            }
        }
    }
    private struct Line { var y: CGFloat; var width: CGFloat = 0; var height: CGFloat = 0; var items: [Int] = [] }
    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> [Line] {
        var lines = [Line(y: 0)]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified), last = lines[lines.count - 1]
            let next = last.items.isEmpty ? size.width : last.width + spacing + size.width
            if next > width + 0.5, !last.items.isEmpty {
                lines.append(Line(y: last.y + last.height + spacing, width: size.width, height: size.height, items: [index]))
            } else {
                lines[lines.count - 1].width = next
                lines[lines.count - 1].height = max(last.height, size.height)
                lines[lines.count - 1].items.append(index)
            }
        }
        return lines
    }
}

/// A handful of tiles without a hole at the end: a last row that is not full shares its width. Not for long lists.
struct FilledGrid<Content: View>: View {
    private let minimum: CGFloat
    private let spacing: CGFloat
    private let content: Content
    @Environment(\.dynamicTypeSize) private var type
    init(minimum: CGFloat = 200, spacing: CGFloat = Design.Space.m, @ViewBuilder content: () -> Content) { self.minimum = minimum; self.spacing = spacing; self.content = content() }
    var body: some View {
        FilledLayout(minimum: minimum * (type.isAccessibilitySize ? 1.8 : type >= .xxLarge ? 1.15 : 1), spacing: spacing) { content }
    }
}
private struct FilledLayout: Layout {
    let minimum: CGFloat
    let spacing: CGFloat
    /// How many tiles each row has: as even as possible, the longer rows first.
    private func rows(_ width: CGFloat, _ count: Int) -> [Int] {
        guard count > 0 else { return [] }
        let columns = max(1, Int((width + spacing) / (minimum + spacing))), lines = (count + columns - 1) / columns
        if columns <= 2 { return (0..<lines).map { min(columns, count - $0 * columns) } }
        return (0..<lines).map { count / lines + ($0 < count % lines ? 1 : 0) }
    }
    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = [], y: CGFloat = 0
        for amount in rows(width, subviews.count) {
            // Not `each`: the syntax check takes that for the keyword.
            let side = max(0, (width - spacing * CGFloat(amount - 1)) / CGFloat(amount))
            let row = subviews[frames.count..<(frames.count + amount)]
            let height = row.map { $0.sizeThatFits(ProposedViewSize(width: side, height: nil)).height }.max() ?? 0
            for index in 0..<amount { frames.append(CGRect(x: (side + spacing) * CGFloat(index), y: y, width: side, height: height)) }
            y += height + spacing
        }
        return frames
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let asked = proposal.width ?? minimum * 2 + spacing
        let width = asked.isFinite ? asked : (minimum + spacing) * CGFloat(max(1, subviews.count))
        return CGSize(width: width, height: arrange(width, subviews).last?.maxY ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, frame) in arrange(bounds.width, subviews).enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }
}
