// Host checks for the platform-neutral core rules, compiled from the real sources by
// scripts/host-swift-check.py. Arguments: seed (hex) and fuzz case count.
import Foundation
import Core
import CGuard

/// Deterministic generator (SplitMix64) so every failure can be replayed from its seed.
struct Random {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { range.lowerBound + Int(next() % UInt64(range.count)) }
    mutating func pick<T>(_ values: [T]) -> T { values[int(0...values.count - 1)] }
    mutating func chance(_ percent: Int) -> Bool { int(0...99) < percent }
}

var failures = 0
func check(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String) {
    if !condition() {
        failures += 1
        if failures <= 25 { print("FAIL: " + message()) }
    }
}
func valid(_ name: String) -> Bool { (try? PathPolicy.filename(name)) != nil }

@main
struct HostChecks {
    static func main() {
        let arguments = CommandLine.arguments
        let seed = arguments.count > 1 ? UInt64(arguments[1].dropFirst(2), radix: 16) ?? 1 : 0x5EED_2026_1205
        let cases = arguments.count > 2 ? Int(arguments[2]) ?? 50_000 : 50_000
        print("HOST_CHECKS seed=0x" + String(seed, radix: 16) + " cases=\(cases)")
        namingExamples()
        namingFuzz(seed: seed, cases: cases)
        topLevelFuzz(seed: seed &+ 1, cases: cases / 10)
        timeTextChecks(seed: seed &+ 2, cases: cases)
        sequenceChecks()
        ShieldChecks.run(seed: seed &+ 7, cases: cases)
        PlaybackChecks.run(seed: seed &+ 8, cases: cases)
        ExplorerChecks.run(seed: seed &+ 9, cases: cases)
        ListingChecks.run(seed: seed &+ 14, cases: cases)
        BrowserChecks.run(seed: seed &+ 10, cases: cases)
        StageChecks.run(seed: seed &+ 11, cases: cases)
        FrameChecks.run(seed: seed &+ 12, cases: cases)
        ExportChecks.run(seed: seed &+ 13, cases: cases)
        print(failures == 0 ? "HOST_CHECKS passed" : "HOST_CHECKS failed: \(failures) problem(s)")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: FileNaming

    static func unique(_ name: String, folder: Bool = false, style: FileNaming.Style = .number, taken: [String]) -> String? {
        let keys = Set(taken.map(FileNaming.key))
        return try? FileNaming.unique(name, folder: folder, style: style) { keys.contains(FileNaming.key($0)) }
    }
    static func namingExamples() {
        check(unique("A.txt", taken: []) == "A.txt", "free name is kept")
        check(unique("A.txt", taken: ["a.TXT"]) == "A (1).txt", "case-insensitive collision gets (1)")
        check(unique("A (2).txt", taken: ["A (2).txt"]) == "A (3).txt", "suffix counts up from the existing number")
        check(unique("A (2).txt", taken: ["A (2).txt", "A (3).txt"]) == "A (4).txt", "suffix skips taken numbers")
        check(unique("Clip.mov", style: .copy, taken: ["Clip.mov"]) == "Clip copy.mov", "first copy")
        check(unique("Clip.mov", style: .copy, taken: ["Clip.mov", "Clip copy.mov"]) == "Clip copy 2.mov", "second copy")
        check(unique("Clip copy.mov", style: .copy, taken: ["Clip copy.mov"]) == "Clip copy 2.mov", "copy of a copy")
        check(unique("Clip copy 7.mov", style: .copy, taken: ["Clip copy 7.mov"]) == "Clip copy 8.mov", "numbered copy counts up")
        check(unique("v1.2", folder: true, taken: ["v1.2"]) == "v1.2 (1)", "folders keep dots")
        check(unique("archive.tar.gz", taken: ["archive.tar.gz"]) == "archive.tar (1).gz", "last extension only")
        check(unique(".env", taken: [".env"]) == ".env (1)", "dot-file has no extension")
        check(unique("résumé.txt", taken: ["resume.txt"]) == "résumé (1).txt", "diacritics fold in the key")
        check(unique(" (3)", taken: [" (3)"]) == " (3) (1)", "a bare suffix is not stripped to nothing")
        let long = String(repeating: "é", count: 127) + ".txt" // 254 + 4 bytes > 255
        check(unique(long, taken: []) == nil, "an invalid name is rejected")
        let fits = String(repeating: "x", count: 251) + ".txt"
        let next = unique(fits, taken: [fits])
        check(next.map { $0.utf8.count <= 255 && $0.hasSuffix(" (1).txt") && valid($0) } == true, "255-byte truncation keeps the suffix: \(next ?? "nil")")
        let spaced = String(repeating: "a", count: 240) + "          " + ".txt"
        check(unique(spaced, taken: [spaced]).map { !$0.contains("  (1)") && valid($0) } == true, "truncation never leaves a trailing space")
    }
    static func randomName(_ random: inout Random) -> String {
        let alphabet: [String] = ["a", "B", "z", "0", "9", " ", ".", "-", "_", "(", ")", "é", "E", "ß", "😀", "日", "copy", " copy", " (", "1", "2)", "\u{301}", "ﬁ"]
        var name = ""
        let length = random.chance(5) ? random.int(100...200) : random.int(1...12)
        for _ in 0..<length { name += random.pick(alphabet) }
        if random.chance(60) { name += random.pick([".txt", ".JPG", ".tar.gz", ".", ".mov", ""]) }
        if random.chance(10) { name += " (\(random.int(0...99_999)))" }
        return name
    }
    static func namingFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        var produced = 0
        for _ in 0..<cases {
            let name = randomName(&random)
            let folder = random.chance(20)
            let style: FileNaming.Style = random.chance(30) ? .copy : .number
            var taken = [name]
            for _ in 0..<random.int(0...6) { taken.append(FileNaming.candidate(name, folder: folder, style: style, index: random.int(1...8))) }
            if random.chance(50) { taken.removeFirst() }
            let keys = Set(taken.map(FileNaming.key))
            guard let result = unique(name, folder: folder, style: style, taken: taken) else {
                check(!valid(name), "valid name \(name.debugDescription) found no unique name")
                continue
            }
            produced += 1
            check(valid(name), "invalid input \(name.debugDescription) was accepted")
            check(valid(result), "result \(result.debugDescription) breaks the path rules")
            check(result.utf8.count <= 255, "result is \(result.utf8.count) bytes")
            check(!keys.contains(FileNaming.key(result)), "result \(result.debugDescription) collides with a taken name")
            if style == .number, !keys.contains(FileNaming.key(name)) { check(result == name, "a free name was changed") }
            if style == .copy { check(result != name, "a copy kept the original name") }
            if !folder {
                let ext = FileNaming.split(name, folder: false).ext
                if !ext.isEmpty { check(result.hasSuffix("." + ext), "extension \(ext) lost in \(result.debugDescription)") }
            }
        }
        print("NAMING_FUZZ cases=\(cases) produced=\(produced)")
    }

    // MARK: PublicStore.topLevel

    static func referenceTopLevel(_ paths: [String]) -> [String] {
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        return unique.filter { path in !unique.contains { $0 != path && path.hasPrefix($0 + "/") } }
    }
    static func topLevelFuzz(seed: UInt64, cases: Int) {
        var random = Random(state: seed)
        let parts = ["a", "b", "ab", "a b", "A", "c.d", "é", "e\u{301}", ""]
        for _ in 0..<cases {
            var paths: [String] = []
            for _ in 0..<random.int(0...14) {
                paths.append((0..<random.int(1...4)).map { _ in random.pick(parts) }.joined(separator: "/"))
            }
            let expected = referenceTopLevel(paths), actual = PublicStoreHelpers.topLevel(paths)
            check(expected == actual, "topLevel(\(paths)) = \(actual), expected \(expected)")
        }
        // Unvalidated input must terminate.
        let odd = ["/", "/a", "a//b", "//", "", "a/", "a"]
        check(PublicStoreHelpers.topLevel(odd) == referenceTopLevel(odd), "topLevel handles slashes: \(PublicStoreHelpers.topLevel(odd))")
        let big = (0..<20_000).map { "Folder/\($0)" } + ["Folder"]
        let start = Date()
        check(PublicStoreHelpers.topLevel(big) == ["Folder"], "large selection collapses to its folder")
        check(Date().timeIntervalSince(start) < 2, "topLevel of 20,000 paths took too long")
        print("TOPLEVEL_FUZZ cases=\(cases)")
    }

    // MARK: TimeText

    static func timeTextChecks(seed: UInt64, cases: Int) {
        let examples: [(String, Double?)] = [("0", 0), ("12", 12), ("12.5", 12.5), ("12,5", 12.5), ("1:05", 65), ("1:05.5", 65.5),
                                             ("1:01:15", 3675), ("61", 61), ("1:60", nil), ("1.5:00", nil), ("-1", nil), ("1e3", nil),
                                             ("inf", nil), ("nan", nil), ("", nil), (":", nil), ("1::2", nil), ("1:2:3:4", nil), (".", nil), ("1..2", nil), (" 7 ", 7)]
        for (text, expected) in examples { check(TimeText.parse(text) == expected, "parse(\(text.debugDescription)) = \(String(describing: TimeText.parse(text)))") }
        let formats: [(Double, String)] = [(0, "0"), (5, "5"), (12.5, "12.5"), (65, "1:05"), (65.5, "1:05.5"), (3675, "1:01:15"), (36_000, "10:00:00"), (.nan, "0"), (-3, "0")]
        for (value, expected) in formats { check(TimeText.format(value) == expected, "format(\(value)) = \(TimeText.format(value))") }
        var random = Random(state: seed)
        for _ in 0..<cases {
            let value = Double(random.next() % 100_000_000) / 10   // tenths up to 1e7
            let text = TimeText.format(value)
            guard let parsed = TimeText.parse(text) else { check(false, "format(\(value)) = \(text) does not parse"); continue }
            check(abs(parsed - value) < 0.051, "round trip \(value) → \(text) → \(parsed)")
            check(TimeText.format(parsed) == text, "format is not stable for \(text)")
            let noise = (0..<random.int(0...10)).map { _ in random.pick(["1", "9", ":", ".", ",", " ", "-", "e", "x", "٣", "0"]) }.joined()
            if let any = TimeText.parse(noise) { check(any.isFinite && any >= 0 && any <= TimeText.limit, "parse(\(noise.debugDescription)) = \(any)") }
        }
        print("TIMETEXT_FUZZ cases=\(cases)")
    }

    // MARK: FolderSequence

    static func sequenceChecks() {
        var sequence = FolderSequence()
        let start = Date(timeIntervalSince1970: 1_000)
        var opened = false
        for (offset, name) in FolderSequence.code.enumerated() { opened = sequence.tap(name, now: start.addingTimeInterval(Double(offset))) }
        check(opened, "the code opens the prompt")
        check(!sequence.tap("Projects", now: start.addingTimeInterval(6)), "the sequence resets after opening")
        var late = FolderSequence()
        for (offset, name) in FolderSequence.code.enumerated() { opened = late.tap(name, now: start.addingTimeInterval(Double(offset) * 13)) }
        check(!opened, "pauses over 12 seconds break the sequence")
        var noisy = FolderSequence()
        _ = noisy.tap("Downloads", now: start)
        for (offset, name) in FolderSequence.code.enumerated() { opened = noisy.tap(name, now: start.addingTimeInterval(Double(offset + 1))) }
        check(opened, "a stray earlier tap does not block the code")
    }
}
