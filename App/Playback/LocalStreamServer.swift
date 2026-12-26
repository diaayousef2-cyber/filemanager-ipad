import Foundation
import Network
import FileManagerCore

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
    /// The port in use, and how often it had to be opened again.
    private var port: UInt16?
    private var reopenings = 0
    private let lock = NSLock()

    init(files: StreamFiles) {
        self.files = files
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess { bytes = (0..<24).map { _ in UInt8.random(in: 0...255) } }
        token = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// Starts listening and returns the URL of `path` (components relative to the folder).
    func start(path: [String]) async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()
            listen(on: .any) { result in if once.claim() { continuation.resume(with: result) } }
        }
        let encoded = path.map { $0.addingPercentEncoding(withAllowedCharacters: Self.componentCharacters) ?? $0 }.joined(separator: "/")
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(encoded)") else { throw FMError.invalidPath }
        return url
    }

    private func listen(on place: NWEndpoint.Port, answered: @escaping @Sendable (Result<UInt16, Error>) -> Void) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        // Only the loopback interface: nothing outside the iPad can reach the server.
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        let listener: NWListener
        do { listener = try NWListener(using: parameters, on: place) } catch { answered(.failure(error)); return }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                guard let port = listener?.port?.rawValue else { answered(.failure(FMError.unsupported("The local stream player could not start."))); return }
                self?.opened(port); answered(.success(port))
            case let .failed(error):
                answered(.failure(error)); listener?.cancel(); self?.reopen()
            case .cancelled: answered(.failure(CancellationError()))
            default: break
            }
        }
        lock.lock(); let late = stopped; if !late { self.listener = listener }; lock.unlock()
        guard !late else { answered(.failure(CancellationError())); return }
        listener.start(queue: queue)
    }
    private func opened(_ port: UInt16) { lock.lock(); self.port = port; lock.unlock() }

    /// iPadOS can take an app's sockets away while it sleeps. The same port is opened again, so the
    /// address the player already has goes on working.
    private func reopen() {
        lock.lock()
        let place = stopped || reopenings >= 5 ? nil : port.flatMap { NWEndpoint.Port(rawValue: $0) }
        reopenings += 1
        lock.unlock()
        guard let place else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in self?.listen(on: place) { _ in } }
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
        // Over already (its task forgot it): nothing to keep.
        if connections[id] != nil { tasks[id] = task }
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
        guard request.method == .get, end > start else { return await send(connection, header) }
        var offset = start
        // The header travels with the first bytes: one packet less to wait for.
        while offset < end {
            guard !Task.isCancelled else { return false }
            let data: Data
            do { data = try file.read(offset: offset, count: Int(min(UInt64(Self.chunk), end - offset))) } catch { return false }
            guard !data.isEmpty else { return false }
            // Only the first packet needs a prefix. Reusing each later decoded block directly
            // avoids copying the complete media body into a second allocation while streaming.
            if offset == start {
                var first = Data(capacity: header.count + data.count)
                first.append(contentsOf: header); first.append(data)
                guard await send(connection, first) else { return false }
            } else {
                guard await send(connection, data) else { return false }
            }
            offset += UInt64(data.count)
        }
        return true
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
                // An idle connection is closed after 30 s; whichever comes first wins.
                let idle = DispatchWorkItem { connection.cancel() }
                queue.asyncAfter(deadline: .now() + .seconds(30), execute: idle)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, complete, error in
                    idle.cancel()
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
