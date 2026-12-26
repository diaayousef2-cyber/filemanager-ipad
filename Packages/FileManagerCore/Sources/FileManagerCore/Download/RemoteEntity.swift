import Foundation

/// Which version of a remote file an answer belongs to, as far as the server says. Bytes of two versions
/// must never end up in one file, and bytes of the same version should never be fetched twice.
public struct RemoteEntity: Codable, Equatable, Sendable {
    public var total: Int64?
    public var etag: String?
    public var modified: String?
    /// The server's clock when it said so (its `Date`).
    public var date: String?

    public init(total: Int64? = nil, etag: String? = nil, modified: String? = nil, date: String? = nil) {
        self.total = total; self.etag = etag; self.modified = modified; self.date = date
    }

    public enum Match: Equatable, Sendable {
        /// The same bytes, by a validator made for that.
        case same
        /// Nothing speaks against it, but the bytes should be compared before old ones are reused.
        case likely
        case different
    }

    /// The date, if the file had not been touched for a minute when the server answered: only then does an
    /// equal date mean equal bytes (RFC 9110, 8.8.2.2).
    var strongModified: String? {
        guard let modified, let changed = HTTPDate.parse(modified), let date, let said = HTTPDate.parse(date), said.timeIntervalSince(changed) >= 60 else { return nil }
        return modified
    }
    /// What `If-Range` may say: the rest of this version, or the whole of the new one.
    public var condition: String? { DownloadPolicy.strongETag(etag) ?? strongModified }

    private var opaqueTag: String? {
        guard let etag, etag.utf8.count <= 1024 else { return nil }
        return etag.hasPrefix("W/") ? String(etag.dropFirst(2)) : etag
    }

    /// Whether `answer` describes the same version as this one.
    public func compare(_ answer: RemoteEntity) -> Match {
        if let total, let other = answer.total, total != other { return .different }
        let dates = modified.flatMap { mine in answer.modified.map { mine == $0 } }
        if let mine = opaqueTag, let other = answer.opaqueTag {
            if mine == other { return DownloadPolicy.strongETag(etag) != nil && DownloadPolicy.strongETag(answer.etag) != nil ? .same : .likely }
            // Servers behind one address often make up tags of their own for the same file; its date tells.
            return dates == true ? .likely : .different
        }
        switch dates {
        case true?: return strongModified != nil ? .same : .likely
        case false?: return .different
        case nil: return .likely
        }
    }
}

/// The dates of HTTP headers ("Fri, 04 Dec 2026 09:00:00 GMT", and the two old forms).
public enum HTTPDate {
    private static let months = ["jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6, "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12]

    public static func parse(_ text: String) -> Date? {
        guard text.utf8.count <= 64 else { return nil }
        var day: Int?, month: Int?, year: Int?, clock: [Int]?
        for part in text.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "-" }) {
            if part.contains(":") {
                let fields = part.split(separator: ":").compactMap { Int($0) }
                guard fields.count == 3, clock == nil else { return nil }
                clock = fields
            } else if let number = Int(part) {
                if day == nil { day = number } else if year == nil { year = number } else { return nil }
            } else if month == nil, part.count == 3, let found = months[part.lowercased()] { month = found }
        }
        guard let day, let month, var year, let clock, (1...31).contains(day), (0...23).contains(clock[0]), (0...59).contains(clock[1]), (0...60).contains(clock[2]) else { return nil }
        if year < 100 { year += year < 70 ? 2000 : 1900 }
        guard (1970...9999).contains(year) else { return nil }
        // Days since 1970 of a Gregorian date, without a calendar.
        let shifted = month <= 2 ? year - 1 : year, era = shifted / 400, yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
        return Date(timeIntervalSince1970: Double(days * 86_400 + clock[0] * 3600 + clock[1] * 60 + clock[2]))
    }

    /// Seconds a server asks to wait: a number or a date.
    public static func wait(_ value: String?, now: Date = Date()) -> Double? {
        guard let value = value?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Double(value) { return seconds.isFinite ? max(0, min(seconds, 3600)) : nil }
        return parse(value).map { max(0, min($0.timeIntervalSince(now), 3600)) }
    }
}

/// What an address answers before anything is downloaded.
public struct RemoteFile: Equatable, Sendable {
    /// Where redirects ended.
    public var address: URL
    public var name: String
    public var mime: String?
    public var size: Int64?
    /// Byte ranges work, so the download can stop and go on, over several connections.
    public var resumable: Bool
    public var entity: RemoteEntity
    public var checksum: ChecksumClaim?
    public var kind: BrowserMediaKind
    /// A web page: there may be a video on it, but it is not a file to keep.
    public var isPage: Bool

    /// `suggested` is the name the system read from the headers.
    public init(url: URL, status: Int, mime: String?, length: Int64?, suggested: String?, header: (String) -> String?) {
        address = url
        let type = mime?.lowercased()
        self.mime = type
        let identity = ["", "identity"].contains((header("Content-Encoding") ?? "").lowercased())
        if status == 206 {
            size = header("Content-Range").flatMap(DownloadPolicy.resourceLength(contentRange:)); resumable = size != nil && identity
        } else {
            size = identity ? length.flatMap { $0 >= 0 && $0 <= DownloadPolicy.maximum ? $0 : nil } : nil
            resumable = false
        }
        entity = RemoteEntity(total: size, etag: header("ETag"), modified: header("Last-Modified"), date: header("Date"))
        checksum = ChecksumClaim.advertised(header)
        let byType = BrowserMediaKind.from(mime: type)
        kind = byType == .other ? BrowserMediaKind.from(url: url) : byType
        let disposition = header("Content-Disposition"), named = ServedName.parse(disposition) != nil
        isPage = ["text/html", "application/xhtml+xml"].contains(type ?? "") && !named
        let supplied = ServedName.name(disposition: disposition, suggested: suggested) ?? url.lastPathComponent
        name = DownloadPolicy.filename(supplied == "/" ? (url.host ?? "") : supplied, mime: type)
    }
}
