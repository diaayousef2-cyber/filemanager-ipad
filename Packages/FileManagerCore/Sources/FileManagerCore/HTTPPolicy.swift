import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum HTTPPolicy {
    public static func allowed(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 32_768 else { return false }
        return url.port.map { (1...65_535).contains($0) } ?? true
    }
    public static func sameOrigin(_ first: URL, _ second: URL) -> Bool {
        guard allowed(first), allowed(second), let scheme = first.scheme?.lowercased(), scheme == second.scheme?.lowercased(),
              first.host?.lowercased() == second.host?.lowercased() else { return false }
        let defaultPort = scheme == "https" ? 443 : 80
        return (first.port ?? defaultPort) == (second.port ?? defaultPort)
    }
    public static func request(_ url: URL, cookies: [HTTPCookie]) -> URLRequest {
        var request = URLRequest(url: url)
        let host = url.host?.lowercased() ?? "", path = url.path.isEmpty ? "/" : url.path
        let matching = cookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let domainOK = cookie.domain.hasPrefix(".") ? (host == domain || host.hasSuffix("." + domain)) : host == domain
            let pathOK = path == cookie.path || (path.hasPrefix(cookie.path) && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).hasPrefix("/")))
            return domainOK && pathOK && (!cookie.isSecure || url.scheme?.lowercased() == "https") && (cookie.expiresDate.map { $0 > Date() } ?? true)
        }
        request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: matching)
        return request
    }
}
