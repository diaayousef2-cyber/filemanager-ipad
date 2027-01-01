import Foundation
import FileManagerCore

/// A response that is not a success.
struct HTTPStatusError: LocalizedError {
    let status: Int
    let retryAfter: Double?
    /// The server asks for a name and password (HTTP sign-in, not a web page's own).
    var wantsLogin = false
    var errorDescription: String? {
        switch status {
        case 401 where wantsLogin: return "This server asks for a user name and password."
        case 401, 403: return "The server refused the download (HTTP \(status)). The link may have expired: open the page again and refresh the link."
        case 404, 410: return "The file is no longer at this address (HTTP \(status)). Open the page again and refresh the link."
        case 416: return "The server could not continue where the download stopped (HTTP 416)."
        case 429: return "The server asked to slow down (HTTP 429). The download will continue shortly."
        case 500...599: return "The server has a problem of its own (HTTP \(status))."
        default: return "The server answered HTTP \(status)."
        }
    }
}

enum TransferInterruption: Error, Equatable {
    /// The body ended before it was complete.
    case shortBody
    /// Ask again at once in another way: nothing is wrong with the network.
    case again
}

/// How to react to a failed request.
enum TransferProblem: Equatable {
    /// Try again after a pause (a dropped connection, a busy server).
    case transient(retryAfter: Double?)
    /// No network: wait for it, without counting an attempt.
    case offline
    /// The server limits connections: use fewer and wait.
    case throttled(retryAfter: Double?)
    /// The address stopped working (a signed link that expired, a moved file).
    case expired
    /// Nothing will help.
    case fatal

    static func classify(_ error: Error) -> TransferProblem {
        if error is CancellationError { return .fatal }
        if let status = error as? HTTPStatusError {
            switch status.status {
            case 429, 509: return .throttled(retryAfter: status.retryAfter)
            case 503: return status.retryAfter != nil ? .throttled(retryAfter: status.retryAfter) : .transient(retryAfter: nil)
            case 408, 421, 425, 500, 502, 504, 520...530, 598, 599: return .transient(retryAfter: status.retryAfter)
            case 401, 403, 404, 410: return .expired
            default: return .fatal
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .callIsActive: return .offline
            case .networkConnectionLost, .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed,
                 .cannotLoadFromNetwork, .resourceUnavailable, .badServerResponse, .cannotParseResponse, .zeroByteResource,
                 .backgroundSessionWasDisconnected, .httpTooManyRedirects, .unknown:
                return NetworkMonitor.shared.online ? .transient(retryAfter: nil) : .offline
            default: return .fatal
            }
        }
        #if canImport(Darwin)
        // ECONNABORTED and ENOTCONN come when the app returns after iPadOS has closed its connections.
        if let posix = error as? POSIXError, [.ECONNRESET, .ECONNABORTED, .ENOTCONN, .ECONNREFUSED, .ETIMEDOUT, .ENETDOWN, .ENETUNREACH, .EHOSTUNREACH, .EPIPE].contains(posix.code) {
            return NetworkMonitor.shared.online ? .transient(retryAfter: nil) : .offline
        }
        #endif
        // Something touched a file of the download while it was being saved: a moment later it holds still.
        if error is TransferInterruption || error is StreamBodyEmpty || error is StreamAnswerMismatch || error as? FMError == .conflict { return .transient(retryAfter: nil) }
        return .fatal
    }

    /// The device has no room left: the bytes so far are safe, and trying again now is pointless.
    static func isStorageFull(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError, cocoa.code == .fileWriteOutOfSpace { return true }
        if let posix = error as? POSIXError, posix.code == .ENOSPC { return true }
        #if canImport(Darwin)
        if let posix = error as? POSIXError, posix.code == .EDQUOT { return true }
        #endif
        if error is StorageFull { return true }
        guard let inner = (error as NSError).userInfo[NSUnderlyingErrorKey] as? Error else { return false }
        return isStorageFull(inner)
    }
}

/// Not enough room for a download, found before or while writing.
struct StorageFull: LocalizedError {
    var needed: Int64?
    var errorDescription: String? {
        "The iPad’s storage is full" + (needed.map { ": this download needs \(Format.bytes($0)) more" } ?? "")
            + ". Free some storage, then resume. What was downloaded is kept."
    }
}

/// Pauses between attempts of one connection: short after a drop, then 1, 2, 4… 30 seconds. Waiting for the
/// network is free.
struct RetryClock {
    private(set) var failures = 0
    /// "Offline" answers while the device has a usable path (a captive portal, a VPN going up):
    /// waited out with growing pauses, never in a tight loop.
    private var stale = 0
    let limit: Int
    /// Attempts of one connection before the download itself gives up for now. (The checks lower it.)
    nonisolated(unsafe) static var usual = 9
    init(limit: Int = RetryClock.usual) { self.limit = limit }
    mutating func reset() { failures = 0; stale = 0 }
    static func pause(_ failure: Int) -> Double { failure <= 1 ? 0.25 : min(30, pow(2, Double(min(failure, 8) - 2))) }
    /// Waits before the next attempt, or returns false when attempts are used up.
    mutating func wait(for problem: TransferProblem) async throws -> Bool {
        switch problem {
        case .fatal, .expired: return false
        case .offline:
            let usable = NetworkMonitor.shared.online
            await NetworkMonitor.shared.waitUntilOnline()
            try Task.checkCancellation()
            if usable {
                stale += 1
                try await Task.sleep(for: .seconds(min(30, pow(2, Double(min(stale, 6) - 1)))))
            } else { stale = 0 }
            return true
        case .transient(let after), .throttled(let after):
            failures += 1
            guard failures <= limit else { return false }
            let delay = min(120, max(after ?? 0, Self.pause(failures) * Double.random(in: 0.75...1.25)))
            try await Task.sleep(for: .seconds(delay))
            if !NetworkMonitor.shared.online { await NetworkMonitor.shared.waitUntilOnline() }
            return true
        }
    }
}
