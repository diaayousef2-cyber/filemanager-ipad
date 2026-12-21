import ImageIO
import SwiftUI
import FileManagerCore

/// Small pictures of tabs for the tab overview. Memory only, bounded by bytes, least recently stored
/// leaves first; emptied on memory pressure.
@MainActor final class BrowserSnapshotCache: ObservableObject {
    static let budget = (DeviceBudget.highMemory ? 72 : 24) * 1_048_576
    @Published private(set) var images: [UUID: UIImage] = [:]
    private var order: [UUID] = []
    private var bytes = 0
    /// Full-size pictures of the pages left last, oldest first.
    private var large: [(id: UUID, image: UIImage)] = []
    private static let largeLimit = DeviceBudget.highMemory ? 5 : 2

    /// The best picture at hand for showing a page at its full size.
    func full(_ id: UUID) -> UIImage? { sharp(id) ?? images[id] }
    /// Only a picture that can stand in for the page itself.
    func sharp(_ id: UUID) -> UIImage? { large.last { $0.id == id }?.image }

    func keep(_ picture: UIImage, for id: UUID) {
        large.removeAll { $0.id == id }
        large.append((id, picture))
        if large.count > Self.largeLimit { large.removeFirst() }
    }

    func store(_ image: UIImage, large picture: UIImage? = nil, for id: UUID) {
        remove(id)
        if let picture { keep(picture, for: id) }
        let cost = Self.cost(image)
        guard cost <= Self.budget / 4 else { return }
        images[id] = image
        order.append(id)
        bytes += cost
        while bytes > Self.budget, let oldest = order.first { remove(oldest) }
    }

    func remove(_ id: UUID) {
        large.removeAll { $0.id == id }
        guard let image = images.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        bytes -= Self.cost(image)
    }

    func removeAll() {
        large = []
        guard !images.isEmpty else { return }
        images = [:]; order = []; bytes = 0
    }

    private static func cost(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale) * Int(image.size.height * image.scale) * 4
    }
}

/// Failed favicons are a brief, bounded backoff, not a permanent ban on future sites.
struct IconBackoff {
    let capacity: Int
    let retry: Duration
    private var deadlines: [String: ContinuousClock.Instant] = [:]
    private var slots: [String] = []
    private var cursor = 0
    init(capacity: Int = 512, retry: Duration = .seconds(600)) {
        self.capacity = max(1, capacity); self.retry = retry
    }
    func blocked(_ key: String, now: ContinuousClock.Instant = .now) -> Bool {
        deadlines[key].map { now < $0 } ?? false
    }
    mutating func record(_ key: String, now: ContinuousClock.Instant = .now) {
        if deadlines[key] == nil {
            if slots.count < capacity { slots.append(key) }
            else { deadlines[slots[cursor]] = nil; slots[cursor] = key; cursor = (cursor + 1) % capacity }
        }
        deadlines[key] = now.advanced(by: retry)
    }
}

/// Website icons for tabs, bookmarks and suggestions: fetched once per host without cookies (never for
/// Incognito pages), shrunk to 64 px, kept in memory only.
@MainActor final class SiteIconCache: ObservableObject {
    static let limit = 400
    @Published private(set) var icons: [String: UIImage] = [:]
    private var loading: [String: Task<Void, Never>] = [:]
    private var failed = IconBackoff()
    private var order: [String] = []
    private var generation: UInt64 = 0
    private var http: BoundedHTTPClient?

    static func key(_ host: String) -> String {
        let lower = host.lowercased()
        return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
    }

    func icon(for address: String) -> UIImage? {
        guard let host = URL(string: address)?.host else { return nil }
        return icons[Self.key(host)]
    }

    /// Loads a host's icon once: the page's declared icon, else `/favicon.ico`.
    func load(host: String, icon: URL?, page: URL) {
        let key = Self.key(host)
        guard icons[key] == nil, loading[key] == nil, loading.count < 16, !failed.blocked(key) else { return }
        var candidates: [URL] = []
        if let icon { candidates.append(icon) }
        if var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) {
            parts.path = "/favicon.ico"; parts.query = nil; parts.fragment = nil
            if let fallback = parts.url, fallback != icon { candidates.append(fallback) }
        }
        let client = http ?? BoundedHTTPClient(cookies: [])
        http = client
        let ticket = generation
        loading[key] = Task { [weak self] in
            var image: UIImage?
            for candidate in candidates where image == nil {
                guard !Task.isCancelled else { return }
                image = await Self.fetch(candidate, client: client)
            }
            guard let self, !Task.isCancelled, self.generation == ticket else { return }
            loading[key] = nil
            guard let image else { failed.record(key); return }
            icons[key] = image
            order.append(key)
            if order.count > Self.limit { icons[order.removeFirst()] = nil }
        }
    }

    func removeAll() {
        generation &+= 1
        for task in loading.values { task.cancel() }
        loading = [:]; http?.close(); http = nil
        icons = [:]; order = []; failed = IconBackoff()
    }

    private nonisolated static func fetch(_ url: URL, client: BoundedHTTPClient) async -> UIImage? {
        guard HTTPPolicy.allowed(url) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await client.fetch(request, maximum: 512 * 1024),
              !Task.isCancelled, (200..<300).contains(response.statusCode) else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64,
                                        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary), image.width >= 8, image.height >= 8 else { return nil }
        return UIImage(cgImage: image, scale: 2, orientation: .up)
    }
}

/// A site's icon, or a colored letter tile when there is none.
struct SiteIcon: View {
    @ObservedObject var icons: SiteIconCache
    let address: String
    var title = ""
    var size: CGFloat = 18

    var body: some View {
        let host = URL(string: address)?.host.map(SiteIconCache.key) ?? ""
        Group {
            if let image = icons.icons[host] {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
            } else if address == "about:blank" || host.isEmpty {
                Image(systemName: "globe").font(.system(size: size * 0.8, weight: .medium)).foregroundStyle(.secondary)
            } else {
                let letter = String((title.isEmpty ? host : title).trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
                RoundedRectangle(cornerRadius: size * 0.22).fill(Self.tint(host).gradient)
                    .overlay { Text(letter).font(.system(size: size * 0.55, weight: .bold, design: .rounded)).foregroundStyle(.white) }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static func tint(_ host: String) -> Color {
        let palette: [Color] = [.indigo, .blue, .teal, .green, .orange, .pink, .purple, .red, .cyan, .brown]
        let sum = host.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }
}
