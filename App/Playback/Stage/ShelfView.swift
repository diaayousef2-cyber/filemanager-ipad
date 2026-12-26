import SwiftUI
import FileManagerCore

/// Pictures put away: a small stack (at the trailing edge until dragged elsewhere); tap it for the
/// list, tap outside the list to close it. Tapping one brings it back (also over a full-screen
/// player).
struct ShelfView: View {
    @ObservedObject var stage: MediaStage
    let live: StageLive
    let full: StageRect
    let safe: StageRect
    let open: Bool
    let center: CGPoint
    /// Over a full-screen player the shelf comes and goes with its bars.
    let quiet: Bool
    /// The stack's travel while a finger drags it.
    @GestureState private var dragging: CGSize?
    private static let space = "shelf.space"

    /// The stack's center: where it was dragged to, kept on screen, else beside the trailing edge.
    static func center(live: StageLive, safe: StageRect) -> CGPoint {
        let point = live.shelfCenter.map { (x: Double($0.x), y: Double($0.y)) } ?? (x: safe.maxX - 36, y: safe.midY)
        return CGPoint(x: min(max(point.x, safe.minX + 30), safe.maxX - 30), y: min(max(point.y, safe.minY + 90), safe.maxY - 60))
    }
    /// Where minimized windows fly to.
    static func anchor(live: StageLive, safe: StageRect) -> CGRect {
        let center = center(live: live, safe: safe)
        return CGRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40)
    }

    var body: some View {
        let items = stage.state.minimized.compactMap { stage.item($0.id) }
        ZStack(alignment: .topLeading) {
            if open {
                // A tap anywhere outside the list closes it.
                Color.clear.frame(width: full.width, height: full.height)
                    .contentShape(Rectangle()).onTapGesture { live.shelfOpen = false }
                    .accessibilityHidden(true)
                list(items)
            } else { stack(items).transition(.opacity) }
        }
        .environment(\.colorScheme, .dark)
        .frame(width: full.width, height: full.height, alignment: .topLeading)
        .coordinateSpace(.named(Self.space))
        .opacity(quiet ? 0 : 1)
        .allowsHitTesting(!quiet).accessibilityHidden(quiet)
        .motion(Design.Motion.move, value: open)
        .motion(Design.Motion.move, value: items.map(\.id))
        .motion(Design.Motion.fade, value: quiet)
    }

    private func stack(_ items: [MediaItem]) -> some View {
        let travel = dragging ?? .zero
        // A button, whose glass takes the touches: with a tap or a UIKit surface of its own, a touch went through the
        // stack to the file beneath it.
        return Button { DebugTrail.note("SHELF TAPPED"); live.shelfOpen = true } label: { VStack(spacing: -10) {
            ForEach(items.suffix(3).reversed()) { item in
                ShelfPoster(item: item).frame(width: 40, height: 40).clipShape(Circle()).overlay { Circle().strokeBorder(.black.opacity(0.6), lineWidth: 2) }.arrives(scale: 0.5)
            }
            if items.count > 3 { Text("+\(items.count - 3)").font(Design.Typography.badge).foregroundStyle(.white).padding(.top, 12).contentTransition(.numericText()) }
        }
        .padding(6).contentShape(Capsule()) }
        .buttonStyle(.press)
        .floatingGlass(.regular, interactive: true)
        .scaleEffect(dragging == nil ? 1 : 1.08)
        .motion(Design.Motion.lift, value: dragging == nil)
        .fixedSize()
        // Once the finger moves it, letting go does not open it.
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .named(Self.space))
            .updating($dragging) { value, travel, _ in travel = value.translation }
            .onEnded { live.shelfCenter = CGPoint(x: center.x + $0.translation.width, y: center.y + $0.translation.height) })
        .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(items.count) minimized").accessibilityHint("Shows the minimized media. Drag to move it.")
        .accessibilityAction { live.shelfOpen = true }
        .accessibilityIdentifier("shelf")
        // Placed by its center, whatever its height.
        .position(x: center.x + travel.width, y: center.y + travel.height)
    }

    private func list(_ items: [MediaItem]) -> some View {
        let width = min(340, safe.width - 32), cx = Double(center.x), cy = Double(center.y)
        // Beside the stack, on the side with room.
        let right = cx > full.midX
        let x = right ? max(safe.minX + 16, cx - 34 - width) : min(safe.maxX - 16 - width, cx + 34)
        let rows = min(420, Double(items.count) * 64), height = rows + 108
        let y = min(max(safe.minY + 72, cy - height / 2), max(safe.minY + 72, safe.maxY - height - 16))
        return VStack(spacing: 0) {
            PanelHeader("Minimized") { Button("Restore All") { stage.restoreAll() }.rowAction() }
            // Native swipe actions track the finger and reveal the destructive
            // red trash affordance; the vertical list keeps scroll arbitration.
            List {
                ForEach(items) { item in
                    ShelfRow(stage: stage, item: item)
                        .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8)).listRowSeparator(.hidden).listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            SwipeRemove("Close", symbol: "xmark") { stage.close(item.id) }
                        }
                }
            }
            .listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 56)
            .frame(height: rows)
            Button("Close All", role: .destructive) { for item in items { stage.close(item.id) } }.rowAction().padding(.vertical, Design.Space.xs)
        }
        .frame(width: width)
        .floatingPanel()
        .grows(at: CGPoint(x: x, y: y), from: center, in: CGSize(width: full.width, height: full.height), scale: 0.4)
        .accessibilityIdentifier("shelf.list")
    }
}

private struct ShelfRow: View {
    let stage: MediaStage
    @ObservedObject var item: MediaItem
    var body: some View {
        Button { stage.restore(item.id) } label: {
            HStack(spacing: Design.Space.m) {
                ShelfPoster(item: item).frame(width: 72, height: 44).clipShape(.rounded(Design.Radius.small))
                VStack(alignment: .leading, spacing: Design.Space.xxs) {
                    Text(item.name).font(.subheadline.weight(.medium)).lineLimit(1).foregroundStyle(.primary)
                    if let playback = item.playback, playback.duration > 0 {
                        Text(PlayerTime.text(playback.seconds) + " / " + PlayerTime.text(playback.duration)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    } else { Text(item.kind.title).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }
            .padding(6).frame(minHeight: 56).contentShape(Rectangle())
        }
        .buttonStyle(.pressCard).hovers()
        .accessibilityLabel("Restore " + item.name).accessibilityIdentifier("shelf.item." + item.name)
        .accessibilityAction(named: Text("Close " + item.name)) { stage.close(item.id) }
    }
}

/// A put-away window's still (made when first shown here), else its kind's symbol.
private struct ShelfPoster: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var item: MediaItem
    var body: some View {
        ZStack {
            Design.color(item.kind).opacity(0.35)
            if let poster = item.poster { Image(uiImage: poster).resizable().scaledToFill() }
            else if item.kind != .audio {
                TileImage(entry: item.groupPosterEntry ?? item.file.entry, style: TileStyle(obscured: model.obscured, session: model.presentationID,
                    pictureSide: 64, allowLiveThumbnails: false, savedDockIconOnly: item.groupPosterEntry != nil), model: model, symbolSize: 15)
            } else { Image(systemName: item.kind.symbol).font(.subheadline.weight(.semibold)).foregroundStyle(.white) }
        }
    }
}
