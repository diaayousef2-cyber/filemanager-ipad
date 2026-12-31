import ImageIO
import SwiftUI
import FileManagerCore

/// Only an opaque key and byte cost leave a window's cache. Sharp and card snapshots of ALL public
/// and private windows must fit in one physical budget. No image or URL enters the registry.
@MainActor final class BrowserSnapshotBudget {
    static let shared = BrowserSnapshotBudget(bytes: DeviceBudget.bytes(24, 72), sharpLimit: DeviceBudget.count(2, 5))
    enum Kind: Equatable { case card, sharp }
    private struct Entry { weak var owner: BrowserSnapshotCache?; let tab: UUID, kind: Kind, bytes: Int }
    private let limit: Int, sharpLimit: Int
    private var entries: [Entry] = []

    init(bytes: Int, sharpLimit: Int) { self.limit = max(1, bytes); self.sharpLimit = max(1, sharpLimit) }

    func admit(_ owner: BrowserSnapshotCache, tab: UUID, kind: Kind, bytes: Int) -> Bool {
        discard(owner, tab: tab, kind: kind)
        guard bytes > 0, bytes <= limit, kind != .card || bytes <= limit / 4 else { return false }
        var total = entries.reduce(0) { $0 + $1.bytes }
        if kind == .sharp, entries.count(where: { $0.kind == .sharp }) >= sharpLimit,
           let at = entries.firstIndex(where: { $0.kind == .sharp }) {
            let old = entries.remove(at: at); total -= old.bytes
            old.owner?.discard(old.tab, kind: old.kind)
        }
        while bytes > limit - total, !entries.isEmpty {
            let old = entries.removeFirst(); total -= old.bytes
            old.owner?.discard(old.tab, kind: old.kind)
        }
        entries.append(Entry(owner: owner, tab: tab, kind: kind, bytes: bytes))
        return true
    }

    func discard(_ owner: BrowserSnapshotCache, tab: UUID? = nil, kind: Kind? = nil) {
        entries.removeAll { $0.owner == nil || ($0.owner === owner && (tab == nil || $0.tab == tab) && (kind == nil || $0.kind == kind)) }
    }
}

/// Tab pictures remain private to their window; the process-level budget can evict but cannot read them.
@MainActor final class BrowserSnapshotCache: ObservableObject {
    @Published private(set) var images: [UUID: UIImage] = [:]
    private var large: [UUID: UIImage] = [:]
    private let budget: BrowserSnapshotBudget
    init(budget: BrowserSnapshotBudget? = nil) { self.budget = budget ?? .shared }

    func full(_ id: UUID) -> UIImage? { sharp(id) ?? images[id] }
    func sharp(_ id: UUID) -> UIImage? { large[id] }

    func keep(_ picture: UIImage, for id: UUID) {
        guard large[id] !== picture else { return }
        let admitted = budget.admit(self, tab: id, kind: .sharp, bytes: Self.cost(picture))
        large[id] = admitted ? picture : nil
    }

    func store(_ image: UIImage, large picture: UIImage? = nil, for id: UUID) {
        if let picture { keep(picture, for: id) }
        guard images[id] !== image else { return }
        let admitted = budget.admit(self, tab: id, kind: .card, bytes: Self.cost(image))
        images[id] = admitted ? image : nil
    }

    fileprivate func discard(_ id: UUID, kind: BrowserSnapshotBudget.Kind) {
        if kind == .sharp { large[id] = nil } else { images[id] = nil }
    }

    func remove(_ id: UUID) {
        budget.discard(self, tab: id)
        large[id] = nil
        if images[id] != nil { images[id] = nil }
    }

    func removeAll() {
        budget.discard(self); large.removeAll()
        if !images.isEmpty { images.removeAll() }
    }

    private static func cost(_ image: UIImage) -> Int {
        if let bitmap = image.cgImage {
            let (bytes, overflow) = bitmap.bytesPerRow.multipliedReportingOverflow(by: bitmap.height)
            return overflow ? .max : bytes
        }
        let bytes = ceil(image.size.width * image.scale) * ceil(image.size.height * image.scale) * 4
        return bytes.isFinite && bytes >= 0 && bytes < CGFloat(Int.max) ? Int(bytes) : .max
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
        // A favicon.ico holds the same icon in several sizes, often the smallest first.
        let sizes = (0..<min(CGImageSourceGetCount(source), 16)).map { ((CGImageSourceCopyPropertiesAtIndex(source, $0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int) ?? 0 }
        let best = sizes.indices.max { sizes[$0] < sizes[$1] } ?? 0
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, best, options as CFDictionary), image.width >= 8, image.height >= 8 else { return nil }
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
