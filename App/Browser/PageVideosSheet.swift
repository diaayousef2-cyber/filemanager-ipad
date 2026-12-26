import SwiftUI
import FileManagerCore

/// The videos a page links to, to save several at once. Each one's own page is read by the app when its turn comes.
struct PageVideosSheet: View {
    let videos: [PageVideoLink]
    let title: String
    let page: URL?
    let owner: BrowserDocumentStamp
    let model: BrowserModel
    let center: DownloadCenter
    var showDownloads: () -> Void
    @State private var chosen: Set<URL> = []
    @State private var query = ""
    @Environment(\.dismiss) private var dismiss

    private var shown: [PageVideoLink] {
        let words = query.trimmingCharacters(in: .whitespaces)
        return words.isEmpty ? videos : videos.filter { $0.title.localizedStandardContains(words) }
    }

    var body: some View {
        let shown = shown, all = !shown.isEmpty && shown.allSatisfy { chosen.contains($0.url) }
        PanelSheet("Videos on This Page", size: .large, close: .cancel,
                   confirm: PanelAction(chosen.isEmpty ? "Download" : "Download \(chosen.count)", enabled: !chosen.isEmpty, id: "pageVideos.download", action: start)) {
            CardList(tint: Design.Topic.calm.color) {
                Section {
                    ForEach(shown) { video in
                        let selected = chosen.contains(video.url)
                        Button {
                            Haptics.select()
                            Design.Motion.run(Design.Motion.quick) { if selected { chosen.remove(video.url) } else { chosen.insert(video.url) } }
                        } label: { row(video, selected: selected) }
                            .buttonStyle(.pressCard).accessibilityAddTraits(selected ? .isSelected : []).accessibilityIdentifier("pageVideos.row")
                    }
                } header: {
                    HStack {
                        Text("\(title) · \(shown.count)").lineLimit(1)
                        Spacer()
                        Button(all ? "Select None" : "Select All") {
                            Design.Motion.run(Design.Motion.quick) { if all { chosen.subtract(shown.map(\.url)) } else { chosen.formUnion(shown.map(\.url)) } }
                        }.rowAction().textCase(nil).accessibilityIdentifier("pageVideos.all")
                    }
                } footer: {
                    Text("Every video is looked for on its own page when its turn comes, and saved in this quality: \(center.settings.quality.rawValue.lowercased()).")
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "Title").searchBeforeDone()
            .overlay { if shown.isEmpty { NoResults(query: query) } }
        }
    }

    private func row(_ video: PageVideoLink, selected: Bool) -> some View {
        HStack(spacing: Design.Space.m) {
            SelectionMark(selected: selected)
            PagePicture(url: video.picture, page: page, owner: owner, model: model).frame(width: 96, height: 54).clipShape(.rounded(Design.Radius.small)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                if let duration = video.duration { FactChip(Format.interval(duration), symbol: "clock", tint: Design.Topic.calm.color) }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 58).contentShape(Rectangle())
        .listRowBackground(ZStack { Design.panel; Design.accent.opacity(selected ? 0.12 : 0) })
    }

    private func start() {
        // In the order of the page.
        guard model.holds(owner, selected: true), model.downloadPages(videos.filter { chosen.contains($0.url) }) > 0 else { return }
        Haptics.success(); dismiss(); showDownloads()
    }
}

/// A picture of a page, fetched the way the page would and kept in memory only.
struct PagePicture: View {
    let url: URL?
    let page: URL?
    let owner: BrowserDocumentStamp?
    let model: BrowserModel
    private struct Source: Equatable { let url: URL?, owner: BrowserDocumentStamp? }
    @State private var rendered: (Source, UIImage)?
    var body: some View {
        let source = Source(url: url, owner: owner)
        Design.Topic.calm.color.opacity(0.14).overlay {
            if let rendered, rendered.0 == source { Image(uiImage: rendered.1).resizable().scaledToFill().transition(.opacity) }
            else { Image(systemName: "play.fill").foregroundStyle(Design.Topic.calm.color.opacity(0.7)) }
        }
        .task(id: source) {
            rendered = nil
            guard let owner, let url, let page, model.holds(owner, selected: true),
                  let data = try? await model.imageData(url, tab: owner.tab, page: page, preview: true),
                  !Task.isCancelled, model.holds(owner, selected: true) else { return }
            let made = await ThumbnailWorker.shared.image(data: data, dimension: 320)
            guard let made, !Task.isCancelled, model.holds(owner, selected: true) else { return }
            Design.Motion.run(Design.Motion.fade) { rendered = (source, made) }
        }
    }
}
