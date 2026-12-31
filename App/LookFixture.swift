#if DEBUG
import AVFoundation
import UIKit
import FileManagerCore

/// A library worth looking at, drawn on the spot, for the pictures of the screen tours. Compiled out of the app itself.
enum LookFixture {
    static var wanted: Bool { ProcessInfo.processInfo.arguments.contains("--look-ui-fixture") }

    @MainActor static func prepare(_ model: AppModel) async throws {
        let store = model.publicStore
        for (folder, parent) in [("Holiday 2026", "Pictures"), ("Screenshots", "Pictures"), ("Films", ""), ("Music", ""), ("Invoices", "Documents"), ("Empty folder", ""), ("House renovation, plans and permits", "Projects"), ("Archive", "")] {
            try await store.createFolder(folder, in: parent)
        }
        var made: [(path: String, seed: Int, tall: Bool)] = []
        for index in 1...18 { made.append(("Pictures/Holiday 2026/IMG_\(1040 + index).jpg", index, index % 3 == 0)) }
        for index in 1...7 { made.append(("Pictures/Landscape \(index).jpg", index + 20, index % 2 == 0)) }
        for index in 1...4 { made.append(("Projects/House renovation, plans and permits/Room \(index).jpg", index + 40, false)) }
        made.append(("Documents/Passport scan with a very long file name that does not fit.jpg", 51, false))
        made.append(("Pictures/Screenshots/Screenshot.jpg", 52, true))
        let root = store.root, all = made
        try await BackgroundWork.run {
            for picture in all { try draw(picture.seed, tall: picture.tall).write(to: root.appendingPathComponent(picture.path)) }
            for index in 1...3 { try pdf("Invoice \(2030 + index)", tint: index).write(to: root.appendingPathComponent("Documents/Invoices/Invoice \(2030 + index).pdf")) }
            try pdf("Building permit", tint: 5).write(to: root.appendingPathComponent("Projects/House renovation, plans and permits/Building permit.pdf"))
            for (name, text) in [("Documents/Notes.txt", "Ideas for the new kitchen\n\n1. Wider window\n2. Oak shelves"), ("Documents/Reading list.md", "# Reading list\n\n- One\n- Two"), ("Projects/index.html", "<h1>Hello</h1>"),
                                 ("Projects/Budget.csv", "Item,Cost\nPaint,120\nFloor,2300")] {
                try Data(text.utf8).write(to: root.appendingPathComponent(name))
            }
            for index in 1...4 { try sound(Double(index) * 90 + 200, seconds: 2 + Double(index)).write(to: root.appendingPathComponent("Music/Evening song \(index).wav")) }
            try Data(count: 2_400_000).write(to: root.appendingPathComponent("Archive/Old website.zip"))
            try Data(count: 1_100_000).write(to: root.appendingPathComponent("Downloads/Printer driver.zip"))
            try pdf("Manual", tint: 2).write(to: root.appendingPathComponent("Downloads/Camera manual.pdf"))
            try draw(60, tall: false).write(to: root.appendingPathComponent("Downloads/Wallpaper.jpg"))
        }
        for index in 1...3 {
            try await WorkspaceDebugFixture.copyPreparedVideo(root.appendingPathComponent("Films/Clip \(index).mp4"), tint: index)
        }
        try await WorkspaceDebugFixture.copyPreparedVideo(root.appendingPathComponent("Pictures/Holiday 2026/Beach walk.mp4"), tint: 2)
        if ProcessInfo.processInfo.arguments.contains("--kinds-ui-fixture") { try await everyKind(store) }
        for index in 1...3 {
            let path = "Archive/Old \(index).jpg"
            try draw(70 + index, tall: false).write(to: root.appendingPathComponent(path))
            _ = try await store.moveToTrash([path])
        }
        func rows(_ folder: String) async throws -> [ExplorerEntry] { try await store.list(folder).map { AppModel.entry($0) } }
        let holiday = try await rows("Pictures/Holiday 2026"), films = try await rows("Films"), landscapes = try await rows("Pictures").filter { !$0.folder }
        // Two folders with a picture chosen for them, one at the top.
        for (folder, picture) in [("Archive", landscapes.dropFirst(2).first), ("Pictures/Holiday 2026", holiday.first)] {
            guard let path = picture?.publicPath, let identity = PublicFileIdentity.read(root.appendingPathComponent(path)) else { continue }
            try await store.setAnnotation(folder, value: ItemAnnotation(folderArtwork: AlbumCover(source: PlaylistReference(path: path, identity: identity))))
        }
        model.createAlbum("Best of summer", parent: nil, adding: Array(holiday.prefix(9)))
        model.createAlbum("Film evening", parent: nil, adding: films)
        let nested = model.createAlbum("Wallpapers", parent: nil, adding: landscapes)
        model.createAlbum("Mountains", parent: nested, adding: Array(landscapes.prefix(3)))
        model.createAlbum("Not filled yet", parent: nil)
        var rules = SmartRules(); rules.kinds = [FileKind.image.rawValue]
        model.createAlbum("New pictures", parent: nil, rules: rules)
        await model.refresh()
        let args = ProcessInfo.processInfo.arguments
        let busy = args.contains("--look-ui-busy")
        if busy || args.contains("--look-ui-operations") { seedOperations(model) }
        if busy { seedDownloads(model) }
    }

    /// One file for every viewer, and some whose names say nothing, in Projects/Every kind.
    @MainActor private static func everyKind(_ store: PublicStore) async throws {
        try await store.createFolder("Every kind", in: "Projects")
        let folder = store.root.appendingPathComponent("Projects/Every kind")
        try await BackgroundWork.run {
            let page = CGRect(x: 0, y: 0, width: 595, height: 842)
            let book = UIGraphicsPDFRenderer(bounds: page).pdfData { context in
                for number in 1...6 { context.beginPage(); ("Page \(number)" as NSString).draw(at: CGPoint(x: 48, y: 48), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 34)]) }
            }
            try book.write(to: folder.appendingPathComponent("Book.pdf")); try book.write(to: folder.appendingPathComponent("Scan.dat"))
            for (name, text) in [("Note.txt", "A made-up note."), ("Page.html", "<h1>Hello</h1><p>A page.</p>"), ("Letter.rtfd.unknown", "Nobody knows this kind."),
                                 ("Long.log", String(repeating: "A line of a very long log, one of many.\n", count: 260_000))] {
                try Data(text.utf8).write(to: folder.appendingPathComponent(name))
            }
            try draw(33, tall: false).write(to: folder.appendingPathComponent("Photo.jpg"))
            try sound(330, seconds: 6).write(to: folder.appendingPathComponent("Song.wav"))
        }
        try await WorkspaceDebugFixture.copyPreparedVideo(folder.appendingPathComponent("Film.mp4"), tint: 1)
        _ = try await store.compressPublication(["Projects/Every kind/Note.txt", "Projects/Every kind/Page.html"], in: "Projects/Every kind", name: "Pack.zip")
    }

    /// Both Operations fixtures have the same running copy and failed compression.
    @MainActor private static func seedOperations(_ model: AppModel) {
        model.startJob("Copying 48 items to Archive", symbol: "doc.on.doc") { job in
            for step in 0..<480 {
                job.step("IMG_\(1041 + step / 10).jpg", done: step / 10, of: 48)
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        model.startJob("Compressing 3 items", symbol: "archivebox", weight: .light) { job in
            job.fail("Old website.zip", FMError.unsupported("The file is open in another app."))
        }
    }

    /// The mixed busy tour also gets real fixture-server downloads and their completion toasts.
    @MainActor private static func seedDownloads(_ model: AppModel) {
        for (name, size) in [("Mountain film 4K.mp4", 80_000_000), ("Field recordings.zip", 36_000_000), ("Map of the coast.pdf", 12_000_000)] {
            guard let url = URL(string: "http://127.0.0.1:8765/dl/file?size=\(size)&slow=350000&key=look\(size)&name=" + (name.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed) ?? "file")) else { continue }
            var request = DownloadRequest(url: url)
            request.title = name; request.nameHint = name; request.fixedName = true
            model.downloads.enqueue(request)
        }
    }

    // MARK: Drawn files

    /// A made-up landscape: sky, sun and ranges of hills in the colors of its number.
    private static func draw(_ seed: Int, tall: Bool) throws -> Data {
        let size = tall ? CGSize(width: 900, height: 1200) : CGSize(width: 1200, height: 900), format = UIGraphicsImageRendererFormat()
        format.scale = 1; format.opaque = true
        var random = SeededNumbers(state: UInt64(seed) &* 7919 &+ 13)
        let hue = CGFloat((seed * 47) % 100) / 100, warm = seed % 4 != 0
        let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { drawing in
            let context = drawing.cgContext, space = CGColorSpaceCreateDeviceRGB()
            let top = UIColor(hue: hue, saturation: 0.65, brightness: warm ? 0.62 : 0.35, alpha: 1), low = UIColor(hue: (hue + (warm ? 0.12 : 0.05)).truncatingRemainder(dividingBy: 1), saturation: 0.42, brightness: 1, alpha: 1)
            if let sky = CGGradient(colorsSpace: space, colors: [top.cgColor, low.cgColor] as CFArray, locations: [0, 1]) {
                context.drawLinearGradient(sky, start: .zero, end: CGPoint(x: 0, y: size.height * 0.75), options: .drawsAfterEndLocation)
            }
            let radius = CGFloat.random(in: 50...110, using: &random), sun = CGPoint(x: .random(in: 0.2...0.8, using: &random) * size.width, y: .random(in: 0.18...0.42, using: &random) * size.height)
            for ring in 0..<4 {
                UIColor(white: 1, alpha: ring == 3 ? 0.95 : 0.12).setFill()
                let r = radius * (ring == 3 ? 1 : 2.6 - CGFloat(ring) * 0.5)
                context.fillEllipse(in: CGRect(x: sun.x - r, y: sun.y - r, width: r * 2, height: r * 2))
            }
            for range in 0..<4 {
                let base = size.height * (0.5 + CGFloat(range) * 0.13), rise = size.height * (0.2 - CGFloat(range) * 0.035), phase = CGFloat.random(in: 0...6, using: &random)
                let path = UIBezierPath(); path.move(to: CGPoint(x: 0, y: size.height))
                for step in 0...60 {
                    let x = CGFloat(step) / 60
                    let y = base - rise * (0.5 + 0.32 * sin(x * 7 + phase) + 0.18 * sin(x * 17 + phase * 2))
                    path.addLine(to: CGPoint(x: x * size.width, y: y))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height)); path.close()
                UIColor(hue: (hue + 0.04 * CGFloat(range)).truncatingRemainder(dividingBy: 1), saturation: 0.5 + 0.08 * CGFloat(range), brightness: 0.62 - 0.14 * CGFloat(range), alpha: 1).setFill()
                path.fill()
            }
        }
        return data
    }
    private static func pdf(_ title: String, tint: Int) throws -> Data {
        let page = CGRect(x: 0, y: 0, width: 595, height: 842)
        return UIGraphicsPDFRenderer(bounds: page).pdfData { context in
            context.beginPage()
            UIColor(hue: CGFloat(tint) * 0.17, saturation: 0.6, brightness: 0.7, alpha: 1).setFill(); UIRectFill(CGRect(x: 0, y: 0, width: 595, height: 130))
            (title as NSString).draw(at: CGPoint(x: 48, y: 48), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 34), .foregroundColor: UIColor.white])
            UIColor(white: 0.82, alpha: 1).setFill()
            for line in 0..<22 { UIRectFill(CGRect(x: 48, y: 180 + CGFloat(line) * 27, width: line % 5 == 4 ? 260 : 499, height: 9)) }
        }
    }
    private static func sound(_ pitch: Double, seconds: Double) -> Data {
        let rate = 8_000, count = Int(seconds * Double(rate))
        var data = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        add(UInt32(36 + count * 2)); data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8)); add(UInt32(count * 2))
        for index in 0..<count { add(Int16(9_000 * sin(Double(index) * pitch * 2 * .pi / Double(rate)) * (0.4 + 0.6 * abs(sin(Double(index) / 1_800))))) }
        return data
    }
    private struct SeededNumbers: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 { state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return state ^ (state >> 31) }
    }
}
#endif
