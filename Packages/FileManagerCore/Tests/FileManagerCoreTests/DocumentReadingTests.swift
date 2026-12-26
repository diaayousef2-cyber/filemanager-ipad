import XCTest
@testable import FileManagerCore

final class DocumentReadingTests: XCTestCase {
    /// A stored ZIP, with a comment behind it.
    private func zip(_ files: [(String, Data)]) -> Data {
        var body = Data(), central = Data()
        func u16(_ value: Int, _ data: inout Data) { data.append(contentsOf: [UInt8(value & 255), UInt8(value >> 8 & 255)]) }
        func u32(_ value: Int, _ data: inout Data) { u16(value & 0xffff, &data); u16(value >> 16 & 0xffff, &data) }
        for (path, content) in files {
            let name = Data(path.utf8), offset = body.count
            u32(0x0403_4b50, &body); for _ in 0..<5 { u16(0, &body) }; u32(0, &body); u32(content.count, &body); u32(content.count, &body); u16(name.count, &body); u16(3, &body)
            body.append(name); body.append(Data([9, 9, 9])); body.append(content)
            u32(0x0201_4b50, &central); for _ in 0..<6 { u16(0, &central) }; u32(0, &central); u32(content.count, &central); u32(content.count, &central); u16(name.count, &central)
            for _ in 0..<4 { u16(0, &central) }; u32(0, &central); u32(offset, &central); central.append(name)
        }
        let start = body.count; body.append(central)
        u32(0x0605_4b50, &body); u16(0, &body); u16(0, &body); u16(files.count, &body); u16(files.count, &body); u32(central.count, &body); u32(start, &body); u16(4, &body)
        return body + Data("note".utf8)
    }
    private func reader(_ data: Data, file: StaticString = #filePath, line: UInt = #line) -> ZipDirectory.Read {
        { offset, count in
            // Refuse and record an out-of-file request even when the caller later
            // handles that error. Clamping silently made the bounded-read test pass.
            let size = UInt64(data.count)
            guard count >= 0, offset <= size, UInt64(count) <= size - offset else {
                XCTFail("Read outside fixture: offset=\(offset), count=\(count), size=\(size)", file: file, line: line)
                throw FMError.invalidData
            }
            let start = data.index(data.startIndex, offsetBy: Int(offset))
            return data.subdata(in: start..<data.index(start, offsetBy: count))
        }
    }

    func testZipListsAndReadsWithoutUnpacking() throws {
        let data = zip([("folder/", Data()), ("folder/ä.txt", Data("hello".utf8)), ("empty", Data())]), read = reader(data)
        let directory = try ZipDirectory(size: UInt64(data.count), read: read)
        XCTAssertEqual(directory.entries.map(\.path), ["folder", "folder/ä.txt", "empty"])
        XCTAssertEqual(directory.entries.map(\.folder), [true, false, false]); XCTAssertEqual(directory.entries.map(\.size), [0, 5, 0])
        XCTAssertEqual(try directory.data(directory.entries[1], limit: 10, read: read) { data, _ in data }, Data("hello".utf8))
        XCTAssertEqual(try directory.data(directory.entries[1], limit: 2, prefix: true, read: read) { data, _ in data }, Data("he".utf8))
        XCTAssertThrowsError(try directory.data(directory.entries[1], limit: 2, read: read) { data, _ in data })
    }
    func testDamagedZipsAreRefusedAndNeverReadOutside() {
        let data = zip([("a.txt", Data("hello".utf8)), ("b.txt", Data([1, 2, 3]))])
        // This fixture declares a four-byte archive comment. Every strict
        // prefix lacks a complete end record, including its declared comment.
        for cut in 0..<data.count {
            XCTAssertThrowsError(try ZipDirectory(size: UInt64(cut), read: reader(data.prefix(cut))), "Accepted incomplete length \(cut)")
        }
        for index in data.indices {
            var changed = data; changed[index] ^= 0xff
            guard let directory = try? ZipDirectory(size: UInt64(changed.count), read: reader(changed)) else { continue }
            for entry in directory.entries { _ = try? directory.data(entry, limit: 64, prefix: true, read: reader(changed)) { data, _ in data } }
        }
        XCTAssertThrowsError(try ZipDirectory(size: 0, read: reader(Data())))
    }
    func testFirstLinesOfOfficeFiles() {
        let word = #"<w:document xmlns:w="u"><w:body><w:p><w:r><w:t>Hello</w:t><w:tab/><w:t>world</w:t></w:r></w:p><w:p/><w:p><w:t>Two</w:t></w:p><w:p><w:t>cut"#
        XCTAssertEqual(OfficeText.lines(Data(word.utf8)), ["Hello\tworld", "Two"])
        XCTAssertEqual(OfficeText.lines(Data(word.utf8), limit: 1), ["Hello\tworld"])
        let strings = OfficeText.strings(Data(#"<sst><si><t>A</t></si><si><r><t>B</t></r><r><t>b</t></r></si></sst>"#.utf8))
        XCTAssertEqual(strings, ["A", "Bb"])
        let sheet = #"<worksheet><sheetData><row><c t="s"><v>1</v></c><c><v>3.5</v></c><c t="s"><v>99</v></c></row><row/></sheetData></worksheet>"#
        XCTAssertEqual(OfficeText.lines(Data(sheet.utf8), shared: strings), ["Bb\t3.5"])
    }
    func testTextIsNeverGuessedIntoOtherLetters() {
        XCTAssertEqual(TextDecoding.decode(Data("héllo שלום".utf8)), .init(text: "héllo שלום", encoding: nil))
        // Latin-1 of even length used to be read as Chinese UTF-16, and saved that way.
        XCTAssertNil(TextDecoding.decode(Data([0x68, 0xe9, 0xe9, 0x21])))
        XCTAssertEqual(TextDecoding.decode(Data([0xff, 0xfe, 0x68, 0, 0x69, 0]))?.text, "hi")
        XCTAssertEqual(TextDecoding.decode(Data([0x68, 0, 0x69, 0])), .init(text: "hi", encoding: "UTF-16"))
        XCTAssertEqual(TextDecoding.decode(Data([0, 0x68, 0, 0x69])), .init(text: "hi", encoding: "UTF-16"))
        XCTAssertEqual(TextDecoding.decode(Data()), .init(text: "", encoding: nil))
    }
    func testHiddenFilesShowOnlyWhenAsked() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Hidden-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = PublicStore(root: root.appendingPathComponent("Public"), trash: root.appendingPathComponent("Trash"))
        try await store.prepare()
        try Data([1]).write(to: store.fileURL("Documents/.hidden.txt")); try Data([1]).write(to: store.fileURL("Documents/shown.txt"))
        let usual = try await store.list("Documents"), all = try await store.list("Documents", hidden: true)
        #if !os(Windows) // where a dot does not hide a file
        XCTAssertEqual(usual.map(\.name), ["shown.txt"])
        #endif
        XCTAssertEqual(Set(all.map(\.name)), [".hidden.txt", "shown.txt"])
        let found = try await store.search("hidden", hidden: true), missed = try await store.search("hidden")
        XCTAssertEqual(found.map(\.path), ["Documents/.hidden.txt"]); XCTAssertTrue(missed.isEmpty)
        let plan = RenamePlanner.plan([.init(name: ".env", folder: false, parent: ""), .init(name: "env", folder: false, parent: "")], rule: .init(.add(text: ".x", atEnd: false), keepExtension: false), taken: [:])
        XCTAssertEqual(plan.problems, [nil, .invalid], "only what is hidden already may keep its dot")
    }
}
