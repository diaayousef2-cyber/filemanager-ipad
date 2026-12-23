import SwiftUI
import FileManagerCore

/// How folders look and what deleting asks.
struct FileSettings: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        @Bindable var model = model
        SettingsForm("Files & Folders") {
            Section {
                TilePreview(size: model.tileSize, names: !model.hideNames, extensions: model.showExtensions, large: model.largeVideoTiles)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                ValueSlider("Thumbnail Size", value: $model.tileSize, in: 100...320, step: 20, usual: 180, low: "square.grid.3x3", high: "square.grid.2x2",
                            id: "settings.tileSize", format: { "\(Int($0)) pt" })
                    .setting("files.size")
                Toggle("Names on Photos and Videos", isOn: Binding(get: { !model.hideNames }, set: { model.hideNames = !$0 })).setting("files.names")
                Toggle("Show File Extensions", isOn: $model.showExtensions).setting("files.extensions")
                Toggle("Large Video Tiles", isOn: $model.largeVideoTiles).setting("files.largeVideos")
            } footer: { Text("Two fingers on a folder also change the size.") }
            Section {
                Toggle("Group by Kind", isOn: $model.groupByKind).setting("files.group")
                NavigationLink { KindOrderEditor() } label: {
                    RowLabel("Kind Order", detail: model.kindOrder.kinds.prefix(4).map(\.groupTitle).joined(separator: ", ") + "…")
                }
                .disabled(!model.groupByKind)
            } footer: { Text("Folders, videos, photos and other files each get a section, in your order.") }
            Section {
                Toggle("Ask Before Deleting", isOn: $model.confirmDeletion).setting("files.confirm")
            } footer: { Text("Deleted items stay in Recently Deleted for 30 days either way.") }
        }
    }
}

/// Three sample tiles that follow the settings under them.
private struct TilePreview: View {
    let size: Double
    let names: Bool
    let extensions: Bool
    let large: Bool
    var body: some View {
        let side = CGFloat(size) * 0.62
        HStack(alignment: .top, spacing: Design.Space.m) {
            tile("Holiday", "", kind: .folder, width: side, named: true)
            tile("Sunset", ".jpg", kind: .image, width: side, named: names)
            tile("Waves", ".mp4", kind: .video, width: large ? side * 1.6 : side, named: names)
        }
        .frame(maxWidth: .infinity, minHeight: 190)
        .clipped()
        .motion(value: size).motion(value: names).motion(value: extensions).motion(value: large)
        .accessibilityHidden(true)
    }
    private func tile(_ name: String, _ ext: String, kind: FileKind, width: CGFloat, named: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(Design.color(kind).opacity(0.18).gradient)
                .overlay { Image(systemName: kind.symbol).font(.title).symbolRenderingMode(.hierarchical).foregroundStyle(Design.color(kind)) }
                .frame(width: width, height: width * (width > CGFloat(size) * 0.7 ? 0.5 : 0.78))
                .clipShape(.rounded())
            if named { Text(name + (extensions ? ext : "")).font(.caption.weight(.medium)).lineLimit(1).frame(maxWidth: width, alignment: .leading).transition(.opacity) }
        }
    }
}
