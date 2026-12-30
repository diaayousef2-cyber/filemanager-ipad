import SwiftUI
import WebKit
import FileManagerCore

/// A picture found on a page: the largest version it offers, and what the page shows now.
struct PageImage: Identifiable, Equatable {
    let url: URL
    let preview: URL
    let width: Int
    let height: Int
    var id: URL { url }
    var large: Bool { width >= 600 || height >= 600 || width == 0 }
}

enum PageImagesScript {
    /// Pictures of the page and its same-origin frames: the linked full-size file, else the biggest
    /// `srcset` entry, else the picture itself. Icons and spacers are left out.
    static let source = #"""
    const found = new Map();
    const web = (raw, base) => {
      if (!raw || raw.length > 8192) return;
      try { const url = new URL(raw, base); if (/^https?:$/.test(url.protocol) && !url.username && !url.password) return url.href; } catch (_) {}
    };
    const picture = /\.(?:jpe?g|png|webp|gif|avif|heic|bmp|tiff?)(?:[?#]|$)/i;
    const biggest = (set, base) => {
      let best, size = 0;
      for (const part of (set || '').split(/,\s+/).slice(0, 40)) {
        const [address, hint] = part.trim().split(/\s+/);
        const value = parseFloat(hint) || 1, url = web(address, base);
        if (url && value > size) { size = value; best = url; }
      }
      return best;
    };
    function add(url, preview, width, height) {
      if (!url || found.size >= 600) return;
      const known = found.get(url);
      if (!known || known.width < width) found.set(url, {url, preview: preview || url, width: Math.round(width) || 0, height: Math.round(height) || 0});
    }
    function scan(root, base, depth) {
      for (const img of root.querySelectorAll('img')) {
        const shown = web(img.currentSrc || img.src, base);
        const lazy = web(img.dataset.src || img.dataset.original || img.dataset.lazySrc, base);
        const w = img.naturalWidth, h = img.naturalHeight, box = img.getBoundingClientRect();
        if ((w && h ? Math.min(w, h) < 90 : Math.max(box.width, box.height) < 90) && !lazy) continue;
        const link = web(img.closest('a[href]')?.getAttribute('href'), base);
        const sources = [...(img.closest('picture')?.querySelectorAll('source') ?? [])].map(item => item.srcset).join(', ');
        const set = biggest([img.srcset, img.dataset.srcset, sources].filter(Boolean).join(', '), base);
        const full = link && picture.test(link) ? link : undefined;
        add(full || set || lazy || shown, shown || lazy || set, full ? 0 : w, full ? 0 : h);
      }
      for (const video of root.querySelectorAll('video[poster]')) add(web(video.poster, base), undefined, video.videoWidth, video.videoHeight);
      let looked = 0;
      for (const node of root.querySelectorAll('[style*="background"], a, div, span, section, figure, li')) {
        if (++looked > 4000) break;
        const value = getComputedStyle(node).backgroundImage;
        if (!value.startsWith('url(')) continue;
        const box = node.getBoundingClientRect();
        if (Math.min(box.width, box.height) < 120) continue;
        add(web(/^url\(["']?(.*?)["']?\)/.exec(value)?.[1], base), undefined, box.width, box.height);
      }
      if (depth < 2) for (const frame of root.querySelectorAll('iframe')) {
        try { if (frame.contentDocument) scan(frame.contentDocument, frame.contentDocument.baseURI, depth + 1); } catch (_) {}
      }
    }
    scan(document, document.baseURI, 0);
    return [...found.values()];
    """#
}

extension BrowserModel {
    /// The pictures on the focused tab's page.
    func pageImages(tab id: UUID? = nil) async -> [PageImage] {
        let tab = id ?? selectedTab
        let generation = documentGeneration[tab, default: 0]
        guard browsingAvailable, let view = views[tab], let page = view.url,
              let value = try? await view.callAsyncJavaScript(PageImagesScript.source, arguments: [:], in: nil, contentWorld: ReaderScript.world) as? [[String: Any]], !Task.isCancelled, browsingAvailable, views[tab] === view, documentGeneration[tab, default: 0] == generation, view.url == page else { return [] }
        return value.prefix(600).compactMap { item in
            guard let raw = item["url"] as? String, let url = URL(string: raw), Self.allowed(url) else { return nil }
            let preview = (item["preview"] as? String).flatMap(URL.init(string:)).flatMap { Self.allowed($0) ? $0 : nil } ?? url
            return PageImage(url: url, preview: preview, width: (item["width"] as? NSNumber)?.intValue ?? 0, height: (item["height"] as? NSNumber)?.intValue ?? 0)
        }
    }

    /// A refusal keeps the picker open. A partial batch opens Downloads, where the queue already lists what was left out.
    func downloadImages(_ images: [PageImage], folder: Bool, owner: BrowserDocumentStamp) -> String? {
        let tab = owner.tab
        guard holds(owner, selected: true), let url = owner.address, Self.allowed(url), let title = self.tab(tab)?.title else {
            return "The page changed. Open Images on Page again."
        }
        guard let downloads else { return "Downloads isn’t available." }
        guard !images.isEmpty else { return "Choose at least one image." }
        var destination: DownloadDestination?
        if folder, !privateLibrary {
            let name = DownloadPolicy.filename(title.isEmpty ? url.host ?? "Images" : String(title.prefix(80)), mime: nil)
            let path = downloads.settings.publicFolder + "/" + name
            if (try? PathPolicy.existing(path)) != nil { destination = .publicFolder(path) }
        }
        // Together: hundreds added one by one hold up the screen.
        let ids = downloads.enqueue(images.map { DownloadRequest(url: $0.url, page: url, session: owner.profile, userAgent: userAgents[tab], destination: destination, webFallback: true, privately: privateLibrary) })
        return ids.isEmpty ? (downloads.notice(privately: privateLibrary) ?? "No images were added to Downloads.") : nil
    }
}
