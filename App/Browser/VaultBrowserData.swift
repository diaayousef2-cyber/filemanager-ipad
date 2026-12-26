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
    /// Websites that wrote their storage since the library was opened, by profile and origin. Not saved.
    private var fresh: [UUID: Set<String>] = [:]
    // Exact serialized costs of origins, computed once after decode and once per changed origin.
    // Never written; replacing identical localStorage used to encode and scan the entire profile.
    private var costs: [UUID: [String: Int]] = [:]
    /// What tells a new sign-in from a counter: which cookies and stored values there are, and what the cookies hold that
    /// only a server sets.
    struct Marks: Equatable {
        fileprivate var cookies: [UUID: Set<[String]>], storage: [UUID: [String: Set<String>]]
    }
    var marks: Marks {
        Marks(cookies: cookies.mapValues { Set($0.map { [$0.domain, $0.path, $0.name, $0.httpOnly ? $0.value : ""] }) },
              storage: storage.mapValues { $0.mapValues { Set($0.keys) } })
    }
    static let originLimit = 128, profileBytes = 384 * 1024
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


    /// What the cookies of one profile may take: all profiles together stay well inside what one document may hold.
    static func cookieBudget(profiles: Int) -> Int { min(1_048_576, max(128 * 1024, 4 * 1_048_576 / max(1, profiles))) }
    static func snapshot(_ cookies: [HTTPCookie], budget: Int = 128 * 1024) -> [Cookie] {
        var budget = budget
        var result: [Cookie] = []
        for cookie in cookies.sorted(by: { ($0.domain, $0.path, $0.name) < ($1.domain, $1.path, $1.name) }) {
            guard cookie.expiresDate.map({ $0 > .now }) ?? true else { continue }
            let cost = cookie.value.utf8.count + cookie.name.utf8.count + cookie.domain.utf8.count + cookie.path.utf8.count + 100
            // One that does not fit any more must not cost the sign-ins of every website after it.
            guard cost <= budget else { continue }
            budget -= cost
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

    /// `visited`: hosts of the profile's history, asked for only when room has to be made.
    mutating func update(_ values: [String: String], origin: String, profile: UUID, visited: () -> Set<String> = { [] }) -> Bool {
        var origins = storage[profile] ?? [:]
        guard values.count <= 1024, (origins[origin] ?? [:]) != values else { return false }
        let encoder = JSONEncoder()
        // Reject oversized input before building a second large Data buffer.
        var rawBytes = 0
        for (key, value) in values {
            guard key.utf8.count <= 96 * 1024 - rawBytes else { return false }; rawBytes += key.utf8.count
            guard value.utf8.count <= 96 * 1024 - rawBytes else { return false }; rawBytes += value.utf8.count
        }
        guard let data = try? encoder.encode(values), data.count <= 96 * 1024 else { return false }
        var sizes = costs[profile] ?? [:]
        // File values are JSON: control characters can occupy six bytes, not one. Include the encoded
        // origin key, colon and item separator; the fixed brace charge is conservatively two bytes.
        func keyCost(_ key: String) -> Int { ((try? encoder.encode(key).count) ?? Self.profileBytes) + 2 }
        for (key, value) in origins where sizes[key] == nil && key != origin {
            sizes[key] = keyCost(key) + ((try? encoder.encode(value).count) ?? Self.profileBytes)
        }
        origins[origin] = values.isEmpty ? nil : values
        sizes[origin] = values.isEmpty ? nil : keyCost(origin) + data.count
        var bytes = sizes.values.reduce(2, +)
        if origins.count > Self.originLimit || bytes > Self.profileBytes {
            let hosts = visited(), recent = fresh[profile] ?? []
            func own(_ origin: String) -> Bool { URL(string: origin)?.host.map { hosts.contains($0.lowercased()) } ?? false }
            let spare = origins.keys.filter { $0 != origin && !recent.contains($0) }.map { (own($0), $0) }.sorted { $0.0 != $1.0 ? !$0.0 : $0.1 < $1.1 }
            for (_, old) in spare where origins.count > Self.originLimit || bytes > Self.profileBytes {
                origins[old] = nil; bytes -= sizes.removeValue(forKey: old) ?? 0
            }
        }
        guard origins.count <= Self.originLimit, bytes <= Self.profileBytes else { return false }
        if values.isEmpty { fresh[profile]?.remove(origin) } else { fresh[profile, default: []].insert(origin) }
        if fresh[profile]?.isEmpty == true { fresh[profile] = nil }
        costs[profile] = sizes.isEmpty ? nil : sizes
        storage[profile] = origins.isEmpty ? nil : origins
        return true
    }

    /// Called when the person clears a site's saved data or closes its profile. Forget those names
    /// immediately; a deleted origin must not keep old freshness or budget entries until lock.
    mutating func storageRemoved(in profile: UUID) {
        guard let current = storage[profile], !current.isEmpty else {
            fresh[profile] = nil; costs[profile] = nil; return
        }
        fresh[profile]?.formIntersection(current.keys)
        if let prior = costs[profile] { costs[profile] = prior.filter { current[$0.key] != nil } }
    }

    static func makeScript(_ json: String, generation: UInt64, hosts: String) -> String {
        "(" + source + ")(" + [json, String(generation), hosts].map(BundledScript.literal).joined(separator: ",") + ");"
    }

    private static let source = BundledScript.text("SiteStorage")
}
