import Foundation
import FileManagerCore

/// Transient browser context; cookies/authentication are never written to a checkpoint.
struct DownloadContext: Sendable {
    var page: URL? = nil
    var userAgent: String? = nil
    /// What Advanced Detection says the address needs, in place of the headers made from the page.
    var headers: [String: String] = [:]
    func apply(to request: inout URLRequest) {
        if let agent = userAgent, agent.utf8.count <= 2048, !agent.contains("\r"), !agent.contains("\n") { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
        request.setValue(nil, forHTTPHeaderField: "Referer")
        guard headers.isEmpty else {
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            return
        }
        guard let target = request.url, let page, HTTPPolicy.allowed(page), !(page.scheme == "https" && target.scheme == "http") else { return }
        var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        if !HTTPPolicy.sameOrigin(page, target) { components?.path = "/"; components?.query = nil }
        request.setValue(components?.url?.absoluteString, forHTTPHeaderField: "Referer")
    }
}

struct DownloadSource: Codable, Sendable {
    let session: UUID
    let origin: URL?

    init(session: UUID, page: URL?) {
        self.session = session
        guard let page, HTTPPolicy.allowed(page), var components = URLComponents(url: page, resolvingAgainstBaseURL: false) else {
            origin = nil
            return
        }
        components.path = "/"
        components.query = nil
        components.fragment = nil
        origin = components.url
    }
}
