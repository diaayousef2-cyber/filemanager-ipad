import CryptoKit
import Foundation
import WebKit
import FileManagerCore

extension BrowserShield {
    // MARK: Updates

    struct UpdateResult: Sendable {
        var states: [String: ShieldListState] = [:]
        var failures: [String] = []
    }

    /// Downloads the enabled lists that have a source URL, with their `!#include` sublists; keeps each copy
    /// only when it is valid and differs from what is already in use (one write per changed list).
    func update(_ settings: ShieldSettings, only: Set<String>? = nil) async -> UpdateResult {
        guard !updating else { return UpdateResult() }
        updating = true
        defer { updating = false }
        var result = UpdateResult()
        let folder = directory.appendingPathComponent("Lists", isDirectory: true)
        let client = BoundedHTTPClient(cookies: [])
        defer { client.close() }
        for list in lists(settings) where settings.isEnabled(list) && only?.contains(list.id) ?? true {
            guard let url = list.url, HTTPPolicy.allowed(url) else { continue }
            do {
                let (text, version) = try await Self.download(url, client: client)
                let encoded = Data(text.utf8)
                let sha = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
                let current = volatile ? (volatileSources[list.id]?.sha ?? list.bundledSHA) : (settings.lists[list.id]?.sha256 ?? list.bundledSHA)
                var state = settings.lists[list.id] ?? ShieldListState()
                if sha != current {
                    if volatile { volatileSources[list.id] = Source(id: list.id, file: nil, text: text, sha: sha, group: list.group) }
                    else {
                        try await BackgroundWork.run {
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try encoded.write(to: folder.appendingPathComponent(list.id + ".txt"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                        }
                    }
                    state.sha256 = sha; state.version = version; state.bytes = encoded.count
                }
                state.updated = Date()
                result.states[list.id] = state
            } catch {
                result.failures.append(list.title)
            }
        }
        return result
    }

    /// One list with its sublists inlined (same server, same folder; a sublist that fails is left out, as
    /// uBlock Origin does). The result matches what the bundling script produces.
    static func download(_ url: URL, client: BoundedHTTPClient) async throws -> (String, String) {
        let (data, response) = try await client.fetch(URLRequest(url: url), maximum: 16 * 1_048_576)
        guard response.statusCode == 200 else { throw FMError.unsupported("The server returned HTTP \(response.statusCode).") }
        var (text, version) = try validate(data)
        let names = ShieldListIncludes.names(in: text)
        guard !names.isEmpty else { return (text, version) }
        var included: [String: String] = [:], budget = 24 * 1_048_576 - text.utf8.count
        for name in names where budget > 0 {
            guard let sublist = URL(string: name, relativeTo: url)?.absoluteURL, sublist.host == url.host, HTTPPolicy.allowed(sublist),
                  let (part, reply) = try? await client.fetch(URLRequest(url: sublist), maximum: min(budget, 16 * 1_048_576)), reply.statusCode == 200 else { continue }
            let body = String(decoding: part, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            guard !body.prefix(512).lowercased().contains("<html") else { continue }
            budget -= part.count
            included[name] = body
        }
        text = ShieldListIncludes.inline(text) { included[$0] }
        return (text, version)
    }

    /// Checks a downloaded list: UTF-8 text with enough filter lines (or sublists), not a web page.
    nonisolated static func validate(_ data: Data) throws -> (String, String) {
        let text = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        let start = text.prefix(512).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !start.hasPrefix("<!doctype"), !start.hasPrefix("<html") else { throw FMError.unsupported("That address returned a web page, not a filter list.") }
        var rules = 0, includes = 0, version = ""
        for line in text.split(separator: "\n", maxSplits: 400_000, omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("!") {
                if version.isEmpty, let colon = trimmed.firstIndex(of: ":"),
                   ["! version", "! last modified", "!last modified", "! updated"].contains(where: { trimmed.lowercased().hasPrefix($0) }) {
                    version = String(trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces).prefix(60))
                }
                if trimmed.hasPrefix("!#include ") { includes += 1 }
                continue
            }
            if !trimmed.isEmpty, !trimmed.hasPrefix("[") { rules += 1 }
        }
        guard rules >= 20 || includes > 0 else { throw FMError.unsupported("That address does not contain a filter list.") }
        return (text, version.isEmpty ? Date().formatted(date: .abbreviated, time: .omitted) : version)
    }

    /// Downloads and checks a list from a URL the person entered. Returns its entry and state.
    func addCustomList(_ url: URL) async throws -> (ShieldCustomList, ShieldListState) {
        guard HTTPPolicy.allowed(url) else { throw FMError.unsupported("Enter an HTTP or HTTPS address.") }
        let client = BoundedHTTPClient(cookies: [])
        defer { client.close() }
        let (text, version) = try await Self.download(url, client: client)
        var title = url.host ?? "Custom list"
        for line in text.split(separator: "\n").prefix(60) where line.lowercased().hasPrefix("! title:") {
            title = String(line.dropFirst(8).trimmingCharacters(in: .whitespaces).prefix(60)); break
        }
        let list = ShieldCustomList(id: "custom-" + UUID().uuidString.prefix(8).lowercased(), title: title, url: url)
        let encoded = Data(text.utf8)
        let sha = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        if volatile { volatileSources[list.id] = Source(id: list.id, file: nil, text: text, sha: sha, group: .ads) }
        else {
            let folder = directory.appendingPathComponent("Lists", isDirectory: true)
            try await BackgroundWork.run {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try encoded.write(to: folder.appendingPathComponent(list.id + ".txt"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
        let state = ShieldListState(enabled: true, updated: Date(), version: version, sha256: sha, bytes: encoded.count)
        return (list, state)
    }

    /// Deletes a downloaded copy (custom list removed, or a bundled list reset to its snapshot).
    func discardDownload(_ id: String) {
        if volatile { volatileSources[id] = nil; return }
        guard (try? PathPolicy.filename(id + ".txt")) != nil else { return }
        let file = directory.appendingPathComponent("Lists", isDirectory: true).appendingPathComponent(id + ".txt")
        try? FileManager.default.removeItem(at: file)
    }

    /// What "My Filters" text compiles to, without touching WebKit (for the editor).
    nonisolated static func check(myFilters text: String) -> ShieldStatistics {
        var options = ShieldFilterCompiler.Options()
        options.emitContentRules = false
        return ShieldFilterCompiler.compile([ShieldFilterSource(id: "my-filters", text: text)], options: options).statistics
    }
}
