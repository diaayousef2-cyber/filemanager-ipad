import SwiftUI
import FileManagerCore

/// A finger rests on the tile this belongs to: folders let their pictures rise. Kept by the cell, not part of its state.
@MainActor @Observable final class PressState { var pressed = false }

/// How a folder is drawn: its tone, and the symbol of a standard folder. The same everywhere, whatever it holds.
struct FolderLook: Equatable {
    var tint: Color
    var symbol: String?
    init(tint: Color, symbol: String? = nil) { self.tint = tint; self.symbol = symbol }
    init(_ entry: ExplorerEntry, tone: FolderTone) { tint = Design.color(tone); symbol = Self.symbol(for: entry) }
    @MainActor init(_ entry: ExplorerEntry, model: AppModel) { self.init(entry, tone: FolderTone.resolved(own: entry.annotation?.folderTone, library: model.folderTone)) }
    /// Symbols of the standard folders at the top of My Files.
    static func symbol(for entry: ExplorerEntry) -> String? {
        guard entry.anchor else { return nil }
        switch entry.name {
        case "Documents": return "doc.text.fill"
        case "Downloads": return "arrow.down"
        case "Pictures": return "photo.fill"
        case "Projects": return "hammer.fill"
        default: return entry.id == AppModel.publicMirrorID ? "globe" : nil
        }
    }
}

/// A folder drawn from shapes, with its newest pictures looking out of it. They come up when a finger rests on it
/// or something is about to be dropped into it, and its front tips open. Without pictures, sheets with the symbols
/// of what it holds look out; an empty one is closed and calm.
struct FolderPicture: View {
    let look: FolderLook
    let peek: FolderPeek?
    /// Holds something, known before the peek is read.
    let filled: Bool
    var open = false
    let style: TileStyle
    let model: AppModel
    @Environment(PressState.self) private var press: PressState?

    var body: some View {
        GeometryReader { bounds in
            let width = min(bounds.size.width, bounds.size.height * 1.28), height = width / 1.28
            let raised = open || press?.pressed == true
            ZStack(alignment: .bottom) {
                FolderBack().fill(LinearGradient(colors: [look.tint.mix(with: .black, by: 0.12), look.tint.mix(with: .black, by: 0.24)], startPoint: .top, endPoint: .bottom))
                    .frame(height: height * 0.82)
                contents(width, height, raised: raised)
                front(width, height, raised: raised)
            }
            .frame(width: width, height: height, alignment: .bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .motion(Design.Motion.lift, value: raised)
        }
        .accessibilityHidden(true)
    }

    // MARK: What looks out

    @ViewBuilder private func contents(_ width: CGFloat, _ height: CGFloat, raised: Bool) -> some View {
        if let pictures = peek?.pictures, !pictures.isEmpty {
            // From the back to the front.
            ForEach(Array(pictures.enumerated().reversed()), id: \.element.id) { index, picture in
                let place = Placement(index, of: pictures.count, raised: raised)
                PeekPicture(entry: picture, style: style, model: model)
                    .frame(width: height * 0.68, height: height * 0.68).clipShape(.rounded(height * 0.06))
                    .overlay { edge(height * 0.06) }
                    .rotationEffect(.degrees(place.turn))
                    .offset(x: width * place.x, y: height * place.y)
                    .frame(height: height, alignment: .top)
                    .transition(.offset(y: height * 0.34).combined(with: .opacity))
            }
        } else if filled {
            // Small, one sheet says it.
            let kinds = height < 60 ? [] : peek?.kinds ?? []
            ForEach(Array((0..<max(1, min(3, kinds.count))).reversed()), id: \.self) { index in
                let place = Placement(index, of: max(1, min(3, kinds.count)), raised: raised)
                sheet(kinds.indices.contains(index) ? kinds[index].kind : nil, height)
                    .rotationEffect(.degrees(place.turn))
                    .offset(x: width * place.x, y: height * (place.y + 0.03))
                    .frame(height: height, alignment: .top)
            }
        }
    }
    /// Three pictures fan out behind each other; one alone stands straight.
    private struct Placement {
        // Even raised and turned, nothing reaches over the top of the folder's frame.
        var x: CGFloat = 0, y: CGFloat = 0.07, turn = 0.0
        init(_ index: Int, of count: Int, raised: Bool) {
            let lift: CGFloat = raised ? 0.06 : 0, spread: CGFloat = raised ? 1.18 : 1
            switch (count, index) {
            case (1, _): (x, y, turn) = (0, 0.07 - lift, 0)
            case (2, 0): (x, y, turn) = (-0.12 * spread, 0.09 - lift, -5 * spread)
            case (2, _): (x, y, turn) = (0.13 * spread, 0.105 - lift, 7 * spread)
            case (_, 0): (x, y, turn) = (0, 0.07 - lift, raised ? 0 : -1)
            case (_, 1): (x, y, turn) = (0.2 * spread, 0.125 - lift * 0.8, 9 * spread)
            default: (x, y, turn) = (-0.2 * spread, 0.125 - lift * 0.8, -9 * spread)
            }
        }
    }
    private func edge(_ radius: CGFloat) -> some View { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.white.opacity(0.65), lineWidth: max(1, radius * 0.18)) }
    private func sheet(_ kind: FileKind?, _ height: CGFloat) -> some View {
        let side = height * 0.56, tint = look.tint
        return RoundedRectangle(cornerRadius: height * 0.06, style: .continuous)
            .fill(LinearGradient(colors: [Color(white: 0.99), tint.mix(with: .white, by: 0.78)], startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .top) {
                if let kind { Image(systemName: kind.symbol).font(.system(size: height * 0.2, weight: .semibold)).foregroundStyle(tint.mix(with: .black, by: 0.2)).padding(.top, height * 0.075) }
            }
            .frame(width: side, height: side)
    }

    // MARK: The front

    /// Low, so that what the folder holds is what one sees; an empty folder is closed.
    private func front(_ width: CGFloat, _ height: CGFloat, raised: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: width * 0.075, style: .continuous)
        let tall = height * (peek?.pictures.isEmpty == false ? 0.28 : filled ? 0.33 : 0.66)
        return shape
            .fill(LinearGradient(colors: [look.tint.mix(with: .white, by: 0.2), look.tint], startPoint: .topLeading, endPoint: .bottomTrailing))
            // Light from above, along the upper edge.
            .overlay { shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.65), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom), lineWidth: max(0.75, width * 0.008)) }
            .overlay(alignment: .bottomLeading) { marks(height).padding(.horizontal, width * 0.06).padding(.vertical, height * 0.065) }
            .frame(height: tall)
            .rotation3DEffect(.degrees(raised ? -24 : 0), axis: (x: 1, y: 0, z: 0), anchor: .bottom, perspective: 0.45)
    }
    /// The folder's own symbol, or those of what it holds.
    @ViewBuilder private func marks(_ height: CGFloat) -> some View {
        let size = height * (filled ? 0.12 : 0.15)
        if let symbol = look.symbol { Image(systemName: symbol).font(.system(size: size * (height < 60 ? 1.35 : 1.1), weight: .bold)).foregroundStyle(.white.opacity(0.95)) }
        else if let kinds = peek?.kinds, !kinds.isEmpty, height > 60, peek?.pictures.isEmpty == false {
            HStack(spacing: size * 0.4) {
                ForEach(kinds, id: \.kind) { Image(systemName: $0.kind.symbol).font(.system(size: size * 0.9, weight: .semibold)).foregroundStyle(.white.opacity(0.92)) }
            }
        }
    }
}

/// A folder or album with a picture chosen for it: the picture is the cover, whole, in the square it was framed as.
/// Behind it a little of the folder, or of the stack, shows what it is.
struct ChosenCover: View {
    /// The folder, or the file whose picture it is.
    let entry: ExplorerEntry
    let tint: Color
    var album = false
    var open = false
    let style: TileStyle
    let model: AppModel
    @Environment(PressState.self) private var press: PressState?
    var body: some View {
        GeometryReader { bounds in
            let side = min(bounds.size.width, bounds.size.height / TileMetrics.coverShare), raised = open || press?.pressed == true
            ZStack(alignment: .bottom) {
                if album {
                    RoundedRectangle.rounded(side * 0.08).fill(tint.mix(with: .black, by: 0.12)).frame(width: side * 0.88, height: side).frame(height: side * TileMetrics.coverShare, alignment: .top)
                } else {
                    FolderBack().fill(LinearGradient(colors: [tint, tint.mix(with: .black, by: 0.25)], startPoint: .top, endPoint: .bottom)).frame(width: side, height: side * TileMetrics.coverShare)
                }
                TileImage(entry: entry, style: style, model: model, symbolSize: side * 0.3)
                    .frame(width: side, height: side).clipShape(.rounded(side * 0.08))
                    .overlay { RoundedRectangle.rounded(side * 0.08).strokeBorder(.white.opacity(0.3), lineWidth: max(0.75, side * 0.006)) }
            }
            .scaleEffect(raised ? 1.03 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .motion(Design.Motion.lift, value: raised)
        }
        .accessibilityHidden(true)
    }
}

/// A small still picture inside a folder or a stack. Never a loop: only pictures lying on their own play.
struct PeekPicture: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    var body: some View {
        var small = style
        small.allowLiveThumbnails = false; small.gallery = false
        small.pictureSide = max(44, (style.pictureSide > 0 ? style.pictureSide : style.imageHeight) * 0.55)
        return MediaTileImage(entry: entry, style: small, model: model, symbolSize: 16)
    }
}

private struct FolderBack: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.width * 0.075, tab = rect.width * 0.38, lip = rect.height * 0.12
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

/// An album: its own pictures as a loose stack of prints. Without pictures, cards in its color. The stack spreads
/// when a finger rests on it or something is about to be dropped on it.
struct AlbumStack: View {
    let tint: Color
    let smart: Bool
    let peek: FolderPeek?
    /// The album's cover, resolved by whoever lists it; leads the stack.
    let cover: ExplorerEntry?
    var open = false
    let style: TileStyle
    let model: AppModel
    @Environment(PressState.self) private var press: PressState?

    private var prints: [ExplorerEntry] {
        guard let cover else { return peek?.pictures ?? [] }
        return [cover] + (peek?.pictures ?? []).filter { $0.id != cover.id }.prefix(2)
    }
    var body: some View {
        GeometryReader { bounds in
            let side = min(bounds.size.height, bounds.size.width), print = side * 0.86
            let raised = open || press?.pressed == true, prints = prints
            ZStack {
                ForEach(Array((0..<3).reversed()), id: \.self) { index in
                    let place = Self.place(index, raised: raised)
                    card(index, prints, print)
                        .rotationEffect(.degrees(place.turn))
                        .offset(x: side * place.x, y: side * place.y)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .motion(Design.Motion.lift, value: raised)
            .motion(Design.Motion.lift, value: prints.map(\.id))
        }
        .accessibilityHidden(true)
    }
    private static func place(_ index: Int, raised: Bool) -> (x: CGFloat, y: CGFloat, turn: Double) {
        switch index {
        case 0: (0, raised ? -0.02 : 0.02, 0)
        case 1: (raised ? 0.07 : 0.035, raised ? -0.03 : -0.02, raised ? 9 : 5)
        default: (raised ? -0.07 : -0.035, raised ? -0.03 : -0.02, raised ? -9 : -5)
        }
    }
    @ViewBuilder private func card(_ index: Int, _ prints: [ExplorerEntry], _ side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: side * 0.1, style: .continuous)
        Group {
            if prints.indices.contains(index) {
                if index == 0, cover != nil { TileImage(entry: prints[0], style: style, model: model, symbolSize: 20) }
                else { PeekPicture(entry: prints[index], style: style, model: model) }
            } else {
                shape.fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.3), tint.mix(with: .black, by: 0.1)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay {
                        if index == 0 { Image(systemName: smart ? "sparkles" : "rectangle.stack.fill").font(.system(size: side * 0.3, weight: .semibold)).foregroundStyle(.white.opacity(0.95)) }
                    }
                    .brightness(index == 0 ? 0 : -0.12)
            }
        }
        .frame(width: side, height: side).clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.7), lineWidth: max(1, side * 0.018)) }
        .elevation(index == 0 ? .raised : .flat)
        .overlay(alignment: .bottomTrailing) {
            if index == 0, !prints.isEmpty, side > 60 {
                Image(systemName: smart ? "sparkles" : "rectangle.stack.fill").font(.system(size: max(10, side * 0.1), weight: .bold)).foregroundStyle(.white)
                    .frame(width: side * 0.22, height: side * 0.22).background(tint.gradient, in: Circle()).padding(side * 0.05)
            }
        }
    }
}
