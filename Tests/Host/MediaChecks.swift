import Foundation

@main struct MediaChecks {
    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count >= 4, arguments[1] == "mux" { try mux(arguments); return }
        exit(0)
    }

    static func mux(_ arguments: [String]) throws {
        let source = URL(fileURLWithPath: arguments[2])
        let regions = arguments.count > 4 ? arguments[4].split(separator: ",").compactMap { Int64($0) } : []
        let begun = Date()
        let muxer = MP4Muxer(inputs: [.init { TSSampleSource(try FileByteSource(url: source), discontinuities: regions) }])
        print(try muxer.prepare())
        let prepared = Date()
        _ = FileManager.default.createFile(atPath: arguments[3], contents: nil)
        let output = try FileHandle(forWritingTo: URL(fileURLWithPath: arguments[3]))
        let reader = try muxer.reader()
        while true { let piece = try reader.read(4 << 20); if piece.isEmpty { break }; try output.write(contentsOf: piece) }
        print("prepare \(prepared.timeIntervalSince(begun))s, write \(Date().timeIntervalSince(prepared))s")
    }
}
