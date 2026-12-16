import Foundation

public enum BoundedIO {
    public static func read(_ url: URL, limit: Int) throws -> Data {
        guard limit >= 0, limit < Int.max else { throw FMError.tooLarge }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw FMError.tooLarge }; return data
    }
}
