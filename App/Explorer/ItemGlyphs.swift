import SwiftUI
import FileManagerCore

/// A file without a picture of its own: a page with its kind and extension.
struct DocumentGlyph: View {
    let kind: FileKind
    let ext: String
    var body: some View {
        GeometryReader { bounds in
            let height = min(bounds.size.height, bounds.size.width / 0.76), width = height * 0.76, color = Design.color(kind)
            VStack(spacing: height * 0.05) {
                Image(systemName: kind.symbol).font(.system(size: height * 0.27, weight: .medium)).symbolRenderingMode(.hierarchical).foregroundStyle(color)
                if !ext.isEmpty, height > 60 {
                    Text(ext.prefix(5).uppercased()).font(.system(size: height * 0.105, weight: .bold, design: .rounded)).foregroundStyle(color)
                        .padding(.horizontal, height * 0.05).padding(.vertical, height * 0.015)
                        .background(color.opacity(0.14), in: Capsule()).lineLimit(1)
                }
            }
            .frame(width: width, height: height)
            .background {
                Page(fold: width * 0.24).fill(Design.panel)
                Page(fold: width * 0.24).fill(LinearGradient(colors: [color.opacity(0.05), color.opacity(0.22)], startPoint: .top, endPoint: .bottom))
            }
            .overlay { Page(fold: width * 0.24).stroke(color.opacity(0.3), lineWidth: 0.75) }
            .overlay(alignment: .topTrailing) { Fold().fill(color.opacity(0.4)).frame(width: width * 0.24, height: width * 0.24) }
            .elevation(.raised)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
    private struct Page: Shape {
        let fold: CGFloat
        func path(in rect: CGRect) -> Path {
            let r = rect.width * 0.08
            var path = Path()
            path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX - fold, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + fold))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
            path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
            path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
            path.closeSubpath()
            return path
        }
    }
    private struct Fold: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: CGPoint(x: rect.minX, y: rect.minY)); path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY)); path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
            return path
        }
    }
}
