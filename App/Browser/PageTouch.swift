import WebKit

/// What the person last touched on a page (an isolated-world script), for the image menu.
enum PageTouch {
    @MainActor static let script = WKUserScript(source: #"""
    (() => {
      if (window.__fmTouch) return;
      let last = null;
      const remember = e => { last = e.target instanceof Element ? e.target : null; };
      // Fields the person typed in: a page with text not sent yet is not put to sleep.
      const frame = Math.random().toString(36).slice(2) + Date.now().toString(36);
      const typed = new Set(), seen = new WeakMap();
      let indicated = false, overflow = false;
      function draft() {
        for (const ref of typed) {
          const field = ref.deref();
          if (field?.isConnected && (field.value ?? field.textContent ?? '').length) return true;
          typed.delete(ref); if (field) seen.delete(field);
        }
        return overflow;
      }
      function indicate(present) {
        if (present === indicated) return;
        indicated = present; window.webkit?.messageHandlers.formDraft?.postMessage({frame, present});
      }
      addEventListener('input', e => {
        const field = e.composedPath()[0];
        if (!e.isTrusted || !(field instanceof HTMLElement)) return;
        const text = field instanceof HTMLTextAreaElement || field instanceof HTMLInputElement && /^(?:text|email|tel|url|number|search|password|)$/.test(field.type) || field.isContentEditable;
        if (!text) return;
        const previous = seen.get(field), nonempty = (field.value ?? field.textContent ?? '').length !== 0;
        if (!nonempty && previous) { typed.delete(previous); seen.delete(field); }
        else if (nonempty && !previous) {
          if (typed.size < 64) { const ref = new WeakRef(field); typed.add(ref); seen.set(field, ref); }
          else overflow = true;
        }
        // No per-keystroke bridge traffic and no field contents are ever sent.
        indicate(nonempty || draft());
      }, {capture: true, passive: true});
      const leaveForm = e => queueMicrotask(() => {
        if (e.defaultPrevented) return;
        for (const ref of typed) { const field = ref.deref(); if (!field || field.form === e.target || e.target?.contains?.(field)) { typed.delete(ref); if (field) seen.delete(field); } }
        indicate(draft());
      });
      addEventListener('submit', leaveForm, true); addEventListener('reset', leaveForm, true);
      addEventListener('pagehide', () => indicate(false)); addEventListener('pageshow', () => indicate(draft()));
      // A message sent by the page's own script empties its field without an event: asked again when the tab is left.
      document.addEventListener('visibilitychange', () => { if (indicated) indicate(draft()); });
      addEventListener('touchstart', remember, {capture: true, passive: true});
      addEventListener('pointerdown', remember, {capture: true, passive: true});
      window.__fmTouch = {
        draft,
        image() {
          if (!last || !last.isConnected) return null;
          let node = last.closest('img, picture, video[poster]');
          if (!node) {
            const inner = last.querySelectorAll ? last.querySelectorAll('img') : [];
            if (inner.length === 1) node = inner[0];
          }
          if (node && node.tagName === 'PICTURE') node = node.querySelector('img');
          if (!node) return null;
          const src = node.tagName === 'VIDEO' ? node.poster : (node.currentSrc || node.src);
          if (!src || src.length > 8 * 1024 * 1024) return null;
          try { const u = new URL(src, document.baseURI); return /^(https?|data):$/.test(u.protocol) ? u.href : null; } catch (_) { return null; }
        }
      };
    })();
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: ReaderScript.world)

    /// The touched image's address, or nil within 400 ms (a busy page never holds up the menu).
    @MainActor static func image(in view: WKWebView) async -> URL? {
        let once = Once<URL?>()
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                once.continuation = continuation
                view.callAsyncJavaScript("return window.__fmTouch?.image() ?? null", arguments: [:], in: nil, in: ReaderScript.world) { result in
                    let text = (try? result.get()) as? String
                    once.finish(text.flatMap { URL(string: $0) }.flatMap { $0.scheme == "data" ? ($0.absoluteString.hasPrefix("data:image/") ? $0 : nil) : $0 })
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    once.finish(nil)
                }
            }
        }
    }

    /// Whether the page holds text the person typed and has not sent. No answer within 300 ms is no.
    @MainActor static func holdsDraft(_ view: WKWebView) async -> Bool {
        let once = Once<Bool>()
        return await withCheckedContinuation { continuation in
            MainActor.assumeIsolated {
                once.continuation = continuation
                view.callAsyncJavaScript("return window.__fmTouch?.draft() === true", arguments: [:], in: nil, in: ReaderScript.world) { result in
                    once.finish((try? result.get()) as? Bool == true)
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    once.finish(false)
                }
            }
        }
    }

    /// Resumes a continuation exactly once.
    @MainActor private final class Once<Value: Sendable> {
        var continuation: CheckedContinuation<Value, Never>?
        func finish(_ value: Value) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}
