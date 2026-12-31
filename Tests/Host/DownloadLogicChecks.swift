import Foundation

func logicChecks(seed: UInt64, cases: Int) throws {
    pageVideoChecks()

    // Removing with or without the file: one question at most.
    typealias Plan = RemovalPlan
    expect(Plan.decide(finished: 2, unfinished: 1, setting: .ask, careful: true) == .askFiles(2, unfinished: 1), "Both in one question")
    expect(Plan.decide(finished: 1, unfinished: 0, setting: .delete, careful: true) == .remove(files: true) && Plan.decide(finished: 1, unfinished: 0, setting: .keep, careful: true) == .remove(files: false), "No question once it is chosen")
    expect(Plan.decide(finished: 0, unfinished: 3, setting: .ask, careful: true) == .askUnfinished(3) && Plan.decide(finished: 0, unfinished: 1, setting: .delete, careful: false) == .remove(files: false), "Unfinished ones as before")
    expect(Plan.decide(finished: 0, unfinished: 0, setting: .ask, careful: true) == .remove(files: false), "Nothing to lose")
    expect((try? JSONDecoder().decode(DownloadSettings.self, from: Data("{}".utf8)))?.whenRemoving == .ask && (try? JSONDecoder().decode(DownloadSettings.self, from: Data(#"{"whenRemoving":"later"}"#.utf8)))?.whenRemoving == .ask, "Old and unknown settings ask")
    var random = Random(state: seed)

    // Dates of headers, against the calendar.
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"], months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    for _ in 0..<min(cases, 3_000) {
        let date = Date(timeIntervalSince1970: Double(random.int(0...4_000_000_000)))
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        let text = String(format: "%02d %02d:%02d:%02d", parts.day!, parts.hour!, parts.minute!, parts.second!).split(separator: " ")
        let header = "\(days[parts.weekday! - 1]), \(text[0]) \(months[parts.month! - 1]) \(parts.year!) \(text[1]) GMT"
        expect(HTTPDate.parse(header) == date, "Date \(header)")
    }
    expect(HTTPDate.parse("Sunday, 06-Nov-94 08:49:37 GMT") == Date(timeIntervalSince1970: 784_111_777), "Old date form")
    expect(HTTPDate.parse("Sun Nov  6 08:49:37 1994") == Date(timeIntervalSince1970: 784_111_777), "asctime form")
    for text in ["", "soon", "Fri, 99 Dec 2026 09:00:00 GMT", "10 Dec", "12:00:00"] { expect(HTTPDate.parse(text) == nil, "Not a date: \(text)") }
    expect(HTTPDate.wait("7") == 7 && HTTPDate.wait("-3") == 0 && HTTPDate.wait("nan") == nil && HTTPDate.wait("99999999") == 3600, "Retry-After")

    // Versions of a file.
    let date = "Fri, 11 Dec 2026 09:00:00 GMT", old = "Fri, 04 Dec 2026 09:00:00 GMT"
    func entity(_ total: Int64? = 9, _ tag: String? = nil, _ modified: String? = nil) -> RemoteEntity { .init(total: total, etag: tag, modified: modified, date: date) }
    expect(entity(9, "\"a\"").compare(entity(9, "\"a\"")) == .same, "Equal strong tags")
    expect(entity(9, "\"a\"").compare(entity(8, "\"a\"")) == .different, "Another size")
    expect(entity(9, "\"a\"").compare(entity(9, "\"b\"")) == .different, "Other tags")
    expect(entity(9, "\"a\"", old).compare(entity(9, "\"b\"", old)) == .likely, "Other tags, one date")
    expect(entity(9, "W/\"a\"").compare(entity(9, "W/\"a\"")) == .likely, "Weak tags prove little")
    expect(entity(9, nil, old).compare(entity(9, nil, old)) == .same && entity(9, nil, old).condition == old, "An old date is a validator")
    expect(entity(9, nil, date).condition == nil && entity(9, nil, date).compare(entity(9, nil, date)) == .likely, "A fresh date is not")
    expect(entity(9, nil, old).compare(entity(9, nil, date)) == .different && entity().compare(entity(nil)) == .likely, "Dates")

    // Checksums as people and servers write them.
    let md5 = "d41d8cd98f00b204e9800998ecf8427e", sha = String(repeating: "0a", count: 32)
    for text in [md5, "MD5: " + md5.uppercased(), md5 + "  file.iso", "MD5 (file.iso) = " + md5, "md5:" + md5] { expect(ChecksumClaim(text) == ChecksumClaim(algorithm: .md5, value: md5), "Checksum \(text)") }
    expect(ChecksumClaim("sha256:" + sha)?.algorithm == .sha256 && ChecksumClaim("sha1: " + md5) == nil && ChecksumClaim("hello") == nil && ChecksumClaim("") == nil, "Kinds of checksum")
    let bytes = Data((0..<32).map { UInt8($0) }).base64EncodedString()
    expect(ChecksumClaim.advertised { $0 == "Repr-Digest" ? "sha-256=:\(bytes):" : nil }?.value.hasPrefix("000102") == true, "Repr-Digest")
    expect(ChecksumClaim.advertised { $0 == "x-goog-hash" ? "crc32c=AAAAAA==, md5=\(Data(count: 16).base64EncodedString())" : nil }?.algorithm == .md5, "x-goog-hash")

    // Limits: whatever the pieces, no more passes than the rate allows, and a change counts at once.
    for _ in 0..<200 {
        let rate = Int64(random.int(10_000...50_000_000)), limiter = RateLimiter(rate: rate)
        var now = 100.0, sent = 0
        for _ in 0..<200 { let piece = random.int(1...300_000); sent += piece; now += limiter.charge(piece, now: now) }
        expect(Double(sent) <= Double(rate) * (now - 100 + 0.26) + 300_000, "Limit \(rate): \(sent) bytes in \(now - 100) s")
        expect(now - 100 <= Double(sent) / Double(rate) + 0.1, "Limit \(rate) is used up")
    }
    let limiter = RateLimiter(rate: 1_000); _ = limiter.charge(10_000, now: 5)
    limiter.change(to: 100_000, now: 5); expect(limiter.owed(now: 5) < 0.2, "A raised limit shortens the wait: \(limiter.owed(now: 5))")
    var meter = SpeedMeter()
    for second in 0..<60 { meter.add(Int64(second) * 1_000, at: Double(second) / 2) }
    expect(abs(meter.speed(at: 29.5) - 2_000) < 100 && meter.speed(at: 60) == 0 && (28...30).contains(meter.history.count), "Speed \(meter.speed(at: 29.5)) \(meter.history.count)")
    meter.add(0, at: 30); expect(meter.speed(at: 30) == 0, "A new run starts at zero")

    // Hours.
    var here = Calendar(identifier: .gregorian); here.timeZone = TimeZone(identifier: "Europe/Berlin")!
    func at(_ text: String) -> Date { let n = text.split(whereSeparator: { "- :".contains($0) }).map { Int($0)! }; return here.date(from: DateComponents(year: n[0], month: n[1], day: n[2], hour: n[3], minute: n[4]))! }
    let night = DownloadSchedule(enabled: true, start: 23 * 60, stop: 6 * 60)
    expect(night.allows(at("2026-12-23 23:30"), calendar: here) && night.allows(at("2026-12-24 05:59"), calendar: here) && !night.allows(at("2026-12-24 06:00"), calendar: here), "Over midnight")
    expect(night.change(after: at("2026-12-24 12:00"), calendar: here) == at("2026-12-24 23:00") && night.change(after: at("2026-12-24 01:00"), calendar: here) == at("2026-12-24 06:00"), "Next change")
    let sundays = DownloadSchedule(enabled: true, start: 60, stop: 420, days: [1])
    expect(sundays.change(after: at("2026-12-23 12:00"), calendar: here) == at("2026-12-27 01:00") && !sundays.allows(at("2026-12-23 02:00"), calendar: here), "One day a week")
    expect(DownloadSchedule().allows(Date()) && DownloadSchedule().change(after: Date()) == nil, "Off")
    for _ in 0..<min(cases, 2_000) {
        let rules = DownloadSchedule(enabled: true, start: random.int(-5...1500), stop: random.int(-5...1500), days: Set((0..<random.int(0...4)).map { _ in random.int(0...8) }))
        let now = Date(timeIntervalSince1970: Double(random.int(1_700_000_000...1_900_000_000)))
        guard let change = rules.change(after: now, calendar: here) else { expect(false, "No change ever: \(rules)"); continue }
        expect(change > now && rules.allows(change.addingTimeInterval(-1), calendar: here) == rules.allows(now, calendar: here), "Schedule \(rules) at \(now)")
    }
    expect(RetryPlan.delay(attempt: 0) == nil && RetryPlan.delay(attempt: 49) == nil && (1...48).allSatisfy { RetryPlan.delay(attempt: $0)! >= 10 }, "Retries")

    // Links and patterns.
    expect(LinkBatch.expand("a[08-11]b") == ["a08b", "a09b", "a10b", "a11b"] && LinkBatch.expand("[a-c]") == ["a", "b", "c"] && LinkBatch.expand("x[3-1]") == ["x3", "x2", "x1"], "Patterns")
    expect(LinkBatch.expand("[0-10:5]") == ["0", "5", "10"] && LinkBatch.expand("[1-2][a-b]") == ["1a", "1b", "2a", "2b"] && LinkBatch.expand("p[x]q[1-2]") == ["p[x]q1", "p[x]q2"], "More patterns")
    let text = "See https://a.example/x.zip, (http://b.example/y(1).mp4) and <https://c.example/z?q=1&r=2>.\nhttps://a.example/x.zip https://d.example/p[1-3].jpg"
    expect(LinkBatch.links(in: text).links.map(\.absoluteString) == ["https://a.example/x.zip", "http://b.example/y(1).mp4", "https://c.example/z?q=1&r=2", "https://d.example/p1.jpg", "https://d.example/p2.jpg", "https://d.example/p3.jpg"],
           "Links: \(LinkBatch.links(in: text).links)")
    let many = LinkBatch.links(in: "https://a.example/[1-5000].jpg"); expect(many.links.count == LinkBatch.limit && many.truncated, "Limit \(many.links.count)")
    expect(LinkBatch.url("example.com/a b.zip")?.absoluteString == "https://example.com/a%20b.zip" && LinkBatch.url("hello") == nil && LinkBatch.url("ftp://x.example/a") == nil, "Typed address")
    if let login = LinkBatch.url("https://ann:p%40ss@host.example/f").flatMap(LinkBatch.login) { expect(login.user == "ann" && login.password == "p@ss" && login.url.absoluteString == "https://host.example/f", "Login \(login)") } else { expect(false, "No login") }

    let page = """
    <html><base href="https://cdn.example/d/"><a class=x href='one.zip?a=1&amp;b=2'>First <b>file</b></a><a href=/two.pdf>Two</a><a href="#top">Top</a><img src="p.jpg" alt="a>b">
    <A HREF="https://other.example/page.html">Page</A><a href="one.zip?a=1&amp;b=2">Again</a><a href="javascript:void(0)">No</a><script>var a = "<a href='fake.zip'>";</script>
    """
    let links = LinkHarvest.links(in: page, base: URL(string: "https://example.com/list/")!)
    expect(links.map(\.url.absoluteString).prefix(4) == ["https://cdn.example/d/one.zip?a=1&b=2", "https://cdn.example/two.pdf", "https://cdn.example/d/p.jpg", "https://other.example/page.html"], "Harvest \(links.map(\.url))")
    expect(links.first?.title == "First file" && links.filter(\.isFile).count >= 3, "Titles")
    let renewed = LinkHarvest.renewed(URL(string: "https://cdn.example/d/one.zip?a=0")!, in: page, base: URL(string: "https://example.com/")!)
    expect(renewed?.query == "a=1&b=2", "Renewed \(renewed?.absoluteString ?? "-")")
    let pieces = ["<a href=", "\"", "'", ">", "<", "x.zip", "&amp", ";", "</a>", "<img src", "=", " ", "é", "https://"]
    for _ in 0..<min(cases, 4_000) {
        let junk = (0..<random.int(0...30)).map { _ in random.pick(pieces) }.joined()
        _ = LinkHarvest.links(in: junk, base: URL(string: "https://example.com/")!); _ = LinkBatch.links(in: junk + " [1-3]"); _ = ChecksumClaim(junk); _ = ServedName.parse("filename=" + junk); _ = HTTPDate.parse(junk)
    }

    // Names servers give.
    for (header, name) in [("attachment; filename=\"a b.zip\"", "a b.zip"), ("attachment; filename=plain.pdf; size=3", "plain.pdf"), ("attachment; filename*=UTF-8''Gr%C3%B6%C3%9Fe.pdf; filename=\"x.pdf\"", "Größe.pdf"),
                           ("filename=\"Gr%C3%B6%C3%9Fe.pdf\"", "Größe.pdf"), ("attachment; filename=\"GrÃ¶Ã\u{9F}e.pdf\"", "Größe.pdf"), ("inline; FileName=\"a\\\"b;c.txt\"", "a\"b;c.txt"), ("attachment; filename=100%.txt", "100%.txt"),
                           ("attachment; filename*=iso-8859-1'en'%A3.txt", "£.txt")] { expect(ServedName.parse(header) == name, "Name \(header): \(ServedName.parse(header) ?? "-")") }
    expect(ServedName.parse("attachment") == nil && ServedName.parse("") == nil && ServedName.parse("attachment; filename=\"\"") == nil, "No name")

    // Folders.
    let rules = [DownloadRule(site: "https://www.Films.example/a", extensions: [".MP4, mkv"], folder: "Films"), DownloadRule(extensions: ["zip"], folder: "Zips")].compactMap(\.sanitized)
    expect(rules.map(\.site) == ["films.example", ""] && rules[0].extensions == ["mp4", "mkv"], "Rules tidied")
    expect(DownloadRule.folder(rules, hosts: ["cdn.films.example"], name: "a.MP4") == "Films" && DownloadRule.folder(rules, hosts: ["notfilms.example"], name: "a.mp4") == nil && DownloadRule.folder(rules, hosts: [nil], name: "b.zip") == "Zips", "Rules match")
    expect(DownloadRule(site: "", extensions: [], folder: "X").sanitized == nil && DownloadRule(site: "a.example", folder: "../up").sanitized == nil, "Useless rules")
    expect(["a.mp4", "b.IPA", "c.zip", "d.pdf", "e", "f.xyz", "g.txt"].map { DownloadCategory(name: $0) } == [.video, .app, .archive, .document, .other, .other, .document], "Categories")

    // Sharing work between connections.
    for _ in 0..<min(cases, 20_000) {
        let count = random.int(1...300)
        var map = BlockMap(total: Int64(count) * BlockMap.size)
        for _ in 0..<random.int(0...count) { map.insert(random.int(0...count - 1)) }
        let from = random.int(0...count), to = random.int(from...count)
        expect(map.count(in: from..<to) == (from..<to).count { map.contains($0) }, "Counting blocks")
        var regions: [RegionPlanner.Region] = [], rates: [Double] = []
        for _ in 0..<random.int(0...6) {
            guard let (region, shrinks) = RegionPlanner.next(map: map, active: regions, rates: rates, starts: (0..<random.int(0...3)).map { _ in random.int(0...count) }) else { break }
            if let shrinks { expect(region.cursor > regions[shrinks].cursor && region.end == regions[shrinks].end, "A shared run keeps its block"); regions[shrinks].end = region.cursor }
            expect(region.remaining > 0 && (region.cursor..<region.end).allSatisfy { !map.contains($0) }, "A run is missing blocks only")
            expect(regions.allSatisfy { $0.end <= region.cursor || region.end <= $0.cursor }, "Runs do not overlap")
            regions.append(region); rates.append(random.pick([0, 1, 10, 1_000]))
        }
    }
    var fast = BlockMap(total: 100 * BlockMap.size); fast.insert(0)
    let split = RegionPlanner.next(map: fast, active: [.init(cursor: 1, end: 60), .init(cursor: 60, end: 100)], rates: [1, 9])
    expect(split?.shrinks == 0 && (split?.region.cursor ?? 0) < 20, "A slow connection keeps little: \(String(describing: split))")

    // Records of the version before still open; new fields survive; secrets stay out of open files.
    let earlier = #"{"id":"5B2E0E52-6B7E-4E0C-9C0B-0D9E4D3B9A11","created":700000000,"source":"https:\/\/example.com\/a.zip","kind":"file","mediaIntent":false,"name":"a.zip","record":false,"paused":true,"expired":false,"changed":false,"webFallback":false,"replan":false,"file":{"url":"https:\/\/example.com\/a.zip","total":3145728,"ranges":true,"etag":"\"x\"","blocks":{"count":3,"bits":"BQAAAAAAAAA="},"sequential":0,"name":"a.zip"}}"#
    let record = try JSONDecoder().decode(DownloadRecord.self, from: Data(earlier.utf8))
    expect(record.file?.done == 2 * BlockMap.size && record.place == 700_000_000 && record.priority == nil, "Earlier record")
    var state = FileCheckpoint(url: URL(string: "https://example.com/a")!, name: "a")
    state.total = 3 * BlockMap.size; state.blocks = BlockMap(total: 3 * BlockMap.size); state.blocks?.insert(0)
    state.tails = [0: 5, 1: 100, 2: Int(BlockMap.size), 9: 7]; state.tidyTails()
    expect(state.tails == [1: 100] && state.saved == BlockMap.size + 100, "Parts of blocks \(String(describing: state.tails))")
    let copy = try JSONDecoder().decode(FileCheckpoint.self, from: JSONEncoder().encode(state)); expect(copy.tails == state.tails, "Parts survive")
}

/// Which files of a page are one video in several sizes.
private func pageVideoChecks() {
    func item(_ address: String, _ height: Int? = nil, group: String? = nil, size: Int64? = nil, priority: Int = 0) -> PageMediaItem {
        PageMediaItem(url: URL(string: "https://cdn1.example.com" + address)!, kind: .video, height: height, size: size, group: group, priority: priority)
    }
    for (path, height) in [("/v/clip_720p.mp4", 720), ("/v/1080/clip.mp4", 1080), ("/clip-1920x1080.mp4", 1080), ("/a/480P_600K_77.mp4", 480), ("/clip.mp4", nil), ("/2024/1080news.mp4", nil), ("/v/12345.mp4", nil), ("/x360/a.mp4", nil), ("/movie.2160p.web.mp4", 2160)] as [(String, Int?)] {
        expect(PageVideoFiles.grouped([item(path)])[0].files[0].height == height, "Height of \(path): \(PageVideoFiles.grouped([item(path)])[0].files[0].height ?? 0)")
    }
    let named = PageVideoFiles.grouped([item("/a_360p.mp4"), item("/b_720p.mp4"), item("/a_1080p.mp4"), item("/a_720p.mp4"), item("/c.mp4")])
    expect(named.map { $0.files.map { $0.height ?? 0 } } == [[1080, 720, 360], [720], [0]], "By name: \(named.map { $0.files.map(\.url.path) })")
    let listed = PageVideoFiles.grouped([item("/1", 480, group: "g"), item("/2", 1080, group: "g"), item("/3", group: "g"), item("/4", 720, group: "h"), item("/5", 720, group: "h")])
    expect(listed.map(\.files.count).sorted() == [1, 1, 1, 2], "By list: \(listed.map { $0.files.map(\.url.path) })")
    expect(named[0].pick(maximumHeight: 720).height == 720 && named[0].pick(maximumHeight: nil).height == 1080 && named[0].pick(maximumHeight: 200).height == 360, "Picking a size")
    var found = PageFindings(); found.media = [item("/ad.mp4", size: 9_000), item("/film_480p.mp4", priority: 8), item("/film_720p.mp4", priority: 8)]
    expect(found.bestFiles?.files.first?.height == 720, "The player's own file")
    expect(found.match(URL(string: "https://old.example/film_480p.mp4?token=1")!, stream: false)?.height == nil && found.match(URL(string: "https://old.example/film_480p.mp4?token=1")!, stream: false)?.url.path == "/film_480p.mp4", "Its new address")
    expect(found.match(URL(string: "https://old.example/other.mp4")!, stream: false) == nil, "Not just any file")
    // An advertisement before the video, and the video again after a restart.
    var state = CaptureState()
    let short = state.group(duration: 15, live: false), long = state.group(duration: 600.2, live: false)
    expect(state.group(duration: 599.8, live: false) == long && short != long && state.main == nil, "Videos of a player")
    let header = MediaSegmenter.Piece.header(.init(container: .webm, width: 1920, height: 1080, video: true, audio: false), Data(count: 10))
    for (group, end) in [(short, 15.0), (long, 300.0)] {
        guard let slot = try? state.slot(group: group, sound: false) else { return expect(false, "Slot") }
        _ = state.slots[slot].track.add(header); _ = state.slots[slot].track.add(.segment(Data(count: 100), start: 0, end: end))
    }
    expect(state.main == long && abs((state.fraction ?? 0) - 0.5) < 0.01 && state.gaps.count == 1 && state.bytes == 220, "The longest is meant: \(state.gaps)")
}
