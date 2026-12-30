import Foundation
import FileManagerCore

// One request and what a server may answer to it.
extension FileTransfer {
    /// Reads the lane's run with one request. Returns when the run is complete.
    func request(_ lane: Lane, ready: AsyncStream<Void>.Continuation?) async throws {
        let (request, run, before): (URLRequest, Int, Int64) = try lock.withLock {
            guard lane.active else { throw LaneEnded() }
            lane.run += 1; lane.answered = false; lane.answerRemaining = nil; lane.dropped = false; lane.rate = 0
            lane.opened = RateLimiter.clock(); lane.heard = lane.opened
            return (prepared(lane), lane.run, lane.bytes)
        }
        final class Flags: @unchecked Sendable { var error: Error? }
        let flags = Flags()
        let number = lane.id
        let reading = Task { [http] in
            try await http.stream(request, lane: number, patience: 20) { [self] event in
                do {
                    switch event {
                    case .response(let response):
                        try accept(response, number, run: run, request: request)
                        ready?.yield()
                        return lock.withLock { outcome == nil }
                    case .data(let data): return try receive(data, number, run: run)
                    }
                } catch { flags.error = error; return false }
            }
        }
        lock.withLock { lane.cancel = { reading.cancel() }; lane.open = true }
        let result = await withTaskCancellationHandler { await reading.result } onCancel: { reading.cancel() }
        lock.withLock {
            lane.cancel = nil; lane.open = false; lane.answered = false
            // Quick connections may be done before anyone measures them.
            let read = Double(lane.bytes - before), seconds = RateLimiter.clock() - lane.opened
            if read >= 262_144, seconds > 0 { pace = max(pace, read / seconds) }
        }
        if let error = flags.error { throw error }
        try result.get()
        try lock.withLock { try finish(lane, run: run) }
    }

    private func prepared(_ lane: Lane) -> URLRequest {
        var request = URLRequest(url: resolved ?? state.url)
        if wholeOnly || state.rangesRefused == true {
            // Asked plainly, as a browser would, from the first byte.
            lane.cursor = 0; lane.end = state.blocks?.count ?? Int.max; lane.reach = lane.end; lane.buffer = Data()
            return request
        }
        let start = Int64(lane.cursor) * BlockMap.size + Int64(lane.buffer.count)
        lane.reach = lane.end
        if let total = state.total, lane.end != Int.max {
            request.setValue("bytes=\(start)-\(min(total, Int64(lane.end) * BlockMap.size) - 1)", forHTTPHeaderField: "Range")
        } else {
            request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
        }
        if state.total != nil, !unconditional, let condition = state.entity.condition { request.setValue(condition, forHTTPHeaderField: "If-Range") }
        return request
    }

    /// The body ended. (Lock held.)
    private func finish(_ lane: Lane, run: Int) throws {
        guard outcome == nil, lane.run == run, lane.active else { return }
        if lane.end == Int.max {
            // Unknown length: what is buffered is the end of the file.
            if !lane.buffer.isEmpty {
                // A failed last write is a storage error, not successful EOF.
                try writeBlock(lane)
                if outcome != nil { return }
            }
            if verifiedThrough > 0 { throw FileChanged() }
            state.total = state.sequential; lane.end = lane.cursor; state.relinked = nil; dirty = true
            return
        }
        if lane.cursor < lane.end { throw TransferInterruption.shortBody }
        if wholeOnly, state.relinked == true, verifiedThrough == 0 { state.relinked = nil; dirty = true }
    }

    /// Checks a response against what the download expects (on the HTTP queue).
    private func accept(_ response: HTTPURLResponse, _ number: Int, run: Int, request: URLRequest) throws {
        try lock.withLock {
            let lane = lanes[number]
            // A whole-file answer revokes outstanding ranges: late headers (errors too) must not change anything.
            guard outcome == nil, lane.run == run, lane.active else { throw LaneEnded() }
            lane.heard = RateLimiter.clock()
            let status = response.statusCode
            guard (200..<300).contains(status) else { throw refused(response, request) }
            // URLSession decompresses bodies; their Content-Length counts compressed bytes.
            let compressed = response.value(forHTTPHeaderField: "Content-Encoding").map({ !["identity", ""].contains($0.lowercased()) }) == true
            let mime = response.mimeType?.lowercased()
            let kind = BrowserMediaKind.from(mime: mime)
            if kind.isManifest { try changeKind(to: .manifest(kind)); return }
            if mediaIntent || ((expectsFile || classifyTypedPage) && ServedName.parse(response.value(forHTTPHeaderField: "Content-Disposition")) == nil), ["text/html", "application/xhtml+xml"].contains(mime ?? "") { try changeKind(to: .page); return }
            if status == 206, !compressed { try acceptPart(response, lane, request: request, mime: mime) }
            else if status == 200 { try acceptWhole(response, lane, request: request, mime: mime, compressed: compressed) }
            else { try refuseRanges() }
            lane.answered = true
            if resolved == nil, let final = response.url, final != state.url, HTTPPolicy.allowed(final) { resolved = final }
        }
    }

    /// Ranges cannot be relied on here: from now on one plain request brings the whole file.
    private func refuseRanges() throws -> Never {
        guard state.rangesRefused != true else { throw FMError.unsupported("The server’s answers don’t fit together. Try again later, or in the browser.") }
        dirty = true
        state.rangesRefused = true; state.ranges = false; wholeOnly = state.saved > 0
        for other in lanes { other.active = false; other.buffer = Data() }
        throw TransferInterruption.again
    }

    private func refused(_ response: HTTPURLResponse, _ request: URLRequest) -> Error {
        let failure = TransferHTTP.failure(response)
        if request.url != state.url, [400, 401, 403, 404, 410].contains(failure.status) {
            // The place redirects led to has closed; the address itself may lead to a new one.
            resolved = nil
            return TransferInterruption.again
        }
        if (400..<500).contains(failure.status), ![401, 404, 407, 408, 410, 425, 429].contains(failure.status),
           request.value(forHTTPHeaderField: "Range") != nil, !state.ranges, state.rangesRefused != true {
            // Some hosts refuse any range ("bytes=0-" gets 416, 403 or 400).
            do { try refuseRanges() } catch { return error }
        }
        return failure
    }

    private func acceptPart(_ response: HTTPURLResponse, _ lane: Lane, request: URLRequest, mime: String?) throws {
        let span = response.value(forHTTPHeaderField: "Content-Range") ?? ""
        let start = Int64(lane.cursor) * BlockMap.size + Int64(lane.buffer.count)
        let limit = lane.reach == Int.max ? DownloadPolicy.maximum : Int64(lane.reach) * BlockMap.size
        guard let part = DownloadPolicy.responseRange(span), request.value(forHTTPHeaderField: "Range")?.hasPrefix("bytes=\(start)-") == true,
              part.bytes.lowerBound == start, part.bytes.upperBound <= max(limit, start + 1),
              response.expectedContentLength < 0 || response.expectedContentLength == part.bytes.upperBound - start else {
            // Another part than the one asked for, or no word about which: nothing of it may be written.
            wrongAnswers += 1
            guard lane.id != 0, wrongAnswers < 3 else { try refuseRanges() }
            release(lane); fewer(); lane.restUntil = RateLimiter.clock() + 20
            throw LaneEnded()
        }
        let total = part.total, answer = Self.entity(response, total: total)
        lane.answerRemaining = part.bytes.upperBound - start
        if state.total == nil {
            // First answer: the layout is known now.
            dirty = true
            state.total = total; state.ranges = true; state.blocks = BlockMap(total: total); state.entity = answer; state.mime = mime
            if state.checksum == nil { state.checksum = ChecksumClaim.advertised { response.value(forHTTPHeaderField: $0) } }
            adoptName(response)
            lane.end = state.blocks?.count ?? 0; lane.reach = lane.end
            _ = try store(for: state)
            return
        }
        switch state.entity.compare(answer) {
        case .different: throw FileChanged()
        case .same: break
        case .likely:
            // A server that makes up a new tag for each answer: from now on the date must do.
            guard state.etag != nil, answer.etag != nil, answer.etag != state.etag else { break }
            state.etag = nil; dirty = true
            if !tagsVary { tagsVary = true; if state.saved > 0 { throw Recheck() } }
        }
    }

    private func acceptWhole(_ response: HTTPURLResponse, _ lane: Lane, request: URLRequest, mime: String?, compressed: Bool) throws {
        let length = response.expectedContentLength >= 0 && !compressed ? response.expectedContentLength : nil
        if let length, length > DownloadPolicy.maximum { throw FMError.tooLarge }
        let answer = Self.entity(response, total: length)
        if state.saved > 0 || (state.total != nil && state.ranges) {
            if let known = state.total, length != known, length != nil || (state.saved > 0 && known > 0) { throw FileChanged() }
            if state.relinked != true, state.entity.compare(answer) == .different { throw FileChanged() }
            if let length, state.sequential > length { throw FileChanged() }
            if request.value(forHTTPHeaderField: "If-Range") != nil, !wholeOnly {
                // "The whole file, if it changed": but it did not. Ask without the condition; where the tags
                // differ, samples decide whether what is saved belongs to this file.
                unconditional = true
                if let mine = state.etag, let other = answer.etag, mine != other {
                    tagsVary = true; state.etag = nil
                    if state.saved > 0 { throw Recheck() }
                }
                throw TransferInterruption.again
            }
        }
        // A range was ignored on one of several connections: never write its answer at another place.
        // The others must finish or yield.
        if lane.id != 0 {
            wrongAnswers += 1
            release(lane); fewer(); lane.restUntil = RateLimiter.clock() + 20
            if wrongAnswers >= 3 { target = 1; raiseAt = .infinity }
            throw LaneEnded()
        }
        let wasSequential = state.blocks == nil && state.sequential > 0
        verifiedThrough = state.claimedExtent
        // From here on ONLY this response can advance verification from zero.
        // Drop old range owners atomically before accepting more callbacks;
        // a late block at a high offset proves nothing about intervening gaps.
        wholeOnly = true
        for other in lanes where other !== lane { other.active = false; other.buffer = Data() }
        // Parts of blocks, a late one too, stay claims until this response has proven them.
        state.ranges = false
        if state.total == nil { state.total = length }
        if state.blocks == nil, !wasSequential { state.blocks = length.map { BlockMap(total: $0) } }
        // A 200 may omit the validator. Do not adopt a new validator for old bytes.
        if verifiedThrough == 0 {
            state.entity = answer
            if state.checksum == nil { state.checksum = ChecksumClaim.advertised { response.value(forHTTPHeaderField: $0) } }
        }
        dirty = true; state.mime = mime
        adoptName(response)
        lane.cursor = 0; lane.buffer = Data(); lane.racing = false
        lane.end = length.map { Int(($0 + BlockMap.size - 1) / BlockMap.size) } ?? Int.max; lane.reach = lane.end
        _ = try store(for: state)
    }

    /// Sniffing is for a new file, not permission to abandon an already saved partial and
    /// start another kind of job. Called under the transfer lock for both headers and body.
    private func changeKind(to next: FileOutcome) throws {
        guard state.saved == 0, durable.saved == 0 else { throw FileChanged() }
        outcome = next
    }

    private func adoptName(_ response: HTTPURLResponse) {
        if keepsName { state.name = DownloadPolicy.filename(state.name, mime: response.mimeType); return }
        let raw = ServedName.name(disposition: response.value(forHTTPHeaderField: "Content-Disposition"), suggested: response.suggestedFilename) ?? nameHint ?? state.url.lastPathComponent
        if let pageFileStem {
            // Once bytes have established the format, a later range or retry must not change it.
            if state.saved == 0, !firstBlockChecked { state.name = DownloadPolicy.pageMediaName(pageFileStem, served: raw, mime: response.mimeType) }
        } else { state.name = DownloadPolicy.filename(raw, mime: response.mimeType) }
    }

    // MARK: Bytes

    /// Body bytes of a connection (on the HTTP queue). Returns whether to keep reading.
    private func receive(_ data: Data, _ number: Int, run: Int) throws -> Bool {
        try lock.withLock {
            let lane = lanes[number]
            guard outcome == nil, lane.run == run, lane.active else { return false }
            if let remaining = lane.answerRemaining {
                guard Int64(data.count) <= remaining else { try refuseRanges() }
                lane.answerRemaining = remaining - Int64(data.count)
            }
            lane.heard = RateLimiter.clock(); lastBytes = lane.heard
            lane.bytes += Int64(data.count); transferred += Int64(data.count)
            lane.buffer.append(data)
            while lane.cursor < lane.end, let length = state.length(of: lane.cursor), lane.buffer.count >= length {
                if !wholeOnly, state.blocks?.contains(lane.cursor) == true {
                    // Another connection was quicker with this block; it can only be the last of the run.
                    lane.end = lane.cursor; break
                }
                try writeBlock(lane, length: length)
                if outcome != nil { return false }
            }
            if let total = state.total, Int64(lane.cursor) * BlockMap.size >= total { lane.end = lane.cursor }
            // Done, or another connection took the rest of this run (it moved `end`).
            guard lane.cursor < lane.end else { lane.buffer = Data(); return false }
            return true
        }
    }

    /// Writes the block at the connection's cursor. (Lock held.)
    private func writeBlock(_ lane: Lane, length explicit: Int? = nil) throws {
        let length = explicit ?? lane.buffer.count
        if state.blocks == nil, Int64(lane.cursor) > (DownloadPolicy.maximum - Int64(length)) / BlockMap.size { throw FMError.tooLarge }
        let block = lane.buffer.prefix(length)
        if !firstBlockChecked, lane.cursor == 0 {
            firstBlockChecked = true
            let kind = BrowserMediaKind.from(prefix: block)
            if kind.isManifest { try changeKind(to: .manifest(kind)); return }
            // (A server that names its answer "page.html" means it.)
            if mediaIntent || (expectsFile && Self.promisesFile([state.name])), StreamPayload.looksLikePage(block) { try changeKind(to: .page); return }
            if let container = BrowserMediaKind.containerExtension(block) {
                state.name = pageFileStem.map { DownloadPolicy.pageMediaName($0, served: state.name, mime: state.mime, container: container) }
                    ?? DownloadPolicy.filename(state.name, mime: state.mime, container: container)
            }
        }
        let store = try store(for: state)
        let start = Int64(lane.cursor) * BlockMap.size, end = start + Int64(length)
        let known = state.blocks?.contains(lane.cursor) ?? (start < state.sequential)
        if known {
            guard let old = try store.read(block: lane.cursor, length: length) else { throw MissingDownloadPayload() }
            guard old.elementsEqual(block) else { throw FileChanged() }
        } else {
            if verifiedThrough > 0, let count = state.tails?[lane.cursor] {
                guard let old = try store.read(block: lane.cursor, length: count) else { throw MissingDownloadPayload() }
                guard count <= length, old.elementsEqual(block.prefix(count)) else { throw FileChanged() }
            }
            try store.write(block: lane.cursor, length == lane.buffer.count ? lane.buffer : Data(block))
            if verifiedThrough == 0 {
                if state.blocks != nil { state.blocks?.insert(lane.cursor); state.tails?[lane.cursor] = nil } else { state.sequential += Int64(length) }
                dirty = true
            }
        }
        if verifiedThrough > 0, end >= verifiedThrough {
            // Every old block has now agreed with this one response. Only now
            // can the previously missing holes be made part of the durable map.
            if state.blocks != nil {
                for index in 0...lane.cursor { state.blocks?.insert(index) }
                state.tails = nil
            }
            verifiedThrough = 0; dirty = true
        }
        if length == lane.buffer.count { lane.buffer = Data() } else { lane.buffer = Data(lane.buffer.dropFirst(length)) }
        lane.cursor += 1
        guard !wholeOnly else { return }
        // Whoever else was reading this block has lost the race.
        for other in lanes where other !== lane && other.active && other.cursor == lane.cursor - 1 {
            other.active = false; other.buffer = Data(); other.dropped = true
            other.cancel?()
        }
    }
}
