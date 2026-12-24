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
                ValueSlider("Thumbnail Size", value: $model.tileSize, in: 100...320, step: 20, usual: 180, typed: 100...320, low: "square.grid.3x3", high: "square.grid.2x2",
                            id: "settings.tileSize", format: { "\(Int($0)) pt" })
                    .setting("files.size")
                SettingToggle("Names on Photos and Videos", symbol: "character.textbox", isOn: Binding(get: { !model.hideNames }, set: { model.hideNames = !$0 })).setting("files.names")
                SettingToggle("Show File Extensions", symbol: "doc.badge.ellipsis", isOn: $model.showExtensions).setting("files.extensions")
                SettingToggle("Large Video Tiles", symbol: "rectangle.expand.vertical", isOn: $model.largeVideoTiles).setting("files.largeVideos")
            } footer: { Text("Two fingers on a folder also change the size.") }
            Section {
                SettingToggle("Show Hidden Files", symbol: "eye.slash", isOn: $model.showHiddenFiles).setting("files.hidden")
            } footer: { Text("Files and folders whose names start with a dot. Other apps and computers use them for their own data.") }
            Section {
                SettingToggle("Group by Kind", symbol: "square.grid.3x1.below.line.grid.1x2", isOn: $model.groupByKind).setting("files.group")
                NavigationLink { KindOrderEditor() } label: {
                    RowLabel("Kind Order", detail: model.kindOrder.kinds.prefix(4).map(\.groupTitle).joined(separator: ", ") + "…", symbol: "arrow.up.arrow.down")
                }
                .disabled(!model.groupByKind)
            } footer: { Text("Folders, videos, photos and other files each get a section, in your order.") }
            Section {
                SettingToggle("Ask Before Deleting", symbol: "trash.slash", isOn: $model.confirmDeletion).setting("files.confirm")
            } footer: { Text("Deleted items stay in Recently Deleted for 30 days either way.") }
        }
    }
}

/// Three sample tiles that follow the settings under them.
private struct TilePreview: View {
    @EnvironmentObject private var model: AppModel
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
        let height = width * (width > CGFloat(size) * 0.7 ? 0.56 : 0.8)
        return VStack(alignment: .leading, spacing: 6) {
            Group {
                if kind == .folder {
                    FolderPicture(look: Self.look, peek: FolderPeek(kinds: [.init(kind: .image, count: 24), .init(kind: .video, count: 3)]), filled: true, style: TileStyle(), model: model)
                } else { SampleScene(evening: kind == .video).clipShape(.rounded(Design.Radius.control)) }
            }
            .frame(width: width, height: height)
            .overlay(alignment: .topLeading) {
                if kind == .video { Label("0:42", systemImage: "play.fill").font(.caption2.weight(.bold)).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.4), in: Capsule()).padding(5) }
            }
            if named { Text(name + (extensions ? ext : "")).font(.caption.weight(.semibold)).lineLimit(1).frame(maxWidth: width, alignment: .leading).transition(.opacity) }
        }
        .padding(8).cardSurface(radius: Design.Radius.tile, tint: kind == .folder ? Design.color(.image) : nil)
    }
    private static var look: FolderLook { FolderLook(ExplorerEntry(id: "sample", name: "Holiday", kind: .folder, size: 0, modified: .distantPast, childCount: 27), peek: nil, own: Design.color(.image)) }
}

/// A small made-up landscape, for samples.
struct SampleScene: View {
    var evening = false
    private var sky: [Color] {
        evening ? [Color(red: 0.24, green: 0.16, blue: 0.42), Color(red: 0.95, green: 0.55, blue: 0.45)] : [Color(red: 0.32, green: 0.62, blue: 0.86), Color(red: 0.98, green: 0.88, blue: 0.72)]
    }
    private var hills: (Color, Color) {
        evening ? (Color(red: 0.32, green: 0.2, blue: 0.45), Color(red: 0.16, green: 0.1, blue: 0.27)) : (Color(red: 0.24, green: 0.52, blue: 0.55), Color(red: 0.13, green: 0.36, blue: 0.4))
    }
    var body: some View {
        GeometryReader { space in
            let size = space.size
            ZStack {
                LinearGradient(colors: sky, startPoint: .top, endPoint: .bottom)
                Circle().fill(.white.opacity(0.92)).frame(width: size.height * 0.24).position(x: size.width * 0.68, y: size.height * (evening ? 0.5 : 0.3))
                WaveShape(level: 0.46, phase: 0.8, amplitude: size.height * 0.055, waves: 0.8).fill(hills.0)
                WaveShape(level: 0.28, phase: 3.2, amplitude: size.height * 0.05, waves: 1.2).fill(hills.1)
            }
        }
        .accessibilityHidden(true)
    }
}
