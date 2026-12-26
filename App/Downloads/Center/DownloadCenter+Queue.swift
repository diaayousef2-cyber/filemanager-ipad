import Foundation
import FileManagerCore

// Who runs when: room, priority, order, the scheduled hours, chosen times and automatic attempts.
extension DownloadCenter {
    /// Starts queued downloads while there is room, and says of the others what they wait for.
    func drain() {
        let now = Date()
        enforceSchedule(now)
        var ready: [DownloadEntry] = [], next: Date?
        for entry in entries where entry.phase == .queued && running[entry.id] == nil {
            guard let record = records[entry.id], !entry.item.isPrivate || vaultOpen else { continue }
            let wait = wait(record, now: now)
            if entry.item.wait != wait { entry.update { $0.wait = wait } }
            if let wait { next = min(next ?? wait.date, wait.date) } else { ready.append(entry) }
        }
        if !admissionsSuspended, running.count < settings.activeDownloads {
            // An explicit Start Now owns the slot released for it, regardless of saved priority.
            for entry in ready where entry.nextAdmission && running.count < settings.activeDownloads {
                launch(entry.id, privately: entry.item.isPrivate)
            }
            // The list is in queue order already, and sorting by priority keeps it among equals.
            for priority in DownloadPriority.allCases.reversed() {
                for entry in ready where entry.item.priority == priority && running[entry.id] == nil {
                    guard running.count < settings.activeDownloads else { break }
                    launch(entry.id, privately: entry.item.isPrivate)
                }
            }
        }
        if !running.isEmpty, let change = settings.schedule.change(after: now) { next = min(next ?? change, change) }
        setAlarm(next)
        updateTicker()
    }

    /// What keeps a queued download from starting, if anything but room does.
    private func wait(_ record: DownloadRecord, now: Date) -> DownloadWait? {
        if let start = record.startAt, start > now { return .until(start) }
        if let retry = record.retryAt, retry > now { return .retry(retry, reason: record.failure ?? "") }
        if record.ignoresSchedule != true, record.startAt == nil, !settings.schedule.allows(now), let opens = settings.schedule.change(after: now) { return .until(opens) }
        return nil
    }
    /// The hours are over: what obeys them stops and stays in line.
    private func enforceSchedule(_ now: Date) {
        guard settings.schedule.enabled, !settings.schedule.allows(now) else { return }
        for (id, run) in running where !requeue.contains(id) {
            guard let record = records[id], record.ignoresSchedule != true, record.startAt == nil, !record.record else { continue }
            requeue.insert(id); run.task.cancel()
        }
    }
    /// One timer for the whole queue, and none when nothing waits for a time.
    private func setAlarm(_ date: Date?) {
        guard alarm?.at != date else { return }
        alarm?.task.cancel(); alarm = nil
        guard let date else { return }
        let task = Task { [weak self] in
            // Looked at again at least every ten minutes: the clock can be set, and sleep stops it.
            let wait = min(600, max(0.05, date.timeIntervalSinceNow + 0.05))
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard let self else { return }
            alarm = nil
            drain()
        }
        alarm = (date, task)
    }

    private func launch(_ id: UUID, privately: Bool) {
        index[id]?.nextAdmission = false
        renewedFiles.remove(id)
        records[id]?.retryAt = nil
        update(id) { $0.state = .preparing; $0.speed = 0; $0.wait = nil }
        let token = UUID()
        // A page tells only later that its video is live.
        let recording = records[id].map { $0.record || $0.lookup != nil } == true ? RecordingControl() : nil
        let limiter = limiters[id] ?? RateLimiter()
        limiter.rate = records[id]?.speedLimit ?? 0
        limiters[id] = limiter
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(id, token: token)
        }
        running[id] = Running(task: task, privately: privately, token: token, recording: recording)
    }

    /// A run is over, however it ended.
    func finishRun(_ id: UUID) {
        running[id] = nil; engines[id] = nil
        drain()
    }

    /// After a failure that may pass by itself: when to try again, or nil when the person has to look.
    func retryDate(_ record: inout DownloadRecord, error: Error, progressed: Bool) -> Date? {
        guard settings.retries, !record.record else { return nil }
        switch TransferProblem.classify(error) {
        case .transient, .throttled, .offline: break
        case .expired, .fatal: return nil
        }
        let prior = max(0, record.attempts ?? 0)
        guard progressed || prior < Int.max else { return nil }
        let attempts = progressed ? 1 : prior + 1
        guard let delay = RetryPlan.delay(attempt: attempts) else { return nil }
        record.attempts = attempts
        return Date().addingTimeInterval(delay)
    }

    // MARK: Order

    func setPriority(_ priority: DownloadPriority, for ids: [UUID]) {
        for id in ids where records[id] != nil {
            records[id]?.priority = priority == .normal ? nil : priority
            update(id) { $0.priority = priority }
            save(id)
        }
        drain()
    }
    /// Puts downloads in front of `target` (or at the end), as one block in their present order.
    func move(_ ids: [UUID], before target: UUID?, draining: Bool = true) {
        let moving = Set(ids)
        let queue = entries.filter { $0.phase != .finished }
        let block = queue.filter { moving.contains($0.id) }, rest = queue.filter { !moving.contains($0.id) }
        guard !block.isEmpty else { return }
        let position = target.flatMap { target in rest.firstIndex { $0.id == target } } ?? rest.count
        let above = position > 0 ? rest[position - 1].order : nil, below = position < rest.count ? rest[position].order : nil
        let from: Double, step: Double
        switch (above, below) {
        case let (above?, below?): step = (below - above) / Double(block.count + 1); from = above + step
        case let (above?, nil): step = 1; from = above + 1
        case let (nil, below?): step = 1; from = below - Double(block.count)
        case (nil, nil): return
        }
        if step < 1e-6 {
            // No room between two neighbors any more: number the queue anew.
            var order: [DownloadEntry] = []
            order.reserveCapacity(queue.count)
            order.append(contentsOf: rest[..<position])
            order.append(contentsOf: block)
            order.append(contentsOf: rest[position...])
            for (index, entry) in order.enumerated() { place(entry.id, at: lastPlace - Double(order.count - index)) }
        } else {
            for (index, entry) in block.enumerated() { place(entry.id, at: from + Double(index) * step) }
        }
        arrange()
        if draining { drain() }
    }
    func moveToTop(_ ids: [UUID], draining: Bool = true) {
        let moving = Set(ids)
        move(ids, before: entries.first { $0.phase != .finished && !moving.contains($0.id) }?.id, draining: draining)
    }
    private func place(_ id: UUID, at order: Double) {
        guard records[id] != nil else { index[id]?.update { $0.order = order }; return }
        records[id]?.order = order
        index[id]?.update { $0.order = order }
        lastPlace = max(lastPlace, order)
        save(id)
    }

    /// Begins now: outside the scheduled hours, before the others, and in place of the least urgent one when
    /// there is no room.
    func startNow(_ id: UUID) {
        guard let entry = index[id], records[id] != nil, running[id] == nil, !entry.isPrivate || vaultOpen else { return }
        // Ordering used to call drain here, launch this job, reset it to queued, then cancel it
        // as its own victim. Make all changes in one MainActor turn before admitting any work.
        records[id]?.startAt = nil; records[id]?.ignoresSchedule = true
        makeReady(id)
        entry.nextAdmission = true
        moveToTop([id], draining: false)
        let releasing = running.keys.count(where: requeue.contains)
        if !admissionsSuspended, running.count >= settings.activeDownloads,
           releasing < entries.count(where: { $0.nextAdmission && $0.phase == .queued }) {
            let victim = entries.lazy.filter {
                self.running[$0.id] != nil && !$0.item.live && self.records[$0.id]?.record != true && $0.item.state != .finishing && !self.requeue.contains($0.id)
            }.min { ($0.item.priority.rawValue, -$0.order) < ($1.item.priority.rawValue, -$1.order) }
            if let victim, let task = running[victim.id]?.task { requeue.insert(victim.id); task.cancel() }
        }
        drain()
    }
    /// Waits for a time (nil: goes by the queue again).
    func schedule(_ id: UUID, at date: Date?) {
        guard records[id] != nil else { return }
        index[id]?.nextAdmission = false
        records[id]?.startAt = date; records[id]?.ignoresSchedule = nil; records[id]?.paused = false; records[id]?.failure = nil; records[id]?.retryAt = nil
        if let task = running[id]?.task { requeue.insert(id); task.cancel() } else { update(id) { $0.state = .queued } }
        save(id)
        drain()
    }

    // MARK: Progress

    /// Progress from an engine, twice a second for each download.
    func report(_ id: UUID, token: UUID, _ report: TransferReport) {
        guard running[id]?.token == token, let entry = index[id] else { return }
        let name = records[id]?.fixedName == true ? nil : report.name
        let speed = entry.measure(report.transferred)
        update(id) { item in
            item.checking = item.state == .finishing ? nil : report.checking.map { .init(offset: $0.offset, span: $0.span) }
            item.received = report.received
            if let total = report.total { item.total = total }
            item.fraction = report.fraction
            item.estimated = report.fraction != nil
            item.connections = report.connections
            if let name { item.name = name }
            if let resumable = report.resumable { item.resumable = resumable }
            if let pieces = report.pieces { item.pieces = .init(done: pieces.done, total: pieces.total) }
            item.speed = speed
            if item.state != .finishing { item.state = Self.networkState(.downloading) }
        }
    }

    /// `state`, unless the network keeps downloads waiting (offline, or only cellular while it is off).
    static func networkState(_ state: DownloadItem.State) -> DownloadItem.State {
        let monitor = NetworkMonitor.shared
        if monitor.online { return state }
        return monitor.waitingForWiFi ? .waitingForWiFi : .waitingForNetwork
    }
    /// The network came or went.
    func networkChanged() {
        for id in running.keys { update(id) { if $0.state == .downloading || $0.state.waiting { $0.state = Self.networkState(.downloading) } } }
        guard NetworkMonitor.shared.online else { return }
        // Whatever failed for want of a network tries again right away.
        var changed = false
        for (id, record) in records where record.retryAt != nil && running[id] == nil { records[id]?.retryAt = nil; changed = true }
        if changed { drain() }
    }

    func updateTicker() {
        let active = !running.isEmpty || !externalCancels.isEmpty
        if active != toldActive { toldActive = active; activity?(active) }
        if running.isEmpty { ticker?.cancel(); ticker = nil; summarize(); flushIfBackgroundIdle(); return }
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                for id in self.running.keys {
                    // Speed falls by itself when nothing arrives.
                    guard let speed = self.index[id]?.speed() else { continue }
                    self.update(id) { if $0.state == .downloading || $0.state.waiting { $0.speed = speed; $0.state = Self.networkState(.downloading) } }
                }
                self.summarize()
            }
        }
    }
}
