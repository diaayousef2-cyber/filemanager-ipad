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

/// Website icons for tabs, bookmarks and suggestions: fetched once per host without cookies (never for
/// Incognito pages), shrunk to 64 px, kept in memory only.
@MainActor final class SiteIconCache: ObservableObject {
    static let limit = 400
    @Published private(set) var icons: [String: UIImage] = [:]
    private var loading: Set<String> = []
    private var failed: Set<String> = []
    private var order: [String] = []
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil; configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        configuration.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: configuration)
    }()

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
        guard icons[key] == nil, !loading.contains(key), !failed.contains(key), failed.count < 4_000 else { return }
        var candidates: [URL] = []
        if let icon { candidates.append(icon) }
        if var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) {
            parts.path = "/favicon.ico"; parts.query = nil; parts.fragment = nil
            if let fallback = parts.url, fallback != icon { candidates.append(fallback) }
        }
        loading.insert(key)
        let session = session
        Task {
            var image: UIImage?
            for candidate in candidates where image == nil {
                image = await Self.fetch(candidate, session: session)
            }
            loading.remove(key)
            guard let image else { failed.insert(key); return }
            icons[key] = image
            order.append(key)
            if order.count > Self.limit { icons[order.removeFirst()] = nil }
        }
    }

    func removeAll() {
        icons = [:]; order = []; failed = []
    }

    private nonisolated static func fetch(_ url: URL, session: URLSession) async -> UIImage? {
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        guard let (bytes, response) = try? await session.bytes(for: request), let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode), response.expectedContentLength <= 512 * 1024 else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count > 512 * 1024 { return nil }
            }
        } catch { return nil }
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
