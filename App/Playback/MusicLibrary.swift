import SwiftUI
import AVFoundation
import FileManagerCore

/// Tags of one audio file.
struct TrackTags: Sendable, Hashable {
    var title: String
    var artist: String
    var album: String
    var track: Int
    var disc: Int
}

/// Albums and artists built from the tags of the open library's audio files. Tags and cover
/// art are read in the background (four files at a time) and kept in memory only; the cache
/// is per library and forgotten when the private library locks.
@MainActor final class MusicLibrary: ObservableObject {
    struct Album: Identifiable, Hashable {
        var id: String { artist + "\u{1F}" + title }
        let title: String
        let artist: String
        var tracks: [ExplorerEntry]
    }
    @Published private(set) var albums: [Album] = []
    @Published private(set) var artists: [(name: String, albums: Int, tracks: Int)] = []
    @Published private(set) var loading = false
    @Published private(set) var progress = 0.0
    private(set) var tags: [String: TrackTags] = [:]
    private(set) var covers: [String: UIImage] = [:]
    private static var cache: [String: TrackTags] = [:]
    private static var coverCache: [String: UIImage] = [:]
    private static var cachePrivate = false

    /// Drops everything read from private files.
    static func forgetPrivate() { if cachePrivate { cache = [:]; coverCache = [:]; cachePrivate = false } }

    func load(_ model: AppModel) async {
        guard !loading else { return }
        loading = true; defer { loading = false }
        guard let files = try? await model.mediaLibrary().map(\.entry).filter({ $0.kind == .audio }) else { return }
        let privateLibrary = model.inVault
        if privateLibrary != Self.cachePrivate { Self.cache = [:]; Self.coverCache = [:]; Self.cachePrivate = privateLibrary }
        let pending = files.filter { Self.cache[key($0)] == nil }
        var done = 0
        await withTaskGroup(of: (String, TrackTags, UIImage?)?.self) { group in
            var iterator = pending.makeIterator()
            func next() {
                guard let entry = iterator.next() else { return }
                let key = key(entry)
                group.addTask { await Self.read(entry, model: model).map { (key, $0.0, $0.1) } }
            }
            for _ in 0..<4 { next() }
            while let result = await group.next() {
                if let (key, tags, cover) = result { Self.cache[key] = tags; if let cover { Self.coverCache[key] = cover } }
                done += 1; progress = pending.isEmpty ? 1 : Double(done) / Double(pending.count)
                if Task.isCancelled || model.inVault != privateLibrary { group.cancelAll(); return }
                next()
            }
        }
        guard model.inVault == privateLibrary else { return }
        tags = Dictionary(files.map { ($0.id, Self.cache[key($0)] ?? Self.fallback($0)) }, uniquingKeysWith: { first, _ in first })
        covers = Dictionary(files.compactMap { entry in Self.coverCache[key(entry)].map { (entry.id, $0) } }, uniquingKeysWith: { first, _ in first })
        var grouped: [String: Album] = [:]
        for file in files {
            let tag = tags[file.id] ?? Self.fallback(file)
            let album = Album(title: tag.album, artist: tag.artist, tracks: [])
            grouped[album.id, default: album].tracks.append(file)
        }
        albums = grouped.values.map { album in
            var album = album
            album.tracks.sort { lhs, rhs in
                let a = tags[lhs.id], b = tags[rhs.id]
                if a?.disc != b?.disc { return (a?.disc ?? 0) < (b?.disc ?? 0) }
                if a?.track != b?.track { return (a?.track ?? 0) < (b?.track ?? 0) }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return album
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        var byArtist: [String: (Set<String>, Int)] = [:]
        for album in albums { byArtist[album.artist, default: ([], 0)].0.insert(album.id); byArtist[album.artist, default: ([], 0)].1 += album.tracks.count }
        artists = byArtist.map { ($0.key, $0.value.0.count, $0.value.1) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func cover(for album: Album) -> UIImage? { album.tracks.lazy.compactMap { self.covers[$0.id] }.first }

    nonisolated private func key(_ entry: ExplorerEntry) -> String { entry.id + "|" + entry.modified.timeIntervalSince1970.description }

    private static func fallback(_ entry: ExplorerEntry) -> TrackTags {
        TrackTags(title: (entry.name as NSString).deletingPathExtension, artist: "Unknown Artist", album: "Unknown Album", track: 0, disc: 0)
    }

    private static func read(_ entry: ExplorerEntry, model: AppModel) async -> (TrackTags, UIImage?)? {
        guard let file = try? await model.open(entry) else { return nil }
        var loader: EncryptedAssetLoader?
        defer { if let reader = file.reader { reader.revoke(); Task { await model.vault.release(reader) } }; _ = loader }
        let asset: AVURLAsset
        if let url = file.url { asset = AVURLAsset(url: url) }
        else if let reader = file.reader { let made = EncryptedAssetLoader(reader: reader, name: entry.name); loader = made; asset = made.asset }
        else { return nil }
        var tags = fallback(entry)
        var cover: UIImage?
        let items = ((try? await asset.load(.commonMetadata)) ?? []) + ((try? await asset.load(.metadata)) ?? [])
        for item in items {
            if Task.isCancelled { return nil }
            switch item.commonKey {
            case .commonKeyTitle?: if let value = try? await item.load(.stringValue), !value.isEmpty { tags.title = value }
            case .commonKeyArtist?: if let value = try? await item.load(.stringValue), !value.isEmpty { tags.artist = value }
            case .commonKeyAlbumName?: if let value = try? await item.load(.stringValue), !value.isEmpty { tags.album = value }
            case .commonKeyArtwork?:
                if cover == nil, let data = try? await item.load(.dataValue) { cover = await ThumbnailWorker.shared.image(data: data, dimension: 360) }
            default:
                if item.identifier == .iTunesMetadataTrackNumber || item.identifier == .id3MetadataTrackNumber, tags.track == 0 {
                    tags.track = await number(item)
                } else if item.identifier == .iTunesMetadataDiscNumber || item.identifier == .id3MetadataPartOfASet, tags.disc == 0 {
                    tags.disc = await number(item)
                }
            }
        }
        return (tags, cover)
    }

    /// "3/12", or iTunes' binary pair of 16-bit numbers.
    private static func number(_ item: AVMetadataItem) async -> Int {
        if let text = try? await item.load(.stringValue), let value = Int(text.split(separator: "/").first?.trimmingCharacters(in: .whitespaces) ?? "") { return min(9999, max(0, value)) }
        if let data = try? await item.load(.dataValue), data.count >= 4 { return Int(data[2]) << 8 | Int(data[3]) }
        if let number = try? await item.load(.numberValue) { return min(9999, max(0, number.intValue)) }
        return 0
    }
}

struct MusicLibraryView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var library = MusicLibrary()
    @State private var mode = 0
    @State private var query = ""
    var body: some View {
        List {
            Picker("Show", selection: $mode) { Text("Albums").tag(0); Text("Artists").tag(1) }.pickerStyle(.segmented)
            if library.loading { ProgressView(value: library.progress) { Text("Reading tags…") } }
            if mode == 0 {
                ForEach(library.albums.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.artist.localizedStandardContains(query) }) { album in
                    NavigationLink { AlbumView(album: album, library: library) } label: { AlbumRow(album: album, cover: library.cover(for: album)) }
                }
            } else {
                ForEach(library.artists.filter { query.isEmpty || $0.name.localizedStandardContains(query) }, id: \.name) { artist in
                    NavigationLink {
                        List(library.albums.filter { $0.artist == artist.name }) { album in
                            NavigationLink { AlbumView(album: album, library: library) } label: { AlbumRow(album: album, cover: library.cover(for: album)) }
                        }.navigationTitle(artist.name)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) { Text(artist.name).font(.headline); Text("\(artist.albums) albums · \(artist.tracks) tracks").font(.caption).foregroundStyle(.secondary) }.padding(.vertical, 4)
                    }
                }
            }
            if !library.loading && library.albums.isEmpty { ContentUnavailableView("No music yet", systemImage: "music.note", description: Text("Audio files in this library appear here, grouped by their album and artist tags.")) }
        }
        .navigationTitle("Albums & Artists").searchable(text: $query, prompt: "Album or artist")
        .task { await library.load(model) }
    }
}

private struct AlbumRow: View {
    let album: MusicLibrary.Album
    let cover: UIImage?
    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let cover { Image(uiImage: cover).resizable().scaledToFill() }
                else { Image(systemName: "music.note").font(.title2).foregroundStyle(.indigo).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.indigo.opacity(0.1)) }
            }.frame(width: 56, height: 56).clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(album.title).font(.headline).lineLimit(1)
                Text(album.artist + " · \(album.tracks.count) tracks").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }.padding(.vertical, 4)
    }
}

private struct AlbumView: View {
    @EnvironmentObject private var model: AppModel
    let album: MusicLibrary.Album
    @ObservedObject var library: MusicLibrary
    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    Group {
                        if let cover = library.cover(for: album) { Image(uiImage: cover).resizable().scaledToFill() }
                        else { Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.indigo).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.indigo.opacity(0.1)) }
                    }.frame(width: 120, height: 120).clipShape(RoundedRectangle(cornerRadius: 14))
                    VStack(alignment: .leading, spacing: 10) {
                        Text(album.title).font(.title3.bold()); Text(album.artist).foregroundStyle(.secondary)
                        HStack {
                            Button("Play", systemImage: "play.fill") { play(.repeatAll) }.buttonStyle(.borderedProminent)
                            Button("Shuffle", systemImage: "shuffle") { play(.shuffle) }.buttonStyle(.bordered)
                        }
                    }
                }
            }
            Section {
                ForEach(Array(album.tracks.enumerated()), id: \.element.id) { index, track in
                    Button { play(.repeatAll, from: index) } label: {
                        HStack {
                            Text(library.tags[track.id].map { $0.track > 0 ? "\($0.track)" : "–" } ?? "–").monospacedDigit().foregroundStyle(.secondary).frame(width: 28, alignment: .trailing)
                            Text(library.tags[track.id]?.title ?? track.name).foregroundStyle(.primary).lineLimit(1)
                        }.frame(minHeight: 44)
                    }
                }
            }
        }.navigationTitle(album.title).navigationBarTitleDisplayMode(.inline)
    }
    private func play(_ mode: PlaylistMode, from index: Int = 0) {
        let queue = Array(album.tracks[index...] + album.tracks[..<index])
        model.attempt { try await model.play(queue, playlist: nil, mode: mode) }
    }
}
