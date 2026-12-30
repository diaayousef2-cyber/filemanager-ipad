#if STANDALONE_REPEAT_CHECKS
import Foundation
enum FMError: Error { case invalidData }
@main struct Main {
 static func main() throws {
   let root=URL(fileURLWithPath:CommandLine.arguments[1])
   let input=try Data(contentsOf:root.appendingPathComponent("clip-loop-2s.mp4"))
   let movie=try RepeatMovie.build(input, expectedDuration:2, maximumRepeats:20)
   var expected=movie.header
   for _ in 0..<movie.repeats { expected.append(movie.payload) }
   precondition(expected.count == movie.length)
   var seed: UInt64 = 0x5eed20261221
   func rnd() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1; return seed }
   for _ in 0..<50000 {
       let offset=Int(rnd() % (movie.length+1)), count=Int(rnd()%8192)+1
       var b=Data(count:count)
       let n=b.withUnsafeMutableBytes { movie.read(offset:UInt64(offset),into:$0.bindMemory(to:UInt8.self).baseAddress!,count:count) }
       precondition(n == min(count,expected.count-offset))
       precondition(b.prefix(n)==expected[offset..<(offset+n)])
   }
   for _ in 0..<10000 {
       var mutated=input
       for _ in 0..<Int(rnd()%4+1) { mutated[Int(rnd()%UInt64(mutated.count))] ^= UInt8(truncatingIfNeeded:rnd()>>32) }
       _=try? RepeatMovie.build(mutated, expectedDuration:2,maximumRepeats:2)
   }
   for n in 0..<input.count { precondition((try? RepeatMovie.build(Data(input.prefix(n)), expectedDuration:2,maximumRepeats:2)) == nil) }
   let fallback=try Data(contentsOf:root.appendingPathComponent("clip-loop-fallback.mp4"))
   precondition((try? RepeatMovie.build(fallback,expectedDuration:2,maximumRepeats:5)) == nil)
   let muted = try RepeatMovie.build(fallback,expectedDuration:2,maximumRepeats:20,omitAudio:true)
   precondition(muted.omitsAudio)
   var mutedOutput=muted.header; for _ in 0..<muted.repeats { mutedOutput.append(muted.payload) }
   try mutedOutput.write(to:URL(fileURLWithPath:CommandLine.arguments[3]))
   let hevc = try Data(contentsOf: root.appendingPathComponent("clip-loop-hevc-vfr.mp4"))
   let vfr = try RepeatMovie.build(hevc, expectedDuration: 2, maximumRepeats: 20, omitAudio: true)
   precondition(vfr.omitsAudio && abs(vfr.duration - 1.986953) < 0.0000001)
   var vfrOutput = vfr.header; for _ in 0..<vfr.repeats { vfrOutput.append(vfr.payload) }
   try vfrOutput.write(to: URL(fileURLWithPath: CommandLine.arguments[4]))
   // A generated movie with a real, aligned unmuted track. Emit it for independent FFmpeg
   // packet/clock and decoded-sample verification; keep the source and decoder untouched.
   if CommandLine.arguments.count >= 7 {
       let source = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[5]))
       let movie = try RepeatMovie.build(source, expectedDuration: 2, maximumRepeats: 3)
       precondition(!movie.omitsAudio && movie.repeats == 3)
       var output = movie.header
       for _ in 0..<movie.repeats { output.append(movie.payload) }
       try output.write(to: URL(fileURLWithPath: CommandLine.arguments[6]))
   }
   if CommandLine.arguments.count >= 9 {
       let timed = try Data(contentsOf: root.appendingPathComponent("clip-loop-hevc-17.mp4"))
       let silent = try RepeatMovie.build(timed, expectedDuration: 1.7, maximumRepeats: 20, omitAudio: true)
       precondition(silent.omitsAudio && silent.duration == 1.7)
       let audio = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[7]))
       let pcm = RepeatMovie.PCM(bytes: audio, rate: 48000, channels: 1)!
       let audible = try RepeatMovie.build(timed, expectedDuration: 1.7, maximumRepeats: 20, replacingAudio: pcm)
       precondition(!audible.omitsAudio && audible.duration == 1.7)
       var output = audible.header
       for _ in 0..<audible.repeats { output.append(audible.payload) }
       try output.write(to: URL(fileURLWithPath: CommandLine.arguments[8]))
   }
   // The actual muted VFR app source retained decoded PCM, unlike the
   // earlier video-only parity check. A fractional video period has a
   // fractional audio sample count; expose a bounded, real repeated MP4
   // for independent packet/frame/sample and cumulative-clock checks.
   if CommandLine.arguments.count == 13 {
       let audio = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[9]))
       guard let rate = Int(CommandLine.arguments[10]), let channels = Int(CommandLine.arguments[11]),
             let pcm = RepeatMovie.PCM(bytes: audio, rate: rate, channels: channels) else { throw FMError.invalidData }
       let movie = try RepeatMovie.build(hevc, expectedDuration: 2, maximumRepeats: 20, replacingAudio: pcm)
       precondition(!movie.omitsAudio && movie.repeats == 20 && abs(movie.duration - 1.986953) < 0.0000001)
       var output = movie.header
       for _ in 0..<movie.repeats { output.append(movie.payload) }
       try output.write(to: URL(fileURLWithPath: CommandLine.arguments[12]))
   }
   let large=try RepeatMovie.build(input,expectedDuration:2)
   print("50000 virtual reads, 10000 mutated movies, \(input.count) truncations, audio edit rejection passed; \(large.repeats) passes / \(large.header.count) index bytes / \(large.payload.count) compressed payload bytes")
   try expected.write(to:URL(fileURLWithPath:CommandLine.arguments[2]))
 }
}


#endif
