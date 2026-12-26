import Foundation
import FileManagerCore

/// Transient browser context; cookies/authentication are never written to a checkpoint.
struct DownloadContext: Sendable {
    var page: URL? = nil
    var userAgent: String? = nil
    /// What Advanced Detection says the address needs, in place of the headers made from the page.
    var headers: [String: String] = [:]
    /// The exact origin that supplied the optional header set. Dropped on cross-origin
    /// hops, including unrecognized token/signature header names.
    var headerOrigin: URL? = nil
    /// Typed headers may belong to a different origin from an extractor's headers.
    var suppliedHeaders: [String: String] = [:]
    var suppliedOrigin: URL? = nil
    func apply(to request: inout URLRequest) {
        if let agent = userAgent, agent.utf8.count <= 2048, !agent.contains("\r"), !agent.contains("\n") { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
        request.setValue(nil, forHTTPHeaderField: "Referer")
        for name in headers.keys { request.setValue(nil, forHTTPHeaderField: name) }
        for name in suppliedHeaders.keys { request.setValue(nil, forHTTPHeaderField: name) }
        func apply(_ values: [String: String], origin: URL?, to request: inout URLRequest) {
            guard !values.isEmpty, let origin, let target = request.url, HTTPPolicy.sameOrigin(origin, target) else { return }
            let managed = ["authorization", "proxy-authorization", "cookie", "set-cookie", "host", "content-length", "connection",
                           "transfer-encoding", "range", "if-range", "accept-encoding"]
            for (name, value) in values where !managed.contains(name.lowercased()) && !name.isEmpty && name.utf8.count <= 100 &&
                      name.utf8.allSatisfy({ $0 > 32 && $0 < 127 && $0 != 58 }) && value.utf8.count <= 4096 &&
                      !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
                request.setValue(value, forHTTPHeaderField: name)
            }
        }
        apply(headers, origin: headerOrigin, to: &request)
        apply(suppliedHeaders, origin: suppliedOrigin, to: &request)
        guard let target = request.url, let page, HTTPPolicy.allowed(page), !(page.scheme == "https" && target.scheme == "http") else { return }
        if request.value(forHTTPHeaderField: "Referer") != nil { return }
        var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        if !HTTPPolicy.sameOrigin(page, target) { components?.path = "/"; components?.query = nil }
        request.setValue(components?.url?.absoluteString, forHTTPHeaderField: "Referer")
    }
}
