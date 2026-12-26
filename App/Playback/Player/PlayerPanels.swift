import SwiftUI
import FileManagerCore

/// Codec, resolution, HDR, frame rate, bit rate, audio format.
struct MediaInfoPanel: View {
    @ObservedObject var playback: PlaybackController
    var body: some View {
        PanelSheet("Information", size: .popover, close: .none) {
            CardList(tint: Design.color(playback.file.entry.kind)) {
                Section {
                    ForEach(playback.info, id: \.self) { row in
                        HStack(spacing: Design.Space.m) {
                            SymbolTile(symbol: Self.symbol(row.label), tint: Design.color(playback.file.entry.kind))
                            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                                Text(row.label).font(.footnote).foregroundStyle(.secondary)
                                Text(row.value).textSelection(.enabled)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .overlay { if playback.info.isEmpty { LoadingState() } }
        }
        .frame(idealHeight: 460)
    }
    private static func symbol(_ label: String) -> String {
        switch label {
        case "Name": "textformat"
        case "Decoder": "cpu"
        case "Size": "internaldrive"
        case "Duration": "clock"
        case "Audio": "waveform"
        case let label where label.localizedCaseInsensitiveContains("bit rate"): "speedometer"
        case let label where label.hasPrefix("Video"): "film"
        default: "info"
        }
    }
}

struct SubtitleStylePanel: View {
    @ObservedObject var playback: PlaybackController
    @AppStorage("subtitleSize") private var size = 1.0
    @AppStorage("subtitleBackground") private var background = true
    @AppStorage("subtitleYellow") private var yellow = false
    @AppStorage("subtitleLift") private var lift = 0.06
    var body: some View {
        PanelSheet("Subtitle Style", size: .popover, close: .none) {
            CardForm(tint: Design.Topic.videos.color) {
                Section { SubtitleSample(size: size, background: background, yellow: yellow, lift: lift).listRowInsets(EdgeInsets()) }
                Section {
                    ValueSlider("Size", value: $size, in: 0.6...2.2, step: 0.1, usual: 1, typed: 0.6...2.2, unit: 100, low: "textformat.size.smaller", high: "textformat.size.larger", format: Format.percent)
                    ValueSlider("Height", value: $lift, in: 0...0.4, usual: 0.06, typed: 0...0.4, unit: 100, low: "arrow.down.to.line", high: "arrow.up.to.line", format: Format.percent)
                    ValueSlider("Timing", value: Binding(get: { playback.subtitleDelay }, set: { playback.setSubtitleDelay(($0 * 10).rounded() / 10) }), in: -10...10, step: 0.1, usual: 0, typed: -10...10,
                                format: { $0.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))) + " s" })
                }
                Section {
                    SettingToggle("Background Box", symbol: "rectangle.fill", isOn: $background)
                    SettingToggle("Yellow Text", symbol: "textformat", isOn: $yellow)
                }
            }
        }
    }
}

/// The queue around the playing item; tap to play, drag to reorder what comes next.
struct UpNextPanel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let stage: MediaStage
    @ObservedObject var item: MediaItem
    /// The part of the queue shown, and where it begins: a folder can hold 200,000 files.
    @State private var rows: [ExplorerEntry] = []
    @State private var first = 0
    @State private var total = 0
    @State private var editing = false
    private static let reach = 300
    /// Only a queue opened from a folder can be reordered (albums are arranged in Albums).
    private var reorderable: Bool { item.playlistID == nil && total > 1 }

    var body: some View {
        PanelSheet("Up Next", size: .popover, close: .none) {
            ScrollViewReader { proxy in
                list.onAppear { load(); proxy.scrollTo(item.file.entry.id, anchor: .center) }
            }
            .toolbar {
                if reorderable {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(editing ? "Done" : "Reorder") { Design.Motion.run { editing.toggle() } }
                    }
                }
            }
        }
    }

    // In small typed pieces: as one expression the compiler gave up on it.
    private var list: some View {
        List {
            if first > 0 { more(first, "before") }
            ForEach(rows) { entry in button(entry) }.onMove(perform: mover)
            if first + rows.count < total { more(total - first - rows.count, "after") }
        }
        .listStyle(.plain)
        .pageSurface(Design.color(item.kind))
        .environment(\.editMode, mode)
    }
    private var mode: Binding<EditMode> { Binding<EditMode>.constant(editing ? EditMode.active : EditMode.inactive) }
    private var mover: ((IndexSet, Int) -> Void)? {
        guard reorderable else { return nil }
        return { from, to in move(from: from, to: to) }
    }
    private func button(_ entry: ExplorerEntry) -> some View {
        let fill = entry.id == item.file.entry.id ? Design.accent.opacity(0.16) : Color.clear
        return Button { stage.jump(item, to: entry); dismiss() } label: { row(entry) }
            .listRowBackground(fill)
            .id(entry.id)
    }

    private func row(_ entry: ExplorerEntry) -> some View {
        let current = entry.id == item.file.entry.id
        return HStack(spacing: Design.Space.m) {
            TileImage(entry: entry, style: TileStyle(obscured: model.obscured, session: model.presentationID, pictureSide: 44, allowLiveThumbnails: false), model: model, symbolSize: 16)
                .frame(width: 60, height: 40).clipShape(.rounded(Design.Radius.small))
            Text(entry.displayedName).lineLimit(2).font(current ? .body.weight(.semibold) : .body).foregroundStyle(Color.primary)
            Spacer(minLength: 0)
            if current { Image(systemName: "speaker.wave.2.fill").foregroundStyle(Design.accent).symbolEffect(.variableColor.iterative, isActive: item.running).accessibilityLabel("Playing now") }
        }
        .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
    }
    private func more(_ count: Int, _ place: String) -> some View {
        Text("\(count.formatted()) more \(place)").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).listRowSeparator(.hidden)
    }

    private func load() {
        let queue = stage.queueContext(for: item).0, place = stage.queuePosition(for: item) ?? 0
        total = queue.count; first = max(0, place - Self.reach / 3)
        rows = Array(queue[first..<min(queue.count, first + Self.reach)])
    }
    private func move(from: IndexSet, to: Int) {
        var queue = stage.queueContext(for: item).0
        let end = first + rows.count
        // Another window may have trashed or replaced an entry while this panel was open. Never
        // write an old snapshot over the new queue, even when the counts happen to match.
        guard end <= queue.count, queue[first..<end].elementsEqual(rows, by: { $0.id == $1.id }) else {
            load(); return
        }
        var current = Array(queue[first..<end])
        current.move(fromOffsets: from, toOffset: to)
        queue.replaceSubrange(first..<end, with: current)
        rows = current; item.queue = queue
    }
}

/// The seconds before an item ends: what comes next, with a way to start it now or to stay.
struct UpNextCard: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var playback: PlaybackController
    @ObservedObject var clock: PlaybackClock
    let entry: ExplorerEntry
    let play: () -> Void
    let dismiss: () -> Void
    var body: some View {
        let left = Int(exactly: PlaybackSpeed.remaining(duration: playback.duration, position: clock.seconds, rate: Double(playback.effectiveRate)).rounded(.up))
        HStack(spacing: Design.Space.m) {
            Button(action: play) {
                HStack(spacing: Design.Space.m) {
                    TileImage(entry: entry, style: TileStyle(obscured: model.obscured, session: model.presentationID, pictureSide: 64, allowLiveThumbnails: false), model: model, symbolSize: 20)
                        .frame(width: 96, height: 58).clipShape(.rounded(Design.Radius.control))
                    VStack(alignment: .leading, spacing: Design.Space.xxs) {
                        RollingText(left.map { "Next in \($0) s" } ?? "Up Next", value: Double(left ?? 0)).font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.75))
                        Text(entry.displayedName).font(.headline).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: 220, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressCard).accessibilityLabel("Play next now: " + entry.displayedName)
            IconButton("Hide", symbol: "xmark", tint: .white, action: dismiss)
        }
        .padding(Design.Space.s)
        .floatingGlass(.regular, in: .rounded(Design.Radius.panel))
        .accessibilityElement(children: .contain).accessibilityIdentifier("player.upNext")
    }
}

/// "Resumed at 12:34 — Start Over", for a few seconds after a remembered position.
struct ResumeBanner: View {
    @ObservedObject var playback: PlaybackController
    let from: Double
    var body: some View {
        HStack(spacing: Design.Space.m) {
            Label("Resumed at " + PlayerTime.text(from), systemImage: "clock.arrow.circlepath").font(.subheadline.weight(.medium)).foregroundStyle(.white)
            Button("Start Over") { playback.resumedFrom = nil; playback.go(to: 0) }.rowAction()
        }
        .padding(.leading, Design.Space.l).padding(.trailing, Design.Space.xs)
        .floatingGlass(.regular)
        .task { try? await Task.sleep(for: .seconds(6)); if !Task.isCancelled { playback.resumedFrom = nil } }
        .accessibilityElement(children: .contain).accessibilityIdentifier("player.resumed")
    }
}
