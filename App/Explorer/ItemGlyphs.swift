import SwiftUI
import FileManagerCore

/// A folder drawn from shapes, so it follows the accent, dark mode and every size without images.
/// Sheets of paper look out of one that holds something; the standard folders carry their own symbol.
struct FolderGlyph: View {
    var tint = Design.accent
    var symbol: String?
    var filled = false
    var open = false
    var body: some View {
        GeometryReader { bounds in
            let width = min(bounds.size.width, bounds.size.height * 1.24), height = width / 1.24
            ZStack(alignment: .bottom) {
                FolderBack().fill(LinearGradient(colors: [tint.mix(with: .black, by: 0.16), tint.mix(with: .black, by: 0.28)], startPoint: .top, endPoint: .bottom))
                if filled {
                    paper(width * 0.76, height * 0.6, 0.86).offset(y: -height * 0.17)
                    paper(width * 0.82, height * 0.6, 1).offset(y: -height * 0.1)
                }
                FolderFront()
                    .fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.3), tint.mix(with: .white, by: 0.06)], startPoint: .top, endPoint: .bottom))
                    .overlay(alignment: .top) { FolderFront().stroke(.white.opacity(0.35), lineWidth: max(0.5, width * 0.006)) }
                    .frame(height: height * 0.76)
                    .rotation3DEffect(.degrees(open ? -26 : 0), axis: (x: 1, y: 0, z: 0), anchor: .bottom, perspective: 0.5)
                    .overlay {
                        if let symbol {
                            Image(systemName: symbol).font(.system(size: height * 0.27, weight: .semibold))
                                .foregroundStyle(tint.mix(with: .black, by: 0.35).opacity(0.55))
                        }
                    }
            }
            .frame(width: width, height: height)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
    private func paper(_ width: CGFloat, _ height: CGFloat, _ opacity: Double) -> some View {
        RoundedRectangle(cornerRadius: width * 0.05, style: .continuous).fill(Color(white: 0.97).opacity(opacity)).frame(width: width, height: height)
            .frame(maxHeight: .infinity, alignment: .top)
    }
    /// Symbols of the standard folders at the top of My Files.
    static func symbol(for entry: ExplorerEntry) -> String? {
        guard entry.anchor else { return nil }
        switch entry.name {
        case "Documents": return "doc.text"
        case "Downloads": return "arrow.down"
        case "Pictures": return "photo"
        case "Projects": return "hammer"
        default: return entry.id == AppModel.publicMirrorID ? "globe" : nil
        }
    }
}

private struct FolderBack: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.width * 0.08, tab = rect.width * 0.4, lip = rect.height * 0.12
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY - r))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + tab - r, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.minX + tab + r, y: rect.minY + lip), control1: CGPoint(x: rect.minX + tab, y: rect.minY), control2: CGPoint(x: rect.minX + tab, y: rect.minY + lip))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY + lip))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + lip + r), control: CGPoint(x: rect.maxX, y: rect.minY + lip))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        return path
    }
}
private struct FolderFront: Shape {
    func path(in rect: CGRect) -> Path { RoundedRectangle(cornerRadius: rect.width * 0.08, style: .continuous).path(in: rect) }
}

/// Nested albums: a small stack of cards.
struct AlbumGlyph: View {
    var tint = Design.accent
    var smart = false
    var body: some View {
        GeometryReader { bounds in
            let side = min(bounds.size.width, bounds.size.height)
            ZStack {
                card(side * 0.6, 0.45).offset(y: -side * 0.17)
                card(side * 0.7, 0.7).offset(y: -side * 0.08)
                card(side * 0.8, 1).offset(y: side * 0.04)
                    .overlay {
                        Image(systemName: smart ? "sparkles" : "rectangle.stack.fill").font(.system(size: side * 0.24, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92)).offset(y: side * 0.04)
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
    private func card(_ width: CGFloat, _ strength: Double) -> some View {
        RoundedRectangle(cornerRadius: width * 0.12, style: .continuous)
            .fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.22), tint], startPoint: .top, endPoint: .bottom))
            .opacity(strength).frame(width: width, height: width * 0.74)
    }
}

/// A file without a picture of its own: a page with its kind and extension.
struct DocumentGlyph: View {
    let kind: FileKind
    let ext: String
    var body: some View {
        GeometryReader { bounds in
            let height = min(bounds.size.height, bounds.size.width / 0.76), width = height * 0.76, color = Design.color(kind)
            VStack(spacing: height * 0.05) {
                Image(systemName: kind.symbol).font(.system(size: height * 0.27, weight: .light)).symbolRenderingMode(.hierarchical).foregroundStyle(color)
                if !ext.isEmpty, height > 60 {
                    Text(ext.prefix(5).uppercased()).font(.system(size: height * 0.105, weight: .bold, design: .rounded)).foregroundStyle(color)
                        .padding(.horizontal, height * 0.05).padding(.vertical, height * 0.015)
                        .background(color.opacity(0.14), in: Capsule()).lineLimit(1)
                }
            }
            .frame(width: width, height: height)
            .background {
                Page(fold: width * 0.24).fill(Design.panel)
                Page(fold: width * 0.24).fill(color.opacity(0.05).gradient)
            }
            .overlay { Page(fold: width * 0.24).stroke(Design.hairline, lineWidth: 0.75) }
            .overlay(alignment: .topTrailing) { Fold().fill(color.opacity(0.22)).frame(width: width * 0.24, height: width * 0.24) }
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
