import XCTest
@testable import FileManagerCore

/// Archives the app reads with iPadOS' own library, and the rules every archive is unpacked by. The files were packed by
/// bsdtar (libarchive 3.8.9) and Python. Apple's library runs them on Apple's system, Windows' own copy of the same one there.
final class SystemArchiveTests: XCTestCase {
    private static let packed: [String: String] = [
        "a.7z": "N3q8ryccAAMPWLAkjQEAAAAAAAAjAAAAAAAAADI7C6wAAABSUAqE+ZuygCGpadYn4D4GWl8EjVPUBLo5VwUJwVUk3p24cVkxYKGf+W9Jc/LI6oy6GospaSGA/jODZq9GbeyeiYoLg/A8DomOP+1f556Q2Rz/MvSy4DlRstIUFbTFcbrbBuN5mp+7OMGwAKyTC6oGGQMSCBVbm8hI8DIu/i2gh8jwpODSUeuNZ1aSsk2ExfGGMd9qYlvCeS3Z9zxzunR0B9g8qVYiJKFm+FqEXzBn0vZLSS5/IOvb+BAOlHh3xz9r77TNleJv9kRuBs8LghrL23rwV42Y/5DAPubBEkF17gMolusT+6cozK8s1fQJy/dAqYiaR79L//3yHuAAAIEzB64P1TJ35sclR1cF4TPpwuSXBR+zEWcs+0a4eXQFO89wyJu6nfx1N1OEAKWBwmM/tOYtwI/rECbYeGrttsA0SVJ9T6hzqN75Kwv9UqwkuDMGMLF5CgOGUj4Xp4soSqR/eEP4eb5y9QIZJhnWMI3JLfI8bc47CXDACQbSKlWctXs8zJ6B4f/uZyAAFwaA/wEJgI4ABwsBAAEjAwEBBV0AAIAADIDmCgHre2NQAAA=",
        "a.tar.xz": "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4BP/Aa1dACeciIcQoCqcD9CuC1jWlLnxoHSrykDrQ9pJ3Vk2HM1byRvJSWoy6mx7yh20Q67BuE8TcjayGysZsgnSrtr7knq+jcZuwEjlqQ1utXucHjKCwFUFAV/y2Dsy2VkRgYI7Hfa7x+nO+qNAcCE5/KVrCMnlL4Z6tOVGlZp+YoEgc2Y7auLS+IN0GMq5yVxwCj0f+EBCXS6iL+1clfCIkNh2ZfCUxz75BO0Iek/XuEwrOZ3uJHfosn6d3dKFLvWvzwfVzTUdOQZt7io68qdH68GTym4kmuwl0R2jzr9TQ6vGZCNVJSR/+MuYKixPje6cTGWafaBNKDAiZVUv7ALmKkbIEJzCt6w83bVjGhWv3sGzHGJKwBZn6oKHuylVjh90x+/ygJwt/S9v9rutvIOVaTh0inmKiLNwvjuzPzn2NHQri/ybCe+agiRhEIUaIvRZ1NZtkC2EaqlckOddO5fvI3fTgwK33vvrvGh+Bimad+v2rbjkWCM3d8YXjf0lP8ecJ3z+RAJvZf4jI0NPpHz5Xs7eh73hINIMBxU3w+MAGaq01fpuMTYa1/xegHwDNVjcAAAAAAAGfCe/v95NGwAByQOAKAAAEkAVabHEZ/sCAAAAAARZWg==",
        "a.tar.bz2": "QlpoOTFBWSZTWX0/9G4AAYD/////////////////////////////////////////////wAL8AAACTAATAAEwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAASYACYAAmAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACTAATAAEwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACqkEmRom1TxpT0ajNJoxomgbUzCjTT1Gyh6hpoNDTT1BoZNBkNpNqNNAAAAAAB6QAAAANGgAAAAAAAGRppNZLxm8Xe2kxhiaqooR0oQ00IrWbaTs6TQpIQgvooVJMCgRacRVRFVlYR0StLauK6iX8wBXmoGomBKvBFgYM1IwhqZqhhTDGHLExBiTVSwLyIx0NejGsFWlMFYI5JsIQMfJJhzWjFlka2YwxpZloWpbGuGumOKGZzULPXyKCtKtEhBRomAkgQWshcERC7ymSy00plPkCNT2kwp4hckkcwqrqWhj5ZCSlL6SdbbCSE8py3kkJIiOkqKaQyBPhNIopsswlhsE6FMSzk6dBJMkmk6OXZL9LJBGSF0Vxspmq836tMibQZI2k2o2sn7YYMyZtpk9uNvMobgZU3En3ZkcrY6PT9XMVuZuhupPyxZG7G7m8EzLlmZg3kzJvRvZvhON9MVlzPVlHNlv08Lg38luIL2xzhjBBnIRxKkiheFC5hCBhbonEt+zpwJTCDPF6IJYimjqIM/CgTBBUlJdl/KwnoYmDgymK0xsM+TaiMr4VcMCUSlOEKFLLDQE84U4Y4c4g4k4o4s4w4044485A5E5I5M5Q5U5Y5c5g5k5o5s5w5054586A6E6I6M6Q6U6Y0UOoLc6k6o6s6wvjQl1DrSK5NCdcdedgdidkdmdodqdsdudwdyd0d2d4d6d8d+eAeCeEeGeIeKeMeOeQeSZiGiMQeUeWYTRmgPMPNPOPPPQPRPSPTPUPVPWPXPYPZPaPbPcPdPePfPgPhPiPjPkPlPmPnPoPpPqPrPsPtPuPvPwPxPyPzP0P1P2P3P4P5P6P7P8NIWSGlNKf6f8aY/8XckU4UJB9P/RuA==",
        "a.tar.zst": "KLUv/QRYPQ8ANBlPcmRuZXIvADAwMDc3NyAAMCAxNTMxMzMzNzYyNiAwMTA0NzIAIDUAdXN0YXIAMDAAMGIuYmluNjY2MjEzNzUAIDAAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiMkJSYnKCkqKywtLi8wMTIzNDU2Nzg5Ojs8PT4/QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl9gYWJjZGVmZ2hpamtsbW5vcHFyc3R1dnd4eXp7fH1+f4CBgoOEhYaHiImKi4yNjo+QkZKTlJWWl5iZmpucnZ6foKGio6SlpqeoqaqrrK2ur7CxsrO0tba3uLm6u7y9vr/AwcLDxMXGx8jJysvMzc7P0NHS09TV1tfY2drb3N3e3+Dh4uPk5ebn6Onq6+zt7u/w8fLz9PX29/j5+vv8/f7/UGF4SGVhZGVyL8OcYnVuZy50eHQwMDY2NDcwMAAgeDI2IHBhdGg9CjI4IG10aW1lPTE3OTgxNjAyNzguMDExODgyMQowMzYyNzI0aGVsbG8gICBAI4piHbzgBwdHFJyDKmMq8cgMKA2A6U+wjxkiW0EYlIwHIAQLXA5WNTuiqMQDigsA9BtQTTDVePcy0FMHZEHqFMAWtJelE6Q+AYbAdXKaXNhFmW8=",
        "a.tar.gz": "H4sIAJa/LWsAA/MvSslLLdJnoCUwMDAwNzdXANFAgE5DOIamxobGxsbmZkZmCgaGBibmRgwKpjR1FRSUFpckFgGdQqk56J4bIsAfEv9JekmZebSyAxgeZmZmOOPfCDP+DY3NTRkUKI4TYsAIj38GRiZmFlY2dg5OLm4eXj5+AUEhYRFRMXEJSSlpGVk5eQVFJWUVVTV1DU0tbR1dPX0DQyNjE1MzcwtLK2sbWzt7B0cnZxdXN3cPTy9vH18//4DAoOCQ0LDwiMio6JjYuPiExKTklNS09IzMrOyc3Lz8gsKi4pLSsvKKyqrqmtq6+obGpuaW1rb2js6u7p7evv4JEydNnjJ12vQZM2fNnjN33vwFCxctXrJ02fIVK1etXrN23foNGzdt3rJ12/YdO3ft3rN33/4DBw8dPnL02PETJ0+dPnP23PkLFy9dvnL12vUbN2/dvnP33v0HDx89fvL02fMXL1+9fvP23fsPHz99/vL12/cfP3/9/vP33/9R/4/6fyT7H1r+ByRWeKQmpgBZh+ckleal65VUlFCtiCFQ/oNk0cp/E3NggaxQQTUX4AEjvPwHBndBYkmGLTQdIGKfy8hCIbckMzfV1tDc0sLQzMDI3EIPWDNbWBgZcg20q0cBtQBGvNPADkL539gMvf1nZG5kMtr+owfISM3JyVcYOeRAh/coGAWjYBQMFgAAVIO4QgAUAAA=",
        "notes.txt.xz": "/Td6WFoAAATm1rRGAgAhARYAAAB0L+Wj4ADvABNdADgbCEeCspzlsGqwj21i6XhSgAAAAOKULqMoU+h8AAEv8AEAAAAGVCfFscRn+wIAAAAABFla",
        "notes.txt.gz": "H4sIAAAAAAACCivISczMU8jLL0kt5ioYAWwAfqU7lPAAAAA=",
        "pw.zip": "UEsDBBQAAAAAAD2XmF0AAAAAAAAAAAAAAAAHACAAT3JkbmVyL3V4CwABBAAAAAAEAAAAAFVUDQAHlr8ta5a/LWuVvy1rUEsDBBQACQBjAD2XmF0AAAAAAAAAAAAAAAAMACsAT3JkbmVyL2IuYmludXgLAAEEAAAAAAQAAAAAAZkHAAEAQUUDCABVVA0AB5a/LWuWvy1rlr8ta9zpydpXlWoF25DHC0xR4ywIqBcLI14TlKCQEMazkiizTj2ay/UUXeh9SMYIqzC2j+nVsZlI68gSOxFjv/q89qFRlEAp8bGgaei0+/4V7LQQtucs8aGW8k0hIp46e4JVU+0/Gq/oUFFQGmppg28n8DsGFisYhnzu7UuzCU/xkZK2P9WhjoccUC/VH/YbZgJfY7NEbVfUWWZFQX3zFkbQND+X2rNpSEFvadLlyiY8Zq/eOBzC7yoj2V1LULvh5BZfAdX7W/yHxYrXetAAG9InMf7khBn8G09qdcHAY8epKyCIcVJ9P209Eq5a4MgCvqhKPeaMyyXa/J0X85QDB31SECjekI9q+S6iG2JnojuHkEOeHAXYWJWWpC5DcIpSWEYleYx23Lb0EvXNWBcMnLdbwW/5jR/JUEsHCCZMC7c0AQAAAAQAAFBLAwQUAAkAYwA9l5hdAAAAAAAAAAAAAAAAEAArAE9yZG5lci+aYnVuZy50eHR1eAsAAQQAAAAABAAAAAABmQcAAQBBRQMIAFVUDQAHlr8ta5a/LWuWvy1rHEscLiJiGl29mizjUiMOEUyO2Pp/JMyppJMPyvxnIz8uwkSvED/HUEsHCJ5QlH0nAAAA8AAAAFBLAQIUAxQAAAAAAD2XmF0AAAAAAAAAAAAAAAAHABgAAAAAAAAAAAD/QQAAAABPcmRuZXIvdXgLAAEEAAAAAAQAAAAAVVQFAAGWvy1rUEsBAhQDFAAJAGMAPZeYXSZMC7c0AQAAAAQAAAwAIwAAAAAAAAAAALaBRQAAAE9yZG5lci9iLmJpbnV4CwABBAAAAAAEAAAAAAGZBwABAEFFAwgAVVQFAAGWvy1rUEsBAhQDFAAJAGMAPZeYXZ5QlH0nAAAA8AAAABAAIwAAAAAAAAAAALaB3gEAAE9yZG5lci+aYnVuZy50eHR1eAsAAQQAAAAABAAAAAABmQcAAQBBRQMIAFVUBQABlr8ta1BLBQYAAAAAAwADAAsBAABuAgAAAAA=",
    ]
    private var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("Archives-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }
    private func system() throws -> SystemArchive {
        guard let system = SystemArchive.shared else { throw XCTSkip("no such library on this system") }
        return system
    }
    private func file(_ name: String, _ data: Data? = nil) throws -> URL {
        let url = root.appendingPathComponent(name)
        try (data ?? XCTUnwrap(Self.packed[name].flatMap { Data(base64Encoded: $0) })).write(to: url)
        return url
    }
    private func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testOpensWhatTheAppsOwnCopyCannot() throws {
        let system = try system()
        for name in ["a.7z", "a.tar.xz", "a.tar.bz2", "a.tar.gz", "a.tar.zst"] {
            let url = try file(name), output = try folder("out " + name), unpacker = ArchiveUnpacker(output: output)
            XCTAssertTrue(SystemArchive.wants(try Data(contentsOf: url)))
            do { try system.read(url, into: unpacker) } catch FMError.unsupported(let message) where name.hasSuffix("zst") && message.contains("Zstandard") { continue }
            XCTAssertEqual(Set(unpacker.members.filter { !$0.folder }.map(\.path)), ["Ordner/Übung.txt", "Ordner/b.bin"], name)
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Ordner/Übung.txt")), Data(String(repeating: "hello ", count: 40).utf8), name)
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("Ordner/b.bin")).count, 1024, name)
            // Listing writes nothing and tells the sizes.
            let list = ArchiveUnpacker(output: nil)
            try system.read(url, into: list)
            XCTAssertEqual(list.members.compactMap(\.size).reduce(0, +), 1264, name)
        }
    }
    func testASinglePackedFile() throws {
        let system = try system()
        for name in ["notes.txt.gz", "notes.txt.xz"] {
            let url = try file(name), output = try folder("single " + name), unpacker = ArchiveUnpacker(output: output)
            try system.read(url, into: unpacker)
            XCTAssertEqual(unpacker.members, [ArchiveMember(path: "notes.txt", size: nil, folder: false)])
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("notes.txt")), Data(String(repeating: "plain notes\n", count: 20).utf8))
        }
    }
    func testDamageAndPasswordsAreSaidAndNothingIsTakenForAnArchive() throws {
        let system = try system()
        for name in ["a.7z", "a.tar.xz", "a.tar.bz2", "a.tar.gz"] {
            let whole = try XCTUnwrap(Data(base64Encoded: Self.packed[name]!))
            for data in [whole.prefix(whole.count / 2), Data(whole.enumerated().map { $0.offset == whole.count / 2 ? $0.element ^ 0x55 : $0.element })] {
                XCTAssertThrowsError(try system.read(file("damaged " + name, Data(data)), into: ArchiveUnpacker(output: folder(UUID().uuidString))), name) {
                    guard case FMError.unsupported(let message)? = $0 as? FMError else { return XCTFail("\($0)") }
                    XCTAssertTrue(message.contains("damaged"), message)
                }
            }
        }
        XCTAssertThrowsError(try system.read(file("pw.zip"), into: ArchiveUnpacker(output: folder("locked")))) { XCTAssertEqual($0 as? FMError, ArchiveUnpacker.protected) }
        XCTAssertThrowsError(try system.read(file("plain.7z", Data("no archive at all, only text".utf8)), into: ArchiveUnpacker(output: nil)))
        XCTAssertFalse(SystemArchive.wants(Data("PK".utf8))); XCTAssertFalse(SystemArchive.wants(Data()))
    }
    func testMakesTarAndSevenZipFilesThatOpenAgain() throws {
        let system = try system(), source = try folder("Reise 2026")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("leer"), withIntermediateDirectories: true)
        try Data("Grüße".utf8).write(to: source.appendingPathComponent("Größe.txt"))
        let large = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) })
        try large.write(to: source.appendingPathComponent("large.bin")); try Data().write(to: source.appendingPathComponent("empty"))
        for name in ["x.tar", "x.tar.gz", "x.TGZ", "x.7z"] {
            let format = try XCTUnwrap(ArchiveFormat(name: name)), url = root.appendingPathComponent(name), output = try folder("again " + name)
            try system.pack(source, as: format, to: url)
            try system.read(url, into: ArchiveUnpacker(output: output))
            let made = output.appendingPathComponent("Reise 2026")
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: made.path)), ["leer", "Größe.txt", "large.bin", "empty"], name)
            XCTAssertEqual(try Data(contentsOf: made.appendingPathComponent("large.bin")), large, name)
            XCTAssertEqual(try Data(contentsOf: made.appendingPathComponent("Größe.txt")), Data("Grüße".utf8), name)
            XCTAssertEqual(try Data(contentsOf: made.appendingPathComponent("empty")).count, 0, name)
        }
        XCTAssertNil(ArchiveFormat(name: "x.rar")); XCTAssertEqual(ArchiveFormat(name: "a.ZIP"), .zip)
        XCTAssertEqual(ArchiveFormat.stem(of: "Trip.tar.xz"), "Trip"); XCTAssertEqual(ArchiveFormat.stem(of: "a.b.zip"), "a.b")
    }

    // MARK: The rules, whoever reads

    func testNothingLeavesTheFolderAndNothingIsLost() throws {
        let output = try folder("out"), unpacker = ArchiveUnpacker(output: output)
        func take(_ path: String, _ text: String, size: Int64? = nil) throws {
            let data = Data(text.utf8)
            guard try unpacker.begin(ArchiveItem(path: path, size: size ?? Int64(data.count), folder: false, ordinary: true)) else { return }
            try unpacker.write(data, at: 0); try unpacker.finish()
        }
        for path in ["../escape.txt", "a/../../escape.txt", "/etc/escape.txt", "a//b", ""] { XCTAssertThrowsError(try take(path, "x"), path) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("escape.txt").path))
        try take("same.txt", "1"); try take("SAME.TXT", "2"); try take("./deep/né.txt", "3"); try take("__MACOSX/._same.txt", "4"); try take("odd:name.", "5")
        XCTAssertEqual(unpacker.members.map(\.path), ["same.txt", "SAME (1).TXT", "deep/né.txt", "odd_name"])
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("SAME (1).TXT"), encoding: .utf8), "2")
        XCTAssertFalse(try unpacker.begin(ArchiveItem(path: "link", size: 0, folder: false, ordinary: false))); XCTAssertEqual(unpacker.skipped, ["link"])
        // An entry that holds more than it says, or pieces out of order, is damage.
        XCTAssertThrowsError(try take("more.txt", "12345", size: 3))
        let other = ArchiveUnpacker(output: try folder("order"))
        XCTAssertTrue(try other.begin(ArchiveItem(path: "f", size: 9, folder: false, ordinary: true)))
        try other.write(Data("abc".utf8), at: 3); XCTAssertThrowsError(try other.write(Data("x".utf8), at: 2))
        try other.finish()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("order/f")), Data([0, 0, 0]) + Data("abc".utf8) + Data([0, 0, 0]), "gaps are zeros")
        XCTAssertThrowsError(try other.finish())
    }
}
