// Used by Tests/Host/check-short-loops.py: turns every clip of a folder into its repeated file.
#if SHORT_LOOP_PROBE
import Foundation
enum FMError: Error { case invalidData, tooLarge, unsupported(String) }
enum DownloadPolicy { static let maximum: Int64 = 1 << 40 }
/// probe <clips folder> <lengths> <pcm folder> <output folder> <passes>: what each clip becomes.
@main struct Main {
 /// Damaged clips give a refusal or a file that can be read to its end, never a crash.
 static func fuzz(_ folder: String, cases: Int) throws {
  var state: UInt64 = 0x5eed2026, built = 0
  func random(_ n: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(n)) }
  for f in try FileManager.default.contentsOfDirectory(atPath: folder).sorted() {
   let clean = try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(f))
   if clean.isEmpty {
    // Empty input is a normal rejected clip, not a zero modulus in the corruption generator.
    precondition((try? RepeatMovie.make(clean, expectedDuration: 1.7, maximumRepeats: 3)) == nil)
    continue
   }
   guard clean.count < 400_000 else { continue }
   // Where the structure is, not the pictures: the index of an MP4, the head and block headers of a WebM.
   let index = clean.range(of: Data("moov".utf8))?.lowerBound ?? 0
   for n in 0..<cases {
    var d = clean
    if n % 5 == 0 { d = Data(d.prefix(random(d.count))) }
    else { for _ in 0...random(4) { let at = random(3) == 0 ? random(d.count) : min(d.count - 1, index + random(max(1, min(12_000, d.count - index)))); d[at] = random(2) == 0 ? UInt8(random(256)) : [0, 1, 0x7F, 0x80, 0xFF][random(5)] } }
    // (Damaged streams and fragments go through the muxer first.)
    guard let m = try? RepeatMovie.make(RepeatMovie.plainMovie(d)?.data ?? d, expectedDuration: 1.7, maximumRepeats: 3, omitAudio: n % 2 == 0) else { continue }
    built += 1
    precondition(m.duration > 0 && m.repeats >= 2)
    var b = Data(count: 4096)
    for at in [0, m.length / 2, m.length - 5] { _ = b.withUnsafeMutableBytes { m.read(offset: at, into: $0.bindMemory(to: UInt8.self).baseAddress!, count: 4096) } }
   }
  }
  // Every read, however it is cut, gives the same bytes (times that change with every pass included).
  let sample = try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent("vp9.webm"))
  let m = try RepeatMovie.make(sample, expectedDuration: 1.708, maximumRepeats: 5)
  var whole = Data(count: Int(m.length)); _ = whole.withUnsafeMutableBytes { m.read(offset: 0, into: $0.bindMemory(to: UInt8.self).baseAddress!, count: Int(m.length)) }
  for _ in 0..<20_000 {
   let at = random(whole.count), n = 1 + random(random(2) == 0 ? 24 : 9000); var b = Data(count: n)
   let got = b.withUnsafeMutableBytes { m.read(offset: UInt64(at), into: $0.bindMemory(to: UInt8.self).baseAddress!, count: n) }
   precondition(got == min(n, whole.count - at) && b.prefix(got) == whole[at..<(at + got)])
  }
  print("FUZZ \(cases) damaged copies of each clip, \(built) still playable; 20000 cut reads agree")
 }
 static func main() throws {
 if CommandLine.arguments[1] == "--fuzz" { return try fuzz(CommandLine.arguments[2], cases: Int(CommandLine.arguments[3])!) }
 let a = CommandLine.arguments, dir = URL(fileURLWithPath: a[1]), out = URL(fileURLWithPath: a[4]), passes = Int(a[5])!
 for f in try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() {
  let raw = try Data(contentsOf: dir.appendingPathComponent(f)), plain = RepeatMovie.plainMovie(raw), d = plain?.data ?? raw
  guard var secs = (try? String(contentsOf: URL(fileURLWithPath: a[2]).appendingPathComponent(f + ".txt"), encoding: .utf8)).flatMap({ Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { continue }
  if let plain { secs = plain.duration }
  var pcm: RepeatMovie.PCM?
  if let raw = try? Data(contentsOf: URL(fileURLWithPath: a[3]).appendingPathComponent(f + ".pcm")), !raw.isEmpty {
   // As ShortLoopAudio: the whole file's length, silence where there is no sound.
   let want = Int((secs * 48000).rounded(.up)) * 2
   pcm = .init(bytes: raw.count >= want ? raw.prefix(want).withUnsafeBytes { Data($0) } : raw + Data(count: want - raw.count), rate: 48000, channels: 1)
  }
  let start = Date()
  let mkv = f.hasSuffix(".webm") || f.hasSuffix(".mkv")
  let movie = (try? RepeatMovie.make(d, expectedDuration: secs, maximumRepeats: passes)) ?? (mkv ? nil : pcm.flatMap { try? RepeatMovie.make(d, expectedDuration: secs, maximumRepeats: passes, replacingAudio: $0) })
  let muted = try? RepeatMovie.make(d, expectedDuration: secs, maximumRepeats: passes, omitAudio: true)
  guard let movie else { print("REFUSED", f, "muted:", muted != nil); continue }
  var bytes = Data(count: Int(movie.length))
  _ = bytes.withUnsafeMutableBytes { movie.read(offset: 0, into: $0.bindMemory(to: UInt8.self).baseAddress!, count: Int(movie.length)) }
  try bytes.write(to: out.appendingPathComponent(f))
  print("OK", f, "file", secs, "pass", movie.duration, "x\(movie.repeats)", "header", movie.header.count, "muted:", muted?.duration ?? -1, String(format: "%.1f ms", Date().timeIntervalSince(start) * 1000))
 }
}}
#endif
