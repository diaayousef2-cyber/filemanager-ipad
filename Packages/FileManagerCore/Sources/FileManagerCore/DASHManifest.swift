import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// One piece of a stream to fetch: an address and, optionally, a byte range of it.
public struct StreamPiece: Codable, Hashable, Sendable {
    public var url: URL
    public var range: HLSByteRange?
    /// Seconds of media, when the manifest says.
    public var duration: Double?
    public init(url: URL, range: HLSByteRange? = nil, duration: Double? = nil) { self.url = url; self.range = range; self.duration = duration }
}

/// A representation (one encoding of one track) of an MPEG-DASH presentation.
public struct DASHRepresentation: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case video, audio, text }
    /// Unique in the presentation: period, adaptation set and representation.
    public var id: String
    public var period: Int
    public var kind: Kind
    public var bandwidth: Int64
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    public var codecs: String?
    public var mimeType: String?
    public var language: String?
    public var label: String?
    public var main: Bool
    /// The key system protecting it, if any.
    public var drm: String?
}

/// The addressing of one representation in one period.
public struct DASHTrackPlan: Codable, Hashable, Sendable {
    public var initialization: StreamPiece?
    public var media: [StreamPiece]
    /// `SegmentBase`: the media pieces come from the segment index (`sidx`) in this range of `file`.
    public var index: StreamPiece?
    /// A single file without an index: fetched whole (with ranges and several connections).
    public var file: StreamPiece?
}

/// MPEG-DASH (ISO/IEC 23009-1) MPD: periods, adaptation sets and representations with their
/// segment addressing (template with number or time, timeline, list, base). Live presentations
/// give the window that is available now (at most 15 minutes).
public struct DASHPresentation: Sendable {
    public let isLive: Bool
    public let duration: Double?
    public let representations: [DASHRepresentation]
    public let periodCount: Int
    private let plans: [String: DASHTrackPlan]

    /// Pieces of one track, and of all choices together: a long film has a dozen qualities and languages.
    private static let maximumResources = 200_000, allResources = 1_000_000
    private static let maximumTick: Int64 = 1 << 52
    private static let segmentElements = ["SegmentTemplate", "SegmentList", "SegmentBase"]

    public func plan(_ id: String) -> DASHTrackPlan? { plans[id] }

    init(isLive: Bool, duration: Double?, representations: [DASHRepresentation], plans: [String: DASHTrackPlan]) {
        self.isLive = isLive; self.duration = duration; self.representations = representations; periodCount = 1; self.plans = plans
    }

    public init(data: Data, base: URL, at clock: Date = Date()) throws {
        guard HTTPPolicy.allowed(base) else { throw FMError.invalidData }
        let root = try DASHXML.parse(data)
        guard root.name == "MPD" else { throw FMError.unsupported("This address did not return a DASH manifest.") }
        let live = root.attributes["type"] == "dynamic"
        isLive = live
        let total = try? Self.duration(root.attributes["mediaPresentationDuration"])
        var periods = root.children(named: "Period")
        guard !periods.isEmpty, periods.count <= 256 else { throw FMError.invalidData }
        let starts = periods.map { (try? Self.duration($0.attributes["start"])) ?? nil }
        let durations = periods.map { (try? Self.duration($0.attributes["duration"])) ?? nil }
        var mpdBase = base
        if let first = root.children(named: "BaseURL").first, let resolved = try? StreamResource.remote(first.text.trimmingCharacters(in: .whitespacesAndNewlines), from: base) { mpdBase = resolved }
        var liveHead: Double?, depth = 0.0
        if live {
            guard let availability = root.attributes["availabilityStartTime"], let date = Self.date(availability) else {
                throw FMError.unsupported("The live DASH manifest does not give a usable broadcast clock.")
            }
            let elapsed = clock.timeIntervalSince(date)
            guard elapsed.isFinite, elapsed >= 0 else { throw FMError.unsupported("This live DASH broadcast has not started.") }
            liveHead = elapsed
            depth = min(900, ((try? Self.duration(root.attributes["timeShiftBufferDepth"])) ?? nil) ?? 300)
        }
        var representations: [DASHRepresentation] = []
        var plans: [String: DASHTrackPlan] = [:]
        var nextStart: Double? = 0
        var resources = 0
        var included = 0
        var window: Double?
        if live, let liveHead {
            // Only the period playing now.
            let current = starts.indices.last { (starts[$0] ?? ($0 == 0 ? 0 : .infinity)) <= liveHead } ?? 0
            periods = [periods[current]]
            nextStart = starts[current] ?? 0
        }
        for (index, period) in periods.enumerated() {
            let originalIndex = live ? 0 : index
            guard let start = (live ? nextStart : starts[originalIndex] ?? nextStart) else { throw FMError.invalidData }
            let next = !live && originalIndex + 1 < starts.count ? starts[originalIndex + 1] : (live ? nil : total)
            let length = (live ? nil : durations[originalIndex]) ?? next.map { $0 - start }
            nextStart = length.map { start + $0 }
            if let length, length <= 0 { continue }
            var available: ClosedRange<Double>?
            if let liveHead {
                let upper = min(liveHead - start, length ?? .infinity), lower = max(0, liveHead - start - depth)
                guard upper > lower else { throw FMError.unsupported("The live DASH window has no complete media yet.") }
                available = lower...upper
                window = upper - lower
            }
            var problems: [(kind: DASHRepresentation.Kind, error: Error)] = []
            var periodBase = mpdBase
            if let element = period.children(named: "BaseURL").first, let resolved = try? StreamResource.remote(element.text.trimmingCharacters(in: .whitespacesAndNewlines), from: mpdBase) { periodBase = resolved }
            for (setIndex, adaptation) in period.children(named: "AdaptationSet").enumerated() {
                let trick = (adaptation.children(named: "EssentialProperty") + adaptation.children(named: "SupplementalProperty")).contains {
                    $0.attributes["schemeIdUri"]?.lowercased().contains("trickmode") == true
                }
                if trick { continue }
                let main = adaptation.children(named: "Role").contains { $0.attributes["value"] == "main" }
                let label = adaptation.children(named: "Label").first?.text.trimmingCharacters(in: .whitespacesAndNewlines)
                for representation in adaptation.children(named: "Representation") {
                    guard representations.count < 4000 else { throw FMError.tooLarge }
                    let attribute: (String) -> String? = { representation.attributes[$0] ?? adaptation.attributes[$0] }
                    let mime = attribute("mimeType")?.lowercased() ?? ""
                    let codecs = attribute("codecs")
                    let lowered = codecs?.lowercased() ?? ""
                    let type = representation.attributes["contentType"] ?? adaptation.attributes["contentType"] ?? adaptation.first("ContentComponent")?.attributes["contentType"]
                    let kind: DASHRepresentation.Kind
                    if type == "text" || mime.hasPrefix("text/") || mime.contains("ttml") || lowered.hasPrefix("stpp") || lowered.hasPrefix("wvtt") { kind = .text }
                    else if type == "video" || (type == nil && (mime.hasPrefix("video/") || attribute("width") != nil || StreamCodecs.isVideo(lowered))) { kind = .video }
                    else if type == "audio" || (type == nil && (mime.hasPrefix("audio/") || attribute("audioSamplingRate") != nil || StreamCodecs.isAudio(lowered))) { kind = .audio }
                    else { continue }
                    if kind == .video, mime.hasPrefix("image/") { continue }
                    let protection = [period, adaptation, representation].flatMap { $0.children(named: "ContentProtection") }
                    let drm = protection.isEmpty ? nil : Self.keySystem(protection)
                    let rawID = representation.attributes["id"] ?? String(representations.count)
                    let id = "p\(index)-a\(setIndex)-\(rawID)"
                    let item = DASHRepresentation(
                        id: id, period: index, kind: kind,
                        bandwidth: max(0, min(Int64(representation.attributes["bandwidth"] ?? "") ?? 0, 1_000_000_000_000)),
                        width: Self.dimension(attribute("width")), height: Self.dimension(attribute("height")),
                        frameRate: attribute("frameRate").flatMap(Self.frameRate), codecs: codecs.map { String($0.prefix(200)) },
                        mimeType: mime.isEmpty ? nil : String(mime.prefix(80)), language: (attribute("lang")).map { String($0.prefix(35)) },
                        label: label.map { String($0.prefix(120)) }, main: main, drm: drm)
                    representations.append(item)
                    guard drm == nil else { continue }
                    do {
                        let plan = try Self.plan(levels: [root, period, adaptation, representation], base: periodBase, mime: mime,
                                                 bandwidth: item.bandwidth, duration: length, available: available, budget: min(Self.maximumResources, Self.allResources - resources))
                        resources += plan.media.count + 1
                        plans[id] = plan
                    } catch {
                        // One choice that cannot be read is not offered, and leaves the others.
                        representations.removeLast()
                        if kind != .text { problems.append((kind, error)) }
                    }
                }
            }
            // But a film without its picture, or without its sound, is not the film.
            if let lost = problems.first(where: { problem in !representations.contains { $0.period == index && $0.kind == problem.kind } }) { throw lost.error }
            included += 1
        }
        guard !plans.isEmpty else {
            if let protected = representations.first(where: { $0.drm != nil })?.drm {
                throw FMError.unsupported("This video is protected by \(protected) and can't be saved.")
            }
            throw FMError.unsupported("The DASH manifest has no downloadable audio or video.")
        }
        self.representations = representations
        self.plans = plans
        periodCount = included
        duration = live ? window : total ?? nextStart
    }

    /// Common DASH protection schemes by their system identifiers.
    private static func keySystem(_ elements: [DASHNode]) -> String {
        let schemes = elements.compactMap { $0.attributes["schemeIdUri"]?.lowercased() }
        if schemes.contains(where: { $0.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed") }) { return "Widevine" }
        if schemes.contains(where: { $0.contains("9a04f079-9840-4286-ab92-e65be0885f95") }) { return "PlayReady" }
        if schemes.contains(where: { $0.contains("94ce86fb-07ff-4f43-adb8-93d2fa968ca2") }) { return "FairPlay" }
        if schemes.contains(where: { $0.contains("e2719d58-a985-b3c9-781a-b030af78d30e") }) { return "ClearKey" }
        return "DRM"
    }

    // Dimensions are optional display hints. As with HLS, an invalid hint is unknown,
    // not a reason to lose the otherwise playable representation.
    static func dimension(_ raw: String?) -> Int? {
        guard let raw, let value = Int(raw), (1...16_384).contains(value) else { return nil }
        return value
    }

    private static func frameRate(_ text: String) -> Double? {
        let parts = text.split(separator: "/")
        guard let first = Double(parts.first ?? "") else { return nil }
        let value = parts.count == 2 ? first / (Double(parts[1]) ?? 1) : first
        return value.isFinite && value > 0 && value < 1000 ? value : nil
    }

    private struct Timing { let start: Int64; let duration: Int64; let index: Int64 }

    private static func plan(levels: [DASHNode], base: URL, mime: String, bandwidth: Int64, duration: Double?,
                             available: ClosedRange<Double>?, budget: Int) throws -> DASHTrackPlan {
        guard budget > 0, !levels.contains(where: { $0.attributes["xlink:href"] != nil }) else { throw FMError.invalidData }
        var remoteBase = base
        var addressing: [DASHNode] = []
        for level in levels.dropFirst(2) {
            let candidates = level.children(named: "BaseURL").map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if !candidates.isEmpty {
                guard let location = candidates.lazy.compactMap({ try? StreamResource.remote($0, from: remoteBase) }).first else { throw FMError.invalidData }
                remoteBase = location
            }
        }
        for level in levels {
            if let node = level.children.first(where: { segmentElements.contains($0.name) }) {
                if addressing.last?.name != node.name { addressing.removeAll(keepingCapacity: true) }
                addressing.append(node)
            }
        }
        var fields: [String: String] = [:]
        for node in addressing { fields.merge(node.attributes) { _, child in child } }
        let timescale = try integer(fields["timescale"], default: 1, range: 1...1_000_000_000)
        let offset = try integer(fields["presentationTimeOffset"], default: 0, range: 0...maximumTick)
        let startNumber = try integer(fields["startNumber"], default: 1, range: 0...maximumTick)
        let initial = addressing.reversed().compactMap { $0.first("Initialization") }.first
        let timeline = addressing.reversed().compactMap { $0.first("SegmentTimeline") }.first
        let directory = remoteBase.path.hasSuffix("/")

        if addressing.isEmpty || addressing.last?.name == "SegmentBase" {
            guard available == nil else { throw FMError.unsupported("The live DASH track does not expose a segment timeline or duration.") }
            guard !directory else { throw FMError.invalidData }
            var plan = DASHTrackPlan(initialization: nil, media: [])
            if let initial {
                let location = try initial.attributes["sourceURL"].map { try StreamResource.remote($0, from: remoteBase) } ?? remoteBase
                plan.initialization = StreamPiece(url: location, range: try initial.attributes["range"].map(byteRange))
            }
            if let index = fields["indexRange"] {
                let range = try byteRange(index)
                plan.index = StreamPiece(url: remoteBase, range: range)
                // Not said where the header is: it lies in front of the index.
                if plan.initialization == nil, range.offset > 0 { plan.initialization = StreamPiece(url: remoteBase, range: HLSByteRange(offset: 0, length: range.offset)) }
            } else {
                plan.file = StreamPiece(url: remoteBase, duration: duration)
                plan.initialization = nil
            }
            return plan
        }

        let fixed = try fields["duration"].map { try integer($0, default: 0, range: 1...maximumTick) }
        var list: [DASHNode] = []
        if addressing.last?.name == "SegmentList" {
            list = addressing.reversed().map { $0.children(named: "SegmentURL") }.first(where: { !$0.isEmpty }) ?? []
            guard !list.isEmpty, list.count <= budget else { throw FMError.invalidData }
        }
        let endNumber = try fields["endNumber"].map { try integer($0, default: 0, range: startNumber...maximumTick) }
        let count = !list.isEmpty ? list.count : endNumber.map { Int($0 - startNumber + 1) }
        let ticks = try available.map { window -> ClosedRange<Int64> in
            let first = (window.lowerBound * Double(timescale)).rounded(.down), last = (window.upperBound * Double(timescale)).rounded(.down)
            guard first >= 0, last <= Double(maximumTick - offset) else { throw FMError.invalidData }
            return (offset + Int64(first))...(offset + Int64(last))
        }
        let entries = try timings(timeline, fixed: fixed, count: count, scale: timescale, offset: offset, duration: duration, available: ticks, budget: budget)
        guard let first = entries.first, list.isEmpty || entries.last.map({ $0.index < Int64(list.count) }) == true else {
            throw FMError.unsupported("The DASH source does not advertise any complete media segments in this window.")
        }
        let mediaTemplate = fields["media"]
        let representationID = levels.last?.attributes["id"]
        func template(_ value: String, number: Int64, time: Int64) throws -> URL {
            try StreamResource.remote(try expand(value, representationID: representationID, bandwidth: bandwidth, number: number, time: time), from: remoteBase)
        }
        var plan = DASHTrackPlan(initialization: nil, media: [])
        if let initialization = fields["initialization"] {
            plan.initialization = StreamPiece(url: try template(initialization, number: startNumber + first.index, time: first.start))
        } else if let initial {
            let location = try initial.attributes["sourceURL"].map { try StreamResource.remote($0, from: remoteBase) } ?? remoteBase
            plan.initialization = StreamPiece(url: location, range: try initial.attributes["range"].map(byteRange))
        }
        plan.media.reserveCapacity(entries.count)
        for entry in entries {
            let seconds = Double(entry.duration) / Double(timescale)
            if list.isEmpty {
                guard let mediaTemplate else { throw FMError.invalidData }
                plan.media.append(StreamPiece(url: try template(mediaTemplate, number: startNumber + entry.index, time: entry.start), duration: seconds))
            } else {
                let item = list[Int(entry.index)].attributes
                let location = try item["media"].map { try StreamResource.remote($0, from: remoteBase) } ?? remoteBase
                plan.media.append(StreamPiece(url: location, range: try item["mediaRange"].map(byteRange), duration: seconds))
            }
        }
        return plan
    }

    private static func timings(_ timeline: DASHNode?, fixed: Int64?, count: Int?, scale: Int64, offset: Int64,
                                duration: Double?, available: ClosedRange<Int64>?, budget: Int) throws -> [Timing] {
        let length = duration.map { Int64(($0 * Double(scale)).rounded(.up)) }
        var times: [Timing] = []
        var position: Int64 = 0
        func appendRun(start: Int64, step: Int64, repeats: Int64) throws {
            guard repeats >= 0, step > 0, repeats <= (maximumTick - start) / step, position <= maximumTick - repeats else { throw FMError.tooLarge }
            var first: Int64 = 0
            var last = min(repeats, count.map { max(0, Int64($0) - position) } ?? repeats)
            if let available {
                first = max(0, (available.lowerBound - start + step - 1) / step)
                last = min(last, max(0, (available.upperBound - start) / step))
            }
            if last > first {
                guard last - first <= Int64(budget - times.count) else { throw FMError.tooLarge }
                for index in first..<last { times.append(Timing(start: start + index * step, duration: step, index: position + index)) }
            }
            position += repeats
        }
        if let timeline {
            let entries = timeline.children(named: "S")
            guard !entries.isEmpty, entries.count <= maximumResources else { throw FMError.invalidData }
            var current: Int64 = 0, previous: Int64 = -1
            for (index, entry) in entries.enumerated() {
                let specified = try entry.attributes["t"].map { try integer($0, default: 0, range: 0...maximumTick) }
                let start = specified ?? current
                // Rounding makes some packagers say a time a little before the end of the piece before.
                guard start > previous else { throw FMError.invalidData }
                let step = try integer(entry.attributes["d"], default: 0, range: 1...maximumTick)
                let repeatCount = try integer(entry.attributes["r"], default: 0, range: -1...maximumTick)
                let repeats: Int64
                if repeatCount >= 0 { repeats = repeatCount + 1 }
                else if index + 1 < entries.count, let value = entries[index + 1].attributes["t"] {
                    let stop = try integer(value, default: 0, range: 0...maximumTick)
                    guard stop > start else { throw FMError.invalidData }
                    repeats = (stop - start + step - 1) / step
                } else if index + 1 == entries.count, let count {
                    repeats = max(0, Int64(count) - position)
                } else if index + 1 == entries.count, let available {
                    repeats = max(0, (available.upperBound - start) / step)
                } else if index + 1 == entries.count, let length, length + offset > start {
                    repeats = (length + offset - start - 1) / step + 1
                } else { throw FMError.invalidData }
                try appendRun(start: start, step: step, repeats: repeats)
                current = start + repeats * step; previous = start + max(0, repeats - 1) * step
            }
            return times
        }
        let inferred = count.flatMap { number in length.flatMap { number > 0 ? $0 / Int64(number) : nil } }
        guard let step = fixed ?? inferred, step > 0 else { throw FMError.invalidData }
        guard let total = count.map(Int64.init) ?? available.map({ $0.upperBound / step }) ?? length.map({ ($0 - 1) / step + 1 }), total > 0 else {
            throw FMError.unsupported("The DASH manifest does not say how long this track is.")
        }
        try appendRun(start: 0, step: step, repeats: total)
        return times
    }

    private static func expand(_ pattern: String, representationID: String?, bandwidth: Int64, number: Int64, time: Int64) throws -> String {
        var output = ""
        var remaining = pattern[...]
        while let start = remaining.firstIndex(of: "$") {
            output += remaining[..<start]
            remaining = remaining[remaining.index(after: start)...]
            guard let end = remaining.firstIndex(of: "$") else { throw FMError.invalidData }
            let key = remaining[..<end].split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            remaining = remaining[remaining.index(after: end)...]
            if key[0].isEmpty, key.count == 1 { output += "$"; continue }
            if key[0] == "RepresentationID", key.count == 1, let representationID { output += representationID; continue }
            let value: Int64
            switch key[0] {
            case "Number": value = number
            case "Time": value = time
            case "Bandwidth": value = bandwidth
            default: throw FMError.invalidData
            }
            if key.count == 1 { output += String(value) }
            else {
                let format = key[1]
                guard let specifier = format.last, "diuoxX".contains(specifier) else { throw FMError.invalidData }
                let digits = format.dropLast()
                guard digits.isEmpty || digits.hasPrefix("0"), let width = Int(digits.isEmpty ? "0" : String(digits)), (0...20).contains(width) else { throw FMError.invalidData }
                let text = String(value, radix: specifier == "o" ? 8 : ("xX".contains(specifier) ? 16 : 10), uppercase: specifier == "X")
                output += String(repeating: "0", count: max(0, width - text.count)) + text
            }
            guard output.utf8.count <= 8192 else { throw FMError.tooLarge }
        }
        return output + remaining
    }

    static func byteRange(_ text: String) throws -> HLSByteRange {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int64(parts[0]), let end = Int64(parts[1]), start >= 0, end >= start,
              end < DownloadPolicy.maximum, end - start < StreamResource.maximumBytes else { throw FMError.invalidData }
        return HLSByteRange(offset: start, length: end - start + 1)
    }

    private static func integer(_ value: String?, default fallback: Int64, range: ClosedRange<Int64>) throws -> Int64 {
        guard let number = value.map({ Int64($0.trimmingCharacters(in: .whitespaces)) }) ?? fallback, range.contains(number) else { throw FMError.invalidData }
        return number
    }

    private static let timePattern = try! NSRegularExpression(pattern: #"^-?P(?:(\d+(?:\.\d+)?)Y)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)D)?(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$"#)
    static func date(_ value: String) -> Date? {
        guard value.utf8.count <= 64 else { return nil }
        let formatter = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            formatter.formatOptions = options
            if let date = formatter.date(from: value) { return date }
        }
        // Some packagers leave out the zone; DASH times are UTC.
        if !value.hasSuffix("Z"), !value.contains("+") { return date(value + "Z") }
        return nil
    }
    static func duration(_ value: String?) throws -> Double? {
        guard let value = value?.trimmingCharacters(in: .whitespaces) else { return nil }
        let range = NSRange(value.startIndex..., in: value)
        guard value.utf8.count <= 64, !value.hasPrefix("-"), let match = timePattern.firstMatch(in: value, range: range), match.range == range,
              value != "P", !value.hasSuffix("T") else { throw FMError.invalidData }
        let units: [Double] = [31_536_000, 2_592_000, 86_400, 3600, 60, 1]
        let seconds = units.enumerated().reduce(0.0) { sum, pair in
            let part = Range(match.range(at: pair.offset + 1), in: value).flatMap { Double(value[$0]) } ?? 0
            return sum + part * pair.element
        }
        guard seconds.isFinite, (0...31_622_400).contains(seconds) else { throw FMError.invalidData }
        return seconds
    }
}

/// Byte ranges inside a single DASH file, from its segment index box (`sidx`).
public enum SegmentIndex {
    /// Media pieces listed by the `sidx` that starts `data` (which sits at `offset` in `url`).
    public static func pieces(_ data: Data, offset: Int64, url: URL) throws -> [StreamPiece] {
        var reader = MP4ByteReader(data)
        while reader.remaining >= 8 {
            let start = reader.position
            let (type, size, header) = try reader.boxHeader()
            guard size >= header, Int64(start) + size <= Int64(data.count) else { throw FMError.invalidData }
            guard type == "sidx" else { try reader.skip(Int(size) - header); continue }
            let boxEnd = start + Int(size)
            let version = try reader.u8()
            guard version <= 1 else { throw FMError.invalidData }
            try reader.skip(3)
            _ = try reader.u32() // reference ID
            let timescale = try reader.u32()
            guard timescale > 0 else { throw FMError.invalidData }
            let first: UInt64
            if version == 0 { _ = try reader.u32(); first = UInt64(try reader.u32()) }
            else { _ = try reader.u64(); first = try reader.u64() }
            try reader.skip(2)
            let count = Int(try reader.u16())
            guard count > 0, count <= maximumReferences, reader.position <= boxEnd,
                  count <= (boxEnd - reader.position) / 12 else { throw FMError.invalidData }
            // Untrusted 64-bit fields: bounded before any arithmetic.
            guard offset >= 0, first <= UInt64(DownloadPolicy.maximum), offset <= DownloadPolicy.maximum - Int64(first) - Int64(start) - size else { throw FMError.invalidData }
            var cursor = offset + Int64(start) + size + Int64(first)
            var result: [StreamPiece] = []
            result.reserveCapacity(count)
            for _ in 0..<count {
                let reference = try reader.u32()
                let duration = try reader.u32()
                try reader.skip(4)
                guard reference & 0x8000_0000 == 0 else { throw FMError.unsupported("This DASH file uses a nested segment index.") }
                let length = Int64(reference & 0x7FFF_FFFF)
                guard length > 0, cursor <= DownloadPolicy.maximum - length else { throw FMError.invalidData }
                result.append(StreamPiece(url: url, range: HLSByteRange(offset: cursor, length: length), duration: Double(duration) / Double(timescale)))
                cursor += length
            }
            return result
        }
        throw FMError.invalidData
    }
    static let maximumReferences = 200_000
}

final class DASHNode {
    let name: String
    let attributes: [String: String]
    var children: [DASHNode] = []
    var text = ""
    init(_ name: String, _ attributes: [String: String]) { self.name = name; self.attributes = attributes }
    func first(_ name: String) -> DASHNode? { children.first(where: { $0.name == name }) }
    func children(named name: String) -> [DASHNode] { children.filter { $0.name == name } }
}

final class DASHXML: NSObject, XMLParserDelegate {
    private var root: DASHNode?
    private var stack: [DASHNode] = []
    private var count = 0
    static func parse(_ data: Data) throws -> DASHNode {
        guard !data.isEmpty, data.count <= 16 * 1_048_576 else { throw FMError.invalidData }
        let prefix = String(decoding: data.prefix(4096), as: UTF8.self)
        guard !prefix.contains("<!DOCTYPE"), !prefix.contains("<!ENTITY"), !data.contains(0) else { throw FMError.invalidData }
        let reader = DASHXML()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.stack.isEmpty, let root = reader.root else { throw FMError.unsupported("The DASH manifest could not be read.") }
        return root
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes attributeDict: [String: String]) {
        count += 1
        guard count <= 400_000, stack.count < 32, attributeDict.count <= 64,
              attributeDict.values.allSatisfy({ $0.utf8.count <= 8192 }) else { parser.abortParsing(); return }
        let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
        let node = DASHNode(local, attributeDict)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let node = stack.last, node.name == "BaseURL" || node.name == "Label" else { return }
        guard node.text.utf8.count + string.utf8.count <= 8192 else { parser.abortParsing(); return }
        node.text += string
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }
}
