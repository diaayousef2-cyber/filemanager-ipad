import Foundation
import WebKit
import FileManagerCore

@MainActor
final class VaultCookieObserver: NSObject, WKHTTPCookieStoreObserver {
    let onChange: () -> Void

    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { onChange() }
}

/// Disk snapshots are keyed by origin, while WebKit's deletion UI groups a registrable domain
/// with its subdomains. One targeted deletion must never silence another open site's checkpoints.
struct BrowserStoragePurge {
    let hosts: Set<String>?
    init(hosts: Set<String>?) { self.hosts = hosts.map { Set($0.map(Self.normalize)) } }
    static func normalize(_ host: String) -> String { host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
    func matches(_ host: String) -> Bool {
        guard let hosts else { return true }
        let name = Self.normalize(host)
        return hosts.contains { $0 == name || name.hasSuffix("." + $0) }
    }
}

struct BrowserStorageEpochs {
    private(set) var base: UInt64 = 0, hosts: [String: UInt64] = [:]
    private var revision: UInt64 = 0
    mutating func clear(_ rule: BrowserStoragePurge) {
        revision &+= 1
        if let names = rule.hosts {
            // More-specific older tombstones are subsumed by an enclosing-domain erasure.
            hosts = hosts.filter { !rule.matches($0.key) }
            for name in names { hosts[name] = revision }
        } else { base = revision; hosts.removeAll() }
    }
    func epoch(host: String) -> UInt64 {
        var name = BrowserStoragePurge.normalize(host)[...], result = base
        while !name.isEmpty {
            if let match = hosts[String(name)] { result = max(result, match) }
            guard let dot = name.firstIndex(of: ".") else { break }
            name = name[name.index(after: dot)...]
        }
        return result
    }
}

struct VaultBrowserWebsiteData: Codable {
    struct Cookie: Codable, Equatable {
        let domain: String
        let path: String
        let name: String
        let value: String
        let expires: Date?
        let secure: Bool
        let httpOnly: Bool
        let sameSite: String?

        init(_ cookie: HTTPCookie) {
            domain = cookie.domain; path = cookie.path; name = cookie.name; value = cookie.value
            expires = cookie.expiresDate; secure = cookie.isSecure; httpOnly = cookie.isHTTPOnly
            sameSite = cookie.properties?[HTTPCookiePropertyKey("SameSite")] as? String
        }

        var cookie: HTTPCookie? {
            if let expires, expires <= .now { return nil }
            var properties: [HTTPCookiePropertyKey: Any] = [.domain: domain, .path: path, .name: name, .value: value]
            if let expires { properties[.expires] = expires }
            if secure { properties[.secure] = "TRUE" }
            if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            if let sameSite { properties[HTTPCookiePropertyKey("SameSite")] = sameSite }
            return HTTPCookie(properties: properties)
        }
    }

    var cookies: [UUID: [Cookie]] = [:]
    var storage: [UUID: [String: [String: String]]] = [:]
    @MainActor static let world = WKContentWorld.world(name: "VaultBrowserStorage")

    private enum CodingKeys: String, CodingKey { case cookies, storage }
    /// Swift encodes UUID-keyed dictionaries as alternating key/value arrays.
    /// sortedKeys does not sort arrays; emit the same wire format in stable
    /// order so an identical forced checkpoint does not rewrite its ciphertext.
    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        var jars = fields.nestedUnkeyedContainer(forKey: .cookies)
        for (id, values) in cookies.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try jars.encode(id); try jars.encode(values)
        }
        var sites = fields.nestedUnkeyedContainer(forKey: .storage)
        for (id, values) in storage.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try sites.encode(id); try sites.encode(values)
        }
    }


    static func snapshot(_ cookies: [HTTPCookie]) -> [Cookie] {
        var budget = 128 * 1024
        var result: [Cookie] = []
        for cookie in cookies.sorted(by: { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }) {
            guard cookie.expiresDate.map({ $0 > .now }) ?? true else { continue }
            budget -= cookie.value.utf8.count + cookie.name.utf8.count + cookie.domain.utf8.count + cookie.path.utf8.count + 100
            if budget < 0 { break }
            result.append(Cookie(cookie))
        }
        return result
    }

    static func origin(_ url: URL) -> String? {
        guard HTTPPolicy.allowed(url), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if url.port != (scheme == "https" ? 443 : 80) { components.port = url.port }
        return components.string
    }

    mutating func update(_ values: [String: String], origin: String, profile: UUID) -> Bool {
        guard values.count <= 1024, let data = try? JSONEncoder().encode(values), data.count <= 96 * 1024 else { return false }
        var origins = storage[profile] ?? [:]
        guard (origins[origin] ?? [:]) != values else { return false }
        origins[origin] = values.isEmpty ? nil : values
        guard origins.count <= 128, let data = try? JSONEncoder().encode(origins), data.count <= 384 * 1024 else { return false }
        storage[profile] = origins.isEmpty ? nil : origins
        return true
    }

    static func makeScript(_ json: String, generation: UInt64, hosts: String) -> String {
        "(" + source + ")(" + [json, String(generation), hosts].map(BundledScript.literal).joined(separator: ",") + ");"
    }

    private static let source = BundledScript.text("SiteStorage")
}
