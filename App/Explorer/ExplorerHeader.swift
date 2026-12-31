import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// In-app drag payload for SwiftUI drop targets (the path, the Recently Deleted tile). Holds only an identifier;
/// the dragged items themselves are `AppModel.draggedEntries`.
struct DraggedItem: Transferable {
    let id: String
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: .fileManagerItem) { Data($0.id.utf8) } importing: { DraggedItem(id: String(decoding: $0, as: UTF8.self)) }
    }
}

/// The big title at the top of the list: the name, the path to it (every level can be tapped and takes dropped
/// items) and how much there is. It scrolls away with the rows; the bar then shows the name.
struct ExplorerHeader: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        let source = model.source, path = source.path, root = model.atLibraryRoot
        VStack(alignment: .leading, spacing: Design.Space.xxs) {
            HStack(alignment: .center, spacing: Design.Space.m) {
                Text(source.title).font(Design.Typography.hero).lineLimit(1).minimumScaleFactor(0.6)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if root { LibraryPlaces() }
                if model.destination == .trash, !model.searchingEverywhere {
                    Button("Empty", systemImage: "trash.slash", role: .destructive) { model.confirmation = .emptyTrash }
                        .rowAction().disabled(model.entries.isEmpty).accessibilityIdentifier("trash.empty")
                }
            }
            if path.count > 1 {
                // The count stands right behind the path; a path too long for that scrolls before it.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Design.Space.s) { PathSteps(steps: path).fixedSize(); ListingCount().fixedSize() }
                    HStack(spacing: Design.Space.s) { PathBar(steps: path); ListingCount().fixedSize() }
                }
                .frame(minHeight: Design.Size.touch)
                if let note = source.note { self.note(note) }
            } else {
                HStack(spacing: Design.Space.s) {
                    ListingCount()
                    if let note = source.note { self.note(note) }
                }
                .frame(minHeight: 30)
            }
        }
        .padding(.horizontal, Design.Space.l).padding(.top, Design.Space.s).padding(.bottom, Design.Space.s)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(LeavesSelection())
    }
    private func note(_ text: String) -> some View { Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2) }
    /// About the height it takes, so the list starts in its place before the header is measured.
    static func height(traits: UITraitCollection, levels: Int) -> CGFloat {
        func line(_ style: UIFont.TextStyle) -> CGFloat { UIFont.preferredFont(forTextStyle: style, compatibleWith: traits).lineHeight }
        return ceil(max(Design.Size.touch, line(.largeTitle)) + (levels > 1 ? Design.Size.touch : max(30, line(.footnote) + 10)) + 18)
    }
}

/// "128 items", rolling as they come and go, and a quiet sign of work that takes longer than a moment.
private struct ListingCount: View {
    @EnvironmentObject private var model: AppModel
    @State private var slow = false
    var body: some View {
        let busy = model.loading || model.filtering || model.searching, count = model.visible.count
        HStack(spacing: Design.Space.s) {
            if count > 0 { FactChip(Format.count(count, "item"), symbol: "square.grid.2x2.fill", value: Double(count)) }
            if slow, busy { ProgressRing(size: 16).arrives(scale: 0.5) }
        }
        .motion(Design.Motion.quick, value: slow && busy)
        .motion(Design.Motion.quick, value: count > 0)
        .task(id: busy) {
            slow = false
            guard busy else { return }
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            slow = true
        }
    }
}

private struct PathBar: View {
    let steps: [PathStep]
    var body: some View {
        ScrollView(.horizontal) { PathSteps(steps: steps, inset: false) }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .defaultScrollAnchor(.trailing, for: .initialOffset).defaultScrollAnchor(.leading, for: .alignment)
            .padding(.leading, -Design.Space.s)
    }
}
private struct PathSteps: View {
    let steps: [PathStep]
    /// Its first name stands in line with the title above.
    var inset = true
    var body: some View {
        HStack(spacing: Design.Space.xxs) {
            ForEach(steps) { step in
                if step != steps.first { Image(systemName: "chevron.forward").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true) }
                Crumb(step: step, current: step == steps.last)
            }
        }
        .padding(.leading, inset ? -Design.Space.s : 0)
        .accessibilityElement(children: .contain).accessibilityLabel("Folder path")
    }
}

/// One level of the path. Dragged items can be dropped on it.
private struct Crumb: View {
    @EnvironmentObject private var model: AppModel
    let step: PathStep
    let current: Bool
    @State private var targeted = false
    var body: some View {
        Button { model.go(to: step) } label: {
            HStack(spacing: Design.Space.xs) {
                if let symbol = step.symbol { Image(systemName: symbol).font(.footnote.weight(.medium)) }
                Text(step.title).lineLimit(1)
            }
            .font(.subheadline.weight(current ? .semibold : .regular))
            .foregroundStyle(targeted ? Design.onAccent : current ? Color.primary : Design.accent)
            .padding(.horizontal, Design.Space.s).frame(minHeight: 32)
            .background(targeted ? Design.accent : .clear, in: Capsule())
            .scaleEffect(targeted ? 1.06 : 1)
            .frame(minHeight: Design.Size.touch).contentShape(Rectangle()).contentShape(.hoverEffect, Capsule())
        }
        .buttonStyle(.pressCard).hoverEffect(.highlight)
        .disabled(current)
        .accessibilityAddTraits(current ? .isSelected : [])
        .takesRows(current ? nil : step.target, targeted: $targeted)
        .motion(Design.Motion.quick, value: targeted)
    }
}

extension View {
    /// Rows dragged in the explorer can be dropped here.
    func takesRows(_ target: DropTarget?, targeted: Binding<Bool>) -> some View { modifier(RowDrop(target: target, targeted: targeted)) }
}
private struct RowDrop: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let target: DropTarget?
    @Binding var targeted: Bool
    func body(content: Content) -> some View {
        content.dropDestination(for: DraggedItem.self) { items, _ in
            target.map { model.dropDragged(items.map(\.id), into: $0) } ?? false
        } isTargeted: { inside in
            let takes = inside && target.map { model.dropEffect(on: $0) != .none } ?? false
            if takes, !targeted { Haptics.select() }
            targeted = takes
        }
    }
}

/// While rows are dragged and the path has scrolled away: the levels above and Recently Deleted, within reach.
struct DragStrip: View {
    @EnvironmentObject private var model: AppModel
    let header: HeaderTracker
    var body: some View {
        let steps = model.source.path.dropLast().filter { $0.target != nil }
        let trash = model.destination == .files && model.draggedEntries.contains { !$0.anchor }
        let shown = !model.draggedEntries.isEmpty && header.gone && (!steps.isEmpty || trash)
        ZStack {
            if shown {
                FloatingBar(spacing: Design.Space.xs) {
                    ForEach(steps) { step in DropChip(title: step.title, symbol: step.symbol ?? "folder", target: step.target) }
                    if trash { DropChip(title: "Recently Deleted", symbol: "trash", target: .trash) }
                }
                .padding(.top, Design.Space.s).padding(.horizontal, Design.Space.l)
                .arrives(y: -24, scale: 0.94, anchor: .top)
            }
        }
        .motion(value: shown)
    }
}
private struct DropChip: View {
    let title: String
    let symbol: String
    let target: DropTarget?
    @State private var targeted = false
    var body: some View {
        Label(title, systemImage: symbol).font(.subheadline.weight(.medium)).lineLimit(1)
            .foregroundStyle(targeted ? Design.onAccent : Color.primary)
            .padding(.horizontal, Design.Space.m).frame(minHeight: Design.Size.touch)
            .background(targeted ? Design.accent : .clear, in: Capsule())
            .contentShape(Capsule())
            .takesRows(target, targeted: $targeted)
            .motion(Design.Motion.quick, value: targeted)
    }
}
