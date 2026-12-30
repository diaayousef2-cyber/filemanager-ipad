import AVFoundation
import Combine
import WebKit
import FileManagerCore

/// Reader's scripts: a cheap probe after every page load, and the extractor (Reader.js) on demand,
/// both in their own content world so pages can neither see nor change them.
enum ReaderScript {
    @MainActor static let world = WKContentWorld.world(name: "fm-reader")

    /// Article check, the best icon address, and whether the page owns overscroll.
    static let probe = #"""
    const d = document, root = d.documentElement, body = d.body;
    let long = 0, total = 0, reader = false;
    if (body) {
      const hasArticle = !!d.querySelector('article');
      for (const p of d.getElementsByTagName('p')) {
        const n = (p.textContent || '').length;
        if (n <= 140) continue;
        long++; total += n;
        if ((long >= 3 && total > 1400) || (hasArticle && total > 900)) { reader = true; break; }
      }
    }
    let icon = null, size = -1;
    for (const link of d.querySelectorAll('link[rel~="icon"], link[rel="apple-touch-icon"], link[rel="apple-touch-icon-precomposed"]')) {
      const sizes = link.getAttribute('sizes') || '';
      if (sizes.length > 4096) continue; // One malformed icon must not disable Reader or scroll settings.
      let pixels = 0;
      for (const token of sizes.matchAll(/(?:^|\s)(\d{1,4})x(\d{1,4})(?=\s|$)/gi)) {
        const edge = Math.min(Number(token[1]), Number(token[2]));
        if (edge <= 1024) pixels = Math.max(pixels, edge);
      }
      const value = pixels + (link.rel.includes('apple-touch-icon') ? 180 : 0);
      const href = link.href;
      if (href && /^https?:/.test(href) && value > size) { icon = href; size = value; }
    }
    const stop = v => v === 'none' || v === 'contain';
    const overscroll = (!!root && stop(getComputedStyle(root).overscrollBehaviorY)) || (!!body && stop(getComputedStyle(body).overscrollBehaviorY));
    return { reader, icon, overscroll };
    """#

    static let source: String = {
        guard let url = Bundle.main.url(forResource: "Reader", withExtension: "js"), let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }()

    static var extract: String { source + "\nreturn fmReaderExtract(document, location.href);" }
}

/// What Reader shows: the extracted article (bounded, allowlisted HTML from Reader.js).
struct ReaderArticle: Equatable {
    let id = UUID()
    let url: URL
    let title: String
    let byline: String
    let site: String
    let html: String
    let text: String
    let language: String?
    let rightToLeft: Bool
    let minutes: Int
    let translationText: String
    let published: Date?
    /// The picture the page names for itself.
    let picture: URL?
    /// Of the reading list: its entry, where reading stopped, and a page kept whole.
    var saved: UUID?
    var position = 0.0
    var pdf: Data?

    /// An article never changes; a new one is another one.
    static func == (first: ReaderArticle, second: ReaderArticle) -> Bool { first.id == second.id }

    /// A page of the reading list. `body`: Reader's HTML, or the PDF.
    init(_ entry: ReadingEntry, url: URL, body: Data, text: String) {
        self.url = url; self.text = text
        title = entry.title; byline = entry.byline; site = entry.site; language = entry.language; rightToLeft = entry.rightToLeft; minutes = max(1, entry.minutes)
        published = entry.published; picture = nil; saved = entry.id; position = entry.position > 0.97 ? 0 : entry.position
        html = entry.kind == .article ? String(decoding: body, as: UTF8.self) : ""; pdf = entry.kind == .page ? body : nil
        translationText = title + "\n\n" + text.prefix(20_000 - title.count - 2)
    }

    init?(_ value: Any?, url: URL) {
        guard let info = value as? [String: Any], let html = info["html"] as? String, let text = info["text"] as? String,
              !html.isEmpty, html.utf8.count <= 3 * 1_048_576, text.prefix(140).count == 140 else { return nil }
        func field(_ name: String, _ limit: Int) -> String { String(((info[name] as? String) ?? "").prefix(limit)) }
        self.url = url
        self.html = html
        self.text = String(text.prefix(300_000))
        title = field("title", 400)
        byline = field("byline", 200)
        site = field("site", 200)
        let lang = field("lang", 35)
        language = lang.isEmpty ? nil : lang
        rightToLeft = field("dir", 3) == "rtl"

        let time = (info["published"] as? NSNumber)?.doubleValue ?? 0
        published = time > 0 && time < Date().timeIntervalSince1970 + 2 * 86_400 ? Date(timeIntervalSince1970: time) : nil
        picture = (info["picture"] as? String).flatMap(URL.init(string:)).flatMap { HTTPPolicy.allowed($0) ? $0 : nil }

        // These are immutable per article. An unrelated toolbar or speech-state update
        // must not split or concatenate the whole (up to 300,000 characters) body.
        minutes = Self.minutes(self.text)
        translationText = title + "\n\n" + self.text.prefix(20_000 - title.count - 2)
    }

    static func minutes(_ text: String) -> Int {
        var words = 0, inWord = false
        for character in text {
            if character.isWhitespace { inWord = false }
            else if !inWord { words += 1; inWord = true }
        }
        return max(1, words / 230)
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// A self-contained page: a strict content policy, no scripts; typography from CSS variables.
    func page(style: ReaderStyle) -> String {
        let lang = language.map { " lang=\"\(Self.escape($0))\"" } ?? ""
        let details = [byline, site, published?.formatted(date: .long, time: .omitted) ?? ""].filter { !$0.isEmpty }.map(Self.escape).joined(separator: " · ")
        // A saved page has nothing to load: its pictures come from the list, and nothing else is let through.
        let pictures = saved == nil ? "http: https: data:" : SavedPictures.scheme + ": data:"
        return """
        <!doctype html><html\(lang) dir="\(rightToLeft ? "rtl" : "ltr")"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(pictures); style-src 'unsafe-inline'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>\(Self.css(style))</style></head><body><article>
        <h1 class="fm-title">\(Self.escape(title))</h1>
        \(details.isEmpty ? "" : "<p class=\"fm-meta\">\(details) · \(minutes) min read</p>")
        \(html)
        </article></body></html>
        """
    }

    static func colors(_ theme: ReaderStyle.Theme) -> (background: String, text: String, secondary: String, link: String) {
        switch theme {
        case .system, .light: ("#ffffff", "#1c1c1e", "#6e6e73", "#4f46e5")
        case .sepia: ("#f5ecd9", "#3b2f22", "#7a6a55", "#8a4b0f")
        case .gray: ("#4a4a4f", "#ececf0", "#b9b9c0", "#c7c4ff")
        case .dark: ("#121214", "#e6e6e9", "#9a9aa2", "#a5b4fc")
        }
    }

    static func css(_ style: ReaderStyle) -> String {
        let light = colors(style.theme == .system ? .light : style.theme), dark = colors(.dark)
        let scheme = style.theme == .system ? "@media (prefers-color-scheme: dark) { :root { --bg: \(dark.background); --fg: \(dark.text); --muted: \(dark.secondary); --link: \(dark.link); } }" : ""
        return """
        :root { --bg: \(light.background); --fg: \(light.text); --muted: \(light.secondary); --link: \(light.link);
          --size: \(style.size)px; --width: \(style.width.ems)em; --leading: \(style.lineSpacing); --font: \(style.font.css); color-scheme: light dark; }
        \(scheme)
        html { background: var(--bg); -webkit-text-size-adjust: 100%; }
        body { margin: 0; padding: 28px 22px 80px; color: var(--fg); background: var(--bg); font: var(--size)/var(--leading) var(--font); }
        article { max-width: var(--width); margin: 0 auto; overflow-wrap: break-word; }
        .fm-title { font-size: 1.7em; line-height: 1.2; margin: 0.4em 0 0.3em; }
        .fm-meta { color: var(--muted); font-size: 0.8em; margin-bottom: 2em; }
        a { color: var(--link); text-decoration: none; }
        img { max-width: 100%; height: auto; border-radius: 10px; display: block; margin: 1.2em auto; }
        figure { margin: 1.4em 0; } figcaption { color: var(--muted); font-size: 0.8em; text-align: center; }
        blockquote { margin: 1.2em 0; padding-inline-start: 1em; border-inline-start: 3px solid var(--muted); color: var(--muted); }
        pre, code { font-family: ui-monospace, Menlo, monospace; font-size: 0.85em; } pre { overflow-x: auto; padding: 12px; border-radius: 10px; background: rgba(127,127,127,0.12); }
        table { border-collapse: collapse; display: block; overflow-x: auto; font-size: 0.85em; } td, th { border: 1px solid rgba(127,127,127,0.35); padding: 6px 8px; }
        h2, h3, h4 { line-height: 1.25; margin-top: 1.6em; } hr { border: none; border-top: 1px solid rgba(127,127,127,0.3); margin: 2em 0; }
        """
    }
}

@MainActor protocol ReaderSpeechOutput: AnyObject {
    func speak(_ utterance: AVSpeechUtterance)
    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool
    func continueSpeaking() -> Bool
    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
}
extension AVSpeechSynthesizer: ReaderSpeechOutput {}

/// The delegate can deliver on a nonisolated queue. Carry only an ARC-managed
/// reference across the hop, compare identity on the main actor, never access its fields.
private final class ReaderSpeechEvent: @unchecked Sendable {
    let utterance: AVSpeechUtterance
    init(_ utterance: AVSpeechUtterance) { self.utterance = utterance }
}

/// Reads one article aloud; an older synthesis callback cannot stop its replacement.
@MainActor final class ReaderSpeech: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    static let shared = ReaderSpeech(output: AVSpeechSynthesizer(), activate: activateForSpeech)
    private static func activateForSpeech() async throws {
        try await PlaybackAudioSession.shared.activate(mixing: false)
    }
    @Published private(set) var speaking: UUID?
    @Published private(set) var paused = false
    private let output: any ReaderSpeechOutput
    private let activate: @MainActor () async throws -> Void
    private var preparation: Task<Void, Never>?
    private var current: AVSpeechUtterance?
    private var started = false

    init(output: any ReaderSpeechOutput, activate: @escaping @MainActor () async throws -> Void) {
        self.output = output
        self.activate = activate
        super.init()
        (output as? AVSpeechSynthesizer)?.delegate = self
    }

    func toggle(_ article: ReaderArticle) {
        if speaking == article.id, let current {
            if !started {
                paused.toggle()
                if !paused && preparation == nil { begin(current) }
            } else if paused {
                if output.continueSpeaking() { paused = false }
            } else if output.pauseSpeaking(at: .word) { paused = true }
            return
        }
        stop()
        let utterance = AVSpeechUtterance(string: article.title + ".\n" + article.text)
        utterance.voice = AVSpeechSynthesisVoice(language: article.language ?? AVSpeechSynthesisVoice.currentLanguageCode())
        current = utterance
        speaking = article.id
        preparation = Task { @MainActor [weak self, weak utterance, activate] in
            guard !Task.isCancelled else { return }
            // If the system refuses a category change, allow the synthesizer to use
            // the current audio route. Never resume a cancelled or replaced article.
            try? await activate()
            guard !Task.isCancelled, let self, let utterance, self.current === utterance else { return }
            self.preparation = nil
            if !self.paused { self.begin(utterance) }
        }
    }

    private func begin(_ utterance: AVSpeechUtterance) {
        started = true
        output.speak(utterance)
    }

    func stop(article: UUID) {
        if speaking == article { stop() }
    }

    func stop() {
        guard current != nil else { return }
        let needsStop = started
        clear()
        if needsStop { _ = output.stopSpeaking(at: .immediate) }
    }

    private func clear() {
        preparation?.cancel()
        preparation = nil
        current = nil
        started = false
        speaking = nil
        paused = false
    }

    nonisolated private func ended(_ utterance: AVSpeechUtterance) {
        let event = ReaderSpeechEvent(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.current === event.utterance else { return }
            self.clear()
        }
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) { ended(utterance) }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { ended(utterance) }
}
