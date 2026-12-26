import Foundation
import FileManagerCore

/// How a download reads in the list: one place for its words.
extension DownloadItem {
    /// "1.2 GB of 4 GB", "about 800 MB" where the server gives no sizes.
    var amount: String {
        guard let total, total > 0, state != .completed else { return Format.bytes(received) }
        return Format.bytes(received) + " of " + (estimated ? "about " : "") + Format.bytes(total)
    }

    /// The line under the name.
    var status: String {
        if let checking, state == .preparing || state == .downloading {
            return "Rechecking source · " + Format.bytes(checking.offset) + " of " + Format.bytes(checking.span)
        }
        switch state {
        case .queued:
            switch wait {
            case .until(let date)?: return "Starts " + Self.moment(date) + (received > 0 ? " · " + amount : "")
            case .retry(let date, let reason)?: return "Tries again " + Self.moment(date) + (reason.isEmpty ? "" : " · " + reason)
            case nil: return "Waiting" + (received > 0 ? " · " + amount : "")
            }
        case .preparing: return detail ?? "Connecting…"
        case .downloading:
            if live { return "Recording · " + Format.bytes(received) }
            var parts = [received > 0 || total != nil ? amount : "Connecting…"]
            if speed > 1 { parts.append(Format.rate(speed)) }
            if let remaining { parts.append(Format.interval(remaining) + "\u{00A0}left") }
            return parts.joined(separator: " · ")
        case .waitingForNetwork: return "Waiting for the network · " + amount
        case .waitingForWiFi: return "Waiting for Wi-Fi · " + amount
        case .finishing: return detail ?? "Saving…"
        case .paused: return "Paused · " + amount
        case .failed(let message): return message
        case .expired:
            if wantsLogin { return "This server asks for a user name and password." }
            return received > 0 ? "The link ran out. A new one continues from " + Format.bytes(received) + "." : "The link no longer works."
        case .changed: return detail ?? "The file changed on the server. Restart to download the new version."
        case .completed:
            var parts = [Format.bytes(received)]
            if let folder = folderName, !folder.isEmpty { parts.append("in " + (folder as NSString).lastPathComponent) }
            if let verified { parts.append(verified + " checked") }
            if let detail { parts.append(detail) }
            return parts.joined(separator: " · ")
        }
    }

    static func moment(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let wait = date.timeIntervalSince(now)
        if wait < 3_600 { return "in " + Format.interval(max(1, wait)) }
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "at " + time }
        if let next = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: next) { return "tomorrow at " + time }
        return date.formatted(.dateTime.weekday(.wide).hour().minute())
    }
}

/// The parts of the list a person can look at.
enum DownloadFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All", active = "Active", finished = "Finished", problems = "Problems"
    var id: Self { self }
}
enum DownloadSort: String, CaseIterable, Identifiable, Sendable {
    case newest = "Newest First", name = "Name", size = "Largest First"
    var id: Self { self }
}

/// Which rows the list shows, in sections. Reads only what changes rarely, never progress.
@MainActor struct DownloadListing {
    var running: [DownloadEntry] = [], waiting: [DownloadEntry] = [], stopped: [DownloadEntry] = [], finished: [DownloadEntry] = []
    var isEmpty: Bool { running.isEmpty && waiting.isEmpty && stopped.isEmpty && finished.isEmpty }
    var all: [DownloadEntry] { running + waiting + stopped + finished }

    init(_ entries: [DownloadEntry], privately: Bool, filter: DownloadFilter = .all, category: DownloadCategory? = nil, query: String = "", sort: DownloadSort = .newest) {
        let words = query.trimmingCharacters(in: .whitespaces)
        for entry in entries where entry.isPrivate == privately {
            guard category == nil || entry.category == category, words.isEmpty || entry.name.localizedStandardContains(words) || entry.site.localizedStandardContains(words) else { continue }
            switch entry.phase {
            case .running where filter == .all || filter == .active: running.append(entry)
            case .queued where filter == .all || filter == .active: waiting.append(entry)
            case .stopped where filter == .all || (filter == .problems ? entry.needsAttention : filter == .active && !entry.needsAttention): stopped.append(entry)
            case .finished where filter == .all || filter == .finished: finished.append(entry)
            default: break
            }
        }
        switch sort {
        case .newest: break // The center keeps them this way.
        case .name: finished.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .size: finished.sort { ($0.item.received, $1.name) > ($1.item.received, $0.name) }
        }
    }
}
