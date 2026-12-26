import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// The first words of a Word, PowerPoint, Excel or OpenDocument file, for a picture of its first page where the
/// file brings none.
public enum OfficeText {
    /// Where the text of the first page lies, by the file's extension.
    public static func part(for ext: String) -> String? {
        switch ext.lowercased() {
        case "docx", "docm", "dotx", "dotm": "word/document.xml"
        case "pptx", "pptm", "ppsx", "potx": "ppt/slides/slide1.xml"
        case "xlsx", "xlsm", "xltx": "xl/worksheets/sheet1.xml"
        case "odt", "ods", "odp", "ott", "otp", "ots": "content.xml"
        default: nil
        }
    }
    public static let sharedStrings = "xl/sharedStrings.xml"
    /// Pictures programs put into the file themselves, the largest first.
    public static let pictures = ["preview.jpg", "quicklook/thumbnail.jpg", "docprops/thumbnail.jpeg", "docprops/thumbnail.jpg", "docprops/thumbnail.png",
                                  "thumbnails/thumbnail.png", "preview-web.jpg", "preview-micro.jpg"]
    /// Files that may hold one of them.
    public static func readable(_ ext: String) -> Bool { part(for: ext) != nil || ["pages", "numbers", "key"].contains(ext.lowercased()) }

    /// Up to `limit` lines: paragraphs, or the rows of a table with tabs between their cells. Data that ends in the
    /// middle gives what came before.
    public static func lines(_ xml: Data, shared: [String] = [], limit: Int = 60) -> [String] {
        guard limit > 0 else { return [] }
        let reader = Reader(shared: shared, limit: limit, strings: false)
        reader.read(xml)
        return reader.lines
    }
    /// The texts the cells of an Excel file refer to by number.
    public static func strings(_ xml: Data, limit: Int = 20_000) -> [String] {
        guard limit > 0 else { return [] }
        let reader = Reader(shared: [], limit: limit, strings: true)
        reader.read(xml)
        return reader.lines
    }

    private final class Reader: NSObject, XMLParserDelegate {
        private let shared: [String], limit: Int, strings: Bool
        private(set) var lines: [String] = []
        private var line = "", taking = 0, cell = "", kind = "", inRow = false, inCell = false
        /// More of one paragraph than any page shows.
        private static let longest = 2_000
        init(shared: [String], limit: Int, strings: Bool) { self.shared = shared; self.limit = limit; self.strings = strings }
        func read(_ data: Data) {
            let parser = XMLParser(data: data)
            parser.delegate = self
            _ = parser.parse()
        }
        private static func local(_ name: String) -> Substring { name.split(separator: ":").last ?? Substring(name) }
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            switch Self.local(name) {
            case "t": taking += 1                            // Word, PowerPoint and Excel put every text in one of these.
            case "p", "h": if name.hasPrefix("text:") { taking += 1; if !inRow { line = "" } }
            case "tab", "s": if name.hasPrefix("w:") || name.hasPrefix("text:") { add(name.hasSuffix("tab") ? "\t" : " ") }
            case "br", "line-break": add(" ")
            case "row", "table-row": if !strings { inRow = true; line = "" }
            case "c", "table-cell": if inRow { inCell = true; cell = ""; kind = attributes["t"] ?? "" }
            case "v": if inCell { taking += 1 }
            default: break
            }
        }
        func parser(_ parser: XMLParser, foundCharacters text: String) { if taking > 0 { add(text) } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch Self.local(name) {
            case "t": taking = max(0, taking - 1)
            case "v": if inCell { taking = max(0, taking - 1) }
            case "si": if strings { finish(parser, keepingEmpty: true) }
            case "p", "h":
                if name.hasPrefix("text:") { taking = max(0, taking - 1) }
                if !inRow { finish(parser, keepingEmpty: false) } else if inCell, !cell.isEmpty { add(" ") }
            case "c", "table-cell":
                guard inCell else { return }
                inCell = false
                let text = kind == "s" ? Int(cell).flatMap { shared.indices.contains($0) ? shared[$0] : nil } ?? "" : cell
                if line.utf8.count < Self.longest {
                    if !line.isEmpty { Self.append("\t", to: &line) }
                    Self.append(text.trimmingCharacters(in: .whitespacesAndNewlines), to: &line)
                }
            case "row", "table-row": if inRow { inRow = false; finish(parser, keepingEmpty: false) }
            default: break
            }
        }
        private func add(_ text: String) {
            if inCell { Self.append(text, to: &cell) } else if !inRow { Self.append(text, to: &line) }
        }
        /// XMLParser can hand over one long run of text; a spreadsheet row can hold thousands of long cells.
        /// A poster cannot show more. Stop at a Unicode scalar boundary; never accumulate the whole row.
        private static func append(_ value: String, to target: inout String) {
            let room = longest - target.utf8.count
            guard room > 0 else { return }
            if value.utf8.count <= room { target += value; return }
            var bytes = value.utf8.prefix(room)
            while !bytes.isEmpty {
                if let part = String(validating: bytes, as: UTF8.self) { target += part; return }
                bytes = bytes.dropLast()
            }
        }
        private func finish(_ parser: XMLParser, keepingEmpty: Bool) {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            line = ""
            if keepingEmpty || !text.isEmpty { lines.append(text) }
            if lines.count >= limit { parser.abortParsing() }
        }
    }
}
