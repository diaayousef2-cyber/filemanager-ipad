import WebKit

/// iPadOS keeps the passkeys saved on the iPad for Safari and the browsers Apple has approved; a web view
/// in any other app can only reach security keys and a phone nearby (over Bluetooth). With passkey sign-in
/// off, pages are told this browser has no passkeys at all, so a site like Google offers the password and
/// its other ways in instead of asking for Bluetooth again and again.
enum PasskeyGuard {
    @MainActor static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    static let source = #"""
    (() => {
      const refuse = () => Promise.reject(new DOMException('Passkeys are not available in this browser.', 'NotAllowedError'));
      try { Object.defineProperty(window, 'PublicKeyCredential', {value: undefined, configurable: true, writable: true}); } catch (_) {}
      const store = navigator.credentials;
      if (!store) return;
      for (const name of ['get', 'create']) {
        const original = store[name]?.bind(store);
        if (!original) continue;
        try {
          Object.defineProperty(store, name, {configurable: true, writable: true,
            value: options => options && options.publicKey ? refuse() : original(options)});
        } catch (_) {}
      }
    })();
    """#
}
