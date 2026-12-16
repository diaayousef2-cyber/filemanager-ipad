import SwiftUI
import FileManagerCore

/// Every tab of the session as a card with a picture of its page: search, filter by group, drag a card
/// to reorder, swipe it sideways (or tap ✕) to close, and recently closed tabs at the end.
struct TabOverview: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject private var snapshots: BrowserSnapshotCache
    var close: () -> Void
    @State private var query = ""
    @State private var filter: UUID?
    @State private var editingGroup: BrowserTabGroup?
    @State private var newGroup = false
    @State private var groupName = ""
    @State private var groupTint = BrowserTabGroup.Tint.indigo
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: BrowserModel, close: @escaping () -> Void) {
        self.model = model
        self.snapshots = model.snapshots
        self.close = close
    }

    private var shown: [BrowserTab] {
        model.tabs.filter { tab in
            (filter == nil || tab.group == filter) &&
            (query.isEmpty || tab.title.localizedCaseInsensitiveContains(query) || tab.address.localizedCaseInsensitiveContains(query))
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    groupBar
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: sizeClass == .compact ? 150 : 210, maximum: 340), spacing: 16)], spacing: 18) {
                        ForEach(shown) { tab in
                            TabCard(model: model, snapshots: snapshots, tab: tab, open: { open(tab.id) })
                        }
                        if query.isEmpty, filter == nil || model.group(filter) != nil {
                            Button { model.newTab(); if let filter { model.setGroup(filter, for: model.selectedTab) }; close() } label: {
                                VStack(spacing: 10) {
                                    Image(systemName: "plus").font(.system(size: 30, weight: .medium))
                                    Text("New Tab").font(.subheadline.weight(.semibold))
                                }
                                .foregroundStyle(Design.accent)
                                .frame(maxWidth: .infinity).aspectRatio(4 / 3.6, contentMode: .fit)
                                .background(Design.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: Design.Radius.tile))
                                .overlay { RoundedRectangle(cornerRadius: Design.Radius.tile).strokeBorder(Design.accent.opacity(0.3), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])) }
                                .contentShape(RoundedRectangle(cornerRadius: Design.Radius.tile))
                            }
                            .buttonStyle(.plain)
                            .disabled(model.tabs.count >= BrowserModel.tabLimit)
                            .accessibilityIdentifier("overview.newTab")
                        }
                    }
                    if shown.isEmpty, !query.isEmpty { ContentUnavailableView.search(text: query) }
                    if query.isEmpty, filter == nil, !model.recentlyClosedTabs.isEmpty { recentlyClosed }
                }
                .padding(20)
                .animation(reduceMotion ? nil : Design.spring, value: model.tabs.map(\.id))
            }
            .background(Design.canvas)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search tabs")
            .navigationTitle(model.sessions[model.sessionIndex].name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button("New Group…", systemImage: "folder.badge.plus") { groupName = ""; groupTint = BrowserTabGroup.Tint.allCases[model.groups.count % 10]; newGroup = true }
                            .disabled(model.groups.count >= BrowserTabGroup.maximum)
                        if model.tabs.count > 1 {
                            Button("Close Other Tabs", systemImage: "rectangle.on.rectangle.slash", role: .destructive) { model.closeTabs(named: model.selectedTab, scope: .others) }
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .accessibilityLabel("Tab overview actions")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: close).keyboardShortcut(.cancelAction).accessibilityIdentifier("overview.done")
                }
            }
            .alert(editingGroup == nil ? "New Tab Group" : "Rename Group", isPresented: Binding(get: { newGroup || editingGroup != nil }, set: { if !$0 { newGroup = false; editingGroup = nil } })) {
                TextField("Name", text: $groupName)
                Button(editingGroup == nil ? "Create" : "Save") {
                    if let editingGroup { model.updateGroup(editingGroup.id, name: groupName) }
                    else if let id = model.newGroup(groupName.isEmpty ? "Group \(model.groups.count + 1)" : groupName, tint: groupTint) { filter = id }
                    newGroup = false; editingGroup = nil
                }
                Button("Cancel", role: .cancel) { newGroup = false; editingGroup = nil }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.overview")
    }

    private func open(_ id: UUID) {
        model.selectTab(id)
        close()
    }

    // MARK: Groups

    private var groupBar: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("All Tabs", tint: Design.accent, count: model.tabs.count, selected: filter == nil) { filter = nil }
                ForEach(model.groups) { group in
                    chip(group.name, tint: group.tint.color, count: model.tabs.count { $0.group == group.id }, selected: filter == group.id) { filter = group.id }
                        .contextMenu {
                            Button("Rename", systemImage: "pencil") { groupName = group.name; editingGroup = group }
                            Menu("Color", systemImage: "paintpalette") {
                                ForEach(BrowserTabGroup.Tint.allCases) { tint in
                                    Button { model.updateGroup(group.id, tint: tint) } label: { Label(tint.title, systemImage: group.tint == tint ? "checkmark.circle.fill" : "circle.fill") }
                                }
                            }
                            Button("Ungroup Tabs", systemImage: "folder.badge.minus") { model.deleteGroup(group.id, closingTabs: false); if filter == group.id { filter = nil } }
                            Button("Close Group’s Tabs", systemImage: "xmark", role: .destructive) { model.deleteGroup(group.id, closingTabs: true); if filter == group.id { filter = nil } }
                        }
                        .dropDestination(for: BrowserTabDrag.self) { items, _ in
                            guard let item = items.first, model.ownsDrag(item), !item.fromAddress else { return false }
                            model.setGroup(group.id, for: item.tab)
                            return true
                        }
                }
                if model.groups.count < BrowserTabGroup.maximum {
                    Button { groupName = ""; groupTint = BrowserTabGroup.Tint.allCases[model.groups.count % 10]; newGroup = true } label: {
                        Label("New Group", systemImage: "plus").font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(minWidth: 112, minHeight: 44)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("overview.newGroup")
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func chip(_ title: String, tint: Color, count: Int, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Circle().fill(tint).frame(width: 9, height: 9)
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(count.formatted()).font(.caption.weight(.semibold)).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 14).frame(minWidth: 112, minHeight: 44)
            .background(selected ? tint.opacity(0.18) : Color(uiColor: .tertiarySystemFill), in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(selected ? 0.6 : 0), lineWidth: 1.5) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Recently closed

    private var recentlyClosed: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recently Closed").font(.headline)
            ForEach(model.recentlyClosedTabs.prefix(8)) { tab in
                Button { model.reopen(tab); close() } label: {
                    HStack(spacing: 10) {
                        SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 20)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tab.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(URL(string: tab.address)?.host ?? tab.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.uturn.backward").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 48)
                    .background(Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.control))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
    }
}

/// One tab: its picture, icon, title, actions menu and close button. Drag to reorder; swipe sideways to close.
/// (Actions are a menu button, not a long-press menu, so the long-press stays free for dragging.)
private struct TabCard: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var snapshots: BrowserSnapshotCache
    let tab: BrowserTab
    var open: () -> Void
    @State private var swipe: CGFloat = 0
    @State private var target = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let selected = tab.id == model.selectedTab
        let tint = model.group(tab.group)?.tint.color
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 18)
                Text(tab.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Menu { BrowserTabActions(model: model, tab: tab) } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 36, height: 40).contentShape(Rectangle())
                }
                .accessibilityLabel("Actions for \(tab.title)").accessibilityIdentifier("overview.actions")
                Button { model.closeTab(tab.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 40, height: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(tab.title)").accessibilityIdentifier("overview.close")
            }
            .padding(.leading, 12).frame(height: 40)
            Button(action: open) {
                ZStack {
                    Rectangle().fill(Color(uiColor: .systemBackground))
                    if let image = snapshots.images[tab.id] {
                        Image(uiImage: image).resizable().scaledToFill()
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top).clipped()
                    } else {
                        VStack(spacing: 8) {
                            SiteIcon(icons: model.icons, address: tab.address, title: tab.title, size: 44)
                            Text(URL(string: tab.address)?.host ?? "New Tab").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: Design.Radius.tile - 2, bottomTrailingRadius: Design.Radius.tile - 2))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tab.title)
            .accessibilityHint("Opens the tab")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("overview.card")
        }
        .padding(2)
        .background(tint?.opacity(0.18) ?? Design.panel, in: RoundedRectangle(cornerRadius: Design.Radius.tile))
        .overlay {
            RoundedRectangle(cornerRadius: Design.Radius.tile)
                .strokeBorder(target ? Design.accent : selected ? Design.accent.opacity(0.9) : Color.primary.opacity(0.08), lineWidth: selected || target ? 3 : 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
        .offset(x: swipe)
        .opacity(1 - min(0.7, abs(swipe) / 300))
        .simultaneousGesture(DragGesture(minimumDistance: 24).onChanged { value in
            guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else { return }
            swipe = value.translation.width
        }.onEnded { value in
            if abs(swipe) > 120 || abs(value.predictedEndTranslation.width) > 280 {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { swipe = swipe < 0 ? -600 : 600 }
                Task { try? await Task.sleep(for: .milliseconds(170)); model.closeTab(tab.id) }
            } else {
                withAnimation(reduceMotion ? nil : Design.spring) { swipe = 0 }
            }
        })
        .draggable(BrowserTabDrag(owner: model.tabDragToken, session: model.selectedSession, tab: tab.id)) {
            Label(tab.title, systemImage: "globe").padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
        .dropDestination(for: BrowserTabDrag.self) { payload, point in
            guard payload.count == 1, let item = payload.first, model.ownsDrag(item), !item.fromAddress else { return false }
            return model.moveTab(item.tab, beside: tab.id, after: point.x > 100)
        } isTargeted: { target = $0 }
        .accessibilityAction(named: "Close") { model.closeTab(tab.id) }
    }
}
