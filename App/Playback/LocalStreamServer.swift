import Foundation
import Network
import FileManagerCore

/// One readable file of a saved stream folder, opened for one response; `close()` ends that use.
protocol StreamFile: AnyObject, Sendable {
    var size: UInt64 { get }
    func read(offset: UInt64, count: Int) throws -> Data
    func close()
}

/// The files of one saved stream folder, addressed by decoded path components.
protocol StreamFiles: Sendable {
    func open(_ path: [String]) async throws -> StreamFile
    func close() async
}

/// A public stream folder on disk. Paths are resolved with `PathPolicy.child`, which refuses
/// symbolic links in every component, and only regular files are served.
final class FolderStreamFiles: StreamFiles {
    let root: URL
    init(root: URL) { self.root = root }
    func open(_ path: [String]) async throws -> StreamFile {
        let url = try PathPolicy.child(path.joined(separator: "/"), of: root)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw FMError.invalidPath }
        return try HandleStreamFile(url: url)
    }
    func close() async {}
}

final class HandleStreamFile: StreamFile, @unchecked Sendable {
    let size: UInt64
    private let handle: FileHandle
    private let lock = NSLock()
    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = try handle.seekToEnd()
    }
    func read(offset: UInt64, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard offset <= size else { throw FMError.invalidData }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: count) ?? Data()
    }
    func close() { lock.lock(); defer { lock.unlock() }; try? handle.close() }
}

/// A stream folder inside the private library: names are looked up in the inventory and
/// file contents are decrypted chunk by chunk in memory. Readers are leased from the vault,
/// kept for a few reuses and released when the server stops or the library locks.
actor VaultStreamFiles: StreamFiles {
    private let vault: VaultStore
    private let folder: UUID?
    private var listings: [UUID?: [String: LibraryItem]] = [:]
    private var open: [(path: String, file: ReaderStreamFile)] = []
    private var closed = false
    init(vault: VaultStore, folder: UUID?) { self.vault = vault; self.folder = folder }
    func open(_ path: [String]) async throws -> StreamFile {
        guard !closed, !path.isEmpty else { throw FMError.locked }
        let key = path.joined(separator: "/")
        if let index = open.firstIndex(where: { $0.path == key }) {
            let entry = open.remove(at: index); open.append(entry); entry.file.retain(); return entry.file
        }
        var parent = folder
        for (index, name) in path.enumerated() {
            let children = try await children(of: parent)
            guard let item = children[name] else { throw FMError.invalidPath }
            if index == path.count - 1 {
                guard !item.folder else { throw FMError.invalidPath }
                let reader = try await vault.reader(for: item.id)
                guard !closed else { await vault.release(reader); throw FMError.locked }
                let file = ReaderStreamFile(reader: reader)
                file.retain()
                open.append((key, file))
                // Keep at most eight readers, never releasing one a response is still reading.
                while open.count > 8, let index = open.firstIndex(where: { !$0.file.inUse }) {
                    let old = open.remove(at: index); await vault.release(old.file.reader)
                }
                return file
            }
            guard item.folder else { throw FMError.invalidPath }
            parent = item.id
        }
        throw FMError.invalidPath
    }
    private func children(of parent: UUID?) async throws -> [String: LibraryItem] {
        if let cached = listings[parent] { return cached }
        let items = try await vault.list(parent: parent)
        var map: [String: LibraryItem] = [:]
        for item in items where map[item.name] == nil { map[item.name] = item }
        if listings.count > 64 { listings.removeAll() }
        listings[parent] = map
        return map
    }
    func close() async {
        closed = true
        for entry in open { await vault.release(entry.file.reader) }
        open.removeAll(); listings.removeAll()
    }
}

final class ReaderStreamFile: StreamFile, @unchecked Sendable {
    let reader: CryptoReader
    var size: UInt64 { reader.size }
    private let lock = NSLock()
    private var users = 0
    init(reader: CryptoReader) { self.reader = reader }
    func retain() { lock.lock(); users += 1; lock.unlock() }
    var inUse: Bool { lock.lock(); defer { lock.unlock() }; return users > 0 }
    func read(offset: UInt64, count: Int) throws -> Data { try reader.read(offset: offset, count: count) }
    func close() { lock.lock(); users = max(0, users - 1); lock.unlock() }
}

/// Serves one saved HLS folder to AVPlayer (or VLC) over HTTP on 127.0.0.1, so a downloaded
/// stream seeks natively, by keyframe, with scrub previews — AVFoundation cannot play an HLS
/// playlist from a file URL. Nothing is written to disk; private streams are decrypted in
/// memory per request.
///
/// Every request must start with the server's random token; the listener binds to the
/// loopback interface only and refuses other peers. One server exists per opened stream
/// and stops with its player.
final class LocalStreamServer: @unchecked Sendable {
    static let connectionLimit = 24
    static let chunk = 512 * 1024

    let token: String
    private let files: StreamFiles
    private let queue = DispatchQueue(label: "FileManager.stream-server", qos: .userInitiated)
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var stopped = false
    private let lock = NSLock()

    init(files: StreamFiles) {
        self.files = files
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess { bytes = (0..<24).map { _ in UInt8.random(in: 0...255) } }
        token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Starts listening and returns the URL of `path` (components relative to the folder).
    func start(path: [String]) async throws -> URL {
        let parameters = NWParameters.tcp
        // Only the loopback interface: nothing outside the iPad can reach the server.
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard once.claim() else { return }
                    if let port = listener.port?.rawValue { continuation.resume(returning: port) } else { continuation.resume(throwing: FMError.unsupported("The local stream player could not start.")) }
                case let .failed(error): if once.claim() { continuation.resume(throwing: error) }
                case .cancelled: if once.claim() { continuation.resume(throwing: CancellationError()) }
                default: break
                }
            }
            lock.lock(); let alreadyStopped = stopped; if !alreadyStopped { self.listener = listener }; lock.unlock()
            if alreadyStopped { if once.claim() { continuation.resume(throwing: CancellationError()) }; return }
            listener.start(queue: queue)
        }
        let encoded = path.map { $0.addingPercentEncoding(withAllowedCharacters: Self.componentCharacters) ?? $0 }.joined(separator: "/")
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(encoded)") else { throw FMError.invalidPath }
        return url
    }

    static let componentCharacters: CharacterSet = {
        var set = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
        set.insert(charactersIn: "-._~")
        return set
    }()

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let listener = self.listener, open = Array(connections.values), running = Array(tasks.values)
        connections.removeAll(); tasks.removeAll(); self.listener = nil
        lock.unlock()
        listener?.cancel()
        for connection in open { connection.cancel() }
        for task in running { task.cancel() }
        let files = self.files
        Task { await files.close() }
    }

    deinit { stop() }

    private func accept(_ connection: NWConnection) {
        // Only the loopback peer may talk to this server.
        if case let .hostPort(host, _) = connection.endpoint {
            switch host {
            // Compare the address only: the peer endpoint carries its interface (lo0).
            case .ipv4(let address) where address.isLoopback: break
            case .ipv6(let address) where address.isLoopback: break
            default: connection.cancel(); return
            }
        }
        let id = ObjectIdentifier(connection)
        lock.lock()
        guard !stopped, connections.count < Self.connectionLimit else { lock.unlock(); connection.cancel(); return }
        connections[id] = connection
        lock.unlock()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.forget(id)
            default: break
            }
        }
        connection.start(queue: queue)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.serve(connection)
            connection.cancel()
            self?.forget(id)
        }
        lock.lock()
        if stopped { lock.unlock(); task.cancel(); connection.cancel(); return }
        tasks[id] = task
        lock.unlock()
    }

    private func forget(_ id: ObjectIdentifier) {
        lock.lock(); connections[id] = nil; tasks[id] = nil; lock.unlock()
    }

    private func serve(_ connection: NWConnection) async {
        var buffer: [UInt8] = []
        while !Task.isCancelled {
            // Read until a whole request header is buffered.
            var parsed = LoopbackHTTP.parse(buffer)
            while case .incomplete = parsed {
                guard let data = await receive(connection), !data.isEmpty else { return }
                buffer.append(contentsOf: data)
                parsed = LoopbackHTTP.parse(buffer)
            }
            switch parsed {
            case .incomplete: return
            case let .failure(status):
                _ = await send(connection, LoopbackHTTP.responseHeader(status: status, contentType: nil, length: 0, keepAlive: false))
                return
            case let .request(request, consumed):
                buffer.removeFirst(min(consumed, buffer.count))
                guard LoopbackHTTP.tokenMatches(request.token, token) else {
                    _ = await send(connection, LoopbackHTTP.responseHeader(status: 404, contentType: nil, length: 0, keepAlive: false)); return
                }
                guard await respond(to: request, on: connection), request.keepAlive else { return }
            }
        }
    }

    /// Sends one response; false when the connection should close.
    private func respond(to request: LoopbackHTTP.Request, on connection: NWConnection) async -> Bool {
        let file: StreamFile
        do { file = try await files.open(request.path) } catch {
            let status = (error as? FMError) == .locked ? 503 : 404
            return await send(connection, LoopbackHTTP.responseHeader(status: status, contentType: nil, length: 0, keepAlive: request.keepAlive)) && request.keepAlive
        }
        defer { file.close() }
        let size = file.size, type = LoopbackHTTP.contentType(for: request.path.last ?? "")
        let slice = LoopbackHTTP.slice(request.range, size: size)
        let start: UInt64, end: UInt64, status: Int
        switch slice {
        case .unsatisfiable:
            return await send(connection, LoopbackHTTP.responseHeader(status: 416, contentType: nil, length: 0, total: size, keepAlive: request.keepAlive)) && request.keepAlive
        case .whole: start = 0; end = size; status = 200
        case let .partial(first, last): start = first; end = last + 1; status = 206
        }
        let header = LoopbackHTTP.responseHeader(status: status, contentType: type, length: end - start, slice: slice, total: size, keepAlive: request.keepAlive)
        guard await send(connection, header) else { return false }
        guard request.method == .get else { return true }
        var offset = start
        while offset < end {
            guard !Task.isCancelled else { return false }
            let data: Data
            do { data = try file.read(offset: offset, count: Int(min(UInt64(Self.chunk), end - offset))) } catch { return false }
            guard !data.isEmpty, await send(connection, data) else { return false }
            offset += UInt64(data.count)
        }
        return true
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                // An idle connection is closed after 30 s; whichever comes first wins.
                let settled = OnceFlag()
                queue.asyncAfter(deadline: .now() + .seconds(30)) { if settled.claim() { connection.cancel() } }
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, complete, error in
                    _ = settled.claim()
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else { continuation.resume(returning: complete || error != nil ? nil : Data()) }
                }
            }
        } onCancel: { connection.cancel() }
    }

    private func send(_ connection: NWConnection, _ bytes: [UInt8]) async -> Bool { await send(connection, Data(bytes)) }
    private func send(_ connection: NWConnection, _ data: Data) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                connection.send(content: data, completion: .contentProcessed { error in continuation.resume(returning: error == nil) })
            }
        } onCancel: { connection.cancel() }
    }
}

/// Lets exactly one of several callbacks finish a continuation.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}

/// Saved adaptive streams: `Name-offline/Play.m3u8` with relative segment and key paths.
enum SavedStream {
    /// True for an HLS playlist or DASH manifest the app serves over loopback instead of a
    /// file URL (AVFoundation plays HLS only over HTTP; VLC reads private DASH folders this way).
    static func isPlaylist(_ name: String) -> Bool {
        ["m3u8", "m3u", "mpd"].contains((name as NSString).pathExtension.lowercased())
    }
    /// The files and entry path for a playlist being opened, public or private.
    static func source(for file: OpenFile, vault: VaultStore) async throws -> (StreamFiles, [String])? {
        guard isPlaylist(file.entry.name) else { return nil }
        if let url = file.url, url.isFileURL {
            return (FolderStreamFiles(root: url.deletingLastPathComponent()), [url.lastPathComponent])
        }
        if let id = file.entry.vaultID {
            let item = try await vault.item(id)
            return (VaultStreamFiles(vault: vault, folder: item.parent), [item.name])
        }
        return nil
    }
}
