import SwiftUI
import FileManagerCore

/// How folders look and what deleting asks.
struct FileSettings: View {
    @EnvironmentObject private var model: AppModel
    /// While the slider moves: only the sample follows. The folders take the size it is left at.
    @State private var sizing: Double?
    var body: some View {
        @Bindable var model = model
        SettingsForm("Files & Folders") {
            Section {
                TilePreview(size: sizing ?? model.tileSize, names: !model.hideNames, extensions: model.showExtensions, large: model.largeVideoTiles)
                    .listRowInsets(EdgeInsets())
                ValueSlider("Thumbnail Size", value: Binding(get: { sizing ?? model.tileSize }, set: { if sizing != nil { sizing = $0 } else { model.tileSize = TileSize.settled($0) } }),
                            in: TileSize.range, usual: TileSize.usual, typed: TileSize.range, low: "square.grid.3x3", high: "square.grid.2x2",
                            id: "settings.tileSize", format: { "\(Int($0.rounded())) pt" }) { began in
                    if began { sizing = model.tileSize } else if let size = sizing { sizing = nil; model.tileSize = TileSize.settled(size) }
                }
                    .setting("files.size")
                SettingToggle("Names on Photos and Videos", symbol: "character.textbox", isOn: Binding(get: { !model.hideNames }, set: { model.hideNames = !$0 })).setting("files.names")
                SettingToggle("Show File Extensions", symbol: "doc.badge.ellipsis", isOn: $model.showExtensions).setting("files.extensions")
                SettingToggle("Large Video Tiles", symbol: "rectangle.expand.vertical", isOn: $model.largeVideoTiles).setting("files.largeVideos")
            } footer: { Text("Two fingers on the icons also change the size.") }
            Section {
                ToneGrid(selection: model.folderTone ?? .standard, all: nil) { model.setFolderTone($0) }
                    .padding(.vertical, Design.Space.s).setting("files.folderColor")
            } header: { Text("Folder Color") } footer: { Text("For every folder without a color of its own. Touch and hold a folder and choose Folder Color to give it one.") }
            Section {
                SettingToggle("Show Hidden Files", symbol: "eye.slash", isOn: $model.showHiddenFiles).setting("files.hidden")
            } footer: { Text("Files and folders whose names start with a dot. Other apps and computers use them for their own data.") }
            Section {
                SettingToggle("Group by Kind", symbol: "square.grid.3x1.below.line.grid.1x2", isOn: $model.groupByKind).setting("files.group")
                NavigationLink { KindOrderEditor() } label: {
                    RowLabel("Kind Order", detail: model.kindOrder.kinds.prefix(4).map(\.groupTitle).joined(separator: ", ") + "…", symbol: "arrow.up.arrow.down")
                }
                .disabled(!model.groupByKind).setting("files.kindOrder")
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
        // Drawn once at the largest size and shown smaller: nothing is laid out again while the slider moves.
        let side = CGFloat(TileSize.range.upperBound) * 0.62
        let naturalWidth = side * (large ? 3.6 : 3) + 3 * 16 + 2 * Design.Space.m
        GeometryReader { space in
            // Scale the complete group to the available split-window width before applying the user's size.
            // A broken preview used to crop its first/last tiles, hiding the “Large Video Tiles” comparison.
            let fit = min(1, max(0, space.size.width - 2 * Design.Space.s) / naturalWidth)
            HStack(alignment: .top, spacing: Design.Space.m) {
                tile("Holiday", "", kind: .folder, width: side, named: true)
                tile("Sunset", ".jpg", kind: .image, width: side, named: names)
                tile("Waves", ".mp4", kind: .video, width: large ? side * 1.6 : side, named: names)
            }
            .fixedSize()
            .scaleEffect(fit * CGFloat(size / TileSize.range.upperBound))
            .frame(width: space.size.width, height: space.size.height)
        }
        .frame(height: 230)
        .clipped()
        .motion(value: names).motion(value: extensions).motion(value: large)
        .accessibilityHidden(true)
    }
    private func tile(_ name: String, _ ext: String, kind: FileKind, width: CGFloat, named: Bool) -> some View {
        let height = width * (kind == .video && large ? 0.56 : 0.8)
        return VStack(alignment: .leading, spacing: 6) {
            Group {
                if kind == .folder {
                    FolderPicture(look: FolderLook(tint: tone), peek: FolderPeek(kinds: [.init(kind: .image, count: 24), .init(kind: .video, count: 3)]), filled: true, style: TileStyle(), model: model)
                } else { SampleScene(evening: kind == .video).clipShape(.rounded(Design.Radius.control)) }
            }
            .frame(width: width, height: height)
            .overlay(alignment: .topLeading) {
                if kind == .video { Label("0:42", systemImage: "play.fill").font(.caption2.weight(.bold)).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 3).background(.black.opacity(0.4), in: Capsule()).padding(5) }
            }
            if named { Text(name + (extensions ? ext : "")).font(.title3.weight(.semibold)).lineLimit(1).frame(maxWidth: width, alignment: .leading).transition(.opacity) }
        }
        .padding(8)
    }
    private var tone: Color { Design.color(model.folderTone ?? .standard) }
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
