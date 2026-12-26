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
/// of what it holds look out. A folder that holds something stands open: its back reaches up behind all of that. An empty
/// one is closed and calm.
struct FolderPicture: View {
    let look: FolderLook
    let peek: FolderPeek?
    /// Holds something, known before the peek is read.
    let filled: Bool
    var open = false
    /// The part of the width it takes.
    var share: CGFloat = 1
    let style: TileStyle
    let model: AppModel
    @Environment(PressState.self) private var press: PressState?

    var body: some View {
        GeometryReader { bounds in
            // `height` is that of the folder and what looks out; an open back is higher still.
            let width = min(bounds.size.width * share, bounds.size.height / Self.openBack * 1.28), height = width / 1.28
            let raised = open || press?.pressed == true
            ZStack(alignment: .bottom) {
                FolderBack().fill(LinearGradient(colors: [look.tint.mix(with: .black, by: 0.12), look.tint.mix(with: .black, by: 0.24)], startPoint: .top, endPoint: .bottom))
                    .frame(height: height * (filled ? Self.openBack : 0.82))
                contents(width, height, raised: raised)
                front(width, height, raised: raised)
            }
            .frame(width: width, height: height * Self.openBack, alignment: .bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .motion(Design.Motion.lift, value: raised)
        }
        .accessibilityHidden(true)
    }

    private static let openBack: CGFloat = 1.07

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
        // They end just below the edge of the open back; raised, they look over it, and even turned not over its top.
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
            // Longer than wide: its lower edge stays behind the front, also raised.
            .frame(width: side, height: side + height * 0.08)
    }

    // MARK: The front

    /// Low, so that what the folder holds is what one sees; an empty folder is closed.
    private func front(_ width: CGFloat, _ height: CGFloat, raised: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: width * 0.075, style: .continuous)
        // Tipped open it looks lower, while the pictures rise: a little taller, it still covers their lower edges.
        let tall = height * ((peek?.pictures.isEmpty == false ? 0.28 : filled ? 0.33 : 0.66) + (raised && filled ? 0.07 : 0))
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

/// A folder or album with a picture chosen for it: the picture fills the whole square it was framed as. A small square
/// in the lower right corner, in the folder's color, says what it is; it can be read on any picture.
struct ChosenCover: View {
    /// The folder, or the file whose picture it is.
    let entry: ExplorerEntry
    let tint: Color
    var album = false
    var open = false
    var radius: CGFloat?
    let style: TileStyle
    let model: AppModel
    @Environment(PressState.self) private var press: PressState?
    var body: some View {
        GeometryReader { bounds in
            let side = min(bounds.size.width, bounds.size.height), raised = open || press?.pressed == true
            TileImage(entry: entry, style: style, model: model, symbolSize: side * 0.3)
                .frame(width: side, height: side).clipShape(.rounded(radius ?? side * 0.12))
                .overlay(alignment: .bottomTrailing) { CoverBadge(symbol: album ? "rectangle.stack.fill" : "folder.fill", tint: tint, side: side) }
                .scaleEffect(raised ? 1.03 : 1)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .motion(Design.Motion.lift, value: raised)
        }
        .accessibilityHidden(true)
    }
}
/// What a picture belongs to: white on a square of the folder's color, with a fine light edge and a shadow.
struct CoverBadge: View {
    let symbol: String
    let tint: Color
    /// Of the picture it lies on.
    let side: CGFloat
    var body: some View {
        let size = min(44, max(16, side * 0.23)), shape = RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
        Image(systemName: symbol).font(.system(size: size * 0.5, weight: .semibold)).foregroundStyle(.white)
            .frame(width: size, height: size)
            .background { shape.fill(LinearGradient(colors: [tint, tint.mix(with: .black, by: 0.18)], startPoint: .top, endPoint: .bottom)) }
            .overlay { shape.strokeBorder(.white.opacity(0.35), lineWidth: max(0.5, size * 0.025)) }
            .shadow(color: .black.opacity(0.35), radius: size * 0.12, y: size * 0.04)
            .padding(side < 60 ? 2 : side * 0.05)
            .accessibilityHidden(true)
    }
}

/// A small still picture inside a folder or a stack. Never a loop: only pictures lying on their own play.
struct PeekPicture: View {
    let entry: ExplorerEntry
    let style: TileStyle
    let model: AppModel
    /// Its side as a part of the tile's: a print of a stack is larger than one in a folder.
    var share: CGFloat = 0.55
    var body: some View {
        var small = style
        small.allowLiveThumbnails = false; small.gallery = false
        small.pictureSide = max(44, (style.pictureSide > 0 ? style.pictureSide : style.imageHeight) * share)
        return MediaTileImage(entry: entry, style: small, model: model, symbolSize: 16)
    }
}

private struct FolderBack: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.width * 0.075, tab = rect.width * 0.38, lip = rect.width * 0.082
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

/// An album: its cover, or its newest picture, whole, with the edges of the stack behind it. Without pictures, a card in
/// its color. The edges rise when a finger rests on it or something is about to be dropped on it.
struct AlbumStack: View {
    let tint: Color
    let smart: Bool
    let peek: FolderPeek?
    /// The album's cover, resolved by whoever lists it; leads the stack.
    let cover: ExplorerEntry?
    var open = false
    var radius: CGFloat?
    let style: TileStyle
    let model: AppModel
    @Environment(PressState.self) private var press: PressState?

    var body: some View {
        GeometryReader { bounds in
            let side = min(bounds.size.height, bounds.size.width), front = side * 0.92, corner = (radius ?? side * 0.12) * 0.92
            let raised = open || press?.pressed == true, step = side * (raised ? 0.055 : 0.04)
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            ZStack(alignment: .bottom) {
                edge(tint.mix(with: .black, by: 0.3), width: front * 0.78, front: front, corner: corner).offset(y: -step * 2)
                edge(tint.mix(with: .black, by: 0.08), width: front * 0.9, front: front, corner: corner).offset(y: -step)
                Group {
                    if let cover { TileImage(entry: cover, style: style, model: model, symbolSize: side * 0.3) }
                    else if let picture = peek?.pictures.first { PeekPicture(entry: picture, style: style, model: model, share: 0.92) }
                    else {
                        shape.fill(LinearGradient(colors: [tint.mix(with: .white, by: 0.3), tint.mix(with: .black, by: 0.1)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay { Image(systemName: symbol).font(.system(size: side * 0.28, weight: .semibold)).foregroundStyle(.white.opacity(0.95)) }
                    }
                }
                .frame(width: front, height: front).clipShape(shape)
                .overlay(alignment: .bottomTrailing) { if cover != nil || peek?.pictures.isEmpty == false { CoverBadge(symbol: symbol, tint: tint, side: front) } }
            }
            .frame(width: side, height: side, alignment: .bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .motion(Design.Motion.lift, value: raised)
            .motion(Design.Motion.fade, value: cover?.id ?? peek?.pictures.first?.id)
        }
        .accessibilityHidden(true)
    }
    private var symbol: String { smart ? "sparkles" : "rectangle.stack.fill" }
    /// A print behind the first; only its upper edge looks out.
    private func edge(_ color: Color, width: CGFloat, front: CGFloat, corner: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: corner, style: .continuous).fill(color).frame(width: width, height: front)
            .overlay(alignment: .top) { RoundedRectangle(cornerRadius: corner, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.75) }
    }
}
